//
//  FrameStatsCalculatorTests.swift
//  StreamKitTests
//
//  Created by fork:frame-interpolation on 2026/11/23.
//
//  两个统计着色器的无头实测：造帧 → 跑 FrameStatsCalculator.stats → 检查统计值。
//  需要本机有 Metal，依赖 SwiftPM 资源包里的 default.metallib（Bundle.module）。
//

import CoreVideo
import Metal
import Testing

@testable import StreamKit

@Suite(.enabled(if: FrameHardwareAvailability().hasMetal, "needs Metal"))
struct FrameStatsCalculatorTests {
    // MARK: 差异统计核（frameDiffStats）

    @Test
    func statsWhenFramesAreIdenticalThenReportNoDifference() throws {
        // Given
        let frame = try LumaFrames.make(luma: LumaFrames.panorama)

        // When
        let stats = try stats(of: frame, against: frame)

        // Then
        #expect(stats.activeTiles == 0)
        #expect(stats.strongTiles == 0)
        #expect(stats.meanDiff == 0)
        #expect(stats.meanLumaDelta == 0)
        #expect(stats.motion == FrameMotion())
    }

    @Test
    func statsWhenFrameIsBlackThenMaxLumaTellsFullRangeFromLimitedRange() throws {
        // Given: 全范围视频的黑是 0，限幅视频的黑是 16
        let fullRange = try stats(of: LumaFrames.solid(0), against: LumaFrames.solid(0))
        let limitedRange = try stats(of: LumaFrames.solid(16), against: LumaFrames.solid(16))
        let blackMaxLuma = FrameDeduplicator().config.blackMaxLuma

        // Then: 只有全范围的黑低于全黑阈值
        #expect(fullRange.maxLuma < blackMaxLuma)
        #expect(limitedRange.maxLuma > blackMaxLuma)
        #expect(abs(limitedRange.maxLuma - 16.0 / 255) < 0.001)
    }

    @Test
    func statsWhenBrightnessJumpsGloballyThenEveryTileCounts() throws {
        // Given: 全局亮度跳变（闪光）：0 → 128
        let brighter = try stats(of: LumaFrames.solid(128), against: LumaFrames.solid(0))
        let darker = try stats(of: LumaFrames.solid(0), against: LumaFrames.solid(128))

        // Then
        let jump = 128.0 / 255
        #expect(brighter.activeTiles == 4096)
        #expect(brighter.strongTiles == 4096)
        #expect(abs(brighter.meanDiff - jump) < 0.002)
        #expect(abs(brighter.maxLuma - jump) < 0.002)
        // 亮度偏移带符号：候选帧减参考帧
        #expect(abs(brighter.meanLumaDelta - jump) < 0.002)
        #expect(abs(darker.meanLumaDelta + jump) < 0.002)
        // 纯亮度变化：没有任何平移能把它解释掉
        #expect(brighter.motion == FrameMotion())
    }

    @Test
    func statsWhenASmallRegionChangesThenCountExactlyItsTiles() throws {
        // Given: 中央 160×160 的亮块叠在均匀暗底上。采样网格 64x64 覆盖中央 84%，
        //        1080p 下每块 25.2×14.175 像素，亮块正好压住 6 列 × 12 行采样块
        let plain = try LumaFrames.solid(32)
        let withSquare = try LumaFrames.make { x, y in
            (880..<1040).contains(x) && (460..<620).contains(y) ? 224 : 32
        }

        // When
        let stats = try stats(of: withSquare, against: plain)

        // Then: 块数、全帧平均（按 4096 块归一）和最高亮度都对得上
        let share = 72 * (192.0 / 255) / 4096
        #expect(stats.activeTiles == 72)
        #expect(stats.strongTiles == 72)
        #expect(abs(stats.meanDiff - share) < 0.0005)
        #expect(abs(stats.meanLumaDelta - share) < 0.0005)
        #expect(abs(stats.maxLuma - 224.0 / 255) < 0.001)
    }

    // MARK: 小位移搜索核（shiftSad）

