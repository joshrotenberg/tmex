defmodule Tmex.Lock do
  @moduledoc """
  A per-pane send lock, held by one caller across check, paste, pause and
  Enter, so two senders cannot interleave input in one pane.

  The in-process layer is a lock table in this BEAM: waiters queue in order,
  and a lock is released when its holder exits. With `os: true` the holder
  also takes a `Forcola.Lock` (an `fcntl` lock) on a file in the server's
  private directory, which other OS processes using tmex see too.

      Tmex.Lock.with_lock(pane, fn ->
        :ok = Tmex.Guard.no_writable_client(pane)
        :ok = Tmex.paste(pane, prompt)
        :ok = Tmex.keys(pane, [:enter])
      end)
  """

  use GenServer

  alias Tmex.Pane

  @enforce_keys [:key, :ref, :os]
  defstruct @enforce_keys

  @type t :: %__MODULE__{key: term(), ref: reference(), os: Forcola.Lock.t() | nil}

  @default_timeout_ms 5_000

  @doc false
  def start_link(_), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Take the lock for `pane`, waiting up to `:timeout_ms` (default
  #{@default_timeout_ms}). Options: `:os` (also take the cross-process lock).
  """
  @spec acquire(Pane.t(), keyword()) :: {:ok, t()} | {:error, :timeout | term()}
  def acquire(%Pane{} = pane, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    deadline = System.monotonic_time(:millisecond) + timeout
    key = {pane.socket, pane.id}

    case GenServer.call(__MODULE__, {:acquire, key, self(), timeout}, :infinity) do
      {:ok, ref} ->
        if Keyword.get(opts, :os, false),
          do: take_os_lock(pane, key, ref, deadline),
          else: {:ok, %__MODULE__{key: key, ref: ref, os: nil}}

      {:error, _} = e ->
        e
    end
  end

  defp take_os_lock(pane, key, ref, deadline) do
    case os_lock(pane, deadline) do
      {:ok, os} ->
        {:ok, %__MODULE__{key: key, ref: ref, os: os}}

      e ->
        GenServer.call(__MODULE__, {:release, key, ref})
        e
    end
  end

  @doc "Release a lock taken by `acquire/2`."
  @spec release(t()) :: :ok
  def release(%__MODULE__{} = lock) do
    if lock.os, do: Forcola.Lock.release(lock.os)
    GenServer.call(__MODULE__, {:release, lock.key, lock.ref})
  end

  @doc "Run `fun` while holding the lock for `pane`."
  @spec with_lock(Pane.t(), (-> result), keyword()) :: result | {:error, :timeout | term()}
        when result: term()
  def with_lock(%Pane{} = pane, fun, opts \\ []) do
    case acquire(pane, opts) do
      {:ok, lock} ->
        try do
          fun.()
        after
          release(lock)
        end

      e ->
        e
    end
  end

  defp os_lock(pane, deadline) do
    name = "lock-" <> String.trim_leading(pane.id, "%")
    path = Path.join(Path.dirname(pane.socket), name)
    os_lock_loop(path, deadline)
  end

  defp os_lock_loop(path, deadline) do
    case Forcola.Lock.acquire(path) do
      {:ok, lock} ->
        {:ok, lock}

      {:error, {:held, _}} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(10)
          os_lock_loop(path, deadline)
        else
          {:error, :timeout}
        end

      {:error, reason} ->
        {:error, {:os_lock, reason}}
    end
  end

  ## Server: key => %{holder: {pid, ref, mon} | nil, queue: :queue of {from, pid, timer}}

  @impl true
  def init(:ok), do: {:ok, %{}}

  @impl true
  def handle_call({:acquire, key, pid, timeout}, from, locks) do
    case Map.get(locks, key) do
      nil ->
        {ref, entry} = grant(pid)
        {:reply, {:ok, ref}, Map.put(locks, key, %{holder: entry, queue: :queue.new()})}

      %{} = l ->
        wref = make_ref()
        timer = Process.send_after(self(), {:wait_timeout, key, wref}, timeout)
        mon = Process.monitor(pid)
        l = %{l | queue: :queue.in({wref, from, pid, timer, mon}, l.queue)}
        {:noreply, Map.put(locks, key, l)}
    end
  end

  def handle_call({:release, key, ref}, _from, locks) do
    case Map.get(locks, key) do
      %{holder: {_pid, ^ref, mon}} = l ->
        Process.demonitor(mon, [:flush])
        {:reply, :ok, hand_over(locks, key, l)}

      _ ->
        {:reply, :ok, locks}
    end
  end

  @impl true
  def handle_info({:wait_timeout, key, wref}, locks) do
    case Map.get(locks, key) do
      %{queue: q} = l ->
        {gone, keep} = Enum.split_with(:queue.to_list(q), &(elem(&1, 0) == wref))

        Enum.each(gone, fn {_, from, _, _, mon} ->
          Process.demonitor(mon, [:flush])
          GenServer.reply(from, {:error, :timeout})
        end)

        {:noreply, Map.put(locks, key, %{l | queue: :queue.from_list(keep)})}

      nil ->
        {:noreply, locks}
    end
  end

  def handle_info({:DOWN, mon, :process, _pid, _}, locks) do
    locks =
      Enum.reduce(locks, locks, fn {key, l}, acc ->
        down_lock(acc, key, l, mon)
      end)

    {:noreply, locks}
  end

  def handle_info(_, locks), do: {:noreply, locks}

  defp down_lock(acc, key, l, mon) do
    if match?({_, _, ^mon}, l.holder) do
      hand_over(acc, key, l)
    else
      q = :queue.filter(fn {_, _, _, timer, m} -> m != mon or cancel(timer) end, l.queue)
      Map.put(acc, key, %{l | queue: q})
    end
  end

  defp cancel(timer) do
    Process.cancel_timer(timer)
    false
  end

  defp grant(pid) do
    ref = make_ref()
    {ref, {pid, ref, Process.monitor(pid)}}
  end

  defp hand_over(locks, key, l) do
    case :queue.out(l.queue) do
      {{:value, {_wref, from, pid, timer, mon}}, rest} ->
        Process.cancel_timer(timer)
        Process.demonitor(mon, [:flush])

        if Process.alive?(pid) do
          {ref, entry} = grant(pid)
          GenServer.reply(from, {:ok, ref})
          Map.put(locks, key, %{holder: entry, queue: rest})
        else
          hand_over(locks, key, %{l | queue: rest})
        end

      {:empty, _} ->
        Map.delete(locks, key)
    end
  end
end
