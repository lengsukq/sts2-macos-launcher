using System;
using System.Reflection;
using System.Threading.Tasks;
using HarmonyLib;

namespace STS2MacBridge.Patches;

/// <summary>
/// TEST-ONLY short-circuit: when the launcher sets
/// STS2_BRIDGE_SKIP_STEAM_VERIFICATION=1 (SteamAuthMode.testSkipSteamVerification),
/// <c>NGame.InitializePlatform</c> resolves to <c>true</c> without contacting
/// Steam or loading libsteam_api, so the bridge/Mod pipeline can be exercised
/// locally without a Steam client or account. This patch is never registered
/// in the default, native Steamworks, or SteamKit2 modes (the Swift runner
/// removes the env var unless the staged report says verification was skipped),
/// and Steam lobby/achievement/Workshop features remain unavailable while active.
/// Keep the log marker below in sync with CrashDiagnostics (Swift).
/// </summary>
internal static class TestSteamSkipBridge
{
    // Must match GameConstants.bridgeSkipSteamVerificationEnvVar (Swift).
    private const string EnvSkipSteamVerification = "STS2_BRIDGE_SKIP_STEAM_VERIFICATION";
    private const string TypeNGame = "MegaCrit.Sts2.Core.Nodes.NGame";
    private const string TypePlatformUtil = "MegaCrit.Sts2.Core.Platform.PlatformUtil";
    private const string TestPersonaName = "测试玩家";

    private const BindingFlags AnyMember =
        BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance | BindingFlags.Static;

    public static bool IsSkipRequested()
    {
        return string.Equals(
            Environment.GetEnvironmentVariable(EnvSkipSteamVerification),
            "1",
            StringComparison.Ordinal);
    }

    public static void RegisterIfConfigured(Harmony harmony, Assembly sts2Assembly)
    {
        if (!IsSkipRequested())
        {
            return;
        }

        Type? nGameType = sts2Assembly.GetType(TypeNGame, throwOnError: false);
        MethodInfo? initPlatform = nGameType?.GetMethod("InitializePlatform", AnyMember);
        if (initPlatform is null)
        {
            Console.Error.WriteLine("[STS2MacBridge] TEST MODE: NGame.InitializePlatform not found; cannot skip Steam verification.");
            return;
        }

        MethodInfo prefix = typeof(TestSteamSkipBridge).GetMethod(
            nameof(InitializePlatformPrefix),
            BindingFlags.NonPublic | BindingFlags.Static)!;
        harmony.Patch(initPlatform, prefix: new HarmonyMethod(prefix));
        Console.WriteLine("[STS2MacBridge] TEST MODE: Steam verification skipped (STS2_BRIDGE_SKIP_STEAM_VERIFICATION=1); NGame.InitializePlatform -> true without contacting Steam.");
        Console.Out.Flush();

        Type? platformUtilType = sts2Assembly.GetType(TypePlatformUtil, throwOnError: false);
        if (platformUtilType is not null)
        {
            MethodInfo? getPlayerName = platformUtilType.GetMethod("GetPlayerName", AnyMember);
            MethodInfo? getPlayerNameRaw = platformUtilType.GetMethod("GetPlayerNameRaw", AnyMember);
            MethodInfo namePrefix = typeof(TestSteamSkipBridge).GetMethod(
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
        __result = Task.FromResult(true);
        return false;
    }

    // No Steam backend exists in this mode to answer persona lookups, so always
    // return the test persona instead of falling through to the original
    // (which would P/Invoke into a missing libsteam_api).
    private static bool GetPlayerNamePrefix(ulong playerId, ref string __result)
    {
        __result = TestPersonaName;
        return false;
    }
}
