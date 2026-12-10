using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.Reflection;
using System.Runtime.Loader;
using Godot;
using HarmonyLib;

namespace STS2MacBridge.Overlay
{
    /// <summary>Opt-in, exact-version bounded retention in the game's own cache.
    /// Never suppress general eviction, keep failed assets, or instantiate scenes.</summary>
    internal static class NativeAssetCache
    {
        internal static readonly string[] HotPaths =
        {
            "res://images/powers/vulnerable_power.png",
            "res://images/powers/strength_power.png",
            "res://images/packed/sprite_fonts/ironclad_energy_icon.png",
            "res://images/powers/demon_form_power.png",
            "res://scenes/vfx/forms/demon/vfx_demon_form_idle_vfx.tscn",
            "res://images/powers/shrink_power.png",
            "res://images/powers/territorial_power.png",
            "res://images/powers/infested_power.png",
            "res://images/powers/plating_power.png",
            "res://images/powers/slippery_power.png"
        };
        private static readonly HashSet<string> Hot = new(HotPaths, StringComparer.Ordinal);
        private const BindingFlags Flags = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance | BindingFlags.Static;
        private static FieldInfo? _cacheField;
        private static FieldInfo? _missedField;
        private static object? _cache;
        private static MethodInfo? _setAsset;
        private static MethodInfo? _cancelDispose;
        private static Func<bool>? _runActive;
        private static bool _installed;
        private static bool _retention;
        private static bool _diagnostics;
        private static int _retained;
        private static int _slowLogs;

        public static void Install()
        {
            if (_installed) return;
            _installed = true;
            if (System.Environment.GetEnvironmentVariable("STS2_BRIDGE_NATIVE_CACHE") != "1") return;
            if (!OverlayBootstrap.BattleWarmupEnabled() && !OverlayBootstrap.FrameDiagnosticsEnabled()) return;
            try
            {
                var alc = AssemblyLoadContext.GetLoadContext(typeof(NativeAssetCache).Assembly);
                Assembly? game = null;
                if (alc != null)
                    foreach (var assembly in alc.Assemblies)
                        if (assembly.GetName().Name == "sts2") { game = assembly; break; }
                if (game == null) throw new InvalidOperationException("game context unavailable");
                var assetType = game.GetType("MegaCrit.Sts2.Core.Assets.AssetCache", true)!;
                var preload = game.GetType("MegaCrit.Sts2.Core.Assets.PreloadManager", true)!;
                var run = game.GetType("MegaCrit.Sts2.Core.Runs.RunManager", true)!;
                var instanceGetter = run.GetProperty("Instance", Flags)!.GetMethod!;
                var activeGetter = run.GetProperty("IsInProgress", Flags)!.GetMethod!;
                _runActive = () =>
                {
                    var instance = instanceGetter.Invoke(null, null)!;
                    _runActive = (Func<bool>)activeGetter.CreateDelegate(typeof(Func<bool>), instance);
                    return _runActive();
                };
                _cacheField = assetType.GetField("_cache", Flags);
                if (_cacheField?.FieldType != typeof(ConcurrentDictionary<string, Resource>))
                    throw new InvalidOperationException("unexpected native cache layout");
                _cache = preload.GetProperty("Cache", Flags)!.GetValue(null);
                _setAsset = assetType.GetMethod("SetAsset", Flags, null, new[] { typeof(string), typeof(Resource) }, null);
                _cancelDispose = assetType.GetMethod("CancelPendingDispose", Flags, null, new[] { typeof(Resource) }, null);
                if (_setAsset == null || _cancelDispose == null || _cache == null)
                    throw new InvalidOperationException("native cache methods unavailable");
                var harmony = new Harmony("io.github.lengsukq.sts2macbridge.native-cache");
                RoomGcPolicy.Register(harmony, game, OverlayBootstrap.BattleWarmupEnabled(), OverlayBootstrap.FrameDiagnosticsEnabled());
                if (OverlayBootstrap.BattleWarmupEnabled())
                {
                    var unload = assetType.GetMethod("UnloadAssets", Flags, null, new[] { typeof(IEnumerable<string>) }, null);
                    var unloadMissed = assetType.GetMethod("UnloadMissedCacheAssets", Flags, null, Type.EmptyTypes, null);
                    _missedField = assetType.GetField("_missedCacheAssets", Flags);
                    if (unload?.ReturnType != typeof(void) || unloadMissed?.ReturnType != typeof(void) ||
                        _missedField?.FieldType != typeof(HashSet<string>))
                        throw new InvalidOperationException("native eviction signature changed");
                    harmony.Patch(unload, prefix: new HarmonyMethod(typeof(NativeAssetCache), nameof(UnloadPrefix)));
                    harmony.Patch(unloadMissed, prefix: new HarmonyMethod(typeof(NativeAssetCache), nameof(UnloadMissedPrefix)));
                    _retention = true;
                }
                _diagnostics = OverlayBootstrap.FrameDiagnosticsEnabled();
                if (_diagnostics)
                {
                    var load = assetType.GetMethod("LoadAsset", Flags, null, new[] { typeof(string) }, null);
                    if (load?.ReturnType == typeof(Resource))
                        harmony.Patch(load, prefix: new HarmonyMethod(typeof(NativeAssetCache), nameof(LoadPrefix)),
                            finalizer: new HarmonyMethod(typeof(NativeAssetCache), nameof(LoadFinalizer)));
                }
                Console.WriteLine($"[STS2MacBridge][Cache] native cache ready; retention={_retention} hotPaths={Hot.Count}");
            }
            catch (Exception ex)
            {
                _retention = false;
                Console.Error.WriteLine("[STS2MacBridge][Cache] native cache unavailable: " + ex.Message);
            }
        }

