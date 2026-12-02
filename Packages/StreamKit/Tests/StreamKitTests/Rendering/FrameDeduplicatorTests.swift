//
//  FrameDeduplicatorTests.swift
//  StreamKit
//

import Testing

@testable import StreamKit

// 供测试构造的便捷入口
private func makeStats(
    active: Int = 0,
    strong: Int = 0,
    mean: Double = 0,
    lumaDelta: Double = 0,
    motion: FrameMotion = FrameMotion(),
    maxLuma: Double = 1
) -> FrameDiffStats {
    FrameDiffStats(
        activeTiles: active,
        strongTiles: strong,
        meanDiff: mean,
        meanLumaDelta: lumaDelta,
        motion: motion,
        maxLuma: maxLuma
    )
}

private func realStats(motion: Double) -> FrameDiffStats {
    // 一个"明显运动"的真实帧：强块充足、均值高
    makeStats(active: 900, strong: 40, mean: motion)
}

@Suite struct FrameDeduplicatorTests {

    // MARK: Windows 端原版自测场景：A,A+噪,B,B+噪（球每帧移动 24px，奇数帧 ±2/255 噪声）

    @Test func duplicateCadenceWithEncodeNoise() {
        // Given: sens=5 默认配置；运动真实帧与带量化噪声的重复帧交替
        let dedup = FrameDeduplicator()
        var verdicts: [FrameVerdict] = []

        // When: 8 帧序列 A, A+noise, B, B+noise, C, C+noise, D, D+noise
        // 真实帧：active=900 strong=40 mean=0.05
        // 重复帧：QP 细化噪声 → active=100 strong=0 mean=0.006
        for _ in 0..<4 {
            verdicts.append(dedup.classify(realStats(motion: 0.05)))
            verdicts.append(dedup.classify(makeStats(active: 100, strong: 0, mean: 0.006)))
        }

        // Then: 4 真 4 重（与 Windows 端原版自测断言一致）
        let realCount = verdicts.filter { if case .real = $0 { true } else { false } }.count
        let dupCount = verdicts.filter { if case .duplicate = $0 { true } else { false } }.count
        #expect(realCount == 4)
        #expect(dupCount == 4)
    }

    // MARK: 修复①验证：低粗对比慢摇（雪/雾/天空）不被误杀

    @Test func slowPanInLowContrastSceneSurvives() {
        // Given: 慢摇镜头扫过几乎均匀的场景——块级亮度差全低（原版规则会误判），
        //        但小位移搜索显示：画面整体挪了 2.5 像素，对齐后 92% 的帧差消失
        let dedup = FrameDeduplicator()
        let slowPanFrame = makeStats(
            active: 40,
            strong: 0,
            mean: 0.0009,
            motion: FrameMotion(explained: 0.92, shiftX: 2.5, shiftY: 0.5)
        )

        // When/Then: 运动门拦截，连续 20 帧全部判真，绝不掉帧
        for _ in 0..<20 {
            let verdict = dedup.classify(slowPanFrame)
            guard case .real = verdict else {
                Issue.record("低对比慢摇帧被误判: \(verdict)")
                return
            }
        }
    }

    @Test func shiftThatExplainsLittleDoesNotRescueAStaticFrame() {
        // Given: 画面静止，某个平移假设碰巧让帧差低了 20%——离运动门槛还远
        let dedup = FrameDeduplicator()
        _ = dedup.classify(realStats(motion: 0.05))

        // When
        let verdict = dedup.classify(
            makeStats(
                active: 100,
                strong: 0,
                mean: 0.006,
                motion: FrameMotion(explained: 0.2, shiftX: 0.5)
            )
        )

        // Then: 仍按亮度规则判为重复帧
        guard case .duplicate = verdict else {
            Issue.record("静止帧被运动门放行: \(verdict)")
            return
        }
    }

    // MARK: 修复②验证：全局闪光不触发切镜重置

