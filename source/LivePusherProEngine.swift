//
//  LivePusherProEngine.swift
//  LivePusherPro
//
//  采集与推流内核。
//  - 采集：我们自持 AVCaptureDevice 引用，自己控制对焦 / 曝光 / 变焦 / 补光 / 镜头切换
//  - 编码推流：HaishinKit（H.264 硬编 + RTMP 发送），关 B 帧、GOP 2s，保证快直播可播且不触发视频转码
//  - 双协议：startPush 按地址前缀路由（rtmp:// → HaishinKit，webrtc:// → WHIP，第二期接入）
//

import Foundation
import AVFoundation
import UIKit
import VideoToolbox
import HaishinKit

/// 推流协议。RTMP 走 HaishinKit（H.264 硬编 + RTMP 发送），
/// WebRTC 走 WHIP（标准协议，第二期接入）。
public enum LPPPushProtocol: String {
    case rtmp
    case webrtc

    /// 只认前缀，不做业务判断。http(s) 一律按 RTMP 处理（腾讯云 OBS 服务器地址就是 https）。
    static func detect(from url: String) -> LPPPushProtocol {
        url.lowercased().hasPrefix("webrtc://") ? .webrtc : .rtmp
    }
}

/// Native encoder tiers used by both named presets and adaptive bitrate logic.
public enum LPPQuality: String {
    case smooth = "s720p"
    case smooth30 = "s720p30"
    case high = "s1080p24"
    case superHD = "s1080p30"
    case detail = "s1080p30h"
    case action60 = "s1080p60"
    case uhd4k = "s4k30"

    var spec: (width: Int, height: Int, fps: Int, bitrate: Int) {
        switch self {
        case .smooth: return (720, 1280, 24, 1500)
        case .smooth30: return (720, 1280, 30, 2500)
        case .high: return (1080, 1920, 24, 3000)
        case .superHD: return (1080, 1920, 30, 5000)
        case .detail: return (1080, 1920, 30, 8000)
        case .action60: return (1080, 1920, 60, 8000)
        case .uhd4k: return (2160, 3840, 30, 16000)
        }
    }

    var lower: LPPQuality? {
        switch self {
        case .smooth: return nil
        case .smooth30: return .smooth
        case .high: return .smooth30
        case .superHD: return .high
        case .detail: return .superHD
        case .action60: return .detail
        case .uhd4k: return .action60
        }
    }

    var higher: LPPQuality? {
        switch self {
        case .smooth: return .smooth30
        case .smooth30: return .high
        case .high: return .superHD
        case .superHD: return .detail
        case .detail: return .action60
        case .action60: return .uhd4k
        case .uhd4k: return nil
        }
    }

    var label: String {
        switch self {
        case .smooth: return "720p24 省流"
        case .smooth30: return "720p30 流畅"
        case .high: return "1080p24 高清"
        case .superHD: return "1080p30 超清"
        case .detail: return "1080p30 高码率"
        case .action60: return "1080p60 高帧"
        case .uhd4k: return "4K30"
        }
    }
}

@objc(LPPEngine)
@objcMembers
public class LPPEngine: NSObject {

    public static let shared = LPPEngine()

    /// 状态变化通知，LivePusherProModule 收到后通过 fireGlobalEvent 抛给 JS
    public static let stateNotification = Notification.Name("LPPEngineState")
    public static let statsNotification = Notification.Name("LPPEngineStats")

    // MARK: - 内部状态

    private var connection: RTMPConnection?
    private var stream: RTMPStream?
    private var previewView: LPPPreviewView?
    private var previewContainer: UIView?
    /// Page native host view carrying the preview layer (for periodic white-bg clearing)
    private var previewHost: UIView?
    /// Periodically clears nvue dynamically-rendered white backgrounds so they do not cover the camera layer
    private var clearBgTimer: Timer?
    /// 每次启停清白底定时器都 +1，用来作废上一轮遗留的 3 秒延时块
    private var clearBgGeneration = 0
    /// 页面被 nvue 重建后重新挂预览层要用
    @nonobjc private var previewRect: (frame: CGRect?, radius: CGFloat)?
    private var previewOnTop = false
    /// startPreview 的回调等首帧真正画出来再发，避免 JS 提前把页面设透明导致白屏/界面重叠
    @nonobjc private var previewCompletion: (([String: Any]) -> Void)?
    private var previewCompletionDone = false
    /// 预览会话代数：stopAll / 新一轮 startPreview 会让它 +1，作废旧一轮遗留的延时检查块
    private var previewGeneration = 0

    /// 自建采集（原始帧送给美颜管线）
    private let capture = LPPCapture()
    /// 回到前台时自动拉起采集（切后台被系统停掉的那一次，只有这里能救回来）
    private var foregroundObserver: NSObjectProtocol?
    /// 美颜 + 预览渲染（Swift-only 类型，标记 @nonobjc 避免 @objcMembers 推断报错）
    @nonobjc private let pipeline = LPPBeautyPipeline()
    private var currentDevice: AVCaptureDevice?
    private var currentPosition: AVCaptureDevice.Position = .back
    private var pushURL: String = ""
    private var publishedName: String = ""
    /// 当前推流协议。RTMP 走 HaishinKit，WebRTC 走 WHIP（第二期接入）
    /// Swift-only 枚举，@objcMembers 会尝试桥接 → 必须 @nonobjc（同 desiredQuality 那个坑）
    @nonobjc private var currentProtocol: LPPPushProtocol = .rtmp

    private var videoWidth: Int = 1080
    private var videoHeight: Int = 1920
    private var fps: Int = 30
    private var bitrateKbps: Int = 8000
    private var currentFramePreset = "s1080p24"
    private var previewMirror = false
    private var streamMirror = false
    /// WebRTC 推流器。协议选 webrtc 时才有值；RTMP 分支永远为 nil。
    /// @nonobjc：类上挂了 @objcMembers，Swift 类类型桥接不到 ObjC，必须显式排除
    @nonobjc private var whip: LPPWHIPPublisher?

    private var focusLocked = false
    private var exposureTimer: Timer?
    /// 主播手动设过的曝光补偿。非 nil 时曝光保护定时器不再插手，
    /// 否则每 8 秒一次的过曝保护会把主播刚拖好的值改回去（表现为"曝光拖了没反应"）。
    private var manualExposureBias: Float?
    // Torch 与曝光保护会修改同一 AVCaptureDevice；统一排队，避免并发抢设备配置锁。
    private let cameraConfigQueue = DispatchQueue(label: "cc.livehub.lpp.camera-config")
    /// 推流用的图像格式描述（避免每帧重建）
    @nonobjc private var videoFormatDescription: CMVideoFormatDescription?

    // MARK: - 自检计数（白屏定位用）
    /// 采集回调到达帧数
    private var captureFrames = 0
    /// 美颜/像素处理后帧数
    private var processFrames = 0
    /// 成功送进编码器的帧数
    private var appendFrames = 0
    /// 像素处理失败次数
    private var processFail = 0
    /// CMSampleBuffer 组装失败次数
    private var sampleFail = 0
    /// 首帧尺寸 / 像素格式
    private var firstFrameInfo = ""
    /// 最近一次 CoreMedia 返回码
    private var lastCMStatus: Int32 = 0
    private var lastSBStatus: Int32 = 0

    // MARK: 清晰度档位

    /// 主播选的档位（目标）
    @nonobjc private var desiredQuality: LPPQuality = .high
    /// 当前实际在跑的档位（自动降档后会低于目标）
    @nonobjc private var activeQuality: LPPQuality = .high
    /// 是否允许网络差自动降档
    private var autoQuality = true
    private var lastQualityChange = Date.distantPast
    private var qualityTimer: Timer?
    /// 断流重连（只在非主动关播时启用）
    private var reconnectTimer: Timer?
    private var reconnectAttempts = 0
    /// 最近一次发起推流/重连的时间，健康检测留 8 秒握手宽限期
    private var pushStartedAt = Date.distantPast

    public private(set) var isPreviewing = false
    public private(set) var isPushing = false

    private override init() {
        super.init()
    }

    // MARK: - 预览

    /// 启动预览。options: width / height / fps / camera
    public func startPreview(_ options: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let w = options["width"] as? Int { self.videoWidth = w }
            if let h = options["height"] as? Int { self.videoHeight = h }
            if let f = options["fps"] as? Int { self.fps = f }
            if let cam = options["camera"] as? String {
                self.currentPosition = (cam == "front") ? .front : .back
            }
            if let b = options["bitrate"] as? Int { self.bitrateKbps = b }

            // 重复调用（封面上传后组件会连续 emit stopPreview/startPreview，或 JS 重入）：
            // 预览层还在就绝不能重建采集会话 / 重新 wireFrames，否则首帧判断失效、completion 永不回调，
            // JS 的 previewReady 会一直是 false，开播被门控卡住（表现就是开播卡到白屏）。
            if self.isPreviewing, self.previewView != nil {
                self.previewCompletion = completion
                self.previewCompletionDone = false
                if self.captureFrames > 0 {
                    // 画面本来就在，留一个绘制周期再回成功，保证 JS 设透明时原生画面已可见
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                        self?.firePreviewCompletion(["code": 0, "msg": "preview ready"])
                    }
                }
                // captureFrames == 0 说明首次启动还在等首帧，交给 wireFrames 里的首帧分支回调
                return
            }

