//
//  FramePanRenderer.swift
//  StreamKit
//
//  Created by fork:frame-interpolation on 2026/11/25.
//
//  镜头甩动时的中间帧：按量到的位移生成（Metal）。四个核：panStillMask 先标出前后两张里
//  不动的像素，然后三选一——panMidpoint（双向内插，测试基准）、panExtrapolate（朴素整场外推，
//  对照基准）、panSynthesize（逐像素候选竞选，正式路径）。
//  生命周期与线程约定和 FrameEnhancer 相同：由 StreamRenderer 持有，只在 StreamKit.render 串行队列上调用，无需加锁。
//

import CoreVideo
import Foundation
import Metal
import os

final class FramePanRenderer {
    /// 两张在同一位置的像素差不到这么多算「不动的」，中间帧原样保留（约 3 个灰度级，压缩噪声的量级）
    private static let stillTolerance: Float = 3.0 / 255.0
    /// 前后两张在同一块画面上取样，差不到这么多算对得上（约 12 个灰度级）。对不上、而前一张那一点不动：那是界面，不用它
    private static let agreementTolerance: Float = 12.0 / 255.0
    private static let threadsPerThreadgroup = MTLSize(width: 16, height: 16, depth: 1)

    /// 与 StreamShaders.metal 的 PanMidpointCB 布局一一对应
    private struct ShaderConstants {
        var extent: SIMD2<UInt32>
        var grid: SIMD2<UInt32>
        var protect: Float
        var tolerance: Float
        var pad: UInt32
    }

    private struct PoolKey: Hashable {
        let format: OSType
        let width: Int
        let height: Int
    }

    private let commandQueue: MTLCommandQueue
    private let textureCache: CVMetalTextureCache
    private let maskPipeline: MTLComputePipelineState
    private let midpointPipeline: MTLComputePipelineState
    private let extrapolatePipeline: MTLComputePipelineState
    private let synthesizePipeline: MTLComputePipelineState
    /// 中间帧的缓冲池，按「像素格式 + 尺寸」复用
    private var pools: [PoolKey: CVPixelBufferPool] = [:]
    /// 「不动的像素」的掩码，按尺寸复用
    private var masks: [PoolKey: MTLTexture] = [:]
    private let log = Logger(category: .render)

    init?(metalDevice: MTLDevice, library: MTLLibrary) {
        guard let maskFunction = library.makeFunction(name: "panStillMask"),
            let midpointFunction = library.makeFunction(name: "panMidpoint"),
            let extrapolateFunction = library.makeFunction(name: "panExtrapolate"),
            let synthesizeFunction = library.makeFunction(name: "panSynthesize"),
            let maskPipeline = try? metalDevice.makeComputePipelineState(function: maskFunction),
            let midpointPipeline = try? metalDevice.makeComputePipelineState(
                function: midpointFunction
            ),
            let extrapolatePipeline = try? metalDevice.makeComputePipelineState(
                function: extrapolateFunction
            ),
            let synthesizePipeline = try? metalDevice.makeComputePipelineState(
                function: synthesizeFunction
            ),
            let commandQueue = metalDevice.makeCommandQueue()
        else { return nil }

        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, metalDevice, nil, &cache) == kCVReturnSuccess,
            let cache
        else { return nil }

