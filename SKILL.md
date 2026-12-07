---
name: scope-headless
description: Talk to a serial port / UART / COM port or an RTT target through the `scope` monitor in headless mode — connect, send text/commands/raw bytes, and read the device's replies, all without the TUI. Also runs Lua plugin test suites (`--test`, for CI) and simulates a device with no hardware (the `sim` port). Use whenever the user asks to interact with, read from, send data to, test, or debug a serial device or an RTT target from the terminal.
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

> **Newer features need `scope` 0.7.0 or later** — the `sim` port, `--plugin` /
> `--test`, `!test`, `!help`, the `$$` escape and RTT's `--elf` / `--addr` /
> `--speed`. Check with `scope --version`.

## Prerequisites

```bash
which scope           # the scope binary on PATH …
scope --version       # 0.7.0+ for the features marked below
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

`scope_start` passes its arguments straight to `scope`, so the RTT options (0.7.0+)
go after the channel — see [RTT control block](#rtt-control-block-070).

**Always pass the port and baud (or target and channel).** Launched without them
(`scope --headless serial`), scope opens an interactive picker when it has a real
terminal — in the `tmux` transport that is the pane, and the picker blocks the
session waiting for a choice. Piped (the default transport) it skips the picker and
starts **disconnected** instead, so you would see no `Connected` line.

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
    (`, _ - . space` separate bytes). **`$$` sends a literal `$`** (0.7.0+):
    `$$01` is the text `$01`, and `$41$$41` is `A$41`. Before 0.7.0 a lone `$`
    was always a hex marker, so a `$` could not be sent as text.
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
`!plugin load|reload|unload <arg>`, `!plugin install|uninstall <arg>` and
`!plugin list` (0.7.0+: install also auto-loads the plugin in every later session),
`!<plugin> <cmd>`, `!test ...` (plugin test suites, see below), `!help`, `!ipsum
rx|tx|...` (inject fake data for a no-hardware smoke test), and `!exit`/`!quit`.

**Ask scope instead of guessing** (0.7.0+): `!help` lists the built-in commands,
`!help <command>` (or `!<command> -h`) shows one command's forms, and `!help
<plugin>` lists a loaded plugin's commands, its tests and its `M.help` texts. Every
command-bar error reads `<what is wrong> (see !<cmd> --help)`; an unknown name gets a
"did you mean". Read the answers from the output like any other reply. A bare
`help` argument is *not* a help request: `!filter help` greps for "help".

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

## No hardware: the `sim` port (0.7.0+)

`sim` is a serial "port" with no device behind it: a Lua plugin plays the device.
Open it like any port — `scope_start serial sim 115200`, or `!serial connect sim
115200` — and it connects at once. Whatever scope writes (a typed line, a plugin's
`serial.send` / `send_and_wait`, `!send_file`) reaches the plugin's
`on_sim_recv(data)`; the plugin answers with `sim.send(msg)`, which scope receives
as if the wire had sent it. It works the same on every OS, so use it to develop and
check a flow when no device is plugged in. The bundled example is
`plugins/modem_sim.lua` in the scope-rs repo (an AT modem).

`sim.send` works only on the `sim` port; elsewhere it logs a warning and sends
nothing, so fake data never lands in a real session. For a quick plumbing check with
no plugin at all, `!ipsum rx` still injects data locally.

## Plugin test suites and CI (0.7.0+)

A plugin's `test_*` functions are tests; `setup_suite` / `teardown_suite` and
`setup_test` / `teardown_test` run around them, and `serial.send_and_wait(msg,
expected, timeout_ms)` is the call a test uses to talk to the device. From the
command bar:

| Command | Runs |
| --- | --- |
| `!test` | nothing: lists the loaded plugins that have tests |
| `!test <plugin> [test ...]` | every test of the plugin, or only the ones named |
| `!test <test> ...` | the named tests, in the loaded plugin that defines them |
| `!test stop` | stops the running suite |

Results print as `[plugin:test] [3/5] name: pass|fail|skip`, then a summary.

**One-shot, for CI or a script** — `--plugin <FILE>` (repeatable) loads plugins at
start-up and `--test "<args>"` runs `!test <args>` and **quits**, so no command bar
and no FIFO are needed:

```bash
scope --headless --plugin modem.lua --test modem serial /dev/ttyUSB0 115200
scope --headless --plugin modem_sim.lua --plugin auto_test.lua --test auto_test serial sim 115200
echo $?
```

scope waits up to 10 s for the interface to connect before it starts the suite, and
ends with `Test suite: N passed, M failed, K skipped`. The **exit code** is the
verdict:

| Code | Meaning |
| --- | --- |
| `0` | no test failed |
| `3` | at least one test failed |
| `4` | the suite did not run to its end (no such test, a plugin that failed to load, a stopped suite) |
| `1` / `2` | scope's own errors: a failed start-up (bad `config.toml`…) / a wrong argument |

With `--test`, scope does **not** quit when stdin ends, so a `</dev/null` stdin (as in
a CI job) is fine. When stdout is not a terminal, headless prints plain text with no
ANSI colors, so the output is safe to grep or store. Prefer this over the FIFO
session whenever the goal is "run the suite and tell me if it passed".

## RTT control block (0.7.0+)

Attaching to RTT means finding the control block in the target's RAM. scope now
probes the first 32 KiB of each RAM region in the chip's memory map, so the old slow
full-RAM sweep on parts whose RAM is not at `0x2000_0000` is gone. Pin it down to
skip scanning (options go after the channel):

```bash
scope_start rtt MIMXRT1020 0 --elf build/zephyr/zephyr.elf   # read _SEGGER_RTT from the ELF
scope_start rtt MIMXRT1020 0 --addr 0x20200410               # or give the address
scope_start rtt STM32F407 0 --speed 8000                     # probe clock in kHz (default 4000)
```

`--elf` is re-read on every attach, so re-flashing a build that moved the block needs
no restart; a stale ELF warns and falls back to scanning. `--addr` is taken at face
value, with **no** fallback scan.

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
- **Virtual (socat/PTY) serial ports on macOS** — fixed in scope 0.7.0. A macOS PTY
  refuses a baud rate, so scope now opens it without one and logs a warning before
  `Connected at …`; transport then works as on Linux. On **older** scope the PTY
  never connects and no wire bytes flow: upgrade, or use the `sim` port / `!ipsum rx`
  to test without hardware. Real USB-serial adapters were never affected.
- **TX while disconnected is dropped** (0.7.0+). Text sent while the port is down is
  discarded with one warning per disconnection — it no longer queues up and goes out
  in a burst on reconnect. Wait for the `Connected` line before sending, and resend
  after a reconnect.
- **Always clean up**: `scope_cleanup` removes the FIFO/background processes (pipe)
  or kills the tmux session. scope may drop a `.scope_history` file in the cwd.
