# Herdr setup

Verified against **herdr 0.8.2** (`herdr-bin 0.8.2-1`) on this machine, not
recalled from memory. Originally written 2026-08-27 to `/tmp`, which is tmpfs —
it was lost on the 2026-08-31 reboot, hence living in the repo now.

## Files

| Item | Path |
|---|---|
| Config | `herdr/config.toml` (repo) |
| Symlink | `~/.config/herdr/config.toml` -> repo file |
| Install wiring | block in `install-sway-arch.sh` |
| Suspend/revive helper | `scripts/herdr-agent-reload.sh` (repo) |
| On PATH as | `~/.local/bin/herdr-agent-reload` -> repo script |
| Reconciler units | `systemd-sway-arch/user/herdr-agent-save.{service,timer}` |
| Session mapping | `~/.local/state/herdr/agent-sessions.tsv` (**not** in repo) |
| Claude hook | entry in `~/.claude/settings.json` (**not** in repo) |
| Inline-render env var | `.zshrc-lnx`, gated on `$HERDR_ENV` (see Copy mode) |

Link the **file, not the directory** — `~/.config/herdr/` also holds
`herdr.sock`, `herdr-client.sock`, `session.json`, `*.log`, `.plugins.lock`.
Symlinking the directory would drag runtime state and sockets into git.

## Keybindings

Aligned with `~/.tmux.conf`. Nothing in `.tmux.conf` was modified.

| Action | Herdr default | Now | tmux equivalent |
|---|---|---|---|
| `prefix` | `ctrl+b` | **`ctrl+a`** | `set -g prefix2 C-a` |
| `split_vertical` (pane RIGHT) | `prefix+v` | **`prefix+_`** | `bind _ split-window -h` |
| `split_horizontal` (pane BELOW) | `prefix+minus` | unchanged | `bind - split-window -v` |
| `detach` | `prefix+q` | **`prefix+d`** | tmux convention |
| `new_workspace` | `prefix+shift+n` | **`prefix+a`** | — |
| `rename_tab` | `prefix+shift+t` | **`prefix+,`** | `bind , rename-window` |
| `rename_workspace` | `prefix+shift+w` | **`prefix+.`** | `bind $ rename-session` (see below) |
| `switch_workspace` | unset | **`prefix+shift+1..9`** | — |
| `navigate_workspace_up/down` | `up`/`down` arrows | **`k`/`j`** | — |
| `navigate_pane_up/down` | `k`/`j` | **`up`/`down` arrows** | — |
| `resize_pane_*` | unset | **`prefix+alt+h/j/k/l`** | `bind -r M-h resize-pane -L 2` |
| `resize_mode` | `prefix+r` | **`prefix+shift+v`** (parked) | no tmux analogue |
| revive agent (custom cmd) | — | **`prefix+r`** | — |
| `previous_tab` | `prefix+p` | **`prefix+ctrl+h`** | `bind -r C-h previous-window` |
| `next_tab` | `prefix+n` | **`prefix+ctrl+l`** | `bind -r C-l next-window` |
| `goto` (session navigator) | `prefix+g` | **`prefix+f`** | — |
| `copy_mode` | `prefix+[` | **`prefix+enter`** | `bind Enter copy-mode` |

`rename_workspace` is **not** on tmux's `prefix+$`, despite that being the
parity choice — see "shifted punctuation" below. `prefix+.` is chosen for
adjacency instead: `,` renames the tab, `.` renames the workspace.

Herdr has only two binding contexts: prefix mode (every action) and navigate
mode (**only** the six `navigate_*` movement bindings). There is no
focus-sensitive context, so a bare `a` to add a workspace while the workspace
surface is highlighted is not expressible — the binary rejects it by design
(`unsafe direct keybinding ... would intercept typing; use "prefix+a"`). There
is likewise no "rename whatever is highlighted" action.

Already matching tmux, left alone: `focus_pane_*` (`prefix+h/j/k/l`),
`navigate_pane_*` (bare `h/j/k/l`), `new_tab` (`prefix+c`), `close_pane`
(`prefix+x`), `switch_tab`
(`prefix+1..9`), `zoom` (`prefix+z`).

**Naming:** Herdr names a split by divider orientation, same as the user does —
`-` horizontal = below, `_` vertical = right. tmux's `-h`/`-v` flag letters are
the inverted ones. If the tmux column above looks backwards, it is correct.

**Prefix collision:** Herdr claims the chord first, so `ctrl+a` no longer reaches
tmux from inside a Herdr pane. tmux's built-in `ctrl+b` still does.

## Gotchas (verified empirically)

