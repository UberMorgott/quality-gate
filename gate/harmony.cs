// Harmony patch targets that no longer exist, read out of METADATA ONLY: the mod and every
// reference it compiled against are opened with System.Reflection.Metadata, so not one line
// of game code is loaded or run. Compiled in-process by gate/harmony.ps1 through Add-Type;
// System.Reflection.Metadata ships inside the .NET runtime pwsh itself runs on, so there is
// nothing to restore and nothing to build.
//
// Resolution follows Harmony's own PatchTools.GetOriginalMethod: DeclaredMethod /
// DeclaredPropertyGetter / DeclaredPropertySetter / DeclaredConstructor -- DECLARED members
// only, and a name with no argumentTypes over several overloads is Harmony's "Ambiguous
// match". argumentTypes go to Type.GetMethod with the default binder, so an overload the
// arguments are ASSIGNABLE to matches (a Player for a Unit parameter), not only an exact one.
// ___field parameters go through AccessTools.Field, which does walk base types.
//
// Reflection lookups in IL (AccessTools.Method/Field/Property/TypeByName, "Type:Member",
// FieldRefAccess, Type.GetMethod/GetField/GetProperty) are read with a small symbolic stack:
// only literal types, names and Type[] arguments are checked, everything computed is
// counted as not checkable. A missing member whose result is null-checked (a version probe
// with a fallback) is a warning, not a failure.
using System;
using System.Collections.Generic;
using System.Collections.Immutable;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Reflection.Emit;
using System.Reflection.Metadata;
using System.Reflection.Metadata.Ecma335;
using System.Reflection.PortableExecutable;
using System.Text;
using System.Text.RegularExpressions;

public sealed class QGateHarmony : ISignatureTypeProvider<string, object>, ICustomAttributeTypeProvider<string>
{
    // Type names as plain strings: Ns.Outer+Inner, arrays kept, byref dropped, generic
    // arguments dropped (List`1). Both sides of every comparison are built the same way.
    public string GetPrimitiveType(PrimitiveTypeCode c) => "System." + c;
    public string GetTypeFromDefinition(MetadataReader r, TypeDefinitionHandle h, byte k) => Name(r, h);
    public string GetTypeFromReference(MetadataReader r, TypeReferenceHandle h, byte k) => Name(r, h);
    public string GetTypeFromSpecification(MetadataReader r, object c, TypeSpecificationHandle h, byte k) => r.GetTypeSpecification(h).DecodeSignature(this, c);
    public string GetSZArrayType(string e) => e + "[]";
    public string GetArrayType(string e, ArrayShape s) => e + "[" + new string(',', s.Rank - 1) + "]";
    public string GetByReferenceType(string e) => e;
    public string GetPointerType(string e) => e + "*";
    public string GetGenericInstantiation(string g, ImmutableArray<string> a) => g;
    public string GetGenericTypeParameter(object c, int i) => "!" + i;
    public string GetGenericMethodParameter(object c, int i) => "!!" + i;
    public string GetFunctionPointerType(MethodSignature<string> s) => "fnptr";
    public string GetModifiedType(string m, string u, bool req) => u;
    public string GetPinnedType(string e) => e;
    public string GetSystemType() => "System.Type";
    public bool IsSystemType(string t) => t == "System.Type";
    public string GetTypeFromSerializedName(string n) => n;
    // ponytail: only Harmony's own attributes are decoded, and MethodType/ArgumentType are int.
    public PrimitiveTypeCode GetUnderlyingEnumType(string t) => PrimitiveTypeCode.Int32;

    static string Name(MetadataReader r, TypeDefinitionHandle h)
    {
        var t = r.GetTypeDefinition(h);
        var d = t.GetDeclaringType();
        if (!d.IsNil) return Name(r, d) + "+" + r.GetString(t.Name);
        var ns = r.GetString(t.Namespace);
        return ns.Length == 0 ? r.GetString(t.Name) : ns + "." + r.GetString(t.Name);
    }

    static string Name(MetadataReader r, TypeReferenceHandle h)
    {
        var t = r.GetTypeReference(h);
        if (t.ResolutionScope.Kind == HandleKind.TypeReference) return Name(r, (TypeReferenceHandle)t.ResolutionScope) + "+" + r.GetString(t.Name);
        var ns = r.GetString(t.Namespace);
        return ns.Length == 0 ? r.GetString(t.Name) : ns + "." + r.GetString(t.Name);
    }

    // The assembly a type reference points into; null = this one.
    static string Scope(MetadataReader r, TypeReferenceHandle h)
    {
        var t = r.GetTypeReference(h);
        while (t.ResolutionScope.Kind == HandleKind.TypeReference) t = r.GetTypeReference((TypeReferenceHandle)t.ResolutionScope);
        return t.ResolutionScope.Kind == HandleKind.AssemblyReference
            ? r.GetString(r.GetAssemblyReference((AssemblyReferenceHandle)t.ResolutionScope).Name) : null;
    }

    // "System.Collections.Generic.List`1[[System.Int32, mscorlib]], mscorlib" -> "System.Collections.Generic.List`1"
    static string Norm(string s)
    {
        var sb = new StringBuilder();
        for (int i = 0; i < s.Length; i++)
        {
            char c = s[i];
            if (c == ',') break;
            if (c == '&') continue;
            if (c == '[' && i + 1 < s.Length && s[i + 1] != ']' && s[i + 1] != ',')
            {
                for (int depth = 0; i < s.Length; i++)
                {
                    if (s[i] == '[') depth++;
                    else if (s[i] == ']' && --depth == 0) break;
                }
                continue;
            }
            sb.Append(c);
        }
        return sb.ToString().Trim();
    }

    // "Ns.T, assembly_valheim, Version=..." -> "assembly_valheim"; null when not qualified.
    static string AsmOf(string s)
    {
        int depth = 0;
        for (int i = 0; i < s.Length; i++)
        {
            if (s[i] == '[') depth++;
            else if (s[i] == ']') depth--;
            else if (s[i] == ',' && depth == 0)
            {
                var rest = s.Substring(i + 1);
                int c = rest.IndexOf(',');
                return (c < 0 ? rest : rest.Substring(0, c)).Trim();
            }
        }
        return null;
    }

    // Ref: a reference assembly ([ReferenceAssembly], e.g. the net48 targeting pack's
    // mscorlib) -- public surface only, private members stripped.
    sealed class Asm { public MetadataReader R; public PEReader Pe; public bool Ref; public string Path; }
    sealed class Target { public string Type, Method; public int? Kind; public string[] Args; public bool ByName; public Target Clone() => (Target)MemberwiseClone(); }
    // One value on the symbolic IL stack. K: 'T' a type (S = name, Asm = its assembly),
    // 's' a string, 'i' an int, '0' null, 'a' a Type[] (Arr; a null element is not known).
    // Anything else is a null V.
    // Pend: the finding of a failed lookup whose null is still on its way to a check (Done once
    // judged); Sink: the local/field this value was read from.
    sealed class V { public char K; public string S, Asm; public int N; public string[] Arr; public string Pend, Sink; public bool Done; }
    static V T(string name, string asm = null) => new V { K = 'T', S = name, Asm = asm };

    readonly Dictionary<string, (Asm A, TypeDefinitionHandle H)> types = new();
    Dictionary<string, (Asm A, TypeDefinitionHandle H)> local = new();
    readonly HashSet<string> loaded = new(StringComparer.OrdinalIgnoreCase);
    // Type forwarders (netstandard.dll, facades): a name that lives in some other assembly.
    readonly HashSet<string> forwarded = new(StringComparer.Ordinal);
    Dictionary<string, string> bySimple;
    readonly Dictionary<string, string> source = new();
    Asm mod;
    bool mapped;
    SortedSet<string> fails, probes, refOnly;
    // The type the last HasMember/Overloads looked in is from a reference assembly: a member
    // not found there may be a private one it stripped -- the absence proves nothing.
    bool stripped;
    // -Why / -Targets: every target that DID resolve, so a reviewer can confirm a specific new
    // patch by name instead of inferring it from a count that went up.
    List<string> oks;
    bool listTargets;
    // The reflection lookup Lookup() just resolved; Scan appends the source location.
    string okLookup;
    // Failed lookups whose result was stored (local/field/return): a probe if null-checked where read.
    List<(string Msg, string Sink)> stored;
    List<(string From, string To)> sinkLinks;
    List<(int MethodRow, string FromSink, string ToSink, int CallInsIdx)> condSinkLinks;
    Dictionary<string, List<string>> returnCallSites;
    HashSet<string> escapedReturns, poisonedSinks;
    int callSiteId;
    HashSet<string> checkedSinks;
    HashSet<string> writtenOutsideCtor, fieldAddrTaken;
    bool wocAll;
    HashSet<int> ldftnMethods;
    Dictionary<string, HashSet<int>> fieldWriters;
    Dictionary<int, (HashSet<string> Writes, List<int> DirectCalls, bool HasExternalCall)> methodEffects;
    Dictionary<int, List<(int CallerRow, int InsIdx)>> methodRefSites;
    Dictionary<int, (Dictionary<string, (int LocIdx, int InsIdx)> Defs, Dictionary<int, HashSet<int>> Uses)> methodLocInfo;
    Dictionary<string, List<(int MethodRow, HashSet<int> Uses)>> fieldUseMethods;
    Dictionary<(OpCode, int, bool, int), bool> paramNullCache;
    Dictionary<(OpCode, int, int), bool> retNullCache;
    Dictionary<(int Row, string Field), bool> mayWriteCache;
    Dictionary<int, MethodCfg> cfgCache;
    int nChecked, nDynamic, nComputed, nUnloaded;

    sealed class MethodCfg
    {
        public int Row;
        public MethodDefinition Md;
        public List<Ins> Ins;
        public HashSet<int> Targets;
        public Dictionary<int, int> OffToIdx;
        public List<int>[] Succ;
        public int[] InDeg;
        public Dictionary<(int, int), HashSet<int>> NonNullLocEdge;
        public Dictionary<(int, int), HashSet<string>> NonNullFieldEdge;
        public Dictionary<string, string> SafeFieldReceiver;
        public Dictionary<string, int> NullBit;
        public Dictionary<(int, int), ulong> EdgeBlockMask;
        public Dictionary<(int, int), ulong> EdgeSetMask;
        public ulong[] NodeClearMask;
    }

    // mods[0..own) are this repository's assemblies: their findings fail. The rest are other
    // assemblies checked against the same references (qgate.json harmony.assemblies) -- not
    // this repository's code, so everything found there is a warning.
    public static string[] Run(string[] mods, int own, string[] refPaths, string srcDir, string root, bool targets = false)
    {
        var q = new QGateHarmony { listTargets = targets };
        var asms = mods.Select(Load).ToArray();
        foreach (var a in asms) if (a != null) q.Index(a);
        var refs = refPaths.Select(Load).Where(a => a != null).ToList();
        foreach (var a in refs) q.Index(a);
        // A reference assembly the build compiled against (the net48 pack's mscorlib) is not
        // what the game runs: the runtime copy of the same file beside the game's own
        // references (Unity's Managed\mscorlib.dll) is, and it has the private fields
        // FieldRefAccess reaches for. Index that one over the stripped one (#119).
        var dirs = refs.Where(a => !a.Ref).Select(a => System.IO.Path.GetDirectoryName(a.Path)).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
        foreach (var a in refs.Where(a => a.Ref))
            foreach (var d in dirs)
            {
                var rt = Load(System.IO.Path.Combine(d, System.IO.Path.GetFileName(a.Path)));
                if (rt != null && !rt.Ref) { q.IndexRuntime(rt, d); break; }
            }
        q.MapSource(srcDir, root);
        var outp = new List<string>();
        const string probe = " -- its result is null-checked: a version probe with a fallback";
        const string refOnlyWhy = " -- only a reference assembly (private members stripped) declares the type, no runtime copy beside the references: not checkable";
        for (int i = 0; i < asms.Length; i++)
        {
            if (asms[i] == null) continue;
            q.Check(asms[i], i < own);
            var file = Path.GetFileName(mods[i]);
            var pre = i < own ? "" : file + ": ";
            outp.AddRange(q.fails.Select(f => i < own ? f : "[WARN] harmony: " + pre + f));
            outp.AddRange(q.probes.Select(p => "[WARN] harmony: " + pre + p + probe));
            outp.AddRange(q.refOnly.Select(p => "[WARN] harmony: " + pre + p + refOnlyWhy));
            outp.AddRange(q.oks.Select(o => "[NOTE] harmony: " + pre + o));
            int skipped = q.nDynamic + q.nComputed + q.nUnloaded;
            if (q.nChecked + skipped == 0) continue;
            var why = new[] { (q.nDynamic, "non-literal lookup(s)"), (q.nComputed, "TargetMethod(s) / no declared target"), (q.nUnloaded, "in assemblies not loaded") }
                .Where(w => w.Item1 > 0).Select(w => $"{w.Item1} {w.Item2}");
            outp.Add($"[NOTE] harmony: {file} -- {q.nChecked} target(s) checked"
                + (skipped > 0 ? $", {skipped} not checkable statically ({string.Join(", ", why)})" : ""));
        }
        return outp.ToArray();
    }

    static Asm Load(string path)
    {
        try
        {
            if (!File.Exists(path)) return null;
            var pe = new PEReader(ImmutableArray.Create(File.ReadAllBytes(path)));
            if (!pe.HasMetadata) return null;
            var r = pe.GetMetadataReader();
            var isRef = r.IsAssembly && r.GetAssemblyDefinition().GetCustomAttributes()
                .Any(h => AttrName(r, r.GetCustomAttribute(h)) == "System.Runtime.CompilerServices.ReferenceAssemblyAttribute");
            return new Asm { Pe = pe, R = r, Ref = isRef, Path = path };
        }
        catch (Exception) { return null; }
    }

    void Index(Asm a)
    {
        var r = a.R;
        if (r.IsAssembly) loaded.Add(r.GetString(r.GetAssemblyDefinition().Name));
        foreach (var h in r.TypeDefinitions)
        {
            var n = Name(r, h);
            // A runtime definition replaces a reference-assembly one; otherwise the first wins.
            if (!types.TryAdd(n, (a, h)) && types[n].A.Ref && !a.Ref) types[n] = (a, h);
        }
        foreach (var h in r.ExportedTypes)
        {
            var e = r.GetExportedType(h);
            var ns = r.GetString(e.Namespace);
            if (e.IsForwarder) forwarded.Add(ns.Length == 0 ? r.GetString(e.Name) : ns + "." + r.GetString(e.Name));
        }
    }

