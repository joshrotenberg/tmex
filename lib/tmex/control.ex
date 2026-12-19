defmodule Tmex.Control do
  @moduledoc """
  A long-lived tmux control-mode client (`tmux -C`).

  One `tmux -C attach-session` runs under `Forcola.Duplex`. It carries
  commands, which avoids starting a tmux process per call, and it pushes
  pane output and other notifications to subscribers.

      {:ok, control} = Tmex.Control.start_link(pane: pane)
      {:ok, %{status: 0, stdout: "hi\\n"}} =
        Tmex.Control.raw(control, [["display-message", "-p", "hi"]])

      # Guarded pane commands can use it instead of a short-lived client.
      :ok = Tmex.keys(pane, [:enter], control: control)

      receive do
        {:tmex_control, ^control, {:output, "%3", bytes}} -> bytes
      end

  ## Attachment

  tmux sends a control client output only for the panes in the session it is
  attached to, and a control client exits when that session closes. So:

    * `pane: pane` attaches to the pane's session. Use it to follow a pane's
      output. The client exits when that session closes.
    * `session: name` attaches to an existing session.
    * With neither, the client attaches to a session named `tmex-control`
      (created with an idle `cat` if missing). Use it for commands only.

  The client attaches with the `read-only` and `ignore-size` flags, so it
  never counts as a writable client for `Tmex.Guard.no_writable_client/1`
  and never changes a window's size. Read-only limits key input only;
  commands still run.

  ## Messages

  Subscribers (the caller of `start_link/1` unless `notify: nil`, and any
  process that calls `subscribe/2`) receive `{:tmex_control, control, event}`:

    * `{:output, pane_id, bytes}` - output a pane's program wrote, decoded.
    * `{:notification, name, args}` - any other notification, such as
      `{:notification, "window-close", "@1"}`.
    * `{:exit, reason}` - the client has exited; the process stops next.

  ## Commands

  `raw/3` returns the same shape as `Tmex.Transport.Cmd.raw/3`. tmux answers
  each command in a line with its own `%begin`/`%end` or `%error` block, and
  `if-shell` adds blocks for the commands it runs, so each request is
  followed by a marker line, and every block up to the marker belongs to the
  request. Output from `%end` blocks is `stdout` and from `%error` blocks is
  `stderr`; `status` is 1 if any block was an error.

  A request that times out is reported as `{:error, :timeout}`; its late
  blocks are discarded when they arrive. A request that was sent when the
  client exited is `{:error, {:indeterminate, :closed}}`. Arguments are
  quoted for the tmux parser; LF, CR and NUL are refused before sending.
  """

  use GenServer

  alias Tmex.{Format, Pane, Server, Transport.Cmd}

  @default_session "tmex-control"
  @default_timeout_ms 5_000
  @session_name ~r/\A[A-Za-z0-9_+@-]+\z/

  @type event ::
          {:output, String.t(), binary()}
          | {:notification, String.t(), String.t()}
          | {:exit, term()}

  ## API

  @doc """
  Start a control client.

  Options:

    * `:server` - a `Tmex.Server` (name, pid or `Tmex.Server.Info`). Not
      needed with `:pane`.
    * `:pane` - attach to this pane's session.
    * `:session` - attach to this existing session.
    * `:notify` - a pid to subscribe at start (default: the caller); `nil`
      for none.
    * `:name` - registered name.
    * `:timeout_ms` - how long to wait for the client to come up (default
      #{@default_timeout_ms}).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    opts = Keyword.put_new(opts, :notify, self())
    gen = if opts[:name], do: [name: opts[:name]], else: []
    GenServer.start_link(__MODULE__, opts, gen)
  end

  @doc "Stop the client. Closing its stdin detaches it from tmux."
  @spec stop(GenServer.server()) :: :ok
  def stop(control), do: GenServer.stop(control)

  @doc """
  Run `commands` (a list of argument lists, joined with `;`) and return
  `{:ok, %{status, stdout, stderr}}`.

  Errors: `{:error, {:invalid, term}}` and `{:error, :closed}` mean nothing
  was sent; `{:error, :timeout}` and `{:error, {:indeterminate, :closed}}`
  mean the outcome is unknown.

  Options: `:timeout_ms` (default #{@default_timeout_ms}).
  """
  @spec raw(GenServer.server(), [[String.t()]], keyword()) ::
          {:ok, Cmd.raw()} | {:error, term()}
  def raw(control, commands, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    with {:ok, line} <- build(commands) do
      try do
        GenServer.call(control, {:raw, line, timeout}, timeout + 1_000)
      catch
        :exit, {:noproc, _} -> {:error, :closed}
        :exit, {:timeout, _} -> {:error, :timeout}
        :exit, _ -> {:error, {:indeterminate, :closed}}
      end
    end
  end

  @doc """
  Like `Tmex.Transport.Cmd.run/3`: `{:ok, stdout}` when no block was an
  error, otherwise `{:error, reason}` with stderr classified by `Tmex.Error`.
  """
  @spec run(GenServer.server(), [[String.t()]], keyword()) :: {:ok, binary()} | {:error, term()}
  def run(control, commands, opts \\ []) do
    case raw(control, commands, opts) do
      {:ok, %{status: 0, stdout: out}} -> {:ok, out}
      {:ok, %{status: status, stderr: err}} -> {:error, Tmex.Error.classify(err, status)}
      {:error, _} = e -> e
    end
  end

  @doc """
  Send events to `pid` (default: the caller) until it unsubscribes or exits.

  Events arrive as `{tag, control, event}`; `tag` defaults to
  `:tmex_control`. A process can hold several subscriptions with different
  tags, for example a unique reference for a temporary one that it removes
  and flushes without touching its main subscription.
  """
  @spec subscribe(GenServer.server(), pid(), term()) :: :ok
  def subscribe(control, pid \\ self(), tag \\ :tmex_control),
    do: GenServer.call(control, {:subscribe, pid, tag})

  @doc "Remove the subscription of `pid` (default: the caller) with `tag`."
  @spec unsubscribe(GenServer.server(), pid(), term()) :: :ok
  def unsubscribe(control, pid \\ self(), tag \\ :tmex_control),
    do: GenServer.call(control, {:unsubscribe, pid, tag})

  @doc false
  # One control-mode line: each argument single-quoted, commands joined by ;.
  def build([]), do: {:error, {:invalid, :no_commands}}

  def build(commands) when is_list(commands) do
    if Enum.all?(commands, &valid_command?/1) do
      line = Enum.map_join(commands, " ; ", fn cmd -> Enum.map_join(cmd, " ", &quote_arg/1) end)

      {:ok, line}
    else
      {:error, {:invalid, {:bad_command, commands}}}
    end
  end

  def build(commands), do: {:error, {:invalid, {:bad_command, commands}}}

  defp valid_command?([_ | _] = cmd) do
    Enum.all?(cmd, &(is_binary(&1) and not String.contains?(&1, [<<0>>, "\n", "\r"])))
  end

  defp valid_command?(_), do: false

  defp quote_arg(arg), do: "'" <> String.replace(arg, "'", "'\\''") <> "'"

  @doc false
  # %output values escape bytes below 0x20 and backslash as \ooo.
  def decode_output(value) do
    Regex.replace(~r/\\([0-7]{3})/, value, fn _, oct -> <<String.to_integer(oct, 8)>> end)
  end

  ## GenServer

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    with {:ok, conn, session} <- target(opts),
         {:ok, duplex} <- open(conn, session),
         :ok <- handshake(duplex, timeout) do
      subs =
        case opts[:notify] do
          pid when is_pid(pid) -> %{{pid, :tmex_control} => Process.monitor(pid)}
          _ -> %{}
        end

      {:ok,
       %{
         duplex: duplex,
         session: session,
         block: nil,
         queue: :queue.new(),
         subs: subs,
         exiting: nil
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp target(opts) do
    cond do
      match?(%Pane{}, opts[:pane]) ->
        pane = opts[:pane]
        check_session(%{tmux: pane.tmux, socket: pane.socket}, pane.session)

      opts[:server] && opts[:session] ->
        check_session(conn(opts[:server]), to_string(opts[:session]))

      opts[:server] ->
        conn = conn(opts[:server])

        create = [~w(new-session -d -s #{@default_session} -x 80 -y 24 --) ++ ["cat"]]

        case Cmd.run(conn, create) do
          {:ok, _} -> {:ok, conn, @default_session}
          {:error, :duplicate} -> {:ok, conn, @default_session}
          {:error, reason} -> {:error, {:control_session, reason}}
        end

      true ->
        {:error, :no_target}
    end
  end

  defp conn(%Server.Info{} = info), do: %{tmux: info.tmux, socket: info.socket}
  defp conn(server), do: conn(Server.info(server))

  defp check_session(conn, session) do
    if Regex.match?(@session_name, session),
      do: {:ok, conn, session},
      else: {:error, {:invalid, {:session, session}}}
  end

  defp open(conn, session) do
    argv = [
      conn.tmux,
      "-u",
      "-S",
      conn.socket,
      "-f",
      "/dev/null",
      "-N",
      "-C",
      "attach-session",
      "-f",
      "read-only,ignore-size",
      "-t",
      "=" <> session
    ]

    Forcola.Duplex.open(argv, env_mode: :replace, env: Tmex.Env.minimal(), kill_grace_ms: 1_000)
  end

  # Send a marker and read until its block comes back, so the client is
  # attached and answering before init returns.
  defp handshake(duplex, timeout) do
    marker = Format.marker("C")
    deadline = System.monotonic_time(:millisecond) + timeout

    case Forcola.Duplex.send_line(duplex, "display-message -p " <> marker) do
      :ok -> await_marker(duplex, marker, deadline, [])
      {:error, reason} -> {:error, {:control_start, reason}}
    end
  end

  defp await_marker(duplex, marker, deadline, stderr) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:forcola_line, ^duplex, ^marker} ->
        await_end(duplex, deadline)

      {:forcola_line, ^duplex, "%exit" <> reason} ->
        Forcola.Duplex.close(duplex)
        {:error, {:control_start, {:exit, String.trim(reason), Enum.reverse(stderr)}}}

      {:forcola_line, ^duplex, _} ->
        await_marker(duplex, marker, deadline, stderr)

      {:forcola_stderr, ^duplex, line} ->
        await_marker(duplex, marker, deadline, [line | stderr])

      {:forcola_exit, ^duplex, status} ->
        {:error, {:control_start, {:exited, status, Enum.reverse(stderr)}}}
    after
      left ->
        Forcola.Duplex.close(duplex)
        {:error, {:control_start, :timeout}}
    end
  end

  # The guard line that closes the handshake block.
  defp await_end(duplex, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:forcola_line, ^duplex, "%end " <> _} -> :ok
      {:forcola_line, ^duplex, "%error " <> _} -> {:error, {:control_start, :handshake}}
    after
      left ->
        Forcola.Duplex.close(duplex)
        {:error, {:control_start, :timeout}}
    end
  end

  @impl true
  def handle_call({:raw, _line, _timeout}, _from, %{exiting: e} = s) when e != nil,
    do: {:reply, {:error, :closed}, s}

  def handle_call({:raw, line, timeout}, from, s) do
    marker = Format.marker("C")

    with :ok <- Forcola.Duplex.send_line(s.duplex, line),
         :ok <- Forcola.Duplex.send_line(s.duplex, "display-message -p " <> marker) do
      ref = make_ref()
      timer = Process.send_after(self(), {:request_timeout, ref}, timeout)

      req = %{
        ref: ref,
        from: from,
        marker: marker,
        timer: timer,
        out: [],
        err: [],
        error?: false
      }

      {:noreply, %{s | queue: :queue.in(req, s.queue)}}
    else
      {:error, _} -> {:reply, {:error, :closed}, s}
    end
  end

  def handle_call({:subscribe, pid, tag}, _from, s) do
    subs = Map.put_new_lazy(s.subs, {pid, tag}, fn -> Process.monitor(pid) end)
    {:reply, :ok, %{s | subs: subs}}
  end

  def handle_call({:unsubscribe, pid, tag}, _from, s) do
    {ref, subs} = Map.pop(s.subs, {pid, tag})
    if ref, do: Process.demonitor(ref, [:flush])
    {:reply, :ok, %{s | subs: subs}}
  end

  @impl true
  def handle_info({:forcola_line, d, line}, %{duplex: d} = s), do: {:noreply, line(line, s)}
  def handle_info({:forcola_stderr, d, _line}, %{duplex: d} = s), do: {:noreply, s}

  def handle_info({:forcola_exit, d, status}, %{duplex: d} = s) do
    reason = s.exiting || {:exited, status}
    s = fail_pending(s)
    notify(s, {:exit, reason})
    {:stop, :normal, %{s | exiting: reason}}
  end

  def handle_info({:request_timeout, ref}, s) do
    queue =
      :queue.filter(
        fn
          %{ref: ^ref, from: from} = req when from != nil ->
            GenServer.reply(from, {:error, :timeout})
            [%{req | from: nil}]

          _ ->
            true
        end,
        s.queue
      )

    {:noreply, %{s | queue: queue}}
  end

  def handle_info({:DOWN, ref, :process, _pid, _}, s) do
    {:noreply, %{s | subs: Map.reject(s.subs, fn {_, r} -> r == ref end)}}
  end

  def handle_info({:EXIT, _pid, :normal}, s), do: {:noreply, s}
  def handle_info({:EXIT, _pid, reason}, s), do: {:stop, reason, s}
  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s) do
    if s.exiting == nil do
      _ = Forcola.Duplex.send_eof(s.duplex)

      case Forcola.Duplex.await_terminal(s.duplex, 2_000) do
        {:ok, _} -> :ok
        _ -> Forcola.Duplex.close(s.duplex)
      end
    end

    :ok
  catch
    :exit, _ -> :ok
  end

  ## Lines

  # Inside a block: every line until the guard line that matches %begin.
  defp line(line, %{block: {guard, flags, body}} = s) do
    case line do
      "%end " <> ^guard -> close_block(flags, false, Enum.reverse(body), %{s | block: nil})
      "%error " <> ^guard -> close_block(flags, true, Enum.reverse(body), %{s | block: nil})
      _ -> %{s | block: {guard, flags, [line | body]}}
    end
  end

  defp line("%begin " <> guard, s) do
    flags = guard |> String.split(" ") |> List.last()
    %{s | block: {guard, flags, []}}
  end

  defp line("%end " <> _, s), do: s
  defp line("%error " <> _, s), do: s

  defp line("%output " <> rest, s) do
    case String.split(rest, " ", parts: 2) do
      [pane, value] -> notify(s, {:output, pane, decode_output(value)})
      [pane] -> notify(s, {:output, pane, ""})
    end

    s
  end

  defp line("%exit" <> reason, s) do
    %{s | exiting: {:exit, String.trim(reason)}}
  end

  defp line("%" <> rest, s) do
    case String.split(rest, " ", parts: 2) do
      [name, args] -> notify(s, {:notification, name, args})
      [name] -> notify(s, {:notification, name, ""})
    end

    s
  end

  defp line(_other, s), do: s

  # Blocks with flags other than 1 did not come from this client's commands.
  defp close_block("1", error?, body, s) do
    case :queue.out(s.queue) do
      {{:value, %{marker: marker} = req}, rest} when body == [marker] ->
        finish(req)
        %{s | queue: rest}

      {{:value, req}, rest} ->
        %{s | queue: :queue.in_r(append(req, error?, body), rest)}

      {:empty, _} ->
        s
    end
  end

  defp close_block(_flags, _error?, _body, s), do: s

  defp append(req, error?, body) do
    text = Enum.map_join(body, "", &(&1 <> "\n"))

    if error?,
      do: %{req | err: [req.err, text], error?: true},
      else: %{req | out: [req.out, text]}
  end

  defp finish(%{from: nil}), do: :ok

  defp finish(req) do
    Process.cancel_timer(req.timer)

    GenServer.reply(
      req.from,
      {:ok,
       %{
         status: if(req.error?, do: 1, else: 0),
         stdout: IO.iodata_to_binary(req.out),
         stderr: IO.iodata_to_binary(req.err)
       }}
    )
  end

  defp fail_pending(s) do
    for req <- :queue.to_list(s.queue), req.from != nil do
      GenServer.reply(req.from, {:error, {:indeterminate, :closed}})
    end

    %{s | queue: :queue.new()}
  end

  defp notify(s, event) do
    for {pid, tag} <- Map.keys(s.subs), do: send(pid, {tag, self(), event})
    :ok
  end
end
