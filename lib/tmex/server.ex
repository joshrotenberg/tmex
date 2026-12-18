defmodule Tmex.Server do
  @moduledoc """
  A private tmux server: its socket, empty config, environment, identity and
  ownership.

  ## Modes

    * `:owned` (default) - `tmux -D` runs as a `Forcola.Daemon` child in a new
      0700 directory. The server dies with this process, or with the BEAM,
      and the directory is removed on terminate. Use for tests and
      short-lived tools.
    * `:detached` - `start-server ; set-option -s exit-empty off` on a
      private socket in a 0700 directory. The server outlives this process
      and the BEAM, so a person can attach or take over. Stopping this
      process leaves it running; `kill_server/1` stops it after checking the
      owner token. A new process can adopt it later with `:adopt`, for
      example after a BEAM restart.

  Every server gets an empty config (`-f /dev/null`) and the minimal
  environment (HOME, LANG, LC_*, PATH and a few more). Its identity `\#{pid}:\#{start_time}` is read
  once and stored on every pane handle.

  ## Options

    * `:name` - registered name. For `:detached` it also names the socket
      (`<dir>/<name>.sock`) unless `:socket_name` is given.
    * `:socket_name` - socket name for `:detached`, `[A-Za-z0-9_-]+`.
    * `:mode` - `:owned` or `:detached`.
    * `:size` - default `{width, height}` for spawned panes, default `{200, 50}`.
    * `:dir` - for `:owned`, the parent of the new temp directory (default
      `System.tmp_dir!/0`); for `:detached`, the socket directory (default
      `<tmp>/tmex-<user>`).
    * `:tmux` - path to the tmux binary (default: found on `PATH`).
    * `:owner` - owner token for `:detached` (default: random). To adopt
      the server later, pass a token you keep, since adopting checks it.
    * `:adopt` - for `:detached` only: `false` (default) refuses a socket
      with a running server; `true` adopts the running server if its
      `@tmex_owner` equals `:owner`, and fails with `{:no_server, socket}`
      when none is running; `:or_start` adopts a running server or starts
      one. Adopting requires `:owner`. Use `Tmex.panes/2` afterwards to get
      handles for the panes tmex spawned there.

  ## Adopting a detached server

      {:ok, s} = Tmex.Server.start_link(mode: :detached, name: :agents, owner: token)
      {:ok, pane} = Tmex.spawn(s, ["claude"])
      # ... the BEAM restarts ...
      {:ok, s} =
        Tmex.Server.start_link(mode: :detached, name: :agents, owner: token, adopt: true)

      {:ok, [^pane]} = Tmex.panes(s)
  """

  use GenServer

  alias Tmex.{Format, Transport.Cmd}

  defmodule Info do
    @moduledoc "What callers need to talk to a server directly."
    @enforce_keys [:mode, :socket, :dir, :tmux, :identity, :version, :size, :owner]
    defstruct @enforce_keys
    @type t :: %__MODULE__{}
  end

  @default_size {200, 50}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    gen = if opts[:name], do: [name: opts[:name]], else: []
    GenServer.start_link(__MODULE__, opts, gen)
  end

  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :id, Keyword.get(opts, :name, __MODULE__)),
      start: {__MODULE__, :start_link, [opts]},
      shutdown: 20_000
    }
  end

  @doc "Connection details and identity of a running server."
  @spec info(GenServer.server()) :: Info.t()
  def info(server), do: GenServer.call(server, :info)

  @doc "Stop the server process. An `:owned` tmux server stops with it."
  @spec stop(GenServer.server()) :: :ok
  def stop(server), do: GenServer.stop(server)

  @doc """
  Kill the tmux server if its identity and owner token still match, then
  stop this process. The only way tmex stops a `:detached` server.
  """
  @spec kill_server(GenServer.server()) :: :ok | {:error, term()}
  def kill_server(server) do
    case GenServer.call(server, :kill_server, 15_000) do
      :ok -> GenServer.stop(server)
      e -> e
    end
  end

  ## GenServer

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    mode = Keyword.get(opts, :mode, :owned)

    with {:ok, tmux} <- find_tmux(opts),
         {:ok, size} <- check_size(Keyword.get(opts, :size, @default_size)),
         :ok <- check_adopt(mode, opts) do
      owner = Keyword.get_lazy(opts, :owner, fn -> random() end)
      base = %{mode: mode, tmux: tmux, size: size, owner: owner, daemon: nil}

      case start(mode, base, opts) do
        {:ok, state} -> {:ok, state}
        {:error, reason} -> {:stop, reason}
      end
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  defp start(:owned, base, opts) do
    parent = Keyword.get_lazy(opts, :dir, &System.tmp_dir!/0)
    dir = Path.join(parent, "tmex-" <> random())

    with :ok <- make_private_dir(dir, :new),
         socket = Path.join(dir, "server"),
         :ok <- check_socket_length(socket) do
      conn = %{tmux: base.tmux, socket: socket}

      daemon_opts = [
        argv: [base.tmux, "-u", "-S", socket, "-f", "/dev/null", "-D"],
        env_mode: :replace,
        env: Tmex.Env.minimal(),
        kill_grace_ms: 1_000,
        output: fn _, _ -> :ok end,
        ready: fn -> match?({:ok, _}, Cmd.run(conn, [~W(display-message -p #{pid})])) end,
        ready_timeout_ms: 5_000,
        ready_poll_ms: 20
      ]

      case Forcola.Daemon.start_link(daemon_opts) do
        {:ok, daemon} ->
          setup_or_cleanup(Map.merge(base, %{dir: dir, socket: socket, daemon: daemon}))

        {:error, reason} ->
          File.rm_rf(dir)
          {:error, {:server_start, reason}}
      end
    end
  end

  defp start(:detached, base, opts) do
    dir = Keyword.get_lazy(opts, :dir, fn -> Path.join(System.tmp_dir!(), "tmex-#{user()}") end)
    name = (opts[:socket_name] || opts[:name] || :default) |> socket_name()

    with :ok <- make_private_dir(dir, :existing_ok),
         socket = Path.join(dir, name <> ".sock"),
         :ok <- check_socket_length(socket),
         conn = %{tmux: base.tmux, socket: socket},
         {:ok, how} <- claim(conn, Keyword.get(opts, :adopt, false)) do
      state = Map.merge(base, %{dir: dir, socket: socket})
      if how == :adopt, do: adopt(state), else: start_detached(conn, state)
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp start(mode, _, _), do: {:error, {:bad_mode, mode}}

  defp setup_or_cleanup(state) do
    case setup(state) do
      {:ok, state} ->
        {:ok, state}

      e ->
        cleanup(state)
        e
    end
  end

  defp start_detached(conn, state) do
    case Cmd.run(conn, [~w(start-server), ~w(set-option -s exit-empty off)], start_server: true) do
      {:ok, _} -> setup(state)
      {:error, reason} -> {:error, reason}
    end
  end

  # Decide whether to start a server on the socket or adopt the running one.
  defp claim(conn, false) do
    with :ok <- ensure_free(conn), do: {:ok, :start}
  end

  defp claim(conn, adopt) do
    case Cmd.run(conn, [~W(display-message -p #{pid})]) do
      {:ok, _} -> {:ok, :adopt}
      {:error, :no_server} when adopt == :or_start -> {:ok, :start}
      {:error, :no_server} -> {:error, {:no_server, conn.socket}}
      {:error, reason} -> {:error, {:socket_check, reason}}
    end
  end

  # Read identity and owner token in one call; adopt only on a matching
  # token, and never rewrite the token of a server tmex did not start here.
  defp adopt(state) do
    conn = %{tmux: state.tmux, socket: state.socket}
    f = Format.new(~w(pid start_time version @tmex_owner))

    with {:ok, out} <- Cmd.run(conn, [["display-message", "-p", f.format]]),
         {:ok, rec} <- Format.parse_one(f, out),
         :ok <- check_owner(rec["@tmex_owner"], state.owner),
         {:ok, _} <- Cmd.run(conn, safety_options()) do
      {:ok,
       Map.merge(state, %{identity: {rec["pid"], rec["start_time"]}, version: rec["version"]})}
    else
      {:error, :not_owner} -> {:error, :not_owner}
      {:error, reason} -> {:error, {:server_adopt, reason}}
    end
  end

  defp check_owner(token, owner) when token != "" and token == owner, do: :ok
  defp check_owner(_, _), do: {:error, :not_owner}

  defp check_adopt(mode, opts) do
    case {mode, Keyword.get(opts, :adopt, false), Keyword.has_key?(opts, :owner)} do
      {_, false, _} -> :ok
      {:detached, a, true} when a in [true, :or_start] -> :ok
      {:detached, a, false} when a in [true, :or_start] -> {:error, :owner_required}
      {_, a, _} -> {:error, {:bad_adopt, mode, a}}
    end
  end

  defp safety_options do
    [
      ~w(set-option -g exit-unattached off),
      ~w(set-option -g destroy-unattached off),
      ~w(set-option -gw synchronize-panes off)
    ]
  end

  # Read identity in one call, then set server options.
  defp setup(state) do
    conn = %{tmux: state.tmux, socket: state.socket}
    f = Format.new(~w(pid start_time version socket_path))

    with {:ok, out} <- Cmd.run(conn, [["display-message", "-p", f.format]]),
         {:ok, rec} <- Format.parse_one(f, out),
         {:ok, _} <-
           Cmd.run(conn, [["set-option", "-s", "@tmex_owner", state.owner] | safety_options()]) do
      identity = {rec["pid"], rec["start_time"]}

      {:ok,
       Map.merge(state, %{
         identity: identity,
         version: rec["version"]
       })}
    else
      {:error, reason} -> {:error, {:server_setup, reason}}
    end
  end

  @impl true
  def handle_call(:info, _from, s) do
    info = %Info{
      mode: s.mode,
      socket: s.socket,
      dir: s.dir,
      tmux: s.tmux,
      identity: s.identity,
      version: s.version,
      size: s.size,
      owner: s.owner
    }

    {:reply, info, s}
  end

  def handle_call(:kill_server, _from, s) do
    {pid, start} = s.identity
    conn = %{tmux: s.tmux, socket: s.socket}

    cond =
      "\#{&&:\#{==:\#{pid}:\#{start_time},#{pid}:#{start}},\#{==:\#{@tmex_owner},#{s.owner}}}"

    reply =
      case Cmd.run(conn, [["if-shell", "-F", cond, "display-message -p ok ; kill-server"]]) do
        {:ok, "ok\n"} -> :ok
        {:ok, _} -> {:error, :not_owner}
        {:error, reason} -> {:error, reason}
      end

    {:reply, reply, s}
  end

  @impl true
  def handle_info({:EXIT, daemon, reason}, %{daemon: daemon} = s) do
    {:stop, {:tmux_exited, reason}, %{s | daemon: nil}}
  end

  def handle_info({:EXIT, _pid, :normal}, s), do: {:noreply, s}
  def handle_info({:EXIT, _pid, reason}, s), do: {:stop, reason, s}
  def handle_info(_msg, s), do: {:noreply, s}

  @impl true
  def terminate(_reason, s), do: cleanup(s)

  defp cleanup(%{mode: :owned} = s) do
    if s.daemon && Process.alive?(s.daemon) do
      try do
        GenServer.stop(s.daemon, :shutdown, 15_000)
      catch
        :exit, _ -> :ok
      end
    end

    File.rm_rf(s.dir)
    :ok
  end

  defp cleanup(_s), do: :ok

  ## Helpers

  defp find_tmux(opts) do
    case Keyword.get(opts, :tmux) || System.find_executable("tmux") do
      nil -> {:error, :tmux_not_found}
      path -> {:ok, path}
    end
  end

  defp check_size({w, h} = size) when is_integer(w) and is_integer(h) and w > 0 and h > 0,
    do: {:ok, size}

  defp check_size(size), do: {:error, {:bad_size, size}}

  @doc false
  def check_socket_length(socket) do
    max = if match?({:unix, :darwin}, :os.type()), do: 103, else: 107

    if byte_size(socket) <= max,
      do: :ok,
      else: {:error, {:socket_path_too_long, socket}}
  end

  defp make_private_dir(dir, :new) do
    case File.mkdir(dir) do
      :ok -> File.chmod(dir, 0o700)
      {:error, reason} -> {:error, {:mkdir, dir, reason}}
    end
  end

  defp make_private_dir(dir, :existing_ok) do
    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700),
         {:ok, %{type: :directory, access: :read_write}} <- File.stat(dir) do
      :ok
    else
      {:ok, stat} -> {:error, {:bad_dir, dir, stat.type}}
      {:error, reason} -> {:error, {:mkdir, dir, reason}}
    end
  end

  defp ensure_free(conn) do
    case Cmd.run(conn, [~W(display-message -p #{pid})]) do
      {:ok, _} -> {:error, {:already_running, conn.socket}}
      {:error, :no_server} -> :ok
      {:error, reason} -> {:error, {:socket_check, reason}}
    end
  end

  defp socket_name(name) do
    name = to_string(name)

    if Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, name),
      do: name,
      else: raise(ArgumentError, "server name must be [A-Za-z0-9_-]+, got: #{inspect(name)}")
  end

  defp user, do: System.get_env("USER") || "user"

  defp random, do: Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
end
