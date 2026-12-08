# HJCommonCache write order, SD bridge consistency, HJKVStorage busy timeout (2026-12-09)

Base: `785f3d2`. After: `411e0c2`, `132e0b7`, `21594d7`. Simulator iPhone 18 Pro. Compare ratios only.

## Issues

| # | Issue | Repro at 785f3d2 | Fix |
|---|---|---|---|
| a | A sync write asked for after an async write of the same key (or after an async removeAll) could be overtaken on disk: memory has the later value, the disk the earlier one. A sync removeAll could be undone by an older async set in flight. | 8 deterministic tests fail (`HJCommonCacheTests`, "Order of sync and async writes of one key") | Per-key sequence number, taken with the memory change; disk change under a per-key mutex, skipped if superseded. removeAll epoch + rwlock (key disk changes read, wipe write). Sync write while an async removeAll is queued goes to the disk queue behind it. |
| b | `HJCommonCache` as `SDImageCache`: a disk query put the decoded image in memory unconditionally, undoing a removeImage / storeImage / clear that ran during the decode. | 3 deterministic tests fail (`HJSDBridgeTests`, a gate coder holds the decode) | Bridge writes count as writes in progress (stripe generation) until the disk has them; a query fills memory only through the snapshot check. |
| c | Found while benchmarking: HJKVStorage's connection had no busy handler; a save that met a WAL lock held by the checkpointer connection failed at once with SQLITE_BUSY and the item was lost (B19: 9999 of 10000). | `testSaveWaitsForABrieflyLockedDatabase` fails (another connection holds the write lock 50 ms) | `pragma busy_timeout = 1000`. |

Tests: 209/209. TSan: 0 reports on KV/Disk/Common/SDBridge/Memory, and Common+SDBridge x20 iterations; x30 without TSan clean.

## Benchmarks

Machine load was very high throughout (load average 33–150, one simulator SpringBoard crash on a rerun); numbers move by ±20–30% between rounds.
Full run: `Scripts/bench-compare.sh 785f3d2 3` (load 55 -> 33): nearly all metrics 0.95–1.05x.
Targeted: `HJ_BENCH_ONLY="HJDiskCommonBenchmarkTests" ... 5` (load 87 -> 150), medians of 5 rounds:

| benchmark | before | after | unit | before/after | note |
|---|---|---|---|---|---|
| common_async_set_500x4KB_call | 1.000 | 1.152 | us/op | 0.87x | real: every round 0.98–1.03 vs 1.14–1.17 (per-key write record) |
| common_async_set_500x4KB_total | 43.162 | 42.522 | ms | 1.02x | |
| common_set_4KB | 98.985 | 103.369 | us/op | 0.96x | rounds overlap (85–108 vs 80–114) |
| common_get_memory_hit | 0.574 | 0.573 | us/op | 1.00x | |
| common_get_disk_hit_4KB | 14.572 | 14.177 | us/op | 1.03x | |
| common_concurrent_mixed_4x2000_total | 151.545 | 138.597 | ms | 1.09x | noise |
| common_disk_reads_during_writes_latency | 120.552 | 102.274 | us/op | 1.18x | noise |
| common_64_async_reads_same_key_disk_reads | 1 | 1 | reads | 1.00x | coalescing kept |
| common_memory_held_200x64KB_reads_costLimit_1MB | 0.938 | 0.938 | MB | 1.00x | |
| disk_burst_2000x16KB_costLimit_1MB_total | 450.867 | 486.214 | ms | 0.93x | HJDiskCache only, unchanged path: noise (rounds 424–535 vs 404–525) |

HJKVStorage (B15/B16/B19, 5 rounds): kv_mixed_write_4KB 0.89x and kv_sqlite_write_4KB 1.29x for the same code path, i.e. noise; kv_open_10k 0.92x, first_totals 1.00x. The busy timeout costs nothing without contention.
