import Containerization
import ContainerizationError
import ContainerizationOS
import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Allocates exclusive leases from one VM's predeclared vsock mappings.
public actor KrunPortPool {
  /// A guest port and its host socket, valid until returned to the issuing pool.
  public struct Lease: Sendable, Hashable {
    /// The guest-facing vsock port.
    public let port: UInt32
    /// The Unix socket path the host must listen on.
    public let path: String
  }

  private let name: String
  private let rotateReleased: Bool
  private var available: [Lease]

  /// Creates a pool from the VM's fixed socket layout.
  ///
  /// - Parameters:
  ///   - entries: Distinct mappings reserved for this pool.
  ///   - name: Stream category used in exhaustion diagnostics.
  ///   - rotateReleased: Queues returned ports last to let old connections expire.
  public init(
    entries: [KrunSocketLayout.IOEntry],
    name: String = "I/O",
    rotateReleased: Bool = false
  ) {
    self.name = name
    self.rotateReleased = rotateReleased
    self.available = entries.map { Lease(port: $0.port, path: $0.path) }
  }

  /// Reserves all requested mappings atomically.
  ///
  /// - Throws: An error for a negative count or insufficient free mappings.
  public func take(_ count: Int) throws -> [Lease] {
    guard count >= 0, count <= available.count else {
      throw ContainerizationError(
        .internalError,
        message:
          "libkrun \(name) port pool exhausted (requested \(count), available \(available.count))"
      )
    }
    let leases = Array(available.prefix(count))
    available.removeFirst(count)
    return leases
  }

  /// Returns leases to this pool after their listeners and socket paths are removed.
  public func put(_ leases: [Lease]) {
    available.append(contentsOf: leases)
    if !rotateReleased {
      available.sort { $0.port < $1.port }
    }
  }
}

actor KrunProcessLog {
  private var handle: FileHandle?

  init(path: URL) throws {
    let handle = try FileHandle(forWritingTo: path)
    _ = try handle.seekToEnd()
    self.handle = handle
  }

  func write(_ data: Data) {
    guard let handle else { return }
    do {
      try handle.write(contentsOf: data)
    } catch {
      try? handle.close()
      self.handle = nil
    }
  }

  func close() {
    guard let handle else { return }
    try? handle.close()
    self.handle = nil
  }
}

// Stdout and stderr may share a pipe. Serialize each readiness check and
// write so both relays cannot claim the same space. Waiting yields the actor.
private actor KrunOutputWriter {
  func write(_ data: Data, to host: FileHandle) async -> Bool {
    let fd = host.fileDescriptor
    var offset = 0
    var stalled = 0
    while offset < data.count {
      guard !Task.isCancelled else { return false }
      var info = stat()
      guard fstat(fd, &info) == 0 else { return false }
      let type = info.st_mode & mode_t(S_IFMT)
      var count = data.count - offset
      if type == mode_t(S_IFIFO) {
        // Darwin can report POLLOUT when another atomic write would still
        // block. Limit outstanding bytes on the client pipe to PIPE_BUF.
        let available = Int(PIPE_BUF) - Int(info.st_size)
        if available <= 0 {
          // Let an active reader catch up without a timer on every chunk.
          // Back off when the client has stopped consuming output.
          if stalled < 8 {
            stalled += 1
            await Task.yield()
          } else {
            try? await Task.sleep(for: .milliseconds(1))
          }
          continue
        }
        stalled = 0
        count = min(count, available)
      }
      let written = data.withUnsafeBytes { bytes in
        let buffer = bytes.baseAddress!.advanced(by: offset)
        if type == mode_t(S_IFSOCK) {
          return Darwin.send(fd, buffer, count, MSG_DONTWAIT)
        }
        return Darwin.write(fd, buffer, count)
      }
      if written > 0 {
        offset += written
      } else if written < 0 && errno == EAGAIN {
        await waitUntilWritable(fd)
      } else if written == 0 || errno != EINTR {
        return false
      }
    }
    return true
  }

  // Resume once, after Dispatch has stopped using the descriptor. Either
  // writable space or task cancellation can end this wait.
  private func waitUntilWritable(_ fd: Int32) async {
    let source = DispatchSource.makeWriteSource(fileDescriptor: fd)
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        source.setEventHandler { source.cancel() }
        source.setCancelHandler { continuation.resume() }
        source.activate()
      }
    } onCancel: {
      source.cancel()
    }
  }
}

/// Owns one process's host streams, guest connections and stdio leases.
public final class KrunProcessIO: @unchecked Sendable {
  /// The guest stdin mapping, absent for a closed input stream.
  public let stdinPort: UInt32?
  /// The output mapping, also used for merged terminal output.
  public let stdoutPort: UInt32?
  /// The separate error mapping, absent for terminals.
  public let stderrPort: UInt32?

