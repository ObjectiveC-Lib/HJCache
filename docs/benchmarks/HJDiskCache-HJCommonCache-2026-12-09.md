# HJDiskCache / HJCommonCache optimization: before/after benchmark (2026-12-09)

- before: `b91f046` (HEAD before this series); after: this series (commits 4e2bede..5fe9dea and this file).
- `HJ_BENCH_KEEP=1 Scripts/bench-compare.sh b91f046 3`: Release build, iPhone 18 Pro simulator, 3 alternating rounds,
  each round the median of 5 reps; the table shows the median of the rounds. These are simulator numbers, so compare the ratios.
- before/after > 1 means the new code is faster or uses less memory.
- New benchmark file `Example-Swift/HJCacheDemoBenchmarks/HJDiskCommonBenchmarkTests.m` (`disk_*`, `common_*` rows). It builds against
  `b91f046` too (public API plus the private `_setValue:` that has existed since 2.1).

**The machine was not idle.** Something else on the host kept loading it: the load average was 76→16 during full run B and 16→55
during full run C. I could not get a quiet window. Run C is the main table. Run A was taken before the last commit (5 ms trim delay),
on a quieter machine. Run B is listed only for the spread. A row that moves both ways across runs on unchanged code (e.g. `kv_*_read_4KB`:
1.39x / 0.93x / 0.71x, where the read path did not change) is noise. The cross-run table below shows the spread for the rows that matter.

## Changes

1. **64-bit sizes** (HJKVStorage / HJDiskCache). The size column is bound as int64 (`sqlite3_bind_int64`, resolved with dlsym like the
   rest). `HJKVStorageItem.size`, `getItemsSize`, `removeItemsToFitSize:` and `removeItemsLargerThanSize:` are `int64_t`
   (INT64_MAX = no limit; INT_MAX used to be that sentinel). HJDiskCache passes NSUInteger cost limits through unchanged (it used to
   skip any limit >= INT_MAX), `totalCost` is no longer clamped at 2 GB, and `_trimToFreeDiskSpace` no longer casts to int. There is
   no schema change: the column is an SQLite integer. Counts stay `int`, because 2^31 entries cannot happen in practice and Swift
   callers keep their types. Rows written before this change with a size > 2 GB keep their clamped size until rewritten.
2. **Trim after a write** (HJDiskCache). After `setObject:`, `_setValue:` or `_setFileAtPath:` (both), if `totalCost > costLimit` or
   `totalCount > countLimit` (O(1) running totals), one trim to the limits is dispatched on the cache queue. A `_limitTrimPending` flag
   under the cache lock coalesces them: it is set on dispatch and cleared when the trim starts. With the default (unlimited) limits,
   nothing is checked.
   - Follow-up 1 (HJKVStorage): a trim that removes < 32 items no longer schedules a WAL checkpoint at once. It counts like any other
     write (checkpoint after 128 writes or 4 MB, then the idle checkpoint). One checkpoint per trim cost about 20% of burst throughput.
     Durability is unchanged: the WAL commit makes a change durable, not the checkpoint.
   - Follow-up 2: the dispatched trim starts **5 ms** later, so one trim (one transaction) removes what the burst added meanwhile.
     Targeted D01 runs (burst of 2000 × 16 KB, costLimit 1 MB): trim dispatched at once 281 → 482 ms (0.58x), peak 1.0 MB;
     5 ms delay 300 → 352 ms (0.85x), peak 1.9 MB.
3. `_filenameForKey:size:preferred:` builds its `"/\\:"` NSCharacterSet once.
4. **HJCommonCache memory/disk consistency.** Keys map to 64 stripes (by hash). Each stripe has `{os_unfair_lock, generation, writers}`.
   set/remove/removeAll (sync and async) bump the generation and count themselves as in progress before they touch memory, and stop
   counting once the disk has the value (async: in the disk callback). A memory miss takes a snapshot before the disk read. It puts the
   result in memory only if no write was in progress at the snapshot and the generation is unchanged. The check and the memory set
   happen under the stripe lock. Before, a set/remove/removeAll that finished during the disk read could be undone: memory kept the
   old value while the disk had the new one, or a removed value came back.
