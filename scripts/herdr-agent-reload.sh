#!/usr/bin/env bash
# herdr-agent-reload.sh -- suspend and revive Claude agents in Herdr panes.
#
# WHY THIS EXISTS
#   Herdr 0.8.2 has no suspend/hibernate for agents: the only lifecycle verbs
#   are `agent start`, `pane close` and `pane release-agent`. But an idle Claude
#   costs ~190 MB resident, and Claude keeps its transcript on disk, which
#   outlives the process. So an agent can be exited to reclaim RAM and brought
#   back later into the same space/tab/pane with `claude --resume <id>`.
#
#   Herdr records which session belonged to which pane as `agent_session.value`
#   (populated by the Claude integration's SessionStart hook -- installed with
#   `herdr integration install claude`). This script reads it, persists it, and
#   uses it to revive.
#
#   `claude --continue` is NOT good enough: it picks the most recent session for
#   a DIRECTORY, and several panes here share one cwd. Reviving those with -c
#   would pull one conversation into every pane and strand the rest.
#
# TWO GOTCHAS THIS HANDLES (both found the hard way, do not "simplify" them away)
#   1. A pane's current cwd is NOT always where its session lived. Panes get
#      cd'd around after launch; w7:p7 reported /home/dcruza while its session
#      belonged to /tmp/acs-vlobby-review. `claude --resume <id>` only finds the
#      session from its own project directory, so revive cd's there first. The
#      true cwd is read out of the transcript itself, not guessed from the pane.
#   2. Claude's project-dir encoding replaces BOTH "/" and "." with "-", so
#      /home/dcruza/.herdr/worktrees/x encodes as
#      -home-dcruza--herdr-worktrees-x (note the double dash). Deriving the path
#      with only "/" replaced silently misses every worktree session.
#
# USAGE
#   herdr-agent-reload.sh save                  snapshot pane -> session mapping
#   herdr-agent-reload.sh prune                 drop rows whose pane is gone
#   herdr-agent-reload.sh reap --older-than=N [--max=M]
#                                               suspend agents with no human
#                                               turn in N days (max M per run)
#   herdr-agent-reload.sh install-hook          register the SessionStart hook
#   herdr-agent-reload.sh record                upsert one pane from a Claude
#                                               SessionStart hook (reads JSON stdin)
#   herdr-agent-reload.sh list                  show live / suspended panes
#   herdr-agent-reload.sh suspend <pane|--current>
#   herdr-agent-reload.sh suspend --idle-all    suspend every idle agent
#   herdr-agent-reload.sh revive  <pane|--current|--focused>
#   herdr-agent-reload.sh revive  --all         revive every saved pane
#
#   --dry-run  print what would happen, change nothing
#   --newest   when no id was recorded, fall back to the newest transcript for
#              the pane's cwd (warns when that cwd holds several sessions)
#
# STATE
#   $HERDR_AGENT_STATE, default ~/.local/state/herdr/agent-sessions.tsv
#   Deliberately NOT in the dotfiles repo: per-machine runtime state, same
#   reason ~/.config/herdr is symlinked file-by-file rather than as a directory.

set -euo pipefail

STATE="${HERDR_AGENT_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/herdr/agent-sessions.tsv}"
DRY_RUN=0
ALLOW_NEWEST=0
ALLOW_FORCE=0

die()  { printf 'herdr-agent-reload: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*" >&2; }

require_herdr() {
  command -v herdr >/dev/null 2>&1 || die "herdr not found in PATH"
  st=$(herdr status server 2>&1) || die "herdr server is not running"
  # `status server` is the ONE command that works across a version gap, so it
  # is not sufficient on its own. After upgrading the binary while the old
  # server is still up, every other call fails with protocol_mismatch and the
  # JSON error goes to stderr -- swallowing it yields an empty parse and a
  # traceback instead of a diagnosis. Check compatibility explicitly.
  case "$st" in
    *"private_protocol_compatible: no"*|*"protocol_compatible: no"*)
      sv=$(printf '%s\n' "$st" | awk -F": " "/^version:/ {print \$2}")
      note "herdr-agent-reload: client $(herdr --version 2>/dev/null | awk "{print \$2}") vs server ${sv:-?} -- protocol mismatch."
      note "  The binary was upgraded but the old server is still running."
      note "  Restart it to continue (this EXITS ALL PANE PROCESSES):"
      note "    herdr-agent-reload save        # already done if you got here"
      note "    herdr server stop && herdr"
      note "    herdr-agent-reload revive --all"
      exit 1 ;;
  esac
}

