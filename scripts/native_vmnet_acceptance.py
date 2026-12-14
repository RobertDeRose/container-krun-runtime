#!/usr/bin/env python3
"""Validate native-vmnet concurrency, multi-NIC, publications, failure cleanup, and final regression gates."""
from __future__ import annotations

import argparse
from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime, timezone
import ipaddress
import json
import os
from pathlib import Path
import re
import secrets
import signal
import socket
import subprocess
import time
from typing import Any

import native_vmnet_validation as native
from native_vmnet_validation import native_trace_many, require

PROJECT_ROOT = Path(__file__).resolve().parents[1]
RUNTIME = 'container-krun-runtime'
HELPER_JOB_PREFIX = 'com.github.robertderose.container-krun-runtime.vmm.'


@dataclass
class ContainerEvidence:
    """Captures the live helper and Apple allocation for one test VM."""
    container_id: str
    bundle: Path
    config: dict[str, Any]
    helper_pid: int
    inspect: list[dict[str, Any]]


def require_rejection(result: native.Result, *diagnostics: str) -> None:
    """Requires a completed command that failed for the expected reason."""
    require(not result.timed_out and result.code > 0 and result.code != 124,
            f'expected rejection, got exit {result.code}')
    for diagnostic in diagnostics:
        require(re.search(diagnostic, result.output, re.IGNORECASE) is not None,
                f'missing expected diagnostic {diagnostic!r}')


def container_attachments(inspect: Any) -> list[dict[str, Any]]:
    """Returns nonempty live attachments for a single inspected container."""
    require(isinstance(inspect, list) and len(inspect) == 1, 'expected one inspected container')
    attachments = inspect[0].get('status', {}).get('networks', [])
    require(isinstance(attachments, list) and attachments, 'container has no live network attachments')
    return attachments


def explicit_attachments(inspect: Any, expected: list[str]) -> list[dict[str, Any]]:
    """Checks explicit network IDs in both the saved request and live NIC order."""
    attachments = container_attachments(inspect)
    configured = inspect[0]['configuration']['networks']
    require([item['network'] for item in configured] == expected,
            f'saved network selection differs from {expected}')
    require([item['network'] for item in attachments] == expected,
            f'live network attachments differ from {expected}')
    return attachments


def has_connected_route(routes: str, network: ipaddress.IPv4Network, device: str) -> bool:
    """Checks for an on-link route to the subnet through the requested NIC."""
    expected = str(network)
    for line in routes.splitlines():
        fields = line.split()
        if not fields or fields[0] != expected or 'via' in fields:
            continue
        try:
            dev_index = fields.index('dev')
        except ValueError:
            continue
        if dev_index + 1 < len(fields) and fields[dev_index + 1] == device:
            return True
    return False


def wait_for_exec(container_id: str, timeout: float = 20) -> None:
    """Retries guest execution until the readiness deadline.

    Args:
        container_id: Name of the test guest.
        timeout: Total readiness budget in seconds, including timed-out attempts.

    Raises:
        OSError: The container CLI could not be started.
        RuntimeError: The guest did not become ready before the deadline.
    """
    deadline = time.monotonic() + timeout
    last = ''
    while (remaining := deadline - time.monotonic()) > 0:
        try:
            result = subprocess.run(['container', 'exec', container_id, 'true'],
                                    capture_output=True, text=True, timeout=min(3, remaining), check=False)
        except subprocess.TimeoutExpired as error:
            last = str(error)
        else:
            if result.returncode == 0:
                return
            last = result.stdout + result.stderr
        time.sleep(max(0, min(0.2, deadline - time.monotonic())))
    raise RuntimeError(f'{container_id} did not become exec-ready: {last[-500:]}')


