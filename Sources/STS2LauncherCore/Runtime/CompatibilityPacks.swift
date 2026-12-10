import CryptoKit
import Foundation

public struct CompatibilityTarget: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let gameVersion: String
    public let originalDllSHA256: String

    public init(id: String, gameVersion: String, originalDllSHA256: String) {
        self.id = id
        self.gameVersion = gameVersion
        self.originalDllSHA256 = originalDllSHA256
    }

    public func matches(_ payload: WindowsPayloadInfo) -> Bool {
        gameVersion == payload.releaseVersion
            && originalDllSHA256.lowercased() == payload.sts2DllSha256.lowercased()
    }

    // Verified import fingerprint of the current v0.113.1 payload.
    public static let current = CompatibilityTarget(
        id: "builtin-v0.113.1",
        gameVersion: "v0.113.1",
        originalDllSHA256: "62ecbe91093e1fa862de4329aac865209dcb297804caf0f0520d92d8c0b4a9c3"
    )
}

public struct CompatibilityManifest: Codable, Equatable, Sendable {
    public let schema: Int
    public let name: String
    public let revision: UInt64
    public let bridgeABI: Int
    public let target: CompatibilityTarget
    public let bridgeSHA256: String

    public init(name: String, revision: UInt64, target: CompatibilityTarget, bridgeSHA256: String) {
        self.schema = 1
        self.name = name
        self.revision = revision
        self.bridgeABI = 1
        self.target = target
        self.bridgeSHA256 = bridgeSHA256
    }
}

/// Signed manifest bytes are preserved exactly; the manifest authenticates the
/// complete Bridge DLL via SHA-256. No paths, archive extraction or game assets.
public struct SignedCompatibilityPack: Codable, Sendable {
    public let manifest: Data
    public let signature: Data
    public let bridge: Data

    public init(manifest: Data, signature: Data, bridge: Data) {
        self.manifest = manifest
        self.signature = signature
        self.bridge = bridge
    }
}

public struct InstalledCompatibilityPack: Sendable, Identifiable, Equatable {
    public let id: String
    public let manifest: CompatibilityManifest
    public let bridge: Data
}

public struct CompatibilityPackRepository: Sendable {
    public static let maxPackageBytes = 4 * 1024 * 1024
    public static let signatureDomain = Data("STS2-MAC-COMPAT-PACK-v1\n".utf8)
    public let paths: LauncherPaths

    public init(paths: LauncherPaths) { self.paths = paths }

    private var keyURL: URL { paths.compatibilityPacksDirectory.appendingPathComponent("trusted-ed25519.pub") }

    public static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    public var trustedKeyFingerprint: String? {
        guard let key = try? trustedKey() else { return nil }
        return Self.digest(key.rawRepresentation)
    }

    public func trustPublicKey(_ rawKey: Data) throws {
        _ = try Curve25519.Signing.PublicKey(rawRepresentation: rawKey)
        try FileManager.default.createDirectory(at: paths.compatibilityPacksDirectory, withIntermediateDirectories: true)
        try rawKey.write(to: keyURL, options: .atomic)
    }

    private func trustedKey() throws -> Curve25519.Signing.PublicKey {
        guard let bytes = try? Data(contentsOf: keyURL), bytes.count == 32 else {
            throw failure("未配置可信 Ed25519 发布公钥。")
        }
        return try Curve25519.Signing.PublicKey(rawRepresentation: bytes)
    }

