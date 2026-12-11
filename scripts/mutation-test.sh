#!/bin/bash
# Runs Muter against the MouthtypeCore text and pipeline files, using muter.conf.yml for the test command.
# Mutation runs are slow (one rebuild and test run per mutant), so they run in CI (.github/workflows/mutation.yml), not on a Mac
# you're working on. Pass file paths to limit a run to those files, for example a one-file smoke check.
# Usage: scripts/mutation-test.sh [--output-dir DIR] [file.swift ...]
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
out_dir="$root/mutation-reports"
if [ "${1:-}" = "--output-dir" ]; then
  out_dir="$2"
  shift 2
fi

if [ "$#" -gt 0 ]; then
  files="$(IFS=,; echo "$*")"
else
  base="Sources/MouthtypeCore/Text"
  files="$base/TextScan.swift,$base/PhraseMatcher.swift,$base/DictionaryReplacer.swift,$base/SlashCommands.swift,$base/SpokenCommands.swift,$base/SnippetExpander.swift"
fi

mkdir -p "$out_dir"
cd "$root"
# One run, JSON report. Muter writes a single format per run, and a second run for HTML would double the hours, so HTML is left out.
# --skip-coverage because the filtered run already proves the suites pass.
muter run --configuration muter.conf.yml --skip-coverage --skip-update-check --files-to-mutate "$files" --format json --output "$out_dir/muter-report.json"
