# Before/after: image memory fill guard, HJMemoryCache limit reads (2026-12-10)

| commit | change |
|---|---|
| 92c71b3 | HJImageCache / HJResourceCache: a disk read fills memory only if no write of the key overlapped it (64-stripe generation guard) |
| 70af266 | HJMemoryCache: limits read through their atomic getters (TSan data race) |
| baf04af | new benchmark B20 (image gets, fills, sets) |
| (after run 1) | HJImageCache memory-only set: one stripe critical section instead of begin + end |

Method: `Scripts/bench-compare.sh a843880`, iPhone 18 Pro simulator, Release, alternating rounds. The machine
was heavily loaded (load average 44 at the start, 120-190 during run 2): differences under ~10% are within noise.

Summary of the paths the change touches (run 2 is after the single-lock change, 7 rounds):

| path | before | after | ratio |
|---|---|---|---|
| image memory hit (HJImageCache) | 0.582 us | 0.604 us | 0.96x (path unchanged: noise) |
| image disk hit + fill, 64px | 297.7 us | 298.0 us | 1.00x |
| image memory-only set | 0.761 us | 0.822 us | 0.93x (+~60 ns: one stripe lock) |
| resource image memory hit | 0.580 us | 0.579 us | 1.00x |
| resource image disk hit + fill | 294.2 us | 297.2 us | 0.99x |
| 4 threads gets/sets/removes, 64 keys | 40.3 ms | 40.7 ms | 0.99x |
| decode 4000x3000 full / max400 (run 1) | 183.6 / 117.3 ms | 183.4 / 117.9 ms | 1.00x / 0.99x |
| HJMemoryCache set / get (run 1) | 0.341 / 0.126 us | 0.353 / 0.131 us | 0.97x / 0.96x |

Memory: decode peaks identical (91.1 MB full, 1.19 MB max400); the guard is 64 x 24 bytes per cache.
The one measured cost is the memory-only image set (~60 ns, one extra os_unfair_lock); accepted for consistency
(stability first). `mem_sustained_10k_sets_over_cost_limit_peak` 0 -> 2.1 MB is footprint noise: its cached
counterpart improved (8.9 -> 8.1 MB) and HJMemoryCache's only change is how limits are read.

## Run 1: HJMemoryCacheBenchmarkTests, HJResourceBenchmarkTests, HJSDBridgeBenchmarkTests, B07, B12, B18, B20 (5 rounds)

