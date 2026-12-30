defmodule Tmex.Transport.Cmd do
  @moduledoc """
  Runs one tmux client invocation under `Forcola.run/2` with a deadline.

  A timed-out client is killed with its process group, so it never keeps
  running after the caller has given up. Every invocation passes `-u`,
  `-S <socket>` and `-f /dev/null`; once the server exists, `-N` as well,
  so a client can never start a server by accident. The client gets the
  minimal environment (HOME, LANG, LC_*, PATH and a few more).

  Commands are given as a list of argument lists and joined with `;`.
  Arguments are validated before any process starts: no NUL bytes, and a
  trailing `;` is escaped so it is never read as a separator. The whole
  command line must stay under the tmux client message limit.
  """

  alias Tmex.Error

  @default_timeout_ms 5_000
  # tmux sends argv to the server in one imsg (16 KiB, less framing).
  @max_argv_bytes 15_000

  @type conn :: %{
          required(:tmux) => String.t(),
          required(:socket) => String.t(),
          optional(atom()) => term()
        }
  @type raw :: %{status: term(), stdout: binary(), stderr: binary()}

  @doc """
  Run `commands` and return the raw result.

  Returns `{:ok, %{status, stdout, stderr}}` whatever the exit status, or
  `{:error, reason}` where reason is `:timeout`, `{:spawn, term}` or
  `{:invalid, term}`. `{:invalid, _}` and `{:spawn, _}` mean tmux never ran.

  Options: `:timeout_ms` (default #{@default_timeout_ms}), `:start_server`
  (omit `-N`, default `false`), `:env` (default: the minimal environment).
  """
  @spec raw(conn(), [[String.t()]], keyword()) :: {:ok, raw()} | {:error, Error.reason()}
  def raw(conn, commands, opts \\ []) do
    with {:ok, argv} <- build(conn, commands, opts) do
      timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
      env = Keyword.get_lazy(opts, :env, &Tmex.Env.minimal/0)

      case Forcola.run(argv,
             timeout_ms: timeout,
             env_mode: :replace,
             env: env,
             kill_grace_ms: 500
           ) do
        {:ok, r} -> {:ok, %{status: r.status, stdout: r.stdout, stderr: r.stderr}}
        {:error, {:timeout, _}} -> {:error, :timeout}
        {:error, {:spawn, reason}} -> {:error, {:spawn, reason}}
        {:error, {reason, _}} -> {:error, {:spawn, reason}}
      end
    end
  end

  @doc """
  Run `commands`; `{:ok, stdout}` on exit 0 with empty stderr, otherwise
  `{:error, reason}` with stderr classified by `Tmex.Error`.
  """
  @spec run(conn(), [[String.t()]], keyword()) :: {:ok, binary()} | {:error, Error.reason()}
  def run(conn, commands, opts \\ []) do
    case raw(conn, commands, opts) do
      {:ok, %{status: 0, stdout: out, stderr: ""}} -> {:ok, out}
      {:ok, %{status: status, stderr: err}} -> {:error, Error.classify(err, status)}
      {:error, _} = e -> e
    end
  end

  @doc false
  def build(conn, commands, opts) do
    with :ok <- validate(commands) do
      head = [conn.tmux, "-u", "-S", conn.socket, "-f", "/dev/null"]
      head = if Keyword.get(opts, :start_server, false), do: head, else: head ++ ["-N"]

      body =
        commands
        |> Enum.map(fn cmd -> Enum.map(cmd, &escape/1) end)
        |> Enum.intersperse([";"])
        |> Enum.concat()

      argv = head ++ body
      size = argv |> Enum.map(&(byte_size(&1) + 1)) |> Enum.sum()

      if size > @max_argv_bytes,
        do: {:error, {:invalid, {:too_long, size}}},
        else: {:ok, argv}
    end
  end

  defp validate([]), do: {:error, {:invalid, :no_commands}}

  defp validate(commands) when is_list(commands) do
    Enum.reduce_while(commands, :ok, fn
      [_ | _] = cmd, :ok ->
        if Enum.all?(cmd, &(is_binary(&1) and not String.contains?(&1, <<0>>))),
          do: {:cont, :ok},
          else: {:halt, {:error, {:invalid, {:bad_argument, cmd}}}}

      cmd, :ok ->
        {:halt, {:error, {:invalid, {:bad_command, cmd}}}}
    end)
  end

  # tmux reads an argument ending in ";" as a command separator; "\;" at the
  # end yields a literal ";".
  defp escape(arg) do
    if String.ends_with?(arg, ";"),
      do: binary_part(arg, 0, byte_size(arg) - 1) <> "\\;",
      else: arg
  end
end
