#!/bin/zsh
# Changes as the record of work (SIDE_RFC_CHANGES_LEDGER.md, phase 2). A stand-in session (the
# real hook, as Claude Code would run it) is asked for a change, tests it and commits it; someone
# commits outside any session; a second session edits through a shell command and runs nothing.
# Changes lists the three under a sentence, newest first; one opens as a page with its diff; and
# what was there when you last looked sits under "Seen up to here".
#
#   SIDE_UIT=/tmp/side-uit-ledger scripts/uitest/uitest.sh build && SIDE_UIT=/tmp/side-uit-ledger scripts/uitest/check-changes-ledger.sh
set -uo pipefail
U=$(dirname "$0")/uitest.sh
ROOT=${SIDE_UIT:-/tmp/side-uit}
OUT=$ROOT/check-changes-ledger
rm -rf $OUT; mkdir -p $OUT
failures=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1 (${3:-})"; failures=$((failures + 1)); fi; }
block() { $U post $1; sleep 0.8; awk -v a="[$2]" -v b="[$2-end]" '$0==a{block=""; on=1; next} $0==b{on=0} on{block=block $0 "\n"} END{printf "%s", block}' $ROOT/side.log; }
ledger() { block ledger-dump ledger; }
page() { block ledger-page ledger-page; }