**Invalid key names fail silently.** Herdr logs
`invalid keybinding: keys.X = "..."; disabling binding` and runs on with the
action unbound. Always confirm `herdr config check` prints exactly `config: ok`.

Tested for the underscore key:

```
prefix+_            -> config: ok
prefix+underscore   -> invalid keybinding; disabling binding   <-- silently lost
prefix+shift+minus  -> config: ok
```

Use the literal `_`. The "punctuation written as words" rule holds for `minus`
and `comma` but **not** for `underscore` or `dollar` — both are silently
disabled. There is no pattern that predicts which words are recognised, so run
`config check` on anything new.

**`config: ok` does NOT mean the chord works.** Check validates *syntax only*,
never key delivery. `prefix+$` validated clean and never reached Herdr at all.

**Shifted punctuation does not survive the tmux -> herdr stack.** Confirmed by
testing both ends:

```
prefix+,   (unshifted punctuation)  -> ARRIVES
prefix+$   (shift+4)                -> EATEN, silently
```

So the whole class is dead: `<` (shift+,), `>` (shift+.), `prefix+shift+4`.
Shifted *letters* are fine (`prefix+shift+w`, `shift+j`/`shift+k`). This is why
`rename_workspace` sits on `prefix+.` rather than tmux's `$`.

**No multi-key chords.** `ctrl+a a r` is not expressible in any spelling —
`prefix+a+r`, `"prefix+a r"`, `prefix+ar`, `prefix+a,r` all fail validation.
One chord after the prefix is the only option.

**Modifier delivery, precisely.** The dead class is *shifted punctuation*, not
modifiers in general:

```
prefix+,            unshifted punctuation   -> ARRIVES
prefix+alt+h/j/k/l  alt + letter            -> ARRIVES   (verified by keypress)
prefix+$            shift+4                 -> EATEN
```

alt+letter arrives even though `.tmux.conf` also binds `M-h/j/k/l` at its own
prefix — Herdr claims the chord first.

**Collision detection is inconsistent.** Two prefix-mode actions on one chord is
caught, and one is silently disabled:

```
new_tab = "prefix+c" + new_workspace = "prefix+c"
  -> "prefix+c: kept keys.new_workspace, disabled keys.new_tab"
```

But a navigate-mode collision is **not** caught and reports a clean `config: ok`:

```
navigate_workspace_up = "k"  vs default navigate_pane_up = "k"
  -> config: ok        <-- one silently wins
```

A `[[keys.command]]` shadowing a built-in action's **default** binding is also
missed, and the action wins silently:

```
resize_mode = "prefix+r" (explicit) + command on prefix+r
  -> "prefix+r: kept keys.resize_mode, disabled keys.command[0].key"
resize_mode left at its DEFAULT    + command on prefix+r
  -> config: ok        <-- no warning, action still wins
```

So a custom command needs the conflicting action moved **explicitly**; leaving
it at its default silently kills the command. This is why `resize_mode` is
parked on `prefix+shift+v` rather than left alone.

Check the `navigate_*` keys against each other by hand. This is why all four
of `navigate_workspace_up/down` and `navigate_pane_up/down` are set
**explicitly** — home row drives the workspace selection, arrows drive pane
focus. Omitting the `navigate_pane_*` lines as "just the defaults" reinstates
the silent collision.

**Use the version-pinned reference,** not the docs site:
<https://raw.githubusercontent.com/herdrdev/herdr/v0.8.2/docs/next/website/src/data/config-reference.json>

## Persistence

| Scenario | Layout / tabs / panes / cwd | Processes |
|---|---|---|
| detach -> reattach | kept | **kept running** |
| `herdr server stop` -> start | restored from snapshot | lost |
| reboot | restored from snapshot | lost |

- Snapshot: `~/.config/herdr/session.json` — workspaces, tabs, pane tree, focus,
  per-pane `cwd`. No process state.
- **Event-driven**, rewritten on layout change, not on a timer. An old mtime
  means "nothing changed", not "stale".
- Per-pane `agent_session` is what makes an agent resumable. It is populated
  **only** by the Claude integration's SessionStart hook
  (`herdr integration install claude`). Herdr can *detect* a running Claude
  without it, but detection is process-sniffing and carries no session id, so
  nothing can be resumed. Detected != resumable.
- `[session] resume_agents_on_restore` defaults **true** — but with no
  `agent_session` recorded it has nothing to act on.
- **`agent_session` is cleared the instant an agent exits** (verified: a
  suspended pane reports it cleared). Herdr forgets immediately; only the
  external state file below survives an exit.
- `[experimental] pane_history = true` also restores scrollback. Not enabled.
- **Nothing auto-starts Herdr at boot** — no unit, and nothing in
  `sway/config`, `start-sway.sh` or the shell rc. Run `herdr` and it restores
  from the snapshot. (`herdr-agent-save.timer` is a user unit, but it only
  reconciles the session mapping; it does not launch Herdr.)

