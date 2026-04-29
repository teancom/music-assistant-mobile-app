# iOS Audio Pipeline & Native AudioQueue Integration

## Overview
High-Performance Audio Pipeline for iOS using native `AudioQueue` services and optimized C/Swift decoders for FLAC/Opus/PCM streaming playback via the Sendspin protocol. This implementation replaces the previous MPV-based solution to provide better system integration and lower overhead.

## Architecture

```
┌─────────────────────────────────────────────────────────────────┐
│                         Server                                   │
│  Sends FLAC/Opus/PCM chunks + codec_header via WebSocket        │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────────┐
│                   AudioStreamManager (Kotlin)                    │
│  • Receives chunks with timestamps                               │
│  • Buffers/reorders (TimestampOrderedBuffer, AdaptiveBuffer)    │
│  • PassthroughDecoder for iOS (wraps codec type)                │
│  • Calls writeRawPcm(data) to push encoded bytes                │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────────┐
│            MediaPlayerController.ios.kt → PlatformPlayerProvider │
│  Delegates to Swift via PlatformAudioPlayer interface           │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────────┐
│                  NativeAudioController.swift (Swift)             │
│  • prepareStream(codec, sampleRate, channels, bitDepth, header) │
│  • Manages AudioQueue lifecycle                                 │
│  • Maintains PCM buffer (PCMData[])                             │
│  • Handles remote commands (via NowPlayingManager)              │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────────┐
│                  AudioDecoders.swift (Swift)                     │
│  • Factory creates specific decoder for stream                   │
│  • Decodes input data -> Int16 PCM for AudioQueue               │
└─────────────────────────────────────────────────────────────────┘
                              │
                              ▼
┌─────────────────────────────────────────────────────────────────┐
│                     AudioQueue (iOS Core Audio)                  │
│  • 5x 64KB buffers                                               │
│  • Callback-driven playback                                     │
│  • System audio session management                              │
└─────────────────────────────────────────────────────────────────┘
```

## Key Implementation Details

### Codec Support

Per-platform codec support is defined via `Codecs.list`. The iOS implementation uses specific libraries for each codec:

| Codec | Implementation Source | decoding Details |
|-------|-----------------------|------------------|
| **FLAC** | `libFLAC` (C library) | `FLACLibDecoder` uses callbacks to decode to Int16 PCM. Handles 16/24-bit input (downsamples 24->16). |
| **Opus** | `swift-opus` (libopus) | `OpusLibDecoder` decodes to Float32, then converts to Int16. |
| **PCM** | Native | `PCMPassthroughDecoder` handles 16/24/32-bit integer PCM. |

### AudioQueue Management

The `NativeAudioController` manages an `AudioQueueRef` directly:

1.  **Buffering**: Uses 5 buffers of 64KB each to ensure smooth playback and minimize stuttering.
2.  **Format**: Always configures AudioQueue for Linear PCM, 16/24/32-bit signed integer, based on the source stream bit depth.
3.  **Synchronization**: Uses `NSLock` to protect the PCM buffer shared between the writer (Kotlin->Swift) and the specific reader callback (AudioQueue).

### Critical Implementation Notes

1.  **Decoding in Swift**: Unlike the previous MPV implementation where the player handled everything, we now explicitly decode encoded chunks (FLAC/Opus) into PCM *before* feeding them to the AudioQueue. This happens in `NativeAudioController.writeRawPcm`.

2.  **Codec Header**: The `codec_header` (e.g., FLAC STREAMINFO) is passed to `prepareStream`. `nativeAudioController` uses this to initialize the decoder (specifically for FLAC).

3.  **Now Playing Integration**: `NowPlayingManager` is integrated directly into the controller to handle Lock Screen / Control Center metadata and commands. See § "Now Playing nullable + merge semantics" below for the contract.

4.  **Bit Depth Handling**:
    - **FLAC**: 24-bit inputs are currently shifted down to 16-bit for playback compatibility if needed, or handled as is depending on decoder logic.
    - **PCM**: Custom unpacking logic supports 24-bit packed integers (3 bytes per sample) which standard `CoreAudio` types don't always handle automatically.

## Now Playing nullable + merge semantics

`MediaPlayerController.updateNowPlaying` (commonMain `expect`, iOS `actual` in `MediaPlayerController.ios.kt`) takes nullable `duration: Double?` and `elapsedTime: Double?`:

```kotlin
fun updateNowPlaying(
    title: String?,
    artist: String?,
    album: String?,
    artworkUrl: String?,
    duration: Double?,
    elapsedTime: Double?,
    playbackRate: Double,
)
```

