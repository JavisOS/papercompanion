import AppKit
import Combine
import Darwin
import PDFKit
import UniformTypeIdentifiers

enum WritingPane: String, CaseIterable {
    case source = "LaTeX", writing = "写作", translation = "翻译", vocabulary = "词汇"

    var showsSource: Bool { self == .source || self == .writing }
}

@MainActor
final class WritingWorkspaceModel: ObservableObject {
    struct SourceJump: Equatable {
        let id = UUID()
        let file: URL
        let line: Int
        let column: Int
        var selection: NSRange?
        var followsPDFSelection = false
    }

    struct PDFJump: Equatable {
        let id = UUID()
        let location: LatexPDFLocation

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }

    @Published private(set) var projectFolder: URL?
    @Published var pane = WritingPane.source
    @Published private(set) var projectTree: [WritingProjectItem] = []
    @Published private(set) var mainFile: URL?
    @Published private(set) var sourceFiles: [URL] = []
    @Published private(set) var selectedFile: URL?
    @Published private(set) var sourceText = ""
    @Published private(set) var document: PDFDocument?
    @Published private(set) var status = ""
    @Published private(set) var buildLog = ""
    @Published private(set) var isBuilding = false
    @Published private(set) var isImporting = false
    @Published private(set) var hasUnsavedChanges = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var sourceJump: SourceJump?
    @Published private(set) var pdfJump: PDFJump?
    @Published private(set) var writingTarget: WritingTarget?
    @Published private(set) var writingHint: String?
    @Published private(set) var engine: LatexEngine = .pdfLaTeX
    @Published private(set) var historyVersions: [WritingHistoryVersion] = []
    @Published private(set) var historyError: String?

    private let history: WritingHistoryStore
    private var scheduledHistory: Task<Void, Never>?
    private var buffers: [URL: SourceBuffer] = [:]
    private var sourceStamps: [URL: ProjectFileStamp] = [:]
    private var forceBuild = false
    private var retryingExternalChange = false
    private var session = UUID()
    private var revision = 0
    private var compiledRevision: Int?
    private var lastBuild: LatexBuild?
    private var toolchain: LatexToolchain?
    private var buildQueued = false
    private var scheduledBuild: Task<Void, Never>?
    private var activeBuild: Task<Void, Never>?
    private var activeJump: Task<Void, Never>?

    init(history: WritingHistoryStore = WritingHistoryStore(
        directory: PaperStore.appStore().directory.appendingPathComponent("WritingHistory", isDirectory: true)
    )) {
        self.history = history
    }

    var selectedSourceHasUnsavedChanges: Bool {
        selectedFile.flatMap { buffers[$0]?.isDirty } ?? false
    }

    func pickProject(in directory: URL? = nil) {
        let chooser = NSOpenPanel()
        chooser.allowedContentTypes = [UTType(filenameExtension: "tex") ?? .plainText, .folder]
        chooser.canChooseFiles = true
        chooser.canChooseDirectories = true
        chooser.allowsMultipleSelection = false
        chooser.directoryURL = directory ?? projectFolder
        chooser.prompt = "打开工作区"
        chooser.message = "选择一个 LaTeX 项目文件夹，或直接打开主 .tex 文件。"
        present(chooser) { [weak self] url in self?.openProject(url) }
    }

    func chooseMainFile() {
        guard let projectFolder else { return }
        pickMainFile(in: projectFolder, initial: false)
    }

    func setMainFile(_ file: URL) {
        guard let projectFolder else { return }
        openMainFile(file, in: projectFolder)
    }

    func refreshProjectTree() {
        guard let projectFolder else { return }
        projectTree = WritingProjectItem.contents(of: projectFolder)
        sourceFiles = projectTree.flatMap(\.editableFiles)
    }

    func prepareImport(_ files: [URL], into folder: URL) throws -> WritingImport {
        guard let projectFolder, !isImporting else { throw WorkspaceError("请等当前导入结束后再试。") }
        guard !hasUnsavedChanges else { throw WorkspaceError("请先处理未保存的源码，避免覆盖工作区中的修改。") }
        return try WritingImport(files: files, destination: folder, project: projectFolder, session: session)
    }

