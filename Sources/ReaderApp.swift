import AppKit
import PDFKit
import SwiftMath
import SwiftUI
import Translation
import UniformTypeIdentifiers

// The property wrapper is available when building with standalone Command Line Tools.
typealias ViewState<Value> = SwiftUI.State<Value>

@main
struct PaperCompanionApp: App {
    @Environment(\.openWindow) private var openWindow
    @NSApplicationDelegateAdaptor(PaperWorkspaceLifecycle.self) private var lifecycle
    @StateObject private var model = ReaderModel()
    @StateObject private var writing = WritingWorkspaceModel()
    @StateObject private var latex = LatexInstaller()
    @StateObject private var updates = PaperUpdates()

    var body: some Scene {
        Window("纸间", id: "reader") {
            ReaderRoot(openWriting: openWriting)
                .environmentObject(model)
                .frame(minWidth: 780, minHeight: 530)
                .onAppear {
                    lifecycle.start(reader: model, writing: writing) { openWindow(id: "writing") }
                }
                .onOpenURL { url in
                    lifecycle.explicitOpen = true
                    if url.pathExtension.lowercased() == "tex" {
                        openWindow(id: "writing")
                        writing.openProject(url)
                    } else {
                        model.requestImport(url)
                    }
                }
        }
        .defaultSize(width: 1320, height: 840)
        .defaultLaunchBehavior(.presented)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Toggle("启动时恢复上次阅读和写作", isOn: Binding(
                    get: { lifecycle.enabled }, set: { lifecycle.enabled = $0 }
                ))
                Divider()
                if updates.isConfigured {
                    Button("检查更新…", action: updates.check).disabled(!updates.canCheck)
                    Toggle("自动检查更新", isOn: Binding(
                        get: { updates.automaticallyChecks }, set: updates.setAutomaticChecks
                    ))
                }
            }
            CommandGroup(replacing: .newItem) {
                Button("打开 PDF…") { model.pickPDF() }
                    .keyboardShortcut("o")
                Button("打开 LaTeX 项目…") {
                    openWindow(id: "writing")
                    DispatchQueue.main.async { writing.pickProject() }
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .help) {
                Button("纸间帮助") { openWindow(id: "help") }
            }
            CommandMenu("阅读") {
                Button("打开单词本") { openWindow(id: "vocabulary") }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                Divider()
                Button("放大 PDF") { model.zoomIn() }
                    .keyboardShortcut("+")
                    .disabled(model.current == nil)
                Button("缩小 PDF") { model.zoomOut() }
                    .keyboardShortcut("-")
                    .disabled(model.current == nil)
                Button("适合窗口") { model.fitPage() }
                    .keyboardShortcut("0")
                    .disabled(model.current == nil)
                Divider()
                Button(model.showPanel ? "隐藏右侧面板" : "显示右侧面板") { model.showPanel.toggle() }
                    .keyboardShortcut("\\", modifiers: .command)
                Button("重新载入当前 PDF") { model.reload() }
                    .keyboardShortcut("r")
                    .disabled(model.current == nil)
            }
        }

        Window("写作工作区", id: "writing") {
            WritingWorkspaceView(model: writing, viewport: lifecycle.viewport, translation: model.writingTranslation,
                                 book: model.vocabularyBook, setup: latex)
                .frame(minWidth: 930, minHeight: 510)
                .background { WritingWindowReference(lifecycle: lifecycle) }
                .onAppear {
                    lifecycle.writing = writing
                    if lifecycle.returnToReader {
                        lifecycle.returnToReader = false
                        DispatchQueue.main.async { openWindow(id: "reader") }
                    }
                }
        }
        .defaultSize(width: 1350, height: 850)
        .restorationBehavior(.disabled)
        .windowResizability(.contentMinSize)

        Window("单词本", id: "vocabulary") {
            VocabularyBookView(book: model.vocabularyBook)
                .frame(minWidth: 680, minHeight: 500)
        }
        .defaultSize(width: 860, height: 630)
        .windowResizability(.contentMinSize)

        Window("纸间帮助", id: "help") {
            PaperHelpView()
        }
        .defaultSize(width: 820, height: 600)
        .windowResizability(.contentMinSize)
    }

    private func openWriting(_ pdf: URL?) {
        if pdf == nil { lifecycle.resumeProject() }
        openWindow(id: "writing")
        guard let pdf else { return }
        let source = pdf.deletingPathExtension().appendingPathExtension("tex")
        if (try? source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            writing.openProject(source)
        } else {
            DispatchQueue.main.async { writing.pickProject(in: pdf.deletingLastPathComponent()) }
        }
    }
}

