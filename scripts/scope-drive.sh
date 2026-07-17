#!/usr/bin/env bash
# scope-drive.sh — drive `scope --headless` from a shell (or an AI agent).
#
# Two transports, one API. Pick with SCOPE_TRANSPORT:
#
#   pipe  (default) — no tmux, no PTY. scope runs in the background reading a
#                     FIFO (held open so it survives across shell invocations)
#                     and writing output to a file. This is the simplest way
#                     for an agent to hold a back-and-forth session, and needs
#                     a scope build with stdin support (it reads a piped stdin
#                     directly instead of demanding a terminal).
#
#   tmux            — scope runs inside a tmux pane; keystrokes are injected
#                     with send-keys and the screen is read with capture-pane.
#                     Use this for a live, human-watchable session, or with an
#                     older scope that still requires a real terminal/PTY.
#
# The same functions work for both:
#   source scope-drive.sh
#   scope_start serial /dev/ttyUSB0 115200      # or: scope_start rtt <target> <chan>
#   scope_read                                   # confirm "Connected ..."
#   scope_send 'AT+VERSION?'                      # raw passthrough: sends "...\r"
#   scope_wait_for 'OK' 5                         # poll output until a reply lands
#   scope_cmd '!filter ERROR'                     # Ctrl+K + a scope command + Enter
#   scope_cmd '$de ad be ef'                      # send raw hex bytes
#   scope_quit                                    # clean quit -> "See you later ^^"
#   scope_cleanup                                 # tear the session down
#
# Env knobs:
#   SCOPE_TRANSPORT  pipe (default) | tmux
#   SCOPE_BIN        scope binary (default: `scope` on PATH, else ./target/{debug,release}/scope)
#   SCOPE_SESSION    session name (default: scope) — tmux session / pipe dir suffix
#   SCOPE_OPTS       global flags before the subcommand, e.g. '-t tags.yml'
#   SCOPE_WAIT       seconds to settle after each send (default 0.4)
#   SCOPE_DIR        pipe transport state dir (default: $TMPDIR/scope-drive-$SCOPE_SESSION)
#   SCOPE_COLS / SCOPE_ROWS   tmux virtual terminal size (default 200 x 50)

: "${SCOPE_TRANSPORT:=pipe}"
: "${SCOPE_SESSION:=scope}"
: "${SCOPE_WAIT:=0.4}"
: "${SCOPE_COLS:=200}"
: "${SCOPE_ROWS:=50}"
: "${SCOPE_DIR:=${TMPDIR:-/tmp}/scope-drive-$SCOPE_SESSION}"

_scope_bin() {
  if [ -n "${SCOPE_BIN:-}" ]; then echo "$SCOPE_BIN"; return; fi
  if command -v scope >/dev/null 2>&1; then echo scope; return; fi
  if [ -x ./target/debug/scope ]; then echo ./target/debug/scope; return; fi
  if [ -x ./target/release/scope ]; then echo ./target/release/scope; return; fi
  echo scope
}

# Strip ANSI escapes + carriage returns and squeeze blank runs, for readability.
_scope_clean() {
  local esc
  esc=$(printf '\033')
  sed -E "s/${esc}\[[0-9;?]*[ -/]*[@-~]//g; s/${esc}[()][A-Za-z]//g; s/${esc}[=>]//g" \
    | tr -d '\r' | sed -e 's/[[:space:]]*$//' | cat -s
}

# ---------------------------------------------------------------------------
# Public API — dispatches to the selected transport.
# ---------------------------------------------------------------------------
scope_start()     { _scope_"${SCOPE_TRANSPORT}"_start "$@"; }
scope_send()      { _scope_"${SCOPE_TRANSPORT}"_send "$1"; }
scope_send_raw()  { _scope_"${SCOPE_TRANSPORT}"_send_raw "$1"; }
scope_cmd()       { _scope_"${SCOPE_TRANSPORT}"_cmd "$1"; }
scope_read()      { _scope_"${SCOPE_TRANSPORT}"_read "${1:-3000}"; }
scope_read_raw()  { _scope_"${SCOPE_TRANSPORT}"_read_raw "${1:-3000}"; }
scope_quit()      { _scope_"${SCOPE_TRANSPORT}"_quit; }
scope_running()   { _scope_"${SCOPE_TRANSPORT}"_running; }
scope_cleanup()   { _scope_"${SCOPE_TRANSPORT}"_cleanup; }

# scope_wait_for <regex> [timeout-seconds] — poll (every 200 ms) until match.
scope_wait_for() {
  local pat="$1" timeout="${2:-5}" i=0 max
  max=$(( ${timeout%%.*} * 5 ))
  [ "$max" -lt 1 ] && max=1
  while [ "$i" -lt "$max" ]; do
    if scope_read | grep -qE -- "$pat"; then return 0; fi
    sleep 0.2; i=$((i + 1))
  done
  return 1
}

