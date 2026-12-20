import Foundation

typealias JSONObject = [String: Any]
struct InvalidArguments: Error, CustomStringConvertible {
  var description: String
  init(_ message: String) { description = message }
}

struct SessionHost {
  var isWindow = false
  var reads = [AutomationRoot]()
  var write: AutomationRoot?
  var session = SpectrumSession()
  var media = [String: SessionMedia]()
  var sidecars = [String: SidecarTarget]()
  var pendingWrites = [String: Int]()
  var batchReplyBudget = 1 << 20

  mutating func grantRead(_ path: String) throws {
    if let write, write.configuredPath == path {
      reads.append(write)
    } else {
      reads.append(try AutomationRoot(path))
    }
  }

  mutating func grantWrite(_ path: String) throws {
    guard write == nil else { throw InvalidArguments("Duplicate --automation-write-root") }
    write = try reads.first(where: { $0.configuredPath == path }) ?? AutomationRoot(path)
  }

  private mutating func rememberTarget(_ id: String, root: AutomationRoot, path: String) {
    guard root === write, sidecars[id] == nil else { return }
    sidecars[id] = try? root.sidecarTarget(path + ".xmp")
  }
  static let signatures = [
    "desktop_action": "action!", "import_scan": "folder! limit",
    "library_search": "folder query! limit",
    "library_mkdir": "path!", "library_rename": "path! name!", "doc_copy": "doc path!",
    "ui_set": "theme diagnostics inspector imports bufferSeconds", "library_browse": "folder!",
    "library_navigate": "action! folder", "library_show": "path", "library_back": "",
    "ui_inspect": "", "media_metadata": "doc",
    "library_list": "folder query offset limit", "library_select": "folder paths! mode",
    "library_open": "",
    "jobs_list": "doc", "job_cancel": "id!", "doc_export": "doc path!",
    "agent_folders": "", "doc_open": "path!", "doc_save": "doc path",
    "doc_select": "doc!", "doc_close": "doc force", "list_documents": "",
    "command_list": "doc id compact", "command_run": "doc id! params",
    "command_batch": "doc commands!", "doc_inspect": "doc", "render_preview": "doc max_side",
  ]
  static let types = [
    "bufferSeconds": "integer", "offset": "integer", "limit": "integer", "paths": "array",
    "diagnostics": "boolean", "inspector": "boolean", "imports": "boolean",
    "force": "boolean", "compact": "boolean", "commands": "array",
    "params": "object", "max_side": "integer",
  ]

  static func schema(_ name: String) -> JSONObject {
    var properties = JSONObject()
    var required = [String]()
    for word in (signatures[name] ?? "").split(separator: " ") {
      let key = String(word.prefix { $0 != "!" })
      if word.last == "!" { required.append(key) }
      if key == "paths" {
        properties[key] = ["type": "array", "items": ["type": "string"]] as JSONObject
      } else {
        properties[key] = ["type": types[key] ?? "string"]
      }
    }
    return [
      "type": "object", "properties": properties, "required": required,
      "additionalProperties": false,
    ]
  }

  var rootDescription: JSONObject {
    ["read": reads.map(\.path), "write": write?.path ?? ""]
  }

  func canRead(_ document: SpectrumSession.Document) -> Bool {
    !isWindow || reads.contains { (try? $0.access(document.path, checkOnly: true)) != nil }
  }

  mutating func loadWindowMedia(_ document: SpectrumSession.Document) throws {
    guard canRead(document) else { throw SessionError("Document outside agent folders") }
    if media[document.id] != nil { return }
    for root in reads {
      guard try root.relative(document.path) != nil, let file = try root.input(document.path)
      else { continue }
      media[document.id] = try SessionMedia(
        file: file, path: document.path, sidecar: root.access(document.path + ".xmp"))
      if !document.isCopy { rememberTarget(document.id, root: root, path: document.path) }
      return
    }
    throw SessionError("Image no longer available")
  }

  func companionMedia(_ document: SpectrumSession.Document) throws -> SessionMedia {
    if let path = document.companion {
      for root in reads where try root.relative(path) != nil {
        if let file = try root.input(path) {
          return try SessionMedia(file: file, path: path, sidecar: nil)
        }
      }
    }
    throw SessionError("No authorized Live Photo companion")
  }

