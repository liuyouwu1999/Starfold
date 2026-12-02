//
//  FrameDeduplicator.swift
//  StreamKit
//
//  Created by fork:frame-interpolation on 2026/11/23.
//
//  Xbox 串流 30-in-60 重复帧判定状态机。
//  双阈值 + 2:1 节拍锁的设计与最早实现出现在作者自己的 Windows 端项目 XFlow 中，本实现继承该设计，
//  并包含已验证的修正：
//  1. 低粗对比慢摇误杀 → 运动门（小平移能解释掉大部分帧差 ⇒ 绝不判重）
//  2. 闪光误触切镜 → 切镜判定先扣除一阶全局增益分量
//  3. A,A,A（24fps/帧率不稳）漏判 → 允许最多 2 连跳（纯静态时）
//  4. 阈值全部集中于此，随灵敏度缩放（原版硬编码 0.048）
//  5. 低运动场景可见局部动作误杀（读盘动画、待机人物——整体均值差低、活跃块少，
//     却带着强块可见变化）→ 两条判重规则都要求强块为 0（2026-12-01 双向标定：
//     低运动真机画面约每秒 9 张可见变化帧被旧门槛吞掉；收紧后可见帧误杀清零，
//     编码重复帧误放约 0.2%）
//

import Foundation

enum FrameVerdict: Equatable, Sendable {
    case allBlack
    case duplicate
    case real(sceneCut: Bool)
}

final class FrameDeduplicator: @unchecked Sendable {
    struct Config: Sendable {
        /// 1...10，默认 5（对齐 Windows 端原版默认）
        var sensitivity: Int
        /// 切镜结构差阈值（增益补偿后）
        var sceneCutThreshold: Double
        /// 全黑帧亮度上限
        var blackMaxLuma: Double
        /// 运动门：非零小平移解释掉的帧差比例达到该值 ⇒ 镜头在动 ⇒ 绝不判重。
        /// 标定（2026-11-24，本机三张图片 + 硬件 H.264 编码往返）：
        /// 静止画面加逐像素噪声典型不到 0.1（最差的一对 0.21），编码后的重复帧对是 0.00；
        /// 慢摇在亮度规则会误判的范围里最低 0.41，经编码的极平滑画面每帧 1~1.5 像素时中位约 0.4。
        /// 取 0.3。误判成「真」只是在重复帧之间多插一张，漏判是丢帧，所以门槛偏向救回
        var motionGate: Double

        init(
            sensitivity: Int = 5,
            sceneCutThreshold: Double = 0.18,
            blackMaxLuma: Double = 0.006,
            motionGate: Double = 0.3
        ) {
            self.sensitivity = sensitivity
            self.sceneCutThreshold = sceneCutThreshold
            self.blackMaxLuma = blackMaxLuma
            self.motionGate = motionGate
        }

        // 推导式（与 Windows 端原版同源）
        var tileDiffThreshold: Double { 0.0110 + Double(sensitivity) * 0.0014 }
        var maxDupActiveTiles: Int { 18 + sensitivity * 26 }
        var maxDupMeanDiff: Double { 0.0035 + Double(sensitivity) * 0.0011 }
        /// 强块亮度差阈值（GPU 统计核用）。原版硬编码 0.048，此处随灵敏度缩放：
        /// sens=5 时等于 0.048，sens 越高越宽松（暗场景微弱运动不误判重复）。
        var strongTileThreshold: Double { 0.032 + Double(sensitivity) * 0.0032 }
        /// 节拍锁比值上限（原版 0.16 + 0.025×sens）
        var cadenceRatioLimit: Double { 0.16 + Double(sensitivity) * 0.025 }
        /// 节拍锁前置运动门槛（原版 0.012）
        var cadencePrevMotionFloor: Double { 0.012 }
        /// 节拍锁绝对均值上限（原版 0.0125）
        var cadenceAbsoluteCap: Double { 0.0125 }
    }

    private(set) var config: Config
    private var hasFirstReal = false
    private var consecDupSkipped = 0
    private var prevRealMeanDiff = 0.0
    private let lock = NSLock()

