import ContainerResource
import Containerization
import ContainerizationError
import ContainerizationOCI
import ContainerizationOS
import Foundation
import GRPCCore
import KrunVMMProtocol
import Logging
import NIOPosix

#if canImport(Darwin)
  import Darwin
#endif

/// Owns one launchd helper, its guest connection and the VM's host resources.
public final class KrunVMController: @unchecked Sendable {
  /// The container identifier used for guest RPCs.
  public let id: String
  /// The host bundle containing the boot inputs, helper configuration and logs.
  public let bundle: ContainerResource.Bundle
  /// The container configuration read at boot.
  public let config: ContainerConfiguration
  /// The guest staging path of the root disk.
  public let rootPath: String
  /// The VM's fixed Unix socket and vsock assignments.
  public let socketLayout: KrunSocketLayout
  /// The VM-wide connection for setup and control operations.
  public let agent: Vminitd
  let volumeAttachments: [KrunVolumeAttachment]
  let virtioFSShares: [KrunVirtioFSShare]
  let socketRelays: [KrunUnixSocketRelay]

  var socketMounts: [ContainerizationOCI.Mount] {
    KrunUnixSocketRelays.ociMounts(socketRelays)
  }

  private let helper: KrunHelperJob
  private let helperControl: FileHandle
  private let controlQueue = DispatchQueue(
    label: "com.github.robertderose.container-krun-runtime.vmm-control"
  )
  let eventLoopGroup: MultiThreadedEventLoopGroup
  private let log: Logger
  private let guest: KrunGuestResources

  private init(
    id: String,
    bundle: ContainerResource.Bundle,
    config: ContainerConfiguration,
    rootPath: String,
    socketLayout: KrunSocketLayout,
    agent: Vminitd,
    volumeAttachments: [KrunVolumeAttachment],
    virtioFSShares: [KrunVirtioFSShare],
    socketRelays: [KrunUnixSocketRelay],
    helper: KrunHelperJob,
    helperControl: FileHandle,
    group: MultiThreadedEventLoopGroup,
    log: Logger,
    guest: KrunGuestResources
  ) {
    self.id = id
    self.bundle = bundle
    self.config = config
    self.rootPath = rootPath
    self.socketLayout = socketLayout
    self.agent = agent
    self.volumeAttachments = volumeAttachments
    self.virtioFSShares = virtioFSShares
    self.socketRelays = socketRelays
    self.helper = helper
    self.helperControl = helperControl
    self.eventLoopGroup = group
    self.log = log
    self.guest = guest
  }

