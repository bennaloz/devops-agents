param([string]$Src = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path, [string]$Dst = "$env:TEMP\trial")
$ErrorActionPreference = 'Stop'
if (Test-Path $Dst) { Remove-Item $Dst -Recurse -Force }
New-Item -ItemType Directory $Dst | Out-Null
$files = git -C $Src ls-files
foreach ($f in $files) {
    $to = Join-Path $Dst $f
    New-Item -ItemType Directory (Split-Path $to -Parent) -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $Src $f) -Destination $to -Force
}
git -C $Dst init -q
git -C $Dst add -A
"copiati $($files.Count) file in $Dst (indice pronto, nessun commit: Invoke-Rename legge git ls-files)"