            self.previewGeneration += 1
            let gen = self.previewGeneration
            // completion 挂起，等首帧真正进了预览层再回调；JS 侧在回调里才把页面设透明
            self.previewCompletion = completion
            self.previewCompletionDone = false

            do {
                // 相机权限：被拒的话 session 也能 startRunning，但一帧都不会来（表现就是预览白/黑 + 推流只有声音）
                let auth = AVCaptureDevice.authorizationStatus(for: .video)
                if auth == .denied || auth == .restricted {
                    self.firePreviewCompletion(["code": -5, "msg": "相机权限被拒绝：请到 设置 → 商家直播 → 相机 里打开"])
                    self.postState("error", -5, "相机权限被拒绝")
                    return
                }
                if auth == .notDetermined {
                    AVCaptureDevice.requestAccess(for: .video) { granted in
                        DispatchQueue.main.async {
                            if granted {
                                self.startPreview(options, completion: completion)
                            } else {
                                self.firePreviewCompletion(["code": -5, "msg": "相机权限被拒绝：请到 设置 → 商家直播 → 相机 里打开"])
                                self.postState("error", -5, "相机权限被拒绝")
                            }
                        }
                    }
                    return
                }
                // 麦克风权限：被拒绝时不会崩，但推流会全程无声，必须报出来
                let micAuth = AVCaptureDevice.authorizationStatus(for: .audio)
                if micAuth == .denied || micAuth == .restricted {
                    self.postState("warning", -7, "麦克风权限被拒绝：推流将没有声音")
                } else if micAuth == .notDetermined {
                    AVCaptureDevice.requestAccess(for: .audio) { granted in
                        guard !granted else { return }
                        DispatchQueue.main.async {
                            self.postState("warning", -7, "麦克风权限被拒绝：推流将没有声音")
                        }
                    }
                }
                try self.configureAudioSession()
                try self.buildStreamIfNeeded()
                try self.attachCamera(position: self.currentPosition)
                self.applyVideoSettings()
                let onTop = (options["onTop"] as? NSNumber)?.boolValue ?? false
                self.installPreviewView(rect: LPPEngine.rectFromOptions(options), onTop: onTop)
                self.wireFrames()
                // 采集会话事件：切后台/来电/被系统抢占会触发 interrupted，
                // 回前台或系统释放后触发 resumed。以前这条链路完全静默，主播根本不知道已经断流。
                self.capture.onSessionEvent = { [weak self] ev in
                    guard let self = self else { return }
                    NSLog("[LivePusherPro] 采集会话事件 %@", ev)
                    if ev == "resumed" {
                        self.postState("interruptionEnded", 0, "相机已恢复")
                    } else if ev == "runtimeError" {
                        self.postState("warning", -6, "相机异常，正在重启")
                    } else {
                        self.postState("interrupted", -4, "相机被打断（切后台/来电），画面已暂停")
                    }
                }
                if self.foregroundObserver == nil {
                    self.foregroundObserver = NotificationCenter.default.addObserver(
                        forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                        guard let self = self, self.isPreviewing else { return }
                        NSLog("[LivePusherPro] 回到前台，重启采集")
                        self.capture.start()
                        self.postState("interruptionEnded", 0, "回到前台，相机已重启")
                    }
                }
                self.capture.start()
                self.isPreviewing = true
                self.configureContinuousAutofocus()
                self.startExposureGuard()
                // 2.5 秒后回采一次采集器状态，直接把「跑没跑/输出口在不在/格式多大」抛给 JS
                self.capture.snapshot { [weak self] info in
                    guard let self = self, self.previewGeneration == gen else { return }
                    NSLog("[LivePusherPro] 采集器状态 %@", info)
                    self.postState("camera", 0, info)
                }
                // 3 秒还没有一帧视频，直接报出来（这次不再静默失败）。
                // 用 gen 作废旧一轮的检查：stopAll → startPreview 快速重启时，
                // 旧块若在新一轮刚启动、还没出帧时触发，会把新一轮 completion 误报成 -9，
                // JS 就不设透明 + previewReady 保持 false，开播被门控卡死。
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                    guard let self = self, self.previewGeneration == gen,
                          self.isPreviewing, self.captureFrames == 0 else { return }
                    self.capture.snapshot { [weak self] info in
                        guard let self = self, self.previewGeneration == gen else { return }
                        NSLog("[LivePusherPro] 3 秒无视频帧 %@", info)
                        self.postState("frames", -9, "3秒无视频帧 " + info)
                        // 没帧就别让 JS 把页面设透明，否则就是纯白屏；直接回调失败
                        self.firePreviewCompletion(["code": -9, "msg": "3秒无视频帧 " + info])
                    }
                }
                self.postState("previewing", 0, "")
            } catch {
                self.firePreviewCompletion(["code": -1, "msg": error.localizedDescription])
                self.postState("error", -1, error.localizedDescription)
            }
        }
    }

    // MARK: - 推流

    public func startPush(_ options: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            guard let url = options["url"] as? String, !url.isEmpty else {
                completion(["code": -1, "msg": "推流地址为空"])
                return
            }

            // 协议路由：显式传 protocol 优先，否则按地址前缀推断
            let requested = (options["protocol"] as? String)?.lowercased() ?? "auto"
            let byURL = LPPPushProtocol.detect(from: url)
            let proto: LPPPushProtocol
            switch requested {
            case "rtmp":   proto = .rtmp
            case "webrtc": proto = .webrtc
            default:       proto = byURL
            }
            // 显式协议和地址前缀打架，说明调用方拼错了，直接挡回去，别等连不上再猜
            if proto != byURL {
                let hint = proto == .rtmp
                    ? "协议选了 RTMP，但地址不是 rtmp:// 开头"
                    : "协议选了 WebRTC，但地址不是 webrtc:// 开头"
                completion(["code": -1, "msg": hint])
                return
            }
            self.currentProtocol = proto

            // WebRTC：走 WHIP。画面复用同一条采集 + Metal 美颜输出，
            // 音频交给 libwebrtc 自己采集处理，所以这里不走 buildStreamIfNeeded。
            if proto == .webrtc {
                self.cancelReconnect()
                self.reconnectAttempts = 0
                self.pushURL = url
                if let p = LPPWHIPPublisher.parse(url) { self.publishedName = p.stream }
                // 切协议时必须把 RTMP 那套彻底拆掉。
                // HaishinKit 的 AVCaptureSession 音频输入如果还开着，会和 libwebrtc 自己的
                // AudioDeviceModule 抢麦克风（iOS 同一时刻只允许一个会话在用），
                // 表现就是 webrtc 推上去没声音，或者两边都采不到。不能依赖调用方先 stopPush。
                if self.stream != nil || self.connection != nil {
                    self.stream?.delegate = nil
                    self.stream?.close()
                    self.connection?.close()
                    self.stream = nil
                    self.connection = nil
                }
                self.whip?.stop()
                let w = LPPWHIPPublisher()
                w.onState = { [weak self] kind, code, msg in
                    guard let self = self else { return }
                    // -7 是 WHIP 不可恢复的失败（鉴权失败 / ICE 失败 / SDP 被拒）。
                    // 不清掉 isPushing 的话，界面会一直显示「推流中」，健康检查还会每 5 秒刷一次警告。
                    // -8 是弱网，ICE 可能自己连回来，只上报不动状态。
                    if code == -7 {
                        self.isPushing = false
                    }
                    self.postState(kind, code, msg)
                }
                self.whip = w
                self.isPushing = true
                self.pushStartedAt = Date()
                // 与 RTMP 共用健康检测与升档定时器
                self.startQualityTimer()
                self.postState("connecting", 0, "")
                let spec = self.activeQuality.spec
                w.start(url: url,
                        width: spec.width,
                        height: spec.height,
                        fps: spec.fps,
                        bitrateKbps: spec.bitrate) { [weak self] result in
                    // 连 offer 都没建起来（地址格式错 / PeerConnection 创建失败）就退回未推流状态
                    let code = (result["code"] as? Int) ?? 0
                    if code != 0 { self?.isPushing = false }
                    completion(result)
                }
                return
            }

            guard let parsed = LPPEngine.parseRTMP(url) else {
                completion(["code": -1, "msg": "推流地址格式不对，需要 rtmp://"])
                return
            }
            do {
                self.cancelReconnect()
                self.reconnectAttempts = 0
                try self.buildStreamIfNeeded()
                guard let connection = self.connection, let stream = self.stream else {
                    completion(["code": -1, "msg": "推流器未初始化"])
                    return
                }
                self.pushURL = url
                self.publishedName = parsed.streamName

                connection.connect(parsed.connectURL)
                stream.publish(parsed.streamName)
                self.isPushing = true
                self.pushStartedAt = Date()
                // 定时器同时承担"自动升档"和"推流健康检测"，与 autoQuality 开关无关
                self.startQualityTimer()
                completion(["code": 0, "msg": "pushing"])
                self.postState("connecting", 0, "")
            } catch {
                completion(["code": -1, "msg": error.localizedDescription])
                // 推流建不起来但预览层还在：不能用 error，JS 会把页面恢复不透明并把 previewReady 置 false
                self.postState("warning", -1, error.localizedDescription)
            }
        }
    }

    public func stopPush() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.stopQualityTimer()
            self.cancelReconnect()
            self.reconnectAttempts = 0
            self.isPushing = false     // 先落标记，避免主动关播被当成弱网降档
            self.whip?.stop()
            self.whip = nil
            self.stream?.close()
            self.connection?.close()
            // close 过的连接不再复用，下次开播 / 自动重连时重建一套
            self.stream = nil
            self.connection = nil
            self.postState("disconnected", 0, "")
        }
    }

    public func stopAll() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.stopExposureGuard()
            self.stopQualityTimer()
            self.cancelReconnect()
            self.previewGeneration += 1   // 作废预览期间挂起的延时检查块
            self.previewCompletion = nil
            self.previewCompletionDone = true
            self.previewRect = nil
            self.reconnectAttempts = 0
            self.isPushing = false
            self.capture.onFrame = nil
            // Turn the physical torch off on the same serialized queue before stopping capture.
            self.cameraConfigQueue.sync {
                if let device = self.currentDevice, device.hasTorch {
                    do { try device.lockForConfiguration(); device.torchMode = .off; device.unlockForConfiguration() }
                    catch { NSLog("[LivePusherPro] 停止采集时关闭补光灯失败: %@", error.localizedDescription) }
                }
            }
            self.capture.stop()
            self.whip?.stop()
            self.whip = nil
            self.stream?.close()
            self.connection?.close()
            self.stream = nil
            self.connection = nil
            self.previewView?.removeFromSuperview()
            self.previewView = nil
            self.previewContainer?.removeFromSuperview()
            self.previewContainer = nil
            self.stopClearBgTimer()
            self.previewHost = nil
            self.isPushing = false
            self.isPreviewing = false
            self.focusLocked = false
            self.captureFrames = 0
            self.processFrames = 0
            self.appendFrames = 0
            self.processFail = 0
            self.sampleFail = 0
            self.firstFrameInfo = ""
            self.videoFormatDescription = nil
        }
    }

    // MARK: - 清晰度控制

    /// 切换清晰度档位。level: s720p / s720p30 / s1080p24 / s1080p30 等；auto: 是否允许网络差时自动降档
    public func setQuality(_ cfg: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if let raw = cfg["level"] as? String {
                let level: LPPQuality?
                switch raw {
                case "smooth": level = .smooth
                case "high": level = .high
                case "super": level = .superHD
                default: level = LPPQuality(rawValue: raw)
                }
                if let level = level {
                    self.desiredQuality = level
                    self.lastQualityChange = Date()
                    self.applyQuality(level)
                }
            }
            if let a = cfg["auto"] as? NSNumber {
                self.autoQuality = a.boolValue
            }
            // 健康检测不能跟着 autoQuality 一起停，maybeUpgrade 内部自己判断开关
            self.startQualityTimer()
            completion([
                "code": 0,
                "level": self.activeQuality.rawValue,
                "desired": self.desiredQuality.rawValue,
                "auto": self.autoQuality,
                "width": self.videoWidth,
                "height": self.videoHeight,
                "fps": self.fps,
                "bitrate": self.bitrateKbps
            ])
        }
    }

    /// Apply the selected native capture and encoder profile.
    public func setFramePreset(_ options: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        let name = options["preset"] as? String ?? "s1080p24"
        let tier: LPPQuality
        switch name {
        case "s720p": tier = .smooth
        case "s720p30": tier = .smooth30
        case "s1080p24", "lowLight": tier = .high
        case "s1080p30": tier = .superHD
        case "s1080p30h": tier = .detail
        case "s1080p60": tier = .action60
        case "s4k30": tier = .uhd4k
        default:
            DispatchQueue.main.async { completion(["code": -1, "msg": "未知画质档位", "preset": name]) }
            return
        }
        var profile = tier.spec
        if name == "lowLight" { profile = (1080, 1920, 24, 3500) }
        if let device = currentDevice {
            let targetShort = min(profile.width, profile.height)
            let supported = device.formats.contains { format in
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                let short = min(Int(dims.width), Int(dims.height))
                return short == targetShort && format.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(profile.fps) && $0.minFrameRate <= Double(profile.fps) }
            }
            guard supported else {
                DispatchQueue.main.async { completion(["code": -2, "msg": "当前摄像头不支持该分辨率/帧率，请选择较低档位", "preset": name, "supported": false]) }
                return
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.currentFramePreset = name
            self.videoWidth = profile.width; self.videoHeight = profile.height
            self.fps = profile.fps; self.bitrateKbps = profile.bitrate
            self.activeQuality = tier; self.desiredQuality = tier
            if let value = options["auto"] as? NSNumber { self.autoQuality = value.boolValue }
            // webrtc 的编码参数不走 videoSettings（那是 HaishinKit 的），
            // 必须单独推给 libwebrtc，否则切清晰度只改 UI 上的数字，编码还是开播那一套
            if self.currentProtocol == .webrtc {
                self.whip?.updateEncoding(width: profile.width, height: profile.height,
                                          fps: profile.fps, bitrateKbps: profile.bitrate)
            } else {
                self.applyVideoSettings()
            }
            self.startQualityTimer()
            self.cameraConfigQueue.async { [weak self] in
                guard let self = self else { return }
                if let device = self.currentDevice {
                    do { try device.lockForConfiguration(); self.applyBestFormat(device); device.unlockForConfiguration() }
                    catch { NSLog("[LivePusherPro] 画质档位采集格式调整失败: %@", error.localizedDescription) }
                }
                let actual = ["code": 0, "preset": name, "width": self.videoWidth, "height": self.videoHeight,
                             "fps": self.fps, "bitrate": self.bitrateKbps, "auto": self.autoQuality] as [String: Any]
                DispatchQueue.main.async { completion(actual) }
            }
        }
    }

    /// 套用某个档位的分辨率 / 帧率 / 码率，并同步重选采集格式
    private func applyQuality(_ quality: LPPQuality) {
        let spec = quality.spec
        videoWidth = spec.width
        videoHeight = spec.height
        fps = spec.fps
        bitrateKbps = spec.bitrate
        activeQuality = quality
        if currentProtocol == .webrtc {
            // WebRTC 的编码参数不在 applyVideoSettings 里（那套设的是 HaishinKit 的 videoSettings），
            // 必须显式推给 videoSource / encoding，否则升降档只改了 UI 上的档位数字，
            // 实际分辨率码率还是开播那一次的值，主播看到的档位和观众看到的画质对不上。
            whip?.updateEncoding(width: spec.width, height: spec.height, fps: spec.fps, bitrateKbps: spec.bitrate)
        } else {
            applyVideoSettings()
        }
        if let device = currentDevice {
            cameraConfigQueue.async { [weak self, weak device] in
                guard let self = self, let device = device else { return }
                do { try device.lockForConfiguration(); self.applyBestFormat(device); device.unlockForConfiguration() }
                catch { NSLog("[LivePusherPro] 自适应画质格式调整失败: %@", error.localizedDescription) }
            }
        }
    }

    /// 上行拥塞 → 降一档（15 秒冷却，避免抖动）
    private func handleCongestion() {
        guard autoQuality else { return }
        let now = Date()
        guard now.timeIntervalSince(lastQualityChange) > 15 else { return }
        guard let lower = activeQuality.lower else { return }
        lastQualityChange = now
        applyQuality(lower)
        NSLog("[LivePusherPro] 上行拥塞，自动降到 %@ %dkbps", lower.label, bitrateKbps)
        postState("quality", 0, "\(lower.rawValue)|\(bitrateKbps)")
    }

    /// 稳定 60 秒后往回升一档，最多回到主播选的档位
    private func maybeUpgrade() {
        guard autoQuality else { return }
        guard activeQuality != desiredQuality else { return }
        guard Date().timeIntervalSince(lastQualityChange) > 60 else { return }
        guard let higher = activeQuality.higher else { return }
        var allowed = higher
        if qualityRank(allowed) > qualityRank(desiredQuality) { allowed = desiredQuality }
        guard allowed != activeQuality else { return }
        lastQualityChange = Date()
        applyQuality(allowed)
        NSLog("[LivePusherPro] 网络恢复，升到 %@ %dkbps", allowed.label, bitrateKbps)
        postState("quality", 0, "\(allowed.rawValue)|\(bitrateKbps)")
    }

    private func qualityRank(_ quality: LPPQuality) -> Int {
        switch quality {
        case .smooth: return 0
        case .smooth30: return 1
        case .high: return 2
        case .superHD: return 3
        case .detail: return 4
        case .action60: return 5
        case .uhd4k: return 6
        }
    }

    private func startQualityTimer() {
        qualityTimer?.invalidate()
        // 5 秒一次：顺便检查推流是否还活着（HaishinKit 断线时不一定回调 .closed）
        qualityTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.tickHealth()
        }
    }

    private func tickHealth() {
        maybeUpgrade()
        guard isPushing, reconnectTimer == nil else { return }
        // 握手期间 connected=false 属正常，给 8 秒宽限
        guard Date().timeIntervalSince(pushStartedAt) > 8 else { return }

        // WebRTC 分支没有 RTMPConnection / RTMPStream，直接沿用下面的判断会
        // 在开播 8 秒后必然误判断流。这里只看 WHIP 自己的连接状态，
        // 断线由 libwebrtc 内部 ICE 重连处理，不套用 RTMP 那套重连流程。
        if currentProtocol == .webrtc {
            // 用 -8 而不是 -7：-7 在本工程里已经被定义成「不可恢复、要清 isPushing」，
            // 而这里只是这一轮健康检查没看到连接，ICE 完全可能下一轮自己回来。
            // isConnected 内部有 12 秒时间窗，短暂抖动不会走到这条。
            if let w = whip, !w.isConnected {
                postState("warning", -8, "WebRTC 未连接")
            }
            return
        }

        let connected = connection?.connected ?? false
        var publishing = false
        if let state = stream?.readyState {
            switch state {
            case .publish: publishing = true
            case .publishing: publishing = true
            default: break
            }
        }
        guard connected, publishing else {
            NSLog("[LivePusherPro] 健康检测发现断流 connected=%@ publishing=%@，触发重连",
                  connected ? "1" : "0", publishing ? "1" : "0")
            postState("disconnected", 0, "健康检测发现断流")
            // 这里不降档：改 videoSize 会 invalidateSession 重建编码器，
            // 与重连的整套流重建叠加，反而让画面卡住；降档只交给真实拥塞回调
            scheduleReconnect()
            return
        }
    }

    private func stopQualityTimer() {
        qualityTimer?.invalidate()
        qualityTimer = nil
    }

    // MARK: - 相机控制

    public func switchCamera(_ completion: @escaping ([String: Any]) -> Void) {
        cameraConfigQueue.async { [weak self] in
            guard let self = self else { return }
            let target: AVCaptureDevice.Position = self.currentPosition == .back ? .front : .back
            do {
                if let old = self.currentDevice, old.hasTorch, old.torchMode != .off {
                    try old.lockForConfiguration(); old.torchMode = .off; old.unlockForConfiguration()
                }
                try self.attachCamera(position: target)
                self.currentPosition = target; self.focusLocked = false
                self.configureContinuousAutofocus()
                DispatchQueue.main.async { completion(["code": 0, "msg": target == .front ? "front" : "back"]) }
            } catch { DispatchQueue.main.async { completion(["code": -1, "msg": error.localizedDescription]) } }
        }
    }

    public func setZoom(_ factor: CGFloat, completion: @escaping ([String: Any]) -> Void) {
        cameraConfigQueue.async { [weak self] in
            guard let self = self, let device = self.currentDevice else { DispatchQueue.main.async { completion(["code": -1, "msg": "设备未就绪"]) }; return }
            let range = self.zoomRange(for: device); let clamped = min(max(factor, range.min), range.max)
            // factor 是相对主摄的倍率，落到设备上要乘回基准（虚拟多摄约 2.0）
            let base = self.baseZoom(for: device)
            let raw = min(max(base * clamped, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
            let current = device.videoZoomFactor
            // 捏合时每秒会来几十次 setZoom，每次都 lockForConfiguration 会顶住采集管线，
            // 画面就追不上手指。这里先排掉两种情况，剩下的才真的去锁设备：
            // 一、目标值和当前值几乎一样
            if abs(raw - current) < 0.004 {
                DispatchQueue.main.async { completion(["code": 0, "zoom": Double(current / base)]) }
                return
            }
            // 二、在镜头切换点附近的小幅抖动。虚拟多摄跨过切换点要切物理镜头，
            //    手指停在 1x 上微微动就会来回切，主观感受就是画面一顿一顿。
            //    低于 8% 基准的跨段变化直接吃掉。
            let crossBoundary = (current < base) != (raw < base)
            if crossBoundary && abs(raw - current) < base * 0.08 {
                DispatchQueue.main.async { completion(["code": 0, "zoom": Double(current / base)]) }
                return
            }
            do { try device.lockForConfiguration(); defer { device.unlockForConfiguration() }
                device.videoZoomFactor = raw
                // 回读设备实际落地的值再回报：写进去的 raw 还可能被当前 format 再钳一次，
                // 直接回报请求值会让前端显示一个画面到不了的数。
                let actual = device.videoZoomFactor
                DispatchQueue.main.async { completion(["code": 0, "zoom": Double(actual / base)]) }
            } catch { DispatchQueue.main.async { completion(["code": -1, "msg": "变焦失败：\(error.localizedDescription)"]) } }
        }
    }

    public func getZoomRange(_ completion: @escaping ([String: Any]) -> Void) {
        cameraConfigQueue.async { [weak self] in
            guard let self = self, let device = self.currentDevice else { DispatchQueue.main.async { completion(["code": -1]) }; return }
            let r = self.zoomRange(for: device)
            let base = self.baseZoom(for: device)
            var d: [String: Any] = ["code": 0,
                                    "min": Double(r.min),
                                    "max": Double(r.max),
                                    "optical": Double(r.optical),
                                    "factor": Double(device.videoZoomFactor / base)]
            // upscale：传感器上采样门槛（同样换算成对外倍率）。过了这个点就是纯数码，
            // 画质开始发软；optical 是"最后一个镜头切换点"，两者都回给前端做提示。
            // 注意这个门槛挂在 activeFormat 上，不是 AVCaptureDevice 本身。
            let upscale = device.activeFormat.videoZoomFactorUpscaleThreshold / base
            d["upscale"] = Double(max(1.0, min(upscale, r.max)))
            // 诊断：真实机型镜头组合与最大可达倍率，现场一眼能看出有没有真切到长焦
            d["deviceType"] = device.deviceType.rawValue
            d["maxRaw"] = Double(device.maxAvailableVideoZoomFactor / base)
            DispatchQueue.main.async { completion(d) }
        }
    }

    /// 点击对焦，x / y 为 0~1 归一化坐标
    public func tapFocus(x: CGFloat, y: CGFloat, completion: @escaping ([String: Any]) -> Void) {
        cameraConfigQueue.async { [weak self] in
            guard let self = self, let device = self.currentDevice else { DispatchQueue.main.async { completion(["code": -1, "msg": "设备未就绪"]) }; return }
            do { try device.lockForConfiguration(); defer { device.unlockForConfiguration() }
                if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = CGPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1)); device.focusMode = .autoFocus }
                if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = device.focusPointOfInterest; device.exposureMode = .autoExpose }
                self.focusLocked = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.configureContinuousAutofocus() }
                DispatchQueue.main.async { completion(["code": 0]) }
            } catch { DispatchQueue.main.async { completion(["code": -1, "msg": error.localizedDescription]) } }
        }
    }

    public func resetContinuousFocus() {
        focusLocked = false
        configureContinuousAutofocus()
    }

    public func setExposureBias(_ bias: Float, completion: @escaping ([String: Any]) -> Void) {
        cameraConfigQueue.async { [weak self] in
            guard let device = self?.currentDevice else { DispatchQueue.main.async { completion(["code": -1, "msg": "设备未就绪"]) }; return }
            do { try device.lockForConfiguration(); defer { device.unlockForConfiguration() }
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                let value = min(max(bias, device.minExposureTargetBias), device.maxExposureTargetBias)
                device.setExposureTargetBias(value, completionHandler: nil)
                // 拖回 0 视为交还自动曝光，恢复过曝保护；否则记住手动值，让保护别再覆盖
                self?.manualExposureBias = abs(value) < 0.05 ? nil : value
                DispatchQueue.main.async { completion(["code": 0, "bias": Double(value)]) }
            } catch { DispatchQueue.main.async { completion(["code": -1, "msg": error.localizedDescription]) } }
        }
    }

    public func setTorch(_ on: Bool, completion: @escaping ([String: Any]) -> Void) {
        cameraConfigQueue.async { [weak self] in
            guard let self = self, let device = self.currentDevice else {
                DispatchQueue.main.async { completion(["code": -1, "msg": "相机设备未就绪"]) }
                return
            }
            guard device.hasTorch else {
                DispatchQueue.main.async { completion(["code": -2, "msg": "当前摄像头不支持补光灯"]) }
                return
            }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                if on {
                    guard device.isTorchModeSupported(.on) else {
                        DispatchQueue.main.async { completion(["code": -3, "msg": "当前设备不支持常亮补光"]) }
                        return
                    }
                    try device.setTorchModeOn(level: 0.55)
                } else {
                    device.torchMode = .off
                }
                NSLog("[LivePusherPro] 补光灯设置成功 on=%@", on ? "1" : "0")
                DispatchQueue.main.async { completion(["code": 0, "on": on]) }
            } catch {
                NSLog("[LivePusherPro] 补光灯设置失败: %@", error.localizedDescription)
                DispatchQueue.main.async { completion(["code": -4, "msg": error.localizedDescription]) }
            }
        }
    }

    /// Vue controls the selfie preview and audience stream mirror independently.
    public func setMirror(_ options: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        let preview = (options["preview"] as? NSNumber)?.boolValue ?? false
        let stream = (options["stream"] as? NSNumber)?.boolValue ?? false
        previewMirror = preview; streamMirror = stream
        pipeline.update(["mirror": stream])
        previewView?.setMirrored(preview != stream)
        DispatchQueue.main.async { completion(["code": 0, "preview": preview, "stream": stream]) }
    }

    public func setMuted(_ muted: Bool) {
        // WebRTC 分支：只关本地音频 track，采集/编码不中断，取消静音瞬时恢复
        whip?.setMuted(muted)
        // RTMP 分支沿用原来的 detach / attach（stream 为 nil 时是空操作）
        if muted {
            stream?.attachAudio(nil)
        } else {
            stream?.attachAudio(AVCaptureDevice.default(for: .audio))
        }
    }

    public func setVideoConfig(_ cfg: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        cameraConfigQueue.async { [weak self] in
            guard let self = self else { return }
            if let w = cfg["width"] as? Int { self.videoWidth = w }
            if let h = cfg["height"] as? Int { self.videoHeight = h }
            if let f = cfg["fps"] as? Int { self.fps = f }
            if let b = cfg["bitrate"] as? Int { self.bitrateKbps = b }
            // 同上：webrtc 下改分辨率/码率必须显式同步给 libwebrtc
            if self.currentProtocol == .webrtc {
                self.whip?.updateEncoding(width: self.videoWidth, height: self.videoHeight,
                                          fps: self.fps, bitrateKbps: self.bitrateKbps)
            } else {
                self.applyVideoSettings()
            }
            if let device = self.currentDevice {
                do { try device.lockForConfiguration(); self.applyBestFormat(device); device.unlockForConfiguration() }
                catch { NSLog("[LivePusherPro] 画质格式调整失败: %@", error.localizedDescription) }
            }
            DispatchQueue.main.async { completion(["code": 0, "width": self.videoWidth, "height": self.videoHeight, "fps": self.fps, "bitrate": self.bitrateKbps]) }
        }
    }

    public func status() -> [String: Any] {
        var d: [String: Any] = [
            "previewing": isPreviewing,
            "pushing": isPushing,
            "width": videoWidth,
            "height": videoHeight,
            "fps": fps,
            "bitrate": bitrateKbps,
            "camera": currentPosition == .front ? "front" : "back",
            "framePreset": currentFramePreset,
            "previewMirror": previewMirror,
            "streamMirror": streamMirror,
            "protocol": currentProtocol.rawValue
        ]
        if let device = currentDevice { d["zoom"] = Double(device.videoZoomFactor / baseZoom(for: device)) }
        d["beauty"] = pipeline.settings()
        // 美颜自检：kernelReady=false 说明 metallib 没进包，美颜根本没在跑
        d["beautyDiag"] = pipeline.diagnostics()
        d["quality"] = [
            "level": activeQuality.rawValue,
            "desired": desiredQuality.rawValue,
            "auto": autoQuality,
            "bitrate": bitrateKbps
        ]
        d["diag"] = [
            "capture": captureFrames,
            "process": processFrames,
            "push": appendFrames,
            // JS 侧帧自检读的是 dd.append，两个 key 都给，避免诊断恒显示 push=0 被误判成没进编码器
            "append": appendFrames,
            "processFail": processFail,
            "sampleFail": sampleFail,
            "cm": Int(lastCMStatus),
            "sb": Int(lastSBStatus),
            "first": firstFrameInfo
        ]
        return d
    }

    // MARK: - 内部实现

    private func buildStreamIfNeeded() throws {
        if stream != nil { return }
        let conn = RTMPConnection()
        let s = RTMPStream(connection: conn)
        s.delegate = self
        connection = conn
        stream = s
        // 新建的流必须重新挂音频输入、重新套编码参数。
        // 覆盖两种场景：startPush 早于 startPreview；stopPush / 自动重连后重建。
        try? configureAudioSession()
        // RNNoise 实时降噪。钩子必须在 attachAudio 之前设：
        // 处理器是在挂麦克风、创建采集回调那一刻被读走的，晚一步就绑不上。
        // .videoChat 的系统 ANS 压得住空调风扇，压不住旁边手机的射频脉冲，
        // 这一层是专门补那个缺口的。
        s.audioSampleBufferProcessor = { sampleBuffer in
            // ObjC 侧签名是 - (BOOL)processSampleBuffer:(CMSampleBufferRef)，
            // Swift 导入后是 processSampleBuffer(_:)；返回值表示这一帧是否真的被处理过
            // （非 48k/float32 的机型会原样放过并返回 NO），这里不需要它，直接丢弃。
            _ = LPPNoiseSuppressor.shared().processSampleBuffer(sampleBuffer)
            return sampleBuffer
        }
        s.attachAudio(AVCaptureDevice.default(for: .audio))
        applyVideoSettings()
    }

    // MARK: - 断流重连

    /// RTMP 被服务器/网络断开后按退避间隔重连，最多 8 次；主动 stopPush 会取消
    private func scheduleReconnect() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.isPushing, !self.pushURL.isEmpty else { return }
            guard self.reconnectTimer == nil else { return }
            self.reconnectAttempts += 1
            guard self.reconnectAttempts <= 8 else {
                self.postState("warning", -6, "推流重连 8 次仍失败，已停止重试")
                return
            }
            let delay = min(Double(self.reconnectAttempts) * 2.0, 10.0)
            self.reconnectTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                guard let self = self else { return }
                self.reconnectTimer = nil
                self.reconnect()
            }
            self.postState("reconnecting", 0, "第 \(self.reconnectAttempts) 次重连，\(Int(delay)) 秒后")
        }
    }

    private func reconnect() {
        guard isPushing, !pushURL.isEmpty else { return }
        // WebRTC 有自己的 ICE 重连，不走这条 RTMP 重建路径
        guard currentProtocol == .rtmp else { return }
        guard let parsed = LPPEngine.parseRTMP(pushURL) else { return }
        // 不复用 close 过的 RTMPConnection / RTMPStream，直接重建一套
        stream?.delegate = nil
        stream?.close()
        connection?.close()
        stream = nil
        connection = nil
        do {
            try buildStreamIfNeeded()
            guard let conn = connection, let s = stream else { return }
            conn.connect(parsed.connectURL)
            s.publish(publishedName.isEmpty ? parsed.streamName : publishedName)
            self.pushStartedAt = Date()
            NSLog("[LivePusherPro] 触发第 %d 次重连", reconnectAttempts)
        } catch {
            postState("warning", -6, "推流器重建失败：\(error.localizedDescription)")
            scheduleReconnect()
        }
    }

    private func cancelReconnect() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
    }

    private func applyVideoSettings() {
        guard let stream = stream else { return }

        // HaishinKit 1.9.x：设置项是结构体，码率单位是 bit/s
        var video = VideoCodecSettings()
        video.videoSize = CGSize(width: CGFloat(videoWidth), height: CGFloat(videoHeight))
        video.bitRate = bitrateKbps * 1000
        // 必须用 VideoToolbox 的常量：HaishinKit 会把它原样塞进
        // kVTCompressionPropertyKey_ProfileLevel，自造字符串会被 VT 拒绝导致硬编失败
        video.profileLevel = kVTProfileLevel_H264_Main_AutoLevel as String
        video.maxKeyFrameIntervalDuration = 2   // GOP 2s，快直播建议值
        video.allowFrameReordering = false      // 关 B 帧，避免腾讯云去 B 帧转码费
        video.isHardwareEncoderEnabled = true
        stream.videoSettings = video

        var audio = AudioCodecSettings()
        audio.bitRate = 128 * 1000
        stream.audioSettings = audio
    }

    private func attachCamera(position: AVCaptureDevice.Position) throws {
        guard let device = LPPEngine.pickDevice(position: position) else {
            throw NSError(domain: "LPP", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "找不到可用摄像头"])
        }
        currentDevice = device
        try device.lockForConfiguration()
        applyBestFormat(device)
        // 虚拟多摄（DualWide / Triple / Dual）默认按"自动切镜头"工作，但这套自动切换
        // 一旦碰上锁帧率、格式受限、防抖组合等情况就会被系统静默关掉，退回单镜头 +
        // 纯数码裁切：主播拉 2x、3x 看到的全是糊的，主观上就是"只有数码放大"。
        // iOS 15 起可以显式声明允许跨镜头切换，这里补上（deploymentTarget 已是 15.0）。
        if device.deviceType == .builtInDualWideCamera
            || device.deviceType == .builtInTripleCamera
            || device.deviceType == .builtInDualCamera {
            device.setPrimaryConstituentDeviceSwitchingBehavior(.auto,
                                                               restrictedSwitchingBehaviorConditions: [])
        }
        // 开播默认落到主摄（1x）。虚拟多摄的 videoZoomFactor=1.0 是超广角，
        // 不在这儿推上来，画面就会一直偏广、边缘拉伸。
        let base = baseZoom(for: device)
        device.videoZoomFactor = min(max(base, device.minAvailableVideoZoomFactor), device.maxAvailableVideoZoomFactor)
        device.unlockForConfiguration()
        // 绑定到自建采集器（不用 HaishinKit 的 attachCamera，否则插不进美颜）
        try capture.attach(device: device)
    }

    /// 选采集格式：跟随目标输出尺寸，短边不超过目标（竖屏 1080x1920 就取短边 1080），
    /// 并保证帧率够用。绝不主动爬到 4K —— 4K 逐帧美颜会烫手、掉帧。
    private func applyBestFormat(_ device: AVCaptureDevice) {
        let targetShort = min(videoWidth, videoHeight)
        var best: AVCaptureDevice.Format?
        var bestScore = Int.max
        var fallback: AVCaptureDevice.Format?
        var fallbackScore = Int.min

        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let short = min(Int(dims.width), Int(dims.height))
            let maxFPS = format.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
            if short <= targetShort {
                let score = short * 1000 + Int(maxFPS)
                if score > fallbackScore { fallbackScore = score; fallback = format }
            }
            guard short == targetShort, short >= 720 else { continue }
            guard format.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= Double(fps) && $0.maxFrameRate >= Double(fps) }) else { continue }
            let score = Int(abs(maxFPS - Double(fps)) * 10)
            if score < bestScore { bestScore = score; best = format }
        }

        guard let chosen = best ?? fallback else { return }
        device.activeFormat = chosen
        let ranges = chosen.videoSupportedFrameRateRanges
        let matching = ranges.first { $0.minFrameRate <= Double(fps) && $0.maxFrameRate >= Double(fps) }
        let usableRange = matching ?? ranges.max(by: { $0.maxFrameRate < $1.maxFrameRate })
        let actualFPS: Double
        if let range = usableRange { actualFPS = max(range.minFrameRate, min(Double(fps), range.maxFrameRate)) }
        else { actualFPS = 30 }
        if actualFPS < Double(fps) {
            NSLog("[LivePusherPro] 请求帧率 %d，当前传感器格式上限 %.0f fps", fps, actualFPS)
        }
        fps = max(1, Int(actualFPS.rounded(.down)))
        let duration = CMTime(value: 1, timescale: CMTimeScale(fps))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
    }

    private func configureContinuousAutofocus() {
        cameraConfigQueue.async { [weak self] in
            guard let device = self?.currentDevice else { return }
            do {
                try device.lockForConfiguration(); defer { device.unlockForConfiguration() }
                if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
                if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                // 点按对焦会把曝光模式切回 autoExpose 并清掉补偿，这里把主播手动设过的值补回去
                if let bias = self?.manualExposureBias { device.setExposureTargetBias(bias, completionHandler: nil) }
            } catch { NSLog("[LivePusherPro] 连续对焦设置失败: %@", error.localizedDescription) }
        }
    }

    /// 只在明显过曝时轻微压暗，避免每 3 秒抢一次设备锁
    private func startExposureGuard() {
        stopExposureGuard()
        exposureTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.cameraConfigQueue.async { [weak self] in
                guard let self = self, let device = self.currentDevice else { return }
                // 主播手动调过曝光就完全交给主播，保护逻辑不再改写入参
                guard self.manualExposureBias == nil else { return }
                guard device.exposureMode == .continuousAutoExposure else { return }
                do {
                    try device.lockForConfiguration()
                    defer { device.unlockForConfiguration() }
                    if device.exposureTargetOffset > 1.0 {
                        let target = max(device.exposureTargetOffset * -0.3, -0.6)
                        device.setExposureTargetBias(Float(target), completionHandler: nil)
                    }
                } catch {
                    NSLog("[LivePusherPro] 曝光保护设置失败: %@", error.localizedDescription)
                }
            }
        }
    }

    private func stopExposureGuard() {
        exposureTimer?.invalidate()
        exposureTimer = nil
    }

    /// 预览层铺在页面原生视图的最底层：相机先画，nvue 的按钮/文字再盖在上面；
    /// rect 由 JS 用 boundingClientRect 量出来传进来，保证画面正好落在 nvue 那块占位区域。
    /// onTop=true 时直接挂到 window 最上层（纯排查用，UI 会被盖住）。
    private func installPreviewView(rect: (frame: CGRect?, radius: CGFloat), onTop: Bool) {
        previewRect = rect
        previewOnTop = onTop
        if previewView != nil {
            // 还在窗口层级里就别重复安装（重复装会重绑采集 + 重建编码器，开播瞬间掉帧）
            if let c = previewContainer, c.window != nil { return }
            // 宿主页面被 nvue 重建、容器已脱离：清掉旧的重新挂，否则预览层消失就是白屏
            previewView?.removeFromSuperview()
            previewView = nil
            previewContainer?.removeFromSuperview()
            previewContainer = nil
            stopClearBgTimer()
            previewHost = nil
        }
        let container = UIView(frame: UIScreen.main.bounds)
        container.backgroundColor = .black
        container.isUserInteractionEnabled = false

        let requestedFrame = rect.frame
        let view = LPPPreviewView(frame: requestedFrame ?? container.bounds, device: nil)
        view.setMirrored(previewMirror != streamMirror)
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        if rect.radius > 0 {
            view.layer.cornerRadius = rect.radius
            view.layer.masksToBounds = true
        }
        container.addSubview(view)

        let window = UIApplication.shared.keyWindow
            ?? UIApplication.shared.windows.first(where: { $0.isKeyWindow })
            ?? UIApplication.shared.windows.first

        if let win = window {
            if onTop {
                container.frame = win.bounds
                win.addSubview(container)
                NSLog("[LivePusherPro] 预览层挂到 window 顶层")
            } else if let host = LPPEngine.findPageHostView(win) {
                container.frame = host.bounds
                // JS boundingClientRect 坐标相对当前页面窗口；预览容器却挂在原生 host 上。
                // 直接把页面坐标赋给 host 子视图，在 host 有安全区/导航栏偏移时会错位，
                // 表现为预览有采集帧但用户看到白底。先从 window 坐标转换到 host 坐标。
                if let pageFrame = requestedFrame {
                    let frameInHost = host.convert(pageFrame, from: win)
                    view.frame = frameInHost
                    NSLog("[LivePusherPro] 预览坐标 window=%@ host=%@ converted=%@",
                          LPPEngine.rectString(pageFrame), LPPEngine.rectString(host.bounds),
                          LPPEngine.rectString(frameInHost))
                }
                host.insertSubview(container, at: 0)
                // 页面容器若是白色不透明底，会把下面的相机整块盖住 → 沿途全部清成透明
                var node: UIView? = host
                var depth = 0
                while let v = node, depth < 8 {
                    // 只清白底容器，别把宿主的彩色/透明容器也一并改成透明
                    if LPPEngine.isNearWhiteBackground(v.backgroundColor) {
                        v.backgroundColor = .clear
                        v.isOpaque = false
                    }
                    node = v.superview
                    depth += 1
                }
                // nvue 页面的白色底其实在挂载点的“子视图”里（Weex 根视图），清祖先没用，
                // 这里把挂载点下面所有“白色不透明”的视图递归清成透明，画面才露得出来。
                var cleared: [String] = []
                LPPEngine.clearWhiteBackgrounds(host, skip: container, hostSize: host.bounds.size,
                                               depth: 0, out: &cleared)
                self.previewHost = host
                self.startClearBgTimer()
                NSLog("[LivePusherPro] 预览层挂到 %@ frame=%@ 清白底 %d 个 %@",
                      NSStringFromClass(type(of: host)), LPPEngine.rectString(view.frame), cleared.count, cleared.prefix(5).joined(separator: ","))
                self.postState("preview", 0,
                               "host=" + NSStringFromClass(type(of: host)) + " cleared=" + String(cleared.count)
                               + " " + cleared.prefix(4).joined(separator: ","))
                NSLog("[LivePusherPro] 预览层挂到 %@", NSStringFromClass(type(of: host)))
            } else if let root = win.rootViewController?.view {
                container.frame = root.bounds
                root.insertSubview(container, at: 0)
                NSLog("[LivePusherPro] 预览层退化为 rootViewController 底层")
            } else {
                win.addSubview(container)
            }
        }

        previewView = view
        previewContainer = container
    }

    /// 找到承载当前页面的原生视图：优先 uni-app 的 UniNView / 页面根视图，退回最上层 VC 的 view。
    /// 相机层必须垫在页面背景之上、nvue 内容之下，否则要么白屏、要么按钮被挡。
    /// nvue renders white background views asynchronously and dynamically, covering the camera layer below.
    /// Periodically clear white backgrounds under the host view and keep the preview container at the bottom.
    /// High frequency for the first 3s (covers nvue render window), then lower frequency; released in stopAll.
    private func startClearBgTimer() {
        stopClearBgTimer()   // 内部 generation += 1，作废旧一轮遗留的 3 秒延时块
        let gen = clearBgGeneration
        clearBgTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.tickClearBg()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self = self, self.clearBgGeneration == gen, self.clearBgTimer != nil else { return }
            self.clearBgTimer?.invalidate()
            self.clearBgTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.tickClearBg()
            }
        }
    }

    private func tickClearBg() {
        guard let host = previewHost, let container = previewContainer else { return }
        // 开播时 nvue 会按 v-if 重排页面（livePreview 销毁），host 可能整块脱离窗口。
        // 这时必须按上次的 rect 重新挂，否则相机层跟着旧 host 一起消失 → 白屏。
        if host.window == nil || container.window == nil {
            previewView?.removeFromSuperview()
            previewView = nil
            previewContainer?.removeFromSuperview()
            previewContainer = nil
            previewHost = nil
            if let rect = previewRect { installPreviewView(rect: rect, onTop: previewOnTop) }
            return
        }
        host.insertSubview(container, at: 0)
        var cleared: [String] = []
        LPPEngine.clearWhiteBackgrounds(host, skip: container, hostSize: host.bounds.size,
                                       depth: 0, out: &cleared)
    }

    private func stopClearBgTimer() {
        clearBgGeneration += 1
        clearBgTimer?.invalidate()
        clearBgTimer = nil
    }

    @nonobjc static func findPageHostView(_ window: UIWindow) -> UIView? {
        var best: UIView?
        var bestDepth = -1
        func walk(_ v: UIView, _ depth: Int) {
            if depth > 8 { return }
            let cls = NSStringFromClass(type(of: v))
            let big = v.bounds.width >= window.bounds.width - 1 && v.bounds.height >= window.bounds.height - 1
            // 真正取层级最深的候选：前序遍历的 candidates.last 只是最后遍历到的，未必最深
            if big && (cls.contains("Uni") || cls.contains("NVue") || cls.contains("NVUE") || cls.contains("Page"))
                && depth > bestDepth {
                best = v
                bestDepth = depth
            }
            for sub in v.subviews { walk(sub, depth + 1) }
        }
        if let root = window.rootViewController?.view { walk(root, 0) }
        return best ?? LPPEngine.deepestVisibleView(window.rootViewController)
    }

    /// 把页面里"白色不透明"的背景递归清成透明（跳过相机层自己）。
    /// 只清接近纯白的底色，彩色按钮/卡片不受影响。
    @nonobjc static func clearWhiteBackgrounds(_ view: UIView, skip: UIView?, hostSize: CGSize,
                                               depth: Int, out: inout [String]) {
        if depth > 12 { return }
        if let skip = skip, view === skip { return }
        // 只清接近全屏的白底容器：页面里白色按钮 / 卡片 / 文字底尺寸小，不能被误改
        let full = view.bounds.width >= hostSize.width * 0.8
            && view.bounds.height >= hostSize.height * 0.8
        if full, LPPEngine.isNearWhiteBackground(view.backgroundColor) {
            view.backgroundColor = .clear
            view.isOpaque = false
            out.append(NSStringFromClass(type(of: view)))
        }
        for sub in view.subviews {
            clearWhiteBackgrounds(sub, skip: skip, hostSize: hostSize, depth: depth + 1, out: &out)
        }
    }

    /// 判断是不是"接近纯白且不透明"的底色。
    /// UIColor.white / gray 属灰度色彩空间，getRed 会返回 false，所以要退回 CGColor 分量。
    @nonobjc static func isNearWhiteBackground(_ color: UIColor?) -> Bool {
        guard let bg = color, bg.cgColor.alpha > 0.01 else { return false }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if bg.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return a > 0.5 && r > 0.90 && g > 0.90 && b > 0.90
        }
        let c = bg.cgColor.components ?? []
        if c.count >= 4 {
            return c[3] > 0.5 && c[0] > 0.90 && c[1] > 0.90 && c[2] > 0.90
        }
        if c.count == 2 {
            return c[1] > 0.5 && c[0] > 0.90
        }
        return false
    }

    /// 日志用的 CGRect 格式化。iOS 26 SDK 里 NSStringFromCGRect 被 Swift importer 判为
    /// obsoleted（报错 'has been replaced by NSCoder.string(for:)'），这里用纯 Swift 实现，
    /// 避开 SDK 版本差异；输出 {{x,y},{w,h}}，与之前的 NSStringFromCGRect 格式一致。
    @nonobjc static func rectString(_ r: CGRect) -> String {
        return String(format: "{{%.1f,%.1f},{%.1f,%.1f}}",
                      r.origin.x, r.origin.y, r.size.width, r.size.height)
    }

    @nonobjc static func deepestVisibleView(_ vc: UIViewController?) -> UIView? {
        guard let vc = vc else { return nil }
        if let presented = vc.presentedViewController, !presented.isBeingDismissed {
            return deepestVisibleView(presented) ?? presented.view
        }
        var child: UIViewController? = vc.children.last
        if let nav = vc as? UINavigationController, let top = nav.topViewController {
            child = top
        }
        if let tab = vc as? UITabBarController, let sel = tab.selectedViewController {
            child = sel
        }
        if let child = child, child.viewIfLoaded != nil {
            return deepestVisibleView(child) ?? child.view
        }
        return vc.viewIfLoaded
    }

    /// 采集回调：美颜 → 预览渲染 → 推流
    private func wireFrames() {
        capture.onFrame = { [weak self] pixelBuffer, pts in
            guard let self = self else { return }
            self.captureFrames += 1
            if self.captureFrames == 1 {
                let w = CVPixelBufferGetWidth(pixelBuffer)
                let h = CVPixelBufferGetHeight(pixelBuffer)
                let fmt = CVPixelBufferGetPixelFormatType(pixelBuffer)
                self.firstFrameInfo = "\(w)x\(h) fmt=\(fmt)"
                NSLog("[LivePusherPro] 首帧到达 %@", self.firstFrameInfo)
                self.postState("firstframe", 0, self.firstFrameInfo)
            }
            guard let result = self.pipeline.process(pixelBuffer) else {
                self.processFail += 1
                return
            }
            self.processFrames += 1
            self.previewView?.push(result.image)

            if self.captureFrames == 1 {
                // 首帧已提交给 MTKView，留一个绘制周期再回调，
                // 保证 JS 把页面设透明时原生画面已经可见（根治"开播白屏/界面重叠"）
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    self?.firePreviewCompletion(["code": 0, "msg": "preview ready"])
                }
            }

            if self.captureFrames % 30 == 0 {
                let info = "cap=\(self.captureFrames) proc=\(self.processFrames) push=\(self.appendFrames) pFail=\(self.processFail) sFail=\(self.sampleFail) cm=\(self.lastCMStatus) sb=\(self.lastSBStatus) px=\(self.pipeline.lastPixel) \(self.firstFrameInfo)"
                NSLog("[LivePusherPro] 帧自检 %@", info)
                self.postState("frames", 0, info)
            }

            guard self.isPushing else { return }
            // 两路推流共用同一份美颜输出，只切换「最后一公里」
            switch self.currentProtocol {
            case .rtmp:
                // 1.9.x 的 append 只收 CMSampleBuffer，这里把美颜后的 CVPixelBuffer 包一层
                guard let stream = self.stream else { return }
                if let sample = self.makeSampleBuffer(result.buffer, pts: pts) {
                    stream.append(sample)
                    self.appendFrames += 1
                } else {
                    self.sampleFail += 1
                }
            case .webrtc:
                // 与 RTMP 共用同一份美颜输出，只换编码器：libwebrtc 内部走 H.264。
                // 帧计数只认 pushVideo 的返回值：ICES 没连上时它直接返回 false，
                // 这里若无条件 +1，诊断里的 push 数字会虚高，白白浪费一轮排障。
                if let w = self.whip, w.pushVideo(result.buffer, pts: pts) {
                    self.appendFrames += 1
                }
            }
        }
    }

    /// CVPixelBuffer → CMSampleBuffer（附带时间戳，编码器按此计算帧间隔）
    @nonobjc private func makeSampleBuffer(_ pixelBuffer: CVPixelBuffer, pts: CMTime) -> CMSampleBuffer? {
        var format = videoFormatDescription
        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: pixelBuffer) {
            var created: CMVideoFormatDescription?
            let status = CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &created
            )
            self.lastCMStatus = status
            guard status == noErr else {
                NSLog("[LivePusherPro] 格式描述创建失败 status=%d", status)
                return nil
            }
            format = created
            videoFormatDescription = created
        }
        guard let fmt = format else { return nil }

        let interval = Double(fps) > 0 ? 1.0 / Double(fps) : 1.0 / 30.0
        var timing = CMSampleTimingInfo(
            duration: CMTime(seconds: interval, preferredTimescale: 600),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: fmt,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        )
        self.lastSBStatus = status
        guard status == noErr else {
            NSLog("[LivePusherPro] CMSampleBuffer 组装失败 status=%d", status)
            return nil
        }
        return sample
    }

    public func setBeauty(_ cfg: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        pipeline.update(cfg)
        var data = pipeline.settings()
        data["code"] = 0
        completion(data)
    }

    // MARK: - 工具

    /// 解析 JS 传来的预览区域（px，等同 iOS 的 point）
    @nonobjc static func rectFromOptions(_ options: [String: Any]) -> (frame: CGRect?, radius: CGFloat) {
        guard let r = options["rect"] as? [String: Any] else { return (nil, 0) }
        let x = (r["x"] as? NSNumber)?.doubleValue ?? 0
        let y = (r["y"] as? NSNumber)?.doubleValue ?? 0
        let w = (r["w"] as? NSNumber)?.doubleValue ?? 0
        let h = (r["h"] as? NSNumber)?.doubleValue ?? 0
        let radius = (r["radius"] as? NSNumber)?.doubleValue ?? 0
        guard w > 1, h > 1 else { return (nil, 0) }
        return (CGRect(x: x, y: y, width: w, height: h), CGFloat(radius))
    }

    static func pickDevice(position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        let types: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera,
            .builtInDualWideCamera,
            .builtInTripleCamera
        ]
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: types,
            mediaType: .video,
            position: position
        )
        // 优先虚拟多摄（支持 0.5x 超广角），否则退回广角
        return discovery.devices.first { $0.deviceType == .builtInTripleCamera }
            ?? discovery.devices.first { $0.deviceType == .builtInDualWideCamera }
            ?? discovery.devices.first { $0.deviceType == .builtInWideAngleCamera }
    }

    /// 主摄基准倍率。
    /// 虚拟多摄（DualWide / Triple）的 videoZoomFactor = 1.0 实际落在超广角上
    /// （iPhone 11 Pro 约 13mm，等效 0.5x），而前端把这个值显示成"1x"，
    /// 结果开播默认画面比标准视角宽一大截，人脸和货的边缘都有明显拉伸。
    /// Apple 用 virtualDeviceSwitchOverVideoZoomFactors 标出镜头切换点，
    /// 第一个点就是主摄（约 26mm）。单摄没有这个概念，基准就是 1.0。
    /// 之后所有对外暴露的倍率都相对这个基准换算，前端看到的 1x 才是真的主摄。
    private func baseZoom(for device: AVCaptureDevice) -> CGFloat {
        guard device.deviceType == .builtInDualWideCamera || device.deviceType == .builtInTripleCamera else { return 1.0 }
        let points = device.virtualDeviceSwitchOverVideoZoomFactors.compactMap { ($0 as? NSNumber)?.doubleValue }.sorted()
        guard let first = points.first, first > 1.01 else { return 1.0 }
        return CGFloat(first)
    }

    /// 返回对外语义的倍率区间：1.0 = 主摄，0.5 = 超广角，上限 3x。
    /// 上限收到 3x：再往上（4x、5x）在任何机型上都是纯数码裁切，1080p 输出一拉就糊，
    /// 主播看着像是"只有数码放大"。3x 以内还能吃到长焦镜头或至少保住可看画质。
    /// optical 单独回报最后一档镜头切换倍率，越过它就是数码，前端据此提示。
    private func zoomRange(for device: AVCaptureDevice) -> (min: CGFloat, max: CGFloat, optical: CGFloat) {
        let base = baseZoom(for: device)
        let minF = max(device.minAvailableVideoZoomFactor / base, 0.5)
        // 上限 3x，但不能超过设备自己允许的最大 zoom：个别机型在选定格式下
        // maxAvailableVideoZoomFactor 只有 2~3，这里报 3 出去，前端会以为拉得动，
        // 实际写到设备上被静默截断。
        let maxByDevice = device.maxAvailableVideoZoomFactor / base
        let maxF = max(1.0, min(3.0, maxByDevice))
        return (minF, maxF, lastOpticalZoom(for: device, limit: maxF))
    }

    /// 最后一档光学切换倍率（对外语义，已除以基准）。
    /// 虚拟多摄靠切物理镜头最多能做到这里，再往上就是当前镜头的数码裁切。
    /// 单摄设备没有切换点，恒为 1.0。
    private func lastOpticalZoom(for device: AVCaptureDevice, limit: CGFloat) -> CGFloat {
        guard device.deviceType == .builtInDualWideCamera
            || device.deviceType == .builtInTripleCamera
            || device.deviceType == .builtInDualCamera else { return 1.0 }
        let base = baseZoom(for: device)
        let points = device.virtualDeviceSwitchOverVideoZoomFactors
            .compactMap { ($0 as? NSNumber)?.doubleValue }
            .map { CGFloat($0) / base }
            .filter { $0 > 1.01 && $0 <= limit + 0.001 }
        return points.max() ?? 1.0
    }

    /// rtmp://host/app/stream?txSecret=..&txTime=.. → connect: rtmp://host/app, streamName: stream?txSecret=..&txTime=..
    static func parseRTMP(_ url: String) -> (connectURL: String, streamName: String)? {
        guard url.lowercased().hasPrefix("rtmp") else { return nil }
        guard let qIndex = url.firstIndex(of: "?") else {
            let parts = url.components(separatedBy: "/")
            guard parts.count >= 5 else { return nil }
            let name = parts.last ?? ""
            let connect = parts.dropLast().joined(separator: "/")
            return (connect, name)
        }
        let base = String(url[url.startIndex..<qIndex])
        let query = String(url[url.index(after: qIndex)...])
        var parts = base.components(separatedBy: "/")
        guard parts.count >= 5 else { return nil }
        let name = parts.removeLast()
        let connect = parts.joined(separator: "/")
        return (connect, "\(name)?\(query)")
    }

    private func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        // 原来用的是 mode: .default —— 这个模式 iOS 不做任何音频处理，
        // 麦克风原始信号（底噪、桌面震动、旁边手机的射频脉冲）原样进编码器，
        // 画面上就是"全是电流音"。
        // .videoChat 会打开系统级的三件套：声学回声消除 AEC、环境降噪 ANS、自动增益 AGC，
        // 采样率也走 48k 全带宽，是直播场景的标准配置。
        // 代价是输出音量比媒体模式低一档，推流不外放，基本无感。
        try session.setCategory(.playAndRecord, mode: .videoChat,
                                options: [.defaultToSpeaker, .allowBluetooth])
        // 底部麦克风离手最近，手持摩擦、桌面震动全从那儿进来；
        // 屏幕一侧的前置麦朝向主播，拾音干净得多。选不到就保持系统默认，不阻断开播。
        //
        // 注意这层的类型：麦克风的数据源是 AVAudioSessionDataSourceDescription，
        // 只能用 dataSourceName 字符串（"Front" / "Bottom" …）去认，没有 .builtInMicFront
        // 这种枚举 —— 那个枚举属于 AVCaptureDevice 的视频侧，麦克风端根本不存在。
        // 单麦机型 dataSources 直接返回 nil，所以整段都是尽力而为，失败也不影响开播。
        if let mic = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            if let ds = mic.dataSources?.first(where: {
                $0.dataSourceName.localizedCaseInsensitiveContains("front")
            }) {
                try? mic.setPreferredDataSource(ds)
            }
            try? session.setPreferredInput(mic)
        }
        try session.setActive(true)
        // 关于"语音突显"（Voice Isolation）：iOS 上 App 无法程序化开启。
        // 那是用户在控制中心 / 通话界面手动切的三档麦克风模式（标准 / 语音隔离 / 宽谱），
        // AVCaptureDevice 的 preferredMicrophoneMode 那一整套只在 macOS 上开放，
        // iOS SDK 里没有 isPreferredMicrophoneModeSupported / setPreferredMicrophoneMode
        // 这两个符号 —— 加上去就是编译错误（这一版就是在这儿挂的）。
        // 所以 iOS 侧能稳定拿到的系统级降噪，就是上面 .videoChat 打开的那套 AEC + ANS + AGC；
        // 再往上一层的算法补偿由插件自己出：RTMP 走 RNNoise，WebRTC 走 libwebrtc 的 AEC3/NS/AGC2。
    }

    /// startPreview 的 completion 统一在主线程、且只回调一次（成功等首帧 / 失败立即）
    @nonobjc private func firePreviewCompletion(_ result: [String: Any]) {
        let fire = { [weak self] in
            guard let self = self, !self.previewCompletionDone else { return }
            self.previewCompletionDone = true
            let cb = self.previewCompletion
            self.previewCompletion = nil
            cb?(result)
        }
        if Thread.isMainThread { fire() } else { DispatchQueue.main.async(execute: fire) }
    }

    /// 统一在主线程发通知：wireFrames / IOStreamDelegate 会在采集线程回调，
    /// NotificationCenter 是同步派发， observer 里的 fireGlobalEvent 必须在主线程调用。
    private func postState(_ value: String, _ code: Int, _ msg: String) {
        let userInfo: [String: Any] = ["value": value, "code": code, "msg": msg]
        let post = {
            NotificationCenter.default.post(name: LPPEngine.stateNotification,
                                            object: nil, userInfo: userInfo)
        }
        if Thread.isMainThread {
            post()
        } else {
            DispatchQueue.main.async { post() }
        }
    }
}

