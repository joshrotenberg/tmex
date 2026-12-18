# tmex

A tmux client for Elixir that is safe to drive from programs: private servers,
id-based handles, guarded input, and explicit outcomes.

> Status: v0.1, early. Design notes in [docs/design.md](docs/design.md).
> Requires Elixir 1.18+ and tmux 3.5a+ on macOS or Linux.

## Installation

```elixir
def deps do
  [
    {:tmex, "~> 0.1"}
  ]
end
```

tmex knows nothing about the programs running in its panes. Drivers for
specific TUIs (Claude Code, Codex, and others) live in a separate package
built on top of it.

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

## Usage (target API)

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

## v0.1 scope

1. `Tmex.Server`: private socket, empty config, identity `#{pid}:#{start_time}`, config tag, socket cleanup.
2. Subprocess transport with deadlines; stderr classified into typed errors.
3. `spawn/3`: placeholder pane, `remain-on-exit`, `pipe-pane`, `respawn-pane -k` with `env --` and explicit `PATH`.
4. `paste/3` (named buffer, `-p -r -d`, input sanitizing) and `keys/2` (validated named keys, one call per key).
5. `capture/2` (visible screen, optional `-e`, size and cursor included) and `state/1`.
6. `clients/1` and the writable-client check.
7. `kill/1` guarded by server identity; dead-pane exit status with the short re-list for late statuses.

8. `Tmex.Lock`: per-pane send lock across check, paste and Enter.

v0.1 talks only to private servers tmex started. Processes run under
[forcola](https://github.com/joshrotenberg/forcola), so a timed-out tmux
client or an owned server never outlives its caller.

Later: a control-mode client (`Tmex.Control`) for output notifications and
cheap queries, `wait-for`, format subscriptions, record and replay fixtures,
attaching to servers tmex did not start.

## Non-goals

- Reading results or turn completion from a screen. That belongs to drivers,
  and drivers should take it from the program's own files or hooks.
- Supporting every tmux release.
- Windows.

## tmux versions

Floor 3.5a. Developed against 3.8a on macOS; tested on 3.5a, 3.7c and 3.8.
Version-dependent behaviour is detected from the running server.

## Prior art

- clj-tmux (Clojure): the reference design for transport and formats.
- `libtmux` on hex (Elixir, third party): typed outcomes and deadlines; tested
  gaps were a 995-byte send cap, no paste, no session size or env, no output
  streaming.
- awslabs/cli-agent-orchestrator: drives agent TUIs through tmux in production.

## License

MIT. See [LICENSE](https://github.com/joshrotenberg/tmex/blob/main/LICENSE).
