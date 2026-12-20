import Foundation

/// All host access and stdout writes run on owner. Only image work and staging run elsewhere.
final class JobDispatcher {
  let owner = DispatchQueue(label: "Spectrum.session.owner")
  let pending = DispatchGroup()
  private let worker = DispatchQueue(label: "Spectrum.render", qos: .userInitiated)
  private var requests = [String: String]()
  private var remoteEndpoints = [String: SessionEndpoint]()

  private func key(_ id: Any) throws -> String {
    if let s = id as? String { return "string:" + s }
    if let n = id as? Int, CFGetTypeID(id as CFTypeRef) != CFBooleanGetTypeID() {
      return "number:" + String(n)
    }
    throw InvalidArguments("Expected string or integer id")
  }

  func cancel(_ id: Any) {
    guard let key = try? key(id), let job = requests[key] else { return }
    if let endpoint = remoteEndpoints[key] {
      // Cancel the acknowledged job on the original endpoint, never a new window.
      _ = try? endpoint.call([
        "tool": "job_cancel", "arguments": ["id": job], "roots": host.rootDescription,
      ])
    } else {
      host.session.cancelJob(job)
    }
  }

  func remote(_ endpoint: SessionEndpoint, name: String, args: JSONObject, id: Any, token: Any?)
    throws
  {
    let key = try key(id)
    guard requests[key] == nil, requests.count < 16 else {
      throw InvalidArguments("Busy or duplicate id")
    }
    if let token { _ = try self.key(token) }
    let roots = host.rootDescription
    let response = try endpoint.call([
      "tool": name, "arguments": args, "roots": roots, "wait": false,
    ])
    if let output = response["finished"] as? JSONObject {
      emit(["jsonrpc": "2.0", "id": id, "result": try toolResult(output)])
      return
    }
    guard let job = response["job"] as? String else { throw SessionError("Missing job identifier") }
    requests[key] = job
    remoteEndpoints[key] = endpoint
    if let token { progress(token, 0) }
    pending.enter()
    DispatchQueue.global(qos: .userInitiated).async {
      let result = Result { () throws -> JSONObject in
        var last = 0
        while true {
          Thread.sleep(forTimeInterval: 0.1)
          let reply = try endpoint.call([
            "tool": "control.poll", "arguments": ["id": job], "roots": roots,
          ])
          if let value = reply["finished"] as? JSONObject { return value }
          guard let current = reply["progress"] as? Int else {
            throw SessionError("Missing progress")
          }
          if let token, current > last {
            last = current
            self.owner.async { self.progress(token, current) }
          }
        }
      }
      self.owner.async {
        defer { self.pending.leave() }
        self.requests[key] = nil
        self.remoteEndpoints[key] = nil
        do { emit(["jsonrpc": "2.0", "id": id, "result": try toolResult(result.get())]) } catch {
          emit(["jsonrpc": "2.0", "id": id, "result": toolError(error)])
        }
      }
    }
  }

  private func progress(_ token: Any, _ value: Int) {
    emit([
      "jsonrpc": "2.0", "method": "notifications/progress",
      "params": ["progressToken": token, "progress": value, "total": 100],
    ])
  }

  func start(_ name: String, args: JSONObject, id: Any, token: Any?, mcp: Bool) throws {
    let key = try key(id)
    guard requests[key] == nil else { throw InvalidArguments("Duplicate pending request id") }
    if let token { _ = try self.key(token) }
    var program = try SessionProgram(name, args: args, host: host)
    let step = try program.advance(&host)
    pending.enter()
    let run = Execution(id: id, key: key, token: token, mcp: mcp, program: program)
    resume(run, step)
  }

  /// Accessed on the serial owner only, including progress throttling between steps.
  private final class Execution {
    let id: Any
    let key: String
    let token: Any?
    let mcp: Bool
    var program: SessionProgram
    var reported = -1
    var last = -Double.infinity

    init(id: Any, key: String, token: Any?, mcp: Bool, program: SessionProgram) {
      self.id = id
      self.key = key
      self.token = token
      self.mcp = mcp
      self.program = program
    }
  }

  private func finish(_ run: Execution, _ result: Result<JSONObject, Error>) {
    defer { pending.leave() }
    requests[run.key] = nil
    do {
      let value = try result.get()
      if run.mcp {
        emit(["jsonrpc": "2.0", "id": run.id, "result": try toolResult(value)])
      } else {
        emit(["id": run.id, "result": value])
      }
    } catch {
      if run.mcp {
        emit(["jsonrpc": "2.0", "id": run.id, "result": toolError(error)])
      } else {
        emit(["id": run.id, "error": String(describing: error)])
      }
    }
  }

  private func resume(_ run: Execution, _ step: SessionProgram.Step) {
    switch step {
    case .finished(let value): finish(run, .success(value))
    case .render(let request):
      requests[run.key] = request.job.id
      worker.async {
        let result = Result {
          try request.run { value in
            self.owner.async {
              guard let token = run.token, !request.job.progress.isCancelled else { return }
              let now = ProcessInfo.processInfo.systemUptime
              let percent = run.program.progress(value)
              guard now - run.last >= 0.1, percent > run.reported else { return }
              run.last = now
              run.reported = percent
              self.progress(token, percent)
            }
          }
        }
        self.owner.async {
          let completed = Result { try host.poll(request, result) }
          do {
            let next = try run.program.advance(&host, completed: completed)
            self.resume(run, next)
          } catch { self.finish(run, .failure(error)) }
        }
      }
    }
  }
}
