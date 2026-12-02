//
//  StreamRenderer.swift
//  StreamKit
//
//  Created by Jiawen Sun on 2026/09/28.
//

import CoreImage
import CoreVideo
import Foundation
import Metal
import QuartzCore
import os

public final class StreamRenderer: VideoFrameReceiving, @unchecked Sendable {
    private struct PendingState {
        var onFirstFrame: (@Sendable () -> Void)?

        var frames: [DecodedFrame] = []
        var isDrainScheduled = false
        var enhancements = RenderEnhancements(
            isUpscaling: false,
            sharpening: 0,
            fit: .fit,
            isToneMappingHDR: false
        )
        var drawableSize = CGSize.zero
        var displayMs: Double?
        var upscaledTo: CGSize?
        var lastFrame: LastFrame?
    }

    public let systemVideoPresenter: SystemVideoPresenter

    private let keepsLastFrame: Bool
    private let frameEnhancer: FrameEnhancer
    private let framePipeline: FramePipeline?
    private let queue = DispatchQueue(label: "StreamKit.render", qos: .userInteractive)
    private let lock = OSAllocatedUnfairLock<PendingState>(initialState: PendingState())
    private let log = Logger(category: .render)

    /// 渲染队列的负载汇总，每 5 秒写成一条日志。只在渲染队列上读写。
    private struct RenderReport {
        static let interval: Duration = .seconds(5)

        var start = ContinuousClock.now
        var shownFrames = 0
        var pipelineFrames = 0
        var pipelineDuration: Duration = .zero
        var enhancedFrames = 0
        var enhanceDuration: Duration = .zero
        /// 开着补帧、但渲染队列过载而没有补的帧
        var overloadSkips = 0
    }

    private var renderReport = RenderReport()
    private var renderLoad = RenderLoad()

    /// 每秒真正上屏的新画面数（真实帧 + 合成帧；重复帧被丢弃，不计）。
    /// 渲染队列上记账，发布一份副本给面板线程读——「帧率」一行是解码帧率，看不出画面是否在变
    private struct PictureStats: Sendable {
        var changedPerSecond: Double = 0
        var worstSecond = 0
    }
    private let pictureStats = OSAllocatedUnfairLock(initialState: PictureStats())
    private var shownBuckets: [(second: Int, count: Int)] = []

    public var upscaledTo: CGSize? {
        lock.withLock { $0.upscaledTo }
    }

    public var isToneMapping: Bool {
        lock.withLock { $0.enhancements.isToneMappingHDR }
    }

    /// 补帧开关打开，而且这台机器支持插值。排帧器据此放宽缓冲上限
    public var isInterpolating: Bool {
        framePipeline?.isInterpolationCapable == true
            && lock.withLock { $0.enhancements.isInterpolating }
    }

    public var displayLatencyMs: Double? {
        lock.withLock { $0.displayMs }
    }

    /// 补帧累计计数；补帧开关关闭或管线不可用时为 nil
    public var interpolationCounters: FrameInterpolationCounters? {
        guard let framePipeline, lock.withLock({ $0.enhancements.isInterpolating }) else {
            return nil
        }

        var counters = framePipeline.counters
        let pictures = pictureStats.withLock { $0 }
        counters.changedPicturesPerSecond = pictures.changedPerSecond
        counters.worstSecondPictures = pictures.worstSecond
        return counters
    }

    @MainActor
    public init?(keepsLastFrame: Bool) {
        guard let device = MTLCreateSystemDefaultDevice(),
            let frameEnhancer = FrameEnhancer(metalDevice: device)
        else { return nil }

        systemVideoPresenter = SystemVideoPresenter()
        self.keepsLastFrame = keepsLastFrame
        self.frameEnhancer = frameEnhancer

        // 补帧管线（GPU 统计或 VT 插值不可用时为 nil，插帧开关自动直通）
        if let library = try? device.makeDefaultLibrary(bundle: .module) {
            let calculator = FrameStatsCalculator(metalDevice: device, library: library)
            let interpolator = FrameInterpolator()
            self.framePipeline = FramePipeline(
                statsCalculator: calculator,
                interpolator: interpolator
            )
        } else {
            self.framePipeline = nil
        }
    }

