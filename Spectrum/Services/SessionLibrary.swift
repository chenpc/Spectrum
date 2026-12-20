import Darwin
import Foundation

extension SpectrumSession {
  struct Selection: Equatable {
    var folder: String?
    var paths = Set<String>()
    var anchor: String?

    mutating func replace(_ ordered: [String]) {
      paths = Set(ordered)
      anchor = ordered.last
    }

    mutating func move(by offset: Int, in order: [String], clamp: Bool = true) {
      guard let first = order.first else { return }
      guard let anchor, let index = order.firstIndex(of: anchor) else {
        replace([first])
        return
      }
      let next = index + offset
      if clamp || order.indices.contains(next) {
        replace([order[min(max(0, next), order.count - 1)]])
      }
    }

    mutating func toggle(_ path: String) {
      if paths.remove(path) != nil {
        if anchor == path { anchor = paths.sorted().first }
      } else {
        paths.insert(path)
        anchor = path
      }
    }

    mutating func extend(to path: String, in order: [String]) {
      guard let start = order.firstIndex(of: anchor ?? order.first ?? path),
        let end = order.firstIndex(of: path)
      else {
        replace([path])
        return
      }
      paths = Set(order[min(start, end)...max(start, end)])
      anchor = path
    }
  }
}

struct LibraryEntry: Sendable {
  let path: String
  let kind: String
  let size: Int64
  let modified: Int
  var companion: String?

  func summary(selected: Bool) -> JSONObject {
    var result: JSONObject = [
      "name": name, "path": path, "kind": kind, "size": size, "modified": modified,
      "selected": selected,
    ]
    if let companion { result["livePhotoMovie"] = companion }
    return result
  }

  var photo: PhotoItem? {
    guard kind != "folder" else { return nil }
    return PhotoItem(
      filePath: path, fileName: name, dateTaken: Date(timeIntervalSince1970: Double(modified)),
      fileSize: size, isVideo: kind == "video", livePhotoMovPath: companion)
  }
  var name: String { (path as NSString).lastPathComponent }
  var base: String { (name as NSString).deletingPathExtension.lowercased() }
}

extension AutomationRoot {
  // The same traversal is used by the desktop search task and by automation.
  // Resolve every directory against the descriptor again, including after a rename.
  func search(_ folder: String, query: String?, limit: Int, directoryLimit: Int = .max) throws
    -> (items: [LibraryEntry], truncated: Bool)
  {
    let text = query?.trimmingCharacters(in: .whitespacesAndNewlines)
    guard (text?.count ?? 2) >= 2, (1...500).contains(limit) else {
      throw InvalidArguments("Expected at least two search characters and a limit of 1...500")
    }
    var pending = [folder]
    var visited = 0
    var items = [LibraryEntry]()
    while let current = pending.popLast() {
      try Task.checkCancellation()
      guard visited < directoryLimit else { return (items, true) }
      visited += 1
      guard let (_, children) = try listing(current) else {
        if visited == 1 { throw SessionError("Search folder not found") }
        continue
      }
      for child in children {
        if child.kind == "folder" { pending.append(child.path) }
        if text.map({ child.name.localizedCaseInsensitiveContains($0) }) ?? (child.kind != "folder")
        {
          if items.count == limit { return (items, true) }
          items.append(child)
        }
      }
    }
    return (items, false)
  }