def wait_pid_gone(pid: int, timeout: float = 10) -> bool:
    """Returns whether the helper exited before the deadline."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        result = subprocess.run(['/bin/ps', '-p', str(pid), '-o', 'pid='], capture_output=True, text=True, timeout=2)
        if result.returncode == 1 and not result.stdout.strip() and not result.stderr.strip():
            return True
        require(result.returncode == 0, f'could not verify helper PID {pid}: {result.stderr}')
        time.sleep(0.1)
    return False


def free_port(kind: int) -> int:
    """Returns a currently free loopback port without reserving it."""
    with socket.socket(socket.AF_INET, kind) as sock:
        sock.bind(('127.0.0.1', 0))
        return int(sock.getsockname()[1])


def recv_exact(sock: Any, length: int) -> bytes:
    """Reads a full echo payload or raises on premature EOF."""
    data = bytearray()
    while len(data) < length:
        chunk = sock.recv(length - len(data))
        if not chunk:
            break
        data.extend(chunk)
    return bytes(data)


def tcp_echo_address(address: str, port: int, payload: bytes, *, timeout: float = 20,
                     description: str = 'TCP echo') -> None:
    """Verifies an exact TCP echo at the specified endpoint within a deadline."""
    deadline = time.monotonic() + timeout
    last: Exception | None = None
    while time.monotonic() < deadline:
        try:
            with socket.create_connection((address, port), timeout=1) as sock:
                sock.settimeout(1)
                sock.sendall(payload)
                received = recv_exact(sock, len(payload))
            require(received == payload, f'unexpected {description} payload: {received!r}')
            return
        except (OSError, RuntimeError) as error:
            last = error
            time.sleep(0.1)
    raise RuntimeError(f'{description} failed: {last}')


def tcp_echo(port: int, payload: bytes, timeout: float = 20) -> None:
    """Checks a published TCP port on loopback."""
    tcp_echo_address('127.0.0.1', port, payload, timeout=timeout, description='TCP publication')


def udp_echo_address(address: str, port: int, payload: bytes, *, timeout: float = 20,
                     description: str = 'UDP echo') -> None:
    """Verifies a matching UDP reply from the requested endpoint."""
    deadline = time.monotonic() + timeout
    last: Exception | None = None
    while time.monotonic() < deadline:
        try:
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
                sock.settimeout(1)
                sock.sendto(payload, (address, port))
                received, _ = sock.recvfrom(65535)
            require(received == payload, f'unexpected {description} payload: {received!r}')
            return
        except (OSError, RuntimeError) as error:
            last = error
            time.sleep(0.1)
    raise RuntimeError(f'{description} failed: {last}')


def udp_echo(port: int, payload: bytes, timeout: float = 20) -> None:
    """Checks a published UDP port on loopback."""
    udp_echo_address('127.0.0.1', port, payload, timeout=timeout, description='UDP publication')


def bindable(kind: int, port: int) -> bool:
    """Checks whether a loopback port can be reclaimed after teardown."""
    try:
        with socket.socket(socket.AF_INET, kind) as sock:
            if kind == socket.SOCK_STREAM:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind(('127.0.0.1', port))
        return True
    except OSError:
        return False


@contextmanager
def reserve_tcp_port() -> Iterator[int]:
    """Holds a listening socket open to provoke a bind collision.

    Yields:
        The occupied loopback TCP port.
    """
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.bind(('127.0.0.1', 0))
    sock.listen(1)
    try:
        yield int(sock.getsockname()[1])
    finally:
        sock.close()


def legacy_source_violations(root: Path = PROJECT_ROOT) -> list[str]:
    """Lists references to the retired packet backend in production files."""
    roots = [root / 'Sources', root / 'plugin']
    files = [root / 'mise.toml', root / 'scripts/install_native_vmnet.sh', root / 'scripts/build_native_libkrun.sh']
    for directory in roots:
        if directory.exists():
            files.extend(path for path in directory.rglob('*') if path.is_file())
    forbidden = ('vmnet-helper', 'krun_add_net_unixgram', 'container-krun-net-')
    violations: list[str] = []
    for path in sorted(set(files)):
        try:
            text = path.read_text(errors='replace')
        except OSError:
            continue
        for token in forbidden:
            if token in text:
                violations.append(f'{path.relative_to(root)}: {token}')
    return violations


def helper_job(container_id: str, uid: int | None = None) -> str:
    """Returns the launchd service target for a container's VMM helper."""
    safe = re.sub(r'[^A-Za-z0-9._-]', '_', container_id)
    return f'gui/{os.getuid() if uid is None else uid}/{HELPER_JOB_PREFIX}{safe}'


def wait_helper_job_unloaded(container_id: str, timeout: float = 10) -> bool:
    """Waits for launchd to confirm that the helper job is absent."""
    deadline = time.monotonic() + timeout
    while True:
        result = subprocess.run(['launchctl', 'print', helper_job(container_id)],
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=5)
        if result.returncode != 0:
            return b'could not find service' in result.stderr.lower()
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.2)