@MainActor
private final class PaperWorkspaceLifecycle: NSObject, NSApplicationDelegate, ObservableObject {
    weak var reader: ReaderModel?
    weak var writing: WritingWorkspaceModel?
    weak var writingWindow: NSWindow?
    let viewport = WritingViewport()
    private var started = false
    private var ready = false
    private var finishing = false
    private var session = PaperSession()
    var explicitOpen = false
    var returnToReader = false
    @Published var enabled = UserDefaults.standard.object(forKey: PaperSession.preference) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(enabled, forKey: PaperSession.preference)
            if !enabled {
                session = PaperSession()
                if let reader { try? session.save(to: reader.store) }
            }
        }
    }

    func start(reader: ReaderModel, writing: WritingWorkspaceModel, openWriting: @escaping () -> Void) {
        guard !started else { return }
        started = true
        self.reader = reader
        self.writing = writing
        if enabled { session = PaperSession.load(from: reader.store) }
        // Let Finder's open request take precedence over any previous documents.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer { ready = true }
            guard enabled, !explicitOpen, reader.pendingImport == nil, writing.mainFile == nil else { return }
            session.restoreReader(reader)
            if session.writingOpen, resumeProject() {
                returnToReader = !session.writingInFront && reader.current != nil
                openWriting()
            }
        }
    }

    @discardableResult
    func resumeProject() -> Bool {
        guard enabled, let writing, writing.mainFile == nil, let project = session.project else { return false }
        if project.restore(writing, views: viewport) { return true }
        session.project = nil
        reader?.notice = ReaderNotice(title: "未能恢复写作项目",
                                      message: "上次的主文件不存在、已被替换或无法读取。请按 ⇧⌘O 重新选择项目。")
        return false
    }

    private func saveSession() {
        guard ready, enabled, !finishing, let reader, let writing else { return }
        session.paperID = reader.current?.entryID
        session.readerPanel = reader.panel.rawValue
        session.showsPanel = reader.showPanel
        if writing.mainFile != nil { session.project = PaperSession.Project(writing, views: viewport) }
        session.writingOpen = writing.mainFile != nil && (writingWindow?.isVisible == true || writingWindow?.isMiniaturized == true)
        session.writingInFront = writingWindow?.isMainWindow == true
        do { try session.save(to: reader.store) }
        catch { NSLog("纸间无法保存上次打开的位置。") }
    }

    func applicationDidResignActive(_ notification: Notification) { saveSession() }

    func applicationWillTerminate(_ notification: Notification) { saveSession() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let writing else { return .terminateNow }
        if writing.hasUnsavedChanges && !writing.saveNow() {
            let alert = NSAlert()
            alert.messageText = "还有尚未写入磁盘的 LaTeX 改动"
            alert.informativeText = "可以返回写作工作区处理保存冲突，或退出并丢弃这些改动。"
            alert.addButton(withTitle: "继续编辑")
            alert.addButton(withTitle: "退出并丢弃")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        }
        saveSession()
        finishing = true
        return .terminateNow
    }
}

private struct WritingWindowReference: NSViewRepresentable {
    let lifecycle: PaperWorkspaceLifecycle
    final class Reference: NSView {
        weak var lifecycle: PaperWorkspaceLifecycle?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { lifecycle?.writingWindow = window }
        }
    }
    func makeNSView(context: Context) -> Reference {
        let view = Reference()
        view.lifecycle = lifecycle
        return view
    }
    func updateNSView(_ view: Reference, context: Context) {}
}

private let accent = Color.blue
private let secondarySurface = Color(nsColor: .controlBackgroundColor)

private struct ReaderRoot: View {
    @EnvironmentObject private var model: ReaderModel
    @ViewState private var settingsVisible = false
    @ViewState private var explanationSettingsVisible = false
    @ViewState private var sidebarVisibility = NavigationSplitViewVisibility.all
    @ViewState private var editTopic: PaperEntry?
    @ViewState private var removeEntry: PaperEntry?
    let openWriting: (URL?) -> Void

    var body: some View {
        NavigationSplitView(columnVisibility: $sidebarVisibility) {
            LibrarySidebar(editTopic: { editTopic = $0 }, removeEntry: { removeEntry = $0 })
                .navigationSplitViewColumnWidth(min: 190, ideal: 235, max: 340)
        } detail: {
            ReaderWorkspace(openSettings: { settingsVisible = true },
                            openExplanationSettings: { explanationSettingsVisible = true }, openWriting: openWriting)
        }
        .navigationTitle("纸间")
        .tint(accent)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button(action: model.pickPDF) { Label("打开 PDF", systemImage: "folder") }
                    .help("打开本机 PDF（⌘O）")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                VocabularyBookButton()
                Button {
                    openWriting(nil)
                } label: {
                    Label("写作工作区", systemImage: "curlybraces.square")
                }
                .help("打开 LaTeX 写作工作区")
            }
            PaperToolbarCircle {
                Button {
                    model.showPanel.toggle()
                } label: {
                    Label(model.showPanel ? "隐藏翻译面板" : "显示翻译面板", systemImage: "sidebar.trailing")
                }
                .help(model.showPanel ? "隐藏右侧面板（⌘\\）" : "显示右侧面板（⌘\\）")
            }
            PaperToolbarCircle {
                Button {
                    if model.panel == .explanation { explanationSettingsVisible = true }
                    else { settingsVisible = true }
                } label: {
                    Label("API 设置", systemImage: "gearshape")
                }
                .help("API 设置")
            }
        }
        .sheet(item: $model.pendingImport) { request in
            ImportSheet(request: request, openWriting: openWriting).environmentObject(model)
        }
        .sheet(isPresented: $settingsVisible) { APISettings(model: model.readerTranslation) }
        .sheet(isPresented: $explanationSettingsVisible) { ExplanationSettings(model: model) }
        .sheet(item: $editTopic) { entry in
            TopicSheet(entry: entry).environmentObject(model)
        }
        .alert(item: $model.notice) { item in
            Alert(title: Text(item.title), message: Text(item.message), dismissButton: .default(Text("好")))
        }
        .alert("找不到原 PDF", isPresented: Binding(
            get: { model.missingPaper != nil },
            set: { if !$0 { model.missingPaper = nil } }
        ), presenting: model.missingPaper) { missing in
            Button("重新关联文件…") { model.locate(missing.entry) }
            if missing.contentMismatch, FileManager.default.fileExists(atPath: missing.entry.path) {
                Button("跟随此路径并打开") {
                    model.setFollowsPDFPath(true, for: missing.entry.id)
                    if model.current?.entryID != missing.entry.id { model.openEntry(missing.entry) }
                }
            }
            Button("关闭", role: .cancel) {}
        } message: { missing in
            let detail = missing.contentMismatch
                ? "此路径现在有另一份 PDF。如果是你反复覆盖保存的草稿，可以选择跟随此路径。"
                : "《\(missing.entry.title)》仍保留在论文库。可以手动选择它的新位置。"
            Text(verbatim: "\(detail)\n上次位置 \(missing.entry.path)")
        }
        .alert("更换关联的 PDF？", isPresented: Binding(
            get: { model.pendingRelink != nil },
            set: { if !$0 { model.pendingRelink = nil } }
        ), presenting: model.pendingRelink) { request in
            Button("更换关联文件") { model.confirmRelink(request) }
            Button("取消", role: .cancel) {}
        } message: { request in
            Text(verbatim: "所选 PDF 与原记录的内容不同。确认后，《\(request.entry.title)》将关联到这份文件。\n\(request.url.path)")
        }
        .alert("移除论文记录？", isPresented: Binding(
            get: { removeEntry != nil },
            set: { if !$0 { removeEntry = nil } }
        ), presenting: removeEntry) { entry in
            Button("移除记录", role: .destructive) { model.removeEntry(entry.id) }
            Button("取消", role: .cancel) {}
        } message: { entry in
            Text("会移除《\(entry.title)》的本地记录、阅读进度、批注和解释对话。原 PDF 留在磁盘上。")
        }
        .translationTask(model.readerTranslation.localConfiguration) { session in
            await model.readerTranslation.runLocal(session)
        }
    }
}

