import os
import pathlib
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[2] / 'scripts/swift-test.sh'

PASSING = (
    '◇ Test run started.\n'
    '✔ Test example() passed after 0.001 seconds.\n'
    '✔ Test run with 1 test passed after 0.002 seconds.\n'
    "Test Suite 'All tests' passed.\n"
    '\t Executed 3 tests, with 0 failures (0 unexpected) in 0.01 (0.01) seconds\n'
)


class SwiftTestScriptTests(unittest.TestCase):
    """Runs the real scripts/swift-test.sh against a fake `swift` that replays a canned log."""

    def run_script(self, log, exit_code=0):
        with tempfile.TemporaryDirectory() as temporary:
            directory = pathlib.Path(temporary)
            (directory / 'canned.log').write_text(log)
            swift = directory / 'swift'
            swift.write_text('#!/bin/sh\ncat "$FAKE_SWIFT_LOG"\nexit "$FAKE_SWIFT_EXIT"\n')
            swift.chmod(0o755)
            env = dict(os.environ, PATH=f'{directory}{os.pathsep}{os.environ["PATH"]}',
                       MOUTHTYPE_TEST_STALL_SECONDS='0', FAKE_SWIFT_LOG=str(directory / 'canned.log'),
                       FAKE_SWIFT_EXIT=str(exit_code), TMPDIR=temporary)
            return subprocess.run(['bash', str(SCRIPT)], env=env, capture_output=True, text=True, timeout=120)

    def test_complete_passing_log_exits_zero(self):
        result = self.run_script(PASSING)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('Test run with 1 test passed', result.stdout)

    def test_nonzero_swift_exit_fails(self):
        result = self.run_script(PASSING, exit_code=3)
        self.assertEqual(result.returncode, 1)
        self.assertIn('swift test exited 3', result.stderr)

    def test_failure_line_fails_despite_zero_exit(self):
        result = self.run_script(PASSING + '✘ Test broken() failed after 0.001 seconds.\n')
        self.assertEqual(result.returncode, 1)
        self.assertIn('reported a failure', result.stderr)

    def test_failing_target_note_fails_despite_zero_exit(self):
        result = self.run_script(PASSING + 'Note: Some test targets reported failures\n')
        self.assertEqual(result.returncode, 1)
        self.assertIn('failing test targets', result.stderr)

    def test_xctest_failure_count_fails_despite_zero_exit(self):
        result = self.run_script(PASSING + '\t Executed 3 tests, with 2 failures (0 unexpected) in 0.01 (0.01) seconds\n')
        self.assertEqual(result.returncode, 1)
        self.assertIn('XCTest run reported failures', result.stderr)

    def test_run_that_starts_without_a_summary_fails(self):
        result = self.run_script('◇ Test run started.\n◇ Test example() started.\n')
        self.assertEqual(result.returncode, 1)
        self.assertIn('1 Swift Testing runs started but 0 printed a summary', result.stderr)


if __name__ == '__main__':
    unittest.main()
