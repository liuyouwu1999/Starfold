//
//  RenderLoadTests.swift
//  StreamKitTests
//
//  Created by fork:frame-interpolation on 2026/11/24.
//
//  渲染队列的负载监测：连续满负荷才停补帧，凉下来再恢复，中间不来回翻转
//

import Testing

@testable import StreamKit

struct RenderLoadTests {
    @Test
    func isOverloadedWhenTheQueueStaysBusyForTwoWindowsThenRecoversOnlyAfterItCoolsDown() {
        // Given
        var load = RenderLoad()
        let start = ContinuousClock.now
        let frameInterval = Duration.microseconds(16_700)
        let saturating = Duration.microseconds(16_500)

        // When: 头两个窗口每帧都几乎占满一个帧间隔（队列没有空过）
        feed(1...15, to: &load, busy: saturating, from: start, every: frameInterval)
        let afterFirstSaturatedWindow = load.isOverloaded
        feed(16...30, to: &load, busy: saturating, from: start, every: frameInterval)
        let afterSecondSaturatedWindow = load.isOverloaded

        // 停补期间窗口忙到 90%：队列还没凉下来，继续停
        feed(31...45, to: &load, busy: .milliseconds(15), from: start, every: frameInterval)
        let afterNearlyBusyWindow = load.isOverloaded

        // 再下一个窗口只忙一半
        feed(46...60, to: &load, busy: .milliseconds(8), from: start, every: frameInterval)
        let afterCooledWindow = load.isOverloaded

        // Then
        #expect(!afterFirstSaturatedWindow)
        #expect(afterSecondSaturatedWindow)
        #expect(afterNearlyBusyWindow)
        #expect(!afterCooledWindow)
    }

    @Test
    func isOverloadedWhenOnlyEveryOtherWindowIsBusyThenStaysFalse() {
        // Given: 40~45 帧的内容——忙碌占比在门槛上下晃，偶尔一个窗口满负荷，但队列其实跟得上
        var load = RenderLoad()
        let start = ContinuousClock.now
        let frameInterval = Duration.microseconds(16_700)
        let saturating = Duration.microseconds(16_500)
        let cooling = Duration.microseconds(14)

        // When: 满负荷、凉、满负荷、凉……
        var isOverloadedAlongTheWay: [Bool] = []
        for window in 0..<8 {
            let first = window * 15 + 1
            let busy = window % 2 == 0 ? saturating : cooling
            feed(first...(first + 14), to: &load, busy: busy, from: start, every: frameInterval)
            isOverloadedAlongTheWay.append(load.isOverloaded)
        }

        // Then
        #expect(!isOverloadedAlongTheWay.contains(true))
    }

    @Test
    func isOverloadedWhenItKeepsComingBackThenStaysOffForLongerEachTime() {
        // Given
        var load = RenderLoad()
        let start = ContinuousClock.now
        let frameInterval = Duration.microseconds(16_700)
        let saturating = Duration.microseconds(16_500)
        let cooling = Duration.microseconds(12)
        var window = 0
        func feedWindows(_ count: Int, busy: Duration) {
            for _ in 0..<count {
                window += 1
                let first = (window - 1) * 15 + 1
                feed(first...(first + 14), to: &load, busy: busy, from: start, every: frameInterval)
            }
        }

        // When: 负载一直在——每次恢复之后两个窗口就又满负荷
        feedWindows(2, busy: saturating)
        let firstStop = load.isOverloaded
        feedWindows(1, busy: cooling)
        let recoveredAfterOneCalmWindow = !load.isOverloaded

        feedWindows(2, busy: saturating)
        let secondStop = load.isOverloaded
        feedWindows(1, busy: cooling)
        let stillOffAfterOneCalmWindow = load.isOverloaded
        feedWindows(1, busy: cooling)
        let recoveredAfterSecondCalmWindow = !load.isOverloaded

        feedWindows(2, busy: saturating)
        feedWindows(3, busy: cooling)
        let stillOffAfterThreeCalmWindows = load.isOverloaded
        feedWindows(1, busy: cooling)
        let recoveredAfterFourthCalmWindow = !load.isOverloaded

        feedWindows(2, busy: saturating)
        feedWindows(7, busy: cooling)
        let stillOffAfterSevenCalmWindows = load.isOverloaded
        feedWindows(1, busy: cooling)
        let recoveredAfterEighthCalmWindow = !load.isOverloaded

        // Then: 每一回都要多凉一倍的窗口才恢复（1、2、4、8 个）
        #expect(firstStop)
        #expect(recoveredAfterOneCalmWindow)
        #expect(secondStop)
        #expect(stillOffAfterOneCalmWindow)
        #expect(recoveredAfterSecondCalmWindow)
        #expect(stillOffAfterThreeCalmWindows)
        #expect(recoveredAfterFourthCalmWindow)
        #expect(stillOffAfterSevenCalmWindows)
        #expect(recoveredAfterEighthCalmWindow)
    }

    @Test
    func isOverloadedWhenTheQueueWasFineForAWhileThenRecoversAfterOneCalmWindowAgain() {
        // Given: 停过一回补
        var load = RenderLoad()
        let start = ContinuousClock.now
        let frameInterval = Duration.microseconds(16_700)
        let saturating = Duration.microseconds(16_500)
        let cooling = Duration.microseconds(12)
        feed(1...30, to: &load, busy: saturating, from: start, every: frameInterval)
        feed(31...45, to: &load, busy: cooling, from: start, every: frameInterval)
        #expect(!load.isOverloaded)

        // When: 之后队列好好跑了 3 秒（12 个窗口），才又连续两个窗口满负荷
        feed(46...225, to: &load, busy: cooling, from: start, every: frameInterval)
        feed(226...255, to: &load, busy: saturating, from: start, every: frameInterval)
        let isOverloadedAgain = load.isOverloaded
        feed(256...270, to: &load, busy: cooling, from: start, every: frameInterval)

        // Then: 这不算「负载一直在」，凉一个窗口就恢复
        #expect(isOverloadedAgain)
        #expect(!load.isOverloaded)
    }
}

private extension RenderLoadTests {
    /// 把第 frames 帧喂给监测，每帧花 busy，帧间隔 every
    func feed(
        _ frames: ClosedRange<Int>,
        to load: inout RenderLoad,
        busy: Duration,
        from start: ContinuousClock.Instant,
        every frameInterval: Duration
    ) {
        for index in frames {
            load.add(busy, at: start + frameInterval * index)
        }
    }
}
