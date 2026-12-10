import Foundation

public enum SaveUnlockItem: String, Codable, CaseIterable, Sendable, Identifiable {
    case characters, cards, relics, potions, events, timeline, enemies, ascension, multiplayerAscension, achievements, tutorials
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .characters: "全部角色"
        case .cards: "卡牌图鉴"
        case .relics: "遗物图鉴"
        case .potions: "药水图鉴"
        case .events: "事件图鉴"
        case .timeline: "全部纪元、时间线及内容解锁"
        case .enemies: "敌人图鉴"
        case .ascension: "单人进阶 A10"
        case .multiplayerAscension: "多人进阶 A10"
        case .achievements: "本地游戏内成就"
        case .tutorials: "关闭新手教程"
        }
    }
}

public struct SaveUnlockRequest: Codable, Sendable {
    public let schema: Int
    public let profile: Int
    public let items: [SaveUnlockItem]
    public let inputSHA256: String
}

public struct SaveUnlockOperation: Sendable {
    public let directory: URL
    public let target: URL
    public let request: SaveUnlockRequest
    public let snapshot: SaveSnapshot
    public var requestURL: URL { directory.appendingPathComponent("request.json") }
    public var inputURL: URL { directory.appendingPathComponent("input.json") }
    public var resultURL: URL { directory.appendingPathComponent("result.json") }

    public static func prepare(paths: LauncherPaths, account: SaveAccountSlot, bucket: SaveBucket,
                               profile: Int, items: Set<SaveUnlockItem>, payload: WindowsPayloadInfo) throws -> Self {
        guard CompatibilityTarget.current.matches(payload),
              try FileHasher.sha256Hex(of: URL(fileURLWithPath: payload.sts2DllPath)) == CompatibilityTarget.current.originalDllSHA256 else {
            throw failure("仅支持已验证的 v0.113.1 原版 DLL。")
        }
        return try prepareVerifiedPayload(paths: paths, account: account, bucket: bucket, profile: profile, items: items)
    }