# TSV per pane that hosts an agent or has a session recorded:
#   pane  tab  ws  ws_label  tab_label  agent  status  session_id  pane_cwd
live_panes() {
  _ws=$(herdr workspace list 2>&1)
  case "$_ws" in
    '{"id"'*'"error"'*) die "herdr API error: $(printf '%s' "$_ws" | python3 -c 'import json,sys
try: print(json.load(sys.stdin)["error"]["message"].splitlines()[0])
except Exception: print("unparseable error")')" ;;
    "") die "herdr workspace list returned nothing (server unreachable?)" ;;
  esac
  printf '%s' "$_ws" | python3 -c '
import json, subprocess, sys

ws = json.load(sys.stdin)["result"]["workspaces"]
labels = {w["workspace_id"]: (w.get("label") or "") for w in ws}

def fetch(kind, wid, key):
    out = subprocess.run(["herdr", kind, "list", "--workspace", wid],
                         capture_output=True, text=True)
    return [] if out.returncode else json.loads(out.stdout)["result"][key]

tabs = {t["tab_id"]: (t.get("label") or "") for w in ws for t in fetch("tab", w["workspace_id"], "tabs")}

for w in ws:
    for p in fetch("pane", w["workspace_id"], "panes"):
        sess  = (p.get("agent_session") or {}).get("value", "")
        agent = p.get("agent") or ""
        if not sess and not agent:
            continue
        print("\t".join([
            p.get("pane_id", ""), p.get("tab_id", ""), p.get("workspace_id", ""),
            labels.get(p.get("workspace_id", ""), ""), tabs.get(p.get("tab_id", ""), ""),
            agent, p.get("agent_status") or "", sess, p.get("cwd") or "",
        ]))
'
}

# Reads the 9-column TSV on stdin, appends: session_cwd, transcript_path.
# Locates each transcript by session id across ALL project dirs rather than
# deriving a path from the pane cwd -- see gotcha 1 and 2 in the header.
enrich_sessions() {
  python3 -c '
import json, os, sys, glob

root = os.path.expanduser("~/.claude/projects")
index = {os.path.basename(p)[:-6]: p for p in glob.glob(os.path.join(root, "*", "*.jsonl"))}

def true_cwd(path):
    try:
        with open(path) as fh:
            for i, line in enumerate(fh):
                if i > 50:
                    break
                try:
                    d = json.loads(line)
                except ValueError:
                    continue
                if isinstance(d, dict) and d.get("cwd"):
                    return d["cwd"]
    except OSError:
        pass
    return ""

for line in sys.stdin:
    f = line.rstrip("\n").split("\t")
    path = index.get(f[7], "")
    print("\t".join(f + [true_cwd(path) if path else "", path or "-"]))
'
}

saved_row() { [ -f "$STATE" ] && awk -F'\t' -v p="$1" '$1==p {print; exit}' "$STATE" || true; }

# Newest transcript for a cwd. Encoding replaces "/" AND "." with "-".
newest_for_cwd() {
  python3 - "$1" <<'PY'
import os, sys, glob
d = os.path.expanduser("~/.claude/projects/" + sys.argv[1].replace("/", "-").replace(".", "-"))
files = sorted(glob.glob(os.path.join(d, "*.jsonl")), key=os.path.getmtime, reverse=True)
if files:
    print(os.path.splitext(os.path.basename(files[0]))[0], len(files), sep="\t")
PY
}

