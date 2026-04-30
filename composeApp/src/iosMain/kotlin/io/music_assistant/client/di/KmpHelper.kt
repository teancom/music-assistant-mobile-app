package io.music_assistant.client.di

import co.touchlab.kermit.Logger
import io.music_assistant.client.api.Request
import io.music_assistant.client.api.ServiceClient
import io.music_assistant.client.auth.AuthenticationManager
import io.music_assistant.client.data.MainDataSource
import io.music_assistant.client.data.model.client.AppMediaItem
import io.music_assistant.client.data.model.client.AppMediaItem.Companion.toAppMediaItemList
import io.music_assistant.client.data.model.server.QueueOption
import io.music_assistant.client.data.model.server.ServerMediaItem
import io.music_assistant.client.settings.SettingsRepository
import io.music_assistant.client.utils.HasConnectionData
import io.music_assistant.client.utils.currentTimeMillis
import io.music_assistant.client.utils.resultAs
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import org.koin.core.component.KoinComponent
import org.koin.core.component.inject

private val log = Logger.withTag("KmpHelper")

/**
 * Swift-friendly cancellation handle for coroutine subscriptions exposed by
 * [KmpHelper]. Lowers to an Objective-C-bridgeable class with a single
 * `cancel()` method that Swift calls directly — there's no coroutine context
 * required at the call site, so it's safe to invoke from any thread the
 * subscriber happens to be on (CarPlay scene-delegate teardown, dealloc,
 * etc.). The implementation is a `fun interface` so a `{ job.cancel() }`
 * lambda is sufficient on the Kotlin side.
 */
fun interface Cancellable { fun cancel() }

/**
 * Maximum time we'll wait for a fetch round-trip before giving up and showing
 * a CarPlay "disconnected" affordance. 5 seconds is the same budget Apple's
 * own apps tend to allow before falling back to cached data, and longer than
 * 99% of healthy round trips on the local network. If the server is reachable
 * but slow, the user is better served by an "offline, retrying" indicator
 * than an indefinite "Loading…" spinner.
 */
private const val FETCH_TIMEOUT_MS = 5_000L

/**
 * KmpHelper - Bridge for accessing Koin dependencies from Swift
 */
object KmpHelper : KoinComponent {
    val mainDataSource: MainDataSource by inject()
    val serviceClient: ServiceClient by inject()
    val authManager: AuthenticationManager by inject()
    val settings: SettingsRepository by inject()

    // Provide a scope for Swift to launch coroutines if needed
    val mainScope = CoroutineScope(SupervisorJob() + Dispatchers.Main)

    fun getServerUrl(): String? {
        return serviceClient.serverBaseUrl.value
    }

    /**
     * The connected MA server's stable identifier (UUID-style, e.g.
     * "70e548..."). Available once the server has sent its handshake;
     * null while the connection is still being established.
     *
     * Stable across the server's lifetime regardless of how the client
     * reaches it (mDNS, IP, port forward, network change), which makes it
     * the right key for namespacing donations and other per-server state.
     */
    fun getServerId(): String? {
        return (serviceClient.sessionState.value as? HasConnectionData)
            ?.connectionData
            ?.serverInfo
            ?.serverId
    }

    // MARK: - External Consumer Lifecycle (CarPlay)

    fun onExternalConsumerActive() = serviceClient.onExternalConsumerActive()
    fun onExternalConsumerInactive() = serviceClient.onExternalConsumerInactive()

    // MARK: - Readiness observation

    /**
     * Subscribe to the underlying transport's command-readiness state. Fires
     * with the current value on subscribe and on every subsequent change.
     * Returns a [Cancellable] — Swift must call `cancel()` on disconnect to
     * avoid a leaked coroutine.
     *
     * "Ready" means the channel is open, authenticated, and able to round-trip
     * a command. False means in-flight reconnect, transport down, or auth lost.
     * CarPlay uses this to swap "Loading…" rows for a "Disconnected —
     * reconnecting…" affordance and to reject taps with a visible alert
     * instead of silently dropping the command.
     */
    fun observeReadiness(onChanged: (Boolean) -> Unit): Cancellable {
        val job = mainScope.launch {
            serviceClient.isReadyForCommands.collect { onChanged(it) }
        }
        return Cancellable { job.cancel() }
    }

    // MARK: - CarPlay player override