class Acceptance:
    """Owns the test networks, containers and process observer for a full run."""

    def __init__(self, args: argparse.Namespace, run: native.Run, system: dict[str, Any], prefix: str) -> None:
        """Begins observation before any acceptance workloads start."""
        self.args = args
        self.run = run
        self.system = system
        self.prefix = prefix
        self.app_root = Path(system['paths']['appRoot'])
        self.created_containers: set[str] = set()
        self.network_token = secrets.token_hex(6)
        self.created_networks: set[str] = set()
        self.unconfirmed_networks: set[str] = set()
        self.observer = native.BackendObserver(run)

    def bundle(self, container_id: str) -> Path:
        """Locates the Apple-managed bundle for a test container."""
        return self.app_root / 'containers' / container_id

    def start(self, suffix: str, networks: list[str], *, publishes: list[str] | None = None,
              command: list[str] | None = None) -> ContainerEvidence:
        """Starts a tracked test container and checks its live helper and NICs.

        Args:
            suffix: Unique scenario label used in the container name and evidence.
            networks: Requested networks in guest interface order.
            publishes: Optional host-to-guest port specifications.
            command: Guest command, defaulting to the keepalive process.

        Returns:
            Live container and helper evidence for later checks and teardown.

        Raises:
            OSError: The CLI could not start or evidence could not be read or saved.
            ValueError: The helper configuration or CLI output contains invalid JSON.
            RuntimeError: Startup, readiness or verification fails. The container remains
                tracked for cleanup even if the CLI timed out.
        """
        container_id = f'{self.prefix}-{suffix}'
        argv = ['container', 'run', '-d', '--name', container_id, '--runtime', RUNTIME]
        for network in networks:
            argv += ['--network', network]
        for publish in publishes or []:
            argv += ['--publish', publish]
        argv += [self.args.image, *(command or native.guest_keepalive_command())]
        self.created_containers.add(container_id)
        self.run.command(f'{suffix}-run', argv, timeout=self.args.boot_timeout)
        wait_for_exec(container_id)
        bundle = self.bundle(container_id)
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and not (bundle / 'krun-vmm.log').is_file():
            time.sleep(0.1)
        require((bundle / 'krun-vmm.log').is_file() and (bundle / 'krun-vmm.json').is_file(),
                f'{container_id} VMM evidence did not appear')
        self.run.copy_bundle(bundle, suffix)
        config = json.loads((bundle / 'krun-vmm.json').read_text())
        text = (bundle / 'krun-vmm.log').read_text()
        helper_pid = native_trace_many(text, config, os.getuid(), os.getgid())
        current = native.processes(self.run.command(
            f'{suffix}-processes-live', native.PS_COMMAND))
        require(helper_pid in current, f'{container_id} VMM helper is not live')
        uid, gid, process_command = current[helper_pid]
        require((uid, gid) == (os.getuid(), os.getgid()), f'{container_id} VMM did not drop privileges')
        require(str(native.HELPER) in process_command, f'{container_id} attested PID is not protected helper')
        require(not native.external_helpers(current) - self.observer.baseline_helpers, 'external vmnet-helper appeared')
        job = self.run.command(f'{suffix}-helper-job', ['launchctl', 'print', helper_job(container_id)])
        require('spawn type = interactive' in job,
                f'{container_id} VMM helper is not an Interactive launchd job')
        inspected = json.loads(self.run.command(f'{suffix}-inspect', ['container', 'inspect', container_id]))
        return ContainerEvidence(container_id, bundle, config, helper_pid, inspected)

    def stop_delete(self, evidence: ContainerEvidence, suffix: str) -> None:
        """Checks graceful stop, deletion, helper exit and launchd job removal."""
        self.run.command(f'{suffix}-stop', ['container', 'stop', '--time', '5', evidence.container_id],
                         timeout=20, cleanup=True)
        self.run.copy_bundle(evidence.bundle, f'{suffix}-stopped')
        log = (evidence.bundle / 'krun-vmm.log').read_text()
        native.vmm_stop_evidence(log)
        require(
            'retained until process exit' not in log,
            f'{evidence.container_id} reported quarantined native resources',
        )
        self.run.command(f'{suffix}-delete', ['container', 'delete', evidence.container_id],
                         timeout=20, cleanup=True)
        require(wait_pid_gone(evidence.helper_pid), f'{evidence.container_id} VMM helper remained after delete')
        self._confirm_unloaded(evidence.container_id)

    def _confirm_unloaded(self, container_id: str) -> None:
        """Stops tracking a deleted container only after its helper job is gone."""
        require(wait_helper_job_unloaded(container_id),
                f'{container_id} VMM helper launchd job remained after delete')
        self.created_containers.discard(container_id)

    def force_delete(self, container_id: str, suffix: str) -> None:
        """Tracks the ID until both the CLI record and helper job are gone.

        Raises:
            OSError: The CLI could not start or deletion evidence could not be saved.
            RuntimeError: Deletion times out or disappearance cannot be verified.
        """
        result = native.run_command(['container', 'delete', '--force', container_id],
                                    self.run.directory / f'{suffix}-force-delete.txt', 20, cleanup=True)
        require(not result.timed_out and result.code != 124, f'delete timed out for {container_id}')
        inspect = native.run_command(['container', 'inspect', container_id],
                                     self.run.directory / f'{suffix}-after-force-delete-inspect.txt', 5)
        require_rejection(inspect, rf'container not found:\s+{re.escape(container_id)}(?:\s|$)')
        if result.code != 0:
            require_rejection(result, r'not found|does not exist|notFound')
        self._confirm_unloaded(container_id)

    def create_network(self, suffix: str, subnet: str, variant: str = 'allocationOnly') -> str:
        """Creates a uniquely named test network and tracks it for cleanup."""
        name = f'knv-{self.network_token}-{suffix}'

        def track_creation(code: int) -> None:
            # A killed CLI may have committed the allocation before losing its reply.
            if code == 0:
                self.created_networks.add(name)
            elif code == 124 or code < 0:
                self.unconfirmed_networks.add(name)

        self.run.command(f'network-{suffix}-create', [
            'container', 'network', 'create', '--subnet', subnet, '--option', f'variant={variant}',
            '--label', f'krun-acceptance={self.network_token}', name,
        ], on_exit=track_creation)
        return name

    def _reconcile_network(self, name: str) -> None:
        """Claims a network after an interrupted create only if its run label matches."""
        result = subprocess.run(['container', 'network', 'inspect', name], stdin=subprocess.DEVNULL,
                                capture_output=True, text=True, timeout=self.run.timeout, check=False)
        if result.returncode == 0:
            try:
                item, = json.loads(result.stdout)
                require(item['id'] == name, f'unexpected network identity for {name}')
                if item['configuration']['labels'].get('krun-acceptance') == self.network_token:
                    self.created_networks.add(name)
            except (KeyError, ValueError, TypeError, AttributeError) as error:
                raise RuntimeError(f'invalid network inspection for {name}') from error
        else:
            require(re.search(rf'network not found:\s+{re.escape(name)}(?:\s|$)', result.stderr) is not None,
                    f'could not verify network {name}: {result.stderr}')
        self.unconfirmed_networks.discard(name)

    def delete_network(self, name: str, suffix: str) -> None:
        """Removes a network from tracking only after successful deletion."""
        self.run.command(f'network-{suffix}-delete', ['container', 'network', 'delete', name], cleanup=True)
        self.created_networks.discard(name)

    def close(self) -> None:
        """Attempts all remaining deletions and records failures before ending observation."""
        try:
            self._cleanup()
        finally:
            self.observer.close()

    def _cleanup(self) -> None:
        """Attempts all deletions before writing cleanup verdicts.

        Raises:
            OSError: The cleanup results could not be written.
        """
        failures = []
        for name in sorted(self.unconfirmed_networks):
            try:
                self._reconcile_network(name)
            except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                failures.append((f'check network {name}', str(error)))
        for kind, names, delete in (
            ('container', self.created_containers, self.force_delete),
            ('network', self.created_networks, self.delete_network),
        ):
            for name in sorted(names):
                try:
                    delete(name, f'cleanup-{name}')
                except (OSError, RuntimeError, subprocess.SubprocessError) as error:
                    failures.append((f'cleanup {kind} {name}', str(error)))
        for label, detail in failures:
            self.run.record(label, False, detail)
        self.run.record('all acceptance resources removed',
                        not (self.created_containers or self.created_networks or self.unconfirmed_networks))