// MARK: - IOStreamDelegate（HaishinKit 1.9.x）

extension LPPEngine: IOStreamDelegate {

    @nonobjc public func stream(_ stream: IOStream, track: UInt8, didInput buffer: AVAudioBuffer, when: AVAudioTime) {
        // 音频由 HaishinKit 自己编码，这里不用接管
    }

    @nonobjc public func stream(_ stream: IOStream, track: UInt8, didInput buffer: CMSampleBuffer) {
        // 视频帧我们自己 append，不用回调
    }

    @nonobjc public func stream(_ stream: IOStream, videoErrorOccurred error: IOVideoUnitError) {
        // 预览层由 MTKView 直接渲染，不经编码器；编码异常不该让 JS 把页面恢复不透明
        postState("warning", -2, "视频编码错误：\(error)")
    }

    @nonobjc public func stream(_ stream: IOStream, audioErrorOccurred error: IOAudioUnitError) {
        postState("warning", -3, "音频错误：\(error)")
    }

    @nonobjc public func stream(_ stream: IOStream, willChangeReadyState state: IOStream.ReadyState) {
    }

    @nonobjc public func stream(_ stream: IOStream, didChangeReadyState state: IOStream.ReadyState) {
        // IOStream 的 readyState 回调不保证在主线程，所有状态操作统一派回主线程
        switch state {
        case .publishing:
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isPushing else { return }
                self.cancelReconnect()
                self.reconnectAttempts = 0
                self.postState("publishing", 0, "")
            }
        case .closed:
            // 弱网最常见的结果就是 RTMP 被断掉：降一档 + 退避重连，避免只降码率却永远不恢复
            guard isPushing else { break }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.isPushing else { return }
                self.postState("disconnected", 0, "")
                self.handleCongestion()
                self.scheduleReconnect()
            }
        case .publish:
            DispatchQueue.main.async { [weak self] in
                self?.postState("connecting", 0, "")
            }
        default:
            break
        }
    }

    @nonobjc public func stream(_ stream: IOStream, sessionWasInterrupted session: AVCaptureSession,
                       reason: AVCaptureSession.InterruptionReason?) {
        postState("interrupted", -4, "采集被打断")
    }

    @nonobjc public func stream(_ stream: IOStream, sessionInterruptionEnded session: AVCaptureSession) {
        postState("interruptionEnded", 0, "")
    }
}
