using System.Text.Json;
using System.Text.Json.Nodes;
using DevOpsAgents.Core.Configuration;
using DevOpsAgents.Core.Model;

namespace DevOpsAgents.Infrastructure.Configuration;

/// <summary>
/// La configurazione della suite, letta dagli stessi file della versione PowerShell (config/*.json nella radice del repo):
/// le due versioni lavorano sulla stessa board con le stesse regole.
/// </summary>
public sealed record SuiteConfig(
    string Root,
    string Organization,
    string BoardProject,
    StateNames Names,
    Limits Limits,
    IReadOnlyDictionary<string, RoleSettings> Roles,
    IReadOnlyList<AreaMapping> Areas,
    AreaMapping? Memory = null)
{
    /// <summary>
    /// D46: il repo della PR della memoria: quello degli attrezzi, nel progetto della board (come MemoriaRepo.psm1). La voce "memory" di
    /// mappa.json lo cambia (repo, adoProject, source, githubRepo): la legge solo la versione .NET (accetta anche "memoria", il nome di prima).
    /// </summary>
    public AreaMapping MemoryArea => Memory ?? new AreaMapping("memoria", "DevOps.Agents", Root, BoardProject, "memoria", null, null);

    /// <summary>
    /// D53: gli override di impostazioni.json (cartella dati) sopra config/limiti.json e config/supervisore.json, chiave per chiave al primo livello:
    /// la copia degli attrezzi resta pulita e si aggiorna in fast-forward, le scelte locali stanno fuori dal repo.
    /// </summary>
    /// La sezione in impostazioni.json e "limits" per config/limiti.json e "supervisore" per config/supervisore.json (Impostazioni.psm1); un file
    /// scritto prima della rinomina ("limiti") si legge con la mappa dei nomi vecchi.
    public static JsonNode WithOverrides(JsonNode config, string? settingsPath, string section)
    {
        if (settingsPath is null || !File.Exists(settingsPath)) return config;
        JsonNode? settings;
        try { settings = LegacyKeys.Current.ParseStored(File.ReadAllText(settingsPath)); }
        catch (JsonException e) { throw new InvalidDataException($"impostazioni.json non e un JSON valido ({settingsPath}): {e.Message}"); }
        if (settings?[section] is not JsonObject ov) return config;
        foreach (var (k, v) in ov) config[k] = v?.DeepClone();
        return config;
    }

    /// <summary>
    /// La mappa dei nomi vecchi della radice degli attrezzi (src/legacy-keys.json, la stessa della versione PowerShell), che diventa quella
    /// corrente: i file di config e i dati salvati con le chiavi italiane si leggono con i nomi nuovi.
    /// </summary>
    public static LegacyKeys LoadLegacyKeys(string root)
    {
        // una radice senza la mappa (una copia di prova, una cartella di test) lascia quella gia caricata
        var p = Path.Combine(root, "src", "legacy-keys.json");
        if (!File.Exists(p)) return LegacyKeys.Current;
        return LegacyKeys.Current = LegacyKeys.Parse(File.ReadAllText(p));
    }

    /// <summary>Un file di config/: chiavi lette senza distinguere le maiuscole e con la mappa dei nomi vecchi.</summary>
    public static JsonNode ReadConfig(string root, string name)
    {
        var p = Path.Combine(root, "config", $"{name}.json");
        if (!File.Exists(p)) throw new FileNotFoundException($"File di configurazione mancante: {p}", p);
        return LegacyKeys.Current.ParseStored(File.ReadAllText(p)) ?? throw new InvalidDataException($"{p} e vuoto");
    }

    public static SuiteConfig Load(string root, string? settingsPath = null)
    {
        LoadLegacyKeys(root);
        JsonNode Read(string name)
        {
            var node = ReadConfig(root, name);
            return name == "limiti" ? WithOverrides(node, settingsPath, "limits") : node;
        }

        var stati = Read("stati").AsObject().Where(kv => kv.Value is JsonValue).ToDictionary(kv => kv.Key, kv => kv.Value!.GetValue<string>());
        var l = Read("limiti");
        int I(string k, int d) => l[k]?.GetValue<int>() ?? d;
        var limits = new Limits
        {
            ActiveSessions = I("activeSessions", 3),
            CardsInDevelopmentPerRepo = I("cardsInDevelopmentPerRepo", 1),
            DevelopmentSlotPerComponent = l["developmentSlotPerComponent"]?.GetValue<bool>() ?? false,
            CardsInTestPerComponent = I("cardsInTestPerComponent", 1),
            ReviewRounds = I("reviewCycles", 2),
            TestRounds = I("acceptanceCycles", 2),
            RedInARow = I("consecutiveFailures", 3),
            SilenceMinutes = I("silenceMinutes", 45),
            ValidationMinutes = I("validationMinutes", 60),
            IntervalMinutes = I("intervalMinutes", 2),
            WeeklyQuotaThreshold = l["weeklyQuotaThreshold"]?.GetValue<double>() ?? 0.70,
            FiveHourQuotaThreshold = l["fiveHourQuotaThreshold"]?.GetValue<double>(),
            TestEnvironments = I("acceptanceEnvironments", 3),
        };

        var roles = new Dictionary<string, RoleSettings>();
        foreach (var (name, node) in Read("ruoli").AsObject())
        {
            var brief = node!["brief"]!.GetValue<string>();
            if (!File.Exists(Path.Combine(root, brief))) throw new InvalidDataException($"Ruolo '{name}': il brief '{brief}' non esiste");
            roles[name] = new RoleSettings(node["model"]!.GetValue<string>(), node["effort"]?.GetValue<string>() ?? "",
                brief, node["tools"]!.AsArray().Select(t => t!.GetValue<string>()).ToList(), node["advisor"]?.GetValue<string>(),
                node["transitions"]?.AsArray().Select(t => new RoleTransition(t![0]!.GetValue<string>(), t[1]!.GetValue<string>())).ToList() ?? []);
        }

        var m = Read("mappa");
        var board = m["boardProject"]?.GetValue<string>();
        if (string.IsNullOrWhiteSpace(board)) throw new InvalidDataException("mappa.json: manca 'boardProject' (il progetto della board)");
        var org = (m["organization"]?.GetValue<string>() ?? "https://acme.visualstudio.com").TrimEnd('/');
        var areas = new List<AreaMapping>();
        foreach (var a in m["areas"]?.AsArray() ?? [])
        {
            var source = a!["source"]?.GetValue<string>() ?? "ado";
            var gh = a["githubRepo"]?.GetValue<string>();
            var kind = source switch
            {
                "ado" => SourceControl.AzureRepos,
                "github" => SourceControl.GitHub,
                _ => throw new InvalidDataException($"mappa.json: l'area '{a["area"]}' ha source '{source}': valori ammessi ado o github"),
            };
            if (kind == SourceControl.GitHub && (gh is null || !System.Text.RegularExpressions.Regex.IsMatch(gh, @"^[\w.-]+/[\w.-]+$")))
                throw new InvalidDataException($"mappa.json: l'area '{a["area"]}' ha source github ma 'githubRepo' manca o non e nella forma <owner>/<repo>");
            areas.Add(new AreaMapping(
                a["area"]!.GetValue<string>(), a["repo"]!.GetValue<string>(), a["folder"]?.GetValue<string>() ?? "",
                a["adoProject"]!.GetValue<string>(), a["component"]?.GetValue<string>() ?? "",
                a["pipelineDeploy"]?.GetValue<int>(), a["urlTest"]?.GetValue<string>(), kind, gh, TestEnvironmentOf(a),
                a["scope"]?.AsArray().Select(x => x!.GetValue<string>()).ToList()));
        }
        AreaMapping? memory = null;
        if ((m["memory"] ?? m["memoria"]) is JsonObject mm)
        {
            var gh = mm["source"]?.GetValue<string>() == "github";
            memory = new AreaMapping("memoria", mm["repo"]?.GetValue<string>() ?? "DevOps.Agents", root, mm["adoProject"]?.GetValue<string>() ?? board!, "memoria", null, null,
                gh ? SourceControl.GitHub : SourceControl.AzureRepos, mm["githubRepo"]?.GetValue<string>());
        }
        return new SuiteConfig(root, org, board!, new StateNames(stati), limits with { MemoryCap = I("memoryCap", 25), FeaturesEnabled = l["activeFeatureGroups"]?.GetValue<bool>() ?? false }, roles, areas, memory);
    }

    /// <summary>config/supervisore.json: soglie e orari del supervisore (D51).</summary>
    public static DevOpsAgents.Core.Supervision.SupervisorSettings LoadSupervisor(string root, string? settingsPath = null)
    {
        if (LegacyKeys.Current.KeyCount == 0) LoadLegacyKeys(root);
        if (!File.Exists(Path.Combine(root, "config", "supervisore.json"))) return new();
        var o = WithOverrides(ReadConfig(root, "supervisore"), settingsPath, "supervisore");
        int I(string k, int d) => o[k]?.GetValue<int>() ?? d;
        var rel = o["rilasci"];
        var byArea = (rel?["perArea"] as JsonObject)?.ToDictionary(kv => kv.Key, kv => (kv.Value!["card"]?.GetValue<int>() ?? 5, kv.Value!["days"]?.GetValue<int>() ?? 7))
            ?? new Dictionary<string, (int, int)>();
        return new()
        {
            IntervalMinutes = I("intervalMinutes", 5),
            MinutesWithoutRound = I("noCycleMinutes", 10),
            CardErrorsInARow = I("consecutiveErrorsByCard", 5),
            HoursWithoutMovement = I("noMovementHours", 6),
            UrgentReminderHours = I("urgentReminderHours", 4),
            SummaryTimes = o["summarySchedules"]?.AsArray().Select(x => TimeSpan.Parse(x!.GetValue<string>(), System.Globalization.CultureInfo.InvariantCulture)).ToList() ?? [new(8, 30, 0), new(14, 0, 0)],
            PatNoticeDays = I("patWarningDays", 7),
            ReleaseCards = rel?["default"]?["card"]?.GetValue<int>() ?? 5,
            ReleaseDays = rel?["default"]?["days"]?.GetValue<int>() ?? 7,
            ReleaseByArea = byArea,
            UpdateCheckMinutes = I("updatesCheckMinutes", 30),
            QueueMinutes = I("queueMinutes", 60),
            DiagnosesPerDay = I("diagnosesPerDay", 3),
            InfrastructureTexts = o["infrastructureTexts"]?.AsArray().Select(x => x!.GetValue<string>()).ToList() ?? [],
            Rerunnable = o["retryablePipelines"]?.AsArray().Select(x => new DevOpsAgents.Core.Supervision.RerunnablePipeline(x!["project"]!.GetValue<string>(), x["definitionId"]!.GetValue<int>())).ToList() ?? [],
            UpdateWaitHours = o["updateHoldHours"]?.GetValue<double>() ?? 6,
        };
    }

    /// <summary>D59: la voce collaudo di un'area (compose, porte, url); ogni URL deve nominare una porta dell'elenco.</summary>
    private static TestEnvironmentSpec? TestEnvironmentOf(JsonNode a)
    {
        if (a["acceptance"] is not JsonObject c) return null;
        var compose = c["compose"]?.GetValue<string>();
        if (string.IsNullOrWhiteSpace(compose)) throw new InvalidDataException($"mappa.json: la voce collaudo dell'area '{a["area"]}' non ha 'compose'");
        var ports = c["ports"]?.AsArray().Select(p => p!.GetValue<string>()).ToList() ?? [];
        var urls = c["url"]?.AsObject().ToDictionary(kv => kv.Key, kv => kv.Value!.GetValue<string>()) ?? [];
        foreach (var (name, port) in urls)
            if (!ports.Contains(port)) throw new InvalidDataException($"mappa.json: l'URL '{name}' del collaudo dell'area '{a["area"]}' usa la porta '{port}', che non e fra le porte");
        return new TestEnvironmentSpec(compose, ports, urls);
    }

    /// <summary>La radice del repo: la cartella che contiene config/stati.json, risalendo da <paramref name="start"/>.</summary>
    public static string FindRoot(string start)
    {
        for (var d = new DirectoryInfo(start); d is not null; d = d.Parent)
            if (File.Exists(Path.Combine(d.FullName, "config", "stati.json"))) return d.FullName;
        throw new DirectoryNotFoundException($"Nessuna cartella con config/stati.json sopra {start}: indica DevOpsAgents:Root");
    }

    public static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web) { WriteIndented = true };
}
