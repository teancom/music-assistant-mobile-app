package io.music_assistant.client.data.model.client

import io.music_assistant.client.data.model.client.QueueTrack.Companion.toQueueTrack
import io.music_assistant.client.data.model.server.RepeatMode
import io.music_assistant.client.data.model.server.ServerQueue

data class QueueInfo(
    val id: String,
    val available: Boolean,
    val shuffleEnabled: Boolean,
    val repeatMode: RepeatMode?,
    val elapsedTime: Double?,
    /**
     * Server wall clock (Unix seconds, fractional) when [elapsedTime] was last
     * recomputed. Used as the monotonic staleness signal — a queue event with an
     * older value than the one currently stored for this [id] is a server replay
     * and is dropped. Optimistic UI writes bump this to client wall clock so a
     * subsequent stale server event can't clobber the optimistic state.
     */
    val elapsedTimeLastUpdated: Double,
    /**
     * Index into the queue's items list of the currently-playing item. Not used
     * by the staleness gate; carried through for downstream UI consumers that
     * want to highlight the current row.
     */
    val currentIndex: Int?,
    val currentItem: QueueTrack?,
) {
    companion object Companion {
        fun ServerQueue.toQueue() = QueueInfo(
            id = queueId,
            available = available,
            shuffleEnabled = shuffleEnabled,
            repeatMode = repeatMode,
            elapsedTime = elapsedTime,
            elapsedTimeLastUpdated = elapsedTimeLastUpdated,
            currentIndex = currentIndex,
            currentItem = currentItem?.toQueueTrack(),
        )

        /**
         * Returns true when [incoming] is a server replay that should be dropped
         * before it can clobber [existing] state. The comparison is per-queue
         * (different ids never compare) and on `elapsedTimeLastUpdated` only —
         * `elapsedTime` is legitimately null mid-pause-transition, whereas the
         * "last updated" stamp is always non-null and monotonic on a single
         * transport session.
         *
         * Returns false when there is no existing state for this queue (every
         * first event is fresh), when ids differ (unrelated queues), or when
         * the incoming timestamp is at least as recent as existing.
         */
        fun isStaleReplay(incoming: QueueInfo, existing: QueueInfo?): Boolean =
            existing != null &&
                existing.id == incoming.id &&
                incoming.elapsedTimeLastUpdated < existing.elapsedTimeLastUpdated
    }
}