private struct LibrarySidebar: View {
    @EnvironmentObject private var model: ReaderModel
    @ViewState private var search = ""
    let editTopic: (PaperEntry) -> Void
    let removeEntry: (PaperEntry) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("论文库").font(.title3.weight(.semibold))
                    if !model.library.isEmpty {
                        Text("\(model.library.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("共 \(model.library.count) 篇论文")
                    }
                    Spacer()
                    Button(action: model.pickPDF) {
                        Image(systemName: "plus.circle.fill")
                            .symbolRenderingMode(.hierarchical)
                            .font(.system(size: 18, weight: .medium))
                    }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("导入论文")
                        .help("导入论文")
                }
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("查找论文或主题", text: $search)
                        .textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button("清空搜索", systemImage: "xmark.circle.fill") { search = "" }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .help("清空搜索")
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(.quaternary.opacity(0.55), in: Capsule())
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)

            if model.library.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("暂无论文记录").font(.system(size: 13, weight: .medium))
                    Text("导入时选择保存，论文会出现在这里。")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .padding(12)
                Spacer()
            } else {
                let sections = model.categories.map { (name: $0, papers: entries(for: $0)) }
                    .filter { !$0.papers.isEmpty }
                List {
                    if sections.isEmpty {
                        Text("没有匹配的论文或主题")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(sections, id: \.name) { section in
                        Section(section.name) {
                            ForEach(section.papers) { entry in libraryRow(entry) }
                        }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
            }
        }
    }

    private func entries(for category: String) -> [PaperEntry] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.library.filter { entry in
            entry.category == category && (query.isEmpty || entry.title.localizedCaseInsensitiveContains(query)
                                          || category.localizedCaseInsensitiveContains(query))
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func libraryRow(_ entry: PaperEntry) -> some View {
        let isCurrent = model.current?.entryID == entry.id
        let exists = FileManager.default.fileExists(atPath: entry.path)
        return Button {
            model.openEntry(entry)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: exists ? (isCurrent ? "doc.text.fill" : "doc.text") : "doc.badge.ellipsis")
                    .foregroundStyle(exists ? (isCurrent ? accent : .secondary) : Color.orange)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title)
                        .font(.system(size: 13, weight: isCurrent ? .semibold : .regular))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if !exists {
                        Text(entry.bookmark == nil ? "找不到原文件" : "点击查找新位置")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if model.classifying.contains(entry.id) { ProgressView().controlSize(.mini) }
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(RoundedRectangle(cornerRadius: 9).fill(isCurrent ? accent.opacity(0.14) : .clear))
        .help(entry.path)
        .contextMenu {
            Button("自动分类…") { model.classify(entry) }
                .disabled((!exists && entry.bookmark == nil) || model.classifying.contains(entry.id))
            Button("更改分类…") { editTopic(entry) }
            Button("重新关联文件…") { model.locate(entry) }
            Toggle("跟随此路径（适合草稿）", isOn: Binding(
                get: { entry.followsPath == true },
                set: { model.setFollowsPDFPath($0, for: entry.id) }
            ))
            Divider()
            Button("移除记录…", role: .destructive) { removeEntry(entry) }
        }
    }
}

private struct ReaderWorkspace: View {
    @EnvironmentObject private var model: ReaderModel
    @ViewState private var noteDraft: NoteDraft?
    @ViewState private var target = false
    @ViewState private var panelFraction: CGFloat = 0.36
    let openSettings: () -> Void
    let openExplanationSettings: () -> Void
    let openWriting: (URL?) -> Void

    var body: some View {
        VStack(spacing: 0) {
            if let paper = model.current {
                paperHeader(paper)
                if let notice = model.fileRefreshNotice {
                    HStack(spacing: 8) {
                        Label(notice, systemImage: "exclamationmark.circle")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        Button("重新载入", action: model.reload).controlSize(.small)
                    }
                    .padding(.horizontal, 15).padding(.vertical, 6)
                }
                ReaderControls(addNote: { noteDraft = NoteDraft() })
                ReaderSplit(visible: model.showPanel, panelFraction: $panelFraction) {
                    PDFCanvas()
                } side: {
                    sidePanel
                }
            } else {
                ReaderSplit(visible: model.showPanel, panelFraction: $panelFraction) {
                    VStack(spacing: 12) {
                        Image(systemName: target ? "square.and.arrow.down" : "book.pages")
                            .font(.system(size: 43, weight: .medium))
                            .foregroundStyle(accent.gradient)
                            .frame(width: 90, height: 90)
                            .paperGlass(cornerRadius: 28)
                            .padding(.bottom, 9)
                            .accessibilityHidden(true)
                        Text(target ? "松开以导入 PDF" : "打开一篇论文")
                            .font(.system(size: 26, weight: .semibold))
                        Text("把 PDF 拖到这里，或从本机选择文件。")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 10) { welcomeActions }
                            VStack(spacing: 10) { welcomeActions }
                        }
                        .controlSize(.large)
                        .padding(.top, 10)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .background(target ? accent.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 18))
                } side: {
                    sidePanel
                }
            }
        }
        .paperCanvas()
        .onDrop(of: [UTType.fileURL], isTargeted: $target) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                guard let data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                Task { @MainActor in model.requestImport(url) }
            }
            return true
        }
        .sheet(item: $noteDraft) { value in
            NoteEditor(draft: value) { text, color in
                if let id = value.markID { model.editNote(id, text: text) }
                else if let quote = value.quote { model.addExplanationNote(text, on: quote, color: color) }
                else { model.addNote(text) }
            }
        }
        .onChange(of: model.current?.id) { _, _ in noteDraft = nil }
        .onChange(of: model.current?.contentHash) { _, _ in noteDraft = nil }
        .onChange(of: noteDraft != nil) { _, editing in model.setEditingAnnotation(editing) }
    }

    @ViewBuilder private var welcomeActions: some View {
        Button(action: model.pickPDF) {
            Label("打开 PDF…", systemImage: "folder")
        }
        .paperAction(primary: true)
        .help("打开本机 PDF（⌘O）")
        Button { openWriting(nil) } label: {
            Label("写作工作区", systemImage: "curlybraces.square")
        }
        .paperAction()
        .help("打开 LaTeX 项目文件夹或主文件")
    }

    private var sidePanel: some View {
        SidePanel(openSettings: openSettings, openExplanationSettings: openExplanationSettings,
                  editNote: { mark in noteDraft = NoteDraft(markID: mark.id, text: mark.note) },
                  insertNote: { quote in noteDraft = NoteDraft(quote: quote) })
    }

    private func paperHeader(_ paper: OpenPaper) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text").foregroundStyle(accent).accessibilityHidden(true)
            Text(paper.title)
                .font(.system(size: 14, weight: .semibold))
                .lineLimit(1)
                .help(paper.title)
            Spacer()
            Label(paper.entryID == nil ? "仅本次阅读" : "已保存到论文库",
                  systemImage: paper.entryID == nil ? "clock" : "checkmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()
            Menu {
                Button("重新载入 PDF") { model.reload() }
                Toggle("跟随此路径（适合草稿）", isOn: Binding(
                    get: { model.followsCurrentPDFPath },
                    set: { model.setFollowsPDFPath($0, for: paper.entryID) }
                ))
                Button("对应 LaTeX 项目…") { openWriting(paper.url) }
                Button("在 Finder 中显示") { model.revealCurrentFile() }
                Button("导出带批注的 PDF…") { model.saveAnnotatedCopy() }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("PDF 文件操作")
            .help("重新载入、打开对应的 LaTeX 项目或导出带批注的 PDF")
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 8)
    }
}