    // A .NET (Core) runtime copy is a facade: System.Collections.dll only type-forwards List`1
    // to System.Private.CoreLib.dll beside it. Index what the forwards point to as well (#187).
    readonly HashSet<string> followed = new(StringComparer.OrdinalIgnoreCase);
    void IndexRuntime(Asm a, string dir)
    {
        Index(a);
        var r = a.R;
        foreach (var h in r.ExportedTypes)
        {
            var e = r.GetExportedType(h);
            if (!e.IsForwarder || e.Implementation.Kind != HandleKind.AssemblyReference) continue;
            var n = r.GetString(r.GetAssemblyReference((AssemblyReferenceHandle)e.Implementation).Name);
            if (!followed.Add(n)) continue;
            var t = Load(System.IO.Path.Combine(dir, n + ".dll"));
            if (t != null && !t.Ref) IndexRuntime(t, dir);
        }
    }

    // The assembly being checked first: plugins embed copies of each other's API classes
    // (EpicLoot ships its own Auga.API), and the first-indexed copy is not the one it calls.
    // ponytail: a type reference into a third assembly still takes the first-indexed copy.
    bool Get(string n, out (Asm A, TypeDefinitionHandle H) x) => local.TryGetValue(n, out x) || types.TryGetValue(n, out x);

    bool Unloaded(string asm, string type) => (asm != null && !loaded.Contains(asm)) || forwarded.Contains(type);

    // typeof(T) resolves by full name; a type NAME (HarmonyPatch("T", "M"), "T:M", TypeByName)
    // goes through AccessTools.TypeByName, whose last fallback is the simple name.
    string FindType(string name, bool byName)
    {
        var n = Norm(name);
        if (Get(n, out _)) return n;
        if (!byName) return null;
        if (bySimple == null)
        {
            bySimple = new();
            foreach (var k in types.Keys) bySimple.TryAdd(k.Substring(Math.Max(k.LastIndexOf('.'), k.LastIndexOf('+')) + 1), k);
        }
        return bySimple.TryGetValue(n, out var full) ? full : null;
    }

    // Patch class -> "file.cs:line", by declaration in the project's sources: Windows PDBs
    // (DebugType full/pdbonly, what these mods ship) are not readable here, and the class
    // is what the reader has to open. A name declared twice maps to nothing, not a guess.
    void MapSource(string srcDir, string root)
    {
        if (srcDir == null || !Directory.Exists(srcDir)) return;
        var decl = new Regex(@"\b(?:class|struct)\s+(\w+)");
        foreach (var f in Directory.EnumerateFiles(srcDir, "*.cs", SearchOption.AllDirectories))
        {
            var rel = Path.GetRelativePath(root, f).Replace('\\', '/');
            if (Regex.IsMatch(rel, @"(^|/)(bin|obj)/")) continue;
            var lines = File.ReadAllLines(f);
            for (int i = 0; i < lines.Length; i++)
                foreach (Match m in decl.Matches(lines[i]))
                {
                    var n = m.Groups[1].Value;
                    source[n] = source.ContainsKey(n) ? null : rel + ":" + (i + 1);
                }
        }
    }

    string Where(string typeName, string method)
    {
        // Lambdas and iterators live in compiler-generated <>c / <Foo>d__3 types: name the
        // user's type that holds them.
        var simple = typeName.Split('+').Where(s => !s.StartsWith("<")).LastOrDefault() ?? typeName;
        simple = simple.Substring(simple.LastIndexOf('.') + 1);
        return mapped && source.TryGetValue(simple, out var loc) && loc != null ? $"({loc}, {simple}.{method})" : $"({typeName}.{method})";
    }

    static string AttrName(MetadataReader r, CustomAttribute ca)
    {
        if (ca.Constructor.Kind == HandleKind.MethodDefinition)
            return Name(r, r.GetMethodDefinition((MethodDefinitionHandle)ca.Constructor).GetDeclaringType());
        if (ca.Constructor.Kind != HandleKind.MemberReference) return "";
        var p = r.GetMemberReference((MemberReferenceHandle)ca.Constructor).Parent;
        return p.Kind == HandleKind.TypeReference ? Name(r, (TypeReferenceHandle)p)
            : p.Kind == HandleKind.TypeDefinition ? Name(r, (TypeDefinitionHandle)p) : "";
    }

    static bool Has(MetadataReader r, CustomAttributeHandleCollection attrs, params string[] names) =>
        attrs.Any(h => names.Contains(AttrName(r, r.GetCustomAttribute(h))));

    void Check(Asm a, bool own)
    {
        mod = a;
        mapped = own; // the sources are this repository's: another assembly's API class is not ours
        local = new();
        foreach (var h in a.R.TypeDefinitions) local.TryAdd(Name(a.R, h), (a, h));
        fails = new(StringComparer.Ordinal);
        probes = new(StringComparer.Ordinal);
        refOnly = new(StringComparer.Ordinal);
        oks = new();
        stored = new();
        sinkLinks = new();
        condSinkLinks = new();
        returnCallSites = new();
        escapedReturns = new(StringComparer.Ordinal);
        poisonedSinks = new(StringComparer.Ordinal);
        callSiteId = 0;
        checkedSinks = new();
        writtenOutsideCtor = new(StringComparer.Ordinal);
        fieldAddrTaken = new(StringComparer.Ordinal);
        wocAll = false;
        ldftnMethods = new();
        fieldWriters = new(StringComparer.Ordinal);
        methodEffects = new();
        methodRefSites = new();
        methodLocInfo = new();
        fieldUseMethods = new(StringComparer.Ordinal);
        paramNullCache = new();
        retNullCache = new();
        mayWriteCache = new();
        cfgCache = new();
        nChecked = nDynamic = nComputed = nUnloaded = 0;
        CheckAttributes();
        guards = PrepareGuards();
        CheckIL();
        if (stored.Count > 0) ResolveStoredProbes();
        foreach (var (msg, sink) in stored) (checkedSinks.Contains(sink) ? probes : fails).Add(msg);
    }

    // Every [HarmonyPatch] on one element, merged the way Harmony merges them: later wins.
    // The argument's TYPE says which field it is, so the ~20 constructor overloads need no table.
    void Merge(Target t, CustomAttributeHandleCollection attrs)
    {
        var r = mod.R;
        foreach (var h in attrs)
        {
            var ca = r.GetCustomAttribute(h);
            if (AttrName(r, ca) != "HarmonyLib.HarmonyPatch") continue;
            var v = ca.DecodeValue(this);
            var strs = new List<string>();
            foreach (var a in v.FixedArguments)
            {
                if (a.Type == "System.Type" && a.Value is string ty) { t.Type = ty; t.ByName = false; }
                else if (a.Type == "System.String" && a.Value is string s) strs.Add(s);
                else if (a.Type == "HarmonyLib.MethodType" && a.Value is int k) t.Kind = k;
                else if (a.Type == "System.Type[]" && a.Value is ImmutableArray<CustomAttributeTypedArgument<string>> arr)
                    t.Args = arr.Select(e => Norm((string)e.Value ?? "")).ToArray();
            }
            // (string typeName, string methodName) is the only two-string form.
            if (strs.Count >= 2) { t.Type = strs[0]; t.Method = strs[1]; t.ByName = true; }
            else if (strs.Count == 1) t.Method = strs[0];
        }
    }

    static readonly string[] PatchNames = { "Prefix", "Postfix", "Transpiler", "Finalizer", "ILManipulator" };

    static string PatchKind(MetadataReader r, MethodDefinition m)
    {
        foreach (var h in m.GetCustomAttributes())
            switch (AttrName(r, r.GetCustomAttribute(h)))
            {
                case "HarmonyLib.HarmonyPrefix": return "Prefix";
                case "HarmonyLib.HarmonyPostfix": return "Postfix";
                case "HarmonyLib.HarmonyFinalizer": return "Finalizer";
                case "HarmonyLib.HarmonyTranspiler":
                case "HarmonyLib.HarmonyILManipulator": return "Transpiler";
                case "HarmonyLib.HarmonyReversePatch": return "ReversePatch";
            }
        var n = r.GetString(m.Name);
        return PatchNames.Contains(n) ? n : null;
    }

    void CheckAttributes()
    {
        var r = mod.R;
        foreach (var th in r.TypeDefinitions)
        {
            var td = r.GetTypeDefinition(th);
            var methods = td.GetMethods().Select(r.GetMethodDefinition).ToList();
            bool classHas = Has(r, td.GetCustomAttributes(), "HarmonyLib.HarmonyPatch");
            if (!classHas && !methods.Any(m => Has(r, m.GetCustomAttributes(), "HarmonyLib.HarmonyPatch"))) continue;
            // TargetMethod(s) computes the target at runtime: nothing static to check.
            if (methods.Any(m => r.GetString(m.Name) is "TargetMethod" or "TargetMethods"
                || Has(r, m.GetCustomAttributes(), "HarmonyLib.HarmonyTargetMethod", "HarmonyLib.HarmonyTargetMethods"))) { nComputed++; continue; }
            var classT = new Target();
            Merge(classT, td.GetCustomAttributes());
            var typeName = Name(r, th);
            foreach (var m in methods)
            {
                var kind = PatchKind(r, m);
                bool mHas = Has(r, m.GetCustomAttributes(), "HarmonyLib.HarmonyPatch");
                if ((kind == null && !mHas) || (!classHas && !mHas)) continue;
                var t = classT.Clone();
                Merge(t, m.GetCustomAttributes());
                if (t.Type == null) { nComputed++; continue; }
                var where = Where(typeName, r.GetString(m.Name));
                var err = Resolve(t, out var ta, out var tdef, out var target, out var label);
                if (err != null) { fails.Add($"{err} {where}"); continue; }
                if (ta == null) continue; // in an assembly not loaded: counted by Resolve
                nChecked++;
                if (listTargets) oks.Add($"OK {label} {where}");
                if (kind is "Prefix" or "Postfix" or "Finalizer") CheckParams(m, kind, ta, tdef, target, label, where);
            }
        }
    }

    static string Have(IEnumerable<ImmutableArray<string>> sigs)
    {
        var l = sigs.Select(p => "(" + string.Join(", ", p) + ")").ToList();
        return l.Count == 0 ? "" : "; have " + string.Join(" | ", l);
    }

    // null = resolved (or nothing checkable); otherwise the finding.
    string Resolve(Target t, out Asm a, out TypeDefinition td, out MethodDefinition? target, out string label)
    {
        a = null; td = default; target = null;
        var tn = FindType(t.Type, t.ByName);
        label = tn ?? Norm(t.Type);
        if (tn == null)
        {
            if (Unloaded(AsmOf(t.Type), label)) { nUnloaded++; return null; }
            return $"type {label} not found";
        }
        Get(tn, out var x);
        a = x.A;
        var r = a.R;
        td = r.GetTypeDefinition(x.H);
        int kind = t.Kind ?? 0;
        if (kind is 1 or 2)
        {
            label = $"{tn}.{t.Method}";
            foreach (var ph in td.GetProperties())
            {
                var pd = r.GetPropertyDefinition(ph);
                if (r.GetString(pd.Name) != t.Method) continue;
                var acc = kind == 1 ? pd.GetAccessors().Getter : pd.GetAccessors().Setter;
                if (acc.IsNil) return $"{label} has no {(kind == 1 ? "getter" : "setter")}";
                target = r.GetMethodDefinition(acc);
                return null;
            }
            return $"{label} property not found";
        }
        string name = kind == 3 ? ".ctor" : kind == 4 ? ".cctor" : t.Method;
        if (name == null) return null;
        label = kind == 3 ? $"{tn} constructor" : kind == 4 ? $"{tn} static constructor" : $"{tn}.{name}";
        var ms = td.GetMethods().Select(r.GetMethodDefinition).Where(m => r.GetString(m.Name) == name)
            .Select(m => (M: m, P: m.DecodeSignature(this, null).ParameterTypes)).ToList();
        // DeclaredConstructor with no argumentTypes means the parameterless one.
        var args = t.Args ?? (kind == 3 ? Array.Empty<string>() : null);
        var have = "";
        if (args != null && kind != 4)
        {
            // Type.GetMethod(name, flags, null, argumentTypes, ...) with the default binder:
            // the exact signature, else any overload the arguments are assignable to.
            var exact = ms.Where(m => m.P.SequenceEqual(args)).ToList();
            if (exact.Count == 0) { have = Have(ms.Select(m => m.P)); exact = ms.Where(m => Fits(m.P, args)).ToList(); }
            ms = exact;
            label += "(" + string.Join(", ", args) + ")";
        }
        if (ms.Count == 0) return $"{label} not found{have}";
        if (ms.Count > 1 && args == null) return $"{label} is ambiguous: {ms.Count} overloads and no argumentTypes";
        // Enumerator/Async patch MoveNext, whose parameters are not the method's.
        if (kind is not (5 or 6)) target = ms[0].M;
        return null;
    }

    bool Fits(ImmutableArray<string> par, string[] args) =>
        par.Length == args.Length && par.Zip(args, Assignable).All(b => b);

    // The default binder's test, on names: the same type, object, a generic parameter
    // (inferred), or a base type / interface of the argument. A type outside the loaded set
    // cannot be judged and passes.
    // ponytail: primitive widening (int for a long) and enum-for-underlying are binder rules
    // not modelled -- add them when a real mod trips them.
    bool Assignable(string to, string from)
    {
        if (from == null || to == from || to == "System.Object" || to.StartsWith("!")) return true;
        if (to.EndsWith("[]") && from.EndsWith("[]")) return Assignable(to[..^2], from[..^2]);
        var todo = new Stack<string>();
        todo.Push(from);
        var seen = new HashSet<string>();
        while (todo.Count > 0)
        {
            var n = todo.Pop();
            if (n == null) return true;
            if (n == to) return true;
            if (!seen.Add(n)) continue;
            if (!Get(n, out var x)) return true;
            var r = x.A.R;
            var d = r.GetTypeDefinition(x.H);
            if (!d.BaseType.IsNil) todo.Push(BaseName(r, d.BaseType));
            foreach (var ih in d.GetInterfaceImplementations()) todo.Push(BaseName(r, r.GetInterfaceImplementation(ih).Interface));
        }
        return false;
    }

    void CheckParams(MethodDefinition pm, string kind, Asm ta, TypeDefinition td, MethodDefinition? target, string label, string where)
    {
        var r = mod.R;
        var sig = pm.DecodeSignature(this, null);
        // [HarmonyArgument] renames a parameter; on the method it can rename any of them.
        bool renames = Has(r, pm.GetCustomAttributes(), "HarmonyLib.HarmonyArgument");
        var names = target is MethodDefinition t
            ? t.GetParameters().Select(ta.R.GetParameter).Where(p => p.SequenceNumber > 0).Select(p => ta.R.GetString(p.Name)).ToHashSet()
            : null;
        foreach (var ph in pm.GetParameters())
        {
            var p = r.GetParameter(ph);
            if (p.SequenceNumber == 0) continue;
            var n = r.GetString(p.Name);
            if (n.StartsWith("___"))
            {
                if (!HasMember(ta, td, n.Substring(3), false, "field"))
                    (stripped ? refOnly : fails).Add($"{label}: field {n.Substring(3)} not found (parameter {n}) {where}");
                continue;
            }
            if (n.StartsWith("__") || names == null || renames || names.Contains(n)) continue;
            if (Has(r, p.GetCustomAttributes(), "HarmonyLib.HarmonyArgument")) continue;
            var ptype = sig.ParameterTypes[p.SequenceNumber - 1];
            // A pass-through postfix takes the result as its first parameter, under any name.
            if (kind == "Postfix" && p.SequenceNumber == 1 && ptype == sig.ReturnType) continue;
            // A delegate parameter is Harmony's [HarmonyDelegate] injection, not an argument.
            if (IsDelegate(ptype)) continue;
            fails.Add($"{label} has no parameter '{n}' {where}");
        }
    }

