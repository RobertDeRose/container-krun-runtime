from __future__ import annotations

import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import native_vmnet_acceptance as acceptance


def config_two() -> dict:
    return {
        'networks': [
            {'ipv4Gateway': '10.250.40.1', 'ipv4Mask': '255.255.255.0',
             'macAddress': [2, 0, 0, 0, 0, 1],
             'features': acceptance.native.VMNET_NATIVE_TCP_FEATURES, 'flags': 0},
            {'ipv4Gateway': '10.250.41.1', 'ipv4Mask': '255.255.255.0',
             'macAddress': [2, 0, 0, 0, 0, 2],
             'features': acceptance.native.VMNET_NATIVE_TCP_FEATURES, 'flags': 0},
        ]
    }


def trace_two() -> str:
    return '\n'.join([
        'helper lifecycle [event=helper start] [pid=321] [uid=0] [euid=0]',
        f'helper lifecycle [event=libkrun loaded] [path={acceptance.native.LIBRARY}]',
        'helper lifecycle [event=context created] [default_firmware=disabled]',
        'helper lifecycle [event=native vmnet interface ready] [backend=libkrun-vmnet-shared] '
        '[api=krun_add_net_vmnet_shared] [network_index=0] [features=6531] [flags=0] '
        '[gateway=10.250.40.1] [netmask=255.255.255.0] [guest_dhcp=false] [isolated=true] [vmnet_api=vmnet_start_interface]',
        'helper lifecycle [event=native vmnet interface ready] [backend=libkrun-vmnet-shared] '
        '[api=krun_add_net_vmnet_shared] [network_index=1] [features=6531] [flags=0] '
        '[gateway=10.250.41.1] [netmask=255.255.255.0] [guest_dhcp=false] [isolated=true] [vmnet_api=vmnet_start_interface]',
        'helper lifecycle [event=helper privileges dropped] [pid=321] [uid=502] [euid=502] '
        '[gid=20] [egid=20] [root_regain_blocked=true]',
        'helper lifecycle [event=basic VM configuration complete]',
        'helper lifecycle [event=device configuration complete]',
        'helper lifecycle [event=krun_start_enter start]',
        '',
    ])


class NativeTraceManyTests(unittest.TestCase):
    def test_two_interfaces_are_attested_before_privilege_drop(self) -> None:
        self.assertEqual(acceptance.native_trace_many(trace_two(), config_two(), 502, 20), 321)

    def test_missing_duplicate_or_reordered_interface_fails(self) -> None:
        lines = trace_two().splitlines()
        interface_1 = lines[4]
        variants = [
            '\n'.join(lines[:3] + [lines[4], lines[3]] + lines[5:]),
            '\n'.join(lines[:4] + lines[5:]),
            trace_two() + interface_1 + '\n',
            '\n'.join(lines[:3] + [lines[5], lines[3], lines[4]] + lines[6:]),
        ]
        for value in variants:
            with self.subTest(value=value), self.assertRaises(RuntimeError):
                acceptance.native_trace_many(value, config_two(), 502, 20)

    def test_interface_attestation_must_match_config(self) -> None:
        for old, new in [('network_index=1', 'network_index=2'),
                         ('gateway=10.250.41.1', 'gateway=10.250.99.1'),
                         ('isolated=true', 'isolated=false')]:
            with self.subTest(old=old), self.assertRaises(RuntimeError):
                acceptance.native_trace_many(trace_two().replace(old, new), config_two(), 502, 20)


class HelperJobTests(unittest.TestCase):
    def test_helper_job_matches_runtime_label(self) -> None:
        self.assertEqual(
            acceptance.helper_job('native-acceptance-crash', uid=502),
            'gui/502/com.github.robertderose.container-krun-runtime.vmm.native-acceptance-crash',
        )

    def test_helper_job_replaces_characters_launchd_rejects(self) -> None:
        self.assertEqual(
            acceptance.helper_job('a b/c:d', uid=0),
            'gui/0/com.github.robertderose.container-krun-runtime.vmm.a_b_c_d',
        )


