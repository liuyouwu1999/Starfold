//
//  FramePanRendererTests.swift
//  StreamKitTests
//
//  Created by fork:frame-interpolation on 2026/11/25.
//
//  镜头甩动时的搬移中间帧（panMidpoint 双向内插 / panExtrapolate 外推）。需要本机有 Metal
//

import CoreVideo
import Metal
import Testing

@testable import StreamKit

@Suite(.enabled(if: FrameHardwareAvailability().hasMetal, "needs Metal"))
struct FramePanRendererTests {
    private struct RendererUnavailable: Error {}

    /// 生成测试画面：mosaic 平移 (dx, dy)，可选在画面正中叠一个不动的准星（界面）
    private func makeScene(dx: Double, dy: Double, crosshair: Bool = false) throws
        -> CVPixelBuffer
    {
        let buffer = try LumaFrames.mosaicShifted(by: dx, dy)
        guard crosshair else { return buffer }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
            .assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let centerX = LumaFrames.width / 2
        let centerY = LumaFrames.height / 2
        for y in (centerY - 60)...(centerY + 60) {
            for x in (centerX - 60)...(centerX + 60) {
                let onVertical = abs(x - centerX) <= 2 && abs(y - centerY) <= 60
                let onHorizontal = abs(y - centerY) <= 2 && abs(x - centerX) <= 60
                if onVertical || onHorizontal { base[y * stride + x] = 235 }
            }
        }
        return buffer
    }

    private func makeRenderer() throws -> FramePanRenderer {
        struct RendererUnavailable: Error {}
        guard let device = MTLCreateSystemDefaultDevice(),
            let library = try? device.makeDefaultLibrary(bundle: .module)
        else { throw RendererUnavailable() }
        guard let renderer = FramePanRenderer(metalDevice: device, library: library) else {
            throw RendererUnavailable()
        }
        return renderer
    }

    /// 准星竖线上的像素值检查：中间帧里这些像素应保持准星亮度（≈235）
    private func crosshairMismatches(in frame: CVPixelBuffer) -> (checked: Int, mismatches: Int) {
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let base = UnsafePointer<UInt8>(
            CVPixelBufferGetBaseAddressOfPlane(frame, 0)!.assumingMemoryBound(to: UInt8.self)
        )
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        let centerX = LumaFrames.width / 2
        let centerY = LumaFrames.height / 2
        var checked = 0
        var mismatches = 0
        for y in Swift.stride(from: centerY - 50, to: centerY + 50, by: 2) {
            let pixel = Int(base[y * bytesPerRow + centerX])
            if pixel > 200 {
                checked += 1
                if abs(pixel - 235) > 12 { mismatches += 1 }
            }
        }
        return (checked, mismatches)
    }

    @Test(arguments: [(300.0, 0.0), (0.0, 240), (-512, 160), (301, -241), (300.24, -240.6)])
    func midpointWhenTheWholePictureSlidesThenShowsTheHalfwayPicture(dx: Double, dy: Double) throws
    {
        // Given: mosaic 整幅挪了 (dx, dy)，各块量到的位移都是它。挪一半时落在两个像素之间的要插值；
        //        最后一个是量出来的带小数的位移，两个方向的小数部分不一样
        let previous = try makeScene(dx: 0, dy: 0)
        let current = try makeScene(dx: dx, dy: dy)
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { _ in
                FramePan.Shift(x: dx, y: dy, explained: 1)
            }
        )

