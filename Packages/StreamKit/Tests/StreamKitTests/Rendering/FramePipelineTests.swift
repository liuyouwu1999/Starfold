//
//  FramePipelineTests.swift
//  StreamKitTests
//
//  Created by fork:frame-interpolation on 2026/11/23.
//
//  补帧管线的端到端判定（真实 Metal 统计 + 真实插值器，不需要串流）。
//

import CoreVideo
import Metal
import Testing
import os

@testable import StreamKit

@Suite(
    .enabled(
        if: FrameHardwareAvailability().canInterpolateFrames,
        "needs Metal and VideoToolbox frame interpolation"
    )
)
struct FramePipelineTests {
    // MARK: 黑帧

    @Test
    func processWhenFrameIsAllBlackThenPassesItThrough() async throws {
        // Given: 已有参考帧，随后来了一个全黑帧（加载黑屏）
        let pipeline = try await makePipeline()
        _ = pipeline.process(
            frame(try LumaFrames.make(luma: LumaFrames.panorama), rtp: 0),
            interpolate: true
        )
        let black = try LumaFrames.solid(0)

        // When
        let outputs = pipeline.process(frame(black, rtp: 3000), interpolate: true)

        // Then: 黑帧原样上屏，显示端不停留在上一帧
        #expect(outputs.count == 1)
        #expect(outputs.first?.pixelBuffer === black)
        #expect(outputs.first?.isSynthetic == false)
    }

    @Test
    func processWhenContentReturnsAfterAllBlackThenShowsIt() async throws {
        // Given: 画面 A → 画面 B → 全黑 → 画面 B 原样回来（如暂停菜单）
        let pipeline = try await makePipeline()
        let next = try LumaFrames.make { x, y in
            UInt8(clamping: x * 224 / LumaFrames.width + 16)
        }
        _ = pipeline.process(
            frame(try LumaFrames.make(luma: LumaFrames.panorama), rtp: 0),
            interpolate: true
        )
        _ = pipeline.process(frame(next, rtp: 3000), interpolate: true)
        _ = pipeline.process(frame(try LumaFrames.solid(0), rtp: 6000), interpolate: true)

        // When: RTP 步长 9000 超出插值区间，这一帧不会触发插值
        let outputs = pipeline.process(frame(next, rtp: 12000), interpolate: true)

        // Then: 黑帧必须成为参考，否则这一帧相对黑屏前的画面毫无变化，会被当成重复帧丢掉，屏幕一直停在黑屏
        #expect(outputs.count == 1)
        #expect(outputs.first?.pixelBuffer === next)
        #expect(outputs.first?.isSynthetic == false)
    }

    // MARK: 像素格式

    @Test
    func processWhenFramesAreFullRangeThenStillDropsDuplicates() async throws {
        // Given: 三帧完全相同的 420f 输入。管线以前只认 420v，这种流会在入口被整体旁路
        let pipeline = try await makePipeline()
        let scene = try LumaFrames.make(format: LumaFrames.fullRange, luma: LumaFrames.panorama)
        _ = pipeline.process(frame(scene, rtp: 0), interpolate: true)
        _ = pipeline.process(frame(scene, rtp: 1500), interpolate: true)

        // When
        let outputs = pipeline.process(frame(scene, rtp: 3000), interpolate: true)

        // Then: 第一帧是参考，后两帧都判为重复并丢弃
        #expect(outputs.isEmpty)
        #expect(pipeline.counters.duplicateFramesDropped == 2)
    }

    @Test
    func processWhenPixelFormatIsUnsupportedThenPassesEveryFrameThrough() async throws {
        // Given: 10-bit 的帧（插值器和统计阈值都只按 8-bit 标定）
        let pipeline = try await makePipeline()
        let tenBit = try makeTenBitFrame()
        _ = pipeline.process(frame(tenBit, rtp: 0), interpolate: true)

        // When
        let outputs = pipeline.process(frame(tenBit, rtp: 3000), interpolate: true)

        // Then: 原样直通，不丢帧也不计数
        #expect(outputs.count == 1)
        #expect(outputs.first?.pixelBuffer === tenBit)
        #expect(pipeline.counters == FrameInterpolationCounters())
    }

    // MARK: 30 帧内容

