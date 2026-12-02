//
//  FrameStatsCalculator.swift
//  StreamKit
//
//  用 Metal 计算候选帧相对参考帧的 FrameDiffStats（去重统计 + 小位移搜索）。
//  另有一个单独的调用 pan(_:_:) 分块量两张之间的大位移（镜头甩动）：那个核贵得多，不跟着每一帧跑。
//  生命周期与线程约定与 FrameEnhancer 相同：由 StreamRenderer 持有，
//  仅在 StreamKit.render 串行队列上调用，无需加锁。
//
//  只处理 8-bit 双平面 YCbCr（420v / 420f，范围标签对统计没有影响）：亮度平面按 r8Unorm 映射后
//  就是 0...1 的 8-bit 刻度，FrameDeduplicator 的阈值均基于该刻度。其它像素格式由 FramePipeline 在更早处直通。
//

import CoreVideo
import Foundation
import Metal
import os

final class FrameStatsCalculator {
    private let commandQueue: MTLCommandQueue
    private let textureCache: CVMetalTextureCache
    private let diffPipeline: MTLComputePipelineState
    private let shiftPipeline: MTLComputePipelineState
    /// 分块大位移核（镜头甩动）。机器上线程组内存不够它用时是 nil，不量
    private let panPipeline: MTLComputePipelineState?
    private let diffStatsBuffer: MTLBuffer
    private let shiftStatsBuffer: MTLBuffer
    private let panStatsBuffer: MTLBuffer
    private let log = Logger(category: .render)

    private enum Grid {
        static let tiles = 4096
        /// 小位移搜索的半径（像素）。半像素步长，每轴 4r+1 个假设，正中间那个是不平移
        static let shiftRadius = 8
        static let shiftSide = shiftRadius * 4 + 1
        static let stillIndex = shiftSide * shiftSide / 2
        /// 最后 3 个假设是对照（不平移，套用半像素假设的滤波窗）：只沿 x、只沿 y、两个方向
        static let firstControlIndex = shiftSide * shiftSide
        static let shiftHypotheses = firstControlIndex + 3
        /// 小位移搜索在中央 84% 区域里每轴取多少个采样点。必须能整除 256（着色器里每个线程组 256 线程）
        static let shiftSamples = 32
        /// 不平移的帧差在某一半采样点上平均不到这个值（约 0.1 个灰度级）时，假设就不参与比较：
        /// 那时帧差只是零星的量化噪声，哪个平移碰巧避开它们都算「解释掉」，比例没有意义
        static let minimumShiftBaseline: Float = 0.0004
        /// 半像素的假设里，参考帧比对照的参考帧多过了一道插值，白噪声被多压掉一些（噪声幅度只剩
        /// sqrt(7/8) 或 sqrt(25/32)，由两边的滤波权重算出）。纯噪声的画面上这些假设因此显得略好，
        /// 比较之前把余下的比例乘回这个倒数。单轴半像素用第一个，两个方向都是半像素用第二个
        static let halfShiftNoiseCompensation = (
            singleAxis: 1 / Double((7.0 / 8).squareRoot()),
            bothAxes: 1 / Double((25.0 / 32).squareRoot())
        )
        /// 分块大位移：粗搜的范围（缩小后的格数，横向、纵向）、精搜的半径（像素）、每块输出多少个 float
        static let panRange = SIMD2<UInt32>(64, 40)
        static let panRadius: UInt32 = 16
        static let panStride: UInt32 = 32
        static let panThreads = 512
    }

    /// 与 FrameStatsShaders.metal 的常量缓冲布局一一对应
    private struct DedupShaderConstants {
        var extent: SIMD2<UInt32>
        var tileThreshold: Float
        var strongThreshold: Float
        var pad0: UInt32
    }

    private struct ShiftShaderConstants {
        var extent: SIMD2<UInt32>
        var side: UInt32
        var tiles: UInt32
    }

    /// 与 FrameStatsShaders.metal 的 PanShiftCB 布局一一对应
    private struct PanShaderConstants {
        var extent: SIMD2<UInt32>
        var grid: SIMD2<UInt32>
        var range: SIMD2<UInt32>
        var factor: UInt32
        var radius: UInt32
        var stride: UInt32
    }

