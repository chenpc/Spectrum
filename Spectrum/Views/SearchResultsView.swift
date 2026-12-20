import SwiftUI
import SwiftData

struct SearchResultsView: View {
    let owner: WindowSession
    let query: String
    let folders: [ScannedFolder]
    var onSelectPhoto: (PhotoItem, ScannedFolder) -> Void
    var onSelectFolder: (ScannedFolder, String) -> Void

    private var matchedPhotos: [PhotoItem] {
        owner.host.session.searchResults.compactMap(\.photo).map(owner.host.session.project)
    }
    private var matchedFolders: [(folder: ScannedFolder, path: String, name: String)] {
        owner.host.session.searchResults.compactMap { match in
            guard match.kind == "folder", let root = rootFolder(for: match.path) else { return nil }
            return (root, match.path, match.name)
        }
    }
    private func rootFolder(for path: String) -> ScannedFolder? {
        folders.filter { path.hasPrefix($0.path == "/" ? "/" : $0.path + "/") }
            .max { $0.path.count < $1.path.count }
    }

    var body: some View {
        List {
            if !matchedFolders.isEmpty {
                Section("Folders") {
                    ForEach(matchedFolders, id: \.path) { item in
                        Button {
                            onSelectFolder(item.folder, item.path)
                        } label: {
                            Label(item.name, systemImage: "folder")
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if !matchedPhotos.isEmpty {
                Section("Photos (\(matchedPhotos.count))") {
                    ForEach(matchedPhotos) { item in
                        Button {
                            if let folder = rootFolder(for: item.filePath) {
                                onSelectPhoto(item, folder)
                            }
                        } label: {
                            photoRow(item)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            if matchedPhotos.isEmpty && matchedFolders.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
        .task(id: query) {
            await search(query)
        }
    }

    private func photoRow(_ item: PhotoItem) -> some View {
        HStack(spacing: 8) {
            AsyncThumbnail(item: item, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.fileName)
                    .font(.body)
                    .lineLimit(1)
                Text(item.filePath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    private func search(_ text: String) async {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 else { return }
        let sources = folders.map { ($0.path, $0.bookmarkData) }
        let task = Task.detached(priority: .userInitiated) {
            var matches = [LibraryEntry]()
            var seen = Set<String>()
            for (path, data) in sources {
                if Task.isCancelled || matches.count >= 200 { break }
                BookmarkService.withScopeIfAvailable(data) {
                    guard let root = try? AutomationRoot(path),
                          let page = try? root.search(".", query: text, limit: 200 - matches.count) else { return }
                    matches += page.items.filter { seen.insert($0.path).inserted }
                }
            }
            return matches.sorted { $0.modified > $1.modified }
        }
        let items = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        guard !Task.isCancelled, owner.host.session.searchText == text else { return }
        owner.host.session.searchResults = items
    }
}

private struct AsyncThumbnail: View {
    let item: PhotoItem
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                // HDR-aware：HLG 縮圖需要 EDR 路徑，SwiftUI Image 會壓暗
                HDRThumbnailImageView(image: image, video: item.isVideo)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            } else {
                RoundedRectangle(cornerRadius: 4)
                    .fill(.quaternary)
                    .frame(width: size, height: size)
            }
        }
        .task {
            image = ThumbnailService.shared.cachedThumbnail(for: item.filePath)
        }
    }
}
