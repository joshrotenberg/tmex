defmodule Tmex.LockTest do
  use Tmex.Case, async: true

  alias Tmex.Lock

  setup %{server: s} do
    {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])
    %{pane: pane}
  end

  test "exclusive per pane, free across panes", %{pane: pane, server: s} do
    {:ok, other} = Tmex.spawn(s, ["sleep", "30"])
    {:ok, l1} = Lock.acquire(pane)

    assert {:error, :timeout} =
             Task.await(Task.async(fn -> Lock.acquire(pane, timeout_ms: 50) end))

    assert {:ok, l2} = Lock.acquire(other, timeout_ms: 50)
    :ok = Lock.release(l2)
    :ok = Lock.release(l1)
    assert {:ok, l3} = Task.await(Task.async(fn -> Lock.acquire(pane, timeout_ms: 50) end))
    _ = l3
  end

  test "waiters are served in order", %{pane: pane} do
    {:ok, l} = Lock.acquire(pane)
    test = self()

    for i <- 1..3 do
      spawn_link(fn ->
        Lock.with_lock(pane, fn -> send(test, {:got, i}) end, timeout_ms: 2_000)
      end)

      Process.sleep(20)
    end

    :ok = Lock.release(l)
    assert_receive {:got, 1}, 1_000
    assert_receive {:got, 2}, 1_000
    assert_receive {:got, 3}, 1_000
  end

  test "released when the holder exits", %{pane: pane} do
    holder =
      spawn(fn ->
        {:ok, _} = Lock.acquire(pane)
        Process.sleep(:infinity)
      end)

    Process.sleep(50)
    assert {:error, :timeout} = Lock.acquire(pane, timeout_ms: 50)
    Process.exit(holder, :kill)
    assert {:ok, _} = Lock.acquire(pane, timeout_ms: 500)
  end

  test "os layer conflicts with another fcntl holder", %{pane: pane} do
    path = Path.join(Path.dirname(pane.socket), "lock-" <> String.trim_leading(pane.id, "%"))
    {:ok, foreign} = Forcola.Lock.acquire(path)
    assert {:error, :timeout} = Lock.acquire(pane, os: true, timeout_ms: 100)
    # The in-process lock was given back after the os layer failed.
    assert {:ok, l} = Lock.acquire(pane, timeout_ms: 50)
    :ok = Lock.release(l)
    :ok = Forcola.Lock.release(foreign)
    assert {:ok, l} = Lock.acquire(pane, os: true, timeout_ms: 500)
    :ok = Lock.release(l)
  end

  test "with_lock around check, paste and enter", %{server: s, tmp: tmp} do
    {pane, out} = spawn_echo(s, tmp, ["--bracketed"])

    result =
      Lock.with_lock(pane, fn ->
        with :ok <- Tmex.Guard.no_writable_client(pane),
             :ok <- Tmex.paste(pane, "hi") do
          Tmex.keys(pane, [:enter])
        end
      end)

    assert result == :ok
    assert await_bytes(out, "\e[200~hi\e[201~\r") == "\e[200~hi\e[201~\r"
  end
end
