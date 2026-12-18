defmodule Tmex.Pane do
  @moduledoc """
  A handle to one pane on a tmex server.

  Carries the pane id (`%N`), the pid of the program tmex spawned in it, the
  server identity (`{pid, start_time}`), the socket path and the tmux binary.
  Every command on a pane checks all of them inside the same tmux
  invocation, so a restarted server's reused `%0`, or a pane someone else
  respawned, is never hit. Nothing is resolved by name.
  """

  @enforce_keys [:id, :pid, :server, :socket, :tmux, :session]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          id: String.t(),
          pid: pos_integer(),
          server: {String.t(), String.t()},
          socket: String.t(),
          tmux: String.t(),
          session: String.t()
        }

  @doc "True when `id` is a valid tmux pane id: `%0` or `%[1-9][0-9]*`."
  @spec valid_id?(term()) :: boolean()
  def valid_id?(id) when is_binary(id), do: Regex.match?(~r/\A%(0|[1-9][0-9]*)\z/, id)
  def valid_id?(_), do: false
end

defmodule Tmex.Screen do
  @moduledoc "The visible screen of a pane, with its size and cursor, read in one call."
  defstruct rows: [], cursor: {0, 0}, size: {0, 0}, in_mode?: false, dead?: false

  @type t :: %__MODULE__{
          rows: [String.t()],
          cursor: {non_neg_integer(), non_neg_integer()},
          size: {pos_integer(), pos_integer()},
          in_mode?: boolean(),
          dead?: boolean()
        }
end

defmodule Tmex.PaneState do
  @moduledoc """
  Pane state: whether the program exited and how, copy mode, synchronization.

  `status` is the exit code of a dead pane, `nil` while alive, or `:unknown`
  when tmux reported neither a status nor a signal after the re-reads.
  `signal` is a number; tmux 3.8 reports names, which are mapped back for
  common signals and kept as the name otherwise.
  """
  defstruct dead?: false, status: nil, signal: nil, in_mode?: false, synchronized?: false

  @type t :: %__MODULE__{
          dead?: boolean(),
          status: non_neg_integer() | nil | :unknown,
          signal: pos_integer() | String.t() | nil,
          in_mode?: boolean(),
          synchronized?: boolean()
        }
end

defmodule Tmex.Client do
  @moduledoc "One client attached to a tmex server."
  defstruct [:name, :pid, :readonly?, :control_mode?, :session, :window, :activity]

  @type t :: %__MODULE__{
          name: String.t(),
          pid: pos_integer() | nil,
          readonly?: boolean(),
          control_mode?: boolean(),
          session: String.t(),
          window: String.t(),
          activity: non_neg_integer() | nil
        }
end
