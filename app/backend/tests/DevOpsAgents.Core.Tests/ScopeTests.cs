using System.Text.Json.Nodes;
using DevOpsAgents.Core.Configuration;
using DevOpsAgents.Core.Decisions;
using DevOpsAgents.Core.Model;
using DevOpsAgents.Core.Scope;
using DevOpsAgents.Core.Supervision;
using DevOpsAgents.Core.View;
using Xunit;
using K = DevOpsAgents.Core.Configuration.StateKeys;

namespace DevOpsAgents.Core.Tests;

/// <summary>D62: il recinto sui file della PR e il posto in sviluppo per componente (Recinto.Tests.ps1 e i casi D62 di Decisioni.Tests.ps1).</summary>
public class ScopeTests
{
    private const string BuildPaths = """
        { "stime build-ci.yml": ["src/Stime/**", "Common/*.props"], "stime-webapp build-ci.yml": "web/stime/**", "ordini build-ci.yml": ["src/Ordini/**"] }
        """;

    [Fact]
    public void Una_glob_con_due_asterischi_prende_le_sottocartelle_una_con_uno_solo_no()
    {
        Assert.Matches(ScopeRules.GlobToRegex("src/Stime/**"), "src/Stime/a/b.cs");
        Assert.Matches(ScopeRules.GlobToRegex("/Common/*.props"), "Common/x.props");
        Assert.DoesNotMatch(ScopeRules.GlobToRegex("Common/*.props"), "Common/sub/x.props");
        Assert.DoesNotMatch(ScopeRules.GlobToRegex("src/Stime/**"), "src/Ordini/a.cs");
    }

    [Fact]
    public void Le_glob_sono_quelle_delle_voci_nominate_e_una_voce_che_manca_e_un_errore()
    {
        Assert.Equal(["src/Stime/**", "Common/*.props", "web/stime/**"], ScopeRules.Globs("﻿" + BuildPaths, ["stime build-ci.yml", "stime-webapp build-ci.yml"]));
        var e = Assert.Throws<InvalidOperationException>(() => ScopeRules.Globs(BuildPaths, ["manca.yml"]));
        Assert.Contains("'manca.yml'", e.Message);
    }

    [Fact]
    public void I_file_fuori_sono_quelli_che_nessuna_glob_prende_in_ordine_e_senza_doppioni()
    {
        var globs = ScopeRules.Globs(BuildPaths, ["stime build-ci.yml"]);
        Assert.Equal(["README.md", "src/Ordini/x.cs"], ScopeRules.Outside(["src/Stime/a.cs", "src/Ordini/x.cs", "/README.md", "README.md", "Common/a.props"], globs));
    }

    [Fact]
    public void Il_testo_per_il_reviewer_dice_i_file_fuori_o_che_il_controllo_non_si_e_fatto()
    {
        Assert.Null(ScopeRules.Attachment(null, "stime"));
        Assert.Null(ScopeRules.Attachment(new ScopeCheck([]), "stime"));
        var t = ScopeRules.Attachment(new ScopeCheck(["README.md"]), "stime")!;
        Assert.StartsWith("La PR tocca 1 file fuori dal recinto del componente stime", t);
        Assert.Contains("- README.md", t);
        Assert.StartsWith("Recinto del componente stime NON verificato: timeout.", ScopeRules.Attachment(new ScopeCheck(null, "timeout"), "stime"));
    }

    [Fact]
    public void Il_posto_in_sviluppo_e_del_componente_solo_con_il_recinto_e_l_interruttore()
    {
        var withScope = Fx.Area with { Scope = ["stime build-ci.yml"] };
        Assert.Equal("Acme.AI/stime", ScopeRules.DevelopmentSlotKey(withScope, new Limits { DevelopmentSlotPerComponent = true }));
        Assert.Equal("Acme.AI", ScopeRules.DevelopmentSlotKey(withScope, new Limits()));
        Assert.Equal("Acme.AI", ScopeRules.DevelopmentSlotKey(Fx.Area, new Limits { DevelopmentSlotPerComponent = true }));
    }

    [Fact]
    public void Con_il_posto_per_componente_una_card_di_un_altro_componente_dello_stesso_repo_non_ferma()
    {
        var limits = new Limits { DevelopmentSlotPerComponent = true };
        var busy = new Dictionary<string, IReadOnlyList<int>> { ["Acme.AI/ordini"] = [200] };
        var ctx = Fx.Ctx(limits: limits, inDev: busy);
        var card = Fx.Card(K.Ready).Parent(10).Build();
        var scoped = card with { Area = card.Area! with { Scope = ["stime build-ci.yml"] } };
        Assert.NotEqual("limiteRepo", new DecisionEngine().Decide(scoped, ctx).Reason?.Type);
        var sameComponent = Fx.Ctx(limits: limits, inDev: new Dictionary<string, IReadOnlyList<int>> { ["Acme.AI/stime"] = [200] });
        Assert.Equal("limiteRepo", new DecisionEngine().Decide(scoped, sameComponent).Reason?.Type);
        // senza recinto il posto resta del repo
        Assert.Equal("limiteRepo", new DecisionEngine().Decide(card, Fx.Ctx(limits: limits, inDev: new Dictionary<string, IReadOnlyList<int>> { ["Acme.AI"] = [200] })).Reason?.Type);
    }

