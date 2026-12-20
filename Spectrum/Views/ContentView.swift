import SwiftUI
import SwiftData

enum SidebarItem: Hashable {
    case folder(ScannedFolder)
    case subfolder(ScannedFolder, String)  // (root folder for bookmark, subfolder path)

    func hash(into hasher: inout Hasher) {
        switch self {
        case .folder(let f): hasher.combine("folder"); hasher.combine(f.persistentModelID)
        case .subfolder(let f, let path): hasher.combine("subfolder"); hasher.combine(f.persistentModelID); hasher.combine(path)
        }
    }

    static func == (lhs: SidebarItem, rhs: SidebarItem) -> Bool {
        switch (lhs, rhs) {
        case (.folder(let a), .folder(let b)): return a.persistentModelID == b.persistentModelID
        case (.subfolder(let a, let ap), .subfolder(let b, let bp)): return a.persistentModelID == b.persistentModelID && ap == bp
        default: return false
        }
    }
}

// FocusedValues for photo navigation from menu commands
struct PhotoNavigationAction {
    let navigateLeft: () -> Void
    let navigateRight: () -> Void
    let navigateUp: () -> Void
    let navigateDown: () -> Void
    let pageUp: () -> Void
    let pageDown: () -> Void
    let enter: () -> Void
}

struct PhotoNavigationKey: FocusedValueKey {
    typealias Value = PhotoNavigationAction
}

struct AddFolderActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

/// Actions for keyboard-driven folder clipboard (Cmd+C / Cmd+X / Cmd+V).
/// Each closure is nil when the action is not currently applicable.
struct FolderEditAction {
    var copy: (() -> Void)?
    var cut: (() -> Void)?
    var paste: (() -> Void)?
}

struct FolderEditActionKey: FocusedValueKey {
    typealias Value = FolderEditAction
}

struct DeletePhotoActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

struct SelectAllActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

struct MpvPlayPauseKey: FocusedValueKey {
    typealias Value = () -> Void
}

struct VideoControllerKey: FocusedValueKey {
    typealias Value = VideoController
}

extension FocusedValues {
    var videoController: VideoController? {
        get { self[VideoControllerKey.self] }
        set { self[VideoControllerKey.self] = newValue }
    }
    var photoNavigation: PhotoNavigationAction? {
        get { self[PhotoNavigationKey.self] }
        set { self[PhotoNavigationKey.self] = newValue }
    }
    var addFolderAction: (() -> Void)? {
        get { self[AddFolderActionKey.self] }
        set { self[AddFolderActionKey.self] = newValue }
    }
    var folderEditAction: FolderEditAction? {
        get { self[FolderEditActionKey.self] }
        set { self[FolderEditActionKey.self] = newValue }
    }
    var deletePhotoAction: (() -> Void)? {
        get { self[DeletePhotoActionKey.self] }
        set { self[DeletePhotoActionKey.self] = newValue }
    }
    var selectAllAction: (() -> Void)? {
        get { self[SelectAllActionKey.self] }
        set { self[SelectAllActionKey.self] = newValue }
    }
    var videoPlayPause: (() -> Void)? {
        get { self[MpvPlayPauseKey.self] }
        set { self[MpvPlayPauseKey.self] = newValue }
    }
}

/// Untracked box for storing the opaque NSEvent monitor token outside of
/// `@Observable` synthesis and off the main actor.
private final class MonitorBox: @unchecked Sendable {
    var value: Any?
}

/// Bridges NSEvent Escape key presses into SwiftUI via an observable toggle.
@Observable
@MainActor
private final class EscapeKeyMonitor {
    var escaped = false
    // Stored as a nonisolated-safe wrapper to avoid @Observable macro conflicts
    // with @MainActor on mutable stored properties.
    private let monitorBox = MonitorBox()

    func start() {
        guard monitorBox.value == nil else { return }
        monitorBox.value = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return event }
            // Yield to active text input (rename box, search field) — Escape
            // there means "cancel editing / clear field", not "navigate back".
            if TextInputFocusMonitor.isTextInput(event.window?.firstResponder) {
                return event
            }
            Task { @MainActor [weak self] in
                self?.escaped.toggle()
            }
            return nil
        }
    }

    deinit {
        if let monitor = monitorBox.value { NSEvent.removeMonitor(monitor) }
    }
}

private struct SessionAnchor: NSViewRepresentable {
    let owner: WindowSession
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        owner.anchor = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {}
}

