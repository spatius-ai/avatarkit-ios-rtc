# Changelog

## [1.2.2-agora-special-compat-ios13] - 2026-12-04

Pairs with SpatiusAvatarKit `1.3.11-compat-ios13`. Retains the iOS 13 deployment target and Agora special SDK 4.5.x dependency range.

### Added

- Support switching an existing avatar view between RTC and other driving modes.

### Improved

- Release the outgoing RTC driver asynchronously while the avatar finishes its transition; ignore late callbacks from the retired driver.


## [1.2.1-agora-special-compat-ios13] - 2026-11-25

Pairs with SpatiusAvatarKit `1.3.10-compat-ios13`. Retains the iOS 13 deployment target and the Agora special SDK 4.5.x dependency range; 4.5.3.3.BASIC remains the tested baseline.

### Improved

- Hand off complete inferred speaking rounds to compatible main SDKs for Web-aligned neck, mouth and blink end transitions; older main SDKs keep interpolation.

### Fixed

- Check Agora microphone capture and publication return codes, roll back capture when publishing fails, and allow retry. Demo permission requests are invalidated on stop or disconnect so late permission results cannot start a stale session.


## [1.2.0-agora-special-compat-ios13] - 2026-11-18

### Changed

- Allow `AgoraRtcEngine_Special_iOS` 4.5.x (`~> 4.5.0.BASIC`) instead of an exact pin. Integrators choose and validate their Agora version; 4.5.3.3.BASIC remains our tested baseline.

- Validate the new Agora baseline `4.5.3.3.BASIC`; no bridge API or integration-code change is required.
- Use `SpatiusAvatarKit 1.3.9-compat-ios13`, retaining the iOS 13 deployment target and iOS 16 API availability requirement.

- Ship the SDK license approved by legal under SPATIALWALK PTE. LTD., referencing the Spatius Terms of Service. Third-party components retain their own license terms.

## [1.2.0-agora-special.4.5.2.191.BASIC-compat-ios13] — 2026-11-02

The Agora special build `1.2.0-agora-special.4.5.2.191.BASIC` for apps whose
deployment target is below iOS 16. On iOS 16 and later it behaves exactly like
that build.

### Changed

- The minimum deployment target is iOS 13.0 instead of iOS 16.0, so an app that
  targets iOS 13–15 can link AvatarKitRTC. Every AvatarKitRTC API is marked
  `@available(iOS 16.0, *)`: call it inside `if #available(iOS 16.0, *)`. On
  iOS 13–15 the app launches, but AvatarKitRTC must not be used there; it
  provides no functionality below iOS 16.
- Depends on AvatarKit `1.3.6-compat-ios13` (CocoaPods: `SpatiusAvatarKit`)
  instead of `1.3.6`.

## [1.2.0-agora-special.4.5.2.191.BASIC] — 2026-10-20

Agora special build of 1.2.0: identical code, depends on
`AgoraRtcEngine_Special_iOS 4.5.2.191.BASIC` instead of `AgoraRtcEngine_iOS 4.5.2`.
CocoaPods and offline xcframeworks only. See the notice in `README.md`.

## [1.2.0] — 2026-10-20

### Added

- **Conversation state callback.** `AvatarPlayerEvent.conversationStateChanged(RTCConversationState)`
  fires when the avatar starts or stops speaking on screen, and
  `AvatarPlayer.conversationState` (`RTCConversationState`: `.idle` / `.speaking`)
  exposes the current value. The state is render-level: `.speaking` begins with
  the first rendered frame of a round (its opening transition, or the first
  stream frame if that packet was lost); `.idle` begins once the closing
  transition has fully played out, or when playback is cut back to idle (stall,
  bare idle packet, disconnect / detach). Only actual changes are reported, and
  nothing fires at construction. The main SDK's `onConversationState` callback
  does not fire in RTC mode — use this event instead. Same API in the Android
  RTC SDK 1.2.0; the web RTC SDK gets it in its next release. Hosts that
  `switch` exhaustively over `AvatarPlayerEvent` need to handle the new case.

## [1.1.0] — 2026-10-19

### Changed

