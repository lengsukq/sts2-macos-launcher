using System;
using System.Collections;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.Loader;
using System.Security.Cryptography;
using System.Text.Json;
using System.Threading;
using HarmonyLib;

namespace STS2MacBridge.Patches
{
    // Reference: MIT ModinMobileSTS/sts2-android-compat ExternalSettingsPatches.
    // Adapted for macOS: operate on a separate, local native SaveManager backed
    // by a disposable directory, not the live singleton or Steam cloud store.
    internal static class SaveUnlockBridge
    {
        private const string EnvRequest = "STS2_BRIDGE_UNLOCK_REQUEST";
        private const string Core = "MegaCrit.Sts2.Core.";
        private const BindingFlags Flags = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance | BindingFlags.Static;
        private static Assembly? _game;
        private static int _consumed;
        private static readonly HashSet<string> Allowed = new(StringComparer.Ordinal)
        {
            "characters", "cards", "relics", "potions", "events", "timeline", "enemies",
            "ascension", "multiplayerAscension", "achievements", "tutorials"
        };

        public static void RegisterIfRequested(Harmony harmony, Assembly game)
        {
            if (string.IsNullOrEmpty(Environment.GetEnvironmentVariable(EnvRequest))) return;
            try
            {
                _game = game;
                var method = RequireMethod(TypeOf("Saves.SaveManager"), "InitProgressData", 0);
                harmony.Patch(method, postfix: new HarmonyMethod(typeof(SaveUnlockBridge), nameof(AfterProgressInitialized)));
                Console.WriteLine("[STS2MacBridge][Unlock] registered one-shot local progress tool.");
            }
            catch (Exception ex) { Console.Error.WriteLine("[STS2MacBridge][Unlock] registration failed: " + ex.Message); }
        }

        public static void AfterProgressInitialized()
        {
            string? requestPath = Environment.GetEnvironmentVariable(EnvRequest);
            if (string.IsNullOrEmpty(requestPath) || Interlocked.Exchange(ref _consumed, 1) != 0) return;
            string? scratchFull = null;
            try
            {
                var directory = Path.GetDirectoryName(requestPath) ?? throw new InvalidOperationException("Missing request directory.");
                if (Path.GetFileName(requestPath) != "request.json" || !Path.IsPathFullyQualified(directory))
                    throw new InvalidOperationException("Invalid request path.");
                using var request = JsonDocument.Parse(ReadBounded(requestPath, 16384));
                var root = request.RootElement;
                int profile = root.GetProperty("profile").GetInt32();
                var items = root.GetProperty("items").EnumerateArray().Select(x => x.GetString() ?? "").ToHashSet();
                if (root.GetProperty("schema").GetInt32() != 1 || profile < 1 || profile > 3 || items.Count == 0 || !items.IsSubsetOf(Allowed))
                    throw new InvalidOperationException("Invalid unlock request.");
                byte[] input = ReadBounded(Path.Combine(directory, "input.json"), 8 * 1024 * 1024);
                if (!Convert.ToHexString(SHA256.HashData(input)).Equals(root.GetProperty("inputSHA256").GetString(), StringComparison.OrdinalIgnoreCase))
                    throw new InvalidOperationException("Input checksum mismatch.");
                using var original = JsonDocument.Parse(input);
                if (original.RootElement.GetProperty("schema_version").GetInt32() != 24)
                    throw new InvalidOperationException("Unsupported progress schema.");

                // Native GodotFileIo.WriteFile requires a Godot URI, not a POSIX
                // path. Use a private, fresh user:// subtree and globalize only
                // when System.IO copies the input and reads the output.
                string scratch = "user://.sts2-unlock-" + Guid.NewGuid().ToString("N");
                scratchFull = Globalize(scratch);
                Directory.CreateDirectory(scratchFull);
                var store = Activator.CreateInstance(TypeOf("Saves.GodotFileIo"), scratch)
                    ?? throw new InvalidOperationException("Cannot initialize local store.");
                var saveType = TypeOf("Saves.SaveManager");
                var constructor = saveType.GetConstructor(new[] { TypeOf("Saves.ISaveStore"), typeof(bool) })
                    ?? throw new MissingMethodException("SaveManager(ISaveStore,bool)");
                var save = constructor.Invoke(new[] { store, (object)true });
                Call(save, "InitProfileId", profile);
                // The original game calculates vanilla/modded path based on its current mode.
                // Both modes are confined to this fresh directory; the requested source
                // bucket is selected by Swift, not by the running game's global mode.
                string progressPath = (string)Call(save, "GetProfileScopedPath", "saves/progress.save")!;
                string full = Globalize(progressPath);
                if (!progressPath.StartsWith(scratch + "/", StringComparison.Ordinal) ||
                    !full.StartsWith(scratchFull + Path.DirectorySeparatorChar, StringComparison.Ordinal))
                    throw new InvalidOperationException("Native save path escaped scratch directory.");
                Directory.CreateDirectory(Path.GetDirectoryName(full)!);
                File.WriteAllBytes(full, input);
                object loaded = Call(save, "InitProgressData")!;
                if (Get(loaded, "Success") is not true) throw new InvalidOperationException("Native progress load failed.");
                object progress = Get(save, "Progress")!;
                Apply(save, progress, items);
                Call(save, "SaveProgressFile");
                byte[] output = ReadBounded(full, 8 * 1024 * 1024);
                using var candidate = JsonDocument.Parse(output);
                if (candidate.RootElement.GetProperty("schema_version").GetInt32() != 24 ||
                    candidate.RootElement.GetProperty("unique_id").GetString() != original.RootElement.GetProperty("unique_id").GetString())
                    throw new InvalidOperationException("Native serialization identity mismatch.");
                // Verify the native result can be loaded again before publishing it.
                if (Get(Call(save, "InitProgressData")!, "Success") is not true)
                    throw new InvalidOperationException("Native result cannot be reloaded.");
                Verify(Get(save, "Progress")!, items);
                string result = Path.Combine(directory, "result.json");
                string temp = result + ".tmp";
                File.WriteAllBytes(temp, output);
                File.Move(temp, result, false);
                Console.WriteLine("[STS2MacBridge][Unlock] candidate ready; exit the game normally to apply selected fields.");
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("[STS2MacBridge][Unlock] failed; no candidate published: " + (ex.InnerException?.Message ?? ex.Message));
            }
            finally
            {
                if (scratchFull != null)
                {
                    try { Directory.Delete(scratchFull, true); }
                    catch (Exception ex) { Console.Error.WriteLine("[STS2MacBridge][Unlock] temporary store cleanup: " + ex.Message); }
                }
            }
        }

