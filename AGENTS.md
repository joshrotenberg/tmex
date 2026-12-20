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
- Public functions get `@doc` and `@spec`.
- Writes return `:ok` or `{:error, :not_sent | :failed | :indeterminate, reason}`; never retry a write.
- Text never enters tmux argv; only words of `[A-Za-z0-9%-]` and formats tmex builds go inside guarded commands.

<!-- workflow:begin (copied from Josh's standards; do not edit inside the markers) -->
## Workflow

- Never commit to `main`. Branch from current `main` as `<type>/<slug>`, using a Conventional Commits type.
- Before starting on an issue, check for an open PR that references it or an assignee. If either exists, the issue is taken: do not start.
- Claim an issue by pushing the branch and opening a draft PR at once, before implementing. The body says `Closes #N` and states the plan. The open draft PR is the claim.
- Work without an issue also opens a draft PR early, with the plan in the body.
- To give up a claim, close the draft PR with a one-line reason. A draft PR with no commits or comments for 14 days may be taken over after a comment on it.
- Run the gate before every push. Push only when it passes.
- Mark the PR ready when the work is complete and CI is green. Keep the PR body current with what was actually done.
- Agents merge their own ready PRs. The owner merges contributor PRs and any PR that significantly changes behavior.
- Contributor issues and PRs: review them locally and report to the owner. No public replies, reviews, labels or triage.
- One subject per PR. Unrelated fixes get their own issue or PR.
- Conventional Commits for commit subjects and PR titles. Breaking changes use `!` or a `BREAKING CHANGE:` footer.
- Never change the git author or committer. No `Co-Authored-By` or other author trailers, and no AI attribution lines in commits, PRs or issues.
- Write commits, PRs and issues as the author. Never refer to the owner in the third person.
- Issues and PRs use the standard headers. Feature: Problem, Proposal, Done when, Notes. Bug: What happened, Expected, Steps to reproduce, Environment. PR: `Closes #N`, Plan (while draft), Summary, Changes, Testing, Notes. Drop a section that does not apply.
- Never force-push `main` or a branch someone else is working on.
- Commits, PRs, issues and docs: plain factual sentences, no em dashes, no marketing tone.
<!-- workflow:end -->

## Releasing

Merge the release-please PR. The publish job in `release-please.yml` runs
`mix quality` and `mix hex.publish --yes` with the `HEX_API_KEY` secret.
Tags are `vX.Y.Z` (`include-component-in-tag: false`).