    @Test
    func
        processWhenContentIsThirtyFramesInASixtyHertzStreamThenDropsDuplicatesAndInterpolatesEachPair()
        async throws
    {
        // Given: A,A,B,B 的 30 帧内容——每张真实画面在 60 帧的流里连着出现两次，解码帧是 420f。
        //        每张真实画面比上一张全局右移 4 像素
        func scene(shiftedTo shift: Int) throws -> CVPixelBuffer {
            try LumaFrames.make(format: LumaFrames.fullRange) { x, y in
                guard x >= shift else { return LumaFrames.panorama(x: x, y: y) }
                return LumaFrames.panorama(x: x - shift, y: y)
            }
        }

        let pipeline = try await makePipeline()
        let a = try scene(shiftedTo: 0)
        let b = try scene(shiftedTo: 4)
        let c = try scene(shiftedTo: 8)

        // When
        let first = pipeline.process(frame(a, rtp: 0), interpolate: true)
        let second = pipeline.process(frame(a, rtp: 1500), interpolate: true)
        let third = pipeline.process(frame(b, rtp: 3000), interpolate: true)
        let fourth = pipeline.process(frame(b, rtp: 4500), interpolate: true)
        let fifth = pipeline.process(frame(c, rtp: 6000), interpolate: true)

        // Then: 从流的开头起就正常工作——重复帧丢弃，每对真实帧之间补一张中点帧，
        //       中点帧的时间戳正好落在被丢掉的那张重复帧上
        #expect(first.count == 1)
        #expect(first.first?.pixelBuffer === a)
        #expect(second.isEmpty)
        #expect(fourth.isEmpty)

        #expect(third.map(\.timing.rtpTimestamp) == [1500, 3000])
        #expect(fifth.map(\.timing.rtpTimestamp) == [4500, 6000])
        #expect(third.map(\.isSynthetic) == [true, false])
        #expect(fifth.map(\.isSynthetic) == [true, false])
        #expect(third.last?.pixelBuffer === b)
        #expect(fifth.last?.pixelBuffer === c)

        // 中点帧必须和真实帧带同一种范围标签：显示路径按标签决定亮度怎么换算，
        // 标签不同的话同样的数值会显示出不同的明暗
        let midpointFormat = third.first.map { CVPixelBufferGetPixelFormatType($0.pixelBuffer) }
        #expect(midpointFormat == LumaFrames.fullRange)

        #expect(pipeline.counters.duplicateFramesDropped == 2)
        #expect(pipeline.counters.interpolatedFrames == 2)
    }

    @Test(arguments: [1, 2, 3])
    func processWhenCameraPansSlowlyThenShowsEveryFrameWithAMidpoint(shift: Int) async throws {
        // Given: 同样是 A,A,B,B，但镜头挪得很慢——每张真实画面只比上一张右移 1~3 像素。
        //        这点帧差低于重复阈值，认不出「画面在平移」的话就会被当成重复帧丢掉
        func scene(shiftedTo shift: Int) throws -> CVPixelBuffer {
            try LumaFrames.make { x, y in
                guard x >= shift else { return LumaFrames.panorama(x: x, y: y) }
                return LumaFrames.panorama(x: x - shift, y: y)
            }
        }

        let pipeline = try await makePipeline()
        let frames = 10
        var shown: [UInt32] = []

        // When: 1 秒的 30 帧内容
        for index in 0..<frames {
            let scene = try scene(shiftedTo: index * shift)
            shown += pipeline.process(frame(scene, rtp: UInt32(index * 3000)), interpolate: true)
                .map(\.timing.rtpTimestamp)
            shown += pipeline.process(
                frame(scene, rtp: UInt32(index * 3000 + 1500)),
                interpolate: true
            ).map(\.timing.rtpTimestamp)
        }

        // Then: 每张重复帧丢掉，每对真实帧之间补一张——从第一张真实帧到下一张真实帧之间（1500）再无空档
        let first = UInt32(0)
        let last = UInt32((frames - 1) * 3000)
        #expect(shown == Array(stride(from: first, to: last + 1500, by: 1500)))
        #expect(pipeline.counters.duplicateFramesDropped == frames)
        #expect(pipeline.counters.interpolatedFrames == frames - 1)
    }

    // MARK: 开关