class LegacyRemovalTests(unittest.TestCase):
    def test_legacy_scan_ignores_docs_and_validation_history(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'Sources').mkdir()
            (root / 'plugin').mkdir()
            (root / 'scripts').mkdir()
            (root / 'Sources/native.swift').write_text('krun_add_net_vmnet_shared')
            (root / 'docs').mkdir()
            (root / 'docs/history.md').write_text('vmnet-helper krun_add_net_unixgram')
            (root / 'mise.toml').write_text('native = true')
            (root / 'scripts/install_native_vmnet.sh').write_text('native')
            (root / 'scripts/build_native_libkrun.sh').write_text('native')
            self.assertEqual(acceptance.legacy_source_violations(root), [])

    def test_legacy_scan_rejects_production_backend_references(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'Sources').mkdir()
            (root / 'plugin').mkdir()
            (root / 'scripts').mkdir()
            (root / 'Sources/backend.swift').write_text('vmnet-helper\nkrun_add_net_unixgram\n')
            (root / 'mise.toml').write_text('native')
            (root / 'scripts/install_native_vmnet.sh').write_text('native')
            (root / 'scripts/build_native_libkrun.sh').write_text('native')
            violations = acceptance.legacy_source_violations(root)
            self.assertEqual(len(violations), 2)
            self.assertTrue(all(value.startswith('Sources/backend.swift:') for value in violations))


class RouteValidationTests(unittest.TestCase):
    def test_connected_route_accepts_direct_kernel_route(self) -> None:
        routes = (
            'default via 10.250.40.1 dev eth0\n'
            '10.250.40.0/24 dev eth0 scope link src 10.250.40.2\n'
            '10.250.41.0/24 dev eth1 scope link src 10.250.41.2\n'
        )
        self.assertTrue(
            acceptance.has_connected_route(routes, acceptance.ipaddress.IPv4Network('10.250.41.0/24'), 'eth1')
        )

    def test_connected_route_rejects_wrong_network_or_device(self) -> None:
        routes = '10.250.41.0/24 dev eth1 scope link src 10.250.41.2\n'
        self.assertFalse(
            acceptance.has_connected_route(routes, acceptance.ipaddress.IPv4Network('10.250.42.0/24'), 'eth1')
        )
        self.assertFalse(
            acceptance.has_connected_route(routes, acceptance.ipaddress.IPv4Network('10.250.41.0/24'), 'eth0')
        )


class EchoHelperTests(unittest.TestCase):
    def test_recv_exact_accumulates_tcp_fragments(self) -> None:
        class FragmentedSocket:
            def __init__(self) -> None:
                self.fragments = [b'ab', b'c', b'def']

            def recv(self, _length: int) -> bytes:
                return self.fragments.pop(0) if self.fragments else b''

        self.assertEqual(acceptance.recv_exact(FragmentedSocket(), 6), b'abcdef')

    def test_recv_exact_reports_early_eof_without_padding(self) -> None:
        class ShortSocket:
            def __init__(self) -> None:
                self.fragments = [b'ab', b'']

            def recv(self, _length: int) -> bytes:
                return self.fragments.pop(0)

        self.assertEqual(acceptance.recv_exact(ShortSocket(), 4), b'ab')

    def test_port_phase_checks_direct_echo_before_publication(self) -> None:
        source = Path(acceptance.__file__).read_text()
        direct = source.index("description='direct guest TCP echo'")
        published = source.index('tcp_echo(tcp_port, tcp_payload)')
        diagnostics = source.index('capture_port_diagnostics(run, evidence)')
        self.assertLess(direct, published)
        self.assertGreater(diagnostics, published)


