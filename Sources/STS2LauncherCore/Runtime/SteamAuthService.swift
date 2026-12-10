import Foundation

public enum SteamTwoFactorKind: String, Sendable, Equatable {
    case totp
    case email
}

public struct SteamTwoFactorPrompt: Sendable, Equatable {
    public let kind: SteamTwoFactorKind
    public let email: String?
    public let previousIncorrect: Bool

    public init(kind: SteamTwoFactorKind, email: String?, previousIncorrect: Bool) {
        self.kind = kind
        self.email = email
        self.previousIncorrect = previousIncorrect
    }
}

public enum SteamAuthEvent: Sendable, Equatable {
    case status(state: String, message: String)
    case qrChallenge(URL)
    case twoFactorRequired(SteamTwoFactorPrompt)
    case mobileConfirmationRequired(String)
    case completed(session: SteamAuthSession, secrets: SteamSecretCredentials)
}

public final class SteamAuthSessionHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var stdinHandle: FileHandle?
    private var isClosed = false

    public init() {}

    internal func attach(process: Process, stdinHandle: FileHandle) {
        lock.lock()
        self.process = process
        self.stdinHandle = stdinHandle
        let alreadyClosed = isClosed
        lock.unlock()

        if alreadyClosed {
            if process.isRunning {
                process.terminate()
            }
            try? stdinHandle.close()
        }
    }

    public func sendLine(_ line: String) {
        lock.lock()
        let handle = isClosed ? nil : stdinHandle
        lock.unlock()
        guard let handle, let data = (line + "\n").data(using: .utf8) else {
            return
        }
        try? handle.write(contentsOf: data)
    }

    public func submitTwoFactorCode(_ code: String) {
        let payload = ["code": code.trimmingCharacters(in: .whitespacesAndNewlines)]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return
        }
        sendLine(json)
    }

    public func cancel() {
        lock.lock()
        isClosed = true
        let proc = process
        let handle = stdinHandle
        stdinHandle = nil
        lock.unlock()

        try? handle?.close()
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}

public struct SteamAuthService: Sendable {
    public init() {}

    public func startQRLogin(
        bridgeRuntime: BridgeRuntimeInfo,
        handle: SteamAuthSessionHandle
    ) -> AsyncThrowingStream<SteamAuthEvent, Error> {
        startAuthProcess(
            subcommand: "login-qr",
            initialStdinLine: nil,
            bridgeRuntime: bridgeRuntime,
            handle: handle
        )
    }

    public func startCredentialsLogin(
        username: String,
        password: String,
        guardData: String?,
        bridgeRuntime: BridgeRuntimeInfo,
        handle: SteamAuthSessionHandle
    ) -> AsyncThrowingStream<SteamAuthEvent, Error> {
        var payload: [String: String] = [
            "username": username,
            "password": password
        ]
        if let guardData, !guardData.isEmpty {
            payload["guardData"] = guardData
        }
        let initialJSONLine: String?
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let line = String(data: data, encoding: .utf8) {
            initialJSONLine = line
        } else {
            initialJSONLine = nil
        }
        return startAuthProcess(
            subcommand: "login-credentials",
            initialStdinLine: initialJSONLine,
            bridgeRuntime: bridgeRuntime,
            handle: handle
        )
    }

