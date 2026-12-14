"""Checks collector verdicts when command output cannot be captured."""

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

COMMON = Path(__file__).resolve().parents[1] / 'validation_common.sh'


class CaptureTests(unittest.TestCase):
    def check_collector(self, script, expected_status=0, expected_output=None):
        """Runs a collector with an unusable capture path and writable results."""
        with tempfile.TemporaryDirectory() as directory:
            (Path(directory) / 'bad.txt').mkdir()
            for bash in dict.fromkeys(['/bin/bash', shutil.which('bash') or '/bin/bash']):
                with self.subTest(bash=bash):
                    result = subprocess.run(
                        [bash, '-uc', 'source "$1"; RESULT_DIR=$2; ' + script, 'test', COMMON, directory],
                        capture_output=True, text=True, check=False,
                    )
                    self.assertEqual(result.returncode, expected_status, result.stderr)
                    if expected_output:
                        self.assertIn(expected_output, result.stdout)

    def test_capture_failure_is_not_a_command_rejection(self):
        script = '''
            expect_failure bad touch "$RESULT_DIR/started"
            [[ ! -e "$RESULT_DIR/started" && $FAILURES == 1 && $PASSES == 0 ]] || exit 1
            expect_status 1 bad false
            expect_failure good bash -c "exit 125"
            expect_status 1 rejected false
            [[ $FAILURES == 2 && $PASSES == 2 ]]
        '''
        self.check_collector(script)

    def test_required_capture_failure_runs_finish(self):
        script = '''
            finish() { echo "finished with $FAILURES failure"; }
            require_run bad required true
        '''
        self.check_collector(script, expected_status=1, expected_output='finished with 1 failure')