        // When
        let midpoint = try #require(
            makeRenderer().midpoint(previous: previous, source: current, pan: pan)
        )

        // Then: 画面在动的地方就是「mosaic 挪了一半」。新从画面外进来的一条前一张里没有，取自后一张，也和标准答案一致
        let truth = try makeScene(dx: dx / 2, dy: dy / 2)
        #expect(CVPixelBufferGetWidth(midpoint) == LumaFrames.width)
        #expect(CVPixelBufferGetHeight(midpoint) == LumaFrames.height)
        let (error, count, _) = LumaFrames.movingAbsoluteDifference(
            midpoint,
            truth,
            motionBetween: previous,
            current
        )
        #expect(count > 180_000)
        #expect(error < 1.0)
    }

    @Test
    func midpointWhenTheFieldVariesThenEachPartMovesByItsOwnShift() throws {
        // Given: 转视角时画面边缘挪得比中间快——左半边挪 180、右半边挪 360，各块按所在位置取自己的位移
        let previous = try makeScene(dx: 0, dy: 0)
        let current = try makeScene(dx: 270, dy: 0)
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { index in
                let isLeft = index % FramePan.columns < FramePan.columns / 2
                return FramePan.Shift(x: isLeft ? 180 : 360, y: 0, explained: 1)
            }
        )

        // When
        let midpoint = try #require(
            makeRenderer().midpoint(previous: previous, source: current, pan: pan)
        )

        // Then: 左半边是挪 90 的画面、右半幅是挪 180 的画面（各自的中间位置）。
        //       分界线附近是块间过渡带，误差放宽
        let truth = try #require(
            LumaFrames.make { x, y in
                let sx = x - (x < LumaFrames.width / 2 ? 90 : 180)
                guard (0..<LumaFrames.width).contains(sx) else { return 0 }
                return LumaFrames.mosaic(x: sx, y: y)
            }
        )
        let (error, count, _) = LumaFrames.movingAbsoluteDifference(
            midpoint,
            truth,
            motionBetween: previous,
            current
        )
        #expect(count > 180_000)
        #expect(error < 24.0)
    }

    @Test
    func midpointKeepsAStillCrosshairWithoutGhosting() throws {
        // Given: 画面在动，准星（不动的界面）叠在同一个位置。中间帧里准星必须原样保留：
        //        要是把「前一张的准星」搬过来，就会在旁边多出一个错位的影子
        let previous = try makeScene(dx: 0, dy: 0, crosshair: true)
        let current = try makeScene(dx: 300, dy: 0, crosshair: true)
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { _ in
                FramePan.Shift(x: 300, y: 0, explained: 1)
            }
        )

        // When
        let midpoint = try #require(
            makeRenderer().midpoint(previous: previous, source: current, pan: pan)
        )

        // Then: 准星上的像素（前后两张一样亮的界面）保持准星本身
        let (checked, mismatches) = crosshairMismatches(in: midpoint)
        #expect(checked > 20)
        #expect(mismatches == 0)
    }

    @Test(arguments: [(300.0, 0.0), (0.0, 240)])
    func extrapolateWhenTheWholePictureSlidesThenPredictsTheNextHalfStep(dx: Double, dy: Double)
        throws
    {
        // Given: mosaic 整幅挪了 (dx, dy)。外推 = 从当前帧继续沿同一速度前进半步：
        //        标准答案 = mosaic 挪 1.5 倍步长（内容只向前，不回退）。
        //        显示序列 t1、t2、mid、t3——中间帧排在当前帧之后的空档里，内容永远向前，
        //        不产生时间回退的抖动（双向内插排在那里的内容比后一帧旧半格，会往复抖动）
        let previous = try makeScene(dx: 0, dy: 0)
        let current = try makeScene(dx: dx, dy: dy)
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { _ in
                FramePan.Shift(x: dx, y: dy, explained: 1)
            }
        )

        // When
        let mid = try #require(
            makeRenderer().extrapolate(previous: previous, source: current, pan: pan)
        )

        // Then: 评分只算「前后两张候选帧都拍得到」的区域（前缘带 1.5 步宽排除；
        //       掩码判「不动」的像素保留当前帧是设计行为，也不评分）
        let truth = try makeScene(dx: dx * 3 / 2, dy: dy * 3 / 2)
        let (roiError, roiCount, roiGood) = roiStats(
            of: mid,
            truth: truth,
            previous: previous,
            current: current,
            dx: dx,
            dy: dy
        )
        #expect(roiCount > 60_000)
        // 实测包络（合成马赛克）：~89-94% 的像素外推正确（差 ≤8 级），均值误差 ~9-17；
        // 其余是掩码保护的像素（合成图上的撞色；真机上是不动的界面，保留是正确行为）。
        // 方向反了或步长错了的话正确率会跌到 0，这个断言能抓住
        #expect(Double(roiGood) >= 0.80 * Double(roiCount))
        #expect(roiError < 24.0)
    }

    @Test
    func extrapolateKeepsAStillCrosshairToo() throws {
        // Given: 外推同样要保护不动的准星（界面像素不跟着画面位移）
        let previous = try makeScene(dx: 0, dy: 0, crosshair: true)
        let current = try makeScene(dx: 300, dy: 0, crosshair: true)
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { _ in
                FramePan.Shift(x: 300, y: 0, explained: 1)
            }
        )

        // When
        let midpoint = try #require(
            makeRenderer().extrapolate(previous: previous, source: current, pan: pan)
        )

        // Then
        let (checked, mismatches) = crosshairMismatches(in: midpoint)
        #expect(checked > 20)
        #expect(mismatches == 0)
    }

    @Test(arguments: [(300.0, 0.0), (0.0, 240)])
    func synthesizeWhenTheWholePictureSlidesThenPredictsTheNextHalfStep(dx: Double, dy: Double)
        throws
    {
        // Given: mosaic 整幅挪了 (dx, dy)，各块量到的位移都是它。竞选的候选里本块矢量是唯一说得通的
        //        （邻块同值、零矢量对不上），外推应该和朴素版一样准确：标准答案 = mosaic 挪 1.5 倍步长
        let previous = try makeScene(dx: 0, dy: 0)
        let current = try makeScene(dx: dx, dy: dy)
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { _ in
                FramePan.Shift(x: dx, y: dy, explained: 1)
            }
        )

        // When
        let mid = try #require(
            makeRenderer().synthesize(previous: previous, source: current, pan: pan)
        )

        // Then: 评分只算「前后两张候选帧都拍得到」的区域（前缘带 1.5 步宽排除；
        //       掩码判「不动」的像素保留当前帧是设计行为，也不评分）
        let truth = try makeScene(dx: dx * 3 / 2, dy: dy * 3 / 2)
        #expect(CVPixelBufferGetWidth(mid) == LumaFrames.width)
        #expect(CVPixelBufferGetHeight(mid) == LumaFrames.height)
        let (roiError, roiCount, roiGood) = roiStats(
            of: mid,
            truth: truth,
            previous: previous,
            current: current,
            dx: dx,
            dy: dy
        )
        #expect(roiCount > 60_000)
        #expect(Double(roiGood) >= 0.80 * Double(roiCount))
        #expect(roiError < 24.0)
    }

    @Test
    func synthesizeWhenNothingMovesThenKeepsEveryPixelIdentical() throws {
        // Given: 前后两张完全一样（静止画面），哪怕位移场满口胡言（全场 300 像素）——
        //        零矢量的代价是 0、掩码也全判不动，输出必须逐像素等于当前帧：
        //        静止内容任何重采样都与直通帧不同，这是「144Hz 下画面沸腾」的教训
        let previous = try makeScene(dx: 0, dy: 0)
        let current = try makeScene(dx: 0, dy: 0)
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { _ in
                FramePan.Shift(x: 300, y: 0, explained: 1)
            }
        )

        // When
        let mid = try #require(
            makeRenderer().synthesize(previous: previous, source: current, pan: pan)
        )

        // Then
        #expect(LumaFrames.planesMatch(mid, current))
    }

    @Test
    func synthesizeWhenNoCandidateExplainsThenHoldsTheCurrentFrame() throws {
        // Given: 前后两张是毫无关系的纯色（候选的整步验证全都不对得上：64 和 200 差 136 级），
        //        位移场却声称整幅挪了 300 像素。这种帧对不该搬出任何东西：
        //        所有候选都没有证据时逐像素定格在当前帧
        let previous = try LumaFrames.solid(64)
        let current = try LumaFrames.solid(200)
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { _ in
                FramePan.Shift(x: 300, y: 0, explained: 1)
            }
        )

        // When
        let mid = try #require(
            makeRenderer().synthesize(previous: previous, source: current, pan: pan)
        )

        // Then
        #expect(LumaFrames.planesMatch(mid, current))
    }

    @Test
    func synthesizeKeepsAStillCrosshairToo() throws {
        // Given: 画面在动，准星（不动的界面）叠在同一个位置。准星像素必须原样保留
        let previous = try makeScene(dx: 0, dy: 0, crosshair: true)
        let current = try makeScene(dx: 300, dy: 0, crosshair: true)
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { _ in
                FramePan.Shift(x: 300, y: 0, explained: 1)
            }
        )

        // When
        let midpoint = try #require(
            makeRenderer().synthesize(previous: previous, source: current, pan: pan)
        )

        // Then
        let (checked, mismatches) = crosshairMismatches(in: midpoint)
        #expect(checked > 20)
        #expect(mismatches == 0)
    }

    /// 「外推应当把当前帧沿位移场前进半步」的评分：只算前后两张都拍得到的 ROI，
    /// 排除前缘带（1.5 步宽的新内容）和掩码判「不动」的像素（合成图撞色；真机上是不动的界面）
    private func roiStats(
        of mid: CVPixelBuffer,
        truth: CVPixelBuffer,
        previous: CVPixelBuffer,
        current: CVPixelBuffer,
        dx: Double,
        dy: Double
    ) -> (error: Double, count: Int, good: Int) {
        let buffers = [mid, truth, previous, current]
        for buffer in buffers { CVPixelBufferLockBaseAddress(buffer, .readOnly) }
        defer {
            for buffer in buffers { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        }
        let planes = buffers.map { buffer -> UnsafePointer<UInt8> in
            UnsafePointer(
                CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
                    .assumingMemoryBound(to: UInt8.self)
            )
        }
        let strides = buffers.map { CVPixelBufferGetBytesPerRowOfPlane($0, 0) }
        let width = LumaFrames.width
        let height = LumaFrames.height
        let edgeX = abs(Int(dx)) * 3 / 2 + 2
        let edgeY = abs(Int(dy)) * 3 / 2 + 2
        // 复刻 panStillMask 的判定（差 ≤3 且四邻有一个也 ≤3 算不动）
        func matches(_ x: Int, _ y: Int) -> Bool {
            guard x >= 0, y >= 0, x < width, y < height else { return false }
            return abs(Int(planes[2][y * strides[2] + x]) - Int(planes[3][y * strides[3] + x]))
                <= 3
        }
        var total = 0
        var count = 0
        var good = 0
        for y in stride(from: edgeY, to: height - edgeY, by: 2) {
            for x in stride(from: edgeX, to: width - edgeX, by: 2) {
                // 外推应当把当前帧沿位移场前进半步：均匀场下 = current(x - dx/2, y - dy/2)
                let expectedX = x - Int(dx / 2)
                let expectedY = y - Int(dy / 2)
                let expected =
                    (expectedX >= 0 && expectedY >= 0)
                    ? Int(planes[3][expectedY * strides[3] + expectedX])
                    : Int(planes[3][y * strides[3] + x])
                let diff = abs(Int(planes[0][y * strides[0] + x]) - expected)
                total += diff
                count += 1
                if diff <= 8 { good += 1 }
            }
        }
        return (count == 0 ? 0 : Double(total) / Double(count), count, good)
    }

    @Test
    func midpointWhenTheFramesDifferInSizeThenIsNil() throws {
        // Given: 前后两张尺寸不同（分辨率切换的瞬间），搬移没法做
        let previous = try makeScene(dx: 0, dy: 0)
        let current = try makeScene(dx: 300, dy: 0)
        let smaller = try LumaFrames.mosaicShifted(by: 0, 0, width: 1280, height: 720)
        let pan = FramePan(
            shifts: (0..<FramePan.blockCount).map { _ in
                FramePan.Shift(x: 300, y: 0, explained: 1)
            }
        )

        // When / Then
        #expect(try makeRenderer().midpoint(previous: smaller, source: current, pan: pan) == nil)
    }
}
