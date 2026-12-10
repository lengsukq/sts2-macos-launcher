using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using HarmonyLib;
using STS2MacBridge.Overlay;

namespace STS2MacBridge.Patches
{
    internal static class PlatformPatches
    {
        private const string HarmonyId = "io.github.lengsukq.sts2macbridge";
        private const string EnvModsDir = "STS2_BRIDGE_MODS_DIR";
        private const string EnvBundleModsDir = "STS2_BRIDGE_BUNDLE_MODS_DIR";
        private const string EnvNativeModsDir = "STS2_BRIDGE_NATIVE_MODS_DIR";
        private static int _extraModsScanned;

        private const string TypeSentryService = "MegaCrit.Sts2.Core.Debug.SentryService";
        private const string TypePrefsSave = "MegaCrit.Sts2.Core.Saves.PrefsSave";
        private const string TypeOsDebugInfo = "MegaCrit.Sts2.Core.Debug.OsDebugInfo";
        private const string TypeModManager = "MegaCrit.Sts2.Core.Modding.ModManager";
        private const string TypeMod = "MegaCrit.Sts2.Core.Modding.Mod";
        private const string TypeModSource = "MegaCrit.Sts2.Core.Modding.ModSource";
        private const string TypeModManagerState = "MegaCrit.Sts2.Core.Modding.ModManagerState";

        private const BindingFlags AnyMember =
            BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance | BindingFlags.Static;

        private static int _applied;
        private static Assembly? _sts2Assembly;

        public static void ApplyAll(Assembly sts2Assembly)
        {
            if (Interlocked.Exchange(ref _applied, 1) != 0)
            {
                return;
            }

            _sts2Assembly = sts2Assembly;
            var harmony = new Harmony(HarmonyId);

            Console.WriteLine($"[STS2MacBridge] Applying Harmony patches to {sts2Assembly.GetName().Name}...");

            PatchSentryInitialize(harmony, sts2Assembly);
            PatchPrefsUploadData(harmony, sts2Assembly);
            PatchOsDebugInfo(harmony, sts2Assembly);
            PatchExtraModsDirectory(harmony, sts2Assembly);
            TestSteamSkipBridge.RegisterIfConfigured(harmony, sts2Assembly);
            SteamKitPlatformBridge.RegisterIfConfigured(harmony, sts2Assembly);
            OverlayBootstrap.RegisterLifecycleHook(harmony, sts2Assembly);
            SaveUnlockBridge.RegisterIfRequested(harmony, sts2Assembly);

            Console.WriteLine("[STS2MacBridge] Harmony patch installation complete.");
            Console.Out.Flush();
        }

        private static void PatchSentryInitialize(Harmony harmony, Assembly sts2Assembly)
        {
            try
            {
                MethodInfo? target = FindMethod(sts2Assembly, TypeSentryService, "Initialize");
                if (target is null)
                {
                    Console.WriteLine("[STS2MacBridge] SentryService.Initialize not found; skipping patch.");
                    return;
                }
                MethodInfo prefix = RequirePatchMethod(nameof(SkipVoidMethodPrefix));
                harmony.Patch(target, prefix: new HarmonyMethod(prefix));
                Console.WriteLine("[STS2MacBridge] Patched SentryService.Initialize (skipped).");
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine($"[STS2MacBridge] Failed to patch SentryService.Initialize: {ex.Message}");
            }
        }

        private static void PatchPrefsUploadData(Harmony harmony, Assembly sts2Assembly)
        {
            try
            {
                Type? prefsType = FindType(sts2Assembly, TypePrefsSave);
                MethodInfo? getter = prefsType?.GetProperty("UploadData", AnyMember)?.GetGetMethod(true);
                if (getter is null)
                {
                    Console.WriteLine("[STS2MacBridge] PrefsSave.UploadData getter not found; skipping patch.");
                    return;
                }

                MethodInfo prefix = RequirePatchMethod(nameof(ReturnFalseBoolPrefix));
                harmony.Patch(getter, prefix: new HarmonyMethod(prefix));
                Console.WriteLine("[STS2MacBridge] Patched PrefsSave.UploadData getter (-> false).");
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine($"[STS2MacBridge] Failed to patch PrefsSave.UploadData: {ex.Message}");
            }
        }

        private static void PatchOsDebugInfo(Harmony harmony, Assembly sts2Assembly)
        {
            try
            {
                MethodInfo? logSystemInfo = FindMethod(sts2Assembly, TypeOsDebugInfo, "LogSystemInfo");
                if (logSystemInfo is not null)
                {
                    string prefixName = logSystemInfo.ReturnType == typeof(Task)
                        ? nameof(LogSystemInfoTaskPrefix)
                        : nameof(LogSystemInfoVoidPrefix);
                    harmony.Patch(logSystemInfo, prefix: new HarmonyMethod(RequirePatchMethod(prefixName)));
                    Console.WriteLine($"[STS2MacBridge] Patched OsDebugInfo.LogSystemInfo ({logSystemInfo.ReturnType.Name}).");
                }
                else
                {
                    Console.WriteLine("[STS2MacBridge] OsDebugInfo.LogSystemInfo not found; skipping patch.");
                }

                MethodInfo? getSystemInfoString = FindMethod(sts2Assembly, TypeOsDebugInfo, "GetSystemInfoString");
                if (getSystemInfoString is not null && getSystemInfoString.ReturnType == typeof(string))
                {
                    harmony.Patch(
                        getSystemInfoString,
                        prefix: new HarmonyMethod(RequirePatchMethod(nameof(GetSystemInfoStringPrefix))));
                    Console.WriteLine("[STS2MacBridge] Patched OsDebugInfo.GetSystemInfoString (macOS safe summary).");
                }
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine($"[STS2MacBridge] Failed to patch OsDebugInfo: {ex.Message}");
            }
        }

