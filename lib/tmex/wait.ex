defmodule Tmex.Wait do
  @moduledoc """
  Wait for a screen predicate or for a pane's program to exit, with a
  deadline.

  `until/3` samples the screen. By default it captures on a fixed interval.
  With a `Tmex.Control` client attached to the pane's session it captures
  again when the pane writes output instead, so it reacts sooner and
  captures less often. `dead/2` waits for the program to exit on a tmux
  `wait-for` channel signalled by a `pane-died` hook, without sampling.
  """

  alias Tmex.{Control, Guard, Pane, PaneState, Screen, Transport.Cmd}

  @doc """
  Capture the pane until `pred.(screen)` is truthy or `:timeout_ms`
  (default 5000) passes.

  Without `:control`, captures every `:interval_ms` (default 50).

  With `control: control`, a `Tmex.Control` client attached to the pane's
  session (`Tmex.Control.start_link(pane: pane)`), captures once, then again
  after each burst of output from the pane, `:debounce_ms` (default 10)
  after the last output. It also captures every `:fallback_ms` (default
  1000) for changes that write no output. Captures go over the control
  client. If the client exits, waiting falls back to the interval.

  Returns `{:ok, screen}`, `{:error, :timeout, last_screen}` (`nil` if no
  capture succeeded), or the capture error. Options for `Tmex.capture/2`
  (`:escapes`) pass through.
  """
  @spec until(Pane.t(), (Screen.t() -> as_boolean(term())), keyword()) ::
          {:ok, Screen.t()} | {:error, :timeout, Screen.t() | nil} | {:error, atom(), term()}
  def until(%Pane{} = pane, pred, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, 5_000)
    deadline = System.monotonic_time(:millisecond) + timeout
    copts = Keyword.take(opts, [:escapes])

    case Keyword.get(opts, :control) do
      nil -> poll(pane, pred, Keyword.get(opts, :interval_ms, 50), deadline, copts)
      control -> evented(pane, pred, control, opts, deadline, copts)
    end
  end

  defp poll(pane, pred, interval, deadline, copts) do
    sample(pane, pred, deadline, copts, fn ->
      Process.sleep(min(interval, left(deadline)))
      poll(pane, pred, interval, deadline, copts)
    end)
  end

  defp evented(pane, pred, control, opts, deadline, copts) do
    tag = make_ref()
    :ok = Control.subscribe(control, self(), tag)

    w = %{
      pane: pane,
      pred: pred,
      tag: tag,
      deadline: deadline,
      copts: [control: control] ++ copts,
      plain: copts,
      interval: Keyword.get(opts, :interval_ms, 50),
      debounce: Keyword.get(opts, :debounce_ms, 10),
      fallback: Keyword.get(opts, :fallback_ms, 1_000)
    }

    try do
      evented_loop(w)
    after
      unsubscribe(control, tag)
    end
  end

  defp evented_loop(w) do
    sample(w.pane, w.pred, w.deadline, w.copts, fn -> await_output(w) end)
  end

  defp await_output(%{tag: tag, pane: %{id: id}} = w) do
    receive do
      {^tag, _, {:output, ^id, _}} ->
        debounce(w)
        evented_loop(w)

      {^tag, _, {:exit, _}} ->
        poll(w.pane, w.pred, w.interval, w.deadline, w.plain)
    after
      min(w.fallback, left(w.deadline)) -> evented_loop(w)
    end
  end

  # Swallow further output until the pane has been quiet for the debounce
  # time or the deadline is near.
  defp debounce(%{tag: tag, pane: %{id: id}} = w) do
    receive do
      {^tag, _, {:output, ^id, _}} -> debounce(w)
    after
      min(w.debounce, left(w.deadline)) -> :ok
    end
  end

  defp sample(pane, pred, deadline, copts, next) do
    case Tmex.capture(pane, copts) do
      {:ok, screen} ->
        cond do
          pred.(screen) -> {:ok, screen}
          left(deadline) == 0 -> {:error, :timeout, screen}
          true -> next.()
        end

      {:error, _, _} = e ->
        e
    end
  end

  defp unsubscribe(control, tag) do
    Control.unsubscribe(control, self(), tag)
  catch
    :exit, _ -> :ok
  after
    flush(tag)
  end

  defp flush(tag) do
    receive do
      {^tag, _, _} -> flush(tag)
    after
      0 -> :ok
    end
  end

  @doc """
  Wait until the pane's program has exited and return its state.

  Sets a `pane-died` hook on the pane that signals a tmux `wait-for`
  channel, checks the state once (the program may already have exited),
  then blocks in `wait-for` until the hook fires or `:timeout_ms` (default
  5000) passes. A signal sent before the wait starts is kept by tmux, so
  an exit between the check and the wait is not missed.

  Returns `{:ok, %Tmex.PaneState{dead?: true}}`, `{:error, :timeout}`, or
  `{:error, kind, reason}` when the pane cannot be read (for example
  `:not_found` once it is gone, or `:pid_changed` after a respawn).
  """
  @spec dead(Pane.t(), keyword()) ::
          {:ok, PaneState.t()} | {:error, :timeout} | {:error, atom(), term()}
  def dead(%Pane{} = pane, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, 5_000)
    deadline = System.monotonic_time(:millisecond) + timeout
    chan = channel(pane)
    hook = "set-hook -p -t #{pane.id} pane-died[9] " <> Guard.quote_format("wait-for -S " <> chan)

    with {:ok, _} <- Guard.run(pane, hook, :read, timeout_ms: timeout),
         {:ok, %PaneState{dead?: false}} <- Tmex.state(pane, timeout_ms: timeout) do
      case Cmd.run(pane, [["wait-for", chan]], timeout_ms: max(left(deadline), 1)) do
        {:ok, _} -> Tmex.state(pane, timeout_ms: timeout)
        {:error, :timeout} -> {:error, :timeout}
        {:error, reason} -> {:error, :failed, reason}
      end
    end
  end

  defp channel(%Pane{id: "%" <> n, pid: pid}), do: "tmex-dead-#{n}-#{pid}"

  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
end
