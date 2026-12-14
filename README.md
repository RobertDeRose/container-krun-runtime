<p align="center">
  <img src="site/assets/logo-light.svg#gh-light-mode-only" alt="container-krun-runtime" width="120">
  <img src="site/assets/logo-dark.svg#gh-dark-mode-only" alt="container-krun-runtime" width="120">
</p>

# container-krun-runtime

`container-krun-runtime` is an experimental Apple Container runtime plugin that boots the normal Apple Container Linux guest stack with [libkrun](https://github.com/libkrun/libkrun) and Hypervisor.framework instead of Virtualization.framework.

The project exists to validate and productize one specific advantage demonstrated by the preceding feasibility experiment: Apple's stock Container kernel negotiates `VIRTIO_BALLOON_F_REPORTING` with libkrun, allowing guest-released pages to become reclaimable by macOS while the VM remains running.

No changes to `apple/container` or `apple/containerization` are required. The plugin uses Apple Container's public `runtime` plugin contract.

Product page: <https://robertderose.github.io/container-krun-runtime/>

## Current scope

What the runtime supports:

| Capability | Current |
| --- | --- |
| Boot Apple kernel + vminitd with libkrun | yes |
| Run initial container process | yes |
| `container exec` | yes |
| stdin/stdout/stderr | yes, fixed predeclared vsock pool |
| terminal resize | yes |
| signal / stop / wait | yes |
| container statistics | yes |
| automatic free-page reporting | yes, provided by libkrun + Apple kernel |
| Networking | yes, up to 16 native `allocationOnly` attachments |
| Published TCP/UDP ports | yes, through Apple `SocketForwarder` on the first attachment |
| Apple named/anonymous volumes | yes, up to 24 unique ext4 volume disks |
| Host bind/virtiofs mounts | yes, libkrun virtio-fs with read-write/read-only support |
| Published Unix sockets | yes, fixed libkrun vsock mappings + vminitd relay |
| Arbitrary runtime `dial(port)` | yes, dynamic host-to-guest libkrun vsock |
| `copyIn` / `copyOut` | yes, dedicated predeclared vsock pool |
| Disk snapshot / export | yes, live rootfs export |
| Persistent `container logs` | yes, init stdout/stderr plus VM boot log |
| Filesystem trim / `container clean` | yes, writable rootfs and block-backed mounts |
| Rosetta | no, intentionally deferred; use Apple's official runtime for x86_64 emulation |
| Nested virtualization | no |
| SSH agent forwarding | yes, reverse fixed-vsock relay from host `SSH_AUTH_SOCK` |
| `--init` | yes, guest vminitd mounted as the minimal container init |

Direct block-device mounts and non-ext4 volumes are unsupported. Apple owns the volume
images. Multiple destinations for one volume share a disk and keep independent write permissions.

Host bind mounts use libkrun's native virtio-fs backend. Each share is attached as an independent virtio-fs device, mounted at a VM-global staging path, and bind-mounted into the requested container destination. Read-only shares are enforced both by the libkrun device and the container bind mount. libkrun's macOS passthrough backend is not, by itself, a hard confinement boundary against a malicious guest kernel; host shares therefore assume the stock Apple Container guest kernel and vminitd are trusted. Do not expose host directories to an untrusted custom guest kernel when host-filesystem isolation is a security requirement.

The native path preserves Apple's `allocationOnly` attachment allocator and the
managed default-network resolution. It creates its own vmnet network in libkrun;
Apple's `reserved` serialization is not consumed. `--network none` remains
unprivileged. Native failures never fall back to external `vmnet-helper`.

## Requirements

- An Apple Silicon Mac running macOS 26 or newer.
- Apple Container 1.5.0 or newer, with `container` on your `PATH`.
- Administrator approval, once per install, for networking: a root-owned copy of the VMM helper
  and libkrun, and a sudo rule that lets your user run only that copy. Containers started with
  `--network none` need neither. See [the privilege boundary](docs/native-vmnet.md#privilege-boundary).

## Install

Install the package with Homebrew or mise, then run `container-krun-runtime-setup`. Setup copies the
runtime into the plugin directory of the `container` on your `PATH`. By default it also uses sudo
to install the network helper and its sudo rule. Pass `--no-network` to skip both.

Even with `--no-network`, setup uses sudo if you cannot write to the nearest existing parent
of the plugin directory. For upgrades and removal, it also checks write access to the existing
plugin directory so it can remove the old files.

**Restarting Apple Container interrupts running containers.** Finish other workloads before
running the restart commands below.

### Homebrew

```bash
brew install RobertDeRose/tap/container-krun-runtime
container-krun-runtime-setup
container system stop && container system start
```

### mise

```bash
mise use -g packslip:github.com/RobertDeRose/container-krun-runtime
container-krun-runtime-setup
container system stop && container system start
```

mise verifies the release's [packslip](https://packslip.dev) signature against this repository before
installing it. By default mise skips releases younger than 24 hours; name a version, such as
`packslip:github.com/RobertDeRose/container-krun-runtime@0.9.2`, to install a newer one. mise finds releases
through jdx's versions index, which can lag a new release; if mise reports that a release has no
`packslip.sigstore.json`, set `MISE_USE_VERSIONS_HOST=false` to ask GitHub directly.

To run setup automatically whenever mise installs a new version, give the tool a `postinstall` step.
It prompts for sudo during `mise install` or `mise upgrade`:

```toml
# ~/.config/mise/config.toml
[tools."packslip:github.com/RobertDeRose/container-krun-runtime"]
version = "latest"
postinstall = '"$MISE_TOOL_INSTALL_PATH/cli/container-krun-runtime-setup"'
```

### Upgrade and uninstall

Setup installs a copy, so after upgrading either `container-krun-runtime` or `container`, run
`container-krun-runtime-setup` again and restart Apple Container. To remove the plugin, the network
helper, and the sudo rule:

```bash
container-krun-runtime-setup --uninstall
```

### From source

Use Xcode with Swift 6.2+ and the macOS 26+ SDK, mise 2026.9.3+, and Homebrew.
The source scripts and checks need Python 3.11+. mise pins Python and Rust.
`scripts/fetch_libkrun.sh` populates `.build-deps/libkrun` at the configured pin.
`native:install` builds the existing checkout, stages the release package and runs setup.
It leaves the service restart to you.

```bash
brew install llvm lld xz
mise install
mise exec -- scripts/fetch_libkrun.sh
mise run doctor
mise run native:install
# Interrupts running containers.
container system stop && container system start
```

The build, release, and test tasks use `--force-resolved-versions` to enforce the committed `Package.resolved`,
including transitive dependency versions. Use the same flag with direct `swift build` or `swift test` commands.
For an intentional dependency change, resolve or update dependencies separately, review and commit
`Package.resolved`, then rerun validation. Do not delete the lockfile to clear build warnings.

`mise run native:install` (also available as `mise run install`) derives the Apple Container installation root
from the resolved `container` executable, including a mise shim. Check the selected prefix with
`scripts/setup.sh --print-prefix`. To override it, set `INSTALL_ROOT` or use setup's `--prefix` option.

```bash
INSTALL_ROOT=/path/to/container/install/root mise run install
```

### Installed layout

```text
<install-root>/libexec/container-plugins/container-krun-runtime/
├── config.toml
├── bin/
│   ├── container-krun-runtime
│   └── container-krun-vmm-helper
├── lib/
│   ├── libkrun.dylib
│   └── libkrun.provenance
└── share/licenses/
    ├── container-krun-runtime/LICENSE
    └── libkrun/LICENSE
```

The VMM helper is ad-hoc signed with the `com.apple.security.hypervisor` entitlement. The runtime plugin does not
need that entitlement because libkrun is isolated in the helper process. Networked VMs load the fixed root-owned
copy under `/Library/PrivilegedHelperTools/com.github.robertderose.container-krun-runtime`. Networkless VMs use the
packaged copy. `LIBKRUN_DYLIB` is rejected for native setup unless it names the protected copy.

## Use

Start with the runtime selected explicitly and networking disabled:

```bash
container run --rm \
  --runtime container-krun-runtime \
  --network none \
  alpine:3.20 echo hello-from-libkrun
```

Run a workload under the minimal init process for signal forwarding and zombie reaping:

```bash
container run --rm \
  --runtime container-krun-runtime \
  --network none \
  --init \
  alpine:3.20 sh -c 'echo pid=$$; sleep 1'
```

After network helper setup, network selection is automatic. When Apple Container requests its built-in `default` network,
`container-krun-runtime` uses it directly when it is already a compatible `allocationOnly` network. On macOS 26,
where Apple's built-in default uses the incompatible `reserved` variant, the runtime creates and uses a managed `krun`
network instead. The managed network is a `container-network-vmnet` NAT network with `variant=allocationOnly`; subnet
selection chooses the first unused `/24` from `192.168.200.0/24` through `192.168.254.0/24`.

```bash
container run --rm \
  --runtime container-krun-runtime \
  alpine:3.20 ping -c 1 1.1.1.1
```

Passing `--network default` explicitly uses the same fallback. Every other named network must already
exist and use `container-network-vmnet`, NAT mode, and `variant=allocationOnly`. Incompatible networks
fail before allocation. Additional compatible networks become `eth1`, `eth2`, and so on. The first
interface remains primary.
Choose an unused subnet for the explicit network below if `192.168.220.0/24` overlaps an existing network.

```bash
container network create \
  --subnet 192.168.220.0/24 \
  --option variant=allocationOnly \
  krun-secondary

container run --rm \
  --runtime container-krun-runtime \
  --network default \
  --network krun-secondary \
  alpine:3.20 ip route
```

TCP and UDP ports can be published through the same Apple `SocketForwarder` implementation used by the stock runtime:

```bash
container run --rm \
  --runtime container-krun-runtime \
  --publish 127.0.0.1:8080:80/tcp \
  nginx:alpine
```

Unix sockets can be published without a network attachment:

```bash
container run --rm \
  --runtime container-krun-runtime \
  --network none \
  --publish-socket /tmp/service.sock:/run/service.sock \
  your-image
```

SSH agent forwarding uses the launching process's `SSH_AUTH_SOCK`, matching Apple's runtime behavior:

```bash
container run --rm \
  --runtime container-krun-runtime \
  --network none \
  --ssh \
  your-image ssh-add -l
```

Apple named and anonymous volumes are attached as libkrun virtio-blk devices while Apple Container remains authoritative for volume creation, ownership, and deletion:

```bash
container volume create app-data
container run --rm \
  --runtime container-krun-runtime \
  --network none \
  -v app-data:/data \
  alpine:3.20 sh -c 'echo persisted >/data/value.txt'
```

Host directories are shared through libkrun virtio-fs, read-write or read-only. They assume the stock guest kernel
is trusted; see the virtio-fs note under [Current scope](#current-scope).

```bash
container run --rm \
  --runtime container-krun-runtime \
  --network none \
  -v "$PWD:/work:ro" \
  alpine:3.20 ls /work
```

A separately installed user plugin named `container-runtime-linux` could shadow Apple's bundled runtime; this runtime
does not install itself that way.

## Design constraints

Each sandbox has one runtime plugin and a separate Interactive launchd job running
`container-krun-vmm-helper`. The helper owns libkrun and the Hypervisor.framework entitlement.

The VM reserves port `1024` for vminitd, 96 stdio streams (32 processes using all three streams),
eight simultaneous copy channels and one mapping per published socket or active SSH relay.
Copy operations use the most specific mount. Copy-in respects a read-only root and the final
mount's permissions. A writable child volume remains accessible under a tmpfs mount. Copy rejects
paths on tmpfs itself and generated file binds such as `/.cz-init` and the forwarded SSH socket.

Clients passing a named FIFO for stdout or stderr must open it in nonblocking mode. The standard
Apple CLI uses anonymous pipes and needs no special configuration.

See the [runtime design](docs/design.md), [native networking guide](docs/native-vmnet.md)
and [validation procedures](docs/validation.md).

## Website

`site/` holds the project's product page: static HTML with no build step. The `Pages` workflow publishes it to
GitHub Pages on pushes to `main` that change `site/`. Preview it locally with `mise run site`, which serves it at
`http://localhost:8000`; set `PORT` to use another port.

## Releases

Every push to `main` runs the `Release` workflow, which runs `scripts/release.sh`.
[Cocogitto](https://docs.cocogitto.io/) derives the next version from the Conventional Commits since the last tag
(configured in `cog.toml`): `fix`, `perf`, and `revert` release a patch, `feat` a minor, and a breaking change a
major. The workflow builds the package on macOS, pushes the tag, publishes the GitHub release with the archive and
its checksum, updates the formula in `RobertDeRose/homebrew-tap`, and signs the release with packslip for mise.
`mise run release:preview` shows the version and notes the next release would publish, changing nothing.
