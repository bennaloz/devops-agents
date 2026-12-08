S="$(cd "$(dirname "$0")" && pwd -W)"
list=$(printf "'%s'," "$@"); list="@(${list%,})"
for n in "$@"; do rm -f "$TEMP/tr/$n.txt"; done
pwsh -NoProfile -Command "& '$S/runtrial.ps1' -Only $list -Throttle 4" > /dev/null 2>&1
cd "$TEMP/tr"; for n in "$@"; do grep -h '^RESULT' $n.txt; done
