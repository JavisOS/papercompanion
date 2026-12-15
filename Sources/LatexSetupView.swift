import SwiftUI

struct LatexSetupView: View {
    @ObservedObject var setup: LatexInstaller
    let recheck: () -> Void
    @ViewState private var checked = false

    private var heading: String {
        switch setup.phase {
        case .downloading: return "正在下载 MacTeX"
        case .checking: return "正在验证安装包"
        case .waiting: return "请在系统安装器里继续"
        case .failed: return "安装准备未完成"
        case .idle:
            if setup.missing.isEmpty { return "LaTeX 已就绪" }
            return setup.requiresCompiler ? "安装 LaTeX 以预览论文" : "补全双向定位工具"
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: setup.missing.isEmpty ? "checkmark.circle.fill" : "shippingbox")
                .font(.system(size: 34, weight: .medium))
                .foregroundStyle(Color.accentColor.gradient)
                .accessibilityHidden(true)
            Text(heading).font(.system(size: 18, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if setup.missing.isEmpty && !setup.busy {
                Text("可以编译 PDF，并在源码和预览之间跳转。").foregroundStyle(.secondary)
            } else {
                content
            }
            if !setup.busy {
                HStack(spacing: 16) {
                    Button("重新检测") { recheck(); checked = true }
                    Link("MacTeX 官网 ↗", destination: URL(string: "https://tug.org/mactex/mactex-download.html")!)
                }
                .buttonStyle(.link).font(.callout)
                if checked && !setup.missing.isEmpty {
                    Text("还没找到所需工具，请确认安装已完成。").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
        .frame(maxWidth: 365)
        .onChange(of: setup.phase) { _, _ in checked = false }
    }

    @ViewBuilder private var content: some View {
        switch setup.phase {
        case .downloading(let bytes):
            let total = Double(MacTeXPackage.current.size)
            ProgressView(value: Double(bytes), total: total).progressViewStyle(.linear)
            Text(String(format: "%.2f / %.2f GB  ·  %.0f%%", Double(bytes) / 1e9, total / 1e9, 100 * Double(bytes) / total))
                .monospacedDigit().foregroundStyle(.secondary)
            Button("取消下载", action: setup.cancel).paperAction()
        case .checking:
            ProgressView().controlSize(.small)
            Text("正在核对文件内容和安装包签名。").foregroundStyle(.secondary)
            Button("取消", action: setup.cancel).paperAction()
        case .waiting:
            Text("点「继续」并按 macOS 提示完成安装。回到纸间后会自动检测，已打开的项目会重新编译。")
                .foregroundStyle(.secondary)
            Button("重新打开安装器", action: setup.start).paperAction()
        case .idle, .failed:
            if case .failed(let detail) = setup.phase {
                Text(detail).foregroundStyle(.secondary)
            } else {
                Text("缺少 " + setup.missing.joined(separator: "、"))
                    .font(.callout).foregroundStyle(.secondary)
                if !setup.requiresCompiler {
                    Text("仍可以预览 PDF 和编辑源码。").font(.callout)
                }
            }
            Text("MacTeX 完整版约 6.9 GB。下载并验证后，按系统提示完成安装。")
                .foregroundStyle(.secondary).font(.callout)
            Picker("下载来源", selection: $setup.mirror) {
                ForEach(MacTeXPackage.Mirror.allCases) { mirror in
                    Text(mirror.rawValue).tag(mirror)
                }
            }
            .labelsHidden().fixedSize().controlSize(.small)
            Button(action: setup.start) {
                Label("一键安装 LaTeX", systemImage: "arrow.down.circle")
            }
            .paperAction(primary: true).controlSize(.large)
        }
    }
}
