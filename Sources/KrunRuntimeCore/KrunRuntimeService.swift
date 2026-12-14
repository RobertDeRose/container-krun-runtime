import ContainerAPIClient
import ContainerResource
import ContainerRuntimeClient
import ContainerXPC
import Containerization
import ContainerizationError
import Foundation
import KrunVMMProtocol
import Logging

/// Serializes Apple runtime requests and owns one sandbox's lifecycle.
public actor KrunRuntimeService {
  /// The service phase used to admit requests and report sandbox status.
  public enum State: Sendable, Equatable {
    case created
    case booted
    case running
    case stopping
    case stopped
    case shuttingDown
  }

  private enum ProcessRecord {
    case registered(ProcessConfiguration, [FileHandle?])
    case starting(Task<Void, Error>)
    case running(any KrunProcessAgent, Task<ExitStatus, Error>)
    case completed(Result<ExitStatus, Error>)
  }

  private let root: URL
  private let connection: xpc_connection_t
  private let log: Logger
  private let helperPath: String

  private(set) var state: State = .created
  private var bootstrapping = false
  private var vm: KrunVMController?
  private var config: ContainerConfiguration?
  private var portPool: KrunPortPool?
  private var copyPortPool: KrunPortPool?
  private var processes: [String: ProcessRecord] = [:]
  private var stopTask: Task<Void, Error>?
  private var retryStopOnMonitor = false
  private var initWait: Task<ExitStatus, Error>?
  private var stopRequest: Task<StopOutcome, Never>?
  private var recoveryAgent: (any KrunProcessAgent)?
  private var network: KrunNetworkResources?
  private var lifecycleStartedAt: ContinuousClock.Instant?

  /// Creates a service without allocating a VM or opening guest streams.
  ///
  /// - Parameters:
  ///   - root: The runtime configuration or existing bundle directory.
  ///   - connection: The XPC connection used to create client endpoints.
  ///   - helperPath: The bundled helper for guests without networking.
  ///   - log: Destination for service and lifecycle diagnostics.
  public init(
    root: URL,
    connection: xpc_connection_t,
    helperPath: String,
    log: Logger
  ) {
    self.root = root
    self.connection = connection
    self.helperPath = helperPath
    self.log = log
  }

  /// Returns an endpoint for another runtime client on this connection.
  @Sendable
  public func createEndpoint(_ message: XPCMessage) async throws -> XPCMessage {
    let endpoint = xpc_endpoint_create(connection)
    let reply = message.reply()
    reply.set(key: RuntimeKeys.runtimeServiceEndpoint.rawValue, value: endpoint)
    return reply
  }

  /// Boots the VM and registers init without starting the workload.
  ///
  /// - Throws: An error if the service is busy or resource preparation fails.
  @Sendable
  public func bootstrap(_ message: XPCMessage) async throws -> XPCMessage {
    guard !bootstrapping, state == .created || state == .stopped else {
      throw ContainerizationError(
        .invalidState, message: "runtime is not in a bootstrappable state")
    }

    bootstrapping = true
    defer { bootstrapping = false }
    let startedAt = ContinuousClock.now
    lifecycleStartedAt = startedAt
    KrunLifecycleTrace.mark(log, startedAt: startedAt, event: "bootstrap start")
    let networkInfos = try message.networkBootstrapInfos()
    let dynamicEnv = try message.dynamicEnvironment()

    let bundle = try ensureBundle()
    try Self.prepareContainerLog(bundle.containerLog)
    let containerConfig = try bundle.configuration
    try KrunFeatureGate.validate(containerConfig)
    var networkResources = try await KrunNetworkResources.allocate(
      log: log,
      config: containerConfig,
      networkInfos: networkInfos,
      startedAt: startedAt
    )
    let controller: KrunVMController
    do {
      controller = try await KrunVMController.boot(
        bundle: bundle,
        helperPath: helperPath,
        networkConfigs: networkResources.configs,
        networkAttachments: networkResources.attachments,
        dynamicEnv: dynamicEnv,
        lifecycleStartedAt: startedAt,
        log: log
      )
    } catch {
      networkResources.release()
      throw error
    }
    do {
      try await networkResources.startForwarders(
        publishedPorts: containerConfig.publishedPorts,
        eventLoopGroup: controller.eventLoopGroup
      )
    } catch {
      await controller.shutdownGuest()
      networkResources.release()
      throw error
    }

    let pool = KrunPortPool(entries: controller.socketLayout.ioEntries, name: "stdio")
    // libkrun 1.19.4 keeps closed vsock proxies in its reaper for five seconds.
    // Rotate copy mappings so the next transfer does not immediately reopen the
    // mapping whose previous connection is still quiescing.
    let copyPool = KrunPortPool(
      entries: controller.socketLayout.copyEntries,
      name: "copy",
      rotateReleased: true
    )
    let stdio = message.stdioHandles()

    // Match Apple's runtime lifecycle boundary: bootstrap owns VM/guest setup only.
    // Register the init process metadata here, but defer OCI process creation and
    // stdio/vsock setup until the API server invokes startProcess().
    self.vm = controller
    self.portPool = pool
    self.copyPortPool = copyPool
    self.network = networkResources
    registerContainer(containerConfig, stdio: stdio)
    KrunLifecycleTrace.mark(log, startedAt: startedAt, event: "bootstrap reply")
    return message.reply()
  }

  func registerContainer(_ config: ContainerConfiguration, stdio: [FileHandle?]) {
    self.config = config
    retryStopOnMonitor = false
    processes = [config.id: .registered(config.initProcess, stdio)]
    state = .booted
  }

  /// Registers an exec request and its host handles for a later start.
  ///
  /// - Throws: An error for an invalid state, duplicate ID or malformed request.
  @Sendable
  public func createProcess(_ message: XPCMessage) async throws -> XPCMessage {
    guard state == .running || state == .booted else {
      throw ContainerizationError(.invalidState, message: "cannot exec: container is not running")
    }
    let id = try message.id()
    guard processes[id] == nil else {
      throw ContainerizationError(.invalidArgument, message: "process \(id) already exists")
    }
    let processConfig = try message.processConfiguration()
    let stdio = message.stdioHandles()
    processes[id] = .registered(processConfig, stdio)
    return message.reply()
  }

  /// Creates and starts a registered process, joining a concurrent start.
  ///
  /// - Throws: An error if registration, stream preparation or guest startup fails.
  @Sendable
  public func startProcess(_ message: XPCMessage) async throws -> XPCMessage {
    let id = try message.id()
    let startedAt = lifecycleStartedAt ?? ContinuousClock.now
    KrunLifecycleTrace.mark(
      log,
      startedAt: startedAt,
      event: "startProcess start",
      metadata: ["process_id": "\(id)"]
    )
    guard state == .booted || state == .running, let controller = vm,
      let containerConfig = config, let pool = portPool
    else {
      throw ContainerizationError(.invalidState, message: "runtime is not booted")
    }
    switch processes[id] {
    case .registered(let configuration, let stdio):
      let start = Task {
        do {
          try await launchProcess(
            id: id, configuration: configuration, stdio: stdio, controller: controller,
            containerConfig: containerConfig, pool: pool, startedAt: startedAt
          )
        } catch {
          processes[id] = .registered(configuration, stdio)
          throw error
        }
      }
      processes[id] = .starting(start)
      try await start.value
    case .starting(let start):
      try await start.value
    case .running, .completed:
      break
    case nil:
      throw ContainerizationError(.notFound, message: "process \(id) is not registered")
    }
    return message.reply()
  }

  private func launchProcess(
    id: String, configuration: ProcessConfiguration, stdio: [FileHandle?],
    controller: KrunVMController, containerConfig: ContainerConfiguration,
    pool: KrunPortPool, startedAt: ContinuousClock.Instant
  ) async throws {
    let isInit = id == containerConfig.id
    let processLog = isInit ? try KrunProcessLog(path: controller.bundle.containerLog) : nil
    let io = try await KrunProcessIO.prepare(
      hostHandles: stdio,
      terminal: configuration.terminal,
      pool: pool,
      processLog: processLog
    )
    KrunLifecycleTrace.mark(
      log,
      startedAt: startedAt,
      event: "process stdio prepared",
      metadata: ["process_id": "\(id)"]
    )
    let processAgent: Vminitd
    do {
      try Task.checkCancellation()
      processAgent = try await controller.dialAgent()
      KrunLifecycleTrace.mark(
        log,
        startedAt: startedAt,
        event: "process agent connected",
        metadata: ["process_id": "\(id)"]
      )
    } catch {
      await io.close(keepingHostHandles: true)
      throw error
    }
    var processCreated = false
    do {
      try Task.checkCancellation()
      let spec = try KrunSpecBuilder.make(
        container: containerConfig,
        process: configuration,
        paths: controller.paths,
        wrapWithInit: isInit && containerConfig.useInit
      )
      KrunLifecycleTrace.mark(
        log,
        startedAt: startedAt,
        event: "createProcess RPC start",
        metadata: ["process_id": "\(id)"]
      )
      try await processAgent.createProcess(
        id: id,
        containerID: containerConfig.id,
        stdinPort: io.stdinPort,
        stdoutPort: io.stdoutPort,
        stderrPort: io.stderrPort,
        ociRuntimePath: nil,
        configuration: spec,
        options: nil
      )
      processCreated = true
      KrunLifecycleTrace.mark(
        log,
        startedAt: startedAt,
        event: "guest process created",
        metadata: ["process_id": "\(id)"]
      )
      try await io.waitForGuestConnections()
      KrunLifecycleTrace.mark(
        log,
        startedAt: startedAt,
        event: "guest stdio connected",
        metadata: ["process_id": "\(id)"]
      )
      _ = try await processAgent.startProcess(id: id, containerID: containerConfig.id)
      KrunLifecycleTrace.mark(
        log,
        startedAt: startedAt,
        event: "guest process started",
        metadata: ["process_id": "\(id)"]
      )
    } catch {
      if processCreated {
        try? await processAgent.deleteProcess(id: id, containerID: containerConfig.id)
      }
      await io.close(keepingHostHandles: true)
      try? await processAgent.close()
      throw error
    }
    io.startRelays(agent: processAgent, id: id, containerID: containerConfig.id)
    monitorProcess(id: id, containerID: containerConfig.id, agent: processAgent, io: io)
  }

  func monitorProcess(
    id: String, containerID: String, agent: any KrunProcessAgent, io: KrunProcessIO
  ) {
    let isInit = id == containerID
    let rpc = Task {
      try await agent.waitProcess(id: id, containerID: containerID, timeoutInSeconds: nil)
    }
    if isInit { initWait = rpc }
    let wait = Task {
      let result = await observeExit(id: id, isInit: isInit, initial: rpc)
      if case .success = result { await io.waitForOutput() }
      if !isInit && !Task.isCancelled {
        try? await agent.deleteProcess(id: id, containerID: containerID)
      }
      await io.close()
      try? await agent.close()
      recordExit(id, result: result)
      return try result.get()
    }
    processes[id] = .running(agent, wait)
    if isInit && state == .booted { state = .running }
  }

  // Keep a single waiter and one set of streams across a rejected stop. Only
  // the outstanding RPC changes when observation moves to the VM connection.
  private func observeExit(
    id: String, isInit: Bool, initial: Task<ExitStatus, Error>
  ) async -> Result<ExitStatus, Error> {
    defer {
      if isInit {
        initWait = nil
        recoveryAgent = nil
      }
    }
    var pending = initial
    while true {
      let rpc = pending
      let result = await withTaskCancellationHandler {
        await rpc.result
      } onCancel: {
        rpc.cancel()
      }
      guard isInit else { return result }
      if case .success = result {
        // Retire a pending signal or wait before draining output.
        stopRequest?.cancel()
        return result
      }
      if let stopRequest {
        switch await stopRequest.value {
        case .confirmed(let status, _):
          return .success(status)
        case .rejected:
          break
        case .observed, .unreachable:
          return result
        }
      }
      // The rejection can precede or follow loss of the original monitor.
      // Use each probe once. A transport failure needs a fresh stop decision.
      guard let recoveryAgent, !Task.isCancelled else { return result }
      self.recoveryAgent = nil
      pending = Task {
        while true {
          do {
            return try await recoveryAgent.waitProcess(id: id, containerID: id, timeoutInSeconds: nil)
          } catch let error as ContainerizationError where error.code == .timeout {
            // A timeout on the replacement channel still leaves exit unknown.
            try await Task.sleep(for: .milliseconds(100))
          }
        }
      }
      initWait = pending
      if case .running(_, let wait) = processes[id] {
        processes[id] = .running(recoveryAgent, wait)
      }
    }
  }

  /// Reports the sandbox phase and exposes live attachments while running.
  ///
  /// - Throws: An encoding error if the snapshot cannot be serialized.
  @Sendable
  public func stateSnapshot(_ message: XPCMessage) async throws -> XPCMessage {
    let runtimeStatus: RuntimeStatus
    switch state {
    case .running:
      runtimeStatus = .running
    case .stopping:
      runtimeStatus = .stopping
    case .created, .booted, .stopped, .shuttingDown:
      runtimeStatus = .stopped
    }

    var containers: [ContainerSnapshot] = []
    if let config, runtimeStatus == .running {
      containers = [
        ContainerSnapshot(
          configuration: config,
          status: .running,
          networks: network?.attachments ?? []
        )
      ]
    }
    let snapshot = SandboxSnapshot(
      status: runtimeStatus,
      networks: runtimeStatus == .running ? network?.attachments ?? [] : [],
      containers: containers
    )
    let reply = message.reply()
    reply.set(key: RuntimeKeys.snapshot.rawValue, value: try JSONEncoder().encode(snapshot))
    return reply
  }

  /// Returns the cached exit code and time after output drain and init teardown.
  ///
  /// - Throws: An error for unknown or unstarted processes, or a failed guest wait.
  @Sendable
  public func wait(_ message: XPCMessage) async throws -> XPCMessage {
    let id = try message.id()
    let status = try await waitForProcess(id)
    let reply = message.reply()
    reply.set(key: RuntimeKeys.exitCode.rawValue, value: Int64(status.exitCode))
    reply.set(key: RuntimeKeys.exitedAt.rawValue, value: status.exitedAt)
    return reply
  }

  /// Signals a running process and waits for completion on SIGKILL.
  ///
  /// - Throws: An error for invalid input, an inactive process or a failed guest RPC.
  @Sendable
  public func kill(_ message: XPCMessage) async throws -> XPCMessage {
    guard state == .running else {
      throw ContainerizationError(.invalidState, message: "cannot kill: container is not running")
    }
    let id = try message.id()
    guard let signalName = message.string(key: RuntimeKeys.signal.rawValue) else {
      throw ContainerizationError(.invalidArgument, message: "missing signal")
    }
    let signal = try Signal(signalName)
    guard let config else {
      throw ContainerizationError(.invalidState, message: "runtime is not booted")
    }
    guard case .running(let agent, _) = processes[id] else {
      throw ContainerizationError(.invalidState, message: "process \(id) is not started")
    }
    try await agent.signalProcess(
      id: id, containerID: config.id, signal: signal.rawValue)
    if signal == .kill {
      _ = try await waitForProcess(id)
    }
    return message.reply()
  }

  /// Applies the requested terminal columns and rows to a running process.
  ///
  /// - Throws: An error for an inactive process or a failed resize RPC.
  @Sendable
  public func resize(_ message: XPCMessage) async throws -> XPCMessage {
    let requestStartedAt = ContinuousClock.now
    let startedAt = lifecycleStartedAt ?? requestStartedAt
    let width = message.uint64(key: RuntimeKeys.width.rawValue)
    let height = message.uint64(key: RuntimeKeys.height.rawValue)
    var metadata: Logger.Metadata = [
      "resize_id": "\(UUID().uuidString)",
      "width": "\(width)",
      "height": "\(height)",
      "state": "\(state)",
    ]
    KrunLifecycleTrace.mark(log, startedAt: startedAt, event: "resize received", metadata: metadata)
    do {
      guard state == .running else {
        throw ContainerizationError(.invalidState, message: "cannot resize: container is not running")
      }
      let id = try message.id()
      metadata["process_id"] = "\(id)"
      guard let config else {
        throw ContainerizationError(.invalidState, message: "runtime is not booted")
      }
      metadata["container_id"] = "\(config.id)"
      guard case .running(let agent, _) = processes[id] else {
        throw ContainerizationError(.invalidState, message: "process \(id) is not started")
      }
      KrunLifecycleTrace.mark(log, startedAt: startedAt, event: "resize RPC start", metadata: metadata)
      try await agent.resizeProcess(
        id: id,
        containerID: config.id,
        columns: UInt32(width),
        rows: UInt32(height)
      )
      metadata["request_duration"] = "\(requestStartedAt.duration(to: ContinuousClock.now))"
      KrunLifecycleTrace.mark(log, startedAt: startedAt, event: "resize RPC complete", metadata: metadata)
      return message.reply()
    } catch {
      metadata["request_duration"] = "\(requestStartedAt.duration(to: ContinuousClock.now))"
      metadata["error"] = "\(error)"
      KrunLifecycleTrace.mark(log, startedAt: startedAt, event: "resize failed", metadata: metadata)
      throw error
    }
  }

  /// Returns guest CPU, memory, network, disk and process counters.
  ///
  /// - Throws: An error if the VM is absent, collection fails or encoding fails.
  @Sendable
  public func statistics(_ message: XPCMessage) async throws -> XPCMessage {
    guard let controller = vm, let config else {
      throw ContainerizationError(.invalidState, message: "runtime is not booted")
    }
    let categories: StatCategory = [.process, .memory, .cpu, .blockIO, .network]
    let stats = try await controller.agent.containerStatistics(
      containerIDs: [config.id],
      categories: categories
    ).first
    let result = ContainerStats(
      id: config.id,
      memoryUsageBytes: stats?.memory?.usageBytes,
      memoryLimitBytes: stats?.memory?.limitBytes,
      cpuUsageUsec: stats?.cpu?.usageUsec,
      networkRxBytes: stats?.networks?.reduce(0) { $0 + $1.receivedBytes },
      networkTxBytes: stats?.networks?.reduce(0) { $0 + $1.transmittedBytes },
      blockReadBytes: stats?.blockIO?.devices.reduce(0) { $0 + $1.readBytes },
      blockWriteBytes: stats?.blockIO?.devices.reduce(0) { $0 + $1.writeBytes },
      numProcesses: stats?.process?.current
    )
    let reply = message.reply()
    reply.set(key: RuntimeKeys.statistics.rawValue, value: try JSONEncoder().encode(result))
    return reply
  }

  /// Signals init, escalates on timeout and joins shared VM cleanup.
  ///
  /// - Throws: An error for invalid options or a failed signal or wait operation.
  @Sendable
  public func stop(_ message: XPCMessage) async throws -> XPCMessage {
    try await handleStop(message)
    return message.reply()
  }

  func handleStop(_ message: XPCMessage) async throws {
    guard !bootstrapping else {
      throw ContainerizationError(.invalidState, message: "cannot stop while bootstrapping")
    }
    if let stopTask {
      try await stopTask.value
    } else if state == .running || state == .booted {
      let request = try KrunStopRequest(options: message.stopOptions(), defaultSignal: config?.stopSignal)
      let controller = vm
      try await beginStop {
        if let controller {
          try await self.stopGuest(request, id: controller.id, agent: controller.agent)
        }
      }.value
    }
  }

  // Claim ownership before the first suspension. The process waiter never joins
  // this task itself, since stopGuest must be able to await its output drain.
  @discardableResult
  func beginStop(_ operation: @escaping @Sendable () async throws -> Void) -> Task<Void, Error> {
    if let stopTask { return stopTask }
    state = .stopping
    let task = Task {
      defer { stopTask = nil }
      do {
        try await operation()
      } catch {
        // A rejected signal can leave a healthy init available for another stop.
        if let id = config?.id, case .running = processes[id] {
          state = .running
        } else {
          await cleanupContainer()
        }
        throw error
      }
      await cleanupContainer()
    }
    stopTask = task
    return task
  }

  func stopGuest(_ request: KrunStopRequest, id: String, agent: any KrunProcessAgent) async throws {
    if case .starting(let start) = processes[id] {
      start.cancel()
      _ = await start.result
    }
    guard case .running(let monitor, let wait) = processes[id] else { return }
    // If the monitor is already draining, there is nothing left to signal.
    guard initWait != nil else {
      _ = try await wait.value
      return
    }
    // Share only the RPCs. The monitor owns output drain and must never
    // wait for the outer stop task, which joins the monitor below.
    let response = Task { await sendStop(request, id: id, agent: agent, monitor: monitor) }
    stopRequest = response
    defer { stopRequest = nil }
    switch await response.value {
    case .confirmed(_, let signalError):
      initWait?.cancel()
      if let signalError {
        _ = await wait.result
        throw signalError
      }
    case .observed:
      break
    case .rejected(let error):
      if initWait == nil { _ = await wait.result }
      throw error
    case .unreachable(let error):
      wait.cancel()
      _ = await wait.result
      throw error
    }
    _ = try await wait.value
  }

  private enum StopOutcome {
    case confirmed(ExitStatus, signalError: (any Error)?)
    case observed
    case rejected(any Error)
    case unreachable(any Error)
  }

  private func sendStop(
    _ request: KrunStopRequest, id: String, agent: any KrunProcessAgent, monitor: any KrunProcessAgent
  ) async -> StopOutcome {
    let useMonitor = retryStopOnMonitor
    do {
      let status = try await request.send(to: useMonitor ? monitor : agent, id: id, reuseWait: useMonitor)
      return .confirmed(status, signalError: nil)
    } catch let stopError {
      // Only a confirmed monitor exit cancels this task.
      if Task.isCancelled { return .observed }
      for probeMonitor in [!useMonitor, useMonitor] {
        let probe = probeMonitor ? monitor : agent
        do {
          let status = try await probe.waitProcess(id: id, containerID: id, timeoutInSeconds: 1)
          return .confirmed(status, signalError: stopError)
        } catch {
          if Task.isCancelled { return .rejected(stopError) }
          if let error = error as? ContainerizationError, error.code == .timeout {
            retryStopOnMonitor = probeMonitor
            recoveryAgent = probe
            return .rejected(stopError)
          }
        }
      }
      return .unreachable(stopError)
    }
  }

  /// Joins any pending stop before marking the service ready for termination.
  ///
  /// - Throws: An invalid-state error if a booted or running VM remains.
  @Sendable
  public func shutdown(_ message: XPCMessage) async throws -> XPCMessage {
    _ = await stopTask?.result
    guard !bootstrapping, state == .created || state == .stopped else {
      throw ContainerizationError(.invalidState, message: "cannot shutdown a running container")
    }
    state = .shuttingDown
    return message.reply()
  }

  /// Returns a descriptor for a new connection to a guest vsock listener.
  ///
  /// - Throws: An error if the VM, requested port or helper connection is unavailable.
  @Sendable
  public func dial(_ message: XPCMessage) async throws -> XPCMessage {
    guard state == .running || state == .booted else {
      throw ContainerizationError(.invalidState, message: "cannot dial: container is not running")
    }
    let port = message.uint64(key: RuntimeKeys.port.rawValue)
    guard port > 0, port <= UInt64(UInt32.max) else {
      throw ContainerizationError(.invalidArgument, message: "no vsock port supplied for dial")
    }
    guard let controller = vm else {
      throw ContainerizationError(.invalidState, message: "runtime is not booted")
    }

    let handle = try await controller.dialVsock(port: UInt32(port))
    let reply = message.reply()
    reply.set(key: RuntimeKeys.fd.rawValue, value: handle)
    return reply
  }

  /// Transfers a host file or directory to its final writable guest mount.
  ///
  /// - Throws: An error for invalid paths, read-only targets or transfer failures.
  @Sendable
  public func copyIn(_ message: XPCMessage) async throws -> XPCMessage {
    let (controller, copyPool, source, destination) = try copyRequest(message)
    try await KrunCopyOperations.copyIn(
      controller: controller,
      pool: copyPool,
      source: source,
      destination: destination,
      mode: UInt32(message.uint64(key: RuntimeKeys.fileMode.rawValue)),
      createParents: message.bool(key: RuntimeKeys.createParents.rawValue)
    )
    return message.reply()
  }

  /// Streams a guest file or directory to a host destination.
  ///
  /// - Throws: An error if the source is inaccessible or the transfer fails.
  @Sendable
  public func copyOut(_ message: XPCMessage) async throws -> XPCMessage {
    let (controller, copyPool, source, destination) = try copyRequest(message)
    try await KrunCopyOperations.copyOut(
      controller: controller,
      pool: copyPool,
      source: source,
      destination: destination,
      createParents: message.bool(key: RuntimeKeys.createParents.rawValue)
    )
    return message.reply()
  }

  private func copyRequest(_ message: XPCMessage) throws -> (KrunVMController, KrunPortPool, URL, URL) {
    guard state == .running || state == .booted else {
      throw ContainerizationError(.invalidState, message: "cannot copy: container is not running")
    }
    guard let controller = vm, let copyPool = copyPortPool else {
      throw ContainerizationError(.invalidState, message: "runtime is not booted")
    }
    guard let sourcePath = message.string(key: RuntimeKeys.sourcePath.rawValue) else {
      throw ContainerizationError(.invalidArgument, message: "no source path supplied for copy")
    }
    guard let destinationPath = message.string(key: RuntimeKeys.destinationPath.rawValue) else {
      throw ContainerizationError(.invalidArgument, message: "no destination path supplied for copy")
    }
    return (controller, copyPool, URL(fileURLWithPath: sourcePath), URL(fileURLWithPath: destinationPath))
  }

  /// Trims every eligible filesystem and reports failures together.
  ///
  /// - Throws: An error for an invalid request or if any trim fails.
  @Sendable
  public func clean(_ message: XPCMessage) async throws -> XPCMessage {
    guard state == .running else {
      throw ContainerizationError(.invalidState, message: "cannot clean: container is not running")
    }
    guard message.string(key: RuntimeKeys.id.rawValue) != nil else {
      throw ContainerizationError(.invalidArgument, message: "no id supplied for clean")
    }
    guard let controller = vm, let config else {
      throw ContainerizationError(.invalidState, message: "runtime is not booted")
    }

    var failures: [String] = []
    for path in KrunCleanPolicy.targets(for: config) {
      do {
        try await controller.agent.filesystemOperation(
          operation: .trim,
          path: path,
          containerID: config.id
        )
      } catch {
        log.error(
          "failed to clean mount",
          metadata: ["path": "\(path)", "error": "\(error)"]
        )
        failures.append("\(path) (\(error))")
      }
    }

    guard failures.isEmpty else {
      throw ContainerizationError(
        .internalError,
        message: "failed to clean mounts in \(config.id): \(failures.joined(separator: ", "))"
      )
    }
    return message.reply()
  }

  /// Copies the root disk and thaws a running guest even on copy failure.
  ///
  /// - Throws: A request, freeze, copy or thaw error. Copy errors take precedence.
  @Sendable
  public func snapshotDisk(_ message: XPCMessage) async throws -> XPCMessage {
    guard state == .running || state == .booted else {
      throw ContainerizationError(
        .invalidState,
        message: "cannot snapshot disk: container is not running or booted"
      )
    }
    guard let controller = vm else {
      throw ContainerizationError(.invalidState, message: "runtime is not booted")
    }
    guard let imagePath = message.string(key: RuntimeKeys.imagePath.rawValue) else {
      throw ContainerizationError(
        .invalidArgument,
        message: "no image path supplied for snapshotDisk"
      )
    }
    guard let destinationPath = message.string(key: RuntimeKeys.destinationPath.rawValue) else {
      throw ContainerizationError(
        .invalidArgument,
        message: "no destination path supplied for snapshotDisk"
      )
    }

    let shouldFreeze = state == .running
    let filesystemPath = "/"
    if shouldFreeze {
      do {
        try await controller.agent.filesystemOperation(
          operation: .freeze,
          path: filesystemPath,
          containerID: controller.id
        )
      } catch {
        throw ContainerizationError(
          .internalError,
          message: "snapshotDisk: failed to freeze \(filesystemPath): \(error)"
        )
      }
    }

    let copy = Result {
      try FileManager.default.copyItem(atPath: imagePath, toPath: destinationPath)
    }
    if shouldFreeze {
      do {
        try await controller.agent.filesystemOperation(
          operation: .thaw, path: filesystemPath, containerID: controller.id
        )
      } catch {
        if case .success = copy {
          throw ContainerizationError(
            .internalError, message: "snapshotDisk: failed to thaw \(filesystemPath): \(error)"
          )
        }
        log.error("failed to thaw after snapshot copy failure", metadata: ["error": "\(error)"])
      }
    }
    if case .failure(let error) = copy {
      throw ContainerizationError(
        .internalError,
        message: "snapshotDisk: failed to copy \(imagePath) to \(destinationPath): \(error)"
      )
    }
    return message.reply()
  }

  func waitForProcess(_ id: String) async throws -> ExitStatus {
    let result: Result<ExitStatus, Error>
    switch processes[id] {
    case .completed(let exit):
      result = exit
    case .running(_, let wait):
      result = await wait.result
    case .registered, .starting:
      throw ContainerizationError(.invalidState, message: "process \(id) has not started")
    case nil:
      throw ContainerizationError(.notFound, message: "process \(id) does not exist")
    }

    // The API server can deregister this service as soon as its init waiter
    // returns. Both live and late waiters must observe completed VM teardown.
    if id == config?.id { _ = await stopTask?.result }
    return try result.get()
  }

  func recordExit(_ id: String, result: Result<ExitStatus, Error>) {
    processes[id] = .completed(result)
    if id == config?.id { beginStop {} }
  }

  private func cleanupContainer() async {
    defer { state = .stopped }
    let controller = vm
    vm = nil
    portPool = nil
    copyPortPool = nil

    // A pending start may still be waiting for a guest stdio connection.
    for case .starting(let start) in processes.values { start.cancel() }
    for case .starting(let start) in processes.values { _ = await start.result }
    for (id, record) in processes {
      switch record {
      case .registered(_, let handles):
        for handle in handles.compactMap({ $0 }) { try? handle.close() }
        processes[id] = nil
      case .running(_, let wait):
        wait.cancel()
        _ = await wait.result
      case .completed, .starting:
        break
      }
    }
    guard let controller else { return }
    await controller.teardownGuest(deletingInit: true)
    await network?.stopForwarders()
    await controller.shutdownVMM()
    network?.release()
    network = nil
  }

  private static func prepareContainerLog(_ path: URL) throws {
    if !FileManager.default.fileExists(atPath: path.path) {
      guard FileManager.default.createFile(
        atPath: path.path,
        contents: nil,
        attributes: [.posixPermissions: 0o644]
      ) else {
        throw ContainerizationError(
          .internalError,
          message: "failed to create container log at \(path.path)"
        )
      }
    }
    let handle = try FileHandle(forWritingTo: path)
    try handle.truncate(atOffset: 0)
    try handle.close()
  }

  private func ensureBundle() throws -> ContainerResource.Bundle {
    let existing = ContainerResource.Bundle(path: root)
    if (try? existing.configuration) != nil {
      return existing
    }
    let runtimeConfig = try RuntimeConfiguration.readRuntimeConfiguration(from: root)
    return try ContainerResource.Bundle.create(
      path: runtimeConfig.path,
      initialFilesystem: runtimeConfig.initialFilesystem,
      kernel: runtimeConfig.kernel,
      containerConfiguration: runtimeConfig.containerConfiguration,
      containerRootFilesystem: runtimeConfig.containerRootFilesystem,
      options: runtimeConfig.options
    )
  }
}

