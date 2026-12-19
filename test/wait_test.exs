defmodule Tmex.WaitTest do
  use Tmex.Case, async: true

  alias Tmex.{Control, PaneState, Wait}

  describe "until/3 with a control client" do
    test "wakes on pane output, not on the fallback timer", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sh", "-c", "read x; echo hello-$x; sleep 30"])
      {:ok, c} = Control.start_link(pane: pane)

      spawn_link(fn ->
        Process.sleep(200)
        :ok = Tmex.paste(pane, "go", bracketed: false)
        :ok = Tmex.keys(pane, [:enter])
      end)

      t0 = System.monotonic_time(:millisecond)

      assert {:ok, screen} =
               Wait.until(pane, &screen_has?(&1, "hello-go"),
                 control: c,
                 fallback_ms: 10_000,
                 timeout_ms: 5_000
               )

      assert screen_has?(screen, "hello-go")
      assert System.monotonic_time(:millisecond) - t0 < 3_000
    end

    test "times out with the last screen", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sh", "-c", "echo idle; sleep 30"])
      {:ok, c} = Control.start_link(pane: pane)

      assert {:error, :timeout, %Tmex.Screen{}} =
               Wait.until(pane, &screen_has?(&1, "never"), control: c, timeout_ms: 300)
    end

    test "leaves the caller's own subscription and mailbox alone", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sh", "-c", "read x; echo one; read y; echo two; sleep 30"])
      {:ok, c} = Control.start_link(pane: pane)

      :ok = Tmex.paste(pane, "a", bracketed: false)
      :ok = Tmex.keys(pane, [:enter])
      {:ok, _} = Wait.until(pane, &screen_has?(&1, "one"), control: c)

      # Still subscribed under the default tag after the wait.
      :ok = Tmex.paste(pane, "b", bracketed: false)
      :ok = Tmex.keys(pane, [:enter])
      assert_receive {:tmex_control, ^c, {:output, _, _}}, 3_000

      {:messages, msgs} = Process.info(self(), :messages)
      refute Enum.any?(msgs, &match?({ref, ^c, _} when is_reference(ref), &1))
    end
  end

  describe "dead/2" do
    test "returns when the program exits, with its status", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sh", "-c", "sleep 0.5; exit 3"])
      t0 = System.monotonic_time(:millisecond)
      assert {:ok, %PaneState{dead?: true, status: 3}} = Wait.dead(pane, timeout_ms: 5_000)
      assert System.monotonic_time(:millisecond) - t0 < 3_000
    end

    test "returns at once for a program that already exited", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sh", "-c", "exit 4"])
      {:ok, _} = Wait.until(pane, & &1.dead?)
      assert {:ok, %PaneState{dead?: true, status: 4}} = Wait.dead(pane, timeout_ms: 1_000)
    end

    test "times out while the program runs", %{server: s} do
      {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])
      assert {:error, :timeout} = Wait.dead(pane, timeout_ms: 300)
    end
  end
end
