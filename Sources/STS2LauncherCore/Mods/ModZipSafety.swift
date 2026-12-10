import Foundation

/// Validate the central directory before handing a ZIP to the system extractor.
/// ZIP64, encrypted archives and special filesystem entries are deliberately
/// unsupported; the importer does not execute or load any supplied assembly.
enum ModZipSafety {
    @discardableResult
    /// When explicitly requested by the importer, normalize names in its
    /// private copy only, after validating BOTH directory and local headers.
    /// The original archive is never edited.
    static func check(_ url: URL, normalizeWindowsPaths: Bool = false) throws -> Int64 {
        func fail(_ message: String) -> LauncherError {
            LauncherError(title: "不安全或不支持的 Mod ZIP", detail: message,
                          recoverySuggestionText: "请使用普通 ZIP，或手动解压后选择 Mod 文件夹。")
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let length = values.fileSize, length >= 22, length <= 1024 * 1024 * 1024 else {
            throw fail("压缩包必须是普通文件，大小不超过 1 GiB。")
        }
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        func u16(_ p: Int) -> Int { Int(bytes[p]) | Int(bytes[p+1]) << 8 }
        func u32(_ p: Int) -> Int { u16(p) | u16(p+2) << 16 }
        func normalizedName(_ raw: Data) throws -> Data {
            if raw.contains(92) {
                guard normalizeWindowsPaths, String(data: raw, encoding: .utf8) != nil else {
                    throw fail("ZIP 包含不安全或编码不明确的 Windows 文件路径。")
                }
                return Data(raw.map { $0 == 92 ? 47 : $0 })
            }
            return raw
        }
        func validateName(_ raw: Data) throws -> String {
            let name = String(decoding: raw, as: UTF8.self)
            let pieces = name.split(separator: "/", omittingEmptySubsequences: false)
            let parts = name.hasSuffix("/") ? Array(pieces.dropLast()) : Array(pieces)
            guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  !raw.contains(92), !raw.contains(58), !raw.contains(where: { $0 < 32 || $0 == 127 }) else {
                throw fail("ZIP 包含不安全的文件路径。")
            }
            return name
        }
        func validateExtras(_ start: Int, _ length: Int, original: Data) throws {
            var p = start
            while p < start + length {
                guard p + 4 <= start + length else { throw fail("ZIP 扩展字段损坏。") }
                let type = u16(p), size = u16(p+2)
                p += 4
                guard p + size <= start + length else { throw fail("ZIP 扩展字段越界。") }
                // Unicode Path Extra Field may override the raw entry name.
                // Validate its path independently before extraction.
                if type == 0x7075 {
                    // The extra field contains a CRC of the original filename.
                    // Do not rewrite a name whose alternate representation
                    // could be interpreted differently by the extractor.
                    guard !original.contains(92) else { throw fail("暂不支持带 Unicode 路径扩展的 Windows 反斜杠 ZIP。") }
                    guard size >= 6, bytes[p] == 1 else { throw fail("ZIP Unicode 路径字段无效。") }
                    let alt = bytes.subdata(in: p+5..<p+size)
                    _ = try validateName(alt)
                    if let originalText = String(data: original, encoding: .utf8),
                       originalText != String(data: alt, encoding: .utf8) {
                        throw fail("ZIP Unicode 路径与原始文件名不一致。")
                    }
                }
                if type == 0x0001 { throw fail("暂不支持 ZIP64 扩展字段。") }
                p += size
            }
        }
        var end: Int?
        for p in stride(from: bytes.count - 22, through: max(0, bytes.count - 65557), by: -1) {
            if u32(p) == 0x06054b50 && p + 22 + u16(p+20) == bytes.count { end = p; break }
        }
        guard let e = end, u16(e+4) == 0, u16(e+6) == 0,
              u16(e+8) == u16(e+10), u16(e+10) <= 10000 else {
            throw fail("ZIP 目录缺失、分卷或文件数量超限。")
        }
        let count = u16(e+10), offset = u32(e+16), size = u32(e+12)
        guard offset <= e, size <= e - offset else { throw fail("ZIP 目录偏移无效。") }
        var p = offset, total: Int64 = 0
        var seen = Set<String>()
        var files = Set<String>()
        var directories = Set<String>()
        var rewrites: [(offset: Int, data: Data)] = []
        var localRanges: [Range<Int>] = []
        for _ in 0..<count {
            guard p + 46 <= offset + size, u32(p) == 0x02014b50 else { throw fail("ZIP 目录损坏。") }
            let flags = u16(p+8), method = u16(p+10), nameLength = u16(p+28)
            let extraLength = u16(p+30), commentLength = u16(p+32), local = u32(p+42)
            let next = p + 46 + nameLength + extraLength + commentLength
            guard next <= offset + size, nameLength > 0, nameLength <= 4096,
                  flags & 1 == 0, [0, 8].contains(method), u16(p+34) == 0 else {
                throw fail("ZIP 条目损坏、加密或使用不支持的压缩方式。")
            }
            let raw = bytes.subdata(in: p+46..<p+46+nameLength)
            // Legacy non-UTF8 Chinese file names are legal. Only ASCII path
            // separators and dot components matter for traversal validation.
            let normalized = try normalizedName(raw)
            _ = try validateName(normalized)
            try validateExtras(p+46+nameLength, extraLength, original: raw)
            // Use raw bytes for legacy names, avoiding false conflicts when
            // non-UTF8 bytes are replaced for display.
            let pathBytes = normalized.last == 47 ? Data(normalized.dropLast()) : normalized
            // A case-insensitive, Unicode-normalized key for each path
            // component; legacy bytes retain a separate representation.
            func componentKey(_ part: Data) -> String {
                if let text = String(data: part, encoding: .utf8) {
                    return "u:" + text.precomposedStringWithCanonicalMapping.lowercased()
                }
                return "b:" + part.map { String(format: "%02x", $0) }.joined()
            }
            let components = pathBytes.split(separator: 47).map { componentKey(Data($0)) }
            let key = components.joined(separator: "/")
            guard seen.insert(key).inserted else {
                throw fail("ZIP 包含重复文件路径。")
            }
            let mode = (u32(p+38) >> 16) & 0xf000
            guard [0, 0x8000, 0x4000].contains(mode) else { throw fail("ZIP 包含符号链接或特殊文件。") }
            let isDirectory = normalized.last == 47 || mode == 0x4000 || (u32(p+38) & 0x10) != 0
            for i in 1..<components.count {
                let parent = components.prefix(i).joined(separator: "/")
                guard !files.contains(parent) else { throw fail("ZIP 文件与目录路径冲突。") }
                directories.insert(parent)
            }
            if isDirectory {
                guard !files.contains(key) else { throw fail("ZIP 文件与目录路径冲突。") }
                directories.insert(key)
            } else {
                guard !directories.contains(key) else { throw fail("ZIP 文件与目录路径冲突。") }
                files.insert(key)
            }
            let expanded = u32(p+24), compressed = u32(p+20)
            total += Int64(expanded)
            guard total <= 2 * 1024 * 1024 * 1024, expanded <= 1024 * 1024 * 1024,
                  local + 30 <= offset, u32(local) == 0x04034b50,
                  u16(local+6) == flags, u16(local+8) == method, u16(local+26) == nameLength else {
                throw fail("ZIP 展开体积超限或本地文件头不一致。")
            }
            let payload = local + 30 + nameLength + u16(local+28)
            guard payload <= offset, compressed <= offset - payload,
                  bytes.subdata(in: local+30..<local+30+nameLength) == raw else {
                throw fail("ZIP 本地文件路径或数据边界不一致。")
            }
            try validateExtras(local+30+nameLength, u16(local+28), original: raw)
            localRanges.append(local..<payload+compressed)
            if normalized != raw {
                rewrites.append((p+46, normalized))
                rewrites.append((local+30, normalized))
            }
            p = next
        }
        guard p == offset + size else { throw fail("ZIP 中央目录长度不匹配。") }
        let ranges = localRanges.sorted { $0.lowerBound < $1.lowerBound }
        for (previous, next) in zip(ranges, ranges.dropFirst()) {
            guard previous.upperBound <= next.lowerBound else { throw fail("ZIP 本地文件条目重叠。") }
        }
        if !rewrites.isEmpty {
            // Path separators have identical byte length. Compressed bytes,
            // payload checksums and every offset remain unchanged.
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            for (offset, name) in rewrites {
                try handle.seek(toOffset: UInt64(offset))
                try handle.write(contentsOf: name)
            }
            try handle.synchronize()
        }
        return total
    }
}
