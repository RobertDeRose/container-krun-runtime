import ContainerResource
import Containerization
import ContainerizationError
import ContainerRuntimeClient
import ContainerXPC
import Logging
import Darwin
import ContainerizationOCI
import Foundation
import KrunVMMProtocol
import NIOPosix
import SystemPackage
import Testing

@testable import KrunRuntimeCore

@Test func socketLayoutUsesShortUniquePaths() {
  let layout = KrunSocketLayout(id: "example-container")
  let guestToHostEntries = layout.ioEntries + layout.copyEntries

  #expect(layout.controlPath.utf8.count < 100)
  // Three stdio streams for each of the 32 process slots.
  #expect(layout.ioEntries.count == 96)
  #expect(!layout.copyEntries.isEmpty)
  #expect(Set(guestToHostEntries.map(\.port)).count == guestToHostEntries.count)
  #expect(Set(guestToHostEntries.map(\.path)).count == guestToHostEntries.count)
  #expect(guestToHostEntries.allSatisfy { $0.path.utf8.count < 100 })
  #expect(layout.mappings.count == guestToHostEntries.count + 1)
  #expect(layout.mappings.first?.listen == true)
  #expect(layout.mappings.dropFirst().allSatisfy { !$0.listen })
}

@Test func helperJobLabelKeepsLaunchdSafeCharacters() {
  #expect(
    KrunHelperJob.label(forContainer: "web-1.a_b")
      == "com.github.robertderose.container-krun-runtime.vmm.web-1.a_b")
  #expect(
    KrunHelperJob.label(forContainer: "a/b c")
      == "com.github.robertderose.container-krun-runtime.vmm.a_b_c")
}

@Test func helperJobWaitsForDelayedPIDAndRecognizesExit() {
  let pending = "state = spawn scheduled\nlast exit code = (never exited)"
  #expect(KrunHelperJob.jobStatus(status: 0, output: pending) == .pending)
  #expect(KrunHelperJob.jobStatus(status: 0, output: "state = running\npid = 123") == .running(123))
  #expect(KrunHelperJob.jobStatus(status: 0, output: "last exit code = 0") == .exited)
  #expect(KrunHelperJob.jobStatus(status: 0, output: "last terminating signal = 9") == .exited)
  #expect(KrunHelperJob.jobStatus(status: 113, output: "Could not find service") == .exited)
  #expect(KrunHelperJob.jobStatus(status: 1, output: "temporary error") == .pending)
}

@Test func copyPortPoolRotatesReleasedMappings() async throws {
  let entries = (0..<3).map { index in
    KrunSocketLayout.IOEntry(port: UInt32(index), path: "/tmp/copy-\(index)")
  }
  let pool = KrunPortPool(entries: entries, name: "copy", rotateReleased: true)

  let first = try await pool.take(1)
  #expect(first.map(\.port) == [0])
  await pool.put(first)

  let second = try await pool.take(1)
  #expect(second.map(\.port) == [1])
  await pool.put(second)

  let third = try await pool.take(1)
  #expect(third.map(\.port) == [2])
  await pool.put(third)

  let wrapped = try await pool.take(1)
  #expect(wrapped.map(\.port) == [0])
}

@Test func specBuilderWrapsOnlyTheInitProcess() throws {
  let image = ImageDescription(
    reference: "example.invalid/test:latest",
    descriptor: Descriptor(
      mediaType: "application/vnd.oci.image.manifest.v1+json",
      digest: "sha256:" + String(repeating: "0", count: 64),
      size: 0
    )
  )
  let process = ProcessConfiguration(
    executable: "/bin/sh",
    arguments: ["-c", "printf init-ok"],
    environment: []
  )
  var container = ContainerConfiguration(id: "init-test", image: image, process: process)
  container.useInit = true

  let initSpec = try KrunSpecBuilder.make(
    container: container,
    process: process,
    rootPath: "/run/container/init-test/rootfs",
    wrapWithInit: true
  )
  #expect(initSpec.process?.args == ["/.cz-init", "--", "/bin/sh", "-c", "printf init-ok"])
  let initMount = initSpec.mounts.first { $0.destination == "/.cz-init" }
  #expect(initMount?.type == "bind")
  #expect(initMount?.source == "/sbin/vminitd")
  #expect(initMount?.options == ["bind", "ro"])

  let execSpec = try KrunSpecBuilder.make(
    container: container,
    process: process,
    rootPath: "/run/container/init-test/rootfs"
  )
  #expect(execSpec.process?.args == ["/bin/sh", "-c", "printf init-ok"])
  #expect(execSpec.mounts.contains { $0.destination == "/.cz-init" } == false)
}

@Test func socketLayoutPreservesExternalRelayMappings() {
  let relays = [
    KrunVsockMapping(port: KrunDefaults.firstRelayPort, path: "/tmp/published.sock", listen: true),
    KrunVsockMapping(port: KrunDefaults.firstRelayPort + 1, path: "/tmp/agent.sock", listen: false),
  ]
  let layout = KrunSocketLayout(id: "relay-test", relayMappings: relays)

  #expect(layout.relayMappings == relays)
  #expect(Array(layout.mappings.suffix(relays.count)) == relays)
  #expect(layout.ioEntries.allSatisfy { $0.port < KrunDefaults.firstCopyPort })
  #expect(layout.copyEntries.allSatisfy { $0.port < KrunDefaults.firstRelayPort })
}

