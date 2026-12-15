import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
import unittest
import unittest.mock

SCRIPT = Path(__file__).resolve().parents[2] / 'scripts/mutation-score.py'
spec = importlib.util.spec_from_file_location('mutation_score', SCRIPT)
score = importlib.util.module_from_spec(spec)
spec.loader.exec_module(score)


def totals_report(killed, total):
    return {'totalAppliedMutationOperators': total, 'numberOfKilledMutants': killed, 'fileReports': []}


def operators_report(*outcomes, name='A'):
    return {'fileReports': [{'fileName': f'{name}.swift', 'appliedOperators': [{'testSuiteOutcome': o} for o in outcomes]}]}


def outcomes_for(name, killed, total):
    return operators_report(*(['failed'] * killed + ['passed'] * (total - killed)), name=name)


class MutationScoreTests(unittest.TestCase):
    def setUp(self):
        self._temp = tempfile.TemporaryDirectory()
        self.addCleanup(self._temp.cleanup)
        self.root = Path(self._temp.name)
        self.reports = self.root / 'reports'

    def write_report(self, name, report, run='20261214T000000Z-1'):
        directory = self.reports / f'mutation-report-{name}' / run
        directory.mkdir(parents=True)
        (directory / 'muter-report.json').write_text(json.dumps(report), encoding='utf-8')

    def test_counts_from_totals_when_there_are_no_operators(self):
        self.assertEqual(score.count_mutants(totals_report(3, 4)), (3, 4))

    def test_operators_win_over_disagreeing_totals(self):
        report = operators_report('failed', 'passed', 'buildError')
        report.update(totalAppliedMutationOperators=3, numberOfKilledMutants=2)
        self.assertEqual(score.count_mutants(report), (1, 2))

    def test_build_error_leaves_the_denominator(self):
        self.assertEqual(score.count_mutants(operators_report('failed', 'passed', 'buildError')), (1, 2))

    def test_timeout_is_not_a_kill(self):
        self.assertEqual(score.count_mutants(operators_report('timeout', 'failed')), (1, 2))

    def test_counts_from_applied_operators(self):
        report = operators_report('failed', 'passed', 'timeout', 'runtimeError', 'ignored', 'buildError')
        self.assertEqual(score.count_mutants(report), (2, 5))

    def test_sums_files_and_lists_missing(self):
        self.write_report('TextScan', outcomes_for('TextScan', 8, 10))
        self.write_report('PhraseMatcher', outcomes_for('PhraseMatcher', 1, 2))
        result = score.combine(self.reports, ['TextScan', 'PhraseMatcher', 'SlashCommands'])
        self.assertEqual((result['killed'], result['total'], result['score_pct']), (9, 12, 75.0))
        self.assertEqual(result['missing'], ['SlashCommands'])
        self.assertEqual(result['per_file']['PhraseMatcher']['score_pct'], 50.0)
        self.assertNotIn('SlashCommands', result['per_file'])

    def test_single_artifact_flat_layout_is_found(self):
        directory = self.reports / '20261214T000000Z-1'
        directory.mkdir(parents=True)
        report = operators_report('failed', 'passed', 'buildError', name='PhraseMatcher')
        (directory / 'muter-report.json').write_text(json.dumps(report), encoding='utf-8')
        result = score.combine(self.reports, ['PhraseMatcher', 'TextScan'])
        self.assertEqual(result['per_file']['PhraseMatcher'], {'killed': 1, 'total': 2, 'score_pct': 50.0})
        self.assertEqual(result['missing'], ['TextScan'])

    def test_file_name_beats_directory_name(self):
        self.write_report('TextScan', outcomes_for('PhraseMatcher', 1, 2))
        result = score.combine(self.reports, ['TextScan', 'PhraseMatcher'])
        self.assertEqual(result['missing'], ['TextScan'])
        self.assertEqual(result['per_file']['PhraseMatcher']['total'], 2)

    def test_directory_name_is_the_fallback_without_a_file_name(self):
        self.write_report('TextScan', totals_report(2, 4))
        result = score.combine(self.reports, ['TextScan'])
        self.assertEqual(result['per_file']['TextScan'], {'killed': 2, 'total': 4, 'score_pct': 50.0})

    def test_newest_report_for_a_file_wins(self):
        self.write_report('TextScan', outcomes_for('TextScan', 1, 4), run='20261214T000000Z-1')
        self.write_report('TextScan', outcomes_for('TextScan', 3, 4), run='20261215T000000Z-1')
        result = score.combine(self.reports, ['TextScan'])
        self.assertEqual(result['per_file']['TextScan']['killed'], 3)

    def test_unreadable_report_counts_as_missing(self):
        directory = self.reports / 'mutation-report-TextScan'
        directory.mkdir(parents=True)
        (directory / 'muter-report.json').write_text('not json', encoding='utf-8')
        result = score.combine(self.reports, ['TextScan'])
        self.assertEqual(result['missing'], ['TextScan'])
        self.assertIsNone(result['score_pct'])

    def test_main_writes_json_and_summary(self):
        self.write_report('TextScan', outcomes_for('TextScan', 2, 4))
        output = self.root / 'mutation-score.json'
        summary = self.root / 'summary.md'
        env = {'GITHUB_STEP_SUMMARY': str(summary), 'GITHUB_RUN_ID': '42'}
        with unittest.mock.patch.dict(os.environ, env), contextlib.redirect_stdout(io.StringIO()):
            status = score.main(['--reports', str(self.reports), '--files', 'TextScan,SpokenCommands', '--output', str(output)])
        self.assertEqual(status, 0)
        written = json.loads(output.read_text(encoding='utf-8'))
        self.assertEqual((written['score_pct'], written['killed'], written['total'], written['run_id']), (50.0, 2, 4, '42'))
        self.assertEqual(written['per_file'], {'TextScan': {'killed': 2, 'total': 4, 'score_pct': 50.0}})
        text = summary.read_text(encoding='utf-8')
        self.assertIn('| TextScan | 2 | 4 | 50.00% |', text)
        self.assertIn('| SpokenCommands | missing | missing | missing |', text)
        self.assertIn('**50.00%**', text)


if __name__ == '__main__':
    unittest.main()
