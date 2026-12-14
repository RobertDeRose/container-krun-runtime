import ContainerResource
import ContainerizationError
import ContainerizationOCI
import Foundation
import SystemPackage

struct KrunResolvedContainerPath: Sendable {
  let root: String
  let path: String
  let readOnly: Bool

  var url: URL {
    guard path != "/" else { return URL(filePath: root) }
    return URL(filePath: root).appending(path: String(path.dropFirst()))
  }
}

/// Translates workload paths to directories accessible from vminitd's namespace.
struct KrunContainerPath {
  private let rootPath: String
  private let readOnly: Bool
  private let ordered: [ContainerizationOCI.Mount]
  private let stagedDirectories: Set<String>

  init(controller: KrunVMController) throws {
    try self.init(
      config: controller.config, rootPath: controller.rootPath,
      volumeAttachments: controller.volumeAttachments, virtioFSShares: controller.virtioFSShares,
      socketMounts: controller.socketMounts
    )
  }

  init(
    config: ContainerConfiguration,
    rootPath: String,
    volumeAttachments: [KrunVolumeAttachment],
    virtioFSShares: [KrunVirtioFSShare] = [],
    socketMounts: [ContainerizationOCI.Mount] = []
  ) throws {
    self.rootPath = rootPath
    readOnly = config.readOnly
    ordered = try Self.mounts(
      for: config, volumeAttachments: volumeAttachments, virtioFSShares: virtioFSShares,
      socketMounts: socketMounts, wrapWithInit: config.useInit
    )
    stagedDirectories = Set(volumeAttachments.map(\.stagingPath) + virtioFSShares.map(\.stagingPath))
  }

  /// An exact tmpfs mount is a directory even though the agent cannot stat it.
  func isTmpfsRoot(_ path: URL) -> Bool {
    let target = FilePath(path.path).lexicallyNormalized().string
    return ordered.last(where: { $0.destination == target })?.type == "tmpfs"
  }

  func resolve(_ path: URL) throws -> KrunResolvedContainerPath {
    let target = FilePath(path.path).lexicallyNormalized()
    // The last covering mount is the one visible to the workload.
    guard let mount = ordered.last(where: { target.starts(with: FilePath($0.destination)) }) else {
      return .init(root: rootPath, path: target.string, readOnly: readOnly)
    }
    // Generated init and socket binds cover the image but are not directory roots.
    guard stagedDirectories.contains(mount.source) else {
      throw KrunFeatureGate.unsupported("guest file access under \(mount.destination)")
    }

    let suffix = target.components.dropFirst(FilePath(mount.destination).components.count)
    return .init(
      root: mount.source, path: "/" + suffix.map(\.string).joined(separator: "/"),
      readOnly: mount.options.contains("ro")
    )
  }

  /// Builds OCI mounts in application order for both the spec and path resolution.
  static func mounts(
    for container: ContainerConfiguration,
    volumeAttachments: [KrunVolumeAttachment],
    virtioFSShares: [KrunVirtioFSShare],
    socketMounts: [ContainerizationOCI.Mount] = [],
    wrapWithInit: Bool = false
  ) throws -> [ContainerizationOCI.Mount] {
    let safe = ["nosuid", "noexec", "nodev"]
    var mounts: [ContainerizationOCI.Mount] = [
      .init(type: "proc", source: "proc", destination: "/proc"),
      .init(
        type: "devtmpfs", source: "none", destination: "/dev", options: ["nosuid", "mode=755"]),
      .init(
        type: "devpts",
        source: "devpts",
        destination: "/dev/pts",
        options: ["nosuid", "noexec", "newinstance", "gid=5", "mode=0620", "ptmxmode=0666"]
      ),
      .init(type: "sysfs", source: "sysfs", destination: "/sys", options: safe),
      .init(type: "mqueue", source: "mqueue", destination: "/dev/mqueue", options: safe),
      .init(
        type: "tmpfs",
        source: "tmpfs",
        destination: "/dev/shm",
        options: safe + ["mode=1777", "size=\(container.shmSize ?? 64 * 1024 * 1024)"]
      ),
      .init(type: "cgroup2", source: "none", destination: "/sys/fs/cgroup", options: safe),
    ]
    let byName = Dictionary(uniqueKeysWithValues: volumeAttachments.map { ($0.name, $0) })
    var shares = virtioFSShares.makeIterator()
    var destinations = Set<String>()
    for filesystem in container.mounts {
      let destination = FilePath(filesystem.destination).lexicallyNormalized()
      guard destination.isAbsolute, destinations.insert(destination.string).inserted else {
        throw ContainerizationError(
          .invalidArgument, message: "invalid or duplicate mount destination: \(destination)"
        )
      }
      switch filesystem.type {
      case .tmpfs:
        mounts.append(
          .init(
            type: "tmpfs",
            source: "tmpfs",
            destination: destination.string,
            options: filesystem.options
          )
        )
      case .volume(let name, _, _, _):
        guard let attachment = byName[name] else {
          throw ContainerizationError(
            .internalError,
            message: "missing prepared volume attachment for \(name)"
          )
        }
        mounts.append(
          .init(
            type: "none",
            source: attachment.stagingPath,
            destination: destination.string,
            options: ["bind"] + filesystem.options
          )
        )
      case .virtiofs:
        guard var mount = shares.next()?.ociMount else {
          throw ContainerizationError(.internalError, message: "missing prepared host share")
        }
        mount.destination = destination.string
        mounts.append(mount)
      case .block:
        throw KrunFeatureGate.unsupported("direct block-device mounts")
      }
    }

    mounts.append(contentsOf: socketMounts)
    if wrapWithInit {
      mounts.append(
        .init(type: "bind", source: "/sbin/vminitd", destination: "/.cz-init", options: ["bind", "ro"])
      )
    }
    // A parent applied later would hide an already mounted child.
    return mounts.sorted {
      FilePath($0.destination).components.count < FilePath($1.destination).components.count
    }
  }
}
