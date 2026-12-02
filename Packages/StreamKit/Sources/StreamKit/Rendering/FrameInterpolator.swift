//
//  FrameInterpolator.swift
//  StreamKit
//
//  VideoToolbox 低延迟帧插值（VTLowLatencyFrameInterpolation，macOS 26+）封装：
//  输入相邻两个已接受的真实帧，写出它们之间 0.5 相位的中点帧，供 30fps→60fps 补帧。
//  由 StreamRenderer 持有，插值本身只在 StreamKit.render 串行队列上发起和等待；
//  会话的建立要加载模型（几十毫秒），放在后台队列上做，不卡渲染队列。
//
//  该处理器只接受 8-bit 双平面 YCbCr（420v）、IOSurface 支持且无扩展像素的缓冲区，输出缓冲区
//  必须满足 configuration 给出的属性要求；不满足的帧一律返回 nil，由上层直通真实帧。
//  解码器给出的 8-bit 双平面帧也可能是 420f（布局相同，只是范围标签不同）：进插值器之前用
//  asVideoRange 把两个平面原样拷进 420v 缓冲区，出来之后用 matchingFormat(of:source:) 换回源帧的标签。
//
//  模拟器 SDK 里没有 VTLowLatencyFrameInterpolation（头文件用 !TARGET_OS_SIMULATOR 包着）：
//  模拟器上 isSupported 为 false，插值器创建不出来，管线整体直通。
//

import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import os

final class FrameInterpolator: @unchecked Sendable {
    /// 一次进行中的插值。发起之后可以先做别的，再 wait() 取中间帧
    final class Interpolation: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private let startedAt = ContinuousClock.now
        private var finishedAt: ContinuousClock.Instant?
        private var storedError: Error?
        /// 交给 VideoToolbox 的三帧。回调之前不能动输入输出缓冲区，所以由这里留到回调之后
        private var frames:
            (
                source: VTFrameProcessorFrame, previous: VTFrameProcessorFrame,
                destination: VTFrameProcessorFrame
            )?
        let destination: CVPixelBuffer

        init(
            destination: CVPixelBuffer,
            frames: (
                source: VTFrameProcessorFrame, previous: VTFrameProcessorFrame,
                destination: VTFrameProcessorFrame
            )
        ) {
            self.destination = destination
            self.frames = frames
        }

        var isComplete: Bool {
            lock.withLock { finishedAt != nil }
        }

        /// 插值自己花了多久（从发起到算完），不含调用方等结果期间做的别的事
        var duration: Duration {
            lock.withLock { (finishedAt ?? ContinuousClock.now) - startedAt }
        }

        fileprivate func finish(_ error: Error?) {
            lock.withLock {
                storedError = error
                finishedAt = ContinuousClock.now
                frames = nil
            }
            semaphore.signal()
        }

