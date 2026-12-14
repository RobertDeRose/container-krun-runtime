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
struct KrunContainerPath: Sendable {
  let rootPath: String
  private let readOnly: Bool
  private let stagedDirectories: Set<String>
  private(set) var execMounts: [ContainerizationOCI.Mount]
  private(set) var initMounts: [ContainerizationOCI.Mount]

  init(
    config: ContainerConfiguration,
    rootPath: String,
    volumeAttachments: [KrunVolumeAttachment],
    virtioFSShares: [KrunVirtioFSShare] = [],
    wrapWithInit: Bool? = nil
  ) throws {
    self.rootPath = rootPath
    readOnly = config.readOnly
    stagedDirectories = Set(volumeAttachments.map(\.stagingPath) + virtioFSShares.map(\.stagingPath))
    execMounts = try Self.mounts(
      for: config, volumeAttachments: volumeAttachments, virtioFSShares: virtioFSShares
    )
    initMounts = execMounts
    if wrapWithInit ?? config.useInit {
      Self.insert(.init(type: "bind", source: "/sbin/vminitd", destination: "/.cz-init", options: ["bind", "ro"]),
                  into: &initMounts)
    }
  }

  /// Generated binds become known after resolving published sockets against the base layout.
  mutating func addSocketMounts(_ mounts: [ContainerizationOCI.Mount]) {
    for mount in mounts {
      Self.insert(mount, into: &execMounts)
      Self.insert(mount, into: &initMounts)
    }
  }

  private static func depth(_ mount: ContainerizationOCI.Mount) -> Int {
    FilePath(mount.destination).components.count
  }

  private static func insert(_ mount: ContainerizationOCI.Mount, into mounts: inout [ContainerizationOCI.Mount]) {
    let level = depth(mount)
    let index = mounts.firstIndex { depth($0) > level } ?? mounts.endIndex
    mounts.insert(mount, at: index)
  }

  /// An exact tmpfs mount is a directory even though the agent cannot stat it.
  func isTmpfsRoot(_ path: URL) -> Bool {
    let target = FilePath(path.path).lexicallyNormalized().string
    return initMounts.last(where: { $0.destination == target })?.type == "tmpfs"
  }

  func resolve(_ path: URL) throws -> KrunResolvedContainerPath {
    let target = FilePath(path.path).lexicallyNormalized()
    // The last covering mount is the one visible to the workload.
    guard let mount = initMounts.last(where: { target.starts(with: FilePath($0.destination)) }) else {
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
  private static func mounts(
    for container: ContainerConfiguration,
    volumeAttachments: [KrunVolumeAttachment],
    virtioFSShares: [KrunVirtioFSShare]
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

    // A parent applied later would hide an already mounted child.
    return mounts.sorted { depth($0) < depth($1) }
  }
}
