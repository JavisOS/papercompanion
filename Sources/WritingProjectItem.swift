import Foundation

struct WritingProjectItem: Identifiable {
    let url: URL
    let children: [WritingProjectItem]?
    let isEditable: Bool

    var id: URL { url }
    var name: String { url.lastPathComponent }
    var isDirectory: Bool { children != nil }
    var isBuildFile: Bool {
        !isDirectory && (["aux", "blg", "fls", "log", "out", "toc", "lof", "lot", "fdb_latexmk", "synctex", "bcf"]
            .contains(url.pathExtension.lowercased()) || name.hasSuffix(".synctex.gz") || name.hasSuffix(".run.xml"))
    }

    var editableFiles: [URL] {
        if let children { return children.flatMap(\.editableFiles) }
        return isEditable ? [url] : []
    }

    static func supportsEditing(_ url: URL) -> Bool {
        ["tex", "ltx", "bib", "sty", "cls"].contains(url.pathExtension.lowercased())
    }

    static func contents(of folder: URL) -> [WritingProjectItem] {
        var budget = 5_000
        return contents(of: folder, depth: 0, budget: &budget)
    }

    private static func contents(of folder: URL, depth: Int, budget: inout Int) -> [WritingProjectItem] {
        guard depth < 48, budget > 0 else { return [] }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isPackageKey, .isSymbolicLinkKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
        ) else { return [] }

        let sorted = entries.compactMap { entry -> (URL, Bool)? in
            guard let info = try? entry.resourceValues(forKeys: keys), info.isSymbolicLink != true else { return nil }
            if info.isDirectory == true, info.isPackage != true { return (entry, true) }
            if info.isRegularFile == true { return (entry, false) }
            return nil
        }.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 }
            return lhs.0.lastPathComponent.localizedStandardCompare(rhs.0.lastPathComponent) == .orderedAscending
        }

        // Reserve this level first so a large branch doesn't hide root-level sources.
        let visible = sorted.prefix(budget)
        budget -= visible.count
        var tree: [WritingProjectItem] = []
        for (entry, isDirectory) in visible {
            let url = entry.standardizedFileURL
            let children = isDirectory ? contents(of: url, depth: depth + 1, budget: &budget) : nil
            tree.append(WritingProjectItem(url: url, children: children, isEditable: !isDirectory && supportsEditing(url)))
        }
        return tree
    }
}
