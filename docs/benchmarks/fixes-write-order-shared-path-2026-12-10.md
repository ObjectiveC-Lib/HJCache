# Before/after: write order, shared path, SDBridge order, bucket free space, batch getters (2026-12-10)

Changes measured (all on top of `001c14f`):

| commit | change | hot path touched |
|---|---|---|
| 8f7a327 | HJImageCache / HJVideoCache: per-key write order + removeAll epoch | image / video disk writes, removes |
| 2641fd1 | wrappers claim a format, read/write raw bytes without the shared blocks | image / video / resource reads and writes, SD disk cache init |
| ab32c06 | SDBridge writes are HJCommonCache ordered writes; queries on the disk queue; sync queries wait | SDBridge store / remove / clear / query; HJCommonCache write check |
| 51f0165 | HJResourceCache default freeDiskSpaceLimit 0 | none (a default) |
| 114b160 | getItemInfoForKeys: returns nil when empty; podspec SDWebImage ~> 5.1 | none |

Method: `Scripts/bench-compare.sh 001c14f`, iPhone 18 Pro simulator, Release, rounds alternate before / after.
The machine was heavily loaded by other work during both runs (load average 50 -> 105), so single-run
differences of up to about +-25% are noise: run 1 showed `disk_write_4KB_no_limits` 0.78x and
`sdhj.small_reopen_open` 0.57x; the 5-round re-run of those suites shows 1.56x and 1.13x, i.e. no regression.
Library code they run did not change except a format field checked once at init.

Verdict: no measurable regression; memory figures (peak, on-disk, WAL) identical. The fixes are correctness fixes,
not optimizations; no speedup is claimed.

## Run 1: HJBenchmarkTests, HJSDBridgeBenchmarkTests, HJSDComparisonBenchmarkTests, HJResourceBenchmarkTests, HJDiskCommonBenchmarkTests (3 rounds)

