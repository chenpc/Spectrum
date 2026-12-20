import Foundation

struct SessionError: Error, CustomStringConvertible {
  let description: String
  init(_ message: String) { description = message }
}

/// Value snapshots keep a failed command from publishing partial edits.
struct SpectrumSession {
  enum Command: String, CaseIterable {
    case rotateLeft = "image.rotateLeft"
    case rotateRight = "image.rotateRight"
    case flip = "image.flipH"
    case cropBegin = "crop.begin"
    case cropUpdate = "crop.update"
    case cropCommit = "crop.commit"
    case cropCancel = "crop.cancel"
    case livePlay = "livePhoto.play"
    case liveStop = "livePhoto.stop"
    case gyroPanel = "view.gyroPanel"
    case inspector = "view.inspector"
    case crop = "image.crop"
    case restore = "image.restore"
    case fit = "view.fit"
    case actualSize = "view.actualSize"
    case zoomIn = "view.zoomIn"
    case zoomOut = "view.zoomOut"
    case zoom = "view.zoom"
    case edr = "view.edr"
    case volume = "video.volume"
    case mute = "video.mute"
    case stabilization = "gyro.enable"
    case seek = "video.seek"
    case play = "video.play"
    case pause = "video.pause"
    case gyroDraft = "gyro.draft"
    case gyroApply = "gyro.apply"
    case gyroCancel = "gyro.cancel"
    case gyroSet = "gyro.set"
    case gyroReset = "gyro.reset"
    case duplicate = "image.duplicate"
    case copyEdits = "edit.copy"
    case pasteEdits = "edit.paste"
    case undo = "edit.undo"
    case redo = "edit.redo"
  }

  struct Playback {
    var duration: Double
    var fps: Double = 0
    var volume: Double = 1
    var muted = false
    var stabilization = true
    var position: Double = 0
    var started: TimeInterval?
    var revision: UInt64 = 0

    var seconds: Double {
      guard let started else { return position }
      let time = position + max(0, ProcessInfo.processInfo.systemUptime - started)
      return duration > 0 ? min(duration, time) : time
    }

    var playing: Bool { started != nil && (duration <= 0 || seconds < duration) }

    mutating func update(position: Double, playing: Bool) {
      self.position = min(duration, max(0, position))
      started = playing ? ProcessInfo.processInfo.systemUptime : nil
    }
  }

  struct Revision: Equatable {
    var edits: [EditOp]
    var gyro: String?
  }

  struct Document {
    let id = UUID().uuidString
    let path: String
    var isCopy = false
    var current: Revision
    var saved: Revision
    var video: Playback?
    var hdrFormat: HDRFormat?
    var videoHDR: String?
    var isHDR: Bool { hdrFormat != nil || videoHDR != nil }
    var gyroPanel = false
    var gyroDraft: GyroConfig?
    var draft: CropRect?
    var companion: String?
    var livePlayback: Playback?
    var livePlaying: Bool { livePlayback?.playing == true }
    var zoom = 1.0
    var actualSize = false
    var actualFactor = 1.0
    var edr = true
    var edits: [EditOp] { current.edits }
    var undo = [Revision]()
    var redo = [Revision]()
    var hasSave = true
    var dirty: Bool { !hasSave || current != saved }

    func enabled(_ command: Command, clipboard: [EditOp]? = nil) -> Bool {
      switch command {
      case .edr, .inspector: return true
      case .livePlay: return companion != nil && !livePlaying && draft == nil
      case .liveStop: return livePlaying
      case .cropBegin: return video == nil && draft == nil
      case .cropUpdate, .cropCommit, .cropCancel: return draft != nil
      case .copyEdits: return video == nil && !edits.isEmpty
      case .pasteEdits: return video == nil && clipboard != nil
      case .undo: return !undo.isEmpty
      case .redo: return !redo.isEmpty
      case .restore: return video == nil && !edits.isEmpty
      case .volume, .mute, .stabilization, .seek, .gyroSet: return video != nil
      case .play: return video?.playing == false
      case .pause: return video?.playing == true
      case .gyroDraft, .gyroPanel: return video != nil
      case .gyroApply, .gyroCancel: return gyroDraft != nil
      case .gyroReset: return video != nil && current.gyro != nil
      default: return video == nil
      }
    }
  }

