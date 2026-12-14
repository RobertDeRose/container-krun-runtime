import ContainerizationError
import NIOCore
import NIOPosix
import SocketForwarder
import Testing

@testable import KrunRuntimeCore

@Test func portCollisionIdentifiesOnlySuccessfulPriorBinds() async throws {
  let loopback = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
  func listener(_ address: SocketAddress) throws -> TCPForwarder {
    try TCPForwarder(
      proxyAddress: address, serverAddress: loopback, eventLoopGroup: MultiThreadedEventLoopGroup.singleton
    )
  }
  let reserved = try await listener(loopback).run().get()
  defer { reserved.close() }
  let occupied = try #require(reserved.proxyAddress)
  let port = try #require(occupied.port)
  let first = try await KrunNetworkResources.bind(listener(loopback), port: 0, after: nil)
  defer { first.close() }
  let firstPort = try #require(first.proxyAddress?.port)

  for previous: SocketForwarderResult? in [nil, first] {
    do {
      _ = try await KrunNetworkResources.bind(listener(occupied), port: UInt16(port), after: previous)
      Issue.record("binding a reserved port unexpectedly succeeded")
    } catch let error as ContainerizationError {
      let context = previous == nil ? "" : " after binding host port \(firstPort)"
      #expect(error.message == "address already in use on host port \(port)\(context)")
    }
  }
}
