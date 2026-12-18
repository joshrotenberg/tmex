defmodule Tmex.Case do
  @moduledoc false
  use ExUnit.CaseTemplate

  using do
    quote do
      import Tmex.Case
      @moduletag :tmux
    end
  end

  setup do
    {:ok, server} = start_supervised({Tmex.Server, mode: :owned, size: {80, 24}})

    tmp =
      Path.join(System.tmp_dir!(), "tmex-test-" <> Base.encode16(:crypto.strong_rand_bytes(4)))

    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf(tmp) end)
    %{server: server, tmp: tmp}
  end

  def fixture(name), do: Path.expand("fixtures/#{name}", __DIR__)

  @doc "Spawn the raw echo fixture and wait for READY."
  def spawn_echo(server, tmp, extra \\ []) do
    out = Path.join(tmp, "bytes-#{System.unique_integer([:positive])}")
    {:ok, pane} = Tmex.spawn(server, ["python3", fixture("rawecho.py"), out] ++ extra, cwd: tmp)
    {:ok, _} = Tmex.Wait.until(pane, &screen_has?(&1, "READY"), timeout_ms: 5_000)
    {pane, out}
  end

  def screen_has?(screen, text), do: Enum.any?(screen.rows, &String.contains?(&1, text))

  @doc "Wait until the file holds exactly `expected`, or return what it has."
  def await_bytes(path, expected, timeout \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    await_bytes_loop(path, expected, deadline)
  end

  defp await_bytes_loop(path, expected, deadline) do
    got =
      File.read(path)
      |> then(fn
        {:ok, b} -> b
        _ -> ""
      end)

    cond do
      got == expected -> got
      byte_size(got) > byte_size(expected) -> got
      System.monotonic_time(:millisecond) > deadline -> got
      true -> Process.sleep(20) && await_bytes_loop(path, expected, deadline)
    end
  end
end