  func summary(_ d: SpectrumSession.Document) -> JSONObject {
    let edit = CompositeEdit.from(d.edits)
    var result: JSONObject = [
      "id": d.id, "path": d.path, "title": (d.path as NSString).lastPathComponent,
      "active": session.active == d.id, "dirty": d.dirty, "undo": d.undo.count,
      "redo": d.redo.count,
      "rotation": edit.rotation, "flipH": edit.flipH,
    ]
    result["savePath"] = sidecars[d.id]?.path as Any
    result["duplicate"] = d.isCopy
    result["edr"] = d.edr
    result["inspector"] = session.inspectorVisible
    result["livePhoto"] = d.companion != nil
    result["livePlaying"] = d.livePlaying
    if let live = d.livePlayback { result["liveSeconds"] = live.seconds }
    if let c = d.draft {
      result["cropDraft"] = ["x": c.x, "y": c.y, "width": c.width, "height": c.height]
    }
    if d.video == nil {
      result["zoom"] = d.actualSize ? d.actualFactor : d.zoom
      result["actualSize"] = d.actualSize
    }
    result["kind"] = d.video == nil ? "photo" : "video"
    if let video = d.video {
      result["duration"] = video.duration
      result["seconds"] = video.seconds
      result["playing"] = video.playing
      result["fps"] = video.fps
      result["volume"] = video.volume
      result["muted"] = video.muted
      result["gyroPanel"] = d.gyroPanel
      result["stabilizationRequested"] = video.stabilization
      if let draft = d.gyroDraft,
        let data = try? JSONEncoder().encode(draft),
        let object = try? JSONSerialization.jsonObject(with: data) as? JSONObject
      {
        result["gyroDraft"] = object.filter { GyroConfig.editableKeys.contains($0.key) }
      }
      result["gyro"] = NSNull()
      if let config = d.current.gyro,
        let object = try? JSONSerialization.jsonObject(with: Data(config.utf8)) as? JSONObject
      {
        result["gyro"] = object.filter { GyroConfig.editableKeys.contains($0.key) }
      }
    }
    if let c = edit.crop {
      result["crop"] = ["x": c.x, "y": c.y, "width": c.width, "height": c.height]
    }
    return result
  }

  func validate(_ name: String, _ args: JSONObject) throws {
    guard let signature = Self.signatures[name] else {
      throw InvalidArguments("Unknown tool " + name)
    }
    let keys = signature.split(separator: " ").map { String($0.prefix { $0 != "!" }) }
    for (key, value) in args {
      guard keys.contains(key) else { throw InvalidArguments("Unknown argument " + key) }
      switch Self.types[key] {
      case "boolean" where CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID(): break
      case "array" where key == "paths" ? value is [String] : value is [JSONObject]: break
      case "object" where value is JSONObject || value is NSNull: break
      case "integer" where value is Int && CFGetTypeID(value as CFTypeRef) != CFBooleanGetTypeID():
        break
      case nil where value is String: break
      default: throw InvalidArguments("Invalid " + key)
      }
    }
    for word in signature.split(separator: " ") where word.last == "!" {
      let key = String(word.dropLast())
      if args[key] == nil { throw InvalidArguments("Missing " + key) }
    }
  }

