import Darwin
import Foundation

enum LatexEngine: String, CaseIterable, Identifiable, Sendable {
    case pdfLaTeX, xeLaTeX

    var id: Self { self }
    var title: String { rawValue }

    fileprivate var commandName: String { rawValue.lowercased() }

    fileprivate var latexmkOption: String {
        switch self {
        case .pdfLaTeX: "-pdf"
        case .xeLaTeX: "-pdfxe"
        }
    }
}

struct LatexSourceLocation: Sendable {
    let file: URL
    let line: Int
    let column: Int
}

/// SyncTeX uses a one-based page number and 72 dpi points measured from the top left.
struct LatexPDFLocation: Sendable {
    let page: Int
    let x: Double
    let y: Double
    let selectionRange: NSRange?

    init(page: Int, x: Double, y: Double, selectionRange: NSRange? = nil) {
        self.page = page
        self.x = x
        self.y = y
        self.selectionRange = selectionRange
    }
}

struct LatexBuild: Sendable {
    let startedAt: Date
    let pdfData: Data
    let pdfURL: URL
    let log: String
    fileprivate let sourcePaths: [String: [String]]
    private let snapshot: LatexSnapshot

    fileprivate init(startedAt: Date, pdfData: Data, pdfURL: URL, log: String, sourcePaths: [String: [String]], snapshot: LatexSnapshot) {
        self.startedAt = startedAt
        self.pdfData = pdfData
        self.pdfURL = pdfURL
        self.log = log
        self.sourcePaths = sourcePaths
        self.snapshot = snapshot
    }
}

/// Keep a matching PDF and SyncTeX index alive for every build still displayed by the reader.
private final class LatexSnapshot: Sendable {
    let directory: URL