    public func notifyFirstFrame(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { $0.onFirstFrame = handler }
    }

    public func setEnhancements(_ enhancements: RenderEnhancements) {
        lock.withLock { $0.enhancements = enhancements }
    }

    public func setDrawableSize(_ size: CGSize) {
        guard size.width >= 1, size.height >= 1 else { return }

        lock.withLock { $0.drawableSize = size }
    }

    public func render(_ pixelBuffer: CVPixelBuffer, timing: DecodedFrameTiming) {
        if keepsLastFrame {
            let lastFrame = LastFrame(pixelBuffer: pixelBuffer)
            lock.withLock { $0.lastFrame = lastFrame }
        }

        #if os(visionOS) || os(tvOS)
        let shownAt = systemVideoPresenter.enqueue(pixelBuffer, timing: timing)
        recordDisplayLatency((shownAt - timing.arrival) * 1000)

        fireFirstFrame()
        #else
        schedule(DecodedFrame(pixelBuffer: pixelBuffer, timing: timing))
        #endif
    }

    private func recordDisplayLatency(_ milliseconds: Double) {
        guard milliseconds >= 0, milliseconds < 1000 else { return }

        let latencySmoothing = 0.1

        lock.withLock { state in
            state.displayMs =
                state.displayMs.map { $0 + (milliseconds - $0) * latencySmoothing } ?? milliseconds
        }
    }

    private func fireFirstFrame() {
        let onFirstFrame = lock.withLock { state in
            defer { state.onFirstFrame = nil }

            return state.onFirstFrame
        }
        onFirstFrame?()
    }

    private func schedule(_ frame: DecodedFrame) {
        let maximumPendingFrames = maximumPendingFrames
        let shouldSchedule = lock.withLock { state in
            state.frames.append(frame)

            if state.frames.count > maximumPendingFrames {
                state.frames.removeFirst()
            }

            guard !state.isDrainScheduled else { return false }

            state.isDrainScheduled = true
            return true
        }

        if shouldSchedule {
            queue.async { [self] in drainPending() }
        }
    }

    private func drainPending() {
        while let (frame, enhancements, drawableSize) = nextPendingFrame() {
            autoreleasepool {
                present(frame, enhancements: enhancements, drawableSize: drawableSize)
            }
        }
    }

    private func nextPendingFrame() -> (DecodedFrame, RenderEnhancements, CGSize)? {
        lock.withLock { state in
            guard !state.frames.isEmpty else {
                state.isDrainScheduled = false

                return nil
            }

            return (state.frames.removeFirst(), state.enhancements, state.drawableSize)
        }
    }

