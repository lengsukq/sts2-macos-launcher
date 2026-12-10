import Foundation
@testable import STS2LauncherCore
import Testing

struct SaveUnlockTests {
    private func fixture(_ id: String = "test-profile") -> [String: Any] {
        ["schema_version": 24, "unique_id": id, "discovered_cards": ["CARD.OLD"],
         "discovered_relics": ["RELIC.KEEP"], "enable_ftues": true, "current_score": 31,
         "unknown_future_field": ["keep": true],
         "character_stats": [["id": "CHARACTER.IRONCLAD", "max_ascension": 2,
                              "preferred_ascension": 1, "total_wins": 9]],
         "max_multiplayer_ascension": 0, "preferred_multiplayer_ascension": 0]
    }
    private func write(_ object: [String: Any], to path: URL) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: path)
    }

    @Test("只应用选择的原生解锁字段，保留历史成绩和未知字段")
    func selectiveMerge() throws {
        let original = fixture()
        var candidate = fixture()
        candidate["discovered_cards"] = ["CARD.NEW"]
        candidate["discovered_relics"] = ["RELIC.OTHER"]
        candidate["enable_ftues"] = false
        candidate["current_score"] = 0
        candidate["character_stats"] = [["id": "CHARACTER.IRONCLAD", "max_ascension": 10,
                                          "preferred_ascension": 10, "total_wins": 0]]
        let merged = try SaveUnlockOperation.merge(original: original, candidate: candidate, items: [.cards, .ascension])
        #expect(Set(merged["discovered_cards"] as? [String] ?? []) == ["CARD.OLD", "CARD.NEW"])
        #expect(merged["discovered_relics"] as? [String] == ["RELIC.KEEP"])
        #expect(merged["enable_ftues"] as? Bool == true)
        #expect(merged["current_score"] as? Int == 31)
        #expect((merged["unknown_future_field"] as? [String: Bool])?["keep"] == true)
        let row = try #require((merged["character_stats"] as? [[String: Any]])?.first)
        #expect(row["total_wins"] as? Int == 9)
        #expect(row["max_ascension"] as? Int == 10)
        #expect(row["preferred_ascension"] as? Int == 1)
    }

    @Test("自动快照、普通与 Mod 槽位隔离、原子写回、冲突拒绝")
    func transaction() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("sts2-unlock-test-\(UUID())")
        defer { try? fm.removeItem(at: root) }
        let paths = LauncherPaths(baseDirectory: root.appendingPathComponent("launcher"),
                                  gameUserDataDirectory: root.appendingPathComponent("game"),
                                  bundledBridgeRuntimeDirectory: nil)
        let accountRoot = paths.gameUserDataDirectory.appendingPathComponent("default/1")
        let vanilla = accountRoot.appendingPathComponent("profile2/saves/progress.save")
        let modded = accountRoot.appendingPathComponent("modded/profile2/saves/progress.save")
        let other = accountRoot.appendingPathComponent("modded/profile1/saves/progress.save")
        let run = accountRoot.appendingPathComponent("modded/profile2/saves/current_run.save")
        try write(fixture("vanilla"), to: vanilla)
        try write(fixture("modded"), to: modded)
        try write(fixture("other"), to: other)
        try Data("ongoing-run".utf8).write(to: run)
        let oldVanilla = try Data(contentsOf: vanilla)
        let oldModded = try Data(contentsOf: modded)
        let oldOther = try Data(contentsOf: other)
        let account = try #require(SaveManager(paths: paths).discoverAccountSlots().first)
        let operation = try SaveUnlockOperation.prepareVerifiedPayload(paths: paths, account: account, bucket: .modded, profile: 2, items: [.tutorials])
        defer { operation.cleanup() }
        let backup = URL(fileURLWithPath: operation.snapshot.archiveDirectoryPath).appendingPathComponent("data/profile2/saves/progress.save")
        #expect(try Data(contentsOf: backup) == oldModded)
        #expect(try Data(contentsOf: modded) == oldModded)
        var candidate = fixture("modded")
        candidate["enable_ftues"] = false
        try write(candidate, to: operation.resultURL)
        try operation.complete(paths: paths)
        let result = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: modded)) as? [String: Any])
        #expect(result["enable_ftues"] as? Bool == false)
        #expect(try Data(contentsOf: vanilla) == oldVanilla)
        #expect(try Data(contentsOf: other) == oldOther)
        #expect(try Data(contentsOf: run) == Data("ongoing-run".utf8))
        #expect(throws: LauncherError.self) { try operation.complete(paths: paths) }
    }

    @Test("拒绝错误身份、版本、缺失字段和空请求")
    func invalidResults() throws {
        let original = fixture()
        #expect(throws: LauncherError.self) {
            try SaveUnlockOperation.merge(original: original, candidate: fixture("wrong"), items: [.tutorials])
        }
        #expect(throws: LauncherError.self) {
            try SaveUnlockOperation.merge(original: original, candidate: fixture(), items: [])
        }
        var missing = fixture()
        missing.removeValue(forKey: "enable_ftues")
        #expect(throws: LauncherError.self) {
            try SaveUnlockOperation.merge(original: original, candidate: missing, items: [.tutorials])
        }
        var wrongVersion = fixture()
        wrongVersion["schema_version"] = 25
        #expect(throws: LauncherError.self) {
            try SaveUnlockOperation.merge(original: original, candidate: wrongVersion, items: [.tutorials])
        }
    }
}
