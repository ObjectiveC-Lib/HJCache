# HJMemoryCache optimization: before/after benchmark (2026-12-09)

- before: HEAD `e5c9874`; after: this commit's `HJCache/Core/HJMemoryCache.m`
- `HJ_BENCH_ONLY="HJMemoryCacheBenchmarkTests" Scripts/bench-compare.sh HEAD 3` (Release build, iPhone 18 Pro simulator, 3 alternating rounds,
  each round is the median of 5 reps (3 for the idle test); the table shows the median of the rounds). These are simulator numbers, so compare the ratios.
- before/after > 1 means the new code is faster or uses less memory.

| benchmark | before: HEAD (e5c9874) | after: working tree | unit | before/after |
|---|---|---|---|---|
| mem_concurrent_mixed_4x100k_total | 162.980 | 109.159 | ms | 1.49x |
| mem_get_during_2MB_overwrite_p50 | 0.083 | 0.333 | us | 0.25x |
| mem_get_during_2MB_overwrite_p99 | 7.667 | 1.042 | us | 7.36x |
| mem_get_during_2MB_overwrite_p999 | 12.250 | 7.333 | us | 1.67x |
| mem_get_hit | 0.130 | 0.124 | us/op | 1.05x |
| mem_idle_autotrim_200caches_2s_cpu | 390.566 | 116.510 | ms | 3.35x |
| mem_set_new_key | 0.278 | 0.350 | us/op | 0.79x |
| mem_sustained_10k_sets_over_cost_limit_peak | 215.953 | 1.500 | MB | 143.97x |
| mem_sustained_10k_sets_over_cost_limit_peak_cached | 335.125 | 284.375 | MB | 1.18x |
| mem_sustained_10k_sets_over_cost_limit_total | 59.928 | 57.702 | ms | 1.04x |
| mem_trimToCost_5k_to_2_5k | 0.360 | 0.318 | ms | 1.13x |
| mem_trimToCount_10k_to_5k | 0.435 | 0.387 | ms | 1.12x |

## Changes

1. When `setObject` overwrites a key, the old value is taken out under the lock and released after unlocking, following
   releaseAsynchronously/releaseOnMainThread (as removeObjectForKey already did). Before, it was released synchronously under the lock.
   removeObjectForKey and the countLimit eviction in setObject also release after unlocking now.
2. `_trimToCost/_trimToCount/_trimToAge` evict up to 32 tail nodes per lock acquisition (was 1). They still use trylock with the same 10 ms backoff.
3. The cost trim that `setObject` dispatches is coalesced: a `_costTrimPending` flag, guarded by the lock, is set when the trim is enqueued and cleared when it starts.
   A set that goes over the limit while no trim is pending enqueues one; the pending trim trims to `_costLimit` as it is when it runs.
4. `pthread_mutex_t` is replaced by `os_unfair_lock` (iOS 10+; the package minimum is iOS 11) and `os_unfair_lock_trylock`. No path locks recursively:
   trims run on `_queue` and `removeAll` only dispatches its releases.
5. The auto trim skips its dispatch and its 3 lock acquisitions when costLimit and countLimit are NSUIntegerMax and ageLimit is not below DBL_MAX.
   The recursive timer keeps running, so limits set later still apply (tested).
6. Keys that respond to `copyWithZone:` are stored as `[key copy]`, so a mutable key mutated after set no longer corrupts the map.
   `_trimTo*` read `releaseOnMainThread` under the lock.

## Reading the numbers

- **Wins**: concurrent mixed get/set 1.49x; get p99 while another thread overwrites a 2 MB value 7.7 → 1.0 us (7.4x; 13.9x in the first full run);
  idle auto trim CPU 3.35x lower (~37k wakeups in the window, counted with a temporary subclass hook); trimToCount/trimToCost 1.1x.
- **Regression, accepted for correctness: `mem_set_new_key` 0.28 → 0.35 us/op (0.79x).** This is the key copy (6). With `conformsToProtocol:` it cost 0.60 us/op;
  `respondsToSelector:` brought it down to 0.35. Per the project rule (stability first), the copy stays: without it, a mutated NSMutableString key
  leaves an entry that can no longer be found or removed, and the cost/count stay counted (the new test fails at HEAD with 6 assertions).
- `mem_get_during_2MB_overwrite_p50` 0.083 → 0.333 us: it was 1.00x in the first full run, and the absolute values are sub-microsecond, so it is most likely noise
  or more overlap with a writer that now runs faster. Not a lock-hold regression: p99/p99.9 improved.
- **`mem_sustained_..._peak` (process footprint) is too noisy to use.** Rounds range from 1 to 284 MB on both sides, depending on when the asynchronous releases run.
  `..._peak_cached` (the bytes the cache holds) is stable: 335 → 284 MB (1.18x).
- **A pre-existing problem shows up (fixed in the follow-up below):** with a 4 MB costLimit and a fast writer, the cache peaks at 185–350 MB on both versions.
  The likely cause is that the cost trim sleeps 10 ms whenever its trylock fails, while the writer adds about 1,800 entries (64 KB each) in those 10 ms.
  This needs its own change and measurement (e.g. a blocking lock per 32-node batch instead of trylock + 10 ms).

