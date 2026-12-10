import Foundation

public enum ModVersion {
    /// Compare ordinary numeric versions, accepting v-prefixes and trailing
    /// zero components. Do not guess the order of non-numeric prereleases.
    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        if lhs == rhs { return .orderedSame }
        func components(_ version: String) -> [Int]? {
            let value = version.lowercased().hasPrefix("v") ? String(version.dropFirst()) : version
            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            let numbers = parts.compactMap { part -> Int? in
                guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
                return Int(part)
            }
            return !parts.isEmpty && parts.count == numbers.count ? numbers : nil
        }
        guard let a = components(lhs), let b = components(rhs) else { return nil }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x < y ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}

public enum ModImportConflict: String, Sendable, Equatable {
    case new, sameVersion, update, downgrade, unknownVersion, duplicateID, folderCollision, invalidAssets
    public var selectable: Bool {
        self != .duplicateID && self != .folderCollision && self != .invalidAssets
    }
    public var label: String {
        switch self {
        case .new: "新 Mod"
        case .sameVersion: "同版本（默认跳过）"
        case .update: "可更新"
        case .downgrade: "降级"
        case .unknownVersion: "版本无法比较"
        case .duplicateID: "合集内 ID 重复"
        case .folderCollision: "目录或已安装 ID 冲突"
        case .invalidAssets: "清单声明的资源缺失"
        }
    }
}

public struct ModImportCandidate: Identifiable, Sendable {
    public let id: UUID
    public let mod: ModItem
    public let sourceName: String
    public let conflict: ModImportConflict
    public let installedVersion: String?
    fileprivate let staging: URL
    fileprivate let destination: String
}

public struct ModImportPreview: Identifiable, Sendable {
    public let id: UUID
    public let candidates: [ModImportCandidate]
    public let ignoredBackupCount: Int
    public let warnings: [String]
    fileprivate let root: URL
    fileprivate let library: URL
    fileprivate let baseline: [ModItem]

    public var defaultSelection: Set<UUID> {
        Set(candidates.filter { $0.conflict == .new }.map(\.id))
    }

    public func projectedMods(selected: Set<UUID>) -> [ModItem] {
        var mods = baseline
        for row in candidates where selected.contains(row.id) && row.conflict.selectable {
            var mod = row.mod
            if let i = mods.firstIndex(where: { $0.id.lowercased() == mod.id.lowercased() }) {
                mod.isEnabled = mods[i].isEnabled
                mod.loadOrder = mods[i].loadOrder
                mods[i] = mod
            } else {
                mod.loadOrder = mods.count
                mods.append(mod)
            }
        }
        return ModRepository.dependencyOrdered(mods)
    }
}

public extension ModRepository {
    /// Stable dependency-first order; existing order is retained wherever
    /// possible. Cycles remain visible to the normal validation layer.
    static func dependencyOrdered(_ mods: [ModItem]) -> [ModItem] {
        let byID = Dictionary(mods.enumerated().map { ($0.element.id.lowercased(), $0.offset) },
                              uniquingKeysWith: { first, _ in first })
        var visiting = Set<Int>(), visited = Set<Int>(), result: [ModItem] = []
        func visit(_ index: Int) {
            guard !visited.contains(index), visiting.insert(index).inserted else { return }
            for dependency in mods[index].manifest?.dependencies ?? [] {
                if let target = byID[dependency.lowercased()] { visit(target) }
            }
            visiting.remove(index)
            if visited.insert(index).inserted { result.append(mods[index]) }
        }
        for index in mods.indices { visit(index) }
        for index in result.indices { result[index].loadOrder = index }
        return result
    }

