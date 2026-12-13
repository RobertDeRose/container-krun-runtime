"""Exercises build and install decisions in disposable, unprivileged fixtures."""

import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[2]
SETUP = ROOT / 'scripts/setup.sh'


class BuildScriptsTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.env = dict(os.environ, PATH=f'{self.root}:/usr/bin:/bin:/usr/sbin')
        self.env.pop('INSTALL_ROOT', None)

    def setup_prefix(self, *args):
        return subprocess.check_output([SETUP, '--print-prefix', *args], env=self.env, text=True).strip()

    @unittest.skipUnless(sys.platform == 'darwin', 'setup uses macOS realpath')
    def test_symlink_mise_shim_and_explicit_override(self):
        target = self.root / 'install/bin/container'
        target.parent.mkdir(parents=True)
        target.touch(mode=0o755)
        container = self.root / 'container'
        container.symlink_to(target)
        self.assertEqual(self.setup_prefix(), str(target.parent.parent))
        container.unlink()
        mise = self.root / 'mise'
        mise.write_text(f'#!/bin/bash\n[[ "$*" == "which container" ]] && echo "{target}"\n')
        mise.chmod(0o755)
        container.symlink_to(mise)
        self.assertEqual(self.setup_prefix(), str(target.parent.parent))
        self.env['INSTALL_ROOT'] = '/custom'
        self.assertEqual(self.setup_prefix(), '/custom')
        self.assertEqual(self.setup_prefix('--prefix', '/override'), '/override')

    def isolated_setup(self, sudo='/usr/bin/false'):
        """Returns a setup copy that cannot touch the installed helper or invoke real sudo."""
        setup = self.root / 'cli/setup.sh'
        setup.parent.mkdir()
        source = SETUP.read_text().replace('/usr/bin/sudo', sudo)
        for path in ('/Library/PrivilegedHelperTools', '/private/etc/sudoers.d'):
            source = source.replace(path, str(self.root / 'private'))
        setup.write_text(source)
        for command, value in [('uname', '[[ "$1" == -m ]] && echo arm64 || echo Darwin'),
                               ('sw_vers', 'echo 26'), ('id', 'echo 501')]:
            stub = self.root / command
            stub.write_text(f'#!/bin/bash\n{value}\n')
            stub.chmod(0o755)
        return setup

    def test_unmarked_destination_is_preserved(self):
        destination = self.root / 'libexec/container-plugins/container-krun-runtime'
        destination.mkdir(parents=True)
        setup = self.isolated_setup()
        result = subprocess.run(['/bin/bash', setup, '--prefix', self.root, '--uninstall'],
                                text=True, capture_output=True, env=self.env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Refusing to replace', result.stderr)
        self.assertTrue(destination.exists())

    @unittest.skipIf(os.getuid() == 0, 'requires unprivileged directory access checks')
    def test_setup_checks_both_parent_and_existing_plugin_before_replacement(self):
        name = 'container-krun-runtime'
        for folder in ('bin', 'share', 'lib'):
            (self.root / folder).mkdir()
        for file in (f'.{name}', 'config.toml', f'bin/{name}', 'bin/container-krun-vmm-helper', 'lib/libkrun.dylib'):
            (self.root / file).touch(mode=0o755)
        sudo = self.root / 'fake-sudo'
        sudo.write_text('''#!/bin/bash
echo "$1" >> "$LOG"
chmod u+w "$PLUGIN_PARENT"
if [[ "$1" == rm && -d "$4" ]]; then chmod u+w "$4"; fi
exec "$@"
''')
        sudo.chmod(0o755)
        setup = self.isolated_setup(sudo.name)
        plugin = self.root / 'libexec/container-plugins' / name
        log = self.root / 'sudo.log'
        env = dict(self.env, LOG=str(log), PLUGIN_PARENT=str(plugin.parent))
        command = ['/bin/bash', setup, '--prefix', self.root, '--no-network']
        for _ in range(2):  # Fresh install and writable upgrade.
            subprocess.run(command, env=env, capture_output=True, check=True)
        self.assertFalse(log.exists())
        for readonly in (plugin.parent, plugin):
            with self.subTest(readonly=readonly):
                readonly.chmod(0o555)
                try:
                    subprocess.run(command, env=env, capture_output=True, check=True)
                    self.assertIn('rm', log.read_text().splitlines())
                    self.assertFalse(list(plugin.parent.glob('*.previous')))
                finally:
                    for folder in [plugin.parent, *plugin.parent.iterdir()]:
                        folder.chmod(0o755)
                log.unlink()
        plugin.chmod(0o555)
        try:
            subprocess.run([*command, '--uninstall'], env=env, capture_output=True, check=True)
            self.assertFalse(plugin.exists())
        finally:
            if plugin.exists():
                plugin.chmod(0o755)

    def test_raw_and_signed_provenance_are_distinct(self):
        raw, signed, manifest = [self.root / name for name in ('raw', 'signed', 'manifest')]
        raw.write_bytes(b'raw library')
        signed.write_bytes(b'staged library')
        manifest.write_text(f'source_build_sha256={hashlib.sha256(raw.read_bytes()).hexdigest()}\n'
                            f'sha256={hashlib.sha256(signed.read_bytes()).hexdigest()}\n')
        for file, key, success in [(raw, 'source_build_sha256', True), (signed, 'sha256', True),
                                   (raw, 'sha256', False), (signed, 'source_build_sha256', False)]:
            result = subprocess.run(['/bin/bash', '-c', 'source scripts/libkrun_config.sh; '
                                     'verify_libkrun_hash "$1" "$2" "$3"', 'test', file, manifest, key],
                                    cwd=ROOT, capture_output=True)
            self.assertEqual(result.returncode == 0, success)

    def test_swiftpm_owns_incremental_build_decisions(self):
        tasks = tomllib.loads((ROOT / 'mise.toml').read_text())['tasks']
        for name in ('build', 'release:build'):
            self.assertNotIn('sources', tasks[name])
            self.assertIn('swift build', tasks[name]['run'])
