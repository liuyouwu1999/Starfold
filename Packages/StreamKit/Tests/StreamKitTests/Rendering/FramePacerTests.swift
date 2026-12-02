//
//  FramePacerTests.swift
//  StreamKitTests
//
//  Created by Jiawen Sun on 2026/11/12.
//

import Testing

@testable import StreamKit

struct FramePacerTests {
    @Test
    func presentationTimeWhenStreamSteadyThenKeepsSmallestBufferAndGameSpacing() {
        // Given / When
        let run = simulate(.standard, frames: 600)

        // Then
        #expect(
            abs(run.pacer.delay - FramePacer.Configuration(mode: .standard).minimumDelay) < 0.0005
        )
        #expect(run.lateFrames.isEmpty)
        #expect(abs((run.shown[599] - run.shown[598]) - 1.0 / 60) < 0.0001)
    }

    @Test

    func presentationTimeWhenStallsRepeatThenAbsorbsThemAtGameSpacing() {
        // Given / When
        let run = simulate(.standard, frames: 900, stallEvery: 60)

        // Then
        let gaps = zip(run.shown[600...].dropFirst(), run.shown[600...]).map { $0 - $1 }
        #expect(run.lateFrames.contains { $0 < 300 })
        #expect(!run.lateFrames.contains { $0 >= 600 })
        #expect(gaps.allSatisfy { abs($0 - 1.0 / 60) < 0.0005 })
        #expect(run.pacer.delay <= 0.110)
    }

    @Test

    func presentationTimeWhenOneStallThenReturnsToSmallestBuffer() {
        // Given
        var pacer = FramePacer(mode: .standard)

        // When
        for index in 0..<600 {
            let isHeldByStall = (120..<129).contains(index)
            let arrival = isHeldByStall ? Double(129) / 60 + 0.010 : Double(index) / 60 + 0.010
            pacer.presentationTime(arrival: 1000 + arrival, rtp: UInt32(index * 1500))
        }

        // Then
        #expect(abs(pacer.delay - FramePacer.Configuration(mode: .standard).minimumDelay) < 0.001)
    }

    @Test

    func setModeWhenSwitchedMidStreamThenKeepsOrderAndMovesBufferWithinNewBounds() {
        // Given
        var pacer = FramePacer(mode: .standard)
        var shown: [Double] = []

        // When
        for index in 0..<300 {
            if index == 150 {
                pacer.setMode(.lowLatency)
            }

            shown.append(
                pacer.presentationTime(
                    arrival: 1000 + stalledArrival(of: index, stallEvery: 60),
                    rtp: UInt32(index * 1500)
                )
            )
        }

        // Then
        #expect(zip(shown.dropFirst(), shown).allSatisfy { $0 > $1 })
        #expect(pacer.delay <= FramePacer.Configuration(mode: .lowLatency).maximumDelay)
    }

    @Test

    func presentationTimeWhenLowLatencyThenBuffersAtMostFortyMilliseconds() {
        // Given / When
        let run = simulate(.lowLatency, frames: 900, stallEvery: 60)

        // Then
        #expect(run.pacer.delay <= 0.040)
        #expect(run.lateFrames.contains { $0 >= 600 })
    }

    @Test
    func presentationTimeWhenLowLatencyAndInterpolatingThenBuffersEnoughForMidpoints() {
        // Given: 30 帧的内容开着补帧。中间帧要等后一张真实帧到了才算得出来，却要早半个帧间隔上屏：
        //        比后一张真实帧晚 16.7 + 24 毫秒才就绪
        var pacer = FramePacer(mode: .lowLatency)
        pacer.hasInterpolatedMidpoints = true
        var lateMidpointsAfterWarmUp = 0

        // When
        for index in 0..<900 {
            let arrival = 1000 + Double(index + 1) / 30 + 0.010
            let midpointArrival = arrival + 0.0167 + 0.024 + 0.002
            let shown = pacer.presentationTime(
                arrival: midpointArrival,
                rtp: UInt32(index * 3000 + 1500)
            )
            if index >= 600, shown <= midpointArrival { lateMidpointsAfterWarmUp += 1 }
            _ = pacer.presentationTime(arrival: arrival + 0.002, rtp: UInt32(index * 3000 + 3000))
        }

        // Then: 低延迟模式的 40 毫秒上限放不下它；开着补帧时上限放宽，中间帧不再张张迟到
        #expect(lateMidpointsAfterWarmUp == 0)
        #expect(pacer.delay > 0.040)
    }

    @Test
    func presentationTimeWhenLowLatencyWithoutInterpolationThenKeepsTheFortyMillisecondCap() {
        // Given: 真实帧迟到 60 毫秒、持续 6 秒（排帧器更新基准的窗口是 10 秒），但没开补帧——
        //        不该为一个用不上的余量放宽上限
        var pacer = FramePacer(mode: .lowLatency)
        var delayWhenLoaded: Double?
        var lateFramesWhileLoaded = 0

        // When
        for index in 0..<300 {
            let arrival = 1000 + Double(index) / 30 + 0.010 + (index >= 120 ? 0.060 : 0)
            let shown = pacer.presentationTime(arrival: arrival, rtp: UInt32(index * 3000))
            if index == 239 { delayWhenLoaded = pacer.delay }
            if index >= 200, shown <= arrival { lateFramesWhileLoaded += 1 }
        }

        // Then: 上限照旧是 40 毫秒，迟到的帧就迟到
        #expect(delayWhenLoaded == 0.040)
        #expect(lateFramesWhileLoaded > 0)
    }

    @Test
    func setModeWhenSwitchedWhileInterpolatingThenKeepsTheWiderCapForMidpoints() {
        // Given: 低延迟模式，流里有补帧生成的中间帧
        var pacer = FramePacer(mode: .lowLatency)
        pacer.hasInterpolatedMidpoints = true

        // When: 排帧模式来回切了一次，之后补帧关掉
        pacer.setMode(.standard)
        let standardCap = pacer.configuration.maximumDelay
        pacer.setMode(.lowLatency)
        let lowLatencyCap = pacer.configuration.maximumDelay
        pacer.hasInterpolatedMidpoints = false

        // Then: 上限跟着模式走，换模式不会把它退回到放不下中间帧的 40；补帧关掉后才回到 40
        #expect(standardCap == 0.120)
        #expect(lowLatencyCap == 0.064)
        #expect(pacer.configuration.maximumDelay == 0.040)
    }

    @Test
    func setModeWhenCalledAgainWithTheSameModeWhileInterpolatingThenKeepsTheBufferForMidpoints() {
        // Given: 低延迟模式开着补帧，帧持续迟到 60 毫秒，缓冲已经为中间帧加到 60 毫秒上下
        var pacer = FramePacer(mode: .lowLatency)
        pacer.hasInterpolatedMidpoints = true
        for index in 0..<300 {
            let arrival = 1000 + Double(index) / 30 + 0.010 + (index >= 60 ? 0.060 : 0)
            _ = pacer.presentationTime(arrival: arrival, rtp: UInt32(index * 3000))
        }
        let delayBefore = pacer.delay

        // When: 设置变化时应用会再设一次排帧模式，模式和刚才一样
        pacer.setMode(.lowLatency)

        // Then: 缓冲量保持不变。要是被钳回没放宽时的 40 毫秒，下一帧会提前，中间帧张张迟到
        #expect(delayBefore > 0.040)
        #expect(pacer.delay == delayBefore)
    }

    @Test

    func presentationTimeWhenRTPWrapsThenKeepsSpacing() {
        // Given / When
        let run = simulate(.standard, frames: 120, rtpStart: UInt32.max - 30_000)

        // Then
        let gaps = zip(run.shown.dropFirst(), run.shown).map { $0 - $1 }
        #expect(run.lateFrames.isEmpty)
        #expect(gaps.allSatisfy { abs($0 - 1.0 / 60) < 0.0005 })
    }
}

