import Foundation
import CarPlay
import ComposeApp
import os.log

/// `.default` is the lowest OSLog level reliably persisted to disk across
/// `log archive` / sysdiagnose captures — `.info` and `.debug` are stored in
/// memory only and roll out of the ring buffer well before the user grabs a
/// log archive after a CarPlay session. Keep these at `.default` for the same
/// reason `KmpHelper` and `KtorServiceClient` log at `log.w` (Kermit Warn →
/// OSLog `.default`): so the diagnostic ladder survives the round trip from
/// car to laptop.
private let cpLog = OSLog(subsystem: "io.music-assistant.client", category: "CarPlay")

class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {

    var interfaceController: CPInterfaceController?

    // MARK: - Readiness state
    //
    // `isReady` mirrors `serviceClient.isReadyForCommands` so synchronous
    // tap-time checks don't have to await the StateFlow. Updated by the
    // `readinessSubscription` callback on the main thread (Kotlin's
    // `mainScope` uses `Dispatchers.Main`).
    private var isReady: Bool = false
    private var readinessSubscription: Cancellable?

    // Weakly held so we can re-fire the homepage fetch on a connectivity
    // restore without retaining the template after CarPlay disconnects.
    private weak var libraryTemplate: CPListTemplate?
    private weak var libraryBrowseSection: CPListSection?

    // One-shot subscription that pushes Now Playing the first time
    // local-player state becomes non-null after `setupTemplates()` runs.
    // Cancelled either on first push or on disconnect.
    private var initialPushSubscription: Cancellable?

    /// Monotonic id for in-flight Library recommendation fetches.
    ///
    /// `setupTemplates()` fires `loadRecommendations` synchronously at didConnect
    /// even when `isReadyForCommands` is still false; on a transport bounce that
    /// fetch hangs until its 5s timeout. Meanwhile `handleReadinessChange`
    /// fires a *second* `loadRecommendations` as soon as readiness flips true,
    /// and that call typically completes well before the first one's timeout
    /// expires. The two completions then race — and because the first one
    /// resolves last with a nil result, it overwrites the real folder data
    /// the user already saw with a "Disconnected — reconnecting…" affordance.
    /// This counter lets each call capture its generation and bail in the
    /// completion if a newer call has been started in the meantime.
    private var recommendationsFetchGen: Int = 0