    init?(metalDevice: MTLDevice, library: MTLLibrary) {
        guard let commandQueue = metalDevice.makeCommandQueue(),
            let diffFunction = library.makeFunction(name: "frameDiffStats"),
            let shiftFunction = library.makeFunction(name: "shiftSad"),
            let diffPipeline = try? metalDevice.makeComputePipelineState(function: diffFunction),
            let shiftPipeline = try? metalDevice.makeComputePipelineState(function: shiftFunction),
            let panFunction = library.makeFunction(name: "panBlockShift"),
            let panStats = metalDevice.makeBuffer(
                length: MemoryLayout<Float>.stride * Int(Grid.panStride) * FramePan.blockCount,
                options: .storageModeShared
            ),
            let diffStats = metalDevice.makeBuffer(
                length: MemoryLayout<UInt32>.stride * 6,
                options: .storageModeShared
            ),
            let shiftStats = metalDevice.makeBuffer(
                length: MemoryLayout<UInt32>.stride * Grid.shiftHypotheses * 2,
                options: .storageModeShared
            )
        else { return nil }

        // panBlockShift 的线程组内存按「块 ≤ 48×32 格、范围 ±64/±40 格」的字面量开（window 数组 (32+80)×(48+128)）：
        // 改 Grid.panRange 或 panFactor 的上限必须同步改着色器里的字面量，越界写入 Metal 不会报错
        assert(
            Grid.panRange == SIMD2<UInt32>(64, 40),
            "panBlockShift 的线程组内存按 ±64/±40 格的字面量开：改 Grid.panRange 要同步改 FrameStatsShaders.metal"
        )

        // 分块大位移核把缩小图放在线程组内存里（约 27 KB），要 512 个线程一组。机器给不了就不跑这个核
        let panPipeline = try? metalDevice.makeComputePipelineState(function: panFunction)
        if let panPipeline,
            panPipeline.maxTotalThreadsPerThreadgroup < Grid.panThreads
                || panPipeline.staticThreadgroupMemoryLength
                    > metalDevice.maxThreadgroupMemoryLength
        {
            self.panPipeline = nil
        } else {
            self.panPipeline = panPipeline
        }

        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, metalDevice, nil, &cache) == kCVReturnSuccess,
            let textureCache = cache
        else { return nil }

