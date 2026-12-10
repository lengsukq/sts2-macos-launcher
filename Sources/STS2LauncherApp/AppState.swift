import AppKit
import Foundation
import Observation
import STS2LauncherCore

public enum SidebarSection: String, CaseIterable, Identifiable {
    case dashboard
    case payloads
    case mods
    case saves
    case logs

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .dashboard: return "概览与启动"
        case .payloads: return "版本管理与运行时"
        case .mods: return "Mod 管理"
        case .saves: return "存档与快照"
        case .logs: return "日志与诊断"
        }
    }

    public var systemImage: String {
        switch self {
        case .dashboard: return "play.rectangle.fill"
        case .payloads: return "shippingbox.fill"
        case .mods: return "puzzlepiece.extension.fill"
        case .saves: return "externaldrive.fill.badge.timemachine"
        case .logs: return "terminal.fill"
        }
    }
}

@MainActor
@Observable
public final class AppState {
    public var selectedSection: SidebarSection = .dashboard
    public var configuration: LaunchConfiguration = LaunchConfiguration()
    public var bridgeRuntime: BridgeRuntimeInfo?
    public var mods: [ModItem] = []
    public var modIssues: [ModValidationIssue] = []
    public var modRuntimeStates: [String: String] = [:]
    public var modRuntimeDetails: [String: String] = [:]
    public var modImportPreview: ModImportPreview?
    public var isPreparingModImport = false
    public var saveSlots: [SaveAccountSlot] = []
    public var saveSnapshots: [SaveSnapshot] = []
    public var logs: [LogEntry] = []
    public var diagnosticFindings: [DiagnosticFinding] = []
    public var lastStagingReport: StagingReport?
    public var lastLogFilePath: String?
    public var lastExitCode: Int32?

    public var isImporting: Bool = false
    public var isDownloadingExtensions: Bool = false
    public var extensionDownloadFraction: Double = 0
    public var extensionDownloadStatusText: String?
    public var isBuildingBridgeRuntime: Bool = false
    public var isStaging: Bool = false
    public var isGameRunning: Bool = false
    public var statusBanner: String?
    public var activeError: LauncherError?

    public var isShowingSteamLoginSheet: Bool = false
    public var isDownloadingAuthDeps: Bool = false
    public var authDepsDownloadFraction: Double = 0
    public var authDepsDownloadStatusText: String?
    public var isSteamAuthInProgress: Bool = false
    public var steamAuthStatusText: String?
    public var steamQrChallengeURL: URL?
    public var steamTwoFactorPrompt: SteamTwoFactorPrompt?
    public var steamMobileConfirmMessage: String?
    public var steamAuthErrorText: String?
    public var isVerifyingSteamOwnership: Bool = false
    public var compatibilityPacks: [InstalledCompatibilityPack] = []
    public var trustedCompatibilityKeyFingerprint: String?
    public var isCheckingCompatibilityPack = false

    private let sharedPaths: LauncherPaths
    public var paths: LauncherPaths { sharedPaths.scoped(to: configuration.activeLaunchProfile) }
    private let configStore: ConfigStore
    private let windowsInspector = WindowsPayloadInspector()
    private let bridgeInspector = BridgeRuntimeInspector()
    private let extensionDownloader = BridgeExtensionDownloader()
    private let steamAuthService = SteamAuthService()
    private let steamKeychain = SteamKeychainStore()
    private let stager = RuntimeStager()
    private var modRepository: ModRepository { ModRepository(paths: paths) }
    private var saveManager: SaveManager { SaveManager(paths: paths) }
    private let diagnostics = CrashDiagnostics()
    private let processRunner = GameProcessRunner()
    private var activeSteamAuthHandle: SteamAuthSessionHandle?
    private var activeSteamAuthTask: Task<Void, Never>?

    public init(paths: LauncherPaths = LauncherPaths()) {
        self.sharedPaths = paths
        self.configStore = ConfigStore(paths: paths)
        reloadAll()
    }

    public var selectedPayload: WindowsPayloadInfo? {
        configuration.selectedPayload
    }

    public var bridgeRuntimeRootURL: URL {
        if let customPath = normalizedCustomBridgePath {
            return URL(fileURLWithPath: customPath, isDirectory: true)
        }
        if let activeRoot = bridgeRuntime?.rootPath, !activeRoot.isEmpty {
            return URL(fileURLWithPath: activeRoot, isDirectory: true)
        }
        return paths.bridgeRuntimeDirectory
    }

    public var writableBridgeRuntimeRootURL: URL {
        if let customPath = normalizedCustomBridgePath {
            return URL(fileURLWithPath: customPath, isDirectory: true)
        }
        return paths.bridgeRuntimeDirectory
    }

    public var isUsingBundledBridgeRuntime: Bool {
        guard !hasCustomBridgeRuntimePath,
              let bundled = paths.bundledBridgeRuntimeDirectory?.standardizedFileURL.path,
              let activeRoot = bridgeRuntime?.rootPath else {
            return false
        }
        return URL(fileURLWithPath: activeRoot).standardizedFileURL.path == bundled
    }

    public var isMitCoreReady: Bool {
        guard let components = bridgeRuntime?.components, !components.isEmpty else {
            return false
        }
        let mitCorePrefixes = ["Godot ", ".NET ", "Native Bridges", "STS2MacBridge"]
        return mitCorePrefixes.allSatisfy { prefix in
            components.first(where: { $0.name.hasPrefix(prefix) })?.isReady == true
        }
    }

    public var needsUpstreamExtensionsOnly: Bool {
        isMitCoreReady && !(bridgeRuntime?.isLaunchReady ?? false)
    }

    public var canUpgradeFmodToFull: Bool {
        isMitCoreReady
            && (bridgeRuntime?.isLaunchReady == true)
            && (bridgeRuntime?.fmodMode.lowercased() != "full")
    }

    public var hasCustomBridgeRuntimePath: Bool {
        normalizedCustomBridgePath != nil
    }

    public var enabledModCount: Int {
        configuration.enableMods ? mods.filter(\.isEnabled).count : 0
    }

    public var blockingModErrors: [ModValidationIssue] {
        modIssues.filter { $0.severity == .error }
    }

    public var canLaunchGame: Bool {
        selectedPayload != nil
            && (bridgeRuntime?.isLaunchReady == true)
            && canChangeLaunchProfile
    }

    public var hasNativeSteamApiReady: Bool {
        let candidates = [configuration.customSteamApiDylibPath, bridgeRuntime?.steamApiDylibPath]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return candidates.contains { path in
            let inspection = BridgeRuntimeInspector.inspectSteamApiDylib(atPath: path)
            return inspection.exists && inspection.hasArm64
        }
    }

    public var isSteamKitAuthReady: Bool {
        guard let account = configuration.steamAccount,
              account.ownsApp,
              bridgeRuntime?.hasSteamKitDeps == true else {
            return false
        }
        return steamKeychain.load(accountName: account.accountName) != nil
    }

