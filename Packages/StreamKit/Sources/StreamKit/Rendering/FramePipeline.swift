//
//  FramePipeline.swift
//  StreamKit
//
//  30fps→60fps 补帧管线：去重判定 + VT 低延迟插值 + 中点 RTP 合成。
//  仅在 StreamKit.render 串行队列上调用（与 FrameEnhancer 相同的线程约定）。
//
//  处理顺序（对每个解码帧）：
//  1. FrameStatsCalculator 计算与上一真实帧的差异统计（Metal）
//  2. FrameDeduplicator 判定：全黑（直通并成为参考）/重复（丢弃）/真实
//  3. InterpolationCadence 判定本对帧是否值得插值（30fps 内容才插，真 60fps 直通；切镜不插）
//  4. FrameInterpolator 生成 0.5 相位中点帧（VideoToolbox ML，跑在神经/媒体引擎上）
//  5. 输出顺序：[中点帧(midRTP), 真实帧(原RTP)]——PTS 制下自然形成等步长节奏
//
//  2026-11-30 应用户决定回退：自研外推/竞选合成（panSynthesize，代码保留未删）在真实画面上
//  仍有撕裂，恢复上游的同步 VT 架构——真实帧同步等待插帧（10~20 毫秒，节拍缓冲吸收），
//  中点帧排进 t1、t2 之间它本来的槽位，时间对齐；用户接受这个延迟。
//
//  插值关闭时完全旁路（去重只在插值开启时有意义，否则会白白掉帧），并且忘掉之前看过的帧。
//

import CoreVideo
import Foundation
import os

/// 补帧管线的累计计数（自流开始或上次重置起），供统计面板读取
public struct FrameInterpolationCounters: Sendable, Equatable {
    /// 生成的中点插值帧数
    public var interpolatedFrames = 0
    /// 被判定为重复帧而丢弃的帧数
    public var duplicateFramesDropped = 0
    /// 开着补帧、但渲染队列过载而没有过补帧管线的帧数——真实帧和重复帧都算（过载时不做判重），大约是没补的对数的两倍。
    /// 测试用，面板不显示
    var overloadSkips = 0
    /// 其中按量到的位移搬前一张生成的中间帧数（休眠字段：panSynthesize 路线已回退，恒为 0）
    var pannedFrames = 0
    /// 拒绝补帧的帧对数（休眠字段：拒绝路径已回退，恒为 0）
    var flickSkips = 0
    /// 最近一秒真正上屏的新画面数（真实帧 + 合成帧；重复帧被丢弃，不计入）。
    /// 由渲染器按秒统计后填入——「帧率」一行是解码帧率，这个才是画面真正在变的速率
    public var changedPicturesPerSecond: Double = 0
    /// 最近 60 秒里最低的 1 秒新画面数（1% low 的直观替代，看节奏有没有掉坑）
    public var worstSecondPictures = 0

    public init() {}
}

final class FramePipeline {
    struct Output {
        let pixelBuffer: CVPixelBuffer
        let timing: DecodedFrameTiming
        let isSynthetic: Bool
    }

    private let statsCalculator: FrameStatsCalculator?
    private let interpolator: FrameInterpolator?
    private let deduplicator = FrameDeduplicator()
    private var cadence = InterpolationCadence()
    private var previousRealBuffer: CVPixelBuffer?
    /// 参考帧的 420v 副本和它对应的原帧。插值器只吃 420v：这一轮拷的「当前帧」下一轮就是「前一帧」，
    /// 留着下一轮直接用，不用再拷一遍。参考帧换了（切镜、黑帧）自然就对不上，重新拷
    private var videoRangeReference: (frame: CVPixelBuffer, copy: CVPixelBuffer)?
    /// 补帧这条路上记着帧的历史（参考帧、节奏）。关掉开关、渲染队列过载之后，下一帧要把这些忘掉
    private var isTracking = false
    /// 上一个解码帧的 RTP（不分判定结果），用来在逐帧日志里记帧间隔
    private var previousRTP: UInt32?
    /// 上一帧是全黑帧：黑屏结束后内容回归的那一对不插值——参考是黑帧，
    /// 中点会是一张暗淡混合帧；内容回归表现为纯亮度抬升，切镜判定认不出它
    private var previousWasBlack = false
    /// 已经报告过的输入像素格式（变化时才写日志）
    private var reportedInputFormat: OSType?
    /// 已经报告过的不支持格式（同一种只写一次）
    private var reportedSkippedFormat: OSType?
    private let log = Logger(category: .render)

