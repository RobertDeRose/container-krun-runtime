import ContainerAPIClient
import ContainerNetworkClient
import ContainerResource
import ContainerRuntimeClient
import ContainerXPC
import Containerization
import ContainerizationError
import Foundation
import KrunVMMProtocol
import Logging
import NIOCore
import SocketForwarder

/// Keeps network allocations alive for the VM and owns its host port bindings.
struct KrunNetworkResources: Sendable {
  private let log: Logger
  private let sessions: [XPCClientSession]
  let attachments: [Attachment]
  let configs: [KrunNetworkConfig]
  private var forwarders: [SocketForwarderResult] = []

  mutating func startForwarders(
    publishedPorts: [PublishPort],
    eventLoopGroup: any EventLoopGroup
  ) async throws {
    guard !publishedPorts.isEmpty else { return }
    let privacyProbeCount = KrunLocalNetworkPrivacy.trigger()
    log.info(
      "local network privacy trigger attempted",
      metadata: ["probe_count": "\(privacyProbeCount)"]
    )
    guard let attachment = attachments.first else {
      throw ContainerizationError(
        .invalidArgument,
        message: "published ports require a network attachment"
      )
    }
    guard !publishedPorts.hasOverlaps() else {
      throw ContainerizationError(
        .invalidArgument,
        message: "host ports for different publish port specs may not overlap"
      )
    }

    var forwarders: [SocketForwarderResult] = []
    do {
      for publishedPort in publishedPorts {
        for offset in 0..<publishedPort.count {
          let hostPort = publishedPort.hostPort + offset
          let proxyAddress = try SocketAddress(
            ipAddress: publishedPort.hostAddress.description,
            port: Int(hostPort)
          )
          let containerIPAddress: String
          switch publishedPort.hostAddress {
          case .v4(_):
            containerIPAddress = attachment.ipv4Address.address.description
          case .v6(_):
            guard let ipv6Address = attachment.ipv6Address else {
              throw ContainerizationError(
                .invalidState,
                message: "cannot configure IPv6 port forwarding for container with unknown IPv6 address"
              )
            }
            containerIPAddress = ipv6Address.address.description
          }
          let serverAddress = try SocketAddress(
            ipAddress: containerIPAddress,
            port: Int(publishedPort.containerPort + offset)
          )
          log.info(
            "creating port forwarder",
            metadata: [
              "protocol": "\(publishedPort.proto.rawValue)",
              "proxy": "\(proxyAddress)",
              "server": "\(serverAddress)",
            ]
          )

          let forwarder: any SocketForwarder
          switch publishedPort.proto {
          case .tcp:
            forwarder = try TCPForwarder(
              proxyAddress: proxyAddress,
              serverAddress: serverAddress,
              eventLoopGroup: eventLoopGroup,
              log: log
            )
          case .udp:
            forwarder = try UDPForwarder(
              proxyAddress: proxyAddress,
              serverAddress: serverAddress,
              eventLoopGroup: eventLoopGroup,
              log: log
            )
          }

          let result = try await Self.bind(forwarder, port: hostPort, after: forwarders.last)
          forwarders.append(result)
        }
      }
      self.forwarders = forwarders
    } catch {
      await closeSocketForwarders(forwarders)
      throw error
    }
  }

  /// Reports the failed bind and the last listener confirmed by the kernel.
  static func bind(
    _ forwarder: any SocketForwarder, port: UInt16, after previous: SocketForwarderResult?
  ) async throws -> SocketForwarderResult {
    do {
      return try await forwarder.run().get()
    } catch let error as IOError where error.errnoCode == EADDRINUSE {
      var message = "address already in use on host port \(port)"
      if let bound = previous?.proxyAddress?.port {
        message += " after binding host port \(bound)"
      }
      throw ContainerizationError(.internalError, message: message, cause: error)
    } catch let error as IOError where error.errnoCode == EACCES && port < 1024 {
      throw ContainerizationError(
        .invalidArgument,
        message: "permission denied while binding host port \(port); ports below 1024 require root privileges"
      )
    }
  }

  func stopForwarders() async {
    await closeSocketForwarders(forwarders)
  }

  func release() {
    for session in sessions { session.close() }
  }

  private func closeSocketForwarders(_ forwarders: [SocketForwarderResult]) async {
    for forwarder in forwarders {
      forwarder.close()
    }
    for forwarder in forwarders {
      try? await forwarder.wait()
    }
  }