        private static string Globalize(string path)
        {
            var context = AssemblyLoadContext.GetLoadContext(_game!);
            var godot = context?.Assemblies.FirstOrDefault(a => a.GetName().Name == "GodotSharp")
                ?? throw new InvalidOperationException("GodotSharp game context not found.");
            var method = godot.GetType("Godot.ProjectSettings", true)!.GetMethod("GlobalizePath", new[] { typeof(string) })
                ?? throw new MissingMethodException("ProjectSettings.GlobalizePath");
            return Path.GetFullPath((string)method.Invoke(null, new object[] { path })!);
        }

        private static void Apply(object save, object progress, HashSet<string> items)
        {
            var models = TypeOf("Models.ModelDb");
            var epoch = TypeOf("Timeline.EpochModel");
            foreach (var pair in Discoveries)
                if (items.Contains(pair.Item)) foreach (object model in Enumerate(GetStatic(models, pair.Collection)))
                    Call(progress, pair.Method, Get(model, "Id")!);

            if (items.Contains("timeline") || items.Contains("characters"))
            {
                foreach (string id in EpochIds(epoch, items.Contains("timeline")))
                    Call(save, "ObtainEpochOverride", id, Enum.Parse(TypeOf("Saves.EpochState"), "Revealed"));
                Set(progress, "PendingCharacterUnlock", GetStatic(TypeOf("Models.ModelId"), "none")!);
            }
            if (items.Contains("ascension"))
                foreach (object character in Enumerate(GetStatic(models, "AllCharacters")))
                {
                    object stats = Call(progress, "GetOrCreateCharacterStats", Get(character, "Id")!)!;
                    Set(stats, "MaxAscension", 10);
                }
            if (items.Contains("multiplayerAscension"))
            {
                Set(progress, "MaxMultiplayerAscension", 10);
            }
            if (items.Contains("enemies"))
            {
                object ironclad = Enumerate(GetStatic(models, "AllCharacters")).Single(x => x.GetType().Name == "Ironclad");
                foreach (object monster in Enumerate(GetStatic(models, "Monsters")))
                {
                    object stats = Call(progress, "GetOrCreateEnemyStats", Get(monster, "Id")!)!;
                    var fights = (IList)Get(stats, "FightStats")!;
                    if (fights.Count != 0) continue;
                    var fight = Activator.CreateInstance(fights.GetType().GetGenericArguments().Single())!;
                    Set(fight, "Character", Get(ironclad, "Id")!);
                    Set(fight, "Wins", 1);
                    fights.Add(fight);
                }
            }
            if (items.Contains("achievements"))
                foreach (object achievement in Enum.GetValues(TypeOf("Achievements.Achievement")))
                    if (Call(progress, "IsAchievementUnlocked", achievement) is not true)
                        Call(progress, "AddUnlockedAchievement", achievement, DateTimeOffset.UtcNow.ToUnixTimeSeconds());
            if (items.Contains("tutorials")) Set(progress, "EnableFtues", false);
        }

        private static readonly (string Item, string Collection, string Method, string Property)[] Discoveries =
        {
            ("cards", "AllCards", "MarkCardAsSeen", "DiscoveredCards"),
            ("relics", "AllRelics", "MarkRelicAsSeen", "DiscoveredRelics"),
            ("potions", "AllPotions", "MarkPotionAsSeen", "DiscoveredPotions"),
            ("events", "AllEvents", "MarkEventAsSeen", "DiscoveredEvents"),
            ("timeline", "Acts", "MarkActAsSeen", "DiscoveredActs")
        };

