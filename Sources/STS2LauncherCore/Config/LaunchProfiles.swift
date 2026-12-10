import Foundation

/// Only game/runtime preferences are profile-scoped. Steam identity, credentials
/// and the shared payload/runtime repositories are never copied into profiles.
public struct LaunchProfileOptions: Codable, Sendable, Equatable {
    public var renderingDriver: RenderingDriver
    public var enableMods: Bool
    public var modDeployTarget: ModDeployTarget
    public var writeSteamAppIDFile: Bool
    public var enableFastMultiplayer: Bool
    public var enableInGameOverlay: Bool
    public var enableFrameDiagnostics: Bool
    public var enableBattleWarmup: Bool
    public var enableVerboseLogging: Bool
    public var disableDotNetWriteXorExecute: Bool
    public var customArguments: String
    public var selectedCompatibilityPackID: String?

    public init(configuration: LaunchConfiguration) {
        renderingDriver = configuration.renderingDriver
        enableMods = configuration.enableMods
        modDeployTarget = configuration.modDeployTarget
        writeSteamAppIDFile = configuration.writeSteamAppIDFile
        enableFastMultiplayer = configuration.enableFastMultiplayer
        enableInGameOverlay = configuration.enableInGameOverlay
        enableFrameDiagnostics = configuration.enableFrameDiagnostics
        enableBattleWarmup = configuration.enableBattleWarmup
        enableVerboseLogging = configuration.enableVerboseLogging
        disableDotNetWriteXorExecute = configuration.disableDotNetWriteXorExecute
        customArguments = configuration.customArguments
        selectedCompatibilityPackID = configuration.selectedCompatibilityPackID
    }

    public func apply(to configuration: inout LaunchConfiguration) {
        configuration.renderingDriver = renderingDriver
        configuration.enableMods = enableMods
        configuration.modDeployTarget = modDeployTarget
        configuration.writeSteamAppIDFile = writeSteamAppIDFile
        configuration.enableFastMultiplayer = enableFastMultiplayer
        configuration.enableInGameOverlay = enableInGameOverlay
        configuration.enableFrameDiagnostics = enableFrameDiagnostics
        configuration.enableBattleWarmup = enableBattleWarmup
        configuration.enableVerboseLogging = enableVerboseLogging
        configuration.disableDotNetWriteXorExecute = disableDotNetWriteXorExecute
        configuration.customArguments = customArguments
        configuration.selectedCompatibilityPackID = selectedCompatibilityPackID
    }
}

public struct GameLaunchProfile: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public let payloadID: String
    public let payloadSHA256: String
    public let isolated: Bool
    public var options: LaunchProfileOptions

    public init(name: String, payload: WindowsPayloadInfo, isolated: Bool, configuration: LaunchConfiguration) {
        self.id = UUID()
        self.name = name
        self.payloadID = payload.id
        self.payloadSHA256 = payload.sts2DllSha256
        self.isolated = isolated
        self.options = LaunchProfileOptions(configuration: configuration)
    }

    public func matches(_ payload: WindowsPayloadInfo) -> Bool {
        payload.id == payloadID && payload.sts2DllSha256.lowercased() == payloadSHA256.lowercased()
    }
}

public extension LaunchConfiguration {
    var activeLaunchProfile: GameLaunchProfile? {
        guard let selectedLaunchProfileID else { return nil }
        return launchProfiles.first { $0.id == selectedLaunchProfileID }
    }

    mutating func captureActiveProfile() {
        if let index = launchProfiles.firstIndex(where: { $0.id == selectedLaunchProfileID }) {
            launchProfiles[index].options = LaunchProfileOptions(configuration: self)
        } else if selectedLaunchProfileID == nil {
            sharedProfileOptions = LaunchProfileOptions(configuration: self)
            sharedPayloadID = selectedPayloadID
        }
    }

    mutating func switchLaunchProfile(to id: UUID?) throws {
        if id == selectedLaunchProfileID { return }
        let target = id.flatMap { id in launchProfiles.first { $0.id == id } }
        if id != nil {
            guard let target, payloads.contains(where: target.matches) else {
                throw LauncherError(title: "启动配置不可用", detail: "绑定的游戏包缺失或指纹已变化。", recoverySuggestionText: "重新导入原版本游戏包，或切换至其他配置。")
            }
        }
        captureActiveProfile()
        selectedLaunchProfileID = id
        if let target {
            selectedPayloadID = target.payloadID
            target.options.apply(to: &self)
        } else {
            selectedPayloadID = sharedPayloadID
            sharedProfileOptions?.apply(to: &self)
        }
    }

    @discardableResult
    mutating func createLaunchProfile(name: String, payload: WindowsPayloadInfo, isolated: Bool) throws -> UUID {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, cleanName.count <= 80,
              payloads.contains(where: { $0.id == payload.id && $0.sts2DllSha256 == payload.sts2DllSha256 }) else {
            throw LauncherError(title: "无法创建启动配置", detail: "请填写名称并选择有效游戏版本。", recoverySuggestionText: "检查游戏包后重试。")
        }
        var profile = GameLaunchProfile(name: cleanName, payload: payload, isolated: isolated, configuration: self)
        // Never inherit a possibly unrelated compatibility package or arbitrary
        // command-line arguments that could override isolation settings.
        profile.options.selectedCompatibilityPackID = nil
        profile.options.customArguments = ""
        launchProfiles.append(profile)
        try switchLaunchProfile(to: profile.id)
        return profile.id
    }

    mutating func removeLaunchProfile(id: UUID) throws {
        if selectedLaunchProfileID == id { try switchLaunchProfile(to: nil) }
        launchProfiles.removeAll { $0.id == id }
        // Data is deliberately not deleted.
    }
}
