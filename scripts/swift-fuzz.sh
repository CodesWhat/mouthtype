#!/bin/bash
# Fuzz the production parsers that take untrusted input, with libFuzzer and AddressSanitizer.
#
#   scripts/swift-fuzz.sh                      every target, 30s each
#   scripts/swift-fuzz.sh snippet-expander     one target
#   scripts/swift-fuzz.sh -max_total_time=600  every target with a different budget
#
# Targets: phrase-matcher automation-url favicon-links snippet-expander website-context.
# Extra libFuzzer flags, such as -runs=1000, pass through and override the defaults.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
output="${MOUTHTYPE_FUZZ_OUTPUT:-$root/build/fuzz}"
core="$root/Sources/MouthtypeCore"
mac="$root/Sources/MouthtypeMac"
all_targets="phrase-matcher automation-url favicon-links snippet-expander website-context"

# Sets `files` to the production sources a target compiles, plus its entry point in Tests/Fuzzing.
target_files() {
    files=()
    case "$1" in
        phrase-matcher) files=("$core/Text/TextScan.swift" "$core/Text/PhraseKey.swift" "$core/Text/PhraseMatcher.swift" "$core/Text/RecentStrings.swift" "$root/Tests/Fuzzing/PhraseMatcherFuzz.swift") ;;
        automation-url) files=("$mac/Automation/AutomationCommand.swift" "$root/Tests/Fuzzing/AutomationURLFuzz.swift") ;;
        favicon-links) files=("$mac/Settings/FaviconLinks.swift" "$root/Tests/Fuzzing/FaviconLinksFuzz.swift") ;;
        snippet-expander)
            # EditOp lives in DictationTypes.swift beside GRDB-backed types, so compile a copy of just that declaration.
            mkdir -p "$output/gen"
            awk '/^public struct EditOp/ { on = 1 } on { print } on && /^}/ { exit }' "$core/Store/DictationTypes.swift" |
                { echo "import Foundation"; echo; cat; } > "$output/gen/EditOp.swift"
            [ "$(wc -l < "$output/gen/EditOp.swift")" -gt 10 ] || { echo "could not extract EditOp from DictationTypes.swift" >&2; exit 2; }
            files=("$core/Text/TextScan.swift" "$core/Text/PhraseKey.swift" "$core/Text/PhraseMatcher.swift" "$core/Text/RecentStrings.swift" "$core/Text/TextSpan.swift" "$core/Text/SnippetExpander.swift" "$core/TextMetrics.swift" "$output/gen/EditOp.swift" "$root/Tests/Fuzzing/SnippetExpanderFuzz.swift") ;;
        website-context) files=("$mac/Insertion/WebsiteContext.swift" "$mac/Dictation/DomainName.swift" "$root/Tests/Fuzzing/WebsiteContextFuzz.swift") ;;
        *) return 1 ;;
    esac
}

run_target() {
    local target="$1"
    shift
    target_files "$target" || { echo "unknown fuzz target: $target (known: $all_targets)" >&2; exit 2; }
    mkdir -p "$output/bin" "$output/corpus/$target" "$output/artifacts/$target"
    cp "$root"/Tests/Fuzzing/Corpus/"$target"/* "$output/corpus/$target/"
    echo "== fuzzing $target"
    swiftc -swift-version 6 -warnings-as-errors -parse-as-library -sanitize=fuzzer,address -g -O \
        "${files[@]}" -o "$output/bin/$target"
    "$output/bin/$target" "$output/corpus/$target" \
        -max_total_time=30 -max_len=4096 -timeout=5 -rss_limit_mb=512 \
        "-artifact_prefix=$output/artifacts/$target/" "$@"
}

if [ $# -gt 0 ] && [[ "$1" != -* ]]; then
    target="$1"
    shift
    run_target "$target" "$@"
else
    for target in $all_targets; do
        run_target "$target" "$@"
    done
fi