@Test func sshConfigurationIsAllowedAndInjectsTheAgentEnvironment() throws {
  let image = ImageDescription(
    reference: "example.invalid/test:latest",
    descriptor: Descriptor(
      mediaType: "application/vnd.oci.image.manifest.v1+json",
      digest: "sha256:" + String(repeating: "1", count: 64),
      size: 0
    )
  )
  let process = ProcessConfiguration(
    executable: "/bin/sh",
    arguments: ["-c", "true"],
    environment: []
  )
  var container = ContainerConfiguration(id: "ssh-test", image: image, process: process)
  container.ssh = true

  try KrunFeatureGate.validate(container)
  let spec = try KrunSpecBuilder.make(
    container: container,
    process: process,
    rootPath: "/run/container/ssh-test/rootfs"
  )
  #expect(spec.process?.env.contains("SSH_AUTH_SOCK=/var/host-services/ssh-auth.sock") == true)
}

@Test func publishedUnixSocketsAreAllowedByTheFeatureGate() throws {
  let image = ImageDescription(
    reference: "example.invalid/test:latest",
    descriptor: Descriptor(
      mediaType: "application/vnd.oci.image.manifest.v1+json",
      digest: "sha256:" + String(repeating: "2", count: 64),
      size: 0
    )
  )
  let process = ProcessConfiguration(executable: "/bin/true", arguments: [], environment: [])
  var container = ContainerConfiguration(id: "socket-test", image: image, process: process)
  container.publishedSockets = [
    try PublishSocket(
      containerPath: FilePath("/run/service.sock"),
      hostPath: FilePath("/tmp/service.sock")
    )
  ]

  try KrunFeatureGate.validate(container)
}

@Test func unixSocketRelayPlanUsesFixedMappingsInBothDirections() throws {
  let image = ImageDescription(
    reference: "example.invalid/test:latest",
    descriptor: Descriptor(
      mediaType: "application/vnd.oci.image.manifest.v1+json",
      digest: "sha256:" + String(repeating: "3", count: 64),
      size: 0
    )
  )
  let process = ProcessConfiguration(executable: "/bin/true", arguments: [], environment: [])
  var container = ContainerConfiguration(id: "relay-plan", image: image, process: process)
  container.ssh = true
  container.publishedSockets = [
    try PublishSocket(
      containerPath: FilePath("/run/service.sock"),
      hostPath: FilePath("/tmp/published.sock")
    )
  ]

  let relays = try KrunUnixSocketRelays.make(
    config: container,
    dynamicEnv: ["SSH_AUTH_SOCK": "/tmp/agent.sock"],
    paths: KrunContainerPath(config: container, rootPath: "/run/container/relay-plan/rootfs", volumeAttachments: [])
  )

  #expect(relays.count == 2)
  #expect(relays[0].port == KrunDefaults.firstRelayPort)
  #expect(relays[0].mapping.listen == true)
  #expect(relays[0].mapping.path == "/tmp/published.sock")
  #expect(
    relays[0].configuration.source.path == "/run/container/relay-plan/rootfs/run/service.sock")
  #expect(relays[0].ociMount == nil)

  #expect(relays[1].port == KrunDefaults.firstRelayPort + 1)
  #expect(relays[1].mapping.listen == false)
  #expect(relays[1].mapping.path == "/tmp/agent.sock")
  #expect(relays[1].ociMount?.destination == "/var/host-services/ssh-auth.sock")
  #expect(relays[1].ociMount?.options == ["bind"])
}

@Test func featureGateAllowsMultipleAllocationOnlyNetworkConfigurations() throws {
  let image = ImageDescription(
    reference: "example.invalid/test:latest",
    descriptor: Descriptor(
      mediaType: "application/vnd.oci.image.manifest.v1+json",
      digest: "sha256:" + String(repeating: "4", count: 64),
      size: 0
    )
  )
  let process = ProcessConfiguration(executable: "/bin/true", arguments: [], environment: [])
  var container = ContainerConfiguration(id: "multi-network", image: image, process: process)
  container.networks = [
    AttachmentConfiguration(network: "net-a", options: AttachmentOptions(hostname: "multi-network")),
    AttachmentConfiguration(network: "net-b", options: AttachmentOptions(hostname: "multi-network")),
  ]

  try KrunFeatureGate.validate(container)
}

@Test func containerPathUsesRootfsAsVminitdRoot() throws {
  let image = ImageDescription(
    reference: "example.invalid/test:latest",
    descriptor: Descriptor(
      mediaType: "application/vnd.oci.image.manifest.v1+json",
      digest: "sha256:" + String(repeating: "5", count: 64),
      size: 0
    )
  )
  let process = ProcessConfiguration(executable: "/bin/true", arguments: [], environment: [])
  let container = ContainerConfiguration(id: "path-test", image: image, process: process)

  let resolved = try KrunContainerPath(
    config: container,
    rootPath: "/run/container/path-test/rootfs",
    volumeAttachments: []
  ).resolve(URL(filePath: "/var/lib/example/data.txt"))

  #expect(resolved.root == "/run/container/path-test/rootfs")
  #expect(resolved.path == "/var/lib/example/data.txt")
  #expect(resolved.url.path == "/run/container/path-test/rootfs/var/lib/example/data.txt")
  #expect(!resolved.readOnly)
}

