Set-StrictMode -Version Latest

# Il punto unico di lettura doppia: chi legge un dato che il programma stesso ha salvato (stato.json, impostazioni.json, i
# registri, pat-info.json...) lo legge da qui. Un file scritto prima della rinomina in inglese ha ancora le chiavi (e i nomi
# di stato) italiani: qui diventano quelli nuovi, cosi il codice legge sempre e solo i nomi nuovi. La scrittura non passa
# di qui: il codice scrive direttamente i nomi nuovi, e il file migra da solo al primo salvataggio.
# La mappa vecchio -> nuovo e src/legacy-keys.json, generata dal dizionario (tools/rename/Export-LegacyKeys.ps1): non si
# modifica a mano. Non entrano le chiavi di dati che non sono nostri (risposte di Azure DevOps, stream di Claude).

$script:LegacyKeysPath = Join-Path $PSScriptRoot 'legacy-keys.json'
$script:LegacyKeyMap = $null

# Per i test: una mappa diversa da quella spedita. Senza argomento torna a quella spedita.
function Set-LegacyKeyMapPath([string]$Path) {
    $script:LegacyKeysPath = if ($Path) { $Path } else { Join-Path $PSScriptRoot 'legacy-keys.json' }
    $script:LegacyKeyMap = $null
}

# @{ Keys = @{ vecchio = nuovo }; Values = @{ vecchio = nuovo } }; entrambe distinguono le maiuscole.
function Get-LegacyKeyMap {
    if ($null -eq $script:LegacyKeyMap) {
        $map = @{ Keys = [hashtable]::new([StringComparer]::Ordinal); Values = [hashtable]::new([StringComparer]::Ordinal) }
        if (Test-Path -LiteralPath $script:LegacyKeysPath) {
            # System.Text.Json: ConvertFrom-Json fonde le chiavi che differiscono solo per le maiuscole (inCorso e InCorso)
            $doc = [System.Text.Json.JsonDocument]::Parse((Get-Content -LiteralPath $script:LegacyKeysPath -Raw -Encoding UTF8))
            try {
                foreach ($section in 'Keys', 'Values') {
                    $element = [System.Text.Json.JsonElement]::new()
                    if ($doc.RootElement.TryGetProperty($section.ToLowerInvariant(), [ref]$element)) {
                        foreach ($p in $element.EnumerateObject()) { $map[$section][$p.Name] = $p.Value.GetString() }
                    }
                }
            }
            finally { $doc.Dispose() }
        }
        $script:LegacyKeyMap = $map
    }
    $script:LegacyKeyMap
}

# Le chiavi vecchie di un oggetto, di un dizionario o di una lista (a qualunque profondita) diventano nuove; una stringa che
# e esattamente un nome di stato vecchio diventa quello nuovo. Se un oggetto ha gia la chiave nuova, la vecchia si scarta.
# Il tipo non cambia: hashtable resta hashtable, oggetto resta oggetto.
function ConvertTo-CurrentKeys {
    [CmdletBinding()]
    param([AllowNull()]$InputObject, [hashtable]$KeyMap, [hashtable]$ValueMap)
    if ($null -eq $KeyMap -and $null -eq $ValueMap) { $m = Get-LegacyKeyMap; $KeyMap = $m.Keys; $ValueMap = $m.Values }
    if ($null -eq $KeyMap) { $KeyMap = @{} }
    if ($null -eq $ValueMap) { $ValueMap = @{} }
    if ($KeyMap.Count -eq 0 -and $ValueMap.Count -eq 0) { return $InputObject }
    $walk = {
        param($node)
        if ($null -eq $node) { return $null }
        if ($node -is [string]) { if ($ValueMap.ContainsKey($node)) { return $ValueMap[$node] } else { return $node } }
        if ($node -is [System.Collections.IDictionary]) {
            $out = if ($node -is [System.Collections.Specialized.OrderedDictionary]) { [ordered]@{} } else { @{} }
            foreach ($key in @($node.Keys)) {
                $new = if ($key -is [string] -and $KeyMap.ContainsKey($key)) { $KeyMap[$key] } else { $key }
                if ($new -ne $key -and $node.Contains($new)) { continue }
                $out[$new] = & $walk $node[$key]
            }
            return $out
        }
        if ($node -is [pscustomobject]) {
            $names = @($node.PSObject.Properties | ForEach-Object Name)
            $out = [ordered]@{}
            foreach ($name in $names) {
                $new = if ($KeyMap.ContainsKey($name)) { $KeyMap[$name] } else { $name }
                if ($new -ne $name -and $names -contains $new) { continue }
                $out[$new] = & $walk $node.PSObject.Properties[$name].Value
            }
            return [pscustomobject]$out
        }
        if ($node -is [System.Collections.IEnumerable]) {
            $list = [System.Collections.Generic.List[object]]::new()
            foreach ($item in $node) { $list.Add((& $walk $item)) }
            return , $list.ToArray()
        }
        $node
    }
    & $walk $InputObject
}

# ConvertFrom-Json di un dato salvato, con le chiavi gia nuove. Stessi parametri di ConvertFrom-Json che servono qui.
function ConvertFrom-StoredJson {
    [CmdletBinding()]
    param([Parameter(Mandatory, ValueFromPipeline)][AllowEmptyString()][string]$InputObject, [switch]$AsHashtable)
    process {
        $parsed = if ($AsHashtable) { ConvertFrom-Json -InputObject $InputObject -AsHashtable } else { ConvertFrom-Json -InputObject $InputObject }
        $current = ConvertTo-CurrentKeys $parsed
        # come ConvertFrom-Json: un array di primo livello esce un elemento alla volta
        if ($current -is [array]) { foreach ($item in $current) { $item } } else { $current }
    }
}

Export-ModuleMember -Function Set-LegacyKeyMapPath, Get-LegacyKeyMap, ConvertTo-CurrentKeys, ConvertFrom-StoredJson
