defmodule Tmex do
  @moduledoc """
  A tmux client that is safe to drive from programs: private servers,
  id-based handles, guarded input and explicit outcomes.

  Writes return `t:outcome/0`:

    * `:ok`
    * `{:error, :not_sent, reason}` - provably nothing reached the pane
      (bad arguments, a refused guard, tmux never ran).
    * `{:error, :failed, reason}` - tmux ran and reported an error.
    * `{:error, :indeterminate, reason}` - the result is unknown, for example
      a deadline hit after the client started. tmex never retries.
  """

  import Kernel, except: [spawn: 3]

  alias Tmex.{Format, Guard, Pane, PaneState, Screen, Server, Transport.Cmd}

  @type kind :: :not_sent | :failed | :indeterminate
  @type outcome :: :ok | {:error, kind(), term()}

  @placeholder "cat"
  @env_name ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @session_name ~r/\A[A-Za-z0-9_+@-]+\z/
  @max_scrollback_lines 2_147_483_647

  ## Spawn

  @doc """
  Spawn `argv` as the process of a new pane in a new session.

  The pane starts with a placeholder, gets `remain-on-exit on`, an empty
  `remain-on-exit-format`, `window-size manual` and optionally a log, and
  then `respawn-pane -k` replaces the placeholder with
  `/usr/bin/env PATH=<path> <argv>`, so the program is the pane's own
  process (no shell) from its first byte of output.

  Options:

    * `:cwd` - working directory; must exist (default: the BEAM's cwd).
    * `:env` - map of extra environment variables for the program.
    * `:path` - `PATH` for the program (default: the BEAM's `PATH`).
    * `:log` - absolute path; `pipe-pane -o` appends all pane output to it.
    * `:size` - `{width, height}` (default: the server's size).
    * `:session` - session name (default: generated). `.` becomes `+`.
    * `:timeout_ms` - per tmux call (default 5000).
  """
  @spec spawn(GenServer.server() | Server.Info.t(), [String.t()], keyword()) ::
          {:ok, Pane.t()} | {:error, kind(), term()}
  def spawn(server, argv, opts \\ [])

  def spawn(%Server.Info{} = info, argv, opts) do
    case spawn_spec(info, argv, opts) do
      {:ok, spec} -> do_spawn(info, spec, opts)
      {:error, reason} -> {:error, :not_sent, {:invalid, reason}}
    end
  end

  def spawn(server, argv, opts), do: spawn(Server.info(server), argv, opts)

  defp spawn_spec(info, argv, opts) do
    size = Keyword.get(opts, :size, info.size)

    session =
      opts
      |> Keyword.get_lazy(:session, fn -> "tmex-" <> Format.marker("s") end)
      |> to_string()
      |> String.replace(".", "+")

    with {:ok, spec} <- program_spec(argv, opts),
         :ok <- check_size(size),
         :ok <- check_session(session),
         :ok <- check_program_paths(spec) do
      {:ok, Map.merge(spec, %{size: size, session: session})}
    end
  end

  defp program_spec(argv, opts) do
    cwd = Keyword.get_lazy(opts, :cwd, &File.cwd!/0)
    env = Keyword.get(opts, :env, %{})
    path = Keyword.get_lazy(opts, :path, fn -> System.get_env("PATH", "/usr/bin:/bin") end)
    log = Keyword.get(opts, :log)

    with :ok <- check_argv(argv),
         :ok <- check_env(env),
         :ok <- check_path(path) do
      {:ok, %{argv: argv, cwd: cwd, env: env, path: path, log: log}}
    end
  end

  defp check_program_paths(%{cwd: cwd, log: log}) do
    with :ok <- check_cwd(cwd), do: check_log(log)
  end

  defp check_argv([_ | _] = argv) do
    if Enum.all?(argv, &clean_arg?/1), do: :ok, else: {:error, {:argv, argv}}
  end

  defp check_argv(argv), do: {:error, {:argv, argv}}

  defp check_env(env) when is_map(env) do
    if Enum.all?(env, &env_pair?/1), do: :ok, else: {:error, {:env, env}}
  end

  defp check_env(env), do: {:error, {:env, env}}

  defp check_path(path) do
    if clean_arg?(path), do: :ok, else: {:error, {:path, path}}
  end

  defp check_size({w, h}) when is_integer(w) and is_integer(h) and w > 0 and h > 0, do: :ok
  defp check_size(size), do: {:error, {:size, size}}

  defp check_session(session) do
    if Regex.match?(@session_name, session), do: :ok, else: {:error, {:session, session}}
  end

  defp check_cwd(cwd) do
    if is_binary(cwd) and File.dir?(cwd), do: :ok, else: {:error, {:no_such_dir, cwd}}
  end

  defp check_log(nil), do: :ok

  defp check_log(log) do
    if is_binary(log) and Path.type(log) == :absolute and clean_arg?(log),
      do: :ok,
      else: {:error, {:log, log}}
  end

  defp do_spawn(info, spec, opts) do
    conn = %{tmux: info.tmux, socket: info.socket}
    timeout = Keyword.get(opts, :timeout_ms, 5_000)
    {w, h} = spec.size
    f = Format.new(~w(pane_id session_name))

    create = [
      "new-session",
      "-d",
      "-s",
      spec.session,
      "-x",
      Integer.to_string(w),
      "-y",
      Integer.to_string(h),
      "-P",
      "-F",
      f.format,
      "--",
      @placeholder
    ]

    case Cmd.run(conn, [create], timeout_ms: timeout) do
      {:ok, out} ->
        spawn_created(info, conn, f, out, spec, timeout)

      {:error, :timeout} ->
        {:error, :indeterminate, :timeout}

      {:error, {tag, _} = reason} when tag in [:invalid, :spawn] ->
        {:error, :not_sent, reason}

      {:error, reason} ->
        {:error, :failed, reason}
    end
  end

  defp spawn_created(info, conn, f, out, spec, timeout) do
    case Format.parse_one(f, out) do
      {:ok, %{"pane_id" => id}} ->
        if Pane.valid_id?(id),
          do: finish_spawn(info, conn, id, spec, timeout),
          else: {:error, :failed, {:bad_pane_id, id}}

      {:error, reason} ->
        {:error, :indeterminate, reason}
    end
  end

  defp finish_spawn(info, conn, id, spec, timeout) do
    cmds = program_commands(id, spec, [["set-option", "-w", "-t", id, "window-size", "manual"]])

    result =
      case Cmd.run(conn, cmds, timeout_ms: timeout) do
        {:ok, out} ->
          case parse_pane_pid(out) do
            {:ok, pid} ->
              {:ok,
               %Pane{
                 id: id,
                 pid: pid,
                 server: info.identity,
                 socket: info.socket,
                 tmux: info.tmux,
                 session: spec.session
               }}

            {:error, reason} ->
              {:error, :failed, reason}
          end

        {:error, :timeout} ->
          {:error, :indeterminate, :timeout}

        {:error, reason} ->
          {:error, :failed, reason}
      end

    with {:error, _, _} <- result do
      _ = Cmd.run(conn, [["kill-pane", "-t", id]], timeout_ms: timeout)
      result
    end
  end

  defp program_commands(id, spec, window_options) do
    envs = Enum.flat_map(Enum.sort(spec.env), fn {k, v} -> ["-e", "#{k}=#{v}"] end)

    pipe =
      if spec.log, do: [["pipe-pane", "-o", "-t", id, "cat >> " <> sh_quote(spec.log)]], else: []

    [
      ["set-option", "-p", "-t", id, "remain-on-exit", "on"],
      ["set-option", "-p", "-t", id, "remain-on-exit-format", ""]
    ] ++
      window_options ++
      pipe ++
      [
        ["respawn-pane", "-k", "-t", id, "-c", spec.cwd] ++
          envs ++ ["--", "/usr/bin/env", "PATH=" <> spec.path] ++ spec.argv,
        ["set-option", "-F", "-p", "-t", id, "@tmex_pid", "\#{pane_pid}"],
        ["display-message", "-p", "-t", id, "\#{pane_pid}"]
      ]
  end

  defp parse_pane_pid(output) do
    case Integer.parse(String.trim(output)) do
      {pid, ""} when pid > 0 -> {:ok, pid}
      _ -> {:error, {:bad_pane_pid, output}}
    end
  end

  ## Splits

  @doc """
  Spawn `argv` in a new pane next to a live `anchor` and preserve focus.

  The split shares the anchor's window and keeps its output after exit.
  The returned handle works with `Tmex.Wait.dead/2` and `capture/2`.

  Options:

    * `:direction` - `:right` (default), `:left`, `:below` or `:above`.
    * `:percent` - share of the split for the new pane, from 1 to 99.
      By default tmux divides the space in half.
    * `:cwd`, `:env`, `:path`, `:log` - as in `spawn/3`.
    * `:timeout_ms` - per tmux call (default 5000).

  If setup fails, tmex attempts to remove the original placeholder.
  An indeterminate outcome may leave a pane in the window for inspection.
  """
  @spec split(Pane.t(), [String.t()], keyword()) :: {:ok, Pane.t()} | {:error, kind(), term()}
  def split(%Pane{} = anchor, argv, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, 5_000)

    with {:ok, spec} <- program_spec(argv, opts),
         :ok <- check_program_paths(spec),
         {:ok, direction} <- split_direction(Keyword.get(opts, :direction, :right)),
         {:ok, size} <- split_size(Keyword.get(opts, :percent)),
         :ok <- check_split_timeout(timeout),
         :ok <- check_split_launch(anchor, spec) do
      create_split(anchor, direction ++ size, spec, timeout)
    else
      {:error, {:invalid, _} = reason} -> {:error, :not_sent, reason}
      {:error, reason} -> {:error, :not_sent, {:invalid, reason}}
    end
  end

  defp split_direction(:right), do: {:ok, ["-h"]}
  defp split_direction(:left), do: {:ok, ["-h", "-b"]}
  defp split_direction(:below), do: {:ok, ["-v"]}
  defp split_direction(:above), do: {:ok, ["-v", "-b"]}
  defp split_direction(direction), do: {:error, {:direction, direction}}

  defp split_size(nil), do: {:ok, []}
  defp split_size(pct) when pct in 1..99, do: {:ok, ["-l", "#{pct}%"]}
  defp split_size(pct), do: {:error, {:percent, pct}}

  defp check_split_timeout(ms) when is_integer(ms) and ms > 0, do: :ok
  defp check_split_timeout(ms), do: {:error, {:timeout_ms, ms}}

  defp check_split_launch(anchor, spec) do
    # Reserve room for the widest tmux pane ID (unsigned int) and POSIX pid.
    sample = %{anchor | id: "%4294967295", pid: 2_147_483_647}
    commands = Guard.pending_commands(sample, program_commands(sample.id, spec, []))

    with {:ok, _} <- Cmd.build(sample, commands, []), do: :ok
  end

  defp create_split(anchor, flags, spec, timeout) do
    f = Format.new(~w(pane_id pane_pid session_name))

    inner =
      Enum.join(["split-window", "-d", "-t", anchor.id | flags], " ") <>
        " -P -F " <> Guard.quote_format(f.format) <> " -- " <> @placeholder

    with {:ok, out} <- Guard.run(anchor, inner, :write, timeout_ms: timeout),
         {:ok, placeholder} <- split_receipt(anchor, f, out) do
      launch_split(placeholder, spec, timeout)
    end
  end

  defp split_receipt(anchor, f, output) do
    with {:ok, %{"pane_id" => id, "pane_pid" => raw_pid, "session_name" => session}} <-
           Format.parse_one(f, output),
         true <- Pane.valid_id?(id),
         {:ok, pid} <- parse_pane_pid(raw_pid) do
      {:ok, %{anchor | id: id, pid: pid, session: session}}
    else
      _ -> {:error, :indeterminate, {:split_receipt, output}}
    end
  end

  defp launch_split(pane, spec, timeout) do
    commands = program_commands(pane.id, spec, [])

    case Guard.run_pending(pane, commands, timeout) do
      {:ok, out} ->
        case parse_pane_pid(out) do
          {:ok, pid} -> {:ok, %{pane | pid: pid}}
          {:error, reason} -> {:error, :indeterminate, reason}
        end

      {:error, :indeterminate, _} = error ->
        error

      {:error, _, reason} ->
        _ = Guard.run_pending(pane, [["kill-pane", "-t", pane.id]], timeout)
        {:error, :failed, reason}
    end
  end

  ## Panes

  @doc """
  List handles for the panes tmex spawned on `server`, oldest first.

  Panes without the `@tmex_pid` that `spawn/3` records (created some other
  way) are left out. Use it to get handles back after adopting a
  `:detached` server (see `Tmex.Server`). A pane whose program exited is
  still listed while it remains on the server; `state/1` tells.

  Returns `{:error, :server_changed}` if the server on the socket is not the
  one `server` identified at start.

  Options: `:timeout_ms` (default 5000).
  """
  @spec panes(GenServer.server() | Server.Info.t(), keyword()) ::
          {:ok, [Pane.t()]} | {:error, term()}
  def panes(server, opts \\ [])

  def panes(%Server.Info{} = info, opts) do
    conn = %{tmux: info.tmux, socket: info.socket}
    f = Format.new(~w(pid start_time pane_id session_name @tmex_pid))
    cmd = ["list-panes", "-a", "-F", f.format]

    case Cmd.run(conn, [cmd], timeout_ms: Keyword.get(opts, :timeout_ms, 5_000)) do
      {:ok, out} ->
        with {:ok, recs} <- Format.parse(f, out), do: to_panes(info, recs)

      {:error, :no_target} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def panes(server, opts), do: panes(Server.info(server), opts)

  defp to_panes(info, recs) do
    {spid, start} = info.identity

    if Enum.all?(recs, &(&1["pid"] == spid and &1["start_time"] == start)) do
      panes =
        for rec <- recs,
            Pane.valid_id?(rec["pane_id"]),
            {pid, ""} <- [Integer.parse(rec["@tmex_pid"])],
            pid > 0 do
          %Pane{
            id: rec["pane_id"],
            pid: pid,
            server: info.identity,
            socket: info.socket,
            tmux: info.tmux,
            session: rec["session_name"]
          }
        end

      {:ok, Enum.sort_by(panes, &pane_number/1)}
    else
      {:error, :server_changed}
    end
  end

  defp pane_number(%Pane{id: "%" <> n}), do: String.to_integer(n)

  ## Input

  @doc """
  Paste `text` into the pane as one bracketed paste.

  Text is sanitized (CRLF and CR become LF; other bytes below 0x20 except
  LF and tab, and 0x7f, are rejected), written to a 0600 temp file in the
  server's private directory, loaded into a uniquely named buffer and pasted
  with a guarded `paste-buffer -p -r -d`. The buffer is deleted if the paste
  fails. Text never enters tmux argv.

  Submitting is a separate step: `keys(pane, [:enter])`.

  Options:

    * `:bracketed` - `false` pastes without `-p -r`, for a shell in the
      foreground (default `true`).
    * `:menu` - `true` when the caller knows a menu is showing; text is
      refused with `:not_sent`.
    * `:refuse_in_mode` - refuse while the pane is in copy mode (default `true`).
    * `:refuse_if_attached` - refuse while a writable client is attached
      to the pane's session (default `false`).
    * `:timeout_ms` - per tmux call (default 5000).
  """
  @spec paste(Pane.t(), String.t(), keyword()) :: outcome()
  def paste(%Pane{} = pane, text, opts \\ []) do
    cond do
      Keyword.get(opts, :menu, false) ->
        {:error, :not_sent, :menu_showing}

      not Pane.valid_id?(pane.id) ->
        {:error, :not_sent, {:invalid, {:pane_id, pane.id}}}

      true ->
        case sanitize(text) do
          {:ok, ""} -> :ok
          {:ok, clean} -> do_paste(pane, clean, opts)
          {:error, reason} -> {:error, :not_sent, {:invalid, reason}}
        end
    end
  end

  @doc false
  def sanitize(text) when is_binary(text) do
    text = text |> String.replace("\r\n", "\n") |> String.replace("\r", "\n")

    case find_bad_byte(text) do
      nil -> {:ok, text}
      b -> {:error, {:control_byte, b}}
    end
  end

  def sanitize(other), do: {:error, {:not_binary, other}}

  defp find_bad_byte(<<>>), do: nil
  defp find_bad_byte(<<b, rest::binary>>) when b in [?\n, ?\t], do: find_bad_byte(rest)
  defp find_bad_byte(<<b, _::binary>>) when b < 0x20 or b == 0x7F, do: b
  defp find_bad_byte(<<_, rest::binary>>), do: find_bad_byte(rest)

  defp do_paste(pane, text, opts) do
    timeout = Keyword.get(opts, :timeout_ms, 5_000)
    buf = "tmex-" <> Format.marker("b")
    file = Path.join(Path.dirname(pane.socket), buf)

    loaded =
      try do
        with :ok <- write_private(file, text) do
          Cmd.run(pane, [["load-buffer", "-b", buf, file]], timeout_ms: timeout)
        end
      after
        File.rm(file)
      end

    case loaded do
      {:ok, _} ->
        flags = if Keyword.get(opts, :bracketed, true), do: "-p -r -d", else: "-d"
        inner = "paste-buffer #{flags} -b #{Guard.word!(buf)} -t #{pane.id}"

        case Guard.run(pane, inner, :write, opts) do
          {:ok, _} ->
            :ok

          {:error, _, _} = e ->
            _ = Cmd.run(pane, [["delete-buffer", "-b", buf]], timeout_ms: timeout)
            e
        end

      {:error, reason} ->
        _ = Cmd.run(pane, [["delete-buffer", "-b", buf]], timeout_ms: timeout)
        {:error, :not_sent, {:load_buffer, reason}}
    end
  end

  defp write_private(file, text) do
    with {:ok, io} <- File.open(file, [:write, :exclusive, :binary]),
         :ok <- File.chmod(file, 0o600) do
      try do
        IO.binwrite(io, text)
      after
        File.close(io)
      end
    end
  end

  @keys %{
    enter: "Enter",
    escape: "Escape",
    tab: "Tab",
    btab: "BTab",
    backspace: "BSpace",
    delete: "DC",
    space: "Space",
    up: "Up",
    down: "Down",
    left: "Left",
    right: "Right",
    home: "Home",
    end: "End",
    page_up: "PPage",
    page_down: "NPage",
    insert: "IC"
  }

  @doc """
  Send named keys, one guarded tmux call per key, `:interval_ms` apart
  (default 100).

  Keys come from a closed set: #{@keys |> Map.keys() |> Enum.sort() |> Enum.map_join(", ", &"`:#{&1}`")},
  `{:ctrl, ?a..?z}`, `{:meta, ?a..?z}` and `{:f, 1..12}`. Anything else is
  rejected before any key is sent. Text goes through `paste/3`.

  Keys are refused while the pane is synchronized and, by default, while it
  is in copy mode. If a later key fails, the error reason is
  `{:after, sent_count, reason}`, with kind `:failed` (or `:indeterminate`).
  Takes the same guard options as `paste/3`.
  """
  @spec keys(Pane.t(), [atom() | tuple()], keyword()) :: outcome()
  def keys(%Pane{} = pane, keys, opts \\ []) do
    interval = Keyword.get(opts, :interval_ms, 100)
    opts = Keyword.put_new(opts, :refuse_synchronized, true)

    case key_names(keys) do
      {:ok, names} -> send_keys(pane, names, interval, opts, 0)
      {:error, reason} -> {:error, :not_sent, {:invalid, reason}}
    end
  end

  @doc false
  def key_names(keys) when is_list(keys) and keys != [] do
    Enum.reduce_while(keys, {:ok, []}, fn k, {:ok, acc} ->
      case key_name(k) do
        nil -> {:halt, {:error, {:key, k}}}
        name -> {:cont, {:ok, [name | acc]}}
      end
    end)
    |> case do
      {:ok, names} -> {:ok, Enum.reverse(names)}
      e -> e
    end
  end

  def key_names(keys), do: {:error, {:keys, keys}}

  defp key_name(k) when is_atom(k), do: Map.get(@keys, k)
  defp key_name({:ctrl, c}) when c in ?a..?z, do: "C-" <> <<c>>
  defp key_name({:meta, c}) when c in ?a..?z, do: "M-" <> <<c>>
  defp key_name({:f, n}) when n in 1..12, do: "F#{n}"
  defp key_name(_), do: nil

  defp send_keys(_pane, [], _interval, _opts, _sent), do: :ok

  defp send_keys(pane, [name | rest], interval, opts, sent) do
    if sent > 0 and interval > 0, do: Process.sleep(interval)

    # -c '' names no target client. Without it, tmux 3.5+ picks an attached
    # client and refuses the keys when that client is read-only (T7.5).
    inner = "send-keys -c '' -t #{pane.id} #{Guard.word!(name)}"

    case Guard.run(pane, inner, :write, opts) do
      {:ok, _} ->
        send_keys(pane, rest, interval, opts, sent + 1)

      {:error, kind, reason} when sent == 0 ->
        {:error, kind, reason}

      {:error, :not_sent, reason} ->
        {:error, :failed, {:after, sent, reason}}

      {:error, kind, reason} ->
        {:error, kind, {:after, sent, reason}}
    end
  end

  ## Output

  @doc """
  Read the visible screen, its size and cursor, copy mode and dead flag in
  one guarded call.

  Options: `:escapes` (`capture-pane -e`, default `false`), `:timeout_ms`.
  """
  @spec capture(Pane.t(), keyword()) :: {:ok, Screen.t()} | {:error, kind(), term()}
  def capture(%Pane{} = pane, opts \\ []) do
    f = Format.new(~w(cursor_x cursor_y pane_width pane_height pane_in_mode pane_dead))

    inner =
      "display-message -p -t #{pane.id} #{Guard.quote_format(f.format)} ; " <>
        "capture-pane #{capture_flags(opts)} -t #{pane.id}"

    with {:ok, payload} <- Guard.run(pane, inner, :read, opts),
         [head, body] <- :binary.split(payload, f.term),
         {:ok, rec} <- Format.parse_one(f, head <> f.term) do
      rows =
        body
        |> String.trim_leading("\n")
        |> capture_rows()

      {:ok,
       %Screen{
         rows: rows,
         cursor: {int(rec["cursor_x"]), int(rec["cursor_y"])},
         size: {int(rec["pane_width"]), int(rec["pane_height"])},
         in_mode?: rec["pane_in_mode"] == "1",
         dead?: rec["pane_dead"] == "1"
       }}
    else
      {:error, _, _} = e -> e
      other -> {:error, :failed, {:malformed, other}}
    end
  end

  @doc """
  Read up to `lines` retained terminal rows above the visible screen, oldest first.

  `lines` must be an integer from 1 to 2,147,483,647. The number of rows
  available depends on tmux's `history-limit`. Blank history rows are
  included. Returns `{:ok, []}` when history is empty or the alternate screen
  is active. Use `capture/2` to read the visible screen.

  Options: `:escapes` (`capture-pane -e`, default `false`), `:timeout_ms`,
  and `:control` (an existing `Tmex.Control` client).
  """
  @spec scrollback(Pane.t(), pos_integer(), keyword()) ::
          {:ok, [String.t()]} | {:error, kind(), term()}
  def scrollback(pane, lines, opts \\ [])

  def scrollback(%Pane{} = pane, lines, opts) when lines in 1..@max_scrollback_lines do
    # Without this check, tmux can return the first visible row for empty
    # history. history_size still reports the saved history on the alternate screen.
    has_history = Guard.quote_format(~S(#{&&:#{history_size},#{?alternate_on,0,1}}))
    capture = "capture-pane #{capture_flags(opts)} -t #{pane.id} -S -#{lines} -E -1"
    inner = "if-shell -t #{pane.id} -F #{has_history} { #{capture} }"

    with {:ok, output} <- Guard.run(pane, inner, :read, opts), do: {:ok, capture_rows(output)}
  end

  def scrollback(%Pane{}, lines, _opts), do: {:error, :not_sent, {:invalid, {:lines, lines}}}

  defp capture_flags(opts), do: if(Keyword.get(opts, :escapes, false), do: "-pe", else: "-p")

  defp capture_rows(output), do: output |> String.split("\n") |> drop_last_empty()

  defp drop_last_empty(rows) do
    case List.last(rows) do
      "" -> Enum.drop(rows, -1)
      _ -> rows
    end
  end

  @doc """
  Read pane state. A dead pane whose exit status and signal are both empty
  is re-read after 5, 15 and 30 ms, then reported with `status: :unknown`.
  """
  @spec state(Pane.t(), keyword()) :: {:ok, PaneState.t()} | {:error, kind(), term()}
  def state(%Pane{} = pane, opts \\ []), do: read_state(pane, opts, [5, 15, 30])

  defp read_state(pane, opts, delays) do
    f =
      Format.new(~w(pane_dead pane_dead_status pane_dead_signal pane_in_mode pane_synchronized))

    inner = "display-message -p -t #{pane.id} #{Guard.quote_format(f.format)}"

    with {:ok, payload} <- Guard.run(pane, inner, :read, opts),
         {:ok, rec} <- Format.parse_one(f, payload) do
      dead? = rec["pane_dead"] == "1"
      status = maybe_int(rec["pane_dead_status"])
      signal = signal(rec["pane_dead_signal"])

      case {dead?, status, signal, delays} do
        {true, nil, nil, [d | more]} ->
          Process.sleep(d)
          read_state(pane, opts, more)

        _ ->
          {:ok,
           %PaneState{
             dead?: dead?,
             status: if(dead? and status == nil and signal == nil, do: :unknown, else: status),
             signal: signal,
             in_mode?: rec["pane_in_mode"] == "1",
             synchronized?: rec["pane_synchronized"] == "1"
           }}
      end
    else
      {:error, _, _} = e -> e
      {:error, reason} -> {:error, :failed, reason}
    end
  end

  ## Clients

  @doc """
  List clients attached to the pane's session. A failed or short listing is
  an error, never an empty list.
  """
  @spec clients(Pane.t(), keyword()) :: {:ok, [Tmex.Client.t()]} | {:error, kind(), term()}
  def clients(%Pane{} = pane, opts \\ []) do
    f =
      Format.new(
        ~w(client_name client_pid client_readonly client_control_mode client_session window_id client_activity)
      )

    inner = "list-clients -t #{pane.id} -F #{Guard.quote_format(f.format)}"

    with {:ok, payload} <- Guard.run(pane, inner, :read, opts),
         {:ok, recs} <- Format.parse(f, payload) do
      {:ok,
       Enum.map(recs, fn r ->
         %Tmex.Client{
           name: r["client_name"],
           pid: maybe_int(r["client_pid"]),
           readonly?: r["client_readonly"] == "1",
           control_mode?: r["client_control_mode"] == "1",
           session: r["client_session"],
           window: r["window_id"],
           activity: maybe_int(r["client_activity"])
         }
       end)}
    else
      {:error, _, _} = e -> e
      {:error, reason} -> {:error, :failed, reason}
    end
  end

  @doc """
  Build a shell command that attaches to the pane's session with its socket
  spelled out and `TMUX` cleared. Pass `:readonly` to attach read-only.

  The default `target: :session` opens the current pane of the session.
  Use `target: :pane` to select the exact live pane. This changes shared
  focus, even for a read-only attach. The command checks the pane identity
  and refuses if a writable client is attached to its session. For a
  window linked into multiple sessions, it checks the entire server. It may
  unzoom the window to reveal the pane and refuses if a different modal pane
  holds focus.

  A refused pane attach exits nonzero. Returns `nil` for an invalid target
  or unsafe command text.
  """
  @spec attach_command(Pane.t(), keyword()) :: String.t() | nil
  def attach_command(%Pane{} = pane, opts \\ []) do
    readonly = if Keyword.get(opts, :readonly, false), do: " -r", else: ""
    target = Keyword.get(opts, :target, :session)

    with false <- Enum.any?([pane.tmux, pane.socket], &unsafe_display?/1),
         command when is_binary(command) <- attach_suffix(pane, target, readonly) do
      "env -u TMUX #{sh_quote(pane.tmux)} -S #{sh_quote(pane.socket)} " <> command
    else
      _ -> nil
    end
  end

  defp attach_suffix(pane, :session, readonly) do
    unless unsafe_display?(pane.session) do
      "attach#{readonly} -t " <> sh_quote("=" <> pane.session)
    end
  end

  defp attach_suffix(%Pane{server: {server_pid, started}, pid: pid} = pane, :pane, readonly)
       when is_integer(pid) and pid > 0 do
    if Pane.valid_id?(pane.id) and decimal?(server_pid) and decimal?(started) do
      # A linked window shares its active pane across sessions.
      server_writers = ~S(#{L:#{?#{&&:#{!=:#{client_session},},#{?client_readonly,0,1}},W,}})
      writers = "\#{?window_linked,#{server_writers},#{Guard.writable_clients()}}"
      checks = Guard.conditions(pane, :write, refuse_in_mode: false)
      modal_allows_focus = ~S(#{?window_modal_pane,#{==:#{window_modal_pane},#{pane_id}},1})
      condition = Guard.condition(checks ++ ["\#{?#{writers},0,1}", modal_allows_focus])
      attach = "select-pane -t #{pane.id} ; attach#{readonly} -t #{pane.id}"
      refused = "display-message -p tmex-pane-attach-refused ; run-shell 'exit 1'"

      "-N if-shell -t #{sh_quote(pane.id)} -F #{sh_quote(condition)} " <>
        "#{sh_quote(attach)} #{sh_quote(refused)}"
    end
  end

  defp attach_suffix(_pane, _target, _readonly), do: nil

  defp decimal?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9]+\z/, value)

  defp unsafe_display?(s) do
    not is_binary(s) or not String.valid?(s) or
      String.match?(
        s,
        ~r/[\x00-\x1f\x7f\x{80}-\x{9f}\x{200e}\x{200f}\x{202a}-\x{202e}\x{2066}-\x{2069}]/u
      )
  end

  ## Lifecycle

  @doc "Kill the pane, guarded by server identity and the pane's recorded pid."
  @spec kill(Pane.t(), keyword()) :: outcome()
  def kill(%Pane{} = pane, opts \\ []) do
    case Guard.run(pane, "kill-pane -t #{pane.id}", :read, opts) do
      {:ok, _} -> :ok
      e -> e
    end
  end

  ## Helpers

  defp clean_arg?(s), do: is_binary(s) and not String.contains?(s, <<0>>)

  defp env_pair?({k, v}),
    do: is_binary(k) and Regex.match?(@env_name, k) and clean_arg?(v)

  defp env_pair?(_), do: false

  defp sh_quote(s), do: "'" <> String.replace(s, "'", "'\\''") <> "'"

  defp int(s), do: String.to_integer(s)

  # tmux 3.8 reports pane_dead_signal as a name ("term"); older releases as a number.
  @signals %{
    "hup" => 1,
    "int" => 2,
    "quit" => 3,
    "ill" => 4,
    "trap" => 5,
    "abrt" => 6,
    "fpe" => 8,
    "kill" => 9,
    "segv" => 11,
    "pipe" => 13,
    "alrm" => 14,
    "term" => 15
  }

  defp signal(""), do: nil

  defp signal(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> Map.get(@signals, s |> String.downcase() |> String.trim_leading("sig"), s)
    end
  end

  defp maybe_int(""), do: nil
  defp maybe_int(s), do: String.to_integer(s)
end
