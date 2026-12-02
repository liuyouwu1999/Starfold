//
//  FrameInterpolatorTests.swift
//  StreamKitTests
//
//  Created by fork:frame-interpolation on 2026/11/23.
//
//  插值器的会话管理和输入格式处理：会话在后台建立、每个会话一个处理器；只接受 420v，420f 要原样换标签。
//

import CoreVideo
import Testing

@testable import StreamKit

@Suite(
    .enabled(
        if: FrameHardwareAvailability().canInterpolateFrames,
        "needs VideoToolbox frame interpolation"
    )
)
struct FrameInterpolatorTests {
    // MARK: 输入格式

    @Test
    func asVideoRangeWhenInputIsVideoRangeThenReturnsTheSameBuffer() throws {
        // Given
        let interpolator = try makeInterpolator()
        let frame = try LumaFrames.solid(64)

        // When / Then: 已经是 420v，不拷贝
        #expect(interpolator.asVideoRange(frame) === frame)
    }

    @Test
    func asVideoRangeWhenInputIsFullRangeThenCopiesPlanesIntoAVideoRangeBuffer() throws {
        // Given: 解码器可能给出的 420f 帧
        let interpolator = try makeInterpolator()
        let fullRange = try LumaFrames.make(format: LumaFrames.fullRange, luma: LumaFrames.panorama)

        // When
        let converted = interpolator.asVideoRange(fullRange)

        // Then: 换成了 420v，尺寸和像素数值都不变
        #expect(CVPixelBufferGetPixelFormatType(converted) == FrameInterpolator.pixelFormat)
        #expect(CVPixelBufferGetWidth(converted) == LumaFrames.width)
        #expect(CVPixelBufferGetHeight(converted) == LumaFrames.height)
        #expect(LumaFrames.planesMatch(converted, fullRange))
        #expect(CVPixelBufferGetPixelFormatType(fullRange) == LumaFrames.fullRange)
    }

    @Test
    func asVideoRangeWhenRowsArePaddedThenStillCopiesEveryRow() throws {
        // Given: 源帧每行后面带填充（步长 4096 字节，画面只占前 1920 字节），和缓冲池里步长不同的帧对拷要走逐行的路径
        let interpolator = try makeInterpolator()
        let padded = try makePaddedFrame()

        // When
        let converted = interpolator.asVideoRange(padded)

        // Then: 像素数值一行不差地搬过去，填充区不搬
        #expect(CVPixelBufferGetPixelFormatType(converted) == FrameInterpolator.pixelFormat)
        #expect(LumaFrames.planesMatch(converted, padded))
    }

    @Test
    func matchingFormatWhenMidpointAlreadyHasTheSourceFormatThenKeepsItAndCopiesColorAttachments()
        throws
    {
        // Given: 源帧带一个色彩矩阵标记，中点帧（插值器的输出）和它格式相同、没有标记
        let interpolator = try makeInterpolator()
        let source = try LumaFrames.solid(64)
        let midpoint = try LumaFrames.solid(96)
        CVBufferSetAttachment(
            source,
            kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_601_4 as NSString,
            .shouldPropagate
        )

        // When
        let result = interpolator.matchingFormat(of: midpoint, source: source)

        // Then: 不拷贝，但带上源帧的色彩标记
        #expect(result === midpoint)
        #expect(matrixAttachment(of: midpoint) == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String))
    }

    @Test
    func matchingFormatWhenSourceIsFullRangeThenCopiesMidpointIntoAFullRangeBuffer() throws {
        // Given: 源帧是 420f，中点帧是 420v。显示路径按这个标签决定亮度怎么换算，两者必须一致
        let interpolator = try makeInterpolator()
        let source = try LumaFrames.make(format: LumaFrames.fullRange, luma: LumaFrames.panorama)
        let midpoint = try LumaFrames.make(luma: LumaFrames.panorama)

        // When
        let result = try #require(interpolator.matchingFormat(of: midpoint, source: source))

        // Then: 标签和源帧一致，像素数值不变
        #expect(CVPixelBufferGetPixelFormatType(result) == LumaFrames.fullRange)
        #expect(LumaFrames.planesMatch(result, midpoint))
        #expect(CVPixelBufferGetPixelFormatType(midpoint) == LumaFrames.videoRange)
    }

