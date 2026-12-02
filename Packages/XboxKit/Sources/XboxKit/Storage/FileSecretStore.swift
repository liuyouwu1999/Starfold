//
//  FileSecretStore.swift
//  XboxKit
//
//  Created by fork:frame-interpolation on 2026/11/25.
//
//  不用钥匙串的凭据存储（macOS）：登录令牌存 Application Support 下的普通文件（权限 0600，原子写入）。
//  选文件是因为频繁重装不同签名的构建时，钥匙串里的旧令牌会反复弹授权窗；
//  文件与签名无关，重装、重建都不丢。
//  首次读取时把旧钥匙串条目（legacyStore）搬进文件并删掉原条目——这次读取会弹一次授权窗，
//  批准之后令牌就离开钥匙串，以后不再弹；写入、删除同样清掉钥匙串里的旧副本。
//

import Foundation

public struct FileSecretStore: SecretStoring {
    private let directory: URL
    private let legacyStore: (any SecretStoring)?

    /// 测试用：指定目录。目录不存在时会在第一次写入时创建
    public init(directory: URL, legacyStore: (any SecretStoring)? = nil) {
        self.directory = directory
        self.legacyStore = legacyStore
    }

    /// Application Support/<service>/ 下的文件存储
    public init(service: String, legacyStore: (any SecretStoring)? = nil) {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        self.init(
            directory: support.appendingPathComponent(service, isDirectory: true),
            legacyStore: legacyStore
        )
    }

    public func read(_ key: String) throws -> Data? {
        if let secret = try? Data(contentsOf: fileURL(for: key)) { return secret }

        // 文件里没有：从旧钥匙串搬。被拒（弹窗点了拒绝）时 KeychainStore 抛错，这里原样上抛，
        // AccountStore 会吞掉，下次启动再试
        guard let legacyStore, let secret = try legacyStore.read(key) else { return nil }
        try write(secret, for: key)
        return secret
    }

    public func write(_ secret: Data, for key: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = fileURL(for: key)
        try secret.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
        // 文件成为唯一副本，钥匙串条目清掉（删除失败不影响写入——下次读取搬不到它就绕过去了）
        try? legacyStore?.delete(key)
    }

    public func delete(_ key: String) throws {
        try? FileManager.default.removeItem(at: fileURL(for: key))
        try? legacyStore?.delete(key)
    }

    public func allKeys() throws -> [String] {
        var keys = fileKeys()
        if let legacyStore {
            // 还在旧钥匙串、没搬过来的键也算数——不然 AccountStore 根本不知道要去读它们
            for key in try legacyStore.allKeys() where !keys.contains(key) {
                keys.append(key)
            }
        }
        return keys.sorted()
    }

    // MARK: - 私有

    /// 键名 → 文件名：UTF-8 字节转十六进制。键名（账号名、令牌名）可能带斜杠、冒号等任意字符
    private func fileURL(for key: String) -> URL {
        let name = Data(key.utf8).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name)
    }

    /// 目录里的文件 → 键名；不是本存储写出的名字（非十六进制）就忽略
    private func fileKeys() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.compactMap(Self.key(fromFileName:))
    }

    private static func key(fromFileName name: String) -> String? {
        let nibbles = name.compactMap(\.hexNibble)
        guard !name.isEmpty, nibbles.count == name.count, name.count % 2 == 0 else { return nil }
        let bytes = stride(from: 0, to: nibbles.count, by: 2)
            .map { nibbles[$0] << 4 | nibbles[$0 + 1] }
        return String(decoding: bytes, as: UTF8.self)
    }
}

private extension Character {
    /// 小写十六进制字符的数值；其余 nil
    var hexNibble: UInt8? {
        guard let ascii = asciiValue else { return nil }
        switch ascii {
        case 0x30...0x39: return ascii - 0x30
        case 0x61...0x66: return ascii - 0x61 + 10
        default: return nil
        }
    }
}
