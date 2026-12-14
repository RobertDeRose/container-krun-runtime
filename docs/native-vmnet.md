# Native libkrun networking

On Apple Silicon with macOS 26 or newer, Apple Container supplies the address,
MAC, hostname and lifetime of each `allocationOnly` attachment. The runtime keeps
the allocation session open and passes the subnet and MAC to
`krun_add_net_vmnet_shared`. See [network selection](design.md#networking) for
default and explicit networks.

One VMM helper creates an isolated shared-mode vmnet interface per allocation
in request order, up to 16. Matching VMs can share the same Apple-managed subnet.
The guest uses static addresses from Apple. It does not request a DHCP lease.
The runtime requests bidirectional checksum and TCP segmentation offloads for
IPv4 and IPv6 (feature mask `6531`). The pinned libkrun fork enables checksum
and TSO in vmnet and defaults to direct transmit and receive. UDP fragmentation
offload stays disabled. A native setup failure aborts startup.

## Privilege boundary

The plugin runs as the Apple Container user. A networked VM starts the
protected helper through noninteractive sudo. Setup authorizes the installing
user to run this executable.

```text
/Library/PrivilegedHelperTools/com.github.robertderose.container-krun-runtime/bin/container-krun-vmm-helper
```

Staging rewrites system Swift library references to absolute paths, removes
run paths, audits dependencies and signs the images. Setup copies these files
into the plugin and installs a root-owned helper and library. It checks
ownership, permissions and ACLs on the protected paths.

The helper checks the fixed executable and library paths and accepts a bounded
caller-owned regular `krun-vmm.json`. It creates a context with
`KRUN_CTX_NO_DEFAULT_FIRMWARE` so libkrun does not search for firmware libraries.
After creating the native interfaces, it clears supplementary groups, switches
real and effective GID and UID to the caller and verifies it cannot regain root.
Only then does it configure disks, kernel, shares, console and CPUs. Logs identify
the actual VMM PID separately from the sudo monitor.

A networkless VM uses the bundled helper directly. `LIBKRUN_DYLIB` can override
the library for networkless development. Networked VMs require the fixed
protected library and reject conflicting overrides.

## Helper scheduling

A Standard launchd job constrains its descendants' scheduling, including
processes started through sudo. The runtime starts a separate Interactive job
for each VM to keep vCPU and device threads responsive under host load.

1. Write the mode-0600 `krun-vmm.plist` in the container bundle. The label is
   `com.github.robertderose.container-krun-runtime.vmm.<id>` with unsupported
   characters replaced by `_`. The job specifies `RunAtLoad` and a five-second
   `ExitTimeOut`.
2. Listen on `/tmp/ckr-<prefix>-<suffix>/vmm` inside the private socket directory.
   Pass this path in `krun-vmm.json` and direct job output to `krun-vmm.log`.
3. Remove any stale job with the same label and bootstrap the job in `gui/<uid>`.
4. Accept the connection after privilege drop. The peer must have the runtime
   user's effective UID. The handshake has a 30-second deadline. Guest agent
   readiness is a [separate check](design.md#boot-lifecycle).
5. On shutdown, remove the job. Launchd sends SIGTERM and escalates to SIGKILL
   after its grace period. The runtime logs bootout errors and surviving helpers.

## Installation and provenance

Follow the [source installation steps](../README.md#from-source) to install all
components together. Building needs the macOS 26+ SDK. Use the mise environment
for Python 3.11+ when running checks or collectors.

`scripts/fetch_libkrun.sh` populates `.build-deps/libkrun` from the pin in
`mise.toml`. The build uses the existing checkout and records the actual revision.
Commit experimental libkrun changes in that checkout before building. Fetching
the pin again can switch a clean checkout away from a local experiment.

`source_build_sha256` identifies the raw library. `sha256` identifies the
normalized and signed copy. The helper and runtime have their own hashes.
A binary-only swap is suitable for isolated diagnostics and can invalidate
provenance. Reinstall the complete package before acceptance.

## Run the native gate

Run the one-NIC check twice consecutively, then full acceptance. These tasks
use the installed runtime. Finish unrelated vmnet work first. The collectors
flag newly observed external packet helpers or legacy socket directories.

```bash
mise run validate:native-vmnet &&
  mise run validate:native-vmnet &&
  mise run validate:native-vmnet:acceptance
```

The one-NIC task runs `scripts/validate_native_vmnet.sh`. It checks installed
hashes, signatures, dependencies and symbols, verifies lifecycle events and
the live VMM identity, and compares the guest address, MAC, MTU and route with
Apple's allocation. It exercises gateway reachability, outbound IP, DNS, HTTP,
bidirectional TCP token exchanges and traffic counters. Stop and delete must
complete and the helper must exit.

Defaults include `alpine:3.20`, `1.1.1.1` and `example.com`. Use `--image`,
`--outbound-ip`, `--dns-name` and `--outbound-url` with the script for a
controlled network. A firewall, ICMP filtering or an unavailable endpoint can
cause a failure. Check the archived command and output.

`scripts/validate_native_vmnet_acceptance.sh` checks concurrent VMs on one
network, two NICs, explicit selection, reserved-network rejection, TCP and UDP
publication, partial startup rollback and recovery after killing a test VMM.
For the custom networks in this test, the saved request and live attachments
must match the requested IDs in order, including after recovery. The second NIC
must have a direct subnet route on `eth1` without a gateway next hop. The helper
must run as an Interactive job and unload on normal and abnormal exit.
The default test networks span `10.250.40.0/24` through `10.250.42.0/24`.
Override `--subnet-a`, `--subnet-b` and `--subnet-bad` if those ranges are in use.

Before forced deletion, the collector requires the intended failure diagnostic
and an unloaded job. The port test requires the runtime to identify the first
bound listener and the reserved port that rejected the second bind. It then
checks that the first port is free. After forced deletion, cleanup checks both
the CLI record and the launchd job again.

Both collectors attempt cleanup even if the evidence directory becomes
unwritable. Stop and delete commands keep their usual deadlines. If a
command log cannot be opened, the collector discards that command's output
and reports the missing evidence as a failure. It still attempts the
remaining deletions.

Full acceptance marks temporary networks with a unique run label and records
successful creates before saving command metadata or verdicts. After an
interrupted create, cleanup inspects the network and deletes it only if the
label matches. A name collision leaves the existing network untouched.
Unverified ownership fails cleanup.

The guest readiness check retries failed or timed-out exec probes for up to
20 seconds total. Each attempt gets at most three seconds. Both collectors
retry direct HTTP probes until the expected token arrives or the deadline passes.

Timeouts and unconfirmed cleanup fail the run. Full acceptance includes the
[runtime collectors](validation.md#runtime-collectors). Use `--skip-regression`
only for focused diagnosis.

Inspect `SUMMARY.json` and `results.txt` in the `validation-results/` archives.
Use the helper logs, boot JSON, install provenance, process samples,
`backend-observations.json` and command outputs to trace a failed check. Sampling
can miss short-lived processes.

## Published ports

Published TCP and UDP ports require the runtime to connect to the guest's
vmnet address. Before binding, the runtime uses the TN3179 link-local UDP
technique to trigger macOS Local Network Privacy and logs the probe count.

If direct guest access works but the published socket resets, look for a backend
connection error with `No route to host` and errno 65. Check Local Network
permission for `container-krun-runtime`. Replacing the executable can trigger a
new prompt. A detected denial is recorded as `BLOCKED`. Other checks can
continue, but the overall result is unsuccessful.

## Failure behavior

Native interface startup, TX shutdown, stop acknowledgements and queued
callback cleanup have bounded waits. If vmnet fails to acknowledge an operation,
the bridge can retain data still in use by a callback until process exit.
The collector fails on `native resources retained until process exit`.
Synchronous framework calls can still block.

See [uninstall](../README.md#upgrade-and-uninstall) to remove the plugin and
protected helper.
