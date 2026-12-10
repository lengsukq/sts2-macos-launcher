using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using Godot;
using MegaCrit.Sts2.Core.Assets;
using MegaCrit.Sts2.Core.Runs;
using STS2MacBridge.Overlay;

// Synthetic contract: real Harmony hooks, fake Godot Resource and game cache.
// No commercial game assemblies are loaded, nor any real save files.
static void Require(bool value, string message)
{
    if (!value) throw new InvalidOperationException(message);
}
Environment.SetEnvironmentVariable("STS2_BRIDGE_NATIVE_CACHE", "1");
NativeAssetCache.Install();
Require(NativeAssetCache.CanWarmup(), "idle warmup");
RunManager.Instance.IsInProgress = true;
Require(!NativeAssetCache.CanWarmup(), "active run blocks new warmup");
var cache = PreloadManager.Cache;
var hot = NativeAssetCache.HotPaths[0];
var existing = new Texture2D();
NativeAssetCache.Accept(hot, existing);
Require(ReferenceEquals(cache.Get(hot), existing), "primed into native cache");
NativeAssetCache.Accept(hot, new Texture2D());
Require(ReferenceEquals(cache.Get(hot), existing), "never replace native cache entry");
cache.SetAsset("res://ordinary.png", new Texture2D());
cache.SetAsset(NativeAssetCache.HotPaths[1], new Texture2D(2048, 2048));
cache.SetAsset(NativeAssetCache.HotPaths[2], new AtlasTexture());
cache.UnloadAssets(new[] { hot, "res://ordinary.png", NativeAssetCache.HotPaths[1], NativeAssetCache.HotPaths[2] });
Require(cache.Get(hot) != null, "hot resource kept across regular eviction");
Require(cache.Get("res://ordinary.png") == null, "ordinary asset still evicted");
Require(cache.Get(NativeAssetCache.HotPaths[1]) == null, "oversized texture still evicted");
Require(cache.Get(NativeAssetCache.HotPaths[2]) == null, "atlas still evicted");
cache.MarkMiss(hot);
cache.SetAsset("res://other.png", new Texture2D());
cache.MarkMiss("res://other.png");
cache.UnloadMissedCacheAssets();
Require(cache.Get(hot) != null && cache.Get("res://other.png") == null, "missed cache eviction respects whitelist");
existing.Valid = false;
cache.UnloadAssets(new[] { hot });
Require(cache.Get(hot) == null, "invalid resource not retained");
var independent = new AssetCache();
independent.SetAsset(hot, new Texture2D());
independent.UnloadAssets(new[] { hot });
Require(independent.Get(hot) == null, "unrelated cache unaffected");
Console.WriteLine("PASS: actual Harmony native cache priming, bounded eviction, invalidation and run guard.");

namespace Godot
{
    public class GodotObject { public bool Valid { get; set; } = true; public static bool IsInstanceValid(GodotObject? obj) => obj?.Valid == true; }
    public class Resource : GodotObject { }
    public class Texture2D(int width = 32, int height = 32) : Resource
    {
        public int GetWidth() => width;
        public int GetHeight() => height;
    }
    public class AtlasTexture : Texture2D { }
    public class PackedScene : Resource { }
}
namespace STS2MacBridge.Overlay
{
    internal static class OverlayBootstrap
    {
        public static bool BattleWarmupEnabled() => true;
        public static bool FrameDiagnosticsEnabled() => false;
    }
}
namespace MegaCrit.Sts2.Core.Runs
{
    public class RunManager
    {
        public static RunManager Instance { get; } = new();
        public bool IsInProgress { get; set; }
    }
}
namespace MegaCrit.Sts2.Core.Assets
{
    public class AssetCache
    {
        private readonly ConcurrentDictionary<string, Resource> _cache = new();
        private readonly HashSet<string> _missedCacheAssets = new();
        public Resource? Get(string path) => _cache.TryGetValue(path, out var value) ? value : null;
        public void SetAsset(string path, Resource value) => _cache[path] = value;
        public void MarkMiss(string path) => _missedCacheAssets.Add(path);
        private void CancelPendingDispose(Resource resource) { }
        [MethodImpl(MethodImplOptions.NoInlining)]
        public void UnloadAssets(IEnumerable<string> paths)
        {
            foreach (var path in paths)
                if (!_missedCacheAssets.Contains(path)) _cache.TryRemove(path, out _);
        }
        [MethodImpl(MethodImplOptions.NoInlining)]
        public void UnloadMissedCacheAssets()
        {
            foreach (var path in _missedCacheAssets) _cache.TryRemove(path, out _);
            _missedCacheAssets.Clear();
        }
    }
    public static class PreloadManager
    {
        public static AssetCache Cache { get; } = new();
        private static async Task LoadRoomAssets(string name, IEnumerable<string> assets)
        {
            await Task.Yield();
            GC.Collect();
        }
    }
}
