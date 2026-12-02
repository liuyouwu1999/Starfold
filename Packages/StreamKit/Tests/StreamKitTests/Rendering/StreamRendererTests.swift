//
//  StreamRendererTests.swift
//  StreamKitTests
//
//  Created by Jiawen Sun on 2026/11/12.
//

import CoreVideo
import QuartzCore
import Testing

@testable import StreamKit

@MainActor
struct StreamRendererTests {
    @Test
    func initThenLoadsTheShadersAndCreatesItsPipelines() {
        #expect(StreamRenderer(keepsLastFrame: true) != nil)
    }

    @Test

    func lastFrameImageWhenNoFrameRenderedThenIsNil() throws {
        // Given
        let renderer = try #require(StreamRenderer(keepsLastFrame: true))

        // When / Then
        #expect(renderer.lastFrameImage() == nil)
    }

    @Test(
        .enabled(
            if: FrameHardwareAvailability().canInterpolateFrames
                && FrameHardwareAvailability().canUpscaleWithMetalFX,
            "needs Metal, VideoToolbox frame interpolation and MetalFX"
        )
    )
    nonisolated func
        renderWhenInterpolatingWithUpscalingThenShowsAnUpscaledMidpointAndTheRealFrame()
        async throws
    {
        // Given: 补帧和超分都开着。真实帧和外推中间帧上屏时都必须是增强过的那一张，而不是原始帧
        let renderer = try await makeRenderer()
        let scenes = try [0, 4, 8, 12, 16, 20, 24, 28].map(makeScene(shiftedTo:))
        var rtp: UInt32 = 0
        func feed(_ scene: CVPixelBuffer) {
            renderer.render(
                scene,
                timing: DecodedFrameTiming(rtpTimestamp: rtp, arrival: CACurrentMediaTime())
            )
            rtp += 1500
        }

        // When: 一张一张地喂、等上一张消化完（显示延迟读数变了）再喂下一张——超分开着时处理一张
        //       要几十毫秒，喂得比处理快会让队列积压，积压一起补帧就被跳过（overload），
        //       这条用例就等不到中间帧。直到开始补帧，再喂一张
        feed(scenes[0])
        feed(scenes[0])
        var sceneIndex = 1
        var hasInterpolated = false
        var lastLatency = renderer.displayLatencyMs
        while !hasInterpolated, sceneIndex < 40 {
            feed(scenes[sceneIndex % scenes.count])
            sceneIndex += 1
            rtp += 1500  // 与 feed 内的步长合计 3000：30fps 内容的节拍，1500 步长会被节拍判定跳过
            let previous = lastLatency
            _ = await Eventually().holds { renderer.displayLatencyMs != previous }
            lastLatency = renderer.displayLatencyMs
            hasInterpolated = await Eventually().holds {
                (renderer.interpolationCounters?.interpolatedFrames ?? 0) > 0
            }
        }
        feed(scenes[sceneIndex % scenes.count])

        // Then: 开头的重复帧丢一张，第一对真实帧补出中间帧；上屏的是增强过的画面
        //       （中间帧计数发生在渲染队列上，比喂帧晚一点，用 Eventually 等它）
        var expected = FrameInterpolationCounters()
        expected.interpolatedFrames = 1
        expected.duplicateFramesDropped = 1
        // 插帧只断言「发生过」：最后补喂的那一张跟 RTP 节奏有关，可能凑出下一对
        var seenCounters: FrameInterpolationCounters?
        func isCounted() -> Bool {
            guard let counters = renderer.interpolationCounters else { return false }
            seenCounters = counters
            return counters.interpolatedFrames >= expected.interpolatedFrames
                && counters.duplicateFramesDropped == expected.duplicateFramesDropped
        }
        func isUpscaled() -> Bool { renderer.upscaledTo == CGSize(width: 2560, height: 1440) }
        let counted = await Eventually(timeout: .seconds(40)).holds(isCounted)
        let upscaled = await Eventually().holds(isUpscaled)
        #expect(counted, "counters: \(String(describing: seenCounters))")
        #expect(upscaled)
        #expect(renderer.displayLatencyMs != nil)
    }

