//
//  LumaFrames.swift
//  StreamKitTests
//
//  Created by fork:frame-interpolation on 2026/11/23.
//
//  造 420v（8-bit 双平面）测试帧：只填亮度平面，色度平面填中性值 128。
//  缓冲区走 IOSurface，与 FrameStatsCalculator / FrameInterpolator 的要求一致。
//

import CoreVideo
import Foundation
import Testing

enum LumaFrames {
    static let width = 1920
    static let height = 1080

    /// 限幅范围标签（插值器唯一接受的格式）
    static let videoRange = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    /// 全范围标签（布局与 420v 相同）
    static let fullRange = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

    /// 均匀亮度帧
    static func solid(_ value: UInt8, format: OSType = videoRange) throws -> CVPixelBuffer {
        try make(format: format) { _, _ in value }
    }

    /// 很平滑的无周期纹理：相邻像素只差不到 1 个灰度级。慢摇时帧差远低于重复阈值，
    /// 只有认出「画面在平移」才不会被当成重复帧
    static func panorama(x: Int, y: Int) -> UInt8 {
        let value =
            0.5 + 0.2 * sin(Double(x) / 37) + 0.2 * cos(Double(y) / 53) + 0.1
            * sin(Double(x + y) / 71)

        return UInt8((value * 255).rounded())
    }

    /// 7×7 像素的随机色块：各个方向都有硬边缘，对比度接近真实画面。
    /// panorama 的对比度极低，钉不住亚像素的位置。
    /// 边长取 7：搜索核的采样列每 50 像素一个，块边长是偶数时采样列永远踩不到某些相对位置
    static func mosaic(x: Int, y: Int) -> UInt8 {
        let hash = UInt32(x / 7) &* 73_856_093 ^ UInt32(y / 7) &* 19_349_663
        return UInt8(truncatingIfNeeded: 16 + hash % 220)
    }

    /// 低对比的暗场景：panorama 的对比度压到三分之一，亮度在 11~95 之间
    static func dusk(x: Int, y: Int) -> UInt8 {
        UInt8(clamping: 16 + (Int(panorama(x: x, y: y)) - 16) / 3)
    }

    /// 逐像素的伪随机噪声：相邻像素毫无关联（mosaic 是 7×7 的块、有周期性，panorama 更是平滑的）。
    /// 检查「碰巧一样亮的像素」相关的行为时用它
    static func noise(x: Int, y: Int) -> UInt8 {
        var hash = UInt64(x) &* 73_856_093 ^ UInt64(y) &* 19_349_663 ^ 0x9E37_79B9
        // 再混两道（splitmix64 的收尾），不然相邻像素的值有相关，字节分布也不匀
        hash = hash &* 0x2545_F491_4F6C_DD1D
        hash = hash ^ (hash >> 31)
        return UInt8(truncatingIfNeeded: hash)
    }

    /// 仿字幕：画面下方两行由 2 像素笔画拼成的「文字」（亮，位置固定，不随画面平移）
    static func subtitles(x: Int, y: Int) -> Bool {
        for line in [(x: 500, y: 930, width: 1000), (x: 600, y: 975, width: 700)]
        where
            (line.y..<line.y + 26).contains(y) && (line.x..<line.x + line.width).contains(x)
        {
            let column = (x - line.x) / 6
            let row = (y - line.y) / 6
            let hash = UInt32(column) &* 73_856_093 ^ UInt32(row) &* 19_349_663 ^ UInt32(line.x)
            // 每 6×6 的格子里按伪随机结果放一横笔或一竖笔，粗 2 像素
            if (y - line.y) % 6 < 2 && hash & 1 != 0 { return true }
            if (x - line.x) % 6 < 2 && hash & 2 != 0 { return true }
        }
        return false
    }

