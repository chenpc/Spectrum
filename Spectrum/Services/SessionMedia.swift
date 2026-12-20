import Darwin
import Foundation
import ImageIO
import os

/// Resolve each component relative to an already-open directory. No symlinks.
final class AutomationRoot: Sendable {
  let path: String
  let configuredPath: String
  let fd: Int32

  init(_ path: String) throws {
    guard !path.isEmpty, !path.utf8.contains(0) else { throw SessionError("Invalid root") }
    configuredPath = path
    self.path = URL(fileURLWithPath: path).standardizedFileURL.path
    fd = open(self.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { throw SessionError("Cannot open root: " + path) }
  }
  deinit { close(fd) }

  func relative(_ name: String) throws -> String? {
    guard !name.utf8.contains(0), !name.split(separator: "/").contains("..") else {
      throw SessionError("Invalid path")
    }
    if !name.hasPrefix("/") { return name }
    if name == path { return "" }
    let prefix = path == "/" ? "/" : path + "/"
    return name.hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : nil
  }

  private func inDirectory<T>(_ name: String, missing: T?, _ action: (Int32, String) throws -> T)
    throws -> T
  {

    guard let relative = try relative(name) else { throw SessionError("Outside root") }
    var parts = relative.split(separator: "/").map(String.init)
    guard let leaf = parts.popLast(), leaf != "." else { throw SessionError("Missing filename") }
    var parent = fd
    defer { if parent != fd { close(parent) } }
    for part in parts {
      let next = openat(parent, part, O_DIRECTORY | O_NOFOLLOW | O_RDONLY)
      if next < 0 && errno == ENOENT, let missing { return missing }
      guard next >= 0 else { throw SessionError("Invalid directory") }
      if parent != fd { close(parent) }
      parent = next
    }
    return try action(parent, leaf)
  }

  /// A target is replaceable only if the same document read this Spectrum
  /// sidecar through a shared capability or created it on a previous save.
  func sidecarTarget(_ name: String) throws -> SidecarTarget {
    guard let handle = try input(name) else { return SidecarTarget(path: name, stamp: nil) }
    var info = stat()
    guard fstat(handle.fileDescriptor, &info) == 0, info.st_size <= 1_048_576,
      let data = try handle.readToEnd(),
      let content = String(data: data, encoding: .utf8),
      content.contains("x:xmptk=\"Spectrum 1.0\""),
      let document = try? XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever),
      document.rootElement()?.localName == "xmpmeta"
    else { throw SessionError("Existing XMP is not a Spectrum sidecar. Save to a new path.") }
    return SidecarTarget(path: name, stamp: FileStamp(info))
  }

  func createFolder(_ name: String) throws {
    try inDirectory(name, missing: nil) { parent, leaf in
      guard !leaf.hasPrefix("."), mkdirat(parent, leaf, 0o700) == 0 else {
        throw SessionError("Cannot create folder (existing items protected)")
      }
    }
  }

  func renameFolder(_ path: String, to name: String) throws {
    guard !name.isEmpty, !name.contains("/"), !name.utf8.contains(0), !name.hasPrefix(".") else {
      throw InvalidArguments("Expected a single visible folder name")
    }
    try inDirectory(path, missing: nil) { parent, leaf in
      var info = stat()
      guard !leaf.hasPrefix("."), fstatat(parent, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0,
        info.st_mode & S_IFMT == S_IFDIR,
        renameatx_np(parent, leaf, parent, name, UInt32(RENAME_EXCL)) == 0
      else {
        throw SessionError("Cannot rename folder (existing items protected)")
      }
    }
  }

  func stage(_ name: String, writer: (FileHandle) throws -> Void) throws -> PendingFile {
    try inDirectory(name, missing: nil) { parent, leaf in
      try PendingFile(parent: parent, leaf: leaf, writer: writer)
    }
  }

  func stage(_ name: String, data: Data) throws -> PendingFile {
    try inDirectory(name, missing: nil) { parent, leaf in
      try PendingFile(parent: parent, leaf: leaf, data: data)
    }
  }

  func access(_ name: String, writing data: Data? = nil, checkOnly: Bool = false) throws -> Data? {
    if let data {
      try stage(name, data: data).publish()
      return nil
    }
    guard let handle = try input(name) else { return nil }
    if checkOnly { return Data() }
    return try handle.readToEnd() ?? Data()
  }

  func input(_ name: String) throws -> FileHandle? {
    return try inDirectory(name, missing: .some(nil)) { parent, leaf in
      let input = openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
      if input < 0 && errno == ENOENT { return nil }
      guard input >= 0 else { throw SessionError("Cannot read file") }
      let handle = FileHandle(fileDescriptor: input, closeOnDealloc: true)
      var info = stat()
      guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
        throw SessionError("Expected regular file")
      }
      return handle
    }
  }
}

