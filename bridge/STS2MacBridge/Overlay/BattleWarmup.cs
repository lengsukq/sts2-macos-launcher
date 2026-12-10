using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using Godot;

namespace STS2MacBridge.Overlay
{
    /// <summary>
    /// Small, best-effort warmup of common combat resources. Never instantiate a game
    /// scene, execute game scripts, play audio, or touch combat state.
    /// </summary>
    internal sealed class BattleWarmup
    {
        private const int MaxEffects = 6;
        private const int StableFrameCount = 24;
        private const int MaxRenderJobs = 8;
        private const int MaxTexturePixels = 1024 * 1024;
        private const double EarliestSeconds = 14;
        private const double StopSeconds = 75;
        private static BattleWarmup? _active;
        // These texture paths were observed as cache misses in actual combat logs.
        private static readonly string[] CommonTextures =
        {
            "res://images/powers/vulnerable_power.png",
            "res://images/powers/strength_power.png",
            "res://images/packed/sprite_fonts/ironclad_energy_icon.png",
            "res://images/powers/shrink_power.png",
            "res://images/powers/territorial_power.png",
            "res://images/powers/infested_power.png",
            "res://images/powers/plating_power.png",
            "res://images/powers/slippery_power.png"
        };

        private readonly SceneTree _tree;
        private readonly Queue<string> _paths = new(CommonTextures);
        private readonly List<Texture2D> _retainedTextures = new();
        private readonly Queue<RenderJob> _renderJobs = new();
        private readonly HashSet<(ulong, ulong, ulong)> _renderKeys = new();
        private sealed record RenderJob(Texture2D? Texture, Material? Material, Material? ProcessMaterial);
        private readonly Queue<string> _discoveryDirs = new();
        private readonly List<string> _effectCandidates = new();
        private int _visitedDirs;
        private readonly long _start = Stopwatch.GetTimestamp();
        private long _previous = Stopwatch.GetTimestamp();
        private long _requestStart;
        private string? _pending;
        private SubViewport? _viewport;
        private int _renderFrames;
        private int _stableFrames;
        private int _loads;
        private int _rendered;
        private int _queuedRenders;
        private bool _discovered;
        private bool _discovering;
        private bool _stopped;

        private BattleWarmup(SceneTree tree) { _tree = tree; }

        public static void Install(SceneTree tree)
        {
            if (_active != null) return;
            _active = new BattleWarmup(tree);
            tree.ProcessFrame += _active.Tick;
            tree.Root.TreeExiting += _active.OnTreeExiting;
            Console.WriteLine("[STS2MacBridge][Warmup] scheduled; bounded asynchronous loading and isolated native 2D rendering.");
        }

        private static int EffectPriority(string path)
        {
            string name = path.ToLowerInvariant();
            if (name.Contains("bash") || name.Contains("strike")) return 0;
            if (name.Contains("slash") || name.Contains("hit") || name.Contains("impact")) return 1;
            return 2;
        }

        private void Tick()
        {
            long now = Stopwatch.GetTimestamp();
            double frameMs = Stopwatch.GetElapsedTime(_previous, now).TotalMilliseconds;
            _previous = now;
            double elapsed = Stopwatch.GetElapsedTime(_start, now).TotalSeconds;
            try
            {
                if (_viewport != null)
                {
                    if (--_renderFrames <= 0)
                    {
                        _viewport.QueueFree();
                        _viewport = null;
                    }
                    return;
                }
                if (_pending != null)
                {
                    PollResource(elapsed);
                    return;
                }
                if (elapsed >= StopSeconds)
                {
                    Finish("time budget");
                    return;
                }
                // Do not start new work during a frame spike or while the game is unfocused.
                if (elapsed < EarliestSeconds || frameMs > 22 || !DisplayServer.WindowIsFocused()
                    || Input.IsAnythingPressed())
                {
                    _stableFrames = 0;
                    return;
                }
                if (++_stableFrames < StableFrameCount) return;
                _stableFrames = 0;

                if (_renderJobs.TryDequeue(out var job))
                {
                    Render(job);
                    return;
                }
                // Discover VFX after the two most frequently observed status textures,
                // then prioritize those candidate scenes before the remaining icons.
                if (!_discovered && _paths.Count <= CommonTextures.Length - 2)
                {
                    DiscoverEffectsStep();
                    return;
                }
                if (_paths.TryDequeue(out var path))
                {
                    Request(path);
                    return;
                }
                if (!_discovered)
                {
                    DiscoverEffectsStep();
                    return;
                }
                Finish("complete");
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("[STS2MacBridge][Warmup] stopped: " + ex.Message);
                Finish("error");
            }
        }

