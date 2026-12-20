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
defaults delete $BUNDLE changes.seen 2>/dev/null

P=$ROOT/fixtures/changes-ledger
rm -rf $P $P-remote.git; mkdir -p $P/Sources && cd $P && git init -q -b main && printf 'hi\n' > README.md && printf 'func login() {\n  send()\n}\n' > Sources/Login.swift \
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

# Acting on a change (phase 3): understood, ask, commit what's in progress, undo what's committed.
actions() { $U post ledger-actions; sleep 0.6; grep '^\[ledger-actions\]' $ROOT/side.log | tail -1; }
$U post "appearance light" "ledger-open back"; sleep 1
$U post "ledger-open 2"; sleep 1
a=$(actions)
check "a committed change: Ask, Undo, Mark Understood" '[[ $a == "[ledger-actions] Ask…, Undo…, Mark Understood" ]]' "$a"
$U shot $OUT/actions.png > /dev/null
$U post "ledger-act understood"; sleep 0.5
a=$(actions)
check "marked understood" '[[ $a == *"Understood ✓"* ]]' "$a"
$U post "ledger-act explain It retries the login twice before giving up"; sleep 0.5
a=$(actions)
check "explained back: your account, for its agent to correct" '[[ $a == *"asked copied: Here is what I understand your change “Login retries twice” to do: It retries the login twice before giving up"* ]]' "$a"
$U post "ledger-act ask Why two retries and not three?"; sleep 0.5
a=$(actions)
check "asked: for a session outside Side, copied and kept for it" '[[ $a == *"asked copied: About your change “Login retries twice” (Login.swift): Why two retries and not three?"* ]]' "$a"
$U post "ledger-open 1"; sleep 1
a=$(actions)
check "a commit no session made: still a second reading to ask for" '[[ $a == "[ledger-actions] Ask…, Undo…, Mark Understood"* ]]' "$a"
$U post "ledger-open 0"; sleep 1
a=$(actions)
check "a change in progress can be committed" '[[ $a == "[ledger-actions] Ask…, Undo…, Commit…, Mark Understood"* ]]' "$a"
$U post "ledger-act commit Add a logout helper"; sleep 3
check "committed, with only its file" '[[ $(git -C $P log -1 --format=%s) == "Add a logout helper" && $(git -C $P show --name-only --format= HEAD) == "Sources/Logout.swift" ]]' "$(git -C $P log -1 --stat)"
l=$(ledger); echo "$l" | sed 's/^/     /'
check "it's the same change, now committed, and the tick shows on the one understood" '[[ $(echo "$l" | sed -n 2p) == "Add a logout helper | Nothing was run | +4 −0" && $l == *"Login retries twice | Tested | +1 −0 | understood"* && $(echo "$l" | grep -c "|") == 3 ]]' "$l"
$U shot $OUT/understood.png > /dev/null
$U post "ledger-open 2"; sleep 1
$U post "ledger-act undo"; sleep 3
check "undone by a new commit; nothing rewritten" '[[ $(git -C $P log -1 --format=%s) == "Revert \"Login retries twice: "* && $(cat $P/Sources/Login.swift) != *retry* && $(git -C $P rev-list --count HEAD) == 5 ]]' "$(git -C $P log --oneline)"
l=$(ledger); echo "$l" | sed 's/^/     /'
check "and the revert is listed" '[[ $(echo "$l" | sed -n 2p) == "Revert “Login retries twice” | By commit only | +0 −1" ]]' "$l"
a=$(actions)
check "nothing was refused" '[[ $a != *"refused"* ]]' "$a"

# Pushing (phase 3): the line says what would leave and which of it nobody checked.
$U post "ledger-open back"; sleep 0.5
rm -rf $P-remote.git; git init -q --bare $P-remote.git
git -C $P remote add origin $P-remote.git
git -C $P push -q origin "$(git -C $P rev-list --max-parents=0 HEAD):refs/heads/main"
git -C $P fetch -q origin
$U post ledger-reload; sleep 2
l=$(ledger); echo "$l" | sed 's/^/     /'
check "what a push would publish, and what nobody checked" '[[ $(echo "$l" | sed -n 2p) == "(push) 4 changes aren’t on origin yet. 1 was tested after its last edit; 1 ran nothing. You haven’t opened 1 that wasn’t tested. [Push…]" ]]' "$l"
w=$(block ledger-push ledger-push); echo "$w" | sed 's/^/     /'
check "its sheet names the change" '[[ $w == "Publishes 4 changes (4 commits) to $P-remote.git."*"• Add a logout helper (nothing was run)"* ]]' "$w"
$U shot $OUT/push.png > /dev/null
$U post "ledger-open 1"; sleep 1
$U post "ledger-open back"; sleep 0.5
l=$(ledger)
check "opened, it's no longer said" '[[ $(echo "$l" | sed -n 2p) == "(push) 4 changes aren’t on origin yet. 1 was tested after its last edit; 1 ran nothing. [Push…]" ]]' "$l"
$U post "ledger-act push"; sleep 3
l=$(ledger); echo "$l" | sed 's/^/     /'
check "pushed: the remote has the branch" '[[ $(git -C $P-remote.git rev-parse main) == $(git -C $P rev-parse HEAD) ]]' "$(git -C $P-remote.git log --oneline main)"
check "and the line says so" '[[ $(echo "$l" | sed -n 2p) == "(push) Pushed main to origin." ]]' "$l"
$U shot $OUT/pushed.png > /dev/null