    /// 两个缓冲区的各个平面逐字节是否相同（忽略行尾填充）
    static func planesMatch(_ lhs: CVPixelBuffer, _ rhs: CVPixelBuffer) -> Bool {
        guard CVPixelBufferGetPlaneCount(lhs) == CVPixelBufferGetPlaneCount(rhs),
            CVPixelBufferLockBaseAddress(lhs, .readOnly) == kCVReturnSuccess,
            CVPixelBufferLockBaseAddress(rhs, .readOnly) == kCVReturnSuccess
        else { return false }
        defer {
            CVPixelBufferUnlockBaseAddress(rhs, .readOnly)
            CVPixelBufferUnlockBaseAddress(lhs, .readOnly)
        }

        for plane in 0..<CVPixelBufferGetPlaneCount(lhs) {
            guard
                let lhsAddress = CVPixelBufferGetBaseAddressOfPlane(lhs, plane)?
                    .assumingMemoryBound(to: UInt8.self),
                let rhsAddress = CVPixelBufferGetBaseAddressOfPlane(rhs, plane)?
                    .assumingMemoryBound(to: UInt8.self)
            else { return false }

            let lhsStride = CVPixelBufferGetBytesPerRowOfPlane(lhs, plane)
            let rhsStride = CVPixelBufferGetBytesPerRowOfPlane(rhs, plane)
            let bytesPerRow = min(lhsStride, rhsStride)
            for row in 0..<CVPixelBufferGetHeightOfPlane(lhs, plane) {
                if memcmp(lhsAddress + row * lhsStride, rhsAddress + row * rhsStride, bytesPerRow)
                    != 0
                {
                    return false
                }
            }
        }

        return true
    }

    /// 准星：画面正中一个亮十字（中间空、四段各长 14 像素、粗 2 像素），位置固定
    static func crosshair(x: Int, y: Int) -> Bool {
        let centerX = width / 2
        let centerY = height / 2
        let horizontal = abs(y - centerY) <= 1 && (19...32).contains(abs(x - centerX))
        let vertical = abs(x - centerX) <= 1 && (19...32).contains(abs(y - centerY))
        return horizontal || vertical
    }

    /// mosaic 整体平移 (dx, dy) 像素后的画面。半像素的部分取相邻像素的平均（和搬移核的插值方式一致）；
    /// 挪出画面的部分是黑的
    static func mosaicShifted(by dx: Double, _ dy: Double, width: Int = width, height: Int = height)
        throws
        -> CVPixelBuffer
    {
        try make(width: width, height: height) { x, y in
            let sx = Double(x) - dx
            let sy = Double(y) - dy
            let x0 = Int(sx.rounded(.down))
            let y0 = Int(sy.rounded(.down))
            let fx = sx - Double(x0)
            let fy = sy - Double(y0)
            func mosaic(_ cx: Int, _ cy: Int) -> Double {
                guard (0..<width).contains(cx), (0..<height).contains(cy) else { return 0 }
                return Double(LumaFrames.mosaic(x: cx, y: cy))
            }
            let top = mosaic(x0, y0) * (1 - fx) + mosaic(x0 + 1, y0) * fx
            let bottom = mosaic(x0, y0 + 1) * (1 - fx) + mosaic(x0 + 1, y0 + 1) * fx
            return UInt8((top * (1 - fy) + bottom * fy).rounded())
        }
    }

    /// 亮度平面上 (x, y) 处的值
    static func sample(_ buffer: CVPixelBuffer, x: Int, y: Int) -> UInt8 {
        precondition(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(
            to: UInt8.self
        )
        return base[y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x]
    }

    /// 色度平面上色度像素 (x, y) 处的 (Cb, Cr)
    static func chroma(_ buffer: CVPixelBuffer, x: Int, y: Int) -> (first: UInt8, second: UInt8) {
        precondition(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(
            to: UInt8.self
        )
        let offset = y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) + x * 2
        return (base[offset], base[offset + 1])
    }

    /// 两帧亮度平面的平均绝对差（灰度级）
    static func meanAbsoluteDifference(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        let buffers = [a, b]
        for buffer in buffers {
            precondition(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess)
        }
        defer { for buffer in buffers { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) } }
        let width = CVPixelBufferGetWidthOfPlane(a, 0)
        let height = CVPixelBufferGetHeightOfPlane(a, 0)
        let pointers = buffers.map {
            UnsafePointer(
                CVPixelBufferGetBaseAddressOfPlane($0, 0)!.assumingMemoryBound(to: UInt8.self)
            )
        }
        let strides = buffers.map { CVPixelBufferGetBytesPerRowOfPlane($0, 0) }
        var total = 0
        for y in 0..<height {
            for x in 0..<width {
                total += abs(
                    Int(pointers[0][y * strides[0] + x]) - Int(pointers[1][y * strides[1] + x])
                )
            }
        }
        return Double(total) / Double(max(width * height, 1))
    }