  /// Directory enumeration and metadata checks stay relative to the open capability.
  /// Open "." afresh so two scans never share a directory cursor.
  func listing(_ folder: String) throws -> (String, [LibraryEntry])? {
    guard let relative = try relative(folder) else { return nil }
    var directory = openat(fd, ".", O_DIRECTORY | O_RDONLY | O_CLOEXEC)
    guard directory >= 0 else { throw SessionError("Cannot open folder") }
    var absolute = path
    for component in relative.split(separator: "/") where component != "." {
      let next = openat(
        directory, String(component), O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      let failure = errno
      close(directory)
      if next < 0 && failure == ENOENT { return nil }
      guard next >= 0 else { throw SessionError("Invalid folder") }
      directory = next
      absolute = (absolute as NSString).appendingPathComponent(String(component))
    }
    guard let stream = fdopendir(directory) else {
      close(directory)
      throw SessionError("Cannot enumerate folder")
    }
    defer { closedir(stream) }
    var entries = [LibraryEntry]()
    var movies = [String: String]()
    while true {
      errno = 0
      guard let next = readdir(stream) else {
        if errno != 0 { throw SessionError("Directory read failed") }
        break
      }
      let name = withUnsafeBytes(of: next.pointee.d_name) {
        String(bytes: $0.prefix(Int(next.pointee.d_namlen)), encoding: .utf8)
      }
      guard let name, !name.hasPrefix(".") else { continue }
      var info = stat()
      guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
      let url = URL(fileURLWithPath: name, isDirectory: false)
      let kind: String
      switch info.st_mode & S_IFMT {
      case S_IFDIR:
        if url.isSkippedCameraDirectory { continue }
        kind = "folder"
      case S_IFREG:
        if url.isVideoFile {
          kind = "video"
        } else if url.isImageFile {
          kind = "photo"
        } else {
          continue
        }
      default: continue
      }
      let entry = LibraryEntry(
        path: (absolute as NSString).appendingPathComponent(name),
        kind: kind, size: info.st_size, modified: info.st_mtimespec.tv_sec)
      if url.pathExtension.lowercased() == "mov" { movies[entry.base] = entry.path }
      entries.append(entry)
    }
    var companions = Set<String>()
    for index in entries.indices where entries[index].kind == "photo" {
      if let mov = movies[entries[index].base] {
        entries[index].companion = mov
        companions.insert(mov)
      }
    }
    entries.removeAll { companions.contains($0.path) }
    entries.sort {
      if ($0.kind == "folder") != ($1.kind == "folder") { return $0.kind == "folder" }
      if $0.modified != $1.modified { return $0.modified > $1.modified }
      return $0.path < $1.path
    }
    return (absolute, entries)
  }
}

extension SessionHost {
  // Explicit presentation is separate from doc_open and never consumes a background edit.
  mutating func showMedia(_ requested: String?) throws -> JSONObject {
    guard let requested, !requested.isEmpty else {
      throw InvalidArguments("Select a media file first")
    }
    let path: String
    if !requested.hasPrefix("/"), let folder = session.selection.folder {
      path = (folder as NSString).appendingPathComponent(requested)
    } else {
      path = requested
    }
    for root in reads {
      guard let relative = try root.relative(path) else { continue }
      let parent = (relative as NSString).deletingLastPathComponent
      guard let (folder, entries) = try root.listing(parent.isEmpty ? "." : parent),
        let entry = entries.first(where: {
          $0.name == (relative as NSString).lastPathComponent && $0.kind != "folder"
        })
      else { continue }
      let sidebar = try sidebarFor(folder, root: root)
      let result = try call("doc_open", ["path": entry.path])
      let doc = try session.document()
      session.browse(root: sidebar, folder: folder)
      if session.flatPhotos.isEmpty { session.flatPhotos = entries.compactMap(\.photo) }
      session.selection.replace([entry.path])
      session.searchText = ""
      session.returnToSelection = nil
      guard var item = entry.photo else { throw SessionError("Expected media") }
      item.duration = doc.video?.duration
      item.orientation = media[doc.id]?.orientation
      session.present(item)
      return result
    }
    throw SessionError("No readable media in authorized roots")
  }

  private func sidebarFor(_ folder: String, root: AutomationRoot) throws -> String {
    if !isWindow { return root.path }
    // Match AutomationRoot's spelling of system aliases such as /private/var.
    // Keep the original sidebar key for SwiftData selection.
    let roots = session.mountedRoots + [session.sidebarRoot].compactMap { $0 }
    guard
      let sidebar = roots.filter({ key in
        let path = URL(fileURLWithPath: key).standardizedFileURL.path
        return folder == path || folder.hasPrefix(path == "/" ? "/" : path + "/")
      })
        .max(by: { $0.count < $1.count })
    else {
      throw SessionError("Add this folder to the desktop sidebar first")
    }
    return sidebar
  }

