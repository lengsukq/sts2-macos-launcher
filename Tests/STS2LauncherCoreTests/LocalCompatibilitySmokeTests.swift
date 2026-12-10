import Foundation
@testable import STS2LauncherCore
import Testing

struct ModManifestCompatibilityTests {
    @Test("识别原版任意 JSON 清单，保留旧目录启用状态，排除普通 JSON")
    func nativeManifest() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("sts2-mod-manifest-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let paths = LauncherPaths(baseDirectory: root, gameUserDataDirectory: root.appendingPathComponent("game"))
        try paths.ensureDirectoriesExist()
        let dir = paths.modsLibraryDirectory.appendingPathComponent("StartWithMiniatureTent")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data([1]).write(to: dir.appendingPathComponent("StartWithMiniTent.dll"))
        try Data([2]).write(to: dir.appendingPathComponent("StartWithMiniTent.pck"))
        try Data(#"{"id":"irrelevant","value":1}"#.utf8).write(to: dir.appendingPathComponent("a_config.json"))
        try Data(#"{"id":"StartWithMiniTent","name":"Start With Miniature Tent","version":"1.0.0","has_dll":true,"has_pck":true,"dependencies":[]}"#.utf8)
            .write(to: dir.appendingPathComponent("StartWithMiniTent.json"))
        try Data(#"[{"id":"StartWithMiniatureTent","isEnabled":false,"loadOrder":2}]"#.utf8).write(to: paths.modsConfigFile)
        let repo = ModRepository(paths: paths)
        let mods = try repo.loadMods()
        let mod = try #require(mods.first)
        #expect(mod.id == "StartWithMiniTent")
        #expect(mod.displayName == "Start With Miniature Tent")
        #expect(mod.versionText == "1.0.0")
        #expect(!mod.isEnabled)
        #expect(repo.validate(mods: mods).isEmpty)
        #expect(try repo.loadMods().count == 1)
    }
}

/// Opt-in local integration. The real game and real launcher configuration are
/// read-only inputs. Test saves, stage, mods and logs live in a disposable profile.
/// Refuse online Steam configurations so this test cannot sync any cloud saves.
struct LocalUnlockSmokeTests {
    @Test("真实 v0.113.1 副本第2槽：卡牌解锁、重启、快照恢复",
          .enabled(if: ProcessInfo.processInfo.environment["STS2_LOCAL_UNLOCK_SMOKE"] == "1"))
    func localUnlockRoundTrip() async throws {
        let fm = FileManager.default
        let shared = LauncherPaths()
        var config = try ConfigStore(paths: shared).load()
        try #require(config.steamAuthMode.rawValue == "test_skip_steam_verification", "Only run on the existing local-only test configuration.")
        let payload = try #require(config.selectedPayload)
        try #require(CompatibilityTarget.current.matches(payload))
        let originalAccount = shared.gameUserDataDirectory.appendingPathComponent("default/1")
        let second = originalAccount.appendingPathComponent("profile2/saves/progress.save")
        let source = fm.fileExists(atPath: second.path) ? second : originalAccount.appendingPathComponent("profile1/saves/progress.save")
        let input = try Data(contentsOf: source)
        let originalHash = CompatibilityPackRepository.digest(input)
        print("SMOKE_SOURCE_SLOT=\(source.path.contains("/profile2/") ? 2 : 1)")
        let id = try config.createLaunchProfile(name: "Disposable unlock smoke test", payload: payload, isolated: true)
        let paths = shared.scoped(to: config.activeLaunchProfile)
        try #require(paths.isolatedProfileID == id)
        try #require(paths.gameUserDataDirectory != shared.gameUserDataDirectory)
        try #require(!fm.fileExists(atPath: paths.gameUserDataDirectory.path))
        try paths.ensureDirectoriesExist()
        let artifacts = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent(".build/unlock-smoke-\(id)")
        try fm.createDirectory(at: artifacts, withIntermediateDirectories: true)
        defer {
            if let logs = try? fm.contentsOfDirectory(at: paths.logsDirectory, includingPropertiesForKeys: nil) {
                for log in logs { try? fm.copyItem(at: log, to: artifacts.appendingPathComponent(log.lastPathComponent)) }
            }
            try? fm.removeItem(at: paths.profileStorageDirectory)
            try? fm.removeItem(at: paths.gameUserDataDirectory)
        }
        let accountRoot = paths.gameUserDataDirectory.appendingPathComponent("default/1")
        let target = accountRoot.appendingPathComponent("profile2/saves/progress.save")
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try input.write(to: target)
        let profileSave = accountRoot.appendingPathComponent("profile.save")
        try Data(#"{"last_profile_id":1,"schema_version":2}"#.utf8).write(to: profileSave)
        let saves = SaveManager(paths: paths)
        let account = try #require(saves.discoverAccountSlots().first)
        let operation = try SaveUnlockOperation.prepare(paths: paths, account: account, bucket: .vanilla,
            profile: 2, items: [.cards], payload: payload)
        defer { operation.cleanup() }
        let installedRuntime = BridgeRuntimeInspector().inspect(paths: shared, customRootPath: config.bridgeRuntimeCustomPath)
        let newBridge = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("bridge/STS2MacBridge/bin/Release/net9.0/STS2MacBridge.dll")
        try #require(fm.fileExists(atPath: newBridge.path))
        var runtimeObject = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(installedRuntime)) as? [String: Any])
        runtimeObject["bridgeDllPath"] = newBridge.path
        let runtime = try JSONDecoder().decode(BridgeRuntimeInfo.self, from: JSONSerialization.data(withJSONObject: runtimeObject))
        config.enableMods = false
        config.enableFastMultiplayer = false
        config.enableInGameOverlay = false
        config.enableBattleWarmup = false
        config.enableFrameDiagnostics = false
        let report = try RuntimeStager().stage(windowsPayload: payload, bridgeRuntime: runtime,
            enabledMods: [], configuration: config, paths: paths)
        // These bounded arguments are supplied only to the already isolated
        // test process, after staging. Never saved to user configuration.
        config.customArguments = "--max-fps 60 --quit-after 600"
        let runner = GameProcessRunner()
        let first = try await runner.launch(stagedReport: report, configuration: config, paths: paths,
            unlockRequestPath: operation.requestURL.path, onLogBatch: { _ in })
        let firstLog = try String(contentsOfFile: first.logFilePath, encoding: .utf8)
        print(firstLog.split(separator: "\n").filter { $0.contains("[Unlock]") }.joined(separator: "\n"))
        try #require(first.exitCode == 0)
        try #require(firstLog.contains("[Unlock] candidate ready"))
        try #require(try Data(contentsOf: target) == input)
        try operation.complete(paths: paths)
        let old = try #require(JSONSerialization.jsonObject(with: input) as? [String: Any])
        let new = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: target)) as? [String: Any])
        let oldCards = Set(try #require(old["discovered_cards"] as? [String]))
        let newCards = Set(try #require(new["discovered_cards"] as? [String]))
        try #require(newCards.isSuperset(of: oldCards))
        try #require(newCards.count > oldCards.count)
        var oldOther = old
        var newOther = new
        oldOther.removeValue(forKey: "discovered_cards")
        newOther.removeValue(forKey: "discovered_cards")
        try #require(try JSONSerialization.data(withJSONObject: oldOther, options: [.sortedKeys]) ==
            JSONSerialization.data(withJSONObject: newOther, options: [.sortedKeys]))
        print("SMOKE_CARDS=\(oldCards.count)->\(newCards.count); ALL_OTHER_FIELDS_IDENTICAL")
        try Data(#"{"last_profile_id":2,"schema_version":2}"#.utf8).write(to: profileSave)
        let restarted = try await runner.launch(stagedReport: report, configuration: config, paths: paths, onLogBatch: { _ in })
        let restartLog = try String(contentsOfFile: restarted.logFilePath, encoding: .utf8)
        try #require(restarted.exitCode == 0)
        try #require(restartLog.contains("profile2"))
        let afterRestart = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: target)) as? [String: Any])
        try #require(Set(try #require(afterRestart["discovered_cards"] as? [String])).isSuperset(of: newCards))
        print("SMOKE_RESTART_PROFILE2_PASS")
        _ = try saves.restoreSnapshot(operation.snapshot, to: account)
        try #require(try Data(contentsOf: target) == input)
        try #require(try FileHasher.sha256Hex(of: source) == originalHash)
        print("SMOKE_RESTORE_BYTE_IDENTICAL; SOURCE_UNCHANGED")
    }
}
