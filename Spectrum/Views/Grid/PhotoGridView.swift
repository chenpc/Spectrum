import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct SubfolderInfo: Identifiable {
    let name: String
    let path: String
    let coverPath: String?
    let coverDate: Date?
    var id: String { path }
}

struct PhotoGridView: View {
    var onDoubleClick: ((PhotoItem) -> Void)? = nil
    var onNavigateToSubfolder: ((String) -> Void)? = nil
    var folder: ScannedFolder? = nil
    var folderPath: String? = nil

    @Query(sort: \ScannedFolder.sortOrder) private var allFolders: [ScannedFolder]

    // Filesystem state
    private var displayPhotos: [PhotoItem] {
        get { session.flatPhotos }
        nonmutating set { session.flatPhotos = newValue }
    }
    @State private var scannedSubfolders: [SubfolderInfo] = []
    @State private var isLoading = true
    @State private var isMounting = false

    // Selection state
    let owner: WindowSession
    private var session: SpectrumSession {
        get { owner.host.session }
        nonmutating set { owner.host.session = newValue }
    }
    private var selection: SpectrumSession.Selection {
        get { session.selection }
        nonmutating set { session.selection = newValue }
    }
    private var selectedPhoto: PhotoItem? {
        displayPhotos.first { $0.filePath == selection.anchor }
    }
    private var selectedItemIds: Set<String> {
        get { selection.paths }
        nonmutating set { selection.paths = newValue }
    }
    private var lastSelectedId: String? {
        get { selection.anchor }
        nonmutating set { selection.anchor = newValue }
    }

    // Delete dialogs
    @State private var itemToDelete: PhotoItem? = nil
    @State private var itemsToDelete: [PhotoItem] = []
    @State private var foldersToDelete: [SubfolderInfo] = []
    @State private var subfolderToDelete: SubfolderInfo? = nil
    // Items whose trashItem failed (e.g. network volumes without Trash support) —
    // queued here for an explicit permanent-delete confirmation, never deleted silently.
    @State private var permanentDeleteItems: [PhotoItem] = []
    @State private var permanentDeleteFolders: [SubfolderInfo] = []

    // Clipboard, rename, error
    private var clipboard: FolderClipboard { owner.files }
    private var importModel: ImportPanelModel { owner.imports }
    // 文字輸入（rename box、搜尋框）作用中時，發佈 nil focusedSceneValue，
    // 讓裸鍵選單 equivalent（方向鍵/Return/Delete）disabled、不攔截 IME 按鍵。
    private let textFocus = TextInputFocusMonitor.shared
    @State private var renamingInfo: SubfolderInfo? = nil
    @State private var renameText = ""
    @State private var errorMessage: String? = nil
    @State private var folderChangeToken = 0

    private var effectivePath: String? {
        folderPath ?? folder?.path
    }

    private var subfolders: [SubfolderInfo] { scannedSubfolders }

    private var selectedSubfolder: SubfolderInfo? {
        guard let id = lastSelectedId else { return nil }
        return subfolders.first(where: { $0.path == id })
    }

    private var currentFolderEditAction: FolderEditAction {
        // 文字輸入中一律讓出 Cmd+C/X/V 給 field editor（複製文字而非檔案）
        guard renamingInfo == nil, !textFocus.isTextInputActive else { return FolderEditAction() }
        let bm = folder?.bookmarkData ?? Data()
        let sf = selectedSubfolder
        let sp = selectedPhoto

        let copyAction: (() -> Void)?
        let cutAction: (() -> Void)?
        if let sf {
            copyAction = { self.clipboard.copy(path: sf.path, bookmarkData: bm) }
            cutAction  = { self.clipboard.cut(path: sf.path, bookmarkData: bm) }
        } else if selectedItemIds.count == 1, let sp {
            copyAction = { self.clipboard.copy(path: sp.filePath, bookmarkData: bm) }
            cutAction  = { self.clipboard.cut(path: sp.filePath, bookmarkData: bm) }
        } else {
            copyAction = nil
            cutAction = nil
        }

        let canPaste = clipboard.hasContent || importModel.draggedGroup != nil
        return FolderEditAction(
            copy:  copyAction,
            cut:   cutAction,
            paste: canPaste ? { Task { await self.performPasteAny() } } : nil
        )
    }

    private let columns = [
        GridItem(.adaptive(minimum: 150, maximum: 200), spacing: 2)
    ]

