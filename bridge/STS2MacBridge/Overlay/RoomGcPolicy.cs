using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.CompilerServices;
using HarmonyLib;

namespace STS2MacBridge.Overlay
{
    // Only the v0.113.1 LoadRoomAssets call site may be rate-limited.
    // Other explicit collections and CLR automatic GC remain unchanged.
    internal static class RoomGcPolicy
    {
        private const BindingFlags Flags = BindingFlags.Static | BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic;
        private static bool _optimize, _diagnostics;
        private static long _lastCollection, _heapAfter;
        private static int _skipped, _reports;
        private static readonly object Gate = new();

        public static void Register(Harmony harmony, Assembly game, bool optimize, bool diagnostics)
        {
            if (!optimize && !diagnostics) return;
            try
            {
                var preload = game.GetType("MegaCrit.Sts2.Core.Assets.PreloadManager", true)!;
                var method = preload.GetMethod("LoadRoomAssets", Flags, null, new[] { typeof(string), typeof(IEnumerable<string>) }, null);
                var stateMachine = method?.GetCustomAttribute<AsyncStateMachineAttribute>()?.StateMachineType;
                var moveNext = stateMachine?.GetMethod("MoveNext", Flags);
                if (moveNext == null) throw new MissingMethodException("LoadRoomAssets.MoveNext");
                _optimize = optimize;
                _diagnostics = diagnostics;
                harmony.Patch(moveNext, transpiler: new HarmonyMethod(typeof(RoomGcPolicy), nameof(Transpile)));
                Console.WriteLine("[STS2MacBridge][RoomGC] bounded room collection policy registered.");
            }
            catch (Exception ex)
            {
                _optimize = false;
                Console.Error.WriteLine("[STS2MacBridge][RoomGC] unchanged: " + ex.Message);
            }
        }

        private static IEnumerable<CodeInstruction> Transpile(IEnumerable<CodeInstruction> instructions)
        {
            var list = instructions.ToList();
            var original = typeof(GC).GetMethod(nameof(GC.Collect), Type.EmptyTypes)!;
            var replacement = typeof(RoomGcPolicy).GetMethod(nameof(CollectForRoom), Flags)!;
            if (list.Count(i => i.opcode == OpCodes.Call && Equals(i.operand, original)) != 1)
            {
                Console.WriteLine("[STS2MacBridge][RoomGC] expected single call not found; retaining original IL.");
                return list;
            }
            foreach (var instruction in list)
                if (instruction.opcode == OpCodes.Call && Equals(instruction.operand, original))
                    instruction.operand = replacement;
            return list;
        }

        internal static bool CanDefer(double secondsSinceCollection, int consecutiveSkips, long heapGrowth,
            long load, long threshold)
            => secondsSinceCollection >= 0 && secondsSinceCollection < 10 &&
                consecutiveSkips < 2 && heapGrowth >= 0 && heapGrowth < 64L * 1024 * 1024 &&
                load > 0 && threshold > 0 && load < threshold * 0.75;

        public static void CollectForRoom()
        {
            lock (Gate)
            {
                bool shouldDefer = false;
                long now = Stopwatch.GetTimestamp();
                if (_optimize && _lastCollection != 0)
                {
                    try
                    {
                        var info = GC.GetGCMemoryInfo();
                        shouldDefer = CanDefer(Stopwatch.GetElapsedTime(_lastCollection, now).TotalSeconds,
                            _skipped, Math.Max(0, GC.GetTotalMemory(false) - _heapAfter),
                            info.MemoryLoadBytes, info.HighMemoryLoadThresholdBytes);
                    }
                    catch { /* retain original collection on unknown pressure */ }
                }
                if (shouldDefer)
                {
                    _skipped++;
                    if (_diagnostics && ++_reports <= 180)
                        Console.WriteLine($"[STS2MacBridge][RoomGC] deferred repeated explicit collection; consecutive={_skipped}");
                    return;
                }
                GC.Collect();
                _lastCollection = Stopwatch.GetTimestamp();
                _heapAfter = GC.GetTotalMemory(false);
                _skipped = 0;
                if (_diagnostics && ++_reports <= 180)
                    Console.WriteLine($"[STS2MacBridge][RoomGC] forcedMs={Stopwatch.GetElapsedTime(now, _lastCollection).TotalMilliseconds:F2} heapMiB={_heapAfter / 1048576}");
            }
        }
    }
}