# ===========================================================================
# pipe transport — background scope + a FIFO held open by a "holder" process.
# ===========================================================================
_scope_pipe_start() {
  local kind="$1"; shift
  local bin; bin="$(_scope_bin)"
  _scope_pipe_cleanup
  mkdir -p "$SCOPE_DIR"
  mkfifo "$SCOPE_DIR/in"
  : > "$SCOPE_DIR/out"

  # The holder keeps the FIFO's write end open so scope never sees EOF between
  # our sends; without it the first `printf >fifo` closing would quit scope.
  nohup sh -c "sleep 2147483647 > '$SCOPE_DIR/in'" >/dev/null 2>&1 &
  disown 2>/dev/null
  echo $! > "$SCOPE_DIR/holder.pid"

  nohup sh -c "$bin ${SCOPE_OPTS:-} --headless $kind $* < '$SCOPE_DIR/in' > '$SCOPE_DIR/out' 2>&1" \
    >/dev/null 2>&1 &
  disown 2>/dev/null
  echo $! > "$SCOPE_DIR/scope.pid"

  sleep 1.2
  if grep -qE 'Failed to initialize input reader|Cannot enable terminal raw mode' \
       "$SCOPE_DIR/out" 2>/dev/null; then
    echo "scope-drive: this scope build lacks stdin support (it needs a PTY)." >&2
    echo "scope-drive: re-run with SCOPE_TRANSPORT=tmux." >&2
    _scope_pipe_cleanup
    return 1
  fi
  _scope_pipe_read 3000
}

_scope_pipe_write() { printf '%s' "$1" > "$SCOPE_DIR/in"; sleep "$SCOPE_WAIT"; }
_scope_pipe_send()     { _scope_pipe_write "$(printf '%s\r' "$1")"; }    # raw passthrough + CR
_scope_pipe_send_raw() { _scope_pipe_write "$1"; }                        # no Enter
_scope_pipe_cmd()      { _scope_pipe_write "$(printf '\013%s\r' "$1")"; } # Ctrl+K + cmd + Enter
_scope_pipe_read()     { tail -n "${1:-3000}" "$SCOPE_DIR/out" 2>/dev/null | _scope_clean; }
_scope_pipe_read_raw() { tail -n "${1:-3000}" "$SCOPE_DIR/out" 2>/dev/null; }

_scope_pipe_quit() {
  printf '\013\021' > "$SCOPE_DIR/in" 2>/dev/null   # Ctrl+K, Ctrl+Q
  sleep 0.5
  _scope_pipe_read 3000 | tail -5
}

_scope_pipe_running() {
  [ -f "$SCOPE_DIR/scope.pid" ] && kill -0 "$(cat "$SCOPE_DIR/scope.pid")" 2>/dev/null
}

_scope_pipe_cleanup() {
  [ -f "$SCOPE_DIR/scope.pid" ]  && kill "$(cat "$SCOPE_DIR/scope.pid")"  2>/dev/null
  [ -f "$SCOPE_DIR/holder.pid" ] && kill "$(cat "$SCOPE_DIR/holder.pid")" 2>/dev/null
  rm -rf "$SCOPE_DIR"
}

# ===========================================================================
# tmux transport — scope in a pane, send-keys in, capture-pane out.
# ===========================================================================
_scope_tmux_start() {
  local kind="$1"; shift
  local bin; bin="$(_scope_bin)"
  tmux kill-session -t "$SCOPE_SESSION" 2>/dev/null
  sleep 0.3
  # `sleep 86400` keeps the pane alive after scope exits so scope_read can still
  # show the final "See you later ^^" line.
  tmux new-session -d -s "$SCOPE_SESSION" -x "$SCOPE_COLS" -y "$SCOPE_ROWS" \
    "$bin ${SCOPE_OPTS:-} --headless $kind $*; printf '\n[scope exited]\n'; sleep 86400"
  sleep 1.2
  _scope_tmux_read 3000
}

_scope_tmux_send() {
  tmux send-keys -t "$SCOPE_SESSION" -l -- "$1"
  tmux send-keys -t "$SCOPE_SESSION" Enter
  sleep "$SCOPE_WAIT"
}
_scope_tmux_send_raw() {
  tmux send-keys -t "$SCOPE_SESSION" -l -- "$1"
  sleep "$SCOPE_WAIT"
}
_scope_tmux_cmd() {
  tmux send-keys -t "$SCOPE_SESSION" C-k; sleep 0.2
  tmux send-keys -t "$SCOPE_SESSION" -l -- "$1"
  tmux send-keys -t "$SCOPE_SESSION" Enter
  sleep "$SCOPE_WAIT"
}
_scope_tmux_read() {
  tmux capture-pane -t "$SCOPE_SESSION" -p -S "-${1:-3000}" 2>/dev/null \
    | sed -e 's/[[:space:]]*$//' | cat -s
}
_scope_tmux_read_raw() {
  tmux capture-pane -t "$SCOPE_SESSION" -p -e -S "-${1:-3000}" 2>/dev/null
}
_scope_tmux_quit() {
  tmux send-keys -t "$SCOPE_SESSION" C-k; sleep 0.2
  tmux send-keys -t "$SCOPE_SESSION" C-q; sleep 0.5
  _scope_tmux_read 3000 | tail -5
}
_scope_tmux_running() {
  tmux has-session -t "$SCOPE_SESSION" 2>/dev/null
}
_scope_tmux_cleanup() {
  tmux kill-session -t "$SCOPE_SESSION" 2>/dev/null
}

# scope_key <tmux-key> [...]  — tmux transport only (send a named key).
scope_key() {
  if [ "$SCOPE_TRANSPORT" != tmux ]; then
    echo "scope_key needs SCOPE_TRANSPORT=tmux" >&2; return 1
  fi
  tmux send-keys -t "$SCOPE_SESSION" "$@"
  sleep "$SCOPE_WAIT"
}
