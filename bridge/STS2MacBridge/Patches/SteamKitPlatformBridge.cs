using System;
using System.IO;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Threading.Tasks;
using HarmonyLib;
using STS2SteamShared;

namespace STS2MacBridge.Patches;

/// <summary>
/// Replaces desktop Steam.app IPC initialization with live SteamKit2 authentication
/// and AppID 2868840 ownership verification ONLY when the launcher provides an
/// ephemeral SteamKit2 session file (STS2_BRIDGE_STEAM_AUTH_FILE).
/// Never bypasses authentication or ownership checks: if Steam CM verification fails
/// or the account does not own AppID 2868840, initialization returns false.
/// The test-only skip in TestSteamSkipBridge is mutually exclusive: when
/// STS2_BRIDGE_SKIP_STEAM_VERIFICATION=1 this bridge does not register at all
/// and the auth session file is never read here.
/// </summary>
internal static class SteamKitPlatformBridge
{
    private const string EnvSteamAuthFile = "STS2_BRIDGE_STEAM_AUTH_FILE";
    private const string TypeNGame = "MegaCrit.Sts2.Core.Nodes.NGame";
    private const string TypePlatformUtil = "MegaCrit.Sts2.Core.Platform.PlatformUtil";

    private const BindingFlags AnyMember =
        BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance | BindingFlags.Static;

    private static string? _authFilePath;
    private static ulong _verifiedSteamId;
    private static string? _verifiedPersonaName;

    public static void RegisterIfConfigured(Harmony harmony, Assembly sts2Assembly)
    {
        if (TestSteamSkipBridge.IsSkipRequested())
        {
            return;
        }

        string? authFile = Environment.GetEnvironmentVariable(EnvSteamAuthFile);
        if (string.IsNullOrWhiteSpace(authFile) || !File.Exists(authFile))
        {
            return;
        }

        _authFilePath = authFile;

        Type? nGameType = sts2Assembly.GetType(TypeNGame, throwOnError: false);
        MethodInfo? initPlatform = nGameType?.GetMethod("InitializePlatform", AnyMember);
        if (initPlatform is null)
        {
            Console.Error.WriteLine("[STS2MacBridge] NGame.InitializePlatform not found; cannot attach SteamKit2 verification.");
            return;
        }

        MethodInfo prefix = typeof(SteamKitPlatformBridge).GetMethod(
            nameof(InitializePlatformPrefix),
            BindingFlags.NonPublic | BindingFlags.Static)!;
        harmony.Patch(initPlatform, prefix: new HarmonyMethod(prefix));
        Console.WriteLine("[STS2MacBridge] Hooked NGame.InitializePlatform for live SteamKit2 ownership verification.");

        Type? platformUtilType = sts2Assembly.GetType(TypePlatformUtil, throwOnError: false);
        if (platformUtilType is not null)
        {
            MethodInfo? getPlayerName = platformUtilType.GetMethod("GetPlayerName", AnyMember);
            MethodInfo? getPlayerNameRaw = platformUtilType.GetMethod("GetPlayerNameRaw", AnyMember);
            MethodInfo namePrefix = typeof(SteamKitPlatformBridge).GetMethod(
                nameof(GetPlayerNamePrefix),
                BindingFlags.NonPublic | BindingFlags.Static)!;

            if (getPlayerName is not null)
            {
                harmony.Patch(getPlayerName, prefix: new HarmonyMethod(namePrefix));
            }
            if (getPlayerNameRaw is not null)
            {
                harmony.Patch(getPlayerNameRaw, prefix: new HarmonyMethod(namePrefix));
            }
        }
    }

    private static bool InitializePlatformPrefix(ref Task<bool> __result)
    {
        string? authFile = _authFilePath;
        if (string.IsNullOrWhiteSpace(authFile))
        {
            return true;
        }

        __result = VerifyLiveSessionAsync(authFile);
        return false;
    }

    private static bool GetPlayerNamePrefix(ulong playerId, ref string __result)
    {
        string? persona = _verifiedPersonaName;
        if (string.IsNullOrWhiteSpace(persona))
        {
            return true;
        }

        if (playerId == 1 || (_verifiedSteamId != 0 && playerId == _verifiedSteamId))
        {
            __result = persona;
            return false;
        }

        return true;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    private static async Task<bool> VerifyLiveSessionAsync(string authFilePath)
    {
        string accountName = string.Empty;
        string refreshToken = string.Empty;

        try
        {
            if (!File.Exists(authFilePath))
            {
                Console.Error.WriteLine("[STS2MacBridge] SteamKit2 auth session file missing at initialization.");
                return false;
            }

            string rawJson = await File.ReadAllTextAsync(authFilePath).ConfigureAwait(false);
            using var doc = JsonDocument.Parse(rawJson);
            accountName = doc.RootElement.TryGetProperty("accountName", out var a) ? a.GetString() ?? string.Empty : string.Empty;
            refreshToken = doc.RootElement.TryGetProperty("refreshToken", out var t) ? t.GetString() ?? string.Empty : string.Empty;
        }
        catch (Exception ex)
        {
            Console.Error.WriteLine($"[STS2MacBridge] Failed reading SteamKit2 session payload: {ex.Message}");
            return false;
        }
        finally
        {
            try
            {
                if (File.Exists(authFilePath))
                {
                    File.Delete(authFilePath);
                }
            }
            catch
            {
                // Best effort immediate cleanup of ephemeral token file.
            }
        }

        Console.WriteLine($"[STS2MacBridge] Verifying SteamKit2 session and AppID {SteamKitSessionClient.SlayTheSpire2AppId} ownership for '{accountName}'...");
        Console.Out.Flush();

        SteamVerificationOutcome outcome = await SteamKitSessionClient.VerifyOwnershipAsync(
            accountName,
            refreshToken,
            SteamKitSessionClient.SlayTheSpire2AppId).ConfigureAwait(false);

        if (!outcome.Success || !outcome.OwnsApp)
        {
            Console.Error.WriteLine(
                $"[STS2MacBridge] SteamKit2 verification rejected launch: {outcome.ErrorMessage ?? "Account does not own AppID 2868840."}");
            Console.Error.Flush();
            Environment.Exit(1);
            return false;
        }

        _verifiedSteamId = outcome.SteamId;
        _verifiedPersonaName = outcome.PersonaName;
        Console.WriteLine(
            $"[STS2MacBridge] SteamKit2 verified account '{outcome.AccountName}' (SteamID={outcome.SteamId}, Persona='{outcome.PersonaName}', AppID={SteamKitSessionClient.SlayTheSpire2AppId} owned).");
        Console.Out.Flush();
        return true;
    }
}