    /// 诊断计数（供统计面板读取）。写入只发生在渲染队列上，读取来自任意线程，所以加锁
    private let counterLock = OSAllocatedUnfairLock(initialState: FrameInterpolationCounters())

    var counters: FrameInterpolationCounters { counterLock.withLock { $0 } }

    func countOverloadSkip() {
        counterLock.withLock { $0.overloadSkips += 1 }
    }

    /// 判定分布与耗时的诊断汇总，每 5 秒写成一条日志。只在渲染队列上读写。
    private struct Report {
        static let interval: Duration = .seconds(5)

        var start = ContinuousClock.now
        var frames = 0
        var duplicates = 0
        var blacks = 0
        /// 判为真实帧的原因：运动门，或亮度阈值没过（后者含切镜）
        var motionReals = 0
        var lumaReals = 0
        var cuts = 0
        var interpolated = 0
        /// 真实帧没有插值的原因：RTP 步长不在区间内或切镜 / 插值器没有出帧
        var cadenceSkips = 0
        var interpolationFailures = 0
        /// 插值会话还在后台建立，这一帧来不及插（流刚开始、换分辨率之后）。不是失败
        var pendingSessions = 0
        var statsFailures = 0
        var statsDuration: Duration = .zero
        var conversionDuration: Duration = .zero
        var interpolationDuration: Duration = .zero
        /// 亮度阈值判真的帧里，活跃块数的最小值和平均亮度差的最大值（看离重复判定有多远）
        var fewestActiveTiles = Int.max
        var largestMeanDiff: Double = 0
        /// 运动门判真的帧里解释比例的最小值、判重的帧里的最大值（看两边离门槛有多远）
        var fewestMotionExplained = Double.infinity
        var largestDupExplained: Double = 0
        var lastStats: FrameDiffStats?
    }

    private var report = Report()

    var isInterpolationCapable: Bool {
        statsCalculator != nil && interpolator != nil
    }

    init(statsCalculator: FrameStatsCalculator?, interpolator: FrameInterpolator?) {
        self.statsCalculator = statsCalculator
        self.interpolator = interpolator
    }