# Path of a session's transcript, or empty if it was never written.
# SessionStart fires BEFORE any transcript exists, so the hook records an id
# and a not-yet-created path. A session that is opened and closed without a
# single turn never gets written at all, and `claude --resume <id>` answers
# "No conversation found". Check before typing a doomed command into a pane.
transcript_for() {
  python3 -c '
import glob, os, sys
hits = glob.glob(os.path.expanduser("~/.claude/projects/*/" + sys.argv[1] + ".jsonl"))
print(hits[0] if hits else "")
' "$1"
}

# Surface a result when invoked from a keybinding. A [[keys.command]] of
# type = "shell" runs detached: stdout and stderr go nowhere, so every refusal
# path ("already running claude", "no transcript on disk") is invisible and the
# key looks like it did nothing. Corner notification rather than a popup, which
# would steal focus and break --focused.
notify_ui() {
  [ "${REVIVE_NOTIFY:-0}" = "1" ] || return 0
  herdr notification show "$1" --body "$2" --position bottom-right --sound none >/dev/null 2>&1 || true
}

resolve_target() {
  case "$1" in
    --current) [ -n "${HERDR_PANE_ID:-}" ] || die "--current needs \$HERDR_PANE_ID (run inside a Herdr pane)"
               printf '%s' "$HERDR_PANE_ID" ;;
    # The pane a [[keys.command]] was fired from. Herdr HANDS THIS TO US as
    # $HERDR_ACTIVE_PANE_ID -- the docs are explicit that custom commands get
    # it and that $HERDR_PANE_ID is not available to them. Use the value given
    # rather than inferring one: `herdr pane current` is a round-trip that can
    # resolve to something else entirely depending on what holds UI focus when
    # the command runs. The API call stays only as a fallback for running
    # `revive --focused` by hand from a shell.
    --focused) if [ -n "${HERDR_ACTIVE_PANE_ID:-}" ]; then
                 printf '%s' "$HERDR_ACTIVE_PANE_ID"
               else
                 herdr pane current 2>/dev/null | python3 -c '
import json, sys
try:
    print(json.load(sys.stdin)["result"]["pane"]["pane_id"], end="")
except Exception:
    pass
'
               fi ;;
    *)         printf '%s' "$1" ;;
  esac
}

# Upsert ONE row from a Claude hook payload on stdin. Registered as a
# SessionStart hook, so the mapping is written the moment a session is born.
#
# WHY SessionStart AND NOT SessionEnd:
#   * Herdr clears `agent_session` the instant the agent exits (verified: a
#     suspended pane reports agent_session cleared). Recording at exit races
#     that, and loses if the agent is killed, crashes, or the box freezes.
#   * SessionEnd hooks are cancelled after ~1.5s unless given an explicit
#     timeout, and Claude's own changelog notes they sometimes do not run at
#     all when exiting with a background command alive.
#   Recording at start has no race: by the time anything can close the agent,
#   the row is already on disk.
#
# Kept deliberately cheap -- a SessionStart hook blocks the prompt, so this
# does no `herdr` calls. Workspace/tab labels are left blank and backfilled by
# `save`; revive only needs session_id + session_cwd.
cmd_record() {
  [ -n "${HERDR_PANE_ID:-}" ] || exit 0
  mkdir -p "$(dirname "$STATE")"
  # python3 -c, NOT python3 - <<HEREDOC: a heredoc becomes python's stdin and
  # would eat the hook payload we need to read.
  python3 -c '
import fcntl, json, os, sys

state, pane = sys.argv[1], sys.argv[2]
try:
    payload = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)

if payload.get("agent_id"):          # subagent: shares the pane, not resumable
    raise SystemExit(0)

sid = payload.get("session_id")
if not isinstance(sid, str) or not sid:
    raise SystemExit(0)

cwd = payload.get("cwd") or os.getcwd()
transcript = payload.get("transcript_path") or "-"
row = [pane, "-", pane.split(":", 1)[0], "", "", "claude", "", sid, cwd, cwd, transcript]

header = ("# pane\ttab\tworkspace\tws_label\ttab_label\tagent\t"
          "status\tsession_id\tpane_cwd\tsession_cwd\ttranscript\n")

