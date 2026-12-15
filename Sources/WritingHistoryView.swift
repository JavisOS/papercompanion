import SwiftUI

struct WritingHistoryView: View {
    @ObservedObject var model: WritingWorkspaceModel
    @Environment(\.dismiss) private var dismiss
    @ViewState private var selectedVersionID: UUID?
    @ViewState private var selectedPath: String?
    @ViewState private var changes: [WritingHistoryChange] = []
    @ViewState private var unavailableDiff: String?
    @ViewState private var title = ""
    @ViewState private var confirmRestore = false

    private var selectedVersion: WritingHistoryVersion? {
        model.historyVersions.first { $0.id == selectedVersionID }
    }

    private var selectedChange: WritingHistoryChange? {
        changes.first { $0.path == selectedPath }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("版本历史", systemImage: "clock.arrow.circlepath")
                    .font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("完成") { dismiss() }.paperAction().keyboardShortcut(.cancelAction)
            }
            .padding(14)
            Divider()

            HSplitView {
                historyList.frame(minWidth: 190, idealWidth: 225, maxWidth: 290)
                versionDetails.frame(minWidth: 525, maxWidth: .infinity, maxHeight: .infinity)
            }

            if let error = model.historyError {
                Divider()
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }
            Divider()
            HStack(spacing: 10) {
                TextField("版本备注（选填）", text: $title)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 240)
                Button("保存版本", action: saveVersion)
                    .paperAction(primary: true)
                Spacer()
                Button("恢复所选版本…") { confirmRestore = true }
                    .disabled(selectedVersion == nil)
            }
            .padding(14)
        }
        .frame(width: 960, height: 595)
        .paperCanvas()
        .onAppear {
            model.refreshHistory()
            pickAvailableVersion()
        }
        .onChange(of: model.historyVersions.map(\.id)) { _, _ in pickAvailableVersion() }
        .onChange(of: selectedVersionID) { _, _ in loadDiff() }
        .alert("恢复所选版本？", isPresented: $confirmRestore, presenting: selectedVersion) { version in
            Button("恢复源文件", role: .destructive) {
                if model.restoreHistoryVersion(version) {
                    selectedVersionID = model.historyVersions.first?.id
                    loadDiff()
                }
            }
            Button("取消", role: .cancel) {}
        } message: { version in
            Text("纸间会先保存当前稿，再恢复「\(versionTitle(version))」中记录的源文件，并重新编译 PDF 预览。")
        }
    }

    private var historyList: some View {
        List(selection: $selectedVersionID) {
            ForEach(model.historyVersions) { version in
                VStack(alignment: .leading, spacing: 4) {
                    Text(versionTitle(version))
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                    Text(version.date, format: .dateTime.month().day().hour().minute().second())
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 3)
                .tag(version.id)
                .accessibilityElement(children: .combine)
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("项目版本")
    }

    private var versionDetails: some View {
        Group {
            if let selectedVersion {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(versionTitle(selectedVersion)).font(.headline).lineLimit(1)
                            Text(selectedVersion.date, format: .dateTime.year().month().day().hour().minute().second())
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !changes.isEmpty {
                            Text("\(changes.count) 个源文件变更")
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(14)
                    Divider()
                    if let unavailableDiff {
                        ContentUnavailableView("无法读取变更", systemImage: "exclamationmark.circle", description: Text(unavailableDiff))
                    } else if changes.isEmpty {
                        if selectedVersion.id == model.historyVersions.last?.id {
                            ContentUnavailableView("版本基线", systemImage: "doc.text", description: Text("后续版本会显示相对于前一个版本的变更。"))
                        } else {
                            ContentUnavailableView("源码内容一致", systemImage: "doc.text")
                        }
                    } else {
                        HSplitView {
                            changedFiles.frame(minWidth: 145, idealWidth: 190, maxWidth: 245)
                            if let selectedChange {
                                diff(for: selectedChange).frame(minWidth: 335, maxWidth: .infinity, maxHeight: .infinity)
                            }
                        }
                    }
                }
            } else {
                ContentUnavailableView("暂无版本", systemImage: "clock", description: Text("停笔后会自动记录，也可以保存一个带备注的版本。"))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var changedFiles: some View {
        List(selection: $selectedPath) {
            ForEach(changes, id: \.path) { change in
                HStack(spacing: 7) {
                    Image(systemName: changeIcon(change))
                        .foregroundStyle(changeColor(change))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: change.path).lineLimit(1).truncationMode(.middle)
                        Text(changeLabel(change)).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                .help(change.path)
                .tag(change.path)
                .accessibilityElement(children: .combine)
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("版本变更文件")
    }

    private func diff(for change: WritingHistoryChange) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: change.path)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(change.lines) { line in
                        diffRow(line)
                    }
                    if change.isTruncated {
                        Text("此文件的变更较长，已省略部分显示内容。")
                            .font(.system(size: 12)).foregroundStyle(.secondary).padding(10)
                    }
                }
                .textSelection(.enabled)
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    private func diffRow(_ line: WritingHistoryDiffLine) -> some View {
        let (sign, color): (String, Color) = switch line.kind {
        case .added: ("+", .green)
        case .removed: ("−", .red)
        case .context: (" ", .clear)
        }
        return HStack(alignment: .top, spacing: 8) {
            Text(verbatim: line.lineNumber > 0 ? String(line.lineNumber) : "")
                .foregroundStyle(.secondary)
                .frame(width: 34, alignment: .trailing)
            Text(verbatim: sign).foregroundStyle(color)
            Text(verbatim: line.text.isEmpty ? " " : line.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 11, design: .monospaced))
        .padding(.vertical, 3)
        .padding(.trailing, 11)
        .background(color.opacity(0.11))
    }

    private func versionTitle(_ version: WritingHistoryVersion) -> String {
        if let title = version.title, !title.isEmpty { return title }
        switch version.reason {
        case .opened: return "项目初始版本"
        case .automatic: return "自动记录"
        case .manual: return "手动保存"
        case .beforeRestore: return "恢复前的稿件"
        case .restored: return "恢复后的版本"
        }
    }

    private func changeLabel(_ change: WritingHistoryChange) -> String {
        switch change.kind {
        case .added: "新增"
        case .removed: "删除"
        case .modified: "修改"
        }
    }

    private func changeIcon(_ change: WritingHistoryChange) -> String {
        switch change.kind {
        case .added: "plus.circle"
        case .removed: "minus.circle"
        case .modified: "pencil.circle"
        }
    }

    private func changeColor(_ change: WritingHistoryChange) -> Color {
        switch change.kind {
        case .added: .green
        case .removed: .red
        case .modified: .accentColor
        }
    }

    private func pickAvailableVersion() {
        if selectedVersion == nil, let newest = model.historyVersions.first {
            selectedVersionID = newest.id
        } else {
            loadDiff()
        }
    }

    private func loadDiff() {
        changes = []
        unavailableDiff = nil
        guard let selectedVersion else { return }
        do {
            changes = try model.historyChanges(for: selectedVersion)
            if !changes.contains(where: { $0.path == selectedPath }) { selectedPath = changes.first?.path }
        } catch {
            unavailableDiff = error.localizedDescription
        }
    }

    private func saveVersion() {
        let remark = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.saveHistoryVersion(label: remark.isEmpty ? nil : remark) {
            title = ""
            selectedVersionID = model.historyVersions.first?.id
            loadDiff()
        }
    }
}