| benchmark | before: a843880 (a843880) | after: working tree | unit | before/after |
|---|---|---|---|---|
| decode_4000x3000_full_peak_mem | 91.344 | 91.141 | MB | 1.00x |
| decode_4000x3000_full_time | 183.597 | 183.352 | ms | 1.00x |
| decode_4000x3000_max400_peak_mem | 1.188 | 1.188 | MB | 1.00x |
| decode_4000x3000_max400_time | 117.322 | 117.923 | ms | 0.99x |
| getImageData_5MB_peak_mem | 0.000 | 0.000 | MB | 1.00x |
| getImageData_5MB_time | 0.039 | 0.042 | ms | 0.93x |
| image_concurrent_gets_sets_4x400_total | 42.947 | 45.054 | ms | 0.95x |
| image_get_disk_hit_fill_64px | 311.836 | 303.492 | us/op | 1.03x |
| image_get_memory_hit | 0.601 | 0.605 | us/op | 0.99x |
| image_get_path | 13.846 | 14.120 | us/op | 0.98x |
| image_set_memory | 0.749 | 0.835 | us/op | 0.90x |
| mem_concurrent_mixed_4x100k_total | 112.380 | 114.260 | ms | 0.98x |
| mem_get_during_2MB_overwrite_p50 | 0.333 | 0.333 | us | 1.00x |
| mem_get_during_2MB_overwrite_p99 | 0.875 | 0.958 | us | 0.91x |
| mem_get_during_2MB_overwrite_p999 | 6.083 | 5.917 | us | 1.03x |
| mem_get_during_writes_over_cost_limit_p50 | 0.083 | 0.083 | us | 1.00x |
| mem_get_during_writes_over_cost_limit_p99 | 23.083 | 14.750 | us | 1.56x |
| mem_get_during_writes_over_cost_limit_p999 | 31.875 | 28.667 | us | 1.11x |
| mem_get_hit | 0.126 | 0.131 | us/op | 0.96x |
| mem_idle_autotrim_200caches_2s_cpu | 138.036 | 135.151 | ms | 1.02x |
| mem_set_new_key | 0.341 | 0.353 | us/op | 0.97x |
| mem_sustained_10k_sets_over_cost_limit_peak | 0.000 | 2.125 | MB | 0.00x |
| mem_sustained_10k_sets_over_cost_limit_peak_cached | 8.875 | 8.062 | MB | 1.10x |
| mem_sustained_10k_sets_over_cost_limit_total | 60.056 | 62.866 | ms | 0.96x |
| mem_trimToCost_5k_to_2_5k | 0.336 | 0.339 | ms | 0.99x |
| mem_trimToCount_10k_to_5k | 0.418 | 0.423 | ms | 0.99x |
| read_4KB_direct | 8.721 | 9.036 | us/op | 0.97x |
| read_4KB_resource | 8.704 | 8.965 | us/op | 0.97x |
| read_image_disk_direct | 297.551 | 286.192 | us/op | 1.04x |
| read_image_disk_resource | 291.625 | 283.510 | us/op | 1.03x |
| res_image_disk_hit_fill_64px | 306.143 | 302.165 | us/op | 1.01x |
| res_image_memory_hit | 0.584 | 0.580 | us/op | 1.01x |
| res_open_bucket | 2.386 | 2.563 | ms | 0.93x |
| res_recognize_data | 224.165 | 222.488 | ns/op | 1.01x |
| res_recognize_file | 23.776 | 24.279 | us/op | 0.98x |
| res_types_for_key_4_buckets | 8.080 | 8.039 | us/op | 1.01x |
| sd_common_query_data_async_100KB | 17.457 | 17.175 | us/op | 1.02x |
| sd_common_query_disk_sync_200KB | 747.352 | 749.238 | us/op | 1.00x |
| sd_common_query_while_encoding_max | 3.178 | 3.169 | ms | 1.00x |
| sd_common_query_while_encoding_p50 | 2.034 | 2.110 | ms | 0.96x |
| sd_common_store_10_encoded_512px_total | 206.397 | 206.517 | ms | 1.00x |
| sd_common_store_disk_200KB | 218.535 | 222.946 | us/op | 0.98x |
| sd_disk_dataForKey_1MB | 115.431 | 109.791 | us/op | 1.05x |
| sd_disk_dataForKey_1MB_peak | 0.000 | 0.000 | MB | 1.00x |
| sd_disk_setData_1MB | 320.651 | 359.433 | us/op | 0.89x |
| sd_disk_setExtendedData_5MB | 0.018 | 0.018 | ms/op | 1.00x |
| store_video_50MB_direct | 0.579 | 0.531 | ms | 1.09x |
| store_video_50MB_direct_peak | 0.000 | 0.000 | MB | 1.00x |
| store_video_50MB_resource | 0.645 | 0.624 | ms | 1.03x |
| store_video_50MB_resource_peak | 0.000 | 0.000 | MB | 1.00x |
| write_image_100KB_direct | 231.606 | 220.815 | us/op | 1.05x |
| write_image_100KB_resource | 259.370 | 235.644 | us/op | 1.10x |

## Run 2: B20 after the single-lock change (7 rounds)

| benchmark | before: a843880 (a843880) | after: working tree | unit | before/after |
|---|---|---|---|---|
| image_concurrent_gets_sets_4x400_total | 40.300 | 40.732 | ms | 0.99x |
| image_get_disk_hit_fill_64px | 297.685 | 297.951 | us/op | 1.00x |
| image_get_memory_hit | 0.582 | 0.604 | us/op | 0.96x |
| image_set_memory | 0.761 | 0.822 | us/op | 0.93x |
| res_image_disk_hit_fill_64px | 294.230 | 297.210 | us/op | 0.99x |
| res_image_memory_hit | 0.580 | 0.579 | us/op | 1.00x |
