//
//  FramePan.swift
//  StreamKit
//
//  Created by fork:frame-interpolation on 2026/11/25.
//
//  镜头运动时画面的位移。中间帧由 FramePanRenderer 按量到的位移场外推（2026-11-30 统一外推，
//  取代 VideoToolbox 双向内插：内插的内容比它的显示槽位旧半格，转视角时每对都是一次时间回退）。
//  位移由 FrameStatsCalculator 分块量出，这里只做判定：哪些块可信、够不够格外推。
//

/// 分块量到的位移：12 列 × 10 行，每一块的内容从前一张真实帧到当前帧挪了多少。
/// 2026-11-30 从 6×5 加密：合成器（panSynthesize）按块做逐像素候选竞选，块越小、
/// 邻块候选的信息量越大，坏块越容易被好邻居竞争掉
struct FramePan: Equatable, Sendable {
    struct Shift: Equatable, Sendable {
        /// 位移（像素，亚像素精度）
        var x: Double
        var y: Double
        /// 按这个位移对齐之后，不平移时的平均亮度差有多大比例消失了（0...1）。估歪了的块接近 0
        var explained: Double

        var magnitude: Double { (x * x + y * y).squareRoot() }
    }

    static let columns = 12
    static let rows = 10
    static let blockCount = columns * rows

    /// 解释比例不小于这个的块才可信
    private static let minimumExplained = 0.5
    /// 跟着镜头走的块至少这么多（约全部块的 1/3），而且至少是「可信但不跟着走」的块的两倍。
    /// 2026-11-30 随网格加密从 10 提到 40（120 块的 1/3），比例语义不变：
    /// 甩得很快时画面边上有一圈是从画面外新进来的，量不了，也不用量（搬移时那部分取自后一张）
    private static let minimumFollowers = 40
    private static let followerDominance = 2.0
    /// 跟着镜头走：两个方向离「镜头的位移」都不超过 max(64, 0.8 × 位移的长度) 像素。
    /// 转视角时画面边缘挪得比中间快（90° 视场角下约两倍），所以要随位移放宽；自己在动的物体差得更远
    private static let minimumTolerance = 64.0
    private static let toleranceShare = 0.8
    /// 诊断参考线（像素）：位移达到它的可信块数记进逐帧日志（`large N`），看甩头强度用。
    /// 曾经是「大位移才外推」的判定线，2026-11-30 真机日志证明那条线在真实摇镜里几乎触发不到
    /// （6 分钟 48 次，而中速摇镜位移 28~81px 占中间帧的 95%），判定已废弃
    static let interpolationLimit = 110.0

    /// 从上到下、从左到右
    var shifts: [Shift]

    /// 最大的位移（像素）
    var largestShift: Double { shifts.map(\.magnitude).max() ?? 0 }

    /// 可信块（解释比例达标）的数量。诊断字段（逐帧日志的 `blocks N`）：
    /// 聚类归一化（cameraPan）内部的跟随者下限是它能不能过 10 的关键
    var confidentCount: Int { shifts.count(where: { $0.explained >= Self.minimumExplained }) }

    /// 可信块里位移达到诊断参考线（`interpolationLimit`）的块数。只进逐帧日志（`large N`）：
    /// 真机甩头的形态是整圈边缘一起挪（8~14 块量到 110 以上）、中位只有 60~101 像素，
    /// 这一行能看出「边缘有多快」而不被中位数糊掉
    var largeMotionBlocks: Int {
        let isLarge = { (shift: Shift) in
            shift.explained >= Self.minimumExplained
                && shift.magnitude >= Self.interpolationLimit
        }
        return shifts.count(where: isLarge)
    }

    /// 可信块位移模长的中位数（像素）。诊断字段（逐帧日志的 `median N`）；没有可信块时是 0
    var confidentMedianShift: Double {
        let magnitudes = shifts.filter { $0.explained >= Self.minimumExplained }.map(\.magnitude)
        return Self.median(magnitudes)
    }

    /// 可信块里最大的位移（像素）。转视角时画面边缘挪得比中间快，撕裂正是从边缘开始的——判定看最大，不看中位
    var confidentLargestShift: Double {
        shifts.filter { $0.explained >= Self.minimumExplained }.map(\.magnitude).max() ?? 0
    }

    /// 镜头在整体移动时返回「每一块都跟着镜头走」的位移：不跟的块换成跟随者的中位数，其余保留。
    /// 不是（跟着走的块不够多，或者可信的块里有不少不跟着走——比如画面里有个很大的东西在动、镜头没动）时返回 nil，
    /// 调用方退回原始分块位移场。归一化的场在大幅视差下比原始场准一半（搬移边缘误差 8.2 对 23.5 个灰度级）
    func cameraPan() -> FramePan? {
        guard shifts.count == Self.blockCount else { return nil }
        let isSure = { (shift: Shift) in shift.explained >= Self.minimumExplained }
        let sure = shifts.filter(isSure)
        // 离 shift 多远之内算「跟着它走」
        func limit(around shift: Shift) -> Double {
            max(Self.minimumTolerance, Self.toleranceShare * shift.magnitude)
        }

        // 以每个可信的块为中心数一数跟着它的可信块有几个，跟得最多的那一伙就是「镜头的位移」。
        // 不直接取全部的中位数：不跟着走的块一多，中位数会落在两伙之间，哪一边都对不上
        var leader = Shift(x: 0, y: 0, explained: 0)
        var followers: [Shift] = []
        for candidate in sure.sorted(by: { $0.magnitude < $1.magnitude }) {
            let limit = limit(around: candidate)
            let cluster = sure.filter {
                abs($0.x - candidate.x) <= limit && abs($0.y - candidate.y) <= limit
            }
            // 一样多的时候留在先比到的那个：挪得少的优先
            if cluster.count > followers.count {
                leader = candidate
                followers = cluster
            }
        }
        let dissenters = sure.count - followers.count
        guard followers.count >= Self.minimumFollowers,
            Double(followers.count) >= Self.followerDominance * Double(dissenters)
        else { return nil }

        let centre = Shift(
            x: Self.median(followers.map(\.x)),
            y: Self.median(followers.map(\.y)),
            explained: Self.minimumExplained
        )
        // 距离限制围绕 centre（追随者的中位数）算，不围绕 leader：leader 是「聚类时最多的那伙」
        // 的代表，它的容差随自己的幅度膨胀——12×10 的细网格上，骑在物体边界上的幻觉块（对角大位移）
        // 能把零位移簇吞进自己的 follower 集合，再用膨胀的限制把互相矛盾的位移全保留下来
        // （2026-11-30 物体移动用例实锤：场里保留 13 种位移）。围绕 centre 收紧后，
        // 离中位数远的块（物体的自位移、幻觉）统一归到 centre，场才是「一个镜头的位移」
        let distanceLimit = limit(around: centre)
        return FramePan(
            shifts: shifts.map { shift in
                isSure(shift)
                    && abs(shift.x - centre.x) <= distanceLimit
                    && abs(shift.y - centre.y) <= distanceLimit
                    ? shift : centre
            }
        )
    }
}

private extension FramePan {
    /// 偶数个时取中间两个的平均；没有数时是 0
    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2)
            ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}
