defmodule Tmex.ScrollbackTest do
  use Tmex.Case, async: true

  alias Tmex.{Control, Screen, Server, Transport.Cmd, Wait}

  test "bounds scrollback to rows above the visible screen, preserving blank rows", %{server: s} do
    visible = ~w(screen1 screen2 screen3 screen4)
    rows = ~w(old1 old2 old3 old4) ++ ["", "\e[31mred\e[0m", "above", ""] ++ visible
    pane = spawn_rows(s, rows)
    assert {:ok, %Screen{rows: ^visible}} = Wait.until(pane, &screen_has?(&1, "screen4"))

    assert {:ok, ["", "red", "above", ""]} = Tmex.scrollback(pane, 4)
    assert {:ok, ["", red, _, _]} = Tmex.scrollback(pane, 4, escapes: true)
    assert red =~ "\e["
    assert red =~ "red"

    control = start_supervised!({Control, pane: pane, notify: nil})
    assert {:ok, ["", "red", "above", ""]} = Tmex.scrollback(pane, 4, control: control)
    assert {:ok, %Screen{rows: ^visible}} = Tmex.capture(pane)
  end

  test "returns only the history retained by tmux", %{server: s} do
    assert {:ok, _} = Cmd.run(Server.info(s), [~w(set-option -g history-limit 3)])
    pane = spawn_rows(s, Enum.map(1..12, &Integer.to_string/1))
    assert {:ok, _} = Wait.until(pane, &screen_has?(&1, "12"))

    assert {:ok, ["6", "7", "8"]} = Tmex.scrollback(pane, 100)
    assert {:ok, ["6", "7", "8"]} = Tmex.scrollback(pane, 2_147_483_647)
  end

  test "returns empty history while the alternate screen is active", %{server: s} do
    command = ~S(printf '\033[?1049h\033[Halt'; read -r _; printf '\033[?1049l'; sleep 30)
    pane = spawn_rows(s, ~w(earlier screen1 screen2 screen3 screen4), command)
    assert {:ok, _} = Wait.until(pane, &screen_has?(&1, "alt"))
    assert {:ok, []} = Tmex.scrollback(pane, 4)

    assert :ok = Tmex.keys(pane, [:enter])
    assert {:ok, _} = Wait.until(pane, &screen_has?(&1, "screen4"))
    assert {:ok, ["earlier"]} = Tmex.scrollback(pane, 4)
  end

  test "handles empty history and refuses invalid bounds and stale handles", %{server: s} do
    pane = spawn_rows(s, ["visible"])
    assert {:ok, _} = Wait.until(pane, &screen_has?(&1, "visible"))
    assert {:ok, []} = Tmex.scrollback(pane, 5)

    for lines <- [0, -1, :all, 1.0, 2_147_483_648] do
      assert {:error, :not_sent, {:invalid, {:lines, ^lines}}} = Tmex.scrollback(pane, lines)
    end

    stale = %{pane | pid: pane.pid + 1}
    assert {:error, :not_sent, :pid_changed} = Tmex.scrollback(stale, 5)
  end

  defp spawn_rows(server, rows, command \\ "sleep 30") do
    script = ~S(printf '%s' "$1"; ) <> command
    argv = ["sh", "-c", script, "scrollback", Enum.join(rows, "\n")]
    {:ok, pane} = Tmex.spawn(server, argv, size: {40, 4})
    pane
  end
end
