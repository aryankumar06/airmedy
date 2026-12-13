import OSLog
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension EnvironmentValues {
    @Entry var showsAddToPlaylist: Bool = true
    @Entry var libraryFavoriteTrackIDs: Set<String> = []
}

struct LibraryDetailTrackActions<Content: View>: View {
    @Environment(PlaybackModel.self) private var playback: PlaybackModel?
    @Environment(PlayerLyricsModel.self) private var lyrics: PlayerLyricsModel?
    @Environment(SyncModel.self) private var syncModel: SyncModel?
    @Environment(AppRouter.self) private var router: AppRouter?
    @Environment(\.libraryFavoriteTrackIDs) private var favoriteTrackIDs
    @Environment(\.showsAddToPlaylist) private var showsAddToPlaylist
    @Environment(\.locale) private var locale

    let track: LibraryDetailTrack
    var showsAlbum = true
    var showsQueueActions = true
    var removablePlaylistID: String?
    var lyricsDuration: Double?
    var onNavigate: ((LibraryTrackDestination) -> Void)?
    @Binding var menu: LibraryTrackMenuState
    @ViewBuilder let content: (@escaping () -> [LibraryMenuItem]) -> Content

    var body: some View {
        content {
            LibraryTrackMenuItems.make(
                track: track, playback: playback, syncModel: syncModel, hasLyrics: lyrics != nil,
                isFavorite: favoriteTrackIDs.contains(track.id), locale: locale, menu: $menu,
                showsAlbum: showsAlbum, showsQueueActions: showsQueueActions, showsAddToPlaylist: showsAddToPlaylist,
                removablePlaylistID: removablePlaylistID, lyricsDuration: lyricsDuration,
                onNavigate: router.map { router in
                    onNavigate ?? { router.push($0) }
                }
            )
        }
    }
}

enum LibraryTrackMenuItems {
    @MainActor
    static func moodRadio(trackID: String, playback: PlaybackModel?, locale: Locale) -> [LibraryMenuItem] {
        guard let playback else { return [] }
        if playback.moodRadioEligibleTrackIDs.contains(trackID) {
            return [.action("track_context_start_mood_radio", "dot.radiowaves.left.and.right", locale: locale) {
                playback.startMoodRadio(seedID: trackID)
            }]
        }
        return [.action("track_context_play_similar", "dot.radiowaves.left.and.right", locale: locale) {
            playback.startSimilarRadio(seedID: trackID)
        }]
    }

    @MainActor
    static func make(track: LibraryDetailTrack, playback: PlaybackModel?, syncModel: SyncModel?, hasLyrics: Bool,
                     isFavorite: Bool, locale: Locale, menu: Binding<LibraryTrackMenuState>, showsAlbum: Bool = true,
                     showsQueueActions: Bool = true, showsAddToPlaylist: Bool = true, isQueueRow: Bool = false, removablePlaylistID: String? = nil,
                     lyricsDuration: Double? = nil, onNavigate: ((LibraryTrackDestination) -> Void)?) -> [LibraryMenuItem] {
        let availability = queueActions(for: track.id, in: playback?.snapshot.queue, isQueueRow: isQueueRow)
        var items: [LibraryMenuItem] = []
        if let playback, showsQueueActions, availability.remove {
            items.append(.section([
                .action("track_context_remove_from_queue", "minus.circle", locale: locale, destructive: true) {
                    guard playback.snapshot.queue.currentTrackID != track.id else { return }
                    playback.remove(track.id)
                }
            ]))
        }
        var trackActions: [LibraryMenuItem] = []
        if let playback, showsQueueActions, availability.playNext {
            trackActions += LibraryQueueActions.items(playback: playback, trackIDs: [track.id],
                                                   showAddToQueue: availability.add, locale: locale)
        }
        trackActions.append(.action("track_context_track_info", "info.circle", locale: locale) {
            menu.wrappedValue.sheet = .info(track.id)
        })
        if hasLyrics {
            trackActions.append(.action("track_context_find_lyrics", "magnifyingglass", locale: locale) {
                let snapshot = playback?.snapshot
                let duration = snapshot.flatMap { $0.queue.currentTrackID == track.id && $0.duration > 0 ? $0.duration : nil }
                menu.wrappedValue.sheet = .lyrics(FindLyricsTrack(id: track.id, title: track.title, artist: track.lyricsArtist,
                                                                 durationSeconds: lyricsDuration ?? (isQueueRow ? duration : nil) ?? Double(track.duration)))
            })
        }
        items.append(.section(trackActions))
        let radio = moodRadio(trackID: track.id, playback: playback, locale: locale)
        if !radio.isEmpty { items.append(.section(radio)) }
        if let syncModel {
            var membership: [LibraryMenuItem] = [
                .action(isFavorite ? "track_context_remove_from_favorites" : "track_context_add_to_favorites",
                        isFavorite ? "star.slash" : "star", locale: locale) {
                    LibraryTrackMenuState.updateMembership(syncModel, trackID: track.id, playlistID: LibraryPlaylist.favoritesID,
                                                           isMember: !isFavorite, menu: menu)
                }
            ]
            if showsAddToPlaylist {
                membership.append(.action("track_context_add_to_playlist", "text.badge.plus", locale: locale) {
                    menu.wrappedValue.sheet = .playlist(track.id)
                })
            }
            items.append(.section(membership))
        }
        if let onNavigate {
            var destinations: [LibraryMenuItem] = []
            if showsAlbum, let albumID = track.links.albumID {
                destinations.append(.action("track_context_go_to_album", "opticaldisc", locale: locale) {
                    onNavigate(.album(albumID))
                })
            }
            let artists = track.links.artists
            if artists.count == 1, let artist = artists.first {
                destinations.append(.action("track_context_go_to_artist", "person", locale: locale) {
                    onNavigate(.artist(artist))
                })
            } else if !artists.isEmpty {
                let choices = artists.map { artist in
                    LibraryMenuItem.action(title: artist.name) { onNavigate(.artist(artist)) }
                }
                destinations.append(.submenu(title: String(localized: "track_context_go_to_artists", locale: locale),
                                             symbol: "person.2", children: choices))
            }
            if !destinations.isEmpty { items.append(.section(destinations)) }
        }
        if let syncModel, let removablePlaylistID {
            items.append(.section([
                .action("track_context_remove_from_playlist", "trash", locale: locale, destructive: true) {
                    LibraryTrackMenuState.updateMembership(syncModel, trackID: track.id, playlistID: removablePlaylistID,
                                                           isMember: false, menu: menu)
                }
            ]))
        }
        if LocalLibraryManager.isLocalTrack(track.id) {
            items.append(.section([
                .action("track_context_set_artwork", "photo", locale: locale) {
                    menu.wrappedValue.artworkTrack = track
                },
                .action("track_context_delete", "trash", locale: locale, destructive: true) {
                    menu.wrappedValue.deletingTrack = track
                }
            ]))
        }
        return items
    }