    public func verifyOwnership(
        credentials: SteamSecretCredentials,
        bridgeRuntime: BridgeRuntimeInfo
    ) async throws -> SteamAuthSession {
        let payload: [String: Any] = [
            "accountName": credentials.accountName,
            "refreshToken": credentials.refreshToken
        ]
        let workspace = try prepareExecutionWorkspace(bridgeRuntime: bridgeRuntime)
        defer { try? FileManager.default.removeItem(at: workspace.directoryURL) }

        let proc = Process()
        proc.executableURL = workspace.executableURL
        proc.arguments = workspace.argumentsPrefix + ["verify"]
        proc.currentDirectoryURL = workspace.directoryURL

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        try proc.run()
        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        if var line = String(data: jsonData, encoding: .utf8) {
            line.append("\n")
            try? stdinPipe.fileHandleForWriting.write(contentsOf: Data(line.utf8))
        }
        try? stdinPipe.fileHandleForWriting.close()

        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        let lines = String(decoding: stdoutData, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map(String.init)

        for line in lines.reversed() {
            if let dict = parseJSONObject(line),
               (dict["event"] as? String) == "verified" {
                let ok = (dict["ok"] as? Bool) ?? false
                let account = (dict["accountName"] as? String) ?? credentials.accountName
                let steamId = parseUInt64(dict["steamId"])
                let personaName = (dict["personaName"] as? String) ?? account
                let ownsApp = (dict["ownsApp"] as? Bool) ?? false
                let errorMsg = dict["error"] as? String

                if !ok {
                    throw LauncherError(
                        title: "Steam 登录校验失败",
                        detail: errorMsg ?? "无法验证 Steam 凭据。",
                        recoverySuggestionText: "请重新登录 Steam 账号后重试。"
                    )
                }

                return SteamAuthSession(
                    accountName: account,
                    steamId: steamId,
                    personaName: personaName,
                    ownsApp: ownsApp,
                    verifiedAt: Date()
                )
            }
        }

        let stderrText = String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw LauncherError(
            title: "Steam 验证进程异常退出",
            detail: stderrText.isEmpty ? "退出码 \(proc.terminationStatus)" : stderrText,
            recoverySuggestionText: "请检查网络连接并确认已完成 SteamKit2 组件下载。"
        )
    }

    private func startAuthProcess(
        subcommand: String,
        initialStdinLine: String?,
        bridgeRuntime: BridgeRuntimeInfo,
        handle: SteamAuthSessionHandle
    ) -> AsyncThrowingStream<SteamAuthEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    let workspace = try prepareExecutionWorkspace(bridgeRuntime: bridgeRuntime)
                    defer { try? FileManager.default.removeItem(at: workspace.directoryURL) }

                    let proc = Process()
                    proc.executableURL = workspace.executableURL
                    proc.arguments = workspace.argumentsPrefix + [subcommand]
                    proc.currentDirectoryURL = workspace.directoryURL

                    let stdinPipe = Pipe()
                    let stdoutPipe = Pipe()
                    let stderrPipe = Pipe()
                    proc.standardInput = stdinPipe
                    proc.standardOutput = stdoutPipe
                    proc.standardError = stderrPipe

                    try proc.run()
                    handle.attach(process: proc, stdinHandle: stdinPipe.fileHandleForWriting)

                    if let initialStdinLine {
                        handle.sendLine(initialStdinLine)
                    }

                    let stdoutReader = stdoutPipe.fileHandleForReading
                    var completedSession: SteamAuthSession?
                    var pendingError: String?

                    for try await line in stdoutReader.bytes.lines {
                        if Task.isCancelled {
                            handle.cancel()
                            break
                        }

                        guard let dict = parseJSONObject(line),
                              let eventName = dict["event"] as? String else {
                            continue
                        }

                        switch eventName {
                        case "status":
                            let state = (dict["state"] as? String) ?? ""
                            let msg = (dict["message"] as? String) ?? ""
                            continuation.yield(.status(state: state, message: msg))
                        case "qr":
                            if let urlStr = dict["challengeUrl"] as? String,
                               let url = URL(string: urlStr) {
                                continuation.yield(.qrChallenge(url))
                            }
                        case "code_required":
                            let modeRaw = (dict["mode"] as? String) ?? "totp"
                            let kind = SteamTwoFactorKind(rawValue: modeRaw) ?? .totp
                            let email = dict["email"] as? String
                            let prevBad = (dict["previousIncorrect"] as? Bool) ?? false
                            continuation.yield(.twoFactorRequired(SteamTwoFactorPrompt(
                                kind: kind,
                                email: email,
                                previousIncorrect: prevBad
                            )))
                        case "confirm_mobile":
                            let msg = (dict["message"] as? String) ?? "请在手机 Steam App 中确认本次登录请求…"
                            continuation.yield(.mobileConfirmationRequired(msg))
                        case "success":
                            let account = (dict["accountName"] as? String) ?? ""
                            let steamId = parseUInt64(dict["steamId"])
                            let persona = (dict["personaName"] as? String) ?? account
                            let token = (dict["refreshToken"] as? String) ?? ""
                            let guardData = dict["guardData"] as? String
                            let ownsApp = (dict["ownsApp"] as? Bool) ?? false
                            let session = SteamAuthSession(
                                accountName: account,
                                steamId: steamId,
                                personaName: persona,
                                ownsApp: ownsApp,
                                verifiedAt: Date()
                            )
                            let secrets = SteamSecretCredentials(
                                accountName: account,
                                refreshToken: token,
                                guardData: guardData
                            )
                            completedSession = session
                            continuation.yield(.completed(session: session, secrets: secrets))
                        case "error":
                            pendingError = (dict["message"] as? String) ?? "Steam 登录失败。"
                        default:
                            break
                        }
                    }

                    let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()

                    if let pendingError {
                        throw LauncherError(
                            title: "Steam 登录失败",
                            detail: pendingError,
                            recoverySuggestionText: "请检查账号密码、令牌或网络连接后重试。"
                        )
                    }

                    if completedSession == nil {
                        let stderrText = String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        throw LauncherError(
                            title: "Steam 登录未完成",
                            detail: stderrText.isEmpty ? "认证进程已退出（退出码 \(proc.terminationStatus)）。" : stderrText,
                            recoverySuggestionText: "请重试登录，或检查网络连接。"
                        )
                    }

                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }

