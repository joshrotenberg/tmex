# tmex design

Status: draft for review, 2026-12-18. Source for every rule below:
"Driving the Claude Code and Codex TUIs through tmux" (gist e5fe0ddb,
2026-12-17 edition), Part I. Section numbers (T3.4 and so on) refer to it.

## Goals

- A general tmux client for Elixir. No knowledge of what runs in a pane.
- Safe by default for programs that type into panes other programs or
  people may also see.
- A base for a separate driver package (Claude Code and Codex first) that
  adds screen classification, gated submit and provider state.

## Layers and modules

| Layer | Module | Responsibility | Notes |
| --- | --- | --- | --- |
| Transport | `Tmex.Transport.Cmd` | Run one tmux command with a deadline; stdout, stderr, exit (`Forcola.run/2`) | v0.1 |
| Transport | `Tmex.Control` | One control-mode client: FIFO callers, notifications (`Forcola.Duplex`) | opt-in via `control:` (T2.2, #8) |
| Server | `Tmex.Server` | Socket, config, environment, identity, ownership, cleanup | GenServer, v0.1 |
| Queries | `Tmex.Format` | Build `-F` formats with random record markers; parse records | v0.1 (T4.3) |
| Handles | `Tmex.Pane`, `Tmex.Session` | Structs carrying ids plus server identity and pane pid | v0.1 (T5.3) |
| Input | `Tmex.paste/3`, `Tmex.keys/3` | Buffer load and bracketed paste; validated named keys | v0.1 (T6, T7) |
| Output | `Tmex.capture/2`, `Tmex.Screen` | Visible screen with size and cursor; optional `-e` | v0.1 (T8) |
| Waiting | `Tmex.Wait` | Predicates with deadlines over samples; `pane_dead` | polling, or output-driven with `control:`; `dead/2` on `wait-for` (T9, #9) |
| Clients | `Tmex.clients/1`, `Tmex.Guard` | Who is attached; writable-client check | v0.1 (T10) |
| Lifecycle | `Tmex.kill/1`, `Tmex.Server.stop/1` | Guarded kill, socket removal | v0.1 (T11) |
| Errors | `Tmex.Error` | stderr classification into typed reasons | v0.1 (T12, T3.6) |

## Server

Two ownership modes, chosen at start:

| Mode | How | Panes outlive the BEAM? | Use |
| --- | --- | --- | --- |
| `:owned` | `tmux -S <dir>/server -f /dev/null -D` as a `Forcola.Daemon` child in a new 0700 dir; stop by signalling the child | No | tests, short-lived tools (T3.4) |
| `:detached` | `start-server ; set-option -s exit-empty off`, private `-S` socket, owner token in a server option | Yes | agents a person may attach to or take over |

Watch and take-over need `:detached`, so it is the default for drivers;
`:owned` is the default in tests.

Rules for both:

- `-u` on every invocation; `-f /dev/null` on every command that is not the
  one allowed to create the server (T3.1).
- `-N` on every short-lived client once the server exists (T10.1).
- Minimal server environment (HOME, LANG, LC_*, LOGNAME, PATH, SHELL, TMPDIR,
  USER); unset TMUX, TMUX_PANE, VISUAL, EDITOR (T3.1, T3.3).
- Socket path length checked before start: 103 bytes macOS, 107 Linux (T3.2).
- Identity `#{pid}:#{start_time}` plus `#{version}` and `#{socket_path}`,
  read in one call and stored on every handle (T3.5).
- Owner token in `@tmex_owner`; checked before destructive actions (T3.5).
- Turn off `synchronize-panes`, `exit-unattached`, `destroy-unattached`.

## Handles and targets

- Panes are addressed only by `%N`, validated as `%0` or `%[1-9]\d*` (T4.1).
- `%Tmex.Pane{id, pid, server: {pid, start_time}, socket}`. All four
  identity fields are compared on use (T5.3).
- Session names: map `.` to `+`, always target with a leading `=` (T4.1).
- `pane-created` hook saves the pid in `@tmex_pid` so a dead pane can still
  be told from a respawn (T5.3).

## Guarded commands

Every pane read or write runs as one invocation:

```
if-shell -F '#{&&:#{==:#{pid}:#{start_time},<srv>},<extra>}' 'display-message -p ok ; <cmd>'
```

- The `ok` line separates a refused guard from an empty result (T5.5).
- Only `[A-Za-z0-9%-]` words go inside the guarded command. Text never
  does; it travels by `load-buffer` from a temp file (T5.5, T6.2).
- `<extra>` adds `#{pane_synchronized}` for keys and `#{pane_in_mode}` when
  the caller asks to refuse in copy mode (T7.2, T7.4).

## Arguments and formats

- argv is a list. Reject NUL. Escape a trailing `;`. `--` before
  positionals. Shell-quote a one-element program argv, or always launch via
  `/usr/bin/env --` (T4.2, T5.1).
- Long command lines go on stdin through `source-file -` with an `ok`
  receipt; the client limit is about 16 KiB (T4.2).
- Formats: fields joined by a random per-request marker, records ended by
  another; an empty id field means gone (T4.3).
- Arguments that carry env values or program args are marked secret in any
  trace (T4.2).

## Spawn

1. `new-session -d` (or `new-window -d`) at an explicit size, `-P -F` for ids,
   running a placeholder (`cat`).
2. `set-option -p remain-on-exit on`, empty `remain-on-exit-format`.
3. Optional `pipe-pane -o` to a log.
4. `respawn-pane -k -c <dir> -e K=V -- /usr/bin/env PATH=<path> <program> <args>`.
5. `window-size manual` on the window (never `-g`) (T3.3).
6. Check the cwd exists first; tmux does not fail on a missing one (T5.1).

## Input

- `paste/3`: sanitize (CRLF and CR to LF; reject bytes below 0x20 except LF
  and tab, and 0x7f), `load-buffer -b <unique> <0600 temp file>`, then guarded
  `paste-buffer -p -r -d -b <buf> -t %N`; `delete-buffer` if the paste fails
  (T6.2, T6.3).
- Pane whose foreground is a shell: paste with no flags (stale 2004 mode, T6.2).
- `keys/3`: one call per named key from a closed set, default 100 ms apart;
  text is refused while the caller says a menu is showing (T7, T7.1).
- Outcomes: `:ok`, `{:error, :not_sent, r}`, `{:error, :failed, r}`,
  `{:error, :indeterminate, r}`. Never retried by tmex (T6.6, T12).
- `Tmex.Lock`: per-pane send lock held by a caller across check, paste,
  pause and Enter; in-process, with `Forcola.Lock` for other OS processes (T10.4).

## Output and waiting

- `capture/2` returns `%Tmex.Screen{rows, cursor, size, in_mode?, dead?}` in
  one guarded call; visible screen only by default, `-e` optional (T8).
- A screen comparison includes size and cursor (T6.5).
- `Tmex.Wait.until(pane, pred, timeout:, interval:)` samples and returns
  `{:ok, screen}` or `{:error, :timeout, last_screen}`.
- Exit: `state/1` reads dead, status and signal; empty status on a dead pane
  is re-read after 5, 15 and 30 ms, then reported unknown (T5.4).

## Clients and people

- `clients/1`: name, pid, readonly, control mode, session, window, activity.
  A failed or short listing is an error, never "no clients" (T10.1).
- `Tmex.Guard.no_writable_client/1`: the one-invocation check from T10.3.
- `attach_command/1`: a complete command with socket spelled out and TMUX
  cleared; omitted if any part has control or bidi characters (T10.6).
- Read-only watchers: `attach -r`; note they block `send-keys`, so keys use
  `send-keys -c ''` (T7.5, T10.2).

## Errors

Classify stderr with both ends anchored (T3.6):

| stderr | Reason |
| --- | --- |
| `no server running on …` / `error connecting to … (No such file or directory)` / `(Connection refused)` | `:no_server` |
| `can't find session:` / `can't find pane:` | `:not_found` |
| `duplicate session:` | `:duplicate` |
| `server exited unexpectedly` | `:unreachable` |
| `no current target` | `:no_target` (absence only for untargeted `list-panes -a`) |
| deadline hit | `:timeout` (write outcome `:indeterminate`) |
| anything else | `{:tmux, exit, stderr}` |

## Testing

- Each test gets an `:owned` server in a temp dir; never the user's server.
- Programs in panes are small fixtures (a raw-mode echo, a bracketed-paste
  reader) so input can be verified byte for byte.
- Live tmux tests are tagged; CI runs them on a version matrix.
- Record and replay of screens comes later, mainly for the driver package.

## tmux versions

Floor 3.5a. Develop on 3.8a (macOS); CI matrix 3.5a, 3.7c, 3.8.
Detection uses `list-commands`
usage text and probes, not `tmux -V` (T15). Known branches to plan for:
`pane_pid` after exit (stale before 3.8), paste sanitizing from 3.7,
`capture-pane -M` from 3.7, JSON `window_layout` on 3.8.

## Decisions (Josh, 2026-12-18, PR #1)

1. tmux floor: 3.5a. Develop on 3.8a; test matrix 3.5a, 3.7c, 3.8.
2. `load-buffer`: load from a 0600 temp file (`load-buffer -b <buf> <path>`),
   deleted after the call. No stdin half-close needed.
3. Per-pane send lock: in tmex (`Tmex.Lock`), since it is useful beyond agent drivers.
4. v0.1 talks only to private servers that tmex started.
5. Name: `tmex` for now.

## forcola

[forcola](https://github.com/joshrotenberg/forcola) (0.13, hex) runs OS
processes under a Rust shim that kills the whole process group on timeout or
BEAM death. It maps onto tmex as follows:

| tmex need | forcola piece | Fit |
| --- | --- | --- |
| Subprocess transport with a deadline; a timed-out client must not keep running (T2.1) | `Forcola.run/2` (mandatory `:timeout_ms`, group kill) | Good. Plain ports only close pipes on timeout. Cost per call vs. `System.cmd` to be measured, since tmux calls are about 5 ms. |
| `:owned` server, `tmux -D` as a child that dies with its owner (T3.4) | `Forcola.Daemon` under the server's supervisor | Good: BEAM death closes the protocol pipe and the shim kills the server's group. |
| Control-mode client `tmux -C`: commands in, LF-split lines out; closing stdin detaches (T2.2) | `Forcola.Duplex` (`send_line/3`, `send_eof/2`, pull or message delivery) | Likely good for `Tmex.Control` later. Check that lines are bytes split on LF only, with bare CR kept. |
| Per-pane send lock across OS processes (T10.4) | `Forcola.Lock` (fcntl, held by the shim) | Good as the cross-process layer under `Tmex.Lock`; an in-process lock covers one BEAM. |
| `load-buffer -` with text on stdin | `Forcola.run/2` closes the child's stdin at spawn | Not covered; the temp-file load (decision 2) is used instead. |

Detached servers (`:detached` mode) must outlive the BEAM, so they are
started with a plain run of `start-server`, not as a forcola daemon.

Proposal: make forcola a required dependency. tmex is POSIX-only like
forcola, and forcola's precompiled shims cover macOS and Linux (arm64 and
x86-64), so it costs no toolchain.