        private static IEnumerable<string> EpochIds(Type epoch, bool all)
        {
            if (all) return Enumerate(GetStatic(epoch, "AllEpochIds")).Cast<string>().ToArray();
            var getId = epoch.GetMethod("GetId", Flags, null, new[] { typeof(Type) }, null)
                ?? throw new MissingMethodException("EpochModel.GetId(Type)");
            return new[] { "Silent1Epoch", "Regent1Epoch", "Necrobinder1Epoch", "Defect1Epoch", "Fool1Epoch" }
                .Select(name => (string)getId.Invoke(null, new object[] { TypeOf("Timeline.Epochs." + name) })!).ToArray();
        }

        private static void Verify(object progress, HashSet<string> items)
        {
            var models = TypeOf("Models.ModelDb");
            foreach (var pair in Discoveries)
            {
                if (!items.Contains(pair.Item)) continue;
                var seen = Enumerate(Get(progress, pair.Property)).Select(x => x.ToString()).ToHashSet();
                if (!Enumerate(GetStatic(models, pair.Collection)).All(x => seen.Contains(Get(x, "Id")!.ToString())))
                    throw new InvalidOperationException("Native discovery verification failed: " + pair.Item);
            }
            if (items.Contains("timeline") || items.Contains("characters"))
                foreach (string id in EpochIds(TypeOf("Timeline.EpochModel"), items.Contains("timeline")))
                    if (Call(progress, "IsEpochRevealed", id) is not true)
                        throw new InvalidOperationException("Epoch verification failed: " + id);
            if (items.Contains("ascension"))
                foreach (object character in Enumerate(GetStatic(models, "AllCharacters")))
                    if (Get(Call(progress, "GetStatsForCharacter", Get(character, "Id")!)!, "MaxAscension") is not 10)
                        throw new InvalidOperationException("Character ascension verification failed.");
            if (items.Contains("multiplayerAscension") && Get(progress, "MaxMultiplayerAscension") is not 10)
                throw new InvalidOperationException("Multiplayer ascension verification failed.");
            if (items.Contains("tutorials") && Get(progress, "EnableFtues") is not false)
                throw new InvalidOperationException("Tutorial preference verification failed.");
            if (items.Contains("achievements"))
                foreach (object achievement in Enum.GetValues(TypeOf("Achievements.Achievement")))
                    if (Call(progress, "IsAchievementUnlocked", achievement) is not true)
                        throw new InvalidOperationException("Achievement verification failed.");
            if (items.Contains("enemies"))
                foreach (object monster in Enumerate(GetStatic(models, "Monsters")))
                {
                    object stats = Call(progress, "GetOrCreateEnemyStats", Get(monster, "Id")!)!;
                    if (((IList)Get(stats, "FightStats")!).Count == 0)
                        throw new InvalidOperationException("Enemy discovery verification failed.");
                }
        }

        private static byte[] ReadBounded(string path, int max)
        {
            if (new FileInfo(path).Length > max) throw new InvalidOperationException("Unlock file size limit.");
            return File.ReadAllBytes(path);
        }

        private static Type TypeOf(string name) => _game!.GetType(Core + name, true)!;
        private static MethodInfo RequireMethod(Type type, string name, int argc)
            => type.GetMethods(Flags).Single(m => m.Name == name && !m.IsGenericMethod && m.GetParameters().Length == argc);
        private static object? Call(object target, string name, params object[] args)
        {
            var method = target.GetType().GetMethods(Flags).Single(m => m.Name == name && !m.IsGenericMethod &&
                m.GetParameters().Length == args.Length && m.GetParameters().Zip(args).All(x =>
                    x.First.ParameterType.IsInstanceOfType(x.Second) ||
                    Nullable.GetUnderlyingType(x.First.ParameterType)?.IsInstanceOfType(x.Second) == true));
            return method.Invoke(target, args);
        }
        private static object? Get(object target, string name) => GetMember(target.GetType(), target, name);
        private static object? GetStatic(Type type, string name) => GetMember(type, null, name);
        private static object? GetMember(Type type, object? instance, string name)
        {
            if (type.GetProperty(name, Flags) is PropertyInfo p) return p.GetValue(instance);
            if (type.GetField(name, Flags) is FieldInfo f) return f.GetValue(instance);
            throw new MissingMemberException(type.FullName, name);
        }
        private static void Set(object target, string name, object value)
        {
            if (target.GetType().GetProperty(name, Flags) is PropertyInfo p) { p.SetValue(target, value); return; }
            if (target.GetType().GetField(name, Flags) is FieldInfo f) { f.SetValue(target, value); return; }
            throw new MissingMemberException(target.GetType().FullName, name);
        }
        private static IEnumerable<object> Enumerate(object? value) => ((IEnumerable)(value ?? throw new InvalidOperationException("Missing model collection."))).Cast<object>();
    }
}
