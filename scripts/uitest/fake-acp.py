# A stand-in for Claude Code's ACP adapter, for UI checks (never the owner's real agent). It
# lists the chats fake `claude` is running (their <config>/sessions files) and one older chat,
# replays any chat it's asked to load, and answers prompts with a line and a plan.
#
#   python3 fake-acp.py <claude config dir>
import json, os, sys, glob, time

config = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/.claude")
def send(m): sys.stdout.write(json.dumps(m) + "\n"); sys.stdout.flush()
def up(sid, u): send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": sid, "update": u}})
def text(sid, kind, t): up(sid, {"sessionUpdate": kind, "content": {"type": "text", "text": t}})
def plan(sid, done):
    up(sid, {"sessionUpdate": "plan", "entries": [
        {"content": "Read the pill", "status": "completed", "priority": "high"},
        {"content": "Fix its width", "status": "completed" if done else "in_progress", "priority": "high"},
        {"content": "Check it on screen", "status": "pending", "priority": "medium"}]})
# As Claude Code reports them: models with a line each, a mode, an effort.
options = [{"id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "standin",
            "options": [{"value": "standin", "name": "Stand-in", "description": "The stand-in agent's default"},
                        {"value": "opus", "name": "Opus", "description": "Most capable, for complex work"},
                        {"value": "sonnet", "name": "Sonnet", "description": "Fast and capable, for everyday tasks"},
                        {"value": "haiku", "name": "Haiku", "description": "Fastest, for quick answers"}]},
           {"id": "mode", "name": "Mode", "category": "mode", "type": "select", "currentValue": "default",
            "options": [{"value": "default", "name": "Ask", "description": "Asks before each edit and command"},
                        {"value": "plan", "name": "Plan", "description": "Plans first, changes nothing"},
                        {"value": "auto", "name": "Auto", "description": "Edits and runs without asking"}]},
           {"id": "effort", "name": "Effort", "category": "effort", "type": "select", "currentValue": "medium",
            "options": [{"value": "low", "name": "Low"}, {"value": "medium", "name": "Medium"}, {"value": "high", "name": "High"}]}]
# FAKE_ACP_MODELS=n: n more models, as OpenCode lists every provider's (the picker's list scrolls).
for n in range(int(os.environ.get("FAKE_ACP_MODELS", "0"))):
    options[0]["options"].append({"value": f"provider-{n // 8}/model-{n}", "name": f"provider-{n // 8}/model-{n}", "description": "A provider's model"})
