# HJKVStorage 持久性修复：强杀、故障注入与前后基准（2026-12-11）

改动（相对 cc122fc，当时 HEAD 编译不过）：

- bfd33eb：修复编译错误（`removeitemsEarlierThanTime:` 改名遗漏）。下文“之前”都是 cc122fc 加这一处修正。
- 7da4d66：启动时暂时打不开（version 文件读不了、数据库非损坏类错误）不再清空目录，存储保持未打开并定期重试；行里记录数据文件 inode（file_id），被打断的覆盖写读作未命中。
- 7717a64：打开后 1 秒扫描一次 data/，清理孤儿文件和悬空行。
- 3288d61：HJDiskCache / HJCommonCache 新增 `storeObject:forKey:`（BOOL）与 `storeObject:forKey:completion:`。
- e0ed14b：可选持久性等级 `durability`（Default / Ordered / Full），默认不变。
- 6f98372：基准 B33（扫描 1 万个文件）、B34（三个持久性等级的写入）、B35（覆盖写、读文件、mmap 读、取路径）。

## 强杀测试（模拟器，SIGKILL）

测试程序（不提交，放在临时目录）：写进程 4 个线程直接用 HJKVStorage（Mixed）随机写入/覆盖/删除/批量删除 600 个 key（约 3/4 是 64B～15KB 内联值，1/4 是 64KB～664KB 文件，扩展数据里带版本号），每次操作前后各记一行日志（单次 write(2)，SIGKILL 后也在）；strict 模式另有一个线程用 HJDiskCache 异步写 300 个 key（完成回调里记日志）；trim 模式另有一个线程做各种 trim / removeAll。启动后随机 1～1500ms `kill -9`，然后在新进程里先直接读 sqlite 和目录（原始状态），再用 HJKVStorage 打开逐个核对日志。

| 指标 | 之前 strict | 之后 strict | 之前 trim | 之后 trim |
|---|---|---|---|---|
| 次数 | 200 | 200 | 200 | 200 |
| 数据库 integrity_check 失败 | 0 | 0 | 0（2 次 nodb：杀在 removeAll 删库与重建之间，属预期） | 0（1 次 nodb，同左） |
| 已确认写入丢失 | 0 | 0 | 0 | 0 |
| 读到错误内容（新值配旧扩展数据/大小） | **10** | 0 | **7** | 0 |
| 被打断的覆盖写读作未命中 | — | 7 | — | 0 |
| 打开后仍残留的孤儿文件（最多） | 3 | 0 | 3 | 0 |
| 打开后仍残留的错配行 | 10 | 0 | 7 | 0 |
| 核对的 key 数 | 119990 | 120000 | 119993 | 120000 |

异步通道单独复核（第二轮，200 次 × 2，校验程序区分“丢失”和“同一 key 更晚的写入正在进行时被打断”）：

| 指标 | 之前 | 之后 |
|---|---|---|
| 完成回调后丢失 | 0 | 0 |
| 被打断的覆盖写读作未命中 | 0 | 14 |
| 原始状态里“新文件配旧行”（大小不符） | 3 次 | 9 次（全部在打开后被识别，未返回给调用方） |
| 读到坏值 / 旧值 | 0 / 0 | 0 / 0 |

第一轮异步通道统计出“完成后丢失 8 次”，复核确认都是上面这种：完成回调之后，同一个 key 还有更晚的写入在途，它的文件已经 rename 进 data/、行还没提交时进程被杀。之前的代码会返回这份新数据配旧行的大小和扩展数据；之后按未命中处理。这是有意的取舍，见报告。

## 强杀测试（真机 iPhone 17 Pro，iOS 27.2，只跑修复后版本）

同一测试程序编进一个签名的测试 App，用 devicectl 启动写入、随机 50～2800ms 后发 SIGKILL，再启动校验。模拟器已有前后对比，真机只做确认，按要求提前停止。

| 指标 | strict | trim |
|---|---|---|
| 次数 | 100 | 92 |
| integrity_check 失败 | 0 | 0 |
| 已确认写入丢失 / 错值 | 0 / 0 | 0 / 0 |
| 异步通道完成后丢失 | 0 | — |
| 被打断的覆盖写读作未命中 | 5 | 0 |
| 打开后残留的孤儿文件 / 错配行 / 悬空行 | 0 / 0 / 0 | 0 / 0 / 0 |
| 核对的 key 数 | 60000 | 55200 |

