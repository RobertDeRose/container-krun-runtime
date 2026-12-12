import Foundation

/// Disk flush policies encoded with libkrun's ABI values.
public enum KrunDiskSyncMode: UInt32, Codable, Sendable, Equatable {
  case none = 0
  case relaxed = 1
  case full = 2
}

/// A block device attached after the boot disks.
public struct KrunDiskConfig: Codable, Sendable, Equatable {
  /// The VM-local device identifier.
  public let blockID: String
  /// The host path of the disk image.
  public let path: String
  /// Whether to prohibit writes at the device level.
  public let readOnly: Bool
  /// Whether the device should bypass the host file cache.
  public let directIO: Bool
  /// The flush policy applied to guest sync requests.
  public let syncMode: KrunDiskSyncMode

  /// Describes a disk without opening its backing image.
  public init(
    blockID: String,
    path: String,
    readOnly: Bool,
    directIO: Bool = false,
    syncMode: KrunDiskSyncMode = .relaxed
  ) {
    self.blockID = blockID
    self.path = path
    self.readOnly = readOnly
    self.directIO = directIO
    self.syncMode = syncMode
  }
}

/// Filesystem behavior selected by the libkrun virtio-fs ABI.
public enum KrunVirtioFSSemantics: UInt32, Codable, Sendable, Equatable {
  case linuxComplete = 0
  case linuxSimplified = 1
}

/// A host directory exported as a guest virtio-fs device.
public struct KrunVirtioFSConfig: Codable, Sendable, Equatable {
  /// The device name used as the guest mount source.
  public let tag: String
  /// The resolved host directory.
  public let path: String
  /// Whether the export denies guest writes.
  public let readOnly: Bool
  /// The shared memory size passed to libkrun in bytes.
  public let shmSize: UInt64
  /// The Linux filesystem behavior requested for the export.
  public let semantics: KrunVirtioFSSemantics

  /// Describes a share using simplified Linux semantics by default.
  public init(
    tag: String,
    path: String,
    readOnly: Bool,
    shmSize: UInt64 = 0,
    semantics: KrunVirtioFSSemantics = .linuxSimplified
  ) {
    self.tag = tag
    self.path = path
    self.readOnly = readOnly
    self.shmSize = shmSize
    self.semantics = semantics
  }
}

/// A vsock port paired with a host Unix socket before boot.
public struct KrunVsockMapping: Codable, Sendable, Equatable {
  /// The guest-facing vsock port.
  public let port: UInt32
  /// The corresponding Unix socket on the host.
  public let path: String
  /// True when libkrun listens for host connections, false when it connects out.
  public let listen: Bool

  /// Defines a mapping without opening the socket.
  public init(port: UInt32, path: String, listen: Bool) {
    self.port = port
    self.path = path
    self.listen = listen
  }
}

/// Feature masks shared by the runtime and native helper.
public enum KrunNetworkFeatures {
  /// Bidirectional checksums and TCP segmentation for IPv4 and IPv6.
  public static let nativeVMNetTCPOffload: UInt32 =
    (1 << 0) | (1 << 1) | (1 << 7) | (1 << 8) | (1 << 11) | (1 << 12)
}

/// Native vmnet parameters for one Apple network allocation.
public struct KrunNetworkConfig: Codable, Sendable, Equatable {
  /// The gateway in dotted-decimal notation.
  public let ipv4Gateway: String
  /// The subnet mask in dotted-decimal notation.
  public let ipv4Mask: String
  /// The six octets of the assigned unicast address in wire order.
  public let macAddress: [UInt8]
  /// Zero or the complete native TCP offload mask.
  public let features: UInt32
  /// Reserved native interface flags, currently zero.
  public let flags: UInt32

  /// Describes an interface without creating it or allocating an address.
  public init(
    ipv4Gateway: String,
    ipv4Mask: String,
    macAddress: [UInt8],
    features: UInt32 = 0,
    flags: UInt32 = 0
  ) {
    self.ipv4Gateway = ipv4Gateway
    self.ipv4Mask = ipv4Mask
    self.macAddress = macAddress
    self.features = features
    self.flags = flags
  }
}

