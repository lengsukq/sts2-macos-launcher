import Foundation

public enum GameConstants {
    public static let steamAppID = "2868840"
    public static let gameDisplayName = "Slay the Spire 2"
    public static let appBundleName = "SlayTheSpire2.app"
    public static let stagedExecutableName = "SlayTheSpire2"
    public static let stagedBundleIdentifier = "io.github.lengsukq.sts2-mac-bridge"
    public static let targetPckFileName = "SlayTheSpire2.pck"
    public static let macDataDirectoryName = "data_sts2_macos_arm64"
    public static let coreAssemblyFileName = "sts2.dll"
    public static let bridgeAssemblyFileName = "STS2MacBridge.dll"
    public static let authBridgeAssemblyFileName = "STS2AuthBridge.dll"
    public static let dotnetRunnerExecutableName = "sts2-dotnet-runner"
    public static let steamAuthDepsDirectoryName = "auth-deps"
    public static let steamKitAuthRequiredDlls = [
        "SteamKit2.dll",
        "protobuf-net.dll",
        "protobuf-net.Core.dll",
        "ZstdSharp.dll"
    ]
    public static let ephemeralSteamAuthSessionFileName = ".sts2-steam-auth-session.json"
    /// Must match the literal in bridge/STS2MacBridge/Patches/TestSteamSkipBridge.cs.
    public static let bridgeSkipSteamVerificationEnvVar = "STS2_BRIDGE_SKIP_STEAM_VERIFICATION"
    public static let bridgeManifestFileName = "bridge-runtime-manifest.json"
    public static let steamAppIDFileName = "steam_appid.txt"
    public static let modManifestFileName = "mod_manifest.json"
    public static let profileSaveFileName = "profile.save"
    public static let moddedFolderName = "modded"
    public static let modsFolderName = "mods"
    public static let stagingManifestFileName = "sts2_launcher_staging.json"
    public static let defaultProfileSlotNames = ["profile1", "profile2", "profile3"]
}

public struct LauncherPaths: Sendable, Equatable {
    public let baseDirectory: URL
    public let gameUserDataDirectory: URL
    public let bundledBridgeRuntimeDirectory: URL?
    public let isolatedProfileID: UUID?

    public init(
        baseDirectory: URL = LauncherPaths.defaultBaseDirectory(),
        gameUserDataDirectory: URL = LauncherPaths.defaultGameUserDataDirectory(),
        bundledBridgeRuntimeDirectory: URL? = LauncherPaths.defaultBundledBridgeRuntimeDirectory(),
        isolatedProfileID: UUID? = nil
    ) {
        self.baseDirectory = baseDirectory
        self.gameUserDataDirectory = gameUserDataDirectory
        self.bundledBridgeRuntimeDirectory = bundledBridgeRuntimeDirectory
        self.isolatedProfileID = isolatedProfileID
    }

    public func scoped(to profile: GameLaunchProfile?) -> LauncherPaths {
        guard let profile, profile.isolated else { return self }
        let name = "SlayTheSpire2-STS2-" + profile.id.uuidString.lowercased()
        return LauncherPaths(
            baseDirectory: baseDirectory,
            gameUserDataDirectory: gameUserDataDirectory.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true),
            bundledBridgeRuntimeDirectory: bundledBridgeRuntimeDirectory,
            isolatedProfileID: profile.id
        )
    }

    public var godotCustomUserDirectoryName: String? {
        isolatedProfileID.map { "SlayTheSpire2-STS2-" + $0.uuidString.lowercased() }
    }

    public var profileStorageDirectory: URL {
        guard let id = isolatedProfileID else { return baseDirectory }
        return baseDirectory.appendingPathComponent("profiles", isDirectory: true)
            .appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
    }

    public var compatibilityPacksDirectory: URL {
        baseDirectory.appendingPathComponent("compatibility-packs", isDirectory: true)
    }

    public static func defaultBundledBridgeRuntimeDirectory() -> URL? {
        guard let resourceURL = Bundle.main.resourceURL else {
            return nil
        }
        let candidate = resourceURL.appendingPathComponent("bridge-runtime", isDirectory: true)
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    public static func defaultBaseDirectory() -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("STS2MacLauncher", isDirectory: true)
    }

    public static func defaultGameUserDataDirectory() -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport.appendingPathComponent("SlayTheSpire2", isDirectory: true)
    }

    public var configFile: URL {
        baseDirectory.appendingPathComponent("launcher-config.json")
    }

    public var bridgeRuntimeDirectory: URL {
        baseDirectory.appendingPathComponent("bridge-runtime", isDirectory: true)
    }

    public var bridgeManifestFile: URL {
        bridgeRuntimeDirectory.appendingPathComponent(GameConstants.bridgeManifestFileName)
    }

    public var authDepsDirectory: URL {
        bridgeRuntimeDirectory.appendingPathComponent(GameConstants.steamAuthDepsDirectoryName, isDirectory: true)
    }

    public var payloadsDirectory: URL {
        baseDirectory.appendingPathComponent("payloads", isDirectory: true)
    }

    public var modsLibraryDirectory: URL {
        profileStorageDirectory.appendingPathComponent("mods-library", isDirectory: true)
    }

    public var modsConfigFile: URL {
        profileStorageDirectory.appendingPathComponent("mods-config.json")
    }

    public var stagedDirectory: URL {
        profileStorageDirectory.appendingPathComponent("staged", isDirectory: true)
    }

    public var stagedAppBundle: URL {
        stagedDirectory.appendingPathComponent(GameConstants.appBundleName, isDirectory: true)
    }

    public var snapshotsDirectory: URL {
        profileStorageDirectory.appendingPathComponent("snapshots", isDirectory: true)
    }

    public var logsDirectory: URL {
        profileStorageDirectory.appendingPathComponent("logs", isDirectory: true)
    }

    public var gameUserModsDirectory: URL {
        gameUserDataDirectory.appendingPathComponent(GameConstants.modsFolderName, isDirectory: true)
    }

    public func ensureDirectoriesExist() throws {
        let fm = FileManager.default
        if isolatedProfileID != nil {
            let isolatedDirectories = [
                baseDirectory.appendingPathComponent("profiles", isDirectory: true),
                profileStorageDirectory, gameUserDataDirectory, gameUserModsDirectory,
                modsLibraryDirectory, stagedDirectory, snapshotsDirectory, logsDirectory
            ]
            for directory in isolatedDirectories {
                let values = try? directory.resourceValues(forKeys: [.isSymbolicLinkKey])
                guard values?.isSymbolicLink != true else {
                    throw LauncherError(title: "隔离目录不安全", detail: "目录是符号链接：\(directory.path)", recoverySuggestionText: "移除符号链接并恢复独立目录后重试。")
                }
                try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            }
        }
        let directories = [
            baseDirectory,
            bridgeRuntimeDirectory,
            payloadsDirectory,
            modsLibraryDirectory,
            stagedDirectory,
            snapshotsDirectory,
            logsDirectory
        ]
        for dir in directories {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
