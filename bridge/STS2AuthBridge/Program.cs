using System;
using System.Collections.Generic;
using System.IO;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using SteamKit2;
using SteamKit2.Authentication;
using STS2SteamShared;

namespace STS2AuthBridge;

internal static class Program
{
    private static readonly object OutputLock = new();

    public static async Task<int> Main(string[] args)
    {
        if (args.Length == 0)
        {
            EmitError("Missing subcommand (login-qr | login-credentials | verify).");
            return 2;
        }

        using var cts = new CancellationTokenSource();
        Console.CancelKeyPress += (_, e) =>
        {
            e.Cancel = true;
            cts.Cancel();
        };

        try
        {
            string command = args[0].Trim().ToLowerInvariant();
            return command switch
            {
                "login-qr" => await RunQrLoginAsync(cts.Token).ConfigureAwait(false),
                "login-credentials" => await RunCredentialsLoginAsync(cts.Token).ConfigureAwait(false),
                "verify" => await RunVerifyAsync(cts.Token).ConfigureAwait(false),
                _ => UnknownCommand(command)
            };
        }
        catch (OperationCanceledException)
        {
            EmitError("Operation cancelled.");
            return 130;
        }
        catch (Exception ex)
        {
            EmitError(ex.Message);
            return 1;
        }
    }

    private static int UnknownCommand(string command)
    {
        EmitError($"Unknown subcommand: {command}");
        return 2;
    }

    private static async Task<int> RunQrLoginAsync(CancellationToken cancellationToken)
    {
        using var session = new AuthClientSession();
        await session.ConnectAsync(cancellationToken).ConfigureAwait(false);

        EmitEvent(new Dictionary<string, object?>
        {
            ["event"] = "status",
            ["state"] = "starting_qr",
            ["message"] = "正在向 Steam 请求登录二维码…"
        });

        var authSession = await session.Client.Authentication.BeginAuthSessionViaQRAsync(new AuthSessionDetails
        {
            DeviceFriendlyName = "STS2MacLauncher (macOS)",
            IsPersistentSession = true
        }).WaitAsync(cancellationToken).ConfigureAwait(false);

        authSession.ChallengeURLChanged = () =>
        {
            EmitEvent(new Dictionary<string, object?>
            {
                ["event"] = "qr",
                ["challengeUrl"] = authSession.ChallengeURL
            });
        };

        EmitEvent(new Dictionary<string, object?>
        {
            ["event"] = "qr",
            ["challengeUrl"] = authSession.ChallengeURL
        });
        EmitEvent(new Dictionary<string, object?>
        {
            ["event"] = "status",
            ["state"] = "waiting_scan",
            ["message"] = "请使用手机 Steam App 扫描二维码并确认登录。"
        });

        AuthPollResult pollResult = await authSession.PollingWaitForResultAsync(cancellationToken).ConfigureAwait(false);
        return await FinalizeAuthAsync(
            pollResult.AccountName,
            pollResult.RefreshToken,
            pollResult.NewGuardData,
            cancellationToken).ConfigureAwait(false);
    }

    private static async Task<int> RunCredentialsLoginAsync(CancellationToken cancellationToken)
    {
        JsonElement input = await ReadInputJsonAsync(cancellationToken).ConfigureAwait(false);
        string username = input.TryGetProperty("username", out var u) ? u.GetString() ?? string.Empty : string.Empty;
        string password = input.TryGetProperty("password", out var p) ? p.GetString() ?? string.Empty : string.Empty;
        string? guardData = input.TryGetProperty("guardData", out var g) && g.ValueKind == JsonValueKind.String
            ? g.GetString()
            : null;

        if (string.IsNullOrWhiteSpace(username) || string.IsNullOrEmpty(password))
        {
            EmitError("Username and password are required.");
            return 2;
        }

        using var session = new AuthClientSession();
        await session.ConnectAsync(cancellationToken).ConfigureAwait(false);

        EmitEvent(new Dictionary<string, object?>
        {
            ["event"] = "status",
            ["state"] = "authenticating",
            ["message"] = $"正在向 Steam 验证账号 {username}…"
        });

        var authenticator = new StdinJsonAuthenticator(session, cancellationToken);
        var authSession = await session.Client.Authentication.BeginAuthSessionViaCredentialsAsync(new AuthSessionDetails
        {
            Username = username.Trim(),
            Password = password,
            DeviceFriendlyName = "STS2MacLauncher (macOS)",
            IsPersistentSession = true,
            GuardData = guardData,
            Authenticator = authenticator
        }).WaitAsync(cancellationToken).ConfigureAwait(false);

        AuthPollResult pollResult = await authSession.PollingWaitForResultAsync(cancellationToken).ConfigureAwait(false);
        string? resolvedGuardData = pollResult.NewGuardData ?? guardData;

        return await FinalizeAuthAsync(
            pollResult.AccountName,
            pollResult.RefreshToken,
            resolvedGuardData,
            cancellationToken).ConfigureAwait(false);
    }