    func importFiles(_ plan: WritingImport, replacing: Bool = false) async throws {
        guard !isImporting, let projectFolder, plan.session == session, !hasUnsavedChanges,
              replacing || plan.replacements.isEmpty else {
            throw WorkspaceError("请核对当前项目、保存状态和同名文件后再导入。")
        }
        isImporting = true
        defer { isImporting = false }
        let staged = try await Task.detached(priority: .userInitiated) { try plan.stage() }.value
        do {
            try Task.checkCancellation()
            guard plan.session == session, !hasUnsavedChanges else {
                throw WorkspaceError("项目已切换或有未保存的修改，已取消导入。")
            }
            let sources = plan.replacements.filter(WritingProjectItem.supportsEditing)
            if !sources.isEmpty {
                guard recordHistory(reason: .manual, label: "替换文件前"),
                      let checkpoint = historyVersions.first else {
                    throw WorkspaceError(historyError ?? "无法备份当前源码，已取消替换。")
                }
                let saved = try history.snapshot(for: projectFolder, version: checkpoint.id)
                for file in sources {
                    guard let before = saved[sourceDisplayName(for: file)], try Data(contentsOf: file) == before else {
                        throw WorkspaceError("「\(file.lastPathComponent)」未能备份，已取消替换。")
                    }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        try plan.install(from: staged)
        refreshProjectTree()
        if reconcileSources(imported: true) == true { buildNow() }
    }

    private func pickMainFile(in folder: URL, initial: Bool) {
        let chooser = NSOpenPanel()
        chooser.allowedContentTypes = [UTType(filenameExtension: "tex") ?? .plainText]
        chooser.canChooseFiles = true
        chooser.canChooseDirectories = false
        chooser.allowsMultipleSelection = false
        chooser.directoryURL = folder
        chooser.prompt = "选择主文件"
        chooser.message = initial
            ? "「\(folder.lastPathComponent)」的根目录没有 main.tex。请选择用于编译整篇论文的主 .tex 文件。"
            : "请选择「\(folder.lastPathComponent)」中用于编译整篇论文的主 .tex 文件。"
        let scope = MainFilePickerScope(folder: folder)
        chooser.delegate = scope
        present(chooser, scope: scope) { [weak self] url in self?.openMainFile(url, in: folder) }
    }

    private func present(_ chooser: NSOpenPanel, scope: MainFilePickerScope? = nil, selection: @escaping (URL) -> Void) {
        let completion: (NSApplication.ModalResponse) -> Void = { [scope] result in
            defer { withExtendedLifetime(scope) {} } // The panel's delegate is weak.
            guard result == .OK, let url = chooser.url else { return }
            Task { @MainActor in selection(url) }
        }
        if let window = NSApp.keyWindow, window.attachedSheet == nil {
            chooser.beginSheetModal(for: window, completionHandler: completion)
        } else {
            chooser.begin(completionHandler: completion)
        }
    }

    @discardableResult
    func openProject(_ url: URL) -> Bool {
        guard url.isFileURL else {
            report("请选择本机 LaTeX 项目文件夹或主 .tex 文件。", status: "无法打开工作区")
            return false
        }
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        if (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            if let entries = try? FileManager.default.contentsOfDirectory(at: file, includingPropertiesForKeys: [.isRegularFileKey]),
               let main = entries.first(where: { $0.lastPathComponent == "main.tex" && Self.canBeMainFile($0, in: file) })
                ?? entries.first(where: {
                    $0.lastPathComponent.lowercased() == "main.tex" && Self.canBeMainFile($0, in: file)
                }) {
                return openMainFile(main, in: file)
            }
            guard saveSources() else { return false }
            pickMainFile(in: file, initial: true)
            return true
        }
        let folder = projectFolder.flatMap { Self.isInside(file, directory: $0) ? $0 : nil }
            ?? file.deletingLastPathComponent()
        return openMainFile(file, in: folder)
    }

    @discardableResult
    func openMainFile(_ url: URL, in directory: URL, restoringEngine: LatexEngine? = nil) -> Bool {
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        let folder = directory.standardizedFileURL.resolvingSymlinksInPath()
        guard Self.canBeMainFile(file, in: folder) else {
            report("请选择项目文件夹内的一份主 .tex 文件。", status: "无法打开工作区")
            return false
        }
        if file == mainFile, projectFolder == folder {
            refreshFromDisk(refreshTree: true)
            return true
        }

        guard saveSources() else { return false }
        do {
            let buffer = try SourceBuffer(file: file)
            let tools = try LatexToolchain(mainFile: file, projectRoot: folder)
            let changedProject = projectFolder != folder
            let preserveSelection = projectFolder == folder && selectedFile != nil && selectedFile != file
            scheduledBuild?.cancel()
            activeBuild?.cancel()
            activeJump?.cancel()
            clearWritingTarget()
            session = UUID()
            revision = 0
            compiledRevision = nil
            lastBuild = nil
            buildQueued = false
            isBuilding = false
            toolchain = tools
            if changedProject { buffers.removeAll() }
            forceBuild = false
            buffers[file] = buffer
            projectFolder = folder
            mainFile = file
            if !preserveSelection {
                selectedFile = file
                sourceText = buffer.text
            }
            refreshProjectTree()
            if changedProject { sourceStamps = currentStamps() }
            document = nil
            sourceJump = nil
            pdfJump = nil
            buildLog = ""
            errorMessage = nil
            engine = restoringEngine ?? Self.preferredEngine(for: buffer.text)
            if changedProject {
                pane = .source
                scheduledHistory?.cancel()
                scheduledHistory = nil
                historyVersions = []
                refreshHistory()
                if historyError == nil {
                    if historyVersions.isEmpty {
                        _ = recordHistory(reason: .opened)
                    } else {
                        scheduleHistory()
                    }
                }
            }
            buildNow()
            return true
        } catch {
            report(error.localizedDescription, status: "无法打开工作区")
            return false
        }
    }

    func sourceDisplayName(for file: URL) -> String {
        if let root = projectFolder, Self.isInside(file, directory: root) {
            let prefixLength = root.path == "/" ? 1 : root.path.count + 1
            return String(file.path.dropFirst(prefixLength))
        }
        return file.lastPathComponent
    }

    func selectSource(_ file: URL) {
        refreshFromDisk()
        activeJump?.cancel()
        clearWritingTarget()
        sourceJump = nil
        trySelect(file)
    }

    func editSource(_ text: String) {
        guard let file = selectedFile, var buffer = buffers[file], text != buffer.text else { return }
        clearWritingTarget()
        sourceJump = nil
        buffer.text = text
        buffers[file] = buffer
        sourceText = text
        revision += 1
        activeJump?.cancel()
        scheduledBuild?.cancel()
        buildQueued = false
        // Save edits synchronously so closing the window during the build delay keeps the latest source.
        guard saveSources() else { return }
        scheduleBuild()
    }

    @discardableResult
    func saveNow() -> Bool {
        let hadDraft = hasUnsavedChanges
        guard saveSources() else { return false }
        if hadDraft { scheduleBuild() }
        return true
    }

    @discardableResult
    func saveExplicitly() -> Bool {
        guard projectFolder != nil else { return false }
        let previous = historyVersions.first?.id
        guard saveHistoryVersion() else {
            if !hasUnsavedChanges { status = "源码已保存 · 版本记录失败" }
            return false
        }
        status = historyVersions.first?.id == previous
            ? "源码已保存" : "源码已保存 · 版本已记录"
        return true
    }

    func reloadSelectedSource(discardChanges: Bool = false) {
        guard let file = selectedFile else { return }
        guard discardChanges || !selectedSourceHasUnsavedChanges else {
            report("当前文件有未保存的改动。可以先复制正在编辑的内容，再重新读取磁盘版本。", status: "源码尚未保存")
            return
        }
        do {
            let replacement = try SourceBuffer(file: checkedSource(file))
            clearWritingTarget()
            activeJump?.cancel()
            sourceJump = nil
            let changed = replacement.text != sourceText || selectedSourceHasUnsavedChanges
            buffers[file] = replacement
            hasUnsavedChanges = buffers.values.contains(where: \.isDirty)
            sourceText = replacement.text
            if changed {
                revision += 1
                scheduleHistory()
                buildNow()
            }
        } catch {
            report(error.localizedDescription, status: "无法重新读取源码")
        }
    }

    func setEngine(_ engine: LatexEngine) {
        guard engine != self.engine else { return }
        self.engine = engine
        clearWritingTarget()
        revision += 1
        buildNow()
    }

    func buildNow() {
        scheduledBuild?.cancel()
        startBuild()
    }

    // Track inode and change time as well as mtime. Don't reread an entire
    // project on every caret move, or treat our own atomic saves as imports.
    private func currentStamps() -> [URL: ProjectFileStamp] {
        var stamps: [URL: ProjectFileStamp] = [:]
        for file in Set(sourceFiles).union(buffers.keys) {
            stamps[file] = try? ProjectFileStamp.read(file)
        }
        return stamps
    }

    func refreshFromDisk(refreshTree: Bool = false) {
        guard projectFolder != nil else { return }
        if refreshTree { refreshProjectTree() }
        if reconcileSources() == true { buildNow() }
    }

    // nil means a conflict. Never replace an unsaved draft, even on a manual build.
    private func reconcileSources(imported: Bool = false) -> Bool? {
        guard !hasUnsavedChanges else { return nil }
        let current = currentStamps()
        guard imported || current != sourceStamps else { return false }
        activeJump?.cancel()
        sourceJump = nil
        pdfJump = nil
        clearWritingTarget()
        revision += 1
        forceBuild = true
        do {
            // An inactive editor is loaded on demand. Keep the current editor
            // and its saved-data baseline in sync before accepting new SyncTeX.
            for file in Array(buffers.keys) where current[file] != sourceStamps[file] {
                if file == selectedFile {
                    guard current[file] != nil, try checkedSource(file) == file else {
                        throw WorkspaceError("无法读取 \(file.lastPathComponent)，请检查文件是否被移走或替换成了链接。")
                    }
                    let buffer = try SourceBuffer(file: file)
                    buffers[file] = buffer
                    sourceText = buffer.text
                } else {
                    buffers[file] = nil
                }
            }
            sourceStamps = current
            scheduleHistory()
            return true
        } catch {
            report(error.localizedDescription, status: "无法同步项目文件")
            return nil
        }
    }

    func refreshHistory() {
        guard let projectFolder else { return }
        do {
            historyVersions = try history.versions(for: projectFolder)
            historyError = nil
        } catch {
            historyError = error.localizedDescription
        }
    }

    @discardableResult
    func saveHistoryVersion(label: String? = nil) -> Bool {
        guard saveNow() else {
            historyError = errorMessage
            return false
        }
        return recordHistory(reason: .manual, label: label)
    }

    func historyChanges(for version: WritingHistoryVersion) throws -> [WritingHistoryChange] {
        guard let projectFolder else { return [] }
        return try history.changes(for: projectFolder, version: version.id)
    }

    private func scheduleHistory() {
        scheduledHistory?.cancel()
        scheduledHistory = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(180))
                try Task.checkCancellation()
                guard let self else { return }
                self.scheduledHistory = nil
                if self.hasUnsavedChanges {
                    self.historyError = "当前编辑稿尚未保存。处理保存冲突后即可记录版本。"
                } else {
                    _ = self.recordHistory(reason: .automatic)
                }
            } catch is CancellationError {
                // Consecutive edits belong to the same automatic checkpoint.
            } catch { }
        }
    }

