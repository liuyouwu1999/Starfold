<div align="center">

<img src=".github/assets/icon.png" width="144" alt="Starfold icon"/>

# Starfold

**Xbox Remote Play and Cloud Gaming, native on every Apple platform**

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![Platform](https://img.shields.io/badge/platform-macOS%20%C2%B7%20iOS%20%C2%B7%20iPadOS%20%C2%B7%20visionOS%20%C2%B7%20tvOS-lightgrey)
![Swift](https://img.shields.io/badge/Swift-6-F05138.svg)

[中文](README.md) | English

Stream your own Xbox console or play Xbox Cloud Gaming, in a native SwiftUI app.

[Download](../../releases/latest) · [What this fork adds](#what-this-fork-adds) · [The base app](#the-base-app) · [Build from source](#build-from-source) · [Acknowledgements](#acknowledgements) · [License](#license)

</div>

## What this fork adds

A 30 fps game stream carries a pile of duplicate frames the console pads in to fill its 60 fps container. Upstream plays them as-is — the picture looks stable, but every input lags half a beat behind. This fork adds a pipeline that deals with it:

1. **Strip duplicates.** Frames the encoder padded in are dropped. Dropping a real frame loses a real movement, so the classifier has a strong-tile gate: if even a small patch of the picture is visibly changing, the frame survives.
2. **Interpolate the gaps.** VideoToolbox renders a midpoint frame between adjacent real frames — a 30 fps game plays at 60. Scene cuts, black frames and network stalls skip interpolation; a midpoint there would only be an artifact.
3. **Pace the output.** The stream's true content rate is estimated from recent frame gaps and interpolation is spread accordingly, so uneven pairs still land on a steady 60-beat.
4. **Buffer less.** Buffering defaults to Low Latency — snappy controls first. If a flaky Wi-Fi connection stutters the picture, switch Buffer to Standard and trade delay for stability.

The toggle lives in Settings → Picture:

![Frame interpolation toggle in Settings → Picture](.github/assets/zh-Hans/settings-picture.jpg)

While streaming you can open the live overlay. Its interpolation row shows how fast the picture is really changing, the worst second so far, frames interpolated, and duplicates stripped — not the same number as the decode fps above it:

![Live stats overlay at 65 ms](.github/assets/zh-Hans/stats-overlay.jpg)

Measured on a 1080p stream with interpolation and MetalFX upscaling on: 65 ms, zero packet loss.

## The base app

Starfold itself was written by upstream author [JarvanSun](https://github.com/JarvanSun); this fork only touches the frame pipeline. Base features, inherited from upstream v1.1: stream your own Xbox console or play cloud games, multiple Microsoft accounts with instant switching, a library with continue-playing / favorites / search; up to 80 Mbps, MetalFX upscaling, HDR tone mapping and Picture in Picture on Mac. Native apps for Mac, iPhone, iPad, Apple Vision Pro and Apple TV; controllers work on every platform.


## Requirements

macOS 26, iOS 26, iPadOS 26, visionOS 26 or tvOS 26 or later.

## Build from source

Requires Xcode 27 or later.

1. Clone the repository and open `Starfold.xcodeproj`.
2. Choose the `StarfoldMac`, `StarfoldiOS`, `StarfoldVision` or `StarfoldTV` scheme.

## Code

Four thin platform apps share one app layer and two protocol packages:

![Modules: four platform apps over StarfoldShared, which uses XboxKit and StreamKit](docs/spec/images/modules.svg)

| Module | Responsibility |
|---|---|
| [`StarfoldShared`](Packages/StarfoldShared) | The ViewModels every platform shares, their services and storage, and the shared interface pieces |
| [`XboxKit`](Packages/XboxKit) | Microsoft and Xbox Live sign-in, tokens, consoles, the cloud catalogue and the streaming session API |
| [`StreamKit`](Packages/StreamKit) | One stream: WebRTC, data channels, controller input, rumble, Metal rendering and frame pacing |

Swift 6 with strict concurrency, MVVM with Observation, Swift Testing, English and Simplified
Chinese. How the code is written — architecture, style, views, testing — is described in
[docs/spec](docs/spec/README.md).

## Related

- **[XFlow](https://github.com/liuyouwu1999/xflow)** — the same author's Windows take: XStreaming + RTX hardware optical-flow interpolation + RCAS sharpening; this fork's duplicate-frame detection design originates from it.

## Acknowledgements

- **[JarvanSun (Jiawen Sun)](https://github.com/JarvanSun)** wrote Starfold — the entire base app,
  from the streaming client to every platform shell, is his work.
- **LiveKit** provides [webrtc-xcframework](https://github.com/livekit/webrtc-xcframework) (MIT),
  built from WebRTC (BSD 3-Clause). Full licence texts are in
  [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## License

Starfold is released under the [MIT License](LICENSE).

Starfold is an independent app and is not affiliated with, endorsed by, or sponsored by Microsoft
Corporation. Xbox, Xbox Game Pass and Xbox Cloud Gaming are trademarks of Microsoft Corporation,
used for identification only. Game artwork in the screenshots belongs to its publishers.