5. **Memory cost** = size of the stored (archived) value, so `memoryCache.costLimit` works for HJCommonCache entries (all entries had
   cost 0 before). Disk read → memory: the stored value size. Sync set: the value is archived once up front (the disk then stores that
   same data), so memory gets the exact cost and nothing is archived twice. Async set: archiving stays in the background. Memory gets
   the object at once with cost 0, then its archived size once stored, only if no other write of the key came in between (generation
   check).
7. The async read callback checks memory with `containsObjectForKey:` (no LRU bump) before it fills memory. It used to use `objectForKey:`.
6. **Coalesced async reads.** `objectForKey:withBlock:` requests for one key that misses memory share one disk read and one unarchive,
   if they have the same stripe snapshot. A request made after a write started never joins an older read. Every block is still
   called: the first on the reading thread, the others dispatched to the global queue. They all receive the same object instance, as
   memory hits already did.

## Main table (run C)

| benchmark | before: b91f046 (b91f046) | after: working tree | unit | before/after |
|---|---|---|---|---|
| all.small_image_bytes | 3569.000 | 3569.000 | B | 1.00x |
| common_64_async_reads_same_key_disk_reads | 64.000 | 1.000 | reads | 64.00x |
| common_64_async_reads_same_key_total | 7.120 | 0.689 | ms | 10.33x |
| common_async_set_500x4KB_call | 1.010 | 0.984 | us/op | 1.03x |
| common_async_set_500x4KB_total | 59.203 | 60.020 | ms | 0.99x |
| common_concurrent_mixed_4x2000_total | 146.431 | 144.757 | ms | 1.01x |
| common_disk_reads_during_writes_cached | 100.000 | 99.200 | % | 1.01x |
| common_disk_reads_during_writes_latency | 133.543 | 129.398 | us/op | 1.03x |
| common_get_disk_hit_4KB | 13.604 | 13.918 | us/op | 0.98x |
| common_get_memory_hit | 0.572 | 0.572 | us/op | 1.00x |
| common_memory_held_200x64KB_reads_costLimit_1MB | 12.500 | 0.938 | MB | 13.33x |
| common_set_4KB | 120.755 | 109.291 | us/op | 1.10x |
| decode_4000x3000_full_peak_mem | 90.906 | 91.000 | MB | 1.00x |
| decode_4000x3000_full_time | 186.170 | 184.823 | ms | 1.01x |
| decode_4000x3000_max400_peak_mem | 1.188 | 1.188 | MB | 1.00x |
| decode_4000x3000_max400_time | 137.362 | 118.889 | ms | 1.16x |
| disk_burst_2000x16KB_costLimit_1MB_peak_stored | 31.250 | 1.734 | MB | 18.02x |
| disk_burst_2000x16KB_costLimit_1MB_stored_after_300ms | 31.250 | 1.000 | MB | 31.25x |
| disk_burst_2000x16KB_costLimit_1MB_total | 439.452 | 440.754 | ms | 1.00x |
| disk_setValue_24KB_preferred_filename | 243.910 | 213.039 | us/op | 1.14x |
| disk_write_4KB_limits_set_not_reached | 104.008 | 70.254 | us/op | 1.48x |
| disk_write_4KB_no_limits | 107.679 | 72.861 | us/op | 1.48x |
| flush_10k_manifest_time | 1.742 | 1.848 | ms | 0.94x |
| getImageData_5MB_peak_mem | 0.031 | 0.000 | MB | inf |
| getImageData_5MB_time | 0.036 | 0.043 | ms | 0.84x |
| getVideoData_100MB_peak_mem | 0.000 | 0.000 | MB | 1.00x |
| getVideoData_100MB_time | 0.053 | 0.065 | ms | 0.82x |
| hj.contains_disk | 11.667 | 11.667 | us/op | 1.00x |
| hj.large_query_disk_async_100 | 113.023 | 113.523 | us/op | 1.00x |
| hj.large_query_disk_async_100_peak | 12.062 | 12.812 | MB | 0.94x |
| hj.large_query_disk_sync | 699.385 | 707.810 | us/op | 0.99x |
| hj.large_store_disk | 239.868 | 222.945 | us/op | 1.08x |
| hj.memory_hit_query | 587.221 | 592.021 | ns/op | 0.99x |
| hj.remove | 79.840 | 80.714 | us/op | 0.99x |
| hj.small_1000_on_disk | 24.207 | 24.207 | MB | 1.00x |
| hj.small_1000_on_disk_idle_4s | 4.645 | 4.645 | MB | 1.00x |
| hj.small_1000_wal | 20.562 | 20.562 | MB | 1.00x |
| hj.small_1000_wal_idle_4s | 0.000 | 0.000 | MB | 1.00x |
| hj.small_query_disk_sync | 227.894 | 232.067 | us/op | 0.98x |
| hj.small_reopen_close | 5.202 | 5.648 | ms | 0.92x |
| hj.small_reopen_first_query | 2.016 | 1.937 | ms | 1.04x |
| hj.small_reopen_open | 4.525 | 4.954 | ms | 0.91x |
| hj.small_store_disk | 89.511 | 89.671 | us/op | 1.00x |
| image_get_path | 12.838 | 13.600 | us/op | 0.94x |
| kv_file_count_size_10k | 0.047 | 0.056 | us/call | 0.84x |
| kv_file_parallel_read_4KB | 76.125 | 66.650 | ms/4000 | 1.14x |
| kv_file_read_100KB | 52.604 | 48.609 | us/op | 1.08x |
| kv_file_read_100KB_peak_mem | 0.125 | 0.125 | MB | 1.00x |
| kv_file_read_4KB | 38.241 | 35.925 | us/op | 1.06x |
| kv_file_trim_10k_to_5k | 581.177 | 564.437 | ms | 1.03x |
| kv_file_write_100KB | 279.988 | 244.152 | us/op | 1.15x |
| kv_file_write_4KB | 237.224 | 240.730 | us/op | 0.99x |
| kv_mixed_count_size_10k | 0.046 | 0.057 | us/call | 0.81x |
| kv_mixed_parallel_read_4KB | 124.900 | 126.868 | ms/4000 | 0.98x |
| kv_mixed_read_100KB | 49.840 | 57.602 | us/op | 0.87x |
| kv_mixed_read_100KB_peak_mem | 0.500 | 0.375 | MB | 1.33x |
| kv_mixed_read_4KB | 8.407 | 11.871 | us/op | 0.71x |
| kv_mixed_trim_10k_to_5k | 22.516 | 20.845 | ms | 1.08x |
| kv_mixed_write_100KB | 374.623 | 314.263 | us/op | 1.19x |
| kv_mixed_write_4KB | 92.512 | 83.483 | us/op | 1.11x |
| kv_open_10k | 0.665 | 0.703 | ms | 0.95x |
| kv_open_10k_first_read | 0.035 | 0.038 | ms | 0.92x |
| kv_open_10k_first_totals | 1.624 | 1.609 | ms | 1.01x |
| kv_sqlite_count_size_10k | 0.045 | 0.056 | us/call | 0.80x |
| kv_sqlite_parallel_read_4KB | 98.338 | 110.859 | ms/4000 | 0.89x |
| kv_sqlite_read_100KB | 194.562 | 149.021 | us/op | 1.31x |
| kv_sqlite_read_100KB_peak_mem | 0.734 | 0.734 | MB | 1.00x |
| kv_sqlite_read_4KB | 8.457 | 11.957 | us/op | 0.71x |
| kv_sqlite_trim_10k_to_5k | 22.305 | 18.207 | ms | 1.23x |
| kv_sqlite_write_100KB | 586.003 | 619.237 | us/op | 0.95x |
| kv_sqlite_write_4KB | 89.566 | 105.871 | us/op | 0.85x |
| mem_concurrent_mixed_4x100k_total | 111.036 | 112.534 | ms | 0.99x |
| mem_get_during_2MB_overwrite_p50 | 0.417 | 0.375 | us | 1.11x |
| mem_get_during_2MB_overwrite_p99 | 1.083 | 1.208 | us | 0.90x |
| mem_get_during_2MB_overwrite_p999 | 5.792 | 5.042 | us | 1.15x |
| mem_get_during_writes_over_cost_limit_p50 | 0.083 | 0.083 | us | 1.00x |
| mem_get_during_writes_over_cost_limit_p99 | 13.667 | 13.583 | us | 1.01x |
| mem_get_during_writes_over_cost_limit_p999 | 22.792 | 22.458 | us | 1.01x |
| mem_get_hit | 0.115 | 0.113 | us/op | 1.02x |
| mem_idle_autotrim_200caches_2s_cpu | 197.728 | 181.621 | ms | 1.09x |
| mem_set_new_key | 0.253 | 0.252 | us/op | 1.00x |
| mem_sustained_10k_sets_over_cost_limit_peak | 0.000 | 0.000 | MB | 1.00x |
| mem_sustained_10k_sets_over_cost_limit_peak_cached | 4.125 | 4.125 | MB | 1.00x |
| mem_sustained_10k_sets_over_cost_limit_total | 60.155 | 67.634 | ms | 0.89x |
| mem_trimToCost_5k_to_2_5k | 0.310 | 0.301 | ms | 1.03x |
| mem_trimToCount_10k_to_5k | 0.390 | 0.382 | ms | 1.02x |
| parallel_reads_1600x100KB_total | 18.538 | 18.838 | ms | 0.98x |
| read_20MB_object_peak_mem | 0.000 | 0.000 | MB | 1.00x |
| read_20MB_object_time | 0.067 | 0.078 | ms | 0.86x |
| read_4KB_direct | 8.458 | 8.426 | us/op | 1.00x |
| read_4KB_resource | 8.513 | 8.450 | us/op | 1.01x |
| read_during_64MB_write_max | 0.953 | 0.986 | ms | 0.97x |
| read_during_64MB_write_p50 | 0.003 | 0.003 | ms | 1.00x |
| read_during_64MB_write_p99 | 0.003 | 0.003 | ms | 1.00x |
| read_during_flush_max | 0.062 | 0.068 | ms | 0.91x |
| read_during_remove_max | 1.013 | 1.133 | ms | 0.89x |
| read_during_remove_p99 | 0.503 | 0.461 | ms | 1.09x |
| read_hit_100KB | 36.119 | 36.399 | us/op | 0.99x |
| read_hit_4KB | 10.020 | 10.100 | us/op | 0.99x |
| read_image_disk_direct | 277.220 | 278.179 | us/op | 1.00x |
| read_image_disk_resource | 277.273 | 275.927 | us/op | 1.00x |
| remove_1000_total | 232.171 | 230.714 | ms | 1.01x |
| res_open_bucket | 3.582 | 3.874 | ms | 0.92x |
| res_recognize_data | 220.948 | 214.021 | ns/op | 1.03x |
| res_recognize_file | 22.881 | 22.446 | us/op | 1.02x |
| res_types_for_key_4_buckets | 7.847 | 7.731 | us/op | 1.02x |
| sd.contains_disk | 17.842 | 18.119 | us/op | 0.98x |
| sd.large_query_disk_async_100 | 750.156 | 751.117 | us/op | 1.00x |
| sd.large_query_disk_async_100_peak | 0.281 | 0.266 | MB | 1.06x |
| sd.large_query_disk_sync | 749.469 | 752.874 | us/op | 1.00x |
| sd.large_store_disk | 189.692 | 190.539 | us/op | 1.00x |
| sd.memory_hit_query | 705.354 | 699.875 | ns/op | 1.01x |
| sd.remove | 113.843 | 111.463 | us/op | 1.02x |
| sd.small_1000_on_disk | 3.906 | 3.906 | MB | 1.00x |
| sd.small_1000_on_disk_idle_4s | 3.906 | 3.906 | MB | 1.00x |
| sd.small_1000_wal | 0.000 | 0.000 | MB | 1.00x |
| sd.small_1000_wal_idle_4s | 0.000 | 0.000 | MB | 1.00x |
| sd.small_query_disk_sync | 290.941 | 291.450 | us/op | 1.00x |
| sd.small_reopen_close | 0.126 | 0.119 | ms | 1.06x |
| sd.small_reopen_first_query | 2.933 | 2.758 | ms | 1.06x |
| sd.small_reopen_open | 1.121 | 1.035 | ms | 1.08x |
| sd.small_store_disk | 198.246 | 191.865 | us/op | 1.03x |
| sd_common_query_data_async_100KB | 16.923 | 16.351 | us/op | 1.03x |
| sd_common_query_disk_sync_200KB | 713.200 | 711.220 | us/op | 1.00x |
| sd_common_query_while_encoding_max | 3.077 | 2.941 | ms | 1.05x |
| sd_common_query_while_encoding_p50 | 2.002 | 1.962 | ms | 1.02x |
| sd_common_store_10_encoded_512px_total | 200.667 | 201.007 | ms | 1.00x |
| sd_common_store_disk_200KB | 207.278 | 247.430 | us/op | 0.84x |
| sd_disk_dataForKey_1MB | 102.896 | 108.269 | us/op | 0.95x |
| sd_disk_dataForKey_1MB_peak | 0.000 | 0.000 | MB | 1.00x |
| sd_disk_setData_1MB | 312.837 | 238.625 | us/op | 1.31x |
| sd_disk_setExtendedData_5MB | 0.017 | 0.017 | ms/op | 1.00x |
| sdhj.contains_disk | 2.564 | 2.609 | us/op | 0.98x |
| sdhj.large_query_disk_async_100 | 713.575 | 711.452 | us/op | 1.00x |
| sdhj.large_query_disk_async_100_peak | 0.312 | 0.312 | MB | 1.00x |
| sdhj.large_query_disk_sync | 719.312 | 711.659 | us/op | 1.01x |
| sdhj.large_store_disk | 237.674 | 216.595 | us/op | 1.10x |
| sdhj.memory_hit_query | 618.796 | 620.079 | ns/op | 1.00x |
| sdhj.remove | 191.639 | 191.781 | us/op | 1.00x |
| sdhj.small_1000_on_disk | 17.020 | 17.008 | MB | 1.00x |
| sdhj.small_1000_on_disk_idle_4s | 4.156 | 4.156 | MB | 1.00x |
| sdhj.small_1000_wal | 12.926 | 12.914 | MB | 1.00x |
| sdhj.small_1000_wal_idle_4s | 0.000 | 0.000 | MB | 1.00x |
| sdhj.small_query_disk_sync | 259.884 | 260.986 | us/op | 1.00x |
| sdhj.small_reopen_close | 5.925 | 5.362 | ms | 1.10x |
| sdhj.small_reopen_first_query | 1.344 | 2.008 | ms | 0.67x |
| sdhj.small_reopen_open | 4.143 | 3.908 | ms | 1.06x |
| sdhj.small_store_disk | 231.743 | 227.370 | us/op | 1.02x |
| setVideoWithPath_100MB_peak_mem | 0.000 | 0.000 | MB | 1.00x |
| setVideoWithPath_100MB_time | 0.645 | 0.672 | ms | 0.96x |
| sha256_filename | 1.955 | 1.421 | us/op | 1.38x |
| store_video_50MB_direct | 0.522 | 0.433 | ms | 1.21x |
| store_video_50MB_direct_peak | 0.016 | 0.016 | MB | 1.00x |
| store_video_50MB_resource | 0.567 | 0.652 | ms | 0.87x |
| store_video_50MB_resource_peak | 0.000 | 0.000 | MB | 1.00x |
| totalCost_10k_entries | 0.020 | 0.025 | us/call | 0.80x |
| trim_10k_to_5k | 20.502 | 21.021 | ms | 0.98x |
| write_100KB | 256.977 | 235.090 | us/op | 1.09x |
| write_image_100KB_direct | 212.303 | 195.141 | us/op | 1.09x |
| write_image_100KB_resource | 223.664 | 224.706 | us/op | 1.00x |

