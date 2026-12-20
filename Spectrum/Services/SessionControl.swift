import CryptoKit
import Darwin
import Foundation

/// One loopback connection per tool call. A discovery record contains no secret.
struct SessionEndpoint: Codable {
  let version: Int
  let pid: Int32
  let port: UInt16
  let tokenPath: String
  let appVersion: String
  let jsonLines: Bool

  static var headlessDirectory: URL {
    directory.appendingPathComponent("Headless", isDirectory: true)
  }

  static var directory: URL {
    #if SESSION_SMOKE
      return URL(fileURLWithPath: ProcessInfo.processInfo.environment["SPECTRUM_TEST_DIR"]!)
    #else
      return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Spectrum/Automation", isDirectory: true)
    #endif
  }

  static func discover(in directory: URL = directory) throws -> SessionEndpoint {
    let url = directory.appendingPathComponent("agent-connection.json")
    guard let data = try? Data(contentsOf: url),
      let endpoint = try? JSONDecoder().decode(Self.self, from: data),
      endpoint.version == 1, endpoint.port > 0, endpoint.pid > 1, kill(endpoint.pid, 0) == 0,
      endpoint.tokenPath == directory.appendingPathComponent("agent-control.token").path
    else { throw SessionError("No running Spectrum window with automation enabled") }
    return endpoint
  }

  func call(_ body: JSONObject) throws -> JSONObject {
    let token = open(tokenPath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard token >= 0 else { throw SessionError("Missing control token") }
    defer { close(token) }
    var info = stat()
    var bytes = [UInt8](repeating: 0, count: 32)
    guard fstat(token, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
      info.st_mode & 0o777 == 0o600, info.st_size == 32, read(token, &bytes, 32) == 32
    else { throw SessionError("Invalid control token permissions or size") }
    let channel = try ControlChannel(fd: socket(AF_INET, SOCK_STREAM, 0))
    try withLocalAddress(port) { addr, size in
      guard Darwin.connect(channel.fd, addr, size) == 0 else {
        throw SessionError("Cannot connect to Spectrum")
      }
    }
    try channel.authenticate(key: SymmetricKey(data: bytes), server: false)
    let data = try JSONSerialization.data(withJSONObject: body)
    let reply: Data
    do {
      try channel.sendFrame(data, jsonLines: jsonLines)
      reply = try channel.receiveFrame(limit: 64 << 20, jsonLines: jsonLines)
    } catch {
      throw SessionError("Control reply lost, outcome unknown. Inspect before retrying.")
    }
    guard let response = try JSONSerialization.jsonObject(with: reply) as? JSONObject else {
      throw SessionError("Invalid control reply")
    }
    if let invalid = response["invalid"] as? String { throw InvalidArguments(invalid) }
    if let error = response["error"] as? String { throw SessionError(error) }
    guard let result = response["result"] as? JSONObject else {
      throw SessionError("Missing result")
    }
    return result
  }
}

private func withLocalAddress(
  _ port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> Void
) rethrows {
  var addr = sockaddr_in()
  addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  addr.sin_family = sa_family_t(AF_INET)
  addr.sin_port = port.bigEndian
  addr.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
  try withUnsafePointer(to: &addr) { ptr in
    try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
      try body($0, socklen_t(MemoryLayout<sockaddr_in>.size))
    }
  }
}

private final class ControlChannel {
  let fd: Int32
  init(fd: Int32) throws {
    self.fd = fd
    guard fd >= 0 else { throw SessionError("Control socket unavailable") }
    var enabled: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
    setTimeout(5)
  }
  deinit { if fd >= 0 { close(fd) } }

  private func setTimeout(_ seconds: Int) {
    var interval = timeval(tv_sec: seconds, tv_usec: 0)
    for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
      setsockopt(fd, SOL_SOCKET, option, &interval, socklen_t(MemoryLayout<timeval>.size))
    }
  }

