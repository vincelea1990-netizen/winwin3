//
//  LivePusherProBeauty.swift
//  LivePusherPro
//
//  采集 + 美颜 + 预览渲染。
//  - 采集：自建 AVCaptureSession + AVCaptureVideoDataOutput，拿到原始帧
//  - 美颜：Vision 人脸定位 + Metal GPU 肤色区域处理
//  - 输出：处理后的 CVPixelBuffer 同时用于 HaishinKit 编码与 MTKView 预览
//
//  注意：这里不用 HaishinKit 自带的 attachCamera，因为它不给"采集后、编码前"留插槽。
//

import Foundation
import AVFoundation
import CoreImage
import UIKit
import Metal
import MetalKit
import HaishinKit

// MARK: - Native GPU beauty pipeline
// Vue owns business presets and user-facing values. This class only processes frames.

import Vision
import CoreVideo
import Darwin

@objcMembers
public class LPPBeautyParams: NSObject {
    public var enabled: Bool = true
    public var smooth: Float = 0
    public var whiten: Float = 0
    public var rosy: Float = 0
    public var brightness: Float = 0
    public var sharpen: Float = 0
    public var warmth: Float = 0
    public var saturation: Float = 0
    public var filter: String = "natural"
    public var mirrorOutput: Bool = false

    public func dictionary() -> [String: Any] {
        ["beautyEnabled": enabled, "smooth": Double(smooth), "whiten": Double(whiten),
         "rosy": Double(rosy), "brightness": Double(brightness), "sharpen": Double(sharpen), "warmth": Double(warmth),
         "saturation": Double(saturation), "filter": filter, "mirrorOutput": mirrorOutput]
    }
}

final class LPPBeautyPipeline {
    let params = LPPBeautyParams()
    private let device: MTLDevice?
    private let queue: MTLCommandQueue?
    private let pipeline: MTLComputePipelineState?
    private var textureCache: CVMetalTextureCache?
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0
    private var frameIndex = 0
    private var faceRects: [SIMD4<Float>] = []
    /// 人脸框保持到什么时候（秒）。检测偶尔漏一帧时不立刻清空，
    /// 否则遮罩会"闪一下"，这是"追踪感"最明显的来源之一。
    private var faceHoldUntil: Double = 0
    private let faceHoldSeconds: Double = 0.6
    /// 指数平滑系数：0.28 + 单帧位移限速，让框"跟手但不跳"
    private let faceEase: Float = 0.28
    private let faceMaxStep: Float = 0.06
    private let visionQueue = DispatchQueue(label: "cc.livehub.lpp.vision", qos: .userInitiated)
    private let faceLock = NSLock()
    private var visionRunning = false
    private let paramsLock = NSLock()
    private(set) var lastPixel = "GPU"

    // MARK: 自检（诊断上报用）
    // 旧版在 metallib 缺失 / 函数名不符 / pipeline 创建失败时静默走 memcpy 直通：
    // 画面正常、美颜全失效、一行日志都没有，极易被误判成"参数没调好"。
    // 这里把失败原因显式记下来，init 时打日志，getStatus 里上报。
    private(set) var kernelReady = false
    private(set) var kernelError = "not initialized"
    private(set) var passthroughFrames = 0   // 走直通(未处理)的帧数，>0 即说明 kernel 没生效
    private(set) var gpuFailFrames = 0       // GPU 命令执行失败的帧数
    private(set) var lastFaceCount = 0       // 最近一次 Vision 检出的人脸数

