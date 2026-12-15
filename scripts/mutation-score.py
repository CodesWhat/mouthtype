#!/usr/bin/env python3
"""Combine the per-file Muter JSON reports from one mutation run into a single score.

The mutation workflow runs one Muter job per file and uploads each as the artifact `mutation-report-<file>`. Downloaded with
a `mutation-report-*` pattern, each lands in its own directory under REPORTS_DIR, holding a timestamped run directory with
`muter-report.json`. This sums killed and total mutants across files, writes mutation-score.json and appends a table to
$GITHUB_STEP_SUMMARY when that is set. Reporting only: a missing or unreadable report is listed and left out of the totals,
and the exit status is 0 either way.

Usage: scripts/mutation-score.py --reports DIR --files A,B,... [--output mutation-score.json]
"""
import argparse
import json
import os
import pathlib
import sys

ARTIFACT_PREFIX = 'mutation-report-'
REPORT_NAME = 'muter-report.json'
# Muter's TestSuiteOutcome.isKilled: failed, runtimeError and timeout. Ignored mutants (muter:disable) are not counted.
KILLED_OUTCOMES = {'failed', 'runtimeError', 'timeout'}


def count_mutants(report):
    """Return (killed, total) for one parsed Muter JSON report."""
    if isinstance(report.get('totalAppliedMutationOperators'), int) and isinstance(report.get('numberOfKilledMutants'), int):
        return report['numberOfKilledMutants'], report['totalAppliedMutationOperators']
    killed = total = 0
    for file_report in report.get('fileReports', []):
        for applied in file_report.get('appliedOperators', []):
            outcome = applied.get('testSuiteOutcome')
            if outcome == 'ignored':
                continue
            total += 1
            if outcome in KILLED_OUTCOMES:
                killed += 1
    return killed, total


def find_report(directory):
    """The newest muter-report.json under an artifact directory, or None."""
    if not directory.is_dir():
        return None
    candidates = sorted(directory.rglob(REPORT_NAME))
    return candidates[-1] if candidates else None


def combine(reports_dir, files):
    per_file = {}
    missing = []
    killed_sum = total_sum = 0
    for name in files:
        path = find_report(pathlib.Path(reports_dir) / (ARTIFACT_PREFIX + name))
        try:
            killed, total = count_mutants(json.loads(path.read_text(encoding='utf-8'))) if path else (None, None)
        except (OSError, ValueError, AttributeError):
            killed = total = None
        if killed is None:
            missing.append(name)
            continue
        per_file[name] = {
            'killed': killed,
            'total': total,
            'score_pct': round(100 * killed / total, 2) if total else None,
        }
        killed_sum += killed
        total_sum += total
    return {
        'score_pct': round(100 * killed_sum / total_sum, 2) if total_sum else None,
        'killed': killed_sum,
        'total': total_sum,
        'per_file': per_file,
        'missing': missing,
        'run_id': os.environ.get('GITHUB_RUN_ID', ''),
    }


def percent(value):
    return 'n/a' if value is None else f'{value:.2f}%'


def summary_markdown(result):
    lines = ['## Mutation score', '', '| File | Killed | Total | Score |', '| --- | ---: | ---: | ---: |']
    for name, row in result['per_file'].items():
        lines.append(f"| {name} | {row['killed']} | {row['total']} | {percent(row['score_pct'])} |")
    for name in result['missing']:
        lines.append(f'| {name} | missing | missing | missing |')
    lines.append(f"| **Combined** | **{result['killed']}** | **{result['total']}** | **{percent(result['score_pct'])}** |")
    if result['missing']:
        lines += ['', 'Left out of the combined score: ' + ', '.join(result['missing']) + '.']
    return '\n'.join(lines) + '\n'


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--reports', required=True, help='directory holding the downloaded mutation-report-* artifacts')
    parser.add_argument('--files', required=True, help='comma-separated file names the matrix ran')
    parser.add_argument('--output', default='mutation-score.json')
    args = parser.parse_args(argv)

    files = [name for name in args.files.split(',') if name]
    result = combine(args.reports, files)
    pathlib.Path(args.output).write_text(json.dumps(result, indent=2) + '\n', encoding='utf-8')
    markdown = summary_markdown(result)
    summary = os.environ.get('GITHUB_STEP_SUMMARY')
    if summary:
        with open(summary, 'a', encoding='utf-8') as handle:
            handle.write(markdown)
    sys.stdout.write(markdown)
    return 0


if __name__ == '__main__':
    sys.exit(main())
