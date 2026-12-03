import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct APICredentialFields: View {
    @Binding var config: APIConfiguration
    @Binding var key: String
    var listModels: (APIConfiguration, String) async throws -> [String]
    @ViewState private var models: [String] = []
    @ViewState private var query = ""
    @ViewState private var listingTask: Task<Void, Never>?
    @ViewState private var listingID: UUID?
    @ViewState private var showModels = false
    @ViewState private var modelError: String?

    private var provider: Binding<APIProvider> {
        Binding(get: { config.provider }, set: { value in
            guard value != config.provider else { return }
            config.provider = value
            config.baseURL = ""
            config.model = ""
            key = ""
        })
    }

    private var matchingModels: [String] {
        let filter = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return filter.isEmpty ? models : models.filter { $0.localizedStandardContains(filter) }
    }

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
            GridRow {
                Text("接口类型").foregroundStyle(.secondary)
                Picker("接口类型", selection: provider) {
                    ForEach(APIProvider.allCases) { provider in
                        Text(provider.title).tag(provider)
                    }
                }
                .labelsHidden()
            }
            if config.provider.acceptsBaseURL {
                GridRow {
                    Text(config.provider.isRelay ? "中转地址" : "百炼工作空间地址").foregroundStyle(.secondary)
                    TextField(config.provider.isRelay ? "https://api.example.com/v1" : "可选 · https://工作空间ID.cn-beijing.maas.aliyuncs.com",
                              text: $config.baseURL)
                }
            }
            GridRow {
                Text("API 密钥").foregroundStyle(.secondary)
                SecureField("输入密钥，已有密钥可留空", text: $key)
            }
            GridRow {
                Text("模型 ID").foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    TextField("获取列表或手动输入", text: $config.model)
                    if listingTask != nil { ProgressView().controlSize(.small) }
                    Button(models.isEmpty ? "获取模型" : "选择模型") {
                        if models.isEmpty { fetchModels() } else { showModels = true }
                    }
                    .disabled(listingTask != nil || (try? config.credentialAccount()) == nil)
                    .help("从当前 API 获取此密钥所能看到的模型 ID")
                    .popover(isPresented: $showModels, arrowEdge: .bottom) { modelPicker }
                }
            }
            if let modelError {
                GridRow {
                    Text(modelError).font(.caption).foregroundStyle(.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .gridCellColumns(2)
                }
            }
        }
        .textFieldStyle(.roundedBorder)
        .onChange(of: config.provider) { _, _ in resetModels() }
        .onChange(of: config.baseURL) { _, _ in resetModels() }
        .onChange(of: key) { _, _ in resetModels() }
        .onDisappear(perform: resetModels)
    }

    private var modelPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("搜索模型 ID", text: $query)
                Button("刷新", systemImage: "arrow.clockwise", action: fetchModels)
                    .labelStyle(.iconOnly).disabled(listingTask != nil)
            }
            if matchingModels.isEmpty {
                Text("没有匹配的模型").font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(matchingModels, id: \.self) { id in
                            Button {
                                config.model = id
                                modelError = nil
                                showModels = false
                            } label: {
                                HStack {
                                    Text(verbatim: id).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    if config.model == id { Image(systemName: "checkmark") }
                                }
                                .padding(5).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).help(id)
                        }
                    }
                }
                .frame(maxHeight: 240)
            }
        }
        .padding(12).frame(width: 345)
    }

    private func fetchModels() {
        guard listingTask == nil else { return }
        let capturedConfig = config
        let capturedKey = key
        let operation = UUID()
        listingID = operation
        modelError = nil
        listingTask = Task { @MainActor in
            defer {
                if listingID == operation {
                    listingTask = nil
                    listingID = nil
                }
            }
            do {
                let options = try await listModels(capturedConfig, capturedKey)
                try Task.checkCancellation()
                guard listingID == operation, config.provider == capturedConfig.provider,
                      config.baseURL == capturedConfig.baseURL, key == capturedKey else { return }
                models = options
                if options.isEmpty {
                    showModels = false
                    modelError = "服务商未返回可选模型，可以手动输入模型 ID。"
                } else if options.count == 1, config.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    config.model = options[0]
                    showModels = false
                } else {
                    let current = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !current.isEmpty, !options.contains(current) {
                        modelError = "当前模型不在服务商返回的列表中。可选一个模型，也可手动填写后测试。"
                    }
                    showModels = true
                }
            } catch is CancellationError {
                return
            } catch {
                guard listingID == operation, config.provider == capturedConfig.provider,
                      config.baseURL == capturedConfig.baseURL, key == capturedKey else { return }
                showModels = false
                modelError = error.localizedDescription
            }
        }
    }

    private func resetModels() {
        listingTask?.cancel()
        listingTask = nil
        listingID = nil
        models = []
        query = ""
        modelError = nil
        showModels = false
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
                APICredentialFields(config: $config, key: $key, listModels: model.availableExplanationModels)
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
