package io.music_assistant.client.data.model.server

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/**
 * Server-side queue payload. Non-critical fields default to safe values so an
 * older/newer server omitting a field doesn't abort the whole
 * `List<ServerQueue>` decode — one missing field on one queue would otherwise
 * throw `MissingFieldException` and take down the whole queue-listing RPC.
 */
@Serializable
data class ServerQueue(
    @SerialName("queue_id") val queueId: String,
    // @SerialName("active") val active: Boolean,
    // @SerialName("display_name") val displayName: String,
    @SerialName("available") val available: Boolean = false,
    // @SerialName("items") val items: Int,
    @SerialName("shuffle_enabled") val shuffleEnabled: Boolean = false,
    @SerialName("repeat_mode") val repeatMode: RepeatMode = RepeatMode.OFF,
    // @SerialName("dont_stop_the_music_enabled") val dontStopTheMusicEnabled: Boolean,
    @SerialName("current_index") val currentIndex: Int? = null,
    // @SerialName("index_in_buffer") val indexInBuffer: Int? = null,
    @SerialName("elapsed_time") val elapsedTime: Double? = null,
    /**
     * Server-side wall clock (Unix seconds, fractional) when [elapsedTime] was last
     * recomputed. Always emitted on every queue payload (verified against MA schema
     * v30). Used as the staleness signal: a queue event whose
     * [elapsedTimeLastUpdated] is older than what we already have for the same
     * [queueId] is a server replay and is dropped before it can clobber fresher
     * client state. Defaulted to `0.0` only as a defensive fallback for the unlikely
     * case of a server omission — the comparison gate treats `0.0 < anything > 0`
     * as stale, which is the safe direction.
     */
    @SerialName("elapsed_time_last_updated") val elapsedTimeLastUpdated: Double = 0.0,
    // `state` (idle/playing/paused/buffering) is intentionally not exposed here
    // until our local `PlayerState` enum gains a `BUFFERING` case — kotlinx.serialization
    // would otherwise throw on every queue payload while the player is buffering.
    // Not on the critical path for the drive-feedback fixes; staleness gating uses
    // `elapsedTimeLastUpdated` only.
    // @SerialName("state") val state: PlayerState,
    @SerialName("current_item") val currentItem: ServerQueueItem? = null,
    // @SerialName("next_item") val nextItem: QueueItem? = null,
    // @SerialName("radio_source") val radioSource: List<String>,
    // @SerialName("flow_mode") val flowMode: Boolean,
    // @SerialName("resume_pos") val resumePos: Double?
)