        self.commandQueue = commandQueue
        self.textureCache = textureCache
        self.diffPipeline = diffPipeline
        self.shiftPipeline = shiftPipeline
        self.diffStatsBuffer = diffStats
        self.shiftStatsBuffer = shiftStats
        self.panStatsBuffer = panStats
    }

    /// 计算候选帧相对参考帧的差异统计。两帧必须同尺寸、同为 420v。
    func stats(
        candidate: CVPixelBuffer,
        reference: CVPixelBuffer,
        tileThreshold: Float,
        strongThreshold: Float
    ) -> FrameDiffStats? {
        let width = CVPixelBufferGetWidthOfPlane(candidate, 0)
        let height = CVPixelBufferGetHeightOfPlane(candidate, 0)
        guard let candidateLuma = lumaTexture(of: candidate),
            let referenceLuma = lumaTexture(of: reference),
            referenceLuma.width == width,
            referenceLuma.height == height,
            let commands = commandQueue.makeCommandBuffer(),
            let encoder = commands.makeComputeCommandEncoder()
        else { return nil }

        // 核 1：差异统计（单线程组 16x16，每线程 16 个采样块）
        var dedup = DedupShaderConstants(
            extent: SIMD2(UInt32(width), UInt32(height)),
            tileThreshold: tileThreshold,
            strongThreshold: strongThreshold,
            pad0: 0
        )
        encoder.setComputePipelineState(diffPipeline)
        encoder.setTexture(candidateLuma, index: 0)
        encoder.setTexture(referenceLuma, index: 1)
        encoder.setBuffer(diffStatsBuffer, offset: 0, index: 0)
        encoder.setBytes(&dedup, length: MemoryLayout<DedupShaderConstants>.stride, index: 1)
        encoder.dispatchThreadgroups(
            MTLSize(width: 1, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
        )

        // 核 2：小位移搜索（每个线程组管 256/tiles 个假设，每线程一行采样点）
        let threadsPerGroup = 256
        let hypothesesPerGroup = threadsPerGroup / Grid.shiftSamples
        var shift = ShiftShaderConstants(
            extent: SIMD2(UInt32(width), UInt32(height)),
            side: UInt32(Grid.shiftSide),
            tiles: UInt32(Grid.shiftSamples)
        )
        encoder.setComputePipelineState(shiftPipeline)
        encoder.setTexture(candidateLuma, index: 0)
        encoder.setTexture(referenceLuma, index: 1)
        encoder.setBuffer(shiftStatsBuffer, offset: 0, index: 0)
        encoder.setBytes(&shift, length: MemoryLayout<ShiftShaderConstants>.stride, index: 1)
        encoder.dispatchThreadgroups(
            MTLSize(
                width: (Grid.shiftHypotheses + hypothesesPerGroup - 1) / hypothesesPerGroup,
                height: 1,
                depth: 1
            ),
            threadsPerThreadgroup: MTLSize(width: threadsPerGroup, height: 1, depth: 1)
        )
        encoder.endEncoding()

        commands.commit()
        commands.waitUntilCompleted()
        withExtendedLifetime((candidateLuma, referenceLuma)) {}

        guard commands.status == .completed else {
            log.error("Frame stats failed: \(String(describing: commands.error), privacy: .public)")

            return nil
        }

        return parseStats()
    }

    /// 量过多少次位移。只在渲染队列上读写；测试用来看管线是不是只在该量的时候量
    private(set) var panMeasurements = 0

    /// 分块量两张之间的大位移（镜头甩动）。这个核比统计那两个贵得多（1080p 约 2 毫秒），不跟着每一帧跑：
    /// 调用方只在画面变化大到可能甩头的时候才调。画面太小分不成块、或者这台机器跑不了这个核时是 nil
    func pan(candidate: CVPixelBuffer, reference: CVPixelBuffer) -> FramePan? {
        let width = CVPixelBufferGetWidthOfPlane(candidate, 0)
        let height = CVPixelBufferGetHeightOfPlane(candidate, 0)
        guard let panPipeline, let factor = Self.panFactor(width: width, height: height),
            let candidateLuma = lumaTexture(of: candidate),
            let referenceLuma = lumaTexture(of: reference),
            referenceLuma.width == width,
            referenceLuma.height == height,
            let commands = commandQueue.makeCommandBuffer(),
            let encoder = commands.makeComputeCommandEncoder()
        else { return nil }

        panMeasurements += 1

        var pan = PanShaderConstants(
            extent: SIMD2(UInt32(width), UInt32(height)),
            grid: SIMD2(UInt32(FramePan.columns), UInt32(FramePan.rows)),
            range: Grid.panRange,
            factor: UInt32(factor),
            radius: Grid.panRadius,
            stride: Grid.panStride
        )
        encoder.setComputePipelineState(panPipeline)
        encoder.setTexture(candidateLuma, index: 0)
        encoder.setTexture(referenceLuma, index: 1)
        encoder.setBuffer(panStatsBuffer, offset: 0, index: 0)
        encoder.setBytes(&pan, length: MemoryLayout<PanShaderConstants>.stride, index: 1)
        encoder.dispatchThreadgroups(
            MTLSize(width: FramePan.blockCount, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: Int(Grid.panThreads), height: 1, depth: 1)
        )
        encoder.endEncoding()

        commands.commit()
        commands.waitUntilCompleted()
        withExtendedLifetime((candidateLuma, referenceLuma)) {}

        guard commands.status == .completed else {
            log.error("Frame pan failed: \(String(describing: commands.error), privacy: .public)")

            return nil
        }

        return parsePan()
    }

    /// 分块的大位移把每块缩成 1/factor 再粗搜。取最小的倍数，让缩完的块不超过 48×32 格（着色器的线程组内存按这个上限开）；
    /// 缩完的块不到 8×8 格量不准，这样的小画面不量（nil）
    private static func panFactor(width: Int, height: Int) -> Int? {
        [8, 16].first { factor in
            let cells = (
                (width / factor + FramePan.columns - 1) / FramePan.columns,
                (height / factor + FramePan.rows - 1) / FramePan.rows
            )
            return (8...48).contains(cells.0) && (8...32).contains(cells.1)
        }
    }

    // MARK: - 私有

    private func parseStats() -> FrameDiffStats {
        let diff = diffStatsBuffer.contents().assumingMemoryBound(to: UInt32.self)
        let activeTiles = Int(diff[0])
        let strongTiles = Int(diff[2])
        let tiles = Double(Grid.tiles)

        return FrameDiffStats(
            activeTiles: activeTiles,
            strongTiles: strongTiles,
            meanDiff: Double(diff[1]) / 65536.0 / tiles,
            meanLumaDelta: (Double(diff[4]) - Double(diff[5])) / 65535.0 / tiles,
            motion: parseMotion(),
            maxLuma: Double(diff[3]) / 65535.0
        )
    }

    /// 分块的大位移。每块 32 个 float（布局见 FrameStatsShaders.metal 的 panBlockShift）：
    /// 最后一轮的得分在最佳点的左右、上下各取一个做抛物线拟合，得到亚像素的位移；最佳点和「不平移」的比是解释比例。
    /// 不平移时的差接近 0 的块不用搜：有起伏的就是没动（位移 0，可信），没起伏的量不出位移（不可信）
    private func parsePan() -> FramePan {
        let values = panStatsBuffer.contents().assumingMemoryBound(to: Float.self)

        return FramePan(
            shifts: (0..<FramePan.blockCount).map { block in
                let base = block * Int(Grid.panStride)
                guard values[base] > 0 else { return FramePan.Shift(x: 0, y: 0, explained: 0) }

                let still = values[base + 3]
                if still < 0.004 {
                    return values[base + 30] < 0.01
                        ? FramePan.Shift(x: 0, y: 0, explained: 0)
                        : FramePan.Shift(x: 0, y: 0, explained: 1)
                }

                let best = Int(values[base + 29])
                let bestScore = values[base + 4 + best]
                let column = best % 5
                let row = best / 5
                // 抛物线拟合：最小值两侧各一个点。出了 ±radius 没有比过的记的是 -1，这时不修正
                func subPixel(before: Float, after: Float) -> Double {
                    guard before >= 0, after >= 0 else { return 0 }
                    let denominator = before - 2 * bestScore + after
                    guard denominator > 0.000_001 else { return 0 }
                    return min(max(0.5 * Double(before - after) / Double(denominator), -0.5), 0.5)
                }

                // 着色器量的是「前一张里的什么位置和当前帧的这一块对得上」，位移是它的相反数
                // 亚像素修正的采样：最佳点的左右（上下）各一个
                let fineX =
                    column > 0 && column < 4
                    ? subPixel(
                        before: values[base + 4 + best - 1],
                        after: values[base + 4 + best + 1]
                    ) : 0
                let fineY =
                    row > 0 && row < 4
                    ? subPixel(
                        before: values[base + 4 + best - 5],
                        after: values[base + 4 + best + 5]
                    ) : 0
                return FramePan.Shift(
                    x: -(Double(values[base + 1]) + fineX),
                    y: -(Double(values[base + 2]) + fineY),
                    explained: max(0, 1 - Double(bestScore) / Double(still))
                )
            }
        )
    }

    /// 不平移时的平均亮度差，和最好的那个非零平移比：少掉的部分就是被这个平移解释掉的帧差。
    /// 解释掉的比例取两半采样点里较差的那半：噪声上碰巧得分低的假设，换一半数据就不成立了。
    /// 每帧在渲染队列上跑，这里只用标量和预先算好的表，不分配内存
    private func parseMotion() -> FrameMotion {
        let sad = shiftStatsBuffer.contents().assumingMemoryBound(to: Float.self)
        // 着色器写出的值是这一半采样点的和除以全部采样点数，所以它的一半才是这一半的平均亮度差
        let quiet = Grid.minimumShiftBaseline / 2
        var best: (index: Int, ratio: Double)?
        for index in Self.shiftOrder {
            // 每个假设都先换算成「相对自己那个不平移基线还剩几成」再比：半像素的假设和套了同一个滤波窗的
            // 对照比（见着色器），它的帧差被滤波压小过，不能直接和整数假设比
            let controlEven = sad[2 * Self.baselineIndices[index]]
            let controlOdd = sad[2 * Self.baselineIndices[index] + 1]
            guard controlEven >= quiet || controlOdd >= quiet else { continue }

            var worst: Float = 0
            if controlEven >= quiet { worst = sad[2 * index] / controlEven }
            if controlOdd >= quiet { worst = max(worst, sad[2 * index + 1] / controlOdd) }
            let ratio = Double(worst) * Self.noiseCompensations[index]
            if ratio < (best?.ratio ?? 1) {
                best = (index, ratio)
            }
        }
        guard let best else { return FrameMotion() }

        let shift = Self.shift(ofHypothesis: best.index)
        return FrameMotion(explained: 1 - best.ratio, shiftX: shift.x, shiftY: shift.y)
    }

    /// 假设索引对应的平移（像素，半像素步长）
    private static func shift(ofHypothesis index: Int) -> (x: Double, y: Double) {
        (
            Double(index % Grid.shiftSide - Grid.shiftRadius * 2) / 2,
            Double(index / Grid.shiftSide - Grid.shiftRadius * 2) / 2
        )
    }

    /// 一个假设该和哪个不平移的帧差比：含半像素的假设用套了同一滤波窗的对照，其余用未滤波的不平移
    private static func baselineIndex(ofHypothesis index: Int) -> Int {
        let shift = shift(ofHypothesis: index)
        if shift.x != shift.x.rounded() && shift.y != shift.y.rounded() {
            return Grid.firstControlIndex + 2
        }
        if shift.x != shift.x.rounded() { return Grid.firstControlIndex }
        if shift.y != shift.y.rounded() { return Grid.firstControlIndex + 1 }
        return Grid.stillIndex
    }

    /// 半像素假设的噪声补偿系数（见 Grid.halfShiftNoiseCompensation）；整像素的假设不补偿
    private static func noiseCompensation(ofHypothesis index: Int) -> Double {
        let shift = shift(ofHypothesis: index)
        let halfX = shift.x != shift.x.rounded()
        let halfY = shift.y != shift.y.rounded()
        if halfX && halfY { return Grid.halfShiftNoiseCompensation.bothAxes }
        if halfX || halfY { return Grid.halfShiftNoiseCompensation.singleAxis }
        return 1
    }

    /// 每个假设该和哪个不平移的帧差比（见 baselineIndex(ofHypothesis:)），预先算好
    private static let baselineIndices: [Int] = (0..<Grid.shiftHypotheses).map(
        baselineIndex(ofHypothesis:)
    )

    /// 每个假设的噪声补偿系数（见 noiseCompensation(ofHypothesis:)），预先算好
    private static let noiseCompensations: [Double] = (0..<Grid.shiftHypotheses).map(
        noiseCompensation(ofHypothesis:)
    )

    /// 比较各平移假设的顺序（不含不平移和对照）：平移小的先比。得分打平时保留先比较到的那个，
    /// 也就是平移最小的——只沿一个方向变化的画面里，另一个方向上的所有假设得分相同，
    /// 按平铺顺序扫会把这种画面报成斜着平移。
    private static let shiftOrder: [Int] = {
        func sortKey(_ index: Int) -> (Double, Int) {
            let shift = shift(ofHypothesis: index)
            return (shift.x * shift.x + shift.y * shift.y, index)
        }
        return (0..<Grid.firstControlIndex).filter { $0 != Grid.stillIndex }.sorted {
            sortKey($0) < sortKey($1)
        }
    }()

    private func lumaTexture(of frame: CVPixelBuffer) -> MTLTexture? {
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil,
            textureCache,
            frame,
            nil,
            .r8Unorm,
            CVPixelBufferGetWidthOfPlane(frame, 0),
            CVPixelBufferGetHeightOfPlane(frame, 0),
            0,
            &cvTexture
        )
        guard status == kCVReturnSuccess, let cvTexture else { return nil }

        return CVMetalTextureGetTexture(cvTexture)
    }
}
