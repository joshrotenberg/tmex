defmodule Tmex.Error do
  @moduledoc """
  Classifies tmux stderr into typed reasons.

  Every pattern is anchored at both ends, so a message that only contains a
  known phrase (a session named `can't find pane: x`, say) is not misread.
  Only the first line of stderr is classified.

  | stderr | reason |
  | --- | --- |
  | `no server running on ...` | `:no_server` |
  | `error connecting to ... (No such file or directory)` | `:no_server` |
  | `error connecting to ... (Connection refused)` | `:no_server` |
  | `can't find session: ...`, `can't find pane: ...`, `can't find window: ...` | `:not_found` |
  | `duplicate session: ...` | `:duplicate` |
  | `server exited unexpectedly` | `:unreachable` |
  | `no current target` | `:no_target` |
  | anything else | `{:tmux, exit_status, stderr}` |
  """

  @type reason ::
          :no_server
          | :not_found
          | :duplicate
          | :unreachable
          | :no_target
          | :timeout
          | {:tmux, non_neg_integer() | term(), String.t()}
          | {:spawn, term()}
          | {:invalid, term()}

  @patterns [
    {~r/\Ano server running on .+\z/, :no_server},
    {~r/\Aerror connecting to .+ \((No such file or directory|Connection refused)\)\z/,
     :no_server},
    {~r/\Acan't find (session|pane|window): .*\z/, :not_found},
    {~r/\Aduplicate session: .*\z/, :duplicate},
    {~r/\Aserver exited unexpectedly\z/, :unreachable},
    {~r/\Ano current target\z/, :no_target}
  ]

  @doc "Classify tmux stderr and exit status into a reason."
  @spec classify(String.t(), term()) :: reason()
  def classify(stderr, status) do
    line = stderr |> String.split("\n", parts: 2) |> hd() |> String.trim_trailing("\r")

    Enum.find_value(@patterns, {:tmux, status, String.trim_trailing(stderr)}, fn {re, reason} ->
      if Regex.match?(re, line), do: reason
    end)
  end
end
