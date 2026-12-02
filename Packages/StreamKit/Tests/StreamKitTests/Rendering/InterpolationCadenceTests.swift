//
//  InterpolationCadenceTests.swift
//  StreamKit
//

import Testing

@testable import StreamKit

@Suite struct InterpolationCadenceTests {

    // MARK: 30fps 内容（RTP 步长 3000）→ 插值，中点 = r0+1500

    @Test func thirtyFpsContentInterpolates() {
        // Given
        var cadence = InterpolationCadence()

        // When: 首帧 rtp=0，次帧 rtp=3000
        _ = cadence.add(realRTP: 0)
        let decision = cadence.add(realRTP: 3000)

        // Then
        #expect(decision.emitInterpolated)
        #expect(decision.midRTP == 1500)
        #expect(decision.estimatedContentRate ?? 0 == 30)
    }

    // MARK: 真 60fps（步长 1500）→ 绝不插值

    @Test func sixtyFpsContentPassesThrough() {
        // Given
        var cadence = InterpolationCadence()

        // When: 连续 60fps 步长
        _ = cadence.add(realRTP: 0)
        var decisions: [InterpolationDecision] = []
        for step in stride(from: 1500, through: 1500 * 12, by: 1500) {
            decisions.append(cadence.add(realRTP: UInt32(step)))
        }

        // Then: 全部直通
        #expect(decisions.allSatisfy { !$0.emitInterpolated })
    }

    // MARK: 24fps（步长 3750）与 40fps（2250）→ 插值

    @Test func twentyFourAndFortyFpsInterpolate() {
        // Given
        var cadence = InterpolationCadence()

        // When: 24fps
        _ = cadence.add(realRTP: 0)
        let d24 = cadence.add(realRTP: 3750)
        // When: 40fps
        let d40 = cadence.add(realRTP: 3750 + 2250)

        // Then: 中点正确
        #expect(d24.emitInterpolated)
        #expect(d24.midRTP == 1875)
        #expect(d40.emitInterpolated)
        #expect(d40.midRTP == 3750 + 1125)
    }

    // MARK: 超大步长（> 5000）按是否切镜分流

    @Test func hugeGapAtSceneCutDoesNotInterpolateAndWipesEstimate() {
        // Given: 已估计出 30fps
        var cadence = InterpolationCadence()
        _ = cadence.add(realRTP: 0)
        _ = cadence.add(realRTP: 3000)

        // When: 切镜（内容跳变）附带 10 秒的间隔
        let decision = cadence.add(realRTP: 900_000, isSceneCut: true)

        // Then: 不插值，估计清零
        #expect(!decision.emitInterpolated)
        #expect(decision.estimatedContentRate == nil)
        // 清零后从新内容重新建立：单样本 3000 即可插（wanted=1），估计恢复 30fps
        let next = cadence.add(realRTP: 903_000, isSceneCut: false)
        #expect(next.emitInterpolated)
        #expect(next.estimatedContentRate ?? 0 == 30)
    }

    @Test func longGapWithoutSceneCutStillInterpolates() {
        // Given: 已估计出 30fps
        var cadence = InterpolationCadence()
        _ = cadence.add(realRTP: 0)
        _ = cadence.add(realRTP: 3000)

        // When: 判重剥帧留下的 4 容器帧洞（6000 > 5000 上限），画面没有跳变（非切镜）
        let decision = cadence.add(realRTP: 9000, isSceneCut: false)

        // Then: 这一对照插（中点 = 3000 与 9000 的中点 6000），估计不受这个大间隔污染、保持 30fps
        #expect(decision.emitInterpolated)
        #expect(decision.midRTP == 6000)
        #expect(decision.estimatedContentRate ?? 0 == 30)
        // 欠账也没被动过：下一个正常 3000 步长的对照常插
        let next = cadence.add(realRTP: 12000, isSceneCut: false)
        #expect(next.emitInterpolated)
        #expect(next.midRTP == 10500)
    }

    // MARK: RTP UInt32 回绕安全

