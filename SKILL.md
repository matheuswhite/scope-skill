---
name: scope-headless
description: Talk to a serial port / UART / COM port or an RTT target through the `scope` monitor in headless mode — connect, send text/commands/raw bytes, and read the device's replies, all without the TUI. Use whenever the user asks to interact with, read from, send data to, or debug a serial device or an RTT target from the terminal.
---

# Drive `scope --headless` to interact with serial / RTT

`scope` is a serial-monitor TUI. Its **headless mode** (`--headless`) drops the TUI
and becomes a transparent **raw byte bridge**: bytes received from the device print
straight to stdout, and input is encoded and sent straight to the wire. That makes
it the right tool for an agent to talk to a device.

## How to drive it — two transports

A recent `scope` reads its input from **either the keyboard or a piped stdin**, so
there are two ways to drive it. A bundled helper (`scripts/scope-drive.sh`) wraps
both behind one API — pick with `SCOPE_TRANSPORT`:

- **`pipe` (default, recommended for an agent).** No tmux, no PTY. `scope` runs in
  the background reading a FIFO and writing output to a file; you `printf` into the
  FIFO and read the file. Simplest to script, and the session survives across
  separate shell commands.
- **`tmux`.** `scope` runs in a tmux pane; keystrokes go in with `send-keys` and the
  screen is read with `capture-pane`. Use it for a live, human-watchable session —
  **or with an older `scope`** that still requires a real terminal (see below).

> **Version note.** The `pipe` transport needs a `scope` built with stdin support.
> Older builds demand a real terminal and abort on a pipe with `Failed to initialize
> input reader` / `Cannot enable terminal raw mode`. The helper detects that on
> startup and tells you to re-run with `SCOPE_TRANSPORT=tmux` (which always works).

## Prerequisites

```bash
which scope           # the scope binary on PATH …
# … or build it from the scope-rs checkout:  cargo build --bin scope
which tmux            # only needed for SCOPE_TRANSPORT=tmux
```

## Fast path — the helper script

```bash
source "$(dirname "$0")/scripts/scope-drive.sh"   # adjust path to this skill dir
# export SCOPE_BIN=/path/to/scope-rs/target/debug/scope   # if scope isn't on PATH
# export SCOPE_TRANSPORT=tmux                             # to use tmux instead of pipe

scope_start serial /dev/ttyUSB0 115200   # connect (see `scope list` to find ports)
scope_read                               # expect: [serial] Connected at "..." with 115200bps

scope_send 'AT+VERSION?'                  # type + Enter — raw passthrough sends "...\r"
scope_wait_for 'OK|ERROR|VERSION' 5       # poll output until the reply lands
scope_read                                # show what the device sent back

scope_cmd '!filter TEMP'                  # run a scope command via the command bar
scope_cmd '$de ad be ef'                  # send raw hex bytes
scope_cmd '@reset'                        # expand a @tag from the tag file

scope_quit                                # clean shutdown -> "See you later ^^"
scope_cleanup                             # tear the session down
```

RTT is identical, only the launch differs:

```bash
scope_start rtt STM32F407 0               # <target> <channel>; then read/wait/send as above
```

Function reference (same in both transports): `scope_start`, `scope_send`,
`scope_send_raw` (no Enter), `scope_cmd`, `scope_read [lines]`, `scope_read_raw`,
`scope_wait_for <regex> [secs]`, `scope_quit`, `scope_running`, `scope_cleanup`.
`scope_key <named-key>` (e.g. `C-c`, `Up`) is tmux-only. Knobs: `SCOPE_TRANSPORT`,
`SCOPE_BIN`, `SCOPE_SESSION`, `SCOPE_OPTS` (global flags before the subcommand, e.g.
`SCOPE_OPTS='-t tags.yml'`), `SCOPE_WAIT`, `SCOPE_DIR` (pipe), `SCOPE_COLS`/`SCOPE_ROWS` (tmux).

## How it behaves (read before trusting the output)

### Finding the port

```bash
scope list            # lists serial ports; use -v/--verbose for details
```

### Confirming the connection

On a successful connect scope logs a success line — in headless it renders as
black-on-bright-green ANSI: `[serial] Connected at "/dev/ttyUSB0" with 115200bps`
(RTT: an equivalent connect log). If you never see it, the port didn't open (wrong
path, busy, permissions) — scope keeps retrying silently.

### Sending data — two paths, two line endings

- **Raw passthrough** (`scope_send`, `scope_send_raw`): input is sent as-is.
  `scope_send 'AT'` sends `AT\r` (Enter → a single **CR**, not CRLF). Control keys
  go through too (in tmux, `scope_key C-c` sends `0x03`), so you can drive an
  interactive device shell.
