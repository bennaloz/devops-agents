using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using DevOpsAgents.Core.Configuration;
using DevOpsAgents.Core.Model;

namespace DevOpsAgents.Core.Scope;

/// <summary>D62: il controllo del recinto fatto dallo smistatore: i file della PR fuori dalle glob del componente, o l'errore che l'ha impedito.</summary>
public sealed record ScopeCheck(IReadOnlyList<string>? Files, string? Error = null);

/// <summary>
/// D62: il recinto di una card, come src/Recinto.psm1. I file che il suo componente puo toccare sono le glob delle voci di
/// azure-pipelines/build-paths.json nominate dalla voce della mappa (recinto). Funzioni pure: chi le chiama legge build-paths.json e i file della PR.
/// Il posto in sviluppo per componente (Get-ChiavePostoSviluppo) sta qui perche vale solo con il recinto.
/// </summary>
public static class ScopeRules
{
    public const string BuildPathsFile = "azure-pipelines/build-paths.json";

    /// <summary>Glob di build-paths.json -> regex sul percorso relativo: '**' qualunque cosa, '*' qualunque cosa senza '/'.</summary>
    public static Regex GlobToRegex(string glob)
    {
        var p = Regex.Escape(glob.TrimStart('/')).Replace(@"\*\*", ".*").Replace(@"\*", "[^/]*");
        // come -match di PowerShell: senza distinzione di maiuscole
        return new Regex($"^{p}$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);
    }

    /// <summary>Le glob delle voci nominate. Una voce che manca e un errore: un recinto letto a meta segnalerebbe come fuori file che sono dentro.</summary>
    public static IReadOnlyList<string> Globs(string buildPaths, IReadOnlyList<string> keys)
    {
        var map = JsonNode.Parse(buildPaths.TrimStart('﻿')) as JsonObject ?? throw new JsonException("build-paths.json non e un oggetto");
        var globs = new List<string>();
        foreach (var k in keys)
        {
            var entry = map.FirstOrDefault(kv => string.Equals(kv.Key, k, StringComparison.OrdinalIgnoreCase));
            if (entry.Key is null) throw new InvalidOperationException($"build-paths.json non ha la voce '{k}' del recinto");
            if (entry.Value is JsonArray arr) globs.AddRange(arr.Select(x => x?.GetValue<string>()).OfType<string>());
            else if (entry.Value?.GetValue<string>() is { } one) globs.Add(one);
        }
        return globs.Distinct().ToList();
    }

    /// <summary>I file (relativi alla radice del repo, con '/') che nessuna glob prende, in ordine e senza doppioni.</summary>
    public static IReadOnlyList<string> Outside(IEnumerable<string> files, IReadOnlyList<string> globs)
    {
        var regex = globs.Select(GlobToRegex).ToList();
        return files.Select(f => f.TrimStart('/')).Where(f => !regex.Any(r => r.IsMatch(f))).Distinct().Order(StringComparer.OrdinalIgnoreCase).ToList();
    }

    /// <summary>Il testo per il reviewer, o null se non c'e niente da dire.</summary>
    public static string? Attachment(ScopeCheck? check, string component)
    {
        if (check is null) return null;
        if (check.Error is { } e)
            return $"Recinto del componente {component} NON verificato: {e}. Controlla a mano che la PR tocchi solo i percorsi del componente ({BuildPathsFile}).";
        var files = check.Files ?? [];
        if (files.Count == 0) return null;
        return string.Join("\n", new[] { $"La PR tocca {files.Count} file fuori dal recinto del componente {component} (le glob in {BuildPathsFile}):" }
            .Concat(files.Select(f => $"- {f}"))
            .Concat(["", "Un file fuori recinto e un rilievo, a meno che la card o la PR non dicano perche serve e chi ne risponde."]));
    }

    /// <summary>
    /// Il posto in sviluppo (CardsInDevelopmentPerRepo): per una voce con il recinto e con DevelopmentSlotPerComponent e del componente
    /// ("repo/componente"), cosi due card dello stesso repo su componenti diversi lavorano insieme; altrimenti e del repo. La sola definizione.
    /// </summary>
    public static string DevelopmentSlotKey(AreaMapping area, Limits limits) =>
        limits.DevelopmentSlotPerComponent && area.Scope is { Count: > 0 } ? $"{area.Repo}/{area.Component}" : area.Repo;
}
