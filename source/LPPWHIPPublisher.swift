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

/// 腾讯云 WHIP 只接受 H.264（VP8/VP9 必须在推流地址里显式加 &tx_vp8=true / &tx_vp9=true）。
/// RTCDefaultVideoEncoderFactory 默认把 VP8/VP9 排在前面，协商一旦落到 VP8，
/// 云端能收到这条流（控制台「在线流」里看得见、码率也有数），但转封装不出 FLV/快直播画面，
/// 表现就是「有在线流、预览黑屏」。这里把编码表裁到只剩 H.264，SDP 里就不存在别的视频编码可选。
final class LPPH264OnlyEncoderFactory: NSObject, RTCVideoEncoderFactory {
    private let inner = RTCDefaultVideoEncoderFactory()
    func supportedCodecs() -> [RTCVideoCodecInfo] {
        inner.supportedCodecs().filter { $0.name.uppercased() == "H264" }
    }
    func createEncoder(_ info: RTCVideoCodecInfo) -> RTCVideoEncoder? {
        inner.createEncoder(info)
    }
}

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
    private var pushFrames = 0

    /// 代次号，每次 start / stop 自增。
    /// 异步链路（等 ICE、POST offer、setRemoteDescription 回调）进回调先比一次代次，
    /// 对不上就直接丢弃 —— 否则「停止推流」之后那批在途任务还会继续跑，
    /// 最后在 pc 已经置空的情况下冒一条「WHIP 失败：本地 SDP 为空」，用户会以为是真故障。
    private var generation = 0
    /// 最近一次 ICE 进入 connected / completed 的时间。
    /// ICE 掉到 disconnected 时 WebRTC 会把 started 保留（它可能自己重连回来），
    /// 但真断网时会一直停在 disconnected 再也不回 connected，界面就永远显示「直播中」。
    /// 用这个时间窗兜底，超时即视为已断。
    private var lastConnectedAt: Date?

    var pushedFrames: Int { pushFrames }

    var isConnected: Bool {
        guard started, let t = lastConnectedAt else { return false }
        return Date().timeIntervalSince(t) < 12
    }

    // MARK: - 启动

    func start(url: String,
               width: Int, height: Int, fps: Int, bitrateKbps: Int,
               completion: @escaping ([String: Any]) -> Void) {
        stop()                       // 内部已把 generation +1，在途的旧链路全部作废
        let gen = generation
        rawURL = url
        targetBitrate = bitrateKbps
        RTCInitializeSSL()

        guard let parsed = LPPWHIPPublisher.parse(url) else {
            completion(["code": -3, "msg": "WebRTC 地址格式不对，需要 webrtc://host/app/stream"])
            return
        }
        NSLog("[LivePusherPro] WHIP 目标 %@/%@/%@", parsed.host, parsed.app, parsed.stream)

        // 1. 工厂：只留 H.264，与腾讯云 WHIP 的默认要求一致
        let encoder = LPPH264OnlyEncoderFactory()
        let decoder = RTCDefaultVideoDecoderFactory()
        let f = RTCPeerConnectionFactory(encoderFactory: encoder, decoderFactory: decoder)
        factory = f
        NSLog("[LivePusherPro] WHIP 可用视频编码：%@",
              encoder.supportedCodecs().map { $0.name }.joined(separator: ","))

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

        // add 返回 nil 说明轨没挂上，SDP 里就不会有这个 m-line，
        // 服务端收到的是一条只有声音（或什么都没有）的流 —— 必须当场拦住
        guard conn.add(vTrack, streamIds: ["lpp"]) != nil else {
            fail("视频轨加入 PeerConnection 失败")
            DispatchQueue.main.async { completion(["code": -3, "msg": "视频轨加入失败"]) }
            return
        }
        guard conn.add(aTrack, streamIds: ["lpp"]) != nil else {
            fail("音频轨加入 PeerConnection 失败")
            DispatchQueue.main.async { completion(["code": -3, "msg": "音频轨加入失败"]) }
            return
        }

        // 5. 生成 offer
        conn.offer(for: constraints) { [weak self] sdp, error in
            guard let self = self, self.generation == gen else { return }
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
                guard self.generation == gen else { return }
                if let err = err {
                    self.fail("setLocalDescription 失败：\(err.localizedDescription)")
                    DispatchQueue.main.async {
                        completion(["code": -3, "msg": "setLocalDescription 失败"])
                    }
                    return
                }
                // 自己的 candidate 必须进 SDP，服务端才知道往哪回包
                self.waitIceGathering(conn, gen: gen) {
                    self.postOffer(gen: gen)
                }
                // 这里先回成功，真正的「连上」由 iceConnectionState 回调给出
                DispatchQueue.main.async {
                    completion(["code": 0, "msg": "webrtc-offering"])
                }
            }
        }
    }

    func stop() {
        // 先作废代次：等 ICE 的轮询、POST offer 的响应、setRemoteDescription 的回调
        // 一旦发现代次对不上就自己退出，不会再往一个已经置空的 pc 上操作
        generation += 1
        started = false
        lastConnectedAt = nil
        pushFrames = 0

        if let loc = whipLocation, !loc.isEmpty {
            // WHIP 规范里 Location 允许是相对 URI（腾讯云给的就是 /webrtc/v2/whip/xxx）。
            // 直接 URL(string: loc) 解析相对路径会得到 nil，DELETE 就发不出去，
            // 服务端会一直挂着这条流，等超时才释放，同名流再次开播可能被判冲突。
            // 必须基于端点补成绝对地址。
            let base = URL(string: kWHIPEndpoint)
            if let u = URL(string: loc, relativeTo: base)?.absoluteURL {
                var req = URLRequest(url: u)
                req.httpMethod = "DELETE"
                req.timeoutInterval = 5
                URLSession.shared.dataTask(with: req) { _, _, _ in }.resume()
            }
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

    /// 返回 true 表示这一帧真的交给了编码器。
    /// 调用方要用返回值决定帧计数，不能在外面无条件 +1 ——
    /// ICE 还没连上时这里会提前返回，外面若照样累加，诊断里就会显示「帧已进编码器」，
    /// 实际一帧都没编，排障时会被这个假数字带偏。
    @discardableResult
    func pushVideo(_ pixelBuffer: CVPixelBuffer, pts: CMTime) -> Bool {
        guard started, let source = videoSource, let cap = capturer else { return false }
        let buffer = RTCCVPixelBuffer(pixelBuffer: pixelBuffer)
        let ns = Int64(max(0, pts.seconds) * 1_000_000_000)
        let frame = RTCVideoFrame(buffer: buffer, rotation: ._0, timeStampNs: ns)
        // 送进视频源。这里必须用 Swift 的导入名 didCapture，不是头文件里的
        // ObjC 选择子 didCaptureVideoFrame：Clang 导入器会把与参数类型重名的
        // 尾部 token（VideoFrame ← RTCVideoFrame）吃掉，写成 didCaptureVideoFrame:
        // 编译器会直接报 incorrect argument label。
        source.capturer(cap, didCapture: frame)
        pushFrames += 1
        return true
    }

    /// 档位变化时同步编码参数：分辨率/帧率走 adaptOutputFormat，码率改 encoding 上限。
    /// 不接这个的话，自动升降档只会改到 UI 上的档位显示，实际编码参数一直是开播那一套。
    func updateEncoding(width: Int, height: Int, fps: Int, bitrateKbps: Int) {
        targetBitrate = bitrateKbps
        videoSource?.adaptOutputFormat(toWidth: Int32(width), height: Int32(height), fps: Int32(fps))
        if started { applyMaxBitrate() }
    }

    // MARK: - WHIP 信令

    private func waitIceGathering(_ conn: RTCPeerConnection, gen: Int, done: @escaping () -> Void) {
        // 不能用 Timer.scheduledTimer：setLocalDescription 的 completion 不保证在主线程，
        // 落在 WebRTC 的 signaling thread 那边没有 RunLoop，定时器永远不触发，
        // offer 就永远发不出去。改成 main 队列轮询，不依赖 RunLoop。
        //
        // 这里也解释了为什么不能用实例属性存 Timer 来「取消」：轮询体是递归闭包，
        // invalidate 一个 Timer 根本拦不住它。改用代次号，stop() 一递增，poll 自己就退出了。
        let deadline = Date().addingTimeInterval(2.0)
        var poll: (() -> Void)?
        poll = { [weak self] in
            guard let self = self else { return }
            guard self.generation == gen else { return }
            if conn.iceGatheringState == .complete || Date() > deadline {
                done()
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll?() }
            }
        }
        DispatchQueue.main.async { poll?() }
    }

    /// 把 SDP 里的编码协商结果打出来。
    /// 「有在线流但播不出画面」九成要看这一行：落到 VP8/VP9 云端不认，落到 H.264 才该有画面。
    private func logCodecs(_ tag: String, _ sdp: String) {
        let picked = sdp.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("m=video") || $0.hasPrefix("m=audio") || $0.contains("a=rtpmap:") || $0.contains("a=fmtp:") }
        NSLog("[LivePusherPro] WHIP %@ SDP：%@", tag, picked.joined(separator: " | "))
    }

    private func postOffer(gen: Int) {
        guard generation == gen else { return }
        guard let sdp = pc?.localDescription?.sdp, let u = URL(string: kWHIPEndpoint) else {
            fail("本地 SDP 为空")
            return
        }
        logCodecs("offer", sdp)

        var req = URLRequest(url: u)
        req.httpMethod = "POST"
        req.setValue("application/sdp", forHTTPHeaderField: "Content-Type")
        // 官方 OBS 的做法：服务器填端点，Bearer 里放完整 webrtc:// 地址
        req.setValue("Bearer \(rawURL)", forHTTPHeaderField: "Authorization")
        req.httpBody = sdp.data(using: .utf8)
        req.timeoutInterval = 12

        onState?("whip", 0, "WHIP 协商中")

        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self = self, self.generation == gen else { return }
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
            self.logCodecs("answer", body)
            let answer = RTCSessionDescription(type: .answer, sdp: body)
            self.pc?.setRemoteDescription(answer) { [weak self] e in
                guard let self = self, self.generation == gen else { return }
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
            // 只认当前这条连接的回调。
            // stop() 里 pc.close() 是异步的，旧连接的 .closed / .failed 会晚到主队列；
            // 如果这时已经 start() 了新连接，旧回调会把新连接的 started 打回 false，
            // 表现就是「关播再开播，界面立刻显示已断开」。
            guard self.pc === peerConnection else { return }
            switch newState {
            case .checking:
                self.onState?("whip", 0, "ICE checking")
            case .connected, .completed:
                // 每次（含断开后 ICE 自己重连回来）都刷新时间戳，isConnected 的 12 秒时间窗靠它续命
                self.lastConnectedAt = Date()
                if !self.started {
                    self.started = true
                    self.applyMaxBitrate()
                    self.onState?("pushing", 0, "WebRTC 推流中")
                }
            case .disconnected:
                // -8 弱网：ICE 还可能在内部重连回来，不算失败。
                // 这里不动 started，交给 isConnected 的时间窗判定，
                // 避免一次抖动就把推流状态打掉、界面闪一下「已断开」。
                self.onState?("warning", -8, "WebRTC 弱网")
            case .failed:
                self.started = false
                self.lastConnectedAt = nil
                self.onState?("warning", -7, "WebRTC ICE 失败")
            case .closed:
                self.started = false
                self.lastConnectedAt = nil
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