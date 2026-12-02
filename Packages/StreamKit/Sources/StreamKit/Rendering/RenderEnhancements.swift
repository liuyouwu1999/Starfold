//
//  RenderEnhancements.swift
//  StreamKit
//
//  Created by Jiawen Sun on 2026/11/12.
//

public struct RenderEnhancements: Equatable, Sendable {
    var isUpscaling: Bool
    var sharpening: Float
    var fit: PictureFit
    var isToneMappingHDR: Bool
    /// 30fps→60fps 补帧（去重 + VideoToolbox 低延迟插值）。目前只有 macOS 的渲染路径会用到：
    /// visionOS / tvOS 直接走系统呈现，iOS 没有开画面增强。
    var isInterpolating: Bool

    public init(
        isUpscaling: Bool,
        sharpening: Float,
        fit: PictureFit,
        isToneMappingHDR: Bool,
        isInterpolating: Bool = false
    ) {
        self.isUpscaling = isUpscaling
        self.sharpening = sharpening
        self.fit = fit
        self.isToneMappingHDR = isToneMappingHDR
        self.isInterpolating = isInterpolating
    }
}