        private static void PatchExtraModsDirectory(Harmony harmony, Assembly sts2Assembly)
        {
            string? modsDir = Environment.GetEnvironmentVariable(EnvModsDir);
            if (string.IsNullOrWhiteSpace(modsDir))
            {
                return;
            }

            try
            {
                MethodInfo? initMethod = FindMethod(sts2Assembly, TypeModManager, "Initialize");
                if (initMethod is null)
                {
                    Console.WriteLine("[STS2MacBridge] ModManager.Initialize not found; skipping extra mods patch.");
                    return;
                }

                MethodInfo? discover = FindMethod(sts2Assembly, TypeModManager, "ReadModsInDirRecursive");
                if (discover != null)
                    harmony.Patch(discover, postfix: new HarmonyMethod(RequirePatchMethod(nameof(ModDiscoveryPostfix))));
                else
                    Console.Error.WriteLine("[STS2MacBridge][Mods] Native discovery method not found.");
                ModEnablePolicy.Register(harmony, sts2Assembly);
                ModAssemblyPreflight.Register(harmony, sts2Assembly);

                if (initMethod.ReturnType == typeof(Task))
                {
                    harmony.Patch(
                        initMethod,
                        postfix: new HarmonyMethod(RequirePatchMethod(nameof(ModManagerInitializeTaskPostfix))));
                }
                else
                {
                    harmony.Patch(
                        initMethod,
                        postfix: new HarmonyMethod(RequirePatchMethod(nameof(ModManagerInitializeSyncPostfix))));
                }

                Console.WriteLine($"[STS2MacBridge] Patched ModManager.Initialize for {EnvModsDir}='{modsDir}'.");
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine($"[STS2MacBridge] Failed to patch ModManager.Initialize: {ex.Message}");
            }
        }

        private static bool SkipVoidMethodPrefix()
        {
            return false;
        }

        private static bool ReturnFalseBoolPrefix(ref bool __result)
        {
            __result = false;
            return false;
        }

        private static bool LogSystemInfoTaskPrefix(ref Task __result)
        {
            Console.WriteLine($"[STS2MacBridge] {BuildMacSystemInfoSummary()}");
            __result = Task.CompletedTask;
            return false;
        }

        private static bool LogSystemInfoVoidPrefix()
        {
            Console.WriteLine($"[STS2MacBridge] {BuildMacSystemInfoSummary()}");
            return false;
        }

        private static bool GetSystemInfoStringPrefix(ref string __result)
        {
            __result = BuildMacSystemInfoSummary();
            return false;
        }

        private static void ModManagerInitializeTaskPostfix(object? __0, object? __1, ref Task __result)
        {
            __result = AppendExtraModsAfterInitializeAsync(__result, __0, __1);
        }

        private static void ModManagerInitializeSyncPostfix(object? __0, object? __1)
        {
            ReportModStates();
        }

        private static async Task AppendExtraModsAfterInitializeAsync(
            Task originalTask,
            object? fileIo,
            object? settings)
        {
            // Preserve caller synchronization context so Godot main-thread mod APIs execute safely.
            await originalTask;
            ReportModStates();
        }

        private static void ModDiscoveryPostfix(string __0)
        {
            // v0.113.1 refuses TryLoadMod after State becomes Initialized.
            // Extend discovery before the original manager sorts, checks consent
            // and dependencies, and loads the discovered mods.
            try
            {
                var native = Environment.GetEnvironmentVariable(EnvNativeModsDir);
                var extra = Environment.GetEnvironmentVariable(EnvModsDir);
                if (string.IsNullOrEmpty(native) || string.IsNullOrEmpty(extra) ||
                    Path.GetFullPath(__0) != Path.GetFullPath(native) ||
                    Interlocked.Exchange(ref _extraModsScanned, 1) != 0)
                    return;
                var manager = FindType(_sts2Assembly!, TypeModManager)!;
                var source = FindType(_sts2Assembly!, TypeModSource)!;
                var mods = manager.GetField("_mods", AnyMember)?.GetValue(null) as IList
                    ?? throw new MissingFieldException("_mods");
                var read = manager.GetMethod("ReadModsInDirRecursive", AnyMember)
                    ?? throw new MissingMethodException("ReadModsInDirRecursive");
                var keys = CollectModKeys(mods);
                // The signed bundle stores managed DLL/PCK trees in Resources.
                // Scan that copy first, then the user directory for manual mods;
                // never load duplicate IDs from both copies.
                var scanned = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { Path.GetFullPath(native) };
                foreach (var root in new[] { Environment.GetEnvironmentVariable(EnvBundleModsDir), extra })
                {
                    if (string.IsNullOrWhiteSpace(root) || !Directory.Exists(root) ||
                        !scanned.Add(Path.GetFullPath(root))) continue;
                    int count = mods.Count;
                    read.Invoke(null, new object?[] { root, Enum.Parse(source, "ModsDirectory"), null });
                    var added = DeduplicateNewMods(mods, count, keys);
                    Console.WriteLine($"[STS2MacBridge][Mods] Discovered {added.Count} extra mod(s) in {root} before native loading.");
                }
            }
            catch (Exception ex) { Console.Error.WriteLine("[STS2MacBridge][Mods] Extra discovery failed: " + ex.Message); }
        }