    bool IsDelegate(string type)
    {
        if (!Get(type, out var x)) return false;
        var b = x.A.R.GetTypeDefinition(x.H).BaseType;
        return !b.IsNil && BaseName(x.A.R, b) == "System.MulticastDelegate";
    }

    string BaseName(MetadataReader r, EntityHandle b) => b.Kind switch
    {
        HandleKind.TypeDefinition => Name(r, (TypeDefinitionHandle)b),
        HandleKind.TypeReference => Name(r, (TypeReferenceHandle)b),
        HandleKind.TypeSpecification => r.GetTypeSpecification((TypeSpecificationHandle)b).DecodeSignature(this, null),
        _ => null,
    };

    // AccessTools.Field/Method/Property walk base types; the Declared* forms do not.
    bool HasMember(Asm a, TypeDefinition td, string name, bool declaredOnly, string what)
    {
        stripped = a.Ref; // the looked-up type only: a stripped System.Object must not hide a game type's missing field
        for (int guard = 0; guard < 64; guard++)
        {
            var r = a.R;
            bool hit = what switch
            {
                "field" => td.GetFields().Any(h => r.GetString(r.GetFieldDefinition(h).Name) == name),
                "method" => td.GetMethods().Any(h => r.GetString(r.GetMethodDefinition(h).Name) == name),
                _ => td.GetProperties().Any(h => r.GetString(r.GetPropertyDefinition(h).Name) == name),
            };
            if (hit) return true;
            if (declaredOnly || td.BaseType.IsNil) return false;
            var bn = BaseName(r, td.BaseType);
            if (bn == null || !Get(bn, out var x)) return true; // base not in the set: cannot say
            a = x.A;
            td = a.R.GetTypeDefinition(x.H);
        }
        return true;
    }

    // Every overload of `name` on the type and, unless declaredOnly, its base types.
    // open = the walk left the loaded set, so an absence proves nothing.
    List<ImmutableArray<string>> Overloads(Asm a, TypeDefinition td, string name, bool declaredOnly, out bool open)
    {
        var res = new List<ImmutableArray<string>>();
        open = true;
        stripped = a.Ref; // the looked-up type only: a stripped System.Object must not hide a game type's missing field
        for (int guard = 0; guard < 64; guard++)
        {
            var r = a.R;
            foreach (var h in td.GetMethods())
            {
                var m = r.GetMethodDefinition(h);
                if (r.GetString(m.Name) == name) res.Add(m.DecodeSignature(this, null).ParameterTypes);
            }
            if (declaredOnly || td.BaseType.IsNil) { open = false; return res; }
            var bn = BaseName(r, td.BaseType);
            if (bn == null || !Get(bn, out var x)) return res;
            a = x.A;
            td = a.R.GetTypeDefinition(x.H);
        }
        return res;
    }

    // ---- IL ------------------------------------------------------------------------------

    static readonly Dictionary<ushort, OpCode> Ops = typeof(OpCodes)
        .GetFields(BindingFlags.Public | BindingFlags.Static)
        .Select(f => (OpCode)f.GetValue(null)).ToDictionary(o => (ushort)o.Value);

    readonly struct Ins
    {
        public readonly int Off, Arg;
        public readonly OpCode Op;
        public readonly int[] Switch;
        public Ins(int off, OpCode op, int arg, int[] sw = null) { Off = off; Op = op; Arg = arg; Switch = sw; }
    }

    static List<Ins> Decode(BlobReader il, HashSet<int> targets)
    {
        var list = new List<Ins>();
        while (il.RemainingBytes > 0)
        {
            int off = il.Offset;
            ushort v = il.ReadByte();
            if (v == 0xFE) v = (ushort)(0xFE00 | il.ReadByte());
            if (!Ops.TryGetValue(v, out var op)) return null;
            int arg = 0;
            int[] sw = null;
            switch (op.OperandType)
            {
                case OperandType.InlineNone: break;
                case OperandType.ShortInlineBrTarget: arg = il.ReadSByte(); targets.Add(il.Offset + arg); break;
                case OperandType.InlineBrTarget: arg = il.ReadInt32(); targets.Add(il.Offset + arg); break;
                case OperandType.ShortInlineI: arg = op == OpCodes.Ldc_I4_S ? il.ReadSByte() : il.ReadByte(); break;
                case OperandType.ShortInlineVar: arg = il.ReadByte(); break;
                case OperandType.InlineVar: arg = il.ReadUInt16(); break;
                case OperandType.InlineI8:
                case OperandType.InlineR: il.ReadInt64(); break;
                case OperandType.InlineSwitch:
                    int n = il.ReadInt32(), end = il.Offset + 4 * n;
                    sw = new int[n];
                    for (int k = 0; k < n; k++) { int to = end + il.ReadInt32(); sw[k] = to; targets.Add(to); }
                    break;
                default: arg = il.ReadInt32(); break;
            }
            list.Add(new Ins(off, op, arg, sw));
        }
        return list;
    }

    static EntityHandle Tok(int t) => MetadataTokens.EntityHandle(t);

    static int? Ldc(Ins x)
    {
        int v = x.Op.Value;
        if (v >= 0x15 && v <= 0x1E) return v - 0x16; // ldc.i4.m1 .. ldc.i4.8
        if (x.Op == OpCodes.Ldc_I4_S || x.Op == OpCodes.Ldc_I4) return x.Arg;
        return null;
    }

    static int Loc(Ins x, bool store)
    {
        int v = x.Op.Value;
        if (store)
        {
            if (v >= 0x0A && v <= 0x0D) return v - 0x0A; // stloc.0-3
            if (x.Op == OpCodes.Stloc_S || x.Op == OpCodes.Stloc) return x.Arg;
        }
        else
        {
            if (v >= 0x06 && v <= 0x09) return v - 0x06; // ldloc.0-3
            if (x.Op == OpCodes.Ldloc_S || x.Op == OpCodes.Ldloc) return x.Arg;
        }
        return -1;
    }

    // Pop1_pop1 -> 2, Popi_popi_popi -> 3, Pop0/Push0 -> 0. Varpop/Varpush occur only on the
    // calls and returns handled before this is asked.
    static int Count(StackBehaviour b)
    {
        var s = b.ToString();
        return s.EndsWith("0") || s.StartsWith("Var") ? 0 : s.Split('_').Length;
    }

    static bool BranchOnValue(OpCode op) =>
        op == OpCodes.Brtrue || op == OpCodes.Brtrue_S || op == OpCodes.Brfalse || op == OpCodes.Brfalse_S;

    static bool IsKnownNullEquality(string parent, string name, out bool isEq)
    {
        isEq = name == "op_Equality";
        if (!isEq && name != "op_Inequality") return false;
        return parent is "System.Type" or "System.Reflection.MethodBase" or "System.Reflection.MethodInfo"
            or "System.Reflection.FieldInfo" or "System.Reflection.PropertyInfo" or "System.Reflection.MemberInfo"
            or "System.Reflection.ConstructorInfo" or "System.Delegate" or "System.MulticastDelegate"
            or "System.String" or "UnityEngine.Object";
    }

    // The value just pushed is tested against null at k: `x?.`, `x ?? y`, `if (x != null)`.
    bool NullCheckAt(List<Ins> ins, int k)
    {
        if (k >= ins.Count) return false;
        var op = ins[k].Op;
        if (BranchOnValue(op)) return true;
        if (k + 1 >= ins.Count) return false;
        var next = ins[k + 1].Op;
        if (op == OpCodes.Dup) return BranchOnValue(next);
        if (op != OpCodes.Ldnull) return false;
        if (next == OpCodes.Ceq || next == OpCodes.Cgt_Un || next == OpCodes.Beq || next == OpCodes.Beq_S
            || next == OpCodes.Bne_Un || next == OpCodes.Bne_Un_S) return true;
        if (next != OpCodes.Call) return false;
        var c = Callee(mod.R, Tok(ins[k + 1].Arg));
        return IsKnownNullEquality(c.Parent, c.Name, out _);
    }

    bool IsCompilerGenerated(TypeDefinition td)
    {
        for (int g = 0; g < 8; g++)
        {
            if (Has(mod.R, td.GetCustomAttributes(), "System.Runtime.CompilerServices.CompilerGeneratedAttribute")) return true;
            var d = td.GetDeclaringType();
            if (d.IsNil) return false;
            td = mod.R.GetTypeDefinition(d);
        }
        return false;
    }

    bool IsCompilerGenerated(MethodDefinition md) =>
        Has(mod.R, md.GetCustomAttributes(), "System.Runtime.CompilerServices.CompilerGeneratedAttribute");

    string LocalFieldName(int tokVal)
    {
        var fh = Tok(tokVal);
        return fh.Kind == HandleKind.FieldDefinition ? mod.R.GetString(mod.R.GetFieldDefinition((FieldDefinitionHandle)fh).Name) : null;
    }

    // Build CFG successors (including switch, exception handler edges, iterator state-machine
    // transitions, and constant-bool short-circuit trampolines) plus offset map and in-degrees.
    (Dictionary<int, int> OffToIdx, List<int>[] Succ, int[] InDeg) BuildCfg(MethodBodyBlock body, List<Ins> ins, HashSet<int> targets, MethodDefinition? md = null)
    {
        var offToIdx = new Dictionary<int, int>(ins.Count);
        for (int idx = 0; idx < ins.Count; idx++) offToIdx[ins[idx].Off] = idx;
        int BrTarget(int b) => b + 1 < ins.Count && offToIdx.TryGetValue(ins[b + 1].Off + ins[b].Arg, out var t) ? t : -1;
        var succ = new List<int>[ins.Count];
        for (int j = 0; j < ins.Count; j++)
        {
            var list = new List<int>(2);
            var jop = ins[j].Op;
            bool fall = jop.FlowControl is not (FlowControl.Branch or FlowControl.Return or FlowControl.Throw);
            if (fall && j + 1 < ins.Count) list.Add(j + 1);
            if (jop.OperandType is OperandType.ShortInlineBrTarget or OperandType.InlineBrTarget)
            {
                int t = BrTarget(j);
                if (t >= 0) list.Add(t);
            }
            else if (ins[j].Switch != null)
            {
                foreach (int off in ins[j].Switch) if (offToIdx.TryGetValue(off, out int t)) list.Add(t);
            }
            foreach (var er in body.ExceptionRegions)
                if (ins[j].Off >= er.TryOffset && ins[j].Off < er.TryOffset + er.TryLength && offToIdx.TryGetValue(er.HandlerOffset, out int ht))
                    list.Add(ht);
            succ[j] = list;
        }
        // Compiler-generated IEnumerator.MoveNext() dispatches on `this.<>1__state`: entry starts
        // at state 0, and state k >= 1 is only reachable after a `yield return` stores k into <>1__state.
        if (md is MethodDefinition m && ins.Count > 5 && mod.R.GetString(m.Name) == "MoveNext"
            && IsCompilerGenerated(mod.R.GetTypeDefinition(m.GetDeclaringType()))
            && ins[0].Op == OpCodes.Ldarg_0 && ins[1].Op == OpCodes.Ldfld && LocalFieldName(ins[1].Arg) == "<>1__state")
        {
            int stateTok = ins[1].Arg;
            int stateLoc = Loc(ins[2], true);
            int swIdx = -1;
            int lim = Math.Min(ins.Count, 12);
            for (int j = 2; j < lim; j++)
            {
                if (ins[j].Switch != null && (j == 2 || (stateLoc >= 0 && Loc(ins[j - 1], false) == stateLoc)))
                {
                    swIdx = j;
                    break;
                }
            }
            if (swIdx >= 0 && ins[swIdx].Switch is int[] sw && sw.Length > 1 && offToIdx.TryGetValue(sw[0], out int s0))
            {
                var swList = new List<int>(2);
                if (swIdx + 1 < ins.Count) swList.Add(swIdx + 1);
                swList.Add(s0);
                foreach (var er in body.ExceptionRegions)
                    if (ins[swIdx].Off >= er.TryOffset && ins[swIdx].Off < er.TryOffset + er.TryLength && offToIdx.TryGetValue(er.HandlerOffset, out int ht))
                        swList.Add(ht);
                succ[swIdx] = swList;
                for (int w = 1; w < ins.Count; w++)
                    if (ins[w].Op == OpCodes.Stfld && ins[w].Arg == stateTok && !targets.Contains(ins[w].Off)
                        && Ldc(ins[w - 1]) is int stNum && stNum >= 1 && stNum < sw.Length
                        && offToIdx.TryGetValue(sw[stNum], out int resumeIdx))
                        succ[w].Add(resumeIdx);
            }
            else
            {
                // Single-yield (brfalse/beq) or unmodeled iterator dispatch: keep entry conservative
                // and connect every yield state store (k >= 1 or unknown) to its resume target (or 0)
                // so post-yield writes/derefs remain reachable after `yield return`.
                int state1Target = -1;
                int lim1 = Math.Min(ins.Count, 20);
                for (int j = 2; j + 2 < lim1; j++)
                {
                    if (stateLoc >= 0 && Loc(ins[j], false) == stateLoc && ins[j + 1].Op == OpCodes.Ldc_I4_1)
                    {
                        var op2 = ins[j + 2].Op;
                        if (op2 == OpCodes.Beq || op2 == OpCodes.Beq_S) { state1Target = BrTarget(j + 2); break; }
                        if (op2 == OpCodes.Bne_Un || op2 == OpCodes.Bne_Un_S) { state1Target = j + 3 < ins.Count ? j + 3 : -1; break; }
                        if (op2 == OpCodes.Sub && j + 3 < ins.Count && (ins[j + 3].Op == OpCodes.Brfalse || ins[j + 3].Op == OpCodes.Brfalse_S))
                        { state1Target = BrTarget(j + 3); break; }
                    }
                }
                for (int w = 1; w < ins.Count; w++)
                {
                    if (ins[w].Op != OpCodes.Stfld || ins[w].Arg != stateTok) continue;
                    int? stNum = !targets.Contains(ins[w].Off) ? Ldc(ins[w - 1]) : null;
                    if (stNum is int k && k <= 0) continue; // -1 (running) / -2 (completed) do not resume
                    int resume = stNum == 1 && state1Target >= 0 ? state1Target : 0;
                    if (!succ[w].Contains(resume)) succ[w].Add(resume);
                }
            }
        }
        // Short-circuit `||` / `&&` and ternary-null trampolines: a literal `0`/`1` or `null`
        // flowing directly into a branch (or known reference-null `==`/`!=` + branch) determines the
        // exact branch direction so the constant side never leaks into the opposite branch.
        for (int j = 0; j < ins.Count; j++)
        {
            bool isNull = ins[j].Op == OpCodes.Ldnull;
            if (!isNull && ins[j].Op != OpCodes.Ldc_I4_0 && ins[j].Op != OpCodes.Ldc_I4_1) continue;
            int c = ins[j].Op == OpCodes.Ldc_I4_1 ? 1 : 0;
            int k = j + 1;
            for (int hops = 0; hops < 2 && k < ins.Count && (ins[k].Op == OpCodes.Br || ins[k].Op == OpCodes.Br_S); hops++)
            {
                int next = BrTarget(k);
                if (next < 0) { k = ins.Count; break; }
                k = next;
            }
            if (isNull && k + 1 < ins.Count && ins[k].Op == OpCodes.Ldnull && !targets.Contains(ins[k + 1].Off))
            {
                var op2 = ins[k + 1].Op;
                if (op2 == OpCodes.Beq || op2 == OpCodes.Beq_S || op2 == OpCodes.Bne_Un || op2 == OpCodes.Bne_Un_S)
                {
                    int nullDest = (op2 == OpCodes.Beq || op2 == OpCodes.Beq_S) ? BrTarget(k + 1) : (k + 2 < ins.Count ? k + 2 : -1);
                    if (nullDest >= 0)
                    {
                        var nl = new List<int>(1) { nullDest };
                        foreach (var er in body.ExceptionRegions)
                            if (ins[j].Off >= er.TryOffset && ins[j].Off < er.TryOffset + er.TryLength && offToIdx.TryGetValue(er.HandlerOffset, out int ht))
                                nl.Add(ht);
                        succ[j] = nl;
                    }
                    continue;
                }
                bool eqNull = op2 == OpCodes.Ceq;
                bool neqNull = op2 == OpCodes.Cgt_Un;
                if (!eqNull && !neqNull && op2 == OpCodes.Call)
                {
                    var callee = Callee(mod.R, Tok(ins[k + 1].Arg));
                    if (IsKnownNullEquality(callee.Parent, callee.Name, out bool isEq)) { eqNull = isEq; neqNull = !isEq; }
                }
                if (!eqNull && !neqNull) continue;
                c = eqNull ? 1 : 0;
                k += 2;
            }
            if (!isNull && k + 2 < ins.Count && Loc(ins[k], true) is int tb && tb >= 0
                && Loc(ins[k + 1], false) == tb && !targets.Contains(ins[k + 1].Off) && !targets.Contains(ins[k + 2].Off))
                k += 2;
            if (k >= ins.Count || !BranchOnValue(ins[k].Op)) continue;
            bool isBrTrue = ins[k].Op == OpCodes.Brtrue || ins[k].Op == OpCodes.Brtrue_S;
            bool taken = isBrTrue ? (c != 0) : (c == 0);
            int dest = taken ? BrTarget(k) : (k + 1 < ins.Count ? k + 1 : -1);
            if (dest < 0) continue;
            var list = new List<int>(1) { dest };
            foreach (var er in body.ExceptionRegions)
                if (ins[j].Off >= er.TryOffset && ins[j].Off < er.TryOffset + er.TryLength && offToIdx.TryGetValue(er.HandlerOffset, out int ht))
                    list.Add(ht);
            succ[j] = list;
        }
        var inDeg = new int[ins.Count];
        for (int j = 0; j < ins.Count; j++)
            foreach (int v in succ[j]) inDeg[v]++;
        return (offToIdx, succ, inDeg);
    }