private struct ReaderSplit<Reading: View, Side: View>: View {
    let visible: Bool
    @Binding var panelFraction: CGFloat
    @ViewBuilder let reading: () -> Reading
    @ViewBuilder let side: () -> Side
    @GestureState private var dragWidth: CGFloat = 0

    var body: some View {
        GeometryReader { geometry in
            let gripWidth: CGFloat = 11
            let available = max(1, geometry.size.width - gripWidth)
            let minimum = min(260, available * 0.48)
            let maximum = max(minimum, min(680, available - min(340, available * 0.52)))
            let resting = min(maximum, max(minimum, available * panelFraction))
            let active = min(maximum, max(minimum, resting - dragWidth))

            HStack(spacing: 0) {
                reading().frame(maxWidth: .infinity, maxHeight: .infinity)
                if visible {
                    Rectangle()
                        .fill(.quaternary)
                        .frame(width: 1)
                        .overlay {
                            Capsule()
                                .fill(Color(nsColor: .secondaryLabelColor).opacity(0.46))
                                .frame(width: 3, height: 37)
                        }
                        .frame(width: gripWidth)
                        .frame(maxHeight: .infinity)
                        .contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active: NSCursor.columnResize.set()
                            case .ended: NSCursor.arrow.set()
                            }
                        }
                        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                            .updating($dragWidth) { value, offset, _ in offset = value.translation.width }
                            .onEnded { value in
                                panelFraction = min(maximum, max(minimum, resting - value.translation.width)) / available
                            })
                        .help("拖动以调整左右面板宽度")
                        .accessibilityLabel("翻译面板宽度")
                        .accessibilityValue("\(Int(active))")
                        .accessibilityAdjustableAction { direction in
                            let step: CGFloat = direction == .increment ? 40 : -40
                            panelFraction = min(maximum, max(minimum, resting + step)) / available
                        }
                    side()
                        .frame(width: active)
                        .frame(maxHeight: .infinity, alignment: .top)
                }
            }
        }
    }
}

private struct PDFCanvas: NSViewRepresentable {
    @EnvironmentObject private var model: ReaderModel

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeNSView(context: Context) -> PDFView {
        let view = ZoomablePDFView()
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.backgroundColor = .underPageBackgroundColor
        view.minScaleFactor = 0.15
        view.maxScaleFactor = 7
        view.autoScales = true
        context.coordinator.observe(view)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        let document = model.current?.document
        if view.document !== document {
            view.document = document
            view.autoScales = true
        }
        Task { @MainActor in model.attach(view) }
    }

    static func dismantleNSView(_ view: PDFView, coordinator: Coordinator) {
        coordinator.detach(view)
    }

    final class Coordinator {
        private weak var model: ReaderModel?
        private var observers: [NSObjectProtocol] = []

        init(_ model: ReaderModel) { self.model = model }

        @MainActor func detach(_ view: PDFView) {
            model?.detach(view)
        }

        func observe(_ view: PDFView) {
            let center = NotificationCenter.default
            for name in [Notification.Name.PDFViewSelectionChanged, .PDFViewPageChanged, .PDFViewScaleChanged] {
                observers.append(center.addObserver(forName: name, object: view, queue: .main) { [weak model, weak view] note in
                    guard let view else { return }
                    let selectionEvent = note.name == .PDFViewSelectionChanged
                    Task { @MainActor in
                        if selectionEvent { model?.changeSelection(from: view) }
                        else { model?.refreshPDFState(from: view) }
                    }
                })
            }
        }

        deinit {
            observers.forEach(NotificationCenter.default.removeObserver)
        }
    }
}

