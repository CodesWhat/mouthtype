#!/bin/bash
# Runs Muter against the MouthtypeCore text and pipeline files.
# Mutation runs are slow (one rebuild and test run per mutant), so they run in CI (.github/workflows/mutation.yml), not on a Mac
# you're working on. Pass file paths (under Sources/, inside this repo) to limit a run to those files, for example a one-file smoke check.
#
# The test filter is derived, not listed by hand. For each file to mutate, the script takes its top-level type names, greps
# Tests/MouthtypeCoreTests for every file that references one of them (whole word), and collects the @Suite type names declared
# in those files. muter.conf.yml carries a __TEST_FILTER__ placeholder that is replaced with the suite names joined by |, and the
# result is written to the output directory and handed to Muter. So a new suite that starts using one of the types is picked up.
# Usage: scripts/mutation-test.sh [--output-dir DIR] [file.swift ...]
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
out_dir="$root/mutation-reports"
if [ "${1:-}" = "--output-dir" ]; then
  if [ "$#" -lt 2 ]; then
    echo "mutation-test: --output-dir needs a directory" >&2
    exit 2
  fi
  out_dir="$2"
  shift 2
fi
# Absolute before any cd, so a relative path means the caller's directory.
case "$out_dir" in
  /*) ;;
  *) out_dir="$PWD/$out_dir" ;;
esac
mkdir -p "$out_dir"
out_dir="$(cd "$out_dir" && pwd -P)"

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
    # Resolve symlinks and any .. so the prefix check below can't be bypassed.
    resolved="$(cd "$(dirname "$candidate")" && pwd -P)/$(basename "$candidate")"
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

# Top-level type names declared in the files to mutate.
types="$(grep -hoE '^(public |private |fileprivate )?(final )?(struct|enum|class|actor) [A-Za-z0-9_]+' "${files[@]}" | awk '{print $NF}' | sort -u)"
# Suite names declared in every test file that references one of those types. The type can sit on the line after @Suite(...).
suites=""
if [ -n "$types" ]; then
  pattern="$(printf '%s\n' "$types" | paste -sd'|' -)"
  test_files="$(grep -rlEw "$pattern" Tests/MouthtypeCoreTests || true)"
  if [ -n "$test_files" ]; then
    # Test file paths have no spaces, so splitting the list is safe (macOS bash 3.2 has no mapfile).
    # shellcheck disable=SC2086
    suites="$(grep -hA1 '@Suite' $test_files | grep -oE '(struct|class) [A-Za-z0-9_]+' | awk '{print $2}' | sort -u | paste -sd'|' -)"
  fi
fi
if [ -z "$suites" ]; then
  echo "mutation-test: no test suites reference the files to mutate" >&2
  exit 2
fi
echo "mutation-test: test filter: $suites"

config="$out_dir/muter.conf.yml"
sed "s/__TEST_FILTER__/$suites/" muter.conf.yml >"$config"

files_csv="$(IFS=,; echo "${files[*]}")"
# One run, JSON report. Muter writes a single format per run, and a second run for HTML would double the hours, so HTML is left out.
# --skip-coverage because the filtered run already proves the suites pass.
status=0
muter run --configuration "$config" --skip-coverage --skip-update-check --files-to-mutate "$files_csv" --format json --output "$out_dir/muter-report.json" || status=$?
if [ ! -s "$out_dir/muter-report.json" ]; then
  echo "mutation-test: Muter exited $status and wrote no report to $out_dir/muter-report.json" >&2
  exit 1
fi
