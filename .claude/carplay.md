# CarPlay & Siri Integration

**Last reviewed:** 2026-04-30

The iOS app exposes Music Assistant as both a CarPlay audio app and a Siri media destination. Both surfaces share the same KMP bridge (`KmpHelper`) for MA operations and a single `SiriIntentHandler` class for the three media-domain intents.

---

## CarPlay

### Template hierarchy

```
Root: CPListTemplate ("Library")
├── Section 1: Browse → CPGridTemplate (7 categories)
│   ├── Artists    (mic.fill)                          → push CPListTemplate
│   ├── Albums     (opticaldisc.fill)                  → push CPListTemplate
│   ├── Tracks     (music.note)                        → push CPListTemplate
│   ├── Playlists  (list.bullet.rectangle.fill)        → push CPListTemplate
│   ├── Audiobooks (book.fill)                         → push CPListTemplate
│   ├── Podcasts   (antenna.radiowaves.left.and.right) → push CPListTemplate
│   └── Radio      (radio.fill)                        → push CPListTemplate
└── Section 2: Recommendations (CPListImageRowItem, async loaded)
    └── RecommendationFolders with artwork thumbnails (up to 8 per folder)
```

Item-tap dispatch is type-aware on the Browse → Category path:

| Tapped item | Action |
|---|---|
| `Artist` | Push drilldown of albums for that artist (`fetchAlbumsByArtist`). |
| `Album` | Push drilldown of tracks on that album (`fetchTracksByAlbum`). |
| `Playlist` | Push drilldown of tracks in that playlist (`fetchTracksByPlaylist`). |
| `Track` / `RadioStation` / `Podcast` / `Audiobook` / `PodcastEpisode` | Play immediately, then `popToRootTemplate` and push `CPNowPlayingTemplate.shared` via `playAndShowNowPlaying()`. |

The recommendation row at the Library root deliberately retains "tap to play" for every item type — recommendations are a curated "play this now" carousel, not a drilldown surface.

Leaf-item tap path: `CarPlayContentManager.playItem()` → `KmpHelper.playMediaItem()` → `playAndShowNowPlaying()` (pops to Library root, pushes `CPNowPlayingTemplate.shared`) → `NowPlayingManager` updates `MPNowPlayingInfoCenter` for artwork/metadata/remote commands.

### Template constraints (iOS 18+)

- **Template stack max depth = 5** (root included). Pushing a 6th template throws `NSGenericException("Application exceeded the hierarchy depth limit")` and crashes the app — confirmed in round-3 smoke test, `Library → Browse → Artists → AlbumsByArtist → TracksByAlbum → NowPlaying` is a 6-deep stack. Leaf-item plays therefore go through `playAndShowNowPlaying()`, which `popToRootTemplate` first so the resulting stack is `[Library, NowPlaying]` (depth 2). Mirrors how Apple Music / Spotify / YouTube Music collapse their stack on a play action; the user loses the drilldown breadcrumb but CarPlay's pinned Now Playing banner means re-entering Now Playing later is a single tap from anywhere.
- `CPTabBarTemplate` only accepts `CPListTemplate` and `CPGridTemplate` — **not** `CPSearchTemplate`.
- `CPSearchTemplate` cannot be pushed onto the navigation stack either.
- Pushable templates: `CPListTemplate`, `CPGridTemplate`, `CPNowPlayingTemplate`, `CPAlertTemplate`, `CPActionSheetTemplate`, `CPVoiceControlTemplate`.
- In-app search is unavailable; search is Siri-driven via `INSearchForMediaIntent`.

### Readiness gating

`CarPlaySceneDelegate` mirrors `serviceClient.isReadyForCommands` into a local `isReady: Bool`, fed by `KmpHelper.observeReadiness { ready in … }`. The first emission is synchronous (StateFlow re-emits the current value on subscribe), so by the time `setupTemplates()` runs `isReady` is populated.

Tap-time policy:

- **Browse grid entry** — gated at `pushBrowseGrid()`. A tap while `!isReady` calls `showOfflineAlert()` (a `CPAlertTemplate` with title "Not connected — try again when reconnected"). Without the gate, the grid template's fetcher closures spin indefinitely on a dead transport.
- **Browse → Category → Item dispatch** — gated in `handleItemSelection`. Drops offline taps with a visible alert instead of silently no-opping.
- **Recommendation rows** — gated per-tap inside `listImageRowHandler`. Same alert.

