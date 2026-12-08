# HJKVStorage 分批 trim、HJDiskCache 批量删除（2026-12-10，第一份真机数据）

改动（相对 df2a80d）：

- 440d66a：HJKVStorage 的 trim（按数量、大小、时间、大于某大小）和 `removeItemForKeys:` 每批最多 256 行一个事务，批与批之间释放锁；每批重新按当时的总计和访问时间选择。
- 9af17be：分批删除只在最后一批之后清空 trash/（每批清一次会和后续批次的 rename 争用目录，File 1 万→5 千从 399ms 变成 484ms）。
- 9066446：HJDiskCache `removeObjectsForKeys:` 与 `removeObjectsForKeys:withBlock:`。
- fbd1312：基准 B29（trim 期间读延迟）、B30（删除 1000 条逐个与批量）；bench-compare.sh 支持 `HJ_BENCH_DEST` / `HJ_BENCH_TEAM` 在真机上跑。

## 环境

- 真机：iPhone 17 Pro（iPhone18,1），iOS 27.2.1，Release，连线充电、解锁。5 轮，before/after 交替。
- 模拟器：iPhone 17 Pro 模拟器，iOS 27.2 运行时，3 轮。运行开始时 macOS 负载约 158（其他进程），结束时约 11；没有改动的路径（如 kv_sqlite_write_4KB 0.67x）也出现了大幅波动，模拟器数据只作参考，结论以真机为准。
- B29：存储层 1 万条 512B（File 每条一个文件，Mixed 存库内），另一个线程循环读最新的 key，trim 到 5 千；p50/p99/max 是这期间单次读的耗时。baseline 一次持锁删完，期间通常只能读到一次（等完整个 trim），所以 p50 = max。

## 真机（iPhone 17 Pro，5 轮中位数）

| 基准 | 之前 df2a80d | 之后 | 单位 | 之前/之后 |
|---|---|---|---|---|
| kv_file_trim_10k_to_5k_read_p50 | 349.997 | 19.336 | ms | 18.10x |
| kv_file_trim_10k_to_5k_read_p99 | 349.997 | 25.119 | ms | 13.93x |
| kv_file_trim_10k_to_5k_read_max | 349.997 | 25.119 | ms | 13.93x |
| kv_file_trim_10k_to_5k_total | 351.051 | 404.877 | ms | 0.87x |
| kv_file_trim_10k_to_5k | 350.953 | 406.005 | ms | 0.86x |
| kv_mixed_trim_10k_to_5k_read_p50 | 11.861 | 0.004 | ms | 2965.25x |
| kv_mixed_trim_10k_to_5k_read_p99 | 15.547 | 2.173 | ms | 7.15x |
| kv_mixed_trim_10k_to_5k_read_max | 15.547 | 2.173 | ms | 7.15x |
| kv_mixed_trim_10k_to_5k_total | 16.720 | 27.733 | ms | 0.60x |
| kv_mixed_trim_10k_to_5k | 13.962 | 18.095 | ms | 0.77x |
| kv_sqlite_trim_10k_to_5k | 12.898 | 17.259 | ms | 0.75x |
| trim_10k_to_5k | 13.288 | 17.350 | ms | 0.77x |
| disk_remove_1000_one_by_one | 128.099 | 127.300 | ms | 1.01x |
| disk_remove_1000_batch | n/a | 72.519 | ms | - |
| remove_1000_total | 129.648 | 129.875 | ms | 1.00x |
| read_during_remove_p99 | 0.195 | 0.205 | ms | 0.95x |
| read_during_remove_max | 0.830 | 0.834 | ms | 1.00x |
| read_hit_4KB | 8.823 | 8.940 | us/op | 0.99x |
| write_100KB | 154.109 | 156.971 | us/op | 0.98x |
| kv_file_read_4KB | 26.750 | 26.345 | us/op | 1.02x |
| kv_file_write_4KB | 149.622 | 151.239 | us/op | 0.99x |
| kv_mixed_read_4KB | 6.640 | 7.206 | us/op | 0.92x |
| kv_mixed_write_4KB | 45.605 | 46.262 | us/op | 0.99x |
| kv_sqlite_read_4KB | 6.793 | 6.920 | us/op | 0.98x |
| kv_sqlite_write_4KB | 45.203 | 45.220 | us/op | 1.00x |
| kv_file_parallel_read_4KB | 64.656 | 64.443 | ms/4000 | 1.00x |
| kv_mixed_parallel_read_4KB | 46.404 | 45.914 | ms/4000 | 1.01x |