## 锁屏场景（真机，代替“首次解锁前”）

App 没法在首次解锁前从电脑启动，所以用 NSFileProtectionComplete 模拟：锁屏约 10 秒后，这些文件的读写返回 EPERM，与首次解锁前读 class C 文件相同。测试 App 先写入 100 条（50 个文件 + 50 条内联），把目录和所有文件设为 Complete；锁屏后在后台任务里打开缓存，解锁后再打开一次。

| | 修复前 | 修复后 |
|---|---|---|
| 锁屏时打开 | 初始化返回 nil，**整个目录被重置**，data/ 剩 0 个文件 | 返回实例但未打开（count 0，未命中），data/ 50 个文件都在 |
| 解锁后重新打开 | count 0，k0 未命中：**数据全部丢失** | count 100，k0 命中 |

## 故障注入（模拟器）

| 场景 | 之前 | 之后 |
|---|---|---|
| A：rename 进 data/ 之后、提交行之前杀掉（新 key） | 孤儿文件永久残留 | 打开后扫描删除 |
| B：覆盖写 rename 之后、提交之前杀掉 | 读到新值 + 旧大小/扩展数据 | 未命中，行和文件删除，计数一致 |
| C：removeAll 重置中途杀掉 | 残留孤儿文件 | data/ 清空，计数 0 |
| 磁盘满时重新打开（471～499 条） | **整个缓存清空** | 不删除任何东西；有空间后 499 条全部可读 |
| version 文件 chmod 000 | **永久清空** | 暂时不可用；权限恢复后 499 条全部回来 |
| manifest.sqlite chmod 000 | **永久清空** | 同上 |
| 数据库真的损坏 | 重置 | 重置（不变） |

## 基准（模拟器 iPhone 17 Pro，5 轮交替，中位数）

主机负载 4.6～11.9。只有新增路径（扫描、Ordered/Full）有实质开销，原有路径的差异在模拟器噪声内（±10%），以真机数据为准。

| benchmark | before: bfd33eb (bfd33eb) | after: working tree | unit | before/after |
|---|---|---|---|---|
| common_set_4KB | 71.431 | 70.435 | us/op | 1.01x |
| disk_write_4KB_limits_set_not_reached | 65.009 | 63.662 | us/op | 1.02x |
| disk_write_4KB_no_limits | 64.394 | 64.000 | us/op | 1.01x |
| kv_file_count_size_10k | 0.035 | 0.036 | us/call | 0.97x |
| kv_file_parallel_read_4KB | 38.419 | 38.808 | ms/4000 | 0.99x |
| kv_file_path_for_key | 10.365 | 10.145 | us/op | 1.02x |
| kv_file_read_100KB | 33.545 | 35.340 | us/op | 0.95x |
| kv_file_read_100KB_peak_mem | 0.125 | 0.141 | MB | 0.89x |
| kv_file_read_4KB | 21.083 | 22.633 | us/op | 0.93x |
| kv_file_trim_10k_to_5k | 646.572 | 636.246 | ms | 1.02x |
| kv_file_write_100KB | 227.515 | 232.382 | us/op | 0.98x |
| kv_file_write_4KB | 213.708 | 217.904 | us/op | 0.98x |
| kv_mixed_count_size_10k | 0.034 | 0.036 | us/call | 0.94x |
| kv_mixed_parallel_read_4KB | 53.754 | 54.238 | ms/4000 | 0.99x |
| kv_mixed_read_100KB | 39.308 | 40.416 | us/op | 0.97x |
| kv_mixed_read_100KB_peak_mem | 0.500 | 0.375 | MB | 1.33x |
| kv_mixed_read_4KB | 7.581 | 7.675 | us/op | 0.99x |
| kv_mixed_trim_10k_to_5k | 24.644 | 24.948 | ms | 0.99x |
| kv_mixed_write_100KB | 233.357 | 234.322 | us/op | 1.00x |
| kv_mixed_write_4KB | 64.162 | 63.415 | us/op | 1.01x |
| kv_open_10k | 0.521 | 0.557 | ms | 0.94x |
| kv_open_10k_first_read | 0.031 | 0.028 | ms | 1.11x |
| kv_open_10k_first_totals | 1.203 | 1.223 | ms | 0.98x |
| kv_overwrite_100KB_file | 276.104 | 269.461 | us/op | 1.02x |
| kv_read_100KB_file | 34.771 | 33.834 | us/op | 1.03x |
| kv_read_2MB_mapped | 29.858 | 21.894 | us/op | 1.36x |
| kv_scan_10k_files | n/a | 7.969 | ms | - |
| kv_sqlite_count_size_10k | 0.034 | 0.036 | us/call | 0.94x |
| kv_sqlite_parallel_read_4KB | 53.036 | 54.219 | ms/4000 | 0.98x |
| kv_sqlite_read_100KB | 87.670 | 93.718 | us/op | 0.94x |
| kv_sqlite_read_100KB_peak_mem | 0.828 | 0.828 | MB | 1.00x |
| kv_sqlite_read_4KB | 7.273 | 7.530 | us/op | 0.97x |
| kv_sqlite_trim_10k_to_5k | 23.879 | 24.686 | ms | 0.97x |
| kv_sqlite_write_100KB | 457.232 | 460.607 | us/op | 0.99x |
| kv_sqlite_write_4KB | 65.773 | 62.525 | us/op | 1.05x |
| kv_write_100KB_file_default | 193.878 | 214.755 | us/op | 0.90x |
| kv_write_100KB_file_full | n/a | 5014.754 | us/op | - |
| kv_write_100KB_file_ordered | n/a | 407.670 | us/op | - |
| kv_write_4KB_inline_default | 63.188 | 69.866 | us/op | 0.90x |
| kv_write_4KB_inline_full | n/a | 864.067 | us/op | - |
| kv_write_4KB_inline_ordered | n/a | 58.170 | us/op | - |
| read_20MB_object_peak_mem | 0.031 | 0.031 | MB | 1.00x |
| read_20MB_object_time | 0.049 | 0.044 | ms | 1.11x |
| read_hit_100KB | 33.811 | 32.303 | us/op | 1.05x |
| read_hit_4KB | 9.937 | 9.485 | us/op | 1.05x |
| write_100KB | 230.880 | 219.593 | us/op | 1.05x |

