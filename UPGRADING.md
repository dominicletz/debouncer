# Upgrading to Debouncer v1.1.0

`debouncer` `1.1.0` is a drop-in minor upgrade from `1.0.x` (compatible with `{:debouncer, "~> 1.0"}` and `{:debouncer, "~> 1.1"}`). It fixes several reliability bugs found in production usage, removes a major GC bottleneck under sequential worker churn, optimizes introspection helpers, and adds deterministic synchronization helpers for tests and shutdown flows.

---

## Important Behavior Changes

### 1. `Debouncer.cancel/1` now clears queued repeat executions
- **What changed:** Previously, if a worker was already running for `key` and a follow-up event had fired into the queued repeat slot, `Debouncer.cancel(key)` deleted only the scheduled event and left the queued repeat intact — so the cancelled callback still ran when the active worker exited. In `1.1.0`, `cancel/1` clears both the scheduled event and any queued repeat execution for `key` (the already-running worker still finishes normally).
- **Why:** Callers cancelling a key expect no further callback executions to start after `cancel/1` is processed.

### 2. Negative timeouts now raise `FunctionClauseError`
- **What changed:** `apply/3`, `immediate/3`, `immediate2/3`, `delay/3`, and their 2-argument shorthands now require `timeout >= 0`. A timeout of `0` remains valid and executes cleanly.
- **Why:** Negative timeouts were never meaningful and silently fell through without failing fast.

### 3. `Debouncer.apply/3` now updates the post-fire stall timeout
- **What changed:** When updating an already-pending key with `Debouncer.apply(key, fun, new_timeout)`, a variable-shadowing bug previously kept the original stall timeout instead of storing `new_timeout`. `1.1.0` keeps the original first fire time (`t0 + initial_timeout`) and updates the post-fire stall window to `new_timeout`, matching `immediate/3` and `immediate2/3`.
- **Why:** Updating a pending key should apply the new timeout consistently across all fixed-interval variants.

### 4. Restart safety, edge-case cleanup, and doc accuracy
- **Scheduler restarts no longer crash `Debouncer`:** Outbound messages to the internal scheduler process are guarded, and table initialization + name registration happen synchronously on startup so restarts never raise `ArgumentError` or expose uninitialized ETS tables.
- **`Debouncer` restarts clear stale schedules:** On `Debouncer` restart, previously scheduled keys are cleared from the internal scheduler instead of lingering and firing stale callbacks.
- **Stale reschedules no longer duplicate or orphan deadlines:** Deduplication is enforced by the authoritative key map during both scheduling and rescheduling.
- **`nil` is now handled cleanly as a debounce key:** Worker exit cleanup uses `Map.fetch/2` instead of treating `nil` as "not found", preventing leaked monitors and wedged `nil` keys.
- **Defensive `:DOWN` handling:** Unexpected monitor references or stale worker entries are ignored instead of crashing `Debouncer`.
- **`Debouncer.events/0` docs corrected:** It returns a **list of currently scheduled event keys** (not a map).

---

## What to Do Differently

### 1. Replace polling and `:sys.get_state` peeks with `Debouncer.sync/0`
- **Before:** Tests polled with `Process.sleep/1`, `assert_eventually(fn -> key in Debouncer.events() end)`, or reached into private `:sys.get_state(Debouncer).events` state because `apply/3`, `delay/3`, and `cancel/1` are asynchronous casts followed by a scheduler message.
- **Now:**
  ```elixir
  Debouncer.delay(key, fun, 5_000)
  Debouncer.sync()
  assert key in Debouncer.events()

  Debouncer.cancel(key)
  Debouncer.sync()
  refute key in Debouncer.events()
  ```
- **Why:** `Debouncer.sync/0` deterministically waits for both `Debouncer` and its scheduler to process all prior calls from the caller — removing flaky test waits and private state coupling.

### 2. Use `Debouncer.await/2` and `Debouncer.cancel_all/0` in test teardown and shutdown
- **Before:** Unlinked worker processes could outlive tests or race against `Agent`/database teardown, forcing custom synchronization gates.
- **Now:**
  ```elixir
  Debouncer.cancel(key)
  assert :ok = Debouncer.await(key, 1_000)

  # Or clear all scheduled events and queued repeats:
  Debouncer.cancel_all()
  Debouncer.sync()
  ```
- **Why:** `await/2` monitors the active worker for `key` and returns `:ok` immediately when idle (or `{:error, :timeout}` if it exceeds the timeout), keeping teardown deterministic and race-free.

### 3. Clamp dynamically computed timeouts
- If you compute timeouts from deadlines (e.g. `deadline - now`), clamp them with `max(0, deadline - now)` so a slightly past deadline runs immediately instead of raising `FunctionClauseError`.

### 4. Keep the execution model in mind (newly documented, unchanged behavior)
- **Capture `self()` outside callbacks:** Callbacks run in separate unlinked worker processes, so `self()` inside a callback is the worker pid — not the caller. Capture `caller = self()` before calling `Debouncer` if you need to message back to the calling process. Exceptions in callbacks do not crash `Debouncer`.
- **Cross-key concurrency is unbounded:** `Debouncer` serializes work **per key** only. Distinct keys run concurrently. If a workload can generate many unique keys that contend on a shared bottleneck (e.g., a single SQLite writer or external RPC), put a bounded queue or pool in front of `Debouncer`.

---

## What You Can Keep Doing the Same

- **All existing APIs remain backwards-compatible:** `apply/3`, `immediate/3`, `immediate2/3`, `delay/3`, `cancel/1`, `worker/1`, `workers/0`, `events/0`, MFA tuples, and captured-function shorthands work without changes.
- **Same-caller FIFO ordering still holds:** Calling `Debouncer.cancel(key)` followed by `Debouncer.immediate(key, fun, timeout)` from the same process is still guaranteed to execute in order inside `Debouncer`. Furthermore, `sync/0` waits on the scheduler from the caller process rather than blocking `Debouncer`, so it cannot deadlock with restart reconciliation.
- **Live introspection with `workers/0` and `events/0`:** You can keep calling both for debugging and dashboards — they are now faster and lighter. `workers/0` projects `{key => pid}` inside `Debouncer` instead of copying worker closures across processes, and `events/0` uses `:ets.select/2` with `:lists.append/1`.
- **Sequential worker churn with many pending events:** No workarounds are needed for idle-transition GC stalls. The forced `:erlang.garbage_collect()` call on `map_size(workers) == 0` has been removed, dramatically reducing overhead while keeping zero idle wakeups.

### Measured Improvements (`mix bench`, before → v1.1.0)

| Metric | v1.0.1 | v1.1.0 |
|---|---|---|
| Idle `Debouncer` reductions | `0` | `0` |
| Idle scheduler reductions | `0` | `0` |
| Fire latency min / avg / p50 / p95 / max slack (ms) | `0 / 0.5 / 1 / 1 / 1` | `0 / 0.5 / 1 / 1 / 1` |
| Churn 500 workers (1,000 pending bg events) (ms) | `47.28` | **`3.17`** (~14.9x faster) |
| Churn `Debouncer` reductions | `2,002,594` | **`39,009`** (~51.3x fewer) |
| `events() x200` (1,500+ dense events) (ms) | `7.24` | **`6.92`** |
| `events() x500` (1,500 sparse distinct-ms events) (ms) | `221.69` | **`61.97`** (~3.6x faster) |