    public func verify(_ data: Data) throws -> InstalledCompatibilityPack {
        guard data.count <= Self.maxPackageBytes else { throw failure("兼容包大小超限。") }
        let pack = try JSONDecoder().decode(SignedCompatibilityPack.self, from: data)
        let key = try trustedKey()
        guard pack.manifest.count <= 16384, pack.signature.count == 64,
              key.isValidSignature(pack.signature, for: Self.signatureDomain + pack.manifest) else {
            throw failure("兼容包签名无效。")
        }
        let manifest = try JSONDecoder().decode(CompatibilityManifest.self, from: pack.manifest)
        guard manifest.schema == 1, manifest.bridgeABI == 1,
              !manifest.name.isEmpty, manifest.name.count <= 100,
              manifest.revision > 0, !manifest.target.id.isEmpty,
              Self.isSHA256(manifest.target.originalDllSHA256),
              !manifest.target.gameVersion.isEmpty, !manifest.target.gameVersion.contains("*"),
              Self.isSHA256(manifest.bridgeSHA256),
              pack.bridge.count >= 2, pack.bridge.starts(with: [0x4d, 0x5a]),
              Self.digest(pack.bridge) == manifest.bridgeSHA256.lowercased() else {
            throw failure("兼容包格式、桥接 ABI 或 DLL 内容校验不通过。")
        }
        return InstalledCompatibilityPack(id: Self.digest(pack.manifest), manifest: manifest, bridge: pack.bridge)
    }

    @discardableResult
    public func install(_ data: Data) throws -> InstalledCompatibilityPack {
        let verified = try verify(data)
        try FileManager.default.createDirectory(at: paths.compatibilityPacksDirectory, withIntermediateDirectories: true)
        try data.write(to: fileURL(verified.id), options: .atomic)
        return verified
    }

    public func load(id: String) throws -> InstalledCompatibilityPack {
        guard Self.isSHA256(id) else { throw failure("无效兼容包 ID。") }
        let verified = try verify(Self.readPackage(at: fileURL(id)))
        guard verified.id == id else { throw failure("兼容包指纹不一致。") }
        return verified
    }

    public func list() -> [InstalledCompatibilityPack] {
        let files = (try? FileManager.default.contentsOfDirectory(at: paths.compatibilityPacksDirectory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? load(id: $0.deletingPathExtension().lastPathComponent) }
            .sorted {
                if $0.manifest.revision != $1.manifest.revision { return $0.manifest.revision > $1.manifest.revision }
                return $0.id < $1.id
            }
    }

    public func remove(id: String) throws {
        guard Self.isSHA256(id) else { throw failure("无效兼容包 ID。") }
        try FileManager.default.removeItem(at: fileURL(id))
    }

    public func matchingPack(id: String, payload: WindowsPayloadInfo) throws -> InstalledCompatibilityPack? {
        if id == CompatibilityTarget.current.id {
            guard CompatibilityTarget.current.matches(payload) else { throw failure("内置兼容目标与游戏版本或 DLL SHA 不匹配。") }
            return nil
        }
        let pack = try load(id: id)
        guard pack.manifest.target.matches(payload) else { throw failure("兼容包与游戏版本或原版 DLL SHA 不匹配。") }
        return pack
    }

    public static func readPackage(at url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= maxPackageBytes else {
            throw LauncherError(title: "无法读取兼容包", detail: "文件不存在或大小超限。", recoverySuggestionText: "选择有效签名兼容包。")
        }
        let data = try Data(contentsOf: url)
        guard data.count <= maxPackageBytes else {
            throw LauncherError(title: "无法读取兼容包", detail: "文件大小超限。", recoverySuggestionText: "选择有效签名兼容包。")
        }
        return data
    }

    /// Explicit user-requested HTTPS download. Verify before presenting an
    /// install confirmation; never modify the installed selection here.
    public func fetch(from url: URL) async throws -> Data {
        guard url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil else { throw failure("仅支持 HTTPS 发布地址。") }
        _ = try trustedKey()
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.url?.scheme?.lowercased() == "https",
              http.expectedContentLength <= Int64(Self.maxPackageBytes) else {
            throw failure("兼容包下载响应不符合要求。")
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < Self.maxPackageBytes else { throw failure("下载的兼容包大小超限。") }
            data.append(byte)
        }
        _ = try verify(data)
        return data
    }

    private func fileURL(_ id: String) -> URL {
        paths.compatibilityPacksDirectory.appendingPathComponent(id + ".json")
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    private func failure(_ detail: String) -> LauncherError {
        LauncherError(title: "兼容包验证失败", detail: detail, recoverySuggestionText: "使用与游戏匹配、由可信发布密钥签名的兼容包，或切换回内置目标。")
    }
}