fd = os.open(state, os.O_RDWR | os.O_CREAT, 0o644)
with os.fdopen(fd, "r+") as fh:
    fcntl.flock(fh, fcntl.LOCK_EX)
    lines = fh.readlines() or [header]
    kept = [l for l in lines if l.startswith("#") or l.split("\t", 1)[0] != pane]
    kept.append("\t".join(row) + "\n")
    fh.seek(0); fh.truncate()
    fh.writelines(kept)
' "$STATE" "$HERDR_PANE_ID"
}

# Idempotently register `record` as a Claude SessionStart hook.
#
# Writes into ~/.claude/settings.json, which is NOT in the dotfiles repo, so
# this has to be re-run on a fresh machine -- install-sway-arch.sh calls it.
# Never edits ~/.claude/hooks/herdr-agent-state.sh: that file is owned by
# Herdr and its own header says to add custom hooks beside it, not inside it.
# Our entry sits alongside Herdr's in the same SessionStart array.
cmd_install_hook() {
  HOOK_SETTINGS="$HOME/.claude/settings.json"
  HOOK_TARGET="$HOME/.local/bin/herdr-agent-reload"
  export HOOK_SETTINGS HOOK_TARGET
  [ -e "$HOOK_SETTINGS" ] || { mkdir -p "$(dirname "$HOOK_SETTINGS")"; printf '{}\n' > "$HOOK_SETTINGS"; }
  cp -a "$HOOK_SETTINGS" "$HOOK_SETTINGS.bak.$(date +%Y%m%d%H%M%S)"
  python3 - <<'PY_HOOK'
import json, os, sys

settings = os.environ["HOOK_SETTINGS"]
target = os.environ["HOOK_TARGET"]

with open(settings) as fh:
    cfg = json.load(fh)

# Guard on -x so a stale symlink cannot break session start, and drain stdin so
# Claude never blocks on a hook that is not there. Same shape as the other
# managed hooks already in this file.
command = (
    'if [ -x "{t}" ]; then "{t}" record; '
    'else cat >/dev/null 2>&1 || :; fi'
).format(t=target)

entries = cfg.setdefault("hooks", {}).setdefault("SessionStart", [])

existing = None
for group in entries:
    for h in group.get("hooks", []):
        if "herdr-agent-reload" in h.get("command", ""):
            existing = h
            break
    if existing:
        break

if existing is None:
    entries.append({"hooks": [{"type": "command", "command": command, "timeout": 5}]})
    msg = "SessionStart hook registered"
elif existing.get("command") == command and existing.get("timeout") == 5:
    msg = "SessionStart hook already installed (no change)"
else:
    existing["command"] = command
    existing["timeout"] = 5
    msg = "SessionStart hook updated"

with open(settings, "w") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
print(msg, file=sys.stderr)
PY_HOOK
}

