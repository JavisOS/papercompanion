import AppKit
import PDFKit
import SwiftUI
import Translation
import UniformTypeIdentifiers

struct WritingWorkspaceView: View {
    @ObservedObject var model: WritingWorkspaceModel
    let viewport: WritingViewport
    @ObservedObject var translation: PDFSelectionTranslator
    let book: VocabularyBook
    @ObservedObject var setup: LatexInstaller
    @ViewState private var showSetup = false
    @AppStorage("writingShowsBuildFiles") private var showBuildFiles = false
    private var pane: WritingPane { model.pane }
    @ViewState private var expandedFolders: Set<URL> = []
    @ViewState private var importPlan: WritingImport?
    @ViewState private var importError: String?
    @ViewState private var dropFolder: URL?
    @ViewState private var dropRows: [URL: CGRect] = [:]
    @ViewState private var settingsVisible = false
    @ViewState private var historyVisible = false
    @ViewState private var showLog = false
    @ViewState private var confirmReload = false
    @ViewState private var cursor = SourceCursor(line: 1, column: 1)
    @ViewState private var exportError: String?
    @ViewState private var editor = WritingEditorConnection()
    @StateObject private var draft = WritingDraft()

    var body: some View {
        Group {
            if model.projectFolder == nil, model.errorMessage == nil {
                HStack(spacing: 36) {
                    VStack(spacing: 13) {
                        Image(systemName: "curlybraces.square")
                            .font(.system(size: 44, weight: .medium))
                            .foregroundStyle(Color.accentColor.gradient)
                            .frame(width: 90, height: 90)
                            .paperGlass(cornerRadius: 28)
                            .padding(.bottom, 8)
                        Text("打开 LaTeX 项目").font(.system(size: 26, weight: .semibold))
                        Text("选择项目文件夹或主 .tex 文件，\n一边改源码，一边看 PDF。")
                            .foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("打开项目文件夹…") { model.pickProject() }
                            .paperAction(primary: true).controlSize(.large).padding(.top, 8)
                        if setup.missing.isEmpty && !setup.busy {
                            Label("LaTeX 已就绪", systemImage: "checkmark.circle.fill")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }.frame(width: 360)
                    if !setup.missing.isEmpty || setup.busy { setupPanel }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                workspace
            }
        }
        .paperCanvas()
        .navigationTitle(model.projectFolder?.lastPathComponent ?? "写作工作区")
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("LaTeX 环境", systemImage: setup.missing.isEmpty ? "checkmark.circle" : "arrow.down.circle") {
                    checkInstallation()
                    showSetup = true
                }
                .help("检测或安装 LaTeX")
                .popover(isPresented: $showSetup) {
                    LatexSetupView(setup: setup, recheck: checkInstallation).frame(width: 338)
                }
            }
            PaperToolbarCircle {
                VocabularyBookButton()
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button("打开 LaTeX 项目…", systemImage: "folder") { model.pickProject() }
                    .help("打开项目文件夹或主 .tex 文件")
                Button("保存源码", systemImage: "externaldrive.badge.checkmark", action: saveSources)
                    .help("保存源码并记录版本（⌃S 或 ⌘S）")
                    .disabled(model.projectFolder == nil)
                Button("编译 PDF", systemImage: "arrow.clockwise") { model.buildNow() }
                    .help("立即编译 PDF 预览")
                    .keyboardShortcut("b")
                    .disabled(model.mainFile == nil || model.isBuilding)
                Button("版本历史", systemImage: "clock.arrow.circlepath") { historyVisible = true }
                    .help("查看版本与变更")
                    .disabled(model.projectFolder == nil)
            }
            PaperToolbarCircle {
                Button("导出 PDF…", systemImage: "square.and.arrow.up", action: exportPDF)
                    .help("将当前预览导出为 PDF")
                    .disabled(model.document == nil)
            }
        }
        .background {
            WritingSaveShortcut(isEnabled: model.projectFolder != nil, save: saveSources)
                .accessibilityHidden(true)
        }
        .confirmationDialog("从磁盘重新载入源码？", isPresented: $confirmReload) {
            Button("丢弃此文件的未保存修改", role: .destructive) {
                model.reloadSelectedSource(discardChanges: true)
            }
        } message: {
            Text("会恢复到此 .tex 文件当前保存在磁盘上的版本。")
        }
        .alert("无法导出 PDF", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
        .sheet(isPresented: $settingsVisible) { APISettings(model: translation) }
        .sheet(isPresented: $historyVisible) { WritingHistoryView(model: model) }
        .translationTask(translation.localConfiguration) { session in
            await translation.runLocal(session)
        }
        .onChange(of: model.engine, initial: true) { _, engine in setup.refresh(for: engine) }
        .onChange(of: model.buildLog) { _, _ in checkInstallation() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshFromDisk(refreshTree: true)
            checkInstallation()
        }
        .task(id: setup.phase == .waiting) {
            while setup.phase == .waiting && !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                if NSApp.isActive { checkInstallation() }
            }
        }
        .onChange(of: model.projectFolder, initial: true) { _, _ in
            expandedFolders = []
            importPlan = nil
            dropFolder = nil
            revealSelectedFile()
            showLog = false
        }
        .onChange(of: model.document, initial: true) { _, document in
            translation.resetSelection()
            translation.vocabulary.open(document, scope: model.mainFile.map(VocabularyScope.project))
        }
        .onChange(of: model.mainFile) { _, _ in draft.clear() }
        .onChange(of: model.sourceJump) { _, jump in
            if let jump, !jump.followsPDFSelection, pane != .writing { model.pane = .source }
        }
        .onChange(of: model.selectedFile) { _, _ in revealSelectedFile() }
        .onDisappear {
            viewport.capture()
            draft.clear()
            model.clearWritingTarget()
            translation.resetSelection()
            translation.vocabulary.cancel()
        }
    }

