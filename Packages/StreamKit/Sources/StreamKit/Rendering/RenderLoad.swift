//
//  RenderLoad.swift
//  StreamKit
//
//  Created by fork:frame-interpolation on 2026/11/24.
//
//  渲染队列的忙碌程度。补帧是这份队列上最贵的一步（插值要十几毫秒）：队列已经满负荷时再补只会越补越落后，
//  延迟一路涨、帧开始被丢。所以过载时先停补帧，缓过来再继续。
//  只在 StreamKit.render 串行队列上读写。
//

import Foundation

struct RenderLoad {
    /// 多久结算一次。窗口越短反应越快，越容易被一阵抖动误触发
    private let window: Duration = .milliseconds(250)
    /// 一个窗口里忙碌的时间占到这个比例算满负荷；要回落到 recoversBelow 以下才算凉下来
    private let isSaturatedAbove = 0.95
    private let recoversBelow = 0.80
    /// 连续多少个窗口满负荷才停补。40~45 帧的内容忙碌占比会在门槛上下晃，偶尔一个窗口超过去，队列其实跟得上
    private let saturatedWindowsNeeded = 2
    /// 恢复之后这么多个窗口内又停补，算「负载还在」：下一次恢复前要凉的窗口数翻倍，最多到 longestCalmWindowsRequired
    private let quickRecurrenceWindows = 8
    private let longestCalmWindowsRequired = 8

    private var windowStarted = ContinuousClock.now
    private var busyTime: Duration = .zero
    private var saturatedWindows = 0
    private var calmWindows = 0
    private var calmWindowsRequired = 1
    /// 上一次恢复之后过了几个窗口；没停过补时是 nil
    private var windowsSinceResume: Int?
    private(set) var isOverloaded = false

    /// 每处理完一帧调用一次，记下这一帧花了多久。等队列的时间不算：那是网络抖动，不是队列忙
    mutating func add(_ busy: Duration, at now: ContinuousClock.Instant) {
        busyTime += busy

        let elapsed = now - windowStarted
        guard elapsed >= window else { return }

        settle(atUtilization: seconds(busyTime) / seconds(elapsed))
        windowStarted = now
        busyTime = .zero
    }

    /// 每个窗口结算一次
    private mutating func settle(atUtilization utilization: Double) {
        if isOverloaded {
            // 停补期间：连续凉够 calmWindowsRequired 个窗口才恢复，中间有一个窗口没凉下来就重新数
            guard utilization <= recoversBelow else {
                calmWindows = 0
                return
            }
            calmWindows += 1
            guard calmWindows >= calmWindowsRequired else { return }

            isOverloaded = false
            calmWindows = 0
            saturatedWindows = 0
            windowsSinceResume = 0
            return
        }

        windowsSinceResume? += 1
        saturatedWindows = utilization >= isSaturatedAbove ? saturatedWindows + 1 : 0
        guard saturatedWindows >= saturatedWindowsNeeded else { return }

        isOverloaded = true
        saturatedWindows = 0
        calmWindows = 0
        let hasRecurredQuickly = windowsSinceResume.map { $0 <= quickRecurrenceWindows } ?? false
        calmWindowsRequired =
            hasRecurredQuickly ? min(calmWindowsRequired * 2, longestCalmWindowsRequired) : 1
    }

    private func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
