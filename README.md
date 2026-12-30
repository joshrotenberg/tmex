# tmex

A tmux client for Elixir that is safe to drive from programs: private servers,
id-based handles, guarded input, and explicit outcomes.

tmex knows nothing about the programs running in its panes. Drivers for
specific TUIs (Claude Code, Codex, and others) live in a separate package,
[tmex_agents](https://github.com/joshrotenberg/tmex_agents), built on top of it.

Requires Elixir 1.18+ on OTP 27+ and tmux 3.5a+.

## Install

<!-- x-release-please-start-version -->
```elixir
def deps do
  [
    {:tmex, "~> 0.1.1"}
  ]
end
```
<!-- x-release-please-end -->

## Quick start

```elixir
# A private server, supervised; the socket is removed when it stops.
{:ok, server} = Tmex.Server.start_link(name: :agents, size: {200, 50})

# Spawn a program as the pane's own process (no shell), with an explicit env.
{:ok, pane} =
  Tmex.spawn(server, ["claude", "--session-id", id],
    cwd: "/work/repo",
    env: %{"TERM" => "xterm-256color"},
    log: "/tmp/agent-1.log"       # pipe-pane from the first byte
  )

# Read the visible screen (with -e so dim placeholder text is distinguishable).
{:ok, %Tmex.Screen{rows: rows, cursor: {x, y}, size: {w, h}}} = Tmex.capture(pane)

# Is anyone else at the keyboard? Refuse to type over a person.
{:ok, clients} = Tmex.clients(pane)
:ok = Tmex.Guard.no_writable_client(pane)

# Paste text (any length, multi-line), then submit as a separate step.
:ok = Tmex.paste(pane, prompt)
:ok = Tmex.keys(pane, [:enter])

# Pane state: dead, exit status, copy mode, synchronized.
{:ok, %Tmex.PaneState{dead?: false, in_mode?: false}} = Tmex.state(pane)

# Hand a pane to a person: a complete shell command to attach.
Tmex.attach_command(pane)
#=> "env -u TMUX tmux -S /tmp/tmex-501/agents.sock attach -t '=agents'"

# Stop: guarded kill; the server cleans up its socket on terminate.
:ok = Tmex.kill(pane)
```

## Run a job beside an existing pane

Start a program in the anchor pane's window and leave focus where it was.
Use the returned pane handle to wait for the exit and read the output.

```elixir
{:ok, job} = Tmex.split(pane, ["mix", "test"], direction: :below, percent: 30)
{:ok, %Tmex.PaneState{status: status}} = Tmex.Wait.dead(job, timeout_ms: 60_000)
{:ok, screen} = Tmex.capture(job)
{:ok, earlier_rows} = Tmex.scrollback(job, 100)
```

Scrollback returns up to the requested number of rows above the visible
screen, oldest first. It is limited by the pane's retained history
(`history-limit` in tmux, normally 2,000 rows). An active alternate screen
has no scrollback. Use visible capture for what the pane shows now.

Pass `target: :pane` to focus a live pane when attaching to a split window.
For a read-only attach, use `Tmex.attach_command(pane, target: :pane, readonly: true)`.
Pane targeting changes shared focus. The command checks the pane's
identity and refuses if a writable client could be affected.

## Why

Scripting tmux looks easy until a program depends on it. The failures are
quiet: a session name resolves to the wrong pane, a server restart reuses
`%0`, a person's copy mode swallows an Enter, a timed-out command already ran.
tmex turns the rules learned driving real TUIs through tmux into an API that
makes the safe path the default.

## Principles

| Rule | What tmex does |
| --- | --- |
| Ids are the only handles | Every create returns `%Tmex.Pane{}` with pane id, pane pid and server identity. Nothing is resolved by name afterwards. |
| Every pane command is guarded | Identity check and action run in one tmux invocation (`if-shell -F`), so a restarted server's `%0` is never hit. |
| Validate before dispatch | Bad arguments are rejected before any tmux process starts, so "nothing was sent" is provable. |
| Return outcomes, never retry | Writes return `:ok`, `{:error, :not_sent, reason}`, `{:error, :failed, reason}` or `{:error, :indeterminate, reason}`. |
| Private server, empty config | Servers tmex starts use their own socket and `-f /dev/null`. A person's tmux and plugins are never touched. |
| Text never enters argv | Text goes through `load-buffer` from a 0600 temp file and a bracketed `paste-buffer`. |
| Capabilities from the server | Features are probed with `list-commands`, not inferred from version numbers. |

## tmux versions

Floor 3.5a. Developed against 3.8a on macOS; tested on 3.5a, 3.7c and 3.8.
Version-dependent behaviour is detected from the running server.

## Non-goals

- Reading results or turn completion from a screen. That belongs to drivers,
  and drivers should take it from the program's own files or hooks.
- Supporting every tmux release.
- Windows.

## Prior art

- clj-tmux (Clojure): the reference design for transport and formats.
- `libtmux` on hex (Elixir, third party): typed outcomes and deadlines; tested
  gaps were a 995-byte send cap, no paste, no session size or env, no output
  streaming.
- awslabs/cli-agent-orchestrator: drives agent TUIs through tmux in production.

## Documentation

API reference on [HexDocs](https://hexdocs.pm/tmex). Design notes and the
v0.1 decision record are in [docs/design.md](https://github.com/joshrotenberg/tmex/blob/main/docs/design.md)
(not published to Hex).

## Development

    mix deps.get
    mix quality          # hex.audit, unused deps, format, compile -Werror, credo --strict, tests
    mix quality.types    # Dialyzer
    mix docs --warnings-as-errors

Tests start private tmux servers with an empty config; they never touch a
person's tmux server. See [AGENTS.md](https://github.com/joshrotenberg/tmex/blob/main/AGENTS.md) for conventions and releasing.

## License

MIT. See [LICENSE](https://github.com/joshrotenberg/tmex/blob/main/LICENSE).