`kv_inline_*` rows are n/a on both sides (that storage type no longer exists) and are left out.

## Cross-run ratios (before/after) for the rows that matter

A: first full run, before follow-up 2 (trim dispatched at once). B: full run under load average 76→16 (discarded as a measurement).
C: main table above (load 16→55).

| benchmark | A | B | C |
|---|---|---|---|
| common_64_async_reads_same_key_disk_reads | 64.00x | 64.00x | 64.00x |
| common_64_async_reads_same_key_total | 5.91x | 9.61x | 10.33x |
| common_async_set_500x4KB_call | 1.00x | 1.03x | 1.03x |
| common_async_set_500x4KB_total | 0.95x | 0.92x | 0.99x |
| common_concurrent_mixed_4x2000_total | 1.12x | 0.97x | 1.01x |
| common_disk_reads_during_writes_cached | 1.02x | 1.03x | 1.01x |
| common_disk_reads_during_writes_latency | 1.20x | 0.69x | 1.03x |
| common_get_disk_hit_4KB | 1.08x | 1.02x | 0.98x |
| common_get_memory_hit | 0.99x | 1.02x | 1.00x |
| common_memory_held_200x64KB_reads_costLimit_1MB | 13.33x | 13.33x | 13.33x |
| common_set_4KB | 0.88x | 1.02x | 1.10x |
| decode_4000x3000_full_time | 1.04x | 0.87x | 1.01x |
| disk_burst_2000x16KB_costLimit_1MB_peak_stored | 30.76x | 18.69x | 18.02x |
| disk_burst_2000x16KB_costLimit_1MB_stored_after_300ms | 31.25x | 31.25x | 31.25x |
| disk_burst_2000x16KB_costLimit_1MB_total | 0.83x | 0.63x | 1.00x |
| disk_setValue_24KB_preferred_filename | 1.06x | 0.92x | 1.14x |
| disk_write_4KB_limits_set_not_reached | 1.70x | 0.67x | 1.48x |
| disk_write_4KB_no_limits | 1.66x | 0.64x | 1.48x |
| flush_10k_manifest_time | 1.06x | 0.61x | 0.94x |
| kv_file_count_size_10k | 1.14x | 1.06x | 0.84x |
| kv_mixed_count_size_10k | 1.06x | 1.53x | 0.81x |
| kv_mixed_read_4KB | 1.39x | 0.93x | 0.71x |
| kv_sqlite_count_size_10k | 1.06x | 1.04x | 0.80x |
| kv_sqlite_read_4KB | 1.16x | 0.89x | 0.71x |
| mem_sustained_10k_sets_over_cost_limit_total | 1.22x | 0.65x | 0.89x |
| read_hit_100KB | 1.06x | 0.97x | 0.99x |
| read_hit_4KB | 1.06x | 0.94x | 0.99x |
| totalCost_10k_entries | 1.22x | 0.83x | 0.80x |
| trim_10k_to_5k | 1.01x | 0.89x | 0.98x |
| write_100KB | 1.03x | 1.06x | 1.09x |