    @Test func globalFlashDoesNotTriggerSceneCut() {
        // Given: 已建立参考帧
        let dedup = FrameDeduplicator()
        _ = dedup.classify(realStats(motion: 0.05))

        // When: 爆炸闪光——全局亮度抬升（meanLumaDelta=0.22），结构其实没变，
        //       原始 meanDiff 被抬到 0.24（>0.18，原版会误触发切镜重置）
        let flashFrame = makeStats(active: 1500, strong: 800, mean: 0.24, lumaDelta: 0.22)

        // Then: 增益补偿后结构差 0.02 < 0.18，不判切镜
        let verdict = dedup.classify(flashFrame)
        guard case .real(let sceneCut) = verdict else {
            Issue.record("闪光帧被误判: \(verdict)")
            return
        }
        #expect(!sceneCut)
    }

    @Test func realSceneCutStillTriggers() {
        // Given: 已建立参考帧
        let dedup = FrameDeduplicator()
        _ = dedup.classify(realStats(motion: 0.05))

        // When: 真切镜——结构完全不同（mean=0.35）且亮度几乎没整体偏移
        let cutFrame = makeStats(active: 3500, strong: 2500, mean: 0.35, lumaDelta: 0.02)

        // Then: 判真 + 切镜
        let verdict = dedup.classify(cutFrame)
        guard case .real(let sceneCut) = verdict else {
            Issue.record("切镜帧被误判: \(verdict)")
            return
        }
        #expect(sceneCut)
    }

    // MARK: 修复③验证：A,A,A 节拍（24fps/帧率不稳）第二重复帧也被剥离

    @Test func tripleDuplicateCadence() {
        // Given
        let dedup = FrameDeduplicator()

        // When: 运动真实帧后跟两个近零差异重复帧
        let v1 = dedup.classify(realStats(motion: 0.05))
        let v2 = dedup.classify(makeStats(active: 30, strong: 0, mean: 0.004))
        let v3 = dedup.classify(makeStats(active: 30, strong: 0, mean: 0.004))

        // Then: 真、重、重——原版在此处会把第三帧漏成真实帧
        guard case .real = v1 else {
            Issue.record("v1 应为真实帧")
            return
        }
        guard case .duplicate = v2 else {
            Issue.record("v2 应为重复帧")
            return
        }
        guard case .duplicate = v3 else {
            Issue.record("v3 应为重复帧（A,A,A 场景）")
            return
        }
    }

    // MARK: 边界：全黑帧不污染历史；静态场景跳帧有上限；真 60fps 不误伤

    @Test func allBlackFrameKeepsHistory() {
        // Given: 一条已建立的序列
        let dedup = FrameDeduplicator()
        _ = dedup.classify(realStats(motion: 0.05))
        _ = dedup.classify(makeStats(active: 100, strong: 0, mean: 0.006))

        // When: 全黑帧（流未解码）
        let black = dedup.classify(makeStats(maxLuma: 0.003))

        // Then: 判全黑；后续正常序列行为不受影响
        #expect(black == .allBlack)
        let next = dedup.classify(realStats(motion: 0.05))
        guard case .real = next else {
            Issue.record("全黑后真实帧误判")
            return
        }
    }

    @Test func staticSceneDropsAllDuplicates() {
        // Given: 完全静止场景（暂停菜单）
        let dedup = FrameDeduplicator()
        _ = dedup.classify(realStats(motion: 0.05))

        // When: 连续 5 帧纯静态
        let verdicts = (0..<5).map { _ in
            dedup.classify(makeStats(active: 10, strong: 0, mean: 0.002))
        }

        // Then: 全部剥离——内容零变化，显示端保持最后一帧真实画面即可，无任何损失。
        // （区别于原版缺陷①：静态场景丢帧无害；有害的是带位移的慢摇被误判，
        //   那由运动门在 isDuplicate 入口拦截。）
        let dupCount = verdicts.filter { if case .duplicate = $0 { true } else { false } }.count
        #expect(dupCount == 5)
    }

