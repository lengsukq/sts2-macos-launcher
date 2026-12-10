using System.Reflection;
using HarmonyLib;
using STS2MacBridge.Overlay;
using STS2MacBridge.Patches;

static void Require(bool condition, string message)
{
    if (!condition) throw new InvalidOperationException(message);
}
const long GiB = 1024L * 1024 * 1024;
Require(RoomGcPolicy.CanDefer(2, 0, 10, GiB, 8 * GiB), "low pressure permits one deferral");
Require(!RoomGcPolicy.CanDefer(10, 0, 10, GiB, 8 * GiB), "time cap");
Require(!RoomGcPolicy.CanDefer(1, 2, 10, GiB, 8 * GiB), "skip cap");
Require(!RoomGcPolicy.CanDefer(1, 0, 64 * 1024 * 1024, GiB, 8 * GiB), "heap growth cap");
Require(!RoomGcPolicy.CanDefer(1, 0, 0, 7 * GiB, 8 * GiB), "high pressure");
Require(!RoomGcPolicy.CanDefer(1, 0, 0, 0, 0), "unknown pressure");
var harmony = new Harmony("io.github.lengsukq.tests.room-gc");
var original = Console.Out;
using (var capture = new StringWriter())
{
    Console.SetOut(capture);
    try
    {
        RoomGcPolicy.Register(harmony, Assembly.GetExecutingAssembly(), optimize: false, diagnostics: true);
        await MegaCrit.Sts2.Core.Assets.PreloadManager.Run();
    }
    finally { Console.SetOut(original); }
    Require(capture.ToString().Contains("forcedMs="), "actual async state machine transpiler executed");
}
Console.WriteLine("PASS: GC pressure limits, async call-site patch and original full collection.");
if (args.Length >= 2)
{
    var types = ModAssemblyPreflight.ReadDefinitions(args[0]);
    for (int i = 1; i < args.Length; i++)
    {
        var missing = ModAssemblyPreflight.FindMissingTypes(args[i], "sts2", types);
        Console.WriteLine($"API_CHECK {Path.GetFileName(args[i])} missing={missing.Length}: {string.Join(", ", missing.Take(12))}");
        if (i == 1) Require(missing.Contains("MegaCrit.Sts2.Core.Models.SingletonModel"), "known incompatible RitsuLib type not reported");
    }
}
namespace MegaCrit.Sts2.Core.Assets
{
    public static class PreloadManager
    {
        public static Task Run() => LoadRoomAssets("fixture", Array.Empty<string>());
        private static async Task LoadRoomAssets(string room, IEnumerable<string> assets)
        {
            await Task.Yield();
            GC.Collect();
        }
    }
}