    @Test
    func isInterpolationInputThenAcceptsBothEightBitBiPlanarFormatsOnly() {
        #expect(FrameInterpolator.isInterpolationInput(LumaFrames.videoRange))
        #expect(FrameInterpolator.isInterpolationInput(LumaFrames.fullRange))
        #expect(
            !FrameInterpolator.isInterpolationInput(
                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            )
        )
        #expect(!FrameInterpolator.isInterpolationInput(kCVPixelFormatType_32BGRA))
    }

    // MARK: 会话

    @Test
    func startMidpointWhenNoSessionIsReadyThenReturnsAtOnceAndPreparesItInTheBackground()
        async throws
    {
        // Given: 插值器刚建好。建会话要加载模型（几十毫秒），不能卡在渲染队列上
        let interpolator = try makeInterpolator()
        let frame = try LumaFrames.solid(64)

        // When: 第一次调用
        let started = ContinuousClock.now
        let immediate = interpolator.startMidpoint(previous: frame, source: frame)
        let elapsed = ContinuousClock.now - started
        let midpoint = await firstMidpoint(from: interpolator, between: frame)

        // Then: 这一帧不等模型，立刻放弃；会话在后台建好之后，后面的帧照常插值
        #expect(immediate == nil)
        #expect(elapsed < .milliseconds(20))
        #expect(midpoint.map { CVPixelBufferGetWidthOfPlane($0, 0) } == LumaFrames.width)
    }

    @Test
    func startMidpointWhenResolutionChangesThenInterpolatesAtTheNewSize() async throws {
        // Given: 1080p 的会话已经在出中间帧
        let interpolator = try makeInterpolator()
        let fullHD = try LumaFrames.solid(64)
        _ = await firstMidpoint(from: interpolator, between: fullHD)

        // When: 流换成 720p，之后又换回 1080p。
        //       同一个处理器结束会话之后再建、处理下一帧会崩：这里要是崩了，就是处理器被重复使用了
        let hd = try LumaFrames.make(width: 1280, height: 720, luma: LumaFrames.panorama)
        let rightAfterSwitch = interpolator.startMidpoint(previous: hd, source: hd)
        let hdMidpoint = await firstMidpoint(from: interpolator, between: hd)
        let rightAfterSwitchBack = interpolator.startMidpoint(previous: fullHD, source: fullHD)
        let fullHDMidpoint = await firstMidpoint(from: interpolator, between: fullHD)

        // Then: 刚换尺寸的那一帧来不及插（会话在后台重建），之后出来的是新尺寸的中间帧
        #expect(rightAfterSwitch == nil)
        #expect(hdMidpoint.map { CVPixelBufferGetWidthOfPlane($0, 0) } == 1280)
        #expect(rightAfterSwitchBack == nil)
        #expect(fullHDMidpoint.map { CVPixelBufferGetWidthOfPlane($0, 0) } == LumaFrames.width)
    }

    @Test
    func clearWhenSessionIsBeingPreparedThenNoMidpointComesOutUntilASessionIsReadyAgain()
        async throws
    {
        // Given: 会话还在后台建立，流就被重置了。重置前发起的那次建立不会被强行取消：
        //       它建好的处理器是全新的、还没用过，之后有同尺寸的请求就直接拿来用
        let interpolator = try makeInterpolator()
        let frame = try LumaFrames.solid(64)
        #expect(interpolator.startMidpoint(previous: frame, source: frame) == nil)
        interpolator.clear()

        // When
        let rightAfterClear = interpolator.startMidpoint(previous: frame, source: frame)
        let midpoint = await firstMidpoint(from: interpolator, between: frame)

        // Then: 重置后第一次调用出不了中间帧（旧会话不在了），之后会话可用
        #expect(rightAfterClear == nil)
        #expect(midpoint != nil)
    }
}

private extension FrameInterpolatorTests {
    func makeInterpolator() throws -> FrameInterpolator {
        try #require(FrameInterpolator())
    }

    /// 反复发起「这一帧和它自己」的插值，直到会话建好、出了中间帧。两帧相同，中间帧就是这张画面
    func firstMidpoint(from interpolator: FrameInterpolator, between frame: CVPixelBuffer) async
        -> CVPixelBuffer?
    {
        var midpoint: CVPixelBuffer?
        func start() -> Bool {
            midpoint = interpolator.startMidpoint(previous: frame, source: frame)?.wait()
            return midpoint != nil
        }

        let isReady = await Eventually(timeout: .seconds(30)).holds(start)
        return isReady ? midpoint : nil
    }
}

/// 画面和 panorama 相同、但每行步长被撑到 4096 字节的 420f 帧
private func makePaddedFrame() throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let attributes: [CFString: Any] = [
        kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        kCVPixelBufferBytesPerRowAlignmentKey: 4096,
    ]
    try #require(
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            LumaFrames.width,
            LumaFrames.height,
            LumaFrames.fullRange,
            attributes as CFDictionary,
            &buffer
        ) == kCVReturnSuccess
    )
    let frame = try #require(buffer)
    try #require(CVPixelBufferGetBytesPerRowOfPlane(frame, 0) == 4096)

    try #require(CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess)
    defer { CVPixelBufferUnlockBaseAddress(frame, []) }
    let plane = try #require(CVPixelBufferGetBaseAddressOfPlane(frame, 0)).assumingMemoryBound(
        to: UInt8.self
    )
    let stride = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
    // 填充区写上显眼的值，确认它不会被搬走
    memset(plane, 0xAA, stride * CVPixelBufferGetHeightOfPlane(frame, 0))
    for y in 0..<LumaFrames.height {
        let row = plane + y * stride
        for x in 0..<LumaFrames.width {
            row[x] = LumaFrames.panorama(x: x, y: y)
        }
    }

    let chroma = try #require(CVPixelBufferGetBaseAddressOfPlane(frame, 1)).assumingMemoryBound(
        to: UInt8.self
    )
    let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 1)
    memset(chroma, 0xAA, chromaStride * CVPixelBufferGetHeightOfPlane(frame, 1))
    for y in 0..<CVPixelBufferGetHeightOfPlane(frame, 1) {
        memset(chroma + y * chromaStride, 128, LumaFrames.width)
    }
    return frame
}

private func matrixAttachment(of buffer: CVPixelBuffer) -> String? {
    CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
}