    // MARK: - CPTemplateApplicationSceneDelegate

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        os_log("CP: didConnect", log: cpLog, type: .default)
        KmpHelper.shared.onExternalConsumerActive()
        // While CarPlay is connected, force the local sendspin player as the
        // ephemeral selection. Doesn't persist — phone-side player choice
        // resumes on disconnect. See `KmpHelper.selectLocalForCarPlay`.
        KmpHelper.shared.selectLocalForCarPlay()
        // Subscribe to readiness before `setupTemplates` runs so `isReady` is
        // populated by the time the user can tap anything. The first fire is
        // synchronous (StateFlow re-emits the current value on subscribe).
        // Kotlin lambda parameters of type `(Boolean) -> Unit` expose as
        // `KotlinBoolean` to Swift (a boxed reference because the underlying
        // `Function1<Boolean, Unit>` type is generic over reference types).
        // Unbox at the boundary so downstream code keeps using `Bool`.
        readinessSubscription = KmpHelper.shared.observeReadiness { [weak self] ready in
            self?.handleReadinessChange(ready.boolValue)
        }
        setupTemplates()
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        // Cancel subscriptions before tearing down state to avoid the
        // callbacks racing with a nil interfaceController.
        readinessSubscription?.cancel()
        readinessSubscription = nil
        initialPushSubscription?.cancel()
        initialPushSubscription = nil
        libraryTemplate = nil
        libraryBrowseSection = nil
        self.interfaceController = nil
        KmpHelper.shared.onExternalConsumerInactive()
        // Clear the ephemeral CarPlay player override so the user's persisted
        // phone-side choice wins again.
        KmpHelper.shared.clearCarPlayPlayerSelection()
        os_log("CP: didDisconnect", log: cpLog, type: .default)
    }

    // MARK: - Readiness handling

    /// Called from the Kotlin readiness subscription. The closure already runs
    /// on `Dispatchers.Main` (UIKit main thread on iOS), so direct UI updates
    /// are safe — no `DispatchQueue.main.async` hop needed. We still defend
    /// against being called after a teardown by checking `interfaceController`.
    private func handleReadinessChange(_ ready: Bool) {
        let wasReady = isReady
        isReady = ready
        os_log("CP: handleReadinessChange wasReady=%{public}@ ready=%{public}@",
               log: cpLog, type: .default,
               String(wasReady), String(ready))
        guard interfaceController != nil else {
            os_log("CP: handleReadinessChange ignored — no interfaceController",
                   log: cpLog, type: .default)
            return
        }

        if !wasReady && ready {
            // false → true: re-fire the homepage recommendations fetch in
            // case it ran during the dead period and got an empty/timeout
            // result. Drilldown templates are deeper in the stack and
            // re-fetch when re-entered, so we only need to refresh the
            // top-level Library here.
            refreshLibraryOnReconnect()
        }
    }

    private func refreshLibraryOnReconnect() {
        guard
            let template = libraryTemplate,
            let browseSection = libraryBrowseSection
        else {
            os_log("CP: refreshLibraryOnReconnect skipped — template/section nil",
                   log: cpLog, type: .default)
            return
        }
        os_log("CP: refreshLibraryOnReconnect firing loadRecommendations",
               log: cpLog, type: .default)
        loadRecommendations(for: template, browseSection: browseSection)
    }

    /// Presents a transient alert when the user taps a button while the
    /// transport is down. Without this, taps silently no-op and the user
    /// thinks the app is frozen. Auto-dismisses on OK.
    private func showOfflineAlert() {
        let alert = CPAlertTemplate(
            titleVariants: ["Not connected — try again when reconnected"],
            actions: [
                CPAlertAction(title: "OK", style: .default) { [weak self] _ in
                    self?.interfaceController?.dismissTemplate(animated: true, completion: nil)
                }
            ]
        )
        interfaceController?.presentTemplate(alert, animated: true, completion: nil)
    }

    /// Pushes the Library root immediately, then arms a one-shot subscription
    /// that adds CPNowPlayingTemplate on top the first time the local
    /// player has a track — provided the user hasn't navigated away from
    /// the Library root in the meantime.
    ///
    /// Subscription-based because `templateApplicationScene(_:didConnect:)`
    /// fires for every scene re-establishment (including the engine-off →
    /// engine-on cycle), and the local player state is cleared on the
    /// preceding backgrounded disconnect. A synchronous "do we have a
    /// track?" read at `didConnect` time always sees nothing; the right
    /// signal arrives a few seconds later when WebRTC re-authenticates and
    /// the queue payload re-hydrates.
    private func setupTemplates() {
        let libraryTemplate = createLibraryTemplate()
        interfaceController?.setRootTemplate(libraryTemplate, animated: true) { [weak self] _, _ in
            self?.subscribeToLocalPlayerForInitialPush()
        }
    }

    private func subscribeToLocalPlayerForInitialPush() {
        // Local capture so we can cancel from inside the closure on first
        // qualifying emission — `initialPushSubscription` reassignment
        // happens before the closure can self-cancel cleanly otherwise.
        var hasPushed = false
        initialPushSubscription = KmpHelper.shared.observeLocalPlayerPresence { [weak self] present in
            guard let self = self, !hasPushed, present.boolValue else { return }
            // Top-template identity check: if the user has navigated past the
            // Library root (e.g. opened Browse → Artists), they're already
            // engaged; pushing Now Playing on top of their drilldown would
            // be jarring. Identity comparison is safe because we hold a weak
            // reference to the same template instance set as root.
            if self.interfaceController?.topTemplate === self.libraryTemplate {
                self.interfaceController?.pushTemplate(
                    CPNowPlayingTemplate.shared,
                    animated: false,
                    completion: nil
                )
            }
            hasPushed = true
            self.initialPushSubscription?.cancel()
            self.initialPushSubscription = nil
        }
    }

    // MARK: - UI Construction

    // Match Material Design icons from HomeScreen.kt LibraryRow
    private static let categoryIcons: [(name: String, symbol: String)] = [
        ("Artists", "mic.fill"),                          // Icons.Default.Mic
        ("Albums", "opticaldisc.fill"),                   // Icons.Default.Album
        ("Tracks", "music.note"),                         // Icons.Default.MusicNote
        ("Playlists", "list.bullet.rectangle.fill"),      // Icons.AutoMirrored.Filled.FeaturedPlayList
        ("Audiobooks", "book.fill"),                      // Icons.AutoMirrored.Filled.MenuBook
        ("Podcasts", "antenna.radiowaves.left.and.right"), // Icons.Default.Podcasts
        ("Radio", "radio.fill"),                          // Icons.Default.Radio
    ]

    // App theme colors from Color.kt, adaptive for light/dark mode
    // Light: primaryContainer ≈ #E0DEFF, primary = #575992
    // Dark:  primaryContainer ≈ #404378, primary = #C0C1FF
    private static let cardBackground = UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0x40/255.0, green: 0x43/255.0, blue: 0x78/255.0, alpha: 1.0)
            : UIColor(red: 0xE0/255.0, green: 0xDE/255.0, blue: 0xFF/255.0, alpha: 1.0)
    }
    private static let iconTint = UIColor { trait in
        trait.userInterfaceStyle == .dark
            ? UIColor(red: 0xC0/255.0, green: 0xC1/255.0, blue: 0xFF/255.0, alpha: 1.0)
            : UIColor(red: 0x57/255.0, green: 0x59/255.0, blue: 0x92/255.0, alpha: 1.0)
    }

    private static func renderCategoryImage(symbol symbolName: String, size: CGSize, traits: UITraitCollection) -> UIImage {
        let tintColor = iconTint.resolvedColor(with: traits)
        let symbol = UIImage(systemName: symbolName)!
        
        // Use scale: 0 to automatically match the screen scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 0 // Use screen scale
        format.opaque = false
        
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            // No background - transparent
            // Make the symbol much larger - use 80% of the available space
            let symbolConfig = UIImage.SymbolConfiguration(pointSize: size.height * 0.80, weight: .semibold)
            let configured = symbol.withConfiguration(symbolConfig)
                .withTintColor(tintColor, renderingMode: .alwaysOriginal)
            let symbolSize = configured.size
            let origin = CGPoint(
                x: (size.width - symbolSize.width) / 2,
                y: (size.height - symbolSize.height) / 2
            )
            configured.draw(at: origin)
        }
    }

    /// Creates a dynamic UIImage that re-renders for light/dark mode automatically
    private static func dynamicCategoryImage(symbol: String, size: CGSize) -> UIImage {
        let light = renderCategoryImage(symbol: symbol, size: size,
            traits: UITraitCollection(userInterfaceStyle: .light))
        let dark = renderCategoryImage(symbol: symbol, size: size,
            traits: UITraitCollection(userInterfaceStyle: .dark))

        let asset = UIImageAsset()
        asset.register(light, with: UITraitCollection(userInterfaceStyle: .light))
        asset.register(dark, with: UITraitCollection(userInterfaceStyle: .dark))
        return asset.image(with: UITraitCollection.current)
    }

    private func createLibraryTemplate() -> CPListTemplate {
        // "Browse" item pushes a CPGridTemplate with all categories
        let browseIcon = Self.dynamicCategoryImage(symbol: "square.grid.2x2.fill", size: CPListItem.maximumImageSize)
        let browseItem = CPListItem(text: "Browse", detailText: "Artists, Albums, Tracks & more", image: browseIcon)
        browseItem.handler = { [weak self] _, completion in
            self?.pushBrowseGrid()
            completion()
        }

        let browseSection = CPListSection(
            items: [browseItem],
            header: nil,
            sectionIndexTitle: nil
        )

        // Section 2+: Recommendation folders (starts with loading placeholder)
        let loadingItem = CPListItem(text: "Loading...", detailText: nil)
        let loadingSection = CPListSection(
            items: [loadingItem],
            header: nil,
            sectionIndexTitle: nil
        )

        let libraryList = CPListTemplate(title: "Library", sections: [browseSection, loadingSection])

        // Track these weakly so a connectivity-restore transition can
        // re-fire the recommendations fetch without walking the template
        // stack at restore time.
        self.libraryTemplate = libraryList
        self.libraryBrowseSection = browseSection

        // Async load recommendation folders
        loadRecommendations(for: libraryList, browseSection: browseSection)

        return libraryList
    }

    // MARK: - Data Loading Helpers

    private func loadRecommendations(for template: CPListTemplate, browseSection: CPListSection) {
        recommendationsFetchGen += 1
        let myGen = recommendationsFetchGen
        os_log("CP: loadRecommendations gen=%{public}d", log: cpLog, type: .default, myGen)
        CarPlayContentManager.shared.fetchRecommendationFolders { [weak self] (folders: [AppMediaItem.RecommendationFolder]?) in
            guard let self = self else { return }
            // Drop completions from superseded calls so a slow first attempt
            // (fired before auth at didConnect) can't overwrite a faster
            // second attempt (fired by `refreshLibraryOnReconnect` once
            // readiness flipped). Without this, the user sees the real
            // folder list flash up briefly and then get clobbered by the
            // earlier call's "Disconnected" affordance when its 5s timeout
            // finally expires.
            guard myGen == self.recommendationsFetchGen else {
                os_log("CP: loadRecommendations gen=%{public}d superseded, dropping result",
                       log: cpLog, type: .default, myGen)
                return
            }

            // nil means the fetch timed out (transport down or unhealthy).
            // Show a disconnected affordance — `handleReadinessChange`
            // re-fires this method when readiness flips back to true, so the
            // user recovers automatically without having to back out and
            // re-enter.
            guard let folders = folders else {
                template.updateSections([
                    browseSection,
                    CPListSection(items: [self.disconnectedRow()], header: nil, sectionIndexTitle: nil),
                ])
                return
            }

            if folders.isEmpty {
                template.updateSections([
                    browseSection,
                    self.emptyStateSection(text: "No recommendations"),
                ])
                return
            }

            let serverUrl = KmpHelper.shared.getServerUrl()
            let imageSize = CPListImageRowItem.maximumImageSize
            let maxImages = 8

            // Placeholder image
            let placeholder: UIImage = {
                let renderer = UIGraphicsImageRenderer(size: imageSize)
                return renderer.image { ctx in
                    UIColor.secondarySystemBackground.setFill()
                    ctx.fill(CGRect(origin: .zero, size: imageSize))
                    if let symbol = UIImage(systemName: "music.note") {
                        let config = UIImage.SymbolConfiguration(pointSize: imageSize.height * 0.35, weight: .medium)
                        let tinted = symbol.withConfiguration(config)
                            .withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal)
                        let s = tinted.size
                        tinted.draw(at: CGPoint(x: (imageSize.width - s.width) / 2, y: (imageSize.height - s.height) / 2))
                    }
                }
            }()

            // Build one CPListImageRowItem per folder
            var sections: [CPListSection] = [browseSection]

            for folder in folders {
                let folderItems = (folder.items ?? []).filter { $0.uri != nil }
                guard !folderItems.isEmpty else { continue }

                let displayItems = Array(folderItems.prefix(maxImages))
                var images = Array(repeating: placeholder, count: displayItems.count)

                let row = CPListImageRowItem(text: folder.title, images: images)
                row.listImageRowHandler = { [weak self] _, index, completion in
                    guard let self = self else { completion(); return }
                    // Surface a visible alert instead of silently dropping
                    // the tap when the transport is down. Recommendation
                    // rows intentionally retain "tap to play" for every
                    // type — we only gate on connectivity, not on item
                    // type. (See `handleItemSelection` for the type-aware
                    // gating that applies on the Browse → Category path.)
                    guard self.isReady else {
                        self.showOfflineAlert()
                        completion()
                        return
                    }
                    if index < displayItems.count {
                        CarPlayContentManager.shared.playItem(displayItems[index])
                        self.interfaceController?.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
                    }
                    completion()
                }

                let section = CPListSection(items: [row], header: nil, sectionIndexTitle: nil)
                sections.append(section)

                // Load artwork asynchronously
                for (i, item) in displayItems.enumerated() {
                    guard let imageUrl = item.imageInfo?.url(serverUrl: serverUrl) else { continue }
                    CarPlayImageLoader.shared.loadImage(from: imageUrl) { image in
                        guard let image = image else { return }
                        images[i] = image
                        row.update(images)
                    }
                }
            }

            template.updateSections(sections)
        }
    }

    // MARK: - Navigation Helpers

    private func pushBrowseGrid() {
        // Gate at entry. The grid template fires fetchers on construction
        // (via `pushCategoryTemplate.fetcher`) which would otherwise spin
        // indefinitely on a dead transport.
        guard isReady else { showOfflineAlert(); return }
        let imageSize = CGSize(width: 100, height: 100)
        let manager = CarPlayContentManager.shared
        let categories: [(title: String, fetcher: (@escaping ([CPListItem]?) -> Void) -> Void)] = [
            ("Artists",    manager.fetchArtists),
            ("Albums",     manager.fetchAlbums),
            ("Tracks",     manager.fetchTracks),
            ("Playlists",  manager.fetchPlaylists),
            ("Audiobooks", manager.fetchAudiobooks),
            ("Podcasts",   manager.fetchPodcasts),
            ("Radio",      manager.fetchRadioStations),
        ]
        let buttons = zip(Self.categoryIcons, categories).map { icon, category -> CPGridButton in
            let image = Self.dynamicCategoryImage(symbol: icon.symbol, size: imageSize)
            return CPGridButton(titleVariants: [icon.name], image: image) { [weak self] _ in
                self?.pushCategoryTemplate(title: category.title, fetcher: category.fetcher)
            }
        }
        let gridTemplate = CPGridTemplate(title: "Browse", gridButtons: buttons)
        self.interfaceController?.pushTemplate(gridTemplate, animated: true, completion: nil)
    }

    /// Fires the fetcher then either populates the template with the result
    /// rows or, on a nil (timeout) response, swaps in a "Disconnected —
    /// reconnecting…" affordance. The shape mirrors [pushDrilldown] but
    /// targets the simpler "list of CPListItem" fetchers used for Browse →
    /// Category.
    private func pushCategoryTemplate(
        title: String,
        fetcher: (@escaping ([CPListItem]?) -> Void) -> Void
    ) {
        let template = CPListTemplate(title: title, sections: [])
        let loadingItem = CPListItem(text: "Loading...", detailText: nil)
        template.updateSections([CPListSection(items: [loadingItem])])

        self.interfaceController?.pushTemplate(template, animated: true, completion: nil)

        fetcher { [weak self] items in
            guard let self = self else { return }
            if let items = items {
                if items.isEmpty {
                    template.updateSections([emptyStateSection(text: "No \(title.lowercased())")])
                } else {
                    self.attachHandlers(to: items)
                    template.updateSections([CPListSection(items: items)])
                }
            } else {
                template.updateSections([CPListSection(items: [disconnectedRow()])])
            }
        }
    }

    // MARK: - Item Selection

    private func attachHandlers(to items: [CPListItem]) {
        for item in items {
            item.handler = { [weak self] listItem, completion in
                self?.handleItemSelection(listItem)
                completion()
            }
        }
    }

    /// Type-aware dispatch.
    ///
    /// Container items (Artist, Album, Playlist) drill in to the contained
    /// items. Leaf items (Track, RadioStation, Podcast, Audiobook,
    /// PodcastEpisode) play and push Now Playing.
    ///
    /// This only governs the explicit Browse → Category → Item path. The
    /// recommendation row in `loadRecommendations` deliberately retains
    /// "tap to play" for every item type — recommendations are a curated
    /// "play this now" carousel, not a drilldown surface.
    private func handleItemSelection(_ item: CPSelectableListItem) {
        // Drop offline taps with a visible alert. Without this, tapping a
        // track on a dead transport silently no-ops and the user thinks
        // CarPlay is frozen.
        guard isReady else { showOfflineAlert(); return }
        guard
            let cpListItem = item as? CPListItem,
            let mediaItem = cpListItem.userInfo as? AppMediaItem
        else { return }

        if let artist = mediaItem as? AppMediaItem.Artist {
            pushAlbumsForArtist(artist)
        } else if let album = mediaItem as? AppMediaItem.Album {
            pushTracksForAlbum(album)
        } else if let playlist = mediaItem as? AppMediaItem.Playlist {
            pushTracksForPlaylist(playlist)
        } else {
            // Track / RadioStation / Podcast / Audiobook / PodcastEpisode —
            // leaf-level items play immediately.
            CarPlayContentManager.shared.playItem(mediaItem)
            playAndShowNowPlaying()
        }
    }

    /// Replaces a deep drilldown stack with `[Library, NowPlaying]` before
    /// presenting Now Playing.
    ///
    /// CarPlay caps the template stack at 5 entries (root included). Browse →
    /// Category → Artist → AlbumsByArtist → TracksByAlbum already fills 5; a
    /// naive `pushTemplate(CPNowPlayingTemplate.shared)` from the leaf
    /// throws `NSGenericException("Application exceeded the hierarchy depth
    /// limit")` and crashes the app. The same depth crash is reproducible on
    /// a fresh install — it's a hard CarPlay invariant, not an app-state bug.
    ///
    /// Apple Music / Spotify / YouTube Music all collapse the stack on a
    /// play action for the same reason; the Now Playing banner that CarPlay
    /// pins to every template means the user can always re-enter Now Playing
    /// from anywhere they navigate to next, so the lost breadcrumb is the
    /// accepted trade-off.
    private func playAndShowNowPlaying() {
        guard let interfaceController = interfaceController else { return }
        os_log("CP: playAndShowNowPlaying — popToRoot then push NowPlaying",
               log: cpLog, type: .default)
        interfaceController.popToRootTemplate(animated: false) { _, _ in
            interfaceController.pushTemplate(
                CPNowPlayingTemplate.shared,
                animated: true,
                completion: nil
            )
        }
    }

    // MARK: - Drilldown push helpers
    //
    // Each of these mirrors `pushCategoryTemplate`'s shape: push an empty
    // template with a "Loading…" row, fire the fetch, populate. The fetch
    // returns `nil` on timeout (Kotlin-side `withTimeoutOrNull`); when that
    // happens we surface a disconnected row so the user gets visible
    // feedback rather than a perpetual spinner. (L2 will refine the
    // disconnected UI; for now we use a generic "Couldn't load" message.)

    private func pushAlbumsForArtist(_ artist: AppMediaItem.Artist) {
        pushDrilldown(
            title: "Albums by \(artist.title)",
            emptyText: "No albums for \(artist.title)"
        ) { completion in
            CarPlayContentManager.shared.fetchAlbumsForArtist(artist, completion: completion)
        }
    }

    private func pushTracksForAlbum(_ album: AppMediaItem.Album) {
        pushDrilldown(
            title: album.title,
            emptyText: "No tracks in this album"
        ) { completion in
            CarPlayContentManager.shared.fetchTracksForAlbum(album, completion: completion)
        }
    }

    private func pushTracksForPlaylist(_ playlist: AppMediaItem.Playlist) {
        pushDrilldown(
            title: playlist.title,
            emptyText: "No tracks in this playlist"
        ) { completion in
            CarPlayContentManager.shared.fetchTracksForPlaylist(playlist, completion: completion)
        }
    }

    /// Common shape for drilldown pushes: synchronously pushes a loading
    /// template, fires `fetcher`, then either replaces the section with
    /// the result rows (handlers attached so child taps re-enter
    /// `handleItemSelection`), with a context-appropriate empty-state row
    /// when the fetcher reports an empty list (e.g. a Bandcamp-only album
    /// reissue whose original-provider tracks aren't in the local library),
    /// or with a single disconnected row when the fetcher reports nil
    /// (timeout).
    private func pushDrilldown(
        title: String,
        emptyText: String,
        fetcher: @escaping (@escaping ([CPListItem]?) -> Void) -> Void
    ) {
        let template = CPListTemplate(title: title, sections: [])
        let loadingItem = CPListItem(text: "Loading...", detailText: nil)
        template.updateSections([CPListSection(items: [loadingItem])])
        self.interfaceController?.pushTemplate(template, animated: true, completion: nil)

        fetcher { [weak self] items in
            guard let self = self else { return }
            if let items = items {
                if items.isEmpty {
                    template.updateSections([emptyStateSection(text: emptyText)])
                } else {
                    self.attachHandlers(to: items)
                    template.updateSections([CPListSection(items: items)])
                }
            } else {
                // Same disconnected affordance as the homepage and
                // category templates so users get consistent feedback.
                template.updateSections([CPListSection(items: [disconnectedRow()])])
            }
        }
    }

    // MARK: - Shared affordance rows

    /// A single non-tappable row used when a fetcher reported a successful
    /// empty result. Distinct from `disconnectedRow()` so the user can tell
    /// "the request worked but there's nothing to show" apart from
    /// "we couldn't reach the server."
    private func emptyStateSection(text: String) -> CPListSection {
        let item = CPListItem(text: text, detailText: nil)
        item.handler = nil
        return CPListSection(items: [item], header: nil, sectionIndexTitle: nil)
    }

    /// A single non-tappable row used when a fetcher reported nil (timeout
    /// from `withTimeoutOrNull` on the Kotlin side). Pairs with the
    /// `handleReadinessChange`-driven re-fetch on the Library template so
    /// users on the homepage recover automatically; for drilldown templates
    /// the user must back out and re-enter to retry.
    private func disconnectedRow() -> CPListItem {
        let item = CPListItem(
            text: "Disconnected — reconnecting…",
            detailText: nil,
            image: UIImage(systemName: "wifi.exclamationmark")
        )
        item.handler = nil
        return item
    }
}