private struct ReaderControls: View {
    @EnvironmentObject private var model: ReaderModel
    @ViewState private var page = ""
    @ViewState private var query = ""
    let addNote: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                pageControls
                Divider().frame(height: 19)
                zoomControls
                Divider().frame(height: 19)
                annotationControls
                Spacer(minLength: 8)
                searchControls
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    pageControls
                    Spacer()
                    zoomControls
                }
                HStack(spacing: 8) {
                    annotationControls
                    Spacer(minLength: 0)
                    searchControls
                }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .paperGlass(cornerRadius: 20)
        .padding(.horizontal, 12)
        .padding(.bottom, 9)
        .onChange(of: model.pageNumber, initial: true) { _, value in page = String(max(1, value)) }
        .onChange(of: model.current?.id) { _, _ in query = "" }
    }

    private var pageControls: some View {
        HStack(spacing: 3) {
            control("上一页", symbol: "chevron.left", action: model.previousPage).disabled(model.pageNumber <= 1)
            TextField("页码", text: $page)
                .textFieldStyle(.plain)
                .font(.callout.monospacedDigit())
                .multilineTextAlignment(.center)
                .frame(width: 40, height: 23)
                .background(.quaternary.opacity(0.6), in: Capsule())
                .help("输入页码，按回车跳转")
                .onSubmit {
                    if let value = Int(page), (1...max(1, model.pageCount)).contains(value) { model.goToPage(value) }
                    else { page = String(model.pageNumber) }
                }
            Text("/ \(model.pageCount)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                .fixedSize()
            control("下一页", symbol: "chevron.right", action: model.nextPage).disabled(model.pageNumber >= model.pageCount)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var zoomControls: some View {
        HStack(spacing: 3) {
            control("缩小", symbol: "minus.magnifyingglass", action: model.zoomOut)
            Text("\(model.zoomPercent)%").font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 39)
                .help("按住 Option 滚动鼠标滚轮可缩放 PDF")
            control("放大", symbol: "plus.magnifyingglass", action: model.zoomIn)
            control("适合窗口", symbol: "arrow.up.left.and.arrow.down.right", action: model.fitPage)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var annotationControls: some View {
        HStack(spacing: 3) {
            Menu {
                ForEach(MarkColor.allCases) { color in
                    Button { model.markSelection(as: .highlight, color: color) } label: {
                        Label(color.title, systemImage: "circle.fill")
                            .foregroundStyle(Color(nsColor: color.nsColor))
                    }
                }
            } label: {
                Image(systemName: "highlighter").font(.system(size: 13, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(!model.hasPDFSelection)
            .help("高亮选区，选择颜色")
            .accessibilityLabel("高亮选区")
            control("给选区加下划线", symbol: "underline") { model.markSelection(as: .underline) }
                .disabled(!model.hasPDFSelection)
            control("添加笔记", symbol: "note.text.badge.plus", action: addNote)
            control("撤销上次批注操作", symbol: "arrow.uturn.backward", action: model.undoAnnotation)
                .disabled(!model.canUndoAnnotation)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var searchControls: some View {
        HStack(spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("在 PDF 中查找", text: $query)
                    .textFieldStyle(.plain)
                    .onSubmit { model.find(query) }
                    .help("输入文字，按回车查找")
                if !query.isEmpty || !model.searchStatus.isEmpty {
                    Button("清除查找", systemImage: "xmark.circle.fill") {
                        query = ""
                        model.find("")
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("清除查找和匹配高亮")
                }
            }
            .padding(.horizontal, 9)
            .frame(minWidth: 122, idealWidth: 168, maxWidth: 215, minHeight: 25)
            .background(.quaternary.opacity(0.6), in: Capsule())
            if !model.searchStatus.isEmpty {
                Text(model.searchStatus).font(.caption2).foregroundStyle(.secondary).fixedSize()
                control("下一处匹配", symbol: "chevron.down", action: model.nextMatch)
                    .disabled(model.searchStatus == "无结果")
            }
        }
    }

    private func control(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .buttonStyle(.borderless)
        .tint(.primary)
        .help(title)
        .accessibilityLabel(title)
    }
}

private struct SidePanel: View {
    @EnvironmentObject private var model: ReaderModel
    @Environment(\.accessibilityReduceTransparency) private var opaque
    let openSettings: () -> Void
    let openExplanationSettings: () -> Void
    let editNote: (PaperMark) -> Void
    let insertNote: (ExplanationQuote) -> Void

    var body: some View {
        VStack(spacing: 0) {
            PaperGlassPicker(label: "右侧面板", choices: ReaderPanel.allCases, selection: $model.panel, title: \.rawValue)
                .frame(maxWidth: 370)
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
            Group {
                switch model.panel {
                case .translation:
                    TranslationPane(model: model.readerTranslation, openSettings: openSettings)
                case .notes:
                    NotesPane(editNote: editNote)
                case .explanation:
                    ExplanationPane(model: model, chat: model.explanation, openSettings: openExplanationSettings,
                                    insertNote: insertNote)
                case .vocabulary:
                    VocabularyPane(discovery: model.readerTranslation.vocabulary, book: model.vocabularyBook,
                                   configuration: model.preferences.api, source: model.current?.title,
                                   openSettings: openSettings)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(Color(nsColor: .textBackgroundColor).opacity(opaque ? 1 : 0.7))
        }
    }
}

struct TranslationPane: View {
    @ObservedObject var model: PDFSelectionTranslator
    @ViewState private var originalOpen = false
    let openSettings: () -> Void
    var selectionHint = "在左侧 PDF 里选中句子，中文会自动显示在这里。"

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    Label("英译中", systemImage: "translate").fixedSize()
                    Text("英译中").fixedSize()
                    Image(systemName: "translate").accessibilityLabel("英译中")
                }
                .font(.system(size: 13, weight: .semibold))
                Spacer(minLength: 0)
                PaperGlassPicker(label: "翻译引擎", choices: TranslationMode.allCases,
                                 selection: Binding(get: { model.preferences.mode }, set: model.setMode),
                                 title: \.title, compact: true)
                    .frame(width: 108)
                Button("重新翻译", systemImage: "arrow.clockwise", action: model.retranslate)
                    .paperRoundAction()
                    .disabled(model.sourceBlocks.isEmpty)
                    .help("重新翻译选区")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            Divider()

            if model.sourceBlocks.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "character.cursor.ibeam")
                        .font(.system(size: 26, weight: .regular))
                        .foregroundStyle(accent)
                        .accessibilityHidden(true)
                    Text("选择一段英文").font(.title3.weight(.semibold))
                    Text(selectionHint)
                        .lineSpacing(3)
                        .foregroundStyle(.secondary)
                    if model.preferences.mode == .api && !model.isAPIConfigured {
                        Button("配置 API…", action: openSettings).paperAction().padding(.top, 3)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if model.translating {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text(model.preferences.mode == .local ? "本机翻译中…" : "API 翻译中…")
                                    .foregroundStyle(.secondary)
                            }
                        } else if let error = model.translationError {
                            VStack(alignment: .leading, spacing: 10) {
                                Label("翻译未完成", systemImage: "exclamationmark.circle")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.orange)
                                Text(error).foregroundStyle(.secondary).textSelection(.enabled)
                                if model.preferences.mode == .api {
                                    Button("检查 API 设置…", action: openSettings)
                                } else {
                                    Button("重试本机翻译", action: model.retranslate)
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                        } else if !model.translationBlocks.isEmpty {
                            HStack {
                                Text("中文译文").font(.system(size: 12, weight: .semibold)).foregroundStyle(accent)
                                Spacer()
                                Button {
                                    let pasteboard = NSPasteboard.general
                                    pasteboard.clearContents()
                                    pasteboard.setString(model.translation, forType: .string)
                                } label: {
                                    Label("复制", systemImage: "doc.on.doc")
                                }
                                .controlSize(.small)
                                .buttonStyle(.borderless)
                                .help("复制中文译文")
                            }
                            SelectionBlocksView(blocks: model.translationBlocks, fontSize: 16, lineSpacing: 5)
                        }
                        DisclosureGroup("查看英文原文", isExpanded: $originalOpen) {
                            SelectionBlocksView(blocks: model.sourceBlocks, fontSize: 13, lineSpacing: 3)
                                .foregroundStyle(.secondary)
                                .padding(.top, 7)
                        }
                        .padding(11)
                        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(15)
                }
            }
        }
        .alert(item: $model.settingsNotice) { item in
            Alert(title: Text(item.title), message: Text(item.message), dismissButton: .default(Text("好")))
        }
    }
}

private struct SelectionBlocksView: View {
    private static let scriptPattern = try! NSRegularExpression(
        pattern: #"(?<=[A-Za-z0-9\p{Greek}ℂℕℚℝℤ}])([_^])\{([A-Za-z0-9\p{Greek}+\-−±]+)\}"#
    )

    let blocks: [PDFSelectionLayout.Block]
    let fontSize: CGFloat
    let lineSpacing: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .prose(let text):
                    if let item = PDFSelectionLayout.listItem(in: text) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(verbatim: item.marker).font(.system(size: fontSize))
                            styledProse(item.body).lineSpacing(lineSpacing)
                        }
                        .textSelection(.enabled)
                    } else {
                        styledProse(text).lineSpacing(lineSpacing).textSelection(.enabled)
                    }
                case .formula(let formula):
                    DisplayEquationView(formula: formula)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func styledProse(_ source: String) -> Text {
        let original = source as NSString
        var text = AttributedString()
        var cursor = 0
        for range in ProtectedProse.notationRanges(in: source) {
            let prose = original.substring(with: NSRange(location: cursor, length: range.location - cursor))
            text.append(withScripts(prose, design: .default))
            text.append(withScripts(original.substring(with: range), design: .serif))
            cursor = NSMaxRange(range)
        }
        text.append(withScripts(original.substring(from: cursor), design: .default))
        return Text(text)
    }

    private func withScripts(_ source: String, design: Font.Design) -> AttributedString {
        let original = source as NSString
        let range = NSRange(location: 0, length: original.length)
        let matches = Self.scriptPattern.matches(in: source, range: range)
        let font = Font.system(size: fontSize, design: design)

        func base(_ substring: String) -> AttributedString {
            var text = AttributedString(substring)
            text.font = font
            return text
        }

        var text = AttributedString()
        var cursor = 0
        for match in matches {
            let location = match.range.location
            // A closing brace can introduce a second script only after another recognized script.
            let preceding = original.substring(with: NSRange(location: location - 1, length: 1))
            if preceding == "}", cursor != location { continue }
            text.append(base(original.substring(with: NSRange(location: cursor, length: location - cursor))))
            let isSuperscript = original.substring(with: match.range(at: 1)) == "^"
            var script = AttributedString(original.substring(with: match.range(at: 2)))
            script.font = .system(size: fontSize * 0.72, design: design)
            script.baselineOffset = fontSize * (isSuperscript ? 0.32 : -0.16)
            text.append(script)
            cursor = NSMaxRange(match.range)
        }
        text.append(base(original.substring(from: cursor)))
        return text
    }
}

private struct DisplayEquationView: View {
    private struct TypesetFormula {
        let source: PDFSelectionLayout.Formula
        let equation: PDFEquation.Equation
        let image: NSImage
    }

    let formula: PDFSelectionLayout.Formula
    @ViewState private var typeset: TypesetFormula?

    var body: some View {
        Group {
            if let typeset, typeset.source == formula {
                HStack(spacing: 8) {
                    if let number = typeset.equation.number {
                        tag(number).hidden()
                    }
                    Image(nsImage: typeset.image)
                        .renderingMode(.template)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: typeset.image.size.width)
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(.primary)
                    if let number = typeset.equation.number {
                        tag(number)
                    }
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: formula.text))
                .contextMenu {
                    Button("复制 LaTeX") {
                        var latex = typeset.equation.latex
                        if let number = typeset.equation.number { latex += " \\tag{\(number)}" }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(latex, forType: .string)
                    }
                }
            } else {
                FormulaSnapshotView(formula: formula)
            }
        }
        .frame(maxWidth: .infinity)
        .task(id: formula) {
            guard !Task.isCancelled else { return }
            typeset = makeTypesetFormula()
        }
    }

    private func tag(_ number: String) -> some View {
        Text(verbatim: "(\(number))")
            .font(.system(size: 13, design: .serif))
            .foregroundStyle(.secondary)
            .fixedSize()
    }

    private func makeTypesetFormula() -> TypesetFormula? {
        guard let equation = PDFEquation.latex(for: formula), equation.latex.count <= 512 else { return nil }
        var renderer = MathImage(latex: equation.latex, fontSize: 18, textColor: .black, labelMode: .display)
        let (error, image, _) = renderer.asImage()
        guard error == nil, let image, image.size.width > 0, image.size.height > 0 else { return nil }
        return TypesetFormula(source: formula, equation: equation, image: image)
    }
}

private struct FormulaSnapshotView: View {
    private struct CropKey: Equatable {
        let page: ObjectIdentifier
        let bounds: CGRect
        let rotation: Int
    }

    let formula: PDFSelectionLayout.Formula
    @ViewState private var cachedCrop: (key: CropKey, image: NSImage)?

    private var cropKey: CropKey {
        CropKey(page: ObjectIdentifier(formula.page), bounds: formula.bounds, rotation: formula.page.rotation)
    }

    var body: some View {
        Group {
            if let cachedCrop, cachedCrop.key == cropKey {
                Image(nsImage: cachedCrop.image)
                    .renderingMode(.template)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: cachedCrop.image.size.width * 1.35)
                    .padding(4)
                    .foregroundStyle(.primary)
                    .accessibilityLabel(Text(formula.text))
            } else {
                Text(formula.text)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity)
        .task(id: cropKey) {
            guard !Task.isCancelled else { return }
            cachedCrop = render().map { (cropKey, $0) }
        }
    }

    private func render() -> NSImage? {
        let page = formula.page
        let bounds = formula.bounds.intersection(page.bounds(for: .cropBox))
            .applying(page.transform(for: .cropBox))
        let longestSide = max(bounds.width, bounds.height)
        guard !bounds.isEmpty, longestSide.isFinite, longestSide > 0 else { return nil }
        let scale = min(3, 2_048 / longestSide)
        let pixelWidth = Int(ceil(bounds.width * scale))
        let pixelHeight = Int(ceil(bounds.height * scale))
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(data: nil, width: pixelWidth, height: pixelHeight,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        page.draw(with: .cropBox, to: context)

        // Keep the PDF's ink as template opacity so the surrounding paper becomes transparent.
        for row in 0..<pixelHeight {
            let line = pixels.advanced(by: row * context.bytesPerRow)
            for column in 0..<pixelWidth {
                let pixel = line.advanced(by: column * 4)
                let luminance = (77 * Int(pixel[0]) + 150 * Int(pixel[1]) + 29 * Int(pixel[2]) + 128) / 256
                pixel[0] = 0
                pixel[1] = 0
                pixel[2] = 0
                pixel[3] = UInt8(255 - luminance)
            }
        }
        guard let image = context.makeImage() else { return nil }
        return NSImage(cgImage: image, size: bounds.size)
    }
}

private struct NotesPane: View {
    @EnvironmentObject private var model: ReaderModel
    @ViewState private var pendingRemoval: PaperMark?
    let editNote: (PaperMark) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(model.marks.count) 条批注")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("撤销上次批注操作", systemImage: "arrow.uturn.backward", action: model.undoAnnotation)
                    .disabled(!model.canUndoAnnotation)
                    .controlSize(.small)
                    .buttonStyle(.borderless)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()
            if model.marks.isEmpty {
                ContentUnavailableView("暂无批注", systemImage: "note.text",
                                       description: Text("在 PDF 中选中文字，再用上方工具高亮、加下划线或添加笔记。"))
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(model.marks.reversed()) { mark in
                            markRow(mark)
                        }
                    }
                    .padding(12)
                }
            }
        }
        .alert("移除这条批注？", isPresented: Binding(
            get: { pendingRemoval != nil },
            set: { if !$0 { pendingRemoval = nil } }
        ), presenting: pendingRemoval) { mark in
            Button("移除", role: .destructive) { model.removeMark(mark.id) }
            Button("取消", role: .cancel) {}
        }
        .onChange(of: model.current?.id) { _, _ in pendingRemoval = nil }
    }

    private func markRow(_ mark: PaperMark) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label {
                    Text(mark.kind.title)
                } icon: {
                    Image(systemName: mark.kind.icon)
                        .foregroundStyle(Color(nsColor: mark.resolvedColor.nsColor))
                }
                .font(.system(size: 13, weight: .semibold))
                Spacer()
                if let page = mark.placements.first?.page {
                    Button("第 \(page + 1) 页") { model.goToMark(mark) }
                        .buttonStyle(.borderless)
                }
                Menu {
                    ForEach(MarkColor.allCases) { color in
                        Button { model.changeMarkColor(mark.id, to: color) } label: {
                            Label(color.title, systemImage: mark.resolvedColor == color ? "checkmark" : "circle")
                        }
                    }
                } label: { Image(systemName: "paintpalette") }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("更改批注颜色")
                .accessibilityLabel("更改批注颜色")
                Button { pendingRemoval = mark } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .help("移除批注")
                    .accessibilityLabel("移除批注")
            }
            if !mark.note.isEmpty { Text(mark.note).textSelection(.enabled) }
            if !mark.excerpt.isEmpty {
                Text(mark.excerpt).font(.system(size: 12)).foregroundStyle(.secondary)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
        .background(Color(nsColor: mark.resolvedColor.nsColor).opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
        .contextMenu {
            Button("跳到位置") { model.goToMark(mark) }
            if mark.kind == .note || !mark.note.isEmpty { Button("编辑笔记…") { editNote(mark) } }
            Divider()
            Button("移除批注…", role: .destructive) { pendingRemoval = mark }
        }
    }
}

