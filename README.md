# AvatarKitRTC iOS SDK

RTC adapter for [AvatarKit](https://github.com/spatius-ai/avatarkit-ios-release) on iOS — brings an agent's animation stream from an RTC session into AvatarKit's rendering pipeline. Supports Agora and Tencent TRTC.

## Installation

Swift Package Manager:

```swift
dependencies: [
    .package(url: "https://github.com/spatius-ai/avatarkit-ios-rtc.git", from: "1.2.1")
]
```

### Tencent TRTC

For Swift Package Manager, select the `AvatarKitTRTC` library product from the
`feat/trtc` branch and import both `AvatarKitRTC` and `AvatarKitTRTC`.
With CocoaPods, select the `AvatarKitRTC/TRTC` subspec and import `AvatarKitRTC`.
The adapter uses Tencent’s native SDK 13.6.21648.

Initialize AvatarKit with `drivingServiceMode: .rtc` and load a Prism avatar.
Pass the viewer credentials returned by the Agent Server into the player:

```swift
let player = AvatarPlayer(provider: TRTCProvider(), avatarView: avatarView)
try await player.connect(TRTCConnectionConfig(
    sdkAppId: viewer.sdkAppId,
    roomId: .string(viewer.strRoomId),
    userId: viewer.userId,
    userSig: viewer.userSig,
    publisherId: viewer.publisherId
))
```

Use `.numeric(id)` for a numeric TRTC room. The player subscribes to the
publisher’s audio and reads Prism animation packets from its main video stream.
For microphone talk-back, add `NSMicrophoneUsageDescription` and call
`try await player.publishAudio()`. Call `await player.disconnect()` to leave.

## Requirements

- iOS 16.0+
- arm64
- `AvatarKit` 1.3.10
- `AgoraRtcEngine_iOS` 4.5.2 exactly — other versions are not supported: 4.6.x changed the
  encoded-frame callback, and 4.5.3 builds but delivers no avatar frames at runtime

## Documentation

Full quickstart, API reference, and integration guides:

**https://docs.spatius.ai/sdk-reference/web-sdk/rtc-adapter**

The public API mirrors the web package, so the reference above applies to iOS as well.

## Support

- Email: hello@spatialwalk.net
- Docs: https://docs.spatius.ai