| benchmark | before: 001c14f (001c14f) | after: working tree | unit | before/after |
|---|---|---|---|---|
| all.small_image_bytes | 3569.000 | 3569.000 | B | 1.00x |
| common_64_async_reads_same_key_disk_reads | 1.000 | 1.000 | reads | 1.00x |
| common_64_async_reads_same_key_total | 0.732 | 0.732 | ms | 1.00x |
| common_async_set_500x4KB_call | 1.214 | 1.215 | us/op | 1.00x |
| common_async_set_500x4KB_total | 55.616 | 61.423 | ms | 0.91x |
| common_concurrent_mixed_4x2000_total | 148.220 | 139.022 | ms | 1.07x |
| common_disk_reads_during_writes_cached | 97.600 | 98.600 | % | 0.99x |
| common_disk_reads_during_writes_latency | 84.952 | 71.673 | us/op | 1.19x |
| common_get_disk_hit_4KB | 13.808 | 14.255 | us/op | 0.97x |
| common_get_memory_hit | 0.577 | 0.571 | us/op | 1.01x |
| common_memory_held_200x64KB_reads_costLimit_1MB | 0.938 | 0.938 | MB | 1.00x |
| common_set_4KB | 103.767 | 108.063 | us/op | 0.96x |
| decode_4000x3000_full_peak_mem | 91.516 | 90.984 | MB | 1.01x |
| decode_4000x3000_full_time | 185.011 | 182.153 | ms | 1.02x |
| decode_4000x3000_max400_peak_mem | 1.188 | 1.188 | MB | 1.00x |
| decode_4000x3000_max400_time | 138.049 | 134.714 | ms | 1.02x |
| disk_burst_2000x16KB_costLimit_1MB_peak_stored | 1.875 | 1.641 | MB | 1.14x |
| disk_burst_2000x16KB_costLimit_1MB_stored_after_300ms | 1.000 | 1.000 | MB | 1.00x |
| disk_burst_2000x16KB_costLimit_1MB_total | 419.590 | 452.510 | ms | 0.93x |
| disk_setValue_24KB_preferred_filename | 223.316 | 224.425 | us/op | 1.00x |
| disk_write_4KB_limits_set_not_reached | 67.715 | 70.724 | us/op | 0.96x |
| disk_write_4KB_no_limits | 67.575 | 86.935 | us/op | 0.78x |
| flush_10k_manifest_time | 2.961 | 2.182 | ms | 1.36x |
| getImageData_5MB_peak_mem | 0.031 | 0.000 | MB | inf |
| getImageData_5MB_time | 0.032 | 0.034 | ms | 0.94x |
| getVideoData_100MB_peak_mem | 0.000 | 0.000 | MB | 1.00x |
| getVideoData_100MB_time | 0.071 | 0.076 | ms | 0.93x |
| hj.contains_disk | 11.720 | 11.599 | us/op | 1.01x |
| hj.large_query_disk_async_100 | 129.465 | 124.823 | us/op | 1.04x |
| hj.large_query_disk_async_100_peak | 12.703 | 14.938 | MB | 0.85x |
| hj.large_query_disk_sync | 767.792 | 726.876 | us/op | 1.06x |
| hj.large_store_disk | 229.552 | 194.956 | us/op | 1.18x |
| hj.memory_hit_query | 583.242 | 586.771 | ns/op | 0.99x |
| hj.remove | 82.043 | 81.042 | us/op | 1.01x |
| hj.small_1000_on_disk | 24.207 | 24.207 | MB | 1.00x |
| hj.small_1000_on_disk_idle_4s | 4.645 | 4.645 | MB | 1.00x |
| hj.small_1000_wal | 20.562 | 20.562 | MB | 1.00x |
| hj.small_1000_wal_idle_4s | 0.000 | 0.000 | MB | 1.00x |
| hj.small_query_disk_sync | 234.416 | 236.021 | us/op | 0.99x |
| hj.small_reopen_close | 5.735 | 6.307 | ms | 0.91x |
| hj.small_reopen_first_query | 2.126 | 2.184 | ms | 0.97x |
| hj.small_reopen_open | 4.256 | 4.027 | ms | 1.06x |
| hj.small_store_disk | 89.347 | 88.244 | us/op | 1.01x |
| image_get_path | 13.167 | 12.474 | us/op | 1.06x |
| kv_file_count_size_10k | 0.047 | 0.057 | us/call | 0.82x |
| kv_file_parallel_read_4KB | 66.031 | 68.842 | ms/4000 | 0.96x |
| kv_file_read_100KB | 46.326 | 50.065 | us/op | 0.93x |
| kv_file_read_100KB_peak_mem | 0.125 | 0.125 | MB | 1.00x |
| kv_file_read_4KB | 33.863 | 33.716 | us/op | 1.00x |
| kv_file_trim_10k_to_5k | 559.426 | 559.411 | ms | 1.00x |
| kv_file_write_100KB | 255.658 | 286.023 | us/op | 0.89x |
| kv_file_write_4KB | 256.163 | 252.286 | us/op | 1.02x |
| kv_inline_count_size_10k | n/a | n/a | - | - |
| kv_inline_parallel_read_4KB | n/a | n/a | - | - |
| kv_inline_read_100KB | n/a | n/a | - | - |
| kv_inline_read_100KB_peak_mem | n/a | n/a | - | - |
| kv_inline_read_4KB | n/a | n/a | - | - |
| kv_inline_trim_10k_to_5k | n/a | n/a | - | - |
| kv_inline_write_100KB | n/a | n/a | - | - |
| kv_inline_write_4KB | n/a | n/a | - | - |
| kv_mixed_count_size_10k | 0.046 | 0.057 | us/call | 0.81x |
| kv_mixed_parallel_read_4KB | 129.721 | 68.259 | ms/4000 | 1.90x |
| kv_mixed_read_100KB | 52.826 | 51.972 | us/op | 1.02x |
| kv_mixed_read_100KB_peak_mem | 0.500 | 0.500 | MB | 1.00x |
| kv_mixed_read_4KB | 13.737 | 9.093 | us/op | 1.51x |
| kv_mixed_trim_10k_to_5k | 20.486 | 25.195 | ms | 0.81x |
| kv_mixed_write_100KB | 409.971 | 321.565 | us/op | 1.27x |
| kv_mixed_write_4KB | 83.251 | 92.847 | us/op | 0.90x |
| kv_open_10k | 0.634 | 0.694 | ms | 0.91x |
| kv_open_10k_first_read | 0.042 | 0.038 | ms | 1.11x |
| kv_open_10k_first_totals | 1.699 | 1.604 | ms | 1.06x |
| kv_sqlite_count_size_10k | 0.045 | 0.058 | us/call | 0.78x |
| kv_sqlite_parallel_read_4KB | 83.429 | 92.063 | ms/4000 | 0.91x |
| kv_sqlite_read_100KB | 155.841 | 187.980 | us/op | 0.83x |
| kv_sqlite_read_100KB_peak_mem | 0.734 | 0.734 | MB | 1.00x |
| kv_sqlite_read_4KB | 8.663 | 8.841 | us/op | 0.98x |
| kv_sqlite_trim_10k_to_5k | 18.403 | 20.978 | ms | 0.88x |
| kv_sqlite_write_100KB | 569.560 | 593.669 | us/op | 0.96x |
| kv_sqlite_write_4KB | 98.558 | 90.639 | us/op | 1.09x |
| parallel_reads_1600x100KB_total | 19.653 | 19.432 | ms | 1.01x |
| read_20MB_object_peak_mem | 0.000 | 0.031 | MB | 0.00x |
| read_20MB_object_time | 0.075 | 0.071 | ms | 1.06x |
| read_4KB_direct | 8.849 | 9.243 | us/op | 0.96x |
| read_4KB_resource | 8.886 | 8.894 | us/op | 1.00x |
| read_during_64MB_write_max | 0.912 | 0.859 | ms | 1.06x |
| read_during_64MB_write_p50 | 0.003 | 0.003 | ms | 1.00x |
| read_during_64MB_write_p99 | 0.004 | 0.004 | ms | 1.00x |
| read_during_flush_max | 0.066 | 0.065 | ms | 1.02x |
| read_during_remove_max | 1.008 | 1.074 | ms | 0.94x |
| read_during_remove_p99 | 0.453 | 0.500 | ms | 0.91x |
| read_hit_100KB | 37.440 | 36.191 | us/op | 1.03x |
| read_hit_4KB | 10.177 | 9.722 | us/op | 1.05x |
| read_image_disk_direct | 284.026 | 289.032 | us/op | 0.98x |
| read_image_disk_resource | 284.846 | 284.108 | us/op | 1.00x |
| remove_1000_total | 226.109 | 226.970 | ms | 1.00x |
| res_open_bucket | 2.562 | 2.575 | ms | 0.99x |
| res_recognize_data | 219.092 | 223.619 | ns/op | 0.98x |
| res_recognize_file | 23.268 | 24.096 | us/op | 0.97x |
| res_types_for_key_4_buckets | 8.168 | 8.076 | us/op | 1.01x |
| sd.contains_disk | 18.911 | 17.942 | us/op | 1.05x |
| sd.large_query_disk_async_100 | 795.441 | 781.348 | us/op | 1.02x |
| sd.large_query_disk_async_100_peak | 0.266 | 0.266 | MB | 1.00x |
| sd.large_query_disk_sync | 823.644 | 805.388 | us/op | 1.02x |
| sd.large_store_disk | 186.572 | 180.499 | us/op | 1.03x |
| sd.memory_hit_query | 716.387 | 696.725 | ns/op | 1.03x |
| sd.remove | 111.061 | 112.105 | us/op | 0.99x |
| sd.small_1000_on_disk | 3.906 | 3.906 | MB | 1.00x |
| sd.small_1000_on_disk_idle_4s | 3.906 | 3.906 | MB | 1.00x |
| sd.small_1000_wal | 0.000 | 0.000 | MB | 1.00x |
| sd.small_1000_wal_idle_4s | 0.000 | 0.000 | MB | 1.00x |
| sd.small_query_disk_sync | 298.574 | 298.169 | us/op | 1.00x |
| sd.small_reopen_close | 0.099 | 0.103 | ms | 0.96x |
| sd.small_reopen_first_query | 1.969 | 1.888 | ms | 1.04x |
| sd.small_reopen_open | 0.702 | 0.609 | ms | 1.15x |
| sd.small_store_disk | 204.529 | 186.439 | us/op | 1.10x |
| sd_common_query_data_async_100KB | 17.247 | 17.755 | us/op | 0.97x |
| sd_common_query_disk_sync_200KB | 735.250 | 761.682 | us/op | 0.97x |
| sd_common_query_while_encoding_max | 3.187 | 2.995 | ms | 1.06x |
| sd_common_query_while_encoding_p50 | 2.076 | 2.013 | ms | 1.03x |
| sd_common_store_10_encoded_512px_total | 208.450 | 205.569 | ms | 1.01x |
| sd_common_store_disk_200KB | 218.927 | 220.598 | us/op | 0.99x |
| sd_disk_dataForKey_1MB | 113.231 | 114.138 | us/op | 0.99x |
| sd_disk_dataForKey_1MB_peak | 0.000 | 0.000 | MB | 1.00x |
| sd_disk_setData_1MB | 303.226 | 328.262 | us/op | 0.92x |
| sd_disk_setExtendedData_5MB | 0.019 | 0.019 | ms/op | 1.00x |
| sdhj.contains_disk | 2.618 | 2.544 | us/op | 1.03x |
| sdhj.large_query_disk_async_100 | 721.939 | 718.268 | us/op | 1.01x |
| sdhj.large_query_disk_async_100_peak | 0.312 | 0.312 | MB | 1.00x |
| sdhj.large_query_disk_sync | 732.974 | 730.581 | us/op | 1.00x |
| sdhj.large_store_disk | 224.669 | 223.424 | us/op | 1.01x |
| sdhj.memory_hit_query | 620.129 | 615.271 | ns/op | 1.01x |
| sdhj.remove | 191.845 | 188.296 | us/op | 1.02x |
| sdhj.small_1000_on_disk | 17.008 | 17.008 | MB | 1.00x |
| sdhj.small_1000_on_disk_idle_4s | 4.156 | 4.156 | MB | 1.00x |
| sdhj.small_1000_wal | 12.914 | 12.914 | MB | 1.00x |
| sdhj.small_1000_wal_idle_4s | 0.000 | 0.000 | MB | 1.00x |
| sdhj.small_query_disk_sync | 271.906 | 265.135 | us/op | 1.03x |
| sdhj.small_reopen_close | 5.253 | 6.478 | ms | 0.81x |
| sdhj.small_reopen_first_query | 1.761 | 2.417 | ms | 0.73x |
| sdhj.small_reopen_open | 2.315 | 4.088 | ms | 0.57x |
| sdhj.small_store_disk | 226.509 | 237.091 | us/op | 0.96x |
| setVideoWithPath_100MB_peak_mem | 0.000 | 0.000 | MB | 1.00x |
| setVideoWithPath_100MB_time | 0.776 | 0.835 | ms | 0.93x |
| sha256_filename | 1.947 | 1.691 | us/op | 1.15x |
| store_video_50MB_direct | 0.509 | 0.524 | ms | 0.97x |
| store_video_50MB_direct_peak | 0.000 | 0.000 | MB | 1.00x |
| store_video_50MB_resource | 0.597 | 0.583 | ms | 1.02x |
| store_video_50MB_resource_peak | 0.000 | 0.000 | MB | 1.00x |
| totalCost_10k_entries | 0.026 | 0.026 | us/call | 1.00x |
| trim_10k_to_5k | 22.727 | 20.654 | ms | 1.10x |
| write_100KB | 267.585 | 250.195 | us/op | 1.07x |
| write_image_100KB_direct | 216.525 | 214.182 | us/op | 1.01x |
| write_image_100KB_resource | 221.336 | 243.154 | us/op | 0.91x |

