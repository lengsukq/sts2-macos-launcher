using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Reflection.Metadata;
using System.Reflection.PortableExecutable;
using System.Text.Json;
using HarmonyLib;

namespace STS2MacBridge.Patches
{
    /// <summary>Read PE metadata only. Do not load, execute, rewrite or invent missing game types.</summary>
    internal static class ModAssemblyPreflight
    {
        private const BindingFlags Flags = BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static | BindingFlags.Instance;
        private static HashSet<string>? _gameTypes;
        private static string? _gameName;
        private static readonly HashSet<string> Scanned = new(StringComparer.Ordinal);

        public static void Register(Harmony harmony, Assembly game)
        {
            try
            {
                if (string.IsNullOrEmpty(game.Location) || !File.Exists(game.Location)) return;
                _gameName = game.GetName().Name;
                _gameTypes = ReadDefinitions(game.Location);
                var method = game.GetType("MegaCrit.Sts2.Core.Modding.ModManager")?.GetMethod("TryLoadMod", Flags);
                if (method != null)
                    harmony.Patch(method, prefix: new HarmonyMethod(typeof(ModAssemblyPreflight), nameof(BeforeLoad)));
            }
            catch (Exception ex) { Console.Error.WriteLine("[STS2MacBridge][ModCheck] unavailable: " + ex.Message); }
        }

        private static void BeforeLoad(object __0)
        {
            if (_gameTypes == null || _gameName == null) return;
            try
            {
                var manifest = __0.GetType().GetField("manifest", Flags)?.GetValue(__0);
                var id = manifest?.GetType().GetField("id", Flags)?.GetValue(manifest) as string;
                var directory = __0.GetType().GetField("path", Flags)?.GetValue(__0) as string;
                if (string.IsNullOrEmpty(id) || string.IsNullOrEmpty(directory) ||
                    manifest?.GetType().GetField("hasDll", Flags)?.GetValue(manifest) is not true ||
                    __0.GetType().GetField("state", Flags)?.GetValue(__0)?.ToString() != "None" ||
                    id != Path.GetFileName(id) || id.Contains('\\')) return;
                var dll = Path.Combine(directory, id + ".dll");
                if (!File.Exists(dll) || !Scanned.Add(dll)) return;
                var missing = FindMissingTypes(dll, _gameName, _gameTypes);
                if (missing.Length != 0)
                    Console.WriteLine("[STS2MacBridge][ModCheck] " + JsonSerializer.Serialize(new
                    {
                        id,
                        detail = "Game API type missing: " + string.Join(", ", missing.Take(8)),
                        missingCount = missing.Length.ToString()
                    }));
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("[STS2MacBridge][ModCheck] metadata check skipped: " + ex.Message);
            }
        }

        internal static HashSet<string> ReadDefinitions(string file)
        {
            using var stream = OpenBounded(file);
            using var pe = new PEReader(stream);
            var metadata = pe.GetMetadataReader();
            var types = new HashSet<string>(StringComparer.Ordinal);
            foreach (var handle in metadata.TypeDefinitions)
            {
                string name = DefinitionName(metadata, handle, 0);
                if (name.Length > 0) types.Add(name);
            }
            // Exported/forwarded types cannot be judged absent by this scan.
            foreach (var handle in metadata.ExportedTypes)
            {
                var type = metadata.GetExportedType(handle);
                types.Add(FullName(metadata.GetString(type.Namespace), metadata.GetString(type.Name)));
            }
            return types;
        }

        internal static string[] FindMissingTypes(string file, string gameName, HashSet<string> definitions)
        {
            using var stream = OpenBounded(file);
            using var pe = new PEReader(stream);
            var metadata = pe.GetMetadataReader();
            var missing = new HashSet<string>(StringComparer.Ordinal);
            foreach (var handle in metadata.TypeReferences)
            {
                var reference = ReferenceName(metadata, handle, 0);
                if (reference.Assembly == gameName && reference.Name.Length > 0 && !definitions.Contains(reference.Name))
                    missing.Add(reference.Name);
            }
            return missing.OrderBy(x => x, StringComparer.Ordinal).ToArray();
        }

        private static FileStream OpenBounded(string file)
        {
            var stream = File.Open(file, FileMode.Open, FileAccess.Read, FileShare.Read);
            if (stream.Length > 256L * 1024 * 1024) { stream.Dispose(); throw new InvalidDataException("assembly exceeds metadata scan limit"); }
            return stream;
        }
        private static string FullName(string ns, string name) => ns.Length == 0 ? name : ns + "." + name;
        private static string DefinitionName(MetadataReader metadata, TypeDefinitionHandle handle, int depth)
        {
            if (depth >= 32) return "";
            var type = metadata.GetTypeDefinition(handle);
            var parent = type.GetDeclaringType();
            string name = metadata.GetString(type.Name);
            return parent.IsNil ? FullName(metadata.GetString(type.Namespace), name)
                : DefinitionName(metadata, parent, depth + 1) + "+" + name;
        }
        private static (string Assembly, string Name) ReferenceName(MetadataReader metadata, TypeReferenceHandle handle, int depth)
        {
            if (depth >= 32) return ("", "");
            var type = metadata.GetTypeReference(handle);
            string name = metadata.GetString(type.Name);
            var scope = type.ResolutionScope;
            if (scope.Kind == HandleKind.AssemblyReference)
                return (metadata.GetString(metadata.GetAssemblyReference((AssemblyReferenceHandle)scope).Name),
                    FullName(metadata.GetString(type.Namespace), name));
            if (scope.Kind == HandleKind.TypeReference)
            {
                var parent = ReferenceName(metadata, (TypeReferenceHandle)scope, depth + 1);
                return (parent.Assembly, parent.Name + "+" + name);
            }
            return ("", "");
        }
    }
}
