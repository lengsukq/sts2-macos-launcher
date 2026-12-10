using System;
using System.Collections;
using System.Collections.Generic;
using System.Linq;
using System.Reflection;
using System.Text.Json;
using HarmonyLib;

namespace STS2MacBridge.Patches
{
    // Like the mobile launcher's settings projection, use the game's native
    // ModSettings decisions. The macOS launcher keeps per-profile intent in
    // its own repository and projects it for this process only.
    internal static class ModEnablePolicy
    {
        private const BindingFlags Flags = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static | BindingFlags.Instance;
        private static readonly Dictionary<string, bool> Enabled = new(StringComparer.OrdinalIgnoreCase);
        private static readonly List<string> Order = new();
        private static Type? _entryType;
        private static Type? _sourceType;
        private static bool _initializing;

        public static void Register(Harmony harmony, Assembly game)
        {
            string? json = Environment.GetEnvironmentVariable("STS2_BRIDGE_MOD_POLICY");
            if (string.IsNullOrEmpty(json)) return;
            try
            {
                using var document = JsonDocument.Parse(json);
                foreach (var item in document.RootElement.EnumerateArray())
                {
                    string id = item.GetProperty("id").GetString()!;
                    bool enabled = item.GetProperty("enabled").GetString() == "1";
                    if (Enabled.TryAdd(id, enabled)) Order.Add(id);
                }
                if (Order.Count == 0) return;
                var settings = game.GetType("MegaCrit.Sts2.Core.Modding.ModSettings", true)!;
                var manager = game.GetType("MegaCrit.Sts2.Core.Modding.ModManager", true)!;
                _entryType = game.GetType("MegaCrit.Sts2.Core.Modding.SettingsSaveMod", true)!;
                _sourceType = game.GetType("MegaCrit.Sts2.Core.Modding.ModSource", true)!;
                var isDisabled = settings.GetMethod("IsModDisabled", Flags, null,
                    new[] { typeof(string), _sourceType }, null)
                    ?? throw new MissingMethodException("ModSettings.IsModDisabled(string, ModSource)");
                harmony.Patch(isDisabled, prefix: Patch(nameof(IsDisabledPrefix)));
                var sort = manager.GetMethod("SortModList", Flags);
                if (sort != null)
                    harmony.Patch(sort, prefix: Patch(nameof(SortPrefix)), finalizer: Patch(nameof(SortFinalizer)));
                _initializing = true;
                Console.WriteLine($"[STS2MacBridge][Mods] Native enable policy: {Enabled.Count} managed IDs, {Enabled.Values.Count(x => x)} enabled.");
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("[STS2MacBridge][Mods] Enable policy registration failed: " + ex.Message);
            }
        }

        private static HarmonyMethod Patch(string method) => new(typeof(ModEnablePolicy).GetMethod(method, Flags)!);

        // Do not touch PlayerAgreedToModLoading. Disabling a managed ID
        // applies to both local and Workshop copies; enabling is specific
        // to the local deployment, leaving unrelated Workshop preferences alone.
        private static bool IsDisabledPrefix(string? __0, object __1, ref bool __result)
        {
            if (_initializing && __0 != null && Enabled.TryGetValue(__0, out bool enabled))
            {
                if (!enabled || __1.ToString() == "ModsDirectory")
                {
                    __result = !enabled;
                    return false;
                }
            }
            return true;
        }

        // Supply manual order for the native topological sorter without
        // populating the real list permanently before first-run detection.
        private static void SortPrefix(object __0, out object?[]? __state)
        {
            __state = null;
            if (!_initializing || __0 is not IList list || _entryType == null || _sourceType == null) return;
            try
            {
                var original = list.Cast<object?>().ToArray();
                var additions = new List<object>();
                foreach (string id in Order)
                {
                    var entry = Activator.CreateInstance(_entryType)!;
                    _entryType.GetProperty("Id")!.SetValue(entry, id);
                    _entryType.GetProperty("Source")!.SetValue(entry, Enum.Parse(_sourceType, "ModsDirectory"));
                    _entryType.GetProperty("IsEnabled")!.SetValue(entry, Enabled[id]);
                    additions.Add(entry);
                }
                __state = original;
                list.Clear();
                foreach (var entry in additions) list.Add(entry);
                foreach (var entry in original)
                {
                    if (entry == null) continue;
                    string? id = _entryType.GetProperty("Id")!.GetValue(entry) as string;
                    string? source = _entryType.GetProperty("Source")!.GetValue(entry)?.ToString();
                    if (id != null && Enabled.ContainsKey(id) && source == "ModsDirectory") continue;
                    list.Add(entry);
                }
            }
            catch (Exception ex)
            {
                Restore(list, __state);
                __state = null;
                Console.Error.WriteLine("[STS2MacBridge][Mods] Native order projection failed: " + ex.Message);
            }
        }

        private static Exception? SortFinalizer(object __0, object?[]? __state, Exception? __exception)
        {
            if (__0 is IList list) Restore(list, __state);
            return __exception;
        }

        private static void Restore(IList list, object?[]? original)
        {
            if (original == null) return;
            list.Clear();
            foreach (var entry in original) list.Add(entry);
        }

        // Native initialization may rebuild ModList from the old settings.
        // Synchronize existing entries afterward, without changing consent or
        // synthesizing a settings file. The launcher's persisted intent remains
        // authoritative when a disabled Mod is absent from discovery.
        public static void SyncNativeSettings(Type manager)
        {
            _initializing = false;
            if (Enabled.Count == 0) return;
            var settings = manager.GetField("_settings", Flags)?.GetValue(null);
            if (settings?.GetType().GetProperty("ModList", Flags)?.GetValue(settings) is not IList list) return;
            foreach (object? entry in list)
            {
                if (entry == null) continue;
                var type = entry.GetType();
                string? id = type.GetProperty("Id")?.GetValue(entry) as string;
                string? source = type.GetProperty("Source")?.GetValue(entry)?.ToString();
                if (id != null && Enabled.TryGetValue(id, out bool enabled) &&
                    (!enabled || source == "ModsDirectory"))
                    type.GetProperty("IsEnabled")?.SetValue(entry, enabled);
            }
        }
    }
}