    private func present(
        _ frame: DecodedFrame,
        enhancements: RenderEnhancements,
        drawableSize: CGSize
    ) {
        let started = ContinuousClock.now
        let wantsInterpolation =
            enhancements.isInterpolating && framePipeline?.isInterpolationCapable == true
        // 渲染队列已经满负荷时这一帧不补（见 RenderLoad）：补一对要多花十几毫秒，越补越落后。
        // 队列积压（还有几帧没处理）时更要立刻停：等 250 毫秒的窗口结算再停，甩头那种突发里
        // 积压队列已经丢了一秒的帧（2026-11-25 真机实测）
        let pendingFrames = lock.withLock { $0.frames.count }
        let interpolate =
            wantsInterpolation && !renderLoad.isOverloaded && pendingFrames <= maximumPendingBacklog
        if wantsInterpolation, !interpolate {
            renderReport.overloadSkips += 1
            framePipeline?.countOverloadSkip()
        }
        let outputs: [FramePipeline.Output]
        /// 真实帧增强好的那一份。插帧要十几毫秒，这段时间把真实帧的画面增强做掉：
        /// 省下渲染队列的时间（超分开着时每对帧省约 7 毫秒，不然 30 帧内容下队列会积压），
        /// 中间帧一出来也只剩它自己的增强
        var enhancedRealFrame: CVPixelBuffer?
        if wantsInterpolation {
            // 过载时 interpolate 是 false：还是过一遍管线，只是不插值。
            // 管线会忘掉之前的帧，恢复之后第一帧重新当参考
            outputs =
                framePipeline?.process(
                    frame,
                    interpolate: interpolate,
                    whileInterpolating: { _ in
                        let enhanceStarted = ContinuousClock.now
                        enhancedRealFrame = enhanced(
                            frame.pixelBuffer,
                            enhancements: enhancements,
                            drawableSize: drawableSize
                        )
                        if let enhancedRealFrame, enhancedRealFrame !== frame.pixelBuffer {
                            renderReport.enhancedFrames += 1
                            renderReport.enhanceDuration += ContinuousClock.now - enhanceStarted
                        }
                    }
                ) ?? []
        } else {
            outputs = [
                FramePipeline.Output(
                    pixelBuffer: frame.pixelBuffer,
                    timing: frame.timing,
                    isSynthetic: false
                )
            ]
        }
        renderReport.pipelineFrames += interpolate ? 1 : 0
        renderReport.pipelineDuration += interpolate ? ContinuousClock.now - started : .zero

        for output in outputs {
            display(
                output,
                enhancements: enhancements,
                drawableSize: drawableSize,
                prepared: output.isSynthetic ? nil : enhancedRealFrame
            )
        }

        renderReport.shownFrames += outputs.count
        recordShownPictures(outputs.count)
        let finished = ContinuousClock.now
        renderLoad.add(finished - started, at: finished)
        logRenderReportIfNeeded()
    }

    /// 记这一秒上屏了多少张新画面；跨秒时发布「上一秒」和最近 60 秒里的最低值。
    /// 第一段不完整的秒不计入最低值（流刚开始时只过了半秒，会被当成掉坑）
    private func recordShownPictures(_ count: Int) {
        guard count > 0 else { return }

        let second = Int(CACurrentMediaTime())
        if let last = shownBuckets.last, last.second == second {
            shownBuckets[shownBuckets.count - 1].count += count
            return
        }

        shownBuckets.append((second, count))
        let completed = shownBuckets.dropLast()
        if let latest = completed.last {
            let considered = completed.count > 1 ? completed.dropFirst() : completed
            let worst = considered.map(\.count).min() ?? latest.count
            pictureStats.withLock {
                $0 = PictureStats(changedPerSecond: Double(latest.count), worstSecond: worst)
            }
        }
        let oldest = second - 60
        shownBuckets.removeAll { $0.second <= oldest }
    }

    /// 渲染队列的负载每 5 秒写一条日志。info 级不落盘，要用 `log stream --level info` 看。
    private func logRenderReportIfNeeded() {
        guard ContinuousClock.now - renderReport.start >= RenderReport.interval else { return }

        let pictures = pictureStats.withLock { $0 }
        let line =
            "Render 5s: shown \(renderReport.shownFrames) | "
            + "changed \(Int(pictures.changedPerSecond.rounded()))/s, worst 1s \(pictures.worstSecond) | "
            + "pipeline \(renderReport.pipelineFrames) frames, "
            + "\(renderReport.pipelineDuration / .milliseconds(1)) ms | "
            + "enhance \(renderReport.enhancedFrames) frames, "
            + "\(renderReport.enhanceDuration / .milliseconds(1)) ms | "
            + "overload-skip \(renderReport.overloadSkips)"
        log.info("\(line, privacy: .public)")

        renderReport = RenderReport()
    }

