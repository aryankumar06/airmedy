import SwiftUI
import UniformTypeIdentifiers

private struct LocalLibraryImporterModifier: ViewModifier {
    @Binding var isFolderPickerPresented: Bool
    @Binding var isFilePickerPresented: Bool
    let localLibrary: LocalLibraryManager?
    var onImportedTracks: (([String]) -> Void)?

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    Color.clear
                        .fileImporter(
                            isPresented: $isFolderPickerPresented,
                            allowedContentTypes: [.folder],
                            allowsMultipleSelection: false
                        ) { result in
                            if case .success(let urls) = result, let folder = urls.first {
                                localLibrary?.addFolder(url: folder)
                            } else if case .failure(let error) = result {
                                localLibrary?.errorMessage = error.localizedDescription
                            }
                        }
                    Color.clear
                        .fileImporter(
                            isPresented: $isFilePickerPresented,
                            allowedContentTypes: LocalAudioMetadata.pickerContentTypes,
                            allowsMultipleSelection: true
                        ) { result in
                            switch result {
                            case .success(let urls):
                                guard let localLibrary else { return }
                                Task {
                                    let ids = await localLibrary.importAudioFiles(urls: urls)
                                    if !ids.isEmpty {
                                        onImportedTracks?(ids)
                                    }
                                }
                            case .failure(let error):
                                localLibrary?.errorMessage = error.localizedDescription
                            }
                        }
                }
                .allowsHitTesting(false)
            }
    }
}

extension View {
    func localLibraryImporters(
        isFolderPickerPresented: Binding<Bool>,
        isFilePickerPresented: Binding<Bool>,
        localLibrary: LocalLibraryManager?,
        onImportedTracks: (([String]) -> Void)? = nil
    ) -> some View {
        modifier(LocalLibraryImporterModifier(
            isFolderPickerPresented: isFolderPickerPresented,
            isFilePickerPresented: isFilePickerPresented,
            localLibrary: localLibrary,
            onImportedTracks: onImportedTracks
        ))
    }
}