- **Requires AvatarKit 1.3.6** (was 1.3.4), on both Swift Package Manager
  (`avatarkit-ios-release` `exact: "1.3.6"`) and CocoaPods (`SpatiusAvatarKit 1.3.6`).
  Apps that use the RTC adapter could not move past AvatarKit 1.3.4 until now; this
  brings in every AvatarKit fix since then. No change to this package's own API, but
  upgrading moves your app to AvatarKit 1.3.6, which has these breaking changes:
  - `Configuration.audioFormat` is removed (AvatarKit 1.3.6): drop it from
    `AvatarSDK.initialize(...)` and, if you set a format other than 16 kHz PCM, pass it
    to `AvatarView(avatar:audioFormat:)` instead. `AvatarSDK.setAudioFormatForTesting()`
    is removed with it.
  - `AnimationType.mono` is renamed `AnimationType.fallback` (AvatarKit 1.3.6).
  - `AvatarController.yield(_:end:)`, `yield(_:conversationID:)` and `volume`, deprecated
    since AvatarKit 1.0.0, are removed (AvatarKit 1.3.5): use `yieldAudioData(_:end:)`,
    `yieldFramesData(_:conversationID:)` and `setVolume(_:)` / `getVolume()`.

## [1.0.1] — 2026-08-31

Internal telemetry only; no change to the public API or runtime behavior.

### Fixed

- **Reported SDK version was wrong** — the `1.0.0` release missed one hand-written
  constant, so every record reported by that version carried `1.0.0-beta.9`, a
  version that was never released. Fixed; keep this in mind when analyzing 1.0.0
  telemetry, since the published artifacts cannot be corrected retroactively.
- Per-round playback stats now carry the session identifier, so they can be
  correlated with that round's traces. Previously only the web SDK included this
  field.

### Changed

- Removed the per-frame reporting of buffer overflow. It flooded at frame rate
  whenever the network backed up, and the impact of dropped frames is already
  fully covered by the stall and frame-skip records in the per-round stats.
  Aligned with web.
- Playback traces now resolve their timestamps against the host SDK's calibrated
  clock instead of reporting raw monotonic readings. A round previously landed
  wherever the device's own clock happened to point, so it could not be lined up
  against the server's records for the same round. Requires AvatarKit 1.3.4.

## [1.0.0] — 2026-08-17

First stable release, rolling up all changes from the 1.0.0 beta line.

### Fixed

- Internal telemetry only; no change to the public API or runtime behavior: link
  quality (round-trip time, jitter, packet loss) is now measured once at the start
  and once at the end of a playback round instead of being polled every two
  seconds. An idle connection used to keep reporting, describing a link nobody was
  playing on.
- Internal telemetry only; no change to the public API or runtime behavior: removed
  four packet-loss series that were always zero. The data path they came from does
  not implement the corresponding fields, so they reported a 0 each per second and
  carried no information.

### Changed

- Bumped the host SDK dependency to `1.3.3`.

## [1.0.0-beta.9] — 2026-08-12

### Fixed

- **Audio and video out of sync** — the SDK now selects a video-capable audio
  scenario before joining the channel. Agora's `ai*` scenarios do not support
  video, so A/V sync does not work under them and the picture runs ahead of the
  audio by hundreds of milliseconds, erratically. Hosts that genuinely need to can
  still call `setAudioScenario` themselves after connecting to override it.

### Changed

- End transition lengthened from 20 to 40 frames for a gentler settle back to idle.
  Aligned with web / Android.
- Bumped the host SDK dependency to `1.3.3-beta.1`.

## [1.0.0-beta.8] — 2026-08-09

### Fixed

- **Rounds restarting repeatedly on out-of-order arrival** — under network
  reordering, a single animation round could be treated as a new round over and
  over, snapping the picture back to the just-started state each time. Round start
  and end are now determined solely by the packets that actually mark those
  boundaries; an idle command that arrives after the round it ends is ignored.

### Changed

- Bumped the host SDK dependency to `1.3.2`.

## [1.0.0-beta.7] — 2026-08-06

### Breaking

- **`AvatarSDK` must be initialized with `drivingServiceMode: .rtc`**. The value is
  checked when constructing `AvatarPlayer`, and any other mode aborts outright.
  There was no check before, which left RTC session telemetry indistinguishable
  from that of a plain AvatarKit integration.

  ```swift
  AvatarSDK.initialize(
      appID: appID,
      configuration: Configuration(drivingServiceMode: .rtc)
  )
  ```

### Added

- **`AvatarPlayer.attach(to:)` / `detach()`** — support for a host-owned Agora
  engine. Integrators that already own and manage an `AgoraRtcEngineKit` can hand
  the engine to the SDK: the SDK only borrows it, installing the encoded-frame SEI
  observer and enabling SEI. It does not create, join a channel with, or destroy
  the engine.

### Changed

