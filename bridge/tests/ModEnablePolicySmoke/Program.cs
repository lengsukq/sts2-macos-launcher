using System.Reflection;
using System.Runtime.CompilerServices;
using HarmonyLib;
using MegaCrit.Sts2.Core.Modding;
using STS2MacBridge.Patches;

// Synthetic contract shaped like v0.113.1. Runs actual Harmony patches,
// without commercial assemblies, Godot, Steam or user data.
static void Require(bool condition, string label)
{
    if (!condition) throw new InvalidOperationException(label);
}
Environment.SetEnvironmentVariable("STS2_BRIDGE_MOD_POLICY",
    """[{"id":"Library","enabled":"1"},{"id":"Client","enabled":"0"}]""");
var settings = new ModSettings { PlayerAgreedToModLoading = false };
settings.ModList.Add(new SettingsSaveMod { Id = "Library", Source = ModSource.ModsDirectory, IsEnabled = false });
settings.ModList.Add(new SettingsSaveMod { Id = "Manual", Source = ModSource.ModsDirectory, IsEnabled = false });
var harmony = new Harmony("io.github.lengsukq.tests.mod-enable-policy");
ModEnablePolicy.Register(harmony, Assembly.GetExecutingAssembly());
Require(!settings.IsModDisabled("Library", ModSource.ModsDirectory), "managed local enable");
Require(settings.IsModDisabled("Client", ModSource.ModsDirectory), "managed local disable");
Require(settings.IsModDisabled("Client", ModSource.SteamWorkshop), "managed workshop duplicate disable");
Require(settings.IsModDisabled("Manual", ModSource.ModsDirectory), "manual state preserved");
Require(!settings.PlayerAgreedToModLoading, "no implicit consent");
var original = settings.ModList.ToArray();
ModManager.RunSort(settings.ModList);
Require(ModManager.Observed.SequenceEqual(new[] { "Library", "Client", "Manual" }), "native sort order");
Require(settings.ModList.SequenceEqual(original), "temporary sort restored");
var empty = new List<SettingsSaveMod>();
ModManager.RunSort(empty);
Require(empty.Count == 0, "first launch empty list preserved");
ModManager.SetSettings(settings);
ModEnablePolicy.SyncNativeSettings(typeof(ModManager));
Require(settings.ModList[0].IsEnabled, "native settings synchronized");
Require(!settings.ModList[1].IsEnabled, "unmanaged settings preserved");
settings.ModList[0].IsEnabled = false;
Require(settings.IsModDisabled("Library", ModSource.ModsDirectory), "in-game queries no longer overridden after initialization");
Console.WriteLine("PASS: native Harmony enable/disable, ordering, consent, first-launch and post-init state.");

namespace MegaCrit.Sts2.Core.Modding
{
    public enum ModSource { ModsDirectory, SteamWorkshop }
    public class SettingsSaveMod
    {
        public string Id { get; set; } = "";
        public ModSource Source { get; set; }
        public bool IsEnabled { get; set; } = true;
    }
    public class ModSettings
    {
        public bool PlayerAgreedToModLoading { get; set; }
        public List<SettingsSaveMod> ModList { get; set; } = new();
        [MethodImpl(MethodImplOptions.NoInlining)]
        public bool IsModDisabled(string? id, ModSource source)
            => ModList.Any(m => m.Id == id && m.Source == source && !m.IsEnabled);
    }
    public static class ModManager
    {
        private static ModSettings? _settings;
        public static string[] Observed = Array.Empty<string>();
        public static void SetSettings(ModSettings settings) => _settings = settings;
        public static void RunSort(List<SettingsSaveMod> manualOrdering) => SortModList(manualOrdering);
        [MethodImpl(MethodImplOptions.NoInlining)]
        private static void SortModList(List<SettingsSaveMod> manualOrdering)
            => Observed = manualOrdering.Select(x => x.Id).ToArray();
    }
}
