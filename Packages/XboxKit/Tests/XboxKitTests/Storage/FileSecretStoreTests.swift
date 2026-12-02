//
//  FileSecretStoreTests.swift
//  XboxKitTests
//
//  Created by fork:frame-interpolation on 2026/11/25.
//
//  文件凭据存储：macOS 上不用钥匙串（用户选择——频繁重装不同签名的构建会让钥匙串反复弹窗），
//  登录令牌改存 Application Support 下的普通文件
//

import Foundation
import Testing

@testable import XboxKit

struct FileSecretStoreTests {
    @Test
    func readWhenWrittenThenReturnsSecret() throws {
        // Given
        let store = try makeStore()

        // When
        try store.write(Data("hello".utf8), for: "probe")

        // Then
        #expect(try store.read("probe") == Data("hello".utf8))
    }

    @Test
    func readWhenNothingWasWrittenThenReturnsNil() throws {
        // Given
        let store = try makeStore()

        // When / Then
        #expect(try store.read("missing") == nil)
    }

    @Test
    func writeWhenTheKeyChangesThenOverwritesTheOldSecret() throws {
        // Given
        let store = try makeStore()
        try store.write(Data("old".utf8), for: "probe")

        // When
        try store.write(Data("new".utf8), for: "probe")

        // Then
        #expect(try store.read("probe") == Data("new".utf8))
    }

    @Test
    func allKeysWhenDeletedThenStopsListingTheKey() throws {
        // Given
        let store = try makeStore()
        try store.write(Data("a".utf8), for: "token.one")
        try store.write(Data("b".utf8), for: "token.two")

        // When
        try store.delete("token.one")

        // Then
        let keys = try store.allKeys()
        #expect(keys == ["token.two"])
        #expect(try store.read("token.one") == nil)
    }

    @Test
    func readWhenTheSecretIsOnlyInTheLegacyStoreThenMigratesItAndEmptiesTheLegacyCopy() throws {
        // Given: 登录令牌还在旧钥匙串里（升级前的存量）
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-secret-store-\(UUID().uuidString)", isDirectory: true)
        let legacy = InMemorySecretStore()
        try legacy.write(Data("旧令牌".utf8), for: "account.123")
        let store = FileSecretStore(directory: directory, legacyStore: legacy)

        // When
        let secret = try store.read("account.123")

        // Then: 读到了，且已搬进文件、钥匙串条目删掉（之后不再弹授权窗）
        #expect(secret == Data("旧令牌".utf8))
        #expect(try legacy.read("account.123") == nil)
        let fileOnly = FileSecretStore(directory: directory)
        #expect(try fileOnly.read("account.123") == Data("旧令牌".utf8))
    }

    @Test
    func writeWhenTheKeyExistsInTheLegacyStoreThenReplacesTheLegacyCopy() throws {
        // Given: 重新登录时钥匙串里还有旧条目
        let legacy = InMemorySecretStore()
        try legacy.write(Data("old".utf8), for: "account.123")
        let store = try makeStore(legacy: legacy)

        // When
        try store.write(Data("new".utf8), for: "account.123")

        // Then: 文件是新值，钥匙串条目清掉
        #expect(try store.read("account.123") == Data("new".utf8))
        #expect(try legacy.read("account.123") == nil)
    }

    @Test
    func deleteWhenTheKeyIsOnlyInTheLegacyStoreThenClearsItThereToo() throws {
        // Given
        let legacy = InMemorySecretStore()
        try legacy.write(Data("a".utf8), for: "account.123")
        let store = try makeStore(legacy: legacy)

        // When
        try store.delete("account.123")

        // Then: 退出登录要两边都删干净
        #expect(try legacy.read("account.123") == nil)
        #expect(try store.allKeys() == [])
    }

    @Test
    func allKeysWhenTheKeyIsOnlyInTheLegacyStoreThenStillListsIt() throws {
        // Given: 还没搬过来的键——启动恢复账号靠它被列出来才知道要去读
        let legacy = InMemorySecretStore()
        try legacy.write(Data("a".utf8), for: "account.123")
        let store = try makeStore(legacy: legacy)

        // When / Then
        #expect(try store.allKeys() == ["account.123"])
    }

    @Test
    func keysWithArbitraryCharactersThenRoundTripThroughTheFileNames() throws {
        // Given: 键名来自上游（账号名、令牌名），可能带斜杠之外的任意字符
        let store = try makeStore()
        let keys = ["微软/账号: 主令牌", "xbox live-token (refresh)", "键名 空格+点"]

        // When
        for (index, key) in keys.enumerated() {
            try store.write(Data([UInt8(index + 1)]), for: key)
        }

        // Then
        #expect(try store.allKeys().sorted() == keys.sorted())
        for (index, key) in keys.enumerated() {
            #expect(try store.read(key) == Data([UInt8(index + 1)]))
        }
    }
}

private extension FileSecretStoreTests {
    func makeStore(legacy: (any SecretStoring)? = nil) throws -> FileSecretStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-secret-store-\(UUID().uuidString)", isDirectory: true)
        return FileSecretStore(directory: directory, legacyStore: legacy)
    }
}