    private var setupPanel: some View {
        LatexSetupView(setup: setup, recheck: checkInstallation)
            .paperGlass(cornerRadius: 24)
    }

    private func checkInstallation() {
        let wasMissingCompiler = setup.requiresCompiler
        setup.refresh(for: model.engine)
        if wasMissingCompiler, !setup.requiresCompiler, model.mainFile != nil, !model.isBuilding {
            model.buildNow()
        }
    }

    private var workspace: some View {
        VStack(spacing: 0) {
            HSplitView {
                projectSidebar
                    .frame(minWidth: 170, idealWidth: 207, maxWidth: 320, maxHeight: .infinity)

                VStack(spacing: 0) {
                    paneHeader {
                        Label("PDF 预览", systemImage: "doc.richtext")
                        Spacer()
                        if let document = model.document {
                            Text("\(document.pageCount) 页").foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    ZStack {
                        if model.document != nil {
                            WritingPDFCanvas(model: model, viewport: viewport, translator: translation, translatesSelection: pane == .translation,
                                             followsSelection: pane.showsSource, selectsSentences: pane == .writing)
                        } else if setup.requiresCompiler || setup.busy {
                            GeometryReader { proxy in
                                ScrollView {
                                    setupPanel.padding(14)
                                        .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                                }
                            }
                        } else {
                            ContentUnavailableView(
                                model.isBuilding ? "正在生成 PDF…" : "等待 PDF 预览",
                                systemImage: "doc.richtext",
                                description: Text("编译成功后，预览会自动显示在这里。")
                            )
                            .allowsHitTesting(false)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .paperCanvas()
                }
                .frame(minWidth: 340, idealWidth: 624, maxWidth: .infinity, maxHeight: .infinity)

                VStack(spacing: 0) {
                    paneHeader {
                        PaperGlassPicker(label: "右侧面板", choices: WritingPane.allCases, selection: $model.pane, title: \.rawValue)
                            .frame(maxWidth: 276)
                        Spacer(minLength: 0)
                        if pane != .source {
                            Button("API 设置", systemImage: "gearshape") { settingsVisible = true }
                                .paperRoundAction()
                                .help("API 设置")
                        }
                    }
                    ZStack(alignment: .topLeading) {
                        WritingSplit(showsDraft: pane == .writing) {
                            sourcePane
                        } draft: {
                            WritingDraftPane(model: model, translation: translation, draft: draft,
                                             editor: editor, settings: { settingsVisible = true })
                        }
                        .opacity(pane.showsSource ? 1 : 0)
                        .allowsHitTesting(pane.showsSource)
                        .accessibilityHidden(!pane.showsSource)
                        if pane == .translation {
                            TranslationPane(
                                model: translation,
                                openSettings: { settingsVisible = true },
                                selectionHint: "在中间的 PDF 里选中英文，中文会显示在这里。"
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .paperCanvas()
                        } else if pane == .vocabulary {
                            VocabularyPane(discovery: translation.vocabulary, book: book,
                                           configuration: translation.preferences.api,
                                           source: model.document == nil ? nil : model.projectFolder?.lastPathComponent,
                                           openSettings: { settingsVisible = true })
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                .paperCanvas()
                        }
                    }
                }
                .frame(minWidth: 350, idealWidth: 485, maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
            if showLog && !model.buildLog.isEmpty {
                ScrollView([.horizontal, .vertical]) {
                    Text(verbatim: model.buildLog)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(height: 148)
                .background(Color(nsColor: .textBackgroundColor))
                Divider()
            }
            HStack(spacing: 10) {
                if model.isBuilding { ProgressView().controlSize(.small) }
                Text(model.status).lineLimit(2)
                if !setup.missing.isEmpty && model.document != nil {
                    Button(setup.requiresCompiler ? "安装 LaTeX…" : "安装 SyncTeX…") { showSetup = true }
                        .buttonStyle(.link)
                }
                Spacer()
                if setup.missing.isEmpty { Text("⌃ 点击双向定位").fixedSize() }
                Picker("编译引擎", selection: Binding(get: { model.engine }, set: model.setEngine)) {
                    ForEach(LatexEngine.allCases) { engine in
                        Text(engine.title).tag(engine)
                    }
                }
                .labelsHidden()
                .fixedSize()
                Button(showLog ? "收起日志" : "编译日志") { showLog.toggle() }
                    .disabled(model.buildLog.isEmpty)
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.regularMaterial)
        }
    }

    private var projectSidebar: some View {
        VStack(spacing: 0) {
            paneHeader {
                Text("项目文件").lineLimit(1)
                Spacer(minLength: 0)
                if model.isImporting {
                    ProgressView().controlSize(.small)
                } else {
                    Button("添加项目文件…", systemImage: "plus") { chooseProjectFiles() }
                        .buttonStyle(.borderless).labelStyle(.iconOnly)
                        .help("复制文件到项目根目录，也可以从访达拖到下方文件夹")
                        .disabled(model.projectFolder == nil || importPlan != nil)
                }
                Button("显示编译辅助文件", systemImage: showBuildFiles ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill") {
                    showBuildFiles.toggle()
                }
                .buttonStyle(.borderless).labelStyle(.iconOnly)
                .help(showBuildFiles ? "隐藏编译辅助文件" : "显示编译辅助文件")
                .accessibilityValue(showBuildFiles ? "已显示" : "已隐藏")
                Button("刷新项目文件", systemImage: "arrow.clockwise") { model.refreshFromDisk(refreshTree: true) }
                    .buttonStyle(.borderless)
                    .labelStyle(.iconOnly)
                    .help("刷新文件列表，同步外部修改并重新编译")
                    .disabled(model.projectFolder == nil)
            }
            if let plan = importPlan {
                replacementPrompt(plan)
            }
            if let importError {
                HStack(alignment: .top) {
                    Text(importError).font(.callout).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button("关闭", systemImage: "xmark.circle.fill") { self.importError = nil }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
                .padding(10)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                .padding(6)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(showBuildFiles ? model.projectTree : model.projectTree.filter { !$0.isBuildFile }) { item in
                        ProjectFileRow(
                            item: item,
                            selected: model.selectedFile,
                            main: model.mainFile,
                            showBuildFiles: showBuildFiles,
                            expandedFolders: $expandedFolders,
                            dropFolder: dropFolder,
                            open: { file in
                                model.selectSource(file)
                                if model.selectedFile == file && pane != .writing { model.pane = .source }
                            },
                            setMain: { file in model.setMainFile(file) }
                        )
                    }
                }
                .padding(6)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onPreferenceChange(ProjectRowFrames.self) { dropRows = $0 }
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("编译主文件").font(.system(size: 10)).foregroundStyle(.secondary)
                    Text(model.mainFile.map(model.sourceDisplayName(for:)) ?? "请选择主文件")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Button("选择编译主文件…", systemImage: "ellipsis.circle") { model.chooseMainFile() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("选择编译主文件")
                    .disabled(model.projectFolder == nil)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .paperGlass(cornerRadius: 14)
            .padding(8)
        }
        .background(.thinMaterial)
        .coordinateSpace(name: "projectSidebar")
        .contentShape(Rectangle())
        .onDrop(of: [.fileURL], delegate: ProjectDrop(root: importPlan == nil && !model.isImporting ? model.projectFolder : nil, frames: dropRows,
                                                      target: $dropFolder, receive: receiveProjectFiles))
        .overlay {
            if let dropFolder {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 2)
                    .overlay(alignment: .bottom) {
                        Label("复制到 \(dropFolder.lastPathComponent)", systemImage: "doc.on.doc")
                            .lineLimit(1).truncationMode(.middle).padding(9)
                            .background(.regularMaterial, in: Capsule()).padding(10)
                    }
                    .allowsHitTesting(false)
            }
        }
    }

    private func replacementPrompt(_ plan: WritingImport) -> some View {
        let names = plan.replacements
        return VStack(alignment: .leading, spacing: 8) {
            Label("替换同名文件？", systemImage: "doc.on.doc")
                .font(.headline)
            Text("复制到「\(model.sourceDisplayName(for: plan.directory))」")
                .font(.callout).lineLimit(2).truncationMode(.middle).help(plan.directory.path)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(names, id: \.self) { file in
                        Text(verbatim: file.lastPathComponent)
                            .font(.callout.monospaced()).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: min(88, CGFloat(names.count) * 22 + 12))
            if plan.entries.count > names.count {
                Text("同时新增 \(plan.entries.count - names.count) 个文件。")
            }
            Text("替换前会保存源码版本。图片、PDF 等附件不会备份。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer(minLength: 0)
                Button("取消") { importPlan = nil }
                Button("替换", role: .destructive) {
                    importPlan = nil
                    install(plan, replacing: true)
                }
                .buttonStyle(.borderedProminent).tint(.red)
            }
            .controlSize(.small)
        }
        .padding(10)
        .paperGlass(cornerRadius: 12)
        .padding(6)
    }

    private func chooseProjectFiles() {
        guard let root = model.projectFolder, let window = NSApp.keyWindow else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = true
        picker.prompt = "添加到项目"
        picker.message = "复制到「\(root.lastPathComponent)」。同名文件会先询问。"
        picker.beginSheetModal(for: window) { result in
            if result == .OK { prepareImport(picker.urls, into: root) }
        }
    }

    private func receiveProjectFiles(_ providers: [NSItemProvider], into directory: URL) {
        var files: [URL] = []
        var remaining = providers.count
        for provider in providers {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                Task { @MainActor in
                    if let data, let file = URL(dataRepresentation: data, relativeTo: nil), file.isFileURL {
                        files.append(file)
                    }
                    remaining -= 1
                    guard remaining == 0 else { return }
                    guard files.count == providers.count else {
                        importError = "无法读取拖入的文件。请从访达重新拖入，或点击「+」选择文件。"
                        return
                    }
                    prepareImport(files, into: directory)
                }
            }
        }
    }

    private func prepareImport(_ files: [URL], into folder: URL) {
        guard importPlan == nil else { return }
        importError = nil
        do {
            let plan = try model.prepareImport(files, into: folder)
            if plan.replacements.isEmpty { install(plan) }
            else { importPlan = plan }
        } catch { importError = error.localizedDescription }
    }

    private func install(_ plan: WritingImport, replacing: Bool = false) {
        Task { @MainActor in
            do {
                try await model.importFiles(plan, replacing: replacing)
                if plan.directory != model.projectFolder { expandedFolders.insert(plan.directory) }
            } catch { importError = error.localizedDescription }
        }
    }

    private var sourcePane: some View {
        VStack(spacing: 0) {
            if let file = model.selectedFile {
                paneHeader {
                    Label(model.sourceDisplayName(for: file), systemImage: "chevron.left.forwardslash.chevron.right")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(file.path)
                    Spacer(minLength: 6)
                    Text("第 \(cursor.line) 行 · 第 \(cursor.column) 列")
                        .foregroundStyle(.secondary)
                        .fixedSize()
                    Menu {
                        Button("从磁盘重新载入") {
                            if model.selectedSourceHasUnsavedChanges {
                                confirmReload = true
                            } else {
                                model.reloadSelectedSource()
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .accessibilityLabel("源码文件操作")
                }
                Divider()
                LatexSourceEditor(
                    viewport: viewport,
                    file: file,
                    text: model.sourceText,
                    jump: model.sourceJump,
                    isActive: pane.showsSource,
                    connection: editor,
                    edit: model.editSource,
                    select: model.selectForWriting,
                    navigate: { model.jumpFromSource(line: $0.line, column: $0.column) },
                    cursorChanged: { cursor = $0 }
                )
            } else {
                ContentUnavailableView("选择一个源码文件", systemImage: "curlybraces")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func revealSelectedFile() {
        guard let file = model.selectedFile, let root = model.projectFolder else { return }
        var parent = file.deletingLastPathComponent()
        while parent != root && parent.path != "/" {
            expandedFolders.insert(parent)
            parent.deleteLastPathComponent()
        }
    }

    private func paneHeader<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8, content: content)
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 12)
            .frame(height: 43)
    }

    private func saveSources() {
        _ = model.saveExplicitly()
    }

    private func exportPDF() {
        guard let document = model.document else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = (model.mainFile?.deletingPathExtension().lastPathComponent ?? "论文") + ".pdf"
        panel.directoryURL = model.mainFile?.deletingLastPathComponent()
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            guard document.write(to: url) else {
                exportError = "无法写入所选位置。"
                return
            }
        }
    }
}

private struct WritingSaveShortcut: NSViewRepresentable {
    let isEnabled: Bool
    let save: () -> Void

    func makeNSView(context: Context) -> ShortcutView { ShortcutView() }

    func updateNSView(_ view: ShortcutView, context: Context) {
        view.save = isEnabled ? save : nil
    }

    final class ShortcutView: NSView {
        var save: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, event.window === window, window.isKeyWindow,
                      window.attachedSheet == nil, let save,
                      event.charactersIgnoringModifiers?.lowercased() == "s" else { return event }
                let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
                guard modifiers == .command || modifiers == .control,
                      (window.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return event }
                if !event.isARepeat { save() }
                return nil
            }
        }

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
    }
}

private struct ProjectRowFrames: PreferenceKey {
    static let defaultValue: [URL: CGRect] = [:]
    static func reduce(value: inout [URL: CGRect], nextValue: () -> [URL: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, last in last })
    }
}

// A single destination covers the rows and the empty space below them.
private struct ProjectDrop: DropDelegate {
    let root: URL?
    let frames: [URL: CGRect]
    @Binding var target: URL?
    let receive: ([NSItemProvider], URL) -> Void

    private func folder(at point: CGPoint) -> URL? {
        guard root != nil else { return nil }
        guard let row = frames.first(where: { $0.value.minY <= point.y && point.y < $0.value.maxY })?.key else { return root }
        return row.hasDirectoryPath ? row : row.deletingLastPathComponent()
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        target = folder(at: info.location)
        return DropProposal(operation: target == nil ? .forbidden : .copy)
    }

    func dropExited(info: DropInfo) { target = nil }

    func performDrop(info: DropInfo) -> Bool {
        target = nil
        let providers = info.itemProviders(for: [.fileURL])
        guard let folder = folder(at: info.location), !providers.isEmpty else { return false }
        receive(providers, folder)
        return true
    }
}

private struct ProjectFileRow: View {
    let item: WritingProjectItem
    let selected: URL?
    let main: URL?
    let showBuildFiles: Bool
    @Binding var expandedFolders: Set<URL>
    let dropFolder: URL?
    let open: (URL) -> Void
    let setMain: (URL) -> Void

    var body: some View {
        if let children = item.children {
            DisclosureGroup(isExpanded: Binding(
                get: { expandedFolders.contains(item.url) },
                set: { if $0 { expandedFolders.insert(item.url) } else { expandedFolders.remove(item.url) } }
            )) {
                ForEach(showBuildFiles ? children : children.filter { !$0.isBuildFile }) { child in
                    ProjectFileRow(item: child, selected: selected, main: main, showBuildFiles: showBuildFiles, expandedFolders: $expandedFolders,
                                   dropFolder: dropFolder, open: open, setMain: setMain)
                        .padding(.leading, 16)
                }
            } label: {
                Label(item.name, systemImage: "folder").lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
                    .contentShape(Rectangle())
                    .background(dropFolder == item.url ? Color.accentColor.opacity(0.19) : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .background(rowFrame)
            }
        } else if item.isEditable {
            Button { open(item.url) } label: { fileLabel(icon: "doc.text") }
                .buttonStyle(.plain)
                .background(selected == item.url ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityAddTraits(selected == item.url ? .isSelected : [])
                .contextMenu {
                    if item.url.pathExtension.lowercased() == "tex" && item.url != main {
                        Button("设为编译主文件") { setMain(item.url) }
                    }
                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                }
        } else {
            fileLabel(icon: "doc")
                .foregroundStyle(.secondary)
                .contextMenu {
                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                }
        }
    }

    private var rowFrame: some View {
        GeometryReader { proxy in
            Color.clear.preference(key: ProjectRowFrames.self, value: [item.url: proxy.frame(in: .named("projectSidebar"))])
        }
    }

    private func fileLabel(icon: String) -> some View {
        HStack(spacing: 5) {
            Label(item.name, systemImage: icon).lineLimit(1).truncationMode(.middle)
                .labelStyle(.titleAndIcon)
            Spacer(minLength: 0)
            if item.url == main {
                Text("主文件").font(.caption2).foregroundStyle(.secondary).fixedSize()
            }
        }
        .padding(.horizontal, 6)
        .frame(minHeight: 30)
        .contentShape(Rectangle())
        .background(rowFrame)
        .help(item.name)
    }
}

@MainActor
private final class ControlClickMonitor {
    private let eventMonitor: Any?

    init(view: NSView, action: @escaping (NSPoint) -> Bool) {
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak view] event in
            guard let view, let window = view.window, event.window === window,
                  event.modifierFlags.contains(.control) else { return event }
            let point = view.convert(event.locationInWindow, from: nil)
            guard view.visibleRect.contains(point), action(point) else { return event }
            return nil
        }
    }

    deinit {
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
    }
}

private struct WritingPDFCanvas: NSViewRepresentable {
    @ObservedObject var model: WritingWorkspaceModel
    let viewport: WritingViewport
    let translator: PDFSelectionTranslator
    let translatesSelection: Bool
    let followsSelection: Bool
    let selectsSentences: Bool

    func makeCoordinator() -> Coordinator { Coordinator(model: model, translator: translator) }

    func makeNSView(context: Context) -> PDFView {
        let view = ZoomablePDFView()
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.backgroundColor = .underPageBackgroundColor
        view.minScaleFactor = 0.15
        view.maxScaleFactor = 6
        view.autoScales = true
        context.coordinator.observe(view)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        let document = model.document
        context.coordinator.replaceDocument(document, in: view, viewport: viewport)
        context.coordinator.configureTranslation(translatesSelection, in: view)
        context.coordinator.passage.configure(follow: followsSelection, sentences: selectsSentences, view: view)
        if let jump = model.pdfJump {
            context.coordinator.apply(jump, in: view)
        }
    }

    @MainActor
    final class Coordinator {
        private weak var model: WritingWorkspaceModel?
        private weak var translator: PDFSelectionTranslator?
        private var monitor: ControlClickMonitor?
        private var selectionObserver: NSObjectProtocol?
        private var translatesSelection = false
        private var lastJump: UUID?
        let passage = WritingPDFLink()

        init(model: WritingWorkspaceModel, translator: PDFSelectionTranslator) {
            self.model = model
            self.translator = translator
        }

        deinit {
            if let selectionObserver { NotificationCenter.default.removeObserver(selectionObserver) }
        }

        func observe(_ view: PDFView) {
            passage.observe(view, model: model)
            translator?.vocabulary.attach(view)
            selectionObserver = NotificationCenter.default.addObserver(forName: .PDFViewSelectionChanged, object: view, queue: .main) { [weak self, weak view] _ in
                Task { @MainActor in
                    if let view {
                        self?.translator?.vocabulary.selectionChanged(in: view)
                        self?.translateSelection(in: view)
                        self?.passage.selectionChanged(view)
                    }
                }
            }
            monitor = ControlClickMonitor(view: view) { [weak self, weak view] point in
                guard let view, let document = view.document,
                      let page = view.page(for: point, nearest: false) else { return false }
                let index = document.index(for: page)
                guard (0..<document.pageCount).contains(index) else { return false }
                let media = self?.pageBounds(page) ?? .zero
                let coordinate = view.convert(point, to: page)
                if self?.passage.handleControlClick(view, page: page, point: coordinate) != true {
                    self?.model?.jumpFromPDF(pageNumber: index + 1, x: coordinate.x - media.minX, y: media.maxY - coordinate.y)
                }
                return true
            }
        }

        func configureTranslation(_ enabled: Bool, in view: PDFView) {
            guard translatesSelection != enabled else { return }
            translatesSelection = enabled
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, translatesSelection == enabled else { return }
                if enabled, let view {
                    translateSelection(in: view)
                } else {
                    translator?.leaveTranslationPane()
                }
            }
        }

        private func translateSelection(in view: PDFView) {
            guard translatesSelection, let document = view.document, document === model?.document else { return }
            translator?.changeSelection(view.currentSelection)
        }

        func replaceDocument(_ document: PDFDocument?, in view: PDFView, viewport: WritingViewport) {
            guard view.document !== document, let file = model?.mainFile else { return }
            let position = viewport.preview(for: file)
            view.document = document
            view.highlightedSelections = nil
            viewport.attachPDF(view, file: file)
            guard let document, let position else {
                view.autoScales = true
                return
            }
            DispatchQueue.main.async { [weak view] in
                guard let view, view.document === document,
                      let scrollView = view.documentView?.enclosingScrollView else { return }
                _ = position.restore(in: view, scrollView: scrollView)
            }
        }

        func apply(_ jump: WritingWorkspaceModel.PDFJump, in view: PDFView) {
            guard lastJump != jump.id, let document = view.document,
                  (1...document.pageCount).contains(jump.location.page),
                  let page = document.page(at: jump.location.page - 1) else { return }
            lastJump = jump.id
            let bounds = pageBounds(page)
            let point = CGPoint(x: bounds.minX + jump.location.x, y: bounds.maxY - jump.location.y)
            DispatchQueue.main.async { [weak view] in
                guard let view, view.document === document else { return }
                let matchedText = jump.location.selectionRange.flatMap { range -> PDFSelection? in
                    let count = page.numberOfCharacters
                    guard range.location >= 0, range.location < count,
                          range.length > 0, range.length <= count - range.location else { return nil }
                    return page.selection(for: range)
                }
                let selection = matchedText
                    ?? page.selectionForLine(at: point)
                    ?? page.selectionForLine(at: CGPoint(x: point.x + 3, y: point.y + 4))
                if let selection {
                    selection.color = NSColor.systemBlue.withAlphaComponent(0.25)
                    view.highlightedSelections = [selection]
                    view.go(to: selection.bounds(for: page).insetBy(dx: -7, dy: -12), on: page)
                } else {
                    view.highlightedSelections = nil
                    view.go(to: CGRect(x: point.x - 4, y: point.y - 11, width: 8, height: 22), on: page)
                }
            }
        }

        private func pageBounds(_ page: PDFPage) -> CGRect {
            page.pageRef?.getBoxRect(.mediaBox) ?? page.bounds(for: .mediaBox)
        }
    }
}

private struct LatexSourceEditor: NSViewRepresentable {
    let viewport: WritingViewport
    let file: URL
    let text: String
    let jump: WritingWorkspaceModel.SourceJump?
    let isActive: Bool
    let connection: WritingEditorConnection
    let edit: (String) -> Void
    let select: (URL, NSRange) -> Void
    let navigate: (SourceCursor) -> Void
    let cursorChanged: (SourceCursor) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.delegate = context.coordinator
        editor.setAccessibilityLabel("LaTeX 源码")
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isContinuousSpellCheckingEnabled = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.textContainerInset = NSSize(width: 11, height: 11)
        context.coordinator.observe(editor)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        context.coordinator.parent = self
        context.coordinator.update(editor)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: LatexSourceEditor
        private var activeFile: URL?
        private var lastJump: UUID?
        private var applyingUpdate = false
        private var monitor: ControlClickMonitor?

        init(parent: LatexSourceEditor) { self.parent = parent }

        func observe(_ editor: NSTextView) {
            monitor = ControlClickMonitor(view: editor) { [weak self, weak editor] point in
                guard let self, let editor, parent.isActive else { return false }
                let index = editor.characterIndexForInsertion(at: point)
                let cursor = SourceCursor(in: editor.string as NSString, at: index)
                // A deferred selection callback would cancel the forward SyncTeX
                // query immediately after starting it.
                applyingUpdate = true
                editor.setSelectedRange(NSRange(location: min(index, (editor.string as NSString).length), length: 0))
                applyingUpdate = false
                parent.select(parent.file, editor.selectedRange())
                reportCursor(editor, at: editor.selectedRange().location)
                parent.navigate(cursor)
                return true
            }
        }

        func update(_ editor: NSTextView) {
            if !parent.isActive, editor.window?.firstResponder === editor {
                editor.window?.makeFirstResponder(nil)
            }
            // SwiftUI opacity alone leaves AppKit's I-beam cursor rectangles
            // underneath the vocabulary and translation panels. Keep the text
            // storage, selection and undo manager mounted, but hide the native view.
            if editor.isHidden == parent.isActive {
                if !parent.isActive { parent.viewport.capture() }
                editor.isHidden = !parent.isActive
                editor.window?.invalidateCursorRects(for: editor)
            }
            editor.isEditable = parent.isActive
            guard parent.isActive else { return }
            parent.connection.editor = editor
            parent.connection.file = parent.file
            guard activeFile != parent.file || !editor.hasMarkedText() else { return }
            applyingUpdate = true
            defer { applyingUpdate = false }
            if activeFile != parent.file || editor.string != parent.text {
                let saved = activeFile == parent.file ? EditorPosition(editor)
                    : (activeFile == nil ? parent.viewport.position(for: parent.file) : nil)
                activeFile = parent.file
                parent.viewport.attachEditor(editor, file: parent.file)
                editor.undoManager?.removeAllActions(withTarget: editor)
                editor.string = parent.text
                editor.setSelectedRange(NSRange(location: 0, length: 0))
                editor.scrollRangeToVisible(NSRange(location: 0, length: 0))
                reportCursor(editor, at: 0)
                if let saved, parent.jump == nil {
                    let file = parent.file
                    DispatchQueue.main.async { [weak self, weak editor] in
                        guard let self, let editor, activeFile == file, parent.jump == nil,
                              !editor.hasMarkedText(), editor.string == parent.text else { return }
                        applyingUpdate = true
                        defer { applyingUpdate = false }
                        editor.enclosingScrollView?.layoutSubtreeIfNeeded()
                        saved.restore(in: editor)
                        reportCursor(editor, at: editor.selectedRange().location)
                    }
                }
            }
            guard let jump = parent.jump, jump.file == activeFile, jump.id != lastJump else { return }
            lastJump = jump.id
            let contents = editor.string as NSString
            let offset = jump.selection ?? SourceCursor(line: jump.line, column: jump.column).range(in: contents)
            if !jump.followsPDFSelection { editor.window?.makeFirstResponder(editor) }
            editor.setSelectedRange(offset)
            editor.scrollRangeToVisible(offset)
            let line = contents.lineRange(for: offset)
            if jump.selection == nil && line.length > 0 { editor.showFindIndicator(for: line) }
            reportCursor(editor, at: offset.location)
        }

        func textDidChange(_ notification: Notification) {
            guard !applyingUpdate, let editor = notification.object as? NSTextView, !editor.hasMarkedText() else { return }
            parent.edit(editor.string)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !applyingUpdate, let editor = notification.object as? NSTextView else { return }
            reportCursor(editor, at: editor.selectedRange().location)
            guard parent.isActive, let file = activeFile, editor.window?.firstResponder === editor,
                  !editor.hasMarkedText() else { return }
            let selected = editor.selectedRange()
            parent.select(file, selected)
        }

        private func reportCursor(_ editor: NSTextView, at location: Int) {
            let cursor = SourceCursor(in: editor.string as NSString, at: location)
            let file = activeFile
            DispatchQueue.main.async { [weak self] in
                guard let self, self.activeFile == file else { return }
                self.parent.cursorChanged(cursor)
            }
        }
    }
}