# Drop rows whose pane no longer exists. Pane ids are never recycled, so a
# missing pane is gone for good and its row can never revive.
#
# DANGER ZONE -- two ways to get this catastrophically wrong:
#   1. Use live_panes() as the "alive" set. It only returns panes that have an
#      agent or a recorded session, so every SUSPENDED pane looks dead and the
#      prune deletes precisely the rows the tool exists to protect. Use the
#      full `pane list`, which includes agentless panes.
#   2. Prune while the API is unreachable or mid-restore, when panes legitimately
#      report missing. Guarded below: refuses on API error, on an empty pane
#      set, and when more than half the rows look dead (that smells like a
#      broken server, not 25 closed tabs) unless --force.
cmd_prune() {
  require_herdr
  [ -f "$STATE" ] || { note "no state file at $STATE"; return 0; }
  STATE_FILE="$STATE" PRUNE_DRY="$DRY_RUN" PRUNE_FORCE="${ALLOW_FORCE:-0}" python3 - <<'PY_PRUNE'
import json, os, subprocess, sys, shutil, datetime

state = os.environ["STATE_FILE"]
dry   = os.environ.get("PRUNE_DRY") == "1"
force = os.environ.get("PRUNE_FORCE") == "1"

def api(*args):
    out = subprocess.run(["herdr", *args], capture_output=True, text=True)
    if out.returncode != 0 or not out.stdout.strip():
        raise SystemExit("herdr-agent-reload: API error during prune; nothing changed")
    return json.loads(out.stdout)["result"]

ws = api("workspace", "list")["workspaces"]
if not ws:
    raise SystemExit("herdr-agent-reload: no workspaces returned; refusing to prune")

alive = set()
for w in ws:
    for pane in api("pane", "list", "--workspace", w["workspace_id"])["panes"]:
        alive.add(pane["pane_id"])
if not alive:
    raise SystemExit("herdr-agent-reload: no panes returned; refusing to prune")

lines = open(state).readlines()
head  = [l for l in lines if l.startswith("#")]
rows  = [l for l in lines if not l.startswith("#") and l.strip()]
dead  = [l for l in rows if l.split("\t", 1)[0] not in alive]

if not dead:
    print("prune: nothing to remove (%d rows, %d panes alive)" % (len(rows), len(alive)), file=sys.stderr)
    raise SystemExit(0)

if len(dead) * 2 > len(rows) and not force:
    print("prune: %d of %d rows look dead -- that is more than half, refusing."
          % (len(dead), len(rows)), file=sys.stderr)
    print("       A restarting or half-restored server looks like this. Re-run"
          " when the session is settled, or pass --force.", file=sys.stderr)
    raise SystemExit(1)

for l in dead:
    f = l.rstrip("\n").split("\t")
    print("  %s %s  %s" % ("would remove" if dry else "removed     ", f[0], f[8] if len(f) > 8 else ""), file=sys.stderr)

if dry:
    print("prune: %d row(s) would be removed (dry run)" % len(dead), file=sys.stderr)
    raise SystemExit(0)

backup = state + ".bak." + datetime.datetime.now().strftime("%Y%m%d%H%M%S")
shutil.copy2(state, backup)
keep = [l for l in rows if l not in dead]
tmp = state + ".tmp"
with open(tmp, "w") as fh:
    fh.writelines(head)
    fh.writelines(keep)
os.replace(tmp, state)
# Keep the 10 most recent prune backups; this runs hourly from a timer and
# would otherwise accumulate one file per prune forever.
import glob
olds = sorted(glob.glob(state + ".bak.*"), reverse=True)[10:]
for o in olds:
    try: os.remove(o)
    except OSError: pass

print("prune: removed %d row(s), %d remain (backup: %s)"
      % (len(dead), len(keep), os.path.basename(backup)), file=sys.stderr)
PY_PRUNE
}

