//
//  PacingModeTests.swift
//  StreamKit
//

import Testing

@testable import StreamKit

@Suite struct PacingModeTests {
    @Test func storedValueDefaultsToLowLatency() {
        // Given: 用户从没动过「缓冲」设置（没有存储值）
        // Then: 默认低延迟——本 fork 的取向：响应快优先，弱网缓解（标准）要用户自己打开
        #expect(PacingMode(storedValue: nil) == .lowLatency)
    }

    @Test func storedValuesRoundTrip() {
        #expect(PacingMode(storedValue: "balanced") == .standard)
        #expect(PacingMode(storedValue: "lowLatency") == .lowLatency)
        #expect(PacingMode(storedValue: "garbage") == .lowLatency)
    }
}