    private func recordHistory(reason: WritingHistoryReason, label: String? = nil) -> Bool {
        guard let projectFolder else { return false }
        scheduledHistory?.cancel()
        scheduledHistory = nil
        do {
            _ = try history.record(project: projectFolder, files: historyFiles(in: projectFolder), reason: reason, title: label)
            refreshHistory()
            return true
        } catch {
            historyError = error.localizedDescription
            return false
        }
    }

    private func historyFiles(in folder: URL) -> [URL] {
        WritingProjectItem.contents(of: folder).flatMap(\.editableFiles)
    }

    @discardableResult
    func restoreHistoryVersion(_ version: WritingHistoryVersion) -> Bool {
        guard let folder = projectFolder else { return false }
        guard !hasUnsavedChanges else {
            historyError = "当前编辑稿尚未保存。请先处理保存冲突，再恢复历史版本。"
            return false
        }
        var changes: [HistoryRestoreFile] = []
        do {
            let target = try history.snapshot(for: folder, version: version.id)
            for (path, after) in target.sorted(by: { $0.key < $1.key }) {
                let file = try HistoryRestoreFile.sourceURL(path, in: folder)
                let before = try HistoryRestoreFile.contents(at: file)
                if let before, buffers[file]?.matchesSavedData(before) == false {
                    throw WorkspaceError("\(path) 已在别处修改。请重新载入后再恢复版本。")
                }
                if before != after {
                    changes.append(HistoryRestoreFile(path: path, before: before, after: after))
                }
            }
            guard !changes.isEmpty else {
                status = "当前源码已与所选版本相同"
                historyError = nil
                return true
            }
            let previous = try history.record(project: folder, files: historyFiles(in: folder), reason: .beforeRestore)
            guard let checkpoint = try previous ?? history.versions(for: folder).first else {
                throw WorkspaceError("无法保存恢复前的版本。")
            }
            let saved = try history.snapshot(for: folder, version: checkpoint.id)
            guard changes.allSatisfy({ saved[$0.path] == $0.before }) else {
                throw WorkspaceError("项目文件已在别处修改。请重新载入后再恢复版本。")
            }
        } catch {
            refreshHistory()
            historyError = error.localizedDescription
            return false
        }

        scheduledBuild?.cancel()
        activeBuild?.cancel()
        activeJump?.cancel()
        scheduledHistory?.cancel()
        scheduledHistory = nil
        sourceJump = nil
        clearWritingTarget()
        pdfJump = nil
        revision += 1

        var written: [HistoryRestoreFile] = []
        var createdDirectories: [URL] = []
        do {
            for change in changes {
                try change.apply(in: folder, createdDirectories: &createdDirectories)
                written.append(change)
            }
        } catch {
            let message = error.localizedDescription
            var failures: [String] = []
            for change in written.reversed() {
                do { try change.rollback(in: folder) }
                catch { failures.append(change.path) }
            }
            for directory in createdDirectories.reversed() { _ = rmdir(directory.path) }
            if !failures.isEmpty { reloadFilesAfterRestore(changes) }
            refreshHistory()
            historyError = failures.isEmpty ? message : message + "\n需要从「恢复前」版本检查：" + failures.joined(separator: "、")
            buildNow()
            return false
        }

        reloadFilesAfterRestore(changes)
        _ = recordHistory(reason: .restored)
        buildNow()
        return true
    }