## 基准（真机 iPhone 17 Pro，3 轮交替，中位数）

紧接在约 30 分钟的强杀测试之后运行，全程 thermal state = 2（serious），数值偏噪；主机负载 3.2～4.6。

| benchmark | before: bfd33eb (bfd33eb) | after: working tree | unit | before/after |
|---|---|---|---|---|
| common_set_4KB | 60.780 | 50.801 | us/op | 1.20x |
| kv_file_count_size_10k | 0.040 | 0.032 | us/call | 1.25x |
| kv_file_parallel_read_4KB | 59.619 | 60.254 | ms/4000 | 0.99x |
| kv_file_path_for_key | 18.703 | 16.470 | us/op | 1.14x |
| kv_file_read_100KB | 30.828 | 31.037 | us/op | 0.99x |
| kv_file_read_100KB_peak_mem | 0.125 | 0.141 | MB | 0.89x |
| kv_file_read_4KB | 25.111 | 25.369 | us/op | 0.99x |
| kv_file_trim_10k_to_5k | 400.506 | 401.626 | ms | 1.00x |
| kv_file_write_100KB | 161.328 | 173.996 | us/op | 0.93x |
| kv_file_write_4KB | 144.342 | 155.104 | us/op | 0.93x |
| kv_mixed_count_size_10k | 0.033 | 0.028 | us/call | 1.18x |
| kv_mixed_parallel_read_4KB | 41.826 | 44.098 | ms/4000 | 0.95x |
| kv_mixed_read_100KB | 30.530 | 31.685 | us/op | 0.96x |
| kv_mixed_read_100KB_peak_mem | 0.375 | 0.250 | MB | 1.50x |
| kv_mixed_read_4KB | 6.416 | 6.688 | us/op | 0.96x |
| kv_mixed_trim_10k_to_5k | 17.081 | 17.340 | ms | 0.99x |
| kv_mixed_write_100KB | 147.552 | 154.446 | us/op | 0.96x |
| kv_mixed_write_4KB | 44.421 | 46.549 | us/op | 0.95x |
| kv_open_10k | 0.699 | 0.749 | ms | 0.93x |
| kv_open_10k_first_read | 0.024 | 0.023 | ms | 1.04x |
| kv_open_10k_first_totals | 1.145 | 1.167 | ms | 0.98x |
| kv_overwrite_100KB_file | 214.711 | 189.627 | us/op | 1.13x |
| kv_read_100KB_file | 30.611 | 26.376 | us/op | 1.16x |
| kv_read_2MB_mapped | 45.018 | 20.365 | us/op | 2.21x |
| kv_scan_10k_files | n/a | 9.424 | ms | - |
| kv_write_100KB_file_default | 170.759 | 192.020 | us/op | 0.89x |
| kv_write_100KB_file_full | n/a | 4471.488 | us/op | - |
| kv_write_100KB_file_ordered | n/a | 521.399 | us/op | - |
| kv_write_4KB_inline_default | 58.019 | 61.331 | us/op | 0.95x |
| kv_write_4KB_inline_full | n/a | 758.828 | us/op | - |
| kv_write_4KB_inline_ordered | n/a | 62.524 | us/op | - |
| read_20MB_object_peak_mem | 0.000 | 0.000 | MB | 1.00x |
| read_20MB_object_time | 0.058 | 0.040 | ms | 1.45x |
| read_hit_100KB | 22.549 | 23.949 | us/op | 0.94x |
| read_hit_4KB | 8.807 | 9.105 | us/op | 0.97x |
| write_100KB | 145.971 | 150.201 | us/op | 0.97x |

