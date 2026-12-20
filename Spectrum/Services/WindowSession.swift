import AppKit
import Foundation
import Observation

#if !SPECTRUM_CLI
  @Observable
#endif
@MainActor
final class WindowSession {
  var host = SessionHost(isWindow: true)
  #if !SPECTRUM_CLI && !SESSION_SMOKE
    let imports = ImportPanelModel()
    let files = FolderClipboard()
    @ObservationIgnored weak var anchor: NSView?
    struct GridRequest: Equatable {
      let id = UUID()
      let action: String
      let folder: String
      let selection: Set<String>
      let pastePaths: [String]?
      let cutting: Bool?
    }
    var gridRequest: GridRequest?

    // Address only the granted window. Never dispatch arbitrary keys, clicks or selectors.
    private func desktopAction(_ action: String) throws -> JSONObject {
      guard host.isWindow, let view = anchor?.window?.contentView, let window = view.window else {
        throw SessionError("A live Spectrum window is required")
      }
      let session = host.session
      switch action {
      case "fullscreen", "exitFullscreen":
        if window.styleMask.contains(.fullScreen) != (action == "fullscreen") {
          window.toggleFullScreen(nil)
        }
      case "expandImports", "collapseImports":
        imports.expandAll = action == "expandImports"
        imports.expandCollapseToken &+= 1
      case "closeImports":
        imports.close()
        host.session.importPanelVisible = false
      case "reveal", "share":
        let paths = session.detail.map { [$0.filePath] } ?? session.selection.paths.sorted()
        guard !paths.isEmpty, paths.count <= 500,
          paths.allSatisfy({ path in
            host.reads.contains { (try? $0.access(path, checkOnly: true)) != nil }
          })
        else { throw SessionError("Select authorized media first") }
        let urls = paths.map { URL(fileURLWithPath: $0) }
        if action == "reveal" {
          NSWorkspace.shared.activateFileViewerSelecting(urls)
        } else {
          NSSharingServicePicker(items: urls).show(
            relativeTo: .zero, of: view, preferredEdge: .minY)
          return ["requested": action, "awaitingUser": true]
        }
      case "trash", "copy", "cut", "paste":
        guard session.detail == nil, session.searchText.isEmpty,
          let folder = session.selection.folder,
          gridRequest == nil, window.attachedSheet == nil
        else {
          throw SessionError("Open the grid and finish any pending dialog first")
        }
        let paths = session.selection.paths
        if action == "paste" {
          guard let write = host.write, try write.listing(folder) != nil,
            let batch = files.files, !batch.paths.isEmpty,
            batch.paths.allSatisfy({ path in
              host.reads.contains { root in
                (!batch.isCut || root === write) && (try? root.access(path, checkOnly: true)) != nil
              }
            })
          else { throw SessionError("Expected authorized media and writable destination") }
        } else {
          guard !paths.isEmpty, paths.count <= 500,
            paths.allSatisfy({ path in
              (path as NSString).deletingLastPathComponent == folder
                && host.reads.contains { root in
                  (action == "copy" || root === host.write)
                    && (try? root.access(path, checkOnly: true)) != nil
                }
            })
          else { throw SessionError("Select authorized media with the required permissions") }
        }
        gridRequest = GridRequest(
          action: action, folder: folder, selection: paths, pastePaths: files.files?.paths,
          cutting: files.files?.isCut)
        return ["requested": action, "awaitingUser": true]
      default: throw InvalidArguments("Unknown desktop action")
      }
      return ["requested": action]
    }

    // Only direct desktop actions receive a bookmark and request automatic persistence.
    private static let saves = DispatchQueue(label: "Spectrum.window.sidecars")
    var saveError: String?

    func present(_ item: PhotoItem?, bookmark: Data?) {
      var item = item
      var gyro: String?
      if var photo = item, !photo.isVideo, host.session.original(photo.filePath) == nil {
        BookmarkService.withScopeIfAvailable(bookmark) {
          if photo.editOps.isEmpty,
            FileManager.default.fileExists(
              atPath: XMPSidecarService.sidecarURL(for: photo.fileURL).path)
          {
            FolderReader.loadEdits(into: &photo)
          }
        }
        item = photo
      }
      if let item, item.isVideo,
        !host.session.documents.contains(where: { $0.path == item.filePath && !$0.isCopy })
      {
        gyro = BookmarkService.withScopeIfAvailable(bookmark) {
          XMPSidecarService.read(for: item.fileURL, originalOrientation: item.orientation ?? 1)?
            .gyroConfig
        }
      }
      let enabled = UserDefaults.standard.object(forKey: "gyroStabEnabled") as? Bool ?? true
      host.session.present(item, gyro: gyro, stabilization: enabled)
    }