    @Test func trueSixtyFpsNeverDeduped() {
        // Given: 真 60fps 内容——每帧都有真实运动
        let dedup = FrameDeduplicator()

        // When: 连续 12 帧中等运动（active/strong/mean 都远超重复帧容限）
        let verdicts = (0..<12).map { _ in
            dedup.classify(realStats(motion: 0.03))
        }

        // Then: 全部判真（绝不吃掉真 60fps 帧）
        #expect(verdicts.allSatisfy { if case .real = $0 { true } else { false } })
    }

    // MARK: 2026-12-01：低运动场景的可见局部动作不判重（强块为 0 才允许判重）

    @Test func visibleLocalMotionSurvivesRuleOne() {
        // Given: 读盘画面——黑底上的小动画：整体均值差极低、活跃块少，
        //        但有一个强块（旧规则一强块 ≤3 会判重，把可见动作帧吃掉）
        let dedup = FrameDeduplicator()
        let spinnerFrame = makeStats(active: 20, strong: 1, mean: 0.002)

        // When/Then: 连续 20 帧全部判真，动画不丢帧
        for _ in 0..<20 {
            guard case .real = dedup.classify(spinnerFrame) else {
                Issue.record("带强块的可见局部动作帧被判重")
                return
            }
        }
    }

    @Test func visibleMotionAfterBigFrameSurvivesCadenceLock() {
        // Given: 明显运动的真实帧（prevRealMeanDiff 抬高），随后的局部动作帧均值骤降
        let dedup = FrameDeduplicator()
        _ = dedup.classify(realStats(motion: 0.05))

        // When: 均值比上一真实帧低远超 28%、低于绝对上限，但强块 2
        //       （旧节拍锁首跳不看强块，会把这帧吃掉）
        let verdict = dedup.classify(makeStats(active: 60, strong: 2, mean: 0.004))

        // Then: 判真——节拍锁也只允许强块为 0 的帧判重
        guard case .real = verdict else {
            Issue.record("节拍锁吃掉了带强块的动作帧: \(verdict)")
            return
        }
    }

    @Test func zeroStrongTileContainerDuplicateStillDropped() {
        // Given: 编码重复帧——像素级相同，强块恒 0
        let dedup = FrameDeduplicator()
        _ = dedup.classify(realStats(motion: 0.05))

        // When
        let verdict = dedup.classify(makeStats(active: 100, strong: 0, mean: 0.006))

        // Then: 仍然剥离（强块门只救可见变化，不放过真重复）
        guard case .duplicate = verdict else {
            Issue.record("无强块的容器重复帧被放行: \(verdict)")
            return
        }
    }

    // MARK: 灵敏度缩放与重置

    @Test func sensitivityScalesThresholds() {
        // Given/When: 不同灵敏度推导出的阈值
        let s1 = FrameDeduplicator.Config(sensitivity: 1)
        let s10 = FrameDeduplicator.Config(sensitivity: 10)

        // Then: 灵敏度越低越严格（允许的重复帧差异更小）
        #expect(s1.maxDupMeanDiff < s10.maxDupMeanDiff)
        #expect(s1.maxDupActiveTiles < s10.maxDupActiveTiles)
    }

    @Test func resetClearsHistory() {
        // Given
        let dedup = FrameDeduplicator()
        _ = dedup.classify(realStats(motion: 0.05))
        _ = dedup.classify(makeStats(active: 100, strong: 0, mean: 0.006))

        // When: 断线重连
        dedup.reset()

        // Then: 下一帧无条件作为新参考（真实帧），随后节拍锁重新可用
        guard case .real = dedup.classify(makeStats(active: 5, strong: 0, mean: 0.001)) else {
            Issue.record("重置后首帧应为参考帧")
            return
        }
        guard case .duplicate = dedup.classify(makeStats(active: 5, strong: 0, mean: 0.001)) else {
            Issue.record("重置后静态重复帧应被剥离")
            return
        }
    }
}
