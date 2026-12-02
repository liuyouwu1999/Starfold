//
//  FramePacer.swift
//  StreamKit
//
//  Created by Jiawen Sun on 2026/09/30.
//

struct FramePacer: Sendable {
    struct Configuration: Sendable {
        var window: Int
        var rank: Int
        var minimumDelay: Double
        var maximumDelay: Double
        var margin: Double
        var decay: Double

        init(mode: PacingMode) {
            switch mode {
            case .lowLatency:
                self.init(
                    window: 2,
                    rank: 2,
                    minimumDelay: 0.004,
                    maximumDelay: 0.040,
                    margin: 0.002,
                    decay: 0.020
                )
            case .standard:
                self.init(
                    window: 4,
                    rank: 2,
                    minimumDelay: 0.008,
                    maximumDelay: 0.120,
                    margin: 0.004,
                    decay: 0.010
                )
            }
        }

        init(
            window: Int,
            rank: Int,
            minimumDelay: Double,
            maximumDelay: Double,
            margin: Double,
            decay: Double
        ) {
            self.window = window
            self.rank = rank
            self.minimumDelay = minimumDelay
            self.maximumDelay = maximumDelay
            self.margin = margin
            self.decay = decay
        }

        /// 开着补帧时的配置。中间帧要等后一张真实帧到了才算得出来，却要早半个帧间隔上屏；
        /// 低延迟模式的 40 毫秒放不下「半个帧间隔（8.3）+ 插值等待（10~20）+ 增强（~10）」，
        /// 中间帧会张张迟到、上屏间隔忽长忽短。模拟实测这个预算的真实下限在 60ms 上下，
        /// 上限放到 64：够中间帧按时上屏，再压就开始系统性迟到。标准模式的 120 本来就够
        func withInterpolatedMidpoints() -> Configuration {
            var configuration = self
            configuration.maximumDelay = max(maximumDelay, 0.064)
            return configuration
        }
    }

    private(set) var configuration: Configuration
    private(set) var delay: Double
    private(set) var lateFrames = 0
    /// 这条流里有没有补帧生成的中间帧（见 Configuration.withInterpolatedMidpoints()）
    var hasInterpolatedMidpoints = false {
        didSet {
            guard hasInterpolatedMidpoints != oldValue else { return }
            reloadConfiguration()
        }
    }

    private var mode: PacingMode
    private var previousRTP: UInt32?
    private var unwrappedRTP: Int64 = 0
    private var previousArrival: Double?
    private var lastPresentation: Double?
    private var floorBuckets: [(second: Int, transit: Double)] = []
    private var worstPerSecond: [(second: Int, lateness: Double)] = []

    init(mode: PacingMode) {
        self.mode = mode
        configuration = .init(mode: mode)
        delay = configuration.minimumDelay
    }

    @discardableResult
    mutating func presentationTime(arrival: Double, rtp: UInt32) -> Double {
        let capture = captureTime(rtp: rtp)
        let transit = arrival - capture
        let second = Int(arrival.rounded(.down))
        let floor = transitFloor(adding: transit, at: second)
        updateDelay(lateness: transit - floor, at: second, arrival: arrival)

        previousArrival = arrival

        return schedule(capture + floor + delay, arrival: arrival)
    }

    private mutating func captureTime(rtp: UInt32) -> Double {
        if let previousRTP {
            unwrappedRTP += Int64(Int32(bitPattern: rtp &- previousRTP))
        }

        previousRTP = rtp

        return Double(unwrappedRTP) / rtpClockRate
    }

    private mutating func transitFloor(adding transit: Double, at second: Int) -> Double {
        let floorWindow = 10

        switch floorBuckets.last {
        case let last? where last.second == second:
            floorBuckets[floorBuckets.count - 1].transit = min(last.transit, transit)
        default:
            let oldestKept = second - floorWindow
            floorBuckets.append((second, transit))
            floorBuckets.removeAll { $0.second <= oldestKept }
        }

        var lowest = transit
        for bucket in floorBuckets {
            lowest = min(lowest, bucket.transit)
        }
        return lowest
    }

    private mutating func updateDelay(lateness: Double, at second: Int, arrival: Double) {
        switch worstPerSecond.last {
        case let last? where last.second == second:
            worstPerSecond[worstPerSecond.count - 1].lateness = max(last.lateness, lateness)
        default:
            let oldestKept = second - configuration.window
            worstPerSecond.append((second, lateness))
            worstPerSecond.removeAll { $0.second <= oldestKept }
        }

        // 第 rank 大的 lateness。窗口只有 2~4 个数：用暂存缓冲手写插入排序，
        // 不每帧建数组再 sorted（排帧在这条路径上每帧都要跑）
        let count = max(1, min(configuration.rank, worstPerSecond.count))
        let covered = withUnsafeTemporaryAllocation(of: Double.self, capacity: count) { top in
            var filled = 0
            for entry in worstPerSecond {
                let value = entry.lateness
                if filled < count {
                    top[filled] = value
                    filled += 1
                } else if value > top[count - 1] {
                    top[count - 1] = value
                } else {
                    continue
                }
                var index = filled - 1
                while index > 0, top[index] > top[index - 1] {
                    top.swapAt(index, index - 1)
                    index -= 1
                }
            }
            return top[count - 1]
        }
        let target = min(
            max(covered + configuration.margin, configuration.minimumDelay),
            configuration.maximumDelay
        )
        let elapsed = previousArrival.map { max(0, arrival - $0) } ?? 0
        delay = target > delay ? target : max(target, delay - configuration.decay * elapsed)
    }

    private mutating func schedule(_ planned: Double, arrival: Double) -> Double {
        let minimumSpacing = 0.001
        let spaced = lastPresentation.map { max(planned, $0 + minimumSpacing) } ?? planned
        let presentation = max(spaced, arrival)

        if spaced < arrival {
            lateFrames += 1
        }

        lastPresentation = presentation
        return presentation
    }

    private var rtpClockRate: Double { 90_000 }

    mutating func setMode(_ mode: PacingMode) {
        self.mode = mode
        reloadConfiguration()
    }

    /// 按当前的排帧模式和有没有中间帧重算配置，缓冲量落回新的上下限之内
    private mutating func reloadConfiguration() {
        let base = Configuration(mode: mode)
        configuration = hasInterpolatedMidpoints ? base.withInterpolatedMidpoints() : base
        delay = min(max(delay, configuration.minimumDelay), configuration.maximumDelay)
    }

    mutating func takeLateFrames() -> Int {
        defer { lateFrames = 0 }

        return lateFrames
    }
}