    private static async Task<int> RunVerifyAsync(CancellationToken cancellationToken)
    {
        JsonElement input = await ReadInputJsonAsync(cancellationToken).ConfigureAwait(false);
        string accountName = input.TryGetProperty("accountName", out var a) ? a.GetString() ?? string.Empty : string.Empty;
        string refreshToken = input.TryGetProperty("refreshToken", out var t) ? t.GetString() ?? string.Empty : string.Empty;

        SteamVerificationOutcome outcome = await SteamKitSessionClient.VerifyOwnershipAsync(
            accountName,
            refreshToken,
            SteamKitSessionClient.SlayTheSpire2AppId,
            cancellationToken).ConfigureAwait(false);

        EmitEvent(new Dictionary<string, object?>
        {
            ["event"] = "verified",
            ["ok"] = outcome.Success,
            ["accountName"] = outcome.AccountName,
            ["steamId"] = outcome.SteamId,
            ["personaName"] = outcome.PersonaName,
            ["ownsApp"] = outcome.OwnsApp,
            ["error"] = outcome.ErrorMessage
        });

        return outcome.Success && outcome.OwnsApp ? 0 : 1;
    }

    private static async Task<int> FinalizeAuthAsync(
        string accountName,
        string refreshToken,
        string? guardData,
        CancellationToken cancellationToken)
    {
        EmitEvent(new Dictionary<string, object?>
        {
            ["event"] = "status",
            ["state"] = "verifying_ownership",
            ["message"] = "登录成功，正在校验 AppID 2868840（杀戮尖塔2）正版拥有权…"
        });

        SteamVerificationOutcome outcome = await SteamKitSessionClient.VerifyOwnershipAsync(
            accountName,
            refreshToken,
            SteamKitSessionClient.SlayTheSpire2AppId,
            cancellationToken).ConfigureAwait(false);

        if (!outcome.Success)
        {
            EmitError(outcome.ErrorMessage ?? "Failed to verify Steam logon after authentication.");
            return 1;
        }

        EmitEvent(new Dictionary<string, object?>
        {
            ["event"] = "success",
            ["accountName"] = outcome.AccountName,
            ["steamId"] = outcome.SteamId,
            ["personaName"] = outcome.PersonaName,
            ["refreshToken"] = refreshToken,
            ["guardData"] = guardData,
            ["ownsApp"] = outcome.OwnsApp,
            ["verifiedAt"] = DateTimeOffset.UtcNow.ToString("O"),
            ["error"] = outcome.ErrorMessage
        });

        return outcome.OwnsApp ? 0 : 3;
    }

    private static async Task<JsonElement> ReadInputJsonAsync(CancellationToken cancellationToken)
    {
        string? line = await Console.In.ReadLineAsync(cancellationToken).ConfigureAwait(false);
        if (string.IsNullOrWhiteSpace(line))
        {
            throw new InvalidOperationException("Expected JSON payload on stdin.");
        }

        using var doc = JsonDocument.Parse(line);
        return doc.RootElement.Clone();
    }

    internal static void EmitEvent(Dictionary<string, object?> payload)
    {
        string json = JsonSerializer.Serialize(payload);
        lock (OutputLock)
        {
            Console.Out.WriteLine(json);
            Console.Out.Flush();
        }
    }

    private static void EmitError(string message)
    {
        EmitEvent(new Dictionary<string, object?>
        {
            ["event"] = "error",
            ["message"] = message
        });
    }

