#!/bin/bash
# copia, applica, patch manuali, suite; esito in $TEMP/tr/*.txt e riepilogo in stdout
S="$(cd "$(dirname "$0")" && pwd)"
SRC="$(cd "$S/../../.." && pwd -W)"
pwsh -NoProfile -File "$S/trial.ps1" -Src "$SRC" 2>&1 | tail -1
cd "$TEMP/trial" || exit 1
pwsh -NoProfile -Command "& ./tools/rename/Invoke-Rename.ps1 -CheckOnly | Select-Object -Last 1; & ./tools/rename/Export-LegacyKeys.ps1 -Root . ; & ./tools/rename/Invoke-Rename.ps1 -Kind function,parameter,variable,key,json-key,string,embedded-key -Apply" 2>&1 | tail -3
