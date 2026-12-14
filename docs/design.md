# Runtime design

Apple Container starts one `container-krun-runtime` plugin per sandbox. The plugin
implements the RuntimeClient XPC routes directly. The CLI, API server, kernel,
init filesystem and guest agent come from Apple. The plugin uses public client
APIs so it can run outside the Containerization package.

## Ownership

| Component | Responsibility |
| --- | --- |
| `KrunRuntimePlugin` | Registers routes and exposes the service endpoint. |
| `KrunRuntimeService` | Admits requests, serializes process state and coordinates shutdown. |
| `KrunNetworkResources` | Holds Apple network allocation sessions and published port forwarders. |
| `KrunVMController` | Boots a VM and owns its launchd job, control connection, guest setup and event loop. |
| `KrunVMMHelper` | Loads libkrun, configures devices and enters the blocking VMM loop. Holds the hypervisor entitlement. |
| `KrunVMMProtocol` and `KrunVMMIPC` | Define the boot JSON, fixed control frames and Unix descriptor transfer. |

The helper runs as a separate Interactive launchd job in `gui/<uid>`. This keeps
vCPU and device threads out of the runtime plugin's inherited scheduling clamp.
The helper has its own lifetime. Closing the control connection ends the request
loop, so the runtime must also remove the job. See [native networking](native-vmnet.md)
for the privilege transition and helper installation.

## Boot lifecycle

1. Read the bundle, validate features, prepare the container log and allocate
   compatible networks. Keep each allocation session open for the VM lifetime.
2. Check the kernel, ext4 disks, volume and share layouts, relay paths, CPU and
   memory limits. Add 128 MiB of VM overhead to the container memory limit.
3. Write `krun-vmm.json` and create `krun-vmm.log` in the bundle. Launchd
   sends helper output to this log. The boot console has its own log.
4. Listen on `/tmp/ckr-<prefix>-<suffix>/vmm` in a private directory. Write
   `krun-vmm.plist`, start the job and accept the runtime user's control connection.
   This handshake has its own 30-second deadline. A delayed PID stays pending
   until launchd publishes it, the job exits or the deadline expires.
5. Dial vminitd through the separate `vminit` socket on guest port `1024`.
   Readiness requires a successful statistics RPC. Within a 30-second window
   the first probe gets 50 ms at boot or 100 ms for a process connection.
   After a failed RPC, probes get 100 ms. A failed Unix connection backs off
   for 100 ms. A stale connected channel can be retried sooner.
6. Run standard guest setup and apply sysctls, including `vm.overcommit_memory=1`
   and `vm.max_map_count=262144`. Mount the root disk, volumes and virtio-fs
   shares, then start Unix relays. Configure guest addresses, routes, DNS and hosts.
7. Start host port forwarders, create the stdio and copy pools, and register
   init. Bootstrap returns in the booted state. The separate start request
   activates process I/O after the CLI finishes displaying boot progress.

Each successful acquisition has an owner. A pre-launch failure removes the
private listener and its directory. Guest setup unwinds only completed steps.
A bind failure closes any earlier forwarders before unwinding the guest and
releasing network sessions.

## Mounts and guest file access

The init filesystem is `/dev/vda`. The container root is `/dev/vdb`, mounted
at `/run/container/<id>/rootfs`. Apple owns named and anonymous volume images.
Up to 24 unique ext4 volumes occupy `/dev/vdc` through `/dev/vdz`, staged at
`/run/container/<id>/volumes/<n>`. A repeated volume name must identify the
same image and I/O policy. Its device is read-only only when all its mounts are
read-only. Direct block mounts and non-ext4 volumes are unsupported.

Each host directory gets its own virtio-fs device and staging mount under
`/run/container/<id>/virtiofs/<n>`. Read-only shares restrict both the export
and the OCI bind. Use trusted guest kernels with shared host directories.

Boot prepares a `KrunContainerPath` layout even when there are no socket relays.
It normalizes absolute paths lexically and rejects duplicate user destinations.
Parents mount before children regardless of declaration order. Once relay paths
are known, boot adds the generated SSH bind if needed. The VM keeps this layout
for OCI specs and copy operations. Only init gets the optional `/.cz-init` bind.
Copy sees the mounts used by init.
For `/work` on a share and `/work/cache` on a volume, `/work/cache/key` resolves
to `/key` under the volume staging directory. `/work/cache-other` stays on the share.

Copy and published sockets run through vminitd outside the process mount
namespace. They select the last covering mount using whole path components.
A tmpfs or other guest-only filesystem has no staging root, so access fails
instead of reaching hidden files. A more specific staged bind remains accessible.
Copy-in appends the source basename for an existing directory and resolves the
final path again. A tmpfs mount point is itself a directory, so copying a host
directory named `cache` into a tmpfs at `/work` can reach a volume at `/work/cache`.
Copy rejects generated file binds such as `/.cz-init` and the forwarded SSH
socket. It cannot use these files as staging directories. The selected mount
determines write permission. Outside mounts, copy-in honors the root's read-only flag.

## Networking

Apple's network service allocates addresses, MACs and attachment lifetimes.
`KrunNetworkPolicy` accepts NAT on `container-network-vmnet` with
`variant=allocationOnly`. An incompatible built-in `default` request resolves
to the managed `krun` network. The runtime reuses a compatible one or chooses
the first nonoverlapping /24 from `192.168.200.0/24` through `192.168.254.0/24`.
After each creation conflict, including the third and final attempt, it checks
for a compatible `krun` network created by another caller. The fallback also
applies to `--network default`. Other explicit names must be compatible.