    private sealed class AuthClientSession : IDisposable
    {
        private readonly CallbackManager _callbacks;
        private readonly ManualResetEventSlim _connectedGate = new(false);
        private volatile bool _pumpRunning = true;
        private volatile bool _needsReconnect;

        public SteamClient Client { get; }

        public AuthClientSession()
        {
            var config = SteamConfiguration.Create(b => b.WithProtocolTypes(ProtocolTypes.WebSocket));
            Client = new SteamClient(config);
            _callbacks = new CallbackManager(Client);

            _callbacks.Subscribe<SteamClient.ConnectedCallback>(_ =>
            {
                _needsReconnect = false;
                _connectedGate.Set();
            });
            _callbacks.Subscribe<SteamClient.DisconnectedCallback>(cb =>
            {
                if (!cb.UserInitiated)
                {
                    _needsReconnect = true;
                }
            });

            var pumpThread = new Thread(() =>
            {
                while (_pumpRunning)
                {
                    try
                    {
                        _callbacks.RunWaitCallbacks(TimeSpan.FromMilliseconds(100));
                    }
                    catch
                    {
                        // Ignore during teardown.
                    }
                }
            })
            {
                IsBackground = true,
                Name = "STS2SteamAuthPump"
            };
            pumpThread.Start();
        }

        public async Task ConnectAsync(CancellationToken cancellationToken)
        {
            _connectedGate.Reset();
            Client.Connect();

            using var timeoutCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            timeoutCts.CancelAfter(TimeSpan.FromSeconds(15));
            while (!_connectedGate.IsSet)
            {
                timeoutCts.Token.ThrowIfCancellationRequested();
                await Task.Delay(50, timeoutCts.Token).ConfigureAwait(false);
            }
        }

        public async Task EnsureConnectedAsync(CancellationToken cancellationToken)
        {
            if (_needsReconnect || !Client.IsConnected)
            {
                await ConnectAsync(cancellationToken).ConfigureAwait(false);
            }
        }

        public void Dispose()
        {
            _pumpRunning = false;
            try
            {
                Client.Disconnect();
            }
            catch
            {
                // Best effort disconnect.
            }
            _connectedGate.Dispose();
        }
    }

    private sealed class StdinJsonAuthenticator : IAuthenticator
    {
        private readonly AuthClientSession _session;
        private readonly CancellationToken _cancellationToken;

        public StdinJsonAuthenticator(AuthClientSession session, CancellationToken cancellationToken)
        {
            _session = session;
            _cancellationToken = cancellationToken;
        }

        public Task<string> GetDeviceCodeAsync(bool previousCodeWasIncorrect)
        {
            return PromptCodeAsync("totp", null, previousCodeWasIncorrect);
        }

        public Task<string> GetEmailCodeAsync(string email, bool previousCodeWasIncorrect)
        {
            return PromptCodeAsync("email", email, previousCodeWasIncorrect);
        }

        public Task<bool> AcceptDeviceConfirmationAsync()
        {
            EmitEvent(new Dictionary<string, object?>
            {
                ["event"] = "confirm_mobile",
                ["message"] = "请在手机 Steam App 中确认本次登录请求…"
            });
            return Task.FromResult(true);
        }

        private async Task<string> PromptCodeAsync(string mode, string? email, bool previousCodeWasIncorrect)
        {
            EmitEvent(new Dictionary<string, object?>
            {
                ["event"] = "code_required",
                ["mode"] = mode,
                ["email"] = email,
                ["previousIncorrect"] = previousCodeWasIncorrect
            });

            string? line = await Console.In.ReadLineAsync(_cancellationToken).ConfigureAwait(false);
            if (string.IsNullOrWhiteSpace(line))
            {
                throw new OperationCanceledException("No verification code provided.");
            }

            string code;
            try
            {
                using var doc = JsonDocument.Parse(line);
                code = doc.RootElement.TryGetProperty("code", out var c)
                    ? c.GetString() ?? string.Empty
                    : line.Trim();
            }
            catch
            {
                code = line.Trim();
            }

            await _session.EnsureConnectedAsync(_cancellationToken).ConfigureAwait(false);
            return code.Trim();
        }
    }
}