    /// 「画面在动」的像素上两帧的平均绝对差（灰度级）、这类像素的个数，和其中两帧差了 12 个灰度级以上的个数。
    /// 一个像素自己和周围 8 个像素在 a、b 里都差得不小（不到 12 个灰度级不算）才算画面在动：
    /// 差得小的是没动的界面，或者是挪动着的画面里碰巧一样亮的地方——搬移中间帧时会把这些像素原样保留，不和标准答案比
    static func movingAbsoluteDifference(
        _ midpoint: CVPixelBuffer,
        _ truth: CVPixelBuffer,
        motionBetween a: CVPixelBuffer,
        _ b: CVPixelBuffer
    ) -> (error: Double, count: Int, large: Int) {
        let buffers = [midpoint, truth, a, b]
        for buffer in buffers {
            precondition(CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess)
        }
        defer { for buffer in buffers { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) } }
        let pointers = buffers.map {
            UnsafePointer(
                CVPixelBufferGetBaseAddressOfPlane($0, 0)!.assumingMemoryBound(to: UInt8.self)
            )
        }
        let strides = buffers.map { CVPixelBufferGetBytesPerRowOfPlane($0, 0) }
        let width = CVPixelBufferGetWidthOfPlane(a, 0)
        let height = CVPixelBufferGetHeightOfPlane(a, 0)

        var total = 0
        var count = 0
        var large = 0
        for y in 0..<height {
            for x in 0..<width where x % 3 == 0 && y % 3 == 0 {
                // 周围 9 个像素里两张差得最小的
                var smallest = 255
                for dy in -1...1 {
                    for dx in -1...1 {
                        let px = min(max(x + dx, 0), width - 1)
                        let py = min(max(y + dy, 0), height - 1)
                        smallest = min(
                            smallest,
                            abs(
                                Int(pointers[2][py * strides[2] + px])
                                    - Int(pointers[3][py * strides[3] + px])
                            )
                        )
                    }
                }
                guard smallest >= 12 else { continue }
                let difference = abs(
                    Int(pointers[0][y * strides[0] + x]) - Int(pointers[1][y * strides[1] + x])
                )
                total += difference
                count += 1
                if difference > 12 { large += 1 }
            }
        }
        return (Double(total) / Double(max(count, 1)), count, large)
    }

    /// 给一帧的色度平面填上随位置变化的图案（整幅向右挪 shift 个色度像素；挪进来的部分是中性的 128）
    static func fillChroma(_ buffer: CVPixelBuffer, shiftedBy shift: Int) throws {
        try #require(CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let plane = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let width = CVPixelBufferGetWidthOfPlane(buffer, 1)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 1)
        for y in 0..<height {
            for x in 0..<width {
                let first = UInt8(clamping: x >= shift ? 40 + ((x - shift) * 7 + y * 3) % 176 : 128)
                let second = UInt8(
                    clamping: x >= shift ? 200 - ((x - shift) * 5 + y * 2) % 150 : 128
                )
                plane.advanced(by: y * stride + x * 2).assumingMemoryBound(to: UInt8.self).pointee =
                    first
                plane.advanced(by: y * stride + x * 2 + 1).assumingMemoryBound(to: UInt8.self)
                    .pointee = second
            }
        }
    }

    static func make(
        format: OSType = videoRange,
        width: Int = width,
        height: Int = height,
        luma: (Int, Int) -> UInt8
    ) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes =
            [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            format,
            attributes,
            &buffer
        )
        try #require(status == kCVReturnSuccess)
        let frame = try #require(buffer)

        try #require(CVPixelBufferLockBaseAddress(frame, []) == kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }

        let lumaPlane = try #require(CVPixelBufferGetBaseAddressOfPlane(frame, 0))
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 0)
        for y in 0..<height {
            let row = lumaPlane.advanced(by: y * lumaStride).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                row[x] = luma(x, y)
            }
        }

        let chromaPlane = try #require(CVPixelBufferGetBaseAddressOfPlane(frame, 1))
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 1)
        for y in 0..<CVPixelBufferGetHeightOfPlane(frame, 1) {
            // Cb、Cr 交错存放，每行共 width 字节
            memset(chromaPlane.advanced(by: y * chromaStride), 128, width)
        }

        return frame
    }
}
