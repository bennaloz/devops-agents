namespace DevOpsAgents.Core.Configuration;

/// <summary>
/// Le chiavi degli stati e dei tag di config/stati.json (le stesse dell'originale): il codice usa le chiavi, la board i nomi.
/// </summary>
public static class StateKeys
{
    public const string Draft = "draft";
    public const string New = "new";
    public const string NeedsClarification = "needsClarification";
    public const string Ready = "readyToDevelop";
    public const string InDevelopment = "inDevelopment";
    public const string InReview = "inReview";
    public const string DeployingToTest = "deployingToTest";
    public const string AutomatedTest = "automatedTest";
    public const string HumanTest = "humanTest";
    public const string ReadyToMerge = "readyToMerge";
    public const string InFeatureBranch = "inFeatureBranch";
    /// <summary>D61: la PR e unita in develop e la card aspetta un deploy di develop in Test che la contenga.</summary>
    public const string ReadyToDeployTest = "readyToDeployTest";
    public const string ReadyToRelease = "readyToRelease";
    public const string Releasing = "releasing";
    public const string Closed = "closed";
    public const string Removed = "removed";

    public static readonly string[] InTest = [DeployingToTest, AutomatedTest, HumanTest];
    /// <summary>Gli stati in cui la card ha un ramo e (di solito) un worktree.</summary>
    public static readonly string[] WithBranch = [InDevelopment, InReview, DeployingToTest, AutomatedTest, HumanTest, ReadyToMerge, InFeatureBranch, ReadyToDeployTest, ReadyToRelease];
}

/// <summary>config/stati.json letto: chiave -> nome sulla board, in tutte e due le direzioni.</summary>
public sealed class StateNames
{
    private readonly IReadOnlyDictionary<string, string> _byKey;

    public StateNames(IReadOnlyDictionary<string, string> byKey) => _byKey = byKey;

    public string this[string key] => _byKey.TryGetValue(key, out var v) ? v : throw new KeyNotFoundException($"stati.json: manca la chiave '{key}'");

    public string? Get(string key) => _byKey.TryGetValue(key, out var v) ? v : null;

    /// <summary>La chiave di uno stato della card dal suo nome (senza distinzione di maiuscole), o null. Gli stati dei task e della Feature non contano.</summary>
    public string? KeyOf(string? name)
    {
        if (string.IsNullOrEmpty(name)) return null;
        foreach (var (k, v) in _byKey)
        {
            if (k.StartsWith("tag", StringComparison.Ordinal) || k.StartsWith("task", StringComparison.Ordinal) || k.StartsWith("feature", StringComparison.Ordinal)) continue;
            if (string.Equals(v, name, StringComparison.OrdinalIgnoreCase)) return k;
        }
        return null;
    }

    public string AgentsTag => this["tagAgents"];
    public string OnHoldTag => this["tagOnHold"];
    public string? NoTestTag => Get("tagNoTestDeploy");
    public string? HumanTestTag => Get("tagHumanTest");
    /// <summary>D60: il tag della pausa, su una Feature o su una card sola.</summary>
    public string? PausedTag => Get("tagPaused");
    /// <summary>D52: la card di chiusura, la Feature di correzione (ramo bugfix/), la Bug che allinea il ramo della funzionalita a develop.</summary>
    public string? ClosingTag => Get("tagClosing");
    public string? BugFeatureTag => Get("tagBug");
    public string? AlignTag => Get("tagAlignDevelop");
    public IEnumerable<string> ClosedTaskStates => new[] { Get("taskClosed"), Get("taskRemoved") }.Where(s => s is not null)!;
}

/// <summary>config/limiti.json.</summary>
public sealed record Limits
{
    public int ActiveSessions { get; init; } = 3;
    public int CardsInDevelopmentPerRepo { get; init; } = 1;
    /// <summary>D62: con il recinto nella voce della mappa il posto in sviluppo e del componente, non del repo (postoSviluppoPerComponente).</summary>
    public bool DevelopmentSlotPerComponent { get; init; }
    public int CardsInTestPerComponent { get; init; } = 1;
    public int ReviewRounds { get; init; } = 2;
    public int TestRounds { get; init; } = 2;
    public int RedInARow { get; init; } = 3;
    public int SilenceMinutes { get; init; } = 45;
    public int ValidationMinutes { get; init; } = 60;
    public int IntervalMinutes { get; init; } = 2;
    public double WeeklyQuotaThreshold { get; init; } = 0.70;
    /// <summary>D60: oltre questa parte della finestra di 5 ore non parte nessuna sessione nuova fino al suo reset.</summary>
    public double? FiveHourQuotaThreshold { get; init; } = 0.60;
    /// <summary>D59: quanti ambienti Docker di collaudo insieme, per i componenti con la voce collaudo.</summary>
    public int TestEnvironments { get; init; } = 3;
    /// <summary>D46: quante lezioni al massimo in un file di memoria (tettoMemoria).</summary>
    public int MemoryCap { get; init; } = 25;
    /// <summary>D52: l'interruttore delle funzionalita (funzionalitaAttive): spento, nessuna Feature si crea e nessuna card si lega a una Feature.</summary>
    public bool FeaturesEnabled { get; init; } = true;
}

/// <summary>Un ruolo di config/ruoli.json: modello, sforzo, brief e strumenti della sessione claude -p.</summary>
public sealed record RoleSettings(string Model, string Effort, string Brief, IReadOnlyList<string> Tools, string? Advisor = null,
    IReadOnlyList<RoleTransition>? Transitions = null);

/// <summary>Uno spostamento che il ruolo puo fare con card sposta (config/ruoli.json, transizioni): dalla chiave dello stato alla chiave.</summary>
public sealed record RoleTransition(string From, string To);