    /**
     * Force the local Sendspin player as the active player while CarPlay is
     * connected, regardless of the user's phone-side preference. Sitting in
     * the car implies "play through the car"; the local player is the route
     * to the car's speakers.
     *
     * The override is ephemeral — it does NOT write to
     * [SettingsRepository.lastSelectedPlayerId]. When the user exits CarPlay
     * and returns to the phone, their phone-side choice (e.g. kitchen
     * speaker for couch use) is intact.
     */
    fun selectLocalForCarPlay() {
        mainDataSource.setEphemeralPlayerSelection(settings.sendspinClientId.value)
    }

    /** Drop the CarPlay ephemeral override so the user's persisted choice resumes. */
    fun clearCarPlayPlayerSelection() {
        mainDataSource.setEphemeralPlayerSelection(null)
    }

    /**
     * Subscribe to "local player has a current track" transitions: fires
     * `true` when `mainDataSource.localPlayer` has a non-null
     * `queueInfo.currentItem`, `false` otherwise. Fires with the current
     * value on subscribe, then on every distinct change.
     *
     * The CarPlay scene uses this to decide whether to push
     * `CPNowPlayingTemplate` on top of the Library root — pushing it
     * without a current item leaves CarPlay rendering an empty Now
     * Playing surface.
     *
     * Subscription-based rather than synchronous because the local-player
     * value is cleared on backgrounded disconnects (see
     * [io.music_assistant.client.api.KtorServiceClient]'s disconnect path),
     * so a snapshot read at CarPlay `didConnect` time is unreliable. The
     * subscriber waits for the post-reconnect re-hydration instead.
     */
    fun observeLocalPlayerPresence(onChanged: (Boolean) -> Unit): Cancellable {
        val job = mainScope.launch {
            mainDataSource.localPlayer
                .map { it?.queueInfo?.currentItem != null }
                .distinctUntilChanged()
                .collect { onChanged(it) }
        }
        return Cancellable { job.cancel() }
    }

    // MARK: - Swift Helpers for Data Fetching
    //
    // Every fetcher returns its result as a nullable list. `null` means the
    // round trip exceeded [FETCH_TIMEOUT_MS] (or otherwise failed in a way
    // that left us with no data) — Swift renders a "Disconnected — retry
    // when reconnected" affordance on nil rather than an indefinite
    // "Loading…" spinner. An empty list means "the server answered with
    // nothing to show" (e.g. an empty library) and Swift renders an
    // empty-state, not a disconnected state.
    //
    // Each fetch logs four lifecycle markers — `start`, `returned`/`timeout`,
    // `delivered` — so a future log capture can pinpoint which rung of the
    // request ladder hung. Pair with the `sendRequest[<msgId>]` lines from
    // [io.music_assistant.client.api.KtorServiceClient]: an entry/exit
    // mismatch tells us whether the wedge was at the transport layer or at
    // the dispatcher delivering the completion back to Swift.

    /**
     * Standard fetch wrapper: dispatch on [mainScope], time out at
     * [FETCH_TIMEOUT_MS], stamp lifecycle log lines so we can locate hangs
     * in OSLog after the fact.
     *
     * All four markers log at `.w` (OSLog `.default`) on purpose. `.i` and
     * `.d` are stored only in memory and roll out of the ring buffer well
     * before a sysdiagnose / log archive is taken; `.default` is persisted
     * to disk and reliably appears in the archive even minutes after the
     * fact. Pair the lines emitted here with `sendRequest[<msgId>]` lines
     * to identify which rung of a hung fetch stalled.
     */
    private inline fun <T> launchFetch(
        label: String,
        crossinline completion: (List<T>?) -> Unit,
        crossinline fetch: suspend () -> List<T>,
    ) {
        val startMs = currentTimeMillis()
        log.w { "fetch[$label] start" }
        mainScope.launch {
            val items: List<T>? = withTimeoutOrNull(FETCH_TIMEOUT_MS) { fetch() }
            val elapsed = currentTimeMillis() - startMs
            if (items == null) {
                log.w { "fetch[$label] timeout after ${elapsed}ms" }
            } else {
                log.w { "fetch[$label] returned ${items.size} items in ${elapsed}ms" }
            }
            completion(items)
            log.w {
                "fetch[$label] delivered to Swift (${currentTimeMillis() - startMs}ms total)"
            }
        }
    }

    fun fetchRecommendations(completion: (List<AppMediaItem>?) -> Unit) {
        launchFetch("recommendations", completion) {
            serviceClient.sendRequest(Request.Library.recommendations())
                .resultAs<List<ServerMediaItem>>()
                ?.toAppMediaItemList()
                ?: emptyList()
        }
    }

