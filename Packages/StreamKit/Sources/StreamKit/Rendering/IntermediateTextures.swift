//
//  IntermediateTextures.swift
//  StreamKit
//
//  Created by Jiawen Sun on 2026/09/28.
//

import Metal

final class IntermediateTextures {
    enum Role {
        case converted
        case upscaled
        case sharpened
    }

    private let metalDevice: MTLDevice

    /// 按「角色 + 尺寸 + 用途」缓存。串流分辨率波动（1080p↔720p 来回切）时同一尺寸反复出现：
    /// 单槽缓存每切一次就重新分配整张纹理（横跳时帧帧分配），按尺寸各留一张后切换零成本
    private var textures: [TextureKey: MTLTexture] = [:]

    private struct TextureKey: Hashable {
        let role: Role
        let width: Int
        let height: Int
        let usage: MTLTextureUsage.RawValue
    }

    init(metalDevice: MTLDevice) {
        self.metalDevice = metalDevice
    }

    func texture(
        _ role: Role,
        width: Int,
        height: Int,
        format: MTLPixelFormat,
        usage: MTLTextureUsage
    ) -> MTLTexture? {
        let key = TextureKey(role: role, width: width, height: height, usage: usage.rawValue)
        if let existing = textures[key], existing.width == width, existing.height == height {
            return existing
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = usage
        descriptor.storageMode = .private
        let texture = metalDevice.makeTexture(descriptor: descriptor)
        textures[key] = texture
        return texture
    }

    func removeAll() {
        textures.removeAll()
    }
}