# Suspend agents idle for N+ days. "Idle" means NO HUMAN TURN in the transcript
# for N days -- not file mtime, which a server restart resets on every
# transcript at once and which therefore reports every agent as fresh.
#
# Tool results are also `type: "user"` entries, so they are filtered out; only
# real prompts count.
#
# Guards, because this exits live processes:
#   * --older-than is REQUIRED. No default: the threshold must be deliberate.
#   * Only agent_status == idle. Never working, never blocked.
#   * Skips any agent whose transcript is missing -- suspending something that
#     cannot be revived would destroy it.
#   * Skips the calling pane.
#   * --max caps one run (default 10) so a bad threshold cannot wipe the board.
#   * Runs `save` first; without the mapping a suspend is unrecoverable.
cmd_reap() {
  require_herdr
  [ -n "${REAP_DAYS:-}" ] || die "reap needs --older-than N (days); refusing to guess"
  [ "$DRY_RUN" -eq 1 ] || cmd_save >/dev/null 2>&1

  REAP_DAYS="$REAP_DAYS" REAP_MAX="${REAP_MAX:-10}" REAP_SELF="${HERDR_PANE_ID:-}" python3 - <<'PY_REAP'
import json, os, subprocess, sys, glob, datetime

days = int(os.environ["REAP_DAYS"]); cap = int(os.environ["REAP_MAX"])
me   = os.environ.get("REAP_SELF", "")

def api(*a):
    o = subprocess.run(["herdr", *a], capture_output=True, text=True)
    if o.returncode or not o.stdout.strip():
        raise SystemExit("herdr-agent-reload: API error during reap; nothing changed")
    return json.loads(o.stdout)["result"]

def last_human_turn(path):
    best = None
    try:
        for line in open(path, errors="replace"):
            if '"user"' not in line:
                continue
            try: d = json.loads(line)
            except ValueError: continue
            if d.get("type") != "user" or not d.get("timestamp") or d.get("isMeta"):
                continue
            c = (d.get("message") or {}).get("content")
            if isinstance(c, list) and any(
                isinstance(b, dict) and b.get("type") == "tool_result" for b in c):
                continue
            if best is None or d["timestamp"] > best:
                best = d["timestamp"]
    except OSError:
        return None
    return best

now = datetime.datetime.now(datetime.timezone.utc)
cands = []
for w in api("workspace", "list")["workspaces"]:
    for p in api("pane", "list", "--workspace", w["workspace_id"])["panes"]:
        if p.get("agent") != "claude":            continue
        if p["pane_id"] == me:                    continue
        if p.get("agent_status") != "idle":       continue
        sid = (p.get("agent_session") or {}).get("value", "")
        hits = glob.glob(os.path.expanduser("~/.claude/projects/*/" + sid + ".jsonl")) if sid else []
        if not hits:
            print(f"  skip {p['pane_id']}: no transcript -- not revivable", file=sys.stderr)
            continue
        ts = last_human_turn(hits[0])
        if not ts:
            print(f"  skip {p['pane_id']}: no human turn found", file=sys.stderr)
            continue
        age = (now - datetime.datetime.fromisoformat(ts.replace("Z", "+00:00"))).days
        if age >= days:
            cands.append((age, p["pane_id"], sid, p.get("cwd", "")))

cands.sort(reverse=True)
if not cands:
    print(f"reap: nothing idle >= {days}d", file=sys.stderr); raise SystemExit(0)

over = len(cands) - cap
for age, pane, sid, cwd in cands[:cap]:
    print(f"  {age:4}d  {pane:<9} {sid[:8]}  {cwd}", file=sys.stderr)
    print(pane)                      # stdout: machine-readable target list
if over > 0:
    print(f"  ({over} more over threshold, capped by --max {cap})", file=sys.stderr)
PY_REAP
}

# Suspend what cmd_reap selected. Status is re-checked immediately before each
# /exit: the selection scan takes time, and an agent can begin working inside it.
cmd_reap_run() {
  targets=$(cmd_reap) || return 1
  [ -n "$targets" ] || return 0
  echo "$targets" | while read -r pane; do
    [ -n "$pane" ] || continue
    row=$(live_panes | awk -F'\t' -v p="$pane" '$1==p {print; exit}')
    [ -n "$row" ] || { note "$pane: vanished since scan, skipping"; continue; }
    IFS=$'\037' read -r _ _ _ _ _ agent status sess cwd <<<"$(printf '%s' "$row" | tr '\t' '\037')"
    if [ "$agent" != "claude" ] || [ "$status" != "idle" ]; then
      note "$pane: now '${status:-gone}', not idle -- skipping"; continue
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
      note "[dry-run] would suspend $pane (${sess:0:8})"
    else
      herdr pane run "$pane" "/exit" >/dev/null
      note "$pane: suspended (${sess:0:8})"
    fi
  done
}