  /// Workers receive only this immutable snapshot and a thread-safe cancellation flag.
  /// Only the session owner can publish a result by consuming its ticket.
  struct Job {
    let id = UUID().uuidString
    let documentID: String
    let operation: String
    let edit: CompositeEdit
    let time: Double
    let progress = Progress(totalUnitCount: 100)
  }

  private(set) var jobs = [String: Job]()

  mutating func beginJob(_ operation: String, doc: String? = nil, companionTime: Double? = nil)
    throws -> Job
  {
    let d = try document(doc)
    guard jobs.count < 16 else { throw SessionError("Too many pending jobs") }
    let job = Job(
      documentID: d.id, operation: operation,
      edit: .from(companionTime == nil ? d.edits : []), time: companionTime ?? d.video?.seconds ?? 0
    )
    jobs[job.id] = job
    return job
  }

  mutating func cancelJob(_ id: String) {
    jobs.removeValue(forKey: id)?.progress.cancel()
  }

  mutating func finishJob(_ job: Job) throws {
    guard jobs.removeValue(forKey: job.id) != nil, !job.progress.isCancelled else {
      throw SessionError("Job cancelled")
    }
  }

  var selection = Selection()
  var flatPhotos = [PhotoItem]()
  var importPanelVisible = false
  var theme: String?
  var diagnostics: Bool?
  var bufferSeconds = 5
  var gridColumns = 1
  var gridRows = 1
  var gridOrder = [String]()
  var mountedRoots = [String]()
  var refreshGeneration = 0

  mutating func backToGrid() {
    if let path = detail?.filePath {
      selection.replace([path])
      returnToSelection = path
    }
    present(nil)
    searchText = ""
  }
  private(set) var sidebarRoot: String?

  mutating func browse(root: String?, folder: String?) {
    guard root != sidebarRoot || folder != selection.folder else { return }
    present(nil)
    sidebarRoot = root
    selection = Selection(folder: folder)
    flatPhotos.removeAll()
    gridOrder.removeAll()
  }
  var inspectorVisible = false
  var searchResults = [LibraryEntry]()
  var searchText = "" {
    didSet { if searchText != oldValue { searchResults = [] } }
  }
  var returnToSelection: String?
  // The visible item is independent of an agent's current document.
  private var presented: PhotoItem?
  var detail: PhotoItem? { presented.map(project) }

  func project(_ item: PhotoItem) -> PhotoItem {
    guard let doc = original(item.filePath) else { return item }
    var result = item
    result.editOps = doc.edits
    if let duration = doc.video?.duration, duration > 0 { result.duration = duration }
    return result
  }

  mutating func present(_ item: PhotoItem?, gyro: String? = nil, stabilization: Bool = true) {
    if let old = presented, old.filePath != item?.filePath,
      let i = documents.firstIndex(where: { !$0.isCopy && $0.path == old.filePath })
    {
      documents[i].livePlayback = nil
      documents[i].draft = nil
    }
    presented = item
    if let item {
      let playback =
        item.isVideo ? Playback(duration: item.duration ?? 0, stabilization: stabilization) : nil
      _ = open(
        item.filePath, edits: item.editOps, video: playback, gyro: gyro,
        companion: item.livePhotoMovPath)
      presented?.editOps = []
    }
  }

  func original(_ path: String) -> Document? {
    documents.first { !$0.isCopy && $0.path == path }
  }

  mutating func observeScale(_ id: String, fit: Double) {
    guard fit.isFinite, fit > 0, let i = documents.firstIndex(where: { $0.id == id }) else {
      return
    }
    let factor = min(1024, 1 / fit)
    if documents[i].actualFactor != factor { documents[i].actualFactor = factor }
  }