    @Test(arguments: [
        SubpixelShift(dx: 1.5, dy: -1),
        SubpixelShift(dx: 1, dy: 0.5),
        SubpixelShift(dx: 0.5, dy: 0.5),
        SubpixelShift(dx: -0.5, dy: 1.5),
        SubpixelShift(dx: -0.5, dy: 1.5, width: 1280, height: 720),
    ])
    func motionWhenSceneShiftsByAFractionOfAPixelThenReportsShiftAndExplanation(
        shift: SubpixelShift
    ) throws {
        // Given: 画面整体平移了带半像素的量：只有 x 方向半像素、只有 y 方向、两个方向都是、带负号的各一档，
        //        另加一档 720p（串流开头会掉到这个分辨率）。落在像素之间的采样值取相邻像素的平均
        let reference = try LumaFrames.make(
            width: shift.width,
            height: shift.height,
            luma: LumaFrames.mosaic
        )
        let candidate = try LumaFrames.mosaicShifted(
            by: shift.dx,
            shift.dy,
            width: shift.width,
            height: shift.height
        )

        // When
        let stats = try stats(of: candidate, against: reference)

        // Then: 找到的平移和实际一致，按它对齐后只剩 8 位量化的零头
        #expect(stats.motion.shiftX == shift.dx)
        #expect(stats.motion.shiftY == shift.dy)
        #expect(stats.motion.explained > 0.9)
    }

    @Test
    func motionWhenShiftIsAtTheSearchBoundaryThenIsStillFound() throws {
        // Given: 左移 8 像素、下移 8 像素——搜索半径的角上
        let reference = try LumaFrames.make(luma: LumaFrames.panorama)
        let candidate = try LumaFrames.make { x, y in
            guard x + 8 < LumaFrames.width, y >= 8 else { return 0 }
            return LumaFrames.panorama(x: x + 8, y: y - 8)
        }

        // When
        let stats = try stats(of: candidate, against: reference)

        // Then
        #expect(stats.motion.shiftX == -8)
        #expect(stats.motion.shiftY == 8)
        #expect(stats.motion.explained > 0.99)
    }

    @Test
    func motionWhenShiftTiesAcrossTheOtherAxisThenTakesTheSmallest() throws {
        // Given: 横向渐变整体右移 1 像素：画面不随纵坐标变化，所有 (右移 1 像素, 上下任意) 的假设得分相同
        let reference = try LumaFrames.make { x, _ in
            UInt8(clamping: x * 224 / LumaFrames.width + 16)
        }
        let candidate = try LumaFrames.make { x, _ in
            guard x >= 1 else { return UInt8(clamping: 16) }
            return UInt8(clamping: (x - 1) * 224 / LumaFrames.width + 16)
        }

        // When
        let stats = try stats(of: candidate, against: reference)

        // Then: 报的是纯水平位移，不该带上竖直分量
        #expect(stats.motion.shiftX == 1)
        #expect(stats.motion.shiftY == 0)
        #expect(stats.motion.explained > 0.9)
    }

    @Test(arguments: 1...12)
    func motionWhenOnlyNoiseDiffersThenExplainsAlmostNothing(seed: UInt32) throws {
        // Given: 画面没动，两帧各带独立的逐像素随机噪声（最大 ±8），幅度和慢摇的帧差相当。
        //        上千个非零平移假设里总有一个碰巧得分略低，但不该低到像真的平移
        func noisy(_ value: UInt32) throws -> CVPixelBuffer {
            try LumaFrames.make { x, y in
                let hash = UInt32(x) &* 73_856_093 ^ UInt32(y) &* 19_349_663 ^ value &* 83_492_791
                return UInt8(clamping: 128 + Int(hash % 17) - 8)
            }
        }

        // When
        let stats = try stats(of: try noisy(seed), against: try noisy(seed + 100))

        // Then: 这 12 对里最高 0.08。上限定在 0.12：去掉噪声补偿会升到 0.18，只看一半采样点会升到 0.15，
        //       都要能拦住；门槛是 0.3
        #expect(stats.motion.explained < 0.12)
    }

    @Test
    func motionWhenContentIsUnrelatedThenExplainsAlmostNothing() throws {
        // Given: 两帧内容无关（切镜）：没有哪个平移能让帧差明显变小
        let reference = try LumaFrames.make(luma: LumaFrames.panorama)
        let candidate = try LumaFrames.make { x, _ in
            UInt8(clamping: x * 224 / LumaFrames.width + 16)
        }

        // When
        let stats = try stats(of: candidate, against: reference)

        // Then
        #expect(stats.motion.explained < FrameDeduplicator().config.motionGate)
    }