    // Internal filesystem transaction, reached only after the public version gate.
    static func prepareVerifiedPayload(paths: LauncherPaths, account: SaveAccountSlot, bucket: SaveBucket,
                                       profile: Int, items: Set<SaveUnlockItem>) throws -> Self {
        guard (1...3).contains(profile), !items.isEmpty else { throw failure("请选择有效槽位和至少一个解锁项目。") }
        let fm = FileManager.default
        let manager = SaveManager(paths: paths)
        guard manager.discoverAccountSlots().contains(where: { $0.id == account.id && $0.accountRootPath == account.accountRootPath }) else {
            throw failure("目标账号不属于当前启动配置。")
        }
        let base = paths.gameUserDataDirectory.standardizedFileURL
        let root = URL(fileURLWithPath: account.accountRootPath).standardizedFileURL
        let bucketRoot = bucket == .modded ? root.appendingPathComponent("modded") : root
        let target = bucketRoot.appendingPathComponent("profile\(profile)/saves/progress.save").standardizedFileURL
        try validateTarget(target, base: base)
        let original = try readProgress(target)
        let bytes = try Data(contentsOf: target)
        guard original["schema_version"] as? Int == 24 else { throw failure("存档格式不是已验证的 v0.113.1 schema 24。") }
        let hash = CompatibilityPackRepository.digest(bytes)
        let snapshot = try manager.createSnapshot(for: account, bucket: bucket, note: "解锁前自动快照 · profile\(profile)")
        let archived = URL(fileURLWithPath: snapshot.archiveDirectoryPath).appendingPathComponent("data/profile\(profile)/saves/progress.save")
        guard try FileHasher.sha256Hex(of: archived) == hash,
              try FileHasher.sha256Hex(of: target) == hash else { throw failure("存档在备份期间发生变化，请关闭游戏后重试。") }
        let directory = paths.profileStorageDirectory.appendingPathComponent("unlock-jobs", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let request = SaveUnlockRequest(schema: 1, profile: profile, items: items.sorted { $0.rawValue < $1.rawValue }, inputSHA256: hash)
        let operation = Self(directory: directory, target: target, request: request, snapshot: snapshot)
        do {
            try bytes.write(to: operation.inputURL, options: .atomic)
            try JSONEncoder().encode(request).write(to: operation.requestURL, options: .atomic)
            return operation
        } catch {
            operation.cleanup()
            throw error
        }
    }

    /// Only publish selected native-generated fields after the game has exited.
    /// Keep unknown fields and unrelated progress, and never modify current runs.
    public func complete(paths: LauncherPaths) throws {
        try Self.validateTarget(target, base: paths.gameUserDataDirectory.standardizedFileURL)
        guard try FileHasher.sha256Hex(of: target) == request.inputSHA256 else {
            throw Self.failure("目标存档在运行期间发生变化，未写入解锁结果。")
        }
        let backup = URL(fileURLWithPath: snapshot.archiveDirectoryPath)
            .appendingPathComponent("data/profile\(request.profile)/saves/progress.save")
        guard try FileHasher.sha256Hex(of: backup) == request.inputSHA256 else {
            throw Self.failure("解锁前安全快照缺失或发生变化。")
        }
        let original = try Self.readProgress(inputURL)
        guard try FileHasher.sha256Hex(of: inputURL) == request.inputSHA256 else { throw Self.failure("临时输入校验失败。") }
        let candidate = try Self.readProgress(resultURL)
        let merged = try Self.merge(original: original, candidate: candidate, items: Set(request.items))
        let data = try JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        // Recheck immediately before atomic replacement.
        guard try FileHasher.sha256Hex(of: target) == request.inputSHA256 else { throw Self.failure("存档已变化，取消写入。") }
        try data.write(to: target, options: .atomic)
    }

    public func cleanup() { try? FileManager.default.removeItem(at: directory) }

    public static func merge(original: [String: Any], candidate: [String: Any], items: Set<SaveUnlockItem>) throws -> [String: Any] {
        guard !items.isEmpty, original["schema_version"] as? Int == 24, candidate["schema_version"] as? Int == 24,
              let id = original["unique_id"] as? String, !id.isEmpty,
              candidate["unique_id"] as? String == id else { throw failure("原生解锁结果的版本或存档身份不一致。") }
        var output = original
        func copy(_ key: String) throws {
            guard let value = candidate[key] else { throw failure("原生结果缺少字段 \(key)。") }
            output[key] = value
        }
        func unionStrings(_ key: String) throws {
            guard let old = original[key] as? [String], let new = candidate[key] as? [String], !new.isEmpty else { throw failure("图鉴结果无效：\(key)。") }
            output[key] = Array(Set(old + new)).sorted()
        }
        func mergeRows(_ key: String, identity: String, onlyFields: [String]? = nil, preserveExisting: Bool = false) throws {
            guard let old = original[key] as? [[String: Any]], let new = candidate[key] as? [[String: Any]], !new.isEmpty else {
                throw failure("原生结果缺少有效列表：\(key)。")
            }
            var rows = old
            for row in new {
                guard let rowID = row[identity] as? String else { throw failure("原生列表缺少标识：\(key)。") }
                if let i = rows.firstIndex(where: { $0[identity] as? String == rowID }) {
                    if preserveExisting && (rows[i]["fight_stats"] as? [Any])?.isEmpty == false { continue }
                    if let onlyFields {
                        for field in onlyFields {
                            guard let value = row[field] else { throw failure("原生结果缺少 \(field)。") }
                            rows[i][field] = value
                        }
                    } else {
                        // Preserve fields unknown to this version's serializer.
                        for (field, value) in row { rows[i][field] = value }
                    }
                } else { rows.append(row) }
            }
            output[key] = rows
        }
        for (item, key) in [(SaveUnlockItem.cards, "discovered_cards"), (.relics, "discovered_relics"), (.potions, "discovered_potions"), (.events, "discovered_events")] {
            if items.contains(item) { try unionStrings(key) }
        }
        if items.contains(.timeline) {
            try mergeRows("epochs", identity: "id")
            try unionStrings("discovered_acts")
            try copy("total_unlocks")
            try copy("pending_character_unlock")
        } else if items.contains(.characters) {
            try mergeRows("epochs", identity: "id")
            try copy("total_unlocks")
            try copy("pending_character_unlock")
        }
        if items.contains(.ascension) {
            try mergeRows("character_stats", identity: "id", onlyFields: ["max_ascension"])
        }
        if items.contains(.multiplayerAscension) {
            try copy("max_multiplayer_ascension")
        }
        if items.contains(.enemies) { try mergeRows("enemy_stats", identity: "enemy_id", preserveExisting: true) }
        if items.contains(.achievements) {
            guard let old = original["unlocked_achievements"] as? [Any],
                  let new = candidate["unlocked_achievements"] as? [Any], !new.isEmpty else {
                throw failure("原生结果缺少有效成就列表。")
            }
            // Existing unlock timestamps (including unknown future/Mod data) remain intact.
            var all = old
            var known = Set(try old.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .fragmentsAllowed]) })
            for entry in new {
                let key = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .fragmentsAllowed])
                if known.insert(key).inserted { all.append(entry) }
            }
            output["unlocked_achievements"] = all
        }
        if items.contains(.tutorials) { try copy("enable_ftues") }
        return output
    }

    private static func readProgress(_ url: URL) throws -> [String: Any] {
        let v = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard v.isRegularFile == true, v.isSymbolicLink != true, let size = v.fileSize, size > 0, size <= 8 * 1024 * 1024,
              let data = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw failure("进度文件缺失、过大或格式无效。")
        }
        return data
    }

    private static func validateTarget(_ target: URL, base: URL) throws {
        guard target.path.hasPrefix(base.path + "/"),
              target.resolvingSymlinksInPath().path.hasPrefix(base.resolvingSymlinksInPath().path + "/") else { throw failure("目标存档路径越界。") }
        var current = target
        while current.path != base.path {
            guard try current.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw failure("存档路径包含符号链接。") }
            current = current.deletingLastPathComponent()
        }
    }

    private static func failure(_ detail: String) -> LauncherError {
        LauncherError(title: "存档解锁未应用", detail: detail, recoverySuggestionText: "确认游戏已关闭、槽位有效，必要时从解锁前快照恢复。")
    }
}