Targeted runs (`HJ_BENCH_ONLY=...`, same script):
- `common_set_4KB` (+ `write_100KB`), 5 rounds: 99.1 → 97.1 us/op (1.02x); write_100KB 0.97x. The 0.88x in run A was noise.
- D01 with the trim dispatched at once, 3 rounds: 281 → 482 ms (0.58x). With the 5 ms delay, 2 rounds: 300 → 352 ms (0.85x), peak 1.9 MB.

## Reading the numbers

- **64 concurrent async reads of one key** (memory miss): 64 → **1** disk read + unarchive in every run; time to the last callback
  6.3–7.5 → 0.68–0.94 ms per round (**5.9–10.3x**).
- **memoryCache.costLimit now applies**: 200 × 64 KB disk reads with a 1 MB memory costLimit used to leave 12.5 MB in memory (all
  costs were 0). Now 0.94 MB (**13.3x**).
- **Disk stays near costLimit during a burst**: 2000 × 16 KB writes with costLimit 1 MB peaked at 31.25 MB of stored values before
  (nothing trimmed until the 60 s auto trim). Now the peak is 1.7–2.0 MB, and 1.0 MB 300 ms after the burst (**18–31x**).
- **Write time of that burst: the cost of applying the limit.** The trims now delete during the burst, which before happened only at the
  next auto trim. Run C: 439 → 441 ms (1.00x). Targeted runs: 0.85x. Run A (no 5 ms delay): 0.83x. Expect up to ~15% more write time
  while a cache writes over its limit. Writes under the limit or without limits: `disk_write_4KB_limits_set_not_reached` is level with
  `disk_write_4KB_no_limits` in every run, so the post-write check (two O(1) lock reads) is not measurable at ~70–110 us per write.
  The absolute values of those two rows swing between ~65 and ~110 us on *both* sides from round to round (simulator disk), which is
  why their ratio flips (1.66x / 0.64x / 1.48x).