cmd_save() {
  require_herdr
  mkdir -p "$(dirname "$STATE")"
  # MERGE, never replace. A suspended pane has no live agent and Herdr has
  # already cleared its agent_session, so it does not appear in live_panes at
  # all -- rebuilding the file wholesale would delete the one row needed to
  # revive it. Live rows win where they exist; everything else is preserved.
  live_panes | awk -F'\t' '$8 != ""' | enrich_sessions | python3 -c '
import os, sys

state = sys.argv[1]
header = ("# pane\ttab\tworkspace\tws_label\ttab_label\tagent\t"
          "status\tsession_id\tpane_cwd\tsession_cwd\ttranscript\n")

rows = {}
if os.path.exists(state):
    for line in open(state):
        if line.startswith("#") or not line.strip():
            continue
        rows[line.split("\t", 1)[0]] = line.rstrip("\n")

fresh = 0
for line in sys.stdin:
    line = line.rstrip("\n")
    if not line:
        continue
    rows[line.split("\t", 1)[0]] = line
    fresh += 1

from datetime import datetime
tmp = state + ".tmp"
with open(tmp, "w") as fh:
    fh.write(header)
    fh.write("# saved %s\n" % datetime.now().astimezone().isoformat(timespec="seconds"))
    for pane in sorted(rows):
        fh.write(rows[pane] + "\n")
os.replace(tmp, state)

kept = len(rows) - fresh
print("%d live, %d preserved, %d total" % (fresh, kept, len(rows)), file=sys.stderr)
' "$STATE"

  total=$(awk -F'\t' '!/^#/' "$STATE" | wc -l)
  lost=$(awk -F'\t' '!/^#/ && $11=="-"' "$STATE" | wc -l)
  moved=$(awk -F'\t' '!/^#/ && $10!="" && $10!=$9' "$STATE" | wc -l)
  note "state: $total mappings in $STATE"
  [ "$moved" -gt 0 ] && note "  $moved pane(s) drifted from their session cwd; revive will cd back"
  [ "$lost"  -gt 0 ] && note "  WARNING $lost session id(s) have no transcript on disk -- not revivable"
  return 0
}

cmd_list() {
  require_herdr
  printf '%-10s %-14s %-18s %-9s %-9s %s\n' PANE WORKSPACE TAB AGENT STATE CWD
  # tr to \037: tab is IFS whitespace, so runs of tabs collapse and empty
  # fields (ws_label, tab_label, status) silently shift every later column.
  live_panes | tr '\t' '\037' | while IFS=$'\037' read -r pane tab ws wsl tabl agent status sess cwd; do
    if   [ -n "$agent" ]; then state="live"
    elif [ -n "$sess"  ]; then state="suspended"
    elif [ -n "$(saved_row "$pane")" ]; then state="saved"
    else state="-"; fi
    printf '%-10s %-14s %-18s %-9s %-9s %s\n' \
      "$pane" "${wsl:-$ws}" "${tabl:-$tab}" "${agent:--}" "$state" "$cwd"
  done
  return 0
}

cmd_suspend() {
  require_herdr
  if [ "${1:-}" = "--idle-all" ]; then
    targets=$(live_panes | awk -F'\t' '$6=="claude" && $7=="idle" {print $1}')
    [ -n "$targets" ] || { note "no idle claude agents to suspend"; return 0; }
  else
    targets=$(resolve_target "${1:?usage: suspend <pane_id>|--current|--idle-all}")
  fi

  # Refresh the mapping first -- suspending without it loses the id.
  [ "$DRY_RUN" -eq 1 ] || cmd_save

  echo "$targets" | while read -r pane; do
    [ -n "$pane" ] || continue
    row=$(live_panes | awk -F'\t' -v p="$pane" '$1==p {print; exit}')
    [ -n "$row" ] || { note "$pane: no such pane, skipping"; continue; }
    IFS=$'\037' read -r _ _ _ _ _ agent status sess cwd <<<"$(printf '%s' "$row" | tr '\t' '\037')"
    [ "$agent" = "claude" ] || { note "$pane: no claude agent here, skipping"; continue; }
    [ "$status" = "idle" ] || { note "$pane: agent is '$status', not idle -- refusing"; continue; }
    [ -n "$sess" ] || note "$pane: WARNING no session id recorded; revive will need --newest"
    if [ "$DRY_RUN" -eq 1 ]; then
      note "[dry-run] would send /exit to $pane  (${sess:0:8}, $cwd)"
    else
      herdr pane run "$pane" "/exit" >/dev/null
      note "$pane: sent /exit  (${sess:0:8}, $cwd)"
    fi
  done
}