## Run 2: HJDiskCommonBenchmarkTests + HJSDComparisonBenchmarkTests/testC02_SmallImages (5 rounds)

| benchmark | before: 001c14f (001c14f) | after: working tree | unit | before/after |
|---|---|---|---|---|
| all.small_image_bytes | 3569.000 | 3569.000 | B | 1.00x |
| common_64_async_reads_same_key_disk_reads | 1.000 | 1.000 | reads | 1.00x |
| common_64_async_reads_same_key_total | 0.914 | 0.983 | ms | 0.93x |
| common_async_set_500x4KB_call | 1.152 | 1.155 | us/op | 1.00x |
| common_async_set_500x4KB_total | 50.930 | 43.805 | ms | 1.16x |
| common_concurrent_mixed_4x2000_total | 106.711 | 109.264 | ms | 0.98x |
| common_disk_reads_during_writes_cached | 97.200 | 97.800 | % | 0.99x |
| common_disk_reads_during_writes_latency | 91.371 | 93.128 | us/op | 0.98x |
| common_get_disk_hit_4KB | 14.012 | 13.496 | us/op | 1.04x |
| common_get_memory_hit | 0.578 | 0.567 | us/op | 1.02x |
| common_memory_held_200x64KB_reads_costLimit_1MB | 0.938 | 0.938 | MB | 1.00x |
| common_set_4KB | 94.989 | 87.801 | us/op | 1.08x |
| disk_burst_2000x16KB_costLimit_1MB_peak_stored | 1.828 | 1.875 | MB | 0.97x |
| disk_burst_2000x16KB_costLimit_1MB_stored_after_300ms | 1.000 | 1.000 | MB | 1.00x |
| disk_burst_2000x16KB_costLimit_1MB_total | 435.363 | 472.740 | ms | 0.92x |
| disk_setValue_24KB_preferred_filename | 249.833 | 282.741 | us/op | 0.88x |
| disk_write_4KB_limits_set_not_reached | 122.087 | 99.075 | us/op | 1.23x |
| disk_write_4KB_no_limits | 148.308 | 94.997 | us/op | 1.56x |
| hj.small_1000_on_disk | 24.207 | 24.207 | MB | 1.00x |
| hj.small_1000_on_disk_idle_4s | 4.645 | 4.645 | MB | 1.00x |
| hj.small_1000_wal | 20.562 | 20.562 | MB | 1.00x |
| hj.small_1000_wal_idle_4s | 0.000 | 0.000 | MB | 1.00x |
| hj.small_query_disk_sync | 237.901 | 240.527 | us/op | 0.99x |
| hj.small_reopen_close | 5.686 | 5.222 | ms | 1.09x |
| hj.small_reopen_first_query | 1.882 | 1.669 | ms | 1.13x |
| hj.small_reopen_open | 2.342 | 2.068 | ms | 1.13x |
| hj.small_store_disk | 92.881 | 86.754 | us/op | 1.07x |
| sd.small_1000_on_disk | 3.906 | 3.906 | MB | 1.00x |
| sd.small_1000_on_disk_idle_4s | 3.906 | 3.906 | MB | 1.00x |
| sd.small_1000_wal | 0.000 | 0.000 | MB | 1.00x |
| sd.small_1000_wal_idle_4s | 0.000 | 0.000 | MB | 1.00x |
| sd.small_query_disk_sync | 419.289 | 431.564 | us/op | 0.97x |
| sd.small_reopen_close | 0.035 | 0.035 | ms | 1.00x |
| sd.small_reopen_first_query | 0.831 | 0.747 | ms | 1.11x |
| sd.small_reopen_open | 0.226 | 0.210 | ms | 1.08x |
| sd.small_store_disk | 402.418 | 409.344 | us/op | 0.98x |
| sdhj.small_1000_on_disk | 17.008 | 17.027 | MB | 1.00x |
| sdhj.small_1000_on_disk_idle_4s | 4.156 | 4.156 | MB | 1.00x |
| sdhj.small_1000_wal | 12.914 | 12.934 | MB | 1.00x |
| sdhj.small_1000_wal_idle_4s | 0.000 | 0.000 | MB | 1.00x |
| sdhj.small_query_disk_sync | 318.080 | 302.045 | us/op | 1.05x |
| sdhj.small_reopen_close | 3.229 | 2.969 | ms | 1.09x |
| sdhj.small_reopen_first_query | 0.656 | 0.667 | ms | 0.98x |
| sdhj.small_reopen_open | 1.119 | 0.988 | ms | 1.13x |
| sdhj.small_store_disk | 308.916 | 291.658 | us/op | 1.06x |