    private func reloadFilesAfterRestore(_ changes: [HistoryRestoreFile]) {
        guard let folder = projectFolder else { return }
        for change in changes {
            guard let file = try? HistoryRestoreFile.sourceURL(change.path, in: folder) else { continue }
            buffers.removeValue(forKey: file)
        }
        if let selectedFile { _ = trySelect(selectedFile) }
        refreshProjectTree()
    }

    func clearWritingTarget(_ reason: String? = nil) {
        writingTarget = nil
        writingHint = reason
    }

    func cancelWritingLocation(_ reason: String) {
        activeJump?.cancel()
        clearWritingTarget(reason)
    }

    func selectForWriting(file: URL, range: NSRange) {
        guard file == selectedFile else { return }
        activeJump?.cancel()
        setWritingTarget(file: file, range: range)
    }

    private func setWritingTarget(file: URL, range: NSRange) {
        let next = WritingTarget(session: session, revision: revision, file: file, text: sourceText, range: range)
        if next != writingTarget { writingTarget = next }
        writingHint = next == nil ? "请在源码中选择正文，避开不完整的公式和复杂命令。" : nil
    }

    func applyEnglish(_ english: String, to target: WritingTarget, editor: WritingEditorConnection) throws {
        guard target == writingTarget, target.session == session, target.revision == revision,
              target.file == selectedFile, !hasUnsavedChanges, let buffer = buffers[target.file],
              try checkedSource(target.file) == target.file,
              buffer.matchesSavedData(try Data(contentsOf: target.file)) else {
            throw WritingEditError("源码已变化或尚未保存。请核对磁盘版本，重新选中要改的文字。")
        }
        guard WritingTarget(session: session, revision: revision, file: target.file,
                            text: sourceText, range: target.range) == target else {
            throw WritingEditError("当前位置可能在命令、公式或引用里。请在源码中重新选择正文。")
        }
        if let problem = target.markerProblem(in: english) { throw WritingEditError(problem) }
        let replacement = target.replacement(for: english, in: sourceText)
        guard !replacement.isEmpty, !replacement.utf8.elementsEqual(target.original.utf8),
              let range = Range(target.range, in: sourceText) else {
            throw WritingEditError("译文为空或与原文相同，没有修改源码。")
        }
        let expected = sourceText.replacingCharacters(in: range, with: replacement)
        try editor.replace(target, in: sourceText, with: replacement)
        guard sourceText.utf8.elementsEqual(expected.utf8), !hasUnsavedChanges else {
            throw WritingEditError("未能确认写入成功。请核对编辑器中的内容和保存提示。")
        }
    }

