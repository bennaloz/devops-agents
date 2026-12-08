using DevOpsAgents.Core.Decisions;
using DevOpsAgents.Core.Model;
using DevOpsAgents.Core.Orchestration;
using DevOpsAgents.Core.View;
using Xunit;

namespace DevOpsAgents.Core.Tests;

/// <summary>Le regole dell'ufficio (tests/VistaUfficio.Tests.ps1): postazioni, consegne, fila, bacheca, quota.</summary>
public class OfficeTests
{
    private static readonly DateTimeOffset Now = new(2026, 11, 26, 10, 0, 0, TimeSpan.Zero);
    private static readonly string[] Roles = ["responsabile", "dev", "reviewer", "collaudatore", "mentore"];

    private static CardLocalState Last(string role, int minutesAgo)
    {
        var s = new CardLocalState { LastRole = role };
        s.LastSessionByRole[role] = new SessionRecord { Id = "x", Role = role, Start = Now.AddMinutes(-minutesAgo - 10), End = Now.AddMinutes(-minutesAgo) };
        return s;
    }

    [Fact]
    public void Al_PC_chi_ha_una_sessione_al_caffe_gli_altri_e_le_consegne_recenti_si_parlano()
    {
        var running = new[] { new OfficeRow(10, "dev", "A", null, "inDevelopment") };
        var queue = new[] { new OfficeRow(20, "reviewer", "C", null, "inReview"), new OfficeRow(30, "collaudatore", "D", null, "automatedTest") };
        var state = new Dictionary<int, CardLocalState> { [10] = Last("responsabile", 5), [20] = Last("dev", 5), [30] = Last("reviewer", 120) };
        var (seats, handovers) = Office.Seats(Roles, running, queue, state, Now);
        var dev = seats.Single(s => s.Role == "dev");
        Assert.Equal(("pc", 10, 0), (dev.Place, dev.Id, dev.Others));
        // la consegna responsabile -> dev sulla 10: il dev resta al PC, il responsabile va a parlare; il dev e gia in una consegna, quindi
        // niente consegna dev -> reviewer sulla 20; la 30 e finita da troppo
        Assert.Equal(1, Office.Seats(Roles, [running[0], new OfficeRow(12, "dev", "B", null, "inDevelopment")], [], state, Now).Seats.Single(s => s.Role == "dev").Others);
        Assert.Empty(Office.Seats(Roles, [running[0], new OfficeRow(12, "dev", "B", null, "inDevelopment")], [], state, Now).Handovers);
        var h = Assert.Single(handovers);
        Assert.Equal((10, "responsabile", "dev"), (h.Id, h.From, h.To));
        Assert.Equal(("parla", "dev", "da"), (seats.Single(s => s.Role == "responsabile").Place, seats.Single(s => s.Role == "responsabile").With, seats.Single(s => s.Role == "responsabile").Direction));
        Assert.Equal(["caffe", "caffe"], new[] { seats.Single(s => s.Role == "reviewer").Place, seats.Single(s => s.Role == "collaudatore").Place });
        Assert.Equal(["avanti", "indietro", "laterale"], new[] { Office.Direction("responsabile", "dev"), Office.Direction("collaudatore", "dev"), Office.Direction("mentore", "dev") });
    }

    [Fact]
    public void Il_modello_ha_personaggi_coda_fila_bacheca_e_quota()
    {
        var round = new RoundReport(Now, Now, false,
        [
            new CardReport(10, "A", "In development", "inDevelopment", null, null, "u10", [], null, "dev", null),
            new CardReport(20, "B", "Ready to develop", "readyToDevelop", null, null, "u20", ["LanciaSessione dev (pronto)"], null, null, null),
            new CardReport(30, "C", "In review", "inReview", null, null, "u30", [], new BlockReason("onHold"), null, null, WhatToDo: ["togli il tag"]),
            new CardReport(40, "D", "Ready to release", "readyToRelease", null, null, "u40", [], null, null, null),
        ], []);
        var state = new Dictionary<int, CardLocalState> { [30] = new() { LastRole = "reviewer" } };
        var m = Office.Model(Roles, round, state, Now, new QuotaInfo(null, 0.4, null), null, 0.7, false, Now.AddMinutes(2));
        var dev = m["characters"]!.AsArray().Single(p => p!["role"]!.GetValue<string>() == "dev")!;
        Assert.Equal((10, 1), (dev["session"]!["id"]!.GetValue<int>(), dev["totalQueue"]!.GetValue<int>()));
        Assert.Single(dev["queue"]!.AsArray());
        Assert.Equal("reviewer", m["lineup"]![0]!["role"]!.GetValue<string>());
        Assert.Equal([true, false], m["forYouToDo"]!.AsArray().Select(x => x!["stops"]!.GetValue<bool>()));
        Assert.Equal(1, m["board"]!.AsArray().Single(c => c!["key"]!.GetValue<string>() == "readyToRelease")!["count"]!.GetValue<int>());
        Assert.Equal("libera", m["quota"]!["state"]!.GetValue<string>());
        Assert.Equal("riserva", Office.Quota(new QuotaInfo(null, 0.8, null), new BlockReason("quota", Detail: "riserva settimanale"), 0.7)["state"]!.GetValue<string>());
        Assert.Equal("cinqueOre", Office.Quota(null, new BlockReason("quota", Detail: "finestra di 5 ore oltre la soglia"), 0.7)["window"]!.GetValue<string>());
        Assert.DoesNotContain("<", Office.Json(new System.Text.Json.Nodes.JsonObject { ["t"] = "</script>" }));
    }
}
