#!/bin/bash
# Run the offline book, PDF extraction and manual-only request regression tests.
set -eu
cd "$(dirname "$0")/.."
scratch="$(mktemp -d "${TMPDIR:-/tmp}/papercompanion-check.XXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
common=(Sources/VocabularyBook.swift)
for unit in book extraction discovery; do
    case "$unit" in
        extraction) common+=(Sources/{VocabularyExtraction,PDFSelectionLayout,PaperAPI,ExplanationWebAPI,ExplanationData,PaperData,ReadingPosition}.swift) ;;
        discovery) common+=(Sources/VocabularyDiscovery.swift) ;;
    esac
    xcrun swiftc -module-cache-path "$scratch/modules" -o "$scratch/$unit" \
        "scripts/check-vocabulary-$unit.swift" "${common[@]}"
    "$scratch/$unit"
done