    func update(_ cfg: [String: Any]) {
        paramsLock.lock(); defer { paramsLock.unlock() }
        if let v = cfg["enabled"] as? NSNumber { params.enabled = v.boolValue }
        if let v = cfg["smooth"] as? NSNumber { params.smooth = min(max(v.floatValue, 0), 1) }
        if let v = cfg["whiten"] as? NSNumber { params.whiten = min(max(v.floatValue, 0), 1) }
        if let v = cfg["rosy"] as? NSNumber { params.rosy = min(max(v.floatValue, 0), 1) }
        if let v = cfg["brightness"] as? NSNumber { params.brightness = min(max(v.floatValue, 0), 1) }
        if let v = cfg["sharpen"] as? NSNumber { params.sharpen = min(max(v.floatValue, 0), 1) }
        if let v = cfg["warmth"] as? NSNumber { params.warmth = min(max(v.floatValue, -1), 1) }
        if let v = cfg["saturation"] as? NSNumber { params.saturation = min(max(v.floatValue, -1), 1) }
        if let v = cfg["filter"] as? String, ["natural", "warm", "cool", "vivid", "jade", "food", "jewelry", "clothing", "portrait"].contains(v) { params.filter = v }
        if let v = cfg["mirror"] as? NSNumber { params.mirrorOutput = v.boolValue }
    }
    func settings() -> [String: Any] { paramsLock.lock(); defer { paramsLock.unlock() }; return params.dictionary() }

