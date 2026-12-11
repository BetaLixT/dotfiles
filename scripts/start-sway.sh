#!/bin/bash
# Launch sway with its log captured into the systemd journal.
#
# WHY A WRAPPER: sway has no configuration directive for logging. The log level
# is a command-line flag only (`sway --help`: -V verbose, -d debug), and sway
# writes every log line to stderr. So the only place logging can be turned on
# is where sway is started -- nothing in sway/config can do it.
#
# Reading the log afterwards:
#     journalctl -t sway -b              # this boot
#     journalctl -t sway -b -1           # previous boot
#     journalctl -t sway -f              # follow live
#     journalctl -t sway -g 'output'     # monitor connect/disconnect events
#
# VERBOSITY: default is --verbose, which records output add/remove and other
# lifecycle events -- that is what makes monitor history recoverable after the
# fact. --debug is far noisier; switch it on only when chasing something:
#     SWAY_LOG_LEVEL=debug start-sway
#     SWAY_LOG_LEVEL=quiet start-sway    # sway's own default, errors only
#
# stderr is filed at priority 'info' rather than systemd-cat's default 'err',
# so ordinary sway chatter does not flood `journalctl -p err` and bury real
# errors from other services.
#
# NOTE: with logs going to the journal, a sway startup failure no longer prints
# to the terminal -- you get a blank screen instead. If that happens:
#     journalctl -t sway -b -e
# To check the config without starting sway:  sway --validate

set -u

# Load session-wide environment before starting sway.
#
# environment.d is read by `systemd --user`, which covers user *services* - but
# sway is spawned by greetd into session-N.scope, not as a systemd unit, so it
# never inherits those values. Sourcing them here is what puts them in sway's own
# environment, which every app sway launches then inherits.
#
# Without this, GTK_THEME is unset in the session and GTK apps fall back to the
# light theme. Note sway/config also runs `dbus-update-activation-environment`,
# but that only reaches D-Bus-activated apps, not ones started via sway `exec`.
#
# Files are plain KEY=VALUE. `set -a` exports everything they define.
for _envfile in "${XDG_CONFIG_HOME:-$HOME/.config}"/environment.d/*.conf; do
    [ -r "$_envfile" ] || continue
    set -a
    # shellcheck disable=SC1090
    . "$_envfile"
    set +a
done
unset _envfile

case "${SWAY_LOG_LEVEL:-verbose}" in
    debug)   LOG_FLAG=(--debug)   ;;
    verbose) LOG_FLAG=(--verbose) ;;
    quiet)   LOG_FLAG=()          ;;
    *)
        echo "start-sway: SWAY_LOG_LEVEL must be debug, verbose or quiet" >&2
        exit 2
        ;;
esac

# ---------------------------------------------------------------------------
# DEATH RECORDER
#
# Added 2026-12-08, after sway vanished twice in 39 seconds leaving no log line
# and no coredump. Everything downstream only reported "Broken pipe", which
# says sway was already gone and tells us nothing about what removed it. The
# post-mortem ruled out OOM, GPU, dock, upgrades, greetd, journald, the herdr
# reaper, a deliberate `swaymsg exit`, and the getty@tty1 TTYVHangup that
# killed a session on 2026-09-11. A signal arrived from something unidentified.
#
# WHY THIS FILE AND NOT THE JOURNAL: sway's stderr IS a journald socket (that
# is what systemd-cat sets up below), so the journal is a suspect in its own
# disappearance -- if that socket breaks, sway dies on its next write and the
# evidence dies with it. This log is an ordinary append-only file, written by
# the wrapper, on a completely separate path.
SWAY_SESSION_LOG="${XDG_STATE_HOME:-$HOME/.local/state}/sway/session.log"
mkdir -p "${SWAY_SESSION_LOG%/*}" 2>/dev/null || true

# Every write is `|| true`. This script is the login path: a failure to log
# must never be a failure to start a desktop.
record() {
    printf '%s  %s\n' "$(date -Is 2>/dev/null)" "$*" >>"$SWAY_SESSION_LOG" 2>/dev/null || true
}

# WHY `exec` IS GONE. It used to be `exec systemd-cat ... sway`, which replaced
# this shell with sway -- efficient, but it means nothing survives to observe
# how sway ended. Staying alive as a parent costs one idle bash process and
# buys the exit status, which is the single fact we have been missing: bash
# reports a signalled child as 128+N, so SIGTERM is 143, SIGHUP 129, SIGKILL
# 137, SIGPIPE 141. That number names the killer.
sway_pid=""

# Signals aimed at the wrapper are recorded and then PASSED ON, so an ordinary
# clean shutdown still behaves exactly as before -- this observes, it does not
# intercept. SIGKILL cannot be trapped by anyone; if that is what is happening
# we will see it in sway's exit status instead.
forward() {
    record "wrapper got SIG$1 -> forwarding to sway pid ${sway_pid:-none}"
    if [ -n "$sway_pid" ]; then
        kill -s "$1" "$sway_pid" 2>/dev/null || true
    fi
}
for _sig in HUP INT TERM USR1 USR2; do
    # shellcheck disable=SC2064  # expand _sig now, deliberately
    trap "forward $_sig" "$_sig"
done
unset _sig

record "=== sway starting (level ${SWAY_LOG_LEVEL:-verbose}, pid $$) ==="

systemd-cat --identifier=sway --stderr-priority=info \
     sway "${LOG_FLAG[@]}" "$@" &
# systemd-cat execs sway in place, so this PID is sway's own.
sway_pid=$!

# `wait` returns early (128+N) when a trapped signal arrives, even though the
# child is still running. Loop until the child is genuinely reaped, otherwise
# a forwarded signal would be misreported as sway's own death.
status=0
while :; do
    wait "$sway_pid"
    status=$?
    kill -0 "$sway_pid" 2>/dev/null || break
done

if [ "$status" -gt 128 ]; then
    _n=$(( status - 128 ))
    _name=$(kill -l "$_n" 2>/dev/null || true)
    record "sway KILLED BY SIG${_name:-?} (signal $_n, status $status)"
else
    record "sway exited normally (status $status)"
fi
record "=== session over, $(uptime -p 2>/dev/null) ==="

exit "$status"
