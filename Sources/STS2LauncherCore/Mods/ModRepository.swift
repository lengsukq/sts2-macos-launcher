import Foundation

private struct PersistedModEntry: Codable, Sendable {
    let id: String
    let isEnabled: Bool
    let loadOrder: Int
}

public struct ModRepository: Sendable {
    public let paths: LauncherPaths

    public init(paths: LauncherPaths = LauncherPaths()) {
        self.paths = paths
    }

    public func loadMods() throws -> [ModItem] {
        try paths.ensureDirectoriesExist()
        let fm = FileManager.default
        let savedState = loadSavedState()

        let entries = try fm.contentsOfDirectory(
            at: paths.modsLibraryDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )

        var discovered: [ModItem] = []
        for entry in entries {
            guard ((try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) else {
                continue
            }
            let mod = inspectModDirectory(entry, savedState: savedState)
            discovered.append(mod)
        }

        discovered.sort { lhs, rhs in
            if lhs.loadOrder != rhs.loadOrder {
                return lhs.loadOrder < rhs.loadOrder
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }

        for idx in discovered.indices {
            discovered[idx].loadOrder = idx
        }

        return discovered
    }

    public func saveState(for mods: [ModItem]) throws {
        try paths.ensureDirectoriesExist()
        let entries = mods.enumerated().map { index, item in
            PersistedModEntry(id: item.id, isEnabled: item.isEnabled, loadOrder: index)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(entries)
        try data.write(to: paths.modsConfigFile, options: .atomic)
    }

    /// Persist a single or batch change in one atomic state write. Do not
    /// implicitly enable dependencies or disable unrelated dependents.
    public func setEnabled(ids: Set<String>, enabled: Bool) throws -> [ModItem] {
        var mods = try loadMods()
        let known = Set(mods.map(\.id))
        guard !ids.isEmpty, ids.isSubset(of: known) else {
            throw LauncherError(title: "Mod 列表已变化", detail: "部分选择已不存在。",
                recoverySuggestionText: "刷新列表后重新选择。")
        }
        for index in mods.indices where ids.contains(mods[index].id) {
            mods[index].isEnabled = enabled
        }
        if enabled { mods = Self.dependencyOrdered(mods) }
        try saveState(for: mods)
        return mods
    }

    /// Compatibility entry point for callers importing exactly one new Mod.
    /// Collections and replacements must use the explicit preview/commit API.
    public func importMod(from sourceURL: URL) throws -> ModItem {
        let preview = try prepareImport(from: [sourceURL])
        defer { discardImport(preview) }
        guard preview.candidates.count == 1, let row = preview.candidates.first,
              row.conflict == .new else {
            throw LauncherError(title: "需要导入预览", detail: "检测到合集、无效资源或已有版本冲突。",
                recoverySuggestionText: "通过批量导入预览选择项目并确认替换。")
        }
        let installed = try commitImport(preview, selected: [row.id])
        guard let mod = installed.first(where: { $0.id == row.mod.id }) else {
            throw LauncherError(title: "未找到导入结果", detail: row.mod.id,
                recoverySuggestionText: "刷新 Mod 库后检查导入结果。")
        }
        return mod
    }

    public func deleteMod(_ mod: ModItem) throws {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: mod.folderPath)
        guard url.deletingLastPathComponent().standardizedFileURL.path == paths.modsLibraryDirectory.standardizedFileURL.path else {
            throw LauncherError(title: "Mod 不属于当前配置", detail: mod.folderPath, recoverySuggestionText: "刷新当前配置的 Mod 列表后重试。")
        }
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        let remaining = try loadMods()
        try saveState(for: remaining)
    }

    public func validate(mods: [ModItem], gameVersion: String? = nil) -> [ModValidationIssue] {
        var issues: [ModValidationIssue] = []
        let byID = Dictionary(mods.map { ($0.id.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let enabledMods = mods.filter(\.isEnabled)

        for mod in mods {
            if let gameVersion, let minimum = mod.manifest?.minimumGameVersion,
               ModVersion.compare(gameVersion, minimum) == .orderedAscending {
                issues.append(ModValidationIssue(modID: mod.id, severity: mod.isEnabled ? .error : .warning,
                    message: "游戏版本不足：当前 \(gameVersion)，要求 ≥ \(minimum)",
                    recoveryHint: "可保留已导入文件，但应禁用此 Mod，或切换至满足要求的游戏配置。"))
            } else if let gameVersion, let target = mod.manifest?.gameVersion,
                      mod.manifest?.minimumGameVersion == nil, ModVersion.compare(gameVersion, target) != .orderedSame {
                issues.append(ModValidationIssue(modID: mod.id, severity: .warning,
                    message: "Mod 声明游戏版本 \(target)，当前 \(gameVersion)，请确认兼容性。",
                    recoveryHint: "版本声明不是运行兼容性的证明。"))
            }
            if mod.manifest == nil {
                issues.append(ModValidationIssue(
                    modID: mod.id,
                    severity: .warning,
                    message: "未识别有效 Mod JSON 清单",
                    recoveryHint: "请确认 JSON 包含有效 id、名称或版本信息，并与 DLL/PCK 对应。"
                ))
            }
            if mod.dllFiles.isEmpty && mod.pckFiles.isEmpty {
                issues.append(ModValidationIssue(
                    modID: mod.id,
                    severity: .error,
                    message: "目录中未找到 .dll 或 .pck 资产",
                    recoveryHint: "该 Mod 无法生效，请重新下载完整压缩包。"
                ))
            }
        }

        for mod in enabledMods {
            let deps = mod.manifest?.dependencies ?? []
            for dep in deps {
                let normalizedDep = dep.lowercased()
                guard let target = byID[normalizedDep] else {
                    issues.append(ModValidationIssue(
                        modID: mod.id,
                        severity: .error,
                        message: "缺少前置依赖：\(dep)",
                        recoveryHint: "请先导入并启用 \(dep)，否则启动游戏时该 Mod 可能报错或被跳过。"
                    ))
                    continue
                }

                if let minimum = mod.manifest?.minimumDependencyVersions?[normalizedDep],
                   let comparison = ModVersion.compare(target.versionText, minimum), comparison == .orderedAscending {
                    issues.append(ModValidationIssue(
                        modID: mod.id, severity: .error,
                        message: "前置依赖 \(target.displayName) 版本不足：\(target.versionText) < \(minimum)",
                        recoveryHint: "请导入满足最低版本要求的前置 Mod。"
                    ))
                } else if let minimum = mod.manifest?.minimumDependencyVersions?[normalizedDep],
                          ModVersion.compare(target.versionText, minimum) == nil {
                    issues.append(ModValidationIssue(
                        modID: mod.id, severity: .warning,
                        message: "无法确认前置依赖 \(target.displayName) 是否满足 \(minimum)",
                        recoveryHint: "请手动确认依赖版本兼容性。"
                    ))
                }
                if !target.isEnabled {
                    issues.append(ModValidationIssue(
                        modID: mod.id,
                        severity: .error,
                        message: "前置依赖 \(target.displayName) 当前未启用",
                        recoveryHint: "请在 Mod 列表中启用 \(target.displayName)。"
                    ))
                } else if target.loadOrder > mod.loadOrder {
                    issues.append(ModValidationIssue(
                        modID: mod.id,
                        severity: .warning,
                        message: "前置依赖 \(target.displayName) 排在当前 Mod 之后",
                        recoveryHint: "建议将 \(target.displayName) 上移至 \(mod.displayName) 之前加载。"
                    ))
                }
            }
        }

        for cycleModID in detectCircularDependencies(in: enabledMods) {
            issues.append(ModValidationIssue(
                modID: cycleModID,
                severity: .error,
                message: "检测到循环依赖",
                recoveryHint: "请检查 mod_manifest.json 中的 dependencies，或先禁用冲突的 Mod。"
            ))
        }

        return issues
    }

    private func detectCircularDependencies(in enabledMods: [ModItem]) -> [String] {
        let map = Dictionary(enabledMods.map { ($0.id.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        var state: [String: Int] = [:] // 1 = visiting, 2 = visited
        var cyclicIDs: Set<String> = []

        func dfs(_ nodeKey: String) {
            state[nodeKey] = 1
            let deps = map[nodeKey]?.manifest?.dependencies.map { $0.lowercased() } ?? []
            for dep in deps where map[dep] != nil {
                if state[dep] == 1 {
                    if let original = map[nodeKey]?.id {
                        cyclicIDs.insert(original)
                    }
                } else if state[dep] == nil {
                    dfs(dep)
                }
            }
            state[nodeKey] = 2
        }

        for mod in enabledMods {
            let key = mod.id.lowercased()
            if state[key] == nil {
                dfs(key)
            }
        }
        return cyclicIDs.sorted()
    }

    private func inspectModDirectory(_ directory: URL, savedState: [String: PersistedModEntry]) -> ModItem {
        let items = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        let dllFiles = items.filter { $0.pathExtension.lowercased() == "dll" }.map(\.lastPathComponent).sorted()
        let pckFiles = items.filter { $0.pathExtension.lowercased() == "pck" }.map(\.lastPathComponent).sorted()
        // v0.113.1 reads any JSON manifest with a real id; prefer a manifest
        // whose id corresponds to the actual native DLL/PCK names.
        let assetNames = Set((dllFiles + pckFiles).map { ($0 as NSString).deletingPathExtension })
        let candidates = items.filter { $0.pathExtension.lowercased() == "json" }
            .compactMap { url in parseManifest(at: url).map { (url, $0) } }
            .sorted { lhs, rhs in
                func rank(_ pair: (URL, ModManifest)) -> Int {
                    if assetNames.contains(pair.1.id) && pair.0.deletingPathExtension().lastPathComponent == pair.1.id { return 0 }
                    if assetNames.contains(pair.1.id) { return 1 }
                    if pair.0.lastPathComponent == GameConstants.modManifestFileName { return 2 }
                    return 3
                }
                let l = rank(lhs), r = rank(rhs)
                return l == r ? lhs.0.lastPathComponent < rhs.0.lastPathComponent : l < r
            }
        let manifest = candidates.first?.1
        let modID = manifest?.id ?? directory.lastPathComponent
        let persisted = savedState[modID] ?? savedState[directory.lastPathComponent]

        return ModItem(
            id: modID,
            folderName: directory.lastPathComponent,
            folderPath: directory.path,
            manifest: manifest,
            dllFiles: dllFiles,
            pckFiles: pckFiles,
            isEnabled: persisted?.isEnabled ?? true,
            loadOrder: persisted?.loadOrder ?? Int.max,
            hasBundledPythonService: Self.hasPythonService(at: directory) ? true : nil
        )
    }

    func parseManifest(at url: URL) -> ModManifest? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= 1024 * 1024,
              let data = try? Data(contentsOf: url),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        guard let id = raw["id"] as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              id != ".", id != "..", !id.contains("/"), !id.contains("\\") else { return nil }
        // Ignore unrelated JSON (e.g. configuration or localization files).
        guard raw["name"] is String || raw["version"] is String || raw["has_dll"] is Bool || raw["has_pck"] is Bool else { return nil }
        let name = (raw["name"] as? String)
            ?? (raw["display_name"] as? String)
            ?? id
        let version = (raw["version"] as? String) ?? "0.0.0"
        let author = raw["author"] as? String
        let description = raw["description"] as? String
        let gameVersion = (raw["game_version"] as? String) ?? (raw["min_game_version"] as? String)
        let dependencies = parseDependencies(from: raw["dependencies"])
        var minimums: [String: String] = [:]
        for dependency in raw["dependencies"] as? [[String: Any]] ?? [] {
            if let id = (dependency["id"] as? String) ?? (dependency["mod_id"] as? String),
               let version = dependency["min_version"] as? String, !version.isEmpty {
                minimums[id.lowercased()] = version
            }
        }

        return ModManifest(
            id: id,
            name: name,
            version: version,
            author: author,
            description: description,
            dependencies: dependencies,
            gameVersion: gameVersion,
            minimumGameVersion: raw["min_game_version"] as? String,
            minimumDependencyVersions: minimums.isEmpty ? nil : minimums
        )
    }

    /// Recognize the common self-contained local Python server layout without
    /// running scripts, downloading packages, or interpreting arbitrary code.
    static func hasPythonService(at directory: URL) -> Bool {
        let server = directory.appendingPathComponent("server", isDirectory: true)
        guard let values = try? server.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isDirectory == true, values.isSymbolicLink != true,
              let files = try? FileManager.default.contentsOfDirectory(at: server,
                  includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) else { return false }
        let names = Set(files.filter {
            guard let v = try? $0.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
            return v.isRegularFile == true && v.isSymbolicLink != true
        }.map(\.lastPathComponent))
        return names.contains("requirements.txt") && names.contains("start_server.sh") &&
            names.contains(where: { $0.hasSuffix(".py") })
    }

    private func parseDependencies(from rawValue: Any?) -> [String] {
        if let strings = rawValue as? [String] {
            return strings.filter { !$0.isEmpty }
        }
        if let dicts = rawValue as? [[String: Any]] {
            return dicts.compactMap { ($0["id"] as? String) ?? ($0["mod_id"] as? String) }
        }
        return []
    }

    private func loadSavedState() -> [String: PersistedModEntry] {
        guard let data = try? Data(contentsOf: paths.modsConfigFile),
              let entries = try? JSONDecoder().decode([PersistedModEntry].self, from: data) else {
            return [:]
        }
        return Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

}