/// The JSON boot contract between the runtime and a single VMM helper.
public struct KrunVMMConfig: Codable, Sendable, Equatable {
  /// Absolute path to the selected host library.
  public let libkrun: String
  /// Host path to the Apple-provided guest kernel.
  public let kernel: String
  /// Host image for the guest's first disk, containing vminitd.
  public let initDisk: String
  /// Host image for the container root filesystem on the second disk.
  public let rootDisk: String
  /// Kernel arguments followed by any init arguments.
  public let commandLine: String
  /// Host file for guest console output.
  public let bootLog: String
  /// Virtual CPU count including configured overhead.
  public let cpus: UInt8
  /// Guest memory including runtime overhead, rounded up to MiB.
  public let memoryMiB: UInt32
  /// All fixed control, stdio, copy and relay mappings.
  public let vsockMappings: [KrunVsockMapping]
  /// Native interfaces in guest enumeration order.
  public let networks: [KrunNetworkConfig]
  /// Additional block devices in staging order.
  public let disks: [KrunDiskConfig]
  /// Host directory exports in staging order.
  public let virtioFS: [KrunVirtioFSConfig]
  /// The launchd control socket, or nil for an inherited channel on stdin.
  public let controlSocketPath: String?

  /// Captures the boot inputs in device order without acquiring host resources.
  public init(
    libkrun: String,
    kernel: String,
    initDisk: String,
    rootDisk: String,
    commandLine: String,
    bootLog: String,
    cpus: UInt8,
    memoryMiB: UInt32,
    vsockMappings: [KrunVsockMapping],
    networks: [KrunNetworkConfig] = [],
    disks: [KrunDiskConfig] = [],
    virtioFS: [KrunVirtioFSConfig] = [],
    controlSocketPath: String? = nil
  ) {
    self.libkrun = libkrun
    self.kernel = kernel
    self.initDisk = initDisk
    self.rootDisk = rootDisk
    self.commandLine = commandLine
    self.bootLog = bootLog
    self.cpus = cpus
    self.memoryMiB = memoryMiB
    self.vsockMappings = vsockMappings
    self.networks = networks
    self.disks = disks
    self.virtioFS = virtioFS
    self.controlSocketPath = controlSocketPath
  }
}

/// Shared installation paths, guest resource limits and port assignments.
public enum KrunDefaults {
  /// Fixed root-owned directory used for native networking.
  public static let nativeInstallDirectory =
    "/Library/PrivilegedHelperTools/com.github.robertderose.container-krun-runtime"
  /// Protected executable invoked for networked VMs.
  public static let nativeHelperPath = nativeInstallDirectory + "/bin/container-krun-vmm-helper"
  /// Protected library loaded during native vmnet setup.
  public static let nativeLibkrunPath = nativeInstallDirectory + "/lib/libkrun.dylib"

  /// Guest vminitd RPC port.
  public static let controlPort: UInt32 = 1024
  /// Start of the predeclared stdio range.
  public static let firstIOPort: UInt32 = 0x1000_0000
  /// Number of simultaneous stdio streams per VM.
  public static let ioPortCount = 96
  /// Start of the dedicated transfer range.
  public static let firstCopyPort: UInt32 = firstIOPort + UInt32(ioPortCount)
  /// Number of simultaneous copy channels per VM.
  public static let copyPortCount = 8
  /// First mapping for published sockets and SSH forwarding.
  public static let firstRelayPort: UInt32 = firstCopyPort + UInt32(copyPortCount)
  /// Additional guest memory reserved beyond the container limit.
  public static let memoryOverheadBytes: UInt64 = 128 * 1024 * 1024
  /// Maximum unique volumes after the two boot disks.
  public static let maxVolumeCount = 24

  static func bundledLibkrunPath(executableURL: URL) -> String {
    executableURL
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("lib", isDirectory: true)
      .appendingPathComponent("libkrun.dylib")
      .path
  }

  /// Library override or bundled library for a VM without native networking.
  public static var libkrunPath: String {
    if let configured = ProcessInfo.processInfo.environment["LIBKRUN_DYLIB"], !configured.isEmpty {
      return configured
    }
    let executableURL = Bundle.main.executableURL
      ?? URL(fileURLWithPath: CommandLine.arguments[0])
    return bundledLibkrunPath(executableURL: executableURL)
  }
}