    func edit(
      _ command: SpectrumSession.Command, document id: String, orientation: Int,
      bookmark: Data?, gyro: GyroConfig? = nil
    ) throws {
      let before = try host.session.document(id)
      guard !before.isCopy, before.path == host.session.detail?.filePath else {
        throw SessionError("The displayed document changed")
      }
      try host.session.execute(command, doc: id, gyro: gyro)
      let current = try host.session.document(id).current
      guard current != before.current else { return }
      let path = before.path
      let url = URL(fileURLWithPath: path)
      let target = XMPSidecarService.sidecarURL(for: url).path
      host.pendingWrites[target, default: 0] += 1
      Self.saves.async {
        let result = Result {
          try BookmarkService.withScopeIfAvailable(bookmark) {
            let edit = CompositeEdit.from(current.edits)
            if edit.rotation == 0 && !edit.flipH && edit.crop == nil && current.gyro == nil {
              do { try FileManager.default.removeItem(atPath: target) } catch CocoaError
                .fileNoSuchFile
              {}
            } else {
              try XMPSidecarService.write(
                edit: edit, originalOrientation: orientation,
                gyroConfig: current.gyro, for: url)
            }
          }
        }
        DispatchQueue.main.async {
          let remaining = (self.host.pendingWrites[target] ?? 1) - 1
          self.host.pendingWrites[target] = remaining > 0 ? remaining : nil
          switch result {
          case .success:
            self.host.session.markSaved(id, snapshot: current)
            if remaining == 0, self.host.sidecars[id]?.path == target {
              self.host.sidecars[id] = try? self.host.write?.sidecarTarget(target)
            }
          case .failure(let error):
            self.saveError = url.lastPathComponent + " — " + error.localizedDescription
          }
        }
      }
    }
  #endif

  func attach() { DesktopControl.shared.attach(self) }
  func detach() { DesktopControl.shared.detach(self) }

  func revoke() {
    #if !SPECTRUM_CLI && !SESSION_SMOKE
      gridRequest = nil
    #endif
    for id in host.session.jobs.keys { host.session.cancelJob(id) }
    host.session.clearClipboard()
    host.media.removeAll()
    host.sidecars.removeAll()
    host.reads = []
    host.write = nil
  }

  func invoke(_ name: String, args: JSONObject) throws -> JSONObject {
    #if !SPECTRUM_CLI && !SESSION_SMOKE
      if host.isWindow && name == "desktop_action" {
        try host.validate(name, args)
        guard let action = args["action"] as? String else {
          throw InvalidArguments("Missing action")
        }
        return try desktopAction(action)
      }
    #endif
    var result = try host.call(name, args)
    #if !SPECTRUM_CLI && !SESSION_SMOKE
      if host.isWindow && name == "ui_inspect" {
        result["fullscreen"] = anchor?.window?.styleMask.contains(.fullScreen) ?? false
      }
      if host.isWindow && name == "import_scan", let folder = result["folder"] as? String,
        let rows = result["items"] as? [JSONObject]
      {
        imports.replaceScan(
          source: URL(fileURLWithPath: folder),
          entries: rows.compactMap { row in
            guard let path = row["path"] as? String, let modified = row["modified"] as? Int else {
              return nil
            }
            let url = URL(fileURLWithPath: path)
            return ImportItem(
              url: url, fileName: url.lastPathComponent,
              dateTaken: Date(timeIntervalSince1970: Double(modified)), isVideo: url.isVideoFile)
          })
      }
    #endif
    return result
  }
}

/// Launch arguments and local Settings control the app listener.
#if !SPECTRUM_CLI
  @Observable