- Bumped the host SDK dependency to `1.3.1-beta.2` (SPM and CocoaPods in sync).
- Corrected the CocoaPods host SDK pod name to `SpatiusAvatarKit` — the name
  `AvatarKit` is already taken by someone else, so the previous declaration pulled
  in an unrelated package. `import AvatarKit` is unaffected.
- Transition frames and stream frames now share a single scheduling clock, aligned
  with web, for steadier playback pacing.

### Fixed

- **`detach()` picture jump** — it used to cut straight to the idle start frame,
  producing a visible jump when tearing down a host-engine session; it now matches
  `disconnect()` and plays a smooth transition first.
- **Stall and frame-rate accounting** — stall intervals used to be settled only
  when stream frames rendered, so the trailing transition frames were missed;
  transport-layer stats never actually took effect.
- **Round-trip time (RTT)** — now derived from `lastmileDelay` and converted to a
  round-trip value; previously not a single sample was reported successfully.

## [1.0.0-beta.6] — 2026-07-09

### Changed

- Downgraded the Agora SDK (`AgoraRtcEngine_iOS`) dependency from `4.6.2` to
  `4.5.2`. The encoded-frame callback interface was adapted to the Agora 4.5.x
  signature accordingly.

## [1.0.0-beta.5] — 2026-07-08

### Added
- CocoaPods integration support: added two podspecs, `AvatarKitRTC` and
  `AvatarKitAgoraBridge`, so the SDK can be pulled in via CocoaPods (previously
  Swift Package Manager only). Depends on the `AvatarKit` and
  `AgoraRtcEngine_iOS` CocoaPods packages.

## [1.0.0-beta.4] — 2026-06-20

### Added
- `AvatarPlayer.getNativeClient()` — exposes the underlying native RTC client
  (Agora's `AgoraRtcEngineKit`) for advanced use cases not covered by the
  unified API. Returns `nil` when not connected. Aligns with Android / web.

### Fixed
- **Missing start transition when conversations overlap** — if a new
  conversation's start transition arrives while the previous conversation's
  speak→idle end transition is still playing (server cadence / network jitter
  overlapping conversations), the end transition is now stopped and session
  tracking reset so the start transition plays normally, anchored on the
  current frame for a smooth continuation. Previously it was dropped as a
  "late" packet, causing a visible jump on the opening frame.

### Changed
- Default end-transition length increased from 12 to 20 frames to match server
  cadence, aligning with web / Android.

## [1.0.0-beta.3] — 2026-06-09

### Added
- `AvatarPlayer.publishAudio()` / `publishExternalPCM(sampleRate:channels:)` now
  emit an `rtc_audio_publish_failed` telemetry event (provider + error
  description) when publishing fails, aligning the telemetry surface with the
  web RTC SDK.

### Changed
- Demo `Info.plist`: added `NSCameraUsageDescription` (the RTC SDK links against
  camera APIs even though the demo does not use the camera).

### Compatibility
- Requires AvatarKit iOS SDK v1.1.0-beta.1 or later.

## [1.0.0-beta.2] — 2026-06-03

### Changed
- `AvatarPlayer.disconnect` now plays a 12-frame transition back to idle
  using the same `generateTransitionToIdle` path the server-driven
  end-transition uses, so disconnect feels like a normal conversation
  end instead of hard-cutting to idle.
- Demo: replaced the inline backend-URL-driven token fetch with a gear
  icon config sheet. Integrators supply the four `AgoraConnectionConfig`
  fields (appId / channel / token / uid) directly, matching how a real
  host app would wire up the SDK.

### Compatibility
- Requires AvatarKit iOS SDK v1.0.0-beta.2-rtc or later.

## [1.0.0-beta.1] — 2026-06-02

### Added
- `AvatarPlayer` / `AnimationHandler` — end-to-end playback with jitter
  buffer, transition handling, stall watchdog, and session telemetry.
  Public API mirrors the web `@spatius/avatarkit-rtc` package.
- `AgoraProvider` — Agora RTC provider for iOS. Uses an Objective-C++
  bridge (`AvatarKitAgoraBridge`) over `IVideoEncodedFrameObserver` to
  surface raw H.264 NAL units, then extracts SEI user-data payloads in
  pure Swift (`H264SEIExtractor` + `SEIPacketParser`).
- `Demo/RTCDemo.xcodeproj` — standalone SwiftUI demo. Fill in your own
  backend URL, app id and avatar id at launch.

### Compatibility
- Requires the AvatarKit iOS SDK v1.0.0-beta.1-rtc or later.
