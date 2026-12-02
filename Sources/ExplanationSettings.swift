import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct APICredentialFields: View {
    @Binding var config: APIConfiguration
    @Binding var key: String

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow {
                Text("接口类型").foregroundStyle(.secondary)
                Picker("接口类型", selection: $config.provider) {
                    ForEach(APIProvider.allCases) { provider in
                        Text(provider.title).tag(provider)
                    }
                }
                .labelsHidden()
            }
            if config.provider.isRelay {
                GridRow {
                    Text("中转地址").foregroundStyle(.secondary)
                    TextField("https://api.example.com/v1", text: $config.baseURL)
                }
            }
            GridRow {
                Text("模型 ID").foregroundStyle(.secondary)
                TextField("服务商提供的模型 ID", text: $config.model)
            }
            GridRow {
                Text("API 密钥").foregroundStyle(.secondary)
                SecureField("输入密钥，已有密钥可留空", text: $key)
            }
        }
        .textFieldStyle(.roundedBorder)
    }
}

struct ExplanationSettings: View {
    @ObservedObject var model: ReaderModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var useTranslationAPI = true
    @ViewState private var config = APIConfiguration()
    @ViewState private var key = ""
    @ViewState private var folder: URL?
    @ViewState private var historyRounds = ExplanationContextOptions.defaultHistoryRounds
    @ViewState private var compactHistory = false
    @ViewState private var result = ""
    @ViewState private var isError = false
    @ViewState private var testTask: Task<Void, Never>?

    private var independentConfig: APIConfiguration? { useTranslationAPI ? nil : config }
    private var displayFolder: URL { folder ?? model.store.directory.appendingPathComponent("Explanations", isDirectory: true) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("解释设置").font(.title2.weight(.semibold))
            Toggle("使用翻译 API", isOn: $useTranslationAPI)
            if useTranslationAPI {
                Text("解释会使用翻译已配置的服务、模型和密钥。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                APICredentialFields(config: $config, key: $key)
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                Picker("随问题发送的历史", selection: $historyRounds) {
                    Text("不带历史").tag(0)
                    ForEach(1...ExplanationContextOptions.historyRoundsRange.upperBound, id: \.self) { rounds in
                        Text("最近 \(rounds) 轮问答").tag(rounds)
                    }
                }
                .pickerStyle(.menu)
                Text("论文引用随当前问题发送。论文库里的聊天记录仍完整保存在本机。")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("自动压缩较早对话", isOn: Binding(
                    get: { historyRounds > 0 && compactHistory },
                    set: { compactHistory = $0 }
                ))
                .disabled(historyRounds == 0)
                Text("每有 8 轮完整问答移出近期窗口，纸间会额外调用一次 API 来生成或更新摘要。摘要可能省略细节。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                Text("聊天记录文件夹").font(.headline)
                Text(displayFolder.path)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(displayFolder.path)
                HStack {
                    Button("选择文件夹…", action: chooseFolder)
                    Button("使用默认位置") { folder = nil }.disabled(folder == nil)
                    Button("在访达中打开") { NSWorkspace.shared.open(displayFolder) }
                        .disabled(!FileManager.default.fileExists(atPath: displayFolder.path))
                }
                .controlSize(.small)
                Text("保存到论文库的对话会写入此文件夹。更改位置时，纸间会迁移已有记录。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !result.isEmpty {
                Text(result).font(.caption)
                    .foregroundStyle(isError ? Color.red : Color.secondary)
                    .textSelection(.enabled)
            }
            HStack(spacing: 8) {
                Button("测试解释", action: test).disabled(testTask != nil)
                Button("授权已保存的密钥", action: authorize)
                    .disabled((!useTranslationAPI && !key.isEmpty) || testTask != nil)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存设置", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.small)
        }
        .padding(21)
        .frame(width: 510)
        .onAppear {
            useTranslationAPI = model.preferences.explanationAPI == nil
            config = model.preferences.explanationAPI ?? model.preferences.api
            folder = model.preferences.explanationFolder.map { URL(fileURLWithPath: $0, isDirectory: true) }
            historyRounds = model.preferences.resolvedExplanationHistoryRounds
            compactHistory = model.preferences.explanationCompactionEnabled ?? false
        }
        .onDisappear { testTask?.cancel() }
    }

    private func chooseFolder() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = true
        picker.allowsMultipleSelection = false
        picker.prompt = "选择"
        picker.message = "纸间会把对话存到所选位置里的「纸间聊天记录」文件夹。"
        picker.directoryURL = folder?.deletingLastPathComponent()
        picker.begin { response in
            guard response == .OK, let url = picker.url else { return }
            Task { @MainActor in
                folder = url.lastPathComponent == "纸间聊天记录"
                    ? url : url.appendingPathComponent("纸间聊天记录", isDirectory: true)
            }
        }
    }

    private func authorize() {
        report {
            try model.authorizeExplanationKey(for: independentConfig)
            result = "已授权，可以继续使用已保存的密钥。"
        }
    }

    private func save() {
        report {
            try model.saveExplanationSettings(config: independentConfig, key: key, folder: folder,
                                              historyRounds: historyRounds, compactHistory: compactHistory)
            dismiss()
        }
    }

    private func test() {
        let config = independentConfig
        let typedKey = useTranslationAPI ? "" : key
        isError = false
        result = "正在测试解释 API…"
        testTask = Task {
            defer { testTask = nil }
            do {
                let answer = try await model.testExplanationAPI(config: config, key: typedKey)
                try Task.checkCancellation()
                result = "连接成功 · " + String(answer.prefix(120))
            } catch is CancellationError {
                return
            } catch {
                isError = true
                result = error.localizedDescription
            }
        }
    }

    private func report(_ action: () throws -> Void) {
        isError = false
        do { try action() }
        catch {
            isError = true
            result = error.localizedDescription
        }
    }
}
