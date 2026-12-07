using System.Text.Json.Nodes;
using DevOpsAgents.Core.Model;
using DevOpsAgents.Core.Ports;

namespace DevOpsAgents.Infrastructure.Local;

/// <summary>Scrittura atomica di un file JSON: un temporaneo e poi lo scambio, cosi chi legge non trova mai un file a meta.</summary>
internal static class JsonFile
{
    public static JsonObject? Read(string path)
    {
        if (!File.Exists(path)) return null;
        try { return Core.Configuration.LegacyKeys.Current.ParseStored(File.ReadAllText(path)) as JsonObject; }
        catch (System.Text.Json.JsonException) { return null; }
    }

    public static void Write(string path, JsonObject o)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(path))!);
        var tmp = path + ".tmp";
        File.WriteAllText(tmp, o.ToJsonString(new System.Text.Json.JsonSerializerOptions { WriteIndented = true }));
        File.Move(tmp, path, overwrite: true);
    }

    public static DateTimeOffset? Date(JsonNode? n) =>
        n is JsonValue v && v.TryGetValue<string>(out var s) && DateTimeOffset.TryParse(s, System.Globalization.CultureInfo.InvariantCulture, System.Globalization.DateTimeStyles.AssumeUniversal, out var d) ? d : null;

    public static double? Num(JsonNode? n) => n is JsonValue v && v.TryGetValue<double>(out var d) ? d : null;
}

/// <summary>impostazioni.json nella cartella dati, con le chiavi della versione PowerShell (systemPause). Le altre chiavi restano.</summary>
public sealed class JsonSettingsStore(string path) : ISettingsStore
{
    public Task<SystemSettings> LoadAsync(CancellationToken ct = default)
    {
        var o = JsonFile.Read(path);
        var paused = o?["systemPause"] is JsonValue v && v.TryGetValue<bool>(out var b) && b;
        return Task.FromResult(new SystemSettings(paused));
    }

    public Task SaveAsync(SystemSettings settings, CancellationToken ct = default)
    {
        var o = JsonFile.Read(path) ?? new JsonObject();
        o["systemPause"] = settings.Paused;
        JsonFile.Write(path, o);
        return Task.CompletedTask;
    }
}

/// <summary>quota.json e soglia-quota.json nella cartella dati, nel formato della versione PowerShell.</summary>
public sealed class JsonQuotaStore(string dataDir) : IQuotaStore
{
    private string QuotaPath => Path.Combine(dataDir, "quota.json");
    private string OverridesPath => Path.Combine(dataDir, "soglia-quota.json");

    public Task<QuotaInfo?> LoadAsync(CancellationToken ct = default)
    {
        var o = JsonFile.Read(QuotaPath);
        if (o is null) return Task.FromResult<QuotaInfo?>(null);
        return Task.FromResult<QuotaInfo?>(new QuotaInfo(JsonFile.Date(o["pauseUntil"]),
            JsonFile.Num(o["sevenDay"]?["utilization"]), JsonFile.Date(o["sevenDay"]?["resetsAt"]),
            JsonFile.Num(o["fiveHour"]?["utilization"]), JsonFile.Date(o["fiveHour"]?["resetsAt"])));
    }

    public Task SaveAsync(QuotaInfo q, CancellationToken ct = default)
    {
        var o = JsonFile.Read(QuotaPath) ?? new JsonObject();
        o["pauseUntil"] = q.PauseUntil?.ToString("o");
        o["sevenDay"] = new JsonObject { ["utilization"] = q.WeeklyUtilization, ["resetsAt"] = q.WeeklyResetsAt?.ToString("o") };
        o["fiveHour"] = new JsonObject { ["utilization"] = q.FiveHourUtilization, ["resetsAt"] = q.FiveHourResetsAt?.ToString("o") };
        JsonFile.Write(QuotaPath, o);
        return Task.CompletedTask;
    }

    public Task<QuotaOverrides?> LoadOverridesAsync(CancellationToken ct = default)
    {
        var o = JsonFile.Read(OverridesPath);
        if (o is null) return Task.FromResult<QuotaOverrides?>(null);
        var ignore = o["ignoreReserve"] is JsonValue v && v.TryGetValue<bool>(out var b) && b;
        return Task.FromResult<QuotaOverrides?>(new QuotaOverrides(JsonFile.Num(o["threshold"]), ignore, JsonFile.Date(o["fino"]), JsonFile.Num(o["fiveHourThreshold"]), JsonFile.Date(o["untilFiveHours"])));
    }