    // If the value loaded at `j` is null-tested by a conditional branch, returns the branch
    // edge `(From, To)` along which the value is guaranteed non-null.
    (int From, int To)? NonNullBranchEdge(List<Ins> ins, Dictionary<int, int> offToIdx, int[] inDeg, int j)
    {
        if (j + 1 >= ins.Count) return null;
        int BrTarget(int b) => b + 1 < ins.Count && offToIdx.TryGetValue(ins[b + 1].Off + ins[b].Arg, out var t) ? t : -1;
        int k = j + 1;
        if (ins[k].Op == OpCodes.Dup && k + 1 < ins.Count) k++;
        var op1 = ins[k].Op;
        if (op1 == OpCodes.Brfalse || op1 == OpCodes.Brfalse_S) return k + 1 < ins.Count ? (k, k + 1) : null;
        if (op1 == OpCodes.Brtrue || op1 == OpCodes.Brtrue_S) { int t = BrTarget(k); return t >= 0 ? (k, t) : null; }
        if (op1 != OpCodes.Ldnull || k + 1 >= ins.Count) return null;
        var op2 = ins[k + 1].Op;
        if (op2 == OpCodes.Beq || op2 == OpCodes.Beq_S) return k + 2 < ins.Count ? (k + 1, k + 2) : null;
        if (op2 == OpCodes.Bne_Un || op2 == OpCodes.Bne_Un_S) { int t = BrTarget(k + 1); return t >= 0 ? (k + 1, t) : null; }
        bool eqNull = op2 == OpCodes.Ceq;
        bool neqNull = op2 == OpCodes.Cgt_Un;
        if (!eqNull && !neqNull && op2 == OpCodes.Call)
        {
            var callee = Callee(mod.R, Tok(ins[k + 1].Arg));
            if (IsKnownNullEquality(callee.Parent, callee.Name, out bool isEq)) { eqNull = isEq; neqNull = !isEq; }
        }
        if (!eqNull && !neqNull) return null;
        int b = k + 2;
        if (b >= ins.Count || inDeg[b] > 1) return null;
        // Last term of a short-circuit `||` / `&&` jumps over the constant-bool trampoline to the branch.
        // Only follow when the join has in-degree 1 after the constant-bool side bypassed it.
        if (ins[b].Op == OpCodes.Br || ins[b].Op == OpCodes.Br_S)
        {
            int bt = BrTarget(b);
            if (bt < 0 || inDeg[bt] != 1) return null;
            b = bt;
        }
        // Debug builds spill the bool comparison into a temp local before branching.
        if (b + 2 < ins.Count && Loc(ins[b], true) is int tb && tb >= 0 && Loc(ins[b + 1], false) == tb
            && inDeg[b + 1] == 1 && inDeg[b + 2] == 1) b += 2;
        if (b >= ins.Count) return null;
        var bop = ins[b].Op;
        if (bop == OpCodes.Brtrue || bop == OpCodes.Brtrue_S) { int to = eqNull ? b + 1 : BrTarget(b); return to >= 0 && to < ins.Count ? (b, to) : null; }
        if (bop == OpCodes.Brfalse || bop == OpCodes.Brfalse_S) { int to = eqNull ? BrTarget(b) : b + 1; return to >= 0 && to < ins.Count ? (b, to) : null; }
        return null;
    }

    static int ArgLoad(Ins x)
    {
        int v = x.Op.Value;
        return v >= 0x02 && v <= 0x05 ? v - 0x02 : x.Op == OpCodes.Ldarg_S || x.Op == OpCodes.Ldarg ? x.Arg : -1;
    }

    // True if a virtual `callvirt` can dispatch to a derived override whose body we cannot assume.
    bool IsOverridable(OpCode callOp, EntityHandle h)
    {
        if (callOp != OpCodes.Callvirt || h.Kind != HandleKind.MethodDefinition) return false;
        var md = mod.R.GetMethodDefinition((MethodDefinitionHandle)h);
        if ((md.Attributes & MethodAttributes.Virtual) == 0 || (md.Attributes & MethodAttributes.Final) != 0) return false;
        var td = mod.R.GetTypeDefinition(md.GetDeclaringType());
        return (td.Attributes & TypeAttributes.Sealed) == 0;
    }

    // Conservative return-nullness check for a same-assembly `ParamNullChecked` helper: returns
    // false ONLY when every `ret` is proven non-null (typeof/string/newobj/newarr or the already
    // null-guarded parameter `checkedArgIdx`). Unknown calls (`Fallback()`), `ldnull`, fields,
    // `starg` reassignments, or overridable virtual dispatches conservatively return true.
    bool MethodMayReturnNull(OpCode callOp, EntityHandle h, int checkedArgIdx)
    {
        if (IsOverridable(callOp, h) || h.Kind != HandleKind.MethodDefinition) return true;
        int row = MetadataTokens.GetRowNumber((MethodDefinitionHandle)h);
        var key = (callOp, row, checkedArgIdx);
        if (retNullCache.TryGetValue(key, out bool cached)) return cached;
        return retNullCache[key] = MethodMayReturnNullCore((MethodDefinitionHandle)h, checkedArgIdx);
    }

    bool MethodMayReturnNullCore(MethodDefinitionHandle mh, int checkedArgIdx)
    {
        var md = mod.R.GetMethodDefinition(mh);
        if (md.RelativeVirtualAddress == 0) return true;
        var body = mod.Pe.GetMethodBody(md.RelativeVirtualAddress);
        var targets = new HashSet<int>();
        var ins = Decode(body.GetILReader(), targets);
        if (ins == null || ins.Count == 0) return true;
        // Reassigning or taking the address of the checked parameter (`starg`/`ldarga`) invalidates its non-null proof.
        foreach (var ix in ins)
            if ((ix.Op == OpCodes.Starg || ix.Op == OpCodes.Starg_S || ix.Op == OpCodes.Ldarga || ix.Op == OpCodes.Ldarga_S) && ix.Arg == checkedArgIdx) return true;
        // A local is guaranteed non-null only if every store to it is proven non-null (handles Debug spill).
        var locNonNull = new Dictionary<int, bool>();
        var joinVal = new Dictionary<int, bool>();
        var st = new List<bool>();
        bool prevFall = false;
        bool PopB() { if (st.Count == 0) return false; bool v = st[^1]; st.RemoveAt(st.Count - 1); return v; }
        for (int j = 0; j < ins.Count; j++)
        {
            var x = ins[j];
            var op = x.Op;
            if (targets.Contains(x.Off))
            {
                bool hasJoin = joinVal.TryGetValue(x.Off, out bool jv);
                if (prevFall && st.Count > 0)
                {
                    bool fv = st[^1];
                    st.Clear();
                    st.Add(hasJoin ? (jv && fv) : fv);
                }
                else
                {
                    st.Clear();
                    if (hasJoin) st.Add(jv);
                }
            }
            prevFall = op.FlowControl is not (FlowControl.Branch or FlowControl.Return or FlowControl.Throw);
            if (op == OpCodes.Br || op == OpCodes.Br_S)
            {
                if (st.Count > 0 && j + 1 < ins.Count)
                {
                    int to = ins[j + 1].Off + x.Arg;
                    bool v = PopB();
                    joinVal[to] = joinVal.TryGetValue(to, out bool pv) ? (pv && v) : v;
                }
                st.Clear();
                continue;
            }
            if (op == OpCodes.Ret)
            {
                if (st.Count == 0 || !PopB()) return true;
                st.Clear();
                continue;
            }
            if (op == OpCodes.Ldstr) { st.Add(true); continue; }
            if (op == OpCodes.Ldnull || op == OpCodes.Ldtoken || Ldc(x) != null) { st.Add(false); continue; }
            if (op == OpCodes.Newarr) { PopB(); st.Add(true); continue; }
            if (op == OpCodes.Dup) { st.Add(st.Count > 0 && st[^1]); continue; }
            int a = ArgLoad(x);
            if (a >= 0) { st.Add(a == checkedArgIdx); continue; }
            int ld = Loc(x, false);
            if (ld >= 0) { st.Add(locNonNull.TryGetValue(ld, out bool ok) && ok); continue; }
            int sl = Loc(x, true);
            if (sl >= 0)
            {
                bool v = PopB();
                locNonNull[sl] = locNonNull.TryGetValue(sl, out bool prev) ? (prev && v) : v;
                continue;
            }
            if (op == OpCodes.Call || op == OpCodes.Callvirt || op == OpCodes.Newobj)
            {
                var (parent, name, sig, _) = Callee(mod.R, Tok(x.Arg));
                if (sig == null) return true;
                for (int k = 0; k < sig.Value.ParameterTypes.Length; k++) PopB();
                if (sig.Value.Header.IsInstance && op != OpCodes.Newobj) PopB();
                if (op == OpCodes.Newobj) st.Add(true);
                else if (sig.Value.ReturnType != "System.Void")
                    st.Add(parent == "System.Type" && name == "GetTypeFromHandle");
                continue;
            }
            if (op.FlowControl is FlowControl.Branch or FlowControl.Return or FlowControl.Throw || op == OpCodes.Calli) { st.Clear(); continue; }
            for (int k = Count(op.StackBehaviourPop); k > 0; k--) PopB();
            for (int k = Count(op.StackBehaviourPush); k > 0; k--) st.Add(false);
        }
        return false;
    }

    // A method of this assembly that null-checks its parameter k: `Method(Type type, ...)
    // { type == null ? null : ... }` handles the null a failed lookup hands it (#212),
    // provided no non-check use of parameter k is reachable along a path where k may be null.
    bool ParamNullChecked(OpCode callOp, EntityHandle h, bool instance, int k)
    {
        if (IsOverridable(callOp, h) || h.Kind != HandleKind.MethodDefinition) return false;
        int row = MetadataTokens.GetRowNumber((MethodDefinitionHandle)h);
        var key = (callOp, row, instance, k);
        if (paramNullCache.TryGetValue(key, out bool cached)) return cached;
        return paramNullCache[key] = ParamNullCheckedCore((MethodDefinitionHandle)h, instance, k);
    }

    bool ParamNullCheckedCore(MethodDefinitionHandle mh, bool instance, int k)
    {
        var md = mod.R.GetMethodDefinition(mh);
        if (md.RelativeVirtualAddress == 0) return false;
        var body = mod.Pe.GetMethodBody(md.RelativeVirtualAddress);
        var targets = new HashSet<int>();
        var ins = Decode(body.GetILReader(), targets);
        if (ins == null || ins.Count == 0) return false;
        int idx = k + (instance ? 1 : 0);
        foreach (var ix in ins)
            if ((ix.Op == OpCodes.Starg || ix.Op == OpCodes.Starg_S || ix.Op == OpCodes.Ldarga || ix.Op == OpCodes.Ldarga_S) && ix.Arg == idx) return false;
        var (offToIdx, succ, inDeg) = BuildCfg(body, ins, targets);
        bool hasCheck = false;
        var nonNullEdges = new HashSet<(int, int)>();
        var unsafeUses = new HashSet<int>();
        for (int j = 0; j < ins.Count; j++)
        {
            if (ArgLoad(ins[j]) != idx) continue;
            if (NullCheckAt(ins, j + 1))
            {
                hasCheck = true;
                if (NonNullBranchEdge(ins, offToIdx, inDeg, j) is (int from, int to)) nonNullEdges.Add((from, to));
            }
            else unsafeUses.Add(j);
        }
        if (!hasCheck) return false;
        if (unsafeUses.Count == 0) return true;
        var seen = new bool[ins.Count];
        var q = new Queue<int>();
        seen[0] = true;
        q.Enqueue(0);
        while (q.Count > 0)
        {
            int u = q.Dequeue();
            if (unsafeUses.Contains(u)) return false;
            if ((ins[u].Op == OpCodes.Starg || ins[u].Op == OpCodes.Starg_S) && ins[u].Arg == idx) continue;
            foreach (int v in succ[u])
            {
                if (seen[v] || nonNullEdges.Contains((u, v))) continue;
                seen[v] = true;
                q.Enqueue(v);
            }
        }
        return true;
    }

