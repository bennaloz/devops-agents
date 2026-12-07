using System.Reflection;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using DevOpsAgents.Core.Configuration;
using Xunit;

namespace DevOpsAgents.Core.Tests;

/// <summary>
/// D62: il grafo degli stati (config/grafo.json) contro il motore .NET, come tests/Grafo.Tests.ps1 contro Decisioni.psm1: il motore sposta le card
/// solo lungo i passaggi dello smistatore, ogni passaggio dello smistatore ha il codice che lo fa, le transizioni dei ruoli sono quelle del grafo,
/// ogni stato si raggiunge e da ogni stato si arriva a una fine senza la rimozione. Un passaggio nuovo nel codice si scrive prima nel grafo.
/// </summary>
public class StateGraphTests
{
    private static readonly string Root = FindRoot();
    private static string FindRoot()
    {
        for (var d = new DirectoryInfo(AppContext.BaseDirectory); d is not null; d = d.Parent)
            if (File.Exists(Path.Combine(d.FullName, "config", "grafo.json"))) return d.FullName;
        throw new InvalidOperationException("config/grafo.json non trovato");
    }

    private static readonly JsonNode Graph = JsonNode.Parse(File.ReadAllText(Path.Combine(Root, "config", "grafo.json")))!;
    private static IEnumerable<(string From, string To, string Who)> Edges() =>
        Graph["edges"]!.AsArray().Select(e => (e!["from"]!.GetValue<string>(), e["to"]!.GetValue<string>(), e["chi"]!.GetValue<string>()));

    /// <summary>I valori delle costanti di StateKeys: il nome nel codice (K.ReadyToMerge) -> la chiave (readyToMerge).</summary>
    private static readonly Dictionary<string, string> Keys = typeof(StateKeys).GetFields(BindingFlags.Public | BindingFlags.Static)
        .Where(f => f.IsLiteral && f.FieldType == typeof(string)).ToDictionary(f => f.Name, f => (string)f.GetRawConstantValue()!);

    /// <summary>
    /// Le destinazioni che il motore calcola in una variabile invece di scriverle: il ritorno da una revisione non superata va allo stato da cui la
    /// card e entrata in revisione (In development).
    /// </summary>
    private static readonly string[] Computed = [StateKeys.InDevelopment];

    /// <summary>Le destinazioni scritte nel motore: new MoveCard(K.X) e new MoveBack(K.X, ...), anche dentro un'espressione condizionale.</summary>
    private static HashSet<string> EngineTargets()
    {
        var src = File.ReadAllText(Path.Combine(Root, "app", "backend", "src", "DevOpsAgents.Core", "Decisions", "DecisionEngine.cs"));
        // ogni K.X nel primo argomento, anche dentro un'espressione (a.IsFeatureCard ? K.InFeatureBranch : K.ReadyToDeployTest); le destinazioni
        // calcolate in una variabile stanno in Computed, come la voce "calcolate" del grafo per Grafo.Tests.ps1
        var found = Regex.Matches(src, @"new (?:MoveCard|MoveBack)\((?<arg>[^""\n;]*)")
            .SelectMany(m => Regex.Matches(m.Groups["arg"].Value, @"\bK\.(\w+)").Select(k => Keys[k.Groups[1].Value])).Concat(Computed).ToHashSet();
        // la guardia ha guardato davvero: senza destinazioni la regex si e rotta, non e che il codice non sposti niente
        Assert.True(found.Count >= 8, $"trovate solo {found.Count} destinazioni nel motore: la regex non legge piu il codice");
        return found;
    }

    [Fact]
    public void Gli_stati_del_grafo_sono_le_chiavi_di_StateKeys_e_viceversa()
    {
        var states = Edges().SelectMany(e => new[] { e.From, e.To }).Concat(Graph["initial"]!.AsArray().Select(x => x!.GetValue<string>()))
            .Concat(Graph["fromEachState"]!.AsArray().Select(x => x!["to"]!.GetValue<string>())).ToHashSet();
        Assert.Equal(Keys.Values.OrderBy(x => x), states.OrderBy(x => x));
    }

    [Fact]
    public void Il_motore_sposta_solo_verso_destinazioni_dello_smistatore_e_ognuna_ha_il_suo_codice()
    {
        var dispatcher = Edges().Where(e => e.Who == "smistatore").Select(e => e.To).ToHashSet();
        var engine = EngineTargets();
        Assert.True(!engine.Except(dispatcher).Any(), $"il motore sposta verso stati che il grafo non da allo smistatore: {string.Join(", ", engine.Except(dispatcher))}");
        Assert.True(!dispatcher.Except(engine).Any(), $"passaggi dello smistatore senza il codice che li fa: {string.Join(", ", dispatcher.Except(engine))}");
    }

    [Fact]
    public void Le_transizioni_dei_ruoli_sono_passaggi_del_grafo_fatti_da_quel_ruolo()
    {
        var roles = JsonNode.Parse(File.ReadAllText(Path.Combine(Root, "config", "ruoli.json")))!.AsObject();
        var graph = Edges().ToHashSet();
        var all = new List<(string, string, string)>();
        foreach (var (role, node) in roles)
            foreach (var t in node!["transitions"]?.AsArray() ?? [])
                all.Add((t![0]!.GetValue<string>(), t[1]!.GetValue<string>(), role));
        Assert.NotEmpty(all);
        Assert.All(all, t => Assert.Contains(t, graph));
        // e ogni passaggio di un ruolo nel grafo e una sua transizione
        var roleEdges = Edges().Where(e => roles.ContainsKey(e.Who)).ToList();
        Assert.All(roleEdges, e => Assert.Contains(e, all));
    }

    [Fact]
    public void Ogni_stato_si_raggiunge_e_da_ogni_stato_si_arriva_a_una_fine_senza_la_rimozione()
    {
        var edges = Edges().ToList();
        var initial = Graph["initial"]!.AsArray().Select(x => x!.GetValue<string>()).ToList();
        var final = Graph["final"]!.AsArray().Select(x => x!.GetValue<string>()).ToHashSet();
        HashSet<string> Reach(IEnumerable<string> from, Func<string, IEnumerable<string>> next)
        {
            var seen = new HashSet<string>(from);
            var queue = new Queue<string>(seen);
            while (queue.TryDequeue(out var s)) foreach (var n in next(s)) if (seen.Add(n)) queue.Enqueue(n);
            return seen;
        }
        var states = Keys.Values.ToHashSet();
        Assert.Empty(states.Except(Reach(initial, s => edges.Where(e => e.From == s).Select(e => e.To))).Except(["removed"]));
        var toEnd = Reach(final.Where(f => f != "removed"), s => edges.Where(e => e.To == s).Select(e => e.From));
        Assert.Empty(states.Except(toEnd).Except(["removed"]));
    }
}