        private static void ReportModStates()
        {
            try
            {
                var manager = FindType(_sts2Assembly!, TypeModManager);
                if (manager != null) ModEnablePolicy.SyncNativeSettings(manager);
                if (manager?.GetField("_mods", AnyMember)?.GetValue(null) is not IList mods) return;
                foreach (object? mod in mods)
                {
                    if (mod == null) continue;
                    var manifest = mod.GetType().GetField("manifest", AnyMember)?.GetValue(mod);
                    var id = manifest?.GetType().GetField("id", AnyMember)?.GetValue(manifest) as string;
                    var state = mod.GetType().GetField("state", AnyMember)?.GetValue(mod)?.ToString();
                    if (!string.IsNullOrEmpty(id) && !string.IsNullOrEmpty(state))
                        Console.WriteLine("[STS2MacBridge][ModState] " + System.Text.Json.JsonSerializer.Serialize(new { id, state }));
                }
                Console.WriteLine("[STS2MacBridge][Mods] scan complete");
            }
            catch (Exception ex) { Console.Error.WriteLine("[STS2MacBridge][Mods] State report failed: " + ex.Message); }
        }

        private static HashSet<string> CollectModKeys(IList modsList)
        {
            var keys = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            foreach (object? mod in modsList)
            {
                if (mod is null)
                {
                    continue;
                }

                foreach (string key in GetModKeys(mod))
                {
                    keys.Add(key);
                }
            }

            return keys;
        }

        private static List<object> DeduplicateNewMods(
            IList modsList,
            int countBeforeScan,
            HashSet<string> existingKeys)
        {
            var uniqueNewMods = new List<object>();
            for (int index = modsList.Count - 1; index >= countBeforeScan; index--)
            {
                object? mod = modsList[index];
                if (mod is null)
                {
                    modsList.RemoveAt(index);
                    continue;
                }

                bool isDuplicate = false;
                List<string> modKeys = GetModKeys(mod);
                foreach (string key in modKeys)
                {
                    if (existingKeys.Contains(key))
                    {
                        isDuplicate = true;
                        break;
                    }
                }

                if (isDuplicate)
                {
                    modsList.RemoveAt(index);
                    continue;
                }

                foreach (string key in modKeys)
                {
                    existingKeys.Add(key);
                }

                uniqueNewMods.Add(mod);
            }

            uniqueNewMods.Reverse();
            return uniqueNewMods;
        }

        private static List<string> GetModKeys(object mod)
        {
            var keys = new List<string>(2);
            Type modType = mod.GetType();

            string? path = modType.GetField("path", AnyMember)?.GetValue(mod) as string;
            if (!string.IsNullOrWhiteSpace(path))
            {
                try
                {
                    keys.Add("path:" + Path.GetFullPath(path));
                }
                catch
                {
                    keys.Add("path:" + path);
                }
            }

            object? manifest = modType.GetField("manifest", AnyMember)?.GetValue(mod);
            string? modId = manifest?.GetType().GetField("id", AnyMember)?.GetValue(manifest) as string;
            if (!string.IsNullOrWhiteSpace(modId))
            {
                keys.Add("id:" + modId);
            }

            return keys;
        }

        private static string BuildMacSystemInfoSummary()
        {
            return $"STS2MacBridge Host: {RuntimeInformation.OSDescription} | "
                + $"Arch={RuntimeInformation.ProcessArchitecture} | "
                + $"Framework={RuntimeInformation.FrameworkDescription}";
        }

        private static Type? FindType(Assembly sts2Assembly, string fullName)
        {
            return sts2Assembly.GetType(fullName, throwOnError: false) ?? AccessTools.TypeByName(fullName);
        }

        private static MethodInfo? FindMethod(Assembly sts2Assembly, string typeName, string methodName)
        {
            Type? type = FindType(sts2Assembly, typeName);
            return type?.GetMethod(methodName, AnyMember);
        }

        private static MethodInfo RequirePatchMethod(string methodName)
        {
            return typeof(PlatformPatches).GetMethod(methodName, BindingFlags.NonPublic | BindingFlags.Static)
                ?? throw new MissingMethodException(typeof(PlatformPatches).FullName, methodName);
        }
    }
}
