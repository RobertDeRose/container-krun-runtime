import Foundation
import KrunVMMIPC

/// A runtime command handled by the VMM's control loop.
public enum KrunVMMControlRequest: Sendable, Equatable {
  case dial(port: UInt32)
}

/// A control protocol violation or an unmapped operation failure.
public enum KrunVMMControlError: Error, CustomStringConvertible, Sendable {
  case unknownOpcode(UInt32)
  case invalidStatus(Int32)
  case operationFailed(Int32)

  /// The rejected opcode, response status or operation result.
  public var description: String {
    switch self {
    case .unknownOpcode(let opcode):
      return "unknown VMM control opcode \(opcode)"
    case .invalidStatus(let status):
      return "invalid VMM control response status \(status)"
    case .operationFailed(let result):
      return "VMM control operation failed with result \(result)"
    }
  }
}

/// Exchanges fixed-size commands and connected descriptors over Unix sockets.
public enum KrunVMMControlChannel {
  private static let dialOpcode: UInt32 = 1

  /// Creates connected control endpoints for an inherited channel.
  ///
  /// - Returns: Two handles owned by the caller.
  /// - Throws: A system error if the pair cannot be created.
  public static func makeSocketPair() throws -> (runtime: FileHandle, helper: FileHandle) {
    var descriptors: [Int32] = [-1, -1]
    let result = descriptors.withUnsafeMutableBufferPointer { buffer in
      krun_vmm_ipc_socketpair(buffer.baseAddress)
    }
    try check(result)
    return (
      FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true),
      FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
    )
  }

  /// Opens a named control socket for a launchd helper.
  ///
  /// - Parameter path: A Unix socket path in the VM's private directory.
  /// - Returns: A listener the caller must close and unlink.
  /// - Throws: A system error if binding or listening fails.
  public static func listen(path: String) throws -> FileHandle {
    var fd: Int32 = -1
    try check(krun_vmm_ipc_listen(path, &fd))
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  /// Accepts a helper connection and verifies the peer identity.
  ///
  /// - Parameters:
  ///   - listener: The borrowed control listener.
  ///   - timeoutMilliseconds: Maximum polling interval in milliseconds.
  ///   - peerUID: The required user ID after the helper drops privileges.
  /// - Returns: An owned connection, or nil on timeout.
  /// - Throws: A system error if accepting or checking the peer fails.
  public static func accept(
    from listener: FileHandle, timeoutMilliseconds: Int32, peerUID: uid_t
  ) throws -> FileHandle? {
    var fd: Int32 = -1
    let result = krun_vmm_ipc_accept(listener.fileDescriptor, timeoutMilliseconds, peerUID, &fd)
    if result == -ETIMEDOUT {
      return nil
    }
    try check(result)
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
  }

  /// Connects the helper to the runtime's named control socket.
  ///
  /// - Returns: A descriptor the caller must close.
  /// - Throws: A system error if the connection fails.
  public static func connect(path: String) throws -> Int32 {
    var fd: Int32 = -1
    try check(krun_vmm_ipc_connect(path, &fd))
    return fd
  }

  /// Requests a connection to a guest vsock port over a borrowed control socket.
  ///
  /// - Throws: A system error if the request cannot be sent.
  public static func sendDialRequest(to fd: Int32, port: UInt32) throws {
    try check(krun_vmm_ipc_send_request(fd, dialOpcode, port))
  }

  /// Reads one command from a borrowed control socket.
  ///
  /// - Returns: The decoded request, or nil for EOF between frames.
  /// - Throws: An error for an unknown opcode or a failed or incomplete read.
  public static func receiveRequest(from fd: Int32) throws -> KrunVMMControlRequest? {
    var opcode: UInt32 = 0
    var port: UInt32 = 0
    let result = krun_vmm_ipc_recv_request(fd, &opcode, &port)
    if result == 0 {
      return nil
    }
    try check(result < 0 ? result : 0)
    guard opcode == dialOpcode else {
      throw KrunVMMControlError.unknownOpcode(opcode)
    }
    return .dial(port: port)
  }

  /// Reports a dial result and passes a descriptor on success.
  ///
  /// - Parameters:
  ///   - fd: The borrowed control socket.
  ///   - result: Zero for success or a negative error code.
  ///   - connectedFD: The sender's descriptor, still owned by the sender.
  /// - Throws: An error if the status is invalid or sending fails.
  public static func sendDialResponse(
    to fd: Int32,
    result: Int32,
    connectedFD: Int32?
  ) throws {
    guard result <= 0 else {
      throw KrunVMMControlError.invalidStatus(result)
    }
    try check(krun_vmm_ipc_send_response(fd, result, connectedFD ?? -1))
  }

  /// Receives the result of the outstanding dial request.
  ///
  /// - Returns: A connected handle that the receiver must close.
  /// - Throws: A transport, protocol or guest connection error.
  public static func receiveDialResponse(from fd: Int32) throws -> FileHandle {
    var status: Int32 = 0
    var connectedFD: Int32 = -1
    try check(krun_vmm_ipc_recv_response(fd, &status, &connectedFD))
    guard status <= 0 else {
      if connectedFD >= 0 {
        try? FileHandle(fileDescriptor: connectedFD, closeOnDealloc: true).close()
      }
      throw KrunVMMControlError.invalidStatus(status)
    }
    if status < 0 {
      if let code = POSIXErrorCode(rawValue: -status) {
        throw POSIXError(code)
      }
      throw KrunVMMControlError.operationFailed(status)
    }
    return FileHandle(fileDescriptor: connectedFD, closeOnDealloc: true)
  }

  private static func check(_ result: Int32) throws {
    guard result < 0 else { return }
    if let code = POSIXErrorCode(rawValue: -result) {
      throw POSIXError(code)
    }
    throw KrunVMMControlError.operationFailed(result)
  }
}
