defmodule Tmex.Wait do
  @moduledoc "Wait for a screen predicate by sampling, with a deadline."

  alias Tmex.{Pane, Screen}

  @doc """
  Capture the pane every `:interval_ms` (default 50) until `pred.(screen)`
  is truthy or `:timeout_ms` (default 5000) passes.

  Returns `{:ok, screen}`, `{:error, :timeout, last_screen}` (`nil` if no
  capture succeeded), or the capture error.
  """
  @spec until(Pane.t(), (Screen.t() -> as_boolean(term())), keyword()) ::
          {:ok, Screen.t()} | {:error, :timeout, Screen.t() | nil} | {:error, atom(), term()}
  def until(%Pane{} = pane, pred, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, 5_000)
    interval = Keyword.get(opts, :interval_ms, 50)
    deadline = System.monotonic_time(:millisecond) + timeout
    loop(pane, pred, interval, deadline, Keyword.take(opts, [:escapes]), nil)
  end

  defp loop(pane, pred, interval, deadline, copts, last) do
    case Tmex.capture(pane, copts) do
      {:ok, screen} ->
        cond do
          pred.(screen) -> {:ok, screen}
          past?(deadline) -> {:error, :timeout, screen}
          true -> sleep_loop(pane, pred, interval, deadline, copts, screen)
        end

      {:error, _, _} = e ->
        _ = last
        e
    end
  end

  defp sleep_loop(pane, pred, interval, deadline, copts, screen) do
    Process.sleep(interval)
    loop(pane, pred, interval, deadline, copts, screen)
  end

  defp past?(deadline), do: System.monotonic_time(:millisecond) >= deadline
end
