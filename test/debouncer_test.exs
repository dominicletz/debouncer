defmodule DebouncerTest do
  use ExUnit.Case
  @timeout 500
  @pause 500

  setup_all do
    :debounce_test = :ets.new(:debounce_test, [:named_table, :public])
    :ok
  end

  defp reset do
    :ets.insert(:debounce_test, {:first, 0})
    make_ref()
  end

  def incr(value) do
    :ets.update_counter(:debounce_test, :first, value, {:first, 0})
  end

  def incr_133 do
    incr(133)
  end

  defp get do
    [{:first, num}] = :ets.lookup(:debounce_test, :first)
    num
  end

  def readme(fun) do
    run(fn key ->
      fun.(key, fn -> incr(1) end, 1000)
      Process.sleep(500)
      fun.(key, fn -> incr(2) end, 1000)
      Process.sleep(800)
      fun.(key, fn -> incr(3) end, 1000)
      Process.sleep(900)
      fun.(key, fn -> incr(4) end, 1000)
      Process.sleep(1200)
    end)
  end

  def run(fun) do
    fun.(reset())
    get()
  end

  test "example from the readme" do
    assert readme(&Debouncer.apply/3) == 2 + 3 + 4
    assert readme(&Debouncer.immediate/3) == 1 + 2 + 3 + 4
    assert readme(&Debouncer.immediate2/3) == 1 + 3
    assert readme(&Debouncer.delay/3) == 4
  end

  test "mfa" do
    assert run(fn _key ->
             Debouncer.immediate(:some_job_1, {__MODULE__, :incr, [133]}, 1000)
             Process.sleep(100)
           end) == 133

    assert run(fn _key ->
             Debouncer.immediate({__MODULE__, :incr, [133]}, 1000)
             Process.sleep(100)
           end) == 133

    assert fn -> incr(133) end != fn -> incr(133) end
    assert (&incr_133/0) == (&incr_133/0)

    assert run(fn _key ->
             Debouncer.immediate(&incr_133/0, 1000)
             Process.sleep(100)
           end) == 133

    assert run(fn _key ->
             Debouncer.immediate(:new_fun, fn -> incr(133) end)
             Process.sleep(100)
           end) == 133
  end

  def cancel(fun) do
    key = reset()
    fun.(key, fn -> incr(1) end, 1000)
    Process.sleep(500)
    fun.(key, fn -> incr(2) end, 1000)
    Process.sleep(800)
    fun.(key, fn -> incr(3) end, 1000)
    Process.sleep(900)
    fun.(key, fn -> incr(4) end, 1000)
    Debouncer.cancel(key)
    Process.sleep(1200)
    get()
  end

  test "example from the readme + delete" do
    assert cancel(&Debouncer.apply/3) == 2 + 3
    assert cancel(&Debouncer.immediate/3) == 1 + 2 + 3
    assert cancel(&Debouncer.immediate2/3) == 1 + 3
    assert cancel(&Debouncer.delay/3) == 0
  end

  def debounce(fun) do
    key = reset()
    fun.(key, fn -> incr(1) end, @timeout)
    fun.(key, fn -> incr(3) end, @timeout)
    fun.(key, fn -> incr(5) end, @timeout)
    fun.(key, fn -> incr(7) end, @timeout)
    fun.(key, fn -> incr(11) end, @timeout)
    Process.sleep(@timeout + @pause)
    get()
  end

  test "1,3,5,7,11 debounce()" do
    # Apply and Delay behave the same here as both fire only on the the last event
    assert debounce(&Debouncer.apply/3) == 11
    assert debounce(&Debouncer.delay/3) == 11

    # Immediate fires the first (1) AND the last (11) event
    assert debounce(&Debouncer.immediate/3) == 12
    # Immediate2 only fires the first event
    assert debounce(&Debouncer.immediate2/3) == 1
  end

  ## Simplest case: We fire 1 event and wait
  def once(fun) do
    key = reset()
    fun.(key, fn -> incr(1) end, @timeout)
    Process.sleep(@timeout + @pause)
    get()
  end

  test "1 once()" do
    # all behave the same here
    assert once(&Debouncer.apply/3) == 1
    assert once(&Debouncer.delay/3) == 1
    assert once(&Debouncer.immediate/3) == 1
    assert once(&Debouncer.immediate2/3) == 1
  end

  ## Simplest case: We fire 1 event and wait
  def overlapp(fun) do
    key = reset()

    fun.(
      key,
      fn ->
        incr(1)
        Process.sleep(4 * @timeout)
      end,
      @timeout
    )

    # This should not have an effect, because the previous call
    # did not finish yet
    Process.sleep(@timeout + @pause)
    fun.(key, fn -> incr(1) end, @timeout)
    Process.sleep(@pause)

    ret = get()
    Process.sleep(3 * @timeout)
    ret
  end

  test "1 overlapp()" do
    # all behave the same here
    assert overlapp(&Debouncer.apply/3) == 1
    assert overlapp(&Debouncer.delay/3) == 1
    assert overlapp(&Debouncer.immediate/3) == 1
    assert overlapp(&Debouncer.immediate2/3) == 1
  end

  # Ten events each with a small 100ms pause
  def ten_pauses(fun) do
    key = reset()

    for _ <- 1..10 do
      fun.(key, fn -> incr(3) end, @timeout)
      Process.sleep(100)
    end

    Process.sleep(@pause)
    get()
  end

  test "1..10 ten_pauses()" do
    # Apply trigger two times
    assert ten_pauses(&Debouncer.apply/3) == 6
    # Delay triggers only on the last one
    assert ten_pauses(&Debouncer.delay/3) == 3

    # Immediate triggers four times?
    assert ten_pauses(&Debouncer.immediate/3) == 9

    # Immediate2 triggers three times
    assert ten_pauses(&Debouncer.immediate2/3) == 6
  end

  test "fires within tolerance of short timeout" do
    parent = self()
    timeout = 80
    trials = 20

    slacks =
      for i <- 1..trials do
        key = {:precision, i}
        scheduled_at = System.monotonic_time(:millisecond)

        Debouncer.apply(
          key,
          fn ->
            send(parent, {:fired, key, System.monotonic_time(:millisecond)})
          end,
          timeout
        )

        receive do
          {:fired, ^key, fired_at} -> fired_at - (scheduled_at + timeout)
        after
          timeout + 200 -> flunk("timeout waiting for debounced fire")
        end
      end

    avg = Enum.sum(slacks) / length(slacks)
    p95 = slacks |> Enum.sort() |> Enum.at(round(0.95 * (trials - 1)))

    assert avg < 20, "average slack #{avg}ms too high for event-driven timer"
    assert p95 < 30, "p95 slack #{p95}ms too high for event-driven timer"
  end

  test "worker" do
    here = self()

    Debouncer.immediate(:some_job, fn ->
      send(here, :start)

      receive do
        :run -> :ok
      end

      send(here, :finish)
    end)

    assert_receive :start
    pid = Debouncer.worker(:some_job)
    assert is_pid(pid)
    assert %{:some_job => ^pid} = Debouncer.workers()
    assert :some_job in Debouncer.events()
    send(Debouncer.worker(:some_job), :run)
    assert_receive :finish
  end

  test "no in place function in shorthand" do
    a = fn -> incr(1) end
    b = fn -> incr(1) end
    assert a != b

    a = &incr/0
    b = &incr/0
    assert a == b

    assert Debouncer.immediate({__MODULE__, :incr, [1]}, 1000) == :ok
    assert Debouncer.immediate(&incr/0, 1000) == :ok

    assert_raise RuntimeError, fn ->
      Debouncer.immediate(fn -> incr(1) end, 1000)
    end
  end

  def incr do
    incr(1)
  end

  defp wait_for_process(name, timeout_ms \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_process(name, deadline)
  end

  defp do_wait_for_process(name, deadline) do
    case Process.whereis(name) do
      pid when is_pid(pid) ->
        pid

      nil ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("timed out waiting for #{inspect(name)} to restart")
        else
          Process.sleep(5)
          do_wait_for_process(name, deadline)
        end
    end
  end

  test "cancel clears a queued repeat execution while worker is running (delay)" do
    parent = self()
    key = reset()

    Debouncer.delay(
      key,
      fn ->
        send(parent, {:started, self()})

        receive do
          :release -> :ok
        end
      end,
      20
    )

    assert_receive {:started, worker_pid}, 200

    # Schedule a second call while the first worker is still running so repeat? becomes true
    Debouncer.delay(key, fn -> send(parent, :should_not_run) end, 20)
    Process.sleep(60)
    Debouncer.sync()

    # Cancel before releasing the first worker
    Debouncer.cancel(key)
    Debouncer.sync()

    send(worker_pid, :release)
    assert :ok = Debouncer.await(key, 500)
    refute_receive :should_not_run, 150
  end

  test "cancel clears a queued repeat execution while worker is running (immediate)" do
    parent = self()
    key = reset()

    Debouncer.immediate(
      key,
      fn ->
        send(parent, {:started, self()})

        receive do
          :release -> :ok
        end
      end,
      20
    )

    assert_receive {:started, worker_pid}, 200

    # Second immediate call fires after 20ms into repeat? = true while worker is blocked
    Debouncer.immediate(key, fn -> send(parent, :should_not_run) end, 20)
    Process.sleep(60)
    Debouncer.sync()

    Debouncer.cancel(key)
    Debouncer.sync()

    send(worker_pid, :release)
    assert :ok = Debouncer.await(key, 500)
    refute_receive :should_not_run, 150
  end

  test "apply updates stall timeout on subsequent calls" do
    parent = self()
    key = reset()

    Debouncer.apply(key, fn -> send(parent, {:fired, 1}) end, 150)
    Process.sleep(30)
    Debouncer.apply(key, fn -> send(parent, {:fired, 2}) end, 600)

    # First window still fires around 150ms
    assert_receive {:fired, 2}, 400

    # Subsequent event during the new 600ms stall window must wait for ~600ms, not 150ms
    Debouncer.apply(key, fn -> send(parent, {:fired, 3}) end, 600)
    refute_receive {:fired, 3}, 300
    assert_receive {:fired, 3}, 600
    Debouncer.cancel(key)
    Debouncer.sync()
  end

  test "negative timeouts are rejected and zero timeout executes" do
    assert_raise FunctionClauseError, fn -> Debouncer.apply(:neg, fn -> :ok end, -1) end
    assert_raise FunctionClauseError, fn -> Debouncer.immediate(:neg, fn -> :ok end, -1) end
    assert_raise FunctionClauseError, fn -> Debouncer.immediate2(:neg, fn -> :ok end, -1) end
    assert_raise FunctionClauseError, fn -> Debouncer.delay(:neg, fn -> :ok end, -1) end
    assert_raise FunctionClauseError, fn -> Debouncer.immediate(&incr/0, -1) end
    assert_raise FunctionClauseError, fn -> Debouncer.immediate({__MODULE__, :incr, [1]}, -1) end

    parent = self()
    key = reset()
    Debouncer.apply(key, fn -> send(parent, :zero_fired) end, 0)
    assert_receive :zero_fired, 200
    assert :ok = Debouncer.await(key, 200)
  end

  test "sync makes events immediately consistent without polling" do
    key = {:sync_test, make_ref()}
    Debouncer.delay(key, fn -> :ok end, 5_000)
    assert :ok = Debouncer.sync()
    assert key in Debouncer.events()

    Debouncer.cancel(key)
    assert :ok = Debouncer.sync()
    refute key in Debouncer.events()
  end

  test "await waits for active worker, returns ok when idle, and times out when busy" do
    parent = self()
    key = {:await_test, make_ref()}

    assert :ok = Debouncer.await(key, 50)

    Debouncer.immediate(
      key,
      fn ->
        send(parent, {:started, self()})

        receive do
          :finish -> send(parent, :done)
        end
      end,
      5_000
    )

    assert_receive {:started, worker_pid}, 200
    assert {:error, :timeout} = Debouncer.await(key, 30)

    send(worker_pid, :finish)
    assert :ok = Debouncer.await(key, 500)
    assert_received :done
    assert Debouncer.worker(key) == nil

    Debouncer.cancel(key)
    Debouncer.sync()
  end

  test "cancel_all clears all scheduled events and queued repeats" do
    parent = self()
    k1 = {:cancel_all, 1, make_ref()}
    k2 = {:cancel_all, 2, make_ref()}
    k3 = {:cancel_all, 3, make_ref()}

    Debouncer.delay(k1, fn -> send(parent, :k1) end, 500)
    Debouncer.apply(k2, fn -> send(parent, :k2) end, 500)

    Debouncer.delay(
      k3,
      fn ->
        send(parent, {:k3_started, self()})

        receive do
          :release -> :ok
        end
      end,
      20
    )

    assert_receive {:k3_started, worker_pid}, 200
    Debouncer.delay(k3, fn -> send(parent, :k3_repeat) end, 20)
    Process.sleep(60)
    Debouncer.sync()

    Debouncer.cancel_all()
    Debouncer.sync()
    assert Debouncer.events() == []

    send(worker_pid, :release)
    assert :ok = Debouncer.await(k3, 500)
    refute_receive :k1, 600
    refute_receive :k2, 10
    refute_receive :k3_repeat, 10
  end

  test "worker crash is isolated, cleans up workers, and still runs queued repeat" do
    parent = self()
    key = {:crash_test, make_ref()}
    Debouncer.cancel_all()
    Debouncer.sync()

    deb_pid = Process.whereis(Debouncer)

    Debouncer.delay(
      key,
      fn ->
        send(parent, {:crash_started, self()})

        receive do
          :boom -> raise "worker boom"
        end
      end,
      20
    )

    assert_receive {:crash_started, worker_pid}, 200
    Debouncer.delay(key, fn -> send(parent, :recovered_repeat) end, 20)
    Process.sleep(60)

    send(worker_pid, :boom)
    assert_receive :recovered_repeat, 500
    assert :ok = Debouncer.await(key, 500)
    assert Process.whereis(Debouncer) == deb_pid
    assert Debouncer.worker(key) == nil
  end

  test "Debouncer restart clears stale schedules from Debouncer.Timer" do
    key = {:stale_after_restart, make_ref()}
    Debouncer.apply(key, fn -> :ok end, 30_000)
    Debouncer.sync()
    assert key in Debouncer.events()

    old_pid = Process.whereis(Debouncer)
    ref = Process.monitor(old_pid)
    Process.exit(old_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^old_pid, _}, 1_000

    new_pid = wait_for_process(Debouncer)
    assert new_pid != old_pid
    Debouncer.sync()
    assert Debouncer.events() == []
  end

  test "Debouncer.Timer restart under concurrent traffic does not crash Debouncer" do
    Debouncer.cancel_all()
    Debouncer.sync()

    deb_pid = Process.whereis(Debouncer)
    stop_ref = make_ref()
    parent = self()

    sender =
      spawn_link(fn ->
        loop = fn loop, i ->
          receive do
            {:stop, ^stop_ref} -> send(parent, {:stopped, stop_ref})
          after
            0 ->
              key = {:churn_restart, rem(i, 20)}
              Debouncer.apply(key, fn -> :ok end, 10_000)
              if rem(i, 3) == 0, do: Debouncer.cancel(key)
              loop.(loop, i + 1)
          end
        end

        loop.(loop, 0)
      end)

    timer_pid = Process.whereis(Debouncer.Timer)
    ref = Process.monitor(timer_pid)
    Process.exit(timer_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^timer_pid, _}, 1_000

    wait_for_process(Debouncer.Timer)
    send(sender, {:stop, stop_ref})
    assert_receive {:stopped, ^stop_ref}, 1_000

    Debouncer.sync()
    assert Process.whereis(Debouncer) == deb_pid
    assert is_pid(Process.whereis(Debouncer.Timer))

    Debouncer.cancel_all()
    Debouncer.sync()
  end

  test "empirical efficiency: sequential worker churn with pending events avoids forced GC" do
    on_exit(fn ->
      Debouncer.cancel_all()
      Debouncer.sync()
    end)

    Debouncer.cancel_all()
    Debouncer.sync()

    deb_pid = Process.whereis(Debouncer)
    parent = self()

    for i <- 1..1_000 do
      Debouncer.apply({:perf_bg, i}, fn -> :ok end, 60_000)
    end

    Debouncer.sync()

    {:reductions, r0} = :erlang.process_info(deb_pid, :reductions)

    for i <- 1..500 do
      Debouncer.immediate({:perf_churn, i}, fn -> send(parent, {:perf_done, i}) end, 60_000)
      assert_receive {:perf_done, ^i}, 1_000
    end

    Debouncer.sync()
    {:reductions, r1} = :erlang.process_info(deb_pid, :reductions)
    reductions = r1 - r0

    assert reductions < 200_000,
           "expected < 200_000 Debouncer reductions for 500 workers, got #{reductions}"

    # Verify idle reductions remain zero after the last worker :DOWN and sync settle
    assert :ok = Debouncer.await({:perf_churn, 500}, 1_000)
    Debouncer.sync()
    Process.sleep(50)
    timer_pid = Process.whereis(Debouncer.Timer)
    {:reductions, dr0} = :erlang.process_info(deb_pid, :reductions)
    {:reductions, tr0} = :erlang.process_info(timer_pid, :reductions)
    Process.sleep(300)
    {:reductions, dr1} = :erlang.process_info(deb_pid, :reductions)
    {:reductions, tr1} = :erlang.process_info(timer_pid, :reductions)

    assert dr1 - dr0 == 0
    assert tr1 - tr0 == 0
  end

  test "nil key cleans up worker and monitor so subsequent calls still execute" do
    parent = self()

    Debouncer.immediate(nil, fn -> send(parent, {:nil_run, 1}) end, 0)
    assert_receive {:nil_run, 1}, 200
    assert :ok = Debouncer.await(nil, 200)
    Debouncer.sync()
    assert Debouncer.worker(nil) == nil

    Debouncer.immediate(nil, fn -> send(parent, {:nil_run, 2}) end, 0)
    assert_receive {:nil_run, 2}, 200
    assert :ok = Debouncer.await(nil, 200)
    assert Debouncer.worker(nil) == nil
  end

  test "sync executes Timer.sync from caller rather than blocking Debouncer" do
    deb_pid = Process.whereis(Debouncer)
    timer_pid = Process.whereis(Debouncer.Timer)
    caller = self()

    :erlang.trace(deb_pid, true, [:send, {:tracer, caller}])

    try do
      assert :ok = Debouncer.sync()
    after
      :erlang.trace(deb_pid, false, [:send])
    end

    # Prove Debouncer never sends {:sync, _, _} to Debouncer.Timer (eliminating the
    # bidirectional call cycle with Debouncer.Timer.reconcile/3 calling Debouncer).
    refute_receive {:trace, ^deb_pid, :send, {:sync, _, _}, ^timer_pid}, 50
  end

  def send_tag(pid, tag), do: send(pid, tag)

  test "repeated identical MFA/timeout calls skip redundant state updates while preserving timeout updates" do
    parent = self()
    key = reset()
    mfa = {__MODULE__, :send_tag, [parent, :mfa_fired]}

    Debouncer.immediate(key, mfa, 120)
    assert_receive :mfa_fired, 200
    Debouncer.sync()

    # First repeat call during the cooldown stores the queued callback;
    # subsequent identical calls must keep the exact same entry without rewriting it.
    Debouncer.immediate(key, mfa, 120)
    Debouncer.sync()
    state0 = :sys.get_state(Debouncer)
    entry0 = Map.fetch!(state0.events, key)
    assert elem(entry0, 1) == mfa

    for _ <- 1..20 do
      Debouncer.immediate(key, mfa, 120)
    end

    Debouncer.sync()
    state1 = :sys.get_state(Debouncer)
    assert Map.fetch!(state1.events, key) === entry0

    # Changing the timeout on the same key must update the stored entry
    Debouncer.immediate(key, mfa, 240)
    Debouncer.sync()
    state2 = :sys.get_state(Debouncer)
    assert elem(Map.fetch!(state2.events, key), 2) == 240

    # Same no-op guarantee for immediate2
    key2 = reset()
    Debouncer.immediate2(key2, mfa, 200)
    assert_receive :mfa_fired, 200
    Debouncer.sync()
    entry2 = Map.fetch!(:sys.get_state(Debouncer).events, key2)

    for _ <- 1..20 do
      Debouncer.immediate2(key2, mfa, 200)
    end

    Debouncer.sync()
    assert Map.fetch!(:sys.get_state(Debouncer).events, key2) === entry2

    Debouncer.cancel(key)
    Debouncer.cancel(key2)
    Debouncer.sync()
  end

  test "repeated identical apply and delay calls work with MFA and timeout updates" do
    parent = self()
    key = reset()
    mfa = {__MODULE__, :send_tag, [parent, :apply_fired]}

    Debouncer.apply(key, mfa, 150)
    Debouncer.sync()
    entry0 = Map.fetch!(:sys.get_state(Debouncer).events, key)

    for _ <- 1..10 do
      Debouncer.apply(key, mfa, 150)
    end

    Debouncer.sync()
    assert Map.fetch!(:sys.get_state(Debouncer).events, key) === entry0

    Debouncer.apply(key, mfa, 300)
    Debouncer.sync()
    assert elem(Map.fetch!(:sys.get_state(Debouncer).events, key), 2) == 300
    assert_receive :apply_fired, 400

    delay_key = reset()
    delay_mfa = {__MODULE__, :send_tag, [parent, :delay_fired]}
    Debouncer.delay(delay_key, delay_mfa, 80)
    Debouncer.delay(delay_key, delay_mfa, 80)
    assert_receive :delay_fired, 300

    Debouncer.cancel(key)
    Debouncer.cancel(delay_key)
    Debouncer.sync()
  end
end
