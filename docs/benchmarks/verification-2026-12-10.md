# Re-verification of the 2026-12-09 optimization chain (2026-12-10)

HEAD `ed5fcc8`. Simulator iPhone 18 Pro, Release. Runs one after another (never concurrently), before/after rounds alternate.
Ratio before/after > 1: HEAD is faster or uses less memory.

| run | baseline | suites | rounds | load avg at start -> end |
|---|---|---|---|---|
| full | `e5c9874` (before today's chain) | all | 3 | 2.86 -> 42.81 |
| mem | `e5c9874` | HJMemoryCacheBenchmarkTests | 5 | 42.81 -> 123.05 |
| dc | `b91f046` (before disk/common series) | HJDiskCommonBenchmarkTests | 5 | 123.05 -> 172.21 |
| p2 | `785f3d2` (before write-order / SD / KV fixes) | DiskCommon + B15/B16/B19 + SDBridge | 5 | 172.21 -> 141.59 |

The machine started idle (load 2.9). During the runs Spotlight (`mds_stores` ~180% CPU, `mds` ~87%) indexed the build and
temp files, and load climbed to ~170 on 11 cores. The p2 run is bimodal on both sides (e.g. async set total 60–164 ms before,
84–193 ms after): its time ratios are not usable; counts and memory are.

## Key results vs earlier reports

| benchmark | earlier report | full (3) | mem / dc (5) | p2 (5, 785f3d2) | verdict |
|---|---|---|---|---|---|
| mem_concurrent_mixed_4x100k_total | 1.49x | 1.71x | 1.57x | 1.00x | holds |
| mem_get_during_2MB_overwrite_p99 | 7.36x | 6.21x | 9.81x | – | holds |
| mem_get_during_2MB_overwrite_p50 | 0.25x (0.08 -> 0.33 us) | 0.22x | 0.22x | – | holds (known, sub-us) |
| mem_idle_autotrim_200caches_2s_cpu | 3.35x | 4.37x | 2.50x | – | holds |
| mem_sustained_10k_..._peak_cached | 49x (follow-up) | 82.9x | 50.3x | – | holds |
| mem_set_new_key | 0.96x (follow-up) | 0.89x | 1.06x | – | holds (noise range) |
| common_64_async_reads_same_key_disk_reads | 64 -> 1 | 64 -> 1 | 64 -> 1 | 1 -> 1 | holds |
| common_64_async_reads_same_key_total | 5.9–10.3x | 8.84x | 10.19x | 1.04x | holds |
| common_memory_held_200x64KB_reads_costLimit_1MB | 12.5 -> 0.94 MB | 13.33x | 13.33x | 1.00x | holds |
| disk_burst_..._peak_stored | 31.25 -> ~1.7–2.0 MB | 18.35x | 17.25x | 0.97x | holds |
| disk_burst_..._total | 1.00x (final run) | 0.96x | **0.86x** | 1.02x | **revised: 0.86–0.96x** vs b91f046 (rounds 331–435 vs 362–455 ms); not changed by the 12-09 evening fixes |
| common_async_set_500x4KB_call | +0.15 us (0.87x) vs 785f3d2 | 0.80x | 0.85x (0.99 -> 1.16 us, every round) | (noisy) | **revised: +0.17–0.25 us/op** |
| common_async_set_500x4KB_total | 1.02x | 1.09x | 0.94x | (noisy) | holds (~1.0x) |
| common_get_memory_hit | 1.00x | 1.00x | 0.98x | (noisy) | holds |
| common_set_4KB | 0.96x | 0.94x | 1.17x | (noisy) | holds (noise range) |
| disk_write_4KB_no_limits | ~1.0x | 0.69x (3 rounds: 70–106 vs 110–113) | 1.05x | 0.97x | holds: 5-round runs show ~1.0x |
| kv_mixed_write_4KB / kv_sqlite_write_4KB | ~1.0x | 1.20x / 0.94x | – | 1.03x / 1.04x | holds (busy_timeout: no cost) |
| kv_open_10k | ~1.0x | 1.04x | – | 1.04x | holds |
| sdhj.* (memory_hit, large_query_disk_sync, small_store_disk, remove) | ~1.0x | 1.01x each | – | – | holds |

B19 (10k saves) passed in every round of every run (no SQLITE_BUSY loss).

## Conclusions changed

1. `disk_burst_2000x16KB_costLimit_1MB_total` vs `b91f046`: about 0.86–0.96x, not 1.00x. That is the time cost of trimming
   to the limit during a burst (stored peak 31.25 -> ~1.8 MB, settled 31.25 -> 1.0 MB).
2. Async set call overhead of the write-order fix: +0.17–0.25 us/op (0.80–0.85x) instead of +0.15 us. Total async set
   time unchanged.

Raw logs: `HJ_BENCH_KEEP=1` work dirs, not kept in the repository.

# Second run, Spotlight kept out (2026-12-10, later)

`Scripts/bench-compare.sh` now puts all its files (both source copies, `-derivedDataPath`, SPM checkouts, logs, results)
under `$TMPDIR/hjcache-bench.XXXXXX/work.noindex`; Spotlight skips folders named `*.noindex`. Checked with probe files:
a file in a normal folder was indexed within 5 s; files in `*.noindex` folders, in the temp dir and in the simulator's
data folder were not (global `mdfind -name` finds nothing). Xcode's global DerivedData is unchanged.

Same four runs, one after another (load average 1/5/15 min):

| run | start | end |
|---|---|---|
| full (e5c9874, 3 rounds) | 6.76 / 32.65 / 64.41 | 31.22 / 59.32 / 66.23 |
| mem (e5c9874, 5) | 31.22 / 59.32 / 66.23 | 165.01 / 140.39 / 106.75 |
| dc (b91f046, 5) | 165.01 / 140.39 / 106.75 | 163.13 / 163.55 / 131.36 |
| p2 (785f3d2, 5) | 163.13 / 163.55 / 131.36 | 135.08 / 147.93 / 137.13 |

Sampled every 15 s over the whole run (149 samples): `mds` average 13% CPU (max 90%), `mds_stores` average 20% (max 217%),
1-min load average 107. Spotlight was not what loaded the machine: the load comes from the runs themselves (simulator,
concurrency benchmarks with many threads; load rose from ~3 to 75–125 within a minute of a run starting with mds near 0).
The p2 run is again bimodal on both sides (async set total 61–198 ms before, 81–151 ms after): its time ratios are noise.

| benchmark | 1st verification | full (3) | mem / dc (5) | p2 (5) | verdict |
|---|---|---|---|---|---|
| mem_concurrent_mixed_4x100k_total | 1.57–1.71x | 1.63x | 1.58x | – | holds |
| mem_get_during_2MB_overwrite_p99 | 6.2–9.8x | 5.09x | 7.43x | – | holds |
| mem_get_during_2MB_overwrite_p50 | 0.22x | 0.22x | 0.22x | – | holds (0.08 -> 0.38 us) |
| mem_idle_autotrim_200caches_2s_cpu | 2.5–4.4x | 3.57x | 3.43x | – | holds |
| mem_sustained_10k_..._peak_cached | 50–83x | 78.4x | 47.9x | – | holds |
| mem_set_new_key | 0.89–1.06x | 0.89x | 0.86x | – | holds: about +0.03–0.05 us |
| common_64_async_reads_same_key_disk_reads | 64 -> 1 | 64 -> 1 | 64 -> 1 | 1 -> 1 | holds |
| common_64_async_reads_same_key_total | 8.8–10.2x | 13.57x | 8.18x | 0.84x (noise: 1.1–3.1 ms after) | holds |
| common_memory_held_200x64KB_reads_costLimit_1MB | 13.33x | 13.33x | 13.33x | 1.00x | holds |
| disk_burst_..._peak_stored | 17–18x | 18.69x | 16.67x | 0.99x | holds |
| disk_burst_..._total | 0.86–0.96x | 0.94x | 0.93x | 1.03x | holds (revised value confirmed) |
| common_async_set_500x4KB_call | 0.80–0.85x | 0.85x | 0.84x | 0.84x | holds: +0.18 us/op, every round |
| common_async_set_500x4KB_total | 0.94–1.09x | 0.93x | 0.87x | (noise) | ~0.9–1.0x, rounds overlap |
| common_get_memory_hit | 0.98–1.00x | 1.00x | 0.99x | (noise) | holds |
| common_set_4KB | 0.94–1.17x | 0.86x | 1.14x | (noise) | rounds overlap: noise |
| disk_write_4KB_no_limits | 0.69–1.05x | 1.01x | 0.99x | (noise) | holds ~1.0x |
| kv_mixed_write_4KB | 1.03–1.20x | 0.78x | – | 1.20x | noise (same code path, both directions) |
| kv_sqlite_write_4KB | 0.94–1.04x | 1.00x | – | 1.10x | holds |
| kv_open_10k | 1.04x | 0.93x | – | 0.94x | ~1.0x |
| sdhj.small_store_disk | 1.01x | **0.93x** (228–241 vs 243–251 us) | – | – | new: small, separated in 3 rounds; to watch |
| sdhj.memory_hit_query / large_query_disk_sync | 1.01x | 1.02x / 1.01x | – | – | holds |

No test failed in any round; B19 (10k saves) passed every time.

Conclusions: unchanged from the first verification (disk burst total ~0.93x, async set call +0.18 us/op). One new
observation, `sdhj.small_store_disk` 0.93x (+17 us on ~230 us) in the full run only; not reproduced by another run yet.

# sdhj.small_store_disk 0.93x: not reproduced (2026-12-10)

`sdhj.*` comes from `HJSDComparisonBenchmarkTests` (SDImageCache with HJDiskCache as its disk cache; no HJCommonCache,
so the write-order / SD bridge fixes are not on this path). That class alone, 5 alternating rounds per baseline:

| baseline | load1 start -> end | sdhj.small_store_disk before -> after | rounds before / after | control sd.small_store_disk (same code both sides) |
|---|---|---|---|---|
| e5c9874 | 7.74 -> 121.27 | 416.5 -> 376.6 us, 1.11x | 220–478 / 218–469 | 0.99x (177–573 us) |
| b91f046 | 6.99 -> 77.99 | 360.2 -> 456.2 us, 0.79x | 338–593 / 400–544 | 0.89x (226–600 us) |
| 785f3d2 | stopped before it started (owner's request) | – | – | – |

The two runs point in opposite directions, and the pure SDWebImage control, whose code is identical on both sides, varies by
up to 11% too. The 0.93x of the full run (3 rounds) is within this noise. `hj.small_store_disk` (HJCommonCache): 1.01x / 1.02x.
Conclusion: no regression shown; no code change.