- **Command bar** (`scope_cmd`): sends `Ctrl+K`, the text, then Enter. Plain text
  here is sent with **`\r\n`** appended. This path also parses:
  - `$..` **hex** → raw bytes: `$de ad be ef`, `$deadbeef`, `$de$ad` are equivalent
    (`, _ - . space` separate bytes).
  - `@name` **tags** → the value from the tag file (`tags.yml` by default; set
    another with `SCOPE_OPTS='-t path.yml'`).
  - `!...` **scope commands** (below).

Pick the command bar when you need CRLF framing, exact bytes, or a tag; pick raw
passthrough for free-form typing and interactive shells.

### Reading replies — there is NO local echo

Headless discards transmitted bytes locally, so **what you send never appears in the
output** — only bytes the device sends back (RX) do. To confirm a command was
accepted, look for the device's response, not your own input. RX is forwarded
byte-by-byte the moment it arrives (no line buffering), so partial lines and ANSI
sequences show up live. Always give the device a beat to answer: `scope_wait_for
<pattern>` polls for you.

### Commands that work in headless — and ones that are silently ignored

**Work in headless:** `!serial connect|disconnect`, `!rtt connect|disconnect`,
`!disconnect`, `!connect [port|target] [baud|channel]`, `!rtt read <addr> [size]`,
`!flow none|sw|hw` (serial), `!send_file <path>`, `!log system <level>`,
`!plugin load|reload|unload <arg>` and `!<plugin> <cmd>`, `!ipsum rx|tx|...` (inject
fake data for a no-hardware smoke test), and `!exit`/`!quit`.

**Ignored / no-ops in headless** — do not rely on them: `!filter`, `!mute`,
`!rename`, and the TUI keys (search, clear, save, record, scroll, copy). Filter the
*reads* yourself (`scope_read | grep ...`) instead of `!filter`.

### Modes and the keys that switch them

- Starts in **raw passthrough**. `Ctrl+K` (byte `0x0b`) opens the **command bar**.
- From the command bar: **Enter** runs the command (empty Enter just cancels) and
  returns to raw; **Esc** cancels back to raw *without quitting*; **`Ctrl+Q`**
  (byte `0x11`) quits.
- In raw passthrough, **Esc** is sent to the wire; it does *not* quit. Quit only via
  `Ctrl+K`→`Ctrl+Q` or `!exit`.

## Without the helper

**One-shot batch over a pipe (no tmux, no PTY)** — send a batch, capture the output,
done. Keep stdin open long enough (the `sleep`) for the reply before EOF quits scope:

```bash
( printf '\x0b!ipsum rx\r'; sleep 2; printf '\x0b\x11' ) \
  | scope --headless serial /dev/ttyUSB0 115200 > out.txt
#   \x0b = Ctrl+K, \r = Enter, \x0b\x11 = Ctrl+K then Ctrl+Q (quit)
```

**Persistent pipe session** — a FIFO held open by a background writer keeps scope
alive between commands:

```bash
mkfifo in
scope --headless serial /dev/ttyUSB0 115200 < in > out.txt 2>&1 &
sleep 2147483647 > in &                 # holder: keeps the FIFO's write end open
printf 'AT+VERSION?\r'  > in            # send (Ctrl+K + '!cmd' + Enter for commands)
# read out.txt; repeat …
printf '\x0b\x11'       > in            # quit
```

**tmux** (for an older scope, or a live pane):

```bash
tmux new-session -d -s scope -x 200 -y 50 "scope --headless serial /dev/ttyUSB0 115200; sleep 86400"
tmux send-keys -t scope -l 'AT'; tmux send-keys -t scope Enter    # send (-l = literal)
tmux capture-pane -t scope -p                                    # read
tmux send-keys -t scope C-k; tmux send-keys -t scope C-q          # quit
tmux kill-session -t scope
```

## Gotchas

- **No local echo** — your input never shows in the output; only device RX does.
  This is the most common source of "did my send work?" confusion.
- **stdin EOF quits scope** (pipe transport, no keyboard). For a back-and-forth
  session keep stdin open — the helper's FIFO holder does this; for a one-shot pipe
  wrap the sends in `( ... ; sleep N ) |` so the reply arrives before EOF.
- **Raw Enter is CR only** (`\r`). If a device expects `\r\n` or `\n`, send via
  `scope_cmd '<text>'` (adds `\r\n`) or emit exact bytes with `$0d 0a`.
- **Virtual (socat/PTY) serial ports don't transport bytes on macOS.** The
  `serialport` crate can't set the baud rate via ioctl on a macOS PTY, so scope
  neither reads nor writes wire bytes there. Everything else (command bar, RX
  display, quit) still works, and `!ipsum rx` injects data locally, so use that to
  smoke-test the plumbing without hardware. On Linux and with real USB-serial
  adapters, transport works normally.
- **Always clean up**: `scope_cleanup` removes the FIFO/background processes (pipe)
  or kills the tmux session. scope may drop a `.scope_history` file in the cwd.