    /// Prepare copies in a hidden staging area. No installed Mod or enabled
    /// state is changed until the user explicitly commits the preview.
    func prepareImport(from sources: [URL], gameVersion: String? = nil) throws -> ModImportPreview {
        try paths.ensureDirectoriesExist()
        let fm = FileManager.default
        guard !sources.isEmpty, sources.count <= 50 else { throw importError("请选择 1–50 个目录或 ZIP。") }
        let library = paths.modsLibraryDirectory.standardizedFileURL
        guard try library.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw importError("Mod 库不能是符号链接。")
        }
        let baseline = try loadMods()
        let id = UUID()
        let root = library.appendingPathComponent(".import-" + id.uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var completed = false
        defer { if !completed { try? fm.removeItem(at: root) } }
        var discovered: [ScannedMod] = [], warnings: [String] = []
        var ignored = 0, entries = 0
        var copiedBytes: Int64 = 0
        var expandedArchiveBytes: Int64 = 0

        func isBackup(_ url: URL) -> Bool {
            let name = url.lastPathComponent.lowercased()
            return name.hasSuffix(".backup") || name.hasSuffix(".bak") || name.hasSuffix(".old") || name.hasSuffix("~")
        }

        func children(_ dir: URL) throws -> [URL] {
            try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                options: [.skipsHiddenFiles])
                .filter { $0.lastPathComponent != "__MACOSX" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }

        func scan(_ dir: URL, source: String, depth: Int) throws {
            guard depth <= 20 else { throw importError("目录嵌套超过 20 层。") }
            let list = try children(dir)
            entries += list.count
            guard entries <= 10000 else { throw importError("合集文件数量超过 10000。") }
            var files: [URL] = [], directories: [URL] = []
            for url in list {
                let v = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
                if isBackup(url) { ignored += 1; continue }
                guard v.isSymbolicLink != true else { warnings.append("已忽略符号链接：\(url.lastPathComponent)"); continue }
                if v.isDirectory == true { directories.append(url) }
                else if v.isRegularFile == true { files.append(url) }
            }
            let manifests = files.filter { $0.pathExtension.lowercased() == "json" }
                .compactMap { file in parseManifest(at: file).map { (file, $0) } }
            let grouped = Dictionary(grouping: manifests, by: { $0.1.id.lowercased() })
            for group in grouped.values.sorted(by: { $0[0].1.id < $1[0].1.id }) {
                let pair = group.sorted {
                    let a = $0.0.deletingPathExtension().lastPathComponent == $0.1.id
                    let b = $1.0.deletingPathExtension().lastPathComponent == $1.1.id
                    return a != b ? a : $0.0.lastPathComponent < $1.0.lastPathComponent
                }[0]
                let manifest = pair.1
                let base = manifest.id
                let raw = (try? JSONSerialization.jsonObject(with: Data(contentsOf: pair.0))) as? [String: Any]
                let dll = files.first { $0.lastPathComponent == base + ".dll" }
                let pck = files.first { $0.lastPathComponent == base + ".pck" }
                let valid = (dll != nil || pck != nil) &&
                    (raw?["has_dll"] as? Bool != true || dll != nil) &&
                    (raw?["has_pck"] as? Bool != true || pck != nil)
                let mixed = grouped.count > 1
                if mixed { warnings.append("混合目录 \(dir.lastPathComponent)：按清单 ID 拆分；无法归属的附属文件不自动导入。") }
                if group.count > 1 { warnings.append("\(manifest.id) 存在多个清单，优先使用同名清单；冲突清单不会复制。") }
                let selectedFiles: [URL]
                if mixed {
                    selectedFiles = files.filter { file in
                        file == pair.0 || (file.pathExtension.lowercased() != "json" &&
                            file.deletingPathExtension().lastPathComponent == base)
                    }
                } else {
                    // Preserve auxiliary resources, except alternative manifests.
                    let manifestURLs = Set(manifests.map { $0.0 })
                    selectedFiles = files.filter { !manifestURLs.contains($0) || $0 == pair.0 }
                }
                discovered.append(ScannedMod(manifest: manifest, root: dir, files: selectedFiles,
                    includeSubdirectories: !mixed, source: source + " / " + dir.lastPathComponent,
                    valid: valid))
            }
            for child in directories { try scan(child, source: source, depth: depth + 1) }
        }

        for (i, source) in sources.enumerated() {
            let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isSymbolicLink != true else { throw importError("不支持通过符号链接导入。") }
            if values.isDirectory == true {
                try scan(source, source: source.lastPathComponent, depth: 0)
            } else if values.isRegularFile == true && source.pathExtension.lowercased() == "zip" {
                guard let size = values.fileSize, size <= 1024 * 1024 * 1024 else { throw importError("ZIP 超过 1 GiB。") }
                let archive = root.appendingPathComponent("archive-\(i).zip")
                try fm.copyItem(at: source, to: archive)
                expandedArchiveBytes += try ModZipSafety.check(archive, normalizeWindowsPaths: true)
                guard expandedArchiveBytes <= 2 * 1024 * 1024 * 1024 else {
                    throw importError("所选 ZIP 的累计展开体积超过 2 GiB。")
                }
                let extraction = root.appendingPathComponent("source-\(i)", isDirectory: true)
                try SystemCommandRunner.extractZip(at: archive, to: extraction)
                try fm.removeItem(at: archive)
                try scan(extraction, source: source.lastPathComponent, depth: 0)
            } else {
                throw importError("仅支持目录和 ZIP：\(source.lastPathComponent)")
            }
        }
        guard !discovered.isEmpty else { throw importError("未发现带有效 JSON 清单的 STS2 Mod。") }
        guard discovered.count <= 500 else { throw importError("单次最多识别 500 个 Mod。") }
        let roots = Set(discovered.map { $0.root.standardizedFileURL.path })
        let duplicates = Dictionary(grouping: discovered, by: { $0.manifest.id.lowercased() })
        let installed = Dictionary(grouping: baseline, by: { $0.id.lowercased() })
        let libraryNames = try fm.contentsOfDirectory(atPath: library.path)
        var rows: [ModImportCandidate] = []
        var usedNames = Set<String>()
        func copy(_ source: URL, _ dest: URL) throws {
            let v = try source.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard v.isSymbolicLink != true, !isBackup(source) else { return }
            if v.isDirectory == true {
                guard !roots.contains(source.standardizedFileURL.path) else { return }
                try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                for child in try children(source) { try copy(child, dest.appendingPathComponent(child.lastPathComponent)) }
            } else if v.isRegularFile == true {
                copiedBytes += Int64(v.fileSize ?? 0)
                guard copiedBytes <= 2 * 1024 * 1024 * 1024 else { throw importError("导入资源总量超过 2 GiB。") }
                try fm.copyItem(at: source, to: dest)
            }
        }
        for scanned in discovered {
            let key = scanned.manifest.id.lowercased()
            let matches = installed[key] ?? []
            let existing = matches.first
            let sanitized = scanned.manifest.id.replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
            let folder = existing?.folderName ?? (sanitized.isEmpty || sanitized.hasPrefix(".") ? "mod-" + String(CompatibilityPackRepository.digest(Data(key.utf8)).prefix(16)) : sanitized)
            let conflict: ModImportConflict
            if (duplicates[key]?.count ?? 0) > 1 { conflict = .duplicateID }
            else if matches.count > 1 || (!usedNames.insert(folder.lowercased()).inserted) ||
                (existing == nil && libraryNames.contains(where: { $0.lowercased() == folder.lowercased() })) { conflict = .folderCollision }
            else if !scanned.valid { conflict = .invalidAssets }
            else if let existing {
                switch ModVersion.compare(scanned.manifest.version, existing.versionText) {
                case .orderedAscending: conflict = .downgrade
                case .orderedDescending: conflict = .update
                case .orderedSame: conflict = .sameVersion
                case nil: conflict = .unknownVersion
                }
            } else { conflict = .new }
            let rowID = UUID()
            let staged = root.appendingPathComponent("mod-" + rowID.uuidString, isDirectory: true)
            try fm.createDirectory(at: staged, withIntermediateDirectories: false)
            if conflict.selectable {
                for file in scanned.files { try copy(file, staged.appendingPathComponent(file.lastPathComponent)) }
                if scanned.includeSubdirectories {
                    for child in try children(scanned.root) {
                        if try child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                            try copy(child, staged.appendingPathComponent(child.lastPathComponent))
                        }
                    }
                }
            }
            let hasService = Self.hasPythonService(at: staged)
            let incompatible = gameVersion.flatMap { current in
                scanned.manifest.minimumGameVersion.flatMap { ModVersion.compare(current, $0) }
            } == .orderedAscending
            if hasService {
                warnings.append("\(scanned.manifest.id) 包含本地 Python 服务。已保留附属资源；导入不会执行脚本。启用前请确认来源、运行依赖及模型权重。")
            }
            if incompatible && existing == nil {
                warnings.append("\(scanned.manifest.id) 要求更高的游戏版本，新导入后默认禁用。")
            }
            let mod = ModItem(id: scanned.manifest.id, folderName: folder,
                folderPath: library.appendingPathComponent(folder).path, manifest: scanned.manifest,
                dllFiles: scanned.files.filter { $0.pathExtension.lowercased() == "dll" }.map(\.lastPathComponent).sorted(),
                pckFiles: scanned.files.filter { $0.pathExtension.lowercased() == "pck" }.map(\.lastPathComponent).sorted(),
                isEnabled: existing?.isEnabled ?? !incompatible, loadOrder: existing?.loadOrder ?? Int.max,
                hasBundledPythonService: hasService ? true : nil)
            rows.append(ModImportCandidate(id: rowID, mod: mod, sourceName: scanned.source,
                conflict: conflict, installedVersion: existing?.versionText, staging: staged, destination: folder))
        }
        completed = true
        return ModImportPreview(id: id, candidates: rows.sorted { $0.mod.id.localizedCaseInsensitiveCompare($1.mod.id) == .orderedAscending },
            ignoredBackupCount: ignored, warnings: Array(Set(warnings)).sorted(), root: root, library: library, baseline: baseline)
    }

    func discardImport(_ preview: ModImportPreview) {
        guard preview.library == paths.modsLibraryDirectory.standardizedFileURL,
              preview.root.deletingLastPathComponent().path == preview.library.path,
              preview.root.lastPathComponent == ".import-" + preview.id.uuidString else { return }
        // A failed rollback may still hold the only copy of an existing Mod.
        let remaining = (try? FileManager.default.contentsOfDirectory(atPath: preview.root.path)) ?? []
        guard !remaining.contains(where: { $0.hasPrefix("previous-") }) else { return }
        try? FileManager.default.removeItem(at: preview.root)
    }

    /// Replace only explicitly selected rows. Preserve old Mod files until all
    /// moves and the atomic enabled/order state save have succeeded.
    @discardableResult
    func commitImport(_ preview: ModImportPreview, selected: Set<UUID>) throws -> [ModItem] {
        let fm = FileManager.default
        let library = paths.modsLibraryDirectory.standardizedFileURL
        guard preview.library == library, try loadMods() == preview.baseline else {
            throw importError("Mod 库或启动配置已发生变化，请重新扫描。")
        }
        let rows = preview.candidates.filter { selected.contains($0.id) }
        guard !rows.isEmpty, rows.count == selected.count, rows.allSatisfy({ $0.conflict.selectable }) else {
            throw importError("请选择可导入的项目。")
        }
        // Catch folder-name collisions across rows before touching any files.
        guard Set(rows.map { $0.destination.lowercased() }).count == rows.count else { throw importError("选择的 Mod 目标目录冲突。") }
        var moved: [(target: URL, backup: URL?, staged: URL)] = []
        do {
            for row in rows {
                let target = library.appendingPathComponent(row.destination, isDirectory: true)
                guard target.deletingLastPathComponent().path == library.path,
                      row.staging.deletingLastPathComponent().path == preview.root.path,
                      try row.staging.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory == true,
                      try row.staging.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                    throw importError("临时导入目录不安全。")
                }
                let backup: URL?
                if fm.fileExists(atPath: target.path) {
                    guard row.conflict != .new,
                          try target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                        throw importError("目标 Mod 目录冲突。")
                    }
                    let old = preview.root.appendingPathComponent("previous-" + row.id.uuidString)
                    try fm.moveItem(at: target, to: old)
                    backup = old
                } else {
                    guard row.conflict == .new else { throw importError("旧 Mod 已不存在，请重新扫描。") }
                    backup = nil
                }
                do { try fm.moveItem(at: row.staging, to: target) }
                catch {
                    if let backup {
                        do { try fm.moveItem(at: backup, to: target) }
                        catch { throw importError("旧 Mod 恢复失败，备份保留在 \(backup.path)。") }
                    }
                    throw error
                }
                moved.append((target, backup, row.staging))
            }
            let ordered = preview.projectedMods(selected: selected)
            try saveState(for: ordered)
            // The persisted state and all directory moves have committed.
            // Cleanup must not trigger rollback after committing the state.
            try? fm.removeItem(at: preview.root)
            return ordered
        } catch {
            var failures: [String] = []
            for entry in moved.reversed() {
                do {
                    try fm.moveItem(at: entry.target, to: entry.staged)
                    if let backup = entry.backup { try fm.moveItem(at: backup, to: entry.target) }
                } catch { failures.append(entry.target.path) }
            }
            if !failures.isEmpty {
                throw importError("导入回滚未完成；请保留并检查 \(preview.root.path)：\(failures.joined(separator: ", "))")
            }
            throw error
        }
    }

    private func importError(_ detail: String) -> LauncherError {
        LauncherError(title: "Mod 合集导入失败", detail: detail, recoverySuggestionText: "检查合集内容、版本冲突或重新选择文件。")
    }
}

private struct ScannedMod {
    let manifest: ModManifest
    let root: URL
    let files: [URL]
    let includeSubdirectories: Bool
    let source: String
    let valid: Bool
}