struct FileStamp: Equatable {
  let device: dev_t
  let inode: ino_t
  let size: Int64
  let seconds: Int
  let nanos: Int

  init(_ info: stat) {
    device = info.st_dev
    inode = info.st_ino
    size = info.st_size
    seconds = info.st_mtimespec.tv_sec
    nanos = info.st_mtimespec.tv_nsec
  }
}

struct SidecarTarget {
  let path: String
  let stamp: FileStamp?
}

/// Write on the worker. Publish exclusively on the owner queue after checking cancellation.
final class PendingFile: Sendable {
  private let directory: Int32
  private let leaf: String
  private let temporary = ".spectrum-" + UUID().uuidString
  private let ownership = OSAllocatedUnfairLock(initialState: false)

  convenience init(parent: Int32, leaf: String, data: Data) throws {
    try self.init(parent: parent, leaf: leaf) { try $0.write(contentsOf: data) }
  }

  init(parent: Int32, leaf: String, writer: (FileHandle) throws -> Void) throws {
    self.leaf = leaf
    directory = dup(parent)
    guard directory >= 0 else { throw SessionError("Cannot retain output directory") }
    let out = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
    guard out >= 0 else { throw SessionError("Cannot create temporary file") }
    ownership.withLock { $0 = true }
    let handle = FileHandle(fileDescriptor: out, closeOnDealloc: true)
    do {
      try writer(handle)
      try handle.close()
    } catch {
      unlinkat(directory, temporary, 0)
      ownership.withLock { $0 = false }
      throw error
    }
  }

  @discardableResult
  func publish(replacing stamp: FileStamp? = nil) throws -> FileStamp {
    try ownership.withLock { ownsFile in
      var info = stat()
      if let stamp {
        guard fstatat(directory, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0,
          info.st_mode & S_IFMT == S_IFREG, FileStamp(info) == stamp
        else {
          throw SessionError("Output changed since open or last save")
        }
      }
      guard ownsFile, fstatat(directory, temporary, &info, AT_SYMLINK_NOFOLLOW) == 0,
        renameatx_np(directory, temporary, directory, leaf, stamp == nil ? UInt32(RENAME_EXCL) : 0)
          == 0
      else {
        throw SessionError("Cannot create output (existing files protected)")
      }
      ownsFile = false
      return FileStamp(info)
    }
  }

  deinit {
    if ownership.withLock({ $0 }) { unlinkat(directory, temporary, 0) }
    if directory >= 0 { close(directory) }
  }

}

struct SessionMedia {
  private enum Source {
    case photo(Data)
    case movie(SessionVideo)
  }
  private let source: Source
  let movie: SessionVideo.Info?
  let longestSide: Int
  let orientation: Int
  let gyro: String?
  let initial: [EditOp]

  init(file: FileHandle, path: String, sidecar: Data?) throws {
    let ext = (path as NSString).pathExtension.lowercased()
    if URL(fileURLWithPath: path, isDirectory: false).isVideoFile {
      let video = try SessionVideo(handle: file, ext: ext)
      let info = try video.inspect()
      source = .movie(video)
      movie = info
      longestSide = info.longestSide
      orientation = 1
    } else {
      let data = try file.readToEnd() ?? Data()
      source = .photo(data)
      movie = nil
      guard let image = CGImageSourceCreateWithData(data as CFData, nil),
        let props = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [String: Any]
      else { throw SessionError("Cannot decode image") }
      longestSide = max(
        props[kCGImagePropertyPixelWidth as String] as? Int ?? 0,
        props[kCGImagePropertyPixelHeight as String] as? Int ?? 0)
      guard longestSide > 0 else { throw SessionError("Missing image dimensions") }
      orientation = props[kCGImagePropertyOrientation as String] as? Int ?? 1
    }
    let ori = orientation
    let xmp = sidecar.flatMap { XMPSidecarService.decode($0, originalOrientation: ori) }
    gyro = xmp?.gyroConfig
    initial = try xmp?.operations() ?? []
  }