The iOS adapter (`NowPlayingManager.updateNowPlayingInfo`) **merges into** `MPNowPlayingInfoCenter.default().nowPlayingInfo` rather than replacing it. Nil-valued fields are skipped — iOS keeps its last-known value for that field. Non-nil fields overwrite. This matters because:

- iOS extrapolates the playback bar locally from `(elapsed, timestamp, rate)`. Pinning `elapsed` to `0.0` for "unknown" visibly resets the bar to zero.
- MA legitimately sends `elapsed_time = null` mid-pause-transition. Passing `0.0` through with a `?: 0.0` default would clobber a perfectly good iOS-side extrapolation.

Stable `MPNowPlayingInfoPropertyExternalContentIdentifier` is set on every merge (derived from title|artist|album|duration with duration rounded to whole seconds to absorb sub-second jitter). Without it, every `setNowPlayingInfo` call gets a fresh auto-assigned `ContentItemIdentifier` and `mediaremoted` fires `PlaybackQueueInvalidation` on every position tick — the bar visibly thrashes and CarPlay treats each tick as a queue change.

New-track path is two-stage: keep the old metadata visible until artwork loads, then commit text + artwork together to prevent flicker. Pause-rate updates (rate ≈ 0) are applied to the old metadata immediately so the UI stops ticking even while the new artwork loads. The pending-track identifier is checked before applying the loaded artwork, so a rapid track-change cancels the older fetch's result.

### Source of `elapsedTime`

The Now Playing combine in `MainDataSource` sources elapsed time from the position-tracker output (already smoothed by the calc loop, written into `_queueInfos` every ~500ms) rather than the raw event flow. Two reasons:

1. The lock-screen/Control Center bar advances during quiet windows (no server events arriving) instead of stalling between updates.
2. When a queue event arrives with `elapsed_time = null` mid-pause-transition, the tracker's `basePosition` is unchanged — the combine emits a non-null tracked value rather than nulling out the field, so iOS keeps extrapolating from the last known good value.

### Android equivalent

`MediaPlayerController.android.kt`'s `updateNowPlaying` is a no-op stub. Android handles Now Playing via `MediaSession` in `MainMediaPlaybackService` (see `.claude/architecture.md` § "Android Services Integration").

## Files

| File | Purpose |
|------|---------|
| `iosApp/NativeAudioController.swift` | Main implementation. Manages AudioQueue, referencing Decoders. |
| `iosApp/AudioDecoders.swift` | Contains `FLACLibDecoder`, `OpusLibDecoder`, `PCMPassthroughDecoder` and factory. |
| `iosApp/NowPlayingManager.swift` | Handles MPNowPlayingInfoCenter and MPRemoteCommandCenter. |
| `composeApp/.../MediaPlayerController.ios.kt` | Kotlin stub that delegates to `PlatformPlayerProvider`. |
| `composeApp/.../utils/Codecs.ios.kt` | Supported codecs: FLAC, Opus, PCM. |

## Status: ✅ Working (last reviewed 2026-04-29)

- [x] FLAC streaming playback (via libFLAC)
- [x] Opus streaming playback (via swift-opus) — stereo decoding corrected and re-enabled as default in #288 (2026-04-27)
- [x] PCM streaming playback (16/24/32 bit)
- [x] Proper codec header handling
- [x] Native AudioQueue implementation (replacing MPV)
- [x] Background audio: `AVAudioSession` interruption + route-change handlers — resumes after phone calls, Siri, headphone disconnect (registered in `NativeAudioController.swift:40-95`; shipped 2026-02-20, in production via TestFlight since 2026-04-19)
- [x] Compose Metal renderer pauses on app background to prevent GPU command-buffer rejection (`UIBackgroundModes: audio` keeps the run loop alive; without this CMP keeps submitting Metal work iOS rejects) — `iosApp/ComposeRenderingGuard.swift` + `composeApp/.../utils/ComposeRendererBridge.kt`, shipped 2026-04-24 (#265)
- [x] CarPlay cold-launch black-screen fix shipped (#277, 2026-04-26)
- [x] Efficient Kotlin→Swift data transfer via `writeRawPcmNSData(NSData)` using `usePinned` bulk copy (completed 2026-02-20)
- [x] Lock Screen / Control Center: Now Playing info + remote commands via `NowPlayingManager`

## Known Issues

1. **Seek/Scrub**: Scrubbing might trigger issues in the API layer if not handled gracefully.
2. **Resumption**: Stream resumption during network changes relies on the existing Sendspin resilience strategy (buffer preservation).

## Future Work

1. **Sample-Accurate Sync**: Direct access to `AudioQueue` callbacks provides better timing info than MPV. Could implement precise synchronized playback using `mSampleTime` from `AudioQueueTimeline`.
