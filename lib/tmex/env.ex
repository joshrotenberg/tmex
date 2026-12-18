defmodule Tmex.Env do
  @moduledoc false

  # Variables passed to tmux clients and servers. Everything else, TMUX,
  # TMUX_PANE, VISUAL and EDITOR included, is dropped.
  @keep ~w(HOME LANG LOGNAME PATH SHELL TMPDIR USER)

  @doc "The minimal environment as a list of pairs, from this BEAM's environment."
  @spec minimal() :: [{String.t(), String.t()}]
  def minimal do
    System.get_env()
    |> Enum.filter(fn {k, _} -> k in @keep or String.starts_with?(k, "LC_") end)
    |> Enum.sort()
  end
end
