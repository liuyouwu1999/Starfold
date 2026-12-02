//
//  FrameEnhancer.swift
//  StreamKit
//
//  Created by Jiawen Sun on 2026/09/28.
//

import CoreGraphics
import CoreVideo
import Metal
import os

#if canImport(MetalFX)
import MetalFX
#endif

final class FrameEnhancer {
    /// 与 StreamShaders.metal 的 RcasParams 布局一一对应（4 个 float）
    private struct RCASUniforms {
        var stops: Float
        var width: Float
        var height: Float
        var pad: Float = 0
    }

    private struct ScalerKey: Hashable {
        var inputWidth: Int
        var inputHeight: Int
        var outputWidth: Int
        var outputHeight: Int
    }

    private let metalDevice: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let renderPipelines: RenderPipelines
    private let textureCache: CVMetalTextureCache
    private let outputPool: OutputBufferPool
    private let intermediateTextures: IntermediateTextures
    private let log = Logger(category: .render)

    #if canImport(MetalFX)
    /// 按「输入×输出尺寸」缓存缩放器。串流分辨率波动（1080p↔720p 来回切）时同一对尺寸反复出现，
    /// 每次都重建缩放器（内部分配权重）会让每一切换卡一下；两种尺寸各留一个，交换时零成本
    private var spatialScalers: [ScalerKey: MTLFXSpatialScaler] = [:]
    #endif

    var supportsUpscaling: Bool {
        #if canImport(MetalFX)
        MTLFXSpatialScalerDescriptor.supportsDevice(metalDevice)
        #else
        false
        #endif
    }

    /// 源画面明显小于窗口时（网络波动掉到 720p 之类），有效锐化至少抬到「中」。
    /// 实测（本地基准，真实截图，drawable 2560×1440）：720p 经超分 + 中锐化的锐度（7.8）
    /// 能拉平 1080p + 低锐化（7.3），高倍率下用低锐化观感发糊；1080p 放大到 1440p（1.33 倍）
    /// 用不到兜底，门槛设在 1.5 倍。LosslessScaling/FSR 用户的同款做法：放大后适度补锐化，克制防光晕
    static let adaptiveSharpeningFloorRatio: CGFloat = 1.5
    static let adaptiveSharpeningFloor: Float = 0.6

    /// 用户档位（0=关 0.3=低 0.6=中 1.0=高）映射成 RCAS 的「减锐档数」：
    /// 高 = 0（最锐），每降一档 +1，锐度减半
    static func sharpeningStops(for strength: Float) -> Float {
        (1.0 - min(max(strength, 0), 1)) * 2.0
    }

    static func effectiveSharpening(
        requested: Float,
        contentSize: CGSize,
        shownSize: CGSize
    ) -> Float {
        guard shownSize.height > 0, contentSize.height > 0 else { return requested }
        let ratio = shownSize.height / contentSize.height
        guard ratio >= adaptiveSharpeningFloorRatio else { return requested }
        return max(requested, adaptiveSharpeningFloor)
    }

    init?(metalDevice: MTLDevice) {
        guard let commandQueue = metalDevice.makeCommandQueue(),
            let library = try? metalDevice.makeDefaultLibrary(bundle: .module)
        else { return nil }

        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, metalDevice, nil, &cache) == kCVReturnSuccess,
            let textureCache = cache,
            let renderPipelines = try? RenderPipelines(device: metalDevice, library: library)
        else { return nil }