private struct ImportSheet: View {
    @EnvironmentObject private var model: ReaderModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var choice = ImportChoice.temporary
    @ViewState private var followsPath = false
    let request: PendingImport
    let openWriting: (URL?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("导入 PDF").font(.title2.weight(.semibold))
            Label(request.url.lastPathComponent, systemImage: "doc.text")
                .lineLimit(2)
                .foregroundStyle(.secondary)
            Picker("导入方式", selection: $choice) {
                ForEach(ImportChoice.allCases) { option in
                    Text(option.title).tag(option)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()

            Text(details).font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 30, alignment: .topLeading)
            Toggle("跟随此路径（适合草稿）", isOn: $followsPath)
            if followsPath {
                Text("把新 PDF 覆盖到此路径后，纸间也会自动刷新。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("写作工作区…") {
                    dismiss()
                    openWriting(request.url)
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("打开论文") { model.importPaper(request.url, choice: choice, followsPath: followsPath) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 430)
    }

    private var details: String {
        switch choice {
        case .temporary: "适合初稿。本次阅读的批注可以导出成一份 PDF 副本。"
        case .library: "保存论文名、路径和阅读进度，放入「未分类」。"
        case .classify:
            model.isAPIConfigured
                ? "将论文标题和前两页的一小段文字发给所选 API，生成主题分类。"
                : "可先打开并保存到「未分类」。配置 API 后，可从论文库重新发起分类。"
        }
    }
}

private struct TopicSheet: View {
    @EnvironmentObject private var model: ReaderModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var category: String
    let entry: PaperEntry

    init(entry: PaperEntry) {
        self.entry = entry
        _category = ViewState(initialValue: entry.category)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("更改分类").font(.title2.weight(.semibold))
            Text(entry.title).lineLimit(2).foregroundStyle(.secondary)
            HStack {
                TextField("输入主题名", text: $category)
                Menu {
                    ForEach(model.categories, id: \.self) { name in
                        Button(name) { category = name }
                    }
                } label: {
                    Text("已有主题")
                }
                .fixedSize()
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    model.setCategory(category, on: entry.id)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 390)
    }
}

private struct NoteDraft: Identifiable {
    let id = UUID()
    var markID: UUID?
    var text = ""
    var quote: ExplanationQuote?
}

private struct NoteEditor: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isEditing: Bool
    @ViewState private var value: String
    @ViewState private var color: MarkColor = .yellow
    let draft: NoteDraft
    let save: (String, MarkColor) -> Void

    init(draft: NoteDraft, save: @escaping (String, MarkColor) -> Void) {
        self.draft = draft
        _value = ViewState(initialValue: draft.text)
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(draft.markID == nil ? "添加笔记" : "编辑笔记").font(.title2.weight(.semibold))
            if let quote = draft.quote {
                Text(verbatim: quote.text)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                Picker("高亮颜色", selection: $color) {
                    ForEach(MarkColor.allCases) { swatch in
                        Label(swatch.title, systemImage: "circle.fill")
                            .foregroundStyle(Color(nsColor: swatch.nsColor)).tag(swatch)
                    }
                }
            }
            TextEditor(text: $value)
                .font(.body)
                .frame(minHeight: 125)
                .focused($isEditing)
                .padding(5)
                .background(secondarySurface, in: RoundedRectangle(cornerRadius: 7))
                .accessibilityLabel("笔记内容")
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存笔记") {
                    save(value.trimmingCharacters(in: .whitespacesAndNewlines), color)
                    dismiss()
                }
                .disabled(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 430)
        .onAppear { isEditing = true }
    }
}

struct APISettings: View {
    @ObservedObject var model: PDFSelectionTranslator
    @Environment(\.dismiss) private var dismiss
    @ViewState private var config = APIConfiguration()
    @ViewState private var key = ""
    @ViewState private var result = ""
    @ViewState private var isError = false
    @ViewState private var testTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("API 设置").font(.title2.weight(.semibold))
            APICredentialFields(config: $config, key: $key, listModels: model.availableAPIModels)

