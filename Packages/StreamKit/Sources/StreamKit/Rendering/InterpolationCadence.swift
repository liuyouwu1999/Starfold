//
//  InterpolationCadence.swift
//  StreamKit
//
//  插帧节奏判定：根据最近若干真实帧的 RTP 间隔估计内容帧率，再决定每一对是否生成中点帧、
//  合成帧用什么 RTP 时间戳。与渲染端 FramePacer（PTS 制）协同：合成帧以 midRTP 入队，
//  PTS 自然落在两真实帧中点。
//
//  为什么不再逐对看间隔（2026-12-01）：
//  - 容器帧率和内容帧率不是一回事。Xbox 会把 30fps 的游戏封装成 48 或 60fps 的流，
//    真实帧之间的 RTP 间隔因此是「1 个或 2 个容器帧」交替出现（48 容器：1875/3750）。
//    逐对看间隔会把 1875 当成「内容已经是 48fps」跳过，结果插帧密度忽高忽低。
//  - 内容帧率自己也会变（30~60 浮动）。所以改为按最近 N 对的平均间隔估计内容周期，
//    再用「欠账」把插帧均匀分配到各对上：每对需要补 (内容周期/刷新周期 − 1) 张，
//    攒够 1 张就插一次。这样 60fps 内容不插、30fps 每对都插、40fps 隔一对插、
//    48fps 每四对插一次，输出都稳定在目标画面率。
//
//  目标画面率取 60Hz 而不是显示器最大刷新率：合成一次要十几毫秒，ProMotion 上按 120
//  补会把 GPU 压垮；而 60fps 的成片在 120Hz 屏上每张显示两次，节奏本来就是均匀的。
//
//  超过 maximumRTPDelta 的超长间隔按是否切镜分流（2026-12-01）：
//  - 切镜（调用方传入去重器的结构差判定）：内容跳变，盲插必伪影，估计清零、欠账作废。
//  - 非切镜：间隔是判重剥帧或短暂卡顿挖出来的洞，画面本身还在缓慢演变，中点帧仍成立——
//    照插；但这一对不进估计窗口（超长间隔会抬高平均周期、把估计拖向低帧率）也不动欠账。
//    真机 2026-12-01 实测：低运动场景六成时间片的估计被超长间隔反复清零，插帧塌掉。
//

import Foundation

struct InterpolationDecision: Equatable, Sendable {
    /// 是否应生成并显示中点插值帧
    var emitInterpolated: Bool
    /// 中点帧的 RTP 时间戳（仅在 emitInterpolated 时有意义）
    var midRTP: UInt32
    /// 滚动估计的内容帧率（Hz，统计用；还没有合法间隔时为 nil）
    var estimatedContentRate: Double?
}

struct InterpolationCadence: Sendable {
    /// 目标画面率（Hz）。合成一张要十几毫秒，按显示器最大刷新率补会超预算，固定 60
    var targetRate: Double

    /// 估计内容帧率用的间隔数：约半秒到一秒，既能抹平容器量化抖动，又能跟上帧率变化
    var estimateWindow: Int

    /// 超过这个 RTP 步长（90kHz，5000 = 55.6ms）视为切镜或长卡顿恢复：不插值（位移过大，盲插必伪影），
    /// 也不参与内容帧率估计
    var maximumRTPDelta: Int

    /// 小于这个步长视为异常（乱序、重复时间戳或超高帧率内容），不插值也不参与估计
    private static let minimumRTPDelta: Int64 = 500

    private(set) var previousRTP: UInt32?
    private var unwrappedPrevious: Int64 = 0
    private var unwrappedCurrent: Int64 = 0
    /// 最近若干对的合法 RTP 间隔
    private var recentDeltas: [Int64] = []
    /// 插帧欠账：每对按需要的比例累加，攒够 1 就插一张
    private var deficit: Double = 0

    init(
        targetRate: Double = 60,
        estimateWindow: Int = 12,
        maximumRTPDelta: Int = 5000
    ) {
        self.targetRate = targetRate
        self.estimateWindow = estimateWindow
        self.maximumRTPDelta = maximumRTPDelta
    }