  /// Starts the helper and prepares guest mounts, relays and networking.
  ///
  /// - Parameters:
  ///   - bundle: Apple Container's bundle with kernel and disk inputs.
  ///   - helperPath: Helper executable for a VM without native networking.
  ///   - networkConfigs: Native interfaces in guest device order.
  ///   - networkAttachments: Matching allocations in the same order.
  ///   - dynamicEnv: Per-start environment used to locate the SSH agent.
  ///   - lifecycleStartedAt: Origin for elapsed startup diagnostics.
  ///   - libkrunPath: Library for a VM without native networking.
  ///   - log: Destination for lifecycle and cleanup diagnostics.
  /// - Returns: A ready VM whose owner must arrange shutdown.
  /// - Throws: An error if validation, launch, readiness or guest setup fails.
  public static func boot(
    bundle: ContainerResource.Bundle,
    helperPath: String,
    networkConfigs: [KrunNetworkConfig] = [],
    networkAttachments: [Attachment] = [],
    dynamicEnv: [String: String] = [:],
    lifecycleStartedAt: ContinuousClock.Instant = ContinuousClock.now,
    libkrunPath: String = KrunDefaults.libkrunPath,
    log: Logger
  ) async throws -> KrunVMController {
    #if !os(macOS) || !arch(arm64)
      throw ContainerizationError(
        .unsupported, message: "container-krun-runtime requires Apple Silicon")
    #else
      let config = try bundle.configuration
      try KrunFeatureGate.validate(config)
      guard networkConfigs.count == networkAttachments.count else {
        throw ContainerizationError(
          .invalidArgument,
          message: "network config and attachment counts do not match"
        )
      }
      let nativeVMNet = !networkConfigs.isEmpty
      let selectedHelper = nativeVMNet ? KrunDefaults.nativeHelperPath : helperPath
      let selectedLibkrun = nativeVMNet ? KrunDefaults.nativeLibkrunPath : libkrunPath
      if nativeVMNet {
        guard getuid() != 0 else {
          throw ContainerizationError(.unsupported, message: "run Apple Container as an unprivileged user")
        }
        if let override = ProcessInfo.processInfo.environment["LIBKRUN_DYLIB"],
          !override.isEmpty, override != KrunDefaults.nativeLibkrunPath
        {
          throw ContainerizationError(
            .invalidArgument,
            message: "native vmnet cannot load LIBKRUN_DYLIB from a user path; install the fork with mise run native:install"
          )
        }
      }
      let kernel = try bundle.kernel
      let initfs = bundle.initialFilesystem
      let rootfs = try bundle.containerRootfs
      try requireExt4Block(initfs, name: "initial filesystem")
      try requireExt4Block(rootfs, name: "container root filesystem")
      let volumeAttachments = try KrunVolumeLayout.attachments(for: config)
      let virtioFSShares = try KrunVirtioFSLayout.shares(for: config)
      let rootPath = KrunSpecBuilder.guestRootPath(containerID: config.id)
      let socketRelays = try KrunUnixSocketRelays.make(
        config: config,
        dynamicEnv: dynamicEnv,
        rootPath: rootPath,
        volumeAttachments: volumeAttachments,
        virtioFSShares: virtioFSShares
      )

      guard FileManager.default.isReadableFile(atPath: selectedHelper) else {
        throw ContainerizationError(
          .notFound, message: "libkrun helper is not readable at \(selectedHelper); run mise run native:install for native vmnet")
      }
      guard FileManager.default.isReadableFile(atPath: selectedLibkrun) else {
        throw ContainerizationError(.notFound, message: "libkrun is not readable at \(selectedLibkrun)")
      }

      let layout = KrunSocketLayout(
        id: config.id,
        relayMappings: socketRelays.map(\.mapping)
      )
      let (cpus, overflow) = config.resources.cpus.addingReportingOverflow(config.resources.cpuOverhead)
      guard !overflow, cpus > 0, cpus <= Int(UInt8.max) else {
        throw ContainerizationError(.invalidArgument, message: "invalid VM CPU count \(cpus)")
      }
      let mib: UInt64 = 1024 * 1024
      guard config.resources.memoryInBytes <= UInt64(UInt32.max) * mib - KrunDefaults.memoryOverheadBytes else {
        throw ContainerizationError(.invalidArgument, message: "VM memory exceeds libkrun limit")
      }
      let memoryBytes = config.resources.memoryInBytes + KrunDefaults.memoryOverheadBytes
      let memoryMiB64 = (memoryBytes + mib - 1) / mib
      try KrunUnixSocketRelays.prepareHostPaths(socketRelays)

      let helperConfig = KrunVMMConfig(
        libkrun: selectedLibkrun,
        kernel: kernel.path.resolvingSymlinksInPath().path,
        initDisk: initfs.source,
        rootDisk: rootfs.source,
        commandLine: KrunKernelCommandLine.make(kernel: kernel),
        bootLog: bundle.bootlog.path,
        cpus: UInt8(cpus),
        memoryMiB: UInt32(memoryMiB64),
        vsockMappings: layout.mappings,
        networks: networkConfigs,
        disks: volumeAttachments.map(\.diskConfig),
        virtioFS: virtioFSShares.map(\.vmmConfig),
        controlSocketPath: layout.helperControlPath
      )
      let helperConfigPath = bundle.filePath(for: "krun-vmm.json")
      try JSONEncoder().encode(helperConfig).write(to: helperConfigPath, options: .atomic)
      try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: helperConfigPath.path)

      let helperLogPath = bundle.filePath(for: "krun-vmm.log")
      guard FileManager.default.createFile(atPath: helperLogPath.path, contents: nil) else {
        throw ContainerizationError(.internalError, message: "cannot create helper log")
      }
      let helperArguments = nativeVMNet
        ? ["/usr/bin/sudo", "-n", "--", selectedHelper, helperConfigPath.path]
        : [selectedHelper, helperConfigPath.path]
      KrunLifecycleTrace.mark(
        log,
        startedAt: lifecycleStartedAt,
        event: "libkrun helper launch"
      )
      let (controlListener, helper) = try layout.launchHelper {
        try KrunHelperJob.launch(
          label: KrunHelperJob.label(forContainer: config.id),
          arguments: helperArguments,
          // sudo discards the environment for the native helper anyway.
          environment: nativeVMNet ? nil : ProcessInfo.processInfo.environment,
          logPath: helperLogPath.path,
          plistPath: bundle.filePath(for: "krun-vmm.plist")
        )
      }
      KrunLifecycleTrace.mark(
        log,
        startedAt: lifecycleStartedAt,
        event: "libkrun helper launched",
        metadata: ["label": "\(helper.label)", "pid": "\(helper.processIdentifier)"]
      )