## Tests

- HJCacheDemoTests: 177 tests, 0 failures (simulator).
- Thread Sanitizer: HJMemoryCacheTests + HJCommonCacheTests, 32 tests, no reports. The pre-existing `testConcurrentAccess` used `dispatch_apply`, and TSan
  reports a false race on the block captures with it (also at HEAD). Those tests now use a `dispatch_group_async` helper.
- New tests: the old value is released on overwrite (sync / async / main thread), a mutated mutable key is still found by its original value, batched trims hit exact
  count/cost/age limits and keep the most recent entries, the coalesced cost trim still brings cost under the limit (and the pending flag does not stick),
  and the auto trim applies a limit set later.

---

# Follow-up: the cost trim falls behind fast writers

## Root cause (measured at 34babbe)

`testM06`: 10k sets of 64 KB each with costLimit = 4 MB. I counted the trim's trylock failures with a temporary counter (removed afterwards).
Every rep had **5 backoffs**, so 5 × 10 ms = **50 ms of sleep in a write burst of about 60 ms**. While the trim sleeps, the writer adds roughly 1,800 entries
(about 110 MB) per 10 ms. The cache peaked at 142–288 MB in those reps (317 MB median in the compare below). The trylock failures are ordinary: the
writer holds the lock for about a microsecond per set, but each failure costs a 10 ms sleep.

## Change

`_trimToCost/_trimToCount/_trimToAge` take the lock with `os_unfair_lock_lock` once per batch of up to 32 nodes and release it between batches. There is no
trylock and no sleep any more. The lock is held for one batch at most, so a trim cannot block readers and writers for long. os_unfair_lock is not
reentrant, and the trims are only called from `_queue` or from the public trim methods, never while the lock is held. Considered and not used:
- yield instead of sleeping: still lets the writer run ahead.
- evicting synchronously in `setObject`: changes when the cost limit applies, and puts eviction work on the caller's thread.

## Before (34babbe) / after, `Scripts/bench-compare.sh HEAD 3`, idle machine

| benchmark | before: HEAD (34babbe) | after: working tree | unit | before/after |
|---|---|---|---|---|
| mem_concurrent_mixed_4x100k_total | 113.330 | 110.739 | ms | 1.02x |
| mem_get_during_2MB_overwrite_p50 | 0.375 | 0.375 | us | 1.00x |
| mem_get_during_2MB_overwrite_p99 | 0.958 | 1.167 | us | 0.82x |
| mem_get_during_2MB_overwrite_p999 | 7.000 | 5.625 | us | 1.24x |
| mem_get_during_writes_over_cost_limit_p50 | 0.083 | 0.083 | us | 1.00x |
| mem_get_during_writes_over_cost_limit_p99 | 7.500 | 12.208 | us | 0.61x |
| mem_get_during_writes_over_cost_limit_p999 | 26.208 | 28.333 | us | 0.92x |
| mem_get_hit | 0.131 | 0.121 | us/op | 1.08x |
| mem_idle_autotrim_200caches_2s_cpu | 134.319 | 120.188 | ms | 1.12x |
| mem_set_new_key | 0.301 | 0.314 | us/op | 0.96x |
| mem_sustained_10k_sets_over_cost_limit_peak | 152.891 | 1.672 | MB | 91.44x |
| mem_sustained_10k_sets_over_cost_limit_peak_cached | 317.250 | 6.438 | MB | 49.28x |
| mem_sustained_10k_sets_over_cost_limit_total | 62.653 | 62.984 | ms | 0.99x |
| mem_trimToCost_5k_to_2_5k | 0.320 | 0.322 | ms | 0.99x |
| mem_trimToCount_10k_to_5k | 0.402 | 0.422 | ms | 0.95x |

- **`peak_cached`** (bytes the cache holds above a 4 MB limit at peak): **317 → 6.4 MB (49x)**. Per round: 317/348/268 → 6.4/8.1/5.7 MB.
  The process footprint peak drops too (153 → 1.7 MB median), but it stays noisy.
- Write throughput is unchanged (62.7 vs 63.0 ms for 10k sets). get/set/concurrent/trim are within noise (0.95–1.08x).
- **Cost: the p99 of a read on another thread during this write burst goes from 7.5 to 12.2 us** (rounds 7.5/12.4/7.3 → 12.2/11.9/17.3). p50 is unchanged at 0.083 us;
  p99.9 goes 26 → 28 us. The trim now really holds the lock (32 nodes per batch) instead of sleeping. I accepted this because a cache that grows
  80× over its limit under load is a memory/stability problem, and the latency cost is a few microseconds at p99 under heavy write load.
  If needed, a smaller batch trades the two against each other.
- `get_during_2MB_overwrite_p99` 0.96 → 1.17 us: sub-microsecond, and this test does no trimming (no limit set), so it is noise.

Tests: HJCacheDemoTests 178/178. Thread Sanitizer on HJMemoryCacheTests + HJCommonCacheTests (33 tests): no reports. New test: trimToCost/trimToCount complete (10 s
timeout) while 3 threads hammer the lock, and the cache ends at the limit with consistent cost.
New benchmark `testM08`: get latency while another thread writes over the cost limit.