    /// 登记一个新的已接受真实帧并返回插值决策。
    /// isSceneCut：去重器对这一帧的切镜判定（结构差）。超长间隔（> maximumRTPDelta）时用它分流：
    /// 切镜不插并清估计，非切镜照插（见文件头注释）。
    mutating func add(realRTP rtp: UInt32, isSceneCut: Bool = false) -> InterpolationDecision {
        // RTP 展开（90kHz 回绕安全，与 FramePacer.captureTime 同式）
        if let previous = previousRTP {
            unwrappedCurrent = unwrappedPrevious + Int64(Int32(bitPattern: rtp &- previous))
        } else {
            unwrappedCurrent = 0
        }
        defer {
            previousRTP = rtp
            unwrappedPrevious = unwrappedCurrent
        }

        guard let previous = previousRTP else {
            // 首帧：建立基准，不插值
            return InterpolationDecision(
                emitInterpolated: false,
                midRTP: rtp,
                estimatedContentRate: nil
            )
        }

        let delta = unwrappedCurrent - unwrappedPrevious
        guard delta >= Self.minimumRTPDelta else {
            // 负/异常小步长（乱序或重复 RTP）：不插值，也不污染估计
            return InterpolationDecision(
                emitInterpolated: false,
                midRTP: rtp,
                estimatedContentRate: estimatedContentRate
            )
        }

        guard delta <= Int64(maximumRTPDelta) else {
            // 切镜/内容跳变：不插值，估计清零（后面的内容和之前没关系），欠账作废
            if isSceneCut {
                recentDeltas.removeAll()
                deficit = 0
                return InterpolationDecision(
                    emitInterpolated: false,
                    midRTP: rtp,
                    estimatedContentRate: nil
                )
            }
            // 非切镜的超长间隔（判重剥帧/短暂卡顿挖的洞）：照插，估计与欠账都不动
            return InterpolationDecision(
                emitInterpolated: true,
                midRTP: previous &+ UInt32(truncatingIfNeeded: delta / 2),
                estimatedContentRate: estimatedContentRate
            )
        }

        recentDeltas.append(delta)
        if recentDeltas.count > estimateWindow {
            recentDeltas.removeFirst(recentDeltas.count - estimateWindow)
        }

        let contentPeriod = Double(recentDeltas.reduce(0, +)) / Double(recentDeltas.count)
        // 每对真实帧需要补几张：内容周期是刷新周期的几倍就补几减一
        let refreshPeriod = 90_000.0 / targetRate
        let wanted = contentPeriod / refreshPeriod - 1
        // 一对最多补一张（×2 架构的天花板）；内容低于 30fps 时补不满，欠账也封顶防突发。
        // 接近 1（≥0.95）时直接按 1 算：估计窗口和容器节拍不整除时，平均会在 30fps 上下抖，
        // 0.98 这类步长会让欠账隔一对才凑满，200fps 容器装 30fps 内容就会隔一插一地抖
        let step = wanted >= 0.95 ? 1 : min(max(wanted, 0), 1)
        deficit = min(deficit + step, 1)

        let emit = deficit >= 1 - 1e-9
        if emit {
            deficit = max(0, deficit - 1)
        }

        // 中点 RTP：展开域 delta ≤ 5000（上限约束），中点 ≤ 2500，
        // 直接在 UInt32 环上回绕加法即为展开域中点，回绕天然安全。
        return InterpolationDecision(
            emitInterpolated: emit,
            midRTP: previous &+ UInt32(delta / 2),
            estimatedContentRate: 90_000.0 / contentPeriod
        )
    }

    /// 流重置：清空基准。
    mutating func reset() {
        previousRTP = nil
        unwrappedPrevious = 0
        unwrappedCurrent = 0
        recentDeltas.removeAll()
        deficit = 0
    }

    /// 当前滚动估计的内容帧率（还没有合法间隔时为 nil）
    var estimatedContentRate: Double? {
        guard !recentDeltas.isEmpty else { return nil }

        return 90_000.0 / (Double(recentDeltas.reduce(0, +)) / Double(recentDeltas.count))
    }
}
