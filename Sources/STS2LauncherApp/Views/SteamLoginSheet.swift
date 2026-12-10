import AppKit
import CoreImage.CIFilterBuiltins
import STS2LauncherCore
import SwiftUI

struct SteamLoginSheet: View {
    @Bindable var state: AppState
    @Environment(\.dismiss) private var dismiss

    enum AuthTab: String, CaseIterable, Identifiable {
        case qr = "扫码登录（推荐）"
        case credentials = "账号密码登录"
        var id: String { rawValue }
    }

    @State private var selectedTab: AuthTab = .qr
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var twoFactorCode: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "person.badge.key.fill")
                    .font(.title2)
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Steam 正版账号验证 (SteamKit2)")
                        .font(.headline)
                    Text("直接连接 Steam 服务器验证账号并确认 AppID \(GameConstants.steamAppID) 拥有权，凭据加密存储于 macOS 钥匙串。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Picker("登录方式", selection: $selectedTab) {
                ForEach(AuthTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: selectedTab) { _, newTab in
                state.cancelSteamLogin()
                state.steamAuthErrorText = nil
                if newTab == .qr {
                    state.startSteamQrLogin()
                }
            }

            if state.isDownloadingAuthDeps {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: state.authDepsDownloadFraction, total: 1.0)
                    Text(state.authDepsDownloadStatusText ?? "正在拉取 SteamKit2 运行组件…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(10)
                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }

            if let err = state.steamAuthErrorText {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(err)
                        .font(.callout)
                        .foregroundStyle(.red)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }

            GroupBox {
                if selectedTab == .qr {
                    qrTabContent
                } else {
                    credentialsTabContent
                }
            }

            HStack {
                if let status = state.steamAuthStatusText {
                    HStack(spacing: 6) {
                        if state.isSteamAuthInProgress {
                            ProgressView()
                                .controlSize(.small)
                        }
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("关闭") {
                    state.cancelSteamLogin()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 500)
        .onAppear {
            if let existing = state.configuration.steamAccount {
                username = existing.accountName
            }
            if selectedTab == .qr, state.steamQrChallengeURL == nil, !state.isSteamAuthInProgress {
                state.startSteamQrLogin()
            }
        }
        .onDisappear {
            state.cancelSteamLogin()
        }
    }

    private var qrTabContent: some View {
        VStack(spacing: 14) {
            if let url = state.steamQrChallengeURL, let qrImage = renderQRCode(from: url.absoluteString) {
                Image(nsImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 196, height: 196)
                    .padding(12)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                Text("请打开手机端 Steam App → 扫码确认登录")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("正在生成 Steam 登录二维码…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(height: 220)
            }

            HStack {
                Button("刷新二维码") {
                    state.startSteamQrLogin()
                }
                .disabled(state.isDownloadingAuthDeps)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(12)
    }

    private var credentialsTabContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Steam 用户名", text: $username)
                .textFieldStyle(.roundedBorder)
                .disabled(state.isSteamAuthInProgress)

            SecureField("密码（仅通过标准输入传给认证进程，不会落盘）", text: $password)
                .textFieldStyle(.roundedBorder)
                .disabled(state.isSteamAuthInProgress)

            if let prompt = state.steamTwoFactorPrompt {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Text(prompt.kind == .email
                         ? "邮箱验证码\(prompt.email.map { " (\($0))" } ?? "")"
                         : "Steam 手机令牌动态验证码")
                        .font(.callout.weight(.medium))
                    if prompt.previousIncorrect {
                        Text("上次输入的验证码无效，请重新输入。")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    HStack {
                        TextField("输入 5 位或 6 位验证码", text: $twoFactorCode)
                            .textFieldStyle(.roundedBorder)
                        Button("提交验证码") {
                            let code = twoFactorCode
                            twoFactorCode = ""
                            state.submitSteamTwoFactorCode(code)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            } else if let confirmMsg = state.steamMobileConfirmMessage {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(confirmMsg)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }

            HStack {
                Spacer()
                if state.isSteamAuthInProgress {
                    Button("取消") {
                        state.cancelSteamLogin()
                    }
                }
                Button("登录并验证拥有权") {
                    state.startSteamCredentialsLogin(username: username, password: password)
                }
                .buttonStyle(.borderedProminent)
                .disabled(
                    state.isSteamAuthInProgress
                        || state.isDownloadingAuthDeps
                        || username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || password.isEmpty
                )
            }
        }
        .padding(12)
    }

    private func renderQRCode(from text: String) -> NSImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"

        guard let outputImage = filter.outputImage else {
            return nil
        }
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: 200, height: 200))
    }
}
