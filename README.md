<div align="center">

<img src=".github/assets/icon.png" width="144" alt="Starfold 图标"/>

# Starfold

**Xbox 远程游玩与云游戏，Apple 全平台原生**

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![Platform](https://img.shields.io/badge/platform-macOS%20%C2%B7%20iOS%20%C2%B7%20iPadOS%20%C2%B7%20visionOS%20%C2%B7%20tvOS-lightgrey)
![Swift](https://img.shields.io/badge/Swift-6-F05138.svg)

中文 | [English](README.en.md)

串流你自己的 Xbox 主机，或畅玩 Xbox 云游戏。原生 SwiftUI 应用。

[下载](../../releases/latest) · [这个 fork 加了什么](#这个-fork-加了什么) · [基础应用](#基础应用) · [从源码构建](#从源码构建) · [致谢](#致谢) · [许可证](#许可证)

</div>

## 这个 fork 加了什么

30 帧游戏的串流画面一半以上是主机复制出来填满 60 帧容器的重复帧。本 fork 在上游基础上加了一条补帧管线：剥掉重复帧，用 VideoToolbox 在真实帧之间补出中间帧，30 帧出 60 帧；缓冲默认低延迟，操作优先。

![帧处理管线](docs/spec/images/frame-pipeline.svg)

1. **剥重复帧** 编码器补出来的重复画面直接丢掉。丢错一帧就是丢一次真实动作，所以判定里有一道强块门：画面里哪怕只有一小块在动，这一帧也不会被当成重复帧。
2. **补中间帧** 用 VideoToolbox 在相邻两个真实帧之间合成过渡帧，30 帧出 60 帧。切镜、黑屏、网络卡顿的帧对直接跳过——硬补出来必是伪影。
3. **排节奏** 串流的真实内容帧率从最近的帧间隔里估计出来，插帧额度按需分配，不均匀的帧对也能排成稳定的 60 节拍。
4. **少缓冲** 缓冲默认压在「低延迟」，操作跟手优先；Wi-Fi 不稳、画面频繁卡顿时切回「标准」，用延迟换稳定。

开关在 设置 → 画面：

![画面设置里的补帧开关](.github/assets/zh-Hans/settings-picture.jpg)

串流中打开的实时面板，「补帧」一行是画面真正在更新的速率：

![串流中的实时面板：延迟 65 毫秒](.github/assets/zh-Hans/stats-overlay.jpg)

实测：1080p 串流，补帧和 MetalFX 超分全开，面板延迟 65 毫秒，丢包 0。

## 基础应用

Starfold 本体是上游作者 [JarvanSun](https://github.com/JarvanSun) 写的，本 fork 的改动都在补帧这一层。基础功能继承自上游 v1.1：串流自己的 Xbox 主机或直接玩云游戏，多微软账户随时切换，游戏库带继续游玩/收藏/搜索；码率最高 80 Mbps，Mac 上有 MetalFX 超分、HDR 色调映射和画中画。Mac、iPhone、iPad、Apple Vision Pro、Apple TV 五个平台都是原生应用，手柄全平台支持。


## 使用要求

macOS 26、iOS 26、iPadOS 26、visionOS 26 或 tvOS 26 及以上版本。

## 从源码构建

需要 Xcode 27 或更新版本。

1. 克隆仓库，打开 `Starfold.xcodeproj`。
2. 选择 `StarfoldMac`、`StarfoldiOS`、`StarfoldVision` 或 `StarfoldTV` scheme。

## 代码

四个很薄的平台应用共用一层应用逻辑和两个协议包：

![模块：四个平台应用基于 StarfoldShared，StarfoldShared 使用 XboxKit 和 StreamKit](docs/spec/images/modules.svg)

| 模块 | 职责 |
|---|---|
| [`StarfoldShared`](Packages/StarfoldShared) | 各平台共用的 ViewModel、它们依赖的服务和存储，以及共用的界面组件 |
| [`XboxKit`](Packages/XboxKit) | 微软与 Xbox Live 登录、令牌、主机列表、云游戏目录和串流会话接口 |
| [`StreamKit`](Packages/StreamKit) | 一次串流：WebRTC、数据通道、手柄输入、震动、Metal 渲染与帧节奏 |

Swift 6 严格并发、基于 Observation 的 MVVM、Swift Testing，支持英文和简体中文。代码的架构、风格、视图和测试规范写在 [docs/spec](docs/spec/README.md)（英文）。

## 相关项目

- **[XFlow](https://github.com/liuyouwu1999/xflow)** — 同一作者的 Windows 端实现：XStreaming 串流 + RTX 硬件光流补帧 + RCAS 锐化；本 fork 的重复帧判定设计源自它。

## 致谢

- **[JarvanSun（Jiawen Sun）](https://github.com/JarvanSun)** 是上游 Starfold 的作者——从串流客户端到各平台外壳，基础应用的全部功能都出自他手。
- **LiveKit** 提供 [webrtc-xcframework](https://github.com/livekit/webrtc-xcframework)（MIT），基于 WebRTC（BSD 3-Clause）构建。许可证全文见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。

## 许可证

Starfold 以 [MIT 许可证](LICENSE) 发布。

Starfold 是一款独立应用，与 Microsoft Corporation 无关联，亦未获其认可或赞助。Xbox、Xbox Game Pass 和 Xbox Cloud Gaming 是 Microsoft Corporation 的商标，此处仅用于识别。截图中的游戏画面版权归各自发行商所有。
