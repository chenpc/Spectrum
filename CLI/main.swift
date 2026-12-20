import Foundation

func json(_ value: JSONObject) throws -> String {
  String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
}

func emit(_ value: JSONObject) {
  if let line = try? json(value) { FileHandle.standardOutput.write(Data((line + "\n").utf8)) }
}

var host = SessionHost()
var client = LiveClient()
let jobs = JobDispatcher()

func toolResult(_ result: JSONObject) throws -> JSONObject {
  if let data = result["data"] as? String {
    return ["content": [["type": "image", "mimeType": "image/png", "data": data]]]
  }
  return [
    "content": [["type": "text", "text": try json(result)]], "isError": result["error"] != nil,
  ]
}

func toolError(_ error: Error) -> JSONObject {
  ["isError": true, "content": [["type": "text", "text": String(describing: error)]]]
}

let resources = ["app://document": "doc_inspect", "app://commands": "command_list"]

func rpc(_ request: JSONObject) throws -> JSONObject {
  guard let method = request["method"] as? String else { throw InvalidArguments("Missing method") }
  let params = request["params"] as? JSONObject ?? [:]
  switch method {
  case "initialize":
    return [
      "protocolVersion": "2025-06-18",
      "capabilities": ["tools": JSONObject(), "resources": JSONObject()],
      "serverInfo": ["name": "Spectrum", "version": "1"],
    ]
  case "ping": return [:]
  case "resources/list":
    return [
      "resources": resources.map {
        ["uri": $0.key, "name": $0.value, "mimeType": "application/json"]
      }
    ]
  case "resources/read":
    guard let uri = params["uri"] as? String, let name = resources[uri] else {
      throw InvalidArguments("Unknown resource")
    }
    return [
      "contents": [
        ["uri": uri, "mimeType": "application/json", "text": try json(invoke(name, [:]))]
      ]
    ]
  case "tools/list":
    return [
      "tools": SessionHost.signatures.keys.sorted().map { name -> JSONObject in
        let read = [
          "command_list", "doc_inspect", "render_preview", "list_documents", "agent_folders",
          "jobs_list", "library_search", "library_list", "media_metadata", "ui_inspect",
        ].contains(name)
        return [
          "name": name, "inputSchema": SessionHost.schema(name),
          "annotations": ["readOnlyHint": read, "idempotentHint": read],
        ]
      }
    ]
  case "tools/call":
    guard let name = params["name"] as? String,
      let args = (params["arguments"] ?? JSONObject()) as? JSONObject
    else { throw InvalidArguments("Expected name and arguments object") }
    do {
      return try toolResult(invoke(name, args))
    } catch let error as InvalidArguments { throw error } catch { return toolError(error) }
  default: throw SessionError("Unknown method")
  }
}

