//
//  SystemVideoPresenterTests.swift
//  StreamKitTests
//
//  Created by fork:frame-interpolation on 2026/11/24.
//
//  排帧器在显示端的接线：补帧的中间帧需要更多缓冲，排帧器的上限跟着放宽，和两项设置的先后顺序无关
//

import CoreVideo
import Testing

@testable import StreamKit

@MainActor
struct SystemVideoPresenterTests {
    @Test
    func setPacingWhenMidpointsWereAnnouncedFirstThenBuffersEnoughForThem() throws {
        // Given: 先知道这条流里有补帧生成的中间帧，之后才设排帧模式
        let presenter = SystemVideoPresenter()
        presenter.hasInterpolatedMidpoints = true
        presenter.setPacing(.lowLatency)

        // When: 每 1/30 秒一帧，从第 2 秒起每帧都迟到 60 毫秒（不到排帧器更新基准的 10 秒）。
        //       排帧器要两秒左右才把缓冲加够，所以从第 4 秒开始数迟到帧
        try feed(0..<120, to: presenter)
        _ = presenter.takeCounters()
        try feed(120..<180, to: presenter)

        // Then: 低延迟模式给中间帧留着 64 毫秒的上限，缓冲加到 62 毫秒之后迟到的帧赶得上
        #expect(presenter.takeCounters().lateFrames == 0)
    }

    @Test
    func setPacingWhenThereAreNoMidpointsThenKeepsTheFortyMillisecondCap() throws {
        // Given: 同样的到达节奏，但流里没有中间帧
        let presenter = SystemVideoPresenter()
        presenter.setPacing(.lowLatency)

        // When
        try feed(0..<120, to: presenter)
        _ = presenter.takeCounters()
        try feed(120..<180, to: presenter)

        // Then: 上限照旧是 40 毫秒，缓冲不够，迟到的帧就迟到
        #expect(presenter.takeCounters().lateFrames > 0)
    }
}

private extension SystemVideoPresenterTests {
    /// 第 index 帧的传输时间是 10 毫秒，从第 60 帧（第 2 秒）起再晚 60 毫秒
    func feed(_ indices: Range<Int>, to presenter: SystemVideoPresenter) throws {
        let frame = try LumaFrames.make(width: 64, height: 64, luma: LumaFrames.panorama)
        for index in indices {
            let lateness = index < 60 ? 0 : 0.060
            let timing = DecodedFrameTiming(
                rtpTimestamp: UInt32(index * 3000),
                arrival: 1000 + Double(index) / 30 + 0.010 + lateness
            )
            _ = presenter.enqueue(frame, timing: timing)
        }
    }
}