    public var isSteamReady: Bool {
        switch configuration.steamAuthMode {
        case .auto:
            return hasNativeSteamApiReady || isSteamKitAuthReady
        case .nativeSteamApi:
            return hasNativeSteamApiReady
        case .steamKit2:
            return isSteamKitAuthReady
        case .testSkipSteamVerification:
            // Test-only mode needs no Steam client, account, or SteamKit2 deps.
            return true
        }
    }

    private var steamAuthModeBeforeTestSkip: SteamAuthMode = .auto

    /// Dashboard shortcut for the test-only skip mode; turning it off restores
    /// the auth mode that was active before it was enabled (fallback `.auto`).
    public func setTestSkipSteamVerificationEnabled(_ enabled: Bool) {
        if enabled {
            guard !configuration.steamAuthMode.skipsSteamVerification else { return }
            steamAuthModeBeforeTestSkip = configuration.steamAuthMode
            configuration.steamAuthMode = .testSkipSteamVerification
            persistConfiguration()
            statusBanner = "已开启测试模式：跳过 Steam 验证（不连接 Steam、不验证账号，仅供本地测试），可直接点击“启动游戏”。"
        } else {
            guard configuration.steamAuthMode.skipsSteamVerification else { return }
            configuration.steamAuthMode = steamAuthModeBeforeTestSkip.skipsSteamVerification
                ? .auto
                : steamAuthModeBeforeTestSkip
            persistConfiguration()
            statusBanner = "已关闭测试模式，Steam 认证方式恢复为「\(configuration.steamAuthMode.displayName)」。"
        }
    }

    public func reloadAll() {
        guard canChangeLaunchProfile else { return }
        do {
            try paths.ensureDirectoriesExist()
            configuration = try configStore.load()
            reloadCompatibilityPacks()
            refreshBridgeRuntime()
            reloadMods()
            reloadSaves()
        } catch {
            mods = []
            modIssues = []
            modRuntimeStates = [:]
            modRuntimeDetails = [:]
            presentError(error)
        }
    }

    public func persistConfiguration() {
        do {
            configuration.captureActiveProfile()
            try configStore.save(configuration)
        } catch {
            presentError(error)
        }
    }

    public func refreshBridgeRuntime() {
        bridgeRuntime = bridgeInspector.inspect(
            paths: paths,
            customRootPath: normalizedCustomBridgePath
        )
    }

    public func reinspectBridgeRuntimeWithStatus() {
        refreshBridgeRuntime()
        guard let runtime = bridgeRuntime else { return }
        let readyCount = runtime.components.filter(\.isReady).count
        let totalCount = runtime.components.count
        statusBanner = runtime.isLaunchReady
            ? "桥接运行时检测通过：\(readyCount)/\(totalCount) 组件就绪（FMOD：\(BridgeDisplayFormatter.fmodModeLabel(runtime.fmodMode))）。"
            : "桥接运行时尚未完整就绪：\(readyCount)/\(totalCount) 组件就绪，请安装或重建缺失组件。"
    }

    public func setCustomBridgeRuntimeDirectory(url: URL) {
        configuration.bridgeRuntimeCustomPath = url.standardizedFileURL.path
        persistConfiguration()
        refreshBridgeRuntime()
        if bridgeRuntime?.isLaunchReady == true {
            statusBanner = "已关联自定义桥接运行时目录：\(url.lastPathComponent)"
        } else {
            statusBanner = "已切换桥接运行时目录至 \(url.lastPathComponent)，部分必需组件尚未就绪。"
        }
    }

    public func resetBridgeRuntimeDirectory() {
        configuration.bridgeRuntimeCustomPath = nil
        persistConfiguration()
        refreshBridgeRuntime()
        statusBanner = "已恢复默认桥接运行时目录。"
    }

    public func downloadUpstreamExtensions() {
        guard !isDownloadingExtensions && !isBuildingBridgeRuntime else { return }
        guard !isStaging && !isGameRunning else {
            statusBanner = "请先等待游戏合成或运行结束后再下载上游扩展。"
            return
        }

        let targetPaths = self.paths
        let customRoot = self.normalizedCustomBridgePath
        let downloader = self.extensionDownloader

        isDownloadingExtensions = true
        extensionDownloadFraction = 0.02
        extensionDownloadStatusText = "正在连接官方上游扩展源…"
        statusBanner = "正在从官方上游源自动下载 Spine 4.2 与 FMOD 2.03.06 扩展…"
        appendLog(LogEntry(
            source: .launcher,
            level: .info,
            message: "开始下载官方上游 GDExtension（Spine 4.2 + FMOD 2.03.06），目标目录：\(writableBridgeRuntimeRootURL.path)"
        ))

        Task {
            do {
                let summary = try await Task.detached(priority: .userInitiated) {
                    try await downloader.downloadAndInstall(
                        into: targetPaths,
                        customRootPath: customRoot
                    ) { progress in
                        Task { @MainActor in
                            self.extensionDownloadFraction = progress.fractionCompleted
                            self.extensionDownloadStatusText = progress.detail
                            self.statusBanner = "[\(progress.stage)] \(progress.detail)"
                        }
                    }
                }.value

                self.isDownloadingExtensions = false
                self.extensionDownloadFraction = 1.0
                self.extensionDownloadStatusText = nil
                self.refreshBridgeRuntime()

                let ready = self.bridgeRuntime?.isLaunchReady == true
                let message = ready
                    ? "Spine 4.2 与 FMOD 2.03.06 扩展安装完成，桥接运行时已全部就绪！"
                    : "扩展已下载至 \(summary.destinationRootPath)，请检查其余桥接组件状态。"
                self.statusBanner = message
                self.appendLog(LogEntry(
                    source: .launcher,
                    level: ready ? .info : .warning,
                    message: "\(message)（Spine: \(summary.spineFrameworkPath)，FMOD: \(summary.fmodDylibPaths.count) 个核心库）"
                ))
            } catch {
                self.isDownloadingExtensions = false
                self.extensionDownloadFraction = 0
                self.extensionDownloadStatusText = nil
                self.statusBanner = nil
                self.appendLog(LogEntry(
                    source: .launcher,
                    level: .error,
                    message: "下载官方上游扩展失败：\(error.localizedDescription)"
                ))
                self.presentError(error)
            }
        }
    }

