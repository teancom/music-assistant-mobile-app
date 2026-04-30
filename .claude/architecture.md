# Architecture Patterns

**Last reviewed:** 2026-04-30

## MVVM + Unidirectional Data Flow

```
User Action → ViewModel → Update State → UI Recomposition
                ↓
         Repository/DataSource
                ↓
           Network/Storage
```

- ViewModels expose `StateFlow<T>` for reactive UI state
- UI collects state with `collectAsStateWithLifecycle()`
- User actions invoke ViewModel methods
- Wrap async results in `DataState<T>` (Loading/Data/Error/NoData)

## Dependency Injection (Koin)

```kotlin
// Module definition
val appModule = module {
    singleOf(::Repository)
    viewModelOf(::FeatureViewModel)
}

// Usage in Composable
val viewModel = koinViewModel<FeatureViewModel>()
```

## Navigation (Navigation3)

- Type-safe routes via `@Serializable` data classes/objects
- Sealed interface for destination grouping
- Modal sheets for overlays

```kotlin
@Serializable sealed interface NavScreen {
    @Serializable data object Home : NavScreen
    @Serializable data class Detail(val id: String) : NavScreen
}
```

## Expect/Actual Pattern

Use sparingly. Most code stays in `commonMain`.

```kotlin
// commonMain
expect class PlatformFeature {
    fun doThing()
}

// androidMain
actual class PlatformFeature {
    actual fun doThing() { /* Android impl */ }
}
```

## Data Layer

- **Repository**: Single source of truth, exposes StateFlows
- **DataSource**: Network/local data access
- **Models**: Server DTOs in `model/server/`, domain models in `model/client/`

### Derivable state: prefer pure resolvers over state-machine coroutines

For state that can be expressed as a pure function of inputs, derive it via `combine(...)` over the input flows rather than running a coroutine that watches inputs and writes to a separate `MutableStateFlow`. The derivation re-evaluates on every input change automatically, so late-arriving inputs (e.g. a player joining the list after launch) are picked up without state-machine help, and tests can pin behavior by exercising the resolver as a plain pure function.

**Reference: player selection** in `MainDataSource`:

```kotlin
private val _userSelectedPlayerId = MutableStateFlow(settings.lastSelectedPlayerId.value)
private val _ephemeralPlayerId = MutableStateFlow<String?>(null)

private val _selectedPlayerId: StateFlow<String?> =
    combine(_playersData, _userSelectedPlayerId, _ephemeralPlayerId) { players, user, ephemeral ->
        resolveSelectedPlayerId(
            visiblePlayerIds = (players as? DataState.Data)?.data?.map { it.playerId }.orEmpty(),
            userChoice = user,
            ephemeral = ephemeral,
        )
    }.stateIn(this, SharingStarted.Eagerly, settings.lastSelectedPlayerId.value)

companion object {
    internal fun resolveSelectedPlayerId(
        visiblePlayerIds: List<String>,
        userChoice: String?,
        ephemeral: String?,
    ): String? {
        if (ephemeral != null) return ephemeral                                 // (1) scope override (CarPlay)
        if (userChoice != null && userChoice in visiblePlayerIds) return userChoice  // (2) visible user pick
        return visiblePlayerIds.firstOrNull() ?: userChoice                     // (3) first visible, else (4) user as last resort
    }
}
```

