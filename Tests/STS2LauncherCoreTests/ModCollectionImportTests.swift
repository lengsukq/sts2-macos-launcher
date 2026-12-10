import Foundation
@testable import STS2LauncherCore
import Testing

struct ModCollectionImportTests {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sts2-mod-collection-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func repository(_ root: URL) -> ModRepository {
        ModRepository(paths: LauncherPaths(baseDirectory: root.appendingPathComponent("library"),
            gameUserDataDirectory: root.appendingPathComponent("game"), bundledBridgeRuntimeDirectory: nil))
    }

    private func writeMod(_ dir: URL, id: String, version: String, dependencies: [[String: String]] = [],
                          pck: Bool = true, manifestName: String? = nil) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let raw: [String: Any] = ["id": id, "name": id, "version": version,
            "has_dll": true, "has_pck": pck, "dependencies": dependencies]
        try JSONSerialization.data(withJSONObject: raw).write(to: dir.appendingPathComponent(manifestName ?? id + ".json"))
        try Data("DLL-\(version)".utf8).write(to: dir.appendingPathComponent(id + ".dll"))
        if pck { try Data("PCK".utf8).write(to: dir.appendingPathComponent(id + ".pck")) }
    }

    @Test("递归合集、同目录拆分、备份过滤、附属资源保留及依赖排序")
    func nestedAndFlat() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("合集")
        let parent = source.appendingPathComponent("多层/前置框架")
        try writeMod(parent, id: "Framework", version: "0.5.20", pck: false, manifestName: "mod_manifest.json")
        let viewer = parent.appendingPathComponent("viewer/assets")
        try FileManager.default.createDirectory(at: viewer, withIntermediateDirectories: true)
        try Data("viewer".utf8).write(to: viewer.appendingPathComponent("index.js"))
        let flat = source.appendingPathComponent("flat")
        try writeMod(flat, id: "AClient", version: "1.0", dependencies: [["id":"Framework", "min_version":"0.5.12"]])
        try writeMod(flat, id: "ZClient", version: "2.0")
        try Data("old".utf8).write(to: flat.appendingPathComponent("AClient.dll.wjdl.backup"))
        try Data(#"{"foo":1}"#.utf8).write(to: flat.appendingPathComponent("unrelated.json"))
        let repo = repository(root)
        let preview = try repo.prepareImport(from: [source])
        defer { repo.discardImport(preview) }
        #expect(preview.candidates.count == 3)
        #expect(preview.ignoredBackupCount == 1)
        #expect(try repo.loadMods().isEmpty)
        #expect(repo.validate(mods: preview.projectedMods(selected: preview.defaultSelection)).isEmpty)
        let ordered = try repo.commitImport(preview, selected: preview.defaultSelection)
        #expect(ordered.map(\.id) == ["Framework", "AClient", "ZClient"])
        let actual = try repo.loadMods()
        #expect(actual.map(\.id) == ordered.map(\.id))
        let base = repo.paths.modsLibraryDirectory
        #expect(FileManager.default.fileExists(atPath: base.appendingPathComponent("Framework/viewer/assets/index.js").path))
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("AClient/ZClient.dll").path))
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("AClient/AClient.dll.wjdl.backup").path))
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("AClient/unrelated.json").path))
    }

    @Test("重复版本默认跳过，更新和降级显式选择，保留已有启用状态")
    func versionConflicts() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = repository(root)
        let source = root.appendingPathComponent("old")
        try writeMod(source, id: "Framework", version: "0.5.12")
        let first = try repo.prepareImport(from: [source])
        var mods = try repo.commitImport(first, selected: first.defaultSelection)
        mods[0].isEnabled = false
        try repo.saveState(for: mods)
        let same = try repo.prepareImport(from: [source])
        #expect(same.candidates.first?.conflict == .sameVersion)
        #expect(same.defaultSelection.isEmpty)
        repo.discardImport(same)
        let update = root.appendingPathComponent("new")
        try writeMod(update, id: "Framework", version: "v0.5.20")
        let next = try repo.prepareImport(from: [update])
        #expect(next.candidates.first?.conflict == .update)
        #expect(next.defaultSelection.isEmpty)
        _ = try repo.commitImport(next, selected: Set(next.candidates.map(\.id)))
        let current = try #require(try repo.loadMods().first)
        #expect(current.versionText == "v0.5.20")
        #expect(!current.isEnabled)
        let downgrade = try repo.prepareImport(from: [source])
        #expect(downgrade.candidates.first?.conflict == .downgrade)
        #expect(downgrade.defaultSelection.isEmpty)
        repo.discardImport(downgrade)
        let duplicate = try repo.prepareImport(from: [source, update])
        #expect(duplicate.candidates.allSatisfy { $0.conflict == .duplicateID })
        #expect(duplicate.defaultSelection.isEmpty)
        repo.discardImport(duplicate)
        #expect(try repo.loadMods().first?.versionText == "v0.5.20")
    }

    @Test("最低依赖版本和未选择前置依赖的预览诊断")
    func dependencyDiagnostics() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = repository(root)
        let source = root.appendingPathComponent("collection")
        try writeMod(source.appendingPathComponent("Framework"), id: "Framework", version: "0.5.1")
        try writeMod(source.appendingPathComponent("Client"), id: "Client", version: "1.0",
            dependencies: [["id":"Framework","min_version":"0.5.12"]])
        let preview = try repo.prepareImport(from: [source])
        defer { repo.discardImport(preview) }
        #expect(repo.validate(mods: preview.projectedMods(selected: preview.defaultSelection)).contains { $0.message.contains("版本不足") })
        let client = try #require(preview.candidates.first { $0.mod.id == "Client" })
        #expect(repo.validate(mods: preview.projectedMods(selected: [client.id])).contains { $0.message.contains("缺少前置依赖") })
        #expect(try repo.loadMods().isEmpty)
    }

    @Test("拒绝 ZIP 符号链接，且不会修改已安装 Mod")
    func unsafeZip() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("input")
        try writeMod(source, id: "Unsafe", version: "1")
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("external"), withDestinationURL: root)
        let zip = root.appendingPathComponent("unsafe.zip")
        let result = try SystemCommandRunner.run(executablePath: "/usr/bin/zip",
            arguments: ["-y", "-r", zip.path, "input"], workingDirectory: root)
        try #require(result.exitCode == 0)
        let repo = repository(root)
        #expect(throws: LauncherError.self) { try repo.prepareImport(from: [zip]) }
        #expect(try repo.loadMods().isEmpty)
    }

    @Test("真实下载合集：10 个 Mod、9 个备份、依赖排序和重复导入",
          .enabled(if: ProcessInfo.processInfo.environment["STS2_REAL_MOD_COLLECTION_TEST"] == "1"))
    func realCollection() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = repository(root)
        let zip = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/ModConfig (2).zip")
        let preview = try repo.prepareImport(from: [zip])
        defer { repo.discardImport(preview) }
        #expect(preview.candidates.count == 10)
        #expect(preview.ignoredBackupCount == 9)
        #expect(preview.defaultSelection.count == 10)
        let ids = Set(preview.candidates.map { $0.mod.id })
        #expect(ids == ["ModConfig", "QuickLink", "RandomForeseer", "RandomVision", "Rewind", "SpeedX", "StartWithMiniTent", "STS2-RitsuLib", "sts2_map_mod", "Merchant2CuteII"])
        #expect(try repo.loadMods().isEmpty)
        let ordered = try repo.commitImport(preview, selected: preview.defaultSelection)
        let actual = try repo.loadMods()
        #expect(actual.count == 10)
        #expect(actual.map(\.id) == ordered.map(\.id))
        let framework = try #require(actual.firstIndex { $0.id == "STS2-RitsuLib" })
        let client = try #require(actual.firstIndex { $0.id == "RandomForeseer" })
        #expect(framework < client)
        #expect(repo.validate(mods: actual).isEmpty)
        #expect(FileManager.default.fileExists(atPath: repo.paths.modsLibraryDirectory.appendingPathComponent("STS2-RitsuLib/viewer/assets/index.js").path))
        if let enumerator = FileManager.default.enumerator(at: repo.paths.modsLibraryDirectory, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator { #expect(!url.lastPathComponent.hasSuffix(".wjdl.backup")) }
        }
        let duplicate = try repo.prepareImport(from: [zip])
        defer { repo.discardImport(duplicate) }
        #expect(duplicate.candidates.count == 10)
        #expect(duplicate.defaultSelection.isEmpty)
        #expect(duplicate.candidates.allSatisfy { $0.conflict == .sameVersion })
        repo.discardImport(duplicate)
        let disabled = try repo.setEnabled(ids: ["STS2-RitsuLib", "SpeedX"], enabled: false)
        #expect(disabled.filter { !$0.isEnabled }.map(\.id).sorted() == ["STS2-RitsuLib", "SpeedX"])
        #expect(repo.validate(mods: disabled).contains { $0.modID == "RandomForeseer" && $0.message.contains("未启用") })
        let reloaded = try repo.loadMods()
        #expect(reloaded == disabled)
        let restored = try repo.setEnabled(ids: ["STS2-RitsuLib"], enabled: true)
        #expect(restored.filter { !$0.isEnabled }.map(\.id) == ["SpeedX"])
        #expect(repo.validate(mods: restored).isEmpty)
        print("REAL_COLLECTION_TOGGLE: batch disable and individual re-enable persisted; dependencies validated")
        print("REAL_COLLECTION: \(actual.count) mods; \(preview.ignoredBackupCount) backups filtered; RitsuLib order \(framework+1), RandomForeseer order \(client+1); 10 same-version conflicts")
        print(actual.map { "\($0.id) \($0.versionText)" }.joined(separator: " | "))
    }
}
