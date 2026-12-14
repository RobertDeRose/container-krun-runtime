import ContainerResource
import ContainerizationOCI
import Foundation
import Testing

@testable import KrunRuntimeCore

private func virtioFSTestContainer(id: String) -> ContainerConfiguration {
  let image = ImageDescription(
    reference: "example.invalid/test:latest",
    descriptor: Descriptor(
      mediaType: "application/vnd.oci.image.manifest.v1+json",
      digest: "sha256:" + String(repeating: "a", count: 64),
      size: 0
    )
  )
  let process = ProcessConfiguration(
    executable: "/bin/sh",
    arguments: ["-c", "true"],
    environment: []
  )
  return ContainerConfiguration(id: id, image: image, process: process)
}

@Test func virtioFSLayoutMapsReadWriteAndReadOnlyShares() throws {
  let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let readWrite = base.appendingPathComponent("rw")
  let readOnly = base.appendingPathComponent("ro")
  try FileManager.default.createDirectory(at: readWrite, withIntermediateDirectories: true)
  try FileManager.default.createDirectory(at: readOnly, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: base) }

  var container = virtioFSTestContainer(id: "virtiofs-layout")
  container.mounts = [
    .virtiofs(source: readWrite.path, destination: "/mnt/rw", options: []),
    .virtiofs(source: readOnly.path, destination: "/mnt/ro", options: ["ro"]),
  ]

  try KrunFeatureGate.validate(container)
  let shares = try KrunVirtioFSLayout.shares(for: container)

  #expect(shares.count == 2)
  #expect(shares[0].tag == "krunfs0")
  #expect(shares[0].hostPath == readWrite.resolvingSymlinksInPath().path)
  #expect(shares[0].stagingPath == "/run/container/virtiofs-layout/virtiofs/0")
  #expect(shares[0].destination == "/mnt/rw")
  #expect(!shares[0].readOnly)
  #expect(shares[0].vmmConfig.semantics == .linuxSimplified)
  #expect(shares[0].guestMount.type == "virtiofs")
  #expect(shares[0].guestMount.source == "krunfs0")
  #expect(shares[0].guestMount.options.isEmpty)
  #expect(shares[0].ociMount.type == "bind")
  #expect(shares[0].ociMount.options == ["bind"])

  #expect(shares[1].tag == "krunfs1")
  #expect(shares[1].readOnly)
  #expect(shares[1].vmmConfig.readOnly)
  #expect(shares[1].guestMount.options == ["ro"])
  #expect(shares[1].ociMount.options == ["bind", "ro"])
}

@Test func specBuilderBindMountsVirtioFSStagingPaths() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }

  var container = virtioFSTestContainer(id: "virtiofs-spec")
  container.mounts = [
    .virtiofs(source: directory.path, destination: "/workspace", options: ["ro"])
  ]
  let shares = try KrunVirtioFSLayout.shares(for: container)
  let spec = try KrunSpecBuilder.make(
    container: container,
    process: container.initProcess,
    paths: KrunContainerPath(config: container, rootPath: "/root", volumeAttachments: [], virtioFSShares: shares),
    wrapWithInit: false
  )

  let mount = spec.mounts.first { $0.destination == "/workspace" }
  #expect(mount?.type == "bind")
  #expect(mount?.source == "/run/container/virtiofs-spec/virtiofs/0")
  #expect(mount?.options == ["bind", "ro"])
}

@Test func containerPathUsesVirtioFSStagingRoot() throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }

  var container = virtioFSTestContainer(id: "virtiofs-path")
  container.mounts = [
    .virtiofs(source: directory.path, destination: "/workspace", options: ["ro"])
  ]
  let shares = try KrunVirtioFSLayout.shares(for: container)

  let resolved = try KrunContainerPath(
    config: container,
    rootPath: "/run/container/virtiofs-path/rootfs",
    volumeAttachments: [],
    virtioFSShares: shares
  ).resolve(URL(filePath: "/workspace/subdir/file.txt"))

  #expect(resolved.root == "/run/container/virtiofs-path/virtiofs/0")
  #expect(resolved.path == "/subdir/file.txt")
  #expect(resolved.readOnly)
}