    fun fetchRecommendationFolders(
        completion: (List<AppMediaItem.RecommendationFolder>?) -> Unit,
    ) {
        launchFetch("recommendationFolders", completion) {
            serviceClient.sendRequest(Request.Library.recommendations())
                .resultAs<List<ServerMediaItem>>()
                ?.toAppMediaItemList()
                ?.filterIsInstance<AppMediaItem.RecommendationFolder>()
                ?: emptyList()
        }
    }

    fun fetchPlaylists(completion: (List<AppMediaItem>?) -> Unit) {
        launchFetch("playlists", completion) {
            serviceClient.sendRequest(Request.Playlist.listLibrary())
                .resultAs<List<ServerMediaItem>>()
                ?.toAppMediaItemList()
                ?: emptyList()
        }
    }

    fun fetchAlbums(completion: (List<AppMediaItem>?) -> Unit) {
        launchFetch("albums", completion) {
            serviceClient.sendRequest(Request.Album.listLibrary())
                .resultAs<List<ServerMediaItem>>()
                ?.toAppMediaItemList()
                ?: emptyList()
        }
    }

    fun fetchArtists(completion: (List<AppMediaItem>?) -> Unit) {
        launchFetch("artists", completion) {
            serviceClient.sendRequest(Request.Artist.listLibrary())
                .resultAs<List<ServerMediaItem>>()
                ?.toAppMediaItemList()
                ?: emptyList()
        }
    }

    fun fetchAudiobooks(completion: (List<AppMediaItem>?) -> Unit) {
        launchFetch("audiobooks", completion) {
            serviceClient.sendRequest(Request.Audiobook.listLibrary())
                .resultAs<List<ServerMediaItem>>()
                ?.toAppMediaItemList()
                ?: emptyList()
        }
    }

    fun fetchTracks(completion: (List<AppMediaItem>?) -> Unit) {
        launchFetch("tracks", completion) {
            serviceClient.sendRequest(Request.Track.list())
                .resultAs<List<ServerMediaItem>>()
                ?.toAppMediaItemList()
                ?: emptyList()
        }
    }

    fun fetchPodcasts(completion: (List<AppMediaItem>?) -> Unit) {
        launchFetch("podcasts", completion) {
            serviceClient.sendRequest(Request.Podcast.listLibrary())
                .resultAs<List<ServerMediaItem>>()
                ?.toAppMediaItemList()
                ?: emptyList()
        }
    }

    fun fetchRadioStations(completion: (List<AppMediaItem>?) -> Unit) {
        launchFetch("radioStations", completion) {
            serviceClient.sendRequest(Request.RadioStation.listLibrary())
                .resultAs<List<ServerMediaItem>>()
                ?.toAppMediaItemList()
                ?: emptyList()
        }
    }

    fun search(query: String, completion: (List<AppMediaItem>?) -> Unit) {
        launchFetch("search:$query", completion) {
            val result = serviceClient.sendRequest(
                Request.Library.search(
                    query = query,
                    mediaTypes = listOf(
                        io.music_assistant.client.data.model.server.MediaType.ARTIST,
                        io.music_assistant.client.data.model.server.MediaType.ALBUM,
                        io.music_assistant.client.data.model.server.MediaType.TRACK,
                        io.music_assistant.client.data.model.server.MediaType.PLAYLIST,
                        io.music_assistant.client.data.model.server.MediaType.AUDIOBOOK,
                        io.music_assistant.client.data.model.server.MediaType.RADIO,
                    ),
                    limit = 10,
                    libraryOnly = false,
                ),
            )
            result.resultAs<io.music_assistant.client.data.model.server.SearchResult>()
                ?.toAppMediaItemList()
                ?: emptyList()
        }
    }

    // MARK: - Drilldown fetchers
    //
    // Used by CarPlay's type-aware item-tap dispatch: tap an Artist → push
    // album list; tap an Album → push track list; tap a Playlist → push
    // tracks. Like the library fetchers above, these return `null` when the
    // round trip times out so Swift can render a disconnected affordance
    // instead of an indefinite loading spinner.