        // Fail closed for optional warmup scheduling. No new render or load
        // requests while run setup/gameplay is active or state is unknown.
        public static bool CanWarmup()
        {
            try { return _runActive != null && !_runActive(); }
            catch { return false; }
        }

        public static void Accept(string path, Resource resource)
        {
            if (!_retention || !Hot.Contains(path) || !Eligible(path, resource) || _cache == null) return;
            try
            {
                var dictionary = _cacheField?.GetValue(_cache) as ConcurrentDictionary<string, Resource>;
                if (dictionary == null || dictionary.ContainsKey(path)) return;
                // Use the native cancellation method before adding only if
                // absent. Never replace a resource concurrently loaded by the game.
                _cancelDispose!.Invoke(_cache, new object[] { resource });
                if (dictionary.TryAdd(path, resource))
                    Console.WriteLine("[STS2MacBridge][Cache] primed " + path);
            }
            catch (Exception ex) { Console.Error.WriteLine("[STS2MacBridge][Cache] prime skipped: " + ex.Message); }
        }

        private static bool Eligible(string path, Resource resource)
        {
            if (!GodotObject.IsInstanceValid(resource)) return false;
            if (path.EndsWith(".tscn", StringComparison.Ordinal))
                return resource is PackedScene;
            return resource is Texture2D texture && resource is not AtlasTexture &&
                texture.GetWidth() > 0 && texture.GetHeight() > 0 &&
                (long)texture.GetWidth() * texture.GetHeight() <= 1024 * 1024;
        }

        private static bool ShouldKeep(object instance, string path)
        {
            if (!_retention || !ReferenceEquals(instance, _cache) || !Hot.Contains(path)) return false;
            try
            {
                var dictionary = _cacheField?.GetValue(instance) as ConcurrentDictionary<string, Resource>;
                if (dictionary == null || !dictionary.TryGetValue(path, out var resource) || !Eligible(path, resource)) return false;
                if (++_retained <= 24)
                    Console.WriteLine("[STS2MacBridge][Cache] retained " + path);
                return true;
            }
            catch { return false; }
        }

        private static void UnloadPrefix(object __instance, ref IEnumerable<string> __0)
        {
            if (!_retention || !ReferenceEquals(__instance, _cache)) return;
            __0 = Filter(__instance, __0);
        }

        private static IEnumerable<string> Filter(object instance, IEnumerable<string> paths)
        {
            foreach (string path in paths)
                if (!ShouldKeep(instance, path)) yield return path;
        }

        private static void UnloadMissedPrefix(object __instance)
        {
            if (!_retention || !ReferenceEquals(__instance, _cache)) return;
            if (_missedField?.GetValue(__instance) is HashSet<string> missed)
                missed.RemoveWhere(path => ShouldKeep(__instance, path));
        }

        private static void LoadPrefix(out long __state) => __state = Stopwatch.GetTimestamp();

        private static Exception? LoadFinalizer(string __0, long __state, Exception? __exception)
        {
            if (!_diagnostics || __state == 0) return __exception;
            double elapsed = Stopwatch.GetElapsedTime(__state).TotalMilliseconds;
            if (elapsed >= 20 && System.Threading.Interlocked.Increment(ref _slowLogs) <= 160)
                Console.WriteLine($"[STS2MacBridge][AssetTiming] syncLoadMs={elapsed:F2} path={__0}");
            return __exception;
        }
    }
}