  func copyOriginal(to output: FileHandle, checkpoint: (Int) throws -> Void) throws {
    switch source {
    case .photo(let bytes):
      try checkpoint(1)
      try output.write(contentsOf: bytes)
    case .movie(let video):
      var offset: Int64 = 0
      while offset < video.length {
        try checkpoint(Int(99 * Double(offset) / Double(video.length)))
        var chunk = Data(count: Int(min(video.length - offset, 1024 * 1024)))
        let n = chunk.withUnsafeMutableBytes {
          pread(video.handle.fileDescriptor, $0.baseAddress, $0.count, offset)
        }
        guard n > 0 else { throw SessionError("Cannot read original movie") }
        chunk.count = n
        try output.write(contentsOf: chunk)
        offset += Int64(n)
      }
    }
    try checkpoint(99)
  }

  func metadata() throws -> JSONObject {
    switch source {
    case .movie(let clip):
      guard let movie else { throw SessionError("Missing video information") }
      return [
        "kind": "video", "duration": movie.duration, "fps": movie.fps,
        "pixelWidth": movie.width, "pixelHeight": movie.height, "bytes": clip.length,
        "codec": movie.codec,
      ]
    case .photo(let data):
      guard let decoder = CGImageSourceCreateWithData(data as CFData, nil) else {
        throw SessionError("Cannot read metadata")
      }
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601
      let fields = try encoder.encode(EXIFService.readEXIF(from: decoder))
      var info = try JSONSerialization.jsonObject(with: fields) as? JSONObject ?? [:]
      info["kind"] = "photo"
      info["bytes"] = data.count
      info["hdr"] = HDRFormat.detect(source: decoder)?.badgeLabel ?? "SDR"
      return info
    }
  }

  func render(
    _ edit: CompositeEdit, size: Int, time: Double, jpeg: Bool, checkpoint: (Int) throws -> Void
  )
    throws -> Data
  {
    try checkpoint(1)
    var image: CGImage
    let failure = SessionError("Preview failed")
    switch source {
    case .movie(let video):
      image = try video.frame(at: time, size: size)
    case .photo(let bytes):
      // ImageIO decoder state is private to this worker.
      guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else {
        throw SessionError("Could not open image snapshot")
      }
      if jpeg, HDRFormat.detect(source: source) == .hlg {
        guard let raw = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw failure }
        try checkpoint(35)
        let data = try HLGExportService.encodedJPEG(raw, orientation: orientation, edit: edit)
        try checkpoint(90)
        return data
      }
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: size,
      ]
      guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
      else {
        throw failure
      }
      image = thumbnail
    }
    try checkpoint(35)
    image = try Self.apply(edit, to: image)
    try checkpoint(65)
    let data = try Self.encode(image, jpegQuality: jpeg ? 0.95 : nil)
    try checkpoint(90)
    return data
  }

  static func apply(_ edit: CompositeEdit, to original: CGImage) throws -> CGImage {
    var image = original
    let failure = SessionError("Image transformation failed")
    if edit.flipH {
      guard let flipped = flipCGImage(image, horizontal: true) else { throw failure }
      image = flipped
    }
    // The bitmap context is y-up. SwiftUI and crop coordinates are y-down.
    guard let rotated = rotateCGImage(image, degrees: -edit.rotation) else { throw failure }
    image = rotated
    if let c = edit.crop {
      guard
        let cropped = image.cropping(
          to: c.pixelRect(imageWidth: image.width, imageHeight: image.height))
      else { throw failure }
      image = cropped
    }
    return image
  }

  static func encode(_ image: CGImage, jpegQuality: Float?) throws -> Data {
    let data = NSMutableData()
    let type = jpegQuality == nil ? "public.png" : "public.jpeg"
    guard let dest = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else {
      throw SessionError("Cannot create image destination")
    }
    let properties = jpegQuality.map {
      [kCGImageDestinationLossyCompressionQuality: $0] as CFDictionary
    }
    CGImageDestinationAddImage(dest, image, properties)
    guard CGImageDestinationFinalize(dest) else { throw SessionError("Image encoding failed") }
    return data as Data
  }
}
