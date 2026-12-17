# Tencent TRTC

Select the `AvatarKitTRTC` Swift Package product and `import AvatarKitTRTC`.
For CocoaPods, select `AvatarKitRTC/TRTC`; its types belong to `AvatarKitRTC`.
The default CocoaPods Core subspec keeps the existing Agora integration.
Tencent TRTC is pinned to 13.6.21648, independently of the compatible AvatarKit 1.x range.

```swift
let provider = TRTCProvider()
// Pass provider to AvatarPlayer using the existing player setup.
let connection = TRTCConnectionConfig(
    sdkAppId: sdkAppId,
    roomId: .string(roomId),
    userId: viewerId,
    userSig: viewerSignature,
    publisherId: avatarPublisherId
)
try await player.connect(connection)
```

Numeric rooms use `.numeric(UInt32)`; numeric and string rooms are distinct.
`privateMapKey` is optional. Credentials come from the application's server.
Only the configured publisher's audio and complete AvatarKit SEI packets are
consumed. Each provider owns a subcloud; disconnect leaves the host room intact.

Use the existing `publishAudio` and `unpublishAudio` methods for microphone input.
The host provides microphone usage description and permission. A microphone start
error resets publication so a subsequent call can retry. Remote audio is played
by TRTC. External PCM is currently unsupported by this provider.

Connection loss/recovery preserves the room. Join has a 30-second timeout and
supports cancellation. Disconnect invalidates the old delegate and subscriptions.
The sender must use the AvatarKit animation envelope; arbitrary video SEI does
not provide avatar animation.

Validation: Swift Package simulator tests include namespace validation, callback
ownership, actual SEI decoding and microphone state retry. Live TRTC room playback
and device permission handling require device validation.

## Integration scope

Use `AvatarPlayer.connect` and `disconnect` for TRTC. The native player currently
supports `attach` and `detach` for Agora only. A host-owned TRTC room can coexist
with the provider's subcloud, but the provider joins its own room.

This development build requires an AvatarKit main SDK with per-view driving
mode support. Validate the minimum main SDK dependency before publishing.