struct ContentView: View {
    @Environment(\.controlActiveState) private var windowActivity
    private var selectedSidebarItem: SidebarItem? {
        get {
            let state = windowSession.host.session
            guard let root = allFolders.first(where: { $0.path == state.sidebarRoot }),
                  let path = state.selection.folder else { return nil }
            return path == root.path ? .folder(root) : .subfolder(root, path)
        }
        nonmutating set {
            switch newValue {
            case .folder(let folder): windowSession.host.session.browse(root: folder.path, folder: folder.path)
            case .subfolder(let root, let path): windowSession.host.session.browse(root: root.path, folder: path)
            case nil: windowSession.host.session.browse(root: nil, folder: nil)
            }
        }
    }
    private var selectedPhoto: PhotoItem? {
        guard let path = windowSession.host.session.selection.anchor,
              let item = windowSession.host.session.flatPhotos.first(where: { $0.filePath == path }) else { return nil }
        return windowSession.host.session.project(item)
    }
    private var detailPhoto: PhotoItem? {
        get { windowSession.host.session.detail }
        nonmutating set {
            windowSession.present(newValue, bookmark: newValue?.resolveBookmarkData(from: allFolders))
        }
    }
    private var importModel: ImportPanelModel { windowSession.imports }
    @State private var isFullScreen = false
    @State private var windowSession = WindowSession()
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @State private var savedColumnVisibility = NavigationSplitViewVisibility.all
    @State private var thumbnailCacheState = ThumbnailCacheState.shared
    @State private var escapeMonitor = EscapeKeyMonitor()
    // 文字輸入作用中時停用 detail view 的方向鍵導航（見 PhotoGridView 同名屬性）
    private let textFocus = TextInputFocusMonitor.shared

    @AppStorage("appearanceMode") private var defaultTheme: String = "system"
    @AppStorage("preferredBufferDuration") private var defaultBuffer = 5.0
    @AppStorage("showDiagBadge") private var defaultDiagnostics = true
    private var appearanceMode: String { windowSession.host.session.theme ?? defaultTheme }
    @AppStorage("lastFolderPath") private var lastFolderPath: String = ""
    @AppStorage("lastSubfolderPath") private var lastSubfolderPath: String = ""

    @Query(sort: \ScannedFolder.sortOrder) private var allFolders: [ScannedFolder]

    private var detailNavigation: PhotoNavigationAction {
        let current = detailPhoto
        return PhotoNavigationAction(
            navigateLeft: {
                if let nav = windowSession.host.session.navigatePhoto(from: current, direction: -1) {
                    detailPhoto = nav
                }
            },
            navigateRight: {
                if let nav = windowSession.host.session.navigatePhoto(from: current, direction: 1) {
                    detailPhoto = nav
                }
            },
            navigateUp: {},
            navigateDown: {},
            pageUp: {},
            pageDown: {},
            enter: {}
        )
    }

