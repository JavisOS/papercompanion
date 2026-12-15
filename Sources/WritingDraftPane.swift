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
                    await runLocal(session, id: id, location: location)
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

    func runLocal(_ session: TranslationSession, id: UUID, location: WritingTarget? = nil) async {
        guard request == id else { return }
        do {
            let result = try await session.translate(input).targetText
            finish(id, result: result, to: location ?? pendingLocation)
        } catch {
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

    private var retarget: Bool {
        draft.hasEnglish && draft.destination != nil && draft.destination != model.writingTarget
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            location
            HStack(spacing: 8) {
                Text("中文原意").fontWeight(.semibold)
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
                    .disabled(draft.input.isEmpty)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("翻译中文，不改动源码（⌘↩）")
                }
            }
            .controlSize(.small)
            textBox($draft.chinese, label: "中文原意")
            HStack(spacing: 8) {
                Text("英文译文").fontWeight(.semibold)
                Text("可编辑").foregroundStyle(.secondary)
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
            textBox($draft.english, label: "英文译文").disabled(draft.request != nil)
            if let error = draft.error {
                Text(error).foregroundStyle(.red).font(.caption).lineLimit(3).help(error).textSelection(.enabled)
            }
            footer
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(.windowBackground)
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
                        if draft.hasEnglish {
                            Divider()
                            Text("将写入的 LaTeX").foregroundStyle(.secondary)
                            Text(verbatim: target.replacement(for: draft.english, in: model.sourceText)).font(.body.monospaced())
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

    private func textBox(_ value: Binding<String>, label: String) -> some View {
        TextEditor(text: value)
            .accessibilityLabel(label)
            .font(.system(size: 14))
            .scrollContentBackground(.hidden)
            .autocorrectionDisabled()
            .padding(.vertical, 6).padding(.horizontal, 3)
            .frame(minHeight: 42, idealHeight: 90, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(.quaternary))
    }

    private var footer: some View {
        let target = model.writingTarget
        return HStack(spacing: 6) {
            if draft.inputChanged {
                Text("中文已改，请重新翻译。")
            } else if retarget && model.writingTarget != nil {
                Text("位置已变")
                Button("改用当前位置") { draft.destination = model.writingTarget }
                    .controlSize(.small)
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
                      !draft.inputChanged, draft.request == nil, !retarget else { return }
                do {
                    try model.applyEnglish(draft.english, to: target, editor: editor)
                    draft.clear()
                } catch { draft.error = error.localizedDescription }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!draft.hasEnglish || draft.inputChanged || draft.request != nil || retarget || model.writingTarget == nil)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func translate() {
        draft.translate(using: mode, translator: translation, to: model.writingTarget)
    }
}
