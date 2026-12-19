defmodule Tmex.ControlTest do
  use Tmex.Case, async: true

  alias Tmex.Control
  alias Tmex.Transport.Cmd

  describe "build/1" do
    test "quotes every argument and joins commands" do
      assert {:ok, "'display-message' '-p' 'it'\\''s' ; 'list-panes'"} =
               Control.build([["display-message", "-p", "it's"], ["list-panes"]])
    end

    test "refuses LF, CR, NUL and empty input" do
      assert {:error, {:invalid, _}} = Control.build([["display-message", "a\nb"]])
      assert {:error, {:invalid, _}} = Control.build([["display-message", "a\rb"]])
      assert {:error, {:invalid, _}} = Control.build([["display-message", "a\0b"]])
      assert {:error, {:invalid, :no_commands}} = Control.build([])
      assert {:error, {:invalid, _}} = Control.build([[]])
    end
  end

  test "decode_output/1 turns octal escapes back into bytes" do
    assert Control.decode_output("a\\011b\\134c\\015\\012") == "a\tb\\c\r\n"
  end

  describe "commands" do
    test "runs commands on the default control session", %{server: s} do
      {:ok, c} = Control.start_link(server: s)

      assert {:ok, %{status: 0, stdout: "hi\n", stderr: ""}} =
               Control.raw(c, [["display-message", "-p", "hi"]])

      assert {:ok, "a\nb\n"} =
               Control.run(c, [["display-message", "-p", "a"], ["display-message", "-p", "b"]])
    end

    test "arguments round-trip through the tmux parser", %{server: s} do
      {:ok, c} = Control.start_link(server: s)
      value = ~s(it's "q" $HOME ~ \\ {x} ; #semi;)
      assert {:ok, _} = Control.run(c, [["set-option", "-s", "@tmex_rt", value]])
      info = Tmex.Server.info(s)
      assert {:ok, out} = Cmd.run(info, [["show-options", "-sv", "@tmex_rt"]])
      assert String.trim_trailing(out, "\n") == value
    end

    test "errors are stderr with status 1; parse errors too", %{server: s} do
      {:ok, c} = Control.start_link(server: s)

      assert {:ok, %{status: 1, stdout: "ok\n", stderr: err}} =
               Control.raw(c, [["display-message", "-p", "ok"], ["kill-pane", "-t", "%999"]])

      assert err =~ "%999"
      assert {:ok, %{status: 1, stdout: ""}} = Control.raw(c, [["no-such-command"]])
    end

    test "concurrent callers each get their own reply", %{server: s} do
      {:ok, c} = Control.start_link(server: s)

      results =
        1..20
        |> Task.async_stream(
          fn i -> {i, Control.run(c, [["display-message", "-p", "n#{i}"]])} end,
          max_concurrency: 20
        )
        |> Enum.map(fn {:ok, r} -> r end)

      for {i, r} <- results, do: assert(r == {:ok, "n#{i}\n"})
    end

    test "if-shell blocks belong to the request that ran them", %{server: s} do
      {:ok, c} = Control.start_link(server: s)
      cmd = ["if-shell", "-F", "1", "display-message -p ok ; display-message -p in", ""]
      assert {:ok, "ok\nin\n"} = Control.run(c, [cmd])
      assert {:ok, "next\n"} = Control.run(c, [["display-message", "-p", "next"]])
    end
  end

  describe "panes" do
    test "pushes decoded output for the attached pane", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sh", "-c", "read x; printf 'a\\tb\\\\c'; sleep 30"])

      {:ok, c} = Control.start_link(pane: pane)
      :ok = Tmex.paste(pane, "go", bracketed: false)
      :ok = Tmex.keys(pane, [:enter])
      assert collect_output(c, pane.id, "a\tb\\c") =~ "a\tb\\c"
    end

    test "is read-only: never a writable client", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])
      {:ok, _c} = Control.start_link(pane: pane)
      {:ok, clients} = Tmex.clients(pane)
      assert [%{control_mode?: true, readonly?: true}] = clients
      assert :ok = Tmex.Guard.no_writable_client(pane)
    end

    test "guarded pane commands run over the client", %{server: s, tmp: tmp} do
      {pane, out} = spawn_echo(s, tmp, ["--bracketed"])
      {:ok, c} = Control.start_link(pane: pane)
      assert :ok = Tmex.paste(pane, "via control", control: c)
      assert await_bytes(out, "\e[200~via control\e[201~") == "\e[200~via control\e[201~"
      assert {:ok, %Tmex.Screen{}} = Tmex.capture(pane, control: c)

      # A guard that refuses still reports :not_sent.
      stale = %{pane | pid: pane.pid + 100_000}
      assert {:error, :not_sent, :pid_changed} = Tmex.keys(stale, [:enter], control: c)
    end

    test "exits when its session closes", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])
      Process.flag(:trap_exit, true)
      {:ok, c} = Control.start_link(pane: pane)
      :ok = Tmex.kill(pane)
      assert_receive {:tmex_control, ^c, {:exit, _}}, 5_000
      assert_receive {:EXIT, ^c, :normal}, 5_000
      assert {:error, :closed} = Control.raw(c, [["display-message", "-p", "x"]])
    end
  end

  test "stop detaches the client", %{server: s} do
    {:ok, c} = Control.start_link(server: s)
    info = Tmex.Server.info(s)
    {:ok, out} = Cmd.run(info, [["list-clients", "-F", "\#{client_control_mode}"]])
    assert out == "1\n"
    :ok = Control.stop(c)
    Process.sleep(200)
    assert {:ok, ""} = Cmd.run(info, [["list-clients", "-F", "\#{client_control_mode}"]])
  end

  test "a missing session fails to start", %{server: s} do
    Process.flag(:trap_exit, true)
    assert {:error, {:control_start, _}} = Control.start_link(server: s, session: "nope")
  end

  defp collect_output(c, pane_id, want, acc \\ "") do
    if String.contains?(acc, want) do
      acc
    else
      receive do
        {:tmex_control, ^c, {:output, ^pane_id, bytes}} ->
          collect_output(c, pane_id, want, acc <> bytes)
      after
        3_000 -> acc
      end
    end
  end
end