    func jumpFromPDF(pageNumber: Int, x: CGFloat, y: CGFloat, selectedText: String? = nil,
                     end: LatexPDFLocation? = nil) {
        activeJump?.cancel()
        clearWritingTarget()
        guard pageNumber > 0, x.isFinite, y.isFinite, x >= 0, y >= 0,
              let (tools, build) = syncContext() else {
            if selectedText != nil { writingHint = "请等 PDF 更新后再选，或直接在源码中选取。" }
            return
        }
        if selectedText != nil { writingHint = "正在定位源码…" }
        let currentSession = session
        let currentRevision = revision
        let location = LatexPDFLocation(page: pageNumber, x: Double(x), y: Double(y))
        activeJump = Task { [weak self] in
            do {
                let result = try await tools.inverse(location, in: build)
                guard let self, self.isCurrentJump(currentSession, currentRevision, build) else { return }
                guard let result else {
                    self.status = "这里没有可同步的 LaTeX 源码。"
                    self.writingHint = "未找到对应源码，请在 LaTeX 中手动选择。"
                    return
                }
                let file = try self.checkedSource(result.file)
                var sameFile = true
                if let end {
                    let last = try await tools.inverse(end, in: build)
                    guard self.isCurrentJump(currentSession, currentRevision, build) else { return }
                    sameFile = last?.file == file
                }
                guard self.isSynchronized(file) else { return }
                // An unopened subfile has no buffer to compare. A changed
                // citation key can look the same as the old rendered number.
                if selectedText != nil, self.sourceStamps[file] == nil,
                   let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date,
                   modified > build.startedAt {
                    throw WorkspaceError("源码在本次编译后有变化。请重新编译 PDF 后再选择。")
                }
                guard self.trySelect(file) else {
                    self.writingHint = "无法打开对应文件，请手动选择源码。"
                    return
                }
                let match = sameFile ? selectedText.flatMap {
                    WritingPassage.match($0, in: self.sourceText, nearLine: result.line)
                } : nil
                if let match {
                    self.setWritingTarget(file: file, range: match)
                } else if selectedText != nil {
                    self.writingHint = "只能定位到附近。请在上方源码中选中要替换的正文。"
                }
                self.sourceJump = SourceJump(file: file, line: max(1, result.line), column: max(1, result.column),
                                             selection: match, followsPDFSelection: selectedText != nil)
                self.status = match == nil ? "已跳到 \(self.sourceDisplayName(for: file)) 第 \(result.line) 行"
                    : "已选中 \(self.sourceDisplayName(for: file)) 中的对应文字"
            } catch {
                guard let self, self.isCurrentJump(currentSession, currentRevision, build) else { return }
                self.writingHint = "无法定位，请在源码中手动选择。"
                self.report(error.localizedDescription, status: "无法定位源码")
            }
        }
    }