    public func setupBridgeRuntime() {
        guard !isBuildingBridgeRuntime && !isDownloadingExtensions else { return }
        guard !isStaging && !isGameRunning else {
            statusBanner = "请先等待游戏合成或运行结束后再重建桥接运行时。"
            return
        }
        guard let scriptURL = findSetupBridgeScriptURL() else {
            activeError = LauncherError(
                title: "未找到开发者构建脚本",
                detail: "无法定位 scripts/setup-bridge-runtime.sh。",
                recoverySuggestionText: "普通用户无需此脚本，请直接点击“下载官方 Spine & FMOD 扩展”；开发者请在项目工作区根目录运行 ./scripts/setup-bridge-runtime.sh。"
            )
            return
        }

        let repoRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
        let targetRuntimeDir = writableBridgeRuntimeRootURL
        let windowsDataDir = selectedPayload?.dataDirectoryPath
        isBuildingBridgeRuntime = true
        statusBanner = "正在一键搭建/重建自建 macOS 桥接运行时…"
        appendLog(LogEntry(
            source: .launcher,
            level: .info,
            message: "开始执行桥接运行时构建脚本：\(scriptURL.path)（目标目录：\(targetRuntimeDir.path)）"
        ))

        let batcher = PendingLogBatcher { batch in
            self.appendLogBatch(batch)
            if let lastLine = batch.last(where: { !$0.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })?.message {
                let compact = lastLine.trimmingCharacters(in: .whitespacesAndNewlines)
                self.statusBanner = "桥接构建：\(String(compact.prefix(100)))"
            }
        }

        Task {
            do {
                let exitCode = try await Task.detached(priority: .userInitiated) {
                    try await BridgeSetupRunner.run(
                        scriptURL: scriptURL,
                        workingDirectory: repoRoot,
                        outputDirectory: targetRuntimeDir,
                        windowsDataDirectory: windowsDataDir
                    ) { source, line in
                        batcher.enqueue(LogEntry(
                            source: source,
                            level: CrashDiagnostics.inferLogLevel(from: line, source: source),
                            message: line
                        ))
                    }
                }.value

                let remaining = batcher.flushNow()
                if !remaining.isEmpty {
                    self.appendLogBatch(remaining)
                }

                self.isBuildingBridgeRuntime = false
                self.refreshBridgeRuntime()

                if exitCode == 0 {
                    let ready = self.bridgeRuntime?.isLaunchReady == true
                    let message = ready
                        ? "自建 macOS 桥接运行时构建完成，所有必需组件已就绪。"
                        : "构建脚本已退出（0），但部分组件仍未通过校验，请检查组件详情或日志。"
                    self.statusBanner = message
                    self.appendLog(LogEntry(
                        source: .launcher,
                        level: ready ? .info : .warning,
                        message: message
                    ))
                } else {
                    self.statusBanner = "桥接运行时构建失败（退出码 \(exitCode)），请查看“日志与诊断”。"
                    self.appendLog(LogEntry(
                        source: .launcher,
                        level: .error,
                        message: "桥接运行时构建脚本失败，退出码：\(exitCode)"
                    ))
                    self.selectedSection = .logs
                    self.presentError(LauncherError(
                        title: "桥接运行时构建失败",
                        detail: "scripts/setup-bridge-runtime.sh 退出码为 \(exitCode)。",
                        recoverySuggestionText: "已在“日志与诊断”记录完整构建输出，请排查网络或依赖问题后重试。"
                    ))
                }
            } catch {
                self.isBuildingBridgeRuntime = false
                self.statusBanner = nil
                self.appendLog(LogEntry(
                    source: .launcher,
                    level: .error,
                    message: "启动桥接构建脚本失败：\(error.localizedDescription)"
                ))
                self.presentError(error)
            }
        }
    }

    public func importWindowsPayload(from url: URL, copyIntoStore: Bool) {
        guard canChangeLaunchProfile else { return }
        isImporting = true
        statusBanner = "正在检验并导入 \(url.lastPathComponent)…"
        let paths = self.paths
        let inspector = self.windowsInspector

        Task.detached(priority: .userInitiated) {
            do {
                let info = try inspector.importSource(
                    at: url,
                    into: paths,
                    copyDirectoryIntoStore: copyIntoStore
                )
                await MainActor.run {
                    self.isImporting = false
                    self.upsertPayload(info)
                    self.statusBanner = "已导入 Windows 游戏包：\(info.displayName) (\(info.shortHash))"
                }
            } catch {
                await MainActor.run {
                    self.isImporting = false
                    self.statusBanner = nil
                    self.presentError(error)
                }
            }
        }
    }

    public func selectPayload(id: String) {
        guard canChangeLaunchProfile else { return }
        if configuration.selectedLaunchProfileID != nil {
            switchLaunchProfile(to: nil)
            guard configuration.selectedLaunchProfileID == nil else { return }
        }
        configuration.selectedPayloadID = id
        configuration.selectedCompatibilityPackID = nil
        persistConfiguration()
    }

    public func removePayload(_ payload: WindowsPayloadInfo) {
        guard canChangeLaunchProfile else { return }
        guard !configuration.launchProfiles.contains(where: { $0.payloadID == payload.id }) else {
            statusBanner = "该游戏包仍被启动配置引用，请先移除相关配置。"
            return
        }
        configuration.payloads.removeAll(where: { $0.id == payload.id })
        if configuration.selectedPayloadID == payload.id {
            configuration.selectedPayloadID = configuration.payloads.first?.id
            configuration.selectedCompatibilityPackID = nil
        }
        if configuration.sharedPayloadID == payload.id {
            configuration.sharedPayloadID = nil
            configuration.sharedProfileOptions?.selectedCompatibilityPackID = nil
        }
        persistConfiguration()
        statusBanner = "已从列表移除 \(payload.displayName)（未删除你外部原目录文件）。"
    }

    public func reloadMods() {
        do {
            mods = try modRepository.loadMods()
            modIssues = modRepository.validate(mods: mods, gameVersion: selectedPayload?.releaseVersion)
            let ids = Set(mods.map(\.id))
            modRuntimeStates = modRuntimeStates.filter { ids.contains($0.key) }
            modRuntimeDetails = modRuntimeDetails.filter { ids.contains($0.key) }
        } catch {
            presentError(error)
        }
    }

    public func prepareModImport(from urls: [URL]) {
        guard canChangeLaunchProfile else { return }
        isPreparingModImport = true
        let repository = modRepository
        let gameVersion = selectedPayload?.releaseVersion
        Task {
            defer { isPreparingModImport = false }
            do {
                let preview = try await Task.detached(priority: .userInitiated) {
                    try repository.prepareImport(from: urls, gameVersion: gameVersion)
                }.value
                modImportPreview = preview
            } catch { presentError(error) }
        }
    }

    public func modImportIssues(_ preview: ModImportPreview, selected: Set<UUID>) -> [ModValidationIssue] {
        let ids = Set(preview.candidates.filter { selected.contains($0.id) }.map { $0.mod.id.lowercased() })
        return modRepository.validate(mods: preview.projectedMods(selected: selected), gameVersion: selectedPayload?.releaseVersion)
            .filter { ids.contains($0.modID.lowercased()) }
    }

    public func confirmModImport(selected: Set<UUID>) {
        guard let preview = modImportPreview, !isGameRunning && !isStaging else { return }
        do {
            _ = try modRepository.commitImport(preview, selected: selected)
            for row in preview.candidates where selected.contains(row.id) {
                modRuntimeStates.removeValue(forKey: row.mod.id)
                modRuntimeDetails.removeValue(forKey: row.mod.id)
            }
            modImportPreview = nil
            reloadMods()
            statusBanner = "已导入 \(selected.count) 个 Mod，已按依赖关系排序。"
        } catch {
            modRepository.discardImport(preview)
            modImportPreview = nil
            reloadMods()
            presentError(error)
        }
    }

    public func cancelModImport() {
        guard let preview = modImportPreview else { return }
        modRepository.discardImport(preview)
        modImportPreview = nil
    }

