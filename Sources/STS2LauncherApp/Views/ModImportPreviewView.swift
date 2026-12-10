import STS2LauncherCore
import SwiftUI

struct ModImportPreviewView: View {
    @Bindable var state: AppState
    let preview: ModImportPreview
    @State private var selected: Set<UUID>
    @State private var confirmReplacement = false

    init(state: AppState, preview: ModImportPreview) {
        self.state = state
        self.preview = preview
        _selected = State(initialValue: preview.defaultSelection)
    }

    private var issues: [ModValidationIssue] {
        state.modImportIssues(preview, selected: selected)
    }

    private var replacementCount: Int {
        preview.candidates.filter { selected.contains($0.id) && $0.conflict != .new }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                Image(systemName: "shippingbox").font(.title)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Mod 导入预览").font(.title2.bold())
                    Text("检测到 \(preview.candidates.count) 个 Mod · 已过滤 \(preview.ignoredBackupCount) 个备份文件")
                        .font(.callout).foregroundStyle(.secondary)
                    Text("新 Mod 默认选中；已有 Mod 默认保留。仅导入可信来源的 DLL。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            HStack {
                Text("已选择 \(selected.count) / \(preview.candidates.count)").font(.subheadline.weight(.medium))
                Spacer()
                Button("仅选新 Mod") { selected = preview.defaultSelection }
                Button("全选可导入") {
                    selected = Set(preview.candidates.filter { $0.conflict.selectable }.map(\.id))
                }
                Button("取消全选") { selected.removeAll() }
            }
            List {
                ForEach(preview.candidates) { row in
                    HStack(alignment: .top, spacing: 12) {
                        Toggle("", isOn: Binding(
                            get: { selected.contains(row.id) },
                            set: { enabled in
                                if enabled { selected.insert(row.id) } else { selected.remove(row.id) }
                            }
                        ))
                        .toggleStyle(.checkbox).labelsHidden()
                        .disabled(!row.conflict.selectable)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(row.mod.displayName).font(.headline)
                                Text(row.mod.versionText).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Text(row.mod.id + " · " + row.sourceName)
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            if let minimum = row.mod.manifest?.minimumGameVersion {
                                Text("最低游戏版本：\(minimum)")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if row.mod.hasBundledPythonService == true {
                                Label("内置 Python 服务 · 需按 Mod 说明准备依赖及模型", systemImage: "server.rack")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                            if row.conflict == .new && !row.mod.isEnabled {
                                Text("导入后默认禁用")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                            if let manifest = row.mod.manifest, !manifest.dependencies.isEmpty {
                                Text("依赖：" + manifest.dependencies.map { dep in
                                    if let minimum = manifest.minimumDependencyVersions?[dep.lowercased()] { return dep + " ≥ " + minimum }
                                    return dep
                                }.joined(separator: "、"))
                                .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(row.conflict.label)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(row.conflict == .new ? Color.secondary : row.conflict.selectable ? Color.orange : Color.red)
                            if let old = row.installedVersion {
                                Text("已安装 " + old).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }.padding(.vertical, 4)
                }
            }.listStyle(.inset).frame(minHeight: 250)
            if !preview.warnings.isEmpty || !issues.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(preview.warnings, id: \.self) { warning in
                            Label(warning, systemImage: "info.circle").font(.caption)
                        }
                        ForEach(issues) { issue in
                            Label(issue.modID + "：" + issue.message,
                                  systemImage: issue.severity == .error ? "exclamationmark.octagon" : "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundStyle(issue.severity == .error ? Color.red : Color.orange)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 100)
            }
            HStack {
                Text("将自动按依赖顺序排列。导入不代表运行兼容。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { state.cancelModImport() }.keyboardShortcut(.cancelAction)
                Button("导入选中 (\(selected.count))") {
                    if replacementCount > 0 { confirmReplacement = true }
                    else { state.confirmModImport(selected: selected) }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(selected.isEmpty)
            }
        }
        .padding(24)
        .frame(minWidth: 720, idealWidth: 800, minHeight: 500, idealHeight: 650)
        .confirmationDialog("确认替换已有 Mod？", isPresented: $confirmReplacement, titleVisibility: .visible) {
            Button("确认替换并导入", role: .destructive) { state.confirmModImport(selected: selected) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("选中的 \(replacementCount) 个已有 Mod 将被替换，可能包含同版本覆盖或降级。原启用状态会保留。")
        }
    }
}