def stats(run: native.Run, label: str, container_id: str) -> Any:
    """Captures one JSON statistics sample for the test container."""
    return json.loads(run.command(label, ['container', 'stats', '--no-stream', '--format', 'json', container_id]))


def start_http(run: native.Run, label: str, container_id: str, token: str) -> None:
    """Starts a guest HTTP endpoint that serves the scenario token."""
    run.command(label, ['container', 'exec', container_id, *native.guest_http_command(token)])


def validate_bidirectional(run: native.Run, evidence: ContainerEvidence, suffix: str, token: str) -> None:
    """Checks traffic in both directions and verifies byte counter growth."""
    attachments = container_attachments(evidence.inspect)
    require(len(attachments) == 1, f'{evidence.container_id} expected one attachment')
    address = str(ipaddress.IPv4Interface(attachments[0]['ipv4Address']).ip)
    gateway = str(ipaddress.IPv4Address(attachments[0]['ipv4Gateway']))
    before = stats(run, f'{suffix}-stats-before', evidence.container_id)
    start_http(run, f'{suffix}-http-server', evidence.container_id, token)
    native.http_get(address, 8080, token)
    (run.directory / f'{suffix}-host-to-guest.txt').write_text(f'{address}:8080 {token}\n')
    with native.host_server(gateway, token) as port:
        response = run.command(f'{suffix}-guest-to-host',
                               ['container', 'exec', evidence.container_id, 'wget', '-T', '10', '-qO-',
                                f'http://{gateway}:{port}/{token}'])
        require(response == token, f'{evidence.container_id} guest-to-host token mismatch')
    run.command(f'{suffix}-gateway', ['container', 'exec', evidence.container_id,
                                      'ping', '-c', '1', '-W', '2', gateway])
    after = stats(run, f'{suffix}-stats-after', evidence.container_id)
    native.assert_counters(before, after, evidence.container_id)