    static func queueActions(for trackID: String, in queue: PlaybackSnapshot.Queue?, isQueueRow: Bool)
        -> (playNext: Bool, add: Bool, remove: Bool) {
        guard let queue, queue.currentTrackID != trackID else { return (false, false, false) }
        let isQueued = queue.trackIDs.contains(trackID)
        return (isQueued || !isQueueRow, !isQueueRow && !isQueued, isQueueRow && isQueued)
    }
}

struct LibraryTrackMenuState {
    var sheet: LibraryTrackSheet?
    var deletingTrack: LibraryDetailTrack?
    var artworkTrack: LibraryDetailTrack?
    var photoPickerTrack: LibraryDetailTrack?
    var filePickerTrack: LibraryDetailTrack?
    var selectedPhotoItem: PhotosPickerItem?
    var membershipFailed = false
    var deleteFailed = false
    var artworkNotFound = false
    var artworkSaveFailed = false

    @MainActor
    static func updateMembership(_ syncModel: SyncModel, trackID: String, playlistID: String, isMember: Bool,
                                 menu: Binding<Self>, onSuccess: @escaping () -> Void = {}) {
        Task {
            do {
                if playlistID == LibraryPlaylist.favoritesID {
                    if isMember { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
                    try await syncModel.setFavorite(trackID, isFavorite: isMember)
                } else {
                    try await syncModel.updateTrackMembership(trackID, playlistID: playlistID, isMember: isMember)
                }
                onSuccess()
            } catch {
                Log.sync.error("Unable to update track membership: \(String(describing: error))")
                menu.wrappedValue.membershipFailed = true
            }
        }
    }
}

@MainActor
func addToFavorites(_ trackIDs: [String], using syncModel: SyncModel) async throws {
    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    try await syncModel.addTracksToPlaylist(trackIDs, playlistID: LibraryPlaylist.favoritesID)
}

struct LibraryTrackMenuPresentation: ViewModifier {
    @Environment(LocalLibraryManager.self) private var localLibrary: LocalLibraryManager?
    @Binding var menu: LibraryTrackMenuState

