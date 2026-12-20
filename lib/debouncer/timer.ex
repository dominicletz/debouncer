defmodule Debouncer.Timer do
  @moduledoc false

  @deadlines Debouncer.Timer.Deadlines
  @keys Debouncer.Timer.Keys

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent,
      type: :worker
    }
  end

  @spec start_link(keyword()) :: {:ok, pid()}
  def start_link(opts \\ []) do
    debouncer = Keyword.fetch!(opts, :debouncer)
    name = Keyword.get(opts, :name, __MODULE__)
    deadlines_table = Keyword.get(opts, :deadlines_table, @deadlines)
    keys_table = Keyword.get(opts, :keys_table, @keys)

    {:ok, pid} =
      :proc_lib.start_link(__MODULE__, :init, [
        self(),
        debouncer,
        name,
        deadlines_table,
        keys_table
      ])

    {:ok, pid}
  end

  @doc false
  def init(parent, debouncer, name, deadlines_table, keys_table) do
    init_tables(deadlines_table, keys_table)

    if is_atom(name) and name != nil do
      Process.register(self(), name)
    end

    reconcile(debouncer, deadlines_table, keys_table)
    :proc_lib.init_ack(parent, {:ok, self()})
    loop(debouncer, deadlines_table, keys_table)
  end

  def schedule(calltime, key) do
    safe_send(__MODULE__, {:schedule, calltime, key})
  end

  def cancel(key) do
    safe_send(__MODULE__, {:cancel, key})
  end

  def reschedule(key, old_ts, new_ts) do
    safe_send(__MODULE__, {:reschedule, key, old_ts, new_ts})
  end

  def clear(timer \\ __MODULE__) do
    safe_send(timer, :clear)
  end

  def sync(timer \\ __MODULE__) do
    pid =
      cond do
        is_pid(timer) -> timer
        is_atom(timer) -> Process.whereis(timer)
      end

    case pid do
      nil ->
        :ok

      pid ->
        mref = Process.monitor(pid)
        ref = make_ref()
        send(pid, {:sync, self(), ref})

        receive do
          {:synced, ^ref} ->
            Process.demonitor(mref, [:flush])
            :ok

          {:DOWN, ^mref, :process, ^pid, _reason} ->
            :ok
        end
    end
  end

  def scheduled_keys(deadlines_table \\ @deadlines) do
    :ets.select(deadlines_table, [{{:_, :"$1"}, [], [:"$1"]}])
    |> :lists.append()
  end

  defp safe_send(target, msg) when is_pid(target) do
    send(target, msg)
    :ok
  end

  defp safe_send(target, msg) when is_atom(target) do
    case Process.whereis(target) do
      nil ->
        :ok

      pid ->
        send(pid, msg)
        :ok
    end
  end

  defp init_tables(deadlines_table, keys_table) do
    for {table, type} <- [{deadlines_table, :ordered_set}, {keys_table, :set}] do
      case :ets.whereis(table) do
        :undefined -> :ets.new(table, [type, :named_table, :protected])
        _ -> :ets.delete_all_objects(table)
      end
    end
  end

  defp loop(debouncer, deadlines_table, keys_table) do
    receive do
      {:schedule, calltime, key} ->
        schedule_key(deadlines_table, keys_table, calltime, key)

      {:reschedule, key, old_ts, new_ts} ->
        remove_key(deadlines_table, keys_table, old_ts, key)
        schedule_key(deadlines_table, keys_table, new_ts, key)

      {:cancel, key} ->
        cancel_key(deadlines_table, keys_table, key)

      :clear ->
        :ets.delete_all_objects(deadlines_table)
        :ets.delete_all_objects(keys_table)

      {:sync, from, ref} ->
        send(from, {:synced, ref})
    after
      next_timeout_ms(deadlines_table) ->
        fire_due(debouncer, deadlines_table, keys_table)
    end

    loop(debouncer, deadlines_table, keys_table)
  end

  defp reconcile(debouncer, deadlines_table, keys_table) when is_atom(debouncer) do
    case GenServer.whereis(debouncer) do
      nil -> :ok
      pid -> do_reconcile(pid, deadlines_table, keys_table)
    end
  end

  defp reconcile(debouncer, deadlines_table, keys_table) when is_pid(debouncer) do
    if Process.alive?(debouncer) do
      do_reconcile(debouncer, deadlines_table, keys_table)
    else
      :ok
    end
  end

  defp reconcile(_debouncer, _deadlines_table, _keys_table), do: :ok

  defp do_reconcile(pid, deadlines_table, keys_table) do
    pid
    |> GenServer.call(:pending_schedules)
    |> Enum.each(fn {key, calltime} ->
      schedule_key(deadlines_table, keys_table, calltime, key)
    end)
  catch
    :exit, _ -> :ok
  end

  defp schedule_key(deadlines_table, keys_table, calltime, key) do
    case :ets.lookup(keys_table, key) do
      [{^key, ^calltime}] ->
        :ok

      [{^key, old_ts}] ->
        remove_bucket(deadlines_table, old_ts, key)
        :ets.insert(keys_table, {key, calltime})
        insert_bucket(deadlines_table, calltime, key)

      [] ->
        :ets.insert(keys_table, {key, calltime})
        insert_bucket(deadlines_table, calltime, key)
    end
  end

  defp cancel_key(deadlines_table, keys_table, key) do
    case :ets.lookup(keys_table, key) do
      [{^key, calltime}] ->
        :ets.delete(keys_table, key)
        remove_bucket(deadlines_table, calltime, key)

      [] ->
        :ok
    end
  end

  defp remove_key(deadlines_table, keys_table, calltime, key) do
    :ets.delete(keys_table, key)
    remove_bucket(deadlines_table, calltime, key)
  end

  defp next_timeout_ms(deadlines_table) do
    case :ets.first(deadlines_table) do
      :"$end_of_table" -> :infinity
      ts -> max(0, ts - time())
    end
  end

  defp fire_due(debouncer, deadlines_table, keys_table) do
    fire_due(debouncer, deadlines_table, keys_table, time())
  end

  defp fire_due(debouncer, deadlines_table, keys_table, now) do
    case :ets.first(deadlines_table) do
      :"$end_of_table" ->
        :ok

      ts when ts > now ->
        :ok

      ts ->
        keys = take_bucket(deadlines_table, ts)
        Enum.each(keys, &:ets.delete(keys_table, &1))
        GenServer.cast(debouncer, {:due, ts, keys})
        fire_due(debouncer, deadlines_table, keys_table, now)
    end
  end

  defp insert_bucket(table, calltime, key) do
    case :ets.lookup(table, calltime) do
      [] ->
        :ets.insert(table, {calltime, [key]})

      [{^calltime, keys}] ->
        :ets.insert(table, {calltime, [key | keys]})
    end
  end

  defp remove_bucket(table, calltime, key) do
    case :ets.lookup(table, calltime) do
      [] ->
        :ok

      [{^calltime, keys}] ->
        keys = List.delete(keys, key)

        if keys == [] do
          :ets.delete(table, calltime)
        else
          :ets.insert(table, {calltime, keys})
        end
    end
  end

  defp take_bucket(table, calltime) do
    case :ets.take(table, calltime) do
      [{^calltime, keys}] -> keys
      _ -> []
    end
  end

  defp time do
    System.monotonic_time(:millisecond)
  end
end