class PortCollisionTests(unittest.TestCase):
    def test_only_second_bind_collision_proves_partial_startup(self):
        result = acceptance.native.Result
        message = 'address already in use on host port 9080 after binding host port 8070'
        acceptance.require_partial_bind_failure(result(1, message), 8070, 9080)
        for failure in (
            result(1, 'Address already in use (errno: 48)'),
            result(1, 'address already in use on host port 8070'),
            result(1, 'address already in use on host port 9080'),
            result(1, message.replace('9080', '9081')),
            result(1, message.replace('8070', '8071')),
            result(124, message, True),
            result(0, message),
        ):
            with self.subTest(failure=failure), self.assertRaises(RuntimeError):
                acceptance.require_partial_bind_failure(failure, 8070, 9080)


class PortPrivacyDiagnosisTests(unittest.TestCase):
    def test_errno_65_backend_failure_is_identified_as_local_network_privacy(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            run = type('Run', (), {'directory': Path(directory)})()
            (run.directory / 'ports-diagnostic-forwarder-logs.txt').write_text(
                'backend - connect failed: No route to host) (errno: 65)\n'
            )
            self.assertTrue(acceptance.local_network_privacy_denied(run))

    def test_unrelated_forwarder_error_is_not_misdiagnosed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            run = type('Run', (), {'directory': Path(directory)})()
            (run.directory / 'ports-diagnostic-forwarder-logs.txt').write_text(
                'backend - connect failed: Connection refused) (errno: 61)\n'
            )
            self.assertFalse(acceptance.local_network_privacy_denied(run))


class BlockedPhaseTests(unittest.TestCase):
    def test_record_blocked_is_not_written_as_pass_or_fail(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            run = type('Run', (), {'directory': Path(directory), 'results': []})()
            acceptance.record_blocked(run, 'published ports', 'platform privacy denial')
            self.assertEqual(run.results, ['BLOCKED: published ports: platform privacy denial'])
            self.assertEqual((run.directory / 'results.txt').read_text(),
                             'BLOCKED: published ports: platform privacy denial\n')

    def test_blocked_results_keep_summary_unsuccessful_and_exit_nonzero(self) -> None:
        source = Path(acceptance.__file__).read_text()
        self.assertIn("blocked = any(line.startswith('BLOCKED:')", source)
        self.assertIn("'success': not failed and not blocked", source)
        self.assertIn('return int(failed or blocked)', source)

    def test_privacy_block_does_not_abort_before_abnormal_phase(self) -> None:
        source = Path(acceptance.__file__).read_text()
        privacy = source.index('if local_network_privacy_denied(run):')
        block = source.index('record_blocked(', privacy)
        alternate_error = source.index('else:', block)
        cleanup = source.index("acc.stop_delete(evidence, 'ports')", alternate_error)
        abnormal = source.index('def abnormal_phase', cleanup)
        self.assertNotIn('raise', source[block:alternate_error])
        self.assertLess(block, cleanup)
        self.assertLess(cleanup, abnormal)


class LocalNetworkPrivacyTests(unittest.TestCase):
    def test_runtime_triggers_local_network_privacy_before_forwarders(self) -> None:
        root = Path(acceptance.__file__).resolve().parents[1]
        runtime = (root / 'Sources/KrunRuntimeCore/KrunNetworkResources.swift').read_text()
        trigger = runtime.index('KrunLocalNetworkPrivacy.trigger()')
        forwarder = runtime.index('TCPForwarder(', trigger)
        self.assertLess(trigger, forwarder)
        self.assertIn('local network privacy trigger attempted', runtime)

    def test_local_network_privacy_uses_tn3179_link_local_probe(self) -> None:
        root = Path(acceptance.__file__).resolve().parents[1]
        source = (root / 'Sources/KrunRuntimeCore/KrunLocalNetworkPrivacy.swift').read_text()
        self.assertIn('AF_INET6', source)
        self.assertIn('SOCK_DGRAM', source)
        self.assertIn('getifaddrs', source)
        self.assertIn('sin6_port = UInt16(9).bigEndian', source)
        self.assertIn('connect(socketFD', source)


class AcceptanceShapeTests(unittest.TestCase):
    def test_container_attachments_requires_live_networks(self) -> None:
        good = [{'status': {'networks': [{'ipv4Address': '10.0.0.2/24'}]}}]
        self.assertEqual(len(acceptance.container_attachments(good)), 1)
        for bad in ([], [{}, {}], [{'status': {'networks': []}}]):
            with self.subTest(bad=bad), self.assertRaises(RuntimeError):
                acceptance.container_attachments(bad)

    def test_explicit_networks_require_saved_and_live_ids_in_order(self):
        def inspected(saved, live):
            return [{'configuration': {'networks': [{'network': name} for name in saved]},
                     'status': {'networks': [{'network': name} for name in live]}}]

        for expected in (['a'], ['a', 'b']):
            live = acceptance.explicit_attachments(inspected(expected, expected), expected)
            self.assertEqual([item['network'] for item in live], expected)
            for actual in (['b'], ['b', 'a'], ['a', 'b', 'c']):
                with self.subTest(expected=expected, actual=actual):
                    with self.assertRaisesRegex(RuntimeError, 'live network'):
                        acceptance.explicit_attachments(inspected(expected, actual), expected)
                    with self.assertRaisesRegex(RuntimeError, 'saved network'):
                        acceptance.explicit_attachments(inspected(actual, expected), expected)

    def test_regression_set_does_not_call_superseded_helper_specific_network_scripts(self) -> None:
        run = Mock(directory=Path('.'))
        with patch.object(acceptance.native, 'run_command', return_value=acceptance.native.Result(0, '')) as command:
            acceptance.run_regressions(Mock(regression_timeout=1), run)
        self.assertCountEqual(
            [Path(call.args[0][0]).name for call in command.call_args_list],
            [f'validate_{name}.sh' for name in ('runtime_regression', 'init', 'copy', 'volumes',
                                               'unix_sockets', 'virtiofs', 'logs_clean', 'snapshot', 'fail_closed')],
        )


class CleanupTests(unittest.TestCase):
    def test_missing_evidence_directory_does_not_prevent_deletion(self):
        with tempfile.TemporaryDirectory() as directory:
            acc = acceptance.Acceptance.__new__(acceptance.Acceptance)
            acc.run = acceptance.native.Run(Path(directory) / 'missing', 1)
            acc.observer = Mock()
            acc.created_containers = {'first', 'second'}
            acc.created_networks = {'one', 'two'}
            with (patch.object(acceptance.subprocess, 'Popen') as spawn, patch('builtins.print')):
                spawn.return_value.wait.return_value = 0
                with self.assertRaises(OSError):
                    acc.close()
            self.assertEqual([call.args[0] for call in spawn.call_args_list], [
                ['container', 'delete', '--force', 'first'],
                ['container', 'delete', '--force', 'second'],
                ['container', 'network', 'delete', 'one'],
                ['container', 'network', 'delete', 'two'],
            ])
            acc.observer.close.assert_called_once()

    def test_unrelated_failure_or_timeout_is_not_a_rejection(self):
        for result in (acceptance.native.Result(124, 'reserved', True),
                       acceptance.native.Result(1, 'command failed'),
                       acceptance.native.Result(0, 'reserved')):
            with self.assertRaises(RuntimeError):
                acceptance.require_rejection(result, 'reserved')

    def test_close_reports_cleanup_failures_and_attempts_all_resources(self):
        with tempfile.TemporaryDirectory() as directory:
            acc = acceptance.Acceptance.__new__(acceptance.Acceptance)
            acc.run = acceptance.native.Run(Path(directory), 1)
            acc.observer = Mock()
            acc.created_containers = {'first', 'second'}
            acc.created_networks = {'network'}
            with patch.object(acceptance.native, 'run_command',
                              return_value=acceptance.native.Result(124, '', True)) as command:
                with patch('builtins.print'):
                    acc.close()
            self.assertEqual(command.call_count, 3)
            self.assertEqual(acc.created_containers, {'first', 'second'})
            self.assertEqual(acc.created_networks, {'network'})
            self.assertIn('FAIL: all acceptance resources removed', acc.run.results)
            acc.observer.close.assert_called_once()

    def test_force_delete_only_forgets_confirmed_absence(self):
        acc = acceptance.Acceptance.__new__(acceptance.Acceptance)
        acc.run = Mock(directory=Path('.'))
        result = acceptance.native.Result
        absent = result(1, 'Error: container not found: example\n')
        timeout = result(124, '', True)
        for delete, inspect in [(timeout, timeout), (timeout, absent), (result(0, ''), timeout),
                                (result(1, 'failed'), absent), (result(0, ''), result(1, 'service unavailable')),
                                (result(0, ''), result(1, 'container not found: example-other'))]:
            acc.created_containers = {'example'}
            with patch.object(acceptance.native, 'run_command', side_effect=[delete, inspect]):
                with self.assertRaises(RuntimeError):
                    acc.force_delete('example', 'test')
            self.assertEqual(acc.created_containers, {'example'})
        with (patch.object(acceptance.native, 'run_command', side_effect=[result(0, ''), absent]),
              patch.object(acceptance, 'wait_helper_job_unloaded', return_value=True)):
            acc.force_delete('example', 'test')
        self.assertEqual(acc.created_containers, set())

    def test_cleanup_does_not_forget_a_loaded_helper(self):
        acc = acceptance.Acceptance.__new__(acceptance.Acceptance)
        acc.observer = Mock()
        acc.created_containers = {'example'}
        acc.created_networks = set()
        results = [acceptance.native.Result(0, ''),
                   acceptance.native.Result(1, 'container not found: example')]
        with (tempfile.TemporaryDirectory() as directory,
              patch.object(acceptance.native, 'run_command', side_effect=results),
              patch.object(acceptance, 'wait_helper_job_unloaded', return_value=False),
              patch('builtins.print')):
            acc.run = acceptance.native.Run(Path(directory), 1)
            acc.close()
        self.assertEqual(acc.created_containers, {'example'})
        self.assertIn('FAIL: all acceptance resources removed', acc.run.results)
        acc.observer.close.assert_called_once()

    def test_cleanup_finalizes_observer_when_reporting_fails(self):
        acc = acceptance.Acceptance.__new__(acceptance.Acceptance)
        acc.observer = Mock()
        acc.created_containers = set()
        acc.created_networks = set()
        acc.run = Mock()
        acc.run.record.side_effect = OSError('results unavailable')
        with self.assertRaisesRegex(OSError, 'results unavailable'):
            acc.close()
        acc.observer.close.assert_called_once()

    def test_failed_result_write_does_not_interrupt_remaining_deletions(self):
        acc = acceptance.Acceptance.__new__(acceptance.Acceptance)
        acc.observer = Mock()
        acc.created_containers = {'first', 'second'}
        acc.created_networks = {'one', 'two'}
        acc.run = Mock()
        acc.force_delete = Mock(side_effect=RuntimeError('container busy'))
        acc.delete_network = Mock(side_effect=RuntimeError('network busy'))
        acc.run.record.side_effect = OSError('results unavailable')
        with self.assertRaisesRegex(OSError, 'results unavailable'):
            acc.close()
        self.assertEqual([call.args[0] for call in acc.force_delete.call_args_list], ['first', 'second'])
        self.assertEqual([call.args[0] for call in acc.delete_network.call_args_list], ['one', 'two'])
        acc.observer.close.assert_called_once()


if __name__ == '__main__':
    unittest.main()
