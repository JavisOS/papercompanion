import AppKit
import SwiftUI
import Translation

@MainActor
final class WritingDraft: ObservableObject {
    @Published var chinese = "" {
        didSet { if oldValue != chinese { cancel(); error = nil } }
    }
    @Published var english = ""
    @Published var error: String?
    @Published var destination: WritingTarget?
    @Published private(set) var markerOrigin: [String]?
    @Published private(set) var request: UUID?
    @Published private(set) var local: UUID?
    @Published private(set) var translatedInput: String?
    private var generatedEnglish = ""
    private var task: Task<Void, Never>?
    private let source = Locale.Language(identifier: "zh-Hans")
    private let target = Locale.Language(identifier: "en")

    var input: String { chinese.trimmingCharacters(in: .whitespacesAndNewlines) }
    var hasEnglish: Bool { !english.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var inputChanged: Bool { translatedInput != nil && translatedInput != input }
    var hasManualEdits: Bool { hasEnglish && english != generatedEnglish }

    // Marker numbers belong to one set of TeX fragments, even before the
    // first translation. A different selection cannot redefine a live draft.
    func trackMarkers(at location: WritingTarget?) {
        if !chinese.contains("[[") && !english.contains("[[") {
            markerOrigin = nil
        } else if markerOrigin == nil {
            markerOrigin = location?.fragments
        }
    }

    func translate(using mode: TranslationMode, translator: PDFSelectionTranslator, to location: WritingTarget?) {
        guard !input.isEmpty, request == nil else { return }
        error = nil
        let id = UUID()
        let text = input
        request = id
        task = Task { [weak self] in
            guard let self, request == id else { return }
            do {
                if mode == .api {
                    let result = try await translator.translateForWriting(text)
                    finish(id, result: result, to: location)
                } else if #available(macOS 26, *),
                          await LanguageAvailability().status(from: source, to: target) == .installed {
                    guard request == id else { return }
                    let session = TranslationSession(installedSource: source, target: target)
                    await runLocal(session, id: id, location: location, retryInstalled: true)
                } else if request == id {
                    pendingLocation = location
                    local = id
                }
            } catch {
                fail(id, message: error.localizedDescription)
            }
        }
    }

    private var pendingLocation: WritingTarget?

    func runLocal(_ session: TranslationSession, id: UUID, location: WritingTarget? = nil, retryInstalled: Bool = false) async {
        guard request == id else { return }
        do {
            let result = try await session.translate(input).targetText
            finish(id, result: result, to: location ?? pendingLocation)
        } catch {
            // The installed translator can fail on its first request after
            // launch. Retry once locally, never resend a paid API request.
            if #available(macOS 26, *), retryInstalled, request == id, !Task.isCancelled {
                await runLocal(TranslationSession(installedSource: source, target: target), id: id, location: location)
                return
            }
            fail(id, message: "本机中译英未完成。请检查简体中文和英语语言包，或切换到 API。")
        }
    }

    private func finish(_ id: UUID, result: String, to location: WritingTarget?) {
        guard request == id else { return }
        let clean = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { fail(id, message: "没有收到英文译文，请重试。"); return }
        english = clean
        generatedEnglish = clean
        translatedInput = input
        destination = location
        cancel()
    }

    private func fail(_ id: UUID, message: String) {
        guard request == id else { return }
        cancel()
        error = message
    }

    func cancel() {
        guard request != nil else { return }
        request = nil
        task?.cancel()
        task = nil
        local = nil
        pendingLocation = nil
    }

    func clear() {
        cancel()
        chinese = ""
        english = ""
        generatedEnglish = ""
        destination = nil
        markerOrigin = nil
        translatedInput = nil
        error = nil
    }
}

struct WritingDraftPane: View {
    @ObservedObject var model: WritingWorkspaceModel
    @ObservedObject var translation: PDFSelectionTranslator
    @ObservedObject var draft: WritingDraft
    let editor: WritingEditorConnection
    let settings: () -> Void
    @AppStorage("writingTranslationMode") private var mode: TranslationMode = .local
    @ViewState private var showPreview = false
    @ViewState private var confirmRetranslation = false
    @ViewState private var chineseField = DraftEditor.Field()
    @ViewState private var englishField = DraftEditor.Field()

    private var retarget: Bool {
        draft.hasEnglish && draft.destination != nil && draft.destination != model.writingTarget
    }

