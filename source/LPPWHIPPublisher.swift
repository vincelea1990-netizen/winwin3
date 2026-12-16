//
//  LPPWHIPPublisher.swift
//  LivePusherPro
//
//  WebRTC 推流（WHIP 协议）客户端。
//
//  设计要点：
//  - 画面复用 Engine 的采集 + Metal 美颜输出（CVPixelBuffer），这里只负责编码发送，
//    所以切协议不会影响美颜/变焦/补光。
//  - 音频交给 libwebrtc 自己采集与处理（AEC3 + NS + AGC2），它内部用 Opus 编码，
//    正好是腾讯云 WebRTC 推流唯一支持的音频格式，不会再触发云端转码。
//    不在这一层叠加 RNNoise：系统 .videoChat + RNNoise 已经两层，再加一层会把尾音吃掉。
//  - 鉴权走官方 OBS 那套：端点 + Authorization: Bearer <完整 webrtc:// 地址>。
//

import Foundation
import AVFoundation

/// 腾讯云 WHIP 端点（官方文档「OBS WebRTC 推流」给的默认地址）
private let kWHIPEndpoint = "https://webrtcpush.tlivewebrtcpush.com/webrtc/v2/whip"

final class LPPWHIPPublisher: NSObject {

    /// 状态回调，签名与 Engine.postState 同构
    var onState: ((String, Int, String) -> Void)?

    private var factory: RTCPeerConnectionFactory?
    private var pc: RTCPeerConnection?
    private var videoSource: RTCVideoSource?
    private var videoTrack: RTCVideoTrack?
    private var audioTrack: RTCAudioTrack?
    /// 只为满足 RTCVideoSource 的 capturer:didCaptureVideoFrame: 形参，
    /// RTCVideoCapturer 没有无参构造，必须绑定 delegate（RTCVideoSource 本身遵守该协议）
    private var capturer: RTCVideoCapturer?

    private var rawURL = ""
    private var whipLocation: String?
    private var targetBitrate = 3000
    private var started = false
    private var iceTimer: Timer?
    private var pushFrames = 0

    var pushedFrames: Int { pushFrames }
    var isConnected: Bool { started }

    // MARK: - 启动

