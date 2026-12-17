#!/bin/bash
# Offline book, PDF sampling, API response, manual request and history checks.
set -eu
cd "$(dirname "$0")/.."
scratch="$(mktemp -d "${TMPDIR:-/tmp}/papercompanion-check.XXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
common=(Sources/VocabularyBook.swift)
for unit in book legacy extraction sampling discovery history; do
    case "$unit" in
        legacy) common+=(Sources/VocabularyLegacy.swift) ;;
        extraction) common+=(Sources/{VocabularyCriteria,VocabularyExtraction,VocabularySampling,PDFSelectionLayout,PDFWordSpacing,PaperAPI,ExplanationWebAPI,ExplanationData,PaperData,ReadingPosition}.swift) ;;
        discovery) common+=(Sources/{VocabularyDiscovery,VocabularyHistory}.swift) ;;
    esac
    xcrun swiftc -module-cache-path "$scratch/modules" -o "$scratch/$unit" \
        "scripts/check-vocabulary-$unit.swift" "${common[@]}"
    "$scratch/$unit"
done
xcrun swiftc -module-cache-path "$scratch/modules" -o "$scratch/pdf-selection" \
    scripts/check-pdf-selection.swift Sources/{PaperData,ReadingPosition,PaperAPI,ExplanationWebAPI,ExplanationData,ProtectedProse,PDFSelectionLayout,PDFWordSpacing}.swift
"$scratch/pdf-selection"
