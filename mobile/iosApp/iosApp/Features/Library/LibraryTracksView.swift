import OSLog
import SwiftUI

struct LibraryTracksView: View {
    @Environment(\.airmedyColors) private var colors
    @Environment(SyncModel.self) private var syncModel: SyncModel?
    @Environment(LocalLibraryManager.self) private var localLibrary: LocalLibraryManager?
    @Environment(PlaybackModel.self) private var playback: PlaybackModel?
    @Environment(AppRouter.self) private var router: AppRouter?
    @AppStorage("library.tracks.sort") private var sort = LibraryTrackSort.name
    @AppStorage("library.tracks.ascending") private var ascending = true
    @State private var query = ""
    @State private var source: Source?
    @State private var results: LibraryTrackResults?
    @State private var loadFailed = false
    @State private var menu = LibraryTrackMenuState()
    @State private var isSelecting = false
    @State private var selectedTrackIDs: Set<String> = []
    @State private var isConfirmingBatchDelete = false
    @State private var batchDeleteFailed = false

    var body: some View {
        let revision = syncModel?.libraryRevision ?? 0
        let request = Request(sourceID: source?.id, query: query, sort: sort, ascending: ascending)

        ScrollViewReader { scroll in
            List {
                if !isSelecting, let results, !results.trackIDs.isEmpty {
                    LibraryPlaybackActions(trackIDs: results.trackIDs)
                        .padding(.vertical, 8)
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                if let results {
                    ForEach(results.sections) { section in
                        ForEach(section.tracks) { track in
                            trackRow(track, in: results, hasIndex: !indexEntries.isEmpty)
                                .id(track.id)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(colors.background)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic),
                        prompt: Text("library_search"))
            .overlay {
                if (results?.trackIDs ?? []).isEmpty {
                    LibraryBrowseStatus(query: query, isLoaded: results != nil, loadFailed: loadFailed,
                                        emptyTitle: "tracks_empty_title", errorTitle: "library_tracks_load_error",
                                        symbol: "music.note")
                }
            }
            .overlay(alignment: .trailing) {
                if !indexEntries.isEmpty, !isSelecting {
                    LibraryIndex(entries: indexEntries) { id in
                        scroll.scrollTo(id, anchor: .top)
                    }
                    .ignoresSafeArea(.container, edges: .bottom)
                }
            }
        }
        .navigationTitle(navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isSelecting)
        .toolbarVisibility(isSelecting ? .hidden : .visible, for: .tabBar)
        .safeAreaInset(edge: .bottom) {
            if isSelecting {
                batchDeleteBar
            }
        }
        .toolbar {
            if isSelecting {
                ToolbarItem(placement: .topBarLeading) {
                    Button(allVisibleLocalSelected ? "library_deselect_all" : "library_select_all") {
                        toggleSelectAll()
                    }
                    .tint(colors.primary)
                    .disabled(visibleLocalTrackIDs.isEmpty)
                    .accessibilityIdentifier("library.tracks.selectAll")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("done") {
                        exitSelectionMode()
                    }
                    .fontWeight(.semibold)
                    .tint(colors.primary)
                    .accessibilityIdentifier("library.tracks.done")
                }
            } else {
                if hasLocalTracks {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("library_select", systemImage: "checkmark.circle") {
                            enterSelectionMode()
                        }
                        .tint(colors.textMain)
                        .accessibilityIdentifier("library.tracks.select")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    LibrarySortMenu(sort: $sort, ascending: $ascending, options: LibraryTrackSort.allCases,
                                    optionTitle: { $0.title }) { EmptyView() }
                }
            }
        }
        .accessibilityIdentifier("screen.library.tracks")
        .modifier(LibraryTrackMenuPresentation(menu: $menu))
        .onAppear { router?.hidesBottomAccessory = isSelecting }
        .onDisappear { router?.hidesBottomAccessory = false }
        .onChange(of: isSelecting) { _, selecting in
            router?.hidesBottomAccessory = selecting
        }
        .onChange(of: source?.tracks.map(\.id) ?? []) { _, ids in
            let validLocalIDs = Set(ids.filter(LocalLibraryManager.isLocalTrack))
            selectedTrackIDs.formIntersection(validLocalIDs)
            if validLocalIDs.isEmpty, isSelecting {
                isSelecting = false
            }
        }
        .alert("tracks_delete_confirm_title \(selectedTrackIDs.count)", isPresented: $isConfirmingBatchDelete) {
            Button("delete", role: .destructive) {
                deleteSelectedTracks()
            }
            Button("cancel", role: .cancel) {}
        } message: {
            Text("tracks_delete_confirm_description")
        }
        .alert("track_delete_error", isPresented: $batchDeleteFailed) {
            Button("ok", role: .cancel) {}
        }
        .task(id: revision) {
            if source?.revision != revision {
                source = nil
                results = nil
            }
            loadFailed = false
            do {
                let tracks = try await syncModel?.libraryTracks() ?? []
                try Task.checkCancellation()
                source = Source(revision: revision, tracks: tracks)
            } catch {
                guard !Task.isCancelled else { return }
                loadFailed = true
                Log.sync.error("Unable to load tracks: \(String(describing: error))")
            }
        }
        .task(id: request) {
            guard let source else { return }
            do {
                let result = try await LibraryTrackResults.make(from: source.tracks, query: request.query,
                                                                sort: request.sort, ascending: request.ascending)
                try Task.checkCancellation()
                results = result
            } catch is CancellationError {
                return
            } catch {
                Log.sync.error("Unable to prepare tracks: \(String(describing: error))")
            }
        }
    }

    private var navigationTitle: Text {
        guard isSelecting else { return Text("library_tracks") }
        if selectedTrackIDs.isEmpty {
            return Text("library_select_tracks")
        }
        return Text("library_selected_count \(selectedTrackIDs.count)")
    }

    private var visibleLocalTrackIDs: [String] {
        (results?.trackIDs ?? []).filter(LocalLibraryManager.isLocalTrack)
    }

    private var hasLocalTracks: Bool {
        source?.tracks.contains(where: { LocalLibraryManager.isLocalTrack($0.id) }) ?? false
    }

    private var allVisibleLocalSelected: Bool {
        let localIDs = visibleLocalTrackIDs
        return !localIDs.isEmpty && localIDs.allSatisfy { selectedTrackIDs.contains($0) }
    }

    private var batchDeleteBar: some View {
        HStack(spacing: 12) {
            Button(role: .destructive) {
                isConfirmingBatchDelete = true
            } label: {
                Label {
                    Text("tracks_delete_button \(selectedTrackIDs.count)")
                } icon: {
                    Image(systemName: "trash")
                }
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .clipShape(.capsule)
            .disabled(selectedTrackIDs.isEmpty)
            .accessibilityIdentifier("library.tracks.batchDelete")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    @ViewBuilder
    private func trackRow(_ track: LibraryTrack, in results: LibraryTrackResults, hasIndex: Bool) -> some View {
        let isLocal = LocalLibraryManager.isLocalTrack(track.id)
        let isSelected = selectedTrackIDs.contains(track.id)

        Group {
            if isSelecting {
                Button {
                    guard isLocal else { return }
                    toggleSelection(track.id)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isSelected ? colors.primary : colors.textMuted)
                            .opacity(isLocal ? 1 : 0.3)
                            .frame(width: 28, height: 44)
                            .accessibilityHidden(true)

                        LibraryArtworkRowLabel(title: track.title, subtitle: track.artists, artworkURL: track.artworkURL)
                            .opacity(isLocal ? 1 : 0.45)

                        Spacer(minLength: 0)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(!isLocal)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            } else {
                LibraryTrackMenuRow(track: track.detailTrack, menu: $menu) {
                    guard let index = results.trackIDs.firstIndex(of: track.id) else { return }
                    playback?.play(results.trackIDs, startIndex: index)
                } rowLabel: {
                    LibraryArtworkRowLabel(title: track.title, subtitle: track.artists, artworkURL: track.artworkURL)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    if isLocal {
                        Button(role: .destructive) {
                            deleteTrackOnSwipe(track.id)
                        } label: {
                            Label("delete", systemImage: "trash")
                        }
                        .accessibilityIdentifier("library.tracks.swipeDelete.\(track.id)")
                    }
                }
            }
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: (!isSelecting && hasIndex) ? 24 : 16))
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
        .listRowSeparator(track.id == results.trackIDs.first ? .hidden : .visible, edges: .top)
        .listRowSeparator(track.id == results.trackIDs.last ? .hidden : .visible, edges: .bottom)
    }

    private func enterSelectionMode() {
        selectedTrackIDs.removeAll()
        isSelecting = true
    }

    private func exitSelectionMode() {
        selectedTrackIDs.removeAll()
        isSelecting = false
    }

    private func toggleSelection(_ trackID: String) {
        if selectedTrackIDs.contains(trackID) {
            selectedTrackIDs.remove(trackID)
        } else {
            selectedTrackIDs.insert(trackID)
        }
    }

    private func toggleSelectAll() {
        let localIDs = visibleLocalTrackIDs
        if allVisibleLocalSelected {
            selectedTrackIDs.subtract(localIDs)
        } else {
            selectedTrackIDs.formUnion(localIDs)
        }
    }

    private func deleteTrackOnSwipe(_ trackID: String) {
        guard let localLibrary else {
            batchDeleteFailed = true
            return
        }
        Task {
            let deleted = await localLibrary.deleteTracks(trackIDs: [trackID])
            if deleted == 0, localLibrary.errorMessage != nil {
                batchDeleteFailed = true
            }
        }
    }

    private func deleteSelectedTracks() {
        let targets = Array(selectedTrackIDs)
        guard !targets.isEmpty else { return }
        guard let localLibrary else {
            batchDeleteFailed = true
            return
        }
        Task {
            let deleted = await localLibrary.deleteTracks(trackIDs: targets)
            if deleted == 0, localLibrary.errorMessage != nil {
                batchDeleteFailed = true
            } else {
                exitSelectionMode()
            }
        }
    }

    private var indexEntries: [LibraryIndexEntry] {
        results?.sections.compactMap { section in
            guard let label = section.label, let first = section.tracks.first else { return nil }
            return LibraryIndexEntry(label: label, targetID: first.id)
        } ?? []
    }

    private struct Source {
        let id = UUID()
        let revision: Int
        let tracks: [LibraryTrack]
    }

    private struct Request: Equatable {
        let sourceID: UUID?
        let query: String
        let sort: LibraryTrackSort
        let ascending: Bool
    }
}
