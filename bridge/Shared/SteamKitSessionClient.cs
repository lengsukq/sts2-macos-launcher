using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using SteamKit2;

namespace STS2SteamShared;

internal sealed record SteamVerificationOutcome(
    bool Success,
    string AccountName,
    ulong SteamId,
    string PersonaName,
    bool OwnsApp,
    string? ErrorMessage
);

/// <summary>
/// Shared SteamKit2 logon and PICS ownership verifier used by both the launcher auth helper
/// and the in-game runtime bridge. Connects to Steam CM servers via WebSocket/TLS using a
/// valid Steam refresh token and checks whether the account holds a license for AppID 2868840.
/// </summary>
internal static class SteamKitSessionClient
{
    public const uint SlayTheSpire2AppId = 2868840;
    private const int DefaultTimeoutMs = 25_000;

    public static async Task<SteamVerificationOutcome> VerifyOwnershipAsync(
        string accountName,
        string refreshToken,
        uint appId = SlayTheSpire2AppId,
        CancellationToken cancellationToken = default)
    {
        if (string.IsNullOrWhiteSpace(accountName) || string.IsNullOrWhiteSpace(refreshToken))
        {
            return new SteamVerificationOutcome(
                false,
                accountName ?? string.Empty,
                0,
                string.Empty,
                false,
                "Missing Steam account name or refresh token.");
        }

        var config = SteamConfiguration.Create(builder =>
            builder.WithProtocolTypes(ProtocolTypes.WebSocket));
        var client = new SteamClient(config);
        var callbacks = new CallbackManager(client);
        var steamUser = client.GetHandler<SteamUser>()
            ?? throw new InvalidOperationException("SteamUser handler unavailable.");
        var steamApps = client.GetHandler<SteamApps>()
            ?? throw new InvalidOperationException("SteamApps handler unavailable.");

        var connectedTcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var loggedOnTcs = new TaskCompletionSource<SteamUser.LoggedOnCallback>(TaskCreationOptions.RunContinuationsAsynchronously);
        var licenseTcs = new TaskCompletionSource<IReadOnlyList<SteamApps.LicenseListCallback.License>>(TaskCreationOptions.RunContinuationsAsynchronously);
        string personaName = accountName;
        var personaReady = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);

        callbacks.Subscribe<SteamClient.ConnectedCallback>(_ =>
        {
            connectedTcs.TrySetResult(true);
        });

        callbacks.Subscribe<SteamClient.DisconnectedCallback>(cb =>
        {
            if (!cb.UserInitiated)
            {
                connectedTcs.TrySetException(new InvalidOperationException("Disconnected from Steam CM while connecting."));
                loggedOnTcs.TrySetException(new InvalidOperationException("Disconnected from Steam CM during logon."));
            }
        });

        callbacks.Subscribe<SteamUser.LoggedOnCallback>(cb =>
        {
            loggedOnTcs.TrySetResult(cb);
        });

        callbacks.Subscribe<SteamUser.AccountInfoCallback>(cb =>
        {
            if (!string.IsNullOrWhiteSpace(cb.PersonaName))
            {
                personaName = cb.PersonaName;
                personaReady.TrySetResult(cb.PersonaName);
            }
        });

        callbacks.Subscribe<SteamApps.LicenseListCallback>(cb =>
        {
            licenseTcs.TrySetResult(cb.LicenseList);
        });

        using var cts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        cts.CancelAfter(DefaultTimeoutMs);

        var pumpRunning = true;
        var pumpThread = new Thread(() =>
        {
            while (pumpRunning && !cts.IsCancellationRequested)
            {
                try
                {
                    callbacks.RunWaitCallbacks(TimeSpan.FromMilliseconds(100));
                }
                catch
                {
                    // Ignore transient callback pump exit during shutdown.
                }
            }
        })
        {
            IsBackground = true,
            Name = "STS2SteamKitVerifyPump"
        };
        pumpThread.Start();