    func jumpFromSource(line: Int, column: Int) {
        guard let file = selectedFile, let (tools, build) = syncContext(), isSynchronized(file) else { return }
        activeJump?.cancel()
        let currentSession = session
        let currentRevision = revision
        let location = LatexSourceLocation(file: file, line: max(1, line), column: max(1, column))
        let currentSource = sourceText
        activeJump = Task { [weak self] in
            do {
                let result = try await tools.forward(location, in: build, sourceText: currentSource)
                guard let self, self.isCurrentJump(currentSession, currentRevision, build),
                      self.isSynchronized(file) else { return }
                guard let result, result.page > 0, result.page <= self.document?.pageCount ?? 0,
                      result.x.isFinite, result.y.isFinite else {
                    self.status = "这一行没有可同步的 PDF 位置。"
                    return
                }
                self.pdfJump = PDFJump(location: result)
                self.status = result.selectionRange != nil
                    ? "已跳到 PDF 第 \(result.page) 页的对应文字"
                    : "已跳到 PDF 第 \(result.page) 页附近"
            } catch {
                guard let self, self.isCurrentJump(currentSession, currentRevision, build) else { return }
                self.report(error.localizedDescription, status: "无法定位 PDF")
            }
        }
    }

    private func isSynchronized(_ file: URL) -> Bool {
        if let stamp = sourceStamps[file], stamp != (try? ProjectFileStamp.read(file)) {
            refreshFromDisk()
            if isBuilding { writingHint = "源码已更新，编译完成后请重新选择。" }
            return false
        }
        return true
    }

    private func checkedSource(_ file: URL) throws -> URL {
        let candidate = file.standardizedFileURL.resolvingSymlinksInPath()
        guard let root = projectFolder, candidate.isFileURL,
              WritingProjectItem.supportsEditing(candidate),
              Self.isInside(candidate, directory: root) else {
            throw WorkspaceError("请选择项目文件夹内可编辑的 LaTeX 源文件。")
        }
        return candidate
    }

    @discardableResult
    private func trySelect(_ requestedFile: URL) -> Bool {
        do {
            let file = try checkedSource(requestedFile)
            if buffers[file]?.isDirty != true {
                buffers[file] = try SourceBuffer(file: file)
            }
            guard let buffer = buffers[file] else { return false }
            if !sourceFiles.contains(file) {
                refreshProjectTree()
            }
            selectedFile = file
            sourceText = buffer.text
            return true
        } catch {
            report(error.localizedDescription, status: "无法打开源码")
            return false
        }
    }

    private func saveSources() -> Bool {
        let dirtyFiles = buffers.keys.filter { buffers[$0]?.isDirty == true }
        do {
            for file in dirtyFiles {
                guard var buffer = buffers[file], try checkedSource(file) == file else {
                    throw WorkspaceError("源码文件的位置已改变，请重新读取该文件。")
                }
                try buffer.write(to: file)
                buffers[file] = buffer
                sourceStamps[file] = try? ProjectFileStamp.read(file)
            }
            hasUnsavedChanges = false
            if !dirtyFiles.isEmpty { scheduleHistory() }
            return true
        } catch {
            hasUnsavedChanges = true
            report(error.localizedDescription, status: "源码尚未保存")
            return false
        }
    }

