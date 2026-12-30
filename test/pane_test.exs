defmodule Tmex.PaneTest do
  use Tmex.Case, async: true

  alias Tmex.{Pane, PaneState, Screen}
  alias Tmex.Transport.Cmd

  describe "spawn/3" do
    test "program is the pane's own process, with env, cwd and size", %{server: s, tmp: tmp} do
      {:ok, pane} =
        Tmex.spawn(s, ["sh", "-c", "echo pid=$$ cwd=$(basename $(pwd)) foo=$FOO; sleep 30"],
          cwd: tmp,
          env: %{"FOO" => "bar baz"},
          size: {120, 30}
        )

      assert Pane.valid_id?(pane.id)
      {:ok, screen} = Tmex.Wait.until(pane, &screen_has?(&1, "pid="))
      line = Enum.find(screen.rows, &String.contains?(&1, "pid="))
      assert line =~ "pid=#{pane.pid} "
      assert line =~ "cwd=#{Path.basename(tmp)}"
      assert line =~ "foo=bar baz"
      assert screen.size == {120, 30}
    end

    test "missing cwd is not_sent", %{server: s, tmp: tmp} do
      assert {:error, :not_sent, {:invalid, {:no_such_dir, _}}} =
               Tmex.spawn(s, ["true"], cwd: Path.join(tmp, "nope"))
    end

    test "bad arguments are not_sent", %{server: s} do
      assert {:error, :not_sent, {:invalid, {:argv, _}}} = Tmex.spawn(s, [])
      assert {:error, :not_sent, {:invalid, {:argv, _}}} = Tmex.spawn(s, ["a\0b"])

      assert {:error, :not_sent, {:invalid, {:env, _}}} =
               Tmex.spawn(s, ["true"], env: %{"A=B" => "x"})

      assert {:error, :not_sent, {:invalid, {:log, _}}} = Tmex.spawn(s, ["true"], log: "rel.log")
    end

    test "log captures output from the first byte", %{server: s, tmp: tmp} do
      log = Path.join(tmp, "out.log")
      {:ok, pane} = Tmex.spawn(s, ["sh", "-c", "printf first-line; sleep 30"], log: log)
      assert await_bytes(log, "first-line") == "first-line"
      assert :ok = Tmex.kill(pane)
    end

    test "session names map . to +", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sleep", "30"], session: "a.b")
      assert pane.session == "a+b"
    end
  end

  describe "paste/3" do
    test "bracketed paste arrives byte for byte", %{server: s, tmp: tmp} do
      {pane, out} = spawn_echo(s, tmp, ["--bracketed"])
      text = "hello world\nsecond line\twith tab\nünï ✓ 'quotes' \"dq\" ; $HOME `x`"
      assert :ok = Tmex.paste(pane, text)
      expected = "\e[200~" <> text <> "\e[201~"
      assert await_bytes(out, expected) == expected
    end

    test "CRLF and CR become LF", %{server: s, tmp: tmp} do
      {pane, out} = spawn_echo(s, tmp, ["--bracketed"])
      assert :ok = Tmex.paste(pane, "a\r\nb\rc")
      assert await_bytes(out, "\e[200~a\nb\nc\e[201~") == "\e[200~a\nb\nc\e[201~"
    end

    test "long text", %{server: s, tmp: tmp} do
      {pane, out} = spawn_echo(s, tmp, ["--bracketed"])
      text = Enum.map_join(1..400, "\n", &"line #{&1} #{String.duplicate("x", 60)}")
      assert byte_size(text) > 20_000
      assert :ok = Tmex.paste(pane, text)
      expected = "\e[200~" <> text <> "\e[201~"
      assert await_bytes(out, expected, 5_000) == expected
    end

    test "control bytes are refused before dispatch", %{server: s, tmp: tmp} do
      {pane, out} = spawn_echo(s, tmp)
      assert {:error, :not_sent, {:invalid, {:control_byte, 27}}} = Tmex.paste(pane, "a\e[2Jb")
      assert {:error, :not_sent, :menu_showing} = Tmex.paste(pane, "x", menu: true)
      Process.sleep(100)
      assert File.read!(out) == ""
    end

    test "no buffers are left behind", %{server: s, tmp: tmp} do
      {pane, _out} = spawn_echo(s, tmp, ["--bracketed"])
      assert :ok = Tmex.paste(pane, "abc")
      {:ok, out} = Cmd.run(pane, [~w(list-buffers)])
      assert out == ""
      assert Path.wildcard(Path.join(Path.dirname(pane.socket), "tmex-*")) == []
    end

    test "unbracketed paste", %{server: s, tmp: tmp} do
      {pane, out} = spawn_echo(s, tmp)
      assert :ok = Tmex.paste(pane, "plain", bracketed: false)
      assert await_bytes(out, "plain") == "plain"
    end
  end

  describe "keys/3" do
    test "named keys arrive as expected bytes", %{server: s, tmp: tmp} do
      {pane, out} = spawn_echo(s, tmp)

      assert :ok =
               Tmex.keys(pane, [:enter, :escape, :tab, {:ctrl, ?c}, :up, :backspace],
                 interval_ms: 10
               )

      expected = "\r\e\t\x03\e[A\x7f"
      assert await_bytes(out, expected) == expected
    end

    test "unknown keys are refused before any key is sent", %{server: s, tmp: tmp} do
      {pane, out} = spawn_echo(s, tmp)
      assert {:error, :not_sent, {:invalid, {:key, "Enter"}}} = Tmex.keys(pane, [:enter, "Enter"])
      Process.sleep(100)
      assert File.read!(out) == ""
    end

    test "refused in copy mode", %{server: s, tmp: tmp} do
      {pane, out} = spawn_echo(s, tmp)
      {:ok, _} = Cmd.run(pane, [["copy-mode", "-t", pane.id]])
      assert {:error, :not_sent, :in_mode} = Tmex.keys(pane, [:enter])
      assert {:error, :not_sent, :in_mode} = Tmex.paste(pane, "x")
      {:ok, %PaneState{in_mode?: true}} = Tmex.state(pane)
      Process.sleep(100)
      assert File.read!(out) == ""
    end

    test "refused when panes are synchronized", %{server: s, tmp: tmp} do
      {pane, _out} = spawn_echo(s, tmp)

      {:ok, _} =
        Cmd.run(pane, [
          ["set-option", "-w", "-t", pane.id, "synchronize-panes", "on"]
        ])

      assert {:error, :not_sent, :refused} = Tmex.keys(pane, [:enter])
    end
  end

  describe "guards" do
    test "a different server identity is never hit", %{server: s, tmp: tmp} do
      {pane, out} = spawn_echo(s, tmp)
      other = %{pane | server: {"1", "2"}}
      assert {:error, :not_sent, :server_changed} = Tmex.keys(other, [:enter])
      assert {:error, :not_sent, :server_changed} = Tmex.paste(other, "x")
      assert {:error, :not_sent, :server_changed} = Tmex.kill(other)
      assert {:error, :not_sent, :server_changed} = Tmex.capture(other)
      Process.sleep(100)
      assert File.read!(out) == ""
    end

    test "a respawned pane is not hit", %{server: s, tmp: tmp} do
      {pane, out} = spawn_echo(s, tmp)
      stale = %{pane | pid: pane.pid + 100_000}
      assert {:error, :not_sent, :pid_changed} = Tmex.keys(stale, [:enter])
      Process.sleep(100)
      assert File.read!(out) == ""
    end

    test "a gone pane is not_found", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])
      assert :ok = Tmex.kill(pane)
      assert {:error, :not_sent, :not_found} = Tmex.keys(pane, [:enter])
      assert {:error, :not_sent, :not_found} = Tmex.kill(pane)
    end

    test "invalid pane id is not_sent", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])
      bad = %{pane | id: "%1;kill-server"}
      assert {:error, :not_sent, {:invalid, _}} = Tmex.keys(bad, [:enter])
      assert {:error, :not_sent, {:invalid, _}} = Tmex.paste(bad, "x")
    end

    test "writes to a dead pane are refused", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sh", "-c", "exit 3"])
      {:ok, %PaneState{dead?: true, status: 3}} = wait_dead(pane)
      assert {:error, :not_sent, :dead} = Tmex.keys(pane, [:enter])
    end
  end

  describe "capture/2 and state/1" do
    test "screen with size and cursor", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sh", "-c", "printf 'one\\ntwo'; sleep 30"], size: {40, 10})
      {:ok, %Screen{} = screen} = Tmex.Wait.until(pane, &screen_has?(&1, "two"))
      assert screen.size == {40, 10}
      assert Enum.take(screen.rows, 2) == ["one", "two"]
      assert screen.cursor == {3, 1}
      refute screen.dead?
      refute screen.in_mode?
    end

    test "escapes", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sh", "-c", "printf '\\033[2mdim\\033[0m'; sleep 30"])
      {:ok, _} = Tmex.Wait.until(pane, &screen_has?(&1, "dim"))
      {:ok, screen} = Tmex.capture(pane, escapes: true)
      assert Enum.any?(screen.rows, &String.contains?(&1, "\e[2mdim"))
    end

    test "exit status and signal", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sh", "-c", "exit 7"])
      assert {:ok, %PaneState{dead?: true, status: 7, signal: nil}} = wait_dead(pane)
      {:ok, screen} = Tmex.capture(pane)
      assert screen.dead?

      {:ok, pane} = Tmex.spawn(s, ["sh", "-c", "kill -TERM $$"])
      assert {:ok, %PaneState{dead?: true, signal: 15}} = wait_dead(pane)
    end

    test "alive pane", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])
      assert {:ok, %PaneState{dead?: false, status: nil, in_mode?: false}} = Tmex.state(pane)
    end
  end

  describe "clients" do
    test "lists clients and checks for writable ones", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])
      assert {:ok, []} = Tmex.clients(pane)
      assert :ok = Tmex.Guard.no_writable_client(pane)

      ro = attach_control(pane, ["-r"])
      assert {:ok, [%Tmex.Client{readonly?: true, control_mode?: true}]} = wait_clients(pane, 1)
      assert :ok = Tmex.Guard.no_writable_client(pane)

      rw = attach_control(pane, [])
      assert {:ok, clients} = wait_clients(pane, 2)
      assert Enum.count(clients, & &1.readonly?) == 1
      assert {:error, {:writable_clients, 1}} = Tmex.Guard.no_writable_client(pane)
      assert {:error, :not_sent, :refused} = Tmex.keys(pane, [:enter], refuse_if_attached: true)

      Forcola.Duplex.close(rw)
      Forcola.Duplex.close(ro)
    end

    test "writes go through while a read-only client is attached", %{server: s} do
      # tmux 3.5+ refuses send-keys with "client is read-only" when it
      # resolves an attached read-only client as the command's client
      # (tmex#14); keys pass -c '' so they name none.
      {:ok, pane} = Tmex.spawn(s, ["cat"])
      ro = attach_control(pane, ["-r"])
      assert {:ok, [%Tmex.Client{readonly?: true}]} = wait_clients(pane, 1)

      assert :ok = Tmex.paste(pane, "watched", bracketed: false)
      assert :ok = Tmex.keys(pane, [:enter])
      assert {:ok, _} = Tmex.Wait.until(pane, &(count_rows(&1, "watched") >= 2))

      Forcola.Duplex.close(ro)
    end

    test "clients on another session do not count", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])
      {:ok, other} = Tmex.spawn(s, ["sleep", "30"])
      rw = attach_control(other, [])
      {:ok, [_]} = wait_clients(other, 1)
      assert {:ok, []} = Tmex.clients(pane)
      assert :ok = Tmex.Guard.no_writable_client(pane)
      Forcola.Duplex.close(rw)
    end

    test "attach_command", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sleep", "30"], session: "agent-1")
      cmd = Tmex.attach_command(pane)
      assert cmd == "env -u TMUX '#{pane.tmux}' -S '#{pane.socket}' attach -t '=agent-1'"
      assert Tmex.attach_command(%{pane | session: "x\e]0;y"}) == nil
      assert Tmex.attach_command(%{pane | session: "x\u{202E}y"}) == nil
      assert Tmex.attach_command(%{pane | socket: <<255>>}, target: :pane) == nil
      assert Tmex.attach_command(%{pane | id: "%0; bad"}, target: :pane) == nil
      assert Tmex.attach_command(%{pane | server: {"1,1}", "1"}}, target: :pane) == nil
      assert Tmex.attach_command(pane, target: :window) == nil
    end

    test "pane attach reveals and selects a split in a real read-only client", %{server: s} do
      {:ok, anchor} = Tmex.spawn(s, ["sleep", "30"])
      {:ok, pane} = Tmex.split(anchor, ["sleep", "30"])
      {:ok, other} = Tmex.spawn(s, ["sleep", "30"])
      ro = attach_control(anchor, ["-r"])
      rw = attach_control(other, [])

      try do
        assert {:ok, [%Tmex.Client{readonly?: true}]} = wait_clients(anchor, 1)
        assert {:ok, [%Tmex.Client{readonly?: false}]} = wait_clients(other, 1)
        assert {:ok, ""} = Cmd.run(anchor, [["resize-pane", "-Z", "-t", anchor.id]])
        assert active_pane(anchor) == anchor.id
        command = Tmex.attach_command(pane, target: :pane, readonly: true)

        assert {"", 0} =
                 System.cmd(
                   "python3",
                   [fixture("check_pane_attach.py"), pane.tmux, pane.socket, pane.id, command],
                   stderr_to_stdout: true
                 )

        assert active_pane(anchor) == pane.id

        assert {:ok, "0\n"} =
                 Cmd.run(pane, [
                   ["display-message", "-p", "-t", pane.id, "\#{window_zoomed_flag}"]
                 ])
      after
        Forcola.Duplex.close(ro)
        Forcola.Duplex.close(rw)
      end
    end

    test "pane attach refuses a writable client in the same session", %{server: s} do
      {:ok, anchor} = Tmex.spawn(s, ["sleep", "30"])
      {:ok, pane} = Tmex.split(anchor, ["sleep", "30"])
      command = Tmex.attach_command(pane, target: :pane, readonly: true)
      rw = attach_control(anchor, [])

      try do
        assert {:ok, [%Tmex.Client{readonly?: false}]} = wait_clients(anchor, 1)
        assert_attach_refused(command)
        assert active_pane(anchor) == anchor.id
      after
        Forcola.Duplex.close(rw)
      end
    end

    test "pane attach protects clients in linked sessions", %{server: s} do
      {:ok, anchor} = Tmex.spawn(s, ["sleep", "30"])
      {:ok, pane} = Tmex.split(anchor, ["sleep", "30"])
      {:ok, other} = Tmex.spawn(s, ["sleep", "30"], session: "0")

      {:ok, window} =
        Cmd.run(anchor, [["display-message", "-p", "-t", anchor.id, "\#{window_id}"]])

      {:ok, ""} = Cmd.run(other, [["link-window", "-s", String.trim(window), "-t", "0:"]])
      rw = attach_control(other, [])

      try do
        assert {:ok, [%Tmex.Client{readonly?: false}]} = wait_clients(other, 1)
        assert_attach_refused(Tmex.attach_command(pane, target: :pane))
        assert active_pane(anchor) == anchor.id
      after
        Forcola.Duplex.close(rw)
      end
    end

    test "a pane attach command refuses a respawned process", %{server: s} do
      {:ok, anchor} = Tmex.spawn(s, ["sleep", "30"])
      {:ok, pane} = Tmex.split(anchor, ["sleep", "30"])
      command = Tmex.attach_command(pane, target: :pane)
      assert {:ok, ""} = Cmd.run(pane, [["respawn-pane", "-k", "-t", pane.id, "sleep", "30"]])

      assert_attach_refused(command)
      assert active_pane(anchor) == anchor.id
    end
  end

  test "kill", %{server: s} do
    {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])
    assert :ok = Tmex.kill(pane)
    assert {:error, :not_sent, :not_found} = Tmex.state(pane)
  end

  defp wait_dead(pane, tries \\ 100) do
    case Tmex.state(pane) do
      {:ok, %PaneState{dead?: true}} = ok -> ok
      _ when tries > 0 -> Process.sleep(20) && wait_dead(pane, tries - 1)
      other -> other
    end
  end

  defp count_rows(screen, text), do: Enum.count(screen.rows, &String.contains?(&1, text))

  defp active_pane(pane) do
    active_id = ~S(#{?pane_active,#{pane_id},})
    {:ok, output} = Cmd.run(pane, [["list-panes", "-t", pane.id, "-F", active_id]])
    String.trim(output)
  end

  defp assert_attach_refused(command) do
    assert {output, 1} = System.cmd("/bin/sh", ["-c", "exec " <> command], stderr_to_stdout: true)
    assert output =~ "tmex-pane-attach-refused"
  end

  defp wait_clients(pane, n, tries \\ 100) do
    case Tmex.clients(pane) do
      {:ok, l} = ok when length(l) == n -> ok
      _ when tries > 0 -> Process.sleep(20) && wait_clients(pane, n, tries - 1)
      other -> other
    end
  end

  defp attach_control(pane, flags) do
    argv =
      [pane.tmux, "-u", "-S", pane.socket, "-f", "/dev/null", "-N", "-C", "attach"] ++
        flags ++ ["-t", "=" <> pane.session]

    {:ok, d} = Forcola.Duplex.open(argv, env_mode: :replace, env: Tmex.Env.minimal())
    d
  end
end
