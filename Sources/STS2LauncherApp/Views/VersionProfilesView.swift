import AppKit
import STS2LauncherCore
import SwiftUI

struct VersionProfilesView: View {
    @Bindable var state: AppState
    @State private var profileName = ""
    @State private var isolateData = true
    @State private var showCreate = false
    @State private var removeProfile: GameLaunchProfile?
    @State private var removePack: InstalledCompatibilityPack?
    @State private var packURL = ""
    @State private var showOnline = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            profilesSection
            compatibilitySection
        }
        .sheet(isPresented: $showCreate) {
            VStack(alignment: .leading, spacing: 14) {
                Text("新建启动配置").font(.title2.bold())
                Text(state.selectedPayload?.releaseVersion ?? "未知游戏版本").foregroundStyle(.secondary)
                TextField("配置名称", text: $profileName)
                Toggle("隔离存档、Mod、快照和运行日志", isOn: $isolateData)
                Text(isolateData ? "创建空白独立数据目录，不迁移现有存档或 Mod。" : "使用现有共享存档和 Mod；只隔离启动选项。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("取消") { showCreate = false }
                    Button("创建") {
                        state.createLaunchProfile(name: profileName, isolated: isolateData)
                        showCreate = false
                    }.keyboardShortcut(.defaultAction)
                        .disabled(profileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(24).frame(width: 430)
        }
        .confirmationDialog("移除启动配置？存档、Mod 和目录会保留。", isPresented: Binding(
            get: { removeProfile != nil }, set: { if !$0 { removeProfile = nil } }
        ), titleVisibility: .visible) {
            Button("移除配置", role: .destructive) {
                if let profile = removeProfile { state.removeLaunchProfile(id: profile.id) }
                removeProfile = nil
            }
        }
        .confirmationDialog("移除兼容包？正在被引用的兼容包不可删除。", isPresented: Binding(
            get: { removePack != nil }, set: { if !$0 { removePack = nil } }
        ), titleVisibility: .visible) {
            Button("移除兼容包", role: .destructive) {
                if let pack = removePack { state.removeCompatibilityPack(id: pack.id) }
                removePack = nil
            }
        }
        .sheet(isPresented: $showOnline) {
            VStack(alignment: .leading, spacing: 12) {
                Text("检查在线兼容包").font(.title2.bold())
                Text("输入可信发布方的 HTTPS 签名包地址。下载后先验签，确认后才安装，不会自动切换。")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("https://…/compat.json", text: $packURL)
                HStack {
                    Spacer()
                    Button("取消") { showOnline = false }
                    Button("检查") {
                        if let url = URL(string: packURL) { state.checkOnlineCompatibilityPack(url: url) }
                        showOnline = false
                    }.keyboardShortcut(.defaultAction)
                        .disabled(URL(string: packURL)?.scheme?.lowercased() != "https")
                }
            }.padding(24).frame(width: 480)
        }
    }

    private var profilesSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("启动配置").font(.headline)
                        Text("每个配置固定绑定一个游戏包指纹，可独立保存运行选项。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("新建配置…") {
                        profileName = state.selectedPayload?.releaseVersion ?? "新配置"
                        isolateData = true
                        showCreate = true
                    }.buttonStyle(.borderedProminent)
                        .disabled(!state.canChangeLaunchProfile || state.selectedPayload == nil)
                }
                Divider()
                HStack {
                    Image(systemName: state.configuration.selectedLaunchProfileID == nil ? "checkmark.circle.fill" : "circle")
                    VStack(alignment: .leading) {
                        Text("默认共享配置").fontWeight(.medium)
                        Text("沿用原有存档、Mod、日志和运行时").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if state.configuration.selectedLaunchProfileID != nil {
                        Button("切换") { state.switchLaunchProfile(to: nil) }.disabled(!state.canChangeLaunchProfile)
                    }
                }
                ForEach(state.configuration.launchProfiles) { profile in
                    let selected = state.configuration.selectedLaunchProfileID == profile.id
                    let payload = state.configuration.payloads.first(where: profile.matches)
                    HStack {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        VStack(alignment: .leading, spacing: 3) {
                            Text(profile.name).fontWeight(.medium)
                            Text("\(payload?.releaseVersion ?? "游戏包缺失") · \(String(profile.payloadSHA256.prefix(12))) · \(profile.isolated ? "独立数据" : "共享数据")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !selected {
                            Button("切换") { state.switchLaunchProfile(to: profile.id) }
                                .disabled(payload == nil || !state.canChangeLaunchProfile)
                        }
                        Button {
                            state.revealInFinder(state.profileDataURL(profile))
                        } label: { Image(systemName: "folder") }.buttonStyle(.borderless)
                        Button(role: .destructive) {
                            removeProfile = profile
                        } label: { Image(systemName: "trash") }.buttonStyle(.borderless)
                            .disabled(!state.canChangeLaunchProfile)
                    }.padding(.vertical, 4)
                }
                Text("当前数据目录：\(state.paths.gameUserDataDirectory.path)")
                    .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            }.padding(8)
        }
    }

    private var compatibilitySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("版本兼容包").font(.headline)
                        Text("按原始 DLL SHA-256 精确匹配；不自动安装或切换外部代码。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("导入签名包…") { choosePack() }
                    Button("在线检查…") { showOnline = true }
                        .disabled(state.trustedCompatibilityKeyFingerprint == nil)
                }.disabled(!state.canChangeLaunchProfile)
                Divider()
                let builtInMatches = state.selectedPayload.map(CompatibilityTarget.current.matches) ?? false
                HStack {
                    Image(systemName: state.configuration.selectedCompatibilityPackID == nil || state.configuration.selectedCompatibilityPackID == CompatibilityTarget.current.id ? "checkmark.circle.fill" : "circle")
                    VStack(alignment: .leading) {
                        Text("内置 / 通用 Bridge").fontWeight(.medium)
                        Text(builtInMatches ? "v0.113.1 · 精确指纹匹配" : "未匹配内置目标 · 仅尽力兼容，未经验证")
                            .font(.caption).foregroundStyle(builtInMatches ? Color.secondary : Color.orange)
                    }
                    Spacer()
                    if state.configuration.selectedCompatibilityPackID != nil {
                        Button("恢复内置") { state.selectCompatibilityPack(id: nil) }
                            .disabled(!state.canChangeLaunchProfile)
                    }
                }
                ForEach(state.compatibilityPacks) { pack in
                    let matches = state.selectedPayload.map(pack.manifest.target.matches) ?? false
                    HStack {
                        Image(systemName: state.configuration.selectedCompatibilityPackID == pack.id ? "checkmark.circle.fill" : "circle")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(pack.manifest.name) · r\(pack.manifest.revision)").fontWeight(.medium)
                            Text("\(pack.manifest.target.gameVersion) · \(matches ? "精确匹配" : "不匹配") · \(pack.id.prefix(12))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("使用") { state.selectCompatibilityPack(id: pack.id) }
                            .disabled(!matches || !state.canChangeLaunchProfile)
                        Button(role: .destructive) { removePack = pack } label: {
                            Image(systemName: "trash")
                        }.buttonStyle(.borderless).disabled(!state.canChangeLaunchProfile)
                    }.padding(.vertical, 4)
                }
                if let id = state.configuration.selectedCompatibilityPackID,
                   id != CompatibilityTarget.current.id,
                   !state.compatibilityPacks.contains(where: { $0.id == id }) {
                    Label("当前选中的兼容包缺失或验签失败，请恢复内置或重新导入。", systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("可信发布公钥").font(.caption.weight(.medium))
                        Text(state.trustedCompatibilityKeyFingerprint ?? "尚未配置可信发布方；外部包安装不可用")
                            .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    Button("导入公钥…") { chooseKey() }.disabled(!state.canChangeLaunchProfile)
                }
                if state.isCheckingCompatibilityPack {
                    ProgressView("下载并验证签名…").controlSize(.small)
                }
            }.padding(8)
        }
    }

    private func choosePack() {
        let panel = NSOpenPanel()
        panel.title = "选择已签名的 macOS 兼容包 JSON"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { state.importCompatibilityPack(url: url) }
    }

    private func chooseKey() {
        let panel = NSOpenPanel()
        panel.title = "选择可信发布方的 Ed25519 原始公钥（32 字节）"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { state.trustCompatibilityPublicKey(url: url) }
    }
}