      let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
      var cleanupAgent: Vminitd?
      var guest = KrunGuestResources()
      var helperControl: FileHandle?
      do {
        let control = try await acceptHelperControl(
          listener: controlListener,
          helper: helper,
          helperLogPath: helperLogPath
        )
        helperControl = control
        let agent = try await connectAgent(
          socketPath: layout.controlPath,
          helper: helper,
          helperLogPath: helperLogPath,
          group: group,
          log: log,
          lifecycleStartedAt: lifecycleStartedAt,
          initialProbeTimeoutMilliseconds: 50
        )
        cleanupAgent = agent
        try await prepareGuest(
          &guest, agent: agent, config: config, rootPath: rootPath,
          volumeAttachments: volumeAttachments, virtioFSShares: virtioFSShares,
          socketRelays: socketRelays, networkAttachments: networkAttachments,
          lifecycleStartedAt: lifecycleStartedAt, log: log
        )
        return KrunVMController(
          id: config.id,
          bundle: bundle,
          config: config,
          rootPath: rootPath,
          socketLayout: layout,
          agent: agent,
          volumeAttachments: volumeAttachments,
          virtioFSShares: virtioFSShares,
          socketRelays: socketRelays,
          helper: helper,
          helperControl: control,
          group: group,
          log: log,
          guest: guest
        )
      } catch {
        if let cleanupAgent {
          await guest.teardown(agent: cleanupAgent, log: log)
        }
        try? helperControl?.close()
        helper.stop(log: log)
        try? await cleanupAgent?.close()
        KrunUnixSocketRelays.cleanupHostPaths(socketRelays)
        try? await group.shutdownGracefully()
        try? FileManager.default.removeItem(at: layout.directory)
        throw error
      }
    #endif
  }

  private static func prepareGuest(
    _ guest: inout KrunGuestResources, agent: Vminitd, config: ContainerConfiguration,
    rootPath: String, volumeAttachments: [KrunVolumeAttachment], virtioFSShares: [KrunVirtioFSShare],
    socketRelays: [KrunUnixSocketRelay], networkAttachments: [Attachment],
    lifecycleStartedAt: ContinuousClock.Instant, log: Logger
  ) async throws {
    try KrunUnixSocketRelays.applyHostPermissions(socketRelays)
    KrunLifecycleTrace.mark(
      log,
      startedAt: lifecycleStartedAt,
      event: "guest setup start"
    )
    try await agent.standardSetup()
    let sysctls = KrunSpecBuilder.guestSysctls(config)
    if !sysctls.isEmpty {
      try await agent.sysctl(settings: sysctls)
    }
    KrunLifecycleTrace.mark(
      log,
      startedAt: lifecycleStartedAt,
      event: "guest setup complete"
    )
    KrunLifecycleTrace.mark(
      log,
      startedAt: lifecycleStartedAt,
      event: "rootfs mount start"
    )
    try await guest.mount(agent,
      ContainerizationOCI.Mount(
        type: "ext4",
        source: "/dev/vdb",
        destination: rootPath
      )
    )
    KrunLifecycleTrace.mark(
      log,
      startedAt: lifecycleStartedAt,
      event: "rootfs mount complete"
    )
    for (index, volume) in volumeAttachments.enumerated() {
      try await guest.mount(agent,
        ContainerizationOCI.Mount(
          type: "ext4",
          source: volume.devicePath,
          destination: volume.stagingPath,
          options: volume.readOnly ? ["ro"] : []
        )
      )
      KrunLifecycleTrace.mark(
        log,
        startedAt: lifecycleStartedAt,
        event: "volume mount complete",
        metadata: ["volume_index": "\(index)"]
      )
    }
    for (index, share) in virtioFSShares.enumerated() {
      try await guest.mount(agent, share.guestMount)
      KrunLifecycleTrace.mark(
        log,
        startedAt: lifecycleStartedAt,
        event: "virtiofs mount complete",
        metadata: ["share_index": "\(index)"]
      )
    }
    try await guest.startRelays(socketRelays, agent: agent)
    if !socketRelays.isEmpty {
      KrunLifecycleTrace.mark(
        log,
        startedAt: lifecycleStartedAt,
        event: "Unix socket relays ready",
        metadata: ["relay_count": "\(socketRelays.count)"]
      )
    }
    if !networkAttachments.isEmpty {
      KrunLifecycleTrace.mark(
        log,
        startedAt: lifecycleStartedAt,
        event: "guest network configuration start"
      )
    }
    try await configureNetworking(
      agent: agent,
      config: config,
      attachments: networkAttachments,
      rootPath: rootPath,
      lifecycleStartedAt: lifecycleStartedAt,
      log: log
    )
    if !networkAttachments.isEmpty {
      KrunLifecycleTrace.mark(
        log,
        startedAt: lifecycleStartedAt,
        event: "guest network configuration complete"
      )
    }
  }

  func teardownGuest(deletingInit: Bool = false) async {
    await guest.teardown(agent: agent, log: log, initID: deletingInit ? id : nil)
  }

  /// Stops relays, unmounts guest filesystems and releases the VM.
  public func shutdownGuest() async {
    await teardownGuest()
    await shutdownVMM()
  }

  /// Opens a dedicated vminitd connection for one process lifecycle.
  ///
  /// A long-running process wait must not interfere with VM-wide control RPCs.
  ///
  /// - Returns: A connection the process owner must close.
  /// - Throws: An error if the helper exits or readiness fails.
  public func dialAgent() async throws -> Vminitd {
    try await Self.connectAgent(
      socketPath: socketLayout.controlPath,
      helper: helper,
      helperLogPath: bundle.filePath(for: "krun-vmm.log"),
      group: eventLoopGroup,
      log: log,
      lifecycleStartedAt: nil,
      initialProbeTimeoutMilliseconds: 100
    )
  }

  /// Opens a host connection to a guest vsock listener.
  ///
  /// - Parameter port: The guest's AF_VSOCK port.
  /// - Returns: A connected file handle that the caller owns and must close.
  /// - Throws: An error if the helper stops, the exchange fails or the guest refuses.
  public func dialVsock(port: UInt32) async throws -> FileHandle {
    let helper = self.helper
    let controlFD = helperControl.fileDescriptor
    return try await withCheckedThrowingContinuation { continuation in
      controlQueue.async {
        do {
          guard helper.isRunning else {
            throw ContainerizationError(.invalidState, message: "libkrun helper is not running")
          }
          try KrunVMMControlChannel.sendDialRequest(to: controlFD, port: port)
          let handle = try KrunVMMControlChannel.receiveDialResponse(from: controlFD)
          continuation.resume(returning: handle)
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  /// Stops the helper and releases host resources after guest teardown.
  public func shutdownVMM() async {
    try? helperControl.close()
    helper.stop(log: log)
    try? await agent.close()
    KrunUnixSocketRelays.cleanupHostPaths(socketRelays)
    try? await eventLoopGroup.shutdownGracefully()
    try? FileManager.default.removeItem(at: socketLayout.directory)
  }

  private static func connectAgent(
    socketPath: String,
    helper: KrunHelperJob,
    helperLogPath: URL,
    group: MultiThreadedEventLoopGroup,
    log: Logger,
    lifecycleStartedAt: ContinuousClock.Instant?,
    initialProbeTimeoutMilliseconds: Int64
  ) async throws -> Vminitd {
    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
    var lastError: Error?
    var loggedTransportConnection = false
    var probeTimeoutMilliseconds = initialProbeTimeoutMilliseconds
    var attempt = 0
    repeat {
      attempt += 1
      // Raw UDS failures back off; stale connected probes retry more quickly.
      var retryDelay: Duration = .milliseconds(100)
      guard helper.status != .exited else {
        let log = (try? String(contentsOf: helperLogPath, encoding: .utf8)) ?? ""
        throw ContainerizationError(
          .internalError,
          message: "libkrun helper exited before vminitd became reachable: \(log)"
        )
      }
      do {
        let connection = try Socket(type: UnixType(path: socketPath), closeOnDeinit: false)
        do {
          try connection.connect()
          let fd = dup(connection.fileDescriptor)
          guard fd >= 0 else { throw POSIXError(.EIO) }
          try connection.close()
          let agent = try await Vminitd(
            connection: FileHandle(fileDescriptor: fd, closeOnDealloc: false),
            group: group
          )
          if !loggedTransportConnection, let lifecycleStartedAt {
            KrunLifecycleTrace.mark(
              log,
              startedAt: lifecycleStartedAt,
              event: "vminitd transport connected"
            )
            loggedTransportConnection = true
          }
          do {
            // libkrun can accept the host UDS before the guest is listening on the
            // forwarded vsock port. Keep readiness tied to a real vminitd RPC, but
            // bound each probe so a stale pre-listener connection is discarded and
            // retried instead of waiting for gRPC's transport failure timeout.
            if let lifecycleStartedAt {
              KrunLifecycleTrace.mark(
                log,
                startedAt: lifecycleStartedAt,
                event: "vminitd readiness RPC start",
                metadata: ["attempt": "\(attempt)"]
              )
            }
            try await probeAgentReadiness(
              agent,
              timeoutMilliseconds: probeTimeoutMilliseconds
            )
            if let lifecycleStartedAt {
              KrunLifecycleTrace.mark(
                log,
                startedAt: lifecycleStartedAt,
                event: "first successful vminitd RPC",
                metadata: ["attempt": "\(attempt)"]
              )
            }
            return agent
          } catch {
            if let lifecycleStartedAt {
              KrunLifecycleTrace.mark(
                log,
                startedAt: lifecycleStartedAt,
                event: "vminitd readiness RPC failed",
                metadata: [
                  "attempt": "\(attempt)",
                  "error": "\(String(describing: error))",
                ]
              )
            }
            probeTimeoutMilliseconds = 100
            try? await agent.close()
            retryDelay = .milliseconds(20)
            throw error
          }
        } catch {
          try? connection.close()
          throw error
        }
      } catch {
        lastError = error
        try await Task.sleep(for: retryDelay)
      }
    } while ContinuousClock.now < deadline

    throw ContainerizationError(
      .timeout,
      message: "vminitd was not ready within 30 seconds: \(String(describing: lastError))"
    )
  }

  private static func probeAgentReadiness(
    _ agent: Vminitd,
    timeoutMilliseconds: Int64
  ) async throws {
    let client = Com_Apple_Containerization_Sandbox_V3_SandboxContext.Client(
      wrapping: agent.grpcClient
    )
    var options = CallOptions.defaults
    // This bounds one probe, not guest readiness. connectAgent still allows the full
    // 30-second readiness window and still requires a successful vminitd RPC.
    options.timeout = .milliseconds(timeoutMilliseconds)
    _ = try await client.containerStatistics(
      Com_Apple_Containerization_Sandbox_V3_ContainerStatisticsRequest(),
      options: options
    )
  }

  private static func requireExt4Block(_ filesystem: Filesystem, name: String) throws {
    guard case .block(let format, _, _) = filesystem.type, format == "ext4" else {
      throw ContainerizationError(
        .unsupported,
        message: "container-krun-runtime requires an ext4 block \(name)"
      )
    }
  }

  private static func configureNetworking(
    agent: Vminitd,
    config: ContainerConfiguration,
    attachments: [Attachment],
    rootPath: String,
    lifecycleStartedAt: ContinuousClock.Instant,
    log: Logger
  ) async throws {
    guard !attachments.isEmpty else { return }

    for (index, attachment) in attachments.enumerated() {
      let name = "eth\(index)"
      let mtu = attachment.mtu ?? 1280
      try await agent.addressAdd(
        name: name,
        address: .init(
          ipv4Address: attachment.ipv4Address,
          ipv6Address: attachment.ipv6Address
        )
      )
      KrunLifecycleTrace.mark(
        log,
        startedAt: lifecycleStartedAt,
        event: "guest network address configured",
        metadata: ["network_index": "\(index)"]
      )
      try await agent.up(name: name, mtu: mtu)
      KrunLifecycleTrace.mark(
        log,
        startedAt: lifecycleStartedAt,
        event: "guest network link up",
        metadata: ["network_index": "\(index)"]
      )

      guard index == 0 else { continue }
      let gateway = attachment.ipv4Gateway
      if !attachment.ipv4Address.contains(gateway) {
        try await agent.routeAddLink(
          name: name,
          route: .init(
            ipv4Destination: gateway,
            ipv4Source: attachment.ipv4Address.address,
            ipv6Destination: nil,
            ipv6Source: nil
          )
        )
      }
      try await agent.routeAddDefault(
        name: name,
        route: .init(ipv4Gateway: gateway, ipv6Gateway: nil)
      )
      KrunLifecycleTrace.mark(
        log,
        startedAt: lifecycleStartedAt,
        event: "guest default route configured",
        metadata: ["network_index": "\(index)"]
      )
    }

    if let dns = config.dns {
      let nameservers =
        dns.nameservers.isEmpty
        ? [attachments[0].ipv4Gateway.description]
        : dns.nameservers
      try await agent.configureDNS(
        config: DNS(
          nameservers: nameservers,
          domain: dns.domain,
          searchDomains: dns.searchDomains,
          options: dns.options
        ),
        location: rootPath
      )
      KrunLifecycleTrace.mark(
        log,
        startedAt: lifecycleStartedAt,
        event: "guest DNS configured"
      )
    }

    var hostsEntries = [Hosts.Entry.localHostIPV4()]
    hostsEntries.append(
      Hosts.Entry(
        ipAddress: attachments[0].ipv4Address.address.description,
        hostnames: [KrunSpecBuilder.hostname(for: config)]
      )
    )
    try await agent.configureHosts(
      config: Hosts(entries: hostsEntries),
      location: rootPath
    )
    KrunLifecycleTrace.mark(
      log,
      startedAt: lifecycleStartedAt,
      event: "guest hosts configured"
    )
    log.debug(
      "configured libkrun network",
      metadata: [
        "ipv4": "\(attachments[0].ipv4Address)",
        "gateway": "\(attachments[0].ipv4Gateway)",
      ]
    )
  }

  /// Wait for the launchd-started helper to connect its control channel. It
  /// connects just before entering the VM, after dropping privileges.
  private static func acceptHelperControl(
    listener: FileHandle,
    helper: KrunHelperJob,
    helperLogPath: URL
  ) async throws -> FileHandle {
    defer {
      try? listener.close()
    }
    let deadline = ContinuousClock.now.advanced(by: .seconds(30))
    repeat {
      if let control = try KrunVMMControlChannel.accept(
        from: listener, timeoutMilliseconds: 100, peerUID: getuid())
      {
        return control
      }
      guard helper.status != .exited else {
        let log = (try? String(contentsOf: helperLogPath, encoding: .utf8)) ?? ""
        throw ContainerizationError(
          .internalError,
          message: "libkrun helper exited before connecting its control channel: \(log)"
        )
      }
    } while ContinuousClock.now < deadline
    throw ContainerizationError(
      .timeout, message: "libkrun helper did not connect its control channel within 30 seconds")
  }
}

protocol KrunGuestMountAgent: Sendable {
  func mkdir(path: String, all: Bool, perms: UInt32) async throws
  func mount(_ mount: ContainerizationOCI.Mount) async throws
  func umount(path: String, flags: Int32) async throws
  func relaySocket(port: UInt32, configuration: UnixSocketConfiguration) async throws
  func stopSocketRelay(configuration: UnixSocketConfiguration) async throws
  func sync() async throws
  func deleteProcess(id: String, containerID: String?) async throws
}

extension Vminitd: KrunGuestMountAgent {}

/// Records only successful acquisitions so partial boot and shutdown unwind identically.
struct KrunGuestResources: Sendable {
  private var mounts: [String] = []
  private var relays: [UnixSocketConfiguration] = []

  mutating func mount(_ agent: any KrunGuestMountAgent, _ mount: ContainerizationOCI.Mount) async throws {
    try await agent.mkdir(path: mount.destination, all: true, perms: 0o755)
    try await agent.mount(mount)
    mounts.append(mount.destination)
  }

  mutating func startRelays(_ requests: [KrunUnixSocketRelay], agent: any KrunGuestMountAgent) async throws {
    for relay in requests {
      try await agent.relaySocket(port: relay.port, configuration: relay.configuration)
      relays.append(relay.configuration)
    }
  }

  /// Shares one deadline across the cancellable guest RPCs, including partial boot.
  func teardown(
    agent: any KrunGuestMountAgent, log: Logger, initID: String? = nil, timeout: Duration = .seconds(5)
  ) async {
    await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        for relay in relays.reversed() {
          guard !Task.isCancelled else { return false }
          try? await agent.stopSocketRelay(configuration: relay)
        }
        for path in mounts.reversed() {
          guard !Task.isCancelled else { return false }
          try? await agent.umount(path: path, flags: 0)
        }
        guard !Task.isCancelled else { return false }
        try? await agent.sync()
        if let initID, !Task.isCancelled {
          try? await agent.deleteProcess(id: initID, containerID: initID)
        }
        return true
      }
      group.addTask {
        try? await Task.sleep(for: timeout)
        return false
      }
      let finished = await group.next()
      group.cancelAll()
      if finished != true {
        log.warning("guest teardown interrupted, continuing host cleanup")
      }
    }
  }
}