  static func allocate(
    log: Logger,
    config: ContainerConfiguration,
    networkInfos: [NetworkBootstrapInfo],
    startedAt: ContinuousClock.Instant
  ) async throws -> KrunNetworkResources {
    guard config.networks.count == networkInfos.count else {
      throw ContainerizationError(
        .invalidArgument,
        message: "network configuration and bootstrap info counts do not match"
      )
    }
    guard !networkInfos.isEmpty else {
      return KrunNetworkResources(log: log, sessions: [], attachments: [], configs: [])
    }

    let resourceClient = ContainerAPIClient.NetworkClient()
    var sessions: [XPCClientSession] = []
    var attachments: [Attachment] = []
    var configs: [KrunNetworkConfig] = []
    do {
      for (index, info) in networkInfos.enumerated() {
        let attachmentConfig = config.networks[index]
        let network = try await resolveNetwork(
          log: log,
          requestedName: attachmentConfig.network,
          resourceClient: resourceClient
        )
        if attachmentConfig.network != ContainerAPIClient.NetworkClient.defaultNetworkName {
          guard info.plugin == network.configuration.plugin else {
            throw ContainerizationError(
              .invalidState,
              message:
                "network plugin changed during container bootstrap for \(attachmentConfig.network): "
                + "expected \(info.plugin), found \(network.configuration.plugin)"
            )
          }
        }
        let client = ContainerNetworkClient.NetworkClient(
          id: network.id,
          plugin: network.configuration.plugin
        )
        let session = client.connect()
        sessions.append(session)
        KrunLifecycleTrace.mark(
          log,
          startedAt: startedAt,
          event: "network allocation start",
          metadata: [
            "network": "\(network.id)",
            "requested_network": "\(attachmentConfig.network)",
            "network_index": "\(index)",
          ]
        )
        var (attachment, _) = try await client.allocate(
          hostname: attachmentConfig.options.hostname,
          macAddress: attachmentConfig.options.macAddress,
          on: session
        )
        KrunLifecycleTrace.mark(
          log,
          startedAt: startedAt,
          event: "network allocation complete",
          metadata: [
            "ipv4": "\(attachment.ipv4Address)",
            "network": "\(attachment.network)",
            "network_index": "\(index)",
            "variant": "\(attachment.variant ?? "unknown")",
          ]
        )
        if let mtu = attachmentConfig.options.mtu {
          attachment = Attachment(
            network: attachment.network,
            hostname: attachment.hostname,
            ipv4Address: attachment.ipv4Address,
            ipv4Gateway: attachment.ipv4Gateway,
            ipv6Address: attachment.ipv6Address,
            macAddress: attachment.macAddress,
            mtu: mtu,
            variant: attachment.variant
          )
        }
        configs.append(try KrunVMNetBackend.configuration(for: attachment))
        attachments.append(attachment)
      }
      return KrunNetworkResources(
        log: log,
        sessions: sessions,
        attachments: attachments,
        configs: configs
      )
    } catch {
      for session in sessions { session.close() }
      throw error
    }
  }

  private static func resolveNetwork(
    log: Logger,
    requestedName: String,
    resourceClient: ContainerAPIClient.NetworkClient
  ) async throws -> NetworkResource {
    if requestedName == ContainerAPIClient.NetworkClient.defaultNetworkName {
      let builtin = try await resourceClient.get(id: requestedName)
      do {
        try KrunNetworkPolicy.validateCompatible(builtin)
        return builtin
      } catch let error as ContainerizationError where error.code == .unsupported {
        guard #available(macOS 26, *) else {
          throw error
        }
        return try await ensureManagedDefaultNetwork(
          log: log, list: resourceClient.list, create: resourceClient.create(configuration:)
        )
      }
    }

    let network = try await resourceClient.get(id: requestedName)
    try KrunNetworkPolicy.validateCompatible(network)
    return network
  }

  static func ensureManagedDefaultNetwork(
    log: Logger,
    list: () async throws -> [NetworkResource],
    create: (NetworkConfiguration) async throws -> NetworkResource
  ) async throws -> NetworkResource {
    let maxAttempts = 3
    for attempt in 0...maxAttempts {
      let networks = try await list()
      if let existing = networks.first(where: {
        $0.id == KrunNetworkPolicy.managedDefaultNetworkName
      }) {
        try KrunNetworkPolicy.validateCompatible(existing)
        return existing
      }

      // The final conflict may mean another bootstrap created krun.
      guard attempt < maxAttempts else { break }
      let configuration = try KrunNetworkPolicy.managedDefaultConfiguration(existing: networks)
      do {
        let network = try await create(configuration)
        try KrunNetworkPolicy.validateCompatible(network)
        log.info(
          "created managed default network",
          metadata: [
            "network": "\(network.id)",
            "subnet": "\(network.status.ipv4Subnet)",
          ]
        )
        return network
      } catch let error as ContainerizationError where error.code == .exists {
        continue
      }
    }

    throw ContainerizationError(
      .exists,
      message:
        "container-krun-runtime could not create its managed default network after concurrent network changes"
    )
  }
}