    @Test(arguments: [1, 2])
    func motionWhenStaticTextOverlaysASlowPanThenStillFindsIt(shift: Int) throws {
        // Given: 低对比的暗场景缓慢右移，画面下方叠着两行不动的亮字幕。
        //        落在笔画上的采样点只要画面一动，差值就是字幕的全部对比度；
        //        差值不封顶的话，这几十个采样点就压过了整个画面的慢摇
        func scene(shiftedTo shift: Int) throws -> CVPixelBuffer {
            try LumaFrames.make { x, y in
                guard x >= shift else { return LumaFrames.dusk(x: x, y: y) }
                return LumaFrames.subtitles(x: x, y: y) ? 210 : LumaFrames.dusk(x: x - shift, y: y)
            }
        }

        // When
        let stats = try stats(of: try scene(shiftedTo: shift), against: try scene(shiftedTo: 0))

        // Then: 亮度规则会把它当成重复帧，运动门必须认出这次平移
        #expect(stats.meanDiff < FrameDeduplicator().config.maxDupMeanDiff)
        #expect(stats.motion.shiftX == Double(shift))
        #expect(stats.motion.shiftY == 0)
        #expect(stats.motion.explained >= FrameDeduplicator().config.motionGate)
    }

    // MARK: 分块位移核（panBlockShift）

    @Test(arguments: [(300, 0), (-512, 0), (0, 240), (-416, -304)])
    func panWhenTheWholePictureSlidesThenEveryBlockReportsTheSlide(dx: Int, dy: Int) throws {
        // Given: 整幅画面挪了 (dx, dy) 像素。mosaic 的硬边缘钉得住位置
        let size = (width: LumaFrames.width, height: LumaFrames.height)
        let reference = try LumaFrames.mosaicShifted(
            by: 0,
            0,
            width: size.width,
            height: size.height
        )
        let candidate = try LumaFrames.mosaicShifted(
            by: Double(dx),
            Double(dy),
            width: size.width,
            height: size.height
        )

        // When
        let pan = try #require(try panShift(of: candidate, against: reference))

        // Then: 两张有重叠的地方，每一块量到的都是这个位移，对齐之后帧差几乎全消失。
        //       挪出画面、没有重叠的块（整幅往下挪 240 像素时的最上面一行）解释比例接近 0，判定时换成中位数。
        //       斜着挪 (−416, −304) 时只有 12 块完全重叠，所以下限取 12
        #expect(pan.shifts.count == FramePan.blockCount)
        let measured = pan.shifts.filter { $0.explained > 0.9 }
        #expect(measured.count >= 12)
        for block in measured {
            #expect(abs(block.x - Double(dx)) <= 1)
            #expect(abs(block.y - Double(dy)) <= 1)
        }
        let camera = try #require(pan.cameraPan())
        #expect(
            camera.shifts.allSatisfy { abs($0.x - Double(dx)) <= 1 && abs($0.y - Double(dy)) <= 1 }
        )
    }

    @Test
    func panWhenTheSlideIsAFractionOfAPixelThenReportsTheFraction() throws {
        // Given: 整幅画面右移 300.4 像素（半像素的部分取相邻像素的平均，见 mosaicShifted）
        let size = (width: LumaFrames.width, height: LumaFrames.height)
        let reference = try LumaFrames.mosaicShifted(
            by: 0,
            0,
            width: size.width,
            height: size.height
        )
        let candidate = try LumaFrames.mosaicShifted(
            by: 300.4,
            0,
            width: size.width,
            height: size.height
        )

        // When
        let pan = try #require(try panShift(of: candidate, against: reference))

        // Then
        let measured = pan.shifts.filter { $0.explained > 0.9 }
        #expect(measured.count >= 20)
        for block in measured {
            #expect(abs(block.x - 300.4) <= 0.3)
            #expect(abs(block.y) <= 0.3)
        }
    }

    @Test
    func panWhenOnlyAShapeMovesAcrossAStillPictureThenTheBlocksDoNotFollow() throws {
        // Given: 背景不动，一个 400×400 的亮方块横着挪了 300 像素（画面里有个东西在动，镜头没动）
        func scene(squareAt left: Int) throws -> CVPixelBuffer {
            try LumaFrames.make { x, y in
                (left..<left + 400).contains(x) && (340..<740).contains(y)
                    ? 240 : LumaFrames.panorama(x: x, y: y)
            }
        }

        // When
        let pan = try panShift(of: try scene(squareAt: 900), against: try scene(squareAt: 600))

        // Then: 压着方块的几块能对上方块自己的位移，但没动的块更多——可信中位是 0，
        //       聚不出统一的镜头位移，外推退回原始分块场（只动方块的块，背景原样）
        #expect(try #require(pan).confidentMedianShift == 0)
    }

    @Test
    func panWhenThePictureIsStillThenEveryBlockConfidentlyReportsNoMove() throws {
        // Given: 完全没动的画面。有起伏的块「不平移时的差」是 0，说明它没动——这是可信的测量结果，
        //        不是量不出来：画面里有个很大的东西在动、镜头没动时，靠这些块投反对票
        let frame = try LumaFrames.make(luma: LumaFrames.panorama)

        // When
        let pan = try #require(try panShift(of: frame, against: frame))

        // Then: 12×10 的小块里，panorama 的平缓块（实测 ~16/120）没有起伏、按设计量不出（不可信），
        //       其余大多数块可信地报「没动」。关键是没有任何一块声称自己动了
        #expect(pan.shifts.allSatisfy { $0.magnitude < 1 })
        let confidentStill = pan.shifts.filter { $0.explained == 1 }.count
        #expect(confidentStill >= 90)
    }

    @Test
    func panWhenPartOfThePictureIsFlatThenThoseBlocksDoNotVote() throws {
        // Given: 左边约 3/8 是纯色、其余是 mosaic；mosaic 内容整体右移 300 像素（两帧都有内容，
        //        只是相位平移）。纯色的块量不出位移，也不该当成「没动」。
        //        网格带中央边距：只对确定落在 mosaic 内部的列（5~9）断言位移，
        //        骑在分界上的列（4）和角落的退化块不碰
        func scene(shiftedTo shift: Int) throws -> CVPixelBuffer {
            try LumaFrames.make { x, y in
                guard x >= 720 else { return 100 }
                return LumaFrames.mosaic(x: x - shift, y: y)
            }
        }

        // When
        let pan = try #require(
            panShift(of: try scene(shiftedTo: 300), against: try scene(shiftedTo: 0))
        )

        // Then: mosaic 内部的块（确定无骑界的第 7~9 列）量到了位移；平坦的块（0~3 列）
        //       置信为 0（不投票）；骑界的列（4~6）与角落退化块不碰；镜头的位移聚得出来
        let textured = (7...9).flatMap { column in
            (0..<FramePan.rows).map { row in pan.shifts[row * FramePan.columns + column] }
        }
        #expect(textured.count == 3 * FramePan.rows)
        #expect(textured.allSatisfy { abs($0.x - 300) <= 1 && $0.explained > 0.9 })
        for column in 0...3 {
            let flat = (0..<FramePan.rows).map { row in pan.shifts[row * FramePan.columns + column]
            }
            #expect(flat.allSatisfy { $0.explained == 0 })
        }
        #expect(pan.cameraPan()?.largestShift ?? 0 >= FramePan.interpolationLimit)
    }

    @Test
    func panWhenTheFrameIsTooSmallToSplitIntoBlocksThenIsNil() throws {
        // Given: 64×64 的画面（统计用的其它用例里有这种尺寸），分不成块
        let small = try LumaFrames.make(width: 64, height: 64, luma: LumaFrames.mosaic)

        // When
        let calculator = try makeCalculator()

        // Then
        #expect(calculator.pan(candidate: small, reference: small) == nil)
        #expect(calculator.panMeasurements == 0)
    }
}