# What's worth a look (phase 5): said as fact, on the row, the page and at the push.
mkdir -p $P/Tests && printf 'func testRetries() {\n}\nfunc testGivesUp() {\n}\n' > $P/Tests/LoginTests.swift
printf 'left-pad@1.3.0:\n' > $P/yarn.lock
git -C $P add -A && git -C $P -c user.email=d@d -c user.name=Dana commit -qm "Test the login"
sleep 5
event UserPromptSubmit lg-3 '"prompt":"Tidy the login tests"'; read_hooks
printf 'func testRetries() {\n}\n' > $P/Tests/LoginTests.swift
git -C $P -c user.email=t@t -c user.name=t commit -qam "Tidy the login tests: one covered the other, and the tests pass"
event PostToolUse lg-3 '"tool_name":"Bash","tool_input":{"command":"git commit -qam msg"},"duration_ms":1500'
event Stop lg-3 '"last_assistant_message":"Tidied and committed.\n\n- I left the retry test alone for now.\n- Everything else is as you asked."'; read_hooks
$U post ledger-reload; sleep 2
l=$(ledger); echo "$l" | sed 's/^/     /'
check "a row says what's worth a look" '[[ $l == *"Tidy the login tests | Nothing was run · says tests pass · removes tests | +0 −2"* ]]' "$l"
check "and the push line counts it" '[[ $l == *"(push) 2 changes aren’t on origin yet. 1 ran nothing. You haven’t opened 1 that wasn’t tested. [Push…]"* ]]' "$l"
$U shot $OUT/signals-list.png > /dev/null
$U post "ledger-open 0"; sleep 1
p=$(page); echo "$p" | sed 's/^/     /'
check "and quotes what it says it left" '[[ $p == *"> I left the retry test alone for now."* && $p != *"> Everything else"* ]]' "$p"
check "its page says each as a fact" '[[ $p == *"Its account: It says its tests pass; no test ran while it worked."*"Tests: It removes 1 test and adds none: 1 fewer than before. (testGivesUp)"* ]]' "$p"
$U shot $OUT/signals-page.png > /dev/null
# The hunks worth reading: what's mechanical is said, and comes last in the diff, folded.
$U post "ledger-open 1"; sleep 1
p=$(page); echo "$p" | sed 's/^/     /'
check "a page says how much is worth reading" '[[ $p == *"1 of 2 files is worth reading. The other is mechanical: 1 lockfile."* ]]' "$p"
$U post "ledger-mode diff"; sleep 2
p=$(page)
check "and its diff opens on that, the lockfile folded after it" '[[ $p == "diff files=2 folded=yarn.lock" ]]' "$p"
$U shot $OUT/reading-diff.png > /dev/null
$U post "ledger-mode brief"; sleep 0.5
$U shot $OUT/reading-page.png > /dev/null
$U post "ledger-open back"; sleep 0.5

# A second reading (phase 6): another session, started in a Terminal tab, told to change nothing.
$U post "ledger-open 1"; sleep 1
$U post "ledger-act second"; sleep 3
a=$(actions); echo "     ${a:0:330}"
check "a second reading is started in a tab of its own, told to change nothing" '[[ $a == *"asked started Echo: Read one change in this folder"*"Do not edit, stage or commit anything"* ]]' "$a"
r=$(grep -a -A2 '^\[ledger-actions\].*asked started Echo' $ROOT/side.log | tail -1)
check "and given the change by its commit" '[[ $r == "The change: “Test the login”. Its commit is "*": read it with git show." ]]' "$r"
$U shot $OUT/second-reading.png > /dev/null
$U post "stage review"; sleep 1
$U post "ledger-open back"; sleep 0.5

check "nothing of Side's in the repository's refs" '[[ $(git -C $P for-each-ref | grep -vc refs/remotes/origin/) == 1 ]]' "$(git -C $P for-each-ref)"
# A folder with no repository: Side keeps a history of its own for it, outside the folder; a
# change there is a session's work, and it can be taken back out.
Q=$ROOT/fixtures/changes-ledger-plain
rm -rf $Q $ROOT/hooks-home/side/Projects/changes-ledger-plain-*(N); mkdir -p $Q && printf 'one\ntwo\nthree\n' > $Q/notes.txt
$U launch $Q; sleep 2
$U post "window-size 1280 800" "appearance light" "stage review"; sleep 3
P=$Q
$U post hooks-dump; sleep 0.6
INBOX=$(grep '^\[hooks\]' $ROOT/side.log | tail -1 | sed 's/.*inbox=\([^ ]*\).*/\1/')
event UserPromptSubmit pl-1 '"prompt":"Shout the second line of the notes"'; read_hooks
printf 'one\nTWO\nthree\n' > $Q/notes.txt
event Stop pl-1; read_hooks
$U post ledger-reload; sleep 2
l=$(ledger); echo "$l" | sed 's/^/     /'
check "a plain folder's change is listed, not called in progress" '[[ $(echo "$l" | sed -n 2p) == "Shout the second line of the notes | Nothing was run | +1 −1" ]]' "$l"
$U post "ledger-open 0"; sleep 1
a=$(actions)
check "it can be asked about and undone, not committed" '[[ $a == "[ledger-actions] Ask…, Undo…, Mark Understood"* ]]' "$a"
$U shot $OUT/plain.png > /dev/null
$U post "ledger-mode diff"; sleep 2
check "its diff, from Side's history of the folder" '[[ $(page) == "diff files=1" ]]' "$(page)"
$U post "ledger-act undo"; sleep 3
check "undone: out of the file, and nothing written into the folder" '[[ $(cat $Q/notes.txt) == "one"$'"'"'\n'"'"'"two"$'"'"'\n'"'"'"three" && ! -e $Q/.git ]]' "$(cat $Q/notes.txt)"

kill $STAND_IN 2>/dev/null
$U quit
echo "$failures failed; shots in $OUT"
exit $failures