@Test func virtioFSLayoutRejectsMissingHostDirectory() {
  var container = virtioFSTestContainer(id: "virtiofs-missing")
  let missing = FileManager.default.temporaryDirectory
    .appendingPathComponent(UUID().uuidString)
    .path
  container.mounts = [
    .virtiofs(source: missing, destination: "/workspace", options: [])
  ]

  #expect(throws: (any Error).self) {
    _ = try KrunVirtioFSLayout.shares(for: container)
  }
}
@Test func generatedBindsDoNotExposeUnderlyingImageFiles() throws {
  var config = virtioFSTestContainer(id: "generated-binds")
  config.ssh = true
  let initFile = URL(filePath: "/.cz-init")
  let socket = URL(filePath: KrunUnixSocketRelays.sshGuestPath)
  let image = try KrunContainerPath(config: config, rootPath: "/root", volumeAttachments: [])
  #expect(try image.resolve(initFile).root == "/root")
  #expect(try image.resolve(socket).root == "/root")

  config.useInit = true
  var mounted = try KrunContainerPath(config: config, rootPath: "/root", volumeAttachments: [])
  let relays = try KrunUnixSocketRelays.make(
    config: config, dynamicEnv: ["SSH_AUTH_SOCK": "/tmp/agent.sock"], paths: mounted
  )
  mounted.addSocketMounts(KrunUnixSocketRelays.ociMounts(relays))
  for wrap in [false, true] {
    let spec = try KrunSpecBuilder.make(
      container: config, process: config.initProcess, paths: mounted, wrapWithInit: wrap
    )
    let destinations = spec.mounts.map(\.destination)
    #expect(destinations.contains(socket.path))
    #expect(destinations.contains(initFile.path) == wrap)
  }
  for path in [initFile, socket, initFile.appendingPathComponent("child")] {
    #expect(throws: (any Error).self) { try mounted.resolve(path) }
  }
  #expect(try mounted.resolve(URL(filePath: "/.cz-init-old")).root == "/root")
}

@Test func copyIntoTmpfsCanSelectAWritableChildVolume() async throws {
  var config = virtioFSTestContainer(id: "tmpfs-parent")
  config.readOnly = true
  config.mounts = [
    .tmpfs(destination: "/work", options: []),
    .volume(
      name: "cache", format: "ext4", source: "/tmp/cache.img", destination: "/work/cache", options: []
    ),
  ]
  let volumes = try KrunVolumeLayout.attachments(for: config)
  let paths = try KrunContainerPath(config: config, rootPath: "/root", volumeAttachments: volumes)
  let target = try await KrunCopyOperations.copyInDestination(
    source: URL(filePath: "/host/cache"), destination: URL(filePath: "/work/"),
    sourceIsDirectory: true, paths: paths
  ) { _ in
    Issue.record("tmpfs selection must not stat the hidden rootfs")
    return false
  }
  let resolved = try paths.resolve(target)
  #expect(resolved.root == volumes.first?.stagingPath)
  #expect(resolved.path == "/")
  #expect(!resolved.readOnly)
  #expect(throws: (any Error).self) { try paths.resolve(URL(filePath: "/work/other")) }
  #expect(throws: (any Error).self) { try paths.resolve(URL(filePath: "/work")) }
}

@Test(arguments: [false, true], [false, true])
func nestedMountsUseTheSameRootsForSpecAndCopy(childFirst: Bool, volumeParent: Bool) throws {
  var config = virtioFSTestContainer(id: "nested")
  config.readOnly = true
  let share = Filesystem.virtiofs(
    source: FileManager.default.temporaryDirectory.path,
    destination: volumeParent ? "/work/./cache" : "/work", options: volumeParent ? [] : ["ro"]
  )
  let volume = Filesystem.volume(
    name: "cache", format: "ext4", source: "/tmp/cache.img",
    destination: volumeParent ? "/work" : "/work/./cache", options: volumeParent ? ["ro"] : []
  )
  config.mounts = childFirst == volumeParent ? [share, volume] : [volume, share]
  let spec = try KrunSpecBuilder.make(container: config, process: config.initProcess, rootPath: "/root")
  let mounts = spec.mounts.filter { $0.destination.hasPrefix("/work") }
  #expect(mounts.map(\.destination) == ["/work", "/work/cache"])
  func resolve(_ path: String) throws -> KrunResolvedContainerPath {
    try KrunContainerPath(
      config: config, rootPath: "/root", volumeAttachments: KrunVolumeLayout.attachments(for: config),
      virtioFSShares: KrunVirtioFSLayout.shares(for: config)
    ).resolve(URL(filePath: path))
  }
  #expect(try resolve("/unmounted").readOnly)
  #expect(try resolve("/work/cache-other").readOnly)
  let target = try KrunCopyOperations.copyInDestination(
    source: URL(filePath: "/host/cache"), destination: URL(filePath: "/work"),
    sourceIsDirectory: true, destinationIsDirectory: true
  )
  let resolved = try resolve(target.path)
  #expect(resolved.root == mounts.last?.source)
  #expect(resolved.path == "/")
  #expect(!resolved.readOnly)
  #expect(try resolve("/work/cache/key").path == "/key")
  config.mounts.append(.tmpfs(destination: "/work/cache/hidden", options: []))
  #expect(throws: (any Error).self) { try resolve("/work/cache/hidden/key") }
  config.mounts.append(.tmpfs(destination: "/work/../work/cache", options: []))
  #expect(throws: (any Error).self) {
    try KrunSpecBuilder.make(container: config, process: config.initProcess, rootPath: "/root")
  }
}
