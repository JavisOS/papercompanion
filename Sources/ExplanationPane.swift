import AppKit
import SwiftUI

struct ExplanationPane: View {
    @ObservedObject var model: ReaderModel
    @ObservedObject var chat: ExplanationModel
    let openSettings: () -> Void
    let insertNote: (ExplanationQuote) -> Void

    private enum Removal {
        case message(UUID), all
    }

    @ViewState private var removal: Removal?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.current == nil {
                ContentUnavailableView("打开一篇论文", systemImage: "doc.text",
                                       description: Text("打开 PDF 后即可引用原文提问。"))
            } else {
                if !model.isExplanationConfigured { setupNotice }
                conversation
                if let error = chat.error { errorNotice(error) }
                Divider()
                composer
            }
        }
        .alert(removalTitle, isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { action in
            Button("删除", role: .destructive) { remove(action) }
            Button("取消", role: .cancel) {}
        }
        .onChange(of: model.current?.id) { _, _ in removal = nil }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let modelName = try? (model.preferences.explanationAPI ?? model.preferences.api).checkedModel(),
               model.isExplanationConfigured {
                Text(modelName).lineLimit(1).truncationMode(.middle)
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
            }
            Spacer()
            Button("解释设置", systemImage: "gearshape", action: openSettings)
                .labelStyle(.iconOnly)
                .help("解释 API、对话上下文与聊天记录文件夹")
            Menu {
                Button("删除全部对话…", role: .destructive) { removal = .all }
                    .disabled(chat.messages.isEmpty && chat.historyAvailable)
            } label: {
                Image(systemName: "ellipsis.circle").accessibilityLabel("对话操作")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 13)
        .padding(.vertical, 7)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var setupNotice: some View {
        HStack {
            Label("需配置 API", systemImage: "exclamationmark.circle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.orange)
            Spacer()
            Button("配置解释 API…", action: openSettings).controlSize(.small)
        }
        .padding(12)
    }

    private var conversation: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 13) {
                    if chat.messages.isEmpty {
                        ContentUnavailableView("引用论文来提问", systemImage: "quote.bubble",
                                               description: Text("在左侧选中文字，将它随问题一起发送。"))
                    }
                    ForEach(chat.messages) { message in
                        messageView(message).id(message.id)
                    }
                    if chat.isSending || chat.isMakingAnnotation {
                        HStack(spacing: 7) {
                            ProgressView().controlSize(.small)
                            Text(progressLabel)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    } else if chat.error == nil && chat.canRetry && model.isExplanationConfigured {
                        retryActions
                    }
                    Color.clear.frame(height: 1).id("conversationEnd")
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: chat.messages.last?.id) { _, _ in
                scroll.scrollTo("conversationEnd", anchor: .bottom)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var progressLabel: String {
        if chat.isSearchingPaper { return "正在查找论文上下文…" }
        if chat.isCompactingHistory { return "正在压缩较早对话…" }
        if chat.isSearchingWeb { return "正在联网搜索并回答…" }
        return chat.isSending ? "正在生成回答…" : "正在生成批注…"
    }

    private func messageView(_ message: ExplanationMessage) -> some View {
        let answer = message.role == .answer
        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Text(answer ? "解释" : "你").font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(answer ? Color.accentColor : Color.primary)
                Text(message.date, format: .dateTime.hour().minute())
                    .font(.caption2).foregroundStyle(.secondary)
                    .help(message.date.formatted())
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message.text, forType: .string)
                } label: { Image(systemName: "doc.on.doc") }
                .help(answer ? "复制回答" : "复制问题")
                .accessibilityLabel(answer ? "复制回答" : "复制问题")
                Button { removal = .message(message.id) } label: { Image(systemName: "trash") }
                    .help("删除这条消息")
                    .accessibilityLabel("删除这条消息")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)

            if let quote = message.quote {
                Button { model.goToExplanationQuote(quote) } label: {
                    quotePreview(quote, lineLimit: answer ? 1 : 3)
                }
                .buttonStyle(.plain)
                .disabled(!model.canUseExplanationQuote(quote))
                .help("跳到 PDF 引用位置")
            }

            if answer {
                ExplanationMarkdown(text: message.text).equatable()
                if let pages = message.paperContextPages {
                    paperContextDetails(pages)
                }
                if let sources = message.webSources {
                    webSourceDetails(sources)
                }
                if let usage = message.usage {
                    usageDetails(usage)
                }
            } else {
                Text(verbatim: message.text).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let attempts = message.failedAttempts {
                    ForEach(Array(attempts.enumerated()), id: \.offset) { index, usage in
                        VStack(alignment: .leading, spacing: 3) {
                            Text("未完成的请求 \(index + 1)")
                                .font(.caption2).foregroundStyle(.secondary)
                            usageDetails(usage)
                        }
                    }
                }
            }

            if answer, let quote = message.quote, model.canUseExplanationQuote(quote) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) { annotationButtons(message, quote: quote) }
                    VStack(alignment: .leading, spacing: 5) { annotationButtons(message, quote: quote) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(answer ? Color(nsColor: .controlBackgroundColor) : Color.accentColor.opacity(0.09),
                    in: RoundedRectangle(cornerRadius: 9))
    }

    @ViewBuilder private func paperContextDetails(_ pages: [Int]) -> some View {
        if pages.isEmpty {
            Text("本次检索未找到可补充的论文段落").font(.caption2).foregroundStyle(.secondary)
        } else {
            HStack(spacing: 6) {
                Text("补充上下文页码").foregroundStyle(.secondary)
                ForEach(Array(Set(pages)).sorted(), id: \.self) { page in
                    Button(page.formatted()) { model.goToPage(page) }
                        .buttonStyle(.link)
                        .disabled(page > model.pageCount)
                        .help("跳到 PDF 第 \(page) 页")
                        .accessibilityLabel("PDF 第 \(page) 页")
                }
            }
            .font(.caption2)
        }
    }

    @ViewBuilder private func webSourceDetails(_ sources: [ExplanationWebSource]) -> some View {
        let available = sources.filter { source in
            guard let url = URLComponents(url: source.url, resolvingAgainstBaseURL: false),
                  let scheme = url.scheme?.lowercased(), let host = url.host, !host.isEmpty else { return false }
            return (scheme == "https" || scheme == "http") && url.user == nil && url.password == nil
        }
        if available.isEmpty {
            Text("已联网搜索，API 未返回可点击的来源")
                .font(.caption2).foregroundStyle(.secondary)
        } else {
            DisclosureGroup("网页来源（\(available.count)）") {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(available, id: \.url) { source in
                        Link(destination: source.url) {
                            Label(source.title.isEmpty ? source.url.host ?? source.url.absoluteString : source.title,
                                  systemImage: "arrow.up.right.square")
                                .lineLimit(2)
                        }
                        .help(source.url.absoluteString)
                    }
                }
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(.caption2)
        }
    }

    private func usageDetails(_ usage: ExplanationTurnUsage) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if usage.performedAnswer != false {
                tokenUsageLine("回答用量", usage: usage.answer)
            }
            if usage.performedCompaction {
                tokenUsageLine("压缩用量", usage: usage.compaction)
            }
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private func tokenUsageLine(_ title: String, usage: ExplanationTokenUsage?) -> some View {
        let fields: [String] = [
            usage?.inputTokens.map { "输入 \($0.formatted())" },
            usage?.outputTokens.map { "输出 \($0.formatted())" },
            usage?.totalTokens.map { "合计 \($0.formatted())" }
        ].compactMap { $0 }
        let detail = fields.isEmpty ? "API 未报告用量" : fields.joined(separator: " · ") + " token"
        return Text(verbatim: "\(title) · \(detail)")
            .fixedSize(horizontal: false, vertical: true)
            .help("由解释 API 返回的本次调用用量。")
    }

    @ViewBuilder private func annotationButtons(_ message: ExplanationMessage, quote: ExplanationQuote) -> some View {
        Button("插入批注…", systemImage: "note.text.badge.plus") { insertNote(quote) }
            .help("撰写批注并高亮引用位置")
            .controlSize(.small)
        Button("自动插入批注", systemImage: "wand.and.stars") { model.makeExplanationNote(for: message) }
            .disabled(chat.isSending || chat.isMakingAnnotation || !model.isExplanationConfigured)
            .help("让解释模型整理成批注并高亮引文")
            .controlSize(.small)
    }

    private func quotePreview(_ quote: ExplanationQuote, lineLimit: Int) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "quote.opening").accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                let pages = quote.pageNumbers.map(String.init).joined(separator: "、")
                Text("PDF · 第 \(pages) 页").fontWeight(.medium).lineLimit(1)
                Text(verbatim: quote.text).lineLimit(lineLimit)
            }
            Spacer(minLength: 0)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .separatorColor).opacity(0.15), in: RoundedRectangle(cornerRadius: 5))
    }

    private func errorNotice(_ error: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            if chat.canRetry && model.isExplanationConfigured {
                retryActions
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var retryActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { retryButtons }
            VStack(alignment: .leading, spacing: 5) { retryButtons }
        }
        .disabled(chat.isSending)
        .controlSize(.small)
    }

    @ViewBuilder private var retryButtons: some View {
        if chat.canRetryWithoutWebSearch {
            Button("关闭联网重试") { model.sendExplanation(retry: true, withoutWebSearch: true) }
        }
        Button("重试回答") { model.sendExplanation(retry: true) }
    }

    private var composer: some View {
        let documentID = chat.documentID
        let draft = Binding(get: { chat.draft }, set: { value in
            if chat.documentID == documentID { chat.draft = value }
        })
        return VStack(alignment: .leading, spacing: 8) {
            if let quote = chat.quote {
                HStack(alignment: .top, spacing: 6) {
                    quotePreview(quote, lineLimit: 2)
                    Button { chat.setQuote(nil) } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                        .help("清除当前引用")
                        .accessibilityLabel("清除当前引用")
                }
            }
            ExplanationComposerEditor(text: draft, send: sendQuestion)
                .id(documentID)
                .frame(minHeight: 55, idealHeight: 76, maxHeight: 95)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
                .overlay {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(Color(nsColor: .separatorColor))
                        .allowsHitTesting(false)
                }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { searchOptions }
                VStack(alignment: .leading, spacing: 5) { searchOptions }
            }
            .toggleStyle(.checkbox)
            .font(.caption)
            .disabled(chat.isSending || chat.isMakingAnnotation)
            if chat.includeWebSearch {
                Text("解释服务商会用搜索词查询公开网页，可能额外计费。")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                if model.current?.entryID == nil {
                    Text("仅本次阅读").font(.caption).foregroundStyle(.secondary)
                        .help("加入论文库后，对话才会保存在本机。")
                }
                Spacer(minLength: 0)
                if chat.isSending {
                    Button("停止", action: chat.cancelReply)
                } else {
                    Button("发送", systemImage: "arrow.up.circle.fill", action: sendQuestion)
                        .buttonStyle(.borderedProminent)
                        .disabled(!canSendQuestion)
                        .help("回车发送，Shift + 回车换行")
                }
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var canSendQuestion: Bool { model.isExplanationConfigured && chat.canSend }

    private func sendQuestion() {
        let editor = NSApp.keyWindow?.firstResponder as? ExplanationQuestionTextView
        guard editor?.hasMarkedText() != true else { return }
        guard canSendQuestion else { return }
        model.sendExplanation()
    }

    @ViewBuilder private var searchOptions: some View {
        Toggle("查找论文上下文", isOn: $chat.includePaperContext)
            .help("在当前 PDF 查找选段附近和问题相关的文字，并将找到的短段落随本次问题发给解释 API。也可以直接提问。")
        Toggle("联网搜索", isOn: $chat.includeWebSearch)
            .help("请求解释 API 搜索公开网页。需要接口和模型支持，搜索词会交给服务商，可能额外计费。")
    }

    private var removalTitle: String {
        if case .some(.all) = removal { return "删除这篇论文的全部对话？" }
        return "删除这条消息？"
    }

    private func remove(_ action: Removal) {
        switch action {
        case .message(let id): chat.delete(id)
        case .all: chat.clearHistory()
        }
        removal = nil
    }
}
