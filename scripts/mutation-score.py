#!/usr/bin/env python3
"""Combine the per-file Muter JSON reports from one mutation run into a single score.

The mutation workflow runs one Muter job per file and uploads each as the artifact `mutation-report-<file>`. Where a report
lands under REPORTS_DIR depends on how many artifacts matched: several each get a `mutation-report-<file>` directory, a
single one is extracted straight into REPORTS_DIR. So this finds every `muter-report.json` under the directory and attributes
each to a file by the report's own `fileReports[].fileName`, falling back to the artifact directory name only when no file name
matches. Scoring follows Muter 17: a mutant is killed on `failed` or `runtimeError` (a timeout is not a kill) and build errors
leave the denominator. This sums killed and total mutants across files, writes mutation-score.json and appends a table to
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
# Muter 17 mutationScore(from:): killed is failed or runtimeError, the denominator is every outcome except buildError.
KILLED_OUTCOMES = {'failed', 'runtimeError'}
EXCLUDED_OUTCOMES = {'buildError'}


def count_operators(file_reports):
    """Return (killed, total) over the appliedOperators of the given fileReports."""
    killed = total = 0
    for file_report in file_reports:
        for applied in file_report.get('appliedOperators', []):
            outcome = applied.get('testSuiteOutcome')
            if outcome in EXCLUDED_OUTCOMES:
                continue
            total += 1
            if outcome in KILLED_OUTCOMES:
                killed += 1
    return killed, total


def has_operators(file_reports):
    return any(file_report.get('appliedOperators') for file_report in file_reports)


def count_mutants(report):
    """Return (killed, total) for one parsed Muter JSON report.

    The per-operator outcomes win over the top-level totals, which count build errors and can disagree with the score.
    """
    file_reports = report.get('fileReports') or []
    if has_operators(file_reports):
        return count_operators(file_reports)
    if isinstance(report.get('totalAppliedMutationOperators'), int) and isinstance(report.get('numberOfKilledMutants'), int):
        return report['numberOfKilledMutants'], report['totalAppliedMutationOperators']
    return 0, 0


def swift_name(file_name):
    return file_name[:-len('.swift')] if file_name.endswith('.swift') else file_name


def artifact_name(reports_dir, path):
    """The file name from a `mutation-report-<file>` directory above the report, or None."""
    for part in path.relative_to(reports_dir).parts[:-1]:
        if part.startswith(ARTIFACT_PREFIX):
            return part[len(ARTIFACT_PREFIX):]
    return None


def discover(reports_dir, files):
    """Map each wanted file name to (killed, total) from the newest report that names it."""
    reports_dir = pathlib.Path(reports_dir)
    found = {}
    if not reports_dir.is_dir():
        return found
    for path in sorted(reports_dir.rglob(REPORT_NAME)):
        try:
            report = json.loads(path.read_text(encoding='utf-8'))
            file_reports = report.get('fileReports') or []
            by_name = {}
            for file_report in file_reports:
                name = swift_name(pathlib.PurePosixPath(file_report.get('fileName') or '').name)
                if name in files:
                    by_name.setdefault(name, []).append(file_report)
            if by_name:
                for name, matched in by_name.items():
                    found[name] = count_operators(matched) if has_operators(matched) else count_mutants(report)
                continue
            fallback = artifact_name(reports_dir, path)
            if fallback in files:
                found[fallback] = count_mutants(report)
        except (OSError, ValueError, AttributeError, TypeError):
            continue
    return found


def combine(reports_dir, files):
    per_file = {}
    missing = []
    killed_sum = total_sum = 0
    found = discover(reports_dir, set(files))
    for name in files:
        if name not in found:
            missing.append(name)
            continue
        killed, total = found[name]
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