    init() {
        device = MTLCreateSystemDefaultDevice()
        queue = device?.makeCommandQueue()
        // pipeline 是 let，Swift 要求 init 的每一条路径都必须给它赋值，
        // 否则报 return from initializer without initializing all stored properties。
        // 所以先在局部变量里构建，最后统一赋值，失败路径自然得到 nil（走直通）。
        var built: MTLComputePipelineState?
        // 逐步定位失败点，不再用一句 try? 把三种失败吞成同一个 nil
        if device == nil {
            kernelError = "no Metal device"
        } else if queue == nil {
            kernelError = "makeCommandQueue failed"
        } else {
            let bundle = Bundle(for: LPPBeautyParams.self)
            do {
                let library = try device!.makeDefaultLibrary(bundle: bundle)
                if let function = library.makeFunction(name: "lppBeauty") {
                    do {
                        built = try device!.makeComputePipelineState(function: function)
                        kernelReady = true
                        kernelError = ""
                    } catch {
                        kernelError = "makeComputePipelineState: \(error.localizedDescription)"
                    }
                } else {
                    // 最常见原因：.metal 没被编进 framework（project.yml 漏源文件）或函数名被改
                    kernelError = "function lppBeauty not found in default library (available: \(library.functionNames))"
                }
            } catch {
                // 最常见原因：framework 里没有 default.metallib，或自定义基座没把资源拷进去
                kernelError = "makeDefaultLibrary: \(error.localizedDescription)"
            }
        }
        pipeline = built
        NSLog("[LivePusherPro] 美颜 kernel ready=\(kernelReady) err=\(kernelError)")
        if let d = device { CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, d, nil, &textureCache) }
    }

    /// 上报给 JS 的自检信息：一眼看出美颜到底有没有在跑
    func diagnostics() -> [String: Any] {
        faceLock.lock(); let fc = lastFaceCount; faceLock.unlock()
        return [
            "kernelReady": kernelReady,
            "kernelError": kernelError,
            "passthrough": passthroughFrames,
            "gpuFail": gpuFailFrames,
            "faces": fc,
            // 遮罩来源：face=人脸椭圆内满强度；skin=没检测到脸，退化为肤色区半强度
            "maskMode": fc > 0 ? "face" : "skin"
        ]
    }

    func process(_ source: CVPixelBuffer) -> (buffer: CVPixelBuffer, image: CIImage)? {
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        guard width > 0, height > 0 else { return nil }
        if pool == nil || poolWidth != width || poolHeight != height { makePool(width: width, height: height) }
        guard let pool = pool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let dst = out else { return nil }

        frameIndex += 1
        paramsLock.lock(); let beautyEnabled = params.enabled; paramsLock.unlock()
        if beautyEnabled && frameIndex % 5 == 1 { refreshFaces(source) }
        // 保持窗口过期后清空：检测连续失败时框会自然淡出，而不是一直粘着不动
        faceLock.lock()
        if !faceRects.isEmpty && CFAbsoluteTimeGetCurrent() > faceHoldUntil { faceRects = []; lastFaceCount = 0 }
        faceLock.unlock()
        guard let textureCache = textureCache, let device = device, let queue = queue,
              let kernel = pipeline else {
            // Safe passthrough if Metal is unavailable; never turn a camera frame white.
            passthroughFrames += 1
            CVPixelBufferLockBaseAddress(source, .readOnly); CVPixelBufferLockBaseAddress(dst, [])
            if let a = CVPixelBufferGetBaseAddress(source), let b = CVPixelBufferGetBaseAddress(dst) {
                for y in 0..<height { memcpy(b.advanced(by: y * CVPixelBufferGetBytesPerRow(dst)), a.advanced(by: y * CVPixelBufferGetBytesPerRow(source)), min(width * 4, min(CVPixelBufferGetBytesPerRow(source), CVPixelBufferGetBytesPerRow(dst)))) }
            }
            CVPixelBufferUnlockBaseAddress(dst, []); CVPixelBufferUnlockBaseAddress(source, .readOnly)
            return (dst, CIImage(cvPixelBuffer: dst))
        }
        var srcRef: CVMetalTexture?, dstRef: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, source, nil, .bgra8Unorm, width, height, 0, &srcRef) == kCVReturnSuccess,
              CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, dst, nil, .bgra8Unorm, width, height, 0, &dstRef) == kCVReturnSuccess,
              let src = srcRef.flatMap(CVMetalTextureGetTexture), let target = dstRef.flatMap(CVMetalTextureGetTexture),
              let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else { return nil }
        var faceData = [SIMD4<Float>](repeating: .zero, count: 4)
        faceLock.lock(); let faces = faceRects; faceLock.unlock()
        for i in 0..<min(faces.count, 4) { faceData[i] = faces[i] }
        paramsLock.lock()
        let enabled = params.enabled, smooth = params.smooth, whiten = params.whiten, brightness = params.brightness
        let sharpen = params.sharpen, warmth = params.warmth, saturation = params.saturation, filter = params.filter, mirrorOutput = params.mirrorOutput
        paramsLock.unlock()
        // enabled=false 必须是"完全原图"：旧版只清零四个美颜值，
        // warmth/saturation/filter 仍在改颜色，用户关了美颜画面还是偏色。
        // 现在 enabled 为 false 时所有调色项一并归零，且跳过 Vision（省一份算力）。
        // beauty.z 现在承载"亮度"：红润已从 UI 下线，这个槽位让给亮度档位。
        var controls = SIMD4<Float>(enabled ? smooth : 0, enabled ? whiten : 0, enabled ? brightness : 0, enabled ? sharpen : 0)
        var color = SIMD4<Float>(enabled ? warmth : 0, enabled ? saturation : 0, 0, mirrorOutput ? 1 : 0)
        if enabled {
            switch filter {
            case "warm": color.z = 1
            case "cool": color.z = 2
            case "vivid": color.z = 3
            case "jade": color.z = 4
            case "food": color.z = 5
            case "jewelry": color.z = 6
            case "clothing": color.z = 7
            case "portrait": color.z = 8
            default: break
            }
        }
        encoder.setComputePipelineState(kernel)
        encoder.setTexture(src, index: 0); encoder.setTexture(target, index: 1)
        encoder.setBytes(&controls, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.setBytes(&color, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
        faceData.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 2) }
        var count = UInt32(min(faces.count, 4)); encoder.setBytes(&count, length: MemoryLayout<UInt32>.stride, index: 3)
        var geom = SIMD2<Float>(Float(width) / Float(max(height, 1)), 0)
        encoder.setBytes(&geom, length: MemoryLayout<SIMD2<Float>>.stride, index: 4)
        let w = kernel.threadExecutionWidth, h = max(1, kernel.maxTotalThreadsPerThreadgroup / w)
        encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        encoder.endEncoding(); command.commit(); command.waitUntilCompleted()
        guard command.status == .completed else {
            gpuFailFrames += 1
            if gpuFailFrames <= 3 {
                NSLog("[LivePusherPro] GPU 命令失败 status=\(command.status.rawValue) err=\(command.error?.localizedDescription ?? "nil")")
            }
            return nil
        }
        return (dst, CIImage(cvPixelBuffer: dst))
    }

    private func refreshFaces(_ buffer: CVPixelBuffer) {
        // Never queue stale frames faster than Vision can process them.
        faceLock.lock()
        guard !visionRunning else { faceLock.unlock(); return }
        visionRunning = true
        faceLock.unlock()
        visionQueue.async { [weak self] in
            guard let self = self else { return }
            defer { self.faceLock.lock(); self.visionRunning = false; self.faceLock.unlock() }
            let request = VNDetectFaceRectanglesRequest()
            // 注意：VNDetectFaceRectanglesRequest 没有 maximumObservations 属性
            // （那是部分 Vision 请求才有的，写了直接编译失败）。数量在下面用 prefix(4) 限制。
            guard (try? VNImageRequestHandler(cvPixelBuffer: buffer, options: [:]).perform([request])) != nil else {
                // 检测失败不清空：沿用上一帧的框，等保持窗口自然过期
                return
            }
            let rects = (request.results ?? []).prefix(4).map { face -> SIMD4<Float> in
                let r = face.boundingBox
                // Vision 的 boundingBox 只覆盖眉到下巴，不含额头与发际线，
                // 直接拿去做磨皮遮罩会出现"额头一条明显分界"。
                // 以框中心为基准外扩：宽 1.22、高 1.42，并把中心上移，把额头包进来。
                // 坐标系已转为左上原点（y 向下），所以上移 = y 减小。
                let cx = r.midX
                let cyTop = 1 - r.midY
                let w = r.width * 1.22
                let h = r.height * 1.42
                let cy = cyTop - r.height * 0.10
                // 位置和宽高都不再夹进 0~1。
                // 高倍变焦（3x~5x）时人脸会占满画面，Vision 框经 1.22 / 1.42 外扩后必然越界；
                // 旧写法 max(0, ...) 加 min(w, 1-x) 会把越界部分削掉，
                // 椭圆被压成半圆，遮罩边界立刻从画面里浮出来 —— 正是要消掉的那个"框"。
                // 保持真实比例，越界部分交给 shader：p 落到 0~1 之外时 d>1，遮罩自然是 0。
                return SIMD4<Float>(Float(cx - w / 2), Float(cy - h / 2), Float(w), Float(h))
            }
            self.faceLock.lock()
            let now = CFAbsoluteTimeGetCurrent()
            if rects.isEmpty {
                // 这一帧没检出：保持旧框，0.6 秒内不闪；超过窗口由 process() 清空
                if !self.faceRects.isEmpty && now < self.faceHoldUntil { /* keep */ }
                else { self.faceRects = []; self.lastFaceCount = 0 }
            } else {
                var out: [SIMD4<Float>] = []
                for (i, r) in rects.enumerated() {
                    if i < self.faceRects.count {
                        let o = self.faceRects[i]
                        var s = SIMD4<Float>(repeating: 0)
                        for k in 0..<4 {
                            let diff = r[k] - o[k]
                            let step = max(-self.faceMaxStep, min(self.faceMaxStep, diff))
                            s[k] = o[k] + diff * self.faceEase + step * (1 - self.faceEase) * 0.35
                        }
                        out.append(s)
                    } else {
                        out.append(r)
                    }
                }
                self.faceRects = out
                self.lastFaceCount = out.count
            }
            self.faceHoldUntil = now + self.faceHoldSeconds
            self.faceLock.unlock()
        }
    }

    private func makePool(width: Int, height: Int) {
        let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](), kCVPixelBufferMetalCompatibilityKey as String: true]
        var newPool: CVPixelBufferPool?
        if CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &newPool) == kCVReturnSuccess {
            pool = newPool; poolWidth = width; poolHeight = height
        } else { pool = nil; poolWidth = 0; poolHeight = 0 }
    }
}

