import Foundation

@main
struct CheckLatexSetup {
    static func main() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("latex-setup-\(UUID())", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: root) }
        func file(_ name: String, executable: Bool = true) throws -> URL {
            let url = root.appendingPathComponent(name)
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
            try manager.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: url.path)
            return url
        }

        _ = try file("project/latexmk")
        let bin = root.appendingPathComponent("texbin")
        let later = root.appendingPathComponent("other")
        let tools = LatexToolSearch(directories: [bin.path, later.path])
        precondition(tools.missingTools(for: .pdfLaTeX) == ["latexmk", "pdflatex", "synctex"])
        _ = try file("texbin/latexmk", executable: false)
        try manager.createDirectory(at: bin.appendingPathComponent("synctex"), withIntermediateDirectories: false)
        try manager.createSymbolicLink(atPath: bin.appendingPathComponent("pdflatex").path, withDestinationPath: "pdftex")
        precondition(tools.missingTools(for: .pdfLaTeX) == ["latexmk", "pdflatex", "synctex"])
        _ = try file("texbin/pdftex")
        _ = try file("other/synctex")
        precondition(tools.missingTools(for: .pdfLaTeX) == ["latexmk"])
        precondition(tools.missingTools(for: .xeLaTeX) == ["latexmk", "xelatex"])
        let engine = try tools.tool("pdflatex")
        precondition(engine.lastPathComponent == "pdflatex")
        _ = try file("other/latexmk")
        precondition(tools.missingTools(for: .pdfLaTeX).isEmpty)
        _ = try file("texbin/xelatex")
        let preferred = try file("texbin/latexmk")
        let selected = try tools.tool("latexmk")
        precondition(selected.path == preferred.path && tools.missingTools(for: .xeLaTeX).isEmpty)

        for name in ["2024", "2025", "2025basic", "2026:not-a-release", "project"] {
            _ = try file("\(name)/bin/universal-darwin/latexmk")
        }
        let versions = LatexToolSearch.texLivePaths(in: root.path).filter { $0.hasSuffix("/universal-darwin") }
        precondition(versions == ["2025", "2025basic", "2024"].map { "\(root.path)/\($0)/bin/universal-darwin" })

#if QA
        if ProcessInfo.processInfo.environment["PAPERCOMPANION_QA_NO_TEX"] == "1" {
            precondition(LatexToolchain.missingTools(for: .pdfLaTeX) == ["latexmk", "pdflatex", "synctex"])
            let main = try file("project/main.tex", executable: false)
            let workspace = try LatexToolchain(mainFile: main)
            do {
                _ = try await workspace.compile(engine: .pdfLaTeX)
                preconditionFailure("Compilation should require latexmk")
            } catch {
                precondition(error.localizedDescription.contains("latexmk"))
            }
        }
#endif
        print("LaTeX tool discovery checks passed.")
    }
}