    init(at directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

actor LatexToolchain {
    private let mainFile: URL
    private let projectRoot: URL
    private let workingDirectory: URL
    private let scratch: URL
    private var compiling = false
    private var workDirectories: [LatexEngine: URL] = [:]

    init(mainFile: URL, projectRoot: URL? = nil) throws {
        let file = mainFile.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard file.isFileURL, file.pathExtension.lowercased() == "tex",
              FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw LatexToolError.message("请选择可以读取的 LaTeX 主 .tex 文件。")
        }
        let directory = file.deletingLastPathComponent()
        let root = (projectRoot ?? directory).standardizedFileURL.resolvingSymlinksInPath()
        guard root.isFileURL, Self.contains(file, in: root) else {
            throw LatexToolError.message("主 .tex 文件需要位于当前项目文件夹内。")
        }
        self.mainFile = file
        self.projectRoot = root
        workingDirectory = directory
        scratch = URL.temporaryDirectory.appendingPathComponent("zhijian-latex-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
    }

    deinit { try? FileManager.default.removeItem(at: scratch) }

    /// Recheck on demand so finishing installation does not require an app restart.
    nonisolated static func missingTools(for engine: LatexEngine) -> [String] {
        LatexToolSearch.installed.missingTools(for: engine)
    }

    func compile(engine: LatexEngine, force: Bool = false) async throws -> LatexBuild {
        let startedAt = Date()
        guard !compiling else { throw LatexToolError.message("上一轮 LaTeX 编译仍在运行。") }
        compiling = true
        defer { compiling = false }

        let tools = LatexToolSearch.installed
        let latexmk = try tools.tool("latexmk")
        let engineBin = try tools.tool(engine.commandName).deletingLastPathComponent()
        let work: URL
        if let existing = workDirectories[engine] {
            work = existing
        } else {
            work = scratch.appendingPathComponent("work-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
            workDirectories[engine] = work
        }
        // Finder copies can retain the original modification time and byte count.
        let arguments = (force ? ["-g"] : []) + [
            "-norc", engine.latexmkOption, "-cd-", "-recorder", "-interaction=nonstopmode", "-halt-on-error", "-file-line-error",
            "-latexoption=-no-shell-escape", "-latexoption=-synctex=1", "-outdir=" + work.path,
            "./" + mainFile.lastPathComponent
        ]
        let result: CommandResult
        do {
            result = try await run(latexmk, arguments, tools: tools, preferredBin: engineBin, timeout: .seconds(180), tail: true)
        } catch {
            // A cancelled process may have left an incomplete set of auxiliary files.
            workDirectories.removeValue(forKey: engine)
            try? FileManager.default.removeItem(at: work)
            throw error
        }
        guard result.status == 0 else {
            throw LatexToolError.message("LaTeX 编译失败。\n\n" + result.output)
        }
        try Task.checkCancellation()

        let basename = mainFile.deletingPathExtension().lastPathComponent
        let builtPDF = work.appendingPathComponent(basename + ".pdf")
        let index = [".synctex.gz", ".synctex"].map { work.appendingPathComponent(basename + $0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
        guard FileManager.default.isReadableFile(atPath: builtPDF.path) else {
            throw LatexToolError.message("编译完成，但找不到生成的 PDF。\n\n" + result.output)
        }
        guard let index else {
            throw LatexToolError.message("编译完成，但找不到 SyncTeX 索引。请检查源码是否关闭了 SyncTeX。\n\n" + result.output)
        }

        let snapshot = try LatexSnapshot(at: scratch.appendingPathComponent("preview-" + UUID().uuidString, isDirectory: true))
        let pdfURL = snapshot.directory.appendingPathComponent(builtPDF.lastPathComponent)
        try FileManager.default.copyItem(at: builtPDF, to: pdfURL)
        try FileManager.default.copyItem(at: index, to: snapshot.directory.appendingPathComponent(index.lastPathComponent))
        let data = try Data(contentsOf: pdfURL, options: .mappedIfSafe)
        guard data.starts(with: "%PDF-".utf8) else {
            throw LatexToolError.message("LaTeX 生成了不可读的 PDF。\n\n" + result.output)
        }
        let sources = recordedSourcePaths(from: work.appendingPathComponent(basename + ".fls"))
        return LatexBuild(startedAt: startedAt, pdfData: data, pdfURL: pdfURL, log: result.output, sourcePaths: sources, snapshot: snapshot)
    }

    func forward(_ source: LatexSourceLocation, in build: LatexBuild, sourceText: String? = nil) async throws -> LatexPDFLocation? {
        let file = source.file.standardizedFileURL.resolvingSymlinksInPath()
        guard source.line > 0, isProjectSource(file) else { return nil }
        let tools = LatexToolSearch.installed
        let synctex = try tools.tool("synctex")
        var paths = build.sourcePaths[file.path, default: []]
        if !paths.contains(file.path) { paths.append(file.path) }
        for path in paths {
            let input = "\(source.line):\(max(0, source.column)):\(path)"
            let result = try await run(synctex, ["view", "-i", input, "-o", build.pdfURL.path], tools: tools, timeout: .seconds(10))
            let anchors = Self.syncRecords(in: result.output).compactMap { record -> ForwardSyncRefinement.Anchor? in
                guard let page = record["Page"].flatMap(Int.init), page > 0,
                      let x = record["x"].flatMap(Double.init), x.isFinite,
                      let y = record["y"].flatMap(Double.init), y.isFinite else { return nil }
                return ForwardSyncRefinement.Anchor(
                    location: LatexPDFLocation(page: page, x: x, y: y),
                    left: record["h"].flatMap(Double.init), width: record["W"].flatMap(Double.init)
                )
            }
            guard let approximate = anchors.first?.location else { continue }
            let text = sourceText ?? Self.readSourceText(file)
            return text.flatMap {
                ForwardSyncRefinement.match(line: source.line, column: source.column,
                                            in: $0, pdf: build.pdfData, anchors: anchors)
            } ?? approximate
        }
        return nil
    }

    private static func readSourceText(_ file: URL) -> String? {
        guard let bytes = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              bytes <= 4 * 1024 * 1024 else { return nil }
        return try? String(contentsOf: file, encoding: .utf8)
    }

    func inverse(_ location: LatexPDFLocation, in build: LatexBuild) async throws -> LatexSourceLocation? {
        guard location.page > 0, location.x.isFinite, location.y.isFinite else { return nil }
        let tools = LatexToolSearch.installed
        let synctex = try tools.tool("synctex")
        let output = "\(location.page):\(location.x):\(location.y):\(build.pdfURL.path)"
        let result = try await run(synctex, ["edit", "-o", output], tools: tools, timeout: .seconds(10))
        for record in Self.syncRecords(in: result.output) {
            guard let path = record["Input"], !path.isEmpty,
                  let line = record["Line"].flatMap(Int.init), line > 0,
                  let file = resolveSource(at: path) else { continue }
            let column = record["Column"].flatMap(Int.init) ?? 1
            return LatexSourceLocation(file: file, line: line, column: max(1, column))
        }
        return nil
    }

    private func resolveSource(at path: String) -> URL? {
        let candidates = path.hasPrefix("/") ? [URL(fileURLWithPath: path)] : [
            workingDirectory.appendingPathComponent(path),
            projectRoot.appendingPathComponent(path)
        ]
        return candidates.lazy.map { $0.standardizedFileURL.resolvingSymlinksInPath() }.first(where: isProjectSource)
    }

    private func recordedSourcePaths(from recorder: URL) -> [String: [String]] {
        guard let contents = try? String(contentsOf: recorder, encoding: .utf8) else { return [:] }
        let lines = contents.split(whereSeparator: \.isNewline)
        let pwd = lines.first { $0.hasPrefix("PWD ") }.map { String($0.dropFirst(4)) } ?? workingDirectory.path
        var paths: [String: [String]] = [:]
        // SyncTeX can retain spellings such as /manuscript/../chapter.tex and match them literally.
        for line in lines where line.hasPrefix("INPUT ") {
            let reported = String(line.dropFirst("INPUT ".count))
            guard let file = resolveSource(at: reported) else { continue }
            let spelling = reported.hasPrefix("/") ? reported : pwd + "/" + reported
            if !paths[file.path, default: []].contains(spelling) {
                paths[file.path, default: []].append(spelling)
            }
        }
        return paths
    }

    private func isProjectSource(_ url: URL) -> Bool {
        let suffix = url.pathExtension.lowercased()
        return url.isFileURL && Self.contains(url, in: projectRoot)
            && ["tex", "ltx", "sty", "cls", "bib"].contains(suffix)
            && FileManager.default.isReadableFile(atPath: url.path)
    }

    private static func contains(_ file: URL, in directory: URL) -> Bool {
        let prefix = directory.path == "/" ? "/" : directory.path + "/"
        return file.path != directory.path && file.path.hasPrefix(prefix)
    }

    private static func syncRecords(in output: String) -> [[String: String]] {
        var records: [[String: String]] = []
        var record: [String: String] = [:]
        var inside = false
        for line in output.split(whereSeparator: \.isNewline) {
            if line == "SyncTeX result begin" {
                inside = true
                continue
            }
            if line == "SyncTeX result end" {
                if !record.isEmpty { records.append(record) }
                record.removeAll(keepingCapacity: true)
                inside = false
                continue
            }
            guard inside, let separator = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<separator])
            if key == "Output", !record.isEmpty {
                records.append(record)
                record.removeAll(keepingCapacity: true)
            }
            record[key] = String(line[line.index(after: separator)...])
        }
        if !record.isEmpty { records.append(record) }
        return records
    }

    private struct CommandResult {
        let output: String
        let status: Int32
    }

    private func run(
        _ executable: URL,
        _ arguments: [String],
        tools: LatexToolSearch,
        preferredBin: URL? = nil,
        timeout: Duration,
        tail: Bool = false
    ) async throws -> CommandResult {
        try Task.checkCancellation()
        let log = scratch.appendingPathComponent("command-" + UUID().uuidString + ".log")
        try Data().write(to: log)
        let output = try FileHandle(forUpdating: log)
        defer {
            try? output.close()
            try? FileManager.default.removeItem(at: log)
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = workingDirectory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = output
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = ([preferredBin?.path, executable.deletingLastPathComponent().path].compactMap { $0 }
            + tools.directories).joined(separator: ":")
        environment["LC_ALL"] = "C"
        environment.removeValue(forKey: "SYNCTEX_EDITOR")
        environment.removeValue(forKey: "SYNCTEX_VIEWER")
        if preferredBin != nil, projectRoot != workingDirectory {
            // Look for nested documents' relative includes beside the main file,
            // then in the opened folder, then in the existing TeX search path.
            for variable in ["TEXINPUTS", "BIBINPUTS", "BSTINPUTS"] {
                environment[variable] = ".:" + projectRoot.path + ":" + (environment[variable] ?? "")
            }
        }
        process.environment = environment
        try process.run()

        let deadline = ContinuousClock.now.advanced(by: timeout)
        do {
            while process.isRunning {
                guard ContinuousClock.now < deadline else {
                    throw LatexToolError.message("运行 \(executable.lastPathComponent) 超时。")
                }
                try await Task.sleep(for: .milliseconds(40))
            }
            try Task.checkCancellation()
        } catch {
            if process.isRunning {
                let pid = process.processIdentifier
                // Foundation puts subprocesses in a separate group on macOS.
                let group = getpgid(pid)
                if group == pid { kill(-group, SIGTERM) }
                else { process.terminate() }
            }
            throw error
        }

        let size = try output.seekToEnd()
        let limit = tail ? 22_000 : 262_144
        let truncated = tail && size > UInt64(limit)
        try output.seek(toOffset: truncated ? size - UInt64(limit) : 0)
        let data = try output.read(upToCount: limit) ?? Data()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = truncated ? "（日志前段已省略）\n" + text : text
        return CommandResult(output: summary, status: process.terminationStatus)
    }
}

/// Use the same fixed search roots for detection, execution and latexmk's
/// children. Neither the project directory nor the launching shell's PATH is trusted.
struct LatexToolSearch: Sendable {
    let directories: [String]

    static var installed: Self {
#if QA
        if ProcessInfo.processInfo.environment["PAPERCOMPANION_QA_NO_TEX"] == "1" {
            return Self(directories: [])
        }
#endif
        let paths = ["/Library/TeX/texbin", "/opt/homebrew/bin", "/usr/local/bin",
                     "/opt/homebrew/opt/texlive/bin", "/usr/local/opt/texlive/bin", "/opt/local/bin"]
        return Self(directories: paths + texLivePaths(in: "/usr/local/texlive") + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
    }

    static func texLivePaths(in root: String) -> [String] {
        let installed = (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []
        let releases = installed.filter { $0.range(of: #"^[0-9]{4}(?:basic)?\z"#, options: .regularExpression) != nil }
            .sorted { lhs, rhs in
                let a = lhs.prefix(4), b = rhs.prefix(4)
                return a == b ? lhs.count < rhs.count : a > b
            }
#if arch(arm64)
        let native = "arm64-darwin"
#else
        let native = "x86_64-darwin"
#endif
        return releases.flatMap { release in
            ["universal-darwin", native].map { "\(root)/\(release)/bin/\($0)" }
        }
    }

    func missingTools(for engine: LatexEngine) -> [String] {
        ["latexmk", engine.commandName, "synctex"].filter { executable($0) == nil }
    }

    private func executable(_ name: String) -> URL? {
        for directory in directories {
            let url = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(name, isDirectory: false)
            // Check the target but retain the symlink name. TeX uses argv[0]
            // to distinguish pdflatex from pdftex, among other formats.
            var info = stat()
            if stat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
               FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    func tool(_ name: String) throws -> URL {
        if let url = executable(name) { return url }
        throw LatexToolError.message("找不到 \(name)。请安装 MacTeX 或 BasicTeX，并确认包含所选编译器、latexmk 和 SyncTeX。")
    }
}

private enum LatexToolError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let message): message
        }
    }
}
