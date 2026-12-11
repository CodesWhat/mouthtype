#!/bin/bash
# Runs Muter against the MouthtypeCore text and pipeline files with the checked-in muter.conf.yml.
# Mutation runs are slow (one rebuild and test run per mutant), so they run in CI (.github/workflows/mutation.yml), not on a Mac
# you're working on. Pass file paths (under Sources/, inside this repo) to limit a run to those files, for example a one-file smoke check.
#
# Each mutant runs the whole MouthtypeCoreTests target (see muter.conf.yml), so any test that covers a mutant can kill it.
# Each run writes into a fresh timestamped subdirectory of --output-dir (default mutation-reports/), so a report left by an
# earlier run can never pass the check at the end.
# Usage: scripts/mutation-test.sh [--output-dir DIR] [file.swift ...]
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

# realpath where it exists (macOS 13+), otherwise Python. Resolves symlinks and any .. in the path.
resolve() {
  if command -v realpath >/dev/null 2>&1; then
    realpath "$1"
  else
    python3 -I -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$1"
  fi
}

out_base="$root/mutation-reports"
if [ "${1:-}" = "--output-dir" ]; then
  if [ "$#" -lt 2 ]; then
    echo "mutation-test: --output-dir needs a directory" >&2
    exit 2
  fi
  out_base="$2"
  shift 2
fi
# Absolute before any cd, so a relative path means the caller's directory.
case "$out_base" in
  /*) ;;
  *) out_base="$PWD/$out_base" ;;
esac
mkdir -p "$out_base"
# mkdir without -p fails if the directory already exists, so every run gets a directory of its own.
out_dir="$(resolve "$out_base")/$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir "$out_dir"

files=()
if [ "$#" -gt 0 ]; then
  for arg in "$@"; do
    case "$arg" in
      /*) candidate="$arg" ;;
      *) candidate="$PWD/$arg" ;;
    esac
    if [ ! -f "$candidate" ]; then
      echo "mutation-test: no such file: $arg" >&2
      exit 2
    fi
    resolved="$(resolve "$candidate")"
    case "$resolved" in
      "$root"/Sources/*.swift) ;;
      *)
        echo "mutation-test: not a Swift file under $root/Sources: $arg" >&2
        exit 2
        ;;
    esac
    files+=("${resolved#"$root"/}")
  done
else
  base="Sources/MouthtypeCore/Text"
  files=("$base/TextScan.swift" "$base/PhraseMatcher.swift" "$base/DictionaryReplacer.swift" "$base/SlashCommands.swift" "$base/SpokenCommands.swift" "$base/SnippetExpander.swift")
fi

cd "$root"
files_csv="$(IFS=,; echo "${files[*]}")"
# One run, JSON report. Muter writes a single format per run, and a second run for HTML would double the hours, so HTML is left out.
# --skip-coverage because the full target run already proves the tests pass.
status=0
muter run --configuration muter.conf.yml --skip-coverage --skip-update-check --files-to-mutate "$files_csv" --format json --output "$out_dir/muter-report.json" || status=$?
if [ ! -s "$out_dir/muter-report.json" ]; then
  echo "mutation-test: Muter exited $status and wrote no report to $out_dir/muter-report.json" >&2
  exit 1
fi
echo "mutation-test: report written to $out_dir/muter-report.json"