    [Fact]
    public void Con_la_PR_verde_il_reviewer_parte_con_il_controllo_del_recinto()
    {
        var s = Fx.Card(K.InDevelopment).Pr(Validations.Green).Last(Fx.Session("dev", "fatto")).Build();
        var d = new DecisionEngine().Decide(s with { OutsideScope = new ScopeCheck(["README.md"]) }, Fx.Ctx());
        var l = Assert.Single(d.Actions.OfType<LaunchSession>());
        Assert.Equal(("reviewer", "verde"), (l.Role, l.Reason));
        Assert.Contains("- README.md", l.Attachment);
        Assert.Null(Assert.Single(new DecisionEngine().Decide(s, Fx.Ctx()).Actions.OfType<LaunchSession>()).Attachment);
    }
}

public class ScopeDispatcherTests
{
    [Fact]
    public async Task In_development_con_la_PR_verde_lo_smistatore_legge_i_file_della_PR_e_le_glob_della_destinazione()
    {
        var w = new World();
        w.Add(42, K.InDevelopment);
        w.State[42] = new CardLocalState { Branch = "feature/42-card", Folder = "/wt/42", LastRole = "dev" };
        w.State[42].LastSessionByRole["dev"] = Fx.Session("dev", "fatto");
        w.Prs["feature/42-card"] = new PullRequestInfo(5, PrStatuses.Active, Validations.Green);
        w.PrFiles[5] = ["src/Stime/a.cs", "README.md"];
        w.RepoFiles[$"{ScopeRules.BuildPathsFile}@develop"] = """{ "stime build-ci.yml": ["src/Stime/**"] }""";
        var area = Fx.Area with { Scope = ["stime build-ci.yml"] };
        var s = await w.Dispatcher(area: area).BuildSnapshotAsync(w.Cards[0], w.State[42], area, CancellationToken.None);
        Assert.Equal(["README.md"], s.OutsideScope!.Files);

        w.RepoFiles.Clear();
        var missing = await w.Dispatcher(area: area).BuildSnapshotAsync(w.Cards[0], w.State[42], area, CancellationToken.None);
        Assert.Equal($"{ScopeRules.BuildPathsFile} non c'e su develop", missing.OutsideScope!.Error);
        // senza recinto non si controlla niente
        Assert.Null((await w.Dispatcher().BuildSnapshotAsync(w.Cards[0], w.State[42], Fx.Area, CancellationToken.None)).OutsideScope);
    }
}

/// <summary>Il run su Forgejo nella sezione Pipeline e il calendario dell'ufficio.</summary>
public class ForgejoAndCalendarTests
{
    private static JsonObject R(string id, string type, string state, string name, string? parent = null) =>
        new() { ["id"] = id, ["type"] = type, ["state"] = state, ["name"] = name, ["parentId"] = parent };

    [Fact]
    public void Un_job_Forgejo_in_coda_e_in_coda_con_la_posizione_del_relay()
    {
        var p = PipelineRules.PhaseOf([R("s", "Stage", "inProgress", "Build"), R("j", "Job", "inProgress", "Forgejo: in coda, 3°", "s")]);
        Assert.Equal(("forgejo", 3, "Forgejo: in coda, 3°"), (p.Waiting, p.Position, p.Stage));
        var noPos = PipelineRules.PhaseOf([R("j", "Job", "inProgress", "Forgejo: in coda")]);
        Assert.Equal(("forgejo", (int?)null), (noPos.Waiting, noPos.Position));
        Assert.Null(PipelineRules.PhaseOf([R("j", "Job", "inProgress", "Build")]).Waiting);
    }

    [Fact]
    public void Il_runner_Forgejo_viene_dal_tag_della_run()
    {
        Assert.Equal("dev-mario.rossi", PipelineRules.ForgejoRunner(["altro", "forgejo-dev-mario.rossi"]));
        Assert.Null(PipelineRules.ForgejoRunner(["altro"]));
        Assert.Null(PipelineRules.ForgejoRunner(null));
    }

    [Theory]
    [InlineData(2008, "2008-03-23")]
    [InlineData(2024, "2024-03-31")]
    [InlineData(2025, "2025-04-20")]
    [InlineData(2026, "2026-04-05")]
    [InlineData(2027, "2027-03-28")]
    [InlineData(2038, "2038-04-25")]
    [InlineData(2285, "2285-03-22")]
    public void La_Pasqua_e_quella_del_calendario_gregoriano(int year, string expected) =>
        Assert.Equal(expected, Office.Easter(year).ToString("yyyy-MM-dd"));

    [Theory]
    [InlineData("2026-12-01", "inverno", "natale")]
    [InlineData("2027-01-15", "inverno", "natale")]
    [InlineData("2027-01-16", "inverno", null)]
    [InlineData("2027-02-28", "inverno", null)]
    [InlineData("2027-03-20", "primavera", null)]
    [InlineData("2027-03-21", "primavera", "pasqua")]
    [InlineData("2027-03-29", "primavera", "pasqua")]
    [InlineData("2027-03-30", "primavera", null)]
    [InlineData("2027-06-01", "estate", null)]
    [InlineData("2026-11-30", "autunno", null)]
    public void Stagione_meteorologica_e_feste(string day, string season, string? feast)
    {
        var c = Office.Calendar(DateOnly.Parse(day));
        Assert.Equal(season, c["season"]!.GetValue<string>());
        Assert.Equal(feast, c["holiday"]?.GetValue<string>());
    }
}