Connectivity-restore: the `false → true` edge in `handleReadinessChange` re-fires `loadRecommendations` for the Library root via the weakly held `libraryTemplate` / `libraryBrowseSection` references. Drilldown templates deeper in the stack don't need re-fetch logic because they re-fetch when re-entered.

Subscriptions are torn down before state cleanup in `didDisconnectInterfaceController` so callbacks can't race a nil `interfaceController`.

### Disconnected and empty-state affordances

`KmpHelper` fetchers return `List<…>?` where `nil = round-trip exceeded `FETCH_TIMEOUT_MS` (or otherwise failed)` and an empty list = "the server answered with nothing." Swift renders these distinctly via two helpers in `CarPlaySceneDelegate`:

- **`nil`** → `disconnectedRow()` returns a single non-tappable `CPListItem` with text "Disconnected — reconnecting…" and the `wifi.exclamationmark` SF Symbol. Used by the Library recommendations area, `pushCategoryTemplate`, and every drilldown push (`pushAlbumsForArtist` / `pushTracksForAlbum` / `pushTracksForPlaylist`, all routed through the shared `pushDrilldown` helper).
- **`[]`** → `emptyStateSection(text:)` returns a single non-tappable row with caller-supplied context-appropriate text:
  - Library: "No recommendations"
  - `pushCategoryTemplate`: "No \(title.lowercased())" (e.g. "No artists")
  - `pushDrilldown` callers pass an explicit `emptyText:` — "No tracks in this album", "No albums for \(artist.name)", "No tracks in this playlist". Empty drilldowns happen when an album's tracks aren't all in the local library (e.g. a Bandcamp-only reissue with mixed-provider tracks); without this row the user sees a blank screen and can't tell whether the request worked.

Both helpers live as `private func` on `CarPlaySceneDelegate`; the disconnected row is intentionally identical across all surfaces. `handleReadinessChange` recovers the Library root automatically; deeper templates self-heal on re-entry.

#### Recommendation-fetch race

`setupTemplates()` fires `loadRecommendations` synchronously at didConnect, even when the transport is mid-reconnect and `isReadyForCommands` is still false. That first call hangs until its 5s timeout. `handleReadinessChange` fires a *second* `loadRecommendations` as soon as readiness flips true, and that one typically completes well under the first one's timeout. The completions then race — and because the first one resolves last with a nil result, it would overwrite the real folder data the user already saw with the disconnected affordance.

`recommendationsFetchGen: Int` on the scene delegate guards against this. Each `loadRecommendations` call increments it, captures its own `myGen`, and bails in the completion handler if the gen has been bumped since. Dropped completions log `loadRecommendations gen=N superseded` so the race is visible in OSLog if it ever recurs.

### Initial Now Playing push

`setupTemplates()` arms a one-shot subscription via `KmpHelper.observeLocalPlayerPresence` rather than reading a snapshot. The subscription pushes `CPNowPlayingTemplate.shared` on top of the Library root the first time `mainDataSource.localPlayer?.queueInfo?.currentItem` is non-null, then cancels itself. The predicate checks for a populated current item, not just the player's existence — without that, an idle local player with no queue would push an empty Now Playing template.

Subscription is the right shape because `templateApplicationScene(_:didConnect:)` fires for every scene re-establishment (including engine-off → engine-on cycles), and the local-player value is cleared on the preceding backgrounded disconnect. A snapshot read at `didConnect` time always sees nothing; the right signal arrives a few seconds later when the data channel re-authenticates and the queue payload re-hydrates.

Top-template identity check: if the user has navigated past the Library root (e.g. opened Browse → Artists), the push is suppressed — pushing Now Playing on top of an active drilldown would be jarring. Identity comparison against the weakly held `libraryTemplate` is the test.

### Now Playing dict-write contract

The CarPlay Now Playing bar (and lock-screen / Control Center on phone) renders from `MPNowPlayingInfoCenter.default().nowPlayingInfo`. iOS interpolates the playback bar internally from `(elapsed, timestamp, rate)` on every `setNowPlayingInfo` call, so the right pattern is **one anchor write per server event** plus track/rate transitions — writing the dict at our 500 ms position-tick cadence fights the system's interpolator. Two pieces enforce this:

**Source flow** (`MainDataSource`, the `localPlayer.map { … }.distinctUntilChanged { … }.collect { … }` block): the snapshot is sourced **off `localPlayer` only**, not combined with `_queueInfos`. `localPlayer` re-emits on track change, play/pause, and server queue event — the events that actually move the iOS anchor. The internal `MainDataSource.NowPlayingSnapshot` sealed interface (`Active(title, artist, album, artworkUrl, duration, elapsedTime, isPlaying)` / `Cleared`) captures exactly the fields that would land in the dict, and `Companion.sameDictWriteWouldBe(a, b)` is the `distinctUntilChanged` key. Mid-pause `elapsed_time = null` events flow through as `null`; the iOS adapter's skip-on-nil semantics preserve the previous anchor.