Resolution order: ephemeral > visible user choice > first visible > user choice as last resort (last resort holds the persisted value steady while the player list is loading or empty so the UI doesn't flicker).

Writes are scoped:
- `selectPlayer(player)` writes `_userSelectedPlayerId`. A single collector mirrors that to `SettingsRepository.lastSelectedPlayerId`. **Only the user's explicit picks persist.**
- `setEphemeralPlayerSelection(playerId?)` writes `_ephemeralPlayerId` and never persists. CarPlay uses this to force local Sendspin for the duration of the drive without overwriting the phone-side preference.

Tests live in `composeApp/src/commonTest/kotlin/io/music_assistant/client/data/SelectedPlayerResolutionTest.kt` and exercise `resolveSelectedPlayerId` directly as a pure function.

### Stale-event gate: monotonic timestamp comparison

Ungated server-event handlers can clobber fresher local state when the server replays older events. The fix is a monotonic timestamp on the payload + a per-id comparison in the handler.

**Reference: queue events** in `QueueInfo` / `MainDataSource`:

```kotlin
fun isStaleReplay(incoming: QueueInfo, existing: QueueInfo?): Boolean {
    if (existing == null || existing.id != incoming.id) return false
    val incomingStamp = incoming.elapsedTimeLastUpdated ?: return false
    val existingStamp = existing.elapsedTimeLastUpdated ?: return false
    return incomingStamp < existingStamp
}
```

`elapsedTimeLastUpdated` is **nullable** on both `ServerQueue` and `QueueInfo`. The MA server has historically always emitted the field (schema v30) but the gate must short-circuit to "admit" (`return false`) when either side is null — treating a missing stamp as a sentinel like `0.0` would compare as older than every real timestamp and silently filter every subsequent legitimate event, inverting the gate's intent.

Wired into `MainDataSource.QueueAddedEvent` / `QueueUpdatedEvent` / `QueueItemsUpdatedEvent` handlers and `LocalPlayerRepository.onServerQueueUpdate`. `QueueTimeUpdatedEvent` is **intentionally not gated** because that payload has no server-side timestamp.

`QueueAddedEvent` carries a full queue payload (the server fires it when a new player connects and MA registers its queue) and is the first queue signal the client receives for that id. The handler upserts into `_queueInfos` — replace if the id is already present, append if not — so a CarPlay-time local Sendspin connection populates Now Playing without waiting for a later mutation. `QueueUpdatedEvent` and `QueueItemsUpdatedEvent` only update existing entries; the upsert behavior is what makes `QueueAddedEvent` distinct.

#### `freshestExisting(queueId)`: two-store gate read

The three event handlers all resolve `existing` via `MainDataSource.freshestExisting(queueId)`, which consults two stores at call time:

- `_queueInfos` — server-event store, per queue id.
- `LocalPlayerRepository.localPlayerData` — per-local-player optimistic store, only consulted when `queueId` matches the local player id or its server-side queue id.

The gate picks the freshest stamp from either store; null stamps lose to non-null stamps (a missing stamp is "we don't know," not "we're ahead"). Reading both stores at call time — rather than maintaining a write-through mirror — is what makes the gate race-safe: an optimistic mutation landing in `LocalPlayerRepository` between the gate check and the event-handler write is visible to the gate the instant it lands.

Optimistic UI mutations (e.g. shuffle / repeat toggles in `LocalPlayerRepository.updateOptimisticQueueInfo`) bump `elapsedTimeLastUpdated` to client wall clock so a delayed server replay carrying the pre-toggle state is rejected by the same gate. Acceptable because the gate compares within a single transport session — no cross-session monotonicity is implied or required.

#### Clock-skew diagnostic

`MainDataSource.logClockSkewIfFirstEvent(serverElapsedTimeLastUpdated)` emits a one-shot OSLog `.w` line on the first server queue event with a non-null stamp, capturing `clientNow - serverElapsedTimeLastUpdated`. Latched by a private `clockSkewLogged: Boolean` and cleared on disconnect via `clearAllData()` so a reconnect re-arms it.

The optimistic-bump strategy assumes the client and server are roughly NTP-synced — a multi-minute skew on a fresh-install device with a wrong system clock would silently invert the gate, because optimistic-bump stamps would land in the server's "future" or "past" depending on direction. There's no remediation here; the goal is to make the skew diagnosable from a sysdiagnose / `log archive` capture without needing a live repro.

Tests live in `composeApp/src/commonTest/kotlin/io/music_assistant/client/data/model/client/QueueInfoStalenessTest.kt` (incl. null-stamp short-circuit cases on both sides) and `composeApp/src/commonTest/kotlin/io/music_assistant/client/api/EventTest.kt` (`decodesQueueAddedEvent` covers the parse path).

### Per-request lifecycle logging

Diagnostic-grade lifecycle markers on the request path so a hung fetch can be located by reading OSLog rather than re-instrumenting:

- `KmpHelper.launchFetch<T>(label, completion, fetch)` wraps every iOS-bridge fetcher and emits four log lines per fetch: `start`, `returned N items in Xms` / `timeout after Xms`, `delivered to Swift (Xms total)`. All 13 fetchers (`fetchRecommendations`, `fetchRecommendationFolders`, `fetchPlaylists`, `fetchAlbums`, `fetchArtists`, `fetchAudiobooks`, `fetchTracks`, `fetchPodcasts`, `fetchRadioStations`, `search`, `fetchAlbumsByArtist`, `fetchTracksByAlbum`, `fetchTracksByPlaylist`) share this wrapper.
- `KtorServiceClient.sendRequest` emits four markers per request keyed by `messageId`: `start`, `sent`, `resumed in Xms` / `cancelled after Xms`, plus error variants `transport=null at send time` and `send FAILED`. Pair `fetch[<label>]` lines with `sendRequest[<msgId>]` lines to identify which rung stalled — entered `launchFetch`? made it past the transport send? response received? caller's `withTimeoutOrNull` fired before the response arrived?

All eight markers log at `.w` (Kermit Warn → OSLog `.default`) on purpose. `.i` (info) and `.d` (debug) on iOS go to a memory-only ring buffer that rolls over within minutes; only `.default` and above persist to disk and survive in `log archive` / sysdiagnose captures taken after the fact. The diagnostic ladder is only useful if every rung is readable in the archive, so the lifecycle lines are pinned to the lowest level OSLog persists. The log volume is intentional — these are correlation-by-grep markers, not user-facing telemetry.

`sendRequest` also installs `continuation.invokeOnCancellation { rpcEngine.removeCallback(messageId) }` so a never-arriving response cleans up the rpcEngine-side registration when the parent coroutine cancels (typically the caller's `withTimeoutOrNull`). The suspended coroutine is already cancellable via `suspendCancellableCoroutine`; the cancellation hook is what propagates that cancellation into rpcEngine so the orphaned callback doesn't outlive the request.

#### Stable label convention for greppable state

`KtorServiceClient.stateLabel(SessionState)` and `dcsLabel(DataConnectionState)` are the discriminators that get emitted alongside the lifecycle markers (e.g. `Transport→Connected (... dcs=Authenticated)`). They use **literal string discriminators** — not `::class.simpleName` — on purpose: the labels are the grep targets we run against archived `log archive` captures, so they must remain stable across renames of the underlying state classes. Refactoring `DataConnectionState.AwaitingAuth` to a different class name should not break a grep someone runs against a sysdiagnose collected from a previous build. Adding a new `SessionState` or `DataConnectionState` case requires adding a literal-string arm to the corresponding label function.

## Compose Guidelines

- Material3 components
- Extract reusable composables to `ui/common/composables/`
- Use `remember`/`derivedStateOf` for computed values
- Split large composables into smaller files by meaning
- Previews only when explicitly requested

## State Management

```kotlin
// ViewModel
class FeatureViewModel : ViewModel() {
    private val _state = MutableStateFlow(FeatureState())
    val state: StateFlow<FeatureState> = _state.asStateFlow()
    
    fun onAction(action: Action) {
        // Update state
    }
}

// Composable
@Composable
fun FeatureScreen(viewModel: FeatureViewModel = koinViewModel()) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    // Render UI
}
```

## Error Handling

- Use sealed class/interface for result types
- Display errors via Toast or inline error states
- Log with context: `Logger.withTag("Component").e { "message" }`

## UI Architecture

**IMPORTANT**: The project is transitioning from the old MainScreen/MainViewModel to the new HomeScreen/HomeScreenViewModel architecture.

- **Deprecated (do NOT use)**: `MainScreen.kt`, `MainViewModel.kt`
- **Current (use these)**: `HomeScreen.kt`, `HomeScreenViewModel.kt`

When implementing new features or integrations:
- Use `HomeScreenViewModel` as reference for architecture patterns
- Add dependencies to `HomeScreenViewModel` in `SharedModule.kt`
- Do NOT modify `MainViewModel` - it's legacy code being phased out

### Sendspin Integration

The built-in player functionality uses the Sendspin multi-room audio protocol:

**Lifecycle Management:**
- `MainDataSource` singleton manages Sendspin lifecycle via `SendspinClientFactory`
- Factory pattern for client creation (validates settings, builds config, returns `Result<SendspinClient>`)
- Integration point: `HomeScreenViewModel` interacts with Sendspin via MainDataSource

**Architecture Components:**
- **SendspinClient**: Protocol orchestrator (reduced to ~280 lines after refactoring)
  - Delegates to specialized components following Single Responsibility Principle
- **SendspinClientFactory**: Client creation and validation logic
- **StateReporter**: Periodic state reporting (every 2 seconds) with volume/mute
- **ReconnectionCoordinator**: Recovery management with StreamRecoveryState machine
- **AudioPipeline** (interface): Abstraction for audio playback
  - Implementation: `AudioStreamManager` with multi-threaded architecture
  - Default dispatcher: Decoding (producer)
  - audioDispatcher: Playback (high-priority consumer)
  - Default dispatcher: Adaptation (every 5s)
- **MessageDispatcher**: Protocol state machine with `MessageDispatcherConfig`
- **SendspinError**: Categorized errors (Transient/Permanent/Degraded)

**Connection Modes:**
- **Proxy mode (default)**: Uses main connection (host/port/TLS) + path `/sendspin`
  - Requires authentication with token before protocol handshake
  - Port 8095 by default (same as main API)
- **Custom mode**: Separate host/port configuration
  - Supports direct connection to standalone Sendspin server (port 8927)
  - Auto-detects proxy mode if port matches main connection

**Platform-specific:**
- `MediaPlayerController` has expect/actual for audio output
- `AudioDecoder` has expect/actual for codec handling
  - Android: Decoders output PCM (Concentus for Opus, MediaCodec for FLAC)
  - iOS: Decoders passthrough to MPV (returns original codec)
- Android: Uses `AudioTrack` for low-latency PCM playback
- iOS: Uses MPV (libmpv via MPVKit) for all audio codecs

See `.claude/sendspin-status.md` for complete architecture documentation and `.claude/settings-screen.md` for Settings UI details.

### Android Services Integration

Android foreground services integrate with Sendspin through MainDataSource:

**MainMediaPlaybackService**:
- Handles notifications and lock screen controls
- Shows all active players (excluding deprecated builtin players)
- Accesses player state via `MainDataSource.playersData`
- Uses `MediaSessionHelper` for MediaSession management and volume control (see `.claude/volume-control.md`)

**AndroidAutoPlaybackService**:
- Provides Android Auto support via `MediaBrowserServiceCompat`
- Shows first player with active playback (`queueInfo?.currentItem != null`)
- Uses `playerData.queue` for queue access (not deprecated `builtinPlayerQueue`)
- When Sendspin is playing locally, it appears in Android Auto
- Supports library browsing via `AutoLibrary`
- All actions go through `MainDataSource.playerAction()` and `queueAction()`

**Key Pattern**: Services do NOT create or manage Sendspin directly. They access player data through MainDataSource's playersData StateFlow, maintaining a single source of truth.

See `.claude/sendspin-integration-design.md` and `.claude/sendspin-android-services-integration.md` for detailed technical documentation.

## Misc rules

- Don't ever use non-null assertions in live code (!!). Always handle nulls safely.
- Use Kotlin-like idioms (e.g., prefer `let`, `also`, `apply` for scoping).
- Instead of `if-else` chains, prefer `when` expressions for better readability.
- Instead of `if-else` for nullable variable, use safe calls and the Elvis operator, or `?.let{} ?: run {}` expression.