    init(config: Config = Config()) {
        self.config = config
    }

    func updateConfig(_ newConfig: Config) {
        lock.lock()
        defer { lock.unlock() }
        config = newConfig
    }

    /// 把一帧登记为参考。管线在流的第一帧上调用它：那一帧没有可比的前一帧、算不出统计，
    /// 如果不登记，第二帧会被下面的「首帧无条件算真实」放行（连重复帧也会上屏）。
    func acceptAsReference() {
        lock.lock()
        defer { lock.unlock() }
        hasFirstReal = true
        consecDupSkipped = 0
        prevRealMeanDiff = 0
    }

    /// 判定一帧。判定为重复帧时内部状态推进；判定为真实帧时更新参考。
    func classify(_ stats: FrameDiffStats) -> FrameVerdict {
        lock.lock()
        defer { lock.unlock() }

        // 全黑空表面（流未解码/格式不兼容）——不更新任何历史
        if stats.maxLuma < config.blackMaxLuma {
            return .allBlack
        }

        // 首帧无条件接受为参考
        if !hasFirstReal {
            hasFirstReal = true
            consecDupSkipped = 0
            prevRealMeanDiff = 0
            return .real(sceneCut: false)
        }

        if isDuplicate(stats) {
            consecDupSkipped += 1
            return .duplicate
        }

        consecDupSkipped = 0
        prevRealMeanDiff = stats.meanDiff

        // 修复②：切镜判定扣除一阶全局增益（爆炸/闪电的全局亮度跳变不再误触发 FIFO 重置）
        let structuralDiff = max(0, stats.meanDiff - abs(stats.meanLumaDelta))
        return .real(sceneCut: structuralDiff > config.sceneCutThreshold)
    }

    /// 流重置（断线重连/切清晰度档）：清空全部时域状态。
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        hasFirstReal = false
        consecDupSkipped = 0
        prevRealMeanDiff = 0
    }

    private func isDuplicate(_ stats: FrameDiffStats) -> Bool {
        // 修复①：运动门——镜头慢摇时每帧只挪几个像素，亮度差很小，但几乎全部来自这个平移：
        // 按正确的平移对齐后帧差接近 0。低纹理慢摇（雪/雾/天空，块级亮度差全低）不允许被判为重复帧。
        // 画面静止、只有编码噪声时，各平移假设的帧差差不多，explained 接近 0，不会误触发。
        if stats.motion.explained >= config.motionGate {
            return false
        }

        // 规则一：低差异静态帧（H.264 P 帧 QP 细化噪声容忍）。
        // 强块必须为 0（修复⑤）：强块是「画面真的变了」的可靠信号，编码重复帧是像素级相同、恒无强块；
        // 而低运动场景的可见局部动作（读盘动画、待机人物）恰好整体均值差低、活跃块少，
        // 旧规则一（强块 ≤3）会把它们整个吞掉——丢帧比多显示一张重复帧严重得多，门槛偏向救回。
        let lowDeltaDup =
            stats.strongTiles == 0
            && stats.activeTiles < config.maxDupActiveTiles
            && stats.meanDiff < config.maxDupMeanDiff
        if lowDeltaDup {
            return true
        }

        // 规则二：2:1 交替节拍锁——上一真实帧明显运动后帧差骤降（<28%）的编码重复帧。
        // 修复③：纯静态（强块为 0）时允许第二连跳，覆盖 24fps/不稳定的 A,A,A 节拍。
        // 修复⑤：首跳同样要求强块为 0（运动帧之后的可见动作帧不算「骤降的重复帧」）。
        let cadenceDup =
            prevRealMeanDiff > config.cadencePrevMotionFloor
            && stats.strongTiles == 0
            && stats.meanDiff < prevRealMeanDiff * config.cadenceRatioLimit
            && stats.meanDiff < config.cadenceAbsoluteCap
            && (consecDupSkipped == 0
                || (consecDupSkipped == 1 && stats.meanDiff < config.maxDupMeanDiff))
        return cadenceDup
    }
}
