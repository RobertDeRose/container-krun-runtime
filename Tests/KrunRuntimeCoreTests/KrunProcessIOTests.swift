import ContainerizationError
import Darwin
import Foundation
import KrunVMMProtocol
import Testing

@testable import KrunRuntimeCore

@Test func blockingNamedFIFOIsRejectedBeforeLeasingOutput() async throws {
  let path = "/tmp/ckr-\(UUID().uuidString)"
  try #require(mkfifo(path, 0o600) == 0)
  let reader = open(path, O_RDONLY | O_NONBLOCK)
  try #require(reader >= 0)
  defer { close(reader) }
  let writer = try FileHandle(forWritingTo: URL(filePath: path))
  defer { try? writer.close() }
  // A FIFO remains a filesystem object even after its last name is gone.
  try #require(unlink(path) == 0)
  let pool = KrunPortPool(entries: [.init(port: 123, path: path + ".sock")])
  do {
    let io = try await KrunProcessIO.prepare(hostHandles: [nil, writer], terminal: false, pool: pool)
    await io.close()
    Issue.record("accepted a blocking named FIFO")
  } catch let error as ContainerizationError {
    #expect(error.code == .unsupported)
    #expect(fcntl(writer.fileDescriptor, F_GETFL) & O_NONBLOCK == 0)
  }
  #expect(try await pool.take(1).first?.port == 123)
}

@Test func outputDrainPreservesAllCompletedOutput() async {
  let tasks = (0..<2).map { _ in
    let (stream, continuation) = AsyncStream<Data>.makeStream()
    continuation.yield(Data("first".utf8))
    continuation.yield(Data("second".utf8))
    continuation.finish()
    return Task {
      var output = Data()
      for await data in stream {
        output.append(data)
      }
      #expect(output == Data("firstsecond".utf8))
    }
  }
  let drain = Task {
    await KrunProcessIO.waitForOutputTasks(tasks, timeout: .seconds(30))
  }
  let watchdog = outputDrainWatchdog(tasks + [drain])
  await drain.value
  watchdog.cancel()
  await watchdog.value
  #expect(tasks.allSatisfy { !$0.isCancelled })
}

@Test func outputDrainTimeoutCancelsStreamsWithoutEOF() async {
  let streams = (0..<2).map { _ in AsyncStream<Data>.makeStream() }
  let tasks = streams.map { entry in
    Task {
      for await _ in entry.stream {}
    }
  }
  let watchdog = outputDrainWatchdog(tasks)
  await KrunProcessIO.waitForOutputTasks(tasks, timeout: .milliseconds(20))
  watchdog.cancel()
  await watchdog.value
  #expect(tasks.allSatisfy { $0.isCancelled })
  for entry in streams { entry.continuation.finish() }
}

@Test func outputDrainCallerCancellationCancelsStreamsWithoutEOF() async {
  let (stream, continuation) = AsyncStream<Data>.makeStream()
  let output = Task {
    for await _ in stream {}
  }
  let drain = Task {
    await KrunProcessIO.waitForOutputTasks([output], timeout: .seconds(30))
  }
  let watchdog = outputDrainWatchdog([output])
  drain.cancel()
  await drain.value
  watchdog.cancel()
  await watchdog.value
  #expect(output.isCancelled)
  continuation.finish()
}

@Test func outputDrainWithoutStreamsDoesNotWaitForTimeout() async {
  let drain = Task {
    await KrunProcessIO.waitForOutputTasks([], timeout: .seconds(30))
  }
  let watchdog = outputDrainWatchdog([drain])
  await drain.value
  watchdog.cancel()
  await watchdog.value
  #expect(!drain.isCancelled)
}

private func outputDrainWatchdog(_ tasks: [Task<Void, Never>]) -> Task<Void, Never> {
  Task {
    do {
      try await Task.sleep(for: .seconds(5))
    } catch {
      return
    }
    // Fail and rescue a broken drain instead of hanging the entire test suite.
    Issue.record("output drain did not finish before the test watchdog")
    for task in tasks { task.cancel() }
  }
}

@Test func detachedInitLoggingReservesOutputStreams() async throws {
  let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }

  let logPath = directory.appendingPathComponent("stdio.log")
  #expect(FileManager.default.createFile(atPath: logPath.path, contents: nil))
  let processLog = try KrunProcessLog(path: logPath)
  let entries = (0..<3).map { index in
    KrunSocketLayout.IOEntry(
      port: UInt32(100 + index),
      path: directory.appendingPathComponent("stdio-\(index).sock").path
    )
  }
  let pool = KrunPortPool(entries: entries)

  let io = try await KrunProcessIO.prepare(
    hostHandles: [nil, nil, nil],
    terminal: false,
    pool: pool,
    processLog: processLog
  )
  #expect(io.stdinPort == nil)
  #expect(io.stdoutPort == 100)
  #expect(io.stderrPort == 101)
  await io.close()
}