    static string Sink(Ins x, string locKey)
    {
        int l = Loc(x, true);
        if (l >= 0) return locKey + l;
        return x.Op == OpCodes.Stfld || x.Op == OpCodes.Stsfld ? "F" + x.Arg : null;
    }

    V TypeTok(MetadataReader r, EntityHandle h) => h.Kind switch
    {
        HandleKind.TypeDefinition => T(Name(r, (TypeDefinitionHandle)h)),
        HandleKind.TypeReference => T(Name(r, (TypeReferenceHandle)h), Scope(r, (TypeReferenceHandle)h)),
        HandleKind.TypeSpecification => T(r.GetTypeSpecification((TypeSpecificationHandle)h).DecodeSignature(this, null)),
        _ => null,
    };

    static string FieldName(MetadataReader r, EntityHandle h)
    {
        if (h.Kind != HandleKind.MemberReference) return null;
        var f = r.GetMemberReference((MemberReferenceHandle)h);
        return f.Parent.Kind == HandleKind.TypeReference ? Name(r, (TypeReferenceHandle)f.Parent) + "::" + r.GetString(f.Name) : null;
    }

    (string Parent, string Name, MethodSignature<string>? Sig, ImmutableArray<string> Gen) Callee(MetadataReader r, EntityHandle h)
    {
        var gen = ImmutableArray<string>.Empty;
        if (h.Kind == HandleKind.MethodSpecification)
        {
            var ms = r.GetMethodSpecification((MethodSpecificationHandle)h);
            gen = ms.DecodeSignature(this, null);
            h = ms.Method;
        }
        if (h.Kind == HandleKind.MethodDefinition)
        {
            var md = r.GetMethodDefinition((MethodDefinitionHandle)h);
            return (Name(r, md.GetDeclaringType()), r.GetString(md.Name), md.DecodeSignature(this, null), gen);
        }
        if (h.Kind != HandleKind.MemberReference) return (null, null, null, gen);
        var mr = r.GetMemberReference((MemberReferenceHandle)h);
        if (mr.GetKind() != MemberReferenceKind.Method) return (null, null, null, gen);
        return (BaseName(r, mr.Parent), r.GetString(mr.Name), mr.DecodeMethodSignature(this, null), gen);
    }

    // "PatchClass|TypeName" pairs a Prepare() null-checks TypeByName("TypeName") for. Prepare
    // false skips the whole patch class: Harmony never calls its TargetMethod (#215).
    // shortcut: any null check counts (`== null` too) and only a literal TypeByName right before it;
    // read the branch direction / a stored local when a real mod needs it.
    HashSet<string> guards;
    string scanType, scanMethod;
    HashSet<string> PrepareGuards()
    {
        var r = mod.R;
        var g = new HashSet<string>(StringComparer.Ordinal);
        foreach (var mh in r.MethodDefinitions)
        {
            var m = r.GetMethodDefinition(mh);
            if (m.RelativeVirtualAddress == 0 || r.GetString(m.Name) != "Prepare") continue;
            List<Ins> ins;
            try { ins = Decode(mod.Pe.GetMethodBody(m.RelativeVirtualAddress).GetILReader(), new HashSet<int>()); }
            catch (BadImageFormatException) { continue; }
            catch (ArgumentException) { continue; }
            if (ins == null) continue;
            for (int i = 1; i < ins.Count; i++)
            {
                if (ins[i - 1].Op != OpCodes.Ldstr || ins[i].Op != OpCodes.Call || !NullCheckAt(ins, i + 1)) continue;
                var c = Callee(r, Tok(ins[i].Arg));
                if (c.Parent == "HarmonyLib.AccessTools" && c.Name == "TypeByName")
                    g.Add(Name(r, m.GetDeclaringType()) + "|" + Norm(r.GetUserString((UserStringHandle)MetadataTokens.Handle(ins[i - 1].Arg))));
            }
        }
        return g;
    }

    void CheckIL()
    {
        var r = mod.R;
        foreach (var mh in r.MethodDefinitions)
        {
            var m = r.GetMethodDefinition(mh);
            if (m.RelativeVirtualAddress == 0) continue;
            // A body this reader cannot follow (obfuscated, hand-written): nothing checked, nothing claimed.
            try { Scan(mh, m); }
            catch (BadImageFormatException) { wocAll = true; methodEffects[MetadataTokens.GetRowNumber(mh)] = (null, null, true); }
            catch (ArgumentException) { wocAll = true; methodEffects[MetadataTokens.GetRowNumber(mh)] = (null, null, true); }
        }
    }

    void Scan(MethodDefinitionHandle mh, MethodDefinition m)
    {
        var r = mod.R;
        int methodRow = MetadataTokens.GetRowNumber(mh);
        var body = mod.Pe.GetMethodBody(m.RelativeVirtualAddress);
        var targets = new HashSet<int>();
        var ins = Decode(body.GetILReader(), targets);
        if (ins == null) { wocAll = true; methodEffects[methodRow] = (null, null, true); return; }
        bool hasRet = m.DecodeSignature(this, null).ReturnType != "System.Void";
        foreach (var er in body.ExceptionRegions)
        {
            targets.Add(er.HandlerOffset);
            if (er.Kind == ExceptionRegionKind.Filter) targets.Add(er.FilterOffset);
        }
        scanType = Name(r, m.GetDeclaringType());
        scanMethod = r.GetString(m.Name);
        bool notCtor = scanMethod is not (".ctor" or ".cctor");
        HashSet<string> mWrites = null;
        List<int> mDirectCalls = null;
        bool mHasExtCall = false;
        void RecordWrite(string fk, bool addrTaken)
        {
            (mWrites ??= new(StringComparer.Ordinal)).Add(fk);
            if (notCtor) writtenOutsideCtor.Add(fk);
            if (addrTaken) fieldAddrTaken.Add(fk);
            if (!fieldWriters.TryGetValue(fk, out var ws)) fieldWriters[fk] = ws = new();
            ws.Add(methodRow);
        }
        void RecordRefSite(int targetRow, int at)
        {
            if (!methodRefSites.TryGetValue(targetRow, out var list)) methodRefSites[targetRow] = list = new();
            list.Add((methodRow, at));
        }
        var locKey = "L" + methodRow + ":";
        var locVer = new Dictionary<int, int>();
        string CurLoc(int l) => locKey + l + "#" + (locVer.TryGetValue(l, out var v) ? v : 0);
        string NewLoc(int l) => locKey + l + "#" + (locVer[l] = (locVer.TryGetValue(l, out var v) ? v : 0) + 1);
        string PeekSink(Ins insNext)
        {
            int l = Loc(insNext, true);
            if (l >= 0) return locKey + l + "#" + ((locVer.TryGetValue(l, out var v) ? v : 0) + 1);
            return insNext.Op == OpCodes.Stfld || insNext.Op == OpCodes.Stsfld ? "F" + insNext.Arg : null;
        }
        void MarkChecked(string sink)
        {
            if (sink != null && !poisonedSinks.Contains(sink)) checkedSinks.Add(sink);
        }
        // Sound per-path nullness: record every local definition, dereference, field write, and
        // call-site reference during this single IL pass; Pass 2 runs CFG BFS only for sinks
        // reachable from stored failed lookups.
        var locDefAt = new Dictionary<string, (int LocIdx, int InsIdx)>();
        var locUses = new Dictionary<int, HashSet<int>>();
        var fieldUses = new Dictionary<string, HashSet<int>>(StringComparer.Ordinal);
        void NoteDeref(V v, int at)
        {
            if (v?.Sink == null) return;
            if (v.Sink.StartsWith(locKey, StringComparison.Ordinal))
            {
                int sep = v.Sink.IndexOf('#', locKey.Length);
                if (sep > locKey.Length && int.TryParse(v.Sink.Substring(locKey.Length, sep - locKey.Length), out int slot))
                {
                    if (!locUses.TryGetValue(slot, out var set)) locUses[slot] = set = new();
                    set.Add(at);
                }
            }
            else if (v.Sink.StartsWith("F", StringComparison.Ordinal))
            {
                if (!fieldUses.TryGetValue(v.Sink, out var set)) fieldUses[v.Sink] = set = new();
                set.Add(at);
            }
            else poisonedSinks.Add(v.Sink);
        }
        var st = new List<V>();
        // Failed lookups whose null is followed to where it is checked; one never judged fails.
        var pending = new List<V>();
        void Judge(V v, bool probe)
        {
            if (v?.Pend == null || v.Done) return;
            v.Done = true;
            (probe ? probes : fails).Add(v.Pend);
        }
        V Pop()
        {
            if (st.Count == 0) return null;
            var v = st[^1];
            st.RemoveAt(st.Count - 1);
            return v;
        }
        for (int i = 0; i < ins.Count; i++)
        {
            var x = ins[i];
            var op = x.Op;
            // The stack at a join is not tracked: whatever it held is simply not known.
            if (targets.Contains(x.Off)) st.Clear();
            // A followed null tested later: Release keeps `var t = TypeByName(..)` on the stack under other lookups.
            if (st.Count > 0 && NullCheckAt(ins, i))
            {
                if (st[^1]?.Pend != null) Judge(st[^1], true);
                MarkChecked(st[^1]?.Sink);
            }
            // Where a stored lookup result is read back and null-checked.
            int li = Loc(x, false);
            if (li >= 0 && NullCheckAt(ins, i + 1)) MarkChecked(CurLoc(li));
            if ((op == OpCodes.Ldfld || op == OpCodes.Ldsfld) && NullCheckAt(ins, i + 1)) MarkChecked("F" + x.Arg);

            if ((op == OpCodes.Ldftn || op == OpCodes.Ldvirtftn) && Tok(x.Arg).Kind == HandleKind.MethodDefinition)
            {
                int targetRow = MetadataTokens.GetRowNumber((MethodDefinitionHandle)Tok(x.Arg));
                escapedReturns.Add("R" + targetRow);
                ldftnMethods.Add(targetRow);
                RecordRefSite(targetRow, i);
                st.Add(null);
                continue;
            }
            if (op == OpCodes.Ldloca || op == OpCodes.Ldloca_S)
            {
                if (!locUses.TryGetValue(x.Arg, out var us)) locUses[x.Arg] = us = new();
                us.Add(i);
                st.Add(null);
                continue;
            }
            if (op == OpCodes.Ldflda || op == OpCodes.Ldsflda)
            {
                if (op == OpCodes.Ldflda) NoteDeref(Pop(), i);
                var fk = "F" + x.Arg;
                RecordWrite(fk, true);
                if (!fieldUses.TryGetValue(fk, out var fs)) fieldUses[fk] = fs = new();
                fs.Add(i);
                st.Add(null);
                continue;
            }
            if (op == OpCodes.Ldtoken) { st.Add(TypeTok(r, Tok(x.Arg))); continue; }
            if (op == OpCodes.Ldstr) { st.Add(new V { K = 's', S = r.GetUserString((UserStringHandle)MetadataTokens.Handle(x.Arg)) }); continue; }
            if (op == OpCodes.Ldnull) { st.Add(new V { K = '0' }); continue; }
            if (Ldc(x) is int c) { st.Add(new V { K = 'i', N = c }); continue; }
            if (op == OpCodes.Newarr)
            {
                var n = Pop();
                st.Add(n?.K == 'i' && n.N >= 0 && n.N <= 64 ? new V { K = 'a', Arr = new string[n.N] } : null);
                continue;
            }
            if (op == OpCodes.Dup) { st.Add(st.Count > 0 ? st[^1] : null); continue; }
            if (op == OpCodes.Isinst) { if (st.Count == 0) st.Add(null); continue; }
            if (op == OpCodes.Stelem_Ref)
            {
                var val = Pop(); var idx = Pop(); var arr = Pop();
                if (arr?.K == 'a' && idx?.K == 'i' && idx.N >= 0 && idx.N < arr.Arr.Length && val?.K == 'T') arr.Arr[idx.N] = val.S;
                continue;
            }
            if (op == OpCodes.Ldsfld && FieldName(r, Tok(x.Arg)) == "System.Type::EmptyTypes") { st.Add(new V { K = 'a', Arr = Array.Empty<string>() }); continue; }
            if (li >= 0) { st.Add(new V { Sink = CurLoc(li) }); continue; }
            if (op == OpCodes.Ldfld || op == OpCodes.Ldsfld)
            {
                if (op == OpCodes.Ldfld) NoteDeref(Pop(), i);
                st.Add(new V { Sink = "F" + x.Arg });
                continue;
            }
            if (op == OpCodes.Call || op == OpCodes.Callvirt || op == OpCodes.Newobj)
            {
                var tok = Tok(x.Arg);
                if (tok.Kind == HandleKind.MethodDefinition)
                {
                    int targetRow = MetadataTokens.GetRowNumber((MethodDefinitionHandle)tok);
                    RecordRefSite(targetRow, i);
                    if (IsOverridable(op, tok)) mHasExtCall = true;
                    else (mDirectCalls ??= new()).Add(targetRow);
                }
                else mHasExtCall = true;
                var (parent, name, sig, gen) = Callee(r, tok);
                if (sig == null) { st.Clear(); continue; }
                var p = sig.Value.ParameterTypes;
                var a = new V[p.Length];
                for (int k = p.Length - 1; k >= 0; k--) a[k] = Pop();
                var self = sig.Value.Header.IsInstance && op != OpCodes.Newobj ? Pop() : null;
                Judge(self, false); // a member of null: the NullReferenceException itself
                NoteDeref(self, i);
                // AccessTools.Field/Method/Property(null, ...) return null (0Harmony: "type is null"),
                // so a failed TypeByName handed straight to them is judged by THAT result (#204).
                // FieldRefAccess throws on a null type.
                bool forwardType = a.Length > 0 && parent == "HarmonyLib.AccessTools"
                    && p[0] == "System.Type" && Kinds.ContainsKey(name) && !name.EndsWith("FieldRefAccess");
                V carry = forwardType && a[0]?.Pend != null && !a[0].Done ? a[0] : null;
                string sinkCarry = forwardType && carry == null ? a[0]?.Sink : null;
                var heldArgSinks = new List<(string Sink, int ArgIdx)>();
                bool isInstCall = sig.Value.Header.IsInstance && op != OpCodes.Newobj;
                for (int k = 0; k < a.Length; k++)
                {
                    if (a[k] == null || a[k] == carry || (k == 0 && sinkCarry != null) || (a[k].Pend == null && a[k].Sink == null)) continue;
                    bool held = ParamNullChecked(op, tok, isInstCall, k);
                    if (held)
                    {
                        MarkChecked(a[k].Sink);
                        if (a[k].Sink != null) heldArgSinks.Add((a[k].Sink, k + (isInstCall ? 1 : 0)));
                    }
                    else if (!IsKnownNullEquality(parent, name, out _)) NoteDeref(a[k], i);
                    Judge(a[k], held);
                }
                V ret = null;
                if (carry != null)
                {
                    carry.Done = true;
                    ret = Fail(carry.Pend, i);
                    st.Add(ret);
                    continue;
                }
                if (sinkCarry != null)
                {
                    // Link sinkCarry -> result only when sinkCarry can still be null at this call site.
                    var fwSink = "W" + (++callSiteId);
                    condSinkLinks.Add((methodRow, sinkCarry, fwSink, i));
                    st.Add(Forward(fwSink, i));
                    continue;
                }
                if (parent == "System.Type" && name == "GetTypeFromHandle") ret = a[0];
                else if (parent == "System.Type" && name == "MakeByRefType") ret = self?.K == 'T' ? self : null; // byref is dropped from every name
                else if (parent == "System.Type" && name == "MakeArrayType" && p.Length == 0) ret = self?.K == 'T' ? T(self.S + "[]", self.Asm) : null;
                else if (parent == "System.Array" && name == "Empty") ret = new V { K = 'a', Arr = Array.Empty<string>() };
                else if (parent is "HarmonyLib.AccessTools" or "System.Type")
                {
                    var (msg, v) = Lookup(parent, name, p, a, self, gen);
                    ret = v;
                    if (okLookup != null) oks.Add("OK " + okLookup + " " + Where(Name(r, m.GetDeclaringType()), r.GetString(m.Name)));
                    if (msg != null)
                    {
                        msg += " " + Where(Name(r, m.GetDeclaringType()), r.GetString(m.Name));
                        if (stripped) refOnly.Add(msg);
                        else ret = Fail(msg, i);
                    }
                }
                else if (op != OpCodes.Newobj && tok.Kind == HandleKind.MethodDefinition && sig.Value.ReturnType != "System.Void")
                {
                    var retKey = "R" + MetadataTokens.GetRowNumber((MethodDefinitionHandle)tok);
                    var site = "C" + (++callSiteId);
                    if (!returnCallSites.TryGetValue(retKey, out var sites)) returnCallSites[retKey] = sites = new();
                    sites.Add(site);
                    // Unless the null-checking helper is proven to return non-null on every path,
                    // an unchecked dereference of its return value must still poison the argument sink.
                    foreach (var (hs, argIdx) in heldArgSinks)
                        if (MethodMayReturnNull(op, tok, argIdx)) sinkLinks.Add((hs, site));
                    ret = Forward(site, i);
                }
                if (op == OpCodes.Newobj || sig.Value.ReturnType != "System.Void") st.Add(ret);
                continue;
            }
            if (op == OpCodes.Ret)
            {
                if (hasRet && st.Count > 0)
                {
                    var rv = Pop();
                    var retSink = "R" + methodRow;
                    if (rv?.Pend != null && !rv.Done) { rv.Done = true; stored.Add((rv.Pend, retSink)); }
                    else if (rv?.Sink != null) sinkLinks.Add((rv.Sink, retSink));
                }
                st.Clear();
                continue;
            }
            int stLoc = Loc(x, true);
            if (stLoc >= 0 || op == OpCodes.Stfld || op == OpCodes.Stsfld)
            {
                var sv = Pop();
                if (op == OpCodes.Stfld) NoteDeref(Pop(), i);
                string dst = stLoc >= 0 ? NewLoc(stLoc) : "F" + x.Arg;
                if (stLoc >= 0) locDefAt[dst] = (stLoc, i);
                else RecordWrite(dst, false);
                if (sv?.Pend != null && !sv.Done) { sv.Done = true; stored.Add((sv.Pend, dst)); }
                else if (sv?.Sink != null) sinkLinks.Add((sv.Sink, dst));
                continue;
            }
            if (op == OpCodes.Calli) mHasExtCall = true;
            if (op.FlowControl is FlowControl.Branch or FlowControl.Return or FlowControl.Throw || op == OpCodes.Calli) { st.Clear(); continue; }
            for (int k = Count(op.StackBehaviourPop); k > 0; k--) Pop();
            for (int k = Count(op.StackBehaviourPush); k > 0; k--) st.Add(null);
        }
        foreach (var v in pending) Judge(v, false); // returned, passed on, dropped: not shown to be checked
        methodEffects[methodRow] = (mWrites, mDirectCalls, mHasExtCall);
        if (locDefAt.Count > 0 || locUses.Count > 0) methodLocInfo[methodRow] = (locDefAt, locUses);
        foreach (var (fk, uses) in fieldUses)
        {
            if (!fieldUseMethods.TryGetValue(fk, out var list)) fieldUseMethods[fk] = list = new();
            list.Add((methodRow, uses));
        }

        V Forward(string sink, int i)
        {
            if (NullCheckAt(ins, i + 1)) { MarkChecked(sink); return null; }
            if (i + 1 < ins.Count && PeekSink(ins[i + 1]) is string nextSink) { sinkLinks.Add((sink, nextSink)); return null; }
            return new V { Sink = sink };
        }

        // A failed lookup's result at i: null-checked right here, stored (judged where it is
        // read back), or followed on the stack.
        V Fail(string msg, int i)
        {
            if (NullCheckAt(ins, i + 1)) { probes.Add(msg); return null; }
            if (i + 1 < ins.Count && PeekSink(ins[i + 1]) is string sink) { stored.Add((msg, sink)); return null; }
            var v = new V { Pend = msg };
            pending.Add(v);
            return v;
        }
    }

