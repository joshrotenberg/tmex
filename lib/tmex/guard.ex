defmodule Tmex.Guard do
  @moduledoc """
  Guarded commands: the identity check and the action in one tmux invocation.

      if-shell -t %N -F '<checks>' 'display-message -p ok ; <cmd>' 'display-message -p refused'

  The checks always include the server identity (`\#{pid}:\#{start_time}`),
  the pane id and the pid tmex recorded for the pane (`@tmex_pid`). Writes
  add the live pane pid and `pane_dead`; options add copy mode,
  synchronized panes and attached writable clients.

  The `ok` line tells a refused guard apart from an empty result. Only
  words of `[A-Za-z0-9%-]` and formats tmex builds itself go inside the
  guarded command; text never does.
  """

  alias Tmex.{Pane, Transport.Cmd}

  @word ~r/\A[A-Za-z0-9%-]+\z/

  @doc """
  Check that no writable client is attached to the pane's session.

  Returns `:ok`, `{:error, {:writable_clients, n}}`, or `{:error, reason}`
  when the check itself could not run. Read-only clients do not count.
  """
  @spec no_writable_client(Pane.t(), keyword()) :: :ok | {:error, term()}
  def no_writable_client(%Pane{} = pane, opts \\ []) do
    inner = "display-message -p -t #{pane.id} " <> quote_format("[" <> writable_clients() <> "]")

    case run(pane, inner, :read, opts) do
      {:ok, "[]\n"} ->
        :ok

      {:ok, "[" <> rest} ->
        {:error, {:writable_clients, rest |> String.trim() |> byte_size() |> Kernel.-(1)}}

      {:ok, other} ->
        {:error, {:malformed, other}}

      {:error, _kind, reason} ->
        {:error, reason}
    end
  end

  @doc false
  # One "W" per writable client attached to the session of the pane in context.
  # Inside #{L:...} the session format variables still describe the outer pane.
  def writable_clients do
    "\#{L:\#{?\#{&&:\#{==:\#{client_session},\#{session_name}},\#{?client_readonly,0,1}},W,}}"
  end

  @doc false
  def conditions(%Pane{} = pane, kind, opts) do
    base = identity_conditions(pane) ++ ["\#{==:\#{@tmex_pid},#{pane.pid}}"]
    write = if kind == :write, do: live_conditions(pane), else: []

    extra =
      [
        {Keyword.get(opts, :refuse_in_mode, kind == :write), "\#{?pane_in_mode,0,1}"},
        {Keyword.get(opts, :refuse_synchronized, false), "\#{?pane_synchronized,0,1}"},
        {Keyword.get(opts, :refuse_if_attached, false), "\#{?#{writable_clients()},0,1}"}
      ]
      |> Enum.filter(&elem(&1, 0))
      |> Enum.map(&elem(&1, 1))

    base ++ write ++ extra
  end

  defp identity_conditions(%Pane{server: {spid, start}, id: id}) do
    ["\#{==:\#{pid}:\#{start_time},#{spid}:#{start}}", "\#{==:\#{pane_id},#{id}}"]
  end

  defp live_conditions(%Pane{pid: pid}) do
    ["\#{==:\#{pane_pid},#{pid}}", "\#{?pane_dead,0,1}"]
  end

  @doc false
  def condition(conds) do
    conds
    |> Enum.reverse()
    |> Enum.reduce(fn c, acc -> "\#{&&:#{c},#{acc}}" end)
  end

  @doc false
  def word!(w) do
    if Regex.match?(@word, w), do: w, else: raise(ArgumentError, "unsafe word: #{inspect(w)}")
  end

  @doc false
  def quote_format(f) do
    if String.contains?(f, ["'", "\n", "\r", <<0>>]),
      do: raise(ArgumentError, "unsafe format: #{inspect(f)}"),
      else: "'" <> f <> "'"
  end

  @doc """
  Run `inner` guarded on `pane`.

  `kind` is `:read` or `:write`. Returns `{:ok, payload}` (stdout after the
  `ok` line), or `{:error, kind, reason}` with kind `:not_sent`, `:failed`
  or `:indeterminate`. A refused guard is `:not_sent` with a reason found
  by a follow-up read: `:not_found`, `:server_changed`, `:pid_changed`,
  `:dead`, `:in_mode` or `:refused` (a synchronization or client check
  failed).

  With `control: control` the command runs over that `Tmex.Control` client
  instead of a short-lived tmux client. Every public pane function that
  takes options passes them through, so `Tmex.keys(pane, keys, control: c)`
  works the same way. The identity checks are the same either way.
  """
  @spec run(Pane.t(), String.t(), :read | :write, keyword()) ::
          {:ok, binary()} | {:error, :not_sent | :failed | :indeterminate, term()}
  def run(%Pane{} = pane, inner, kind, opts \\ []) do
    if Pane.valid_id?(pane.id) do
      cond = pane |> conditions(kind, opts) |> condition()

      cmd = [
        "if-shell",
        "-t",
        pane.id,
        "-F",
        cond,
        "display-message -p ok ; " <> inner,
        "display-message -p refused"
      ]

      timeout = Keyword.get(opts, :timeout_ms, 5_000)

      pane |> transport([cmd], timeout, opts) |> outcome(pane, timeout)
    else
      {:error, :not_sent, {:invalid, {:pane_id, pane.id}}}
    end
  end

  @doc false
  def pending_commands(%Pane{} = pane, commands) do
    check = condition(identity_conditions(pane) ++ live_conditions(pane))

    # The placeholder has no @tmex_pid yet. If its live identity differs,
    # a parse error in if-shell aborts this entire tmux command sequence.
    # The launch commands stay in argv rather than becoming nested tmux code.
    [["if-shell", "-t", pane.id, "-F", check, "display-message -p ok", "}"] | commands]
  end

  @doc false
  def run_pending(%Pane{} = pane, commands, timeout) do
    case Cmd.raw(pane, pending_commands(pane, commands), timeout_ms: timeout) do
      {:ok, %{stdout: "", stderr: "syntax error\n", status: 1}} ->
        {:error, :not_sent, diagnose(pane, timeout, false)}

      result ->
        outcome(result, pane, timeout)
    end
  end

  defp outcome(result, pane, timeout) do
    case result do
      {:ok, %{stdout: "ok\n" <> payload, stderr: "", status: 0}} ->
        {:ok, payload}

      {:ok, %{stdout: "ok\n" <> _, stderr: err, status: st}} ->
        {:error, :failed, Tmex.Error.classify(err, st)}

      {:ok, %{stdout: "refused\n", status: 0}} ->
        {:error, :not_sent, diagnose(pane, timeout)}

      {:ok, %{stdout: "", stderr: err, status: st}} when err != "" ->
        {:error, :not_sent, Tmex.Error.classify(err, st)}

      {:ok, %{stdout: out, stderr: err, status: st}} ->
        {:error, :indeterminate, {:unexpected, st, out, err}}

      {:error, :timeout} ->
        {:error, :indeterminate, :timeout}

      {:error, {:indeterminate, reason}} ->
        {:error, :indeterminate, reason}

      {:error, reason} ->
        {:error, :not_sent, reason}
    end
  end

  # A control client when the caller passes one, otherwise a short-lived client.
  defp transport(pane, cmds, timeout, opts) do
    case Keyword.get(opts, :control) do
      nil -> Cmd.raw(pane, cmds, timeout_ms: timeout)
      control -> Tmex.Control.raw(control, cmds, timeout_ms: timeout)
    end
  end

  # Nothing was sent; find out why with a plain read.
  defp diagnose(pane, timeout, recorded? \\ true) do
    f = Tmex.Format.new(~w(pid start_time pane_id @tmex_pid pane_pid pane_dead pane_in_mode))
    {spid, start} = pane.server

    with {:ok, out} <-
           Cmd.run(pane, [["display-message", "-p", "-t", pane.id, f.format]],
             timeout_ms: timeout
           ),
         {:ok, rec} <- Tmex.Format.parse_one(f, out) do
      cond do
        {rec["pid"], rec["start_time"]} != {spid, start} -> :server_changed
        rec["pane_id"] != pane.id -> :not_found
        recorded? and rec["@tmex_pid"] != Integer.to_string(pane.pid) -> :pid_changed
        rec["pane_dead"] == "1" -> :dead
        rec["pane_pid"] != Integer.to_string(pane.pid) -> :pid_changed
        rec["pane_in_mode"] == "1" -> :in_mode
        true -> :refused
      end
    else
      {:error, :not_found} -> :not_found
      {:error, {:malformed, _}} -> :refused
      {:error, reason} -> reason
    end
  end
end