- **Consistency cost**: `common_disk_reads_during_writes_cached`. While another thread writes other keys, 97–99.2% of disk reads still
  go to memory (100% before). The rest share a stripe with a concurrent write and skip the memory fill; the next read goes to disk
  again. Latency of those reads is level (1.20x / 0.69x / 1.03x, noise). Memory hits, disk hits, sync/async set and mixed concurrency
  are within ±10% and move both ways across runs.
- `totalCost_10k_entries` / `kv_*_count_size_10k` (≈ 0.05 us/call) read 0.80–0.84x in run C and 1.06–1.22x in run A. The change
  there only removes a clamp; a 10 ns difference is lock timing noise.

## Tests

- HJCacheDemoTests: **197 tests, 0 failures** (178 before + 19 new).
- Thread Sanitizer on HJDiskCacheTests + HJCommonCacheTests + HJKVStorageTests + HJMemoryCacheTests (115 tests): no reports;
  HJCommonCacheTests also ran 10 iterations under TSan (220 runs): clean. Two pre-existing tests used `dispatch_apply`, which TSan
  reports as a false race on block captures (also at b91f046). They now use a shared `HJTestConcurrently` helper (`dispatch_group_async`).
- New tests, run against b91f046's library: 34 assertion failures, all in the new tests. They all pass after:
  - 64-bit: 3 × 1 GB sparse files (no disk used) → totalCost 3 GB, trimToCost 2.5 GB; HJKVStorage sizes of 3 and 5 GB survive a reopen.
  - trim after write: cost and count limits, `_setValue`/`_setFileAtPath` paths, the pending flag does not stick, 4 concurrent writers
    end under the limit with consistent totals.
  - consistency (deterministic: the disk read is held in customUnarchiveBlock while the write completes): a sync get vs set / remove /
    removeAll, an async get vs remove / set, and a read during an in-progress async set (held in customArchiveBlock) never leave a
    stale value in memory. A random stress test (6 threads, set/remove/evict/get) checks memory == disk once quiet. That test also
    passed at b91f046 (the race window is too small to hit at random); the deterministic tests are the ones that fail there.
  - cost: sync set, sync/async disk reads and async set give the archived size, and memory costLimit holds.
  - coalescing: 50 overlapping async reads → 1 unarchive; a read issued after a remove does not get the older read's value;
    8 threads × 4 keys, every block called exactly once with the right value.

## Trade-offs and caveats

- Burst writes over a disk limit pay for the deletions as they happen: up to ~15% more write time in the targeted runs, in exchange
  for staying within ~1 MB of a 1 MB limit instead of 31×. The 5 ms delay sets the overshoot: about the bytes written in 5 ms.
- A read that overlaps a write to a key of the same stripe (1/64 of keys) does not fill memory. That costs a later disk read, never a
  wrong value. Correctness comes first.
- Coalesced async readers receive the same object instance. Memory hits already did, so mutating a returned object was already shared state.
- Async set: until the value is stored, its memory entry has cost 0.
- Not changed (pre-existing): mixing an async set and a later sync set of the same key can still leave memory and disk with different
  winners (the async disk write lands later). The SDWebImage bridge category (`HJCommonCache+SDAdditions`) writes to memory/disk
  directly and does not take part in the generation check.
- API: `HJKVStorageItem.size` and the HJKVStorage size methods are now `int64_t`. ObjC callers compile unchanged. Swift callers see
  `Int64` instead of `Int32`. `removeItemsToFitSize:INT_MAX` now means a 2 GB limit, not "no limit" (use INT64_MAX).