  mutating func call(_ name: String, _ args: JSONObject) throws -> JSONObject {
    try validate(name, args)
    let id = args["doc"] as? String
    let path = args["path"] as? String
    let command = args["id"] as? String
    if isWindow {
      if name == "doc_select" || (name == "doc_close" && (try? session.document(id).isCopy) != true)
      {
        throw SessionError("Headless only")
      }
      if ["doc_inspect", "command_list", "command_run", "doc_save", "doc_close"].contains(name),
        let target = try? session.document(id), !canRead(target)
      {
        throw SessionError("Document outside agent folders")
      }
      if name == "doc_save" { try loadWindowMedia(session.document(id)) }
    }
    switch name {
    case "desktop_action":
      throw SessionError("This action requires a live Spectrum window")
    case "import_scan":
      guard let folder = args["folder"] as? String else { throw InvalidArguments("Missing folder") }
      for root in reads {
        guard let (absolute, _) = try root.listing(folder) else { continue }
        let page = try root.search(
          absolute, query: nil, limit: args["limit"] as? Int ?? 200, directoryLimit: 128)
        session.importPanelVisible = true
        return [
          "folder": absolute, "items": page.items.map { $0.summary(selected: false) },
          "truncated": page.truncated,
        ]
      }
      throw SessionError("Import folder outside readable roots")
    case "library_search":
      guard let query = args["query"] as? String else { throw InvalidArguments("Expected query") }
      let folder = args["folder"] as? String ?? "."
      let limit = args["limit"] as? Int ?? 200
      var rows = [JSONObject]()
      var seen = Set<String>()
      var truncated = false
      var matchedRoot = false
      for root in reads {
        guard try root.relative(folder) != nil else { continue }
        if rows.count == limit && limit > 0 {
          truncated = true
          break
        }
        let page = try root.search(
          folder, query: query, limit: limit - rows.count, directoryLimit: 128)
        matchedRoot = true
        for item in page.items where seen.insert(item.path).inserted {
          rows.append(item.summary(selected: session.selection.paths.contains(item.path)))
        }
        truncated = truncated || page.truncated
      }
      guard matchedRoot else { throw SessionError("Search outside readable folders") }
      return ["items": rows, "truncated": truncated]
    case "library_list", "library_select", "library_browse", "library_navigate":
      return try library(name, args)
    case "library_mkdir", "library_rename":
      guard let write, let path, let relative = try write.relative(path), !relative.isEmpty else {
        throw InvalidArguments("Expected a path below the write root")
      }
      let full = (write.path as NSString).appendingPathComponent(
        relative.split(separator: "/").joined(separator: "/"))
      var target = full
      if name == "library_mkdir" {
        try write.createFolder(path)
      } else {
        guard reads.contains(where: { $0 === write }), let leaf = args["name"] as? String,
          !relative.split(separator: "/").contains("."),
          !session.documents.contains(where: { $0.path.hasPrefix(full + "/") }),
          !session.mountedRoots.contains(where: { $0 == full || $0.hasPrefix(full + "/") }),
          session.selection.folder.map({ $0 != full && !$0.hasPrefix(full + "/") }) ?? true
        else {
          throw SessionError("Rename requires shared read/write access and a folder not in use")
        }
        try write.renameFolder(path, to: leaf)
        target = ((full as NSString).deletingLastPathComponent as NSString).appendingPathComponent(
          leaf)
        if session.selection.paths.remove(full) != nil { session.selection.paths.insert(target) }
        if session.selection.anchor == full { session.selection.anchor = target }
      }
      session.refreshGeneration &+= 1
      return ["path": target]
    case "library_show":
      return try showMedia(path ?? session.selection.anchor)
    case "library_back":
      session.backToGrid()
      return try call("ui_inspect", [:])
    case "ui_set":
      guard !args.isEmpty else { throw InvalidArguments("Expected display preferences") }
      if let seconds = args["bufferSeconds"] as? Int, ![0, 1, 2, 5, 10].contains(seconds) {
        throw InvalidArguments("Expected a buffer of 0, 1, 2, 5 or 10 seconds")
      }
      if let theme = args["theme"] as? String {
        guard ["light", "dark", "system"].contains(theme) else {
          throw InvalidArguments("Invalid theme")
        }
        session.theme = theme
      }
      if let seconds = args["bufferSeconds"] as? Int { session.bufferSeconds = seconds }
      if let flag = args["diagnostics"] as? Bool { session.diagnostics = flag }
      if let flag = args["inspector"] as? Bool { session.inspectorVisible = flag }
      if let flag = args["imports"] as? Bool { session.importPanelVisible = flag }
      return try call("ui_inspect", [:])
    case "library_open":
      guard let path = session.selection.anchor, session.selection.paths.contains(path) else {
        throw SessionError("Select a media file first")
      }
      return try call("doc_open", ["path": path])
    case "jobs_list":
      if let id { _ = try session.document(id) }
      return [
        "jobs": session.jobs.values.filter { id == nil || $0.documentID == id }.map {
          job -> JSONObject in
          [
            "id": job.id, "doc": job.documentID, "operation": job.operation,
            "progress": job.progress.completedUnitCount,
          ]
        }
      ]
    case "job_cancel":
      guard let command, session.jobs[command] != nil else { throw SessionError("No matching job") }
      session.cancelJob(command)
      return ["cancelled": command]
    case "agent_folders":
      return ["read": reads.map(\.path), "write": write?.path as Any]
    case "doc_open":
      guard let path else { throw InvalidArguments("Missing path") }
      for root in reads {
        guard let relative = try root.relative(path), let file = try root.input(relative) else {
          continue
        }
        let full = URL(fileURLWithPath: root.path).appendingPathComponent(relative)
          .standardizedFileURL.path
        if let existing = session.documents.first(where: { !$0.isCopy && $0.path == full }) {
          if isWindow { try loadWindowMedia(existing) }
          try session.select(existing.id)
          return ["alreadyOpen": true, "document": summary(existing)]
        }
        let image = try SessionMedia(
          file: file, path: relative, sidecar: root.access(relative + ".xmp"))
        let playback = image.movie.map {
          SpectrumSession.Playback(duration: $0.duration, fps: $0.fps)
        }
        let stem = (relative as NSString).deletingPathExtension
        let companion =
          playback == nil
          ? ["MOV", "mov"].map { stem + "." + $0 }.first {
            (try? root.access($0, checkOnly: true)) != nil
          } : nil
        let key = session.open(
          full, edits: image.initial, video: playback, gyro: image.gyro,
          companion: companion.map { (root.path as NSString).appendingPathComponent($0) })
        media[key] = image
        rememberTarget(key, root: root, path: full)
        return ["alreadyOpen": false, "document": summary(try session.document())]
      }
      throw SessionError("No readable media in authorized roots")
    case "doc_select":
      guard let id else { throw InvalidArguments("Missing doc") }
      try session.select(id)
    case "doc_close":
      let key = try session.document(id).id
      try session.close(key, force: args["force"] as? Bool ?? false)
      media[key] = nil
      sidecars[key] = nil
      return ["closed": key]
    case "ui_inspect":
      let visible = session.documents.first {
        !$0.isCopy && $0.path == session.detail?.filePath && canRead($0)
      }
      var paths = [String]()
      var folder: String?
      if let selected = session.selection.folder {
        for root in reads {
          guard let (directory, entries) = try? root.listing(selected) else { continue }
          folder = directory
          paths = entries.map(\.path).filter(session.selection.paths.contains).sorted()
          break
        }
      }
      return [
        "visible": visible?.id as Any, "inspector": session.inspectorVisible,
        "selection": Array(paths.prefix(500)), "selectedCount": paths.count,
        "folder": folder as Any, "window": isWindow,
        "anchor": session.selection.anchor.flatMap { paths.contains($0) ? $0 : nil } as Any,
        "bufferSeconds": session.bufferSeconds, "imports": session.importPanelVisible,
        "theme": session.theme ?? "system",
        "diagnostics": session.diagnostics ?? true, "columns": session.gridColumns,
        "rows": session.gridRows,
      ]
    case "media_metadata":
      let document = try session.document(id)
      if isWindow { try loadWindowMedia(document) }
      guard let snapshot = media[document.id] else { throw SessionError("Missing media") }
      return ["metadata": try snapshot.metadata()]
    case "list_documents": return ["documents": session.documents.filter(canRead).map(summary)]
    case "doc_inspect":
      if id == nil && session.active == nil { return ["document": NSNull()] }
    case "command_list":
      let d = try session.active == nil && id == nil ? nil : session.document(id)
      let commands = SpectrumSession.Command.allCases.filter {
        command == nil || command == $0.rawValue
      }
      var rows = commands.map { c -> JSONObject in
        var row: JSONObject = [
          "id": c.rawValue, "label": String(describing: c),
          "enabled": d?.enabled(c, clipboard: session.clipboard) ?? false,
        ]
        if args["compact"] as? Bool != true {
          switch c {
          case .crop, .cropUpdate: row["params"] = ["x", "y", "width", "height"]
          case .volume: row["params"] = ["level"]
          case .edr, .inspector, .gyroPanel, .mute, .stabilization: row["params"] = ["enabled"]
          case .zoom: row["params"] = ["factor"]
          case .seek: row["params"] = ["seconds"]
          case .gyroSet, .gyroDraft: row["params"] = GyroConfig.editableKeys.sorted()
          default: row["params"] = [String]()
          }
        }
        return row
      }
      for (id, label, enabled, params) in [
        ("file.copyOriginal", "Copy original media", d != nil && write != nil, ["path"]),
        ("file.export", "Export PNG or JPEG", d != nil && write != nil, ["path"]),
        ("file.save", "Save XMP", d != nil && write != nil, ["path"]),
        ("file.close", "Close document", d != nil && (!isWindow || d?.isCopy == true), ["force"]),
      ] where command == nil || command == id {
        var row: JSONObject = ["id": id, "label": label, "enabled": enabled]
        if args["compact"] as? Bool != true { row["params"] = params }
        rows.append(row)
      }
      return ["commands": rows]
    case "command_run":
      if command == "file.export" || command == "file.copyOriginal" {
        var program = try SessionProgram(name, args: args, host: self)
        return try program.run(&self)
      }
      if command == "file.save" || command == "file.close" {
        var parameters = args["params"] as? JSONObject ?? [:]
        guard parameters["doc"] == nil else { throw InvalidArguments("Specify doc outside params") }
        parameters["doc"] = id
        return try call(command == "file.save" ? "doc_save" : "doc_close", parameters)
      }
      guard let command, let c = SpectrumSession.Command(rawValue: command) else {
        throw SessionError("Unknown command")
      }
      let params = args["params"] as? JSONObject ?? [:]
      var crop: CropRect?
      var seconds: Double?
      var gyro: GyroConfig?
      var zoom: Double?
      var enabled: Bool?
      var volume: Double?
      if c == .zoom {
        guard params.count == 1, let value = params["factor"] as? NSNumber,
          CFGetTypeID(value) != CFBooleanGetTypeID()
        else { throw InvalidArguments("Expected numeric factor") }
        zoom = value.doubleValue
      } else if c == .volume {
        guard params.count == 1, let value = params["level"] as? NSNumber,
          CFGetTypeID(value) != CFBooleanGetTypeID()
        else { throw InvalidArguments("Expected numeric level") }
        volume = value.doubleValue
      } else if [.edr, .inspector, .gyroPanel, .mute, .stabilization].contains(c) {
        guard params.count == 1, let value = params["enabled"] as? NSNumber,
          CFGetTypeID(value) == CFBooleanGetTypeID()
        else { throw InvalidArguments("Expected boolean enabled") }
        enabled = value.boolValue
      } else if c == .seek {
        guard params.count == 1, let value = params["seconds"] as? NSNumber,
          CFGetTypeID(value) != CFBooleanGetTypeID()
        else { throw InvalidArguments("Expected numeric seconds") }
        seconds = value.doubleValue
      } else if c == .gyroSet || c == .gyroDraft {
        let doc = try session.document(id)
        let base = c == .gyroDraft ? try doc.gyroDraft?.sessionJSON() : nil
        gyro = try GyroConfig.applying(params, to: base ?? doc.current.gyro)
        _ = try gyro?.sessionJSON()
      } else if c == .crop || c == .cropUpdate {
        guard params.count == 4 else { throw InvalidArguments("Expected x,y,width,height") }
        crop = try JSONDecoder().decode(
          CropRect.self, from: JSONSerialization.data(withJSONObject: params))
      } else if !params.isEmpty {
        throw InvalidArguments("Unexpected params")
      }
      var companionDuration: Double?
      if c == .livePlay {
        let clip = try companionMedia(session.document(id))
        guard let movie = clip.movie else { throw SessionError("Expected a Live Photo movie") }
        companionDuration = movie.duration
      }
      if c == .duplicate {
        let source = try session.document(id)
        if isWindow { try loadWindowMedia(source) }
        try session.execute(c, doc: id)
        guard let copy = session.documents.last else { throw SessionError("Missing duplicate") }
        media[copy.id] = media[source.id]
        return ["document": summary(copy)]
      }
      try session.execute(
        c, doc: id, crop: crop, seconds: seconds, gyro: gyro, zoom: zoom, enabled: enabled,
        volume: volume, companionDuration: companionDuration)
    case "command_batch", "render_preview", "doc_export", "doc_copy":
      var program = try SessionProgram(name, args: args, host: self)
      return try program.run(&self)
    case "doc_save":
      let d = try session.document(id)
      guard let image = media[d.id] else { throw SessionError("Missing image") }
      let edit = CompositeEdit.from(d.edits)
      let target = sidecars[d.id]
      guard let write, let destination = path ?? target?.path,
        destination.lowercased().hasSuffix(".xmp"),
        let relative = try write.relative(destination), !relative.isEmpty
      else {
        throw InvalidArguments("Need a write root and a valid .xmp save target")
      }
      let full = URL(fileURLWithPath: write.path).appendingPathComponent(relative)
        .standardizedFileURL.path
      guard pendingWrites[full] == nil else { throw SessionError("Desktop save in progress") }
      let expected = target?.path == full ? target?.stamp : nil
      let xml = XMPSidecarService.encode(
        edit: edit, originalOrientation: image.orientation, gyroConfig: d.current.gyro)
      let stamp = try write.stage(destination, data: Data(xml.utf8)).publish(replacing: expected)
      sidecars[d.id] = SidecarTarget(path: full, stamp: stamp)
      session.markSaved(d.id)
    default: throw InvalidArguments("Unsupported tool")
    }
    return ["document": summary(try session.document(id))]
  }
}