@Test func containerPathUsesVolumeStagingRoot() throws {
  let image = ImageDescription(
    reference: "example.invalid/test:latest",
    descriptor: Descriptor(
      mediaType: "application/vnd.oci.image.manifest.v1+json",
      digest: "sha256:" + String(repeating: "6", count: 64),
      size: 0
    )
  )
  let process = ProcessConfiguration(executable: "/bin/true", arguments: [], environment: [])
  var container = ContainerConfiguration(id: "volume-path-test", image: image, process: process)
  container.mounts = [
    .volume(
      name: "data",
      format: "ext4",
      source: "/tmp/data.img",
      destination: "/var/lib/data",
      options: ["ro"]
    )
  ]
  let attachment = KrunVolumeAttachment(
    name: "data",
    source: "/tmp/data.img",
    stagingPath: "/run/container/volume-path-test/volumes/0",
    devicePath: "/dev/vdc",
    blockID: "volume0",
    directIO: false,
    syncMode: .relaxed,
    readOnly: true
  )

  let resolved = try KrunContainerPath(
    config: container,
    rootPath: "/run/container/volume-path-test/rootfs",
    volumeAttachments: [attachment]
  ).resolve(URL(filePath: "/var/lib/data/subdir/file.txt"))

  #expect(resolved.root == "/run/container/volume-path-test/volumes/0")
  #expect(resolved.path == "/subdir/file.txt")
  #expect(resolved.url.path == "/run/container/volume-path-test/volumes/0/subdir/file.txt")
  #expect(resolved.readOnly)
}

@Test func copyBytesHonorsKnownPayloadLength() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }

  let source = directory.appendingPathComponent("source.bin")
  let destination = directory.appendingPathComponent("destination.bin")
  try Data("payloadtrailing".utf8).write(to: source)
  _ = FileManager.default.createFile(atPath: destination.path, contents: Data())

  let sourceHandle = try FileHandle(forReadingFrom: source)
  let destinationHandle = try FileHandle(forWritingTo: destination)
  defer {
    try? sourceHandle.close()
    try? destinationHandle.close()
  }

  try KrunCopyTransfer.copyBytes(
    from: sourceHandle.fileDescriptor,
    to: destinationHandle.fileDescriptor,
    chunkSize: 3,
    operation: "test",
    byteCount: 7
  )

  #expect(try Data(contentsOf: destination) == Data("payload".utf8))
}

@Test func copyBytesRejectsEarlyEOFForKnownPayloadLength() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }

  let source = directory.appendingPathComponent("source.bin")
  let destination = directory.appendingPathComponent("destination.bin")
  try Data("short".utf8).write(to: source)
  _ = FileManager.default.createFile(atPath: destination.path, contents: Data())

  let sourceHandle = try FileHandle(forReadingFrom: source)
  let destinationHandle = try FileHandle(forWritingTo: destination)
  defer {
    try? sourceHandle.close()
    try? destinationHandle.close()
  }

  var rejected = false
  do {
    try KrunCopyTransfer.copyBytes(
      from: sourceHandle.fileDescriptor,
      to: destinationHandle.fileDescriptor,
      chunkSize: 3,
      operation: "test",
      byteCount: 6
    )
  } catch {
    rejected = true
  }
  #expect(rejected)
}

@Test func copyInputFinishHalfClosesTheWriteSide() async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }

  let source = directory.appendingPathComponent("source.bin")
  try Data("payload".utf8).write(to: source)

  var descriptors = [Int32](repeating: -1, count: 2)
  #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0)
  let sender = FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true)
  let receiver = FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
  defer {
    try? sender.close()
    try? receiver.close()
  }

  try await KrunCopyTransfer.send(
    source: source,
    isArchive: false,
    to: sender,
    chunkSize: 3
  )

  var payload = [UInt8](repeating: 0, count: 7)
  let received = read(receiver.fileDescriptor, &payload, payload.count)
  #expect(received == payload.count)
  #expect(Data(payload) == Data("payload".utf8))

  var eofByte: UInt8 = 0
  #expect(read(receiver.fileDescriptor, &eofByte, 1) == 0)

  let reply = Data("x".utf8)
  let replyCount = reply.withUnsafeBytes { buffer in
    write(receiver.fileDescriptor, buffer.baseAddress, buffer.count)
  }
  #expect(replyCount == 1)

  var response: UInt8 = 0
  #expect(read(sender.fileDescriptor, &response, 1) == 1)
  #expect(response == 120)
}

@Test func copyOutMetadataValidationRejectsChangedSource() throws {
  try KrunCopyOperations.validateCopyOutMetadata(
    isArchive: false,
    totalSize: 1024,
    expectedArchive: false,
    expectedSize: 1024
  )

  var typeMismatchRejected = false
  do {
    try KrunCopyOperations.validateCopyOutMetadata(
      isArchive: true,
      totalSize: 0,
      expectedArchive: false,
      expectedSize: 1024
    )
  } catch {
    typeMismatchRejected = true
  }
  #expect(typeMismatchRejected)

  var sizeMismatchRejected = false
  do {
    try KrunCopyOperations.validateCopyOutMetadata(
      isArchive: false,
      totalSize: 2048,
      expectedArchive: false,
      expectedSize: 1024
    )
  } catch {
    sizeMismatchRejected = true
  }
  #expect(sizeMismatchRejected)
}