    public func setModEnabled(_ modID: String, enabled: Bool) {
        setModsEnabled(ids: [modID], enabled: enabled)
    }

    public func setModsEnabled(ids: Set<String>, enabled: Bool) {
        guard canChangeLaunchProfile else { return }
        do {
            mods = try modRepository.setEnabled(ids: ids, enabled: enabled)
            modIssues = modRepository.validate(mods: mods, gameVersion: selectedPayload?.releaseVersion)
            modRuntimeStates = [:]
            modRuntimeDetails = [:]
            statusBanner = "已\(enabled ? "启用" : "关闭") \(ids.count) 个 Mod，下次启动生效。"
        } catch {
            reloadMods()
            presentError(error)
        }
    }

    public func setGlobalModsEnabled(_ enabled: Bool) {
        guard canChangeLaunchProfile else { return }
        configuration.enableMods = enabled
        persistConfiguration()
        modRuntimeStates = [:]
        modRuntimeDetails = [:]
        statusBanner = enabled ? "已打开 Mod 总开关，下次启动生效。" : "已关闭全部 Mod 加载，保留各 Mod 的独立开关。"
    }

    public func autoSortMods() {
        guard canChangeLaunchProfile else { return }
        do {
            let sorted = ModRepository.dependencyOrdered(try modRepository.loadMods())
            try modRepository.saveState(for: sorted)
            mods = sorted
            modIssues = modRepository.validate(mods: mods, gameVersion: selectedPayload?.releaseVersion)
            statusBanner = "已按依赖关系调整加载顺序，下次启动生效。"
        } catch { presentError(error) }
    }

    public func moveMod(id: String, offset: Int) {
        guard canChangeLaunchProfile else { return }
        guard let currentIndex = mods.firstIndex(where: { $0.id == id }) else { return }
        let targetIndex = currentIndex + offset
        guard mods.indices.contains(targetIndex) else { return }
        let item = mods.remove(at: currentIndex)
        mods.insert(item, at: targetIndex)
        for index in mods.indices {
            mods[index].loadOrder = index
        }
        saveModOrderAndRevalidate()
    }

    public func deleteMod(_ mod: ModItem) {
        guard canChangeLaunchProfile else { return }
        do {
            try modRepository.deleteMod(mod)
            reloadMods()
            statusBanner = "已删除 Mod：\(mod.displayName)"
        } catch {
            presentError(error)
        }
    }

    public func reloadSaves() {
        saveSlots = saveManager.discoverAccountSlots()
        saveSnapshots = saveManager.listSnapshots()
    }

    public func createSaveSnapshot(slot: SaveAccountSlot, bucket: SaveBucket, note: String) {
        guard !isGameRunning && !isStaging else { return }
        do {
            let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
            let snap = try saveManager.createSnapshot(
                for: slot,
                bucket: bucket,
                note: trimmed.isEmpty ? "手动备份" : trimmed
            )
            reloadSaves()
            statusBanner = "已创建快照 \(snap.id)（共 \(snap.fileCount) 个文件）。"
        } catch {
            presentError(error)
        }
    }

    public func transferSaves(slot: SaveAccountSlot, from source: SaveBucket, to target: SaveBucket) {
        guard !isGameRunning && !isStaging else { return }
        do {
            let backup = try saveManager.transfer(slot: slot, from: source, to: target)
            reloadSaves()
            statusBanner = "已完成 \(source.displayName) → \(target.displayName) 转移（目标原存档已备份为 \(backup.id)）。"
        } catch {
            presentError(error)
        }
    }

    public func restoreSnapshot(_ snapshot: SaveSnapshot) {
        guard !isGameRunning && !isStaging else { return }
        guard let slot = saveSlots.first(where: { $0.id == snapshot.accountSlotID }) else {
            activeError = LauncherError(
                title: "未找到对应账号槽位",
                detail: "账号槽位 \(snapshot.accountSlotID) 当前不存在。",
                recoverySuggestionText: "请先确认该账号目录是否存在于 ~/Library/Application Support/SlayTheSpire2/ 下。"
            )
            return
        }
        do {
            let backup = try saveManager.restoreSnapshot(snapshot, to: slot)
            reloadSaves()
            statusBanner = "已恢复快照 \(snapshot.id)（恢复前当前存档已备份为 \(backup.id)）。"
        } catch {
            presentError(error)
        }
    }

    public func deleteSnapshot(_ snapshot: SaveSnapshot) {
        guard !isGameRunning && !isStaging else {
            statusBanner = "请先退出游戏再删除快照。"
            return
        }
        do {
            try saveManager.deleteSnapshot(snapshot)
            reloadSaves()
            statusBanner = "已删除快照 \(snapshot.id)，当前游戏存档未改变。"
        } catch {
            reloadSaves()
            presentError(error)
        }
    }

    public func launchGame() {
        launchGame(unlock: nil)
    }

    public func unlockSave(account: SaveAccountSlot, bucket: SaveBucket, profile: Int, items: Set<SaveUnlockItem>) {
        guard canLaunchGame, let payload = selectedPayload else { return }
        guard configuration.selectedCompatibilityPackID == nil || configuration.selectedCompatibilityPackID == CompatibilityTarget.current.id else {
            statusBanner = "存档解锁工具需要内置 Bridge，请先恢复内置兼容包。"
            return
        }
        // A separate externally launched game could still hold the target save.
        guard !hasExternalGameProcess else {
            statusBanner = "请先退出所有正在运行的 STS2 游戏。"
            return
        }
        do {
            let operation = try SaveUnlockOperation.prepare(paths: paths, account: account, bucket: bucket,
                profile: profile, items: items, payload: payload)
            reloadSaves()
            launchGame(unlock: operation)
        } catch { presentError(error) }
    }

    private var hasExternalGameProcess: Bool {
        NSWorkspace.shared.runningApplications.contains(where: {
            $0.bundleIdentifier == GameConstants.stagedBundleIdentifier ||
            $0.executableURL?.lastPathComponent == GameConstants.stagedExecutableName
        })
    }