    func start(url: String,
               width: Int, height: Int, fps: Int, bitrateKbps: Int,
               completion: @escaping ([String: Any]) -> Void) {
        stop()
        rawURL = url
        targetBitrate = bitrateKbps
        RTCInitializeSSL()

        guard let parsed = LPPWHIPPublisher.parse(url) else {
            completion(["code": -3, "msg": "WebRTC 地址格式不对，需要 webrtc://host/app/stream"])
            return
        }
        NSLog("[LivePusherPro] WHIP 目标 %@/%@/%@", parsed.host, parsed.app, parsed.stream)

        // 1. 工厂：H.264 编解码，与腾讯云快直播要求一致
        let encoder = RTCDefaultVideoEncoderFactory()
        let decoder = RTCDefaultVideoDecoderFactory()
        let f = RTCPeerConnectionFactory(encoderFactory: encoder, decoderFactory: decoder)
        factory = f

        // 2. 视频源：美颜后的帧从这里进
        let vs = f.videoSource()
        vs.adaptOutputFormat(toWidth: Int32(width), height: Int32(height), fps: Int32(fps))
        videoSource = vs
        capturer = RTCVideoCapturer(delegate: vs)
        let vTrack = f.videoTrack(with: vs, trackId: "video0")
        videoTrack = vTrack

        // 3. 音频：libwebrtc 自采自处理，内部 Opus 编码
        let aSource = f.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil,
                                                             optionalConstraints: nil))
        let aTrack = f.audioTrack(with: aSource, trackId: "audio0")
        audioTrack = aTrack

        // 4. PeerConnection
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.iceServers = []   // 腾讯云 ice-lite，服务端直接给 srflx，用不到 STUN/TURN
        config.continualGatheringPolicy = .gatherContinually

        let constraints = RTCMediaConstraints(
            mandatoryConstraints: [
                "OfferToReceiveAudio": "false",
                "OfferToReceiveVideo": "false"
            ],
            optionalConstraints: nil
        )
        guard let conn = f.peerConnection(with: config, constraints: constraints, delegate: self) else {
            completion(["code": -3, "msg": "PeerConnection 创建失败"])
            return
        }
        pc = conn

        _ = conn.add(vTrack, streamIds: ["lpp"])
        _ = conn.add(aTrack, streamIds: ["lpp"])

        // 5. 生成 offer
        conn.offer(for: constraints) { [weak self] sdp, error in
            guard let self = self else { return }
            if let error = error {
                self.fail("createOffer 失败：\(error.localizedDescription)")
                DispatchQueue.main.async {
                    completion(["code": -3, "msg": "createOffer 失败"])
                }
                return
            }
            guard let sdp = sdp else {
                self.fail("createOffer 返回空")
                DispatchQueue.main.async {
                    completion(["code": -3, "msg": "createOffer 返回空"])
                }
                return
            }
            conn.setLocalDescription(sdp) { err in
                if let err = err {
                    self.fail("setLocalDescription 失败：\(err.localizedDescription)")
                    DispatchQueue.main.async {
                        completion(["code": -3, "msg": "setLocalDescription 失败"])
                    }
                    return
                }
                // 自己的 candidate 必须进 SDP，服务端才知道往哪回包
                self.waitIceGathering(conn) {
                    self.postOffer()
                }
                // 这里先回成功，真正的「连上」由 iceConnectionState 回调给出
                DispatchQueue.main.async {
                    completion(["code": 0, "msg": "webrtc-offering"])
                }
            }
        }
    }

    func stop() {
        iceTimer?.invalidate()
        iceTimer = nil
        started = false
        pushFrames = 0

        if let loc = whipLocation, let u = URL(string: loc) {
            var req = URLRequest(url: u)
            req.httpMethod = "DELETE"
            req.timeoutInterval = 5
            URLSession.shared.dataTask(with: req) { _, _, _ in }.resume()
        }
        whipLocation = nil

        pc?.close()
        pc = nil
        videoTrack = nil
        audioTrack = nil
        videoSource = nil
        capturer = nil
        factory = nil
    }

    // MARK: - 推帧

    /// 静音：关本地音频 track 的开关位，采集与编码不停，恢复时立即有声，不会重新协商
    func setMuted(_ muted: Bool) {
        audioTrack?.isEnabled = !muted
    }

    func pushVideo(_ pixelBuffer: CVPixelBuffer, pts: CMTime) {
        guard started, let source = videoSource, let cap = capturer else { return }
        let buffer = RTCCVPixelBuffer(pixelBuffer: pixelBuffer)
        let ns = Int64(max(0, pts.seconds) * 1_000_000_000)
        let frame = RTCVideoFrame(buffer: buffer, rotation: ._0, timeStampNs: ns)
        source.capturer(cap, didCaptureVideoFrame: frame)
        pushFrames += 1
    }

    // MARK: - WHIP 信令

    private func waitIceGathering(_ conn: RTCPeerConnection, done: @escaping () -> Void) {
        // 不能用 Timer.scheduledTimer：setLocalDescription 的 completion 不保证在主线程，
        // 落在 WebRTC 的 signaling thread 时那边没有 RunLoop，定时器永远不触发，
        // offer 就永远发不出去。改成 main 队列轮询，不依赖 RunLoop。
        let deadline = Date().addingTimeInterval(2.0)
        iceTimer?.invalidate()
        iceTimer = nil
        func poll() {
            if conn.iceGatheringState == .complete || Date() > deadline {
                done()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll() }
            }
        }
        DispatchQueue.main.async { poll() }
    }

    private func postOffer() {
        guard let sdp = pc?.localDescription?.sdp, let u = URL(string: kWHIPEndpoint) else {
            fail("本地 SDP 为空")
            return
        }

        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/sdp", forHTTPHeaderField: "Content-Type")
        // 官方 OBS 的做法：服务器填端点，Bearer 里放完整 webrtc:// 地址
        req.setValue("Bearer \(rawURL)", forHTTPHeaderField: "Authorization")
        req.httpBody = sdp.data(using: .utf8)
        req.timeoutInterval = 12

        onState?("whip", 0, "WHIP 协商中")

        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self = self else { return }
            if let err = err {
                self.fail("WHIP 请求失败：\(err.localizedDescription)")
                return
            }
            guard let http = resp as? HTTPURLResponse else {
                self.fail("WHIP 响应异常")
                return
            }
            let body = String(data: data ?? Data(), encoding: .utf8) ?? ""
            guard http.statusCode == 200 || http.statusCode == 201 else {
                self.fail("WHIP \(http.statusCode)：\(body.prefix(120))")
                return
            }
            if body.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") {
                self.fail("WHIP 返回错误：\(body.prefix(120))")
                return
            }
            self.whipLocation = http.value(forHTTPHeaderField: "Location")
            let answer = RTCSessionDescription(type: .answer, sdp: body)
            self.pc?.setRemoteDescription(answer) { e in
                if let e = e {
                    self.fail("answer 应用失败：\(e.localizedDescription)")
                } else {
                    // setRemoteDescription 的回调同样不在主线程，状态上报要拉回来
                    DispatchQueue.main.async {
                        self.onState?("whip", 0, "answer 已应用，等待 ICE")
                    }
                }
            }
        }.resume()
    }

    private func fail(_ msg: String) {
        NSLog("[LivePusherPro] WHIP 失败：%@", msg)
        DispatchQueue.main.async { [weak self] in
            self?.onState?("warning", -7, msg)
        }
    }

    private func applyMaxBitrate() {
        guard let conn = pc else { return }
        let bps = NSNumber(value: targetBitrate * 1000)
        for sender in conn.senders {
            guard sender.track?.kind == "video" else { continue }
            let params = sender.parameters
            if params.encodings.isEmpty { continue }
            for enc in params.encodings {
                enc.maxBitrateBps = bps
            }
            sender.parameters = params
        }
    }

    // MARK: - 地址解析

    /// webrtc://host/app/stream?txSecret=..&txTime=.. → (host, app, stream)
    /// 仅用于校验与日志；真正推流是整条地址塞进 Authorization
    static func parse(_ url: String) -> (host: String, app: String, stream: String)? {
        guard url.lowercased().hasPrefix("webrtc://") else { return nil }
        let body = String(url.dropFirst("webrtc://".count))
        let noQuery = body.split(separator: "?", maxSplits: 1,
                                 omittingEmptySubsequences: false).first.map(String.init) ?? body
        let parts = noQuery.split(separator: "/").map(String.init)
        guard parts.count >= 3 else { return nil }
        return (parts[0], parts[1], parts[2])
    }
}

extension LPPWHIPPublisher: RTCPeerConnectionDelegate {

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}

    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            switch newState {
            case .checking:
                self.onState?("whip", 0, "ICE checking")
            case .connected, .completed:
                if !self.started {
                    self.started = true
                    self.applyMaxBitrate()
                    self.onState?("pushing", 0, "WebRTC 推流中")
                }
            case .disconnected:
                // -8 弱网：ICE 还可能在内部重连回来，不算失败
                self.onState?("warning", -8, "WebRTC 弱网")
            case .failed:
                self.started = false
                self.onState?("warning", -7, "WebRTC ICE 失败")
            case .closed:
                self.started = false
            default:
                break
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}