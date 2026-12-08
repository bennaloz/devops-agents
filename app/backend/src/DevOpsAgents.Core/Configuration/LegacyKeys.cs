using System.Text.Json;
using System.Text.Json.Nodes;

namespace DevOpsAgents.Core.Configuration;

/// <summary>
/// La lettura doppia dei dati con le chiavi italiane (src/StoredData.psm1): i file di config e quelli che il programma ha salvato (impostazioni.json,
/// quota.json, i registri, aggiornamento.json...) scritti prima della rinomina in inglese hanno ancora le chiavi (e i nomi di stato) italiani. Qui
/// diventano quelli nuovi, cosi il codice legge solo i nomi nuovi; la scrittura usa direttamente i nomi nuovi e il file migra al primo salvataggio.
/// La mappa e src/legacy-keys.json, la stessa della versione PowerShell (generata dal dizionario di tools/rename): un posto solo.
/// Le chiavi si leggono senza distinguere le maiuscole, come Get-Field in PowerShell.
/// </summary>
public sealed class LegacyKeys
{
    private readonly IReadOnlyDictionary<string, string> _keys;
    private readonly IReadOnlyDictionary<string, string> _values;

    public LegacyKeys(IReadOnlyDictionary<string, string> keys, IReadOnlyDictionary<string, string> values) { _keys = keys; _values = values; }

    public static readonly LegacyKeys Empty = new(new Dictionary<string, string>(), new Dictionary<string, string>());

    /// <summary>La mappa usata da chi non ne riceve una: la imposta il caricamento della configurazione (SuiteConfig.Load).</summary>
    public static LegacyKeys Current { get; set; } = Empty;

    public int KeyCount => _keys.Count;

    /// <summary>legacy-keys.json: { "keys": { vecchio: nuovo }, "values": { vecchio: nuovo } }, sensibile alle maiuscole.</summary>
    public static LegacyKeys Parse(string json)
    {
        // JsonDocument e non JsonNode: le chiavi che differiscono solo per le maiuscole (inCorso e InCorso) sono voci distinte
        using var doc = JsonDocument.Parse(json.TrimStart('﻿'));
        Dictionary<string, string> Section(string name)
        {
            var d = new Dictionary<string, string>(StringComparer.Ordinal);
            if (doc.RootElement.TryGetProperty(name, out var e))
                foreach (var p in e.EnumerateObject()) d[p.Name] = p.Value.GetString() ?? p.Name;
            return d;
        }
        return new LegacyKeys(Section("keys"), Section("values"));
    }

    public static readonly JsonNodeOptions CaseInsensitive = new() { PropertyNameCaseInsensitive = true };

    /// <summary>Un JSON letto da un file nostro: chiavi lette senza distinguere le maiuscole e convertite ai nomi nuovi.</summary>
    public JsonNode? ParseStored(string text) => Convert(JsonNode.Parse(text.TrimStart('﻿'), CaseInsensitive));

    /// <summary>
    /// Le chiavi vecchie (a qualunque profondita) diventano nuove; una stringa che e esattamente un nome di stato vecchio diventa quello nuovo.
    /// Se un oggetto ha gia la chiave nuova, la vecchia si scarta.
    /// </summary>
    public JsonNode? Convert(JsonNode? node)
    {
        switch (node)
        {
            case null: return null;
            case JsonObject o:
            {
                var result = new JsonObject(CaseInsensitive);
                var names = o.Select(kv => kv.Key).ToHashSet(StringComparer.OrdinalIgnoreCase);
                foreach (var (k, v) in o)
                {
                    var n = _keys.TryGetValue(k, out var x) ? x : k;
                    if (n != k && names.Contains(n)) continue;
                    if (result.ContainsKey(n)) continue;
                    result[n] = Convert(v?.DeepClone());
                }
                return result;
            }
            case JsonArray a: return new JsonArray(a.Select(i => Convert(i?.DeepClone())).ToArray());
            case JsonValue v when v.TryGetValue<string>(out var s) && _values.TryGetValue(s, out var nv): return JsonValue.Create(nv);
            default: return node.DeepClone();
        }
    }

    /// <summary>Il nome nuovo di una chiave (o la chiave stessa).</summary>
    public string Key(string old) => _keys.TryGetValue(old, out var n) ? n : old;
}