    private func launchGame(unlock: SaveUnlockOperation?) {
        var handedOffUnlock = false
        defer { if !handedOffUnlock { unlock?.cleanup() } }
        guard canChangeLaunchProfile else { return }
        guard !isBuildingBridgeRuntime && !isDownloadingExtensions else {
            statusBanner = isDownloadingExtensions
                ? "正在下载官方 Spine & FMOD 扩展，请等待完成后再启动游戏。"
                : "正在构建自建桥接运行时，请等待构建完成后再启动游戏。"
            return
        }
        guard let payload = selectedPayload else {
            activeError = LauncherError(
                title: "尚未选择 Windows 游戏包",
                detail: "请先导入一个有效的 Windows 版《杀戮尖塔2》目录或 .zip 压缩包。",
                recoverySuggestionText: "在概览页拖入或切换到“游戏包与运行时”页面完成导入。"
            )
            return
        }
        guard let runtime = bridgeRuntime, runtime.isLaunchReady else {
            let suggestion = needsUpstreamExtensionsOnly
                ? "内置 MIT 核心已就绪，请点击“一键下载官方 Spine & FMOD 扩展”完成补齐（无需安装任何开发工具）。"
                : "请切换到“游戏包与运行时”页面下载扩展或重建缺失组件。"
            activeError = LauncherError(
                title: "自建 macOS 桥接运行时尚未就绪",
                detail: "需要就绪 Godot 4.5.1 Mono、.NET 9 osx-arm64、Spine 4.2、FMOD 2.03.06、Native Bridges 与 STS2MacBridge。",
                recoverySuggestionText: suggestion
            )
            return
        }

        if configuration.selectedCompatibilityPackID == nil && !CompatibilityTarget.current.matches(payload) {
            let alert = NSAlert()
            alert.messageText = "没有精确匹配的兼容目标"
            alert.informativeText = "这个游戏版本或 DLL 指纹尚未验证。建议使用匹配的兼容包；继续只会使用通用 Bridge，可能无法启动。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "尝试启动")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }

        isStaging = true
        logs = []
        modRuntimeStates = [:]
        modRuntimeDetails = [:]
        diagnosticFindings = []
        lastExitCode = nil
        statusBanner = "正在合成自建桥接运行沙盒…"

        let currentMods = mods
        let currentConfig = configuration
        let currentPaths = paths
        let stager = self.stager
        let runner = self.processRunner
        let diagnostics = self.diagnostics
        handedOffUnlock = true

        Task {
            defer { unlock?.cleanup() }
            do {
                let report = try await Task.detached(priority: .userInitiated) {
                    try stager.stage(
                        windowsPayload: payload,
                        bridgeRuntime: runtime,
                        enabledMods: currentMods,
                        configuration: currentConfig,
                        paths: currentPaths
                    )
                }.value

                self.lastStagingReport = report
                self.isStaging = false
                self.isGameRunning = true
                self.statusBanner = "合成完成，游戏运行中…"
                if unlock != nil {
                    self.statusBanner = "正在生成解锁候选存档，请在主菜单正常退出游戏后应用结果。"
                }
                let steamLabel: String
                if report.steamVerificationSkipped {
                    steamLabel = "测试模式：已跳过 Steam 验证"
                } else if report.steamApiLinked {
                    steamLabel = "Steamworks 已链接"
                } else if report.steamKitAuthEnabled {
                    steamLabel = "SteamKit2 实时验证"
                } else {
                    steamLabel = "Steam 未配置"
                }
                let bridgeLabel = report.bridgeDllInjected ? "STS2MacBridge 已注入" : "STS2MacBridge 未注入"
                let fmodLabel = BridgeDisplayFormatter.fmodModeLabel(report.fmodMode)
                self.appendLog(LogEntry(
                    source: .launcher,
                    level: .info,
                    message: "桥接沙盒合成完成：覆写 \(report.copiedManagedDlls.joined(separator: ", "))，\(bridgeLabel)，\(steamLabel)，FMOD \(fmodLabel)，部署 \(report.deployedModIDs.count) 个 Mod。"
                ))
                if report.steamVerificationSkipped {
                    self.appendLog(LogEntry(
                        source: .launcher,
                        level: .warning,
                        message: "测试模式：本次启动未连接 Steam、未验证账号拥有权，Steam 联机/成就/创意工坊等功能不可用；此模式仅供本地测试桥接与 Mod 加载。"
                    ))
                }

                let batcher = PendingLogBatcher { batch in
                    self.appendLogBatch(batch)
                    if unlock != nil && batch.contains(where: { $0.message.contains("[STS2MacBridge][Unlock] candidate ready") }) {
                        self.statusBanner = "解锁结果已生成。请不要开始或继续冒险，正常退出游戏后自动应用。"
                    }
                }

                let session = try await runner.launch(
                    stagedReport: report,
                    configuration: currentConfig,
                    paths: currentPaths,
                    unlockRequestPath: unlock?.requestURL.path,
                    onLogBatch: { batch in
                        batcher.enqueue(contentsOf: batch)
                    }
                )

                let remaining = batcher.flushNow()
                if !remaining.isEmpty {
                    self.appendLogBatch(remaining)
                }

                self.isGameRunning = false
                self.lastExitCode = session.exitCode
                self.lastLogFilePath = session.logFilePath
                self.diagnosticFindings = diagnostics.analyze(exitCode: session.exitCode, entries: self.logs)
                self.statusBanner = session.exitCode == 0
                    ? "游戏已正常退出。"
                    : "游戏异常退出（退出码 \(session.exitCode)），请查看“日志与诊断”。"
                if let unlock {
                    if session.exitCode == 0 {
                        guard !self.hasExternalGameProcess else {
                            self.statusBanner = "检测到其他 STS2 游戏进程，未应用解锁结果；原备份已保留。"
                            return
                        }
                        try unlock.complete(paths: currentPaths)
                        self.reloadSaves()
                        self.selectedSection = .saves
                        self.statusBanner = "存档解锁已应用。安全快照：\(unlock.snapshot.id)"
                    } else {
                        self.statusBanner = "游戏异常退出，未应用解锁结果；原备份已保留。"
                    }
                }
                if session.exitCode != 0 {
                    self.selectedSection = .logs
                }
            } catch {
                self.isStaging = false
                self.isGameRunning = false
                self.statusBanner = nil
                self.presentError(error)
            }
        }
    }

    public func stopGame() {
        processRunner.terminate()
        statusBanner = "已发送终止信号给游戏进程…"
    }

    public func clearLogs() {
        logs.removeAll()
        diagnosticFindings.removeAll()
        lastExitCode = nil
    }

    public func openSteamLoginSheet() {
        steamAuthErrorText = nil
        isShowingSteamLoginSheet = true
    }

    @discardableResult
    public func ensureSteamAuthDepsReady() async -> Bool {
        refreshBridgeRuntime()
        if bridgeRuntime?.hasSteamKitDeps == true {
            return true
        }
        guard !isDownloadingAuthDeps else { return false }

        let targetPaths = self.paths
        let customRoot = self.normalizedCustomBridgePath
        let downloader = self.extensionDownloader

        isDownloadingAuthDeps = true
        authDepsDownloadFraction = 0.05
        authDepsDownloadStatusText = "正在从 NuGet 获取 SteamKit2 认证组件…"

        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try await downloader.downloadAndInstallAuthDependencies(
                    into: targetPaths,
                    customRootPath: customRoot
                ) { progress in
                    Task { @MainActor in
                        self.authDepsDownloadFraction = progress.fractionCompleted
                        self.authDepsDownloadStatusText = progress.detail
                    }
                }
            }.value
            isDownloadingAuthDeps = false
            authDepsDownloadFraction = 1.0
            authDepsDownloadStatusText = nil
            refreshBridgeRuntime()
            return bridgeRuntime?.hasSteamKitDeps == true
        } catch {
            isDownloadingAuthDeps = false
            authDepsDownloadFraction = 0
            authDepsDownloadStatusText = nil
            steamAuthErrorText = error.localizedDescription
            presentError(error)
            return false
        }
    }

    public func downloadSteamAuthDeps() {
        Task {
            let ok = await ensureSteamAuthDepsReady()
            if ok {
                statusBanner = "SteamKit2 认证组件已安装就绪。"
            }
        }
    }

    public func startSteamQrLogin() {
        cancelSteamLogin()
        resetSteamLoginFlowUI()

        activeSteamAuthTask = Task {
            let ready = await ensureSteamAuthDepsReady()
            guard ready, let runtime = self.bridgeRuntime else {
                self.isSteamAuthInProgress = false
                return
            }

            let handle = SteamAuthSessionHandle()
            self.activeSteamAuthHandle = handle
            self.isSteamAuthInProgress = true
            self.steamAuthStatusText = "正在连接 Steam 服务器请求二维码…"

            let stream = self.steamAuthService.startQRLogin(bridgeRuntime: runtime, handle: handle)
            await self.consumeSteamAuthStream(stream)
        }
    }

    public func startSteamCredentialsLogin(username: String, password: String) {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty, !password.isEmpty else {
            steamAuthErrorText = "请输入 Steam 用户名和密码。"
            return
        }

        cancelSteamLogin()
        resetSteamLoginFlowUI()

        let existingGuardData = steamKeychain.load(accountName: trimmedUser)?.guardData

        activeSteamAuthTask = Task {
            let ready = await ensureSteamAuthDepsReady()
            guard ready, let runtime = self.bridgeRuntime else {
                self.isSteamAuthInProgress = false
                return
            }

            let handle = SteamAuthSessionHandle()
            self.activeSteamAuthHandle = handle
            self.isSteamAuthInProgress = true
            self.steamAuthStatusText = "正在连接 Steam 验证账号…"

            let stream = self.steamAuthService.startCredentialsLogin(
                username: trimmedUser,
                password: password,
                guardData: existingGuardData,
                bridgeRuntime: runtime,
                handle: handle
            )
            await self.consumeSteamAuthStream(stream)
        }
    }

    public func submitSteamTwoFactorCode(_ code: String) {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        steamTwoFactorPrompt = nil
        steamAuthStatusText = "正在提交验证码到 Steam…"
        activeSteamAuthHandle?.submitTwoFactorCode(trimmed)
    }

    public func cancelSteamLogin() {
        activeSteamAuthHandle?.cancel()
        activeSteamAuthHandle = nil
        activeSteamAuthTask?.cancel()
        activeSteamAuthTask = nil
        isSteamAuthInProgress = false
    }

    public func verifySteamAccountOwnership() {
        guard !isVerifyingSteamOwnership,
              let account = configuration.steamAccount,
              let secrets = steamKeychain.load(accountName: account.accountName) else {
            openSteamLoginSheet()
            return
        }

        isVerifyingSteamOwnership = true
        statusBanner = "正在向 Steam 校验 \(account.displayName) 的《杀戮尖塔2》拥有权…"
        let service = self.steamAuthService

        Task {
            do {
                let ready = await ensureSteamAuthDepsReady()
                guard ready, let runtime = self.bridgeRuntime else {
                    self.isVerifyingSteamOwnership = false
                    self.statusBanner = nil
                    return
                }
                let updated = try await Task.detached(priority: .userInitiated) {
                    try await service.verifyOwnership(credentials: secrets, bridgeRuntime: runtime)
                }.value

                self.configuration.steamAccount = updated
                self.persistConfiguration()
                self.isVerifyingSteamOwnership = false
                self.statusBanner = updated.ownsApp
                    ? "已通过 Steam 校验：\(updated.displayName) 拥有《杀戮尖塔2》(AppID \(GameConstants.steamAppID))。"
                    : "Steam 账号 \(updated.displayName) 未检测到 AppID \(GameConstants.steamAppID) 拥有权。"
            } catch {
                self.isVerifyingSteamOwnership = false
                self.statusBanner = nil
                self.presentError(error)
            }
        }
    }

    public func signOutSteamAccount() {
        if let account = configuration.steamAccount {
            steamKeychain.delete(accountName: account.accountName)
        }
        configuration.steamAccount = nil
        persistConfiguration()
        statusBanner = "已退出 Steam 账号并清除钥匙串中的凭据。"
    }

    private func resetSteamLoginFlowUI() {
        steamAuthErrorText = nil
        steamQrChallengeURL = nil
        steamTwoFactorPrompt = nil
        steamMobileConfirmMessage = nil
        steamAuthStatusText = nil
    }

    private func consumeSteamAuthStream(_ stream: AsyncThrowingStream<SteamAuthEvent, Error>) async {
        do {
            for try await event in stream {
                switch event {
                case let .status(_, message):
                    self.steamAuthStatusText = message
                case let .qrChallenge(url):
                    self.steamQrChallengeURL = url
                case let .twoFactorRequired(prompt):
                    self.steamTwoFactorPrompt = prompt
                    self.steamAuthStatusText = prompt.kind == .email
                        ? "请输入发送到 Steam 绑定邮箱的验证码。"
                        : "请输入 Steam 手机令牌动态验证码。"
                case let .mobileConfirmationRequired(message):
                    self.steamTwoFactorPrompt = nil
                    self.steamMobileConfirmMessage = message
                    self.steamAuthStatusText = message
                case let .completed(session, secrets):
                    try self.steamKeychain.save(secrets)
                    self.configuration.steamAccount = session
                    self.persistConfiguration()
                    self.isSteamAuthInProgress = false
                    self.activeSteamAuthHandle = nil
                    self.activeSteamAuthTask = nil
                    self.steamQrChallengeURL = nil
                    self.steamTwoFactorPrompt = nil
                    self.steamMobileConfirmMessage = nil

                    if session.ownsApp {
                        self.statusBanner = "Steam 登录与正版验证成功：\(session.displayName)（AppID \(GameConstants.steamAppID) 已授权）"
                        self.isShowingSteamLoginSheet = false
                    } else {
                        self.steamAuthErrorText = "已登录 Steam 账号 \(session.accountName)，但未检测到《杀戮尖塔2》(AppID \(GameConstants.steamAppID)) 的购买或家庭共享授权。"
                    }
                }
            }
            self.isSteamAuthInProgress = false
            self.activeSteamAuthHandle = nil
            self.activeSteamAuthTask = nil
        } catch is CancellationError {
            self.isSteamAuthInProgress = false
            self.activeSteamAuthHandle = nil
            self.activeSteamAuthTask = nil
        } catch {
            self.isSteamAuthInProgress = false
            self.activeSteamAuthHandle = nil
            self.activeSteamAuthTask = nil
            self.steamAuthErrorText = error.localizedDescription
        }
    }

    public func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    public func openDirectoryInFinder(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    private var normalizedCustomBridgePath: String? {
        let trimmed = configuration.bridgeRuntimeCustomPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    private func findSetupBridgeScriptURL() -> URL? {
        let fm = FileManager.default
        let scriptRelativePath = "scripts/setup-bridge-runtime.sh"
        var searchRoots: [URL] = []

        if let resourceURL = Bundle.main.resourceURL {
            searchRoots.append(resourceURL)
        }
        searchRoots.append(contentsOf: ancestorDirectories(
            startingAt: URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true),
            maxLevels: 5
        ))
        searchRoots.append(contentsOf: ancestorDirectories(
            startingAt: Bundle.main.bundleURL,
            maxLevels: 6
        ))
        if let executableDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            searchRoots.append(contentsOf: ancestorDirectories(startingAt: executableDir, maxLevels: 6))
        }
        searchRoots.append(contentsOf: ancestorDirectories(
            startingAt: URL(fileURLWithPath: #filePath).deletingLastPathComponent(),
            maxLevels: 5
        ))

        for root in searchRoots {
            let candidate = root.appendingPathComponent(scriptRelativePath)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    private func ancestorDirectories(startingAt url: URL, maxLevels: Int) -> [URL] {
        var result: [URL] = []
        var current = url.standardizedFileURL
        for _ in 0...maxLevels {
            result.append(current)
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path {
                break
            }
            current = parent
        }
        return result
    }

    private func upsertPayload(_ info: WindowsPayloadInfo) {
        if let idx = configuration.payloads.firstIndex(where: { $0.id == info.id }) {
            configuration.payloads[idx] = info
        } else {
            configuration.payloads.insert(info, at: 0)
        }
        if configuration.selectedLaunchProfileID == nil {
            configuration.selectedPayloadID = info.id
            configuration.selectedCompatibilityPackID = nil
        }
        persistConfiguration()
    }

    public var canChangeLaunchProfile: Bool {
        !isGameRunning && !isStaging && !isImporting && !isDownloadingExtensions
            && !isBuildingBridgeRuntime && !isSteamAuthInProgress
            && !isDownloadingAuthDeps && !isVerifyingSteamOwnership && !isCheckingCompatibilityPack
            && !isPreparingModImport && modImportPreview == nil
    }

    public func profileDataURL(_ profile: GameLaunchProfile) -> URL {
        sharedPaths.scoped(to: profile).gameUserDataDirectory
    }

    private var compatibilityRepository: CompatibilityPackRepository {
        CompatibilityPackRepository(paths: sharedPaths)
    }

    public func reloadCompatibilityPacks() {
        compatibilityPacks = compatibilityRepository.list()
        trustedCompatibilityKeyFingerprint = compatibilityRepository.trustedKeyFingerprint
    }

    public func trustCompatibilityPublicKey(url: URL) {
        guard canChangeLaunchProfile else { return }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, values.fileSize == 32 else {
                throw LauncherError(title: "无效公钥", detail: "需要 Ed25519 原始公钥（32 字节）。", recoverySuggestionText: "向可信发布方获取公钥并独立核验指纹。")
            }
            let bytes = try Data(contentsOf: url)
            let fingerprint = CompatibilityPackRepository.digest(bytes)
            let alert = NSAlert()
            alert.messageText = "信任此兼容包发布公钥？"
            alert.informativeText = "兼容包包含可执行 Bridge 代码。请独立核实发布方和公钥指纹；替换公钥会使旧密钥签名的包无法使用。\nSHA-256: \(fingerprint)"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "信任公钥")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            try compatibilityRepository.trustPublicKey(bytes)
            reloadCompatibilityPacks()
        } catch { presentError(error) }
    }

    public func importCompatibilityPack(url: URL) {
        guard canChangeLaunchProfile else { return }
        do { try confirmCompatibilityPackInstall(CompatibilityPackRepository.readPackage(at: url)) }
        catch { presentError(error) }
    }

    public func checkOnlineCompatibilityPack(url: URL) {
        guard canChangeLaunchProfile else { return }
        isCheckingCompatibilityPack = true
        let repository = compatibilityRepository
        Task {
            defer { isCheckingCompatibilityPack = false }
            do {
                let bytes = try await repository.fetch(from: url)
                try confirmCompatibilityPackInstall(bytes)
            } catch { presentError(error) }
        }
    }

    private func confirmCompatibilityPackInstall(_ bytes: Data) throws {
        let verified = try compatibilityRepository.verify(bytes)
        let alert = NSAlert()
        alert.messageText = "安装已验证签名的兼容包？"
        alert.informativeText = "\(verified.manifest.name) · r\(verified.manifest.revision)\n游戏版本：\(verified.manifest.target.gameVersion)\nDLL SHA-256: \(verified.manifest.target.originalDllSHA256)\n安装不会自动启用该包。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "安装")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        _ = try compatibilityRepository.install(bytes)
        reloadCompatibilityPacks()
        statusBanner = "兼容包已安装，请手动选择使用。"
    }

    public func selectCompatibilityPack(id: String?) {
        guard canChangeLaunchProfile else { return }
        do {
            if let id {
                guard let payload = selectedPayload else { return }
                _ = try compatibilityRepository.matchingPack(id: id, payload: payload)
            }
            var next = configuration
            next.selectedCompatibilityPackID = id
            next.captureActiveProfile()
            try configStore.save(next)
            configuration = next
            statusBanner = id == nil ? "已恢复内置 Bridge" : "已选择签名兼容包，下次启动生效。"
        } catch { presentError(error) }
    }

    public func removeCompatibilityPack(id: String) {
        guard canChangeLaunchProfile else { return }
        guard configuration.selectedCompatibilityPackID != id,
              configuration.sharedProfileOptions?.selectedCompatibilityPackID != id,
              !configuration.launchProfiles.contains(where: { $0.options.selectedCompatibilityPackID == id }) else {
            statusBanner = "兼容包仍被启动配置引用，请先切换至其他兼容包。"
            return
        }
        do {
            try compatibilityRepository.remove(id: id)
            reloadCompatibilityPacks()
        } catch { presentError(error) }
    }

    public func switchLaunchProfile(to id: UUID?) {
        guard canChangeLaunchProfile else { return }
        updateLaunchProfiles { try $0.switchLaunchProfile(to: id) }
    }

    public func createLaunchProfile(name: String, isolated: Bool) {
        guard canChangeLaunchProfile, let payload = selectedPayload else { return }
        updateLaunchProfiles { config in
            try config.createLaunchProfile(name: name, payload: payload, isolated: isolated)
        }
    }

    public func removeLaunchProfile(id: UUID) {
        guard canChangeLaunchProfile else { return }
        updateLaunchProfiles { try $0.removeLaunchProfile(id: id) }
    }

    private func updateLaunchProfiles(_ update: (inout LaunchConfiguration) throws -> Void) {
        do {
            var next = configuration
            try update(&next)
            let nextPaths = sharedPaths.scoped(to: next.activeLaunchProfile)
            try nextPaths.ensureDirectoriesExist()
            next.captureActiveProfile()
            try configStore.save(next)
            configuration = next
            mods = []
            modIssues = []
            saveSlots = []
            saveSnapshots = []
            logs = []
            diagnosticFindings = []
            lastStagingReport = nil
            lastLogFilePath = nil
            lastExitCode = nil
            reloadMods()
            reloadSaves()
            statusBanner = "当前启动配置：\(next.activeLaunchProfile?.name ?? "默认共享配置")"
        } catch {
            presentError(error)
        }
    }

    private func saveModOrderAndRevalidate() {
        do {
            try modRepository.saveState(for: mods)
            modIssues = modRepository.validate(mods: mods, gameVersion: selectedPayload?.releaseVersion)
        } catch {
            presentError(error)
        }
    }

    private func appendLog(_ entry: LogEntry) {
        appendLogBatch([entry])
    }

    private func appendLogBatch(_ batch: [LogEntry]) {
        guard !batch.isEmpty else { return }
        let marker = "[STS2MacBridge][ModState] "
        let checkMarker = "[STS2MacBridge][ModCheck] "
        for entry in batch {
            if let range = entry.message.range(of: checkMarker),
               let data = String(entry.message[range.upperBound...]).data(using: .utf8),
               let value = try? JSONDecoder().decode([String: String].self, from: data),
               let id = value["id"], let detail = value["detail"] {
                modRuntimeDetails[id] = detail
            } else if let range = entry.message.range(of: marker),
               let data = String(entry.message[range.upperBound...]).data(using: .utf8),
               let value = try? JSONDecoder().decode([String: String].self, from: data),
               let id = value["id"], let status = value["state"] {
                if modRuntimeStates[id] != "Loaded" || status == "Loaded" {
                    modRuntimeStates[id] = status
                }
            } else if entry.message.contains("[STS2MacBridge][Mods] scan complete") {
                for id in lastStagingReport?.deployedModIDs ?? [] where modRuntimeStates[id] == nil {
                    modRuntimeStates[id] = "NotDetected"
                }
                for mod in mods where modRuntimeStates[mod.id] == "Failed" && modRuntimeDetails[mod.id] == nil {
                    let failed = (mod.manifest?.dependencies ?? []).filter { modRuntimeStates[$0] == "Failed" }
                    if !failed.isEmpty { modRuntimeDetails[mod.id] = "前置 Mod 加载失败：" + failed.joined(separator: "、") }
                }
            }
        }
        logs.append(contentsOf: batch)
        // Cap live UI ring buffer to keep scrolling responsive on verbose sessions; full log is persisted on disk.
        if logs.count > 5_000 {
            logs.removeFirst(logs.count - 5_000)
        }
    }

    private func presentError(_ error: Error) {
        if let launcherError = error as? LauncherError {
            activeError = launcherError
        } else {
            activeError = LauncherError(
                title: "操作未能完成",
                detail: error.localizedDescription,
                recoverySuggestionText: "请检查磁盘权限与路径有效性后重试。"
            )
        }
    }
}