    var body: some View {
        gridWithModifiers
            .onChange(of: owner.gridRequest, initial: true) { _, request in
                if let request { presentRequest(request) }
            }
            .onDisappear { owner.gridRequest = nil }
            .alert("Rename Folder", isPresented: Binding(
                get: { renamingInfo != nil },
                set: { if !$0 { renamingInfo = nil } }
            )) {
                TextField("New name", text: $renameText)
                Button("Rename") {
                    if let info = renamingInfo {
                        Task { await performRename(info: info, newName: renameText) }
                    }
                }
                Button("Cancel", role: .cancel) { renamingInfo = nil }
            }
            .alert("Error", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            ), presenting: errorMessage) { _ in
                Button("OK") { errorMessage = nil }
            } message: { msg in
                Text(msg)
            }
            .confirmationDialog("Move to Trash?", isPresented: Binding(
                get: { itemToDelete != nil },
                set: { if !$0 { itemToDelete = nil } }
            ), presenting: itemToDelete) { item in
                Button("Move to Trash", role: .destructive) { performTrash(item: item) }
                Button("Cancel", role: .cancel) { itemToDelete = nil }
            } message: { item in
                Text("\"\(item.fileName)\" will be moved to the Trash.")
            }
            .confirmationDialog("Move to Trash?", isPresented: Binding(
                get: { subfolderToDelete != nil },
                set: { if !$0 { subfolderToDelete = nil } }
            ), presenting: subfolderToDelete) { info in
                Button("Move to Trash", role: .destructive) { Task { await performTrashSubfolder(info: info) } }
                Button("Cancel", role: .cancel) { subfolderToDelete = nil }
            } message: { info in
                Text("Folder \"\(info.name)\" and all its contents will be moved to the Trash.")
            }
            .confirmationDialog("Move to Trash?", isPresented: Binding(
                get: { !itemsToDelete.isEmpty || !foldersToDelete.isEmpty },
                set: { if !$0 { itemsToDelete = []; foldersToDelete = [] } }
            )) {
                Button("Move \(itemsToDelete.count + foldersToDelete.count) Items to Trash", role: .destructive) {
                    let p = itemsToDelete; let f = foldersToDelete
                    itemsToDelete = []; foldersToDelete = []
                    for item in p { performTrash(item: item) }
                    for folder in f { Task { await performTrashSubfolder(info: folder) } }
                }
                Button("Cancel", role: .cancel) { itemsToDelete = []; foldersToDelete = [] }
            } message: {
                Text("\(itemsToDelete.count + foldersToDelete.count) items will be moved to the Trash.")
            }
            .confirmationDialog("Delete Permanently?", isPresented: Binding(
                get: { !permanentDeleteItems.isEmpty || !permanentDeleteFolders.isEmpty },
                set: { if !$0 { permanentDeleteItems = []; permanentDeleteFolders = [] } }
            )) {
                let count = permanentDeleteItems.count + permanentDeleteFolders.count
                Button(count == 1 ? "Delete Permanently" : "Delete \(count) Items Permanently",
                       role: .destructive) {
                    let items = permanentDeleteItems
                    let folders = permanentDeleteFolders
                    permanentDeleteItems = []
                    permanentDeleteFolders = []
                    Task { await performPermanentDelete(items: items, folders: folders) }
                }
                Button("Cancel", role: .cancel) { permanentDeleteItems = []; permanentDeleteFolders = [] }
            } message: {
                Text("These items could not be moved to the Trash (the volume may not support it). They will be deleted permanently. This cannot be undone.")
            }
    }

    private var gridWithModifiers: some View {
        gridBody
            .frame(minWidth: 400)
            .onDrop(of: [.fileURL, .plainText], isTargeted: nil) { providers in
                guard let destPath = effectivePath else { return false }
                handleDrop(providers, destinationPath: destPath)
                return true
            }
            .contextMenu { gridContextMenu }
            .overlay { loadingOverlay }
            .task(id: "\(effectivePath ?? "")_\(folderChangeToken)_\(session.refreshGeneration)") {
                await loadCurrentLevel()
            }
            .onAppear {
                if selection.folder != effectivePath {
                    selection = SpectrumSession.Selection(folder: effectivePath)
                }
                if let sel = session.returnToSelection {
                    session.returnToSelection = nil
                    selectSingle(sel)
                }
            }
            .onChange(of: effectivePath) { _, _ in
                selection.folder = effectivePath
                if let sel = session.returnToSelection {
                    session.returnToSelection = nil
                    selectedItemIds = [sel]
                    lastSelectedId = sel
                } else {
                    selectedItemIds = []
                    lastSelectedId = nil
                }
                isMounting = false
                isLoading = true
                displayPhotos = []
                scannedSubfolders = []
            }
            .onReceive(NotificationCenter.default.publisher(for: FolderMonitor.folderDidChange)) { note in
                guard let changedPath = note.userInfo?["path"] as? String,
                      let ep = effectivePath,
                      ep.hasPrefix(changedPath) || changedPath.hasPrefix(ep)
                else { return }
                folderChangeToken += 1
            }
    }

    @ViewBuilder
    private var gridContextMenu: some View {
        Button("New Folder") {
            Task { await createNewFolder() }
        }
        if let item = clipboard.content {
            Divider()
            Button("Paste \"\(item.name)\"") {
                Task { await performPaste() }
            }
        } else if let f = clipboard.files {
            Divider()
            Button("\(f.isCut ? "Move" : "Paste") \(f.count) Items") {
                Task { await performPasteFiles() }
            }
        }
        if let group = importModel.draggedGroup {
            Divider()
            let label = importModel.draggedGroupIsCut ? "Move" : "Paste"
            Button("\(label) \"\(group.folderName)\"") {
                let isCut = importModel.draggedGroupIsCut
                importModel.draggedGroup = nil
                importModel.draggedGroupIsCut = false
                if let destPath = effectivePath {
                    let bm = folder?.bookmarkData
                    Task {
                        await performGroupDrop(group: group, isCut: isCut,
                                               destinationPath: destPath, bookmarkData: bm)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var loadingOverlay: some View {
        if isMounting && displayPhotos.isEmpty && subfolders.isEmpty {
            ProgressView("Connecting…")
                .padding()
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var gridBody: some View {
        let flatItems = buildFlatItems()

        return GeometryReader { geo in
            let columnCount = max(1, Int((geo.size.width + 2) / 152))

            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: .sectionHeaders) {
                        subfolderSection
                        emptyPlaceholder
                        photoGridSection
                    }
                    .background {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                selectedItemIds = []
                                lastSelectedId = nil
                            }
                    }
                }
                .accessibilityIdentifier(AccessibilityID.photoGrid)
                .id(effectivePath)
                .onChange(of: lastSelectedId) { _, newId in
                    if let newId {
                        withAnimation { scrollProxy.scrollTo(newId, anchor: .center) }
                    }
                }
            }
            .onChange(of: geo.size, initial: true) { _, size in
                session.gridColumns = columnCount
                session.gridRows = max(1, Int(size.height / 152))
            }
            .focusedSceneValue(\.photoNavigation, textFocus.isTextInputActive ? nil : navigationAction(
                flatItems: flatItems, columnCount: columnCount, viewHeight: geo.size.height
            ))
            .focusedSceneValue(\.folderEditAction, currentFolderEditAction)
            .focusedSceneValue(\.deletePhotoAction,
                               !selectedItemIds.isEmpty && !textFocus.isTextInputActive
                               ? { triggerDeleteSelected() } : nil)
            .focusedSceneValue(\.selectAllAction,
                               textFocus.isTextInputActive ? nil : { selectAll(flatItems: flatItems) })
        }
    }

    @ViewBuilder
    private var subfolderSection: some View {
        if !subfolders.isEmpty {
            Section {
                LazyVGrid(columns: columns, spacing: 2) {
                    ForEach(subfolders) { info in
                        SubfolderTileView(
                            name: info.name,
                            path: info.path,
                            coverPath: info.coverPath,
                            coverDate: info.coverDate,
                            bookmarkData: folder?.bookmarkData,
                            isSelected: selectedItemIds.contains(info.path)
                        )
                        .id(info.path)
                        .onTapGesture {
                            handleTap(id: info.path, isFolder: true, event: NSApp.currentEvent)
                        }
                        .onDrop(of: [.fileURL, .plainText], isTargeted: nil) { providers in
                            handleDrop(providers, destinationPath: info.path)
                            return true
                        }
                        .contextMenu {
                            Button("Rename…") {
                                renamingInfo = info
                                renameText = info.name
                            }
                            Divider()
                            Button("Copy") {
                                clipboard.copy(path: info.path, bookmarkData: folder?.bookmarkData ?? Data())
                            }
                            Button("Cut") {
                                clipboard.cut(path: info.path, bookmarkData: folder?.bookmarkData ?? Data())
                            }
                            Divider()
                            Button("Show in Finder") {
                                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: info.path)
                            }
                            Button("Add to Import") {
                                importModel.openFolder(url: URL(fileURLWithPath: info.path))
                            }
                            Divider()
                            if selectedItemIds.contains(info.path) && selectedItemIds.count > 1 {
                                Button("Move \(selectedItemIds.count) Items to Trash", role: .destructive) {
                                    triggerDeleteSelected()
                                }
                            } else {
                                Button("Move to Trash", role: .destructive) {
                                    subfolderToDelete = info
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 2)
            } header: {
                TimelineSectionHeader(localizedLabel: "Folders", count: subfolders.count, unit: .folders)
            }
        }
    }

    @ViewBuilder
    private var emptyPlaceholder: some View {
        if displayPhotos.isEmpty && subfolders.isEmpty && !isLoading {
            ContentUnavailableView(
                "No Photos",
                systemImage: "photo.on.rectangle.angled",
                description: Text("This folder has no photos.")
            )
            .frame(maxWidth: .infinity, minHeight: 200)
        }
    }

    private var photoGridSection: some View {
        LazyVGrid(columns: columns, spacing: 2) {
            ForEach(displayPhotos) { item in
                PhotoThumbnailView(
                    item: session.project(item),
                    isSelected: selectedItemIds.contains(item.filePath),
                    folderBookmarkData: folder?.bookmarkData
                )
                .id(item.filePath)
                .onTapGesture {
                    handleTap(id: item.filePath, isFolder: false, event: NSApp.currentEvent)
                }
                .contextMenu {
                    if selectedItemIds.contains(item.filePath) && selectedItemIds.count > 1 {
                        let count = selectedItemIds.count
                        let bm = folder?.bookmarkData ?? Data()
                        let paths = Array(selectedItemIds)
                        Button("Copy \(count) Items") {
                            clipboard.copyFiles(paths: paths, bookmarkData: bm)
                        }
                        Button("Cut \(count) Items") {
                            clipboard.cutFiles(paths: paths, bookmarkData: bm)
                        }
                        Divider()
                        Button("Show in Finder") {
                            for path in paths {
                                NSWorkspace.shared.selectFile(path, inFileViewerRootedAtPath: "")
                            }
                        }
                        Divider()
                        Button("Move \(count) Items to Trash", role: .destructive) {
                            triggerDeleteSelected()
                        }
                    } else {
                        PhotoContextMenu(
                            item: item,
                            bookmarkData: folder?.bookmarkData,
                            allFolders: Array(allFolders),
                            onDelete: { itemToDelete = item }, clipboard: clipboard
                        )
                    }
                }
            }
        }
        .padding(.horizontal, 2)
    }

    // MARK: - Filesystem loading

    private func loadCurrentLevel() async {
        guard let folder else { return }
        isLoading = true

        if !NetworkVolumeService.isVolumeMounted(path: folder.path) {
            isMounting = true
            _ = await NetworkVolumeService.ensureMounted(folder: folder)
            isMounting = false
        }

        let currentPath = effectivePath ?? folder.path
        let bookmarkData = folder.bookmarkData

        let (items, subs) = await Task.detached(priority: .userInitiated) {
            let items = FolderReader.listLevel(folderPath: currentPath, bookmarkData: bookmarkData)
            let subs = FolderReader.listSubfolders(folderPath: currentPath, bookmarkData: bookmarkData)
            return (items, subs)
        }.value

        guard !Task.isCancelled else { return }

        displayPhotos = items.filter { !$0.isLivePhotoMov }
        scannedSubfolders = subs
            .map { SubfolderInfo(name: $0.name, path: $0.path, coverPath: $0.coverPath, coverDate: $0.coverDate) }
            .sorted { subfoldersAreInOrder($0, $1) }
        if selection.folder == currentPath {
            session.gridOrder = buildFlatItems()
            selectedItemIds.formIntersection(session.gridOrder)
            if let id = lastSelectedId, !selectedItemIds.contains(id) { lastSelectedId = nil }
        }
        isLoading = false
    }

    // MARK: - Flat item list for navigation

    private func buildFlatItems() -> [String] {
        var items: [String] = subfolders.map(\.path)
        items.append(contentsOf: displayPhotos.map(\.filePath))
        return items
    }

    // MARK: - Navigation

    private func navigationAction(flatItems: [String], columnCount: Int, viewHeight: CGFloat) -> PhotoNavigationAction {
        let rowsPerPage = max(1, Int(viewHeight / 152))
        let pageSize = rowsPerPage * columnCount
        return PhotoNavigationAction(
            navigateLeft:  { navigate(by: -1, in: flatItems) },
            navigateRight: { navigate(by:  1, in: flatItems) },
            navigateUp:    { navigate(by: -columnCount, in: flatItems, clamp: false) },
            navigateDown:  { navigate(by:  columnCount, in: flatItems, clamp: false) },
            pageUp:        { navigate(by: -pageSize, in: flatItems) },
            pageDown:      { navigate(by:  pageSize, in: flatItems) },
            enter:         { activateSelection() }
        )
    }

    private func navigate(by offset: Int, in flatItems: [String], clamp: Bool = true) {
        selection.move(by: offset, in: flatItems, clamp: clamp)
    }

    private func selectSingle(_ id: String) {
        selection.replace([id])
    }

    private func selectAll(flatItems: [String]) {
        guard !flatItems.isEmpty else { return }
        selection.replace(flatItems)
    }

    private func activateSelection() {
        guard let id = lastSelectedId else { return }
        if let sf = subfolders.first(where: { $0.path == id }) {
            onNavigateToSubfolder?(sf.path)
        } else if let item = displayPhotos.first(where: { $0.filePath == id }) {
            onDoubleClick?(item)
        }
    }

    private func handleTap(id: String, isFolder: Bool, event: NSEvent?) {
        let cmd = event?.modifierFlags.contains(.command) ?? false
        let shift = event?.modifierFlags.contains(.shift) ?? false

        if !cmd && !shift {
            if selectedItemIds == [id] {
                activateItem(id: id)
                return
            }
            selectSingle(id)
        } else if cmd {
            selection.toggle(id)
        } else if shift {
            selection.extend(to: id, in: buildFlatItems())
        }
    }

    private func activateItem(id: String) {
        if let sf = subfolders.first(where: { $0.path == id }) {
            onNavigateToSubfolder?(sf.path)
        } else if let item = displayPhotos.first(where: { $0.filePath == id }) {
            onDoubleClick?(item)
        }
    }

    private func presentRequest(_ request: WindowSession.GridRequest) {
        guard let window = owner.anchor?.window, effectivePath == request.folder,
              selectedItemIds == request.selection else {
            owner.gridRequest = nil
            return
        }
        if request.action == "trash" {
            owner.gridRequest = nil
            triggerDeleteSelected()
            return
        }
        let alert = NSAlert()
        let paths = request.selection.sorted()
        let paste = request.action == "paste"
        let operation = paste && request.cutting == true ? "move" : request.action
        alert.messageText = "Spectrum Automation — \(operation)"
        alert.informativeText = (paste ? "Destination: \(request.folder)\n" : "")
            + (paste ? request.pastePaths ?? [] : paths).joined(separator: "\n")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Continue")
        alert.beginSheetModal(for: window) { response in
            Task { @MainActor in
                guard owner.gridRequest == request else { return }
                owner.gridRequest = nil
                guard response == .alertSecondButtonReturn, effectivePath == request.folder,
                      selectedItemIds == request.selection else { return }
                if paste {
                    guard clipboard.files?.paths == request.pastePaths,
                          clipboard.files?.isCut == request.cutting else { return }
                    await performPasteFiles()
                } else if request.action == "cut" {
                    clipboard.cutFiles(paths: paths, bookmarkData: folder?.bookmarkData ?? Data())
                } else {
                    clipboard.copyFiles(paths: paths, bookmarkData: folder?.bookmarkData ?? Data())
                }
            }
        }
    }

    private func triggerDeleteSelected() {
        let selItems = displayPhotos.filter { selectedItemIds.contains($0.filePath) }
        let selFolders = subfolders.filter { selectedItemIds.contains($0.path) }
        let totalCount = selItems.count + selFolders.count
        if totalCount == 0 { return }
        if totalCount == 1 && selFolders.count == 1 {
            subfolderToDelete = selFolders.first
        } else if totalCount == 1 && selItems.count == 1 {
            itemToDelete = selItems.first
        } else {
            itemsToDelete = selItems
            foldersToDelete = selFolders
        }
    }

    // MARK: - Folder operations

    private func createNewFolder() async {
        guard let destPath = effectivePath else { return }
        let base = URL(fileURLWithPath: destPath)
        var name = "untitled folder"
        var dst = base.appendingPathComponent(name)
        var counter = 2
        let rootURL = (folder?.bookmarkData).flatMap { try? BookmarkService.resolveBookmark($0) }
        let started = rootURL?.startAccessingSecurityScopedResource() ?? false
        defer { if started { rootURL?.stopAccessingSecurityScopedResource() } }
        while FileManager.default.fileExists(atPath: dst.path) {
            name = "untitled folder \(counter)"
            dst = base.appendingPathComponent(name)
            counter += 1
        }
        do {
            try AutomationRoot(destPath).createFolder(name)
            await loadCurrentLevel()
            let newPath = dst.path
            selectSingle(newPath)
            if let info = subfolders.first(where: { $0.path == newPath }) {
                renamingInfo = info
                renameText = info.name
            }
        } catch {
            errorMessage = fileErrorMessage(error)
        }
    }

    private func performRename(info: SubfolderInfo, newName: String) async {
        guard !newName.isEmpty, newName != info.name else { return }
        let src = URL(fileURLWithPath: info.path)
        let parent = src.deletingLastPathComponent()
        do {
            try BookmarkService.withScopeIfAvailable(folder?.bookmarkData) {
                try AutomationRoot(parent.path).renameFolder(info.name, to: newName)
            }
            await loadCurrentLevel()
        } catch {
            errorMessage = fileErrorMessage(error)
        }
    }

    private func performPasteAny() async {
        if let group = importModel.draggedGroup,
           let destPath = effectivePath {
            let isCut = importModel.draggedGroupIsCut
            importModel.draggedGroup = nil
            importModel.draggedGroupIsCut = false
            await performGroupDrop(group: group, isCut: isCut, destinationPath: destPath,
                                   bookmarkData: folder?.bookmarkData)
            return
        }
        if clipboard.files != nil { await performPasteFiles() } else { await performPaste() }
    }

    private func performPaste() async {
        guard let item = clipboard.content,
              let destPath = effectivePath else { return }

        // bookmark 失效／缺失時退回直接路徑存取（app 未沙盒化）
        let srcRootURL = try? BookmarkService.resolveBookmark(item.bookmarkData)
        let dstRootURL = (folder?.bookmarkData).flatMap { try? BookmarkService.resolveBookmark($0) }

        let src = URL(fileURLWithPath: item.sourcePath)
        let dst = URL(fileURLWithPath: destPath).appendingPathComponent(src.lastPathComponent)
        let crossScope = srcRootURL?.standardizedFileURL != dstRootURL?.standardizedFileURL

        let srcStarted = srcRootURL?.startAccessingSecurityScopedResource() ?? false
        let dstStarted = crossScope ? (dstRootURL?.startAccessingSecurityScopedResource() ?? false) : false
        defer {
            if srcStarted { srcRootURL?.stopAccessingSecurityScopedResource() }
            if dstStarted { dstRootURL?.stopAccessingSecurityScopedResource() }
        }

        guard !FileManager.default.fileExists(atPath: dst.path) else {
            errorMessage = String(localized: "\"\(src.lastPathComponent)\" already exists in this folder.")
            return
        }

        do {
            if item.isCut {
                if crossScope {
                    try FileManager.default.copyItem(at: src, to: dst)
                    do {
                        try FileManager.default.removeItem(at: src)
                    } catch {
                        try? FileManager.default.removeItem(at: dst)
                        throw error
                    }
                } else {
                    try FileManager.default.moveItem(at: src, to: dst)
                }
                clipboard.clear()
            } else {
                try FileManager.default.copyItem(at: src, to: dst)
            }
            await loadCurrentLevel()
        } catch {
            errorMessage = fileErrorMessage(error)
        }
    }

    private func performPasteFiles() async {
        guard let item = clipboard.files,
              let destPath = effectivePath else { return }

        // bookmark 失效／缺失時退回直接路徑存取（app 未沙盒化）
        let srcRootURL = try? BookmarkService.resolveBookmark(item.bookmarkData)
        let dstRootURL = (folder?.bookmarkData).flatMap { try? BookmarkService.resolveBookmark($0) }

        let crossScope = srcRootURL?.standardizedFileURL != dstRootURL?.standardizedFileURL
        let srcStarted = srcRootURL?.startAccessingSecurityScopedResource() ?? false
        let dstStarted = crossScope ? (dstRootURL?.startAccessingSecurityScopedResource() ?? false) : false
        defer {
            if srcStarted { srcRootURL?.stopAccessingSecurityScopedResource() }
            if dstStarted { dstRootURL?.stopAccessingSecurityScopedResource() }
        }

        var encounteredError: Error?
        for path in item.paths {
            let src = URL(fileURLWithPath: path)
            let dst = URL(fileURLWithPath: destPath).appendingPathComponent(src.lastPathComponent)
            guard !FileManager.default.fileExists(atPath: dst.path) else { continue }
            do {
                if item.isCut {
                    if crossScope {
                        try FileManager.default.copyItem(at: src, to: dst)
                        do { try FileManager.default.removeItem(at: src) } catch {
                            try? FileManager.default.removeItem(at: dst)
                            throw error
                        }
                    } else {
                        try FileManager.default.moveItem(at: src, to: dst)
                    }
                } else {
                    try FileManager.default.copyItem(at: src, to: dst)
                }
            } catch {
                encounteredError = error
            }
        }

        if item.isCut { clipboard.clear() }
        await loadCurrentLevel()
        if let err = encounteredError { errorMessage = fileErrorMessage(err) }
    }

    private func handleDrop(_ providers: [NSItemProvider], destinationPath: String) {
        // bookmark 可能為 nil 或已失效——不在此擋下，讓 perform* 以直接
        // 路徑存取退路處理（app 未沙盒化）；原本靜默 return 會讓拖放
        // 看起來完全沒反應
        let bm = folder?.bookmarkData

        let isGroupDrop = providers.contains {
            $0.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
        }
        if isGroupDrop, let group = importModel.draggedGroup {
            let isCut = importModel.draggedGroupIsCut
            importModel.draggedGroup = nil
            importModel.draggedGroupIsCut = false
            // Import group 一律進目前瀏覽中的資料夾，忽略 drop 落在哪個
            // subfolder tile 上 — 與 drop 到空白處行為一致（畫面被 tile
            // 填滿時才有辦法操作）
            let dest = effectivePath ?? destinationPath
            Task {
                await performGroupDrop(group: group, isCut: isCut,
                                       destinationPath: dest, bookmarkData: bm)
            }
            return
        }
        importModel.draggedGroup = nil
        importModel.draggedGroupIsCut = false

        for provider in providers {
            provider.loadObject(ofClass: NSURL.self) { object, _ in
                guard let srcURL = object as? URL else { return }
                Task { @MainActor in
                    await performDropCopy(srcURL: srcURL, destinationPath: destinationPath, bookmarkData: bm)
                }
            }
        }
    }

    private func performGroupDrop(group: ImportDateGroup, isCut: Bool,
                                   destinationPath: String, bookmarkData: Data?) async {
        // Bookmark 能解析就帶 security scope；失效／缺失時退回直接路徑
        // 存取（app 未沙盒化，直接寫入即可）——書籤過期不該讓匯入整個
        // 卡死在 "Cannot access folder"
        let dstRootURL = bookmarkData.flatMap { try? BookmarkService.resolveBookmark($0) }
        if dstRootURL == nil {
            guard FileManager.default.isWritableFile(atPath: destinationPath) else {
                errorMessage = String(localized: "Cannot access folder. Remove and re-add it in the sidebar.")
                return
            }
            Log.bookmark.warning("[import] destination bookmark unavailable — using direct path \(destinationPath, privacy: .public)")
        }
        let srcURL = importModel.sourceURL
        let srcScopeStarted = srcURL?.startAccessingSecurityScopedResource() ?? false
        let dstStarted = dstRootURL?.startAccessingSecurityScopedResource() ?? false

        let folderURL = URL(fileURLWithPath: destinationPath).appendingPathComponent(group.folderName)

        let taskLabel = "\(isCut ? "Moving" : "Copying") \(group.folderName)"
        let progressOwner = importModel
        let taskId = importModel.beginImportTask(label: taskLabel, total: group.items.count)

        // 整批在單一背景 task 內複製：原本逐檔 await Task.detached 會讓每個
        // 檔案都等 MainActor 一輪 runloop（實測僅 ~12 檔/秒），大量檔案時
        // 匯入慢到像沒有動作。進度以 ~100ms 節流回報。
        let itemURLs = group.items.map(\.url)
        let throttleMs = AppLaunchArgs.shared.importThrottleMs
        let (processedURLs, encounteredError): (Set<URL>, Error?) = await Task.detached {
            let fm = FileManager.default
            var processed = Set<URL>()
            var firstError: Error?
            var lastReport = ContinuousClock.now
            for (index, url) in itemURLs.enumerated() {
                do {
                    if !fm.fileExists(atPath: folderURL.path) {
                        try fm.createDirectory(at: folderURL, withIntermediateDirectories: true)
                    }
                    let dst = folderURL.appendingPathComponent(url.lastPathComponent)
                    // 目的地已存在的檔案跳過，且不視為已處理（cut 時不移除來源）
                    if !fm.fileExists(atPath: dst.path) {
                        if isCut {
                            try fm.moveItem(at: url, to: dst)
                        } else {
                            try fm.copyItem(at: url, to: dst)
                        }
                        processed.insert(url)
                    }
                } catch {
                    firstError = firstError ?? error
                }
                // 每 10 檔睡一次（10×ms）：短 sleep 會被 timer coalescing
                // 放大數十倍，逐檔睡會讓測試的節流時間完全失準
                if let throttleMs, index % 10 == 9 {
                    try? await Task.sleep(for: .milliseconds(throttleMs * 10))
                }
                if ContinuousClock.now - lastReport > .milliseconds(100) {
                    lastReport = .now
                    let done = processed.count
                    Task { @MainActor in
                        progressOwner.updateImportTask(taskId, done: done)
                    }
                }
            }
            return (processed, firstError)
        }.value
        if srcScopeStarted { srcURL?.stopAccessingSecurityScopedResource() }
        if dstStarted { dstRootURL?.stopAccessingSecurityScopedResource() }

        importModel.finishImportTask(taskId)

        if let error = encounteredError {
            errorMessage = fileErrorMessage(error)
        } else {
            if isCut { importModel.removeItems(processedURLs) }
            folderChangeToken += 1
        }
    }

    private func performDropCopy(srcURL: URL, destinationPath: String, bookmarkData: Data?) async {
        let dst = URL(fileURLWithPath: destinationPath).appendingPathComponent(srcURL.lastPathComponent)
        // 同 performGroupDrop：bookmark 失效／缺失時退回直接路徑存取
        let dstRootURL = bookmarkData.flatMap { try? BookmarkService.resolveBookmark($0) }
        if dstRootURL == nil {
            guard FileManager.default.isWritableFile(atPath: destinationPath) else {
                errorMessage = String(localized: "Cannot access folder. Remove and re-add it in the sidebar.")
                return
            }
            Log.bookmark.warning("[drop] destination bookmark unavailable — using direct path \(destinationPath, privacy: .public)")
        }
        let dstStarted = dstRootURL?.startAccessingSecurityScopedResource() ?? false
        let srcStarted = srcURL.startAccessingSecurityScopedResource()
        let srcName = srcURL.lastPathComponent

        let copyResult: Result<Void, Error> = await Task.detached {
            let fm = FileManager.default
            guard !fm.fileExists(atPath: dst.path) else {
                return .failure(CocoaError(.fileWriteFileExists))
            }
            do {
                try fm.copyItem(at: srcURL, to: dst)
                return .success(())
            } catch {
                return .failure(error)
            }
        }.value

        if dstStarted { dstRootURL?.stopAccessingSecurityScopedResource() }
        if srcStarted { srcURL.stopAccessingSecurityScopedResource() }

        switch copyResult {
        case .success:
            folderChangeToken += 1
        case .failure(let error):
            if (error as? CocoaError)?.code == .fileWriteFileExists {
                errorMessage = String(localized: "\"\(srcName)\" already exists in this folder.")
            } else {
                errorMessage = fileErrorMessage(error)
            }
        }
    }

    private func performTrashSubfolder(info: SubfolderInfo) async {
        let url = URL(fileURLWithPath: info.path)
        do {
            try BookmarkService.withScopeIfAvailable(folder?.bookmarkData) {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
            clearSubfolderSelection(info)
            await loadCurrentLevel()
        } catch {
            // trashItem fails on volumes without Trash support — queue for explicit
            // permanent-delete confirmation instead of deleting silently.
            permanentDeleteFolders.append(info)
        }
    }

    private func performTrash(item: PhotoItem) {
        let url = URL(fileURLWithPath: item.filePath)
        let bm = item.resolveBookmarkData(from: Array(allFolders)) ?? folder?.bookmarkData
        do {
            try BookmarkService.withScopeIfAvailable(bm) {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            }
            removeItemFromLocalState(item)
        } catch {
            // trashItem fails on volumes without Trash support — queue for explicit
            // permanent-delete confirmation instead of deleting silently.
            permanentDeleteItems.append(item)
        }
    }

    /// Remove a trashed/deleted photo from local view state (no DB to update).
    private func removeItemFromLocalState(_ item: PhotoItem) {
        displayPhotos.removeAll { $0.filePath == item.filePath }
        selectedItemIds.remove(item.filePath)
        if lastSelectedId == item.filePath { lastSelectedId = selectedItemIds.first }
    }

    private func clearSubfolderSelection(_ info: SubfolderInfo) {
        selectedItemIds.remove(info.path)
        if lastSelectedId == info.path {
            lastSelectedId = selectedItemIds.first
        }
    }

    /// User-confirmed permanent deletion for items that could not be moved to the Trash.
    private func performPermanentDelete(items: [PhotoItem], folders foldersToRemove: [SubfolderInfo]) async {
        var encounteredError: Error?

        for item in items {
            let url = URL(fileURLWithPath: item.filePath)
            let bm = item.resolveBookmarkData(from: Array(allFolders)) ?? folder?.bookmarkData
            do {
                try BookmarkService.withScopeIfAvailable(bm) {
                    try FileManager.default.removeItem(at: url)
                }
                removeItemFromLocalState(item)
            } catch {
                encounteredError = error
            }
        }

        if !foldersToRemove.isEmpty {
            BookmarkService.withScopeIfAvailable(folder?.bookmarkData) {
                for info in foldersToRemove {
                    do {
                        try FileManager.default.removeItem(at: URL(fileURLWithPath: info.path))
                        clearSubfolderSelection(info)
                    } catch {
                        encounteredError = error
                    }
                }
            }
            await loadCurrentLevel()
        }

        if let err = encounteredError { errorMessage = fileErrorMessage(err) }
    }

    private func subfoldersAreInOrder(_ a: SubfolderInfo, _ b: SubfolderInfo) -> Bool {
        switch (a.coverDate, b.coverDate) {
        case let (ad?, bd?): return ad == bd ? a.name < b.name : ad > bd
        case (nil, _?): return false
        case (_?, nil): return true
        case (nil, nil): return a.name < b.name
        }
    }

    private func fileErrorMessage(_ error: Error) -> String {
        let nsError = error as NSError
        let isPermission = (nsError.domain == NSCocoaErrorDomain &&
            (nsError.code == NSFileWriteNoPermissionError ||
             nsError.code == NSFileReadNoPermissionError)) ||
            (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(EACCES))
        if isPermission {
            return String(localized: "Write permission denied. Remove and re-add this folder in the sidebar to enable write operations.")
        }
        return error.localizedDescription
    }
}

// MARK: - SubfolderTileView

private struct SubfolderTileView: View {
    let name: String
    let path: String
    let coverPath: String?
    let coverDate: Date?
    let bookmarkData: Data?
    var isSelected: Bool = false

    @State private var coverImage: NSImage?

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    var body: some View {
        ZStack(alignment: .bottom) {
            if let coverImage {
                // HDR-aware：HLG 封面縮圖需要 EDR 路徑，SwiftUI Image 會壓暗
                HDRThumbnailImageView(
                    image: coverImage,
                    video: coverPath.map { URL(fileURLWithPath: $0).isVideoFile } ?? false
                )
                    .frame(height: 150)
                    .clipped()
            } else {
                Image(systemName: "folder.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                    .frame(height: 150)
                    .frame(maxWidth: .infinity)
                    .background(.quaternary.opacity(0.3))
            }

            VStack(spacing: 1) {
                Text(name)
                    .font(.caption.bold())
                    .lineLimit(1)
                if let coverDate {
                    Text(Self.dateFormatter.string(from: coverDate))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity)
            .background(.ultraThinMaterial)
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isSelected ? Color.accentColor : .clear, lineWidth: 3)
        )
        .task(id: coverPath) {
            guard let coverPath else { return }
            if let cached = ThumbnailService.shared.cachedThumbnail(for: coverPath) {
                coverImage = cached
            } else {
                coverImage = await ThumbnailService.shared.thumbnail(for: coverPath, bookmarkData: bookmarkData)
            }
        }
    }
}

// MARK: - PhotoContextMenu

struct PhotoContextMenu: View {
    let item: PhotoItem
    var bookmarkData: Data? = nil
    var allFolders: [ScannedFolder] = []
    var onDelete: (() -> Void)? = nil
    let clipboard: FolderClipboard

    var body: some View {
        Button("Copy") {
            clipboard.copy(path: item.filePath, bookmarkData: bookmarkData ?? Data())
        }
        Button("Cut") {
            clipboard.cut(path: item.filePath, bookmarkData: bookmarkData ?? Data())
        }
        Divider()
        Button("Show in Finder") {
            NSWorkspace.shared.selectFile(item.filePath, inFileViewerRootedAtPath: "")
        }
        Divider()
        Button("Share...") { shareFile() }
        Divider()
        Button("Move to Trash", role: .destructive) { onDelete?() }
    }

    private func shareFile() {
        let url = URL(fileURLWithPath: item.filePath)
        let bm = item.resolveBookmarkData(from: allFolders) ?? bookmarkData
        var scopeURL: URL?
        if let bm, let resolved = try? BookmarkService.resolveBookmark(bm) {
            scopeURL = resolved
            _ = resolved.startAccessingSecurityScopedResource()
        }
        guard let window = NSApp.keyWindow,
              let contentView = window.contentView else {
            if let scopeURL { scopeURL.stopAccessingSecurityScopedResource() }
            return
        }
        let picker = NSSharingServicePicker(items: [url])
        picker.show(relativeTo: .zero, of: contentView, preferredEdge: .minY)
        if let scopeURL {
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
                scopeURL.stopAccessingSecurityScopedResource()
            }
        }
    }
}
