//
//  FrameHardwareAvailability.swift
//  StreamKitTests
//
//  Created by fork:frame-interpolation on 2026/11/24.
//
//  依赖显卡、VideoToolbox 插值、MetalFX 超分的用例，在不支持的机器上用 .enabled(if:) 跳过
//

import Metal

@testable import StreamKit

#if canImport(MetalFX)
import MetalFX
#endif

struct FrameHardwareAvailability {
    var hasMetal: Bool { MTLCreateSystemDefaultDevice() != nil }

    var canInterpolateFrames: Bool { hasMetal && FrameInterpolator.isSupported }

    var canUpscaleWithMetalFX: Bool {
        #if canImport(MetalFX)
        guard let device = MTLCreateSystemDefaultDevice() else { return false }
        return MTLFXSpatialScalerDescriptor.supportsDevice(device)
        #else
        return false
        #endif
    }
}
