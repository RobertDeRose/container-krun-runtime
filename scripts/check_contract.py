#!/usr/bin/env python3
"""Static checks that do not require resolving Swift package dependencies."""
from pathlib import Path
import re
import sys
import tomllib

ROOT = Path(__file__).resolve().parents[1]
main = (ROOT / "Sources/KrunRuntimePlugin/KrunRuntimePlugin.swift").read_text()
helper_directory = ROOT / "Sources/KrunVMMHelper"
if (helper_directory / "main.swift").exists():
    print(
        "KrunVMMHelper uses @main; keep its entry point in KrunVMMHelperMain.swift, not main.swift",
        file=sys.stderr,
    )
    raise SystemExit(1)
helper = (helper_directory / "KrunVMMHelperMain.swift").read_text()
config = tomllib.loads((ROOT / "plugin/container-krun-runtime/config.toml").read_text())

with (ROOT / "mise.toml").open("rb") as stream:
    mise = tomllib.load(stream)

runtime_dial_task = mise["tasks"]["validate:runtime-dial"]
if runtime_dial_task.get("run") != "scripts/validate_runtime_dial.sh --install":
    print(
        "mise task validate:runtime-dial must install this checkout before behavioral validation",
        file=sys.stderr,
    )
    raise SystemExit(1)

routes = {
    "createEndpoint",
    "bootstrap",
    "createProcess",
    "state",
    "stop",
    "kill",
    "resize",
    "wait",
    "start",
    "dial",
    "shutdown",
    "statistics",
    "copyIn",
    "copyOut",
    "snapshotDisk",
    "clean",
}
wired = set(re.findall(r"RuntimeRoutes\.([A-Za-z0-9_]+)\.rawValue", main))
missing = sorted(routes - wired)
extra = sorted(wired - routes)
if missing or extra:
    print(f"runtime route mismatch: missing={missing}, extra={extra}", file=sys.stderr)
    raise SystemExit(1)

required_symbols = {
    "krun_init_log",
    "krun_create_ctx2",
    "krun_free_ctx",
    "krun_set_vm_config",
    "krun_disable_implicit_vsock",
    "krun_add_vsock",
    "krun_add_vsock_port2",
    "krun_add_net_vmnet_shared",
    "krun_add_disk",
    "krun_disable_implicit_console",
    "krun_add_virtio_console_default",
    "krun_set_kernel",
    "krun_vsock_connect",
    "krun_start_enter",
    "krun_request_vmm_stop",
    "krun_add_disk3",
    "krun_add_virtiofs4",
}
missing_symbols = sorted(symbol for symbol in required_symbols if f'"{symbol}"' not in helper)
if missing_symbols:
    print(f"helper symbol set incomplete: {missing_symbols}", file=sys.stderr)
    raise SystemExit(1)

if not any(service["type"] == "runtime" for service in config["servicesConfig"]["services"]):
    print("plugin config does not declare a runtime service", file=sys.stderr)
    raise SystemExit(1)

if "ContainerNetworkClient" not in (ROOT / "Package.swift").read_text():
    print("runtime target is missing ContainerNetworkClient", file=sys.stderr)
    raise SystemExit(1)

print("Runtime routes, helper symbols, plugin and validation task contracts passed.")
