#!/bin/zsh
# Agent's margins (SIDE_RFC_AGENT_MARGINS.md): beside the conversation on a wide window, what the
# agent is doing now (here, its plan), and before it, the outline of the conversation (each
# message and what its turn changed, in place of checkpoint lines in the conversation), without
# moving the column; on a narrow window, the margins folded to glyphs that open them in a popover,
# the jump rail instead of the outline, and the column centred as before.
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
$U post "think-send Fix it again"; sleep 5
m=$(margin)
check "the outline: both messages" '[[ $(echo $m | grep -c "^outline message ") == 2 && $m == *"outline message 0 - Fix the pill"* ]]' "$m"
check "each turn's change under its message" '[[ $(echo $m | grep "^outline message " | grep -c "\[1 +") == 2 ]]' "$m"
check "the outline instead of the jump rail" '[[ $(field outline-visible) == true && $(field rail-shown) == false ]]' "$m"
check "the column stays put" '[[ $(field column-x) == 290 ]]' "$m"
$U shot $OUT/wide.png > /dev/null

$U post "window-size 1100 760"; sleep 1.5
m=$(margin)
check "no margin on a narrow window" '[[ $(field shown) == false && $(field visible) == false ]]' "$m"
check "the jump rail there instead" '[[ $(field outline-visible) == false && $(field rail-shown) == true ]]' "$m"
check "the column centred there too" '[[ $(field column-x) == 120 ]]' "$m"
check "folded to glyphs there" '[[ $(field glyphs-now) == *"Plan, 2 of 3 done"* && $(field glyphs-outline) == "2 messages | 2 changes" ]]' "$m"
$U shot $OUT/narrow.png > /dev/null
$U post "agent-margin-open outline"; sleep 1
m=$(margin)
check "the outline opens from its glyphs" '[[ $(field popover) == *"message 0 - Fix the pill [1 +3 -0]"* ]]' "$m"
$U post "snapshot-above $OUT/narrow-outline.png"; sleep 1
$U post "agent-margin-open now"; sleep 1
m=$(margin)
check "the now margin opens from its glyphs" '[[ $(field popover) == *"plan completed Fix its width"* ]]' "$m"
$U post "snapshot-above $OUT/narrow-now.png"; sleep 1

$U post "window-size 980 760"; sleep 1.5
m=$(margin)
check "too narrow even for glyphs" '[[ $(field glyphs-now) == hidden && $(field glyphs-outline) == hidden && $(field popover) == closed ]]' "$m"

$U post "window-size 1440 900"; sleep 1.5
m=$(margin)
check "wide again: back, no glyphs" '[[ $(field visible) == true && $(field outline-visible) == true && $(field column-x) == 290 && $(field glyphs-now) == hidden ]]' "$m"

$U quit
echo "$failures failed; captures in $OUT"
exit $(( failures > 0 ))