        private void DiscoverEffectsStep()
        {
            // Discover actual exported resource names rather than assuming paths from
            // a different release. Only a handful of common attack-effect scenes.
            const string root = "res://scenes/vfx/";
            if (!_discovering)
            {
                _discovering = true;
                _discoveryDirs.Enqueue(root);
            }
            // Scan one directory per eligible frame rather than traversing the
            // entire exported VFX tree in one frame.
            if (_visitedDirs < 12 && _effectCandidates.Count < 64 && _discoveryDirs.TryDequeue(out var dir))
            {
                _visitedDirs++;
                foreach (string entry in ResourceLoader.ListDirectory(dir))
                {
                    if (entry.EndsWith("/", StringComparison.Ordinal))
                    {
                        if (_discoveryDirs.Count < 12) _discoveryDirs.Enqueue(dir + entry);
                        continue;
                    }
                    if (!entry.EndsWith(".tscn", StringComparison.OrdinalIgnoreCase)) continue;
                    string name = entry.ToLowerInvariant();
                    if (name.Contains("slash") || name.Contains("strike") || name.Contains("impact")
                        || name.Contains("attack") || name.Contains("hit") || name.Contains("bash"))
                        _effectCandidates.Add(dir + entry);
                    if (_effectCandidates.Count >= 64) break;
                }
                if (_visitedDirs < 12 && _effectCandidates.Count < 64 && _discoveryDirs.Count > 0) return;
            }
            _discovered = true;
            var remaining = _paths.ToArray();
            _paths.Clear();
            var selected = _effectCandidates.Distinct().OrderBy(EffectPriority).ThenBy(p => p, StringComparer.Ordinal).Take(MaxEffects).ToArray();
            foreach (string path in selected)
                _paths.Enqueue(path);
            foreach (string path in remaining) _paths.Enqueue(path);
            _effectCandidates.Clear();
            _discoveryDirs.Clear();
            Console.WriteLine($"[STS2MacBridge][Warmup] discovered {selected.Length} candidate effect scenes");
        }

        private void Request(string path)
        {
            if (!ResourceLoader.Exists(path)) return;
            // Reuse game-preloaded resources without replacing them. If an original
            // game request is in flight, let the game own that request.
            if (ResourceLoader.HasCached(path) && ResourceLoader.GetCachedRef(path) is Resource cached)
            {
                AcceptResource(path, cached, 0);
                return;
            }
            var status = ResourceLoader.LoadThreadedGetStatus(path);
            if (status == ResourceLoader.ThreadLoadStatus.InProgress) return;
            var error = ResourceLoader.LoadThreadedRequest(path, "", false, ResourceLoader.CacheMode.Reuse);
            if (error != Error.Ok) return;
            _pending = path;
            _requestStart = Stopwatch.GetTimestamp();
        }

        private void PollResource(double elapsed)
        {
            string path = _pending!;
            var status = ResourceLoader.LoadThreadedGetStatus(path);
            if (status == ResourceLoader.ThreadLoadStatus.InProgress) return;
            _pending = null;
            if (status != ResourceLoader.ThreadLoadStatus.Loaded)
            {
                Console.WriteLine($"[STS2MacBridge][Warmup] skipped {path}: {status}");
                return;
            }
            // Get only after Loaded so the main thread never waits for the worker.
            Resource? resource = ResourceLoader.LoadThreadedGet(path);
            if (resource == null) return;
            if (elapsed >= StopSeconds) return;
            AcceptResource(path, resource, Stopwatch.GetElapsedTime(_requestStart).TotalMilliseconds);
        }

        private void AcceptResource(string path, Resource resource, double loadMs)
        {
            _loads++;
            Console.WriteLine($"[STS2MacBridge][Warmup] loaded {path} in {loadMs:F0}ms");
            if (resource is Texture2D texture && Eligible(texture))
            {
                _retainedTextures.Add(texture);
                // One default canvas draw is enough for the common texture path.
                if (_queuedRenders == 0) EnqueueRender(texture, null);
            }
            else if (resource is PackedScene scene)
            {
                InspectScene(scene);
            }
        }

        private static bool Eligible(Texture2D texture)
            => texture.GetWidth() > 0 && texture.GetHeight() > 0
                && (long)texture.GetWidth() * texture.GetHeight() <= MaxTexturePixels;

