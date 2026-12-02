//
//  PacingMode.swift
//  StreamKit
//
//  Created by Jiawen Sun on 2026/11/12.
//

public enum PacingMode: String, CaseIterable, Sendable {
    case standard = "balanced"
    case lowLatency

    public init(storedValue: String?) {
        // 默认低延迟：标准模式的 120ms 自适应缓冲在互联网路由上常驻高位，体感是"卡"。
        // 标准（高缓冲）定位成弱网缓解——Wi-Fi 不稳时用户自己打开
        self = storedValue.flatMap(PacingMode.init(rawValue:)) ?? .lowLatency
    }
}
