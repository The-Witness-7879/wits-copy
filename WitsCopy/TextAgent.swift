import AppKit
import Darwin
import Defaults
import os

/// One local request per connection. The client never launches the app or opens its store.
final class TextAgent {
  enum Failure: UInt8, Error {
    case invalid = 2, notFound, conflict, notText, saveFailed, tooLarge, unavailable, stale
  }

  enum Command: UInt8 {
    case add = 1, get, status, list, search, update, delete, items, itemUpdate
    case tags, tagAdd, tagUpdate, tagDelete, tagMerge
  }

  static let limit = 8 * 1024 * 1024
  private let source: DispatchSourceRead
  private let path: String

  // One permission grant per listener. An old worker must never inherit a later opt-in.
  private struct Session {
    var revoked = false
    var client: Int32?
  }
  private let session = OSAllocatedUnfairLock(initialState: Session())
  @MainActor private static var listener: TextAgent?
  @MainActor private static var startup: Task<Void, Never>?
#if DEBUG
  // Tests can revoke consent after a full frame arrives but before it reaches the model.
  @MainActor static var beforeRequestProbe: (() -> Void)?
#endif

  /// A launch argument or global default is not an opt-in saved by this installation.
  static var hasConsent: Bool {
    let domain = LabRuntime.isIsolated
      ? LabRuntime.isolatedDefaultsSuite as CFString : kCFPreferencesCurrentApplication
    return CFPreferencesCopyValue(Defaults.Keys.allowLocalAutomation.name as CFString, domain,
                                  kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Bool == true
  }

  @MainActor
  static func setEnabled(_ enabled: Bool) {
    // Revoke synchronously in the toggle action, not in a delayed defaults observer.
    if !enabled { stop() }
    Defaults[.allowLocalAutomation] = enabled
    if enabled { startIfAllowed() }
  }

  @MainActor
  static func startIfAllowed() {
    guard hasConsent, listener == nil, startup == nil else { return }
    startup = Task { @MainActor in
      guard !Task.isCancelled else { return }
      defer { if !Task.isCancelled { startup = nil } }
      do {
        // A hidden panel need not have run its first SwiftUI task yet.
        try await History.shared.loadIfNeeded()
        guard !Task.isCancelled, hasConsent else { return }
        listener = try TextAgent()
      } catch {
        guard !Task.isCancelled else { return }
        setEnabled(false)
        NSLog("WitsCopy local text agent unavailable")
      }
    }
  }

  /// Termination tears down the listener without changing the user's preference.
  @MainActor
  static func stop() {
    startup?.cancel()
    startup = nil
    listener = nil
  }

  /// Lookup, version check and save are one main-actor turn, even with simultaneous clients.
  /// Use the complete live pool, never the visible search results or a truncated preview.
  @MainActor
  static func perform(_ command: Command, input: Data) throws -> Data {
    if command == .status {
      guard input.isEmpty else { throw Failure.invalid }
      let info = Bundle.main.infoDictionary
      let version = info?["CFBundleShortVersionString"] as? String ?? "?"
      let build = info?["CFBundleVersion"] as? String ?? "?"
      return Data("WitsCopy \(version) build \(build) pid \(getpid())\n".utf8)
    }
    guard input.count <= limit else { throw Failure.tooLarge }
    guard let fields = try? JSONDecoder().decode([String: String].self, from: input) else { throw Failure.invalid }
    switch command {
    case .tags, .tagAdd, .tagUpdate, .tagDelete, .tagMerge:
      return try manageTags(command, fields: fields)
    default:
      return try manage(command, fields: fields)
    }
  }

  static func runCLI(_ args: [String]) -> Int32 {
    do {
      let command: Command
      switch args {
      case ["add"]: command = .add
      case ["get"]: command = .get
      case ["status"]: command = .status
      case ["list"]: command = .list
      case ["search"]: command = .search
      case ["update"]: command = .update
      case ["delete"]: command = .delete
      case ["items"]: command = .items
      case ["item-update"]: command = .itemUpdate
      case ["tags"]: command = .tags
      case ["tag-add"]: command = .tagAdd
      case ["tag-update"]: command = .tagUpdate
      case ["tag-delete"]: command = .tagDelete
      case ["tag-merge"]: command = .tagMerge
      default: throw Failure.invalid
      }
      var request = Data([command.rawValue])
      if command != .status {
        guard isatty(STDIN_FILENO) == 0 else { throw Failure.invalid }
        while let chunk = try FileHandle.standardInput.read(upToCount: 65536), !chunk.isEmpty {
          request.append(chunk)
          guard request.count <= limit + 1 else { throw Failure.tooLarge }
        }
      }
      let reply = try exchange(request)
      guard let code = reply.first else { throw Failure.unavailable }
      if code != 0 { throw Failure(rawValue: code) ?? Failure.unavailable }
      try FileHandle.standardOutput.write(contentsOf: reply.dropFirst())
      return 0
    } catch {
      // Never print a JSON, model or system error: it may contain user data.
      let failure = error as? Failure ?? .unavailable
      fputs("WitsCopy: \(failure)\n", stderr)
      return Int32(failure.rawValue)
    }
  }

  // MARK: - Private AF_UNIX transport

  /// Use Darwin's per-user directory (not caller-controlled TMPDIR). A PID-specific socket
  /// isolates test hosts and other installed copies; verify the server PID before sending stdin.
  private static func socketPath(_ pid: pid_t) throws -> String {
    var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
    let length = confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, buffer.count)
    guard length > 1, length <= buffer.count else { throw Failure.unavailable }
    let dir = String(cString: buffer)
    var info = stat()
    guard dir.hasSuffix("/"),
          lstat(dir, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
      throw Failure.unavailable
    }
    return dir + "WitsCopy-\(pid).sock"
  }