        /// 等插值算完，返回中间帧；插值出错时是 nil
        func wait() -> CVPixelBuffer? {
            if !isComplete { semaphore.wait() }
            return lock.withLock { storedError == nil ? destination : nil }
        }
    }

    /// 本插帧器唯一支持的像素格式（8-bit 双平面 YCbCr，视频范围）
    static let pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

    /// 只让第一次通过。两种错误都会一再发生：会话建不起来时每一对真实帧都会再试一次，插值一帧出错后面每一帧都错。
    /// 回调来自 VideoToolbox 的线程，所以带锁
    private final class FirstTime: @unchecked Sendable {
        private let lock = NSLock()
        private var hasFired = false

        func fire() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !hasFired else { return false }
            hasFired = true
            return true
        }

        func reset() {
            lock.withLock { hasFired = false }
        }
    }

    /// 一个建好的插值会话。每次建会话都换一个新的处理器：同一个处理器结束会话之后再建，
    /// 处理下一帧会崩（VideoToolbox 的问题，2026-11-24 实测），所以处理器不和会话分开复用。
    /// 处理器不是 Sendable 类型；同一时刻只让一个线程碰它：会话队列建好之后才发布，发布之后渲染队列只拿它处理帧，
    /// 要结束它（换尺寸、流重置）时渲染队列上一定没有没等完的插值
    private struct Session: @unchecked Sendable {
        let size: (width: Int, height: Int)
        let outputPool: CVPixelBufferPool
        let processor: VTFrameProcessor
    }

    // 会话状态。渲染队列读、后台的会话队列写，都走 sessionLock
    private let sessionLock = NSLock()
    /// 会话的建立和结束只在这个队列上做：加载模型要几十毫秒，不能卡渲染队列
    private let sessionQueue = DispatchQueue(
        label: "StreamKit.interpolationSession",
        qos: .userInitiated
    )
    /// 模型加载的机器级串行锁：多个流（或测试）同时起会话时排队加载，别互相拖慢把硬件挤死
    private static let prepareLock = NSLock()
    private var session: Session?
    /// 正在后台建立的会话的尺寸
    private var preparingSize: (width: Int, height: Int)?
    private let sessionFailureReport = FirstTime()
    private let interpolationFailureReport = FirstTime()
    private let log = Logger(category: .render)

    /// 换标签用的缓冲池，按「像素格式 + 尺寸」复用。渲染队列和后台的等结果线程都会用，加锁
    private var taggingPools: [PoolKey: CVPixelBufferPool] = [:]
    private let poolsLock = NSLock()
    private var frameCounter = 0

    static var isSupported: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        VTLowLatencyFrameInterpolationConfiguration.isSupported
        #endif
    }

    /// 管线能处理的输入格式：8-bit 双平面 YCbCr 的两种范围标签
    static func isInterpolationInput(_ format: OSType) -> Bool {
        format == pixelFormat || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    }

    init?() {
        guard Self.isSupported else { return nil }
    }

    /// 在 previous 与 source 之间生成中点帧，返回这次插值的凭证（用 wait() 取结果）。
    /// 会话还没准备好（第一次插值、换了分辨率，或者正在后台建立）、帧不满足要求时返回 nil，由上层直通真实帧。
    func startMidpoint(previous: CVPixelBuffer, source: CVPixelBuffer) -> Interpolation? {
        #if targetEnvironment(simulator)
        return nil
        #else
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        guard
            Self.isAcceptable(previous),
            Self.isAcceptable(source),
            CVPixelBufferGetWidth(previous) == width,
            CVPixelBufferGetHeight(previous) == height,
            let session = currentSession(width: width, height: height)
        else { return nil }

        var buffer: CVPixelBuffer?
        guard
            CVPixelBufferPoolCreatePixelBuffer(nil, session.outputPool, &buffer)
                == kCVReturnSuccess,
            let buffer
        else { return nil }

        let time = makeTimeStamp()

        guard
            let sourceFrame = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: time),
            let previousFrame = VTFrameProcessorFrame(
                buffer: previous,
                presentationTimeStamp: time - CMTime(value: 1, timescale: Self.timeScale)
            ),
            let destinationFrame = VTFrameProcessorFrame(
                buffer: buffer,
                presentationTimeStamp: time
            ),
            // interpolationPhase 按目标帧逐个给出（此处单中点帧 = [0.5]）
            let parameters = VTLowLatencyFrameInterpolationParameters(
                sourceFrame: sourceFrame,
                previousFrame: previousFrame,
                interpolationPhase: [0.5],
                destinationFrames: [destinationFrame]
            )
        else { return nil }

        let interpolation = Interpolation(
            destination: buffer,
            frames: (sourceFrame, previousFrame, destinationFrame)
        )
        session.processor.process(parameters: parameters) { [self] _, error in
            interpolation.finish(error)
            if let error, interpolationFailureReport.fire() {
                log.error("Interpolation failed: \(String(describing: error), privacy: .public)")
            }
        }
        return interpolation
        #endif
    }

    /// 插值器只接受 420v。解码器给出的 8-bit 双平面帧也可能是 420f——布局完全相同，只是范围标签不同——
    /// 这时把两个平面原样拷进 420v 缓冲区，像素数值不变。拷贝失败时原样返回，由插值器拒绝、上层直通。
    func asVideoRange(_ buffer: CVPixelBuffer) -> CVPixelBuffer {
        if CVPixelBufferGetPixelFormatType(buffer) == Self.pixelFormat { return buffer }

        guard let converted = pooledBuffer(format: Self.pixelFormat, like: buffer),
            Self.copyPlanes(from: buffer, to: converted)
        else { return buffer }

        return converted
    }

    /// 让中点帧带上和源帧一样的范围标签与色彩标记。显示路径按像素格式的标签决定亮度怎么换算，
    /// 而插值器只输出 420v：源帧若是 420f，同样的数值会被换算成不同的明暗。
    /// 需要拷贝而拷贝失败时返回 nil，由上层放弃这张中点帧。
    func matchingFormat(of midpoint: CVPixelBuffer, source: CVPixelBuffer) -> CVPixelBuffer? {
        let sourceFormat = CVPixelBufferGetPixelFormatType(source)
        guard CVPixelBufferGetPixelFormatType(midpoint) != sourceFormat else {
            CVBufferPropagateAttachments(source, midpoint)
            return midpoint
        }

        guard let retagged = pooledBuffer(format: sourceFormat, like: source),
            Self.copyPlanes(from: midpoint, to: retagged)
        else { return nil }

        CVBufferPropagateAttachments(source, retagged)
        return retagged
    }

    /// 流结束/重置：清空时域状态，结束会话并丢弃缓冲池。
    func clear() {
        sessionLock.lock()
        let ended = session
        session = nil
        // 后台还在建的那个会话：之后没有新请求，它建好时发现没人要，自己结束；
        // 有新请求（同一个尺寸），它就直接当作那次请求的会话发布——处理器是全新的，还没用过
        preparingSize = nil
        sessionLock.unlock()

        // 处理器只在会话队列上开始、结束会话
        if let ended {
            sessionQueue.async { ended.processor.endSession() }
        }
        poolsLock.withLock { taggingPools.removeAll() }
        sessionFailureReport.reset()
        interpolationFailureReport.reset()
    }

    // MARK: - 私有

    private struct PoolKey: Hashable {
        let format: OSType
        let width: Int
        let height: Int
    }

    private static let timeScale: CMTimeScale = 600

    private static func isAcceptable(_ buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferGetPixelFormatType(buffer) == pixelFormat
            && CVPixelBufferGetIOSurface(buffer) != nil
    }

    private func makeTimeStamp() -> CMTime {
        frameCounter += 1

        return CMTime(value: CMTimeValue(frameCounter), timescale: Self.timeScale)
    }

    // MARK: 会话

    /// 这个尺寸的会话现在能不能用。日志用它区分「会话还在建」和「真的插不了」
    func hasSession(width: Int, height: Int) -> Bool {
        sessionLock.lock()
        defer { sessionLock.unlock() }

        return preparingSize == nil && isCurrentSize(width: width, height: height)
    }

    /// 这个尺寸的会话；对不上、还没有、或者正有会话在后台建立时返回 nil，
    /// 并（在没有别的会话正在建立时）安排在后台建一个。
    /// 建立期间不发起插值：新会话发布的同一时刻，旧会话会在会话队列上被结束
    private func currentSession(width: Int, height: Int) -> Session? {
        sessionLock.lock()
        defer { sessionLock.unlock() }

        if preparingSize == nil, isCurrentSize(width: width, height: height), let session {
            return session
        }

        let isAlreadyPreparing = preparingSize?.width == width && preparingSize?.height == height
        if !isAlreadyPreparing {
            preparingSize = (width, height)
            sessionQueue.async { [self] in prepareSession(width: width, height: height) }
        }
        return nil
    }

    /// 调用方已经拿着 sessionLock
    private func isCurrentSize(width: Int, height: Int) -> Bool {
        session?.size.width == width && session?.size.height == height
    }

    /// 只在会话队列上调用。Apple 的头文件写明：加载模型可能比一帧还久，别在渲染管线上等它。
    private func prepareSession(width: Int, height: Int) {
        #if targetEnvironment(simulator)
        return
        #else
        // 排到这儿的时候，渲染队列要的可能已经是别的尺寸，或者什么都不要了（流被重置过）
        guard isPreparing(width: width, height: height) else { return }

        guard
            let configuration = VTLowLatencyFrameInterpolationConfiguration(
                frameWidth: width,
                frameHeight: height,
                numberOfInterpolatedFrames: 1
            )
        else {
            finishPreparing()
            return
        }

        var poolAttributes: CFDictionary?
        guard
            CVPixelBufferCreateResolvedAttributesDictionary(
                nil,
                [
                    [
                        kCVPixelBufferPixelFormatTypeKey: Self.pixelFormat,
                        kCVPixelBufferWidthKey: width,
                        kCVPixelBufferHeightKey: height,
                    ] as CFDictionary,
                    Self.cfDictionary(configuration.destinationPixelBufferAttributes),
                ] as CFArray,
                &poolAttributes
            ) == kCVReturnSuccess,
            let poolAttributes
        else {
            finishPreparing()
            return
        }

        let processor = VTFrameProcessor()
        do {
            Self.prepareLock.lock()
            defer { Self.prepareLock.unlock() }
            try processor.startSession(configuration: configuration)
        } catch {
            if sessionFailureReport.fire() {
                log.error(
                    "Interpolation session failed: \(String(describing: error), privacy: .public)"
                )
            }
            finishPreparing()
            return
        }

        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, poolAttributes, &pool) == kCVReturnSuccess, let pool
        else {
            processor.endSession()
            finishPreparing()
            return
        }

        // 发布给渲染队列。期间流要是被重置过、之后也没有同尺寸的新请求，这个会话就没人要了，当场结束
        sessionLock.lock()
        if isPreparingLocked(width: width, height: height) {
            let replaced = session
            session = Session(size: (width, height), outputPool: pool, processor: processor)
            preparingSize = nil
            sessionLock.unlock()
            // 上一个尺寸的会话现在没人用了
            replaced?.processor.endSession()
        } else {
            sessionLock.unlock()
            processor.endSession()
        }
        #endif
    }

    private func isPreparing(width: Int, height: Int) -> Bool {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return isPreparingLocked(width: width, height: height)
    }

    /// 调用方已经拿着 sessionLock
    private func isPreparingLocked(width: Int, height: Int) -> Bool {
        preparingSize?.width == width && preparingSize?.height == height
    }

    /// 这次建立没有成功（建不了配置、加载失败）：让后面的帧可以再试
    private func finishPreparing() {
        sessionLock.lock()
        preparingSize = nil
        sessionLock.unlock()
    }

    // MARK: 缓冲池

    /// 指定像素格式、与 frame 同尺寸的缓冲区，来自按「格式 + 尺寸」复用的缓冲池。
    private func pooledBuffer(format: OSType, like frame: CVPixelBuffer) -> CVPixelBuffer? {
        let key = PoolKey(
            format: format,
            width: CVPixelBufferGetWidth(frame),
            height: CVPixelBufferGetHeight(frame)
        )

        return poolsLock.withLock { () -> CVPixelBuffer? in
            if taggingPools[key] == nil {
                let attributes: [CFString: Any] = [
                    kCVPixelBufferPixelFormatTypeKey: format,
                    kCVPixelBufferWidthKey: key.width,
                    kCVPixelBufferHeightKey: key.height,
                    kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
                ]
                var pool: CVPixelBufferPool?
                guard
                    CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
                        == kCVReturnSuccess, let pool
                else { return nil }

                taggingPools[key] = pool
            }

            var buffer: CVPixelBuffer?
            guard let pool = taggingPools[key],
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess
            else { return nil }

            return buffer
        }
    }

    /// 两个平面原样拷贝。420f 与 420v 的平面布局相同，只有范围标签不同。
    /// 两边步长一样时整个平面一次拷完；不一样（有一边每行带填充）才一行一行来
    private static func copyPlanes(from source: CVPixelBuffer, to destination: CVPixelBuffer)
        -> Bool
    {
        let isSourceLocked = CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess
        let isDestinationLocked = CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess
        defer {
            if isDestinationLocked { CVPixelBufferUnlockBaseAddress(destination, []) }
            if isSourceLocked { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        }
        guard isSourceLocked, isDestinationLocked else { return false }

        for plane in 0..<CVPixelBufferGetPlaneCount(source) {
            guard let sourceAddress = CVPixelBufferGetBaseAddressOfPlane(source, plane),
                let destinationAddress = CVPixelBufferGetBaseAddressOfPlane(destination, plane)
            else { return false }

            let sourceStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
            let destinationStride = CVPixelBufferGetBytesPerRowOfPlane(destination, plane)
            let rows = CVPixelBufferGetHeightOfPlane(source, plane)

            if sourceStride == destinationStride {
                memcpy(destinationAddress, sourceAddress, rows * sourceStride)
                continue
            }

            let bytesPerRow = min(sourceStride, destinationStride)
            for row in 0..<rows {
                memcpy(
                    destinationAddress + row * destinationStride,
                    sourceAddress + row * sourceStride,
                    bytesPerRow
                )
            }
        }

        return true
    }

    /// configuration 给出的属性是 [String: any Sendable]，需转成可桥接到 CFDictionary 的形式
    private static func cfDictionary(_ attributes: [String: any Sendable]) -> CFDictionary {
        attributes.reduce(into: [String: Any]()) { $0[$1.key] = $1.value } as CFDictionary
    }
}