The helper creates one native vmnet interface per allocation, up to 16. Guest
interfaces follow request order. `eth0` supplies the default route, fallback
DNS, primary identity and target for published ports. Additional interfaces have
connected routes. TCP and UDP ranges use Apple's SocketForwarder on the VM's
event loop. IPv6 publication requires an IPv6 address on the primary attachment.
See [network setup and troubleshooting](native-vmnet.md) for Local Network Privacy.

## Processes and streams

`KrunSpecBuilder` translates the command, environment, working directory, user,
groups, limits, capabilities, namespaces, masks and read-only paths into OCI
fields. CPU and memory limits apply to the container cgroup. With `--init`,
the guest's `/sbin/vminitd` is bound read-only at `/.cz-init` and wraps the
initial command. Exec processes run directly.

Init and exec share the registered, starting, running and completed phases.
Concurrent starts join one launch. Each process gets a dedicated vminitd
connection for creation, signals, resize and wait. Long waits therefore leave
the VM connection available for statistics, copy, stop and teardown.

libkrun fixes Unix-to-vsock mappings before boot. The runtime leases these
mappings on demand and opens listeners before issuing guest RPCs.

| Guest port | Use |
| --- | --- |
| `1024` | Host-to-guest vminitd RPCs |
| `0x10000000` through `0x1000005f` | 96 stdio streams, enough for 32 processes using all three streams |
| `0x10000060` through `0x10000067` | Eight independent copy channels |
| From `0x10000068` | One mapping per published Unix socket or active SSH agent relay |

Process start waits for guest stream connections. The registration owns the
host handles until launch succeeds. A failed attempt releases its listeners,
guest connections and leases so a retry can use the same host handles.
Stdin forwarding begins after guest start so the pipe has a reader. Terminal
output is merged. Attached init output also goes to the serialized bundle log
used by `container logs`. Detached init still receives output mappings for that log.

Copy uses the VM connection for control and rotates released data mappings to
give old libkrun proxies time to expire. Copy-out first obtains file metadata
so the host can drain data immediately, avoiding a stalled shared vsock muxer.
Regular files use the advertised length. Directories use a tar and gzip stream.
The runtime checks streamed metadata before reporting success. Copy-in closes
the write half to signal EOF and keeps the connection until the RPC completes.

Published sockets relay from a host listener to the translated guest path.
SSH forwarding reverses direction, binds a staged socket at
`/var/host-services/ssh-auth.sock` and supplies `SSH_AUTH_SOCK` unless already
set. The runtime removes only published paths it owns. A dynamic `dial(port)`
uses the helper control connection to request a new guest connection. The helper
returns the connected descriptor to the caller without leasing a stdio port.

## Stop and cleanup

Stop validates its options and signal before claiming the operation. Concurrent
stops join the same task. A running init receives the requested signal, its
configured default, or SIGTERM. Each signal delivery has a five-second deadline.
The requested grace period starts after delivery. If it expires, the runtime
sends SIGKILL and allows up to five seconds for exit confirmation.

The controller and init monitor have independent connections. Exit confirmation
on either connection cancels the redundant RPC on the other. The process waiter
owns output drain and publishes the result once. A monitor error during stop
waits for the controller's decision before releasing streams or reporting failure.

If a stop RPC fails, the runtime probes the other connection first, allowing
one second per probe. A timeout leaves exit unconfirmed. The runtime keeps
init under observation and selects that connection for the next stop. If the
original monitor fails, the same waiter resumes observation on the selected
connection. Further timeouts leave that wait pending. A retry on the monitor
uses the outstanding wait and local timers. Output drain cannot trigger SIGKILL.

If a probe confirms exit or both connections fail, teardown proceeds. The stop
caller receives the original RPC error. A confirmed exit status remains available
to current and late process waiters.

Each successful process wait allows up to three seconds for output to drain.
Stdout and stderr share a writer that limits pending data in anonymous pipes
to `PIPE_BUF` bytes. Socket sends use per-call nonblocking mode. Named FIFOs
do not expose queued bytes through `st_size` on macOS. A client supplying one
for output must open it in nonblocking mode. The runtime rejects blocking
named FIFOs before leasing ports and preserves the flags on client descriptors.
The process closes its connections and returns leases once, even after a failed wait.

Only the result is retained for late waiters. Natural init exit
starts the same cleanup as explicit stop. The process-owned wait can finish
while public init waiters stay blocked until cleanup completes. An early reply
could allow the API server to deregister the plugin during teardown.

Stop cancels pending starts, including outstanding stdio accepts, and waits
for their resources to be released. Cleanup cancels remaining exec waits.
Guest teardown then starts its own five-second budget, also used during partial
boot. It stops relays, unmounts shares, volumes and root in reverse acquisition
order, syncs the guest and deletes init when appropriate. At the deadline the
runtime cancels the current RPC and skips remaining guest calls.

Host cleanup closes published ports and the helper control channel, requests
launchd job removal and checks for process exit. A failed bootout or a helper
still running after the grace period is logged. Cleanup continues by closing the
agent, removing owned relay paths, shutting down the event loop, removing the
socket directory and releasing network sessions. The [native acceptance
collector](native-vmnet.md#run-the-native-gate) independently verifies job removal.

## Storage and memory maintenance

A live snapshot freezes `/` with the container ID, copies the host disk image
and attempts to thaw `/` even after a copy error. A booted VM without a running
workload needs no freeze. Clean trims the writable root and writable block-backed
mounts through vminitd, attempting every target before reporting failures.

The Apple kernel and libkrun negotiate `VIRTIO_BALLOON_F_REPORTING`. Linux reports
unused pages and libkrun marks their host backing with `MADV_FREE`. Reclamation
depends on host pressure. The runtime needs no separate balloon controller.

See [validation](validation.md) for lifecycle, storage and network checks.