    func body(content: Content) -> some View {
        let confirmingDelete = Binding(
            get: { menu.deletingTrack != nil },
            set: { if !$0 { menu.deletingTrack = nil } }
        )
        let choosingArtwork = Binding(
            get: { menu.artworkTrack != nil },
            set: { if !$0 { menu.artworkTrack = nil } }
        )
        let photoPickerPresented = Binding(
            get: { menu.photoPickerTrack != nil },
            set: {
                if !$0 {
                    menu.photoPickerTrack = nil
                    menu.selectedPhotoItem = nil
                }
            }
        )
        let filePickerPresented = Binding(
            get: { menu.filePickerTrack != nil },
            set: { if !$0 { menu.filePickerTrack = nil } }
        )

        content
            .sheet(item: $menu.sheet) { LibraryTrackSheetContent(sheet: $0) }
            .photosPicker(isPresented: photoPickerPresented, selection: $menu.selectedPhotoItem, matching: .images)
            .background {
                Color.clear
                    .fileImporter(
                        isPresented: filePickerPresented,
                        allowedContentTypes: [.image],
                        allowsMultipleSelection: false
                    ) { result in
                        guard let track = menu.filePickerTrack else { return }
                        menu.filePickerTrack = nil
                        switch result {
                        case .success(let urls):
                            guard let url = urls.first, let localLibrary else { return }
                            Task {
                                let accessed = url.startAccessingSecurityScopedResource()
                                defer {
                                    if accessed { url.stopAccessingSecurityScopedResource() }
                                }
                                guard let data = try? Data(contentsOf: url),
                                      await localLibrary.setCustomArtwork(trackID: track.id, rawImageData: data) else {
                                    menu.artworkSaveFailed = true
                                    return
                                }
                            }
                        case .failure:
                            menu.artworkSaveFailed = true
                        }
                    }
                    .allowsHitTesting(false)
            }
            .onChange(of: menu.selectedPhotoItem) { _, item in
                guard let item, let track = menu.photoPickerTrack, let localLibrary else { return }
                Task {
                    defer {
                        menu.selectedPhotoItem = nil
                        menu.photoPickerTrack = nil
                    }
                    guard let data = try? await item.loadTransferable(type: Data.self),
                          await localLibrary.setCustomArtwork(trackID: track.id, rawImageData: data) else {
                        menu.artworkSaveFailed = true
                        return
                    }
                }
            }
            .confirmationDialog("track_context_set_artwork", isPresented: choosingArtwork,
                                titleVisibility: .visible, presenting: menu.artworkTrack) { track in
                Button("artwork_choose_photos") {
                    Task {
                        try? await Task.sleep(for: .milliseconds(150))
                        menu.photoPickerTrack = track
                    }
                }
                Button("artwork_choose_files") {
                    Task {
                        try? await Task.sleep(for: .milliseconds(150))
                        menu.filePickerTrack = track
                    }
                }
                Button("artwork_fetch_online") {
                    Task {
                        let ok = await localLibrary?.fetchArtworkNow(trackID: track.id) ?? false
                        if !ok { menu.artworkNotFound = true }
                    }
                }
                if track.artworkURL != nil {
                    Button("artwork_remove", role: .destructive) {
                        Task { await localLibrary?.clearArtwork(trackID: track.id) }
                    }
                }
                Button("cancel", role: .cancel) {}
            }
            .alert("library_track_membership_error", isPresented: $menu.membershipFailed) {
                Button("ok", role: .cancel) {}
            }
            .alert("track_delete_confirm_title", isPresented: confirmingDelete, presenting: menu.deletingTrack) { track in
                Button("delete", role: .destructive) {
                    guard let localLibrary else {
                        menu.deleteFailed = true
                        return
                    }
                    Task {
                        let deleted = await localLibrary.deleteTracks(trackIDs: [track.id])
                        if deleted == 0, localLibrary.errorMessage != nil {
                            menu.deleteFailed = true
                        }
                    }
                }
                Button("cancel", role: .cancel) {}
            } message: { track in
                Text("track_delete_confirm_description \(track.title)")
            }
            .alert("track_delete_error", isPresented: $menu.deleteFailed) {
                Button("ok", role: .cancel) {}
            }
            .alert("artwork_not_found_title", isPresented: $menu.artworkNotFound) {
                Button("ok", role: .cancel) {}
            } message: {
                Text("artwork_not_found_description")
            }
            .alert("artwork_invalid_image", isPresented: $menu.artworkSaveFailed) {
                Button("ok", role: .cancel) {}
            }
    }
}

enum LibraryTrackSheet: Identifiable {
    case info(String)
    case playlist(String)
    case lyrics(FindLyricsTrack)

    var id: String {
        switch self {
        case .info(let id): "info-\(id)"
        case .playlist(let id): "playlist-\(id)"
        case .lyrics(let track): "lyrics-\(track.id)"
        }
    }
}

struct LibraryTrackSheetContent: View {
    @Environment(PlayerLyricsModel.self) private var lyrics: PlayerLyricsModel?

    let sheet: LibraryTrackSheet

    var body: some View {
        switch sheet {
        case .info(let id):
            LibraryTrackInfoView(trackID: id)
        case .playlist(let id):
            LibraryPlaylistPicker(trackIDs: [id], mode: .track)
        case .lyrics(let track):
            if let lyrics {
                FindLyricsView(track: track, lyrics: lyrics)
            }
        }
    }
}