`ELAPSED_ANCHOR_EPSILON_S = 2.0`: sub-second `elapsedTime` drift within this window is treated as the same anchor (iOS is already interpolating from the last anchor; a write within the window is an invisible no-op). Crossing the threshold — server-side seek, reconnect re-anchoring with a wildly different value — emits.

**iOS adapter** (`NowPlayingManager.applyMergedUpdate(... isNewTrack: Bool)`): merges into the existing dict.

- New-track detection keys on title + artist + **album** to mirror `contentIdentifier` (single vs. album cut, remaster vs. original are legitimately different items needing fresh artwork).
- `isNewTrack = true` → previous-track fields (`MPMediaItemPropertyTitle`, `Artist`, `AlbumTitle`, `Artwork`, `PlaybackDuration`, `MPNowPlayingInfoPropertyElapsedPlaybackTime`) are explicitly cleared from the dict before the merge. Without this, transitioning to a track with no artwork URL leaves the previous track's cover pinned via the same skip-on-nil rule.
- `isNewTrack = false` → nil-valued fields are skipped (preserving iOS's last-known values), non-nil fields overwrite. This is the right semantics for position-tick / pause-rate updates where upstream legitimately doesn't know elapsed.
- Stable `contentId` is always set so `mediaremoted` doesn't fire `PlaybackQueueInvalidation` per call.

Tests: `composeApp/src/commonTest/kotlin/io/music_assistant/client/data/NowPlayingSnapshotDedupTest.kt` pins the dedup boundaries (identity, per-field sensitivity, sub-second elapsed dedup, threshold-boundary emit/dedup, null↔value re-anchor, `Cleared` transitions).

### CarPlay player override (ephemeral selection)

Sitting in the car implies "play through the car." On `didConnect`, `CarPlaySceneDelegate` calls `KmpHelper.shared.selectLocalForCarPlay()`, which routes to `MainDataSource.setEphemeralPlayerSelection(settings.sendspinClientId.value)` — forcing the local Sendspin player as the active selection while CarPlay is connected.

The override is **ephemeral**. It does NOT write `SettingsRepository.lastSelectedPlayerId`. On `didDisconnect`, `clearCarPlayPlayerSelection()` clears `_ephemeralPlayerId` and the user's persisted phone-side choice (e.g. kitchen speaker for couch use) wins again. See `.claude/architecture.md` § "Derivable state: prefer pure resolvers over state-machine coroutines" for the resolution order.

### Browse icons

`CPGridTemplate` with SF Symbols, adaptive theming via `UIImageAsset`:
- Dark: background `#404378` (primaryContainer), icon tint `#C0C1FF` (primary)
- Light: background `#E0DEFF`, icon tint `#575992`
- Icons centered, scaled to 80% of available space.

### Artwork loading

`CarPlayImageLoader` singleton: `NSCache`-backed image cache, async URL loading, SF Symbol placeholders while loading, in-place updates on `CPListItem` once images arrive.

---

## Siri integration

The app conforms to three media-domain intents via a single class (`SiriIntentHandler`) routed through `AppDelegate.application(_:handlerFor:)`. The same class implements all three protocols because they share the matching/caching machinery.

| Intent | Phrase | Behavior |
|---|---|---|
| `INPlayMediaIntent` | "Hey Siri, play X in Music Assistant" | Resolve → search MA → best-match → `KmpHelper.playMediaItem` → donate. |
| `INUpdateMediaAffinityIntent` | "I love/like/dislike this song" | Resolve from prior donations or search → `KmpHelper.setFavorite`. Like ⇒ add, dislike ⇒ remove. MA has no negative signal. |
| `INSearchForMediaIntent` | "search for X in Music Assistant" | Resolve only — surface results, don't play. Follow-up "play that" routes through `INPlayMediaIntent`. |

**Voice transport commands bypass `SiriIntentHandler` entirely.** "Hey Siri, skip this," "next track," "pause," and the steering-wheel buttons all flow through `MPRemoteCommand` (`nextTrackCommand`, `pauseCommand`, etc.), dispatched by `mediaremoted` from `com.apple.AssistantServices`. Those land in `NowPlayingManager.setupRemoteCommands()` and route to `NativeAudioController`'s `RemoteCommandHandler`, never hitting any of the three intents above. Confirmed empirically: a "Hey Siri, skip to next track" during in-car testing produced a `mediaremoted` log line `Received command from <com.apple.assistant_service>: NextTrack` with no `INPlayMediaIntent` activity at all.

Practical consequence when triaging "Hey Siri did the wrong thing" reports: classify by *what* was said. Content phrases ("play X", "search for Y", "I love this") → `SiriIntentHandler`. Transport phrases ("next", "previous", "pause", "skip") → `NowPlayingManager` / `NativeAudioController`. The two paths share no code; diagnosing the wrong one wastes time.

**Diagnostic flow** when Siri claims the app doesn't support media:
```
sudo log collect --device-name <iPhone> --last 2m --output /tmp/x.logarchive
log show /tmp/x.logarchive --predicate 'process == "assistant_service"' --info \
    | grep "InstalledAppProvider#installedApps filtered for intent:INPlayMediaIntent"
```
Our bundle id should appear in the result list. If it doesn't, this key is missing or the `INPlayMediaIntent` capability in Xcode's Signing & Capabilities is misconfigured.

**`NSUserActivityTypes`** (separate from `INIntentsSupported`):
```xml
<array>
    <string>INPlayMediaIntent</string>
    <string>INUpdateMediaAffinityIntent</string>
    <string>INSearchForMediaIntent</string>
</array>
```
`INIntentsSupported` enables **handling** an intent. `NSUserActivityTypes` enables **donating** one. Without it, `INInteraction.donate()` fails with `IntentsErrorDomain Code=1901 — "Donating intent 'INPlayMediaIntent' is not supported by this app"`. Handling works fine even without it, so this is easy to miss.

### Resolution / matching strategy

Both phases of an intent (resolve, handle) flow through `bestMatch(in:for:query:)`. The strategy:

1. **Filter to Siri-mappable items** (drop `RecommendationFolder`).
2. **Type-filter by Siri's expressed `INMediaItemType`** if set; fall back to all mappable items if not (Siri leaves type=`.unknown` for non-Apple-Music apps, so the unfiltered fallback is the common case).
3. **Score by token overlap** against the union of `name` and `subtitle` tokens. `tokens()` lowercases, folds diacritics + width, and strips apostrophes/punctuation. Including `subtitle` (artist for tracks/albums) lets queries like "Pirate's Gospel by Alela Diane" lift the album over an unrelated artist named "Pirates".
4. **Pick highest score; tiebreak by MA's original ordering.** MA's relevance signal is the tiebreaker, not the primary sort.

`AppMediaItem` → `INMediaItemType` mapping (see `mapToINMediaItem`):

| AppMediaItem | INMediaItemType |
|---|---|
| `Track` | `.song` |
| `Album` | `.album` |
| `Artist` | `.artist` |
| `Playlist` | `.playlist` |
| `Audiobook` | `.audioBook` |
| `RadioStation` | `.radioStation` |
| `Podcast` | `.podcastShow` |
| `PodcastEpisode` | `.podcastEpisode` |
| `Genre` | `.musicStation` (no `.genre` exists; "play <genre>" semantically is a station) |
| `RecommendationFolder` | `nil` — filtered out everywhere |

### Disambiguation policy

**`INPlayMediaIntent.resolveMediaItems` never returns `.disambiguation`.** Always `.success(with: bestMatch)` or `.unsupported()`. Returning `.disambiguation` produces an infinite loop: Siri sends each user tap from the disambig list back as a fresh intent with `mediaItems` pre-filled, and any non-`.success` response restarts the cycle. The bestMatch is good enough in practice because of the scoring above.

**`INUpdateMediaAffinityIntent.resolveMediaItems` *does* return `.disambiguation`** (capped at 5 items). It's a one-shot mutation, not a cycle: Siri presents the list, the user taps, the next intent has pre-filled `mediaItems`, the early-return in resolve returns `.success`, done.

### `mediaSearch` extraction (PlayMedia)

`queryString(from:)` builds a search string from the intent's content, in this priority:

1. `intent.mediaSearch?.mediaName` — voice transcript. Concatenated with `artistName` when present (improves match accuracy for "play X by Y" phrasing).
2. `intent.mediaItems[0].title + artist` — falls back when Siri pre-resolved against its own catalog. The identifiers in those items belong to Siri/Apple Music, not MA, so we re-search MA by title/artist and return our items.
3. Returns nil — bail with `.unsupported`.

Empirical observations: for "Death Cab for Cutie", Siri puts the entire phrase in `mediaName` with `albumName`/`artistName` both nil and `mediaType=.unknown`. For "by <artist>" phrasing, `artistName` may or may not populate — verify per-phrase via the explicit `mediaSearch.*` log lines in `resolveMediaItems`.

The Affinity handler builds a richer query (mediaName + artistName + albumName + target.title + target.artist) and prefers `mediaSearch.mediaName` over the cache-hit shortcut, because Siri's disambig may have led the user to tap a wrong-type catalog candidate (e.g. tapping the artist when "I love this song" intended a track).

### Donations

Donations tell Siri "MA is a media destination." Without donations, Siri never lists the app as a candidate for "play X" prompts. They fire from:

- `CarPlayContentManager.playItem()` — every play started from the CarPlay browse grid.
- `SiriIntentHandler.handle(INPlayMediaIntent)` on success — reinforces the model after Siri-driven plays.

Each donation:
- Wraps an `INPlayMediaIntent` describing the played item.
- Uses identifier `play-<serverId>-<itemId>`. Server id (from MA's handshake, exposed as `KmpHelper.getServerId()`) namespaces the server-relative `itemId`. Same server + same item ⇒ same identifier ⇒ donations consolidate. Different servers don't collide.
- Bails with an error log if `getServerId()` is nil (this shouldn't happen — donations only fire after a successful play, which requires a connection).
- Caches the `AppMediaItem` in a class-level `NSCache` (countLimit 100) keyed by `itemId`. A follow-up Siri intent (affinity, "play that") finds it without re-searching.

In-app iOS playback (Compose UI) does **not** donate today — only CarPlay and Siri-initiated plays do. Adding in-app donation would require distinguishing user-initiated plays from queue auto-advance (auto-advance must not donate, or Siri's prediction model gets noise).

### Favorites

`KmpHelper.setFavorite(item, favorite)`:
- `favorite=true` → `addFavorite(uri)`. Falls back to `mediaUri` if `uri` is nil (e.g. Genre, which synthesizes a URI).
- `favorite=false` → `removeFavorite(itemId, mediaType)`. Server-side no-op if not currently favorited.

Returns `Boolean` synchronously: `true` if the request was dispatched, `false` if it couldn't be formed (only known case: add for an item with neither `uri` nor `mediaUri`). Network outcome is fire-and-forget. Swift's affinity handler propagates `false` as `INUpdateMediaAffinityIntentResponseCode.failure` so the user hears Siri's failure tone instead of a false "Done."

---

## Files

| File | Purpose |
|---|---|
| `iosApp/iosApp/CarPlay/CarPlaySceneDelegate.swift` | Scene delegate, template creation, navigation. |
| `iosApp/iosApp/CarPlay/CarPlayContentManager.swift` | Data fetching bridge, maps `AppMediaItem` → `CPListItem`, image loading, donates plays. |
| `iosApp/iosApp/CarPlay/SiriIntentHandler.swift` | All three media-domain intents (`INPlayMediaIntentHandling`, `INUpdateMediaAffinityIntentHandling`, `INSearchForMediaIntentHandling`). Static `NSCache<NSString, AppMediaItem>` (100 items). Exposes `static donatePlayed(_:)`. |
| `iosApp/iosApp/iOSApp.swift` | `AppDelegate` for CarPlay scene routing + Siri intent routing (`application(_:handlerFor:)`). Calls `bootstrapKmp()` from `iOSApp.init()` before any scene connects. Owns `KmpState.isReady`. |
| `iosApp/iosApp/NowPlayingManager.swift` | Control Center / lock screen / Now Playing artwork via `MPNowPlayingInfoCenter`. |
| `iosApp/iosApp/Info.plist` | Scene config + the SiriKit `INIntentsSupported` / `INSupportedMediaCategories` / `NSUserActivityTypes` keys. |
| `iosApp/iosApp/CarPlay.entitlements` | `com.apple.developer.carplay-audio`. |
| `composeApp/src/iosMain/.../KmpHelper.kt` | iOS-only KMP bridge: fetch, search, play, setFavorite, getServerId, getServerUrl. |
| `composeApp/src/iosMain/.../MainViewController.kt` | Hosts `bootstrapKmp()` (idempotent KMP/Koin init) and `MainViewController()` for the SwiftUI Compose bridge. |

## KmpHelper bridge methods

iOS-only Swift-callable API in `KmpHelper.kt`. Every fetcher is wrapped in `withTimeoutOrNull(FETCH_TIMEOUT_MS = 5_000)` and returns `List<…>?`. **`nil` means the round trip timed out**, distinct from an empty list. Swift uses this to render a "Disconnected — reconnecting…" affordance without indefinite spinners — see § "Disconnected affordance".

| Method | MA Request / behavior |
|---|---|
| `fetchArtists / Albums / Tracks / Playlists / Audiobooks / Podcasts / RadioStations` | `Request.<Type>.listLibrary()` → `List<AppMediaItem>?` |
| `fetchRecommendations` | `Request.Library.recommendations()` → `List<AppMediaItem>?` |
| `fetchRecommendationFolders` | Same, filtered to `AppMediaItem.RecommendationFolder` → `List<…>?` |
| `fetchAlbumsByArtist(artist)` | `Request.Artist.getAlbums(itemId, providerInstanceIdOrDomain = artist.provider, inLibraryOnly = false)`, filtered to `AppMediaItem.Album`. Used by the CarPlay Artist drilldown — `inLibraryOnly = false` so users get the full discography in the car. |
| `fetchTracksByAlbum(album)` | `Request.Album.getTracks(itemId, providerInstanceIdOrDomain = album.provider, inLibraryOnly = false)`, filtered to `AppMediaItem.Track`. |
| `fetchTracksByPlaylist(playlist)` | `Request.Playlist.getTracks(itemId, providerInstanceIdOrDomain = playlist.provider, forceRefresh = null)`, filtered to `AppMediaItem.Track`. |
| `search(query)` | 6 media types (artist/album/track/playlist/audiobook/radio), `limit=10`, `libraryOnly=false` |
| `playMediaItem(item)` | Selected player + `QueueOption.PLAY`. Selected player is sourced from `MainDataSource.selectedPlayerIndex`, which honors the ephemeral CarPlay override. |
| `setFavorite(item, favorite) -> Boolean` | `addFavorite(uri\|mediaUri)` or `removeFavorite(id, mediaType)`. False if no URI for add. |
| `getServerUrl() -> String?` | The connected server's base URL. |
| `getServerId() -> String?` | The connected server's stable UUID (from `ServerInfo.server_id` in the handshake). |
| `observeReadiness((Bool) -> Unit) -> Cancellable` | Subscribe to `serviceClient.isReadyForCommands`. Fires with the current value on subscribe. Swift must `cancel()` on disconnect. |
| `observeLocalPlayerPresence((Bool) -> Unit) -> Cancellable` | Subscribe to `mainDataSource.localPlayer?.queueInfo?.currentItem != null`, distinct-until-changed. Fires with the current value on subscribe. Used by the CarPlay one-shot initial-push subscription so Now Playing only opens when there's actually a track to display. |
| `selectLocalForCarPlay()` | Set the ephemeral player override to the local Sendspin client id. Does not persist. |
| `clearCarPlayPlayerSelection()` | Clear the ephemeral override; user's persisted `lastSelectedPlayerId` resumes via the resolver. |
| `onExternalConsumerActive() / onExternalConsumerInactive()` | CarPlay scene lifecycle hooks for the underlying transport. |

All completion handlers and subscription callbacks fire on `Dispatchers.Main` (= iOS main thread on Kotlin/Native), so direct UI updates from Swift closures are safe without an extra `DispatchQueue.main.async` hop.

### `Cancellable`

```kotlin
fun interface Cancellable { fun cancel() }
```

Returned by every `observe*` subscription. A Kotlin `fun interface` lowers to a plain closure-conforming type on the K/N side, so Swift can hold and `cancel()` from any thread without needing a coroutine context. CarPlay holds two: `readinessSubscription` and `initialPushSubscription`, both cancelled in `didDisconnectInterfaceController` (cancelled before tearing down state to avoid callbacks racing a nil `interfaceController`).

---

## Adding things

**A new browse category:**
1. Add `fetch<Foo>()` to `KmpHelper.kt` (iosMain). Wrap in `withTimeoutOrNull(FETCH_TIMEOUT_MS)` and return `List<AppMediaItem>?` — the `nil = timeout` contract is what powers the disconnected affordance in Swift.
2. Add the corresponding method to `CarPlayContentManager.swift`.
3. Add a button + handler in `CarPlaySceneDelegate.swift`'s grid (use `pushCategoryTemplate` for free disconnected/empty handling).

**A new drilldown:**
1. Add `fetch<Foo>By<Container>()` to `KmpHelper.kt` mirroring `fetchAlbumsByArtist` — `withTimeoutOrNull` wrapper, returns `List<AppMediaItem>?`, filtered to the expected subtype.
2. Add a `fetch<Foo>For<Container>` bridge in `CarPlayContentManager.swift` that maps the Kotlin items to `[CPListItem]?`.
3. Add a `push<Foo>For<Container>` helper in `CarPlaySceneDelegate.swift` that calls `pushDrilldown(title:emptyText:fetcher:)` with a context-appropriate `emptyText` (e.g. "No tracks in this album"). The `pushDrilldown` helper handles the loading-template push, tap-handler attachment, the empty-list affordance, and the nil-result disconnected affordance.
4. Wire it into `handleItemSelection`'s type switch.

**A new Siri intent:**
1. Add the protocol conformance to `SiriIntentHandler` (extension).
2. Implement at minimum `handle`; add `resolveMediaItems` and any `resolve<Param>` if the intent has parameters worth resolving.
3. Add the intent class name to `INIntentsSupported` and (if you'll donate) `NSUserActivityTypes` in `Info.plist`.
4. Update `application(_:handlerFor:)` in `iOSApp.swift` to return the handler for the new intent class.
5. If matching MA items, route through `bestMatch(in:for:query:)` for consistency with the existing handlers.

**A new `AppMediaItem` subtype** (added in commonMain): update `mapToINMediaItem` and `bestMatch`'s type-filter switch in `SiriIntentHandler.swift`. Both fail closed (return nil / fall through to all candidates) on unmapped types, but the prediction model gets cleaner if the new type is taught explicitly.

---

## Debugging

Log subsystem is the bundle id (`io.music-assistant.client`), category is `Siri`. To stream Siri logs from Console.app or `log show`:
```
log stream --predicate 'subsystem == "io.music-assistant.client" AND category == "Siri"'
```

Verbose entry-point logs in `PlayMedia.resolveMediaItems` and `Affinity.handle` dump every field of `mediaSearch` plus the raw intent — essential when "why did Siri pick that?" comes up. They're at `.info` level today; see the TODO about demoting once stable.

Common failure modes:
- "Sorry, Music Assistant hasn't added support for that with Siri" → `INSupportedMediaCategories` missing; run the `assistant_service` diagnostic flow above.
- `IntentsErrorDomain Code=1901` on donate → `NSUserActivityTypes` missing.
- Intent never reaches `application(_:handlerFor:)` → the app isn't in `assistant_service`'s `installedApps filtered for intent:...` list. Re-check Info.plist and the SiriKit capability in Signing & Capabilities (capability declares which media types we handle).
- `bestMatch` picks the wrong item → check the `bestMatch:` log line for the score; the query → token decomposition is in `tokens()`. Likely candidates: missing diacritic in MA's index, or the score is being diluted by extra query tokens.

### Hung-fetch diagnosis

CarPlay fetches and the underlying RPCs emit per-stage lifecycle markers so a stalled drilldown can be located by reading OSLog. Two correlated streams:

- `KmpHelper` (tag `KmpHelper`) wraps every fetcher in `launchFetch`, which logs four lines per fetch labelled by call site (`recommendations`, `albumsByArtist:<itemId>`, `search:<query>`, etc.):
  - `fetch[<label>] start`
  - `fetch[<label>] returned N items in Xms` *or* `fetch[<label>] timeout after Xms`
  - `fetch[<label>] delivered to Swift (Xms total)`
- `KtorServiceClient.sendRequest` logs four lines per RPC keyed by `messageId`:
  - `sendRequest[<msgId>] cmd=<command> start`
  - `sendRequest[<msgId>] cmd=<command> sent`
  - `sendRequest[<msgId>] cmd=<command> resumed in Xms` *or* `cancelled after Xms`
  - error variants: `transport=null at send time`, `send FAILED`

Co-read the two streams to identify the stalled rung. `fetch[…] start` with no matching `sendRequest[…] start` indicates a wedge before the request is issued; `sendRequest[…] sent` with no `resumed` before a `fetch[…] timeout` means the round-trip itself stalled and the caller's `withTimeoutOrNull` won. The `cancelled after` line on `sendRequest` confirms the orphaned-callback cleanup ran (`continuation.invokeOnCancellation` removes the rpcEngine registration).

---

## Status (2026-04-29)

| Path | State |
|---|---|
| CarPlay browse + play (simulator) | ✅ |
| CarPlay drilldown (Artist → Albums, Album → Tracks, Playlist → Tracks) | Builds; interactive walkthrough pending |
| CarPlay readiness gating + disconnected affordance | Builds; interactive walkthrough pending |
| CarPlay browse + play (in-car) | Untested |
| `INPlayMediaIntent` from "Hey Siri" on iPhone | ✅ verified for tracks, albums, artists |
| `INUpdateMediaAffinityIntent` ("I love this song") | ⚠️ Server-side favorite applies correctly. Siri's own NLG fails with `SiriAudioAffinityScorer Got unexpected parse` because Siri can't ground the spoken confirmation against an unknown item — renders "something went wrong" UI. **Blocked on Spotlight indexing.** |
| `INSearchForMediaIntent` | Untested |
| Siri-initiated play in CarPlay (steering wheel) | Untested |

Verified phrases: *"play Death Cab for Cutie in Music Assistant"*, *"play Pirate's Gospel by Alela Diane in Music Assistant"* (album resolved via similarity scoring over MA's first result, which was an unrelated artist).

---

## TODO

### Verification follow-ups
- [ ] Verify on a physical device with cold "Hey Siri" trigger. Run `codesign -d --entitlements - <path-to-.app>` after a device build and confirm `<key>com.apple.developer.siri</key><true/>` survived signing. The App ID's SiriKit capability is on (verified 2026-04-28); this just guards against profile drift.
- [ ] Test `INSearchForMediaIntent` end-to-end: "Hey Siri, search for X in Music Assistant". Should display matched items without auto-playing.
- [ ] CarPlay in-car testing: tap-to-play (donation path), steering-wheel Siri ("play X"), affinity if reachable from the wheel.
- [ ] Demote diagnostic logs once stable — the `String(describing: intent)` dump and per-field `mediaSearch.*` lines are essential for debugging but noisy in production. `.debug` level or remove once the integration has been used in the wild for a release.

### Known improvements ([Apple's "Improving Siri Media Interactions and App Selection"](https://developer.apple.com/documentation/sirikit/improving-siri-media-interactions-and-app-selection))

- [ ] **Tier 1: `INMediaUserContext.becomeCurrent()` at app launch.** Per Apple: *"When your app launches, create an INMediaUserContext, add the user's information, and make the context current. The system uses this information to optimize the user experience for App Selection."* Set `numberOfLibraryItems` from MA totals and `subscriptionStatus = .subscribed`. Hook into `iOSApp.init()` after `bootstrapKmp()`. ~5 lines. Plausibly relevant to the now-playing-client identification quirk we saw with `assistantd`. Quick win.

- [ ] **Tier 1: `AppIntentVocabulary.plist`.** Declares vocabulary unique to MA but relevant for all users (app name, "MA" abbreviation). Static plist; no code. Helps Siri ASR recognize app-specific terms.

- [ ] **Tier 2: Core Spotlight indexing of MA library items.** This is the **dispositive fix** for two issues:
  1. Siri's affinity disambig list never contains the actual MA tracks the user wants — Siri builds it from its own catalog plus our Spotlight contributions (currently empty).
  2. `SiriAudioAffinityScorer Got unexpected parse` — Siri's response NLG can't ground the spoken confirmation against unknown items.

  Implementation: a `SpotlightIndexer.swift` that subscribes to MA library updates and writes `CSSearchableItem` entries with `completeUntilFirstUserAuthentication` data protection level so Siri can read them when the app isn't running. `CSSearchableItemAttributeSet(contentType: .audio)` with `title`, `artist`, `album`, `genre`, `playCount`, `lastUsedDate`. Probably its own PR; medium-large given the sync surface.

- [ ] **Tier 3: `INVocabulary` for user-specific names.** Programmatically register playlist titles, frequently-played artists, etc., so Siri's ASR/NLU recognize names that are unique or have unusual spellings. Direct fix for misrecognitions like "Mortaja" we hit during testing. Should be done alongside Tier 2 since both feed Siri's catalog.

- [ ] **Tier 3: `.intentDefinition` file with `mediaContainer`-only PlayMedia.** Required to opt into personalized audio suggestions on Lock Screen, Control Center, and Home app. Declarative; no code. Lower priority.

### Other
- [ ] (Optional) Donate from the in-app iOS playback path. Today, donations only fire from CarPlay and Siri-initiated plays — a user picking a track in the iPhone Compose UI doesn't donate, so Siri only learns from CarPlay/Siri use. Adding an in-app donation requires a Swift-callable hook from the KMP playback layer to flag user-initiated plays vs. queue auto-advance (auto-advance must **not** donate, or the prediction model gets noise). Defer until we see whether predictions are sharp enough from CarPlay/Siri donations alone.
