defmodule Debouncer.TimerTest.Receiver do
  @moduledoc false
  use GenServer

  def start_link(test_pid, pending \\ []) do
    GenServer.start_link(__MODULE__, {test_pid, pending}, [])
  end

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_cast({:due, ts, keys}, state = {test_pid, _pending}) do
    send(test_pid, {:due, ts, keys})
    {:noreply, state}
  end

  @impl true
  def handle_call(:pending_schedules, _from, state = {_test_pid, pending}) do
    {:reply, pending, state}
  end
end

defmodule Debouncer.TimerTest do
  use ExUnit.Case

  alias Debouncer.Timer, as: DebouncerTimer
  alias Debouncer.TimerTest.Receiver

  setup do
    id = System.unique_integer([:positive])
    timer_name = :"Debouncer.Timer.Test.#{id}"
    deadlines_table = :"Debouncer.Timer.Deadlines.Test.#{id}"
    keys_table = :"Debouncer.Timer.Keys.Test.#{id}"

    {:ok, debouncer} = Receiver.start_link(self())

    {:ok, timer_pid} =
      DebouncerTimer.start_link(
        debouncer: debouncer,
        name: timer_name,
        deadlines_table: deadlines_table,
        keys_table: keys_table
      )

    on_exit(fn -> Process.exit(timer_pid, :normal) end)

    %{timer: timer_name, deadlines_table: deadlines_table, keys_table: keys_table}
  end

  test "idle does not fire due messages" do
    Process.sleep(500)
    refute_receive {:due, _, _}, 10
  end

  test "schedule fires at deadline", %{timer: timer} do
    key = :test_key
    calltime = System.monotonic_time(:millisecond) + 50
    send(timer, {:schedule, calltime, key})

    assert_receive {:due, ts, keys}, 200
    assert ts == calltime
    assert keys == [key]
  end

  test "reschedule fires at new deadline", %{timer: timer} do
    key = :reschedule_key
    now = System.monotonic_time(:millisecond)
    send(timer, {:schedule, now + 5000, key})
    Process.sleep(10)
    send(timer, {:reschedule, key, now + 5000, now + 50})

    assert_receive {:due, ts, keys}, 200
    assert ts == now + 50
    assert keys == [key]
    refute_receive {:due, _, _}, 100
  end

  test "cancel prevents due message", %{timer: timer} do
    key = :cancel_key
    send(timer, {:schedule, System.monotonic_time(:millisecond) + 100, key})
    Process.sleep(10)
    send(timer, {:cancel, key})
    refute_receive {:due, _, _}, 200
  end

  defp wait_for_restart(name, old_pid, timeout_ms \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_restart(name, old_pid, deadline)
  end

  defp do_wait_for_restart(name, old_pid, deadline) do
    case Process.whereis(name) do
      pid when is_pid(pid) and pid != old_pid ->
        pid

      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("timed out waiting for #{inspect(name)} to restart")
        else
          Process.sleep(5)
          do_wait_for_restart(name, old_pid, deadline)
        end
    end
  end

  test "reconcile restores schedules after timer restart" do
    key = :reconcile_job
    Debouncer.apply(key, fn -> :ok end, 5000)
    Debouncer.sync()
    assert key in Debouncer.events()

    timer_pid = Process.whereis(Debouncer.Timer)
    ref = Process.monitor(timer_pid)
    Process.exit(timer_pid, :kill)

    assert_receive {:DOWN, ^ref, :process, ^timer_pid, _}, 1000
    new_timer_pid = wait_for_restart(Debouncer.Timer, timer_pid)
    assert is_pid(new_timer_pid)
    Debouncer.sync()

    assert key in Debouncer.events()

    Debouncer.cancel(key)
    Debouncer.sync()
  end

  test "reconcile uses custom tables and supports pid-based receiver" do
    id = System.unique_integer([:positive])
    timer_name = :"Debouncer.Timer.CustomReconcile.#{id}"
    deadlines_table = :"Debouncer.Timer.CustomDeadlines.#{id}"
    keys_table = :"Debouncer.Timer.CustomKeys.#{id}"
    calltime = System.monotonic_time(:millisecond) + 60

    {:ok, receiver} = Receiver.start_link(self(), [{:restored_key, calltime}])

    {:ok, timer_pid} =
      DebouncerTimer.start_link(
        debouncer: receiver,
        name: timer_name,
        deadlines_table: deadlines_table,
        keys_table: keys_table
      )

    on_exit(fn -> Process.exit(timer_pid, :normal) end)

    assert DebouncerTimer.scheduled_keys(deadlines_table) == [:restored_key]
    assert_receive {:due, ^calltime, [:restored_key]}, 300
  end

  test "duplicate schedules for the same key deduplicate and fire only at latest deadline", %{
    timer: timer,
    deadlines_table: deadlines_table
  } do
    key = :dup_key
    now = System.monotonic_time(:millisecond)
    send(timer, {:schedule, now + 40, key})
    send(timer, {:schedule, now + 40, key})
    send(timer, {:schedule, now + 120, key})
    DebouncerTimer.sync(timer)

    assert DebouncerTimer.scheduled_keys(deadlines_table) == [key]
    refute_receive {:due, _, _}, 70
    assert_receive {:due, ts, [^key]}, 200
    assert ts == now + 120
    refute_receive {:due, _, _}, 80
  end

  test "clear removes all scheduled keys and prevents due messages", %{
    timer: timer,
    deadlines_table: deadlines_table
  } do
    now = System.monotonic_time(:millisecond)
    send(timer, {:schedule, now + 60, :clear_a})
    send(timer, {:schedule, now + 80, :clear_b})
    DebouncerTimer.sync(timer)

    assert Enum.sort(DebouncerTimer.scheduled_keys(deadlines_table)) == [:clear_a, :clear_b]

    DebouncerTimer.clear(timer)
    DebouncerTimer.sync(timer)

    assert DebouncerTimer.scheduled_keys(deadlines_table) == []
    refute_receive {:due, _, _}, 150
  end

  test "sync waits for prior timer messages deterministically", %{
    timer: timer,
    deadlines_table: deadlines_table
  } do
    now = System.monotonic_time(:millisecond)
    send(timer, {:schedule, now + 5_000, :sync_key})
    assert :ok = DebouncerTimer.sync(timer)
    assert :sync_key in DebouncerTimer.scheduled_keys(deadlines_table)

    send(timer, {:cancel, :sync_key})
    assert :ok = DebouncerTimer.sync(timer)
    refute :sync_key in DebouncerTimer.scheduled_keys(deadlines_table)
  end

  test "stale reschedule does not duplicate or orphan keys in deadlines_table", %{
    timer: timer,
    deadlines_table: deadlines_table
  } do
    key = :stale_resched_key
    now = System.monotonic_time(:millisecond)

    # Simulate reconcile having already placed key at new_ts before a stale reschedule arrives
    send(timer, {:schedule, now + 100, key})
    send(timer, {:reschedule, key, now + 50, now + 100})
    DebouncerTimer.sync(timer)

    assert DebouncerTimer.scheduled_keys(deadlines_table) == [key]
    assert_receive {:due, ts, [^key]}, 300
    assert ts == now + 100
    refute_receive {:due, _, _}, 100

    # Simulate reconcile having placed key at a third timestamp before a stale reschedule arrives
    send(timer, {:schedule, now + 5_000, key})
    send(timer, {:reschedule, key, now + 200, now + 300})
    DebouncerTimer.sync(timer)

    assert DebouncerTimer.scheduled_keys(deadlines_table) == [key]
    assert_receive {:due, ts2, [^key]}, 600
    assert ts2 == now + 300
    refute_receive {:due, _, _}, 100
  end
end