def concurrent_phase(acc: Acceptance) -> None:
    """Checks distinct addresses and independent lifetimes on a shared subnet."""
    run = acc.run
    a = acc.start('concurrent-a', [acc.args.network])
    b = acc.start('concurrent-b', [acc.args.network])
    attachments_a = container_attachments(a.inspect)
    attachments_b = container_attachments(b.inspect)
    ip_a = ipaddress.IPv4Interface(attachments_a[0]['ipv4Address']).ip
    ip_b = ipaddress.IPv4Interface(attachments_b[0]['ipv4Address']).ip
    require(ip_a != ip_b, 'concurrent VMs received the same Apple address')
    require(attachments_a[0]['ipv4Gateway'] == attachments_b[0]['ipv4Gateway'],
            'concurrent VMs did not use the same Apple network gateway')
    token_a = secrets.token_hex(12)
    token_b = secrets.token_hex(12)
    validate_bidirectional(run, a, 'concurrent-a', token_a)
    validate_bidirectional(run, b, 'concurrent-b', token_b)
    acc.stop_delete(a, 'concurrent-a')
    run.command('concurrent-b-after-a-stop', ['container', 'exec', b.container_id,
                                              'ping', '-c', '1', '-W', '2', attachments_b[0]['ipv4Gateway']])
    native.http_get(str(ip_b), 8080, token_b)
    c = acc.start('concurrent-c', [acc.args.network])
    ip_c = ipaddress.IPv4Interface(container_attachments(c.inspect)[0]['ipv4Address']).ip
    require(ip_c != ip_b, 'third VM reused the address of the still-running second VM')
    validate_bidirectional(run, c, 'concurrent-c', secrets.token_hex(12))
    acc.stop_delete(b, 'concurrent-b')
    acc.stop_delete(c, 'concurrent-c')
    run.record('concurrent VMs share one Apple network without lifecycle interference', True)


def multi_nic_phase(acc: Acceptance) -> None:
    """Checks NIC order, routes, explicit selection and partial startup rollback."""
    run = acc.run
    net_a = acc.create_network('a', acc.args.subnet_a)
    net_b = acc.create_network('b', acc.args.subnet_b)
    evidence = acc.start('multinic', [net_a, net_b])
    attachments = explicit_attachments(evidence.inspect, [net_a, net_b])
    require(len(evidence.config['networks']) == 2, 'multi-NIC helper did not configure two interfaces')
    expected = [ipaddress.IPv4Network(acc.args.subnet_a), ipaddress.IPv4Network(acc.args.subnet_b)]
    addresses: list[ipaddress.IPv4Interface] = []
    for index, network in enumerate(expected):
        address = ipaddress.IPv4Interface(attachments[index]['ipv4Address'])
        require(address.ip in network, f'eth{index} Apple address {address.ip} is outside {network}')
        addresses.append(address)
        guest = run.command(f'multinic-eth{index}', ['container', 'exec', evidence.container_id,
                                                    'ip', '-o', '-4', 'addr', 'show', 'dev', f'eth{index}'])
        require(str(address) in guest.split(), f'eth{index} guest address differs from Apple allocation')
        run.command(f'multinic-gateway-{index}', ['container', 'exec', evidence.container_id,
                                                  'ping', '-c', '1', '-W', '2', attachments[index]['ipv4Gateway']])
    routes = run.command('multinic-routes', ['container', 'exec', evidence.container_id, 'ip', '-4', 'route'])
    require(
        len(re.findall(r'^default\s', routes, re.M)) == 1
        and re.search(r'^default .* dev eth0(?:\s|$)', routes, re.M),
        'multi-NIC default route is not exclusively on eth0',
    )
    require(has_connected_route(routes, expected[1], 'eth1'), 'eth1 connected route is missing')
    token = secrets.token_hex(12)
    start_http(run, 'multinic-http-server', evidence.container_id, token)
    for index, address in enumerate(addresses):
        native.http_get(str(address.ip), 8080, token)
        (run.directory / f'multinic-host-to-guest-{index}.txt').write_text(f'{address.ip}:8080 {token}\n')
    acc.stop_delete(evidence, 'multinic')

    bad = acc.create_network('reserved', acc.args.subnet_bad, variant='reserved')
    run.command('reserved-inspect', ['container', 'network', 'inspect', bad])
    # Test explicit selection alone, then rollback after a valid first allocation.
    for suffix, networks in [('reserved', [bad]), ('multinic-partial', [net_a, bad])]:
        bad_id = f'{acc.prefix}-{suffix}'
        acc.created_containers.add(bad_id)
        flags = [flag for name in networks for flag in ('--network', name)]
        result = native.run_command(
            ['container', 'run', '-d', '--name', bad_id, '--runtime', RUNTIME,
             *flags, acc.args.image, *native.guest_keepalive_command()],
            run.directory / f'{suffix}-run.txt', acc.args.boot_timeout)
        require_rejection(result, rf'network {re.escape(bad)} is incompatible with {RUNTIME}',
                          'expected plugin container-network-vmnet, mode nat, and option variant=allocationOnly',
                          'variant reserved')
        require(wait_helper_job_unloaded(bad_id), 'reserved network left a helper job')
        run.record(f'{suffix} startup rejected', True)
        acc.force_delete(bad_id, suffix)
    recovery = acc.start('multinic-recovery', [net_a])
    explicit_attachments(recovery.inspect, [net_a])
    acc.stop_delete(recovery, 'multinic-recovery')
    acc.delete_network(bad, 'reserved')
    acc.delete_network(net_a, 'a')
    acc.delete_network(net_b, 'b')
    run.record('multiple native NICs and partial-allocation rollback', True)


