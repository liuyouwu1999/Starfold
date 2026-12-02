//
//  AppDependencies.swift
//  StarfoldShared
//
//  Created by Jiawen Sun on 2026/11/12.
//

import Foundation
import StreamKit
import XboxKit

public struct AppDependencies {
    private let streamPlatform: StreamPlatform

    public init(streamPlatform: StreamPlatform) {
        self.streamPlatform = streamPlatform
    }

    public func makeAppViewModel() -> AppViewModel {
        let httpClient = HTTPClient()
        let preferences = Preferences(defaults: .standard)
        let controllers = ControllerHub(
            controllerRouting: streamPlatform.controllerRouting,
            touchControllerCategory: streamPlatform.touchPlatform?.controllerCategory
        )
        let network = LiveNetworkPath()
        let accountsKeychainService = "\(bundleID).accounts"
        // macOS 上不再把登录令牌放进钥匙串（频繁重装不同签名的构建会反复弹授权窗）：
        // 改存 Application Support 下的文件，首次运行把旧钥匙串条目搬过来（这一次读取会弹一次授权窗，
        // 批准后条目即删，之后不再弹）。不搬的话，升级前登录的账号会"消失"
        let secretStore: any SecretStoring
        #if os(macOS)
        secretStore = FileSecretStore(
            service: accountsKeychainService,
            legacyStore: KeychainStore(keychainService: accountsKeychainService)
        )
        #else
        secretStore = KeychainStore(keychainService: accountsKeychainService)
        #endif
        let accountService = LiveAccountService(
            accountStore: .init(
                microsoftClientID: microsoftClientID,
                secretStore: secretStore,
                httpClient: httpClient
            ),
            httpClient: httpClient,
            streamRuntime: StreamRuntime()
        )
        return .init(
            accountService: accountService,
            libraryCache: .init(directory: savedLibrariesDirectory),
            settingsViewModel: .init(
                preferences: preferences,
                controllerHub: controllers,
                streamPlatform: streamPlatform,
                networkPath: network
            ),
            streamDependencies: .init(
                preferences: preferences,
                controllerHub: controllers,
                streamPlatform: streamPlatform,
                networkPath: network
            )
        )
    }

    private var bundleID: String {
        Bundle.main.bundleIdentifier ?? "Starfold"
    }

    private var microsoftClientID: String {
        Bundle.main.infoDictionary?["StarfoldMicrosoftClientID"] as? String ?? ""
    }

    private var savedLibrariesDirectory: URL {
        .cachesDirectory.appending(path: "SavedLibraries", directoryHint: .isDirectory)
    }
}