    /// 处理一个解码帧，返回 0（丢弃）/1（直通）/2（中点+真实）个待显示帧。
    ///
    /// 插值要十几毫秒。发起之后、等结果之前会调用一次 whileInterpolating：真实帧不依赖插值结果，
    /// 渲染器利用这段时间先把它的画面增强做掉，中间帧一出来就只剩它自己的增强
    func process(
        _ frame: DecodedFrame,
        interpolate: Bool,
        whileInterpolating: (FrameInterpolator.Interpolation) -> Void = { _ in }
    ) -> [Output] {
        let passthrough = Output(
            pixelBuffer: frame.pixelBuffer,
            timing: frame.timing,
            isSynthetic: false
        )

        // 插值关闭，或这台机器不支持插值：管线完全旁路
        guard interpolate, isInterpolationCapable else {
            stopTracking()
            return [passthrough]
        }

        // 流不是 8-bit 双平面 YCbCr（420v / 420f；统计阈值只按 8-bit 刻度标定）：同样旁路。
        // 要留下记录，否则面板一直显示 0，看不出管线根本没跑
        let inputFormat = CVPixelBufferGetPixelFormatType(frame.pixelBuffer)
        guard FrameInterpolator.isInterpolationInput(inputFormat) else {
            stopTracking()
            reportSkippedFormat(inputFormat)
            return [passthrough]
        }
        isTracking = true

        if inputFormat != reportedInputFormat {
            reportedInputFormat = inputFormat
            let size =
                "\(CVPixelBufferGetWidth(frame.pixelBuffer))×\(CVPixelBufferGetHeight(frame.pixelBuffer))"
            let message = "Interpolation input: pixel format \(fourCC(inputFormat)), \(size)"
            log.info("\(message, privacy: .public)")
        }

        defer {
            report.frames += 1
            logReportIfNeeded()
        }

        guard let previous = previousRealBuffer else {
            // 第一帧没有可比的前一帧，直接当参考；但要登记进判重器和节奏判定，否则第二帧会被判重器
            // 当成「首帧」无条件放行（重复帧也上屏），第一对真实帧也不会插值
            deduplicator.acceptAsReference()
            _ = cadence.add(realRTP: frame.timing.rtpTimestamp)
            previousRealBuffer = frame.pixelBuffer
            return [passthrough]
        }

        // GPU 统计失败时安全兜底：当真实帧直通，仍更新参考
        guard let statsCalculator else {
            previousRealBuffer = frame.pixelBuffer
            return [passthrough]
        }
        let statsStarted = ContinuousClock.now
        guard
            let stats = statsCalculator.stats(
                candidate: frame.pixelBuffer,
                reference: previous,
                tileThreshold: Float(deduplicator.config.tileDiffThreshold),
                strongThreshold: Float(deduplicator.config.strongTileThreshold)
            )
        else {
            report.statsFailures += 1
            previousRealBuffer = frame.pixelBuffer
            return [passthrough]
        }
        let statsDuration = ContinuousClock.now - statsStarted
        report.statsDuration += statsDuration

        // 逐帧原始数据（debug 级，不落盘）：调阈值、看帧节拍时用 `log stream --level debug` 收。
        // 默认关着：字符串构造（4 个 String(format:) 加拼接，约 5 微秒）只在真要输出时才做
        var verdict = "black"
        var conversionDuration: Duration = .zero
        var interpolationDuration: Duration = .zero
        defer {
            let rtpDelta = Int32(
                bitPattern: frame.timing.rtpTimestamp &- (previousRTP ?? frame.timing.rtpTimestamp)
            )
            previousRTP = frame.timing.rtpTimestamp
            if log.isEnabled(type: .debug) {
                let line =
                    "Frame \(verdict): a \(stats.activeTiles) s \(stats.strongTiles) "
                    + "m \(String(format: "%.4f", stats.meanDiff)) "
                    + "l \(String(format: "%.4f", stats.meanLumaDelta)) "
                    + "shift \(stats.motion.shiftX),\(stats.motion.shiftY) "
                    + "expl \(String(format: "%.2f", stats.motion.explained)) "
                    + "maxLuma \(String(format: "%.3f", stats.maxLuma)) rtpΔ \(rtpDelta) "
                    + "stats \(statsDuration / .microseconds(1))µs "
                    + "convert \(conversionDuration / .microseconds(1))µs "
                    + "interp \(interpolationDuration / .microseconds(1))µs"
                log.debug("\(line, privacy: .public)")
            }
        }

        switch deduplicator.classify(stats) {
        case .allBlack:
            // 黑帧原样上屏（加载黑屏不该定格在上一帧），并且成为参考：显示端现在显示的就是它，
            // 参考若还停在黑屏前的内容，黑屏结束后画面与之前相同时会被判为重复帧，屏幕就一直停在黑屏
            report.blacks += 1
            previousRealBuffer = frame.pixelBuffer
            previousWasBlack = true
            return [passthrough]

        case .duplicate:
            verdict = "dup"
            report.duplicates += 1
            report.largestDupExplained = max(report.largestDupExplained, stats.motion.explained)
            counterLock.withLock { $0.duplicateFramesDropped += 1 }
            return []

        case .real(let sceneCut):
            let isMotionReal = stats.motion.explained >= deduplicator.config.motionGate
            verdict = sceneCut ? "cut" : (isMotionReal ? "real-motion" : "real")
            if isMotionReal {
                report.motionReals += 1
                report.fewestMotionExplained = min(
                    report.fewestMotionExplained,
                    stats.motion.explained
                )
            } else {
                report.lumaReals += 1
                report.fewestActiveTiles = min(report.fewestActiveTiles, stats.activeTiles)
                report.largestMeanDiff = max(report.largestMeanDiff, stats.meanDiff)
            }
            if sceneCut { report.cuts += 1 }
            report.lastStats = stats
            previousRealBuffer = frame.pixelBuffer

            let wasBlack = previousWasBlack
            previousWasBlack = false
            let decision = cadence.add(realRTP: frame.timing.rtpTimestamp, isSceneCut: sceneCut)
            // 切镜对不插值（内容跳变，中点帧必然伪影）；非切镜的超长间隔由 cadence 照插
            // （去重剥帧挖的洞）；黑帧后的头一对也不插（参考是黑帧，中点是暗淡混合帧）。
            // 这里拦下的记 cadenceSkips
            guard decision.emitInterpolated, !sceneCut, !wasBlack, let interpolator else {
                report.cadenceSkips += 1
                return [passthrough]
            }

            // 插值器只吃 420v：解码帧若是 420f，先把平面原样拷进 420v 缓冲区
            let conversionStarted = ContinuousClock.now
            let previousInput = videoRangeCopy(of: previous, by: interpolator)
            let sourceInput = interpolator.asVideoRange(frame.pixelBuffer)
            // 流本来就是 420v 时 asVideoRange 原样返回，没有副本可留
            videoRangeReference =
                sourceInput === frame.pixelBuffer ? nil : (frame.pixelBuffer, sourceInput)
            conversionDuration = ContinuousClock.now - conversionStarted
            report.conversionDuration += conversionDuration

            guard
                let interpolation = interpolator.startMidpoint(
                    previous: previousInput,
                    source: sourceInput
                )
            else {
                // 会话还在后台建（流刚开始、刚换分辨率）：这一帧不插值，不算失败。
                // 会话恰好在这之后才建好的那一两帧会被记成失败，只影响日志
                let width = CVPixelBufferGetWidth(frame.pixelBuffer)
                let height = CVPixelBufferGetHeight(frame.pixelBuffer)
                if interpolator.hasSession(width: width, height: height) {
                    report.interpolationFailures += 1
                } else {
                    report.pendingSessions += 1
                }
                return [passthrough]
            }

            // 这十几毫秒里 GPU 插它的，调用方可以趁机把真实帧的画面增强做掉
            whileInterpolating(interpolation)
            verdict += "-interp"

            // 同步等待插帧（用户决定：接受 10~20 毫秒，换 Apple 官方插值的质量与时间对齐——
            // 中点帧的槽位就在 t1、t2 之间，节拍缓冲把这段等待吸收进上屏节奏）
            guard
                let interpolated = interpolation.wait(),
                let midpoint = interpolator.matchingFormat(
                    of: interpolated,
                    source: frame.pixelBuffer
                )
            else {
                interpolationDuration = interpolation.duration
                report.interpolationFailures += 1
                return [passthrough]
            }
            // 只算插值自己花的时间，不把调用方趁这段时间做的事算进来
            interpolationDuration = interpolation.duration
            report.interpolationDuration += interpolationDuration
            report.interpolated += 1

            counterLock.withLock { $0.interpolatedFrames += 1 }
            return [
                Output(
                    pixelBuffer: midpoint,
                    timing: DecodedFrameTiming(
                        rtpTimestamp: decision.midRTP,
                        arrival: frame.timing.arrival
                    ),
                    isSynthetic: true
                ),
                passthrough,
            ]
        }
    }