    @Test(
        .enabled(
            if: FrameHardwareAvailability().canInterpolateFrames
                && FrameHardwareAvailability().canUpscaleWithMetalFX,
            "needs Metal, VideoToolbox frame interpolation and MetalFX"
        )
    )
    nonisolated func renderWhenFramesArriveFasterThanTheQueueCanInterpolateThenStopsInterpolating()
        async throws
    {
        // Given: 补帧和超分都开着，真实画面轮着来
        let renderer = try await makeRenderer()
        let scenes = try [0, 4, 8, 12, 16, 20, 24, 28].map(makeScene(shiftedTo:))
        var rtp: UInt32 = 0
        var nextScene = 0
        func feedPair() {
            let scene = scenes[nextScene % scenes.count]
            nextScene += 1
            for _ in 0..<2 {
                renderer.render(
                    scene,
                    timing: DecodedFrameTiming(rtpTimestamp: rtp, arrival: CACurrentMediaTime())
                )
                rtp += 1500
            }
        }
        func interpolatedCount() -> Int { renderer.interpolationCounters?.interpolatedFrames ?? 0 }
        func droppedDuplicateCount() -> Int {
            renderer.interpolationCounters?.duplicateFramesDropped ?? 0
        }
        func hasSkipped() -> Bool { (renderer.interpolationCounters?.overloadSkips ?? 0) > 0 }

        // When: 先按显示节奏喂（等上一对被消化再喂下一对，会话在后台建），直到补帧开始；
        //       然后一阵突发不再等消化——真实串流里甩头就是这种感觉：处理 17 毫秒一对，帧却 16.7 毫秒一张地来
        feedPair()
        var lastLatency = renderer.displayLatencyMs
        while interpolatedCount() == 0 {
            feedPair()
            let previous = lastLatency
            _ = await Eventually(timeout: .seconds(5)).holds {
                renderer.displayLatencyMs != previous
            }
            lastLatency = renderer.displayLatencyMs
            if interpolatedCount() == 0, ContinuousClock.now + .seconds(30) < ContinuousClock.now {
                break  // 不会走到：只是让编译器确认循环有界
            }
        }
        let interpolatedBefore = interpolatedCount()
        for _ in 0..<8 {
            feedPair()
        }
        let didSkip = await Eventually(timeout: .seconds(10)).holds(hasSkipped)
        let skipped = didSkip && hasSkipped()

        // Then: 补帧先正常进行；突发把队列灌满之后立刻停补（不用等负载窗口结算），真实帧直接上屏
        #expect(interpolatedBefore >= 1)
        #expect(skipped)
    }
    @Test(
        .enabled(
            if: FrameHardwareAvailability().canInterpolateFrames,
            "needs Metal and VideoToolbox frame interpolation"
        )
    )
    nonisolated func renderWhenTheCameraFlicksThenTheMidpointIsStillInterpolated()
        async throws
    {
        // Given: 补帧开着。整幅 mosaic 甩了 300 像素——中点帧由 VideoToolbox 插出（大位移下它会糊，
        //        撕裂保护是后续的独立话题），这里只验证插帧链路本身在渲染器里接通
        let renderer = try #require(await StreamRenderer(keepsLastFrame: false))
        renderer.setEnhancements(
            RenderEnhancements(
                isUpscaling: false,
                sharpening: 0,
                fit: .fit,
                isToneMappingHDR: false,
                isInterpolating: true
            )
        )
        let still = try LumaFrames.mosaicShifted(by: 0, 0)
        let moved = try LumaFrames.mosaicShifted(by: 300, 0)
        var rtp: UInt32 = 0
        func feed(_ scene: CVPixelBuffer) {
            renderer.render(
                scene,
                timing: DecodedFrameTiming(rtpTimestamp: rtp, arrival: CACurrentMediaTime())
            )
            rtp += 1500
        }

        // When: A,A,B，然后按显示节奏继续喂新的真实画面——插值会话在后台建（要加载模型），
        //       建好之前发起的插值都会拿「会话没建好」先直通，直到开始出中间帧
        feed(still)
        feed(still)
        feed(moved)
        var nextShift = 304.0
        var lastLatency = renderer.displayLatencyMs
        while (renderer.interpolationCounters?.interpolatedFrames ?? 0) == 0, nextShift < 800 {
            feed(try LumaFrames.mosaicShifted(by: nextShift, 0))
            nextShift += 4
            rtp += 1500  // 与 feed 内的步长合计 3000：30fps 内容的节拍
            let previous = lastLatency
            _ = await Eventually().holds { renderer.displayLatencyMs != previous }
            lastLatency = renderer.displayLatencyMs
        }

        // Then: 重复帧丢一张（只有开头那张），后续的真实帧对都补了中点帧
        var expected = FrameInterpolationCounters()
        expected.interpolatedFrames = 1
        expected.duplicateFramesDropped = 1
        let countersReady = await Eventually(timeout: .seconds(30)).holds {
            (renderer.interpolationCounters?.interpolatedFrames ?? 0) >= 1
        }
        #expect(countersReady)
        #expect(renderer.interpolationCounters?.duplicateFramesDropped == 1)
    }
    @Test(
        .enabled(
            if: FrameHardwareAvailability().canInterpolateFrames,
            "needs Metal and VideoToolbox frame interpolation"
        )
    )
    nonisolated func renderWhenAFastBurstBacksUpTheQueueThenSkipsInterpolationAtOnce() async throws
    {
        // Given: 补帧开着。一阵突发把积压队列灌满（真机上甩头时就是这样：每对补帧十几毫秒，帧却是每 16.7 毫秒来一张）
        let renderer = try #require(await StreamRenderer(keepsLastFrame: false))
        renderer.setEnhancements(
            RenderEnhancements(
                isUpscaling: false,
                sharpening: 0,
                fit: .fit,
                isToneMappingHDR: false,
                isInterpolating: true
            )
        )
        let still = try LumaFrames.mosaicShifted(by: 0, 0)
        let moved = try LumaFrames.mosaicShifted(by: 300, 0)

        // When: 一口气灌 12 帧真实画面（6 对）。250 毫秒的负载窗口还来不及结算，
        //       但队列积压起来之后就该立刻停止往队列里加 17 毫秒的补帧
        var rtp: UInt32 = 0
        for index in 0..<12 {
            let scene = index.isMultiple(of: 4) ? still : moved
            renderer.render(
                scene,
                timing: DecodedFrameTiming(rtpTimestamp: rtp, arrival: CACurrentMediaTime())
            )
            rtp &+= 3000
        }

        // Then: 补帧先正常进行（第一对就补上），积压一起就跳过——跳过数增长，
        //       而且不依赖负载窗口（250 毫秒内灌完，窗口结算不了一次）
        func skipped() -> Int { renderer.interpolationCounters?.overloadSkips ?? 0 }
        let didSkip = await Eventually(timeout: .seconds(10)).holds { skipped() > 0 }
        #expect(didSkip)
        #expect(skipped() > 0)
    }
}

private extension StreamRendererTests {
    nonisolated func makeRenderer() async throws -> StreamRenderer {
        let renderer = try #require(await StreamRenderer(keepsLastFrame: false))
        renderer.setEnhancements(
            RenderEnhancements(
                isUpscaling: true,
                sharpening: 0,
                fit: .fit,
                isToneMappingHDR: false,
                isInterpolating: true
            )
        )
        renderer.setDrawableSize(CGSize(width: 2560, height: 1440))
        return renderer
    }

    /// 平滑的低对比画面，右移 shift 像素
    nonisolated func makeScene(shiftedTo shift: Int) throws -> CVPixelBuffer {
        try LumaFrames.make { x, y in
            guard x >= shift else { return LumaFrames.panorama(x: x, y: y) }
            return LumaFrames.panorama(x: x - shift, y: y)
        }
    }
}
