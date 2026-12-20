import Foundation

struct RenderRequest: Sendable {
  let job: SpectrumSession.Job
  let image: SessionMedia
  let size: Int
  let output: (AutomationRoot, String)?

  enum Output: Sendable {
    case png(String)
    case file(PendingFile, String)
    case original(PendingFile, String)

    func publish() throws -> JSONObject {
      switch self {
      case .png(let encoded): return ["mimeType": "image/png", "data": encoded]
      case .original(let pending, let path):
        try pending.publish()
        return ["path": path, "original": true]
      case .file(let pending, let path):
        try pending.publish()
        return [
          "path": path,
          "mimeType": path.lowercased().hasSuffix(".png") ? "image/png" : "image/jpeg",
        ]
      }
    }
  }

  func run(report: (Int) -> Void) throws -> Output {
    if job.operation == "doc_copy", let (root, name) = output {
      let staged = try root.stage(name) { file in
        try image.copyOriginal(to: file) { value in
          guard !job.progress.isCancelled else { throw SessionError("Job cancelled") }
          job.progress.completedUnitCount = Int64(value)
          report(value)
        }
      }
      return .original(staged, name)
    }
    let jpeg = output.map { !$0.1.lowercased().hasSuffix(".png") } ?? false
    let data = try image.render(job.edit, size: size, time: job.time, jpeg: jpeg) { value in
      guard !job.progress.isCancelled else { throw SessionError("Job cancelled") }
      job.progress.completedUnitCount = Int64(value)
      report(value)
    }
    if let (root, name) = output {
      return .file(try root.stage(name, data: data), name)
    }
    return .png(data.base64EncodedString())
  }
}

extension SessionHost {
  mutating func prepare(_ name: String, _ args: JSONObject) throws -> RenderRequest {
    try validate(name, args)
    let document = try session.document(args["doc"] as? String)
    if isWindow { try loadWindowMedia(document) }
    guard var image = media[document.id] else { throw SessionError("Missing image") }
    var size = args["max_side"] as? Int ?? 1024
    var output: (AutomationRoot, String)?
    if name == "doc_copy" {
      let source = URL(fileURLWithPath: document.path, isDirectory: false)
      guard let write, let path = args["path"] as? String, source.isMediaFile,
        !source.pathExtension.isEmpty, !((path as NSString).lastPathComponent.hasPrefix(".")),
        (path as NSString).pathExtension.lowercased() == source.pathExtension.lowercased(),
        try write.relative(path) != nil
      else {
        throw InvalidArguments(
          "Expected a new media path with the original extension under write root")
      }
      output = (write, path)
    } else if name == "doc_export" {
      guard let write, let path = args["path"] as? String,
        ["jpg", "jpeg", "png"].contains((path as NSString).pathExtension.lowercased()),
        try write.relative(path) != nil
      else { throw InvalidArguments("Expected PNG or JPEG path under write root") }
      size = image.longestSide
      output = (write, path)
    } else if !(1...2048).contains(size) {
      throw InvalidArguments("max_side must be 1...2048")
    }
    var companionTime: Double?
    if name == "render_preview", let live = document.livePlayback, live.playing {
      let time = live.seconds
      let clip = try companionMedia(document)
      if let duration = clip.movie?.duration, time < duration {
        image = clip
        companionTime = time
      }
    }
    return RenderRequest(
      job: try session.beginJob(name, doc: document.id, companionTime: companionTime),
      image: image, size: size, output: output)
  }

  mutating func poll(_ request: RenderRequest, _ result: Result<RenderRequest.Output, Error>) throws
    -> JSONObject
  {
    try session.finishJob(request.job)
    return try result.get().publish()
  }
}

/// A batch yields to the host only at a render boundary. Its continuation and
/// already published steps stay on the session owner, never on the worker.
struct SessionProgram {
  enum Step {
    case render(RenderRequest)
    case finished(JSONObject)
  }

  private let tool: String
  private let args: JSONObject
  private let steps: [JSONObject]
  private var results: [JSONObject] = []
  private var remaining: Int

  static func needsWorker(_ tool: String, _ args: JSONObject) -> Bool {
    switch tool {
    case "doc_export", "doc_copy", "render_preview": return true
    case "command_run":
      return ["file.export", "file.copyOriginal"].contains(args["id"] as? String ?? "")
    case "command_batch":
      return (args["commands"] as? [JSONObject])?.contains { needsWorker("command_run", $0) }
        ?? false
    default: return false
    }
  }

  init(_ tool: String, args: JSONObject, host: SessionHost) throws {
    try host.validate(tool, args)
    self.tool = tool
    self.args = args
    remaining = host.batchReplyBudget
    steps = args["commands"] as? [JSONObject] ?? []
    guard steps.count <= 256 else { throw InvalidArguments("Expected up to 256 commands") }
  }

  func progress(_ value: Int) -> Int {
    guard tool == "command_batch", !steps.isEmpty else { return value }
    return (100 * results.count + value) / steps.count
  }

  private func prepare(_ tool: String, _ arguments: JSONObject, host: inout SessionHost) throws
    -> RenderRequest
  {
    if tool == "command_run" {
      try host.validate(tool, arguments)
      guard let params = arguments["params"] as? JSONObject, params.count == 1,
        let path = params["path"] as? String
      else { throw InvalidArguments("Expected output path") }
      var output: JSONObject = ["path": path]
      output["doc"] = arguments["doc"]
      return try host.prepare(
        arguments["id"] as? String == "file.copyOriginal" ? "doc_copy" : "doc_export", output)
    }
    return try host.prepare(tool, arguments)
  }

  mutating func advance(_ host: inout SessionHost, completed: Result<JSONObject, Error>? = nil)
    throws -> Step
  {
    if tool != "command_batch" {
      if let completed { return .finished(try completed.get()) }
      return .render(try prepare(tool, args, host: &host))
    }
    var previous = completed
    while results.count < steps.count {
      do {
        let result: JSONObject
        if let finished = previous {
          previous = nil
          result = try finished.get()
        } else {
          var step = steps[results.count]
          if let doc = args["doc"] { step["doc"] = doc }
          if Self.needsWorker("command_run", step) {
            return .render(try prepare("command_run", step, host: &host))
          }
          result = try host.call("command_run", step)
        }
        remaining -= try JSONSerialization.data(withJSONObject: result).count + 1
        if remaining < 0 {
          return .finished([
            "completed": results.count + 1, "failed": 0, "results": results,
            "error": "Batch reply budget exceeded after command. Inspect before retrying.",
          ])
        }
        results.append(result)
      } catch {
        return .finished([
          "completed": results.count, "failed": 1, "results": results,
          "error": String(describing: error),
        ])
      }
    }
    return .finished(["completed": results.count, "failed": 0, "results": results])
  }

  mutating func run(_ host: inout SessionHost) throws -> JSONObject {
    var step = try advance(&host)
    while true {
      switch step {
      case .finished(let value): return value
      case .render(let request):
        let rendered = Result { try request.run { _ in } }
        let completed = Result { try host.poll(request, rendered) }
        step = try advance(&host, completed: completed)
      }
    }
  }
}
