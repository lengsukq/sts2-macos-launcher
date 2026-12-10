import AppKit
import STS2LauncherCore
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Bindable var state: AppState
    @State private var steamSelectionError: LauncherError?

    var body: some View {
        Form {
            Section("桥接与渲染") {
                Picker("图形渲染驱动", selection: Binding(
                    get: { state.configuration.renderingDriver },
                    set: {
                        state.configuration.renderingDriver = $0
                        state.persistConfiguration()
                    }
                )) {
                    ForEach(RenderingDriver.allCases) { driver in
                        Text(driver.displayName).tag(driver)
                    }
                }

                Picker("Steam 认证方式", selection: Binding(
                    get: { state.configuration.steamAuthMode },
                    set: {
                        state.configuration.steamAuthMode = $0
                        state.persistConfiguration()
                    }
                )) {
                    ForEach(SteamAuthMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                if state.configuration.steamAuthMode.skipsSteamVerification {
                    Label(
                        "测试模式将跳过 Steam 登录与拥有权验证，游戏内 Steam 联机、成就与创意工坊不可用；仅用于本地测试桥接与 Mod 加载，请勿当作正式游玩模式。",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.orange)
                }

                if !state.configuration.steamAuthMode.skipsSteamVerification {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("启动器 Steam 账号 (SteamKit2)")
                        Spacer()
                        if state.bridgeRuntime?.hasSteamKitDeps != true {
                            Button("下载组件") {
                                state.downloadSteamAuthDeps()
                            }
                            .disabled(state.isDownloadingAuthDeps)
                        }
                        Button(state.configuration.steamAccount == nil ? "登录 Steam…" : "切换/重登…") {
                            state.openSteamLoginSheet()
                        }
                        if state.configuration.steamAccount != nil {
                            Button("重新校验") {
                                state.verifySteamAccountOwnership()
                            }
                            .disabled(state.isVerifyingSteamOwnership)
                            Button("退出登录") {
                                state.signOutSteamAccount()
                            }
                        }
                    }

                    steamKitStatusView
                }
                }

                if !state.configuration.steamAuthMode.skipsSteamVerification {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text("官方 macOS libsteam_api.dylib")
                        Spacer()
                        Button("选择文件…") {
                            chooseSteamApiDylibPanel()
                        }
                        if !(state.configuration.customSteamApiDylibPath ?? "").isEmpty {
                            Button("清除") {
                                state.configuration.customSteamApiDylibPath = nil
                                state.persistConfiguration()
                            }
                        }
                    }

                    TextField(
                        "",
                        text: Binding(
                            get: { state.configuration.customSteamApiDylibPath ?? "" },
                            set: {
                                let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                                state.configuration.customSteamApiDylibPath = trimmed.isEmpty ? nil : trimmed
                                state.persistConfiguration()
                            }
                        ),
                        prompt: Text("留空则自动查找 bridge-runtime/steam/libsteam_api.dylib")
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)

                    steamApiStatusView
                }
                }

                Toggle("启用游戏内性能与快捷悬浮窗（F9 显隐，Shift+F9 展开）", isOn: Binding(
                    get: { state.configuration.enableInGameOverlay },
                    set: {
                        state.configuration.enableInGameOverlay = $0
                        state.persistConfiguration()
                    }
                ))
            }

            Section("战斗性能") {
                Toggle("首次战斗资源与特效预热", isOn: Binding(
                    get: { state.configuration.enableBattleWarmup },
                    set: {
                        state.configuration.enableBattleWarmup = $0
                        state.persistConfiguration()
                    }
                ))
                Text("在启动后的稳定帧中分批预热常用战斗纹理和兼容的 2D 特效材质，下一次启动生效。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("启动及首次战斗卡顿诊断", isOn: Binding(
                    get: { state.configuration.enableFrameDiagnostics },
                    set: {
                        state.configuration.enableFrameDiagnostics = $0
                        state.persistConfiguration()
                    }
                ))
                Text("记录启动后前 5 分钟的帧时间尖峰、GC 与可用的渲染管线计数，下一次启动生效。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("启动与兼容选项") {
                Picker("Mod 部署目标", selection: Binding(
                    get: { state.configuration.modDeployTarget },
                    set: {
                        state.configuration.modDeployTarget = $0
                        state.persistConfiguration()
                    }
                )) {
                    ForEach(ModDeployTarget.allCases) { target in
                        Text(target.displayName).tag(target)
                    }
                }

                Toggle("自动写入 steam_appid.txt (\(GameConstants.steamAppID))", isOn: Binding(
                    get: { state.configuration.writeSteamAppIDFile },
                    set: {
                        state.configuration.writeSteamAppIDFile = $0
                        state.persistConfiguration()
                    }
                ))

                Toggle("开启 Godot 详细日志 (--verbose，仅排障时按需启用)", isOn: Binding(
                    get: { state.configuration.enableVerboseLogging },
                    set: {
                        state.configuration.enableVerboseLogging = $0
                        state.persistConfiguration()
                    }
                ))

                Toggle("开启快速局域网联机 (--fastmp)", isOn: Binding(
                    get: { state.configuration.enableFastMultiplayer },
                    set: {
                        state.configuration.enableFastMultiplayer = $0
                        state.persistConfiguration()
                    }
                ))

                Toggle("设置 DOTNET_EnableWriteXorExecute=0（仅遇 JIT 崩溃时启用）", isOn: Binding(
                    get: { state.configuration.disableDotNetWriteXorExecute },
                    set: {
                        state.configuration.disableDotNetWriteXorExecute = $0
                        state.persistConfiguration()
                    }
                ))

                TextField("自定义额外启动参数（空格分隔）", text: Binding(
                    get: { state.configuration.customArguments },
                    set: {
                        state.configuration.customArguments = $0
                        state.persistConfiguration()
                    }
                ))
            }

            Section("目录位置") {
                directoryRow(
                    title: "桥接运行时目录",
                    url: state.bridgeRuntimeRootURL
                )
                directoryRow(
                    title: "启动器数据目录",
                    url: state.paths.baseDirectory
                )
                directoryRow(
                    title: "游戏存档目录",
                    url: state.paths.gameUserDataDirectory
                )
            }
        }
        .formStyle(.grouped)
        .frame(width: 640, height: 640)
        .sheet(isPresented: $state.isShowingSteamLoginSheet) {
            SteamLoginSheet(state: state)
        }
        .alert(
            steamSelectionError?.title ?? "配置错误",
            isPresented: Binding(
                get: { steamSelectionError != nil },
                set: { if !$0 { steamSelectionError = nil } }
            ),
            presenting: steamSelectionError
        ) { _ in
            Button("知道了", role: .cancel) {
                steamSelectionError = nil
            }
        } message: { error in
            Text("\(error.detail)\n\n恢复建议：\(error.recoverySuggestionText)")
        }
    }

    @ViewBuilder
    private var steamKitStatusView: some View {
        let depsReady = state.bridgeRuntime?.hasSteamKitDeps == true
        if let account = state.configuration.steamAccount {
            if account.ownsApp && depsReady {
                Label(
                    "已授权 · \(account.displayName) (SteamID \(account.steamId)) · AppID \(GameConstants.steamAppID) 已拥有",
                    systemImage: "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(.green)
            } else if account.ownsApp && !depsReady {
                Label(
                    "已登录 \(account.displayName)，但缺少 auth-deps 中的 SteamKit2 运行组件（点击“下载组件”补齐）",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            } else {
                Label(
                    "已登录 \(account.accountName)，但未检测到 AppID \(GameConstants.steamAppID) 拥有权",
                    systemImage: "xmark.octagon.fill"
                )
                .font(.caption)
                .foregroundStyle(.red)
            }
        } else {
            Label(
                depsReady
                    ? "未登录；可使用 Steam App 扫码或账号密码验证 AppID \(GameConstants.steamAppID) 拥有权。"
                    : "未登录且尚未下载 SteamKit2 组件（点击“登录 Steam…”时将自动从 NuGet 获取）。",
                systemImage: "info.circle"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var steamApiStatusView: some View {
        let customPath = (state.configuration.customSteamApiDylibPath ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if !customPath.isEmpty {
            let inspection = BridgeRuntimeInspector.inspectSteamApiDylib(atPath: customPath)
            if !inspection.exists {
                Label("路径不存在，请检查文件位置", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if inspection.hasArm64 {
                Label(
                    "已就绪 · 检测到架构：\(inspection.architectures.joined(separator: " / "))",
                    systemImage: "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(.green)
            } else {
                let archText = inspection.architectures.isEmpty
                    ? "非 Mach-O 动态库"
                    : inspection.architectures.joined(separator: ", ")
                Label(
                    "缺少 arm64 架构（检测到：\(archText)），Apple Silicon 无法加载",
                    systemImage: "xmark.octagon.fill"
                )
                .font(.caption)
                .foregroundStyle(.red)
            }
        } else if let bundledSteamPath = state.bridgeRuntime?.steamApiDylibPath, !bundledSteamPath.isEmpty {
            let inspection = BridgeRuntimeInspector.inspectSteamApiDylib(atPath: bundledSteamPath)
            if inspection.hasArm64 {
                Label(
                    "已从 bridge-runtime/steam 自动检测到（\(inspection.architectures.joined(separator: " / "))）",
                    systemImage: "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(.green)
            } else {
                Label(
                    "bridge-runtime/steam/libsteam_api.dylib 缺少 arm64 架构",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
        } else {
            Label(
                "未配置；Steam 版游戏启动需提供含 arm64 架构的官方 macOS libsteam_api.dylib 并保持 Steam 运行。",
                systemImage: "info.circle"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func chooseSteamApiDylibPanel() {
        let panel = NSOpenPanel()
        panel.title = "选择官方 macOS libsteam_api.dylib"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true
        if let dylibType = UTType(filenameExtension: "dylib") {
            panel.allowedContentTypes = [dylibType]
        }
        if panel.runModal() == .OK, let url = panel.url {
            let inspection = BridgeRuntimeInspector.inspectSteamApiDylib(atPath: url.path)
            guard inspection.exists, inspection.hasArm64 else {
                let archText = inspection.architectures.isEmpty
                    ? "非有效 macOS Mach-O 动态库"
                    : inspection.architectures.joined(separator: ", ")
                steamSelectionError = LauncherError(
                    title: "所选 libsteam_api.dylib 不兼容 Apple Silicon",
                    detail: "文件 \(url.lastPathComponent) 未包含 arm64 架构（检测到：\(archText)）。",
                    recoverySuggestionText: "请选择官方 Steamworks SDK 或支持 Apple Silicon 的 macOS 游戏包内附带的 arm64 / 通用版 libsteam_api.dylib。"
                )
                return
            }
            state.configuration.customSteamApiDylibPath = inspection.path
            state.persistConfiguration()
        }
    }

    private func directoryRow(title: String, url: URL) -> some View {
        LabeledContent(title) {
            HStack {
                Text(url.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Button("打开") {
                    state.openDirectoryInFinder(url)
                }
            }
        }
    }
}