@Test func cleanPolicyIncludesWritableRootAndBlockMounts() throws {
  let image = ImageDescription(
    reference: "example.invalid/test:latest",
    descriptor: Descriptor(
      mediaType: "application/vnd.oci.image.manifest.v1+json",
      digest: "sha256:" + String(repeating: "8", count: 64),
      size: 0
    )
  )
  let process = ProcessConfiguration(executable: "/bin/true", arguments: [], environment: [])
  var container = ContainerConfiguration(id: "clean-test", image: image, process: process)
  container.mounts = [
    .volume(
      name: "rw",
      format: "ext4",
      source: "/tmp/rw.img",
      destination: "/rw",
      options: []
    ),
    .volume(
      name: "ro",
      format: "ext4",
      source: "/tmp/ro.img",
      destination: "/ro",
      options: ["ro"]
    ),
    .tmpfs(destination: "/tmpfs", options: []),
  ]

  #expect(KrunCleanPolicy.targets(for: container) == ["/", "/rw"])
}

@Test func cleanPolicySkipsReadOnlyRootFilesystem() throws {
  let image = ImageDescription(
    reference: "example.invalid/test:latest",
    descriptor: Descriptor(
      mediaType: "application/vnd.oci.image.manifest.v1+json",
      digest: "sha256:" + String(repeating: "9", count: 64),
      size: 0
    )
  )
  let process = ProcessConfiguration(executable: "/bin/true", arguments: [], environment: [])
  var container = ContainerConfiguration(id: "clean-readonly", image: image, process: process)
  container.readOnly = true
  container.mounts = [
    .volume(
      name: "data",
      format: "ext4",
      source: "/tmp/data.img",
      destination: "/data",
      options: []
    )
  ]

  #expect(KrunCleanPolicy.targets(for: container) == ["/data"])
}

private enum FixtureError: Error { case failure }

@Test func failedHelperLaunchRemovesListenerAndPrivateDirectory() throws {
  let layout = KrunSocketLayout(id: "rollback")
  #expect(throws: FixtureError.self) {
    try layout.launchHelper {
      #expect(FileManager.default.fileExists(atPath: layout.helperControlPath))
      throw FixtureError.failure
    }
  }
  #expect(!FileManager.default.fileExists(atPath: layout.directory.path))
}

private actor MountRecorder: KrunGuestMountAgent {
  var acquired: [String] = []
  var released: [String] = []
  let failAt: Int

  init(failAt: Int) { self.failAt = failAt }
  func mkdir(path: String, all: Bool, perms: UInt32) {}
  func sync() { released.append("sync") }
  func deleteProcess(id: String, containerID: String?) { released.append(id) }
  func mount(_ mount: ContainerizationOCI.Mount) throws {
    try acquire(mount.destination)
  }
  func umount(path: String, flags: Int32) { released.append(path) }
  func relaySocket(port: UInt32, configuration: UnixSocketConfiguration) throws {
    try acquire(configuration.id)
  }
  func stopSocketRelay(configuration: UnixSocketConfiguration) { released.append(configuration.id) }
  private func acquire(_ path: String) throws {
    if acquired.count == failAt { throw FixtureError.failure }
    acquired.append(path)
  }
}

@Test(arguments: 0...5)
func guestTeardownReversesOnlySuccessfulAcquisitions(failAt: Int) async throws {
  let agent = MountRecorder(failAt: failAt)
  var guest = KrunGuestResources()
  let relays = (0..<2).map { index in
    let port = UInt32(index + 100)
    let path = "/tmp/socket-\(index)"
    return KrunUnixSocketRelay(
      port: port, mapping: .init(port: port, path: path, listen: true),
      configuration: .init(source: URL(filePath: path), destination: URL(filePath: path), direction: .outOf),
      ociMount: nil, ownedHostPath: nil, hostPermissions: nil
    )
  }
  do {
    for path in ["/root", "/volume", "/share"] {
      try await guest.mount(agent, .init(destination: path))
    }
    try await guest.startRelays(relays, agent: agent)
  } catch FixtureError.failure {}
  let initID = failAt == 5 ? "init" : nil
  await guest.teardown(agent: agent, log: Logger(label: "mount-test"), initID: initID)
  let acquired = await agent.acquired
  let released = await agent.released
  #expect(acquired.count == failAt)
  let finalSteps = initID == nil ? ["sync"] : ["sync", "init"]
  #expect(released == Array(acquired.reversed()) + finalSteps)
}

@Test func silentGuestCannotHoldTeardown() async throws {
  var guest = KrunGuestResources()
  try await guest.mount(MountRecorder(failAt: 1), .init(destination: "/root"))
  var pair: [Int32] = [-1, -1]
  try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
  let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
  let peer = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
  let agent = try await Vminitd(
    connection: FileHandle(fileDescriptor: pair[0], closeOnDealloc: false), group: group
  )
  // Send HTTP/2 SETTINGS but withhold the unmount reply.
  try peer.write(contentsOf: Data([0, 0, 0, 4, 0, 0, 0, 0, 0]))
  let rescue = Task {
    do { try await Task.sleep(for: .seconds(2)) } catch { return }
    Issue.record("teardown still needed a reply from the guest")
    try? peer.close()
  }
  await guest.teardown(agent: agent, log: Logger(label: "silent-guest"), timeout: .milliseconds(100))
  var request = [UInt8](repeating: 0, count: 4096)
  let count = recv(peer.fileDescriptor, &request, request.count, MSG_DONTWAIT)
  #expect(Data(request.prefix(max(0, count))).range(of: Data("/root".utf8)) != nil)
  try? await agent.close()
  rescue.cancel()
  await rescue.value
  try? peer.close()
  try await group.shutdownGracefully()
}