/// Guest operations used after a process has started.
protocol KrunProcessAgent: Sendable {
  func signalProcess(id: String, containerID: String?, signal: Int32) async throws
  func waitProcess(id: String, containerID: String?, timeoutInSeconds: Int64?) async throws -> ExitStatus
  func resizeProcess(id: String, containerID: String?, columns: UInt32, rows: UInt32) async throws
  func deleteProcess(id: String, containerID: String?) async throws
  func close() async throws
}

extension Vminitd: KrunProcessAgent {}

/// Validates stop options before the service changes lifecycle state.
struct KrunStopRequest: Sendable {
  private let signal: Int32
  private let timeout: Int64

  init(options: ContainerStopOptions, defaultSignal: String?) throws {
    signal = try Signal(options.signal ?? defaultSignal ?? "SIGTERM").rawValue
    timeout = Int64(options.timeoutInSeconds)
  }

  // A stalled transport must not extend the user's grace period indefinitely.
  private static let rpcTimeout: Int64 = 5

  private func deliver(_ signal: Int32, to agent: any KrunProcessAgent, id: String) async throws {
    try Task.checkCancellation()
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask { try await agent.signalProcess(id: id, containerID: id, signal: signal) }
      group.addTask {
        try await Task.sleep(for: .seconds(Self.rpcTimeout))
        throw ContainerizationError(.timeout, message: "signal delivery timed out")
      }
      defer { group.cancelAll() }
      _ = try await group.next()
    }
  }

  func send(to agent: any KrunProcessAgent, id: String, reuseWait: Bool) async throws -> ExitStatus {
    try await deliver(signal, to: agent, id: id)
    try Task.checkCancellation()
    if reuseWait {
      // A successful monitor wait cancels this task, including either sleep.
      try await Task.sleep(for: .seconds(timeout))
    } else {
      do {
        return try await agent.waitProcess(id: id, containerID: id, timeoutInSeconds: timeout)
      } catch let error as ContainerizationError where error.code == .timeout {
        // Only an expired grace period warrants escalation.
      }
    }
    try await deliver(Signal.kill.rawValue, to: agent, id: id)
    try Task.checkCancellation()
    if reuseWait {
      try await Task.sleep(for: .seconds(Self.rpcTimeout))
      throw ContainerizationError(.timeout, message: "init exit after SIGKILL timed out")
    }
    return try await agent.waitProcess(id: id, containerID: id, timeoutInSeconds: Self.rpcTimeout)
  }
}

extension XPCMessage {
  fileprivate func stdioHandles() -> [FileHandle?] {
    [
      fileHandle(key: RuntimeKeys.stdin.rawValue),
      fileHandle(key: RuntimeKeys.stdout.rawValue),
      fileHandle(key: RuntimeKeys.stderr.rawValue),
    ]
  }

  fileprivate func dynamicEnvironment() throws -> [String: String] {
    guard let data = dataNoCopy(key: RuntimeKeys.dynamicEnv.rawValue) else {
      return [:]
    }
    return try JSONDecoder().decode([String: String].self, from: data)
  }

  fileprivate func processConfiguration() throws -> ProcessConfiguration {
    guard let data = dataNoCopy(key: RuntimeKeys.processConfig.rawValue) else {
      throw ContainerizationError(.invalidArgument, message: "missing process configuration")
    }
    return try JSONDecoder().decode(ProcessConfiguration.self, from: data)
  }

  fileprivate func stopOptions() throws -> ContainerStopOptions {
    guard let data = dataNoCopy(key: RuntimeKeys.stopOptions.rawValue) else {
      throw ContainerizationError(.invalidArgument, message: "missing stop options")
    }
    return try JSONDecoder().decode(ContainerStopOptions.self, from: data)
  }
}
