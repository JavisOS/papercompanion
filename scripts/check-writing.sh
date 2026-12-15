#!/bin/bash
# Local test data only. The workspace check needs latexmk, pdflatex and synctex.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d "${TMPDIR:-/tmp}/papercompanion-writing.XXXXXX")"
trap 'rm -rf -- "$scratch"' EXIT
check() {
    local test="$1"
    shift
    xcrun swiftc -module-cache-path "$scratch/modules" -o "$scratch/$test" \
        "scripts/check-writing-$test.swift" "$@"
    "$scratch/$test"
}
check passage Sources/WritingPassage.swift
check sentence Sources/WritingSentence.swift
check workspace Sources/{WritingWorkspaceModel,WritingReplacement,WritingPassage,WritingHistory,WritingProjectItem,LatexToolchain,ForwardSyncRefinement}.swift
check english Sources/{ReaderModel,PaperData,PaperAPI,PaperFileWatcher,PaperAnnotations,ReadingPosition,ExplanationData,ExplanationModel,ExplanationPaperSearch,ExplanationWebAPI,PDFEquation,PDFSelectionLayout,ProtectedProse,VocabularyBook,VocabularyDiscovery,VocabularyExtraction,VocabularyHistory,VocabularyLegacy,VocabularySampling}.swift