    public Task SaveOverridesAsync(QuotaOverrides x, CancellationToken ct = default)
    {
        JsonFile.Write(OverridesPath, new JsonObject
        {
            ["threshold"] = x.WeeklyThreshold, ["ignoreReserve"] = x.IgnoreWeeklyReserve, ["fino"] = x.WeeklyUntil?.ToString("o"),
            ["fiveHourThreshold"] = x.FiveHourThreshold, ["untilFiveHours"] = x.FiveHourUntil?.ToString("o"),
        });
        return Task.CompletedTask;
    }
}

/// <summary>
/// D46: registro-apprendimento.jsonl nella cartella dati, una riga JSON per evento con le chiavi della versione PowerShell (data, card, repo,
/// tipo, ruolo, motivo, lezione, esito). Solo aggiunta: lo scrivono processi diversi. Una riga che non si legge si salta.
/// </summary>
public sealed class JsonlLearningLog(string dataDir) : ILearningLog
{
    public string Path => System.IO.Path.Combine(dataDir, "registro-apprendimento.jsonl");
    private static readonly object Gate = new();

    public void Add(LearningEntry e, DateTimeOffset when)
    {
        var line = new JsonObject
        {
            ["data"] = when.UtcDateTime.ToString("o"), ["card"] = e.Card, ["repo"] = e.Repo, ["type"] = e.Kind, ["role"] = e.Role,
            ["reason"] = e.Reason, ["lesson"] = e.Lesson, ["outcome"] = e.Outcome,
        }.ToJsonString();
        lock (Gate)
        {
            Directory.CreateDirectory(dataDir);
            File.AppendAllText(Path, line + "\n", new System.Text.UTF8Encoding(false));
        }
    }

    public IReadOnlyList<JsonNode?> Read()
    {
        if (!File.Exists(Path)) return [];
        using var fs = new FileStream(Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        using var sr = new StreamReader(fs, System.Text.Encoding.UTF8);
        var rows = new List<JsonNode?>();
        foreach (var l in sr.ReadToEnd().Split('\n'))
        {
            if (string.IsNullOrWhiteSpace(l)) continue;
            try { rows.Add(Core.Configuration.LegacyKeys.Current.ParseStored(l)); } catch (System.Text.Json.JsonException) { }
        }
        return rows;
    }
}

/// <summary>
/// D62: registro-sessioni.jsonl nella cartella dati, una riga JSON per sessione con le chiavi della versione PowerShell (New-LogLine di
/// Sessioni.psm1): card, repo, role, task, model, effort, session, isResumed, start, end, turns, outcome, tokenIn, tokenOut, cacheReads, cacheWrites.
/// </summary>
public sealed class JsonlSessionLog(string dataDir) : ISessionLog
{
    public string Path => System.IO.Path.Combine(dataDir, "registro-sessioni.jsonl");

    public void Add(SessionLogEntry e)
    {
        var row = new JsonObject
        {
            ["card"] = e.Card, ["repo"] = e.Repo, ["role"] = e.Role, ["task"] = e.Task, ["model"] = e.Model, ["effort"] = e.Effort,
            ["session"] = e.Session, ["isResumed"] = e.IsResumed, ["start"] = e.Start?.UtcDateTime.ToString("o"), ["end"] = e.End.UtcDateTime.ToString("o"),
            ["turns"] = e.Usage.Turns, ["outcome"] = e.Outcome,
            ["tokenIn"] = e.Usage.TokenIn, ["tokenOut"] = e.Usage.TokenOut, ["cacheReads"] = e.Usage.CacheReads, ["cacheWrites"] = e.Usage.CacheWrites,
        };
        Directory.CreateDirectory(dataDir);
        // una riga sola per scrittura, in aggiunta: lo smistatore PowerShell e questo possono scrivere lo stesso file
        using var fs = new FileStream(Path, FileMode.Append, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete);
        var bytes = System.Text.Encoding.UTF8.GetBytes(row.ToJsonString() + "\n");
        fs.Write(bytes);
    }

    public IReadOnlyList<JsonNode?> Read()
    {
        if (!File.Exists(Path)) return [];
        using var fs = new FileStream(Path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        using var sr = new StreamReader(fs, System.Text.Encoding.UTF8);
        var rows = new List<JsonNode?>();
        foreach (var l in sr.ReadToEnd().Split('\n'))
        {
            if (string.IsNullOrWhiteSpace(l)) continue;
            try { rows.Add(Core.Configuration.LegacyKeys.Current.ParseStored(l)); } catch (System.Text.Json.JsonException) { }
        }
        return rows;
    }
}
