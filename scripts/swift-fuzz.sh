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

# EditOp lives in DictationTypes.swift beside GRDB-backed types, so compile a copy of just that declaration. Callers run
# this inside an `||` list where errexit is off, so every step is checked by hand and a failure leaves no file behind.
extract_edit_op() {
    local source="$core/Store/DictationTypes.swift" generated="$output/gen/EditOp.swift" temporary first last
    mkdir -p "$output/gen" || return 1
    temporary="$(mktemp "$output/gen/EditOp.XXXXXX")" || return 1
    if ! { echo "import Foundation"; echo; awk '/^public (struct|enum) EditOp[ :{<]/ { on = 1 } on { print } on && /^}/ { exit }' "$source"; } > "$temporary"; then
        echo "could not extract EditOp from $source" >&2
        rm -f "$temporary"
        return 1
    fi
    first="$(sed -n '3p' "$temporary")"
    last="$(tail -n 1 "$temporary")"
    if ! [[ "$first" =~ ^public\ (struct|enum)\ EditOp[\ :\{\<] ]] || [ "$last" != "}" ]; then
        echo "EditOp declaration in $source did not extract cleanly (first: '$first', last: '$last')" >&2
        rm -f "$temporary"
        return 1
    fi
    mv -f "$temporary" "$generated" || { rm -f "$temporary"; return 1; }
}

# Sets `files` to the production sources a target compiles, plus its entry point in Tests/Fuzzing.
target_files() {
    files=()
    case "$1" in
        phrase-matcher) files=("$core/Text/TextScan.swift" "$core/Text/PhraseKey.swift" "$core/Text/PhraseMatcher.swift" "$core/Text/RecentStrings.swift" "$root/Tests/Fuzzing/PhraseMatcherFuzz.swift") ;;
        automation-url) files=("$mac/Automation/AutomationCommand.swift" "$root/Tests/Fuzzing/AutomationURLFuzz.swift") ;;
        favicon-links) files=("$mac/Settings/FaviconLinks.swift" "$root/Tests/Fuzzing/FaviconLinksFuzz.swift") ;;
        snippet-expander)
            extract_edit_op || exit 2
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
