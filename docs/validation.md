# Runtime validation

## Build and discovery

Use Apple Silicon, macOS 26+, the macOS 26+ SDK, Swift 6.2+ and Python 3.11+.
From a fresh checkout run the [source installation procedure](../README.md#from-source).
It includes `mise install`, `mise exec -- scripts/fetch_libkrun.sh`, `mise run doctor`,
installation and a service restart. **Restarting Apple Container interrupts running
containers.** The install task uses the existing libkrun checkout.

Run the following repository checks independently of installation. The first
checks the package, source syntax, public contracts, Python tests and Git diff.
The second builds both executables and exercises the Swift tests.

```bash
mise run check
mise run test
```

The Swift dial test needs a live guest ID to exercise its connection path.
Use the [dial collector](#runtime-dial) for that check. For direct script
invocations, activate mise or prefix the command with `mise exec --`.

Confirm the installation prefix, service and networkless path before testing
network access.

```bash
scripts/setup.sh --print-prefix
container system status
container run --rm --runtime container-krun-runtime --network none alpine:3.20 /bin/true
container run --rm --runtime container-krun-runtime --network none alpine:3.20 echo hello
```

## Network acceptance

Follow the [native gate sequence](native-vmnet.md#run-the-native-gate).
It requires two consecutive one-NIC passes followed by full acceptance.
That sequence covers network selection, addresses, routing, traffic, concurrent
VMs, multiple interfaces, published ports and failure recovery. It uses the
installed runtime and creates temporary guests and networks.

Keep the archives outside Git. Each collector saves its own command output
and summary under `validation-results/` by default. Inspect errors and blocked
checks as well as exit status. An isolated diagnostic with a manually swapped
binary can invalidate installed hashes. Reinstall the complete staged package
before using the native collectors.

The shell collectors distinguish a command rejection from a failure to capture
its output. An unwritable capture file fails the check even when the command
was expected to fail. Required steps run their finish hook before exiting.

## Runtime collectors

Full acceptance invokes the following scripts. Run any one directly to isolate
a failure. The default uses the existing installation. Passing `--install`
rebuilds, installs and restarts Apple Container, interrupting running workloads.

| Script under `scripts/` | Checks |
| --- | --- |
| `validate_runtime_regression.sh` | Repeated lifecycle, exec, signals, stdio, resize, statistics, memory release and cleanup |
| `validate_init.sh` | Minimal init, child reaping, signal forwarding, exit codes and terminal behavior |
| `validate_copy.sh` | File and directory round trips, size framing, repeated and concurrent transfers, errors and cleanup |
| `validate_volumes.sh` | Persistence, independent disks, anonymous volumes, read-only reuse, nested share and volume visibility through copy and exec |
| `validate_unix_sockets.sh` | Published Unix sockets, permissions, SSH agent forwarding and cleanup |
| `validate_virtiofs.sh` | Host directory changes in both directions, read-only enforcement and copy |
| `validate_logs_clean.sh` | Persistent init output, boot logs and trim of writable disks |
| `validate_snapshot.sh` | Live export, image contents and continued operation after export failure |
| `validate_fail_closed.sh` | Unsupported configuration and invalid runtime requests |

The full network run passes `--memory-observe-seconds 0` to shorten observation.
Run `scripts/validate_runtime_regression.sh` directly for the default 120-second
window. A 1920 MiB container limit plus 128 MiB overhead gives a 2 GiB VM.
The guest allocates 1 GiB of random data in `/dev/shm`, releases it and stays
alive. Verify that guest `Shmem` falls and exec still works. Compare helper RSS,
footprint and host VM samples under similar pressure. `MADV_FREE` allows the host
to reclaim pages later, so RSS need not fall immediately by the same amount.

### PTY resize compatibility and startup diagnostics

The lifecycle collector runs two independent interactive exec probes.

* **Compatibility** requires a guest WINCH trap and initial geometry of 24 rows
  by 80 columns. Setup requests 30 by 90 and permits a repeated SIGWINCH every
  500 ms for up to ten seconds. Only this setup step permits retries. Each
  measured size (40 by 100, 32 by 72, then 24 by 80) gets one host size change
  and one explicit notification. Each needs a guest WINCH and an independent
  matching geometry sample within ten seconds. The CLI must exit cleanly.
* **Startup** requests 40 by 100 immediately after a fresh guest reports readiness.
  Its trap can be active before the host CLI subscribes to SIGWINCH. A missed
  first window fails this diagnostic even if one retry recovers. The collector
  records a warning by default. Use `--require-pty-startup` to require a pass.

To isolate either probe against an existing test guest, replace `CONTAINER_ID`
with its ID. Standalone probes leave the container in place.

```bash
mise exec -- python3 scripts/pty_resize_probe.py CONTAINER_ID --mode compatibility
mise exec -- python3 scripts/pty_resize_probe.py CONTAINER_ID --mode startup
```

Compare `pty-resize.txt`, `pty-resize-startup.txt` and `pty-resize-runtime.txt`
with the full `runtime-lifecycle.txt`. Match `resize_id`, width and height to
the guest's samples and signals. Check log capture before interpreting a missing
receipt. A start without completion points to the agent call. A completed RPC
with stale geometry suggests PTY selection or another resize. Correct geometry
without WINCH calls for checking the guest's foreground process group and trap.

Cleanup drains output while waiting five seconds for normal exit, one second
after SIGTERM and two seconds after SIGKILL. Forced cleanup fails the probe.

## Runtime dial

**`mise run validate:runtime-dial` installs the checkout and restarts Apple
Container.** For an existing installation, run `scripts/validate_runtime_dial.sh`
without `--install`. The collector starts a guest AF_VSOCK listener, verifies
bidirectional data through repeated `RuntimeClient.dial` calls, checks an unused
port and a subsequent successful connection, and verifies guest usability and
helper cleanup. The separate `mise run validate:libkrun-vsock-dial` task builds
the managed fork and runs its lower-level behavioral test.

## Performance comparison

`scripts/benchmark_runtimes.sh --iterations 5` collects paired samples in
alternating runtime order. Use comparable images, network settings, host load
and warm-up conditions. Treat timing and host memory observations as diagnostic
data. `--install-krun` changes the installation and restarts the service.