            continuation.onTermination = { _ in
                handle.cancel()
                task.cancel()
            }
        }
    }

    private struct ExecutionWorkspace {
        let directoryURL: URL
        let executableURL: URL
        let argumentsPrefix: [String]
    }

    private func prepareExecutionWorkspace(bridgeRuntime: BridgeRuntimeInfo) throws -> ExecutionWorkspace {
        guard let authBridgePath = bridgeRuntime.authBridgeDllPath,
              FileManager.default.fileExists(atPath: authBridgePath) else {
            throw LauncherError(
                title: "缺少 STS2AuthBridge.dll",
                detail: "BridgeRuntime 中未找到 STS2AuthBridge.dll。",
                recoverySuggestionText: "请重新运行 ./scripts/setup-bridge-runtime.sh 或重新构建发布包。"
            )
        }

        guard bridgeRuntime.hasSteamKitDeps else {
            throw LauncherError(
                title: "缺少 SteamKit2 认证组件",
                detail: "bridge-runtime/auth-deps/ 中缺少 SteamKit2.dll 或其托管依赖。",
                recoverySuggestionText: "请在设置或首页点击“下载 SteamKit2 组件”从 NuGet 获取。"
            )
        }

        let fm = FileManager.default
        let dotnetDirURL = URL(fileURLWithPath: bridgeRuntime.dotnetRuntimeDirPath, isDirectory: true)
        let hostfxrURL = dotnetDirURL.appendingPathComponent("libhostfxr.dylib")
        guard fm.fileExists(atPath: hostfxrURL.path) else {
            throw LauncherError(
                title: "缺少 .NET 9 libhostfxr.dylib",
                detail: "未在 \(dotnetDirURL.path) 中找到 libhostfxr.dylib。",
                recoverySuggestionText: "请确认 BridgeRuntime 的 .NET 9 运行时完整。"
            )
        }

        let workDir = fm.temporaryDirectory.appendingPathComponent("sts2-auth-run-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        if let dotnetItems = try? fm.contentsOfDirectory(at: dotnetDirURL, includingPropertiesForKeys: nil) {
            for item in dotnetItems {
                let linkURL = workDir.appendingPathComponent(item.lastPathComponent)
                try? fm.createSymbolicLink(at: linkURL, withDestinationURL: item)
            }
        }

        for depPath in bridgeRuntime.authDepsDllPaths {
            let depURL = URL(fileURLWithPath: depPath)
            let linkURL = workDir.appendingPathComponent(depURL.lastPathComponent)
            try? fm.createSymbolicLink(at: linkURL, withDestinationURL: depURL)
        }

        let authDllSrc = URL(fileURLWithPath: authBridgePath)
        let authDllLink = workDir.appendingPathComponent(GameConstants.authBridgeAssemblyFileName)
        try fm.createSymbolicLink(at: authDllLink, withDestinationURL: authDllSrc)

        let normalizedVersion = normalizeDotNetVersion(bridgeRuntime.dotnetVersion)
        let runtimeConfig: [String: Any] = [
            "runtimeOptions": [
                "tfm": "net9.0",
                "includedFrameworks": [
                    [
                        "name": "Microsoft.NETCore.App",
                        "version": normalizedVersion
                    ]
                ]
            ]
        ]
        let configData = try JSONSerialization.data(withJSONObject: runtimeConfig, options: [.prettyPrinted])
        let configURL = workDir.appendingPathComponent("STS2AuthBridge.runtimeconfig.json")
        try configData.write(to: configURL, options: .atomic)

        if let runnerPath = bridgeRuntime.dotnetRunnerPath,
           fm.isExecutableFile(atPath: runnerPath) {
            return ExecutionWorkspace(
                directoryURL: workDir,
                executableURL: URL(fileURLWithPath: runnerPath),
                argumentsPrefix: [hostfxrURL.path, authDllLink.path]
            )
        }

        let fallbackDotnet = ["/opt/homebrew/opt/dotnet@9/bin/dotnet", "/opt/homebrew/bin/dotnet", "/usr/local/bin/dotnet"]
            .first { fm.isExecutableFile(atPath: $0) }
        if let fallbackDotnet {
            return ExecutionWorkspace(
                directoryURL: workDir,
                executableURL: URL(fileURLWithPath: fallbackDotnet),
                argumentsPrefix: [authDllLink.path]
            )
        }

        throw LauncherError(
            title: "缺少 sts2-dotnet-runner",
            detail: "未找到原生 .NET 宿主启动器 sts2-dotnet-runner，也未检测到本机 dotnet CLI。",
            recoverySuggestionText: "请运行 ./bridge/native-stubs/build-native-stubs.sh 编译 sts2-dotnet-runner。"
        )
    }

    private func normalizeDotNetVersion(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ".")
        if parts.count >= 3 {
            return trimmed
        }
        if parts.count == 2 {
            return "\(trimmed).0"
        }
        return "9.0.0"
    }

    private func parseJSONObject(_ line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private func parseUInt64(_ raw: Any?) -> UInt64 {
        if let value = raw as? UInt64 {
            return value
        }
        if let value = raw as? Int64, value >= 0 {
            return UInt64(value)
        }
        if let value = raw as? NSNumber {
            return value.uint64Value
        }
        if let str = raw as? String, let parsed = UInt64(str) {
            return parsed
        }
        return 0
    }
}
