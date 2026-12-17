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
check glass Sources/GlassTrack.swift
PAPERCOMPANION_QA_NO_TEX=1 check setup -DQA Sources/{LatexToolchain,ForwardSyncRefinement}.swift
PAPERCOMPANION_QA_NO_TEX=1 check installer -DQA Sources/{LatexInstaller,LatexToolchain,ForwardSyncRefinement}.swift
check passage Sources/WritingPassage.swift
check sentence Sources/WritingSentence.swift
check workspace Sources/{WritingWorkspaceModel,WritingReplacement,WritingPassage,WritingHistory,WritingProjectItem,LatexToolchain,ForwardSyncRefinement}.swift
reader=(Sources/{ReaderModel,PaperData,PaperAPI,PaperFileWatcher,PaperAnnotations,ReadingPosition,ExplanationData,ExplanationModel,ExplanationPaperSearch,ExplanationWebAPI,PDFEquation,PDFSelectionLayout,PDFWordSpacing,ProtectedProse,VocabularyBook,VocabularyCriteria,VocabularyDiscovery,VocabularyExtraction,VocabularyHistory,VocabularyLegacy,VocabularySampling}.swift)
check english "${reader[@]}"
check session "${reader[@]}" Sources/PaperSession.swift Sources/{WritingWorkspaceModel,WritingReplacement,WritingPassage,WritingHistory,WritingProjectItem,LatexToolchain,ForwardSyncRefinement}.swift