enum BridgeDisplayFormatter {
    static func fmodModeLabel(_ mode: String) -> String {
        switch mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "full":
            return "完整音频"
        case "stub":
            return "静音兜底"
        case "unknown", "":
            return "未检测"
        default:
            return "静音兜底 (\(mode))"
        }
    }

    static func fmodModeSymbol(_ mode: String) -> String {
        mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "full"
            ? "speaker.wave.2.fill"
            : "speaker.slash.fill"
    }
}

private final class PendingLogBatcher: @unchecked Sendable {
    private static let maxBufferedEntries = 5_000
    private let lock = NSLock()
    private var entries: [LogEntry] = []
    private var flushScheduled = false
    private let onFlush: @MainActor @Sendable ([LogEntry]) -> Void

    init(onFlush: @escaping @MainActor @Sendable ([LogEntry]) -> Void) {
        self.onFlush = onFlush
    }

    func enqueue(_ entry: LogEntry) {
        enqueue(contentsOf: [entry])
    }

    func enqueue(contentsOf newEntries: [LogEntry]) {
        guard !newEntries.isEmpty else { return }
        let shouldSchedule: Bool
        lock.lock()
        entries.append(contentsOf: newEntries)
        if entries.count > Self.maxBufferedEntries {
            entries.removeFirst(entries.count - Self.maxBufferedEntries)
        }
        if flushScheduled {
            shouldSchedule = false
        } else {
            flushScheduled = true
            shouldSchedule = true
        }
        lock.unlock()

        guard shouldSchedule else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            let batch = self.drain()
            if !batch.isEmpty {
                self.onFlush(batch)
            }
        }
    }

    func flushNow() -> [LogEntry] {
        drain()
    }

    private func drain() -> [LogEntry] {
        lock.lock()
        defer { lock.unlock() }
        let batch = entries
        entries.removeAll(keepingCapacity: true)
        flushScheduled = false
        return batch
    }
}