def capture_port_diagnostics(run: native.Run, evidence: ContainerEvidence) -> None:
    """Saves host and guest evidence for a publication failure."""
    commands = {
        'ports-diagnostic-processes': ['container', 'exec', evidence.container_id, 'ps'],
        'ports-diagnostic-listeners': [
            'container', 'exec', evidence.container_id, 'sh', '-c', 'netstat -lnptu 2>/dev/null || true'
        ],
        'ports-diagnostic-apk-socat': [
            'container', 'exec', evidence.container_id, 'sh', '-c', 'cat /tmp/apk-socat.log 2>/dev/null || true'
        ],
        'ports-diagnostic-system-logs': ['container', 'system', 'logs', '--debug', '--last', '5m'],
    }
    for label, argv in commands.items():
        try:
            native.run_command(argv, run.directory / f'{label}.txt', 20)
        except Exception as error:
            (run.directory / f'{label}-capture-error.txt').write_text(f'{error}\n')

    logs = run.directory / 'ports-diagnostic-system-logs.txt'
    if logs.is_file():
        relevant = [
            line for line in logs.read_text(errors='replace').splitlines()
            if evidence.container_id in line
            or 'port forwarder' in line.lower()
            or 'backend - connect' in line.lower()
            or 'socketforwarder' in line.lower()
            or 'local network privacy' in line.lower()
        ]
        (run.directory / 'ports-diagnostic-forwarder-logs.txt').write_text('\n'.join(relevant) + ('\n' if relevant else ''))


def local_network_privacy_denied(run: native.Run) -> bool:
    """Checks collected logs for the macOS backend route denial diagnostic."""
    logs = run.directory / 'ports-diagnostic-forwarder-logs.txt'
    if not logs.is_file():
        return False
    text = logs.read_text(errors='replace').lower()
    return 'backend - connect failed' in text and 'no route to host' in text and 'errno: 65' in text


def require_partial_bind_failure(result: native.Result, first_port: int, occupied: int) -> None:
    """Requires a collision on the reserved port after the first listener bound."""
    require_rejection(result, rf'\baddress already in use on host port {occupied} '
                              rf'after binding host port {first_port}\b')