  private static func socket(at path: String, listening: Bool) throws -> FileHandle {
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    guard path.utf8CString.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw Failure.unavailable }
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw Failure.unavailable }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    let result = withUnsafePointer(to: &address) { ptr in
      ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { addr in
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        return listening ? bind(fd, addr, size) : connect(fd, addr, size)
      }
    }
    guard result == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw Failure.unavailable }
    return handle
  }

  private static func checkPeer(_ fd: Int32, server: pid_t? = nil) throws {
    var uid: uid_t = 0, gid: gid_t = 0
    var flag: Int32 = 1
    var timeout = timeval(tv_sec: 10, tv_usec: 0)
    let size = socklen_t(MemoryLayout<timeval>.size)
    guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
          fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, 0) == 0,
          setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size)) == 0,
          setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, size) == 0,
          setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, size) == 0 else { throw Failure.unavailable }
    if let server {
      var pid: pid_t = 0
      var length = socklen_t(MemoryLayout<pid_t>.size)
      guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid == server else {
        throw Failure.unavailable
      }
    }
  }

  private static func exchange(_ request: Data) throws -> Data {
    guard let executable = Bundle.main.executableURL, let id = Bundle.main.bundleIdentifier else {
      throw Failure.unavailable
    }
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: id).filter {
      $0.processIdentifier != getpid() && $0.executableURL == executable && !$0.isTerminated
    }
    guard apps.count == 1, let pid = apps.first?.processIdentifier else { throw Failure.unavailable }
    let connection = try socket(at: socketPath(pid), listening: false)
    try checkPeer(connection.fileDescriptor, server: pid)
    try send(request, to: connection)
    return try receive(from: connection)
  }

  private init() throws {
    let path = try Self.socketPath(getpid())
    // Only a stale endpoint for this process ID may be replaced.
    var info = stat()
    if lstat(path, &info) == 0 {
      guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFSOCK else { throw Failure.unavailable }
      unlink(path)
    }
    let listener = try Self.socket(at: path, listening: true)
    let fd = listener.fileDescriptor
    guard chmod(path, 0o600) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0, listen(fd, 16) == 0 else {
      unlink(path)
      throw Failure.unavailable
    }
    self.path = path
    let queue = DispatchQueue(label: "WitsCopy.text-agent")
    source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setCancelHandler { try? listener.close() }
    // No strong capture of the listener: stop() must not wait for a blocking read or main.sync.
    source.setEventHandler { [session] in
      let client = accept(fd, nil, nil)
      guard client >= 0 else { return }
      autoreleasepool {
        let connection = FileHandle(fileDescriptor: client, closeOnDealloc: true)
        defer {
          session.withLock { $0.client = nil }
          try? connection.close()
        }
        let allowed = session.withLock { state in
          guard !state.revoked else { return false }
          state.client = client
          return true
        }
        guard allowed else { return }
        try? Self.serve(connection, session: session)
      }
    }
    source.resume()
  }

  deinit {
    // Interrupt a partial frame immediately. The serial worker alone closes the client FD.
    session.withLock { state in
      state.revoked = true
      if let fd = state.client { shutdown(fd, SHUT_RDWR) }
    }
    source.cancel()
    unlink(path)
  }

  private static func serve(_ connection: FileHandle, session: OSAllocatedUnfairLock<Session>) throws {
    try checkPeer(connection.fileDescriptor)
    let request = try receive(from: connection)
    guard let byte = request.first, let command = Command(rawValue: byte) else { throw Failure.invalid }
    let reply: Data
    do {
      let output = try DispatchQueue.main.sync {
#if DEBUG
        beforeRequestProbe?()
#endif
        // Re-check at execution, not just at accept: the user can disable and re-enable while
        // a complete request is queued for the main actor. Never consult a replacement listener.
        guard session.withLock({ !$0.revoked }), hasConsent else {
          throw Failure.unavailable
        }
        return try perform(command, input: request.dropFirst())
      }
      reply = Data([0]) + output
    } catch {
      reply = Data([(error as? Failure ?? .unavailable).rawValue])
    }
    try send(reply, to: connection)
  }

  // A length prefix prevents a disconnected peer from committing or returning a partial frame.
  private static func send(_ data: Data, to connection: FileHandle) throws {
    let header = withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) }
    try connection.write(contentsOf: header)
    try connection.write(contentsOf: data)
  }

  private static func receive(from connection: FileHandle) throws -> Data {
    func read(_ count: Int) throws -> Data {
      var bytes = Data()
      while bytes.count < count {
        guard let chunk = try connection.read(upToCount: count - bytes.count), !chunk.isEmpty else {
          throw Failure.unavailable
        }
        bytes.append(chunk)
      }
      return bytes
    }
    let count = try read(4).reduce(0) { ($0 << 8) | Int($1) }
    guard (1...limit + 1).contains(count) else { throw Failure.tooLarge }
    return try read(count)
  }
}
