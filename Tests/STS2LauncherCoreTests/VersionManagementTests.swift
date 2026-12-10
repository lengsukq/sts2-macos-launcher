import CryptoKit
import Foundation
import STS2LauncherCore
import Testing

struct VersionManagementTests {
    private func temp() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sts2-versions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func payload(id: String = "game", version: String = CompatibilityTarget.current.gameVersion,
                         hash: String = CompatibilityTarget.current.originalDllSHA256) -> WindowsPayloadInfo {
        WindowsPayloadInfo(id: id, displayName: id, rootPath: "/fixture/\(id)",
            pckPath: "/fixture/\(id)/SlayTheSpire2.pck", pckFileName: "SlayTheSpire2.pck",
            pckSizeBytes: 1, dataDirectoryPath: "/fixture/\(id)/data",
            sts2DllPath: "/fixture/\(id)/data/sts2.dll", sts2DllSha256: hash,
            releaseVersion: version, supplementaryManagedDlls: [])
    }

    @Test("旧配置默认共享，新建配置切换时保留各自设置并拒绝缺失游戏")
    func profilesRoundTrip() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = LauncherPaths(baseDirectory: root.appendingPathComponent("launcher"),
            gameUserDataDirectory: root.appendingPathComponent("SlayTheSpire2"),
            bundledBridgeRuntimeDirectory: nil)
        let p = payload()
        var config = try JSONDecoder().decode(LaunchConfiguration.self, from: Data("{}".utf8))
        #expect(config.launchProfiles.isEmpty)
        #expect(config.activeLaunchProfile == nil)
        config.payloads = [p]
        config.selectedPayloadID = p.id
        config.renderingDriver = .metal
        let id = try config.createLaunchProfile(name: "隔离实验", payload: p, isolated: true)
        config.renderingDriver = .vulkan
        config.enableMods = false
        config.captureActiveProfile()
        try ConfigStore(paths: paths).save(config)
        config = try ConfigStore(paths: paths).load()
        #expect(config.activeLaunchProfile?.id == id)
        #expect(config.selectedPayload?.id == p.id)
        #expect(config.selectedPayload?.sts2DllSha256 == p.sts2DllSha256)
        try config.switchLaunchProfile(to: nil)
        #expect(config.renderingDriver == .metal)
        #expect(config.enableMods)
        try config.switchLaunchProfile(to: id)
        #expect(config.renderingDriver == .vulkan)
        #expect(!config.enableMods)
        try config.switchLaunchProfile(to: nil)
        config.payloads = [payload(hash: String(repeating: "a", count: 64))]
        #expect(throws: LauncherError.self) { try config.switchLaunchProfile(to: id) }
        #expect(config.selectedLaunchProfileID == nil)
    }

    @Test("隔离配置共享游戏和运行时仓库，但隔离存档、Mod、日志与合成目录")
    func isolatedPaths() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = LauncherPaths(baseDirectory: root.appendingPathComponent("launcher"),
            gameUserDataDirectory: root.appendingPathComponent("SlayTheSpire2"),
            bundledBridgeRuntimeDirectory: nil)
        var config = LaunchConfiguration(payloads: [payload()])
        let p = try #require(config.selectedPayload)
        let id = try config.createLaunchProfile(name: "A", payload: p, isolated: true)
        let profile = try #require(config.activeLaunchProfile)
        let a = paths.scoped(to: profile)
        #expect(a.configFile == paths.configFile)
        #expect(a.payloadsDirectory == paths.payloadsDirectory)
        #expect(a.bridgeRuntimeDirectory == paths.bridgeRuntimeDirectory)
        #expect(a.compatibilityPacksDirectory == paths.compatibilityPacksDirectory)
        #expect(a.modsLibraryDirectory != paths.modsLibraryDirectory)
        #expect(a.gameUserDataDirectory != paths.gameUserDataDirectory)
        #expect(a.stagedAppBundle != paths.stagedAppBundle)
        #expect(a.logsDirectory != paths.logsDirectory)
        #expect(a.snapshotsDirectory != paths.snapshotsDirectory)
        #expect(a.godotCustomUserDirectoryName == a.gameUserDataDirectory.lastPathComponent)
        try a.ensureDirectoriesExist()
        let marker = a.modsLibraryDirectory.appendingPathComponent("marker")
        try Data([1]).write(to: marker)
        try config.removeLaunchProfile(id: id)
        #expect(FileManager.default.fileExists(atPath: marker.path))
        let second = GameLaunchProfile(name: "B", payload: p, isolated: true, configuration: config)
        #expect(paths.scoped(to: second).gameUserDataDirectory != a.gameUserDataDirectory)
        #expect(paths.scoped(to: GameLaunchProfile(name: "Shared", payload: p, isolated: false, configuration: config)) == paths)
    }

    @Test("内置兼容目标仅匹配当前 v0.113.1 的完整原版指纹")
    func builtInTarget() {
        #expect(CompatibilityTarget.current.matches(payload()))
        #expect(!CompatibilityTarget.current.matches(payload(version: "v0.114.0")))
        #expect(!CompatibilityTarget.current.matches(payload(hash: String(repeating: "b", count: 64))))
    }

    @Test("兼容包验签、内容校验、精确匹配、历史版本保留及撤销信任")
    func signedPacks() throws {
        let root = try temp()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = LauncherPaths(baseDirectory: root, gameUserDataDirectory: root.appendingPathComponent("game"),
            bundledBridgeRuntimeDirectory: nil)
        let repo = CompatibilityPackRepository(paths: paths)
        let key = Curve25519.Signing.PrivateKey()
        let bridge = Data([0x4d, 0x5a, 0x01, 0x02])
        func package(revision: UInt64) throws -> SignedCompatibilityPack {
            let manifest = CompatibilityManifest(name: "test", revision: revision,
                target: .current, bridgeSHA256: CompatibilityPackRepository.digest(bridge))
            let bytes = try JSONEncoder().encode(manifest)
            let signature = try key.signature(for: CompatibilityPackRepository.signatureDomain + bytes)
            return SignedCompatibilityPack(manifest: bytes, signature: signature, bridge: bridge)
        }
        let first = try package(revision: 1)
        let encoded = try JSONEncoder().encode(first)
        #expect(throws: LauncherError.self) { try repo.install(encoded) }
        try repo.trustPublicKey(key.publicKey.rawRepresentation)
        let one = try repo.install(encoded)
        let two = try repo.install(JSONEncoder().encode(package(revision: 2)))
        #expect(repo.list().map(\.id) == [two.id, one.id])
        #expect(try repo.matchingPack(id: one.id, payload: payload())?.bridge == bridge)
        #expect(throws: LauncherError.self) { try repo.matchingPack(id: one.id, payload: payload(version: "v0.114.0")) }
        #expect(throws: LauncherError.self) { try repo.load(id: "../outside") }
        let tampered = SignedCompatibilityPack(manifest: first.manifest, signature: first.signature, bridge: bridge + Data([0xff]))
        #expect(throws: LauncherError.self) { try repo.install(JSONEncoder().encode(tampered)) }
        let wrongSig = SignedCompatibilityPack(manifest: first.manifest, signature: Data(repeating: 0, count: 64), bridge: bridge)
        #expect(throws: LauncherError.self) { try repo.install(JSONEncoder().encode(wrongSig)) }
        #expect(repo.list().count == 2)
        try repo.remove(id: two.id)
        #expect(repo.list().map(\.id) == [one.id])
        try repo.trustPublicKey(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        #expect(repo.list().isEmpty)
        #expect(throws: LauncherError.self) { try repo.load(id: one.id) }
    }
}
