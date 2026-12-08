using System.Globalization;
using System.Text.Json.Nodes;

namespace DevOpsAgents.Core.Summary;

/// <summary>D62: una card nel riepilogo: sessioni per ruolo, token, minuti, revisione al primo colpo, giri, collaudi respinti, on-hold e i loro motivi.</summary>
public sealed record CardSummary(int Card, string? Repo, string? Start, string? End, int Sessions, IReadOnlyDictionary<string, int> ByRole, long Token,
    double AgentMinutes, bool? FirstTryReview, int ReviewCycles, int RejectedAcceptances, int Errors, int Blocked, int OnHold,
    IReadOnlyList<string> OnHoldReasons, int Corrections, int AppliedLessons);

/// <summary>D62: una settimana nel riepilogo: le card della settimana della loro ultima sessione, con le medie.</summary>
public sealed record WeekSummary(string Week, int Cards, long AverageTokens, double AverageMinutes, double? FirstTry, double AverageReviewCycles, int WithOnHold, int Errors);

/// <summary>
/// D62: il riepilogo per card e per settimana (src/Riepilogo.psm1): quanto costa una card e quante volte torna indietro, letto dai due registri
/// dello smistatore (registro-sessioni.jsonl, registro-apprendimento.jsonl). Serve a vedere se un cambio (un modello, una lezione, un controllo
/// nuovo) migliora qualcosa: senza un prima e un dopo non si sa. Funzioni pure: le righe arrivano gia lette (con la mappa dei nomi vecchi).
/// </summary>
public static class WorkSummary
{
    private static string? S(JsonNode? r, string k) => r?[k] is JsonValue v ? (v.TryGetValue<string>(out var s) ? s : v.ToJsonString()) : null;
    private static long L(JsonNode? r, string k) => r?[k] is JsonValue v ? (v.TryGetValue<long>(out var l) ? l : v.TryGetValue<double>(out var d) ? (long)d : 0) : 0;
    private static DateTimeOffset? D(string? s) =>
        DateTimeOffset.TryParse(s, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var d) ? d : null;

    private static long Tokens(JsonNode? r) => L(r, "tokenIn") + L(r, "tokenOut") + L(r, "cacheReads") + L(r, "cacheWrites");

    private static double Minutes(JsonNode? r) => D(S(r, "start")) is { } a && D(S(r, "end")) is { } b && b >= a ? (b - a).TotalMinutes : 0;

    /// <summary>
    /// Una riga per card. Revisione al primo colpo: la prima sessione del reviewer (senza errori) ha esito superata. Giri: le sessioni del reviewer con
    /// rilievi bloccanti; collaudi respinti: quelle del collaudatore respinte. On-hold, correzioni e lezioni dal registro dell'apprendimento.
    /// </summary>
    public static IReadOnlyList<CardSummary> Cards(IEnumerable<JsonNode?> sessions, IEnumerable<JsonNode?> learning)
    {
        var byCard = sessions.Where(r => r is not null && int.TryParse(S(r, "card"), out _)).GroupBy(r => int.Parse(S(r, "card")!, CultureInfo.InvariantCulture));
        var app = learning.Where(r => r is not null).ToList();
        var result = new List<CardSummary>();
        foreach (var g in byCard.OrderBy(g => g.Key))
        {
            var lines = g.OrderBy(r => S(r, "start"), StringComparer.Ordinal).ToList();
            var review = lines.Where(r => S(r, "role") == "reviewer" && S(r, "outcome") != "errore").ToList();
            var acceptance = lines.Where(r => S(r, "role") == "collaudatore").ToList();
            var mine = app.Where(r => S(r, "card") == g.Key.ToString(CultureInfo.InvariantCulture)).ToList();
            var onHold = mine.Where(r => S(r, "type") == "onHold").ToList();
            var byRole = lines.GroupBy(r => S(r, "role") ?? "").OrderBy(x => x.Key, StringComparer.Ordinal).ToDictionary(x => x.Key, x => x.Count());
            result.Add(new CardSummary(
                g.Key, S(lines[0], "repo"), S(lines[0], "start"), S(lines[^1], "end"), lines.Count, byRole,
                lines.Sum(Tokens), Math.Round(lines.Sum(Minutes), 1),
                review.Count > 0 ? S(review[0], "outcome") == "superata" : null,
                review.Count(r => S(r, "outcome") == "bloccante"),
                acceptance.Count(r => S(r, "outcome") == "respinta"),
                lines.Count(r => S(r, "outcome") is "errore" or "limite"),
                lines.Count(r => S(r, "outcome") == "bloccato"),
                onHold.Count, onHold.Select(r => S(r, "reason")).Where(x => !string.IsNullOrEmpty(x)).Cast<string>().ToList(),
                mine.Count(r => S(r, "type") == "correzione"),
                mine.Count(r => S(r, "type") == "lezioneApplicata")));
        }
        return result;
    }

    /// <summary>Il lunedi (UTC) della settimana di una data.</summary>
    public static DateTime WeekStart(DateTimeOffset date)
    {
        var d = date.UtcDateTime.Date;
        return d.AddDays(-(((int)d.DayOfWeek + 6) % 7));
    }

    /// <summary>
    /// Le card raggruppate per la settimana della loro ultima sessione: quante, quanto costano in media, quante passano la revisione al primo colpo,
    /// quante finiscono in on-hold. Una card ancora aperta conta nella settimana dell'ultima sessione.
    /// </summary>
    public static IReadOnlyList<WeekSummary> Weeks(IEnumerable<CardSummary> cards) =>
        cards.Where(c => D(c.End) is not null)
            .GroupBy(c => WeekStart(D(c.End)!.Value).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture))
            .OrderBy(g => g.Key, StringComparer.Ordinal)
            .Select(g =>
            {
                var c = g.ToList();
                var reviewed = c.Where(x => x.FirstTryReview is not null).ToList();
                return new WeekSummary(g.Key, c.Count, (long)c.Average(x => x.Token), Math.Round(c.Average(x => x.AgentMinutes), 1),
                    reviewed.Count > 0 ? Math.Round((double)reviewed.Count(x => x.FirstTryReview == true) / reviewed.Count, 2) : null,
                    Math.Round(c.Average(x => x.ReviewCycles), 2), c.Count(x => x.OnHold > 0), c.Sum(x => x.Errors));
            })
            .ToList();
}