#endif
@MainActor
final class DesktopControl {
  #if SPECTRUM_CLI || SESSION_SMOKE
    static let shared = DesktopControl()
  #else
    static let shared: DesktopControl = {
      let launch = AppLaunchArgs.shared
      if let sandbox = launch.userDir {
        let directory = sandbox.appendingPathComponent("connection")
        #if SPECTRUM_UI_LIVE
          return DesktopControl(directory: directory, read: sandbox.appendingPathComponent("Media").path,
            enableMCP: launch.enableMCP)
        #else
          // A custom library must never publish into the regular desktop endpoint.
          let media = sandbox.appendingPathComponent("Agents").path
          return DesktopControl(directory: directory, defaultFolder: URL(fileURLWithPath: media), enableMCP: launch.enableMCP)
        #endif
      }
      // --userdir resets the standard defaults domain during UI tests.
      return DesktopControl(preferences: UserDefaults(suiteName: "com.spectrum.Spectrum.Automation"),
                            enableMCP: launch.enableMCP)
    }()
  #endif
  private let preferences: UserDefaults?
  private let defaultFolder: URL?
  private(set) var controlRequested: Bool
  private weak var window: WindowSession?
  private var listener: SessionListener?
  private var generation = UUID()
  private let directory: URL
  private struct PendingRender {
    let request: RenderRequest
    var program: SessionProgram
    var result: Result<RenderRequest.Output, Error>?
  }
  private var remoteJobs = [String: PendingRender]()
  private let renderQueue = DispatchQueue(label: "Spectrum.live.render", qos: .userInitiated)

  init(directory: URL = SessionEndpoint.directory, read: String = "", write: String = "",
       preferences: UserDefaults? = nil, defaultFolder: URL? = nil, enableMCP: Bool = false) {
    self.directory = directory
    self.preferences = preferences
    self.defaultFolder = defaultFolder
    controlRequested = enableMCP
    let folders = preferences?.dictionary(forKey: "folders")
    readFolder = folders?["read"] as? String ?? read
    writeFolder = folders?["write"] as? String ?? write
    port = UInt16(exactly: preferences?.integer(forKey: "port") ?? 0) ?? 0
  }
  private(set) var enabled = false
  private(set) var status = "Off"
  private(set) var readFolder: String = ""
  private(set) var writeFolder: String = ""
  private(set) var port: UInt16 = 0

  func attach(_ window: WindowSession) {
    // An enabled endpoint stays attached to the window the user granted.
    guard !enabled, self.window !== window else { return }
    self.window?.revoke()
    self.window = window
    if controlRequested { restart(true) }
  }

  func detach(_ window: WindowSession) {
    guard self.window === window else { return }
    restart(false)
    self.window = nil
  }