        self.commandQueue = commandQueue
        self.textureCache = cache
        self.maskPipeline = maskPipeline
        self.midpointPipeline = midpointPipeline
        self.extrapolatePipeline = extrapolatePipeline
        self.synthesizePipeline = synthesizePipeline
    }

    /// 在 previous 和 source 之间生成中间帧：画面按 pan 量到的位移挪了一半（双向内插）。
    /// 输出和 source 同尺寸、同像素格式（亮度、色度都搬；两张里几乎一样的像素原样保留）。
    /// 帧不满足要求或者 GPU 出错时返回 nil，由上层改用 VideoToolbox 插值
    func midpoint(previous: CVPixelBuffer, source: CVPixelBuffer, pan: FramePan) -> CVPixelBuffer? {
        warp(previous: previous, source: source, pan: pan, pipeline: midpointPipeline)
    }

    /// 外推中间帧：把 source（当前帧）沿 pan 量到的位移继续向前推半个间隔。
    /// 内容永远比当前帧「新」——没有时间回退；且从当前帧直接算，不需要等下一对帧，永不迟到。
    /// 不动的界面原样保留。帧不满足要求或者 GPU 出错时返回 nil，由上层处理。
    /// （朴素整场照搬版，留作 panSynthesize 的对照基准和测试参考）
    func extrapolate(previous: CVPixelBuffer, source: CVPixelBuffer, pan: FramePan)
        -> CVPixelBuffer?
    {
        warp(previous: previous, source: source, pan: pan, pipeline: extrapolatePipeline)
    }

    /// 逐像素竞选的外推中间帧（正式路径）：候选 = 本块/四邻/零矢量，按光度代价逐像素验证，
    /// 对不上的候选出局；全都对不上就定格当前帧。见 StreamShaders.metal 的 panSynthesize
    func synthesize(previous: CVPixelBuffer, source: CVPixelBuffer, pan: FramePan)
        -> CVPixelBuffer?
    {
        warp(previous: previous, source: source, pan: pan, pipeline: synthesizePipeline)
    }

    private func warp(
        previous: CVPixelBuffer,
        source: CVPixelBuffer,
        pan: FramePan,
        pipeline: MTLComputePipelineState
    ) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        guard width == CVPixelBufferGetWidth(previous),
            height == CVPixelBufferGetHeight(previous),
            width % 2 == 0,
            height % 2 == 0,
            CVPixelBufferGetPlaneCount(source) == 2,
            CVPixelBufferGetPlaneCount(previous) == 2,
            pan.shifts.count == FramePan.blockCount,
            let output = pooledBuffer(like: source),
            let previousPlanes = planeTextures(of: previous),
            let sourcePlanes = planeTextures(of: source),
            let outputPlanes = planeTextures(of: output),
            let mask = maskTexture(width: width, height: height),
            outputPlanes.luma.usage.contains(.shaderWrite),
            outputPlanes.chroma.usage.contains(.shaderWrite),
            let commands = commandQueue.makeCommandBuffer(),
            let encoder = commands.makeComputeCommandEncoder()
        else { return nil }

        var shifts = pan.shifts.map { SIMD2<Float>(Float($0.x), Float($0.y)) }
        var constants = ShaderConstants(
            extent: SIMD2(UInt32(width), UInt32(height)),
            grid: SIMD2(UInt32(FramePan.columns), UInt32(FramePan.rows)),
            protect: Self.stillTolerance,
            tolerance: Self.agreementTolerance,
            pad: 0
        )
        let threads = Self.threadsPerThreadgroup
        let groups = MTLSize(
            width: (width + threads.width - 1) / threads.width,
            height: (height + threads.height - 1) / threads.height,
            depth: 1
        )

        // 核 1：不动的像素
        encoder.setComputePipelineState(maskPipeline)
        encoder.setTexture(previousPlanes.luma, index: 0)
        encoder.setTexture(sourcePlanes.luma, index: 1)
        encoder.setTexture(mask, index: 2)
        encoder.setBytes(&constants, length: MemoryLayout<ShaderConstants>.stride, index: 2)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)

        // 核 2：搬移（双向内插 / 朴素外推 / 逐像素竞选外推）
        encoder.setComputePipelineState(pipeline)
        for (index, texture) in [
            previousPlanes.luma, previousPlanes.chroma, sourcePlanes.luma, sourcePlanes.chroma,
            outputPlanes.luma, outputPlanes.chroma, mask,
        ].enumerated() {
            encoder.setTexture(texture, index: index)
        }
        encoder.setBytes(
            &shifts,
            length: MemoryLayout<SIMD2<Float>>.stride * shifts.count,
            index: 1
        )
        encoder.setBytes(&constants, length: MemoryLayout<ShaderConstants>.stride, index: 2)
        encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threads)
        encoder.endEncoding()

        commands.commit()
        commands.waitUntilCompleted()
        withExtendedLifetime((previousPlanes, sourcePlanes, outputPlanes, mask)) {}

        guard commands.status == .completed else {
            log.error(
                "Pan midpoint failed: \(String(describing: commands.error), privacy: .public)"
            )

            return nil
        }

        CVBufferPropagateAttachments(source, output)
        return output
    }

    // MARK: - 私有

    /// 「不动的像素」的掩码（亮度平面的尺寸，一个像素一个字节）
    private func maskTexture(width: Int, height: Int) -> MTLTexture? {
        let key = PoolKey(format: 0, width: width, height: height)
        if let mask = masks[key] { return mask }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        descriptor.storageMode = .private
        guard let mask = commandQueue.device.makeTexture(descriptor: descriptor) else { return nil }

        masks[key] = mask
        return mask
    }

    private func pooledBuffer(like source: CVPixelBuffer) -> CVPixelBuffer? {
        let key = PoolKey(
            format: CVPixelBufferGetPixelFormatType(source),
            width: CVPixelBufferGetWidth(source),
            height: CVPixelBufferGetHeight(source)
        )

        if pools[key] == nil {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: key.format,
                kCVPixelBufferWidthKey: key.width,
                kCVPixelBufferHeightKey: key.height,
                kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            var pool: CVPixelBufferPool?
            guard
                CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
                    == kCVReturnSuccess,
                let pool
            else { return nil }

            pools[key] = pool
        }

        var buffer: CVPixelBuffer?
        guard let pool = pools[key],
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
            let buffer
        else { return nil }

        return buffer
    }

    private func planeTextures(of frame: CVPixelBuffer) -> PlaneTextures? {
        var lumaBacking: CVMetalTexture?
        var chromaBacking: CVMetalTexture?
        let lumaStatus = CVMetalTextureCacheCreateTextureFromImage(
            nil,
            textureCache,
            frame,
            nil,
            .r8Unorm,
            CVPixelBufferGetWidthOfPlane(frame, 0),
            CVPixelBufferGetHeightOfPlane(frame, 0),
            0,
            &lumaBacking
        )
        let chromaStatus = CVMetalTextureCacheCreateTextureFromImage(
            nil,
            textureCache,
            frame,
            nil,
            .rg8Unorm,
            CVPixelBufferGetWidthOfPlane(frame, 1),
            CVPixelBufferGetHeightOfPlane(frame, 1),
            1,
            &chromaBacking
        )
        guard lumaStatus == kCVReturnSuccess, chromaStatus == kCVReturnSuccess,
            let lumaBacking, let chromaBacking
        else { return nil }

        return PlaneTextures(luma: lumaBacking, chroma: chromaBacking)
    }
}
