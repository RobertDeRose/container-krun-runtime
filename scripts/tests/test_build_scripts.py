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

    def test_unmarked_destination_is_preserved(self):
        destination = self.root / 'libexec/container-plugins/container-krun-runtime'
        destination.mkdir(parents=True)
        # Run an isolated copy with no path to sudo or the global helper.
        setup = self.root / 'setup.sh'
        source = SETUP.read_text().replace('/usr/bin/sudo', '/usr/bin/false')
        for path in ('/Library/PrivilegedHelperTools', '/private/etc/sudoers.d'):
            source = source.replace(path, str(self.root / 'private'))
        setup.write_text(source)
        for command, value in [('uname', '[[ "$1" == -m ]] && echo arm64 || echo Darwin'),
                               ('sw_vers', 'echo 26'), ('id', 'echo 501')]:
            stub = self.root / command
            stub.write_text(f'#!/bin/bash\n{value}\n')
            stub.chmod(0o755)
        result = subprocess.run(['/bin/bash', setup, '--prefix', self.root, '--uninstall'],
                                text=True, capture_output=True, env=self.env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Refusing to replace', result.stderr)
        self.assertTrue(destination.exists())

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
