import SwiftUI

struct LocalLibrarySettingsView: View {
    @Environment(LocalLibraryManager.self) private var localLibrary: LocalLibraryManager?
    @Environment(\.airmedyColors) private var colors
    @State private var isFolderPickerPresented = false
    @State private var isFilePickerPresented = false

    var body: some View {
        ThemedList {
            SettingsHeroSection(
                title: Text("settings_local_library"),
                description: Text("local_library_description")
            ) {
                SettingsIcon(systemName: "folder.fill", size: 64, tint: AirmedyColors.SettingsIconTint.localLibrary)
            }

            Section {
                Button {
                    isFolderPickerPresented = true
                } label: {
                    Label("local_library_add_folder", systemImage: "folder.badge.plus")
                }
                .accessibilityIdentifier("localLibrary.addFolder")

                Button {
                    isFilePickerPresented = true
                } label: {
                    Label("local_library_import_files", systemImage: "doc.badge.plus")
                }
                .accessibilityIdentifier("localLibrary.importFiles")

                Button {
                    localLibrary?.rescan(forceReindex: true)
                } label: {
                    HStack {
                        Label(
                            localLibrary?.isScanning == true ? "local_library_scanning" : "local_library_rescan",
                            systemImage: "arrow.clockwise"
                        )
                        Spacer()
                        if localLibrary?.isScanning == true {
                            ProgressView()
                        } else if let count = localLibrary?.localTrackCount, count > 0 {
                            Text(count.formatted())
                                .foregroundStyle(colors.textMuted)
                                .monospacedDigit()
                        }
                    }
                }
                .disabled(localLibrary?.isScanning == true)
                .accessibilityIdentifier("localLibrary.rescan")
            }

            if let localLibrary {
                Section {
                    Toggle(isOn: Bindable(localLibrary).autoFetchArtwork) {
                        Label("local_library_auto_artwork", systemImage: "photo.badge.checkmark")
                    }
                    .accessibilityIdentifier("localLibrary.autoFetchArtwork")
                } footer: {
                    if localLibrary.isAnalyzingAudio {
                        Text("local_library_analyzing_audio")
                    } else if localLibrary.isFetchingArtwork {
                        Text("local_library_fetching_artwork")
                    } else {
                        Text("local_library_auto_artwork_footer")
                    }
                }
            }

            if let sources = localLibrary?.sources, !sources.isEmpty {
                Section("local_library_sources_header") {
                    ForEach(sources) { source in
                        HStack(spacing: 12) {
                            Image(systemName: source.isBuiltIn ? "iphone" : "folder")
                                .foregroundStyle(source.isAccessible ? colors.primary : colors.textMuted)
                                .frame(width: 22)
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(source.displayName)
                                    .foregroundStyle(colors.textMain)
                                if source.isBuiltIn {
                                    Text("local_source_documents_subtitle")
                                        .font(.caption)
                                        .foregroundStyle(colors.textMuted)
                                } else if !source.isAccessible {
                                    Text("local_source_unavailable")
                                        .font(.caption)
                                        .foregroundStyle(colors.textMuted)
                                }
                            }

                            Spacer(minLength: 8)

                            Text("\(source.trackCount) tracks")
                                .font(.subheadline)
                                .foregroundStyle(colors.textMuted)
                                .monospacedDigit()
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            if !source.isBuiltIn {
                                Button(role: .destructive) {
                                    localLibrary?.removeFolder(sourceID: source.id)
                                } label: {
                                    Label("remove", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
            }
        }
        .settingsPage(.localLibrary)
        .localLibraryImporters(
            isFolderPickerPresented: $isFolderPickerPresented,
            isFilePickerPresented: $isFilePickerPresented,
            localLibrary: localLibrary
        )
        .alert(
            Text("settings_local_library"),
            isPresented: Binding(
                get: { localLibrary?.errorMessage != nil },
                set: { if !$0 { localLibrary?.errorMessage = nil } }
            ),
            presenting: localLibrary?.errorMessage
        ) { _ in
            Button("ok") { localLibrary?.errorMessage = nil }
        } message: { message in
            Text(message)
        }
    }
}

#Preview {
    NavigationStack {
        LocalLibrarySettingsView()
    }
    .airmedyTheme(.system)
}