  private func sendBytes(_ data: Data) throws {
    try data.withUnsafeBytes { buffer in
      var offset = 0
      while offset < data.count {
        let n = send(fd, buffer.baseAddress!.advanced(by: offset), data.count - offset, 0)
        guard n > 0 else { throw SessionError("Control send failed") }
        offset += n
      }
    }
  }

  private func receive(_ count: Int) throws -> Data {
    var data = Data(count: count)
    try data.withUnsafeMutableBytes { buffer in
      var offset = 0
      while offset < count {
        let n = recv(fd, buffer.baseAddress!.advanced(by: offset), count - offset, 0)
        guard n > 0 else { throw SessionError("Control receive failed") }
        offset += n
      }
    }
    return data
  }

  private var incoming = Data()

  func sendFrame(_ data: Data, jsonLines: Bool) throws {
    if jsonLines {
      try sendBytes(data + Data([10]))
      return
    }
    guard let length = UInt32(exactly: data.count) else {
      throw SessionError("Oversized control frame")
    }
    try sendBytes(withUnsafeBytes(of: length.bigEndian) { Data($0) })
    try sendBytes(data)
  }

  func receiveFrame(limit: Int, jsonLines: Bool) throws -> Data {
    if jsonLines {
      var start = incoming.startIndex
      while true {
        if let end = incoming[start...].firstIndex(of: 10) {
          let frame = Data(incoming[..<end])
          incoming.removeSubrange(...end)
          guard frame.count <= limit else { throw SessionError("Oversized control line") }
          return frame
        }
        guard incoming.count <= limit else { throw SessionError("Oversized control line") }
        let previous = incoming.count
        var bytes = [UInt8](repeating: 0, count: 16384)
        let n = recv(fd, &bytes, 16384, 0)
        guard n > 0 else { throw SessionError("Control input ended") }
        incoming.append(contentsOf: bytes.prefix(n))
        start = incoming.startIndex + previous
      }
    }
    let length = try receive(4).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).bigEndian) }
    guard (1...limit).contains(length) else { throw SessionError("Invalid control frame size") }
    return try receive(length)
  }

  func authenticate(key: SymmetricKey, server: Bool) throws {
    let nonce = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    if !server { try sendBytes(nonce) }
    let peer = try receive(32)
    let transcript = server ? peer + nonce : nonce + peer
    func message(_ role: String) -> Data { Data("spectrum-control-v1 \(role)".utf8) + transcript }
    func prove(_ role: String) throws {
      try sendBytes(Data(HMAC<SHA256>.authenticationCode(for: message(role), using: key)))
    }
    func verify(_ role: String) throws {
      guard
        HMAC<SHA256>.isValidAuthenticationCode(
          try receive(32), authenticating: message(role), using: key)
      else { throw SessionError("Control authentication failed") }
    }
    if server {
      try sendBytes(nonce)
      try prove("server")
      try verify("client")
    } else {
      try verify("server")
      try prove("client")
    }
    setTimeout(65)
  }
}

final class SessionListener {
  private let source: DispatchSourceRead
  private let lockDescriptor: Int32
  private let directory: URL
  private let key = SymmetricKey(size: .bits256)
  private let slots = DispatchSemaphore(value: 8)
  let port: UInt16