    bool IsInitOnlyField(int tokVal)
    {
        var fh = Tok(tokVal);
        return fh.Kind == HandleKind.FieldDefinition && (mod.R.GetFieldDefinition((FieldDefinitionHandle)fh).Attributes & FieldAttributes.InitOnly) != 0;
    }

    bool IsFieldEncapsulated(int tokVal, out bool isCompilerGenType)
    {
        isCompilerGenType = false;
        var fh = Tok(tokVal);
        if (fh.Kind != HandleKind.FieldDefinition) return false;
        var fd = mod.R.GetFieldDefinition((FieldDefinitionHandle)fh);
        var td = mod.R.GetTypeDefinition(fd.GetDeclaringType());
        isCompilerGenType = IsCompilerGenerated(td);
        bool privField = (fd.Attributes & FieldAttributes.FieldAccessMask) == FieldAttributes.Private;
        bool nestedPriv = (td.Attributes & TypeAttributes.VisibilityMask) == TypeAttributes.NestedPrivate;
        return privField || nestedPriv;
    }

    bool FieldExternalMayWrite(int currentMethodRow, string fSink)
    {
        if (!int.TryParse(fSink.Substring(1), out int fTok)) return true;
        if (IsInitOnlyField(fTok)) return false;
        if (!IsFieldEncapsulated(fTok, out bool isCgType)) return true;
        if (wocAll) return true;
        if (!writtenOutsideCtor.Contains(fSink)) return false;
        // A field on a private compiler-generated closure/state-machine type (never addr-taken)
        // cannot be mutated by an external call if every writer is non-escaped (not ldftn'd) and
        // either this method or a non-public / compiler-generated state-machine helper (e.g. Dispose/MoveNext).
        if (isCgType && !fieldAddrTaken.Contains(fSink) && fieldWriters.TryGetValue(fSink, out var writers))
        {
            bool allSafe = true;
            foreach (int wRow in writers)
            {
                if (ldftnMethods.Contains(wRow)) { allSafe = false; break; }
                if (wRow == currentMethodRow) continue;
                var wmd = mod.R.GetMethodDefinition(MetadataTokens.MethodDefinitionHandle(wRow));
                var wtd = mod.R.GetTypeDefinition(wmd.GetDeclaringType());
                bool wPrivOrAsm = (wmd.Attributes & MethodAttributes.MemberAccessMask) is MethodAttributes.Private or MethodAttributes.Assembly;
                bool wCgPrivType = (wtd.Attributes & TypeAttributes.VisibilityMask) == TypeAttributes.NestedPrivate && IsCompilerGenerated(wtd);
                if (!wPrivOrAsm && !wCgPrivType) { allSafe = false; break; }
            }
            if (allSafe) return false;
        }
        return true;
    }

    bool FieldMayMutateByCall(int currentMethodRow, string fSink)
    {
        if (!int.TryParse(fSink.Substring(1), out int fTok)) return true;
        if (IsInitOnlyField(fTok)) return false;
        if (!IsFieldEncapsulated(fTok, out _)) return true;
        return wocAll || writtenOutsideCtor.Contains(fSink);
    }

    static bool IsCallOp(OpCode op) => op == OpCodes.Call || op == OpCodes.Callvirt || op == OpCodes.Calli || op == OpCodes.Newobj;

    bool CallMayWriteField(Ins ins, string targetField, bool anyExternalMayWrite)
    {
        var op = ins.Op;
        if (!IsCallOp(op)) return false;
        if (op == OpCodes.Call)
        {
            var c = Callee(mod.R, Tok(ins.Arg));
            if (IsKnownNullEquality(c.Parent, c.Name, out _)) return false;
        }
        if (op == OpCodes.Calli) return anyExternalMayWrite;
        var ch = Tok(ins.Arg);
        if (IsOverridable(op, ch) || ch.Kind != HandleKind.MethodDefinition) return anyExternalMayWrite;
        return MethodMayWriteField(MetadataTokens.GetRowNumber((MethodDefinitionHandle)ch), targetField, anyExternalMayWrite);
    }

    bool MethodMayWriteField(int row, string targetField, bool anyExternalMayWrite)
    {
        var key = (row, anyExternalMayWrite ? targetField : "I:" + targetField);
        if (mayWriteCache.TryGetValue(key, out bool cached)) return cached;
        var vis = new HashSet<int>();
        var q = new Queue<int>();
        vis.Add(row);
        q.Enqueue(row);
        while (q.Count > 0)
        {
            int cur = q.Dequeue();
            if (!methodEffects.TryGetValue(cur, out var eff)) return mayWriteCache[key] = true;
            if ((anyExternalMayWrite && eff.HasExternalCall) || (eff.Writes != null && eff.Writes.Contains(targetField))) return mayWriteCache[key] = true;
            if (eff.DirectCalls != null)
                foreach (int nxt in eff.DirectCalls)
                    if (vis.Add(nxt)) q.Enqueue(nxt);
        }
        return mayWriteCache[key] = false;
    }

