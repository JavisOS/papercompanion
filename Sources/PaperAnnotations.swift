import AppKit
import PDFKit

enum PaperAnnotationUndo {
    case remove(UUID)
    case restore(PaperMark, index: Int)
    case replace(PaperMark)

    func applied(to marks: [PaperMark]) -> [PaperMark] {
        switch self {
        case let .remove(id):
            return marks.filter { $0.id != id }
        case let .restore(mark, index):
            var updated = marks
            updated.insert(mark, at: min(index, updated.count))
            return updated
        case let .replace(previous):
            return marks.map { $0.id == previous.id ? previous : $0 }
        }
    }
}

extension MarkColor {
    var nsColor: NSColor {
        switch self {
        case .yellow: .systemYellow
        case .green: .systemGreen
        case .blue: .systemBlue
        case .pink: .systemPink
        case .purple: .systemPurple
        case .orange: .systemOrange
        }
    }
}

@MainActor
enum PaperAnnotationGeometry {
    static func placements(for selection: PDFSelection, in document: PDFDocument) -> [MarkPlacement] {
        let lines = selection.selectionsByLine()
        return (lines.isEmpty ? [selection] : lines).flatMap { line in
            line.pages.compactMap { page in
                let placement = MarkPlacement(page: document.index(for: page), bounds: line.bounds(for: page))
                return isValid(placement, in: document) ? placement : nil
            }
        }
    }

    static func isValid(_ placement: MarkPlacement, in document: PDFDocument) -> Bool {
        let bounds = placement.bounds
        return (0..<document.pageCount).contains(placement.page) && !bounds.isEmpty
            && bounds.minX.isFinite && bounds.minY.isFinite && bounds.maxX.isFinite && bounds.maxY.isFinite
    }

    static func makeAnnotations(for mark: PaperMark, in document: PDFDocument) -> [(PDFPage, PDFAnnotation)] {
        let subtype: PDFAnnotationSubtype
        switch mark.kind {
        case .highlight: subtype = .highlight
        case .underline: subtype = .underline
        case .note: subtype = .text
        }
        let color = mark.resolvedColor.nsColor
        return mark.placements.compactMap { placement in
            guard isValid(placement, in: document), let page = document.page(at: placement.page) else { return nil }
            let annotation = PDFAnnotation(bounds: placement.bounds, forType: subtype, withProperties: nil)
            annotation.userName = "纸间"
            annotation.color = mark.kind == .highlight ? color.withAlphaComponent(0.5) : color
            if !mark.note.isEmpty { annotation.contents = mark.note }
            if mark.kind == .note { annotation.iconType = .note }
            page.addAnnotation(annotation)
            return (page, annotation)
        }
    }
}