private extension FramePacerTests {
    struct PacingRun {
        let pacer: FramePacer
        let shown: [Double]
        let lateFrames: [Int]
    }

    func simulate(
        _ mode: PacingMode,
        frames: Int,
        stallEvery: Int? = nil,
        rtpStart: UInt32 = 0
    ) -> PacingRun {
        var pacer = FramePacer(mode: mode)
        var shown: [Double] = []
        var lateFrames: [Int] = []

        for index in 0..<frames {
            let arrival =
                stallEvery.map { stalledArrival(of: index, stallEvery: $0) }
                ?? steadyArrival(of: index)
            let lateBefore = pacer.lateFrames
            shown.append(
                pacer.presentationTime(
                    arrival: 1000 + arrival,
                    rtp: rtpStart &+ UInt32(index * 1500)
                )
            )

            if pacer.lateFrames > lateBefore {
                lateFrames.append(index)
            }
        }

        return .init(pacer: pacer, shown: shown, lateFrames: lateFrames)
    }

    func steadyArrival(of index: Int) -> Double {
        Double(index) / 60 + 0.010
    }

    func stalledArrival(of index: Int, stallEvery: Int, stallLength: Int = 6) -> Double {
        let isHeld = index >= stallEvery && index % stallEvery < stallLength
        guard isHeld else { return steadyArrival(of: index) }

        return Double(index - index % stallEvery + stallLength) / 60 + 0.010
    }
}