def port_phase(acc: Acceptance) -> None:
    """Exercises TCP and UDP publication, collision rollback and port reuse."""
    run = acc.run
    tcp_port = free_port(socket.SOCK_STREAM)
    udp_port = free_port(socket.SOCK_DGRAM)
    guest_script = (
        'set -eu; apk add --no-cache socat >/tmp/apk-socat.log 2>&1; '
        'socat TCP4-LISTEN:8080,reuseaddr,fork EXEC:/bin/cat & '
        'socat UDP4-RECVFROM:8081,reuseaddr,fork EXEC:/bin/cat & '
        'while :; do sleep 3600; done'
    )
    evidence = acc.start('ports', [acc.args.network],
                         publishes=[f'127.0.0.1:{tcp_port}:8080/tcp', f'127.0.0.1:{udp_port}:8081/udp'],
                         command=['sh', '-c', guest_script])
    deadline = time.monotonic() + 45
    listeners = ''
    while time.monotonic() < deadline:
        listeners = subprocess.run(
            ['container', 'exec', evidence.container_id, 'sh', '-c', 'netstat -lnptu 2>/dev/null || true'],
            capture_output=True,
            text=True,
            timeout=3,
        ).stdout
        if re.search(r'[:.]8080\s', listeners) and re.search(r'[:.]8081\s', listeners):
            break
        time.sleep(0.25)
    else:
        raise RuntimeError('guest TCP/UDP listeners did not become ready')
    (run.directory / 'ports-guest-listeners.txt').write_text(listeners)

    address = str(ipaddress.IPv4Interface(container_attachments(evidence.inspect)[0]['ipv4Address']).ip)
    tcp_payload = b'native-published-tcp\n'
    udp_payload = b'native-published-udp'
    tcp_echo_address(address, 8080, tcp_payload, description='direct guest TCP echo')
    (run.directory / 'ports-direct-tcp.txt').write_text(f'{address}:8080 direct echo passed\n')
    udp_echo_address(address, 8081, udp_payload, description='direct guest UDP echo')
    (run.directory / 'ports-direct-udp.txt').write_text(f'{address}:8081 direct echo passed\n')
    run.record('direct guest TCP and UDP echo services are reachable', True)

    try:
        tcp_echo(tcp_port, tcp_payload)
        udp_echo(udp_port, udp_payload)
        run.record('published TCP and UDP ports reach native guest', True)
    except Exception:
        capture_port_diagnostics(run, evidence)
        if local_network_privacy_denied(run):
            run.record_blocked(
                'published TCP and UDP ports reach native guest',
                'macOS Local Network Privacy denied the SocketForwarder backend with errno 65',
            )
        else:
            raise
    acc.stop_delete(evidence, 'ports')
    require(bindable(socket.SOCK_STREAM, tcp_port), 'published TCP port was not released')
    require(bindable(socket.SOCK_DGRAM, udp_port), 'published UDP port was not released')

    check_port_rollback(acc)


def check_port_rollback(acc: Acceptance) -> None:
    """Keeps the colliding port reserved until rollback has been observed."""
    run = acc.run
    with reserve_tcp_port() as occupied:
        first_port = free_port(socket.SOCK_STREAM)
        fail_id = f'{acc.prefix}-port-partial'
        acc.created_containers.add(fail_id)
        result = native.run_command(
            ['container', 'run', '-d', '--name', fail_id, '--runtime', RUNTIME, '--network', acc.args.network,
             '--publish', f'127.0.0.1:{first_port}:8082/tcp',
             '--publish', f'127.0.0.1:{occupied}:8083/tcp',
             acc.args.image, *native.guest_keepalive_command()],
            run.directory / 'port-partial-run.txt', acc.args.boot_timeout)
        require_partial_bind_failure(result, first_port, occupied)
        require(wait_helper_job_unloaded(fail_id), 'port collision left a helper job')
        require(bindable(socket.SOCK_STREAM, first_port), 'partial forwarder was not released')
        run.record('partial published-port bootstrap rejected', True)
        acc.force_delete(fail_id, 'port-partial')
    recovery = acc.start('port-recovery', [acc.args.network], publishes=[f'127.0.0.1:{first_port}:8082/tcp'])
    acc.stop_delete(recovery, 'port-recovery')
    run.record('published-port rollback leaves native network reusable', True)


def abnormal_phase(acc: Acceptance) -> None:
    """Checks helper job removal and network reuse after abrupt VMM exit."""
    run = acc.run
    evidence = acc.start('crash', [acc.args.network])
    os.kill(evidence.helper_pid, signal.SIGKILL)
    require(wait_pid_gone(evidence.helper_pid), 'SIGKILLed VMM helper did not exit')
    run.record('abrupt VMM SIGKILL observed', True)
    require(wait_helper_job_unloaded(evidence.container_id),
            'crashed VMM helper launchd job remained loaded')
    run.record('crashed VMM helper launchd job unloaded', True)
    acc.force_delete(evidence.container_id, 'crash')
    recovery = acc.start('crash-recovery', [acc.args.network])
    validate_bidirectional(run, recovery, 'crash-recovery', secrets.token_hex(12))
    acc.stop_delete(recovery, 'crash-recovery')
    run.record('native network is reusable after abrupt VMM death', True)