NAME=${${ROOT:t}#side-uit}; NAME=${NAME#-}; NAME=${NAME//[^A-Za-z0-9]/}
BUNDLE=com.shahi.side.uitest${NAME:+.$NAME}
$U quit 2>/dev/null
defaults write $BUNDLE changes.ledger -bool YES
defaults delete $BUNDLE changes.seen 2>/dev/null

P=$ROOT/fixtures/changes-ledger
rm -rf $P; mkdir -p $P/Sources && cd $P && git init -q -b main && printf 'hi\n' > README.md && printf 'func login() {\n  send()\n}\n' > Sources/Login.swift \
  && git add -A && git -c user.email=t@t -c user.name=t commit -qm init && cd - > /dev/null

$U launch $P; sleep 2
$U post "window-size 1280 800" "appearance light"; sleep 1
$U post hooks-dump; sleep 0.6
INBOX=$(grep '^\[hooks\]' $ROOT/side.log | tail -1 | sed 's/.*inbox=\([^ ]*\).*/\1/')
HOOK=$(dirname "$0")/../../SIDE/side-hook
send() { print -rn "$1" | SIDE_HOOKS_DIR=$INBOX perl -e 'open(my $h, "|-", "/bin/sh", $ARGV[0], "claude"); print $h <STDIN>; close $h' $HOOK; }
# Read now: a request's snapshot is the folder as Side finds it when it reads the request.
read_hooks() { sleep 0.3; $U post hooks-read; sleep 1; }
event() { send "{\"hook_event_name\":\"$1\",\"session_id\":\"$2\",\"cwd\":\"$P\"${3:+,$3}}"; }

perl -e 'sleep 600' &
STAND_IN=$!

# One: asked, edited, tested, then committed on a second request.
event UserPromptSubmit lg-1 '"prompt":"Retry the login twice before giving up"'; read_hooks
printf 'func login() {\n  retry(2)\n  send()\n}\n' > $P/Sources/Login.swift
event PostToolUse lg-1 "\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"$P/Sources/Login.swift\",\"content\":\"x\"}"
event PostToolUse lg-1 '"tool_name":"Bash","tool_input":{"command":"swift test"},"duration_ms":1200'
event Stop lg-1; read_hooks
event UserPromptSubmit lg-1 '"prompt":"Yes, commit it"'; read_hooks
git -C $P add -A && git -C $P -c user.email=t@t -c user.name=t commit -qm "Login retries twice: it gave up after one failure, and a dropped connection signed people out"
event PostToolUse lg-1 '"tool_name":"Bash","tool_input":{"command":"git add -A && git commit -qF msg.txt"},"duration_ms":1500'
event Stop lg-1; read_hooks

# Two: a commit no session made, well clear of the one above.
sleep 5
printf 'hi\nv2\n' > $P/README.md
git -C $P -c user.email=d@d -c user.name=Dana commit -qam "Bump the version"
sleep 3

# Three: another session, editing through a shell command (no edit event), running nothing.
event UserPromptSubmit lg-2 '"prompt":"Add a logout helper beside the login one"'; read_hooks
printf 'func logout() {\n  clear()\n}\n' > $P/Sources/Logout.swift
event PostToolUse lg-2 '"tool_name":"Bash","tool_input":{"command":"python3 generate.py"},"duration_ms":10'
event Stop lg-2; read_hooks

$U post "stage review"; sleep 3
l=$(ledger); echo "$l" | sed 's/^/     /'
check "a sentence says what's there" '[[ $(echo "$l" | sed -n 1p) == "3 changes from 2 sessions. 1 was tested after its last edit; 1 ran nothing." ]]' "$l"
check "newest first: the change in progress, found by its snapshots" '[[ $(echo "$l" | sed -n 2p) == "Add a logout helper beside the login one | In progress · Nothing was run | +3 −0" ]]' "$l"
check "then the commit no session made" '[[ $(echo "$l" | sed -n 3p) == "Bump the version | By commit only | +1 −0" ]]' "$l"
check "then the committed change, by its commit's title, with its tests" '[[ $(echo "$l" | sed -n 4p) == "Login retries twice | Tested | +1 −0" ]]' "$l"
$U shot $OUT/list.png > /dev/null

$U post "ledger-open 2"; sleep 1
p=$(page); echo "$p" | sed 's/^/     /'
check "the page: both requests" '[[ $p == *"> Retry the login twice before giving up"*"> Yes, commit it"* ]]' "$p"
check "the page: what it says it did" '[[ $p == *"It gave up after one failure, and a dropped connection signed people out"* ]]' "$p"
check "the page: evidence, said literally" '[[ $p == *"Tests: 1 run; it succeeded at "*"(swift test)"* ]]' "$p"
check "the page: its footprint" '[[ $p == *"Sources: Login.swift"* ]]' "$p"
$U shot $OUT/page.png > /dev/null
$U post "ledger-mode diff"; sleep 2
p=$(page)
check "its diff, one switch away" '[[ $p == "diff files=1" ]]' "$p"
$U shot $OUT/diff.png > /dev/null
$U post "ledger-open 0"; sleep 1
p=$(page); echo "$p" | sed 's/^/     /'
check "a change in progress: nothing was run, and the file a shell command made" '[[ $p == *"Nothing was run: no test, build or check."*"Sources: Logout.swift"* ]]' "$p"
$U shot $OUT/in-progress.png > /dev/null
$U post "ledger-mode diff"; sleep 2
check "its diff, between its snapshots" '[[ $(page) == "diff files=1" ]]' "$(page)"
$U post "ledger-open back"; sleep 0.5

# Leaving the stage is having looked.
$U post "stage make"; sleep 1
$U post "stage review"; sleep 2
l=$(ledger)
check "nothing new after looking" '[[ $(echo "$l" | sed -n 1p) == "Nothing new since you last looked." ]]' "$l"
sleep 1
event UserPromptSubmit lg-2 '"prompt":"And call it on sign-out"'; read_hooks
printf 'func logout() {\n  clear()\n  notify()\n}\n' > $P/Sources/Logout.swift
event Stop lg-2; read_hooks
$U post ledger-reload; sleep 2
l=$(ledger); echo "$l" | sed 's/^/     /'
check "what came after is new" '[[ $(echo "$l" | sed -n 1p) == "Since you last looked: 1 change from 1 session. 1 ran nothing." ]]' "$l"
check "and the rest sits under the seen line" '[[ $(echo "$l" | sed -n 3p) == "(seen)" ]]' "$l"
$U shot $OUT/seen.png > /dev/null
$U post "appearance dark"; sleep 1
$U shot $OUT/seen-dark.png > /dev/null
$U post "ledger-open 2"; sleep 1
$U shot $OUT/page-dark.png > /dev/null

check "nothing of Side's in the repository's refs" '[[ $(git -C $P for-each-ref | wc -l | tr -d " ") == 1 ]]' "$(git -C $P for-each-ref)"
kill $STAND_IN 2>/dev/null
$U quit
defaults delete $BUNDLE changes.ledger 2>/dev/null
echo "$failures failed; shots in $OUT"
exit $failures