/// 亚像素平移的用例：位移（像素）和帧尺寸
struct SubpixelShift: CustomTestStringConvertible {
    let dx: Double
    let dy: Double
    var width = LumaFrames.width
    var height = LumaFrames.height

    var testDescription: String {
        "右移 \(dx)、下移 \(dy) 像素，\(width)×\(height)"
    }
}

private func makeCalculator() throws -> FrameStatsCalculator {
    let device = try #require(MTLCreateSystemDefaultDevice())
    let library = try device.makeDefaultLibrary(bundle: .module)
    return try #require(FrameStatsCalculator(metalDevice: device, library: library))
}

/// 分块量两张之间的大位移（量位移的门槛在管线里，这里直接调）
private func panShift(of candidate: CVPixelBuffer, against reference: CVPixelBuffer) throws
    -> FramePan?
{
    try makeCalculator().pan(candidate: candidate, reference: reference)
}

private func stats(of candidate: CVPixelBuffer, against reference: CVPixelBuffer) throws
    -> FrameDiffStats
{
    let calculator = try makeCalculator()
    let config = FrameDeduplicator().config

    return try #require(
        calculator.stats(
            candidate: candidate,
            reference: reference,
            tileThreshold: Float(config.tileDiffThreshold),
            strongThreshold: Float(config.strongTileThreshold)
        )
    )
}