  private let closeLock = NSLock()
  private var closing: Task<Void, Never>?
  private let pool: KrunPortPool
  private let leases: [KrunPortPool.Lease]
  private let hostHandles: [FileHandle?]
  private let processLog: KrunProcessLog?
  private let listeners: [Socket?]
  private let accepts: [Task<FileHandle?, Error>]
  private var guestHandles = [FileHandle?](repeating: nil, count: 3)
  private var inputTask: Task<Void, Never>?
  private var outputTasks: [Task<Void, Never>] = []

  private init(
    pool: KrunPortPool,
    leases: [KrunPortPool.Lease],
    hostHandles: [FileHandle?],
    processLog: KrunProcessLog?,
    listeners: [Socket?],
    accepts: [Task<FileHandle?, Error>],
    ports: [UInt32?]
  ) {
    self.pool = pool
    self.leases = leases
    self.hostHandles = hostHandles
    self.processLog = processLog
    self.listeners = listeners
    self.accepts = accepts
    self.stdinPort = ports[0]
    self.stdoutPort = ports[1]
    self.stderrPort = ports[2]
  }

  private static func validateOutput(_ handle: FileHandle) throws {
    let fd = handle.fileDescriptor
    var info = stat()
    guard fstat(fd, &info) == 0 else {
      throw ContainerizationError(.invalidArgument, message: "invalid output descriptor")
    }
    guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFIFO) else { return }
    // Only anonymous pipes expose queued bytes through st_size. A blocking
    // FIFO write cannot be canceled, and changing its flags affects the client.
    var pipe = pipe_fdinfo()
    let size = Int32(MemoryLayout.size(ofValue: pipe))
    if proc_pidfdinfo(getpid(), fd, PROC_PIDFDPIPEINFO, &pipe, size) == size { return }
    let flags = fcntl(fd, F_GETFL)
    guard flags >= 0, flags & O_NONBLOCK != 0 else {
      throw KrunFeatureGate.unsupported("blocking named FIFO output")
    }
  }

  /// Opens host listeners before the guest process is created.
  ///
  /// - Parameters:
  ///   - inputHandles: Stdin, stdout and stderr in order. Nil entries omit streams.
  ///     Named FIFOs used for output must already be nonblocking.
  ///   - terminal: Merges stderr into stdout and forbids a separate stderr handle.
  ///   - pool: The VM's stdio mappings.
  /// - Returns: A session the caller must close even if process creation fails.
  /// - Throws: An error for invalid streams, exhausted mappings or listener failure.
  public static func prepare(
    hostHandles inputHandles: [FileHandle?],
    terminal: Bool,
    pool: KrunPortPool
  ) async throws -> KrunProcessIO {
    try await prepare(
      hostHandles: inputHandles,
      terminal: terminal,
      pool: pool,
      processLog: nil
    )
  }

  static func prepare(
    hostHandles inputHandles: [FileHandle?],
    terminal: Bool,
    pool: KrunPortPool,
    processLog: KrunProcessLog?
  ) async throws -> KrunProcessIO {
    var hostHandles = [FileHandle?](repeating: nil, count: 3)
    for i in 0..<min(inputHandles.count, 3) {
      hostHandles[i] = inputHandles[i]
    }
    if terminal, hostHandles[2] != nil {
      await processLog?.close()
      throw ContainerizationError(
        .invalidArgument, message: "stderr cannot be separate when terminal=true")
    }

    let needsStream = [
      hostHandles[0] != nil,
      hostHandles[1] != nil || processLog != nil,
      !terminal && (hostHandles[2] != nil || processLog != nil),
    ]
    let needed = needsStream.filter { $0 }.count
    let leases: [KrunPortPool.Lease]
    do {
      for output in hostHandles.dropFirst().compactMap({ $0 }) {
        try validateOutput(output)
      }
      leases = try await pool.take(needed)
    } catch {
      await processLog?.close()
      throw error
    }
    var leaseIndex = 0
    var ports = [UInt32?](repeating: nil, count: 3)
    var listeners = [Socket?](repeating: nil, count: 3)
    var accepts = [Task<FileHandle?, Error>]()

    do {
      for index in 0..<3 {
        guard needsStream[index] else {
          accepts.append(Task { nil })
          continue
        }
        let lease = leases[leaseIndex]
        let socket = try Socket(
          type: UnixType(path: lease.path, perms: 0o600, unlinkExisting: true),
          closeOnDeinit: true
        )
        leaseIndex += 1
        ports[index] = lease.port
        listeners[index] = socket
        try socket.listen()
        let stream = try socket.acceptStream()
        accepts.append(
          Task {
            var iterator = stream.makeAsyncIterator()
            guard let connection = try await iterator.next() else {
              throw ContainerizationError(
                .internalError,
                message: "stdio vsock mapping \(lease.port) closed before guest connected"
              )
            }
            let fd = dup(connection.fileDescriptor)
            guard fd >= 0 else {
              throw POSIXError(.EIO)
            }
            try? connection.close()
            return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
          }
        )
      }
    } catch {
      for task in accepts {
        task.cancel()
      }
      for listener in listeners.compactMap({ $0 }) {
        try? listener.close()
      }
      await processLog?.close()
      for lease in leases.prefix(leaseIndex) {
        try? FileManager.default.removeItem(atPath: lease.path)
      }
      await pool.put(leases)
      throw error
    }

    return KrunProcessIO(
      pool: pool,
      leases: leases,
      hostHandles: hostHandles,
      processLog: processLog,
      listeners: listeners,
      accepts: accepts,
      ports: ports
    )
  }

  /// Accepts the guest endpoints before process start.
  ///
  /// - Throws: An error if any expected connection fails.
  public func waitForGuestConnections() async throws {
    try await withTaskCancellationHandler {
      for index in accepts.indices {
        guestHandles[index] = try await accepts[index].value
        try? listeners[index]?.close()
      }
      try Task.checkCancellation()
    } onCancel: {
      // These accepts started before the create RPC and outlive its caller.
      for accept in self.accepts { accept.cancel() }
    }
  }

  /// Starts copying connected streams and forwards stdin EOF to the guest.
  ///
  /// - Parameters:
  ///   - agent: The process-specific vminitd connection.
  ///   - id: The guest process identifier.
  ///   - containerID: The owning container identifier.
  public func startRelays(agent: Vminitd, id: String, containerID: String) {
    if let host = hostHandles[0], let guest = guestHandles[0] {
      inputTask = Task {
        for await data in Self.stream(host) {
          do {
            try guest.write(contentsOf: data)
          } catch {
            break
          }
        }
        try? guest.close()
        try? await agent.closeProcessStdin(id: id, containerID: containerID)
      }
    }
    startOutputRelays()
  }

  func startOutputRelays() {
    let writer = KrunOutputWriter()
    for index in 1...2 {
      guard let guest = guestHandles[index] else { continue }
      let host = hostHandles[index]
      let processLog = processLog
      outputTasks.append(
        Task {
          var hostWritable = host != nil
          for await data in Self.stream(guest) {
            if Task.isCancelled { break }
            if let host, hostWritable {
              hostWritable = await writer.write(data, to: host)
            }
            if let processLog {
              await processLog.write(data)
            }
            if !hostWritable && processLog == nil {
              break
            }
          }
          try? guest.close()
        }
      )
    }
  }

  /// Allows three seconds for output to drain before cancelling lingering relays.
  public func waitForOutput() async {
    await Self.waitForOutputTasks(outputTasks, timeout: .seconds(3))
    inputTask?.cancel()
    for index in 1...2 {
      try? hostHandles[index]?.close()
    }
    await processLog?.close()
  }

  static func waitForOutputTasks(_ tasks: [Task<Void, Never>], timeout: Duration) async {
    await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        for task in tasks {
          await task.value
        }
        return true
      }
      group.addTask {
        // Caller cancellation also ends the grace period immediately.
        try? await Task.sleep(for: timeout)
        return false
      }
      if await group.next() == false {
        // The relays are unstructured tasks, not children of this group.
        // Cancel them before the group joins the child awaiting their values.
        for task in tasks {
          task.cancel()
        }
      }
      group.cancelAll()
    }
  }

  /// Joins any ongoing close and returns each lease after unlinking its socket.
  public func close() async {
    await close(keepingHostHandles: false)
  }

  // A failed launch returns the same host streams to the registration for retry.
  func close(keepingHostHandles: Bool) async {
    let task = closeLock.withLock {
      if let closing { return closing }
      let task = Task { await releaseResources(keepingHostHandles: keepingHostHandles) }
      closing = task
      return task
    }
    await task.value
  }

  private func releaseResources(keepingHostHandles: Bool) async {
    inputTask?.cancel()
    for task in outputTasks { task.cancel() }
    // A failed guest wait skips the normal drain. Finish any in-flight writes
    // before closing descriptors that a subsequent exec could reuse.
    for task in outputTasks { await task.value }
    for task in accepts {
      task.cancel()
    }
    for handle in guestHandles.compactMap({ $0 }) {
      handle.readabilityHandler = nil
      try? handle.close()
    }
    if !keepingHostHandles {
      for handle in hostHandles.compactMap({ $0 }) {
        handle.readabilityHandler = nil
        try? handle.close()
      }
    }
    await processLog?.close()
    for listener in listeners.compactMap({ $0 }) {
      try? listener.close()
    }
    for lease in leases {
      try? FileManager.default.removeItem(atPath: lease.path)
    }
    await pool.put(leases)
  }

  private static func stream(_ handle: FileHandle) -> AsyncStream<Data> {
    AsyncStream { continuation in
      handle.readabilityHandler = { readable in
        let data = readable.availableData
        if data.isEmpty {
          readable.readabilityHandler = nil
          continuation.finish()
        } else {
          continuation.yield(data)
        }
      }
      continuation.onTermination = { _ in
        handle.readabilityHandler = nil
      }
    }
  }
}