cmd_revive() {
  require_herdr
  if [ "${1:-}" = "--all" ]; then
    [ -f "$STATE" ] || die "no state file at $STATE -- run 'save' before suspending"
    targets=$(awk -F'\t' '!/^#/ {print $1}' "$STATE")
  else
    targets=$(resolve_target "${1:?usage: revive <pane_id>|--current|--all}")
  fi

  echo "$targets" | while read -r pane; do
    [ -n "$pane" ] || continue
    row=$(live_panes | awk -F'\t' -v p="$pane" '$1==p {print; exit}')
    agent=""; sess=""; cwd=""; scwd=""
    [ -n "$row" ] && IFS=$'\037' read -r _ _ _ _ _ agent _ sess cwd _ _ <<<"$(printf '%s' "$row" | tr '\t' '\037')"

    if [ "$agent" = "claude" ]; then
      note "$pane: already running claude -- skipping (will not type into a live agent)"
      notify_ui "Revive skipped" "$pane already has a running agent"
      continue
    fi

    # Prefer the saved row: it alone carries the session's true cwd.
    srow=$(saved_row "$pane")
    if [ -n "$srow" ]; then
      IFS=$'\037' read -r _ _ _ _ _ _ _ ssess spcwd sscwd _ <<<"$(printf '%s' "$srow" | tr '\t' '\037')"
      [ -z "$sess" ] && sess="$ssess"
      [ -z "$cwd"  ] && cwd="$spcwd"
      scwd="$sscwd"
    fi

    if [ -z "$sess" ] && [ "$ALLOW_NEWEST" -eq 1 ] && [ -n "$cwd" ]; then
      read -r sess count < <(newest_for_cwd "$cwd") || true
      [ -n "$sess" ] && [ "${count:-0}" -gt 1 ] && \
        note "$pane: WARNING $count sessions in $cwd, picking newest -- may be the wrong one"
    fi

    if [ -z "$sess" ]; then
      note "$pane: no session id known (try --newest), skipping"
      notify_ui "Revive failed" "$pane: no session id recorded"
      continue
    fi

    if [ -z "$(transcript_for "$sess")" ]; then
      note "$pane: session ${sess:0:8} has no transcript on disk -- not resumable."
      note "        (a session closed without a single turn is never written)"
      notify_ui "Revive failed" "$pane: session ${sess:0:8} has no transcript on disk"
      continue
    fi

    # Resume only resolves from the session's own project dir.
    target_cwd="${scwd:-$cwd}"
    if [ -n "$target_cwd" ] && [ "$target_cwd" != "$cwd" ]; then
      cmdline="cd $(printf '%q' "$target_cwd") && claude --resume $sess"
      hint=" (cd -> $target_cwd)"
    else
      cmdline="claude --resume $sess"
      hint=""
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
      note "[dry-run] $pane: $cmdline$hint"
    else
      herdr pane run "$pane" "$cmdline" >/dev/null
      note "$pane: resumed ${sess:0:8}$hint"
      notify_ui "Agent revived" "$pane -> ${sess:0:8}"
    fi
  done
}

main() {
  args=()
  for a in "$@"; do
    case "$a" in
      --dry-run) DRY_RUN=1 ;;
      --newest)  ALLOW_NEWEST=1 ;;
      --force)   ALLOW_FORCE=1 ;;
      --older-than=*) REAP_DAYS="${a#*=}" ;;
      --max=*)        REAP_MAX="${a#*=}" ;;
      *)         args+=("$a") ;;
    esac
  done
  set -- "${args[@]:-}"
  case "${1:-}" in
    record)       shift; cmd_record "$@" ;;
    install-hook) shift; cmd_install_hook "$@" ;;
    prune)   shift; cmd_prune "$@" ;;
    reap)    shift; cmd_reap_run "$@" ;;
    save)    shift; cmd_save "$@" ;;
    list)    shift; cmd_list "$@" ;;
    suspend) shift; cmd_suspend "$@" ;;
    revive)  shift; cmd_revive "$@" ;;
    ""|-h|--help|help) sed -n '2,52p' "$0" | sed 's/^# \{0,1\}//' ;;
    *)       die "unknown command '$1' (try --help)" ;;
  esac
}

main "$@"
