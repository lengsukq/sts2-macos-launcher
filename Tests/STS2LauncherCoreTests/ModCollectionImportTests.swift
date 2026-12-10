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

    // Construct stored ZIPs with exact raw central/local names. This avoids
    // relying on the host zip utility's separator normalization.
    private func writeZIP(_ url: URL, entries: [(name: String, body: Data, localName: String?, mode: UInt32)]) throws {
        func le16(_ value: UInt16) -> Data {
            Data([UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8)])
        }
        func le32(_ value: UInt32) -> Data {
            le16(UInt16(truncatingIfNeeded: value)) + le16(UInt16(truncatingIfNeeded: value >> 16))
        }
        func crc32(_ data: Data) -> UInt32 {
            var crc: UInt32 = 0xffffffff
            for byte in data {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = (crc & 1 == 1) ? (crc >> 1) ^ 0xedb88320 : crc >> 1 }
            }
            return ~crc
        }
        var local = Data(), central = Data()
        for entry in entries {
            let name = Data(entry.name.utf8), localName = Data((entry.localName ?? entry.name).utf8)
            let offset = UInt32(local.count), size = UInt32(entry.body.count), crc = crc32(entry.body)
            let common = le16(20) + le16(0x0800) + le16(0) + le16(0) + le16(0) +
                le32(crc) + le32(size) + le32(size)
            local += le32(0x04034b50) + common + le16(UInt16(localName.count)) + le16(0)
            local += localName + entry.body
            central += le32(0x02014b50) + le16(0x0314) + common +
                le16(UInt16(name.count)) + le16(0) + le16(0) + le16(0) + le16(0) +
                le32(entry.mode << 16) + le32(offset)
            central += name
        }
        let count = UInt16(entries.count)
        let end = le32(0x06054b50) + le16(0) + le16(0) + le16(count) + le16(count) +
            le32(UInt32(central.count)) + le32(UInt32(local.count)) + le16(0)
        try (local + central + end).write(to: url)
    }

    @Test("Windows ZIP 导入保留服务及中文资源，原始文件不变，版本不足默认禁用")
    func windowsZip() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appendingPathComponent("windows.zip")
        let manifest = Data(#"{"id":"Advisor","name":"Advisor","version":"1.8.0","has_dll":true,"has_pck":false,"min_game_version":"0.114.0"}"#.utf8)
        let names: [(String, Data)] = [
            ("pack\\mod\\Advisor\\Advisor.json", manifest),
            ("pack\\mod\\Advisor\\Advisor.dll", Data("test-dll".utf8)),
            ("pack\\mod\\Advisor\\server\\start_server.sh", Data("not executed".utf8)),
            ("pack\\mod\\Advisor\\server\\requirements.txt", Data("torch".utf8)),
            ("pack\\mod\\Advisor\\server\\advisor_server.py", Data("test".utf8)),
            ("pack\\mod\\Advisor\\vocab\\中文.json", Data("{}".utf8)),
            ("pack\\server\\standalone.py", Data("outside mod".utf8))
        ]
        try writeZIP(archive, entries: names.map { (name: $0.0, body: $0.1, localName: nil, mode: 0x81a4) })
        let original = try Data(contentsOf: archive)
        let repo = repository(root)
        let preview = try repo.prepareImport(from: [archive], gameVersion: "v0.113.1")
        defer { repo.discardImport(preview) }
        let row = try #require(preview.candidates.first)
        #expect(preview.candidates.count == 1)
        #expect(row.mod.hasBundledPythonService == true)
        #expect(row.mod.manifest?.minimumGameVersion == "0.114.0")
        #expect(!row.mod.isEnabled)
        #expect(preview.defaultSelection == [row.id])
        #expect(preview.warnings.contains { $0.contains("Python") })
        let imported = try repo.commitImport(preview, selected: preview.defaultSelection)
        let reloaded = try #require(repo.loadMods().first)
        let saved = try #require(imported.first)
        #expect(reloaded.id == saved.id)
        #expect(reloaded.manifest == saved.manifest)
        #expect(reloaded.dllFiles == saved.dllFiles)
        #expect(reloaded.hasBundledPythonService == true)
        #expect(!reloaded.isEnabled)
        #expect(URL(fileURLWithPath: reloaded.folderPath).resolvingSymlinksInPath() == URL(fileURLWithPath: saved.folderPath).resolvingSymlinksInPath())
        let folder = repo.paths.modsLibraryDirectory.appendingPathComponent("Advisor")
        #expect(try Data(contentsOf: folder.appendingPathComponent("server/advisor_server.py")) == Data("test".utf8))
        #expect(try Data(contentsOf: folder.appendingPathComponent("vocab/中文.json")) == Data("{}".utf8))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("server/standalone.py").path))
        #expect(try Data(contentsOf: archive) == original)
        #expect(repo.validate(mods: imported, gameVersion: "v0.113.1").contains { $0.severity == .warning && $0.message.contains("游戏版本不足") })
        #expect(repo.validate(mods: imported, gameVersion: "v0.114.0").isEmpty)
        let enabled = try repo.setEnabled(ids: ["Advisor"], enabled: true)
        #expect(repo.validate(mods: enabled, gameVersion: "v0.113.1").contains { $0.severity == .error })
    }

    @Test("Windows ZIP 安全边界：穿越、绝对路径、UNC、规范化重名、父目录冲突、本地头不一致及符号链接")
    func windowsZipRejectedPaths() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let cases: [[(String, String?, UInt32)]] = [
            [("..\\escape", nil, 0x81a4)],
            [("safe\\..\\escape", nil, 0x81a4)],
            [("C:\\escape", nil, 0x81a4)],
            [("\\escape", nil, 0x81a4)],
            [("\\\\host\\share\\escape", nil, 0x81a4)],
            [("dir\\a", nil, 0x81a4), ("dir/A", nil, 0x81a4)],
            [("dir", nil, 0x81a4), ("dir\\child", nil, 0x81a4)],
            [("dir\\child", nil, 0x81a4), ("dir", nil, 0x81a4)],
            [("dir\\a", "dir\\b", 0x81a4)],
            [("dir\\link", nil, 0xa1ff)]
        ]
        for (index, entries) in cases.enumerated() {
            let archive = root.appendingPathComponent("unsafe-\(index).zip")
            try writeZIP(archive, entries: entries.map { (name: $0.0, body: Data("payload".utf8), localName: $0.1, mode: $0.2) })
            let original = try Data(contentsOf: archive)
            #expect(throws: LauncherError.self) { try ModZipSafety.check(archive, normalizeWindowsPaths: true) }
            #expect(try Data(contentsOf: archive) == original)
        }
    }

    @Test("真实 SpireAdvisor 1.8.0：Windows ZIP、完整 60 个 Mod 文件与版本提示",
          .enabled(if: ProcessInfo.processInfo.environment["STS2_REAL_SPIREADVISOR_TEST"] == "1"))
    func realSpireAdvisor() throws {
        let root = try directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads/SpireAdvisor-v1.8.0-STS2-v0.114.0.zip")
        let digest = try FileHasher.sha256Hex(of: archive)
        let repo = repository(root)
        let preview = try repo.prepareImport(from: [archive], gameVersion: "v0.113.1")
        defer { repo.discardImport(preview) }
        #expect(preview.candidates.count == 1)
        let row = try #require(preview.candidates.first)
        #expect(row.mod.id == "SpireAdvisor")
        #expect(row.mod.versionText == "1.8.0")
        #expect(row.mod.hasBundledPythonService == true)
        #expect(row.mod.manifest?.minimumGameVersion == "0.114.0")
        #expect(!row.mod.isEnabled)
        let installed = try repo.commitImport(preview, selected: preview.defaultSelection)
        let reloaded = try #require(repo.loadMods().first)
        let saved = try #require(installed.first)
        #expect(reloaded.id == saved.id)
        #expect(reloaded.manifest == saved.manifest)
        #expect(reloaded.dllFiles == saved.dllFiles)
        #expect(reloaded.hasBundledPythonService == true)
        #expect(!reloaded.isEnabled)
        #expect(URL(fileURLWithPath: reloaded.folderPath).resolvingSymlinksInPath() == URL(fileURLWithPath: saved.folderPath).resolvingSymlinksInPath())
        let folder = repo.paths.modsLibraryDirectory.appendingPathComponent("SpireAdvisor")
        let files = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]))
        var count = 0
        for case let url as URL in files {
            if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { count += 1 }
        }
        #expect(count == 60)
        for path in ["SpireAdvisor.dll", "SpireAdvisor.json", "server/start_server.sh", "server/advisor_server.py", "server/spire/model.py", "vocab/catalog.json", "vocab/v01131/vocab.json"] {
            #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(path).path))
        }
        #expect(try FileHasher.sha256Hex(of: archive) == digest)
        print("REAL_SPIREADVISOR: 1 mod, \(count) preserved files, bundled Python, minimum=0.114.0, disabled on 0.113.1, archive unchanged")
    }
}
