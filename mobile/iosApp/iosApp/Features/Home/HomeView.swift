import OSLog
import SwiftUI

struct HomeTracks: Sendable {
    var keepListening: [LibraryDetailTrack] = []
    var mostPlayed: [LibraryDetailTrack] = []
    var forgotten: [LibraryDetailTrack] = []

    var isEmpty: Bool { keepListening.isEmpty && mostPlayed.isEmpty && forgotten.isEmpty }
}

struct HomeView: View {
    @Environment(\.airmedyColors) private var colors
    @Environment(SyncModel.self) private var syncModel: SyncModel?
    @Environment(PlaybackModel.self) private var playback: PlaybackModel?
    @Environment(LocalLibraryManager.self) private var localLibrary: LocalLibraryManager?
    @Environment(AppRouter.self) private var router: AppRouter?
    @AppStorage("home.listenerName") private var listenerName = ""
    @State private var tracks: HomeTracks?
    @State private var loadFailed = false
    @State private var retry = 0
    @State private var favoriteTrackIDs: Set<String> = []
    @State private var trackMenu = LibraryTrackMenuState()
    @State private var isFolderPickerPresented = false
    @State private var isFilePickerPresented = false

    var body: some View {
        ScrollView {
            if let tracks, !tracks.isEmpty {
                VStack(spacing: 36) {
                    HomeTrackSection(title: "home_keep_listening", tracks: tracks.keepListening, menu: $trackMenu)
                    HomeTrackSection(title: "home_most_played", tracks: tracks.mostPlayed, menu: $trackMenu)
                    HomeTrackSection(title: "home_forgotten", tracks: tracks.forgotten, menu: $trackMenu)
                }
                .padding(.vertical, 16)
            } else if loadFailed || syncModel?.storageUnavailable == true {
                ContentUnavailableView {
                    Label("library_tracks_load_error", systemImage: "exclamationmark.triangle")
                } actions: {
                    if syncModel?.storageUnavailable != true {
                        Button("lyrics_plugins_retry") { retry += 1 }
                    }
                }
            } else if tracks != nil || syncModel == nil {
                VStack(alignment: .leading, spacing: 16) {
                    SettingsHeroSection(title: Text("home_empty_title"), description: Text("home_empty_description")) {
                        SettingsIcon(systemName: "music.note", size: 64, tint: colors.primary)
                    }

                    VStack(spacing: 10) {
                        Button {
                            isFolderPickerPresented = true
                        } label: {
                            Label("local_library_add_folder", systemImage: "folder.badge.plus")
                                .font(.body.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(colors.primary, in: .rect(cornerRadius: 12))
                                .foregroundStyle(colors.onPrimary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("home.addFolder")

                        Button {
                            isFilePickerPresented = true
                        } label: {
                            Label("local_library_import_files", systemImage: "doc.badge.plus")
                                .font(.body.weight(.medium))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(colors.buttonSecondary, in: .rect(cornerRadius: 12))
                                .foregroundStyle(colors.textMain)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("home.importFiles")

                        if router != nil {
                            Button {
                                router?.select(.settings)
                                router?.popToRoot(.settings)
                                router?.push(SettingsRoute.sync, in: .settings)
                            } label: {
                                Label("local_library_sync_mac", systemImage: "arrow.triangle.2.circlepath")
                                    .font(.subheadline.weight(.medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .foregroundStyle(colors.textMuted)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("home.syncFromMac")
                        }
                    }
                }
                .padding(16)
                .background(colors.card, in: .rect(cornerRadius: 20))
                .padding(20)
            } else {
                ProgressView()
                    .padding(24)
            }
        }
        .background(colors.background)
        .rootTabHeader {
            TimelineView(.everyMinute) { context in
                let hour = Calendar.autoupdatingCurrent.component(.hour, from: context.date)
                Text(Self.greetingText(hour: hour, name: listenerName))
            }
        }
        .navigationDestination(for: LibraryTrackDestination.self) { route in
            switch route {
            case .album(let id): LibraryLinkedAlbumView(albumID: id)
            case .artist(let artist): LibraryEntityDetailView(kind: .artists, entityID: artist.id)
            }
        }
        .modifier(LibraryTrackMenuPresentation(menu: $trackMenu))
        .localLibraryImporters(
            isFolderPickerPresented: $isFolderPickerPresented,
            isFilePickerPresented: $isFilePickerPresented,
            localLibrary: localLibrary
        )
        .environment(\.libraryFavoriteTrackIDs, favoriteTrackIDs)
        .task(id: [syncModel?.libraryRevision, syncModel?.listeningRevision, playback?.listeningRevision, retry]) {
            guard let syncModel, !syncModel.storageUnavailable else { return }
            loadFailed = false
            do {
                let updated = try await syncModel.homeTracks()
                try Task.checkCancellation()
                tracks = updated
            } catch {
                guard !Task.isCancelled else { return }
                loadFailed = true
                Log.sync.error("Unable to load Home tracks: \(String(describing: error))")
            }
        }
        .task(id: [syncModel?.libraryRevision, syncModel?.playlistRevision]) {
            do {
                let ids = try await syncModel?.favoriteTrackIDs() ?? []
                try Task.checkCancellation()
                favoriteTrackIDs = ids
            } catch {
                guard !Task.isCancelled else { return }
                Log.sync.error("Unable to load Favorites: \(String(describing: error))")
            }
        }
        .accessibilityIdentifier("screen.home")
    }

    static func greetingText(hour: Int, name: String = "Aryan") -> String {
        let base = String(localized: greetingTitle(hour: hour))
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? base : "\(base) \(trimmed)"
    }

    static func greetingTitle(hour: Int) -> LocalizedStringResource {
        switch hour {
        case 0...11: "home_greeting_morning"
        case 12...16: "home_greeting_afternoon"
        case 17...20: "home_greeting_evening"
        default: "home_greeting_night"
        }
    }
}

private struct HomeTrackSection: View {
    let title: LocalizedStringResource
    let tracks: [LibraryDetailTrack]
    @Binding var menu: LibraryTrackMenuState
    @Environment(\.airmedyColors) private var colors
    @Environment(PlaybackModel.self) private var playback: PlaybackModel?
    @ScaledMetric(relativeTo: .body) private var labelHeight: CGFloat = 54

    private let cardWidth: CGFloat = 128
    private let spacing: CGFloat = 20

    var body: some View {
        if !tracks.isEmpty {
            let rowCount = min(tracks.count, 2)
            let rowHeight = cardWidth + labelHeight
            VStack(alignment: .leading, spacing: 20) {
                Text(title)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(colors.textMain)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 20)

                ScrollView(.horizontal) {
                    LazyHGrid(rows: Array(repeating: GridItem(.fixed(rowHeight), spacing: spacing, alignment: .top),
                                          count: rowCount), spacing: spacing) {
                        ForEach(Array(tracks.enumerated()), id: \.element.id) { index, track in
                            LibraryDetailTrackActions(track: track, menu: $menu) { items in
                                LibraryContextMenu(items: items) {
                                    Button {
                                        playback?.play(tracks.map(\.id), startIndex: index)
                                    } label: {
                                        DiscCard(title: track.title, subtitle: track.artists, artworkURL: track.artworkURL)
                                            .contentShape(.rect)
                                    }
                                    .buttonStyle(.plain)
                                } preview: {
                                    DiscCardMenuPreview(title: track.title, subtitle: track.artists, artworkURL: track.artworkURL)
                                }
                            }
                            .frame(width: cardWidth)
                        }
                    }
                }
                .contentMargins(.horizontal, 20, for: .scrollContent)
                .scrollIndicators(.hidden)
                .frame(height: CGFloat(rowCount) * rowHeight + CGFloat(rowCount - 1) * spacing)
            }
        }
    }
}

#Preview("Empty Home") {
    NavigationStack {
        HomeView()
    }
    .airmedyTheme(.system)
}

#Preview("Home tracks") {
    ScrollView {
        HomeTrackSection(title: "home_keep_listening", tracks: [
            LibraryDetailTrack(id: "1", title: "First track", artists: "An artist"),
            LibraryDetailTrack(id: "2", title: "Second track", artists: "Another artist"),
            LibraryDetailTrack(id: "3", title: "Third track", artists: "An artist")
        ], menu: .constant(LibraryTrackMenuState()))
    }
    .airmedyTheme(.system)
}
