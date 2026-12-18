defmodule Tmex.ServerTest do
  use ExUnit.Case, async: true
  @moduletag :tmux

  alias Tmex.Server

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
             Tmex.Transport.Cmd.run(info, [["show-options", "-sv", "@tmex_owner"]])

    assert String.trim(out) == info.owner

    :ok = Server.stop(server)
    refute File.exists?(info.dir)
    assert {:error, :no_server} = Tmex.Transport.Cmd.run(info, [~W(display-message -p #{pid})])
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
    assert {:error, _} = Tmex.Transport.Cmd.run(info, [~W(display-message -p #{pid})])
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
    assert {:ok, _} = Tmex.Transport.Cmd.run(info, [~W(display-message -p #{pid})])

    # Re-adopting is out of scope for v0.1; check the owner guard directly.
    {spid, start} = info.identity
    cond = "\#{&&:\#{==:\#{pid}:\#{start_time},#{spid}:#{start}},\#{==:\#{@tmex_owner},wrong}}"
    assert {:ok, ""} = Tmex.Transport.Cmd.run(info, [["if-shell", "-F", cond, "kill-server"]])
    assert {:ok, _} = Tmex.Transport.Cmd.run(info, [~W(display-message -p #{pid})])

    cond =
      "\#{&&:\#{==:\#{pid}:\#{start_time},#{spid}:#{start}},\#{==:\#{@tmex_owner},#{info.owner}}}"

    assert {:ok, _} = Tmex.Transport.Cmd.run(info, [["if-shell", "-F", cond, "kill-server"]])
    Process.sleep(200)
    assert {:error, :no_server} = Tmex.Transport.Cmd.run(info, [~W(display-message -p #{pid})])
  end

  test "detached kill_server" do
    dir = Path.join(System.tmp_dir!(), "tmex-dk-" <> Base.encode16(:crypto.strong_rand_bytes(3)))
    on_exit(fn -> File.rm_rf(dir) end)
    {:ok, s} = Server.start_link(mode: :detached, name: :tmex_dk, dir: dir)
    info = Server.info(s)
    assert :ok = Server.kill_server(s)
    Process.sleep(200)
    assert {:error, :no_server} = Tmex.Transport.Cmd.run(info, [~W(display-message -p #{pid})])
  end

  test "server environment is minimal" do
    System.put_env("TMEX_LEAK_CHECK", "1")
    System.put_env("EDITOR", "vi")
    on_exit(fn -> System.delete_env("TMEX_LEAK_CHECK") end)
    {:ok, s} = Server.start_link(mode: :owned)
    info = Server.info(s)
    {:ok, out} = Tmex.Transport.Cmd.run(info, [~w(show-environment -g)])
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