def run_regressions(args: argparse.Namespace, run: native.Run) -> None:
    """Runs the remaining runtime collectors with individual deadlines."""
    commands = [
        ('runtime-regression', ['scripts/validate_runtime_regression.sh', '--memory-observe-seconds', '0']),
        ('init-regression', ['scripts/validate_init.sh']),
        ('copy-regression', ['scripts/validate_copy.sh']),
        ('volume-regression', ['scripts/validate_volumes.sh']),
        ('unix-socket-regression', ['scripts/validate_unix_sockets.sh']),
        ('virtiofs-regression', ['scripts/validate_virtiofs.sh']),
        ('logs-clean-regression', ['scripts/validate_logs_clean.sh']),
        ('snapshot-regression', ['scripts/validate_snapshot.sh']),
        ('fail-closed-regression', ['scripts/validate_fail_closed.sh']),
    ]
    for name, argv in commands:
        result = native.run_command(argv, run.directory / f'{name}.txt', args.regression_timeout)
        run.record(name, result.code == 0, '' if result.code == 0 else f'exit={result.code}')
        require(result.code == 0, f'{name} failed')


def main() -> int:
    """Archives all acceptance results and fails on blocked or failed checks."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--network', default='default')
    parser.add_argument('--image', default='alpine:3.20')
    parser.add_argument('--subnet-a', default='10.250.40.0/24')
    parser.add_argument('--subnet-b', default='10.250.41.0/24')
    parser.add_argument('--subnet-bad', default='10.250.42.0/24')
    parser.add_argument('--output', type=Path, default=Path('validation-results'))
    parser.add_argument('--timeout', type=float, default=30)
    parser.add_argument('--boot-timeout', type=float, default=90)
    parser.add_argument('--regression-timeout', type=float, default=900)
    parser.add_argument(
        '--skip-regression',
        action='store_true',
        help='skip the final non-superseded regression collectors',
    )
    args = parser.parse_args()
    for value in (args.subnet_a, args.subnet_b, args.subnet_bad):
        network = ipaddress.ip_network(value)
        require(network.version == 4, 'acceptance subnets must be IPv4')
    networks = [
        ipaddress.ip_network(args.subnet_a),
        ipaddress.ip_network(args.subnet_b),
        ipaddress.ip_network(args.subnet_bad),
    ]
    require(all(not a.overlaps(b) for index, a in enumerate(networks) for b in networks[index + 1:]),
            'acceptance subnets must not overlap')
    require(args.timeout > 0 and args.boot_timeout > 0 and args.regression_timeout > 0, 'timeouts must be positive')

    stamp = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%SZ')
    prefix = f'knva-{stamp}-{os.getpid()}'
    directory = args.output.resolve() / f'native-acceptance-{stamp}-{os.getpid()}'
    directory.mkdir(parents=True, exist_ok=False)
    run = native.Run(directory, args.timeout)
    acceptance: Acceptance | None = None
    try:
        require(os.uname().sysname == 'Darwin', 'native vmnet acceptance requires macOS')
        system = json.loads(run.command('system-status', ['container', 'system', 'status', '--format', 'json']))
        install_root = Path(os.environ.get('INSTALL_ROOT') or system['paths']['installRoot'])
        native.validate_install(run, install_root)
        violations = legacy_source_violations()
        (directory / 'legacy-source-violations.txt').write_text('\n'.join(violations) + ('\n' if violations else ''))
        require(not violations, f'legacy packet backend remains in production sources: {violations}')
        run.record('legacy external-helper implementation removed from production path', True)

        acceptance = Acceptance(args, run, system, prefix)
        for name, phase in (
            ('concurrent same-network VMs', concurrent_phase),
            ('multiple native NICs and rollback', multi_nic_phase),
            ('published TCP/UDP ports and rollback', port_phase),
            ('abrupt VMM death and recovery', abnormal_phase),
        ):
            print(f'PHASE: {name}', flush=True)
            phase(acceptance)
        if not args.skip_regression:
            print('PHASE: runtime regression collectors', flush=True)
            run_regressions(args, run)
    except (Exception, KeyboardInterrupt) as error:
        run.record('native vmnet acceptance', False, f'{type(error).__name__}: {error}')
    finally:
        if acceptance is not None:
            try:
                acceptance.close()
            except Exception as error:
                run.record('acceptance cleanup', False, str(error))

    return run.finish(
        'native vmnet: concurrency, multi-NIC, publications, abnormal cleanup, legacy-removal/regression gate',
        blocked=run.blocked, regression_skipped=args.skip_regression,
    )


if __name__ == '__main__':
    raise SystemExit(main())