    MethodCfg GetMethodCfg(int row)
    {
        if (cfgCache.TryGetValue(row, out var existing)) return existing;
        var mh = MetadataTokens.MethodDefinitionHandle(row);
        var m = mod.R.GetMethodDefinition(mh);
        if (m.RelativeVirtualAddress == 0) return cfgCache[row] = null;
        var body = mod.Pe.GetMethodBody(m.RelativeVirtualAddress);
        var targets = new HashSet<int>();
        var ins = Decode(body.GetILReader(), targets);
        if (ins == null || ins.Count == 0) return cfgCache[row] = null;
        foreach (var er in body.ExceptionRegions)
        {
            targets.Add(er.HandlerOffset);
            if (er.Kind == ExceptionRegionKind.Filter) targets.Add(er.FilterOffset);
        }
        var (offToIdx, succ, inDeg) = BuildCfg(body, ins, targets, m);

        // Identify single-receiver fields: static (`ldsfld`) or instance (`ldfld`) where every load
        // in this method shares one receiver (`ldarg k`, single-def `ldloc l`, or `this.<>8__disp`).
        var argMutated = new HashSet<int>();
        var addrTakenLocs = new HashSet<int>();
        var locStores = new Dictionary<int, int>();
        var dispStores = new Dictionary<int, int>();
        var locAddrStored = new HashSet<int>();
        for (int j = 0; j < ins.Count; j++)
        {
            var op = ins[j].Op;
            if (op == OpCodes.Starg || op == OpCodes.Starg_S || op == OpCodes.Ldarga || op == OpCodes.Ldarga_S) argMutated.Add(ins[j].Arg);
            if (op == OpCodes.Ldloca || op == OpCodes.Ldloca_S)
            {
                addrTakenLocs.Add(ins[j].Arg);
                if (j + 1 < ins.Count && Loc(ins[j + 1], true) >= 0) locAddrStored.Add(ins[j].Arg);
            }
            int sl = Loc(ins[j], true);
            if (sl >= 0) locStores[sl] = locStores.TryGetValue(sl, out int cnt) ? cnt + 1 : 1;
            if (op == OpCodes.Stfld) dispStores[ins[j].Arg] = dispStores.TryGetValue(ins[j].Arg, out int dc) ? dc + 1 : 1;
        }
        ImmutableArray<string> localTypes = default;
        bool localTypesDecoded = false;
        ImmutableArray<string> GetLocalTypes()
        {
            if (!localTypesDecoded)
            {
                localTypes = !body.LocalSignature.IsNil
                    ? mod.R.GetStandaloneSignature(body.LocalSignature).DecodeLocalSignature(this, null)
                    : ImmutableArray<string>.Empty;
                localTypesDecoded = true;
            }
            return localTypes;
        }
        bool IsDisplayStructLocal(int slot)
        {
            if (locAddrStored.Contains(slot)) return false;
            var lts = GetLocalTypes();
            if (slot >= lts.Length || !local.TryGetValue(lts[slot], out var x)) return false;
            var td = mod.R.GetTypeDefinition(x.H);
            return (td.Attributes & TypeAttributes.VisibilityMask) == TypeAttributes.NestedPrivate
                && IsCompilerGenerated(td)
                && !td.BaseType.IsNil && BaseName(mod.R, td.BaseType) == "System.ValueType";
        }
        bool isInstMethod = m.DecodeSignature(this, null).Header.IsInstance;
        string ReceiverOf(int j)
        {
            if (ins[j].Op == OpCodes.Ldsfld) return "S";
            if (ins[j].Op != OpCodes.Ldfld || targets.Contains(ins[j].Off) || j == 0) return null;
            int a = ArgLoad(ins[j - 1]);
            if (a >= 0 && !argMutated.Contains(a) && (a > 0 || isInstMethod)) return "A" + a;
            int l = Loc(ins[j - 1], false);
            if (l >= 0 && (!locStores.TryGetValue(l, out int sc) || sc <= 1)
                && (!addrTakenLocs.Contains(l) || IsDisplayStructLocal(l))) return "L" + l;
            if (j >= 2 && isInstMethod && ins[j - 1].Op == OpCodes.Ldfld && ins[j - 2].Op == OpCodes.Ldarg_0
                && !targets.Contains(ins[j - 1].Off) && !argMutated.Contains(0)
                && (!dispStores.TryGetValue(ins[j - 1].Arg, out int dc) || dc <= 1)
                && LocalFieldName(ins[j - 1].Arg) is string dn && dn.StartsWith("<>8__", StringComparison.Ordinal))
                return "A0.F" + ins[j - 1].Arg;
            return null;
        }
        var safeFieldReceiver = new Dictionary<string, string>(StringComparer.Ordinal);
        var unsafeFields = new HashSet<string>(StringComparer.Ordinal);
        for (int j = 0; j < ins.Count; j++)
        {
            if (ins[j].Op != OpCodes.Ldfld && ins[j].Op != OpCodes.Ldsfld) continue;
            var fk = "F" + ins[j].Arg;
            if (unsafeFields.Contains(fk)) continue;
            var rk = ReceiverOf(j);
            if (rk == null || (safeFieldReceiver.TryGetValue(fk, out var prev) && prev != rk))
            {
                safeFieldReceiver.Remove(fk);
                unsafeFields.Add(fk);
            }
            else safeFieldReceiver[fk] = rk;
        }

        var nonNullLocEdge = new Dictionary<(int From, int To), HashSet<int>>();
        var nonNullFieldEdge = new Dictionary<(int From, int To), HashSet<string>>();
        var nullBit = new Dictionary<string, int>(StringComparer.Ordinal);
        int AllocBit(string key) => nullBit.TryGetValue(key, out int b) ? b : (nullBit.Count < 64 ? (nullBit[key] = nullBit.Count) : -1);
        var edgeBlockMask = new Dictionary<(int, int), ulong>();
        for (int j = 0; j < ins.Count; j++)
        {
            int l = Loc(ins[j], false);
            if (l >= 0 && NonNullBranchEdge(ins, offToIdx, inDeg, j) is (int from, int to))
            {
                if (!nonNullLocEdge.TryGetValue((from, to), out var set)) nonNullLocEdge[(from, to)] = set = new();
                set.Add(l);
                // Address-taken locals (`ldloca`) can be mutated through a ref alias at any point:
                // exclude them from secondary nullMask tracking completely.
                if (!addrTakenLocs.Contains(l))
                {
                    int bit = AllocBit("L" + l);
                    if (bit >= 0) edgeBlockMask[(from, to)] = (edgeBlockMask.TryGetValue((from, to), out ulong prev) ? prev : 0UL) | (1UL << bit);
                }
                continue;
            }
            if ((ins[j].Op == OpCodes.Ldsfld || ins[j].Op == OpCodes.Ldfld)
                && safeFieldReceiver.ContainsKey("F" + ins[j].Arg)
                && NonNullBranchEdge(ins, offToIdx, inDeg, j) is (int fFrom, int fTo))
            {
                var fk = "F" + ins[j].Arg;
                if (!nonNullFieldEdge.TryGetValue((fFrom, fTo), out var fset)) nonNullFieldEdge[(fFrom, fTo)] = fset = new(StringComparer.Ordinal);
                fset.Add(fk);
                if (!fieldAddrTaken.Contains(fk))
                {
                    int bit = AllocBit(fk);
                    if (bit >= 0) edgeBlockMask[(fFrom, fTo)] = (edgeBlockMask.TryGetValue((fFrom, fTo), out ulong prev) ? prev : 0UL) | (1UL << bit);
                }
            }
        }

        // Track `ldnull -> [br] -> stloc/same-receiver stfld/stsfld` for null-checked vars
        // (`var y = x == null ? null : ...; if (y == null) return;`).
        var edgeSetMask = new Dictionary<(int, int), ulong>();
        var nodeClearMask = new ulong[ins.Count];
        if (nullBit.Count > 0)
        {
            ImmutableArray<string> paramTypes = default;
            bool paramTypesDecoded = false;
            bool SameFieldStoreReceiver(int ldnullIdx, int stfldTok, string rk)
            {
                if (rk == "S") return true;
                if (ldnullIdx > 0 && !targets.Contains(ins[ldnullIdx].Off))
                {
                    if (rk.StartsWith("A", StringComparison.Ordinal) && int.TryParse(rk.Substring(1), out int ra) && ArgLoad(ins[ldnullIdx - 1]) == ra) return true;
                    if (rk.StartsWith("L", StringComparison.Ordinal) && int.TryParse(rk.Substring(1), out int rl)
                        && (Loc(ins[ldnullIdx - 1], false) == rl || ((ins[ldnullIdx - 1].Op == OpCodes.Ldloca || ins[ldnullIdx - 1].Op == OpCodes.Ldloca_S) && ins[ldnullIdx - 1].Arg == rl)))
                        return true;
                }
                // Value-type NestedPrivate [CompilerGenerated] display struct (e.g. local-function
                // capture): only prove single receiver when slot `rl` is the sole local of that
                // struct type, no param has that type, and no instruction produces another instance.
                var fh = Tok(stfldTok);
                if (fh.Kind != HandleKind.FieldDefinition) return false;
                var declH = mod.R.GetFieldDefinition((FieldDefinitionHandle)fh).GetDeclaringType();
                var declTd = mod.R.GetTypeDefinition(declH);
                if ((declTd.Attributes & TypeAttributes.VisibilityMask) != TypeAttributes.NestedPrivate
                    || !IsCompilerGenerated(declTd)
                    || declTd.BaseType.IsNil || BaseName(mod.R, declTd.BaseType) != "System.ValueType") return false;
                if (!rk.StartsWith("L", StringComparison.Ordinal) || !int.TryParse(rk.Substring(1), out int dispSlot)) return false;
                var declName = Name(mod.R, declH);
                if (!paramTypesDecoded) { paramTypes = m.DecodeSignature(this, null).ParameterTypes; paramTypesDecoded = true; }
                if (paramTypes.Contains(declName)) return false;
                var lts = GetLocalTypes();
                if (dispSlot >= lts.Length || lts[dispSlot] != declName) return false;
                int locCnt = 0;
                foreach (var lt in lts) if (lt == declName && ++locCnt > 1) return false;
                for (int q = 0; q < ins.Count; q++)
                {
                    var qop = ins[q].Op;
                    if (qop == OpCodes.Calli) return false;
                    if (qop == OpCodes.Newobj || qop == OpCodes.Call || qop == OpCodes.Callvirt)
                    {
                        var qc = Callee(mod.R, Tok(ins[q].Arg));
                        if (qop == OpCodes.Newobj ? qc.Parent == declName : (qc.Sig == null || qc.Sig.Value.ReturnType == declName)) return false;
                    }
                    else if (qop == OpCodes.Ldfld || qop == OpCodes.Ldsfld || qop == OpCodes.Ldflda || qop == OpCodes.Ldsflda)
                    {
                        var qfh = Tok(ins[q].Arg);
                        if (qfh.Kind == HandleKind.FieldDefinition && mod.R.GetFieldDefinition((FieldDefinitionHandle)qfh).DecodeSignature(this, null) == declName) return false;
                        if (qfh.Kind == HandleKind.MemberReference && mod.R.GetMemberReference((MemberReferenceHandle)qfh).DecodeFieldSignature(this, null) == declName) return false;
                    }
                }
                return true;
            }
            int BrTarget(int b) => b + 1 < ins.Count && offToIdx.TryGetValue(ins[b + 1].Off + ins[b].Arg, out var t) ? t : -1;
            for (int j = 0; j < ins.Count; j++)
            {
                if (ins[j].Op != OpCodes.Ldnull || j + 1 >= ins.Count) continue;
                int src = j, dst = j + 1;
                if ((ins[dst].Op == OpCodes.Br || ins[dst].Op == OpCodes.Br_S) && inDeg[dst] == 1)
                {
                    int bt = BrTarget(dst);
                    if (bt < 0) continue;
                    src = dst; dst = bt;
                }
                string key = null;
                if (Loc(ins[dst], true) is int yl && yl >= 0) key = "L" + yl;
                else if (ins[dst].Op == OpCodes.Stsfld && safeFieldReceiver.ContainsKey("F" + ins[dst].Arg)) key = "F" + ins[dst].Arg;
                else if (ins[dst].Op == OpCodes.Stfld && safeFieldReceiver.TryGetValue("F" + ins[dst].Arg, out var rk)
                    && SameFieldStoreReceiver(j, ins[dst].Arg, rk)) key = "F" + ins[dst].Arg;
                if (key != null && nullBit.TryGetValue(key, out int bit))
                    edgeSetMask[(src, dst)] = (edgeSetMask.TryGetValue((src, dst), out ulong prev) ? prev : 0UL) | (1UL << bit);
            }
            var trackedFields = nullBit.Where(kv => kv.Key.StartsWith("F", StringComparison.Ordinal))
                .Select(kv => (Field: kv.Key, Bit: 1UL << kv.Value, MayMutate: FieldMayMutateByCall(row, kv.Key), ExtWrite: FieldExternalMayWrite(row, kv.Key), Recv: safeFieldReceiver.GetValueOrDefault(kv.Key)))
                .ToList();
            for (int j = 0; j < ins.Count; j++)
            {
                ulong clr = 0;
                int sl = Loc(ins[j], true);
                if (sl >= 0)
                {
                    if (nullBit.TryGetValue("L" + sl, out int lb)) clr |= 1UL << lb;
                    string lKey = "L" + sl;
                    foreach (var tf in trackedFields) if (tf.Recv == lKey) clr |= tf.Bit;
                }
                else if (ins[j].Op == OpCodes.Ldloca || ins[j].Op == OpCodes.Ldloca_S)
                {
                    if (nullBit.TryGetValue("L" + ins[j].Arg, out int lb)) clr |= 1UL << lb;
                    string lKey = "L" + ins[j].Arg;
                    foreach (var tf in trackedFields) if (tf.Recv == lKey) clr |= tf.Bit;
                }
                else if (ins[j].Op == OpCodes.Stfld || ins[j].Op == OpCodes.Stsfld || ins[j].Op == OpCodes.Ldflda || ins[j].Op == OpCodes.Ldsflda)
                {
                    string fk = "F" + ins[j].Arg;
                    if (nullBit.TryGetValue(fk, out int fb)) clr |= 1UL << fb;
                    string dKey = "A0." + fk;
                    foreach (var tf in trackedFields) if (tf.Recv == dKey) clr |= tf.Bit;
                }
                else if (trackedFields.Count > 0 && IsCallOp(ins[j].Op))
                {
                    foreach (var tf in trackedFields) if (tf.MayMutate && CallMayWriteField(ins[j], tf.Field, tf.ExtWrite)) clr |= tf.Bit;
                }
                nodeClearMask[j] = clr;
            }
        }

        return cfgCache[row] = new MethodCfg
        {
            Row = row, Md = m, Ins = ins, Targets = targets, OffToIdx = offToIdx, Succ = succ, InDeg = inDeg,
            NonNullLocEdge = nonNullLocEdge, NonNullFieldEdge = nonNullFieldEdge, SafeFieldReceiver = safeFieldReceiver,
            NullBit = nullBit, EdgeBlockMask = edgeBlockMask, EdgeSetMask = edgeSetMask, NodeClearMask = nodeClearMask,
        };
    }

    bool RunNullBfs(MethodCfg cfg, bool isField, int locSlot, string fieldSink, List<int> starts, HashSet<int> targetsToReach)
    {
        var ins = cfg.Ins;
        var seen = new Dictionary<int, List<ulong>>();
        var q = new Queue<(int U, ulong Mask)>();
        bool Enqueue(int u, ulong mask)
        {
            if (!seen.TryGetValue(u, out var list)) seen[u] = list = new(2);
            else
            {
                // Any previously explored mask `pm` with `pm <= mask` (subset of bits) blocks fewer
                // edges and already subsumes `mask`. On cap overflow, collapse conservatively to 0UL
                // (never drop reachable paths).
                foreach (ulong pm in list) if ((pm & mask) == pm) return false;
                if (list.Count >= 8)
                {
                    mask = 0UL;
                    foreach (ulong pm in list) if (pm == 0UL) return false;
                }
            }
            list.Add(mask);
            q.Enqueue((u, mask));
            return true;
        }
        foreach (int s in starts) Enqueue(s, 0UL);
        while (q.Count > 0)
        {
            var (u, mask) = q.Dequeue();
            if (targetsToReach.Contains(u)) return true;
            if (!isField && Loc(ins[u], true) == locSlot) continue;
            foreach (int v in cfg.Succ[u])
            {
                if (!isField && cfg.NonNullLocEdge.TryGetValue((u, v), out var nnl) && nnl.Contains(locSlot)) continue;
                if (isField && cfg.NonNullFieldEdge.TryGetValue((u, v), out var nnf) && nnf.Contains(fieldSink)) continue;
                if (mask != 0UL && cfg.EdgeBlockMask.TryGetValue((u, v), out ulong blk) && (blk & mask) != 0UL) continue;
                ulong nextMask = (mask & ~cfg.NodeClearMask[v]) | (cfg.EdgeSetMask.TryGetValue((u, v), out ulong sm) ? sm : 0UL);
                Enqueue(v, nextMask);
            }
        }
        return false;
    }

    bool CanLocalReachNull(int methodRow, int locSlot, int defInsIdx, HashSet<int> targetsToReach)
    {
        var cfg = GetMethodCfg(methodRow);
        if (cfg == null) return true;
        return RunNullBfs(cfg, false, locSlot, null, cfg.Succ[defInsIdx], targetsToReach);
    }

    bool IsFieldWrittenAfter(MethodCfg cfg, int startIdx, string fSink)
    {
        var ins = cfg.Ins;
        var seen = new bool[ins.Count];
        var q = new Queue<int>();
        foreach (int nx in cfg.Succ[startIdx]) if (!seen[nx]) { seen[nx] = true; q.Enqueue(nx); }
        while (q.Count > 0)
        {
            int u = q.Dequeue();
            if ((ins[u].Op == OpCodes.Stfld || ins[u].Op == OpCodes.Stsfld) && ("F" + ins[u].Arg) == fSink) return true;
            foreach (int v in cfg.Succ[u]) if (!seen[v]) { seen[v] = true; q.Enqueue(v); }
        }
        return false;
    }