        private void InspectScene(PackedScene scene)
        {
            // SceneState is serialized data; do not instantiate scripted nodes.
            var state = scene.GetState();
            for (int i = 0; i < Math.Min(state.GetNodeCount(), 128) && _queuedRenders < MaxRenderJobs; i++)
            {
                string nodeType = state.GetNodeType(i).ToString();
                if (nodeType != "Sprite2D" && nodeType != "GPUParticles2D") continue;
                Texture2D? texture = null;
                Material? material = null;
                Material? processMaterial = null;
                for (int j = 0; j < Math.Min(state.GetNodePropertyCount(i), 128); j++)
                {
                    string property = state.GetNodePropertyName(i, j).ToString();
                    if (property != "texture" && property != "material" && property != "process_material") continue;
                    Variant value = state.GetNodePropertyValue(i, j);
                    if (value.VariantType != Variant.Type.Object) continue;
                    if (property == "texture")
                        texture = value.AsGodotObject() as Texture2D;
                    else if (property == "material")
                        material = value.AsGodotObject() as Material;
                    else if (property == "process_material")
                        processMaterial = value.AsGodotObject() as Material;
                }
                if (texture != null && !Eligible(texture)) continue;
                if (material != null && material is not ShaderMaterial && material is not CanvasItemMaterial) continue;
                if (nodeType == "Sprite2D" && texture != null && material != null)
                    EnqueueRender(texture, material);
                else if (nodeType == "GPUParticles2D" && RenderingServer.GetCurrentRenderingMethod() != "gl_compatibility"
                    && (processMaterial is ParticleProcessMaterial || processMaterial is ShaderMaterial))
                    EnqueueRender(texture, material, processMaterial);
            }
        }

        private void EnqueueRender(Texture2D? texture, Material? material, Material? processMaterial = null)
        {
            if (_queuedRenders >= MaxRenderJobs) return;
            var key = (texture?.GetInstanceId() ?? 0, material?.GetInstanceId() ?? 0, processMaterial?.GetInstanceId() ?? 0);
            if (!_renderKeys.Add(key)) return;
            _queuedRenders++;
            _renderJobs.Enqueue(new RenderJob(texture, material, processMaterial));
        }

        private void Render(RenderJob job)
        {
            // An isolated, undisplayed render target; only native sprite/particle
            // nodes, never original game scenes or scripts.
            _viewport = new SubViewport
            {
                Size = new Vector2I(64, 64),
                Disable3D = true,
                TransparentBg = true,
                RenderTargetUpdateMode = SubViewport.UpdateMode.Disabled
            };
            _tree.Root.AddChild(_viewport);
            if (job.ProcessMaterial != null)
            {
                var particles = new GpuParticles2D
                {
                    Texture = job.Texture,
                    Material = job.Material,
                    ProcessMaterial = job.ProcessMaterial,
                    Position = new Vector2(32, 32),
                    Amount = 4,
                    Lifetime = 0.2,
                    OneShot = true,
                    Emitting = false,
                    VisibilityRect = new Rect2(-64, -64, 128, 128)
                };
                _viewport.AddChild(particles);
                _viewport.RenderTargetUpdateMode = SubViewport.UpdateMode.Always;
                particles.Emitting = true;
                _renderFrames = 4;
            }
            else if (job.Texture != null)
            {
                float scale = 32f / Math.Max(job.Texture.GetWidth(), job.Texture.GetHeight());
                _viewport.AddChild(new Sprite2D
                {
                    Texture = job.Texture,
                    Material = job.Material,
                    Position = new Vector2(32, 32),
                    Scale = new Vector2(scale, scale)
                });
                _viewport.RenderTargetUpdateMode = SubViewport.UpdateMode.Once;
                _renderFrames = 3;
            }
            else
            {
                _viewport.QueueFree();
                _viewport = null;
                return;
            }
            _rendered++;
            Console.WriteLine($"[STS2MacBridge][Warmup] render requested: {(job.ProcessMaterial == null ? "sprite" : "particles")}");
        }

        private void Finish(string reason)
        {
            if (_stopped) return;
            _stopped = true;
            _tree.ProcessFrame -= Tick;
            if (_viewport != null) { _viewport.QueueFree(); _viewport = null; }
            _renderJobs.Clear();
            _paths.Clear();
            _discoveryDirs.Clear();
            _effectCandidates.Clear();
            _renderKeys.Clear();
            // Keep only the small, observed cache-miss textures alive for this process.
            Console.WriteLine($"[STS2MacBridge][Warmup] {reason}; loads={_loads} renderRequests={_rendered} retainedTextures={_retainedTextures.Count}");
        }

        private void OnTreeExiting()
        {
            Finish("tree exiting");
            _retainedTextures.Clear();
            _active = null;
        }
    }
}