## Copy mode and scrollback

`prefix+enter` (rebound from Herdr's `prefix+[`) enters copy mode for the
focused pane. Keys, per the 0.9.5 keyboard docs:

```
h/j/k/l          line / column          /  ?        search fwd / back
w/b/e  W/B/E     word / big-word        n  N        repeat search
{  }             paragraph              v / Space   start selection
PageUp/PageDown  page                   y / Enter   copy
ctrl+b / ctrl+f  page up / down         q / Esc     leave
ctrl+u / ctrl+d  half page
```

`ctrl+b` works as page-up here **because the prefix is `ctrl+a`**. On the
default `ctrl+b` prefix it enters prefix mode instead — the docs call this out
as a reason to change prefix.

### Agent panes have no scrollback (this is not a copy-mode bug)

Claude's fullscreen renderer draws on the terminal's **alternate screen**, and
rows leaving the alt screen never enter Herdr's buffer. So in an agent pane
copy mode can only ever reach the visible screen: paging up finds nothing,
because there is nothing there. This looks exactly like broken scrolling and
is not.

Shell panes are unaffected — a pane fed `seq 1 1000` retained **953 rows** and
copy mode pages through it normally. The diagnostic that separates the two:

```bash
herdr pane get <pane_id>   # scroll.max_offset_from_bottom
#   shell pane with output  -> hundreds of rows
#   claude pane             -> 0
```

**Fix**, in `.zshrc-lnx`, gated so only Herdr panes are affected:

```sh
[ "${HERDR_ENV:-}" = 1 ] && export CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN=1
```

Measured on an identical workload: **98 rows of scrollback with it, 0 without**.

Costs and limits:

- Inline rendering loses the fullscreen-only features: the `/diff` side panel,
  mouse support in `/config` and `/skills`, pinned conversation under
  slash-command panels.
- Read at Claude **startup**, so running agents keep fullscreen until
  restarted. `herdr-agent-reload suspend` then `revive` cycles one without
  losing the conversation.
- It does not recover history already lost to the alt screen.

### Getting a large block out of a pane

Copy mode is awkward for hundreds of lines even when it works:

- `prefix+e` (`edit_scrollback`) opens the pane's scrollback in `$EDITOR`
  (`nvim` here) — select and yank in a real editor.
- `herdr pane read <pane> --source recent-unwrapped --lines 2000 > /tmp/out.txt`
  for a file. `recent-unwrapped` joins soft-wrapped lines, which is what you
  want for logs.

The keys **inside** copy mode are not configurable — there is no copy-mode key
table in the config schema, only the binding that enters it.

## Driving agents

```bash
herdr tab create --workspace w1 --cwd "$PWD" --label NAME --no-focus
herdr agent start NAME --kind claude --pane <root_pane_id>
herdr agent prompt NAME "..." --wait --timeout 300000
herdr agent read NAME --source recent --lines 160     # visible viewport truncates
herdr agent get NAME
```

- `agent_status: blocked` **can be a false positive** at an idle prompt — check
  `interactive_ready`. When it is real, the CLI genuinely refuses to write.
- `agent read --source recent` is refused with `agent_not_idle` while the agent
  is working; use `--source visible`.
- Do **not** run bare `herdr` for discovery — it launches/attaches the TUI. Print
  a command group instead (`herdr pane`, `herdr agent`).
- Control commands require `HERDR_ENV=1`, i.e. running inside a Herdr pane. This
  is environment-dependent and can change between sessions.

Agent kinds in 0.8.2: `pi|claude|codex|gemini|cursor|devin|agy|cline|omp|
mastracode|opencode|copilot|kimi|kiro|droid|amp|grok|hermes|kilo|qodercli|qwen|maki`

## Agent suspend / revive

An idle Claude costs ~190 MB resident (a full pane tree with MCP children
measured 304 MB). `scripts/herdr-agent-reload.sh`, on PATH as
`herdr-agent-reload`, exits agents to reclaim that and brings them back into the
same space/tab/pane.

```bash
herdr-agent-reload list                 # live / suspended per pane
herdr-agent-reload save                 # reconcile the mapping (merges)
herdr-agent-reload suspend --idle-all   # /exit every idle agent
herdr-agent-reload revive --all         # bring them back
herdr-agent-reload revive --current     # just this pane
herdr-agent-reload prune                # drop rows whose pane no longer exists
herdr-agent-reload reap --older-than=30 [--max=10]   # suspend long-idle agents
```

Bound to **`ctrl+a r`** as a `[[keys.command]]` of `type = "shell"`. It uses
`--focused`, **not** `--current`: a key-launched command fires outside any
pane's shell, so `$HERDR_PANE_ID` is not the pane you are looking at.
`--focused` asks Herdr for the UI-focused pane instead. The command uses an
absolute path because a detached command does not inherit the interactive
shell's PATH.

`--dry-run` on suspend/revive changes nothing. State lives at
`~/.local/state/herdr/agent-sessions.tsv` — deliberately **not** in this repo,
same reason `~/.config/herdr` is linked file-by-file.

### How the mapping is captured

1. **SessionStart hook** (`herdr-agent-reload record`), registered in
   `~/.claude/settings.json` beside Herdr's own entry. Writes the row the moment
   a session is born.
2. **Daily reap** (`herdr-agent-reap.timer`, 04:00) suspends agents with no
   human turn in 30 days, capped at 10 per run. Measured by the last HUMAN turn
   in the transcript, **not** file mtime — a server restart rewrites every
   transcript at once and would make every agent look fresh forever. Tool
   results are `type: "user"` entries too, so they are filtered out. Refuses any
   agent whose transcript is missing (suspending an unrevivable agent destroys
   it), only touches `idle`, re-checks status immediately before each exit, and
   requires `--older-than` explicitly rather than defaulting.
3. **Hourly timer** (`herdr-agent-save.timer`) as a backstop — reconciles
   labels, true cwds and transcripts, catches sessions whose hook missed, then
   prunes rows whose pane is gone. The prune `ExecStart` is prefixed `-` so a
   deliberate refusal does not mark the unit failed.

**Why SessionStart and not SessionEnd:** Herdr clears `agent_session` the
instant the agent exits, so recording at exit races that and loses whenever the
agent is killed, crashes, or the box freezes. `SessionEnd` is also cancelled
after ~1.5 s by default, and Claude's changelog notes it sometimes does not run
when exiting with a background command alive. Recording at start cannot race.

### Gotchas in this tooling (all found the hard way)

- **Pruning must use the full `pane list`, never `live_panes`.** `live_panes`
  only returns panes that have an agent or a recorded session, so every
  SUSPENDED pane looks dead to it — pruning on that basis deletes exactly the
  rows the tool exists to protect. `pane list` includes agentless panes.
- **Prune refuses when more than half the rows look dead** (override: `--force`).
  A restarting or half-restored server looks exactly like mass deletion.
  It also refuses on any API error and on an empty pane set, backs the file up
  before writing, and keeps the 10 most recent backups.
- **`save` must MERGE, never rebuild.** A suspended pane has no live agent and
  no `agent_session`, so it does not appear in a live walk at all — a wholesale
  rewrite deletes exactly the row needed to revive it. The hourly timer would
  have automated that data loss.
- **A pane's cwd is not always its session's cwd.** Panes get cd'd around;
  `claude --resume <id>` only resolves from the session's own project dir, so
  revive reads the true cwd out of the transcript and cd's there first. Four
  panes on this machine are currently drifted.
- **Claude's project-dir encoding replaces `/` AND `.`**, so
  `~/.herdr/worktrees/x` becomes `-home-dcruza--herdr-worktrees-x` (double
  dash). Deriving the path with only `/` replaced silently misses every worktree
  session — 11 of 45 here.
- **SessionStart fires before any transcript exists.** A session opened and
  closed without a single turn is never written, and `claude --resume <id>`
  answers `No conversation found`. Revive checks the transcript exists first.
- **`IFS=$'\t'` collapses empty fields.** Tab is IFS *whitespace*, so runs of
  tabs merge and every later column shifts. The script reads rows via
  `tr '\t' '\037'` instead. This bug passed an earlier test only because that
  row happened to have no empty fields.
- Reviving costs more RAM than the agent you suspended until MCP children
  settle (measured 304 MB -> 493 MB immediately after). Do not revive 38 agents
  at once on a box already at 27/31 GB.

## Status

- `herdr server reload-config` **has** been run — first on 2026-08-25 22:51,
  and on every config change since. The live server has these bindings.
- The Claude integration was installed 2026-08-31 09:27:48, 55 s after that
  reboot's server start. Before that no pane had an `agent_session`, which is
  why the 2026-08-31 reboot restored layout and cwds but every agent came back
  as a bare shell.
- Still **no systemd unit starts Herdr itself** — nothing in `sway/config`,
  `start-sway.sh` or the shell rc. After login you run `herdr` by hand; it then
  restores from the snapshot.
- `~/.claude/settings.json` is not tracked in this repo, so the hook must be
  re-applied per machine. `install-sway-arch.sh` does it.