  init(
    directory: URL = SessionEndpoint.directory, port: UInt16 = 0, jsonLines: Bool = false,
    handle: @escaping (JSONObject) throws -> JSONObject
  ) throws {
    self.directory = directory
    let manager = FileManager.default
    try manager.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var info = stat()
    guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
      info.st_uid == geteuid(), info.st_mode & 0o077 == 0
    else { throw SessionError("Unsafe control directory") }
    let lock = open(
      directory.appendingPathComponent("listener.lock").path,
      O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard lock >= 0 else { throw SessionError("Cannot lock discovery directory") }
    guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
      close(lock)
      throw SessionError("Another session owns the control endpoint")
    }
    lockDescriptor = lock
    var ownsLock = false
    defer { if !ownsLock { close(lock) } }
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw SessionError("Cannot create listener") }
    var started = false
    defer { if !started { close(fd) } }
    var reuse: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
    try withLocalAddress(port) { address, size in
      guard bind(fd, address, size) == 0, listen(fd, 8) == 0 else {
        throw SessionError("Cannot listen on loopback")
      }
    }
    var address = sockaddr_in()
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    let status = withUnsafeMutablePointer(to: &address) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
    }
    guard status == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
      throw SessionError("Cannot configure listener")
    }
    self.port = UInt16(bigEndian: address.sin_port)
    let token = directory.appendingPathComponent("agent-control.token")
    let record = directory.appendingPathComponent("agent-connection.json")
    let endpoint = SessionEndpoint(
      version: 1, pid: getpid(), port: self.port, tokenPath: token.path,
      appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        ?? "development", jsonLines: jsonLines)
    try key.withUnsafeBytes { try Data($0).write(to: token, options: .atomic) }
    guard chmod(token.path, 0o600) == 0 else { throw SessionError("Cannot protect token") }
    try JSONEncoder().encode(endpoint).write(to: record, options: .atomic)
    let queue = DispatchQueue(label: "Spectrum.control.accept")
    source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setCancelHandler { close(fd) }
    source.setEventHandler { [key, slots] in
      let client = accept(fd, nil, nil)
      guard client >= 0 else { return }
      guard slots.wait(timeout: .now()) == .success else {
        close(client)
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        defer { slots.signal() }
        do {
          guard fcntl(client, F_SETFL, 0) == 0 else {
            close(client)
            return
          }
          let channel = try ControlChannel(fd: client)
          try channel.authenticate(key: key, server: true)
          while true {
            let data = try channel.receiveFrame(limit: (1 << 20) + 65536, jsonLines: jsonLines)
            let reply: JSONObject
            do {
              guard let request = try? JSONSerialization.jsonObject(with: data) as? JSONObject
              else {
                throw InvalidArguments("Invalid JSON request")
              }
              if request["tool"] as? String == "auth" || request["method"] as? String == "auth" {
                throw InvalidArguments("Already authenticated")
              }
              reply = ["result": try handle(request)]
            } catch let error as InvalidArguments { reply = ["invalid": error.description] } catch {
              reply = ["error": String(describing: error)]
            }
            try channel.sendFrame(
              JSONSerialization.data(withJSONObject: reply), jsonLines: jsonLines)
          }
        } catch { return }
      }
    }
    ownsLock = true
    started = true
    source.resume()
  }

  deinit {
    source.cancel()
    defer { close(lockDescriptor) }
    for name in ["agent-connection.json", "agent-control.token"] {
      try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
    }
  }
}

/// A timeout can withdraw a queued command, but cannot undo one already running.
/// The owner is the only executor. The socket worker waits without holding the lock.
final class ControlTicket: @unchecked Sendable {
  private enum State {
    case queued, running, expired
    case replied(Result<JSONObject, Error>)
  }

  private let lock = NSLock()
  private let ready = DispatchSemaphore(value: 0)
  private var state = State.queued
  private let operation: @MainActor () throws -> JSONObject

  init(_ operation: @escaping @MainActor () throws -> JSONObject) {
    self.operation = operation
  }

  @MainActor func dispatch() {
    let run = lock.withLock {
      guard case .queued = state else { return false }
      state = .running
      return true
    }
    guard run else { return }
    let response = Result { try operation() }
    lock.withLock { state = .replied(response) }
    ready.signal()
  }

  func wait(seconds: Double = 60) throws -> JSONObject {
    _ = ready.wait(timeout: .now() + seconds)
    return try lock.withLock {
      switch state {
      case .queued, .expired:
        state = .expired
        throw SessionError("timeout: not run")
      case .running:
        throw SessionError("timeout: no reply in " + String(format: "%g", seconds) + "s")
      case .replied(let value): return try value.get()
      }
    }
  }

  static func perform(_ operation: @escaping @MainActor () throws -> JSONObject) throws
    -> JSONObject
  {
    let ticket = ControlTicket(operation)
    DispatchQueue.main.async { ticket.dispatch() }
    return try ticket.wait()
  }
}