private final class LineStreamBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    func appendAndExtractLines(_ data: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        buffer.append(data)
        var lines: [String] = []
        while let newlineIndex = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let lineData = buffer.subdata(in: buffer.startIndex..<newlineIndex)
            buffer.removeSubrange(buffer.startIndex...newlineIndex)
            let line = String(decoding: lineData, as: UTF8.self)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if !line.isEmpty {
                lines.append(line)
            }
        }
        return lines
    }

    func flushRemaining() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard !buffer.isEmpty else { return [] }
        let line = String(decoding: buffer, as: UTF8.self)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        buffer.removeAll()
        return line.isEmpty ? [] : [line]
    }
}

private enum BridgeSetupRunner {
    static func run(
        scriptURL: URL,
        workingDirectory: URL,
        outputDirectory: URL,
        windowsDataDirectory: String?,
        onOutput: @escaping @Sendable (LogStreamSource, String) -> Void
    ) async throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["bash", scriptURL.path, "--output-dir", outputDirectory.path]
        process.currentDirectoryURL = workingDirectory

        var env = ProcessInfo.processInfo.environment
        // Bundled .app processes do not inherit Homebrew PATH entries from shell profiles.
        let requiredPathEntries = [
            "/opt/homebrew/opt/dotnet@9/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin"
        ]
        let existingEntries = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            .split(separator: ":")
            .map(String.init)
        let mergedEntries = requiredPathEntries.filter { !existingEntries.contains($0) } + existingEntries
        env["PATH"] = mergedEntries.joined(separator: ":")
        if let windowsDataDirectory, !windowsDataDirectory.isEmpty, env["STS2_WIN_DATA_DIR"] == nil {
            env["STS2_WIN_DATA_DIR"] = windowsDataDirectory
        }
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdoutBuffer = LineStreamBuffer()
        let stderrBuffer = LineStreamBuffer()

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            for line in stdoutBuffer.appendAndExtractLines(data) {
                onOutput(.stdout, line)
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            for line in stderrBuffer.appendAndExtractLines(data) {
                onOutput(.stderr, line)
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { terminated in
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil

                let tailOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                for line in stdoutBuffer.appendAndExtractLines(tailOut) + stdoutBuffer.flushRemaining() {
                    onOutput(.stdout, line)
                }

                let tailErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                for line in stderrBuffer.appendAndExtractLines(tailErr) + stderrBuffer.flushRemaining() {
                    onOutput(.stderr, line)
                }

                continuation.resume(returning: terminated.terminationStatus)
            }

            do {
                try process.run()
            } catch {
                stdoutPipe.fileHandleForReading.readabilityHandler = nil
                stderrPipe.fileHandleForReading.readabilityHandler = nil
                continuation.resume(throwing: LauncherError(
                    title: "无法启动桥接构建脚本",
                    detail: error.localizedDescription,
                    recoverySuggestionText: "请确认脚本路径及 bash 权限正常后重试。"
                ))
            }
        }
    }
}
