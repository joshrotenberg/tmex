# AGENTS.md

## Project

tmex is a tmux client for Elixir that is safe to drive from programs:
private servers, id-based handles, guarded input and explicit outcomes.
Pre-1.0, published on Hex as `tmex`. Profile: lib.

## Layout

| Path | Contents |
|---|---|
| `lib/tmex.ex` | Public API: spawn, panes, paste, keys, capture, state, clients, attach_command, kill |
| `lib/tmex/server.ex` | Private tmux server (`:owned` and `:detached`), identity, ownership |
| `lib/tmex/guard.ex` | Guarded commands: identity check and action in one tmux invocation |
| `lib/tmex/lock.ex` | Per-pane send lock (in-BEAM, optional cross-process `fcntl` lock) |
| `lib/tmex/transport/cmd.ex` | Subprocess transport with deadlines (via forcola) |
| `lib/tmex/control.ex` | Control-mode client (`tmux -C`): commands and pane output notifications |
| `lib/tmex/{format,error,env,pane,wait}.ex` | Formats, error classification, minimal env, handles, sampling |
| `test/` | ExUnit tests; most start private tmux servers (`@moduletag :tmux`) |
| `test/support/` | `Tmex.Case` and fixture programs |
| `bench/` | Transport benchmarks |
| `docs/` | Design notes and decision records, not published |
| `guides/` | User documentation, published as ExDoc extras (none yet) |

## Setup

Elixir 1.18+ on OTP 27+ (CI: 1.18/27 and 1.20/29), tmux 3.5a+ on `PATH`
(CI: 3.5a, 3.7c, 3.8). `mix deps.get`.

## Gates

Run before every push. CI runs the same commands.

    mix quality          # audit, unused deps, format, compile -Werror, credo --strict, tests
    mix quality.types    # Dialyzer
    mix docs --warnings-as-errors

Tests never touch a person's tmux server: every server they start has its
own socket and `-f /dev/null`.

## Conventions

- Conventional Commits for commits and PR titles (release-please reads them).
- No AI attribution lines in commits or PRs.
- Public functions get `@doc` and `@spec`.
- Writes return `:ok` or `{:error, :not_sent | :failed | :indeterminate, reason}`; never retry a write.
- Text never enters tmux argv; only words of `[A-Za-z0-9%-]` and formats tmex builds go inside guarded commands.

## Releasing

Merge the release-please PR. The publish job in `release-please.yml` runs
`mix quality` and `mix hex.publish --yes` with the `HEX_API_KEY` secret.
Tags are `vX.Y.Z` (`include-component-in-tag: false`).