// MARK: - 预览视图（Metal）

final class LPPPreviewView: MTKView {

    private var commandQueue: MTLCommandQueue?
    private let renderContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let imageLock = NSLock()
    private var pendingImage: CIImage?
    private var mirrored = false

    override init(frame: CGRect, device: MTLDevice?) {
        let mtl = device ?? MTLCreateSystemDefaultDevice()
        if let mtl = mtl {
            renderContext = CIContext(mtlDevice: mtl, options: [.cacheIntermediates: false])
        } else {
            renderContext = CIContext(options: [.useSoftwareRenderer: false])
        }
        super.init(frame: frame, device: mtl)
        commandQueue = mtl?.makeCommandQueue()
        colorPixelFormat = .bgra8Unorm
        framebufferOnly = false
        // 关键：早期版本用 isPaused=true + 手动取 currentDrawable 绘制，
        // 在这种情况下 MTKView 往往拿不到 drawable，画面永远不出来（白屏/黑屏）。
        // 改成自己驱动绘制循环，每帧只把最新一张图贴上去。
        isPaused = false
        preferredFramesPerSecond = 30
        enableSetNeedsDisplay = false
        autoResizeDrawable = true
        isUserInteractionEnabled = false
        backgroundColor = .black
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setMirrored(_ value: Bool) {
        DispatchQueue.main.async { [weak self] in self?.mirrored = value }
    }

    /// 采集中枢只负责把最新一帧放进来，真正的绘制交给 MTKView 的绘制循环，避免跨线程抢 drawable
    func push(_ image: CIImage) {
        imageLock.lock()
        pendingImage = image
        imageLock.unlock()
    }

    /// 兼容旧调用
    func render(_ image: CIImage) {
        push(image)
    }

    override func draw(_ rect: CGRect) {
        guard let drawable = currentDrawable,
              let passDescriptor = currentRenderPassDescriptor,
              let queue = commandQueue,
              let commandBuffer = queue.makeCommandBuffer() else { return }

        imageLock.lock()
        let image = pendingImage
        imageLock.unlock()

        let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        passDescriptor.colorAttachments[0].loadAction = .clear
        passDescriptor.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) {
            encoder.endEncoding()
        }
        if let image = image, size.width > 1, size.height > 1 {
            var filled = image.aspectFill(size: size)
            if mirrored {
                filled = filled.transformed(by: CGAffineTransform(scaleX: -1, y: 1))
                    .transformed(by: CGAffineTransform(translationX: size.width, y: 0))
            }
            renderContext.render(filled, to: drawable.texture, commandBuffer: commandBuffer,
                                 bounds: CGRect(origin: .zero, size: size), colorSpace: colorSpace)
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}

private extension CIImage {
    /// 等比放大到铺满目标尺寸，居中裁切
    func aspectFill(size: CGSize) -> CIImage {
        let extent = self.extent
        guard extent.width > 0, extent.height > 0, size.width > 0, size.height > 0 else { return self }
        let scale = max(size.width / extent.width, size.height / extent.height)
        let scaled = self.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = (size.width - scaled.extent.width) / 2
        let dy = (size.height - scaled.extent.height) / 2
        return scaled.transformed(by: CGAffineTransform(translationX: dx - scaled.extent.origin.x,
                                                       y: dy - scaled.extent.origin.y))
    }
}

// MARK: - 采集

final class LPPCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {

    let session = AVCaptureSession()

    private let captureQueue = DispatchQueue(label: "cc.livehub.lpp.capture")
    private var videoInput: AVCaptureDeviceInput?
    private var videoOutput: AVCaptureVideoDataOutput?
    private(set) var device: AVCaptureDevice?

    /// 每帧回调：原始 pixelBuffer + 时间戳
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?

    /// 采集会话事件：interrupted / resumed / runtimeError。
    /// 以前这套只挂在 HaishinKit 的 IOStream 上，而我们用的是自建采集器，
    /// 那两个回调永远不会触发 —— 表现就是切后台/退到桌面后采集停了，
    /// 插件既不上报、也不重启，主播完全不知道已经断流。
    var onSessionEvent: ((String) -> Void)?
    private var sessionObservers: [NSObjectProtocol] = []

    deinit {
        sessionObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    private func observeSessionOnce() {
        guard sessionObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        sessionObservers.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification,
                                               object: session, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int) ?? -1
            NSLog("[LivePusherPro] 采集会话被打断 reason=%d", reason)
            self?.onSessionEvent?("interrupted")
        })
        sessionObservers.append(nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification,
                                               object: session, queue: .main) { [weak self] _ in
            NSLog("[LivePusherPro] 采集会话打断结束，尝试重启")
            self?.onSessionEvent?("resumed")
            self?.start()
        })
        sessionObservers.append(nc.addObserver(forName: .AVCaptureSessionRuntimeError,
                                               object: session, queue: .main) { [weak self] _ in
            NSLog("[LivePusherPro] 采集会话运行时错误，尝试重启")
            self?.onSessionEvent?("runtimeError")
            self?.start()
        })
    }

    func attach(device: AVCaptureDevice) throws {
        observeSessionOnce()
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        // 采集格式完全由设备 activeFormat 决定，不让 session 再按预设裁剪
        session.sessionPreset = .inputPriority

        // 先创建输入（可能抛异常），此时旧输入还在；失败不会让 session 变成无输入状态
        let input = try AVCaptureDeviceInput(device: device)
        if let old = videoInput {
            session.removeInput(old)
        }
        guard session.canAddInput(input) else {
            // 挂不上就把旧输入加回去，否则一次切换摄像头失败就永久黑屏
            if let old = videoInput, session.canAddInput(old) {
                session.addInput(old)
            }
            throw NSError(domain: "LPP", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "采集器无法绑定该摄像头"])
        }
        session.addInput(input)
        videoInput = input
        self.device = device

        if videoOutput == nil {
            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
            ]
            output.setSampleBufferDelegate(self, queue: captureQueue)
            guard session.canAddOutput(output) else {
                throw NSError(domain: "LPP", code: -4,
                              userInfo: [NSLocalizedDescriptionKey: "采集器无法挂载视频输出口"])
            }
            session.addOutput(output)
            videoOutput = output
        }

        if let connection = videoOutput?.connection(with: .video) {
            if #available(iOS 17.0, *) {
                if connection.isVideoRotationAngleSupported(90) {
                    connection.videoRotationAngle = 90
                }
            } else {
                connection.videoOrientation = .portrait
            }
            connection.isVideoMirrored = false
        }
        NSLog("[LivePusherPro] 采集器绑定完成 \(session.inputs.count)入 \(session.outputs.count)出 conn=\(videoOutput?.connection(with: .video) != nil) ")
    }

    func start() {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            if !self.session.isRunning {
                self.session.startRunning()
            }
        }
    }

    func stop() {
        captureQueue.async { [weak self] in
            guard let self = self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    /// 采集器健康快照（自检用）：告诉外部 session 到底跑没跑、输出口在不在、格式多大
    func snapshot(_ done: @escaping (String) -> Void) {
        captureQueue.async { [weak self] in
            guard let self = self else { done("capture released"); return }
            let running = self.session.isRunning
            let inputs = self.session.inputs.count
            let outputs = self.session.outputs.count
            let conn = self.videoOutput?.connection(with: .video)
            var dims = "0x0"
            if let d = self.device {
                let dim = CMVideoFormatDescriptionGetDimensions(d.activeFormat.formatDescription)
                dims = "\(dim.width)x\(dim.height)"
            }
            let s = "running=\(running) in=\(inputs) out=\(outputs) conn=\(conn != nil) enabled=\(conn?.isEnabled ?? false) fmt=\(dims)"
            done(s)
        }
    }

    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        onFrame?(pixelBuffer, pts)
    }
}