### 结论

- 原有路径：文件写入（kv_file_write_* 0.93x、kv_write_100KB_file_default 0.89x，约多 10～20µs）是唯一一致变慢的路径，来源是写入后 fstat 取 inode、多绑定一列 file_id，以及读写时的 inode 比较；读文件反而因为改成单个 fd + fstat 而持平或更快（kv_read_100KB_file 1.16x，2MB mmap 读 2.21x）。其他路径在噪声内。
- 新增开销：打开后扫描 1 万个数据文件 9.4ms（在 trash 队列上执行，只在每批 1024 行比对时短暂持锁，不阻塞调用方）。
- 持久性等级（可选，默认不变）：100KB 文件写入 Default 192µs → Ordered 521µs（2.7x）→ Full 4471µs（23x）；4KB 内联 Default 61µs → Ordered 63µs → Full 759µs（12x）。

## 图片、视频、资源缓存的写入结果回调（同日追加）

改动：HJImageCache `setImage…completion:`、HJVideoCache `setVideo…completion:`、HJResourceCache `setImage:forKey:completion:`；只是在已有的写入路径里多记一个 BOOL、多一次回调派发。对比基准（模拟器 iPhone 17 Pro，3 轮，相对 2133370，主机负载 3.5～4.9），差异都在噪声内：

| benchmark | before: HEAD (2133370) | after: working tree | unit | before/after |
|---|---|---|---|---|
| getVideoData_100MB_peak_mem | 0.000 | 0.000 | MB | 1.00x |
| getVideoData_100MB_time | 0.050 | 0.062 | ms | 0.81x |
| image_set_with_data_2000x1500_disk | 3134.869 | 3134.869 | KB | 1.00x |
| image_set_with_data_2000x1500_time | 35.742 | 35.274 | ms | 1.01x |
| image_set_without_data_2000x1500_disk | 3229.371 | 3229.371 | KB | 1.00x |
| image_set_without_data_2000x1500_time | 50.775 | 50.262 | ms | 1.01x |
| res_remove_behind_10_image_writes | 0.116 | 0.112 | ms | 1.04x |
| setVideoWithPath_100MB_peak_mem | 0.016 | 0.016 | MB | 1.00x |
| setVideoWithPath_100MB_time | 0.554 | 0.578 | ms | 0.96x |
| store_video_50MB_direct | 0.531 | 0.442 | ms | 1.20x |
| store_video_50MB_direct_peak | 0.000 | 0.000 | MB | 1.00x |
| store_video_50MB_resource | 0.599 | 0.543 | ms | 1.10x |
| store_video_50MB_resource_peak | 0.000 | 0.000 | MB | 1.00x |
| write_image_100KB_direct | 207.651 | 215.560 | us/op | 0.96x |
| write_image_100KB_resource | 220.293 | 226.846 | us/op | 0.97x |