@Test func terminalInitLoggingUsesMergedOutputStream() async throws {
  let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }

  let logPath = directory.appendingPathComponent("stdio.log")
  #expect(FileManager.default.createFile(atPath: logPath.path, contents: nil))
  let processLog = try KrunProcessLog(path: logPath)
  let entries = (0..<2).map { index in
    KrunSocketLayout.IOEntry(
      port: UInt32(200 + index),
      path: directory.appendingPathComponent("terminal-\(index).sock").path
    )
  }
  let pool = KrunPortPool(entries: entries)

  let io = try await KrunProcessIO.prepare(
    hostHandles: [nil, nil, nil],
    terminal: true,
    pool: pool,
    processLog: processLog
  )
  #expect(io.stdinPort == nil)
  #expect(io.stdoutPort == 200)
  #expect(io.stderrPort == nil)
  await io.close()
}

@Test func processLogSerializesPersistentOutput() async throws {
  let directory = FileManager.default.temporaryDirectory
    .appendingPathComponent(UUID().uuidString, isDirectory: true)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }

  let logPath = directory.appendingPathComponent("stdio.log")
  #expect(FileManager.default.createFile(atPath: logPath.path, contents: nil))
  let processLog = try KrunProcessLog(path: logPath)
  await processLog.write(Data("stdout\n".utf8))
  await processLog.write(Data("stderr\n".utf8))
  await processLog.close()

  #expect(try String(contentsOf: logPath, encoding: .utf8) == "stdout\nstderr\n")
}

@Test func repeatedCloseReturnsOneLeaseEvenDuringTeardown() async throws {
  let entry = KrunSocketLayout.IOEntry(port: 123, path: "/tmp/ckr-\(UUID().uuidString)")
  let pool = KrunPortPool(entries: [entry])
  for _ in 0..<32 {
    let writer = try FileHandle(forWritingTo: URL(filePath: "/dev/null"))
    let io = try await KrunProcessIO.prepare(
      hostHandles: [nil, writer, nil], terminal: false, pool: pool
    )
    async let first: Void = io.close()
    async let second: Void = io.close()
    _ = await (first, second)
    await #expect(throws: (any Error).self) { try await pool.take(2) }
  }
  #expect(try await pool.take(1).map(\.port) == [123])
}

@Test func cancellingStartInterruptsPendingAccept() async throws {
  let entry = KrunSocketLayout.IOEntry(port: 123, path: "/tmp/ckr-\(UUID().uuidString)")
  let pool = KrunPortPool(entries: [entry])
  let pipe = Pipe()
  let io = try await KrunProcessIO.prepare(
    hostHandles: [nil, pipe.fileHandleForWriting], terminal: false, pool: pool
  )
  let start = Task { try await io.waitForGuestConnections() }
  let watchdog = Task {
    do { try await Task.sleep(for: .seconds(2)) } catch { return }
    Issue.record("cancelled start still needs a guest connection")
    await io.close()
  }
  start.cancel()
  await #expect(throws: (any Error).self) { try await start.value }
  watchdog.cancel()
  await io.close()
  #expect(try await pool.take(1).first?.port == entry.port)
}

@Test func failedStartKeepsRegisteredOutputForRetry() async throws {
  let entry = KrunSocketLayout.IOEntry(port: 123, path: "/tmp/ckr-\(UUID().uuidString)")
  let pool = KrunPortPool(entries: [entry])
  let pipe = Pipe()
  let stdio: [FileHandle?] = [nil, pipe.fileHandleForWriting]
  let first = try await KrunProcessIO.prepare(hostHandles: stdio, terminal: false, pool: pool)
  await first.close(keepingHostHandles: true)

  let retry = try await KrunProcessIO.prepare(hostHandles: stdio, terminal: false, pool: pool)
  let guest = FileHandle(
    fileDescriptor: try KrunVMMControlChannel.connect(path: entry.path), closeOnDealloc: true
  )
  try await retry.waitForGuestConnections()
  retry.startOutputRelays()
  let payload = Data("second attempt".utf8)
  try guest.write(contentsOf: payload)
  try guest.close()
  await retry.waitForOutput()
  await retry.close()
  #expect(try pipe.fileHandleForReading.readToEnd() == payload)
  #expect(try await pool.take(1).first?.port == entry.port)
}

@Test func socketRelayKeepsTheSendersBlockingMode() async throws {
  var sockets = [Int32](repeating: -1, count: 2)
  try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0)
  defer {
    close(sockets[0])
    close(sockets[1])
  }
  let fd = dup(sockets[0])
  try #require(fd >= 0)
  let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  let entry = KrunSocketLayout.IOEntry(port: 123, path: "/tmp/ckr-\(UUID().uuidString)")
  let io = try await KrunProcessIO.prepare(
    hostHandles: [nil, writer], terminal: false, pool: .init(entries: [entry])
  )
  let guest = FileHandle(
    fileDescriptor: try KrunVMMControlChannel.connect(path: entry.path), closeOnDealloc: true
  )
  try await io.waitForGuestConnections()
  io.startOutputRelays()
  try guest.write(contentsOf: Data([42]))
  try guest.close()
  await io.waitForOutput()
  await io.close()
  var byte: UInt8 = 0
  #expect(recv(sockets[1], &byte, 1, MSG_DONTWAIT) == 1)
  #expect(byte == 42)
  #expect(fcntl(sockets[0], F_GETFL) & O_NONBLOCK == 0)
}