    /// 流结束/重置：清空全部时域状态和计数，结束插值会话。
    func clear() {
        isTracking = false
        forgetFrames()
        forgetDiagnostics()
        counterLock.withLock { $0 = FrameInterpolationCounters() }
        interpolator?.clear()
    }

    /// 补帧这条路上记下的帧（参考帧、节奏）不再有意义：关掉开关、流换成了不支持的像素格式、或者渲染队列过载时调用。
    /// 计数和诊断都不动——计数是整条流的累计，只有流重置才清零；插值会话也留着，重新开始时不用再等模型加载
    private func stopTracking() {
        guard isTracking else { return }

        isTracking = false
        forgetFrames()
    }

    private func forgetFrames() {
        previousRealBuffer = nil
        videoRangeReference = nil
        previousRTP = nil
        previousWasBlack = false
        deduplicator.reset()
        cadence.reset()
    }

    /// 诊断状态（已经报告过的像素格式、5 秒统计）只在流重置时清：过载恢复、关开关再打开不该把日志截断一段
    private func forgetDiagnostics() {
        reportedInputFormat = nil
        reportedSkippedFormat = nil
        report = Report()
    }

    /// 参考帧的 420v 副本。上一轮它还是「当前帧」时拷过的话，直接用那一份
    private func videoRangeCopy(of reference: CVPixelBuffer, by interpolator: FrameInterpolator)
        -> CVPixelBuffer
    {
        if let videoRangeReference, videoRangeReference.frame === reference {
            return videoRangeReference.copy
        }

        return interpolator.asVideoRange(reference)
    }