    private func scheduleBuild() {
        scheduledBuild?.cancel()
        if !isBuilding { status = "源码已保存 · 等待编译" }
        errorMessage = nil
        scheduledBuild = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(5))
                try Task.checkCancellation()
                self?.startBuild()
            } catch is CancellationError {
                // A newer edit or an explicit build supersedes this timer.
            } catch {}
        }
    }

    private func startBuild(retrying: Bool = false) {
        guard let toolchain, saveSources(), reconcileSources() != nil else { return }
        if isBuilding {
            buildQueued = true
            return
        }
        buildQueued = false
        let unavailable = LatexToolchain.missingTools(for: engine).filter { $0 != "synctex" }
        if !unavailable.isEmpty {
            errorMessage = nil
            status = "等待安装 LaTeX"
            buildLog = "未找到 " + unavailable.joined(separator: "、") + "。请点「一键安装 LaTeX」，或在安装后点「重新检测」。"
            return
        }
        isBuilding = true
        retryingExternalChange = retrying
        errorMessage = nil
        status = "正在编译…"
        let currentSession = session
        let currentRevision = revision
        let requestedEngine = engine
        let force = forceBuild
        forceBuild = false
        activeBuild = Task { [weak self] in
            do {
                let build = try await toolchain.compile(engine: requestedEngine, force: force)
                try Task.checkCancellation()
                self?.finishBuild(.success(build), for: currentSession, revision: currentRevision)
            } catch {
                self?.finishBuild(.failure(error), for: currentSession, revision: currentRevision)
            }
        }
    }

    private func finishBuild(_ result: Result<LatexBuild, Error>, for finishedSession: UUID, revision finishedRevision: Int) {
        guard session == finishedSession else { return }
        isBuilding = false
        activeBuild = nil
        if finishedRevision == revision && !hasUnsavedChanges {
            // Changes during compilation invalidate both outputs, even when
            // latexmk succeeded. Never expose a PDF paired with another source.
            guard let changed = reconcileSources() else { return }
            if changed {
                // A TeX generator can rewrite its own inputs on every run.
                if retryingExternalChange && !buildQueued {
                    report("编译期间源码仍在变化。请等文件保存完成后再点「编译 PDF」。", status: "等待源码稳定")
                } else {
                    startBuild(retrying: true)
                }
                return
            }
            do {
                let build = try result.get()
                guard let preview = PDFDocument(data: build.pdfData), preview.pageCount > 0, !preview.isLocked else {
                    throw WorkspaceError("编译器生成的 PDF 无法预览。")
                }
                lastBuild = build
                compiledRevision = finishedRevision
                document = preview
                pdfJump = nil
                errorMessage = nil
                writingHint = nil
                buildLog = build.log
                status = "PDF 已更新"
            } catch {
                buildLog = error.localizedDescription
                let summary = buildLog.split(whereSeparator: \.isNewline).first.map(String.init) ?? "LaTeX 编译失败。"
                report(summary, status: document == nil ? "编译未完成" : "编译未完成 · 显示上次成功的 PDF")
            }
        } else if !hasUnsavedChanges {
            status = "源码已保存 · 等待编译"
        }
        if buildQueued {
            buildQueued = false
            startBuild()
        }
    }

    private func syncContext() -> (LatexToolchain, LatexBuild)? {
        guard let toolchain, let lastBuild else {
            status = "成功编译 PDF 后即可同步位置。"
            return nil
        }
        guard compiledRevision == revision, !hasUnsavedChanges else {
            status = "源码已更改。PDF 更新后即可同步位置。"
            return nil
        }
        return (toolchain, lastBuild)
    }

    private func isCurrentJump(_ querySession: UUID, _ queryRevision: Int, _ build: LatexBuild) -> Bool {
        !Task.isCancelled && session == querySession && revision == queryRevision && lastBuild?.pdfURL == build.pdfURL
    }

    private func report(_ message: String, status: String) {
        self.status = status
        errorMessage = message
    }

    fileprivate static func isInside(_ file: URL, directory: URL) -> Bool {
        let prefix = directory.path == "/" ? "/" : directory.path + "/"
        return file.path.hasPrefix(prefix) && file != directory
    }

    fileprivate static func canBeMainFile(_ url: URL, in folder: URL) -> Bool {
        guard url.isFileURL, url.pathExtension.lowercased() == "tex" else { return false }
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        return isInside(file, directory: folder)
            && (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private static func preferredEngine(for text: String) -> LatexEngine {
        let intro = String(text.prefix(8192))
        let pattern = #"(?im)^[\t ]*%[\t ]*![\t ]*tex[\t ]+(?:ts-)?program[\t ]*=[\t ]*xelatex\b"#
        return intro.range(of: pattern, options: .regularExpression) != nil ? .xeLaTeX : .pdfLaTeX
    }
}

private struct HistoryRestoreFile {
    let path: String
    let before: Data?
    let after: Data

    static func sourceURL(_ path: String, in folder: URL) throws -> URL {
        guard try fileKind(at: folder) == mode_t(S_IFDIR), folder.resolvingSymlinksInPath().path == folder.path else {
            throw WorkspaceError("项目文件夹的位置已改变。")
        }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }),
              let name = components.last else {
            throw WorkspaceError("版本中的源码路径无效。")
        }
        var directory = folder
        for component in components.dropLast() {
            directory.appendPathComponent(String(component), isDirectory: true)
            if let kind = try fileKind(at: directory), kind != mode_t(S_IFDIR) {
                throw WorkspaceError("\(path) 的上级位置已改变。")
            }
        }
        let file = directory.appendingPathComponent(String(name))
        guard WritingProjectItem.supportsEditing(file) else {
            throw WorkspaceError("\(path) 不是可编辑的 LaTeX 源码。")
        }
        return file
    }

    static func contents(at url: URL) throws -> Data? {
        guard let kind = try fileKind(at: url) else { return nil }
        guard kind == mode_t(S_IFREG) else {
            throw WorkspaceError("\(url.lastPathComponent) 的文件类型已改变。")
        }
        return try Data(contentsOf: url)
    }

    func apply(in folder: URL, createdDirectories: inout [URL]) throws {
        let file = try Self.sourceURL(path, in: folder)
        guard try Self.contents(at: file) == before else { throw conflict() }
        if before != nil {
            try after.write(to: file, options: .atomic)
        } else {
            var directory = folder
            for component in path.split(separator: "/").dropLast() {
                directory.appendPathComponent(String(component), isDirectory: true)
                if let kind = try Self.fileKind(at: directory) {
                    guard kind == mode_t(S_IFDIR) else { throw conflict() }
                } else {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                    createdDirectories.append(directory)
                }
            }
            let staging = directory.appendingPathComponent(".zhijian-restore-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: staging) }
            try after.write(to: staging, options: .withoutOverwriting)
            try FileManager.default.moveItem(at: staging, to: file)
        }
    }

    func rollback(in folder: URL) throws {
        let file = try Self.sourceURL(path, in: folder)
        guard try Self.contents(at: file) == after else { throw conflict() }
        if let before {
            try before.write(to: file, options: .atomic)
        } else if unlink(file.path) != 0 {
            throw conflict()
        }
    }

    private func conflict() -> WorkspaceError {
        WorkspaceError("\(path) 已在别处修改。请重新载入后再恢复版本。")
    }

    private static func fileKind(at url: URL) throws -> mode_t? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info.st_mode & mode_t(S_IFMT) }
        if errno == ENOENT { return nil }
        throw WorkspaceError("无法检查 \(url.lastPathComponent) 的文件状态。")
    }
}