            Text("密钥保存在 macOS 钥匙串，退出后仍会保留。需要授权时，点「授权已保存的密钥」。在系统提示中选择「始终允许」，同一版本下次打开时可以继续使用。")
                .font(.system(size: 12)).foregroundStyle(.secondary)
            Text("英译中发送选区，中译英只发送你输入的文字。自动分类发送标题和开头的文字片段。手动识别词汇时，会发送正文摘录或选区。")
                .font(.system(size: 12)).foregroundStyle(.secondary)
            if !result.isEmpty {
                Text(result).font(.system(size: 12))
                    .foregroundStyle(isError ? Color.red : Color.secondary)
                    .textSelection(.enabled)
            }
            HStack {
                Button("测试翻译") { test() }.disabled(testTask != nil)
                Button("授权已保存的密钥", action: authorizeSavedKey)
                    .disabled(!key.isEmpty || (try? config.credentialAccount()) == nil || testTask != nil)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存设置") {
                    do {
                        try model.saveAPI(config, key: key)
                        dismiss()
                    } catch {
                        result = error.localizedDescription
                        isError = true
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(21)
        .frame(width: 482)
        .onAppear { config = model.preferences.api }
        .onDisappear { testTask?.cancel() }
    }

    private func authorizeSavedKey() {
        do {
            try model.authorizeSavedAPIKey(config)
            result = "已授权，可以继续使用已保存的密钥。"
            isError = false
        } catch {
            result = error.localizedDescription
            isError = true
        }
    }

    private func test() {
        let capturedConfig = config
        let capturedKey = key
        result = "正在请求测试翻译…"
        isError = false
        testTask = Task {
            defer { testTask = nil }
            do {
                let value = try await model.testAPI(capturedConfig, key: capturedKey)
                try Task.checkCancellation()
                result = "连接成功 · " + value
            } catch is CancellationError {
                return
            } catch {
                result = error.localizedDescription
                isError = true
            }
        }
    }
}