    /// 不支持的像素格式：同一种只报告一次。
    private func reportSkippedFormat(_ format: OSType) {
        guard format != reportedSkippedFormat else { return }

        reportedSkippedFormat = format
        let message = "Interpolation skipped: unsupported pixel format \(fourCC(format))"
        log.info("\(message, privacy: .public)")
    }

    /// 判定分布和耗时每 5 秒写一条日志。info 级不落盘，要用 `log stream --level info` 看。
    private func logReportIfNeeded() {
        guard ContinuousClock.now - report.start >= Report.interval else { return }

        let fewestActiveTiles = report.fewestActiveTiles == Int.max ? 0 : report.fewestActiveTiles
        let fewestMotionExplained =
            report.fewestMotionExplained.isFinite
            ? String(format: "%.2f", report.fewestMotionExplained)
            : "–"
        let last =
            report.lastStats.map { stats in
                "active \(stats.activeTiles) strong \(stats.strongTiles) mean \(String(format: "%.4f", stats.meanDiff)) "
                    + "lumaΔ \(String(format: "%.4f", stats.meanLumaDelta)) "
                    + "shift \(stats.motion.shiftX),\(stats.motion.shiftY) "
                    + "expl \(String(format: "%.2f", stats.motion.explained)) "
                    + "maxLuma \(String(format: "%.3f", stats.maxLuma))"
            } ?? "–"

        // 分段拼好再写日志：整句放在一个表达式里类型检查会超时
        let verdicts =
            "frames \(report.frames) | dup \(report.duplicates), black \(report.blacks) | "
            + "real by motion \(report.motionReals), by luma \(report.lumaReals), cuts \(report.cuts)"
        // 估计到的内容帧率：容器帧率（面板「帧率」）和它可能差很多，验证节拍是否生效看这个
        let content =
            cadence.estimatedContentRate.map { String(format: "content %.0f fps, ", $0) } ?? ""
        let interpolation =
            "\(content)interpolated \(report.interpolated), cadence-skip \(report.cadenceSkips), "
            + "interp-fail \(report.interpolationFailures), session-pending \(report.pendingSessions), "
            + "stats-fail \(report.statsFailures) | "
            + "stats \(String(format: "%.0f", report.statsDuration / .milliseconds(1))) ms, "
            + "convert \(String(format: "%.0f", report.conversionDuration / .milliseconds(1))) ms, "
            + "interp \(String(format: "%.0f", report.interpolationDuration / .milliseconds(1))) ms"
        let lumaReals =
            "fewest active \(fewestActiveTiles), "
            + "largest mean \(String(format: "%.4f", report.largestMeanDiff))"
        let motion =
            "real min \(fewestMotionExplained), "
            + "dup max \(String(format: "%.2f", report.largestDupExplained))"

        let message =
            "Dedup 5s: \(verdicts) | \(interpolation) | luma-real: \(lumaReals) | "
            + "motion: \(motion) | last \(last)"
        log.info("\(message, privacy: .public)")

        report = Report()
    }
}

/// 像素格式的四字符码（如 420v、420f）
private func fourCC(_ format: OSType) -> String {
    String([24, 16, 8, 0].map { Character(UnicodeScalar(UInt8((format >> $0) & 0xFF))) })
}
