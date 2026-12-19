defmodule Tmex.ServerTest do
  use ExUnit.Case, async: true
  @moduletag :tmux

  alias Tmex.Server
  alias Tmex.Transport.Cmd

  test "owned server: private dir, identity, cleanup on stop" do
    {:ok, server} = Server.start_link(mode: :owned)
    info = Server.info(server)

    assert {pid, start} = info.identity
    assert pid =~ ~r/\A\d+\z/
    assert start =~ ~r/\A\d+\z/
    assert info.version =~ ~r/\A\d+\.\d+/
    assert File.stat!(info.dir).access == :read_write
    assert Bitwise.band(File.stat!(info.dir).mode, 0o777) == 0o700

    assert {:ok, out} =
             Cmd.run(info, [["show-options", "-sv", "@tmex_owner"]])

    assert String.trim(out) == info.owner

    :ok = Server.stop(server)
    refute File.exists?(info.dir)
    assert {:error, :no_server} = Cmd.run(info, [~W(display-message -p #{pid})])
  end

  @tag capture_log: true
  test "owned server dies with its owner process" do
    test = self()

    owner =
      spawn(fn ->
        {:ok, s} = Server.start_link(mode: :owned)
        send(test, {:info, Server.info(s)})
        Process.sleep(:infinity)
      end)

    assert_receive {:info, info}, 5_000
    Process.exit(owner, :kill)
    Process.sleep(1_500)
    assert {:error, _} = Cmd.run(info, [~W(display-message -p #{pid})])
  end

  test "detached server outlives its process; kill_server checks owner" do
    dir = Path.join(System.tmp_dir!(), "tmex-dt-" <> Base.encode16(:crypto.strong_rand_bytes(3)))
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, s} = Server.start_link(mode: :detached, name: :tmex_detached_test, dir: dir)
    info = Server.info(s)
    assert info.socket == Path.join(dir, "tmex_detached_test.sock")
    assert {:ok, _} = Tmex.spawn(s, ["sleep", "30"])

    # A second server on the same socket is refused.
    Process.flag(:trap_exit, true)

    assert {:error, {:already_running, _}} =
             GenServer.start(Server, mode: :detached, dir: dir, socket_name: "tmex_detached_test")

    GenServer.stop(s)
    assert {:ok, _} = Cmd.run(info, [~W(display-message -p #{pid})])

    # Re-adopting is out of scope for v0.1; check the owner guard directly.
    {spid, start} = info.identity
    cond = "\#{&&:\#{==:\#{pid}:\#{start_time},#{spid}:#{start}},\#{==:\#{@tmex_owner},wrong}}"
    assert {:ok, ""} = Cmd.run(info, [["if-shell", "-F", cond, "kill-server"]])
    assert {:ok, _} = Cmd.run(info, [~W(display-message -p #{pid})])

    cond =
      "\#{&&:\#{==:\#{pid}:\#{start_time},#{spid}:#{start}},\#{==:\#{@tmex_owner},#{info.owner}}}"

    assert {:ok, _} = Cmd.run(info, [["if-shell", "-F", cond, "kill-server"]])
    Process.sleep(200)
    assert {:error, :no_server} = Cmd.run(info, [~W(display-message -p #{pid})])
  end

  describe "adopting a detached server" do
    setup do
      dir =
        Path.join(System.tmp_dir!(), "tmex-ad-" <> Base.encode16(:crypto.strong_rand_bytes(3)))

      on_exit(fn -> File.rm_rf(dir) end)
      Process.flag(:trap_exit, true)
      %{dir: dir, opts: [mode: :detached, dir: dir, socket_name: "adopt", owner: "tok-1"]}
    end

    test "a new process adopts the server and drives the same pane", %{opts: opts} do
      {:ok, s1} = Server.start_link(opts)
      info1 = Server.info(s1)
      on_exit(fn -> Cmd.run(info1, [~w(kill-server)]) end)

      {:ok, pane} =
        Tmex.spawn(s1, ["sh", "-c", "echo READY; read x; echo got=$x; sleep 30"],
          cwd: System.tmp_dir!()
        )

      {:ok, _} = Tmex.Wait.until(pane, &has?(&1, "READY"))
      GenServer.stop(s1)

      {:ok, s2} = Server.start_link([adopt: true] ++ opts)
      info2 = Server.info(s2)
      assert info2.identity == info1.identity
      assert info2.owner == "tok-1"

      assert {:ok, [^pane]} = Tmex.panes(s2)
      assert :ok = Tmex.paste(pane, "hello", bracketed: false)
      assert :ok = Tmex.keys(pane, [:enter])
      assert {:ok, _} = Tmex.Wait.until(pane, &has?(&1, "got=hello"))
    end

    test "wrong owner token is refused and the token is kept", %{opts: opts} do
      {:ok, s1} = Server.start_link(opts)
      info = Server.info(s1)
      on_exit(fn -> Cmd.run(info, [~w(kill-server)]) end)
      GenServer.stop(s1)

      assert {:error, :not_owner} =
               GenServer.start(Server, Keyword.merge(opts, adopt: true, owner: "tok-2"))

      assert {:ok, "tok-1\n"} = Cmd.run(info, [["show-options", "-sv", "@tmex_owner"]])
    end

    test "no running server", %{opts: opts, dir: dir} do
      assert {:error, {:no_server, socket}} = GenServer.start(Server, [adopt: true] ++ opts)
      assert socket == Path.join(dir, "adopt.sock")

      {:ok, s} = Server.start_link([adopt: :or_start] ++ opts)
      assert Server.info(s).owner == "tok-1"
      assert {:ok, []} = Tmex.panes(s)
      assert :ok = Server.kill_server(s)
    end

    test "adopting needs an owner token and detached mode", %{opts: opts} do
      assert {:error, :owner_required} =
               GenServer.start(Server, Keyword.delete([adopt: true] ++ opts, :owner))

      assert {:error, {:bad_adopt, :owned, true}} =
               GenServer.start(Server, mode: :owned, adopt: true, owner: "x")
    end
  end

  test "panes/2 skips panes tmex did not spawn" do
    {:ok, s} = Server.start_link(mode: :owned)
    info = Server.info(s)
    {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])
    {:ok, _} = Cmd.run(info, [~w(new-session -d -s other -- sleep 30)])
    assert {:ok, [^pane]} = Tmex.panes(s)
    Server.stop(s)
  end

  defp has?(screen, text), do: Enum.any?(screen.rows, &String.contains?(&1, text))

  test "detached kill_server" do
    dir = Path.join(System.tmp_dir!(), "tmex-dk-" <> Base.encode16(:crypto.strong_rand_bytes(3)))
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, s} = Server.start_link(mode: :detached, name: :tmex_dk, dir: dir)
    info = Server.info(s)
    assert :ok = Server.kill_server(s)
    Process.sleep(200)
    assert {:error, :no_server} = Cmd.run(info, [~W(display-message -p #{pid})])
  end

  test "server environment is minimal" do
    System.put_env("TMEX_LEAK_CHECK", "1")
    System.put_env("EDITOR", "vi")
    on_exit(fn -> System.delete_env("TMEX_LEAK_CHECK") end)
    {:ok, s} = Server.start_link(mode: :owned)
    info = Server.info(s)
    {:ok, out} = Cmd.run(info, [~w(show-environment -g)])
    refute out =~ "TMEX_LEAK_CHECK"
    refute out =~ ~r/^EDITOR=/m
    refute out =~ ~r/^TMUX=/m
    Server.stop(s)
  end

  test "socket path too long is refused before start" do
    Process.flag(:trap_exit, true)
    long = Path.join(System.tmp_dir!(), String.duplicate("d", 110))
    assert {:error, {:socket_path_too_long, _}} = Server.start_link(mode: :detached, dir: long)
    File.rm_rf(long)
  end
end