  mutating func observeHDR(path: String, photo: HDRFormat? = nil, video: String? = nil) {
    guard let i = documents.firstIndex(where: { !$0.isCopy && $0.path == path }) else { return }
    documents[i].hdrFormat = photo
    documents[i].videoHDR = video
  }

  mutating func updateEXIF(_ exif: EXIFData, path: String) {
    guard presented?.filePath == path else { return }
    presented?.applyEXIF(exif)
  }

  mutating func acknowledgePlaybackEnd(_ id: String) {
    if let i = documents.firstIndex(where: { $0.id == id }) { documents[i].livePlayback = nil }
  }
  private(set) var clipboard: [EditOp]?

  mutating func clearClipboard() { clipboard = nil }
  private(set) var documents = [Document]()
  private(set) var active: String?

  mutating func open(
    _ path: String, edits: [EditOp] = [], video: Playback? = nil, gyro: String? = nil,
    companion: String? = nil
  ) -> String {
    if let existing = documents.first(where: { !$0.isCopy && $0.path == path }) {
      if let companion, let i = documents.firstIndex(where: { $0.id == existing.id }) {
        documents[i].companion = companion
      }
      active = existing.id
      return existing.id
    }
    let revision = Revision(edits: edits, gyro: gyro)
    let document = Document(
      path: path, current: revision, saved: revision, video: video, companion: companion)
    documents.append(document)
    active = document.id
    return document.id
  }

  func document(_ id: String? = nil) throws -> Document {
    guard let doc = documents.first(where: { $0.id == (id ?? active) }) else {
      throw SessionError("No matching document")
    }
    return doc
  }

  mutating func select(_ id: String) throws { active = try document(id).id }

  mutating func close(_ id: String? = nil, force: Bool = false) throws {
    let doc = try document(id)
    guard force || !doc.dirty else { throw SessionError("Unsaved changes") }
    for job in jobs.values where job.documentID == doc.id { cancelJob(job.id) }
    if !doc.isCopy && presented?.filePath == doc.path { presented = nil }
    documents.removeAll { $0.id == doc.id }
    if active == doc.id { active = documents.last?.id }
  }

  mutating func markSaved(_ id: String, snapshot: Revision? = nil) {
    if let i = documents.firstIndex(where: { $0.id == id }) {
      documents[i].saved = snapshot ?? documents[i].current
      documents[i].hasSave = true
    }
  }

  /// Decoder observations do not enqueue another seek or add an undo entry.
  mutating func observePlayback(_ id: String, seconds: Double, playing: Bool, duration: Double) {
    guard let i = documents.firstIndex(where: { $0.id == id }),
      var video = documents[i].video, seconds.isFinite
    else { return }
    if duration.isFinite && duration > 0 { video.duration = duration }
    video.update(position: seconds, playing: playing)
    documents[i].video = video
  }

