#!/bin/bash
# Fuzz the production parsers that take untrusted input, with libFuzzer and AddressSanitizer.
#
#   scripts/swift-fuzz.sh                      every target, 30s each
#   scripts/swift-fuzz.sh snippet-expander     one target
#   scripts/swift-fuzz.sh -max_total_time=600  every target with a different budget
#
# Targets: phrase-matcher automation-url favicon-links snippet-expander website-context dictionary-replacer
# spoken-commands slash-commands http-head multipart.
# Extra libFuzzer flags, such as -runs=1000, pass through and override the defaults.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
output="${MOUTHTYPE_FUZZ_OUTPUT:-$root/build/fuzz}"
core="$root/Sources/MouthtypeCore"
mac="$root/Sources/MouthtypeMac"
all_targets="phrase-matcher automation-url favicon-links snippet-expander website-context dictionary-replacer spoken-commands slash-commands http-head multipart"

# EditOp and VocabularyBias live in files beside GRDB-backed or engine-protocol declarations, so compile a copy of just
# that declaration: `extract_declaration <source> <name> <keyword>`. Callers run this inside an `||` list where errexit is
# off, so every step is checked by hand and a failure leaves no file behind.
extract_declaration() {
    local source="$1" name="$2" keyword="$3" generated="$output/gen/$2.swift" temporary first last
    mkdir -p "$output/gen" || return 1
    temporary="$(mktemp "$output/gen/$name.XXXXXX")" || return 1
    if ! { echo "import Foundation"; echo; awk -v start="^public $keyword ${name}[ :{<]" '$0 ~ start { on = 1 } on { print } on && /^}/ { exit }' "$source"; } > "$temporary"; then
        echo "could not extract $name from $source" >&2
        rm -f "$temporary"
        return 1
    fi
    first="$(sed -n '3p' "$temporary")"
    last="$(tail -n 1 "$temporary")"
    if ! [[ "$first" =~ ^public\ $keyword\ ${name}[\ :\{\<] ]] || [ "$last" != "}" ]; then
        echo "$name declaration in $source did not extract cleanly (first: '$first', last: '$last')" >&2
        rm -f "$temporary"
        return 1
    fi
    # A column-0 `}` inside a block comment would end extraction early. That leaves the braces, or the block comment
    # delimiters, unbalanced.
    if ! awk '{ sub(/\/\/.*/, ""); depth += gsub(/\{/, "{") - gsub(/\}/, "}"); comments += gsub(/\/\*/, "/*") - gsub(/\*\//, "*/") } END { exit depth != 0 || comments != 0 }' "$temporary"; then
        echo "$name declaration in $source has unbalanced braces or block comments after extraction" >&2
        rm -f "$temporary"
        return 1
    fi
    mv -f "$temporary" "$generated" || { rm -f "$temporary"; return 1; }
}

extract_edit_op() { extract_declaration "$core/Store/DictationTypes.swift" EditOp "(struct|enum)"; }
extract_vocabulary_bias() { extract_declaration "$core/VocabularyBias.swift" VocabularyBias struct; }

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
        dictionary-replacer)
            extract_edit_op || exit 2
            extract_vocabulary_bias || exit 2
            files=("$core/Text/TextScan.swift" "$core/Text/PhraseKey.swift" "$core/Text/PhraseMatcher.swift" "$core/Text/RecentStrings.swift" "$core/Text/TextSpan.swift" "$core/Text/DictionaryReplacer.swift" "$core/OrdinaryWords.swift" "$core/TextMetrics.swift" "$output/gen/EditOp.swift" "$output/gen/VocabularyBias.swift" "$root/Tests/Fuzzing/DictionaryReplacerFuzz.swift") ;;
        spoken-commands)
            extract_edit_op || exit 2
            files=("$core/Text/TextScan.swift" "$core/Text/TextSpan.swift" "$core/Text/SpokenCommands.swift" "$core/Text/SpokenCommandTable.swift" "$core/TextMetrics.swift" "$output/gen/EditOp.swift" "$root/Tests/Fuzzing/SpokenCommandsFuzz.swift") ;;
        slash-commands)
            extract_edit_op || exit 2
            files=("$core/Text/TextScan.swift" "$core/Text/PhraseKey.swift" "$core/Text/PhraseMatcher.swift" "$core/Text/RecentStrings.swift" "$core/Text/TextSpan.swift" "$core/Text/SlashCommands.swift" "$core/TextMetrics.swift" "$output/gen/EditOp.swift" "$root/Tests/Fuzzing/SlashCommandsFuzz.swift") ;;
        http-head)
            files=("$mac/LocalAPI/HTTPRequestParser.swift" "$root/Tests/Fuzzing/HTTPHeadFuzz.swift") ;;
        multipart)
            files=("$mac/LocalAPI/MultipartParser.swift" "$root/Tests/Fuzzing/MultipartFuzz.swift") ;;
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
    # AddressSanitizer holds freed memory back to catch late uses, 256 MB of it by default, which with a target that
    # allocates a lot reaches the memory limit below. Anything already in ASAN_OPTIONS comes after, so it wins.
    ASAN_OPTIONS="quarantine_size_mb=16${ASAN_OPTIONS:+:$ASAN_OPTIONS}" "$output/bin/$target" "$output/corpus/$target" \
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
