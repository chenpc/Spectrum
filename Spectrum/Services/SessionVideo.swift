import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// AVFoundation reads byte ranges from the descriptor granted by AutomationRoot.
/// Never hand a caller-supplied path or a playlist URL to a decoder.
final class SessionVideo: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
  let handle: FileHandle
  let asset: AVURLAsset
  let type: UTType
  let length: Int64
  private let queue = DispatchQueue(label: "Spectrum.video.ranges")

  init(handle: FileHandle, ext: String) throws {
    self.handle = handle
    let types: [String: UTType] = [
      "mp4": .mpeg4Movie, "mov": .quickTimeMovie, "m4v": .mpeg4Movie,
      "mpeg": .mpeg, "mpg": .mpeg, "avi": .avi,
    ]
    guard let type = types[ext] ?? UTType(filenameExtension: ext, conformingTo: .movie),
      let url = URL(string: "spectrum-media://local/clip.\(ext)")
    else {
      throw SessionError("Unsupported movie type")
    }
    self.type = type
    var info = stat()
    guard fstat(handle.fileDescriptor, &info) == 0, info.st_size > 0 else {
      throw SessionError("Empty movie")
    }
    length = info.st_size
    asset = AVURLAsset(
      url: url,
      options: [
        AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
      ])
    super.init()
    asset.resourceLoader.setDelegate(self, queue: queue)
  }

  func resourceLoader(
    _ loader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
  ) -> Bool {
    guard request.request.url == asset.url else { return false }
    if let info = request.contentInformationRequest {
      info.contentType = type.identifier
      info.contentLength = length
      info.isByteRangeAccessSupported = true
      request.finishLoading()
      return true
    }
    guard let data = request.dataRequest else { return false }
    var offset = data.currentOffset
    guard offset >= 0, offset <= length, data.requestedLength >= 0 else { return false }
    let count =
      data.requestsAllDataToEndOfResource
      ? length - offset : min(Int64(data.requestedLength), length - offset)
    let end = offset + count
    while offset < end && !request.isCancelled {
      var buffer = Data(count: Int(min(end - offset, 256 * 1024)))
      let n = buffer.withUnsafeMutableBytes {
        pread(handle.fileDescriptor, $0.baseAddress, $0.count, offset)
      }
      guard n > 0 else {
        request.finishLoading(with: SessionError("Movie read failed"))
        return true
      }
      buffer.count = n
      data.respond(with: buffer)
      offset += Int64(n)
    }
    if !request.isCancelled { request.finishLoading() }
    return true
  }

  struct Info {
    let duration: Double
    let width: Int
    let height: Int
    let codec: String
    var longestSide: Int { max(width, height) }
    let fps: Double
  }

  func inspect() throws -> Info {
    try Self.wait { [self] in
      guard let track = try await asset.loadTracks(withMediaType: .video).first else {
        throw SessionError("No video track")
      }
      let duration = try await asset.load(.duration).seconds
      let (size, fps) = try await track.load(.naturalSize, .nominalFrameRate)
      let side = max(size.width, size.height)
      guard duration.isFinite, duration > 0, size.width.isFinite, size.height.isFinite,
        size.width >= 1, size.height >= 1, side <= 65536
      else {
        throw SessionError("Invalid movie metadata")
      }
      let format = try await track.load(.formatDescriptions).first
      let subtype = format.map { CMFormatDescriptionGetMediaSubType($0) } ?? 0
      let codec = withUnsafeBytes(of: subtype.bigEndian) { String(decoding: $0, as: UTF8.self) }
      return Info(
        duration: duration, width: Int(size.width), height: Int(size.height),
        codec: codec, fps: fps.isFinite ? Double(fps) : 0)
    }
  }

  func frame(at seconds: Double, size: Int) throws -> CGImage {
    try Self.wait { [self] in
      let generator = AVAssetImageGenerator(asset: asset)
      generator.appliesPreferredTrackTransform = true
      generator.maximumSize = CGSize(width: size, height: size)
      generator.requestedTimeToleranceBefore = .positiveInfinity
      generator.requestedTimeToleranceAfter = .zero
      let time = CMTime(seconds: seconds, preferredTimescale: 60000)
      return try await generator.image(at: time).image
    }
  }

  // The synchronous host API also runs in a CLI without a main run loop.
  private final class Completion<T>: @unchecked Sendable {
    let ready = DispatchSemaphore(value: 0)
    var value: Result<T, Error>?
  }

  private static func wait<T>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
    let result = Completion<T>()
    let task = Task.detached {
      do { result.value = .success(try await body()) } catch { result.value = .failure(error) }
      result.ready.signal()
    }
    guard result.ready.wait(timeout: .now() + 15) == .success, let value = result.value else {
      task.cancel()
      throw SessionError("Timed out decoding movie")
    }
    return try value.get()
  }
}
