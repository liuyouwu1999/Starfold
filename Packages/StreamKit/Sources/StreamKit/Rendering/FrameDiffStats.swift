//
//  FrameDiffStats.swift
//  StreamKit
//
//  30-in-60 去重的帧差异统计。由 FrameStatsCalculator（Metal 计算）产出，
//  供 FrameDeduplicator 判定。
//

/// 候选帧相对参考帧的整体小平移，由 FrameStatsCalculator 穷举半像素步长的平移假设得到
struct FrameMotion: Equatable, Sendable {
    /// 按最佳平移对齐之后，不平移时的平均亮度差有多大比例消失了（0...1）。
    /// 镜头慢摇时接近 1（帧差几乎全是平移造成的）；画面没动、只有编码噪声时各假设差不多，接近 0。
    /// 没有比不平移更好的非零平移时为 0
    var explained: Double
    /// 最佳平移的分量（像素，半像素步长）；explained 为 0 时为 0
    var shiftX: Double
    var shiftY: Double

    init(explained: Double = 0, shiftX: Double = 0, shiftY: Double = 0) {
        self.explained = explained
        self.shiftX = shiftX
        self.shiftY = shiftY
    }
}

struct FrameDiffStats: Equatable, Sendable {
    /// 超过块级阈值的采样块数（0..4096，中央 84% 网格）
    var activeTiles: Int
    /// 超过强阈值的采样块数（真实运动物体 ≥ 4）
    var strongTiles: Int
    /// 全帧平均亮度差（0...1）
    var meanDiff: Double
    /// 全局亮度均值偏移（闪光 ≈ 大，切镜 ≈ 小）——切镜判定的一阶增益补偿
    var meanLumaDelta: Double
    /// 小位移搜索结果——运动门，防低对比慢摇误杀
    var motion: FrameMotion
    /// 中央采样最高亮度（全黑帧判定）
    var maxLuma: Double

    init(
        activeTiles: Int,
        strongTiles: Int,
        meanDiff: Double,
        meanLumaDelta: Double = 0,
        motion: FrameMotion = FrameMotion(),
        maxLuma: Double = 1
    ) {
        self.activeTiles = activeTiles
        self.strongTiles = strongTiles
        self.meanDiff = meanDiff
        self.meanLumaDelta = meanLumaDelta
        self.motion = motion
        self.maxLuma = maxLuma
    }
}