  mutating func library(_ tool: String, _ args: JSONObject) throws -> JSONObject {
    let requested = args["folder"] as? String ?? session.selection.folder ?? "."
    let offset = args["offset"] as? Int ?? 0
    let limit = args["limit"] as? Int ?? 100
    guard !requested.isEmpty, offset >= 0, (1...500).contains(limit) else {
      throw InvalidArguments("Expected folder, nonnegative offset and limit in 1...500")
    }
    for root in reads {
      guard let (folder, contents) = try root.listing(requested) else { continue }
      let listed = contents.map(\.path)
      let allowed = Set(listed)
      let order =
        session.selection.folder == folder && Set(session.gridOrder) == allowed
        ? session.gridOrder : listed
      if tool == "library_browse" {
        let sidebar = try sidebarFor(folder, root: root)
        session.browse(root: sidebar, folder: folder)
        session.present(nil)
        session.returnToSelection = nil
        session.searchText = ""
        session.refreshGeneration &+= 1
        if !isWindow { session.flatPhotos = contents.compactMap(\.photo) }
      }
      if tool == "library_navigate" {
        guard let action = args["action"] as? String,
          !isWindow || session.selection.folder == folder
        else {
          throw SessionError("Browse this folder first")
        }
        if let detail = session.detail, ["next", "previous"].contains(action) {
          let photos = session.flatPhotos.map(\.filePath).filter(allowed.contains)
          guard let i = photos.firstIndex(of: detail.filePath) else {
            throw SessionError("No visible photo here")
          }
          let next = i + (action == "next" ? 1 : -1)
          guard photos.indices.contains(next) else { throw SessionError("End of filmstrip") }
          return try showMedia(photos[next])
        }
        var selection =
          session.selection.folder == folder ? session.selection : .init(folder: folder)
        let columns = session.gridColumns
        switch action {
        case "all": selection.replace(order)
        case "clear": selection.replace([])
        case "previous": selection.move(by: -1, in: order)
        case "next": selection.move(by: 1, in: order)
        case "up": selection.move(by: -columns, in: order, clamp: false)
        case "down": selection.move(by: columns, in: order, clamp: false)
        case "pageUp": selection.move(by: -columns * session.gridRows, in: order)
        case "pageDown": selection.move(by: columns * session.gridRows, in: order)
        case "parent":
          return try library(
            "library_browse", ["folder": (folder as NSString).deletingLastPathComponent])
        case "open":
          guard let path = selection.anchor, let entry = contents.first(where: { $0.path == path })
          else {
            throw SessionError("Select an item first")
          }
          if entry.kind == "folder" { return try library("library_browse", ["folder": path]) }
          return try showMedia(path)
        default: throw InvalidArguments("Unknown navigation action")
        }
        session.selection = selection
      }
      if tool == "library_select" {
        guard !isWindow || session.selection.folder == folder else {
          throw SessionError("Select the displayed folder in Live mode")
        }
        guard let names = args["paths"] as? [String], names.count <= 500 else {
          throw InvalidArguments("Expected up to 500 media paths")
        }
        let ordered = try names.map { name -> String in
          let path = name.hasPrefix("/") ? name : (folder as NSString).appendingPathComponent(name)
          guard allowed.contains(path) else { throw SessionError("Item not listed in folder") }
          return path
        }
        var selection =
          session.selection.folder == folder ? session.selection : .init(folder: folder)
        switch args["mode"] as? String ?? "replace" {
        case "replace": selection.replace(ordered)
        case "toggle": for path in ordered { selection.toggle(path) }
        case "extend" where ordered.count == 1: selection.extend(to: ordered[0], in: order)
        default: throw InvalidArguments("Expected replace, toggle or extend with one target")
        }
        session.selection = selection
      }
      let selection = session.selection.folder == folder ? session.selection.paths : []
      let query = args["query"] as? String ?? ""
      let matches = contents.filter {
        (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query))
          && (tool != "library_select" || selection.contains($0.path))
      }
      let rows = matches.dropFirst(offset).prefix(limit).map { item -> JSONObject in
        item.summary(selected: selection.contains(item.path))
      }
      return [
        "folder": folder, "total": matches.count, "items": rows, "selectedCount": selection.count,
      ]
    }
    throw SessionError("Folder outside readable roots or unavailable")
  }
}