    /**
     * Fetch the albums for an artist, filtered to only the [AppMediaItem.Album]
     * subclass. Uses the artist's `provider` field as
     * `providerInstanceIdOrDomain`, matching `ItemDetailsViewModel`'s pattern.
     * `inLibraryOnly = false` so users get the full discography in the car,
     * not only what they've already favorited on the phone.
     */
    fun fetchAlbumsByArtist(
        artist: AppMediaItem.Artist,
        completion: (List<AppMediaItem>?) -> Unit,
    ) {
        launchFetch("albumsByArtist:${artist.itemId}", completion) {
            serviceClient.sendRequest(
                Request.Artist.getAlbums(
                    itemId = artist.itemId,
                    providerInstanceIdOrDomain = artist.provider,
                    inLibraryOnly = false,
                ),
            ).resultAs<List<ServerMediaItem>>()
                ?.toAppMediaItemList()
                ?.filterIsInstance<AppMediaItem.Album>()
                ?: emptyList()
        }
    }

    /** Fetch tracks on an album. See [fetchAlbumsByArtist] for shape rationale. */
    fun fetchTracksByAlbum(
        album: AppMediaItem.Album,
        completion: (List<AppMediaItem>?) -> Unit,
    ) {
        launchFetch("tracksByAlbum:${album.itemId}", completion) {
            serviceClient.sendRequest(
                Request.Album.getTracks(
                    itemId = album.itemId,
                    providerInstanceIdOrDomain = album.provider,
                    inLibraryOnly = false,
                ),
            ).resultAs<List<ServerMediaItem>>()
                ?.toAppMediaItemList()
                ?.filterIsInstance<AppMediaItem.Track>()
                ?: emptyList()
        }
    }

    /** Fetch tracks in a playlist. */
    fun fetchTracksByPlaylist(
        playlist: AppMediaItem.Playlist,
        completion: (List<AppMediaItem>?) -> Unit,
    ) {
        launchFetch("tracksByPlaylist:${playlist.itemId}", completion) {
            serviceClient.sendRequest(
                Request.Playlist.getTracks(
                    itemId = playlist.itemId,
                    providerInstanceIdOrDomain = playlist.provider,
                    forceRefresh = null,
                ),
            ).resultAs<List<ServerMediaItem>>()
                ?.toAppMediaItemList()
                ?.filterIsInstance<AppMediaItem.Track>()
                ?: emptyList()
        }
    }

    // MARK: - Playback

    fun playMediaItem(item: AppMediaItem) {
        // Use selected player from MainDataSource
        val playerId = mainDataSource.selectedPlayerIndex.value?.let { index ->
             (mainDataSource.playersData.value as? io.music_assistant.client.ui.compose.common.DataState.Data)?.data?.get(index)?.playerId
        } ?: return

        playItem(item, playerId, QueueOption.PLAY)
    }

    private fun playItem(item: AppMediaItem, queueOrPlayerId: String, option: QueueOption) {
        item.mediaUri?.let { mediaUri ->
            mainScope.launch {
                serviceClient.sendRequest(
                    Request.Library.play(
                        media = listOf(mediaUri),
                        queueOrPlayerId = queueOrPlayerId,
                        option = option,
                        radioMode = false,
                    ),
                )
            }
        }
    }

    // MARK: - Library Actions (Siri)

    /**
     * Set the favorite flag on an [AppMediaItem]. Drives `INMediaAffinityIntent`
     * mapping from Swift: `like` ⇒ `favorite = true`, `dislike` ⇒ `favorite = false`.
     * MA only tracks favorites as a boolean — dislike removes an existing favorite
     * but cannot record an explicit "do not play this" signal. Adding requires a
     * URI; removal works by id+mediaType.
     *
     * Returns `true` synchronously when the request was dispatched, `false` when
     * we couldn't form a valid request (the only known failure mode today: an
     * add for an item with no URI). Network outcome is fire-and-forget — Swift
     * uses the synchronous return to avoid lying to Siri about success.
     */
    fun setFavorite(item: AppMediaItem, favorite: Boolean): Boolean {
        if (favorite) {
            // Prefer plain `uri`; fall back to `mediaUri`. The base class uses
            // `uri` directly; subclasses like Genre override `mediaUri` to
            // synthesize one when the server didn't supply it.
            val uri = item.uri ?: item.mediaUri ?: return false
            mainScope.launch {
                serviceClient.sendRequest(Request.Library.addFavorite(uri))
            }
        } else {
            mainScope.launch {
                serviceClient.sendRequest(
                    Request.Library.removeFavorite(item.itemId, item.mediaType),
                )
            }
        }
        return true
    }
}
