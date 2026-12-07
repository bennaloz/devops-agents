using System.Text.Json.Nodes;
using DevOpsAgents.Core.Model;
using DevOpsAgents.Core.Orchestration;
using DevOpsAgents.Core.Ports;
using DevOpsAgents.Core.Summary;
using Xunit;
using K = DevOpsAgents.Core.Configuration.StateKeys;

namespace DevOpsAgents.Core.Tests;

/// <summary>D62: il riepilogo per card e per settimana, sugli stessi casi di Riepilogo.Tests.ps1.</summary>
public class WorkSummaryTests
{
    private static JsonNode Line(int card, string role, string outcome, string start, int minutes = 10, long token = 1000)
    {
        var i = DateTimeOffset.Parse(start, System.Globalization.CultureInfo.InvariantCulture);
        return new JsonObject
        {
            ["card"] = card, ["repo"] = "Acme.AI", ["role"] = role, ["outcome"] = outcome, ["start"] = i.UtcDateTime.ToString("o"), ["end"] = i.AddMinutes(minutes).UtcDateTime.ToString("o"),
            ["tokenIn"] = token, ["tokenOut"] = 0, ["cacheReads"] = 0, ["cacheWrites"] = 0,
        };
    }

    private static JsonNode L(int card, string type, string reason) => new JsonObject { ["card"] = card, ["type"] = type, ["reason"] = reason };

    [Fact]
    public void Somma_token_e_minuti_conta_i_giri_e_dice_se_la_revisione_e_passata_al_primo_colpo()
    {
        var s = new[]
        {
            Line(1, "responsabile", "fatto", "2026-11-23T08:00:00Z"), Line(1, "dev", "fatto", "2026-11-23T09:00:00Z", 30, 5000),
            Line(1, "reviewer", "bloccante", "2026-11-23T10:00:00Z"), Line(1, "dev", "fatto", "2026-11-23T11:00:00Z"),
            Line(1, "reviewer", "superata", "2026-11-23T12:00:00Z"), Line(1, "collaudatore", "respinta", "2026-11-23T13:00:00Z"),
            Line(1, "dev", "errore", "2026-11-23T14:00:00Z"),
        };
        var r = Assert.Single(WorkSummary.Cards(s, [L(1, "onHold", "troppe rosse"), L(2, "onHold", "x"), L(1, "correzione", "rilievi")]));
        Assert.Equal((1, 7, 11000L, 90.0, 3), (r.Card, r.Sessions, r.Token, r.AgentMinutes, r.ByRole["dev"]));
        Assert.Equal((false, 1, 1, 1), (r.FirstTryReview, r.ReviewCycles, r.RejectedAcceptances, r.Errors));
        Assert.Equal((1, 1), (r.OnHold, r.Corrections));
        Assert.Equal(["troppe rosse"], r.OnHoldReasons);
    }

    [Fact]
    public void Una_revisione_finita_in_errore_non_conta_come_primo_colpo_e_senza_reviewer_il_primo_colpo_non_si_sa()
    {
        var r = WorkSummary.Cards([Line(1, "reviewer", "errore", "2026-11-23T10:00:00Z"), Line(1, "reviewer", "superata", "2026-11-23T11:00:00Z"),
            Line(2, "dev", "fatto", "2026-11-23T10:00:00Z")], []);
        Assert.True(r[0].FirstTryReview);
        Assert.Null(r[1].FirstTryReview);
    }

    [Fact]
    public void Le_settimane_si_raggruppano_per_il_lunedi_dell_ultima_sessione_con_le_medie()
    {
        var c = WorkSummary.Cards([Line(1, "reviewer", "superata", "2026-11-22T10:00:00Z", 10, 2000), Line(2, "reviewer", "bloccante", "2026-11-24T10:00:00Z", 10, 4000),
            Line(3, "reviewer", "superata", "2026-11-26T10:00:00Z", 10, 6000)], []);
        var w = WorkSummary.Weeks(c);
        Assert.Equal(["2026-11-16", "2026-11-23"], w.Select(x => x.Week));
        Assert.Equal((2, 5000L, (double?)0.5), (w[1].Cards, w[1].AverageTokens, w[1].FirstTry));
    }

    [Fact]
    public async Task Una_sessione_finita_lascia_la_riga_nel_registro_con_i_consumi_e_una_senza_risultato_con_la_causa()
    {
        var w = new World();
        w.Add(42, K.InDevelopment);
        w.State[42] = new CardLocalState { Branch = "feature/42-card", Folder = "/wt/42", LastRole = "dev", RunningSession = "s1" };
        w.State[42].LastSessionByRole["dev"] = new SessionRecord { Id = "s1", Role = "dev", Reason = "pronto", Start = Fx.T0, TaskId = 7, IsResumed = true };
        w.Results["s1"] = new SessionResult("fatto", "ok", Usage: new SessionUsage(5, 100, 20, 300, 40));
        var log = new MemorySessionLog();
        await w.Dispatcher(sessionLog: log).RunRoundAsync(whatIf: false);
        var e = Assert.Single(log.Rows);
        Assert.Equal((42, "Acme.AI", "dev", (int?)7, "s1", true, "fatto"), (e.Card, e.Repo, e.Role, e.Task, e.Session, e.IsResumed, e.Outcome));
        Assert.Equal(new SessionUsage(5, 100, 20, 300, 40), e.Usage);

        w.State[42].RunningSession = "s2";
        w.State[42].LastSessionByRole["dev"] = new SessionRecord { Id = "s2", Role = "dev", Start = Fx.T0 };
        w.Results["s2"] = new SessionResult(null, "chiusa", NoResultCause: "silenzio", Usage: new SessionUsage(9, 9, 9, 9, 9));
        await w.Dispatcher(sessionLog: log).RunRoundAsync(whatIf: false);
        Assert.Equal(("silenzio", SessionUsage.None), (log.Rows[1].Outcome, log.Rows[1].Usage));
    }

    private sealed class MemorySessionLog : ISessionLog
    {
        public List<SessionLogEntry> Rows { get; } = [];
        public void Add(SessionLogEntry entry) => Rows.Add(entry);
        public IReadOnlyList<JsonNode?> Read() => [];
    }
}