func process(_ line: Data, mcp: Bool) {
  var id: Any = NSNull()
  func fail(_ code: Int, _ message: String) {
    emit(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
  }
  guard line.count <= 1_048_576, String(data: line, encoding: .utf8) != nil,
    let value = try? JSONSerialization.jsonObject(with: line, options: .fragmentsAllowed)
  else { return fail(-32700, "Invalid JSON or oversized line") }
  guard let request = value as? JSONObject else { return fail(-32600, "Expected object") }
  do {
    if mcp {
      guard request["jsonrpc"] as? String == "2.0", request["method"] is String else {
        return fail(-32600, "Invalid request")
      }
      let params = request["params"] as? JSONObject ?? [:]
      if request["method"] as? String == "notifications/cancelled", let target = params["requestId"]
      {
        jobs.cancel(target)
        return
      }
      guard let key = request["id"] else { return }
      id = key
      if request["method"] as? String == "tools/call", let name = params["name"] as? String,
        SessionProgram.needsWorker(name, params["arguments"] as? JSONObject ?? [:])
      {
        guard let args = (params["arguments"] ?? JSONObject()) as? JSONObject else {
          throw InvalidArguments("Expected arguments object")
        }
        do {
          if let endpoint = try client.endpoint() {
            try jobs.remote(
              endpoint, name: name, args: args, id: id,
              token: (params["_meta"] as? JSONObject)?["progressToken"])
            return
          }
          try jobs.start(
            name, args: args, id: id, token: (params["_meta"] as? JSONObject)?["progressToken"],
            mcp: true)
        } catch let error as InvalidArguments { throw error } catch {
          emit(["jsonrpc": "2.0", "id": id, "result": toolError(error)])
        }
        return
      }
      emit(["jsonrpc": "2.0", "id": id, "result": try rpc(request)])
    } else {
      guard let tool = request["tool"] as? String,
        let args = (request["arguments"] ?? JSONObject()) as? JSONObject
      else { throw InvalidArguments("Expected tool and arguments") }
      if let key = request["id"] {
        id = key
        if SessionProgram.needsWorker(tool, args) {
          try jobs.start(tool, args: args, id: key, token: nil, mcp: false)
        } else {
          emit(["id": id, "result": try host.call(tool, args)])
        }
      } else {
        emit(try host.call(tool, args))
      }
    }
  } catch { fail(error is InvalidArguments ? -32602 : -32601, String(describing: error)) }
}

do {
  var args = CommandLine.arguments.dropFirst()
  guard let mode = args.popFirst(), ["run", "serve", "mcp"].contains(mode) else {
    throw InvalidArguments(
      "Usage: spectrum-cli run|serve|mcp --headless --automation-read-root DIR [--automation-write-root DIR]"
    )
  }
  var headless = false
  var listenPort: UInt16?
  var steps = [JSONObject]()
  while let flag = args.popFirst() {
    if flag == "--save" && mode == "run" && (args.first?.hasPrefix("--") ?? true) {
      steps.append(["tool": "doc_save"])
      continue
    }
    if flag == "--live", mode == "run" {
      client.live = true
      continue
    }
    if flag == "--server", mode == "mcp" || mode == "run" {
      client.tcp = true
      continue
    }
    if flag == "--headless", mode == "mcp" {
      headless = true
      continue
    }
    guard let value = args.popFirst(), !value.hasPrefix("--") else {
      throw InvalidArguments("Missing value for " + flag)
    }
    switch flag {
    case "--tcp" where mode == "serve" && listenPort == nil:
      guard let port = UInt16(value) else { throw InvalidArguments("Expected TCP port 0...65535") }
      listenPort = port
    case "--when-closed" where mode == "mcp":
      guard let policy = LiveClient.Closed(rawValue: value) else {
        throw InvalidArguments("Expected launch, headless or error")
      }
      client.closed = policy
    case "--automation-read-root": try host.grantRead(value)
    case "--automation-write-root" where host.write == nil: try host.grantWrite(value)
    case "--open" where mode == "run": steps.append(["tool": "doc_open", "path": value])
    case "--export" where mode == "run": steps.append(["tool": "doc_export", "path": value])
    case "--save" where mode == "run": steps.append(["tool": "doc_save", "path": value])
    case "--tool" where mode == "run":
      guard let request = try JSONSerialization.jsonObject(with: Data(value.utf8)) as? JSONObject,
        let name = request["tool"] as? String,
        request.keys.allSatisfy({ ["tool", "arguments"].contains($0) }),
        let arguments = (request["arguments"] ?? JSONObject()) as? JSONObject,
        arguments["tool"] == nil
      else { throw InvalidArguments("Expected tool and arguments object") }
      try host.validate(name, arguments)
      var step = arguments
      step["tool"] = name
      steps.append(step)
    case "--command" where mode == "run":
      guard var step = try JSONSerialization.jsonObject(with: Data(value.utf8)) as? JSONObject
      else {
        throw InvalidArguments("Expected command object")
      }
      step["tool"] = "command_run"
      steps.append(step)
    default: throw InvalidArguments("Unexpected or repeated flag " + flag)
    }
  }
  guard !host.reads.isEmpty || host.write != nil else {
    throw InvalidArguments("Supply --automation-read-root or --automation-write-root")
  }
  if client.tcp && (client.live || headless || client.closed != .error) {
    throw InvalidArguments("--server cannot be combined with --headless or fallback")
  }
  if let listenPort {
    try MainActor.assumeIsolated { try serveTCP(port: listenPort) }
  } else if mode == "run" {
    // Pin a single invocation to the same endpoint, even if discovery changes mid-run.
    let endpoint = try client.endpoint()
    func runStep(_ name: String, _ arguments: JSONObject) throws -> JSONObject {
      try host.validate(name, arguments)
      if let endpoint {
        return try endpoint.call([
          "tool": name, "arguments": arguments, "roots": host.rootDescription,
        ])
      }
      return try host.call(name, arguments)
    }
    var last: JSONObject?
    for var step in steps {
      if let tool = step.removeValue(forKey: "tool") as? String {
        let output = try runStep(tool, step)
        if output["error"] != nil {
          emit(output)
          exit(1)
        }
        last = output
      }
    }
    if CommandLine.arguments.contains("--tool"), let last {
      emit(last)
    } else {
      emit(try runStep("doc_inspect", [:]))
    }
  } else {
    client.live = mode == "mcp" && !headless
    var line = Data()
    while true {
      let chunk = FileHandle.standardInput.availableData
      if chunk.isEmpty { break }
      jobs.owner.sync {
        for byte in chunk {
          if byte == 10 {
            autoreleasepool { process(line, mcp: mode == "mcp") }
            line.removeAll(keepingCapacity: true)
          } else if line.count <= 1_048_576 {
            line.append(byte)
          }
        }
      }
    }
    jobs.owner.sync { if !line.isEmpty { process(line, mcp: mode == "mcp") } }
    jobs.pending.wait()
  }
} catch {
  FileHandle.standardError.write(Data("\(error)\n".utf8))
  exit(2)
}