    @Test func rtpWraparoundSafe() {
        // Given: 基准贴近 UInt32.max
        var cadence = InterpolationCadence()
        let base = UInt32.max - 500

        // When: 跨回绕的 30fps 步长
        _ = cadence.add(realRTP: base)
        let decision = cadence.add(realRTP: base &+ 3000)

        // Then: 中点 RTP = base + 1500（回绕后数值小，但语义正确）
        #expect(decision.emitInterpolated)
        #expect(decision.midRTP == base &+ 1500)
        // 连续性：下一对帧仍正常工作
        let next = cadence.add(realRTP: base &+ 3000 &+ 3000)
        #expect(next.emitInterpolated)
        #expect(next.midRTP == base &+ 3000 &+ 1500)
    }

    // MARK: 30fps 内容装进 48fps 容器（RTP 1875/3750 交替）→ 预热后每对都插

    @Test func thirtyFpsContentInFortyEightFpsContainerInterpolatesEveryPair() {
        // Given: 48fps 容器封装 30fps 内容，真实帧间隔在 1 个和 2 个容器帧之间交替。
        // 一个 5 对的循环：2,1,2,2,1 个容器帧，平均正好 3000（30fps）
        var cadence = InterpolationCadence()
        var rtp: UInt32 = 0
        _ = cadence.add(realRTP: rtp)

        let pattern: [UInt32] = [3750, 1875, 3750, 3750, 1875]
        var decisions: [InterpolationDecision] = []
        for index in 0..<50 {
            rtp &+= pattern[index % pattern.count]
            decisions.append(cadence.add(realRTP: rtp))
        }

        // Then: 估计窗口（12 对）装满后，每一对都插（窗口里的平均是 3000，需要补满一张）
        let warm = decisions.dropFirst(15)
        let everyPairInterpolates = warm.allSatisfy { $0.emitInterpolated }
        #expect(everyPairInterpolates)
        // 中点仍按这一对的实际间隔取半：上一帧在 3750，1875 的那对是 +937
        let shortPair = decisions.enumerated().first { $0.offset % pattern.count == 1 }
        #expect(shortPair?.element.midRTP == (3750 &+ 937))
    }

    // MARK: 原生 48fps（恒定 1875）→ 每四对插一张，补到 60

    @Test func fortyEightFpsContentInterpolatesOneInFourPairs() {
        // Given
        var cadence = InterpolationCadence()
        _ = cadence.add(realRTP: 0)

        // When: 40 对 48fps 步长
        var emitted = 0
        for step in 1...40 {
            let decision = cadence.add(realRTP: UInt32(step * 1875))
            if decision.emitInterpolated { emitted += 1 }
        }

        // Then: 每对需要补 1/4 张（1875/1500 − 1），40 对里约 10 张
        #expect((9...11).contains(emitted))
    }

    // MARK: 内容帧率在 30 与 60 之间变化 → 跟随滚动估计

    @Test func variableContentRateFollowsTheRollingEstimate() {
        // Given: 先 30fps 段，再切到 60fps 段
        var cadence = InterpolationCadence()
        var rtp: UInt32 = 0
        _ = cadence.add(realRTP: rtp)
        for _ in 0..<12 {
            rtp &+= 3000
            _ = cadence.add(realRTP: rtp)
        }

        // When: 连续 60fps 步长
        var decisions: [InterpolationDecision] = []
        for _ in 0..<20 {
            rtp &+= 1500
            decisions.append(cadence.add(realRTP: rtp))
        }

        // Then: 过渡期可能再插一两张，估计窗口装满后不再插
        #expect(decisions.suffix(6).allSatisfy { !$0.emitInterpolated })
        #expect(decisions.prefix(12).contains { $0.emitInterpolated })
    }

    // MARK: 重置

    @Test func resetRestoresBaseline() {
        // Given
        var cadence = InterpolationCadence()
        _ = cadence.add(realRTP: 0)
        _ = cadence.add(realRTP: 3000)

        // When: 断线重连
        cadence.reset()

        // Then: 新流首帧是基准帧，不插值
        let decision = cadence.add(realRTP: 5_000_000)
        #expect(!decision.emitInterpolated)
    }
}