@MainActor
private final class MainFilePickerScope: NSObject, NSOpenSavePanelDelegate {
    let folder: URL

    init(folder: URL) { self.folder = folder }

    func panel(_ sender: Any, validate url: URL) throws {
        guard WritingWorkspaceModel.canBeMainFile(url, in: folder) else {
            throw WorkspaceError("请选择「\(folder.lastPathComponent)」内的主 .tex 文件。")
        }
    }
}

private struct SourceBuffer {
    private static let byteOrderMark = Data([0xef, 0xbb, 0xbf])
    private var savedData: Data
    private var savedText: String
    private let hasByteOrderMark: Bool
    var text: String

    var isDirty: Bool { text != savedText }

    func matchesSavedData(_ data: Data) -> Bool { savedData == data }

    init(file: URL) throws {
        guard (try file.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
            throw WorkspaceError("请选择可编辑的文本源文件。")
        }
        let data = try Data(contentsOf: file)
        hasByteOrderMark = data.starts(with: Self.byteOrderMark)
        let contents = hasByteOrderMark ? data.dropFirst(Self.byteOrderMark.count) : data[...]
        guard let decoded = String(data: contents, encoding: .utf8) else {
            throw WorkspaceError("\(file.lastPathComponent) 需要使用 UTF-8 编码才能编辑。")
        }
        savedData = data
        savedText = decoded
        text = decoded
    }

    mutating func write(to file: URL) throws {
        var data = hasByteOrderMark ? Self.byteOrderMark : Data()
        data.append(contentsOf: text.utf8)
        guard try Data(contentsOf: file) == savedData else {
            throw WorkspaceError("\(file.lastPathComponent) 已在别处修改。当前编辑稿还在工作区，可以先复制，再重新读取磁盘版本。")
        }
        try data.write(to: file, options: .atomic)
        savedData = data
        savedText = text
    }
}

struct WorkspaceError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