    // A compiler-generated closure / local-function / nested-iterator method `L` using display-class
    // field `fSink` has `fSink` guaranteed non-null at entry when EVERY call/ldftn (or state-machine
    // .ctor) site in the assembly occurs after `fSink != null` with no later write.
    bool IsClosureEntryNonNull(int methodRow, string fSink, HashSet<int> guardStack)
    {
        if (!guardStack.Add(methodRow)) return false;
        try
        {
            if (!int.TryParse(fSink.Substring(1), out int fTok)) return false;
            var fh = Tok(fTok);
            if (fh.Kind != HandleKind.FieldDefinition) return false;
            var fd = mod.R.GetFieldDefinition((FieldDefinitionHandle)fh);
            var declHandle = fd.GetDeclaringType();
            var declTd = mod.R.GetTypeDefinition(declHandle);
            if ((declTd.Attributes & TypeAttributes.VisibilityMask) != TypeAttributes.NestedPrivate || !IsCompilerGenerated(declTd)) return false;
            var lMd = mod.R.GetMethodDefinition(MetadataTokens.MethodDefinitionHandle(methodRow));
            var lDeclHandle = lMd.GetDeclaringType();
            var lDeclTd = mod.R.GetTypeDefinition(lDeclHandle);
            bool isCgStateMachineMoveNext = mod.R.GetString(lMd.Name) == "MoveNext"
                && (lDeclTd.Attributes & TypeAttributes.VisibilityMask) == TypeAttributes.NestedPrivate
                && IsCompilerGenerated(lDeclTd);
            List<(int CallerRow, int InsIdx)> sites = null;
            if (isCgStateMachineMoveNext)
            {
                // A nested iterator state machine is only entered after its compiler-generated .ctor is called.
                sites = new();
                foreach (var cmh in lDeclTd.GetMethods())
                {
                    var cmd = mod.R.GetMethodDefinition(cmh);
                    if (mod.R.GetString(cmd.Name) != ".ctor") continue;
                    if (methodRefSites.TryGetValue(MetadataTokens.GetRowNumber(cmh), out var cs)) sites.AddRange(cs);
                }
            }
            else
            {
                if ((lMd.Attributes & MethodAttributes.Virtual) != 0) return false;
                bool onPrivateCgType = (lDeclTd.Attributes & TypeAttributes.VisibilityMask) == TypeAttributes.NestedPrivate && IsCompilerGenerated(lDeclTd);
                bool localFunc = (lMd.Attributes & MethodAttributes.MemberAccessMask) is MethodAttributes.Private or MethodAttributes.Assembly
                    && IsCompilerGenerated(lMd);
                if (!onPrivateCgType && !localFunc) return false;
                methodRefSites.TryGetValue(methodRow, out sites);
            }
            if (sites == null || sites.Count == 0) return false;
            if (fieldAddrTaken.Contains(fSink) || !fieldWriters.TryGetValue(fSink, out var writers) || writers.Count != 1) return false;
            int writerRow = writers.First();
            if (writerRow == methodRow) return false;
            bool hasExternalSite = false;
            foreach (var (callerRow, refIdx) in sites)
            {
                if (callerRow == methodRow) continue;
                hasExternalSite = true;
                if (callerRow == writerRow)
                {
                    var wcfg = GetMethodCfg(writerRow);
                    if (wcfg == null || IsFieldWrittenAfter(wcfg, refIdx, fSink)) return false;
                    if (CanFieldReachNull(writerRow, fSink, new HashSet<int> { refIdx }, guardStack)) return false;
                }
                else
                {
                    if (!IsClosureEntryNonNull(callerRow, fSink, guardStack)) return false;
                }
            }
            return hasExternalSite;
        }
        finally { guardStack.Remove(methodRow); }
    }

    bool CanFieldReachNull(int methodRow, string fSink, HashSet<int> targetsToReach, HashSet<int> guardStack = null)
    {
        var cfg = GetMethodCfg(methodRow);
        if (cfg == null) return true;
        var ins = cfg.Ins;
        bool mayMutateByCall = FieldMayMutateByCall(methodRow, fSink);
        bool extMayWrite = mayMutateByCall && FieldExternalMayWrite(methodRow, fSink);
        string recv = cfg.SafeFieldReceiver.GetValueOrDefault(fSink);
        int recvLoc = recv != null && recv.StartsWith("L", StringComparison.Ordinal) && int.TryParse(recv.Substring(1), out int rl) ? rl : -1;
        string recvDisp = recv != null && recv.StartsWith("A0.F", StringComparison.Ordinal) ? recv.Substring(3) : null;
        var starts = new List<int>();
        var startSet = new HashSet<int>();
        if (!IsClosureEntryNonNull(methodRow, fSink, guardStack ?? new HashSet<int>()))
        {
            starts.Add(0);
            startSet.Add(0);
        }
        for (int w = 0; w < ins.Count; w++)
        {
            var wop = ins[w].Op;
            bool mutates = ((wop == OpCodes.Stfld || wop == OpCodes.Stsfld) && ("F" + ins[w].Arg) == fSink)
                || (recvLoc >= 0 && Loc(ins[w], true) == recvLoc)
                || (recvDisp != null && wop == OpCodes.Stfld && ("F" + ins[w].Arg) == recvDisp)
                || (mayMutateByCall && CallMayWriteField(ins[w], fSink, extMayWrite));
            if (mutates)
                foreach (int nx in cfg.Succ[w]) if (startSet.Add(nx)) starts.Add(nx);
        }
        if (starts.Count == 0) return false;
        return RunNullBfs(cfg, true, -1, fSink, starts, targetsToReach);
    }

    bool CanSinkBeNullAt(int methodRow, string sink, int atIdx)
    {
        if (sink.StartsWith("L", StringComparison.Ordinal))
        {
            int colon = sink.IndexOf(':');
            if (colon > 1 && int.TryParse(sink.Substring(1, colon - 1), out int row) && row == methodRow
                && methodLocInfo.TryGetValue(methodRow, out var li) && li.Defs.TryGetValue(sink, out var def))
                return CanLocalReachNull(methodRow, def.LocIdx, def.InsIdx, new HashSet<int> { atIdx });
            return true;
        }
        if (sink.StartsWith("F", StringComparison.Ordinal))
            return CanFieldReachNull(methodRow, sink, new HashSet<int> { atIdx });
        return true;
    }

    void ResolveStoredProbes()
    {
        var fwd = new Dictionary<string, List<string>>(StringComparer.Ordinal);
        void AddFwd(string from, string to)
        {
            if (!fwd.TryGetValue(from, out var list)) fwd[from] = list = new();
            list.Add(to);
        }
        foreach (var (from, to) in sinkLinks) AddFwd(from, to);
        foreach (var (retKey, sites) in returnCallSites) foreach (var s in sites) AddFwd(retKey, s);
        var condByFrom = new Dictionary<string, List<int>>(StringComparer.Ordinal);
        for (int ci = 0; ci < condSinkLinks.Count; ci++)
        {
            var f = condSinkLinks[ci].FromSink;
            if (!condByFrom.TryGetValue(f, out var list)) condByFrom[f] = list = new();
            list.Add(ci);
        }
        var interesting = new HashSet<string>(StringComparer.Ordinal);
        var iq = new Queue<string>();
        foreach (var (_, sink) in stored) if (interesting.Add(sink)) iq.Enqueue(sink);
        var evaluatedCond = new HashSet<int>();
        while (iq.Count > 0)
        {
            var cur = iq.Dequeue();
            if (fwd.TryGetValue(cur, out var nexts))
                foreach (var nx in nexts) if (interesting.Add(nx)) iq.Enqueue(nx);
            if (condByFrom.TryGetValue(cur, out var cidxs))
            {
                foreach (int ci in cidxs)
                {
                    if (!evaluatedCond.Add(ci)) continue;
                    var (mRow, fromSink, toSink, callIdx) = condSinkLinks[ci];
                    if (CanSinkBeNullAt(mRow, fromSink, callIdx))
                    {
                        sinkLinks.Add((fromSink, toSink));
                        AddFwd(fromSink, toSink);
                        if (interesting.Add(toSink)) iq.Enqueue(toSink);
                    }
                }
            }
        }
        foreach (var s in interesting)
        {
            if (poisonedSinks.Contains(s)) continue;
            if (s.StartsWith("L", StringComparison.Ordinal))
            {
                int colon = s.IndexOf(':');
                if (colon > 1 && int.TryParse(s.Substring(1, colon - 1), out int mRow)
                    && methodLocInfo.TryGetValue(mRow, out var li) && li.Defs.TryGetValue(s, out var def)
                    && li.Uses.TryGetValue(def.LocIdx, out var uses)
                    && CanLocalReachNull(mRow, def.LocIdx, def.InsIdx, uses))
                {
                    poisonedSinks.Add(s);
                    checkedSinks.Remove(s);
                }
            }
            else if (s.StartsWith("F", StringComparison.Ordinal) && fieldUseMethods.TryGetValue(s, out var mlist))
            {
                foreach (var (mRow, uses) in mlist)
                {
                    if (CanFieldReachNull(mRow, s, uses))
                    {
                        poisonedSinks.Add(s);
                        checkedSinks.Remove(s);
                        break;
                    }
                }
            }
        }
        bool pgrew = true;
        while (pgrew)
        {
            pgrew = false;
            foreach (var (from, to) in sinkLinks)
                if (poisonedSinks.Contains(to) && poisonedSinks.Add(from)) pgrew = true;
            foreach (var (retKey, sites) in returnCallSites)
                if (sites.Any(s => poisonedSinks.Contains(s)) && poisonedSinks.Add(retKey)) pgrew = true;
        }
        checkedSinks.ExceptWith(poisonedSinks);
        bool grew = true;
        while (grew)
        {
            grew = false;
            foreach (var (from, to) in sinkLinks)
                if (checkedSinks.Contains(to) && !poisonedSinks.Contains(from) && checkedSinks.Add(from)) grew = true;
            foreach (var (retKey, sites) in returnCallSites)
                if (!escapedReturns.Contains(retKey) && !poisonedSinks.Contains(retKey)
                    && sites.Count > 0 && sites.All(s => checkedSinks.Contains(s)) && checkedSinks.Add(retKey)) grew = true;
        }
    }

    static readonly Dictionary<string, string> Kinds = new()
    {
        ["Method"] = "method", ["DeclaredMethod"] = "method", ["GetMethod"] = "method",
        ["Field"] = "field", ["DeclaredField"] = "field", ["GetField"] = "field",
        ["FieldRefAccess"] = "field", ["StaticFieldRefAccess"] = "field",
        ["Property"] = "property", ["DeclaredProperty"] = "property", ["GetProperty"] = "property",
        ["PropertyGetter"] = "property", ["PropertySetter"] = "property",
        ["DeclaredPropertyGetter"] = "property", ["DeclaredPropertySetter"] = "property",
    };

    // One reflection call: (the finding or null, the value it leaves on the stack).
    // ponytail: Type.GetX's BindingFlags are read for DeclaredOnly only -- a private member
    // looked up without NonPublic is not flagged; add visibility when a real mod needs it.
    (string, V) Lookup(string parent, string api, ImmutableArray<string> p, V[] a, V self, ImmutableArray<string> gen)
    {
        bool harmony = parent == "HarmonyLib.AccessTools";
        var label = (harmony ? "AccessTools." : "Type.") + api;
        okLookup = null;
        stripped = false;
        if (harmony && api == "TypeByName" && p.Length == 1)
        {
            if (a[0]?.K != 's') { nDynamic++; return (null, null); }
            var hit = FindType(a[0].S, true);
            if (hit == null && Unloaded(AsmOf(a[0].S), Norm(a[0].S))) { nUnloaded++; return (null, null); }
            // Prepare() guards this type: absent, the patch is skipped (Prepare's own lookup still warns).
            // 'G' tells the member lookup it is handed to that there is nothing to check.
            if (hit == null && scanMethod != "Prepare" && guards.Contains(scanType + "|" + Norm(a[0].S))) { nUnloaded++; return (null, new V { K = 'G' }); }
            nChecked++;
            if (hit == null) return ($"type {Norm(a[0].S)} not found ({label})", null);
            if (listTargets) okLookup = $"type {hit} ({label})";
            return (null, T(hit));
        }
        if (!Kinds.TryGetValue(api, out var what)) return (null, null);
        V type = null, member = null, typeArgs = null;
        bool declared = api.StartsWith("Declared"), byName = false;
        if (harmony)
        {
            int ai;
            if (p.Length >= 2 && p[0] == "System.Type" && p[1] == "System.String") { type = a[0]; member = a[1]; ai = 2; }
            else if (p.Length >= 1 && p[0] == "System.String")
            {
                ai = 1;
                // FieldRefAccess<T, F>("field"): the declaring type is the first type argument.
                if (api.EndsWith("FieldRefAccess")) { if (gen.Length == 2) { type = T(gen[0]); member = a[0]; } }
                // "Type:Member": AccessTools splits at the colon and resolves the type by name.
                else if (a[0]?.K == 's' && a[0].S.IndexOf(':') is int ci && ci > 0)
                {
                    type = T(a[0].S.Substring(0, ci));
                    member = new V { K = 's', S = a[0].S.Substring(ci + 1) };
                    byName = true;
                }
            }
            else return (null, null);
            if (what == "method" && p.Length > ai && p[ai] == "System.Type[]") typeArgs = a[ai];
        }
        else
        {
            if (p.Length == 0 || p[0] != "System.String") return (null, null);
            type = self;
            member = a[0];
            int f = p.IndexOf("System.Reflection.BindingFlags");
            declared = f >= 0 && a[f]?.K == 'i' && (a[f].N & 2) != 0; // BindingFlags.DeclaredOnly
            int ti = p.IndexOf("System.Type[]");
            if (what == "method" && ti >= 0) typeArgs = a[ti];
        }
        if (type?.K == 'G') return (null, null);
        if (type?.K != 'T' || type.S.StartsWith("!") || member?.K != 's') { nDynamic++; return (null, null); }
        var tn = FindType(type.S, byName);
        if (tn == null)
        {
            if (Unloaded(type.Asm ?? AsmOf(type.S), Norm(type.S))) { nUnloaded++; return (null, null); }
            nChecked++;
            return ($"type {Norm(type.S)} not found ({label})", null);
        }
        nChecked++;
        Get(tn, out var xh);
        var (x, h) = xh;
        var td = x.R.GetTypeDefinition(h);
        var name = member.S;
        if (what != "method")
        {
            if (!HasMember(x, td, name, declared, what)) return ($"{tn}.{name} {what} not found ({label})", null);
            if (listTargets) okLookup = $"{tn}.{name} ({label})";
            return (null, null);
        }
        var sigs = Overloads(x, td, name, declared, out var open);
        var args = typeArgs?.K == 'a' ? typeArgs.Arr : null;
        if (open || (sigs.Count > 0 && (args == null || sigs.Any(s => Fits(s, args)))))
        {
            if (listTargets) okLookup = $"{tn}.{name}{(args == null ? "" : "(" + string.Join(", ", args.Select(s => s ?? "?")) + ")")} ({label})";
            return (null, null);
        }
        var sl = args == null ? $"{tn}.{name}" : $"{tn}.{name}({string.Join(", ", args.Select(s => s ?? "?"))})";
        return ($"{sl} method not found ({label}){Have(sigs)}", null);
    }
}