    private var changedMarkers: Bool {
        guard let origin = draft.markerOrigin else { return false }
        return origin != model.writingTarget?.fragments
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            location
            HStack(spacing: 8) {
                Text("中文原意").fontWeight(.semibold)
                markerMenu(english: false)
                Spacer()
                Picker("中译英方式", selection: $mode) {
                    ForEach(TranslationMode.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 103)
                if draft.request != nil {
                    ProgressView().controlSize(.small)
                    Button("取消", action: draft.cancel)
                } else {
                    Button(draft.hasEnglish ? "重新翻译" : "翻成英文") {
                        if draft.hasManualEdits { confirmRetranslation = true }
                        else { translate() }
                    }
                    .disabled(draft.input.isEmpty || changedMarkers)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("翻译中文，不改动源码（⌘↩）")
                }
            }
            .controlSize(.small)
            textBox($draft.chinese, label: "中文原意", english: false)
            HStack(spacing: 8) {
                Text("英文译文").fontWeight(.semibold)
                if let target = model.writingTarget, !target.fragments.isEmpty {
                    markerMenu(english: true)
                    if !draft.hasEnglish {
                        Button("沿用原句") {
                            draft.destination = target
                            draft.english = target.template
                            englishField.focus()
                        }
                        .controlSize(.small)
                        .disabled(draft.request != nil || draft.inputChanged || changedMarkers)
                        .help("把原句放进英文框，保留公式与引用标记，方便直接修改")
                    }
                } else {
                    Text("可编辑").foregroundStyle(.secondary)
                }
                Spacer()
                if !draft.chinese.isEmpty || !draft.english.isEmpty {
                    Button("清空草稿", systemImage: "xmark.circle", action: draft.clear)
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("清空中英文草稿，不改动源码")
                }
                if draft.hasEnglish {
                    Button("复制英文", systemImage: "doc.on.doc") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(draft.english, forType: .string)
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("复制英文")
                }
            }
            textBox($draft.english, label: "英文译文", english: true).disabled(draft.request != nil)
            if let error = draft.error {
                Text(error).foregroundStyle(.red).font(.caption).lineLimit(3).help(error).textSelection(.enabled)
            }
            footer
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(.thinMaterial)
        .background {
            if let id = draft.local {
                Color.clear.id(id)
                    .translationTask(source: Locale.Language(identifier: "zh-Hans"), target: Locale.Language(identifier: "en")) {
                        await draft.runLocal($0, id: id)
                    }
            }
        }
        .onChange(of: mode) { _, _ in draft.cancel(); draft.error = nil }
        .onChange(of: translation.preferences.api) { _, _ in
            if mode == .api { draft.cancel(); draft.error = nil }
        }
        .onChange(of: model.writingTarget) { _, _ in showPreview = false }
        .onChange(of: draft.chinese) { _, _ in draft.trackMarkers(at: model.writingTarget) }
        .onChange(of: draft.english) { _, value in
            if draft.destination == nil, !value.isEmpty { draft.destination = model.writingTarget }
            draft.trackMarkers(at: draft.destination ?? model.writingTarget)
        }
        .onDisappear { draft.cancel() }
        .confirmationDialog("用新的翻译覆盖英文草稿？", isPresented: $confirmRetranslation) {
            Button("重新翻译", action: translate)
        } message: {
            Text("收到新译文后会替换当前英文草稿，LaTeX 源码保持不变。")
        }
    }

    @ViewBuilder private var location: some View {
        if let target = model.writingTarget {
            Button { showPreview = true } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Image(systemName: target.replacesText ? "text.badge.minus" : "character.cursor.ibeam")
                        Text(target.replacesText ? "将替换" : "将插入").bold()
                        Text(model.sourceDisplayName(for: target.file)).lineLimit(1).truncationMode(.middle)
                        Text("第 \(target.line) 行").fixedSize()
                        Spacer(minLength: 1)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                    .foregroundStyle(Color.accentColor)
                    Text(verbatim: target.context).lineLimit(2).multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("核对完整原文和写入后的 LaTeX")
            .popover(isPresented: $showPreview) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("\(model.sourceDisplayName(for: target.file)) · 第 \(target.line) 行 · 第 \(target.column) 列").bold()
                        Text(target.replacesText ? "将替换的源码" : "光标位置").foregroundStyle(.secondary)
                        Text(verbatim: target.context).font(.body.monospaced())
                        if draft.hasEnglish && !changedMarkers {
                            Divider()
                            Text("将写入的 LaTeX").foregroundStyle(.secondary)
                            Text(verbatim: target.markerProblem(in: draft.english)
                                 ?? target.replacement(for: draft.english, in: model.sourceText)).font(.body.monospaced())
                        }
                    }
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding()
                }
                .frame(width: 365, height: 250)
            }
        } else {
            Label(model.writingHint ?? "在 PDF 中点一句或拖选一段。也可以直接选中源码，或点击源码放置光标。", systemImage: "cursorarrow.click")
            .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func markerMenu(english: Bool) -> some View {
        if let target = model.writingTarget, !target.fragments.isEmpty {
            let value = english ? $draft.english : $draft.chinese
            let field = english ? englishField : chineseField
            Menu("公式与引用") {
                ForEach(target.fragments.indices, id: \.self) { index in
                    let marker = WritingTarget.marker(index)
                    Button {
                        field.insert(marker)
                    } label: {
                        Text(verbatim: "\(marker)   \(target.fragments[index])")
                    }
                    .disabled(value.wrappedValue.contains(marker))
                }
            }
            .controlSize(.small).fixedSize()
            .disabled(draft.request != nil || changedMarkers)
            .help("在\(english ? "英文" : "中文")光标处插入标记。确认替换时会还原为原来的 LaTeX。")
        }
    }

    private func textBox(_ value: Binding<String>, label: String, english: Bool) -> some View {
        DraftEditor(text: value, label: label, field: english ? englishField : chineseField)
            .frame(minHeight: 42, idealHeight: 90, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary).allowsHitTesting(false))
    }

    private var footer: some View {
        let target = model.writingTarget
        let problem = draft.hasEnglish ? target?.markerProblem(in: draft.english) : nil
        return HStack(spacing: 6) {
            if changedMarkers {
                Text("公式或引用已变，请选回原句或清空草稿。").foregroundStyle(.orange)
            } else if draft.inputChanged {
                Text("中文已改，请重新翻译。")
            } else if retarget && model.writingTarget != nil {
                Text("位置已变")
                Button("改用当前位置") { draft.destination = model.writingTarget }
                    .controlSize(.small)
            } else if let problem {
                Text(problem).foregroundStyle(.orange)
            } else if let target, !target.fragments.isEmpty {
                Text(draft.hasEnglish ? "将保留 \(target.fragments.count) 处公式与引用。" : "点「公式与引用」插入标记，每个用一次。")
            } else if mode == .api && !translation.isAPIConfigured {
                Button("配置翻译 API…", action: settings).controlSize(.small)
            } else if draft.hasEnglish {
                Text("按纯文本写入，自动转义特殊字符。")
            } else {
                Text(mode == .api ? "只发送中文原意，确认后才写入。" : "本机翻译，确认后才写入。")
            }
            Spacer(minLength: 0)
            Button(target.map { $0.replacesText ? "确认替换" : "确认插入" } ?? "确认写入") {
                guard let target, target == model.writingTarget, draft.hasEnglish,
                      !draft.inputChanged, draft.request == nil, !retarget, !changedMarkers else { return }
                do {
                    try model.applyEnglish(draft.english, to: target, editor: editor)
                    draft.clear()
                } catch { draft.error = error.localizedDescription }
            }
            .paperAction(primary: true)
            .disabled(!draft.hasEnglish || draft.inputChanged || draft.request != nil || retarget || changedMarkers || problem != nil || target == nil)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func translate() {
        guard !changedMarkers else { return }
        draft.translate(using: mode, translator: translation, to: model.writingTarget)
    }
}

/// Let NSTextView own its caret. Reapplying a SwiftUI TextSelection while a
/// paste or IME commit is in flight can move the insertion point backwards.
private struct DraftEditor: NSViewRepresentable {
    @Binding var text: String
    let label: String
    let field: Field

    @MainActor final class Field {
        weak var editor: NSTextView?

        func focus() {
            if let editor { editor.window?.makeFirstResponder(editor) }
        }

        func insert(_ marker: String) {
            focus()
            guard let editor, editor.isEditable, !editor.hasMarkedText() else { return }
            let end = NSMaxRange(editor.selectedRange())
            guard end <= editor.string.utf16.count else { return }
            editor.breakUndoCoalescing()
            editor.insertText(marker, replacementRange: NSRange(location: end, length: 0))
            editor.breakUndoCoalescing()
            editor.scrollRangeToVisible(editor.selectedRange())
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        init(_ text: Binding<String>) { self.text = text }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView, !editor.hasMarkedText() else { return }
            if text.wrappedValue != editor.string { text.wrappedValue = editor.string }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        guard let editor = scroll.documentView as? NSTextView else { return scroll }
        editor.drawsBackground = false
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticSpellingCorrectionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.font = .systemFont(ofSize: 14)
        editor.textContainerInset = NSSize(width: 4, height: 7)
        editor.setAccessibilityLabel(label)
        editor.delegate = context.coordinator
        field.editor = editor
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let editor = scroll.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        editor.isEditable = context.environment.isEnabled
        guard !editor.hasMarkedText(), editor.string != text else { return }
        editor.undoManager?.removeAllActions(withTarget: editor)
        editor.string = text
        let start = NSRange(location: 0, length: 0)
        editor.setSelectedRange(start)
        editor.scrollRangeToVisible(start)
    }
}