    var body: some View {
        normalContent
        .background(SessionAnchor(owner: windowSession).frame(width: 0, height: 0))
        .onAppear {
            windowSession.host.session.mountedRoots = allFolders.map(\.path)
            windowSession.host.session.bufferSeconds = Int(defaultBuffer)
            windowSession.host.session.theme = defaultTheme
            windowSession.host.session.diagnostics = defaultDiagnostics
            windowSession.attach()
            escapeMonitor.start()
            // --import-source CLI 參數（e2e 測試）：直接開啟 import 來源
            if let src = AppLaunchArgs.shared.importSource {
                importModel.openFolder(url: src)
            }
        }
        .onChange(of: defaultBuffer) { _, value in windowSession.host.session.bufferSeconds = Int(value) }
        .onChange(of: defaultTheme) { _, value in windowSession.host.session.theme = value }
        .onChange(of: defaultDiagnostics) { _, value in windowSession.host.session.diagnostics = value }
        .onDisappear { windowSession.detach() }
        .alert("Could not save edits", isPresented: Binding(
            get: { windowSession.saveError != nil },
            set: { if !$0 { windowSession.saveError = nil } }
        )) { Button("OK") { windowSession.saveError = nil } }
        message: { Text(windowSession.saveError ?? "") }
        .onChange(of: windowActivity) { _, state in
            if state == .key { windowSession.attach() }
        }
        .onChange(of: escapeMonitor.escaped) { _, _ in handleEscape() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { _ in
            guard !isFullScreen else { return }
            savedColumnVisibility = columnVisibility
            isFullScreen = true
            // Force sidebar collapse — columnVisibility alone is unreliable on macOS
            if columnVisibility != .detailOnly {
                columnVisibility = .detailOnly
                NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil)
            }
            windowSession.host.session.inspectorVisible = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { notification in
            if let window = notification.object as? NSWindow {
                window.toolbar?.isVisible = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in
            guard isFullScreen else { return }
            isFullScreen = false
            columnVisibility = savedColumnVisibility
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { notification in
            if let window = notification.object as? NSWindow {
                window.toolbar?.isVisible = true
            }
        }
        .preferredColorScheme(appearanceMode == "light" ? .light : appearanceMode == "dark" ? .dark : nil)
        .environment(\.thumbnailCacheState, thumbnailCacheState)
        .onChange(of: selectedSidebarItem) { _, newItem in
            // Persist last browsed location
            switch newItem {
            case .folder(let f):
                lastFolderPath = f.path
                lastSubfolderPath = ""
            case .subfolder(let f, let sub):
                lastFolderPath = f.path
                lastSubfolderPath = sub
            case nil:
                break
            }
        }
        .onChange(of: importModel.sourceURL) { _, newURL in
            if newURL != nil { windowSession.host.session.importPanelVisible = true }
        }
        .task {
            // Start FSEvents monitoring for all folders
            for folder in allFolders {
                FolderMonitor.shared.startMonitoring(path: folder.path)
            }

            // Restore last browsed location
            if selectedSidebarItem == nil, !lastFolderPath.isEmpty,
               let folder = allFolders.first(where: { $0.path == lastFolderPath }) {
                if lastSubfolderPath.isEmpty {
                    selectedSidebarItem = .folder(folder)
                } else {
                    selectedSidebarItem = .subfolder(folder, lastSubfolderPath)
                }
            }
        }
        .onChange(of: allFolders.map(\.path)) { old, new in
            windowSession.host.session.mountedRoots = new
            let added = Set(new).subtracting(old)
            let removed = Set(old).subtracting(new)
            if let root = windowSession.host.session.sidebarRoot, removed.contains(root) { selectedSidebarItem = nil }
            for path in added { FolderMonitor.shared.startMonitoring(path: path) }
            for path in removed { FolderMonitor.shared.stopMonitoring(path: path) }
        }
    }

    @ViewBuilder
    private var normalContent: some View {
        HStack(spacing: 0) {
            NavigationSplitView(columnVisibility: $columnVisibility) {
                SidebarView(selection: Binding(get: { selectedSidebarItem }, set: { selectedSidebarItem = $0 }),
                            onImport: {
                                windowSession.host.session.importPanelVisible.toggle()
                                if windowSession.host.session.importPanelVisible { importModel.autoDetectSDCard() }
                            })
            } detail: {
                Group {
                    if !windowSession.host.session.searchText.isEmpty {
                        SearchResultsView(
                            owner: windowSession,
                            query: windowSession.host.session.searchText,
                            folders: allFolders,
                            onSelectPhoto: { item, folder in
                                windowSession.host.session.searchText = ""
                                selectedSidebarItem = .subfolder(folder, URL(fileURLWithPath: item.filePath).deletingLastPathComponent().path)
                                windowSession.host.session.returnToSelection = item.filePath
                                detailPhoto = item
                            },
                            onSelectFolder: { folder, path in
                                windowSession.host.session.searchText = ""
                                if path == folder.path {
                                    selectedSidebarItem = .folder(folder)
                                } else {
                                    selectedSidebarItem = .subfolder(folder, path)
                                }
                            }
                        )
                        .navigationTitle("Search: \(windowSession.host.session.searchText)")
                    } else if let item = detailPhoto {
                        photoDetail(item)
                            .toolbar {
                                ToolbarItem(placement: .navigation) {
                                    Button {
                                        windowSession.host.session.backToGrid()
                                    } label: {
                                        Label("Back", systemImage: "chevron.left")
                                    }
                                }
                                ToolbarItem {
                                    Button {
                                        enterFullScreen()
                                    } label: {
                                        Image(systemName: "arrow.up.left.and.arrow.down.right.square")
                                    }
                                    .help("Full Screen")
                                    .keyboardShortcut("f", modifiers: .command)
                                    .accessibilityIdentifier(AccessibilityID.fullScreenButton)
                                }
                            }
                    } else if case .subfolder(let folder, let subPath) = selectedSidebarItem {
                        gridContent
                            .toolbar {
                                ToolbarItem(placement: .navigation) {
                                    Button {
                                        navigateToParent(folder: folder, subPath: subPath)
                                    } label: {
                                        Label("Back", systemImage: "chevron.left")
                                    }
                                }
                            }
                    } else {
                        gridContent
                    }
                }
            }
            .searchable(text: $windowSession.host.session.searchText, placement: .toolbar, prompt: "Search photos & folders")
            .inspector(isPresented: $windowSession.host.session.inspectorVisible) {
                if let photo = detailPhoto ?? selectedPhoto {
                    let isHDR = windowSession.host.session.original(photo.filePath)?.isHDR == true
                    PhotoInfoPanel(item: photo, isHDR: isHDR, owner: windowSession)
                        .inspectorColumnWidth(min: 250, ideal: 300, max: 400)
                }
            }

            if windowSession.host.session.importPanelVisible {
                Divider()
                ImportPanelView(model: importModel) {
                    windowSession.host.session.importPanelVisible = false
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            TaskProgressBar()
        }
    }

    private func handleEscape() {
        if isFullScreen {
            exitFullScreen()
        } else if detailPhoto != nil {
            windowSession.host.session.backToGrid()
        } else if case .subfolder(let folder, let subPath) = selectedSidebarItem {
            navigateToParent(folder: folder, subPath: subPath)
        }
    }

    private func enterFullScreen() {
        NSApp.keyWindow?.toggleFullScreen(nil)
    }

    private func exitFullScreen() {
        guard let window = NSApp.keyWindow,
              window.styleMask.contains(.fullScreen) else { return }
        window.toggleFullScreen(nil)
    }

    private func navigateToParent(folder: ScannedFolder, subPath: String) {
        windowSession.host.session.returnToSelection = subPath
        let parentPath = URL(fileURLWithPath: subPath).deletingLastPathComponent().path
        if parentPath == folder.path || parentPath.count < folder.path.count {
            selectedSidebarItem = .folder(folder)
        } else {
            selectedSidebarItem = .subfolder(folder, parentPath)
        }
    }

    private func breadcrumb(root: String, current: String) -> String {
        let rootName = URL(fileURLWithPath: root).lastPathComponent
        let suffix = current.dropFirst(root.count)
        let components = suffix.split(separator: "/").map(String.init)
        return ([rootName] + components).joined(separator: " › ")
    }

    private func photoDetail(_ item: PhotoItem) -> some View {
        PhotoDetailView(
            windowSession: windowSession,
            photo: item
        )
        .focusedSceneValue(\.photoNavigation, textFocus.isTextInputActive ? nil : detailNavigation)
    }

    @ViewBuilder
    private var gridContent: some View {
        switch selectedSidebarItem {
        case .folder(let folder):
            PhotoGridView(
                onDoubleClick: { detailPhoto = $0 },
                onNavigateToSubfolder: { path in
                    selectedSidebarItem = .subfolder(folder, path)
                },
                folder: folder,
                owner: windowSession
            )
            .id(folder.path)   // 路徑改變時重建 view，讓 @Query predicate 更新
            .navigationTitle(URL(fileURLWithPath: folder.path).lastPathComponent)
        case .subfolder(let folder, let subPath):
            PhotoGridView(
                onDoubleClick: { detailPhoto = $0 },
                onNavigateToSubfolder: { path in
                    selectedSidebarItem = .subfolder(folder, path)
                },
                folder: folder,
                folderPath: subPath,
                owner: windowSession
            )
            .id(subPath)   // 路徑改變時重建 view，讓 @Query predicate 更新
            .navigationTitle(breadcrumb(root: folder.path, current: subPath))
        case nil:
            ContentUnavailableView(
                "Select a Folder",
                systemImage: "folder",
                description: Text("Choose a folder from the sidebar to browse photos.")
            )
            .accessibilityIdentifier(AccessibilityID.gridEmptyState)
        }
    }
}

/// 全視窗底部進度條：僅顯示 Remove / Reset 等 StatusBarModel 任務。
/// 縮圖掃描進度已移至 sidebar 底部。
private struct TaskProgressBar: View {
    @State private var statusModel = StatusBarModel.shared

    var body: some View {
        if statusModel.isVisible {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 8) {
                    if let task = statusModel.activeTasks.first {
                        if task.isDeterminate {
                            ProgressView(value: Double(task.done), total: Double(max(1, task.total)))
                                .progressViewStyle(.linear).frame(maxWidth: .infinity)
                        } else {
                            ProgressView().controlSize(.small).frame(width: 20)
                        }
                        Text(task.label).font(.caption2).foregroundStyle(.secondary)
                    } else if let msg = statusModel.doneMessage {
                        Text(msg).font(.caption2).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
            }
            .background(.bar)
        }
    }
}