private func withBootedService(_ body: (KrunRuntimeService) async throws -> Void) async throws {
  nonisolated(unsafe) let connection = xpc_connection_create(nil, nil)
  xpc_connection_set_event_handler(connection) { _ in }
  xpc_connection_resume(connection)
  defer { xpc_connection_cancel(connection) }
  let service = KrunRuntimeService(
    root: FileManager.default.temporaryDirectory, connection: connection, helperPath: "",
    log: Logger(label: "lifecycle-test")
  )
  let image = ImageDescription(
    reference: "example.invalid/test:latest",
    descriptor: Descriptor(mediaType: "test", digest: "sha256:" + String(repeating: "a", count: 64), size: 0)
  )
  let process = ProcessConfiguration(executable: "/bin/true", arguments: [], environment: [])
  await service.registerContainer(.init(id: "init", image: image, process: process), stdio: [])
  try await body(service)
}

@Test func invalidStopDoesNotStrandService() async throws {
  try await withBootedService { service in
    let message = XPCMessage(route: RuntimeRoutes.stop.rawValue)
    await #expect(throws: (any Error).self) { try await service.handleStop(message) }
    var options = ContainerStopOptions.default
    options.signal = "invalid-signal"
    message.set(key: RuntimeKeys.stopOptions.rawValue, value: try JSONEncoder().encode(options))
    await #expect(throws: (any Error).self) { try await service.handleStop(message) }
    #expect(await service.state == .booted)
    message.set(key: RuntimeKeys.stopOptions.rawValue, value: try JSONEncoder().encode(ContainerStopOptions.default))
    try await service.handleStop(message)
    #expect(await service.state == .stopped)
  }
}

@Test func overlappingStopsAndInitWaitShareTeardown() async throws {
  try await withBootedService { service in
    let gate = AsyncStream<Void>.makeStream()
    let first = await service.beginStop {
      for await _ in gate.stream {}
    }
    await service.recordExit("init", result: .success(.init(exitCode: 42)))
    let duplicate = await service.beginStop { Issue.record("second cleanup") }
    #expect(first == duplicate)
    let waiter = Task {
      let status = try await service.waitForProcess("init")
      #expect(await service.state == .stopped)
      return status.exitCode
    }
    try await Task.sleep(for: .milliseconds(30))
    #expect(await service.state == .stopping)
    gate.continuation.finish()
    try await duplicate.value
    #expect(try await waiter.value == 42)
    #expect(try await service.waitForProcess("init").exitCode == 42)
  }
}

@Test func failedStopAndWaitPreserveErrorsAndReleaseWaiters() async throws {
  try await withBootedService { service in
    let stop = await service.beginStop {
      await service.recordExit("init", result: .failure(FixtureError.failure))
      throw FixtureError.failure
    }
    await #expect(throws: FixtureError.self) { try await stop.value }
    await #expect(throws: FixtureError.self) { try await service.waitForProcess("init") }
    #expect(await service.state == .stopped)
  }
}

private actor ProcessAgent: KrunProcessAgent {
  enum Behavior {
    case running, rejectSignal, exitBeforeSignal, failedWait, disconnected, exit, delayedExit, delayedFailure
    case rejectOnce, silentAfterKill
  }
  private var behavior: Behavior
  private(set) var signals: [Int32] = []
  private(set) var closes = 0
  private(set) var deletes = 0
  private let exit = AsyncStream<Void>.makeStream()
  private let closed = AsyncStream<Void>.makeStream()
  private let waiting = AsyncStream<Void>.makeStream()
  private var recoveryTimedOut = false
  private let probing = AsyncStream<Void>.makeStream()
  private let probeReply = AsyncStream<Void>.makeStream()
  private let observing = AsyncStream<Void>.makeStream()
  private let exitSignal: Int32

  init(_ behavior: Behavior, exitSignal: Int32 = SIGKILL) {
    self.behavior = behavior
    self.exitSignal = exitSignal
  }

  func releaseWait() { exit.continuation.finish() }
  func releaseBarriers() {
    probing.continuation.finish()
    observing.continuation.finish()
    releaseProbe()
    releaseWait()
  }
  func waitForProbe() async { for await _ in probing.stream {} }
  func releaseProbe() { probeReply.continuation.finish() }
  func waitForObservation() async { for await _ in observing.stream {} }
  func waitUntilCalled() async { for await _ in waiting.stream {} }

  func signalProcess(id: String, containerID: String?, signal: Int32) async throws {
    signals.append(signal)
    if behavior == .rejectOnce {
      if signals.count == 1 { throw FixtureError.failure }
      behavior = .exit
      exit.continuation.finish()
    }
    if behavior == .rejectSignal || behavior == .disconnected || behavior == .exitBeforeSignal {
      throw FixtureError.failure
    }
    if behavior == .running && signal == exitSignal {
      behavior = .exit
      exit.continuation.finish()
      // Let the monitor close before the successful signal reply reaches stop.
      for await _ in closed.stream {}
    }
  }

  func waitProcess(id: String, containerID: String?, timeoutInSeconds: Int64?) async throws -> Containerization.ExitStatus {
    if closes > 0 { throw FixtureError.failure }
    waiting.continuation.finish()
    switch behavior {
    case .rejectOnce:
      if timeoutInSeconds != nil {
        probing.continuation.finish()
        for await _ in probeReply.stream {}
        throw ContainerizationError(.timeout, message: "still running")
      }
      if !recoveryTimedOut {
        recoveryTimedOut = true
        throw ContainerizationError(.timeout, message: "exit still unknown on replacement channel")
      }
      observing.continuation.finish()
      for await _ in exit.stream {}
    case .silentAfterKill:
      if signals.last != SIGKILL { throw ContainerizationError(.timeout, message: "grace elapsed") }
      #expect(timeoutInSeconds == 5)
      observing.continuation.finish()
      for await _ in exit.stream {}
      try Task.checkCancellation()
    case .delayedExit, .delayedFailure:
      if behavior == .delayedFailure && timeoutInSeconds != nil { throw FixtureError.failure }
      for await _ in exit.stream {}
      if behavior == .delayedFailure { throw FixtureError.failure }
    case .running, .disconnected:
      if timeoutInSeconds != nil {
        if behavior == .disconnected { throw FixtureError.failure }
        throw ContainerizationError(.timeout, message: "still running")
      }
      for await _ in exit.stream {}
      try Task.checkCancellation()
    case .rejectSignal:
      throw ContainerizationError(.timeout, message: "still running")
    case .failedWait:
      throw FixtureError.failure
    case .exit, .exitBeforeSignal:
      break
    }
    return .init(exitCode: 42)
  }

  func resizeProcess(id: String, containerID: String?, columns: UInt32, rows: UInt32) {}
  func deleteProcess(id: String, containerID: String?) { deletes += 1 }
  func close() {
    closes += 1
    closed.continuation.finish()
  }
}