    @Test
    func processWhenInterpolationIsTurnedOffThenForgetsTheFramesItSaw() async throws {
        // Given: 镜头右移 4 像素的 mosaic 画面。开着补帧时它刚移动过——判重器据此记着「上一张动得厉害」
        func scene(shiftedTo shift: Int, cornerSquare: Bool = false) throws -> CVPixelBuffer {
            try LumaFrames.make { x, y in
                if cornerSquare, (1700..<1800).contains(x), (100..<200).contains(y) { return 224 }
                let sourceX = x - shift
                guard (0..<LumaFrames.width).contains(sourceX) else { return 0 }
                return LumaFrames.mosaic(x: sourceX, y: y)
            }
        }
        let pipeline = try await makePipeline()
        _ = pipeline.process(frame(try scene(shiftedTo: 0), rtp: 0), interpolate: true)
        _ = pipeline.process(frame(try scene(shiftedTo: 4), rtp: 3000), interpolate: true)

        // When: 开关关掉一阵（帧原样通过），再打开。这时画面没挪，只是角落里多了一小块东西
        _ = pipeline.process(frame(try scene(shiftedTo: 60), rtp: 9000), interpolate: false)
        let outputs = pipeline.process(
            frame(try scene(shiftedTo: 4, cornerSquare: true), rtp: 15000),
            interpolate: true
        )

        // Then: 当作新流的第一帧，原样上屏。不清状态的话，它会被「上一张动得厉害、这一张几乎没动」的节拍规则
        //       当成编码重复帧丢掉——可它上面有一小块看得见的变化
        #expect(outputs.count == 1)
        #expect(outputs.first?.isSynthetic == false)
        // 计数是整条流的累计，关开关不清：关之前补过一张
        #expect(pipeline.counters.interpolatedFrames == 1)
    }

    // MARK: 等插值的时候

    @Test
    func processWhenInterpolatingThenLetsTheCallerWorkWhileTheInterpolationRuns() async throws {
        // Given: A,A,B,B,C,C，每张真实画面比上一张右移 4 像素
        func scene(shiftedTo shift: Int) throws -> CVPixelBuffer {
            try LumaFrames.make { x, y in
                guard x >= shift else { return LumaFrames.panorama(x: x, y: y) }
                return LumaFrames.panorama(x: x - shift, y: y)
            }
        }
        let pipeline = try await makePipeline()
        let a = try scene(shiftedTo: 0)
        let b = try scene(shiftedTo: 4)
        let c = try scene(shiftedTo: 8)
        var hookCalls = 0
        var interpolationWasStillRunning: [Bool] = []
        func whileInterpolating(_ interpolation: FrameInterpolator.Interpolation) {
            hookCalls += 1
            interpolationWasStillRunning.append(!interpolation.isComplete)
        }
        var shown: [UInt32] = []

        // When
        shown += pipeline.process(
            frame(a, rtp: 0),
            interpolate: true,
            whileInterpolating: whileInterpolating
        ).map(\.timing.rtpTimestamp)
        shown += pipeline.process(
            frame(a, rtp: 1500),
            interpolate: true,
            whileInterpolating: whileInterpolating
        ).map(\.timing.rtpTimestamp)
        shown += pipeline.process(
            frame(b, rtp: 3000),
            interpolate: true,
            whileInterpolating: whileInterpolating
        ).map(\.timing.rtpTimestamp)
        shown += pipeline.process(
            frame(b, rtp: 4500),
            interpolate: true,
            whileInterpolating: whileInterpolating
        ).map(\.timing.rtpTimestamp)
        shown += pipeline.process(
            frame(c, rtp: 6000),
            interpolate: true,
            whileInterpolating: whileInterpolating
        ).map(\.timing.rtpTimestamp)

        // Then: 只在真的插值的那两帧上调用，而且调用的那一刻插值还没算完；输出和以前一样
        #expect(hookCalls == 2)
        #expect(interpolationWasStillRunning == [true, true])
        #expect(shown == [0, 1500, 3000, 4500, 6000])
        #expect(pipeline.counters.interpolatedFrames == 2)
    }