    /// - Parameter prepared: 已经增强过的真实帧（补帧时在等插值期间做好的）；没做过的现在做
    private func display(
        _ output: FramePipeline.Output,
        enhancements: RenderEnhancements,
        drawableSize: CGSize,
        prepared: CVPixelBuffer? = nil
    ) {
        let enhanceStarted = ContinuousClock.now
        guard
            let enhancedBuffer = prepared
                ?? enhanced(
                    output.pixelBuffer,
                    enhancements: enhancements,
                    drawableSize: drawableSize
                )
        else { return }

        // 没有做任何增强时原缓冲区被原样返回
        if prepared == nil, enhancedBuffer !== output.pixelBuffer {
            renderReport.enhancedFrames += 1
            renderReport.enhanceDuration += ContinuousClock.now - enhanceStarted
        }

        recordUpscaledSize(of: enhancedBuffer, from: output.pixelBuffer)

        let shownAt = systemVideoPresenter.enqueue(
            enhancedBuffer,
            timing: DecodedFrameTiming(
                rtpTimestamp: output.timing.rtpTimestamp,
                arrival: CACurrentMediaTime()
            )
        )
        // 中间帧比后一张真实帧早半个帧间隔上屏，算出来的延迟天生小一截；
        // 面板要的是最新那张画面（真实帧）从到达到上屏的时间
        if !output.isSynthetic {
            recordDisplayLatency((shownAt - output.timing.arrival) * 1000)
        }

        fireFirstFrame()
    }

    private func enhanced(
        _ pixelBuffer: CVPixelBuffer,
        enhancements: RenderEnhancements,
        drawableSize: CGSize
    ) -> CVPixelBuffer? {
        let isUpscaling = enhancements.isUpscaling && frameEnhancer.supportsUpscaling
        let sharpeningThreshold: Float = 0.001
        let isSharpening = enhancements.sharpening > sharpeningThreshold
        let isEnhancing = isUpscaling || isSharpening || enhancements.isToneMappingHDR
        guard isEnhancing else { return pixelBuffer }

        let request = EnhancementRequest(
            isUpscaling: isUpscaling,
            sharpening: isSharpening ? enhancements.sharpening : 0,
            fit: enhancements.fit,
            isToneMappingHDR: enhancements.isToneMappingHDR,
            drawableSize: drawableSize
        )
        return frameEnhancer.enhance(pixelBuffer, request: request)
    }

    private func recordUpscaledSize(of output: CVPixelBuffer, from input: CVPixelBuffer) {
        let size = CGSize(
            width: CVPixelBufferGetWidth(output),
            height: CVPixelBufferGetHeight(output)
        )
        let upscaledTo = size.width > CGFloat(CVPixelBufferGetWidth(input)) ? size : nil
        lock.withLock { $0.upscaledTo = upscaledTo }
    }

    private var maximumPendingFrames: Int { 6 }
    /// 队列里压着这么多帧没处理就不再补帧（本帧已经出队，不算在内）。正常 30 帧内容处理完队列就空了，
    /// 只有处理速度真的追不上来才会积压到这个数
    private var maximumPendingBacklog: Int { 2 }

    public func lastFrameImage() -> CGImage? {
        guard let buffer = lock.withLock({ $0.lastFrame })?.pixelBuffer else { return nil }

        let image = CIImage(cvPixelBuffer: buffer)
        let lastFrameMaximumWidth: CGFloat = 640
        let scale = min(1, lastFrameMaximumWidth / image.extent.width)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return CIContext().createCGImage(scaled, from: scaled.extent)
    }

    public func clear() {
        lock.withLock { $0.lastFrame = nil }
        #if os(visionOS) || os(tvOS)
        systemVideoPresenter.clear()
        #else
        lock.withLock { $0.frames.removeAll() }

        queue.async { [self] in
            systemVideoPresenter.clear()
            frameEnhancer.clear()
            framePipeline?.clear()
            renderLoad = RenderLoad()
            shownBuckets.removeAll()
            pictureStats.withLock { $0 = PictureStats() }
        }
        #endif
    }
}