  func choose(read: Bool) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    guard panel.runModal() == .OK, let url = panel.url else { return }
    setFolder(url.path, read: read)
  }

  func setFolder(_ path: String, read: Bool) {
    if read { readFolder = path } else { writeFolder = path }
    preferences?.set(["read": readFolder, "write": writeFolder], forKey: "folders")
    if controlRequested { restart(true) }
  }

  func setPort(_ value: UInt16) {
    port = value
    preferences?.set(Int(value), forKey: "port")
    if controlRequested { restart(true) }
  }

  func configure(_ on: Bool) {
    controlRequested = on
    restart(on)
  }

  private func restart(_ on: Bool) {
    generation = UUID()
    listener = nil
    remoteJobs.removeAll()
    window?.revoke()
    enabled = false
    status = "Off"
    guard on else { return }
    do {
      guard let window else { throw SessionError("Open a Spectrum window first") }
      if preferences?.object(forKey: "folders") == nil && readFolder.isEmpty && writeFolder.isEmpty {
        let folder = try defaultFolder ?? FileManager.default.url(
          for: .documentDirectory, in: .userDomainMask,
          appropriateFor: nil, create: true
        ).appendingPathComponent("ArtCraft/Agents/Spectrum")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        readFolder = folder.path
        writeFolder = folder.path
      }
      guard !readFolder.isEmpty || !writeFolder.isEmpty else {
        throw SessionError("Choose a read or write folder to start MCP")
      }
      if !readFolder.isEmpty { try window.host.grantRead(readFolder) }
      if !writeFolder.isEmpty { try window.host.grantWrite(writeFolder) }
      try listen(port: port, jsonLines: false)
    } catch {
      window?.revoke()
      status = String(describing: error)
    }
  }

  /// Headless ownership is explicit and does not consult desktop preferences.
  func serve(_ owner: WindowSession, port: UInt16) throws -> UInt16 {
    guard !enabled, !owner.host.isWindow, !owner.host.reads.isEmpty || owner.host.write != nil
    else { throw SessionError("Expected a configured headless session") }
    window = owner
    try listen(port: port, jsonLines: true)
    return listener?.port ?? 0
  }

  private func listen(port: UInt16, jsonLines: Bool) throws {
    let epoch = generation
    let server = try SessionListener(directory: directory, port: port, jsonLines: jsonLines) {
      [weak self] request in
      guard let self else { throw SessionError("Session closed") }
      return try self.dispatch(request, epoch: epoch)
    }
    listener = server
    enabled = true
    status = "127.0.0.1:\(server.port)"
  }

  private func checkedWindow(_ request: JSONObject, epoch: UUID) throws -> WindowSession {
    guard enabled, generation == epoch, let window else { throw SessionError("Control disabled") }
    guard let roots = request["roots"] as? JSONObject,
      NSDictionary(dictionary: window.host.rootDescription).isEqual(to: roots)
    else {
      throw SessionError("Agent folders changed. Restart the client with matching roots.")
    }
    return window
  }

  /// Register before acknowledging the start. A cancellation immediately following
  /// the request can always find its job, even if the worker hasn't started yet.
  private func start(_ tool: String, args: JSONObject, window: WindowSession) throws -> JSONObject {
    var program = try SessionProgram(tool, args: args, host: window.host)
    let next = try program.advance(&window.host)
    switch next {
    case .finished(let value): return ["finished": value]
    case .render(let render):
      schedule(render, program: program, id: render.job.id)
      return ["job": render.job.id]
    }
  }

  private func schedule(_ render: RenderRequest, program: SessionProgram, id: String) {
    remoteJobs[id] = PendingRender(request: render, program: program)
    let ticket = render.job.id
    renderQueue.async { [weak self] in
      let result = Result { try render.run { _ in } }
      DispatchQueue.main.async { [weak self] in
        guard self?.remoteJobs[id]?.request.job.id == ticket else { return }
        self?.remoteJobs[id]?.result = result
      }
    }
    // A disconnected caller must not retain staged files indefinitely.
    DispatchQueue.main.asyncAfter(deadline: .now() + 300) { [weak self] in
      guard let self, self.remoteJobs[id]?.request.job.id == ticket else { return }
      self.remoteJobs[id] = nil
      self.window?.host.session.cancelJob(ticket)
    }
  }

  private func poll(_ id: String, window: WindowSession) throws -> JSONObject {
    guard var pending = remoteJobs[id] else { throw SessionError("Job cancelled or expired") }
    let completed: Result<JSONObject, Error>
    if pending.request.job.progress.isCancelled {
      completed = .failure(SessionError("Job cancelled"))
    } else if let result = pending.result {
      completed = Result { try window.host.poll(pending.request, result) }
    } else {
      return [
        "progress": pending.program.progress(Int(pending.request.job.progress.completedUnitCount))
      ]
    }
    remoteJobs[id] = nil
    let next = try pending.program.advance(&window.host, completed: completed)
    switch next {
    case .finished(let value): return ["finished": value]
    case .render(let render):
      schedule(render, program: pending.program, id: id)
      return ["progress": pending.program.progress(0)]
    }
  }

  // Authentication and all socket I/O stay off the main queue.
  nonisolated private func dispatch(_ request: JSONObject, epoch: UUID) throws -> JSONObject {
    guard let tool = request["tool"] as? String, let args = request["arguments"] as? JSONObject
    else { throw InvalidArguments("Expected tool and arguments") }
    let value: JSONObject = try ControlTicket.perform { [self] in
      let window = try checkedWindow(request, epoch: epoch)
      if tool == "control.poll", let id = args["id"] as? String {
        return try poll(id, window: window)
      }
      if tool == "job_cancel", let id = args["id"] as? String, let pending = remoteJobs[id] {
        try window.host.validate(tool, args)
        window.host.session.cancelJob(pending.request.job.id)
        remoteJobs[id]?.result = nil
        return ["cancelled": id]
      }
      if SessionProgram.needsWorker(tool, args) {
        return try start(tool, args: args, window: window)
      }
      let result = try window.invoke(tool, args: args)
      if tool == "doc_close" {
        remoteJobs = remoteJobs.filter { !$0.value.request.job.progress.isCancelled }
      }
      return result
    }
    if tool == "control.poll" { return value }
    if let output = value["finished"] as? JSONObject, request["wait"] as? Bool != false {
      return output
    }
    // A synchronous desktop caller also uses the same worker and single-use result.
    if let id = value["job"] as? String, request["wait"] as? Bool != false {
      while true {
        Thread.sleep(forTimeInterval: 0.05)
        let status: JSONObject = try ControlTicket.perform { [self] in
          try poll(id, window: checkedWindow(request, epoch: epoch))
        }
        if let output = status["finished"] as? JSONObject { return output }
      }
    }
    return value
  }
}