@Test(arguments: [ProcessAgent.Behavior.rejectSignal, .disconnected, .failedWait], [SIGTERM, SIGKILL])
private func stopRetrySurvivesMonitorClose(_ failure: ProcessAgent.Behavior, exitSignal: Int32) async throws {
  try await withBootedService { service in
    let process = ProcessAgent(.running, exitSignal: exitSignal)
    let io = try await KrunProcessIO.prepare(hostHandles: [], terminal: false, pool: .init(entries: []))
    await service.monitorProcess(id: "init", containerID: "init", agent: process, io: io)
    let options = ContainerStopOptions(timeoutInSeconds: 1, signal: nil)
    let request = try KrunStopRequest(options: options, defaultSignal: nil)
    let controller = ProcessAgent(failure)
    let rejected = await service.beginStop {
      try await service.stopGuest(request, id: "init", agent: controller)
    }
    await #expect(throws: FixtureError.self) { try await rejected.value }
    #expect(await service.state == .running)
    #expect(await process.closes == 0)
    let retry = await service.beginStop {
      try await service.stopGuest(request, id: "init", agent: controller)
    }
    try await retry.value
    #expect(await controller.signals == [SIGTERM])
    #expect(await process.signals == (exitSignal == SIGTERM ? [SIGTERM] : [SIGTERM, SIGKILL]))
    #expect(await service.state == .stopped)
    #expect(try await service.waitForProcess("init").exitCode == 42)
    #expect(await process.closes == 1)
  }
}

@Test func unreachableGuestCancelsWaitAndFinishesTeardown() async throws {
  try await withBootedService { service in
    let process = ProcessAgent(.disconnected)
    let io = try await KrunProcessIO.prepare(hostHandles: [], terminal: false, pool: .init(entries: []))
    await service.monitorProcess(id: "init", containerID: "init", agent: process, io: io)
    let request = try KrunStopRequest(options: .default, defaultSignal: nil)
    let stop = await service.beginStop {
      try await service.stopGuest(request, id: "init", agent: ProcessAgent(.failedWait))
    }
    await #expect(throws: FixtureError.self) { try await stop.value }
    #expect(await service.state == .stopped)
    #expect(await process.closes == 1)
    await #expect(throws: CancellationError.self) { try await service.waitForProcess("init") }
  }
}

@Test(arguments: [false, true])
func confirmedInitExitReleasesSilentMonitor(signalFailed: Bool) async throws {
  try await withBootedService { service in
    let monitor = ProcessAgent(.disconnected)
    let controller = ProcessAgent(signalFailed ? .exitBeforeSignal : .exit)
    let io = try await KrunProcessIO.prepare(hostHandles: [], terminal: false, pool: .init(entries: []))
    await service.monitorProcess(id: "init", containerID: "init", agent: monitor, io: io)
    let request = try KrunStopRequest(options: .default, defaultSignal: nil)
    let watchdog = Task {
      do { try await Task.sleep(for: .seconds(2)) } catch { return }
      Issue.record("stop still needs a second exit reply")
      await monitor.releaseWait()
    }
    defer { watchdog.cancel() }
    let stop = await service.beginStop {
      try await service.stopGuest(request, id: "init", agent: controller)
    }
    if signalFailed {
      await #expect(throws: FixtureError.self) { try await stop.value }
    } else {
      try await stop.value
    }
    #expect(await service.state == .stopped)
    #expect(try await service.waitForProcess("init").exitCode == 42)
    #expect(await monitor.closes == 1)
  }
}