## 模拟器（iPhone 17 Pro，3 轮中位数，负载高）

| 基准 | 之前 df2a80d | 之后 | 单位 | 之前/之后 |
|---|---|---|---|---|
| kv_file_trim_10k_to_5k_read_p50 | 607.279 | 34.311 | ms | 17.70x |
| kv_file_trim_10k_to_5k_read_p99 | 607.279 | 35.832 | ms | 16.95x |
| kv_file_trim_10k_to_5k_read_max | 607.279 | 35.832 | ms | 16.95x |
| kv_file_trim_10k_to_5k_total | 609.593 | 669.347 | ms | 0.91x |
| kv_file_trim_10k_to_5k | 616.071 | 663.625 | ms | 0.93x |
| kv_mixed_trim_10k_to_5k_read_p50 | 13.530 | 1.491 | ms | 9.07x |
| kv_mixed_trim_10k_to_5k_read_p99 | 13.530 | 1.875 | ms | 7.22x |
| kv_mixed_trim_10k_to_5k_read_max | 13.530 | 1.875 | ms | 7.22x |
| kv_mixed_trim_10k_to_5k_total | 15.891 | 30.012 | ms | 0.53x |
| kv_mixed_trim_10k_to_5k | 16.149 | 32.606 | ms | 0.50x |
| kv_sqlite_trim_10k_to_5k | 15.840 | 36.848 | ms | 0.43x |
| trim_10k_to_5k | 15.753 | 34.976 | ms | 0.45x |
| disk_remove_1000_one_by_one | 206.389 | 198.600 | ms | 1.04x |
| disk_remove_1000_batch | n/a | 120.818 | ms | - |
| remove_1000_total | 223.598 | 220.470 | ms | 1.01x |
| read_during_remove_p99 | 0.479 | 0.461 | ms | 1.04x |
| read_during_remove_max | 1.000 | 1.011 | ms | 0.99x |
| read_hit_4KB | 9.132 | 9.647 | us/op | 0.95x |
| write_100KB | 246.897 | 241.163 | us/op | 1.02x |
| kv_file_read_4KB | 20.931 | 21.536 | us/op | 0.97x |
| kv_file_write_4KB | 224.830 | 249.626 | us/op | 0.90x |
| kv_mixed_read_4KB | 7.260 | 7.249 | us/op | 1.00x |
| kv_mixed_write_4KB | 63.988 | 101.811 | us/op | 0.63x |
| kv_sqlite_read_4KB | 8.012 | 7.301 | us/op | 1.10x |
| kv_sqlite_write_4KB | 62.895 | 93.216 | us/op | 0.67x |
| kv_file_parallel_read_4KB | 37.632 | 38.669 | ms/4000 | 0.97x |
| kv_mixed_parallel_read_4KB | 52.539 | 54.480 | ms/4000 | 0.96x |

## 结论

- 读延迟（目标）：File trim 期间读最长 350ms → 25ms（13.9x），Mixed 15.5ms → 2.2ms（7.2x）。读者最多等一批（256 个 rename，约 20ms），而不是整个 trim。
- trim 总耗时（代价）：File 351 → 405ms（+15%），Mixed 16.7 → 27.7ms，SQLite 12.9 → 17.3ms，HJDiskCache trim_10k_to_5k 13.3 → 17.4ms。来源：20 次加锁、事务提交和按访问时间重新取一批，期间穿插的读也计入了 B29 的总时间。trim 在后台队列执行，这部分时间不阻塞调用方；按项目规定稳定性优先、并以不长时间阻塞读写为目标，接受这个代价。
- 批量删除：1000 条 30KB 文件，逐个 127ms → 批量 72.5ms（1.76x，真机）；模拟器 199 → 121ms。
- 其他路径（读写命中、存储层读写）在真机上变化在 ±2% 以内（kv_mixed_read_4KB 0.92x，是 6.6µs 对 7.2µs 的级别，未改动该路径）。
- 稳定性：每批仍在同一次持锁、同一个事务内删行并移走文件；每批单独提交，中途失败只少删；trim 期间写入的 key 不会被当作旧条目删除（testAWriteDuringABatchedTrimIsKept）。285 个单元测试通过；HJKVStorage/HJDiskCache/HJCommonCache 在 Thread Sanitizer 下 0 警告。
