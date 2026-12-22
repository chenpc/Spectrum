import AppKit
import Foundation

/// Resolve each live request independently. Once a fallback owns documents it stays headless.
struct LiveClient {
  enum Closed: String { case error, launch, headless }
  var live = false
  var tcp = false
  var closed = Closed.error

  mutating func endpoint() throws -> SessionEndpoint? {
    if tcp { return try SessionEndpoint.discover(in: SessionEndpoint.headlessDirectory) }
    guard live else { return nil }
    if let endpoint = try? SessionEndpoint.discover() { return endpoint }
    switch closed {
    case .error: throw SessionError("Start Spectrum without --disable-mcp or enable Automation in Settings")
    case .headless:
      live = false
      return nil
    case .launch:
      let folder = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        .deletingLastPathComponent()
      let candidates = [
        folder.appendingPathComponent("Spectrum.app"),
        folder.appendingPathComponent("DerivedData/Build/Products/Debug/Spectrum.app"),
      ]
      guard let app = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) })
      else { throw SessionError("No Spectrum.app beside the CLI") }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
      process.arguments = [app.path, "--args", "--headless"]
      process.standardInput = FileHandle.nullDevice
      process.standardOutput = FileHandle.nullDevice
      try process.run()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else { throw SessionError("Could not launch Spectrum") }
      for _ in 0..<100 {
        if let endpoint = try? SessionEndpoint.discover() { return endpoint }
        Thread.sleep(forTimeInterval: 0.1)
      }
      throw SessionError("Enable Automation in Spectrum Settings")
    }
  }
}

func invoke(_ name: String, _ args: JSONObject) throws -> JSONObject {
  if let endpoint = try client.endpoint() {
    return try endpoint.call(["tool": name, "arguments": args, "roots": host.rootDescription])
  }
  return try host.call(name, args)
}

@MainActor
func serveTCP(port: UInt16) throws {
  let owner = WindowSession()
  owner.host = host
  let control = DesktopControl(directory: SessionEndpoint.headlessDirectory)
  let actual = try control.serve(owner, port: port)
  let sources = [SIGINT, SIGTERM].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler {
      control.detach(owner)
      exit(0)
    }
    source.resume()
    return source
  }
  emit([
    "port": actual, "address": "127.0.0.1", "directory": SessionEndpoint.headlessDirectory.path,
  ])
  withExtendedLifetime(sources) { RunLoop.main.run() }
}