  @discardableResult
  mutating func execute(
    _ command: Command, doc: String? = nil, crop: CropRect? = nil,
    seconds: Double? = nil, gyro: GyroConfig? = nil, zoom: Double? = nil, enabled: Bool? = nil,
    volume: Double? = nil, companionDuration: Double? = nil
  ) throws -> [EditOp] {
    var d = try document(doc)
    guard d.enabled(command, clipboard: clipboard) else {
      throw SessionError("Disabled: " + command.rawValue)
    }
    let previous = d.current
    switch command {
    case .volume:
      guard let volume, (0...1).contains(volume) else {
        throw SessionError("Expected volume in 0...1")
      }
      d.video?.volume = volume
      if volume > 0 { d.video?.muted = false }
    case .mute, .stabilization:
      guard let enabled else { throw SessionError("Expected enabled") }
      if command == .mute { d.video?.muted = enabled } else { d.video?.stabilization = enabled }
    case .gyroPanel:
      guard let enabled else { throw SessionError("Expected enabled") }
      d.gyroPanel = enabled
    case .inspector:
      guard let enabled else { throw SessionError("Expected enabled") }
      inspectorVisible = enabled
    case .livePlay:
      var playback = Playback(duration: companionDuration ?? 0)
      playback.update(position: 0, playing: true)
      d.livePlayback = playback
    case .liveStop: d.livePlayback = nil
    case .cropBegin:
      d.livePlayback = nil
      d.zoom = 1
      d.actualSize = false
      d.draft =
        CompositeEdit.from(d.edits).crop ?? CropRect(x: 0.05, y: 0.05, width: 0.9, height: 0.9)
    case .cropCancel: d.draft = nil
    case .fit:
      d.actualSize = false
      d.zoom = 1
    case .actualSize:
      d.actualSize = true
    case .zoomIn, .zoomOut:
      let current = d.actualSize ? d.actualFactor : d.zoom
      d.actualSize = false
      d.zoom =
        command == .zoomIn
        ? min(current * 1.5, max(current, 10)) : max(current / 1.5, min(current, 0.1))
    case .zoom:
      guard let zoom, zoom.isFinite, zoom > 0, zoom <= 1024 else {
        throw SessionError("Expected zoom factor in (0, 1024]")
      }
      d.actualSize = false
      d.zoom = zoom
    case .edr:
      guard let edr = enabled else { throw SessionError("Expected EDR preference") }
      d.edr = edr
    case .duplicate:
      let copy = Document(
        path: d.path, isCopy: true, current: d.current, saved: d.current, hasSave: false)
      documents.append(copy)
      if doc == nil { active = copy.id }
      return copy.edits
    case .copyEdits:
      clipboard = d.edits
      return d.edits
    case .pasteEdits:
      guard let clipboard else { throw SessionError("No copied edits") }
      d.current.edits = clipboard
    case .undo:
      d.redo.append(previous)
      d.current = d.undo.removeLast()
    case .redo:
      d.undo.append(previous)
      d.current = d.redo.removeLast()
    case .seek, .play, .pause:
      guard var video = d.video else { throw SessionError("Expected a video") }
      if command == .seek {
        guard let seconds, seconds.isFinite, seconds >= 0, seconds <= video.duration else {
          throw SessionError("Seek must be within the movie duration")
        }
        video.update(position: seconds, playing: video.playing)
      } else {
        let time = video.seconds
        video.update(
          position: command == .play && time >= video.duration ? 0 : time,
          playing: command == .play)
      }
      video.revision &+= 1
      d.video = video
    case .gyroDraft:
      guard let gyro else { throw SessionError("Missing gyro draft") }
      d.gyroDraft = gyro
    case .gyroApply:
      d.current.gyro = try d.gyroDraft?.sessionJSON()
      d.gyroDraft = nil
    case .gyroCancel: d.gyroDraft = nil
    case .gyroSet:
      guard let gyro else { throw SessionError("Missing gyro parameters") }
      d.current.gyro = try gyro.sessionJSON()
    case .gyroReset: d.current.gyro = nil
    case .rotateLeft: d.current.edits.append(.rotate(-90))
    case .rotateRight: d.current.edits.append(.rotate(90))
    case .flip: d.current.edits.append(.flipH)
    case .restore: d.current.edits = []
    case .crop, .cropCommit, .cropUpdate:
      guard let c = command == .cropCommit ? d.draft : crop, c.x >= 0, c.y >= 0, c.width > 0,
        c.height > 0,
        c.x + c.width <= 1, c.y + c.height <= 1
      else { throw SessionError("Expected a normalized crop rectangle") }
      if command == .cropUpdate {
        d.draft = c
        break
      }
      d.draft = nil
      d.current.edits.removeAll {
        if case .crop = $0 { return true }
        return false
      }
      d.current.edits.append(.crop(c))
    }
    if previous != d.current {
      d.draft = nil
      d.livePlayback = nil
      d.gyroDraft = nil
    }
    if command == .gyroSet || command == .gyroReset { d.gyroDraft = nil }
    if command != .undo && command != .redo && previous != d.current {
      d.undo.append(previous)
      d.redo.removeAll()
    }
    if let i = documents.firstIndex(where: { $0.id == d.id }) { documents[i] = d }
    return d.edits
  }
}