        try
        {
            client.Connect();
            await connectedTcs.Task.WaitAsync(cts.Token).ConfigureAwait(false);

            steamUser.LogOn(new SteamUser.LogOnDetails
            {
                Username = accountName.Trim(),
                AccessToken = refreshToken.Trim(),
                ShouldRememberPassword = true
            });

            var logonResult = await loggedOnTcs.Task.WaitAsync(cts.Token).ConfigureAwait(false);
            if (logonResult.Result != EResult.OK)
            {
                return new SteamVerificationOutcome(
                    false,
                    accountName,
                    0,
                    string.Empty,
                    false,
                    $"Steam logon rejected: {logonResult.Result} ({logonResult.ExtendedResult}).");
            }

            ulong steamId = logonResult.ClientSteamID?.ConvertToUInt64() ?? 0;

            // Give AccountInfoCallback and LicenseListCallback a brief window to arrive right after LogOn.
            var infoWait = Task.WhenAny(personaReady.Task, Task.Delay(1500, cts.Token));
            var licenseWait = Task.WhenAny(licenseTcs.Task, Task.Delay(4000, cts.Token));
            await Task.WhenAll(infoWait, licenseWait).ConfigureAwait(false);

            bool ownsApp = await CheckAppOwnershipAsync(
                steamApps,
                appId,
                licenseTcs.Task.IsCompletedSuccessfully ? licenseTcs.Task.Result : Array.Empty<SteamApps.LicenseListCallback.License>(),
                cts.Token).ConfigureAwait(false);

            return new SteamVerificationOutcome(
                true,
                accountName,
                steamId,
                personaName,
                ownsApp,
                ownsApp ? null : $"Steam account '{accountName}' does not appear to own AppID {appId}.");
        }
        catch (OperationCanceledException)
        {
            return new SteamVerificationOutcome(
                false,
                accountName,
                0,
                string.Empty,
                false,
                "Timed out communicating with Steam servers.");
        }
        catch (Exception ex)
        {
            return new SteamVerificationOutcome(
                false,
                accountName,
                0,
                string.Empty,
                false,
                ex.Message);
        }
        finally
        {
            pumpRunning = false;
            try
            {
                client.Disconnect();
            }
            catch
            {
                // Best effort disconnect.
            }
        }
    }

    private static async Task<bool> CheckAppOwnershipAsync(
        SteamApps steamApps,
        uint appId,
        IReadOnlyList<SteamApps.LicenseListCallback.License> licenses,
        CancellationToken cancellationToken)
    {
        var tokenResult = await steamApps.PICSGetAccessTokens(appId, null).ToTask().WaitAsync(cancellationToken).ConfigureAwait(false);
        if (tokenResult.AppTokens.ContainsKey(appId) && !tokenResult.AppTokensDenied.Contains(appId))
        {
            return true;
        }

        if (licenses.Count == 0)
        {
            return false;
        }

        var packageRequests = licenses
            .Where(l => l.PackageID != 0)
            .GroupBy(l => l.PackageID)
            .Select(g => new SteamApps.PICSRequest(g.Key, g.First().AccessToken))
            .ToList();

        const int batchSize = 50;
        for (int offset = 0; offset < packageRequests.Count; offset += batchSize)
        {
            var batch = packageRequests.Skip(offset).Take(batchSize).ToList();
            var productJob = steamApps.PICSGetProductInfo(Array.Empty<SteamApps.PICSRequest>(), batch, metaDataOnly: false);
            var productResults = await productJob.ToTask().WaitAsync(cancellationToken).ConfigureAwait(false);
            if (productResults.Results is null)
            {
                continue;
            }
            foreach (var callback in productResults.Results)
            {
                foreach (var pkg in callback.Packages.Values)
                {
                    var appIdsNode = pkg.KeyValues["appids"];
                    if (appIdsNode == KeyValue.Invalid || appIdsNode.Children is null)
                    {
                        continue;
                    }

                    foreach (var child in appIdsNode.Children)
                    {
                        if (uint.TryParse(child.Value, out uint childAppId) && childAppId == appId)
                        {
                            return true;
                        }
                    }
                }
            }
        }

        return false;
    }
}
