import Foundation
import KrunVMMProtocol

/// Plans a private socket directory and fixed vsock mappings for one VM.
public struct KrunSocketLayout: Sendable {
  /// A single mapping available for allocation before or after guest boot.
  public struct IOEntry: Sendable, Hashable {
    /// The vsock port configured in libkrun.
    public let port: UInt32
    /// The corresponding host listener path.
    public let path: String
  }

  /// The unique short path reserved for this VM's sockets.
  public let directory: URL
  /// The vminitd endpoint used for guest RPCs.
  public let controlPath: String
  /// Mappings shared by init and exec stdio.
  public let ioEntries: [IOEntry]
  /// Mappings reserved exclusively for file transfers.
  public let copyEntries: [IOEntry]
  /// Published sockets and SSH agent mappings in request order.
  public let relayMappings: [KrunVsockMapping]

  /// Derives short paths without creating any files or directories.
  ///
  /// - Parameters:
  ///   - id: A container identifier whose prefix identifies this directory.
  ///   - relayMappings: Additional socket mappings to install at boot.
  public init(id: String, relayMappings: [KrunVsockMapping] = []) {
    let safeID = String(id.prefix(12)).replacingOccurrences(of: "/", with: "_")
    let directory = URL(
      fileURLWithPath: "/tmp/ckr-\(safeID)-\(UUID().uuidString.prefix(8))", isDirectory: true)
    self.directory = directory
    self.controlPath = directory.appendingPathComponent("vminit").path
    self.ioEntries = (0..<KrunDefaults.ioPortCount).map { index in
      IOEntry(
        port: KrunDefaults.firstIOPort + UInt32(index),
        path: directory.appendingPathComponent(String(format: "p%02d", index)).path
      )
    }
    self.copyEntries = (0..<KrunDefaults.copyPortCount).map { index in
      IOEntry(
        port: KrunDefaults.firstCopyPort + UInt32(index),
        path: directory.appendingPathComponent(String(format: "c%02d", index)).path
      )
    }
    self.relayMappings = relayMappings
  }

  var helperControlPath: String { directory.appendingPathComponent("vmm").path }

  /// Transfers the private socket directory to the caller only after launch.
  func launchHelper(_ launch: () throws -> KrunHelperJob) throws -> (FileHandle, KrunHelperJob) {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
    )
    do {
      let listener = try KrunVMMControlChannel.listen(path: helperControlPath)
      do {
        return (listener, try launch())
      } catch {
        try? listener.close()
        throw error
      }
    } catch {
      try? FileManager.default.removeItem(at: directory)
      throw error
    }
  }

  /// All mappings to register before entering the VMM.
  public var mappings: [KrunVsockMapping] {
    [KrunVsockMapping(port: KrunDefaults.controlPort, path: controlPath, listen: true)]
      + ioEntries.map { KrunVsockMapping(port: $0.port, path: $0.path, listen: false) }
      + copyEntries.map { KrunVsockMapping(port: $0.port, path: $0.path, listen: false) }
      + relayMappings
  }
}