        self.metalDevice = metalDevice
        self.commandQueue = commandQueue
        self.renderPipelines = renderPipelines
        self.textureCache = textureCache
        outputPool = OutputBufferPool(textureCache: textureCache)
        intermediateTextures = IntermediateTextures(metalDevice: metalDevice)
    }

    func enhance(_ frame: CVPixelBuffer, request: EnhancementRequest) -> CVPixelBuffer? {
        guard let planes = makePlaneTextures(from: frame),
            let commands = commandQueue.makeCommandBuffer()
        else { return nil }

        let frameSize = CGSize(width: planes.luma.width, height: planes.luma.height)
        let geometry = PictureGeometry(content: frameSize, container: request.drawableSize)
        let size = request.isUpscaling ? geometry.upscaledSize(for: request.fit) : frameSize
        let outputWidth = Int(size.width)
        let outputHeight = Int(size.height)
        guard
            let target = outputPool.target(
                width: outputWidth,
                height: outputHeight,
                isHDR: request.isToneMappingHDR
            )
        else { return nil }

        target.tagColor(from: frame, isToneMappingHDR: request.isToneMappingHDR)

        guard var current = convert(frame, planes: planes, commands: commands) else { return nil }

        if request.isUpscaling,
            outputWidth > planes.luma.width,
            let scaled = upscale(
                current,
                commands: commands,
                width: outputWidth,
                height: outputHeight
            )
        {
            current = scaled
        }

        let sharpening = Self.effectiveSharpening(
            requested: request.sharpening,
            contentSize: frameSize,
            shownSize: size
        )
        let stops = Self.sharpeningStops(for: sharpening)

        // HDR（pq）的 tone map 数学顺序不能动：仍是独立锐化 pass + pq 最终渲染。
        // SDR：锐化合并进最终渲染 pass（采样时就地 RCAS，省一整屏的中间纹理往返）
        if request.isToneMappingHDR, sharpening > 0,
            let sharpened = sharpen(
                current,
                stops: stops,
                commands: commands
            )
        {
            current = sharpened
        }

        let source = current
        let useFusedRCAS = !request.isToneMappingHDR && sharpening > 0
        encodeFullScreen(
            commands,
            target: target.texture,
            pipeline: request.isToneMappingHDR
                ? renderPipelines.pq
                : (useFusedRCAS ? renderPipelines.rgbRCAS : renderPipelines.rgb),
            viewport: CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight)
        ) { encoder in
            encoder.setFragmentTexture(source, index: 0)
            if useFusedRCAS {
                var params = RCASUniforms(
                    stops: stops,
                    width: Float(outputWidth),
                    height: Float(outputHeight)
                )
                encoder.setFragmentBytes(
                    &params,
                    length: MemoryLayout<RCASUniforms>.stride,
                    index: 0
                )
            }
        }

        commands.commit()
        commands.waitUntilCompleted()

        withExtendedLifetime((planes, target.metalTexture)) {}

        guard commands.status == .completed else {
            log.error("Render failed: \(String(describing: commands.error), privacy: .public)")

            return nil
        }

        return target.pixelBuffer
    }

    private func makePlaneTextures(from frame: CVPixelBuffer) -> PlaneTextures? {
        guard CVPixelBufferGetPlaneCount(frame) == 2 else {
            log.error("Unsupported pixel format \(CVPixelBufferGetPixelFormatType(frame))")

            return nil
        }

        let format = CVPixelBufferGetPixelFormatType(frame)
        let isTenBit =
            format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        guard let luma = planeTexture(frame, plane: 0, format: isTenBit ? .r16Unorm : .r8Unorm),
            let chroma = planeTexture(frame, plane: 1, format: isTenBit ? .rg16Unorm : .rg8Unorm)
        else { return nil }

        return PlaneTextures(luma: luma, chroma: chroma)
    }

    private func planeTexture(_ frame: CVPixelBuffer, plane: Int, format: MTLPixelFormat)
        -> CVMetalTexture?
    {
        var texture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil,
            textureCache,
            frame,
            nil,
            format,
            CVPixelBufferGetWidthOfPlane(frame, plane),
            CVPixelBufferGetHeightOfPlane(frame, plane),
            plane,
            &texture
        )
        return status == kCVReturnSuccess ? texture : nil
    }

    private func convert(
        _ frame: CVPixelBuffer,
        planes: PlaneTextures,
        commands: MTLCommandBuffer
    ) -> MTLTexture? {
        guard
            let converted = intermediateTextures.texture(
                .converted,
                width: planes.luma.width,
                height: planes.luma.height,
                format: .rgba16Float,
                usage: [.renderTarget, .shaderRead]
            )
        else { return nil }

        var conversion = VideoColorConversion(pixelBuffer: frame)
        encodeFullScreen(
            commands,
            target: converted,
            pipeline: renderPipelines.yuvToTexture,
            viewport: CGRect(x: 0, y: 0, width: planes.luma.width, height: planes.luma.height)
        ) { encoder in
            encoder.setFragmentTexture(planes.luma, index: 0)
            encoder.setFragmentTexture(planes.chroma, index: 1)
            encoder.setFragmentBytes(
                &conversion,
                length: MemoryLayout<VideoColorConversion>.stride,
                index: 0
            )
        }

        return converted
    }

    private func encodeFullScreen(
        _ commands: MTLCommandBuffer,
        target: MTLTexture,
        pipeline: MTLRenderPipelineState,
        viewport: CGRect,
        configure: (MTLRenderCommandEncoder) -> Void
    ) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        pass.colorAttachments[0].storeAction = .store

        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }

        encoder.setRenderPipelineState(pipeline)
        encoder.setViewport(
            MTLViewport(
                originX: viewport.minX,
                originY: viewport.minY,
                width: viewport.width,
                height: viewport.height,
                znear: 0,
                zfar: 1
            )
        )
        configure(encoder)

        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }

    private func upscale(_ input: MTLTexture, commands: MTLCommandBuffer, width: Int, height: Int)
        -> MTLTexture?
    {
        #if canImport(MetalFX)
        let key = ScalerKey(
            inputWidth: input.width,
            inputHeight: input.height,
            outputWidth: width,
            outputHeight: height
        )

        if spatialScalers[key] == nil {
            guard let scaler = makeScaler(for: input, width: width, height: height) else {
                return nil
            }
            spatialScalers[key] = scaler
        }
        let spatialScaler = spatialScalers[key]

        guard let spatialScaler,
            let output = intermediateTextures.texture(
                .upscaled,
                width: width,
                height: height,
                format: .rgba16Float,
                usage: spatialScaler.outputTextureUsage.union(.shaderRead)
            )
        else { return nil }

        spatialScaler.colorTexture = input
        spatialScaler.outputTexture = output
        spatialScaler.encode(commandBuffer: commands)
        return output
        #else
        return nil
        #endif
    }

    private func sharpen(_ input: MTLTexture, stops: Float, commands: MTLCommandBuffer)
        -> MTLTexture?
    {
        guard
            let sharpened = intermediateTextures.texture(
                .sharpened,
                width: input.width,
                height: input.height,
                format: .rgba16Float,
                usage: [.shaderRead, .shaderWrite]
            ),
            let encoder = commands.makeComputeCommandEncoder()
        else { return nil }

        var stops = stops
        encoder.setComputePipelineState(renderPipelines.sharpen)
        encoder.setTexture(input, index: 0)
        encoder.setTexture(sharpened, index: 1)
        encoder.setBytes(&stops, length: MemoryLayout<Float>.stride, index: 0)
        encoder.dispatchThreads(
            MTLSize(width: input.width, height: input.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
        )
        encoder.endEncoding()

        return sharpened
    }

    func clear() {
        intermediateTextures.removeAll()
    }
}

// MARK: - Private

private extension FrameEnhancer {
    #if canImport(MetalFX)
    func makeScaler(for input: MTLTexture, width: Int, height: Int) -> MTLFXSpatialScaler? {
        let descriptor = MTLFXSpatialScalerDescriptor()
        descriptor.inputWidth = input.width
        descriptor.inputHeight = input.height
        descriptor.outputWidth = width
        descriptor.outputHeight = height
        descriptor.colorTextureFormat = input.pixelFormat
        descriptor.outputTextureFormat = .rgba16Float
        descriptor.colorProcessingMode = .perceptual

        guard let spatialScaler = descriptor.makeSpatialScaler(device: metalDevice) else {
            log.error(
                "MetalFX spatial scaler unavailable for \(input.width)x\(input.height) → \(width)x\(height)"
            )

            return nil
        }

        return spatialScaler
    }
    #endif
}
