import AppKit
import STS2LauncherCore
import SwiftUI
import UniformTypeIdentifiers

struct ModsView: View {
    @Bindable var state: AppState
    @State private var selectionMode = false
    @State private var selectedIDs: Set<String> = []
    @State private var pendingDisable: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            if selectionMode { batchBar }
            Divider()

            if !state.modIssues.isEmpty {
                issuesBanner
                Divider()
            }

            if state.mods.isEmpty {
                ContentUnavailableView(
                    "Mod 库为空",
                    systemImage: "puzzlepiece.extension",
                    description: Text("点击“导入 Mod”添加包含 Mod JSON 清单及 DLL / PCK 的目录或 .zip 压缩包。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(Array(state.mods.enumerated()), id: \.element.id) { index, mod in
                        modRow(mod: mod, index: index, total: state.mods.count)
                    }
                }
                .listStyle(.inset)
            }
        }
        .navigationTitle("Mod 管理")
        .onChange(of: state.mods.map(\.id)) { _, ids in
            selectedIDs.formIntersection(ids)
        }
        .onChange(of: state.configuration.selectedLaunchProfileID) { _, _ in
            selectedIDs.removeAll()
            selectionMode = false
        }
        .confirmationDialog("关闭前置 Mod？", isPresented: Binding(
            get: { !pendingDisable.isEmpty },
            set: { if !$0 { pendingDisable.removeAll() } }
        ), titleVisibility: .visible, presenting: pendingDisable) { ids in
            Button("确认关闭", role: .destructive) {
                state.setModsEnabled(ids: ids, enabled: false)
                pendingDisable.removeAll()
            }
            Button("取消", role: .cancel) { pendingDisable.removeAll() }
        } message: { ids in
            Text("以下仍启用的 Mod 依赖本次关闭的项目：\n" + affectedDependents(ids).joined(separator: "、") + "\n它们可能无法加载；不会自动改变这些 Mod 的开关。")
        }
        .sheet(item: Binding(
            get: { state.modImportPreview },
            set: { if $0 == nil { state.cancelModImport() } }
        )) { preview in
            ModImportPreviewView(state: state, preview: preview)
        }
    }

    private func runtimeLabel(_ state: String) -> String {
        switch state {
        case "Loaded": "已加载"
        case "Failed": "加载失败"
        case "Disabled": "游戏内禁用 / 未确认"
        case "DisabledDuplicate": "重复 Mod"
        case "NotDetected": "未检测到"
        default: state
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Toggle("启动时启用 Mod", isOn: Binding(
                get: { state.configuration.enableMods },
                set: { state.setGlobalModsEnabled($0) }
            ))
            .toggleStyle(.switch)
            .disabled(!state.canChangeLaunchProfile)

            Text(state.configuration.enableMods ? "已启用 \(state.enabledModCount) / \(state.mods.count)" : "全部暂停加载")
                .font(.callout)
                .foregroundStyle(.secondary)

            Spacer()

            Button(selectionMode ? "完成选择" : "批量管理") {
                selectionMode.toggle()
                selectedIDs.removeAll()
            }
            .disabled(!state.canChangeLaunchProfile || state.mods.isEmpty)

            Button {
                state.openDirectoryInFinder(state.paths.modsLibraryDirectory)
            } label: {
                Label("打开 Mod 库", systemImage: "folder")
            }

            Button {
                chooseModPanel()
            } label: {
                Label("导入 Mod", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!state.canChangeLaunchProfile)
            if state.isPreparingModImport {
                ProgressView().controlSize(.small)
                Text("正在扫描合集…").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var batchBar: some View {
        HStack(spacing: 12) {
            Text("已选 \(selectedIDs.count) 项").font(.caption)
            Button("全选") { selectedIDs = Set(state.mods.map(\.id)) }
            Button("清空") { selectedIDs.removeAll() }
            Spacer()
            Button("启用选中") { state.setModsEnabled(ids: selectedIDs, enabled: true) }
                .disabled(selectedIDs.isEmpty)
            Button("关闭选中") { requestDisable(selectedIDs) }
                .disabled(selectedIDs.isEmpty)
            Button("自动排序") { state.autoSortMods() }
        }
        .controlSize(.small)
        .padding(.horizontal, 20).padding(.bottom, 10)
        .disabled(!state.canChangeLaunchProfile)
    }

    private func affectedDependents(_ ids: Set<String>) -> [String] {
        let keys = Set(ids.map { $0.lowercased() })
        return state.mods.filter { mod in
            mod.isEnabled && !ids.contains(mod.id) &&
                (mod.manifest?.dependencies.contains { keys.contains($0.lowercased()) } ?? false)
        }.map(\.displayName)
    }

    private func requestDisable(_ ids: Set<String>) {
        guard !ids.isEmpty, state.canChangeLaunchProfile else { return }
        if affectedDependents(ids).isEmpty { state.setModsEnabled(ids: ids, enabled: false) }
        else { pendingDisable = ids }
    }

    private var issuesBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(state.modIssues) { issue in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: issue.severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(issue.severity == .error ? .red : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(issue.modID)：\(issue.message)")
                            .font(.callout.weight(.medium))
                        Text(issue.recoveryHint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.08))
    }

    private func modRow(mod: ModItem, index: Int, total: Int) -> some View {
        let issuesForMod = state.modIssues.filter { $0.modID == mod.id }

        return HStack(spacing: 12) {
            if selectionMode {
                Toggle("选择", isOn: Binding(
                    get: { selectedIDs.contains(mod.id) },
                    set: { value in
                        if value { selectedIDs.insert(mod.id) } else { selectedIDs.remove(mod.id) }
                    }
                )).labelsHidden().toggleStyle(.checkbox)
            }
            Text("#\(index + 1)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .trailing)

            Toggle("启用", isOn: Binding(
                get: { mod.isEnabled },
                set: { value in
                    if value { state.setModEnabled(mod.id, enabled: true) }
                    else { requestDisable([mod.id]) }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(!state.canChangeLaunchProfile)
            .help("独立启停，下次启动生效")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(mod.displayName)
                        .font(.headline)
                    Text(mod.versionText)
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                    if let runtime = state.modRuntimeStates[mod.id] {
                        Text(runtimeLabel(runtime))
                            .font(.caption)
                            .foregroundStyle(runtime == "Loaded" ? Color.green : Color.orange)
                            .help(state.modRuntimeDetails[mod.id] ?? "最近一次游戏原生加载结果：\(runtime)")
                    } else {
                        Text("未验证").font(.caption).foregroundStyle(.secondary)
                    }
                    if let author = mod.manifest?.author, !author.isEmpty {
                        Text("by \(author)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if !issuesForMod.isEmpty {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(issuesForMod.contains(where: { $0.severity == .error }) ? .red : .orange)
                            .help(issuesForMod.map(\.message).joined(separator: "；"))
                    }
                }

                if let desc = mod.manifest?.description, !desc.isEmpty {
                    Text(desc)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                if let detail = state.modRuntimeDetails[mod.id], state.modRuntimeStates[mod.id] != nil {
                    Text(detail).font(.caption).foregroundStyle(.orange).lineLimit(3)
                        .textSelection(.enabled)
                }

                HStack(spacing: 12) {
                    Text("ID: \(mod.id)")
                    Text("DLL: \(mod.dllFiles.count)")
                    Text("PCK: \(mod.pckFiles.count)")
                    if let minimum = mod.manifest?.minimumGameVersion {
                        Text("游戏 ≥ \(minimum)")
                    }
                    if mod.hasBundledPythonService == true {
                        Label("Python 服务", systemImage: "server.rack")
                            .help("此 Mod 包含本地 Python 服务，请依照作者说明准备依赖及模型。启动器不会执行导入脚本。")
                    }
                    if let deps = mod.manifest?.dependencies, !deps.isEmpty {
                        Text("依赖: \(deps.joined(separator: ", "))")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }

            Spacer()

            HStack(spacing: 4) {
                Button {
                    state.moveMod(id: mod.id, offset: -1)
                } label: {
                    Image(systemName: "arrow.up")
                }
                .buttonStyle(.borderless)
                .disabled(index == 0)
                .help("上移加载顺序")

                Button {
                    state.moveMod(id: mod.id, offset: 1)
                } label: {
                    Image(systemName: "arrow.down")
                }
                .buttonStyle(.borderless)
                .disabled(index >= total - 1)
                .help("下移加载顺序")

                Button {
                    state.revealInFinder(URL(fileURLWithPath: mod.folderPath))
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.borderless)
                .help("在 Finder 中打开 Mod 目录")

                Button(role: .destructive) {
                    state.deleteMod(mod)
                } label: {
                    Image(systemName: "trash")
                }
                .buttonStyle(.borderless)
                .help("删除该 Mod")
            }
        }
        .padding(.vertical, 4)
        .opacity(mod.isEnabled ? 1.0 : 0.55)
    }

    private func chooseModPanel() {
        let panel = NSOpenPanel()
        panel.title = "选择 Mod / 合集目录或 ZIP（可多选）"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowedContentTypes = [.zip, .folder]
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            state.prepareModImport(from: panel.urls)
        }
    }
}
