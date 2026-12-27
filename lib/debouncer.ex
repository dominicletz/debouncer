defmodule Debouncer do
  use Application
  use GenServer

  @moduledoc """
  Debouncer executes a function call debounced. Debouncing is done one a per key basis:

  ```
  Debouncer.apply(Key, fn() -> IO.puts("Hello World, debounced") end)
  ```

  The third optional parameter is the timeout period in milliseconds

  ```
  Debouncer.apply(Key, fn() -> IO.puts("Hello World, once per minute max") end, 60_000)
  ```

  The variants supported are:

  * `apply/3`      => Events are executed after the timeout
  * `immediate/3`  => Events are executed immediately, and further events are delayed for the timeout
  * `immediate2/3` => Events are executed immediately, and further events are IGNORED for the timeout
  * `delay/3`      => Each event delays the execution of the next event

  ```
  EVENT        X1---X2------X3-------X4----------
  TIMEOUT      ----------|----------|----------|-
  ===============================================
  apply()      ----------X2---------X3---------X4
  immediate()  X1--------X2---------X3---------X4
  immediate2() X1-----------X3-------------------
  delay()      --------------------------------X4
  ```

  ## Execution Model

  * **Unlinked worker processes:** Each callback runs in its own unlinked
    process, so `self()` inside a callback refers to the worker pid rather than
    the caller. Capture `pid = self()` outside the closure if you need to send a
    message back to the caller. Exceptions inside a callback do not crash
    `Debouncer`.
  * **Per-key serialization:** At most one worker runs at a time per key.
    Distinct keys run concurrently without bounding cross-key concurrency.
  * **Synchronization helpers:** `sync/0`, `await/2`, and `cancel_all/0` are
    available for coordinating shutdown and writing deterministic tests without
    polling.
  """

  defstruct events: %{}, workers: %{}, worker_monitors: %{}

  @doc """
  Executes the function immediately but blocks any further call
  under the same key for the given timeout.
  """
  def immediate(key, fun \\ nil, timeout \\ 5000) when is_integer(timeout) and timeout >= 0 do
    {fun, timeout} = ensure_function(key, fun, timeout)
    GenServer.cast(__MODULE__, {:immediate, key, fun, timeout})
  end

  @doc """
  Executes the function immediately but ignores further calls
  under the same key for the given timeout.
  """
  def immediate2(key, fun \\ nil, timeout \\ 5000) when is_integer(timeout) and timeout >= 0 do
    {fun, timeout} = ensure_function(key, fun, timeout)
    GenServer.cast(__MODULE__, {:immediate2, key, fun, timeout})
  end

  @doc """
  Executes the function after the specified timeout t0 + timeout,
  when delay is called multipe times the timeout is reset based on the
  most recent call (t1 + timeout, t2 + timeout) etc... the fun is also updated
  """
  def delay(key, fun \\ nil, timeout \\ 5000) when is_integer(timeout) and timeout >= 0 do
    {fun, timeout} = ensure_function(key, fun, timeout)
    GenServer.cast(__MODULE__, {:delay, key, fun, timeout})
  end

  @doc """
  Executes the function after the specified timeout t0 + timeout,
  when apply is called multiple times it does not affect the point
  in time when the next call is happening (t0 + timeout) but updates the fun
  """
  def apply(key, fun \\ nil, timeout \\ 5000) when is_integer(timeout) and timeout >= 0 do
    {fun, timeout} = ensure_function(key, fun, timeout)
    GenServer.cast(__MODULE__, {:apply, key, fun, timeout})
  end

  defp new_event(deb = %Debouncer{events: events}, key, fun, timeout, stall) do
    calltime = time() + timeout

    old_calltime =
      case Map.get(events, key) do
        {ts, _, _} -> ts
        nil -> nil
      end

    events = Map.put(events, key, {calltime, fun, stall})
    deb = %Debouncer{deb | events: events}

    case old_calltime do
      nil ->
        Debouncer.Timer.schedule(calltime, key)

      ^calltime ->
        :ok

      old_ts ->
        Debouncer.Timer.reschedule(key, old_ts, calltime)
    end

    deb
  end

  @doc """
  Deletes the latest event if it hasn't triggered yet and clears any queued
  repeat execution for `key`.
  """
  def cancel(key) do
    GenServer.cast(__MODULE__, {:cancel, key})
  end

  @doc """
  Cancels all scheduled events and clears any queued repeat executions.
  Active workers that are already running are allowed to finish.
  """
  def cancel_all do
    GenServer.cast(__MODULE__, :cancel_all)
  end

  @doc """
  Waits until all prior calls from the calling process have been processed
  by the debouncer and its scheduler. Useful in tests to avoid polling.
  """
  def sync do
    GenServer.call(__MODULE__, :sync)
    Debouncer.Timer.sync()
  end

  @doc """
  Waits for the currently active worker for `key` to finish.

  Returns `:ok` immediately if no worker is active, or `{:error, :timeout}` if
  the worker does not finish within `timeout` milliseconds.
  """
  def await(key, timeout \\ 5_000)
      when (is_integer(timeout) and timeout >= 0) or timeout == :infinity do
    case worker(key) do
      nil ->
        :ok

      pid ->
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, ^pid, _reason} ->
            :ok
        after
          timeout ->
            Process.demonitor(ref, [:flush])
            {:error, :timeout}
        end
    end
  end

  @doc """
  Returns the pid of an active job worker or nil if no such job is scheduled.
  Per key the debouncer never starts more than one process at the same time.
  """
  def worker(key) do
    GenServer.call(__MODULE__, {:worker, key})
  end

  @doc """
  Returns a map of all active job workers. This is useful for debugging of
  active workers and profiling.
  """
  def workers do
    GenServer.call(__MODULE__, :workers)
  end

  @doc """
  Returns a list of all currently scheduled event keys. This is useful for
  debugging of active events and profiling.
  """
  def events do
    Debouncer.Timer.scheduled_keys()
  end

  ######################## CALLBACKS       ####################
  @doc false
  def start(_type, _args) do
    children = [
      {Debouncer.Timer, [debouncer: Debouncer]},
      %{
        id: Debouncer,
        start: {Debouncer, :start_link, []}
      }
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Debouncer.Supervisor)
  end

  @doc false
  def start_link do
    GenServer.start_link(__MODULE__, [], name: __MODULE__, hibernate_after: 5_000)
  end

  @doc false
  def init(_arg) do
    Debouncer.Timer.clear()
    {:ok, %Debouncer{}}
  end

  ######################## INTERNAL METHOD ####################
  def handle_cast({:immediate, key, fun, timeout}, deb = %Debouncer{events: events}) do
    case Map.get(events, key) do
      nil ->
        {:noreply, new_event(deb, key, nil, timeout, timeout) |> execute(key, fun)}

      {_calltime, ^fun, ^timeout} ->
        {:noreply, deb}

      {calltime, _fun, _timeout} ->
        {:noreply, %Debouncer{deb | events: Map.put(events, key, {calltime, fun, timeout})}}
    end
  end

  def handle_cast({:immediate2, key, fun, timeout}, deb = %Debouncer{events: events}) do
    case Map.get(events, key) do
      nil ->
        {:noreply, new_event(deb, key, nil, timeout, timeout) |> execute(key, fun)}

      {_calltime, nil, ^timeout} ->
        {:noreply, deb}

      {calltime, _fun, _timeout} ->
        {:noreply, %Debouncer{deb | events: Map.put(events, key, {calltime, nil, timeout})}}
    end
  end

  def handle_cast({:delay, key, fun, timeout}, deb) do
    {:noreply, new_event(deb, key, fun, timeout, nil)}
  end

  def handle_cast({:apply, key, fun, timeout}, deb = %Debouncer{events: events}) do
    case Map.get(events, key) do
      nil ->
        {:noreply, new_event(deb, key, fun, timeout, timeout)}

      {_calltime, ^fun, ^timeout} ->
        {:noreply, deb}

      {calltime, _fun, _timeout} ->
        {:noreply, %Debouncer{deb | events: Map.put(events, key, {calltime, fun, timeout})}}
    end
  end

  def handle_cast({:cancel, key}, deb = %Debouncer{events: events, workers: workers}) do
    events =
      case Map.get(events, key) do
        nil ->
          events

        {_calltime, _fun, _timeout} ->
          Debouncer.Timer.cancel(key)
          Map.delete(events, key)
      end

    workers =
      case Map.get(workers, key) do
        {pid, _fun, true} -> Map.put(workers, key, {pid, nil, false})
        _ -> workers
      end

    {:noreply, %Debouncer{deb | events: events, workers: workers}}
  end

  def handle_cast(:cancel_all, deb = %Debouncer{workers: workers}) do
    Debouncer.Timer.clear()

    workers =
      Map.new(workers, fn
        {key, {pid, _fun, true}} -> {key, {pid, nil, false}}
        entry -> entry
      end)

    {:noreply, %Debouncer{deb | events: %{}, workers: workers}}
  end

  def handle_cast({:due, ts, keys}, deb) do
    {:noreply, reduce_events(keys, deb, ts)}
  end

  def handle_cast(fun, state) when is_function(fun, 1) do
    {:noreply, fun.(state)}
  end

  def handle_call(:sync, _from, state) do
    {:reply, :ok, state}
  end

  def handle_call(:pending_schedules, _from, state = %Debouncer{events: events}) do
    schedules = for {key, {calltime, _fun, _stall}} <- events, do: {key, calltime}
    {:reply, schedules, state}
  end

  def handle_call(:workers, _from, state = %Debouncer{workers: workers}) do
    active = Map.new(workers, fn {key, {pid, _fun, _repeat?}} -> {key, pid} end)
    {:reply, active, state}
  end

  def handle_call({:worker, key}, _from, state = %Debouncer{workers: workers}) do
    case Map.get(workers, key) do
      nil ->
        {:reply, nil, state}

      {pid, _fun, _repeat?} ->
        {:reply, pid, state}
    end
  end

  def handle_info(
        {:DOWN, ref, :process, end_pid, _reason},
        deb = %Debouncer{workers: workers, worker_monitors: worker_monitors}
      ) do
    with {:ok, key} <- Map.fetch(worker_monitors, ref),
         worker_monitors = Map.delete(worker_monitors, ref),
         deb = %Debouncer{deb | worker_monitors: worker_monitors},
         {{^end_pid, fun, repeat?}, workers} <- Map.pop(workers, key) do
      {:noreply, maybe_repeat(%Debouncer{deb | workers: workers}, key, fun, repeat?)}
    else
      :error -> {:noreply, deb}
      _ -> {:noreply, %Debouncer{deb | worker_monitors: Map.delete(worker_monitors, ref)}}
    end
  end

  defp maybe_repeat(deb, key, fun, true), do: execute(deb, key, fun)
  defp maybe_repeat(deb, _key, _fun, false), do: deb

  defp reduce_events(events, deb, ts) do
    Enum.reduce(events, deb, fn key, deb = %Debouncer{events: events} ->
      case Map.get(events, key) do
        # Handling apply(), immediate(), immediate2()
        {^ts, nil, _timeout} ->
          events = Map.delete(events, key)
          %Debouncer{deb | events: events}

        # Executing and putting marker for next event
        {^ts, fun, timeout} when is_integer(timeout) ->
          calltime = ts + timeout
          Debouncer.Timer.schedule(calltime, key)
          events = Map.put(events, key, {calltime, nil, timeout})

          %Debouncer{deb | events: events}
          |> execute(key, fun)

        # delay() goes here
        {^ts, fun, nil} ->
          events = Map.delete(events, key)

          %Debouncer{deb | events: events}
          |> execute(key, fun)

        _ ->
          deb
      end
    end)
  end

  defp execute(deb, _key, nil) do
    deb
  end

  defp execute(deb = %Debouncer{workers: workers, worker_monitors: worker_monitors}, key, fun) do
    case Map.get(workers, key) do
      nil ->
        pid = spawn_worker(fun)
        ref = Process.monitor(pid)
        worker_monitors = Map.put(worker_monitors, ref, key)
        worker = {pid, fun, false}
        %Debouncer{deb | workers: Map.put(workers, key, worker), worker_monitors: worker_monitors}

      {pid, _fun, _repeat?} ->
        # Execute this after the current job finishes
        worker = {pid, fun, true}
        %Debouncer{deb | workers: Map.put(workers, key, worker), worker_monitors: worker_monitors}
    end
  end

  defp spawn_worker(fun) when is_function(fun, 0) do
    spawn(__MODULE__, :work, [fun])
  end

  defp spawn_worker({m, f, a}) when is_atom(m) and is_atom(f) and is_list(a) do
    spawn(m, f, a)
  end

  @doc false
  def work(fun) do
    fun.()
  end

  defp time do
    System.monotonic_time(:millisecond)
  end

  defp ensure_function(_key, fun, timeout)
       when is_function(fun, 0) and is_integer(timeout) and timeout >= 0 do
    {fun, timeout}
  end

  defp ensure_function(_key, {m, f, a}, timeout)
       when is_atom(m) and is_atom(f) and is_list(a) and is_integer(timeout) and timeout >= 0 do
    {{m, f, a}, timeout}
  end

  defp ensure_function(key, nil, timeout)
       when is_function(key, 0) and is_integer(timeout) and timeout >= 0 do
    check_function(key)
    {key, timeout}
  end

  defp ensure_function(key, timeout, _timeout)
       when is_function(key, 0) and is_integer(timeout) and timeout >= 0 do
    check_function(key)
    {key, timeout}
  end

  defp ensure_function({m, f, a}, nil, timeout)
       when is_atom(m) and is_atom(f) and is_list(a) and is_integer(timeout) and timeout >= 0 do
    {{m, f, a}, timeout}
  end

  defp ensure_function({m, f, a}, timeout, _timeout)
       when is_atom(m) and is_atom(f) and is_list(a) and is_integer(timeout) and timeout >= 0 do
    {{m, f, a}, timeout}
  end

  defp check_function(key) do
    info = :erlang.fun_info(key)

    if info[:type] == :local and String.contains?("#{info[:name]}", "-fun-") do
      raise "In-place function definitions can not be used in the shorthand, as those create a different key on every call. So the debounce counting won't work."
    end
  end
end