    @Test
    func
        processWhenARealFrameFollowsOneThatWasNotInterpolatedThenTheMidpointUsesThatFrameAsTheReference()
        async throws
    {
        // Given: 平滑的画面右移 40 像素（0 → 40），切镜到一个横向渐变，渐变再右移 40 像素。解码帧是 420f
        func gradient(x: Int, y: Int) -> UInt8 { UInt8(clamping: x * 224 / LumaFrames.width + 16) }
        func scene(_ picture: (Int, Int) -> UInt8, shiftedTo shift: Int) throws -> CVPixelBuffer {
            try LumaFrames.make(format: LumaFrames.fullRange) { x, y in
                guard x >= shift else { return picture(0, y) }
                return picture(x - shift, y)
            }
        }
        let pipeline = try await makePipeline()
        let pictures = [
            (LumaFrames.panorama, 0), (LumaFrames.panorama, 0), (LumaFrames.panorama, 40),
            (LumaFrames.panorama, 40),
            (gradient, 0), (gradient, 0), (gradient, 40),
        ]

        // When: 每张真实画面连着来两次。切镜那一对不插值，所以留着的前一帧副本还停在切镜之前
        var midpoints: [CVPixelBuffer] = []
        for (index, picture) in pictures.enumerated() {
            let decoded = frame(
                try scene(picture.0, shiftedTo: picture.1),
                rtp: UInt32(index * 1500)
            )
            midpoints += pipeline.process(decoded, interpolate: true).filter(\.isSynthetic).map(
                \.pixelBuffer
            )
        }

        // Then: 切镜之后这一对的中间帧是「渐变右移 20」。参考帧的副本要是还拿切镜之前那张，出来的就不是它
        let afterCut = try #require(midpoints.last)
        let errorFromTrueMidpoint = meanAbsoluteDifference(
            afterCut,
            try scene(gradient, shiftedTo: 20)
        )
        #expect(midpoints.count == 2)
        #expect(errorFromTrueMidpoint < 0.01)
    }
}

private extension FramePipelineTests {
    func frame(_ pixelBuffer: CVPixelBuffer, rtp: UInt32) -> DecodedFrame {
        DecodedFrame(
            pixelBuffer: pixelBuffer,
            timing: DecodedFrameTiming(rtpTimestamp: rtp, arrival: 0)
        )
    }

    func makePipeline() async throws -> FramePipeline {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let library = try device.makeDefaultLibrary(bundle: .module)
        let calculator = try #require(FrameStatsCalculator(metalDevice: device, library: library))
        let interpolator = try #require(FrameInterpolator())
        let pipeline = FramePipeline(statsCalculator: calculator, interpolator: interpolator)

        // 插值器不可用时管线整体直通，断言会空过
        try #require(pipeline.isInterpolationCapable)

        try await prepareSession(of: interpolator)

        return pipeline
    }

    /// 插值会话是在后台建的（要加载模型），第一对真实帧到了才去建。先等它建好，否则用例里来不及插值
    func prepareSession(of interpolator: FrameInterpolator) async throws {
        let warmFrame = try LumaFrames.solid(64)
        var warmup: FrameInterpolator.Interpolation?
        func startWarmup() -> Bool {
            warmup = interpolator.startMidpoint(previous: warmFrame, source: warmFrame)
            return warmup != nil
        }
        let isReady = await Eventually(timeout: .seconds(30)).holds(startWarmup)
        try #require(isReady)
        _ = warmup?.wait()
    }

    /// 亮度平面的平均绝对差（0...1，每 2 个像素取一个）
    func meanAbsoluteDifference(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
            CVPixelBufferUnlockBaseAddress(a, .readOnly)
        }
        let rowsA = CVPixelBufferGetBaseAddressOfPlane(a, 0)!.assumingMemoryBound(to: UInt8.self)
        let rowsB = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
        let bytesPerRowA = CVPixelBufferGetBytesPerRowOfPlane(a, 0)
        let bytesPerRowB = CVPixelBufferGetBytesPerRowOfPlane(b, 0)

        var total = 0
        var count = 0
        for y in stride(from: 0, to: LumaFrames.height, by: 2) {
            for x in stride(from: 0, to: LumaFrames.width, by: 2) {
                total += Int(
                    abs(Int(rowsA[y * bytesPerRowA + x]) - Int(rowsB[y * bytesPerRowB + x]))
                )
                count += 1
            }
        }

        return Double(total) / Double(max(count, 1)) / 255
    }
}

private func makeTenBitFrame() throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let attributes =
        [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
    try #require(
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            64,
            64,
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            attributes,
            &buffer
        ) == kCVReturnSuccess
    )

    return try #require(buffer)
}