@Test func monitorFailureDuringStopKeepsControllerExit() async throws {
  try await withBootedService { service in
    let monitor = ProcessAgent(.delayedFailure)
    let controller = ProcessAgent(.delayedExit)
    let io = try await KrunProcessIO.prepare(hostHandles: [], terminal: false, pool: .init(entries: []))
    await service.monitorProcess(id: "init", containerID: "init", agent: monitor, io: io)
    let waiter = Task { try await service.waitForProcess("init") }
    let request = try KrunStopRequest(options: .default, defaultSignal: nil)
    let stop = await service.beginStop {
      try await service.stopGuest(request, id: "init", agent: controller)
    }
    await controller.waitUntilCalled()
    await monitor.releaseWait()
    try await Task.sleep(for: .milliseconds(30))
    await controller.releaseWait()
    try await stop.value
    #expect(try await waiter.value.exitCode == 42)
    #expect(try await service.waitForProcess("init").exitCode == 42)
    #expect(await monitor.closes == 1)
  }
}

@Test(arguments: [false, true])
func rejectedStopRestoresObservationWhenMonitorFails(beforeProbeReply: Bool) async throws {
  try await withBootedService { service in
    let monitor = ProcessAgent(.delayedFailure)
    let controller = ProcessAgent(.rejectOnce)
    let io = try await KrunProcessIO.prepare(hostHandles: [], terminal: false, pool: .init(entries: []))
    await service.monitorProcess(id: "init", containerID: "init", agent: monitor, io: io)
    let waiter = Task { try await service.waitForProcess("init") }
    let request = try KrunStopRequest(options: .default, defaultSignal: nil)
    let watchdog = Task {
      do { try await Task.sleep(for: .seconds(2)) } catch { return }
      Issue.record("init observation did not resume")
      await controller.releaseBarriers()
      await monitor.releaseWait()
    }
    defer { watchdog.cancel() }
    let first = await service.beginStop {
      try await service.stopGuest(request, id: "init", agent: controller)
    }
    await controller.waitForProbe()
    if beforeProbeReply { await monitor.releaseWait() }
    await controller.releaseProbe()
    await #expect(throws: FixtureError.self) { try await first.value }
    if !beforeProbeReply { await monitor.releaseWait() }
    await controller.waitForObservation()
    #expect(await service.state == .running)
    #expect(await monitor.closes == 0)
    let retry = await service.beginStop {
      try await service.stopGuest(request, id: "init", agent: controller)
    }
    try await retry.value
    #expect(try await waiter.value.exitCode == 42)
    #expect(try await service.waitForProcess("init").exitCode == 42)
    #expect(await controller.signals == [SIGTERM, SIGTERM])
    #expect(await service.state == .stopped)
    #expect(await monitor.closes == 1)
    #expect(await controller.closes == 0)
  }
}

@Test func monitorExitCancelsSilentPostKillWait() async throws {
  try await withBootedService { service in
    let monitor = ProcessAgent(.delayedExit)
    let controller = ProcessAgent(.silentAfterKill)
    let io = try await KrunProcessIO.prepare(hostHandles: [], terminal: false, pool: .init(entries: []))
    await service.monitorProcess(id: "init", containerID: "init", agent: monitor, io: io)
    let request = try KrunStopRequest(options: .default, defaultSignal: nil)
    let stop = await service.beginStop {
      try await service.stopGuest(request, id: "init", agent: controller)
    }
    let watchdog = Task {
      do { try await Task.sleep(for: .seconds(2)) } catch { return }
      Issue.record("stop still needs a post-kill reply")
      await controller.releaseBarriers()
    }
    defer { watchdog.cancel() }
    await controller.waitForObservation()
    await monitor.releaseWait()
    try await stop.value
    #expect(await controller.signals == [SIGTERM, SIGKILL])
    #expect(try await service.waitForProcess("init").exitCode == 42)
    #expect(await service.state == .stopped)
  }
}

