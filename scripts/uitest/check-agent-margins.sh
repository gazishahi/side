#!/bin/zsh
# Agent's margins (SIDE_RFC_AGENT_MARGINS.md): beside the conversation on a wide window, what the
# agent is doing now (here, its plan), without moving the column; on a
# narrow window, no margin, and the column centred as before.
# Claude Code is a stand-in (fake-acp.py), never the real one.
#
#   scripts/uitest/uitest.sh build && scripts/uitest/check-agent-margins.sh
set -uo pipefail
U=$(dirname "$0")/uitest.sh
ROOT=${SIDE_UIT:-/tmp/side-uit}
OUT=$ROOT/check-agent-margins
rm -rf $OUT; mkdir -p $OUT
failures=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1 (${3:-})"; failures=$((failures + 1)); fi; }
margin() { $U post agent-margin-dump; sleep 1.2; awk '/^\[agent-margin\]$/{block=""; on=1; next} /^\[agent-margin-end\]$/{on=0} on{block=block $0 "\n"} END{printf "%s", block}' $ROOT/side.log; }
field() { margin | awk -v key="$1" '$1==key{ $1=""; sub(/^ /,""); print }' | tail -1; }

P=$ROOT/fixtures/agent-margins
rm -rf $P
mkdir -p $P && cd $P && git init -q -b main && echo "hello" > README.md && git add -A && git -c user.email=t@t -c user.name=t commit -qm init
cd - > /dev/null

$U launch $P; sleep 2
$U post "window-size 1440 900" "think-track claude-code"; sleep 4
$U post "stage think"; sleep 1
$U post "think-send Fix the pill"; sleep 5
m=$(margin)
check "shown on a wide window" '[[ $(field shown) == true && $(field visible) == true ]]' "$m"
check "the column stays centred" '[[ $(field column-x) == 290 ]]' "$m"
check "the agent's plan" '[[ $(echo $m | grep -c "^plan ") == 3 && $m == *"plan completed Fix its width"* ]]' "$m"
$U shot $OUT/wide.png > /dev/null

$U post "window-size 1100 760"; sleep 1.5
m=$(margin)
check "no margin on a narrow window" '[[ $(field shown) == false && $(field visible) == false ]]' "$m"
check "the column centred there too" '[[ $(field column-x) == 120 ]]' "$m"
$U shot $OUT/narrow.png > /dev/null

$U post "window-size 1440 900"; sleep 1.5
check "wide again: back" '[[ $(field visible) == true && $(field column-x) == 290 ]]' "$(margin)"

$U quit
echo "$failures failed; captures in $OUT"
exit $(( failures > 0 ))
