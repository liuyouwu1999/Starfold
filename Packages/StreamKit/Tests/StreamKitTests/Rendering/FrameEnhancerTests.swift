//
//  FrameEnhancerTests.swift
//  StreamKitTests
//
//  Created by fork:frame-interpolation on 2026/11/26.
//
//  自适应锐化兜底：源画面明显小于窗口（网络波动掉到 720p）时，有效锐化至少抬到「中」，
//  别的档位和分辨率不动。纯逻辑，不用显卡
//

import CoreGraphics
import Testing

@testable import StreamKit

struct FrameEnhancerTests {
    private static let drawable = CGSize(width: 2560, height: 1440)

    @Test
    func effectiveSharpeningWhenTheSourceIsWellBelowTheWindowThenRaisesToTheFloor() {
        // Given: 720p 源放进 1440p 窗口（2 倍），用户锐化选低（0.3）
        // When / Then: 抬到「中」
        #expect(
            FrameEnhancer.effectiveSharpening(
                requested: 0.3,
                contentSize: CGSize(width: 1280, height: 720),
                shownSize: Self.drawable
            ) == FrameEnhancer.adaptiveSharpeningFloor
        )
    }

    @Test
    func effectiveSharpeningWhenTheUserIsAboveTheFloorThenKeepsTheUserChoice() {
        // Given: 同样 720p 源，用户锐化选高（1.0）
        #expect(
            FrameEnhancer.effectiveSharpening(
                requested: 1.0,
                contentSize: CGSize(width: 1280, height: 720),
                shownSize: Self.drawable
            ) == 1.0
        )
    }

    @Test
    func effectiveSharpeningWhenTheUpscaleRatioIsBelowTheFloorThenLeavesTheUserChoice() {
        // Given: 1080p 放大到 1440p 只有 1.33 倍（不到 1.5 的门槛），用户调低的档位不动
        #expect(
            FrameEnhancer.effectiveSharpening(
                requested: 0.3,
                contentSize: CGSize(width: 1920, height: 1080),
                shownSize: Self.drawable
            ) == 0.3
        )
    }

    @Test
    func sharpeningStopsMapUserLevelsToHalvings() {
        // 用户档位 → RCAS 减锐档数：高=0（最锐），每降一档 +1，越界夹住
        #expect(FrameEnhancer.sharpeningStops(for: 1.0) == 0)
        #expect(abs(FrameEnhancer.sharpeningStops(for: 0.6) - 0.8) < 0.001)
        #expect(abs(FrameEnhancer.sharpeningStops(for: 0.3) - 1.4) < 0.001)
        #expect(abs(FrameEnhancer.sharpeningStops(for: 0) - 2.0) < 0.001)
        #expect(FrameEnhancer.sharpeningStops(for: 1.5) == 0)
    }

    @Test
    func effectiveSharpeningWhenSizesAreDegenerateThenLeavesTheUserChoice() {
        #expect(
            FrameEnhancer.effectiveSharpening(
                requested: 0.3,
                contentSize: CGSize(width: 1280, height: 0),
                shownSize: Self.drawable
            ) == 0.3
        )
        #expect(
            FrameEnhancer.effectiveSharpening(
                requested: 0.3,
                contentSize: CGSize(width: 1280, height: 720),
                shownSize: CGSize(width: 2560, height: 0)
            ) == 0.3
        )
    }
}