count = [0]
folders = {}
asking = [None]
caps = [{}]
prompted = {}
CONTEXT_REPORT = '## Context Usage\n\n**Model:** claude-opus-5-5  \n**Tokens:** 46.8k / 1m (5%)\n\n### Estimated usage by category\n\n| Category | Tokens | Percentage |\n|----------|--------|------------|\n| System prompt | 2.8k | 0.3% |\n| System tools | 1.9k | 0.2% |\n| MCP tools | 703 | 0.1% |\n| MCP server instructions | 3.7k | 0.4% |\n| MCP tools (deferred) | 186.4k | 18.6% |\n| System tools (deferred) | 19.4k | 1.9% |\n| Custom agents | 691 | 0.1% |\n| Memory files | 3.5k | 0.3% |\n| Skills | 9.9k | 1.0% |\n| Messages | 23.7k | 2.4% |\n| Free space | 920.2k | 92.0% |\n| Autocompact buffer | 33k | 3.3% |\n\n### MCP Tools\n\n| Tool | Server | Tokens |\n|------|--------|--------|\n| mcp__notes__search | notes | 1.1k |\n| mcp__notes__read | notes | 541 |\n| mcp__crm__find\\_contact | crm | 2.3k |\n\n### Custom Agents\n\n| Agent Type | Source | Tokens |\n|------------|--------|--------|\n| reviewer | User | 120 |\n\n### Skills\n\n| Skill | Source | Tokens |\n|-------|--------|--------|\n| pdf | Plugin | 300 |\n| slides | Plugin | 1.2k |'
USAGE_REPORT = "## Usage\n\n> Claude team subscription usage\n\n### Limits\n\n**5-hour limit** — **13%** · Resets Dec 7, 3:19 AM EST\n\n`███░░░░░░░░░░░░░░░░░`\n\n**Weekly · all models** — **38%** · Resets Dec 7, 9:59 AM EST\n\n`████████░░░░░░░░░░░░`\n\n**Weekly · Fable** — **96%**\n\n`███████████████████░`\n\n---\n\n### This session\n\n| Cost | API time | Active |\n|:--|:--|:--|\n| $0.00 | 0s | 12m 38s |\n\n| Breakdown | Tokens |\n|:--|--:|\n| Input | 0 |\n| Output | 0 |\n| Cache read | 0 |\n| Cache write | 0 |\n\n---\n\n### What’s using your limits?\n\n> Approximate, overlapping measures · this machine only · excludes claude.ai\n\n**Last 24h** · 519 requests · 8 sessions\n\n- **85%** Start fresh when you switch tasks · run /clear\n- **18%** Turn off MCP servers you don't use · 20k tokens per request\n\n**Last 7d** · 3144 requests · 32 sessions\n\n- **93%** Review sessions active over many hours"
waiting = [None]
for line in sys.stdin:
    m = json.loads(line); meth = m.get("method"); p = m.get("params", {})
    if meth is None and m.get("id") == 9001 and asking[0]:
        sid, prompt = asking[0]; asking[0] = None
        text(sid, "agent_message_chunk", "told " + m.get("result", {}).get("outcome", {}).get("optionId", "-"))
        send({"jsonrpc": "2.0", "id": prompt, "result": {"stopReason": "end_turn"}})
        continue
    if meth is None and m.get("id") == 9002 and asking[0]:
        # The answer to ASK's question: said back, and the turn ends.
        sid, prompt = asking[0]; asking[0] = None
        result = m.get("result", {})
        # As Claude Code would: on with the work, in its own words (the raw answer goes to the log).
        sys.stderr.write("fake-acp answer: " + json.dumps(result, sort_keys=True) + "\n")
        text(sid, "agent_message_chunk", "Thanks. Setting up the cache with those choices." if result.get("action") == "accept" else "No problem, I'll pick sensible defaults.")
        send({"jsonrpc": "2.0", "id": prompt, "result": {"stopReason": "end_turn"}})
        continue
    # A WAIT turn ends when it's cancelled (Stop) or steered (it answers, then ends).
    if meth == "session/cancel" and waiting[0]:
        send({"jsonrpc": "2.0", "id": waiting[0][1], "result": {"stopReason": "cancelled"}}); waiting[0] = None
        continue
    if meth == "_session/steering":
        said = "".join(block.get("text", "") for block in p.get("prompt", []))
        if not waiting[0]:
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"outcome": "promptRequired"}})
            continue
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"outcome": "injected"}})
        sid, prompt = waiting[0]; waiting[0] = None
        text(sid, "agent_message_chunk", "Heard: " + said)
        send({"jsonrpc": "2.0", "id": prompt, "result": {"stopReason": "end_turn"}})
        continue
    if "id" not in m or meth is None: continue
    if meth == "initialize":
        caps[0] = p.get("clientCapabilities", {})
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True, "sessionCapabilities": {"list": {}, "close": {}, "fork": {}}, "promptCapabilities": {"image": True}}, "_meta": {"steering": {"supported": True}}}})
    elif meth == "session/new":
        count[0] += 1
        sid = "agent-%d-%d" % (os.getpid(), count[0])
        folders[sid] = p.get("cwd")
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"sessionId": sid, "configOptions": options}})
        # FAKE_ACP_REMOTE_CONTROL=1: as Claude Code with Remote Control on, outside any turn.
        if os.environ.get("FAKE_ACP_REMOTE_CONTROL"):
            text(sid, "agent_message_chunk", "\n\n> **Remote Control connected:** Continue this session from claude.ai/code or the Claude mobile app: https://claude.ai/code/session_x\n> Run /remote-control off to disconnect.\n\n")
        # Claude Code's own commands, as claude-agent-acp lists them once a session is open.
        up(sid, {"sessionUpdate": "available_commands_update", "availableCommands": [
            {"name": "compact", "description": "Clear conversation history but keep a summary in context", "input": {"hint": "<optional custom summarization instructions>"}},
            {"name": "context", "description": "Visualize current context usage"},
            {"name": "review", "description": "Review a pull request", "input": {"hint": "[pr-number]"}},
            {"name": "mcp", "description": "Manage MCP servers"},
            {"name": "mcp:github:pr", "description": "Summarize a pull request (MCP)"}]})
    elif meth == "session/list":
        sessions = [{"sessionId": "earlier-chat", "cwd": p.get("cwd"), "title": "Earlier chat about the docs", "updatedAt": "2026-11-01T09:00:00.000Z"}]
        for path in glob.glob(os.path.join(config, "sessions", "*.json")):
            try:
                record = json.load(open(path)); sid = record["sessionId"]
                os.kill(record["pid"], 0)  # a fake claude that's gone left its file behind
            except Exception: continue
            sessions.append({"sessionId": sid, "cwd": p.get("cwd"), "title": "Fix the pill's width", "updatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(os.path.getmtime(path)))})
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"sessions": sessions}})
    elif meth == "session/load":
        sid = p["sessionId"]
        folders[sid] = p.get("cwd")
        text(sid, "user_message_chunk", "The track pill is too wide. Fix its width.")
        text(sid, "agent_thought_chunk", "Looking at TrackPill.swift")
        up(sid, {"sessionUpdate": "tool_call", "toolCallId": "t1", "title": "Read TrackPill.swift", "kind": "read", "status": "completed"})
        plan(sid, False)
        text(sid, "agent_message_chunk", "The pill measured its title twice. I've made it measure once.")
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"configOptions": options}})
    elif meth == "session/close":
        send({"jsonrpc": "2.0", "id": m["id"], "result": {}})
    elif meth == "session/set_config_option":
        for option in options:
            if option["id"] == p.get("configId"): option["currentValue"] = p.get("value")
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"configOptions": options}})
    elif meth == "session/fork":
        # A copy of the conversation before the cursor, as Claude Code forks to edit a message.
        count[0] += 1
        fork = "fork-%d-%d" % (os.getpid(), count[0])
        folders[fork] = p.get("cwd")
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"sessionId": fork, "configOptions": options}})
    elif meth == "session/prompt":
        sid = p["sessionId"]
        # The position before each prompt but a session's first, as Claude Code announces it.
        if "cursors" in caps[0].get("session", {}) and prompted.get(sid, 0) > 0:
            up(sid, {"sessionUpdate": "cursor_update", "cursorId": "%s#%d" % (sid, prompted[sid]), "capabilities": {"fork": {}},
                     "anchor": {"type": "agent_message", "messageId": "m", "position": "after"}})
        prompted[sid] = prompted.get(sid, 0) + 1
        said = "".join(block.get("text", "") for block in p.get("prompt", []))
        images = [b for b in p.get("prompt", []) if b.get("type") == "image"]
        if images:
            text(sid, "agent_message_chunk", "Saw %d image%s: %s." % (len(images), "" if len(images) == 1 else "s", ", ".join(b["mimeType"] for b in images)))
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
            continue
        if "FAIL" in said:
            send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32000, "message": "The stand-in failed on purpose."}})
            continue
        if "REPLAY" in said and os.environ.get("FAKE_ACP_REPLAY"):
            # A real agent's turn, recorded at the adapter (a JSON list of its messages, each with
            # "_t", seconds since the prompt), played back with its timing.
            last = None
            started = set()
            for rec in json.load(open(os.environ["FAKE_ACP_REPLAY"])):
                if rec.get("method") != "session/update": continue
                if last is not None: time.sleep(max(0, rec.get("_t", last) - last))
                last = rec.get("_t", last)
                u = rec["params"]["update"]
                # A command it ran in the background (a server) runs for real, under this process.
                cmd = (u.get("rawInput") or {}).get("command") if (u.get("rawInput") or {}).get("run_in_background") else None
                if cmd and cmd not in started:
                    started.add(cmd)
                    import subprocess
                    subprocess.Popen(cmd, shell=True, cwd=folders.get(sid) or ".", stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                up(sid, u)
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
            continue
        if "WIDE" in said:
            # A diagram drawn in text characters, wider than the bubble, and code that fits.
            row = "  ".join("+--------------+" for _ in range(6))
            names = "  ".join("| /page-%d      |" % n for n in range(6))
            reply = ("The pages:\n\n```\n" + row + "\n" + names + "\n" + row + "\n```\n\nAnd the fix:\n\n```swift\nlet width = ceil(title.width)\n```\n\nThat's all.")
            text(sid, "agent_message_chunk", reply)
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
            continue
        if "RICH" in said:
            folder = folders.get(sid) or "."
            with open(os.path.join(folder, "chart.svg"), "w") as f:
                f.write('<svg xmlns="http://www.w3.org/2000/svg" width="200" height="60"><rect width="200" height="60" rx="8" fill="#3b82f6"/><text x="16" y="36" fill="white" font-size="18">chart.svg</text></svg>')
            diagram = "graph TD\n  A[Track pill] --> B{Too wide?}\n  B -->|yes| C[Measure once]\n  B -->|no| D[Done]" if "BAD" not in said else "graph TD\n  A[Track pill --> "
            reply = ("Here is how the pill decides its width:\n\n```mermaid\n" + diagram + "\n```\n\nTimings, before and after:\n\n```csv\nsurface,before ms,after ms\nTrack pill,12,3\nStage bar,8,8\n\"Tabs, wide\",30,9\n```\n\n| File | Lines |\n|---|---:|\n| TrackPill.swift | 40 |\n| ChromeHost.swift | 12 |\n\n```svg\n<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"120\" height=\"40\"><circle cx=\"20\" cy=\"20\" r=\"16\" fill=\"teal\"/></svg>\n```\n\n![The chart](chart.svg)\n\nThat's all.")
            if "SLOW" in said:
                # Streamed: each block is drawn as soon as it's finished, while the rest arrives.
                for at in range(0, len(reply), 40):
                    text(sid, "agent_message_chunk", reply[at:at + 40]); time.sleep(0.25)
            else:
                text(sid, "agent_message_chunk", reply)
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
            continue
        if "CMD" in said:
            # A read, a command printing for two seconds, then the answer.
            folder = folders.get(sid) or "."
            up(sid, {"sessionUpdate": "tool_call", "toolCallId": "r1", "title": "Read README.md", "kind": "read", "status": "completed", "locations": [{"path": os.path.join(folder, "README.md")}]})
            up(sid, {"sessionUpdate": "tool_call", "toolCallId": "c1", "title": "swift test", "kind": "execute", "status": "in_progress", "rawInput": {"command": "swift test"}})
            for i in range(8):
                time.sleep(0.25)
                up(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "c1", "_meta": {"terminal_output_delta": {"data": "Test Case %d passed\n" % i}}})
            # BADCMD: the command exits 1.
            bad = "BADCMD" in said
            up(sid, {"sessionUpdate": "tool_call_update", "toolCallId": "c1", "status": "failed" if bad else "completed", "_meta": {"terminal_exit": {"exit_code": 1 if bad else 0}}})
            text(sid, "agent_message_chunk", "One test fails." if bad else "All eight tests pass.")
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
            continue
        if "STEADY" in said:
            # A steady stream at a Claude-like rate: 4 characters every 15 ms, for 6 s.
            words = "The pill measured its title with the bold font, then laid it out with the regular one. "
            reply = (words * 20)[:1600]
            for at in range(0, len(reply), 4):
                text(sid, "agent_message_chunk", reply[at:at + 4]); time.sleep(0.015)
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
            continue
        if "STREAM" in said:
            # A formatted reply arriving as a network delivers it: uneven lumps, uneven gaps.
            reply = ("Here's what changed in the **track pill**:\n\n"
                     "- `TrackPill` measures its title once\n- `ChromeHost` no longer asks it twice\n\n"
                     "## Why it was wide\n\nThe pill measured its title with the bold font, then laid it out "
                     "with the regular one, so it kept the wider of the two.\n\n"
                     "```swift\nlet width = title.size(withAttributes: [.font: font]).width\n\nreturn ceil(width) + padding\n```\n\n"
                     "That's all; the stage bar is unchanged.")
            sizes = [3, 40, 7, 120, 12, 60, 2, 90, 30, 150, 25, 80]
            at = 0
            for i in range(1000):
                if at >= len(reply): break
                n = sizes[i % len(sizes)]
                text(sid, "agent_message_chunk", reply[at:at + n]); at += n
                time.sleep([0.02, 0.15, 0.05, 0.3][i % 4])
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
            continue
        if "WAIT" in said:
            waiting[0] = (sid, m["id"])
            text(sid, "agent_message_chunk", "Working on it…")
            continue
        if "PERMIT" in said:
            # Asks before an edit; the answer comes back as its reply (below), which ends the turn.
            asking[0] = (sid, m["id"])
            up(sid, {"sessionUpdate": "tool_call", "toolCallId": "p1", "title": "Edit NOTES.md", "kind": "edit", "status": "pending"})
            send({"jsonrpc": "2.0", "id": 9001, "method": "session/request_permission", "params": {"sessionId": sid, "toolCall": {"toolCallId": "p1", "title": "Edit NOTES.md"},
                  "options": [{"optionId": "always", "name": "Always Allow", "kind": "allow_always"}, {"optionId": "yes", "name": "Allow", "kind": "allow_once"}, {"optionId": "no", "name": "Reject", "kind": "reject_once"}]}})
            continue
        if "ASK" in said and "elicitation" in str(caps[0]):
            # Claude Code's AskUserQuestion, as claude-agent-acp sends it.
            asking[0] = (sid, m["id"])
            text(sid, "agent_message_chunk", "A couple of questions first.")
            send({"jsonrpc": "2.0", "id": 9002, "method": "elicitation/create", "params": {"mode": "form", "sessionId": sid, "toolCallId": "q1",
                  "message": "Please answer the following questions.", "requestedSchema": {"type": "object", "properties": {
                    "question_0": {"type": "string", "title": "Database", "description": "Which database should the cache use?",
                                   "oneOf": [{"const": "Postgres", "title": "Postgres", "description": "Already running in production"},
                                             {"const": "SQLite", "title": "SQLite", "description": "One file, nothing to run"}]},
                    "question_0_custom": {"type": "string", "title": "Other"},
                    "question_1": {"type": "array", "title": "Extras", "description": "Which extras should it have?",
                                   "items": {"anyOf": [{"const": "Metrics", "title": "Metrics"}, {"const": "Expiry", "title": "Expiry"}]}},
                    "question_1_custom": {"type": "string", "title": "Other"}}}}})
            continue
        if "CONTEXT" in said or "USAGE" in said:
            # Claude Code's /context (sent twice, as two messages, as claude-agent-acp 0.114.0
            # passes it on) and /usage, as the adapter writes them.
            if "CONTEXT" in said:
                for mid in ("ctx-1", "ctx-2"):
                    up(sid, {"sessionUpdate": "agent_message_chunk", "messageId": mid, "content": {"type": "text", "text": CONTEXT_REPORT}})
            else:
                up(sid, {"sessionUpdate": "agent_message_chunk", "messageId": "use-1", "content": {"type": "text", "text": USAGE_REPORT}})
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
            continue
        if "TOOLS" in said:
            # Reads in a row, searches in a row, an edit, and a read that fails.
            folder = folders.get(sid) or "."
            def tool(tid, kind, title, path=None, line=None, result="Done", status="completed", diff=None):
                loc = [{"path": os.path.join(folder, path), **({"line": line} if line else {})}] if path else []
                content = [{"type": "diff", "path": os.path.join(folder, path), "oldText": diff[0], "newText": diff[1]}] if diff else []
                up(sid, {"sessionUpdate": "tool_call", "toolCallId": tid, "title": title, "kind": kind, "status": "in_progress", "locations": [] if diff else loc, "content": content})
                time.sleep(0.15)
                up(sid, {"sessionUpdate": "tool_call_update", "toolCallId": tid, "status": status, "content": [{"type": "content", "content": {"type": "text", "text": result}}]})
            text(sid, "agent_message_chunk", "Looking at the project first.")
            tool("r1", "read", "Read README.md", "README.md", 1)
            tool("r2", "read", "Read chart.svg", "chart.svg")
            tool("r3", "read", "Read NOTES.md", "NOTES.md", 3)
            tool("r4", "read", "Read Missing.swift", "Missing.swift", result="File does not exist.", status="failed")
            tool("s1", "search", "grep \"pill\"", result="Found 2 files")
            tool("s2", "search", "Find **/*.swift", result="No files found")
            with open(os.path.join(folder, "NOTES.md"), "w") as f: f.write("# Notes\n\nThe pill measures once.\nIts width is the title's, at the bold weight.\n")
            tool("e1", "edit", "Edit NOTES.md", "NOTES.md", result="", diff=("The pill measures twice.\n", "The pill measures once.\nIts width is the title's, at the bold weight.\n"))
            text(sid, "agent_message_chunk", "\n\nDone looking.")
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
            continue
        if "LONG" in said:
            text(sid, "agent_message_chunk", "\n\n".join("Paragraph %d of a long answer, so the conversation scrolls." % i for i in range(40)))
            send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
            continue
        # Changes a file in the session's folder, as an agent's turn does: a checkpoint follows.
        if folders.get(sid):
            with open(os.path.join(folders[sid], "NOTES.md"), "a") as f: f.write("# Notes\n\nThe pill measures once.\n")
        plan(sid, True)
        text(sid, "agent_message_chunk", "Stand-in reply.")
        send({"jsonrpc": "2.0", "id": m["id"], "result": {"stopReason": "end_turn"}})
    else:
        send({"jsonrpc": "2.0", "id": m["id"], "error": {"code": -32601, "message": "not offered"}})