@Test(arguments: [false, true])
func silentSignalRPCFinishesOnExitOrDeadline(exitDuringSignal: Bool) async throws {
  var pair: [Int32] = [-1, -1]
  try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
  let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
  let peer = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
  let controller = try await Vminitd(
    connection: FileHandle(fileDescriptor: pair[0], closeOnDealloc: false), group: group
  )
  try peer.write(contentsOf: Data([0, 0, 0, 4, 0, 0, 0, 0, 0]))
  try await withBootedService { service in
    let monitor = ProcessAgent(.running)
    let io = try await KrunProcessIO.prepare(hostHandles: [], terminal: false, pool: .init(entries: []))
    await service.monitorProcess(id: "init", containerID: "init", agent: monitor, io: io)
    let request = try KrunStopRequest(options: .default, defaultSignal: nil)
    let stop = await service.beginStop {
      try await service.stopGuest(request, id: "init", agent: controller)
    }
    let watchdog = Task {
      do { try await Task.sleep(for: .seconds(exitDuringSignal ? 3 : 8)) } catch { return }
      Issue.record("stop still needs a signal reply")
      try? peer.close()
    }
    defer { watchdog.cancel() }
    var requestData = Data()
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while !requestData.contains(Data("init".utf8)), ContinuousClock.now < deadline {
      var buffer = [UInt8](repeating: 0, count: 4096)
      let count = recv(peer.fileDescriptor, &buffer, buffer.count, MSG_DONTWAIT)
      if count > 0 { requestData.append(contentsOf: buffer.prefix(count)) }
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(requestData.contains(Data("init".utf8)))
    let waiter = Task { try await service.waitForProcess("init") }
    if exitDuringSignal {
      await monitor.releaseWait()
      try await stop.value
    } else {
      await #expect(throws: ContainerizationError.self) { try await stop.value }
      #expect(await service.state == .running)
      await monitor.releaseWait()
    }
    #expect(try await waiter.value.exitCode == 42)
    #expect(await service.state == .stopped)
  }
  try? await controller.close()
  try peer.close()
  try await group.shutdownGracefully()
}

// A leaked writer must fail the test even when all expected bytes arrived.
private func readPipe(_ handle: FileHandle, until deadline: ContinuousClock.Instant) throws -> Data {
  let fd = handle.fileDescriptor
  var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
  var buffer = [UInt8](repeating: 0, count: 16 * 1024)
  var output = Data()
  while ContinuousClock.now < deadline {
    let ready = poll(&descriptor, 1, 50)
    if ready == 0 || ready < 0 && errno == EINTR { continue }
    guard ready > 0 else { throw FixtureError.failure }
    let count = read(fd, &buffer, buffer.count)
    if count == 0 { return output }
    if count < 0 && errno == EINTR { continue }
    guard count > 0 else { throw FixtureError.failure }
    output.append(contentsOf: buffer.prefix(count))
  }
  throw ContainerizationError(.timeout, message: "pipe reader did not reach EOF")
}

@Test(arguments: [false, true])
func stoppedExecReleasesBlockedOutputAndKeepsItsStatus(readerResumes: Bool) async throws {
  try await withBootedService { service in
    let pipe = Pipe()
    let retained = pipe.fileHandleForWriting
    let fd = retained.fileDescriptor
    let flags = fcntl(fd, F_GETFL) & O_NONBLOCK
    let entries = [UInt32(123), 124].map {
      KrunSocketLayout.IOEntry(port: $0, path: "/tmp/ckr-\(UUID().uuidString)")
    }
    let pool = KrunPortPool(entries: entries)
    let writers = try entries.map { _ in
      let copy = dup(fd)
      try #require(copy >= 0)
      return FileHandle(fileDescriptor: copy, closeOnDealloc: true)
    }
    let io = try await KrunProcessIO.prepare(
      hostHandles: [nil, writers[0], writers[1]], terminal: false, pool: pool
    )
    let guests = try entries.map {
      FileHandle(fileDescriptor: try KrunVMMControlChannel.connect(path: $0.path), closeOnDealloc: true)
    }
    try await io.waitForGuestConnections()
    io.startOutputRelays()
    // Both relays share one pipe while the client stops reading.
    let payload = Data(repeating: 65, count: 256 * 1024)
    for guest in guests {
      try guest.write(contentsOf: payload)
      try guest.close()
    }
    var readable = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
    try #require(poll(&readable, 1, 1000) == 1)
    #expect(fcntl(fd, F_GETFL) & O_NONBLOCK == flags)
    if readerResumes { try retained.close() }

    let agent = ProcessAgent(.exit)
    await service.monitorProcess(id: "exec", containerID: "init", agent: agent, io: io)
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    // Rescue a stalled relay so a failed assertion cannot hang the test runner.
    let watchdog = Task {
      do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
      Issue.record("stop waited for the attached output reader")
      if !readerResumes {
        try? retained.close()
        _ = try? readPipe(pipe.fileHandleForReading, until: .now.advanced(by: .seconds(1)))
      }
    }
    defer { watchdog.cancel() }
    if readerResumes {
      let reader = Task.detached { try readPipe(pipe.fileHandleForReading, until: deadline) }
      #expect(try await reader.value == payload + payload)
      #expect(try await service.waitForProcess("exec").exitCode == 42)
    }
    try await service.beginStop {}.value
    watchdog.cancel()
    await watchdog.value
    #expect(await service.state == .stopped)
    #expect(try await service.waitForProcess("exec").exitCode == 42)
    if !readerResumes {
      #expect(fcntl(fd, F_GETFL) & O_NONBLOCK == flags)
      try retained.close()
    }
    #expect(try await pool.take(2).map(\.port) == entries.map(\.port))
  }
}

@Test func shortExecsReleaseLeasesAndCacheFailures() async throws {
  try await withBootedService { service in
    let entry = KrunSocketLayout.IOEntry(port: 123, path: "/tmp/ckr-\(UUID().uuidString)")
    let pool = KrunPortPool(entries: [entry])
    for n in 0..<32 {
      let id = "exec-\(n)"
      let failed = n.isMultiple(of: 2)
      let agent = ProcessAgent(failed ? .delayedFailure : .delayedExit)
      let io = try await KrunProcessIO.prepare(hostHandles: [FileHandle.nullDevice], terminal: false, pool: pool)
      await service.monitorProcess(id: id, containerID: "init", agent: agent, io: io)
      await agent.waitUntilCalled()
      await #expect(throws: (any Error).self) { try await pool.take(1) }
      await agent.releaseWait()
      for _ in 0..<2 {
        if failed {
          await #expect(throws: FixtureError.self) { try await service.waitForProcess(id) }
        } else {
          #expect(try await service.waitForProcess(id).exitCode == 42)
        }
      }
      #expect(await agent.deletes == 1)
      #expect(await agent.closes == 1)
      await #expect(throws: (any Error).self) { try await pool.take(2) }
    }
    #expect(try await pool.take(1).map(\.port) == [123])
  }
}
