# AvatarKitRTC iOS SDK

RTC adapter for [AvatarKit](https://github.com/spatius-ai/avatarkit-ios-release) on iOS — brings an agent's animation stream from an RTC session into AvatarKit's rendering pipeline. Supports Agora and [Tencent TRTC](docs/architecture/trtc.md).

## Installation

Swift Package Manager:

```swift
dependencies: [
    .package(url: "https://github.com/spatius-ai/avatarkit-ios-rtc.git", from: "1.2.2-beta.1")
]
```

For Tencent TRTC, add the `AvatarKitTRTC` product in Swift Package Manager or use `pod 'AvatarKitRTC/TRTC', '1.2.2-beta.1'` with CocoaPods. Both use Tencent TRTC 13.6.21648.

## Requirements

- iOS 16.0+
- arm64
- `AvatarKit` 1.3.12-beta.1 or later within 1.x (`>= 1.3.12-beta.1`, `< 2.0.0`)
- `AgoraRtcEngine_iOS` 4.5.2 exactly — other versions are not supported: 4.6.x changed the
  encoded-frame callback, and 4.5.3 builds but delivers no avatar frames at runtime

## Documentation

Full quickstart, API reference, and integration guides:

**https://docs.spatius.ai/sdk-reference/web-sdk/rtc-adapter**

The public API mirrors the web package, so the reference above applies to iOS as well.

## Support

- Email: hello@spatialwalk.net
- Docs: https://docs.spatius.ai
