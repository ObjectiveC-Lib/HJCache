# SDBridge：存储的编码并行、落盘按序（2026-12-10）

在 2.1.0 → 3.0.0 的对比中（见 2.1.0-vs-3.0.0.md），SDBridge 存 10 张需要编码的 512px 图片，耗时从 60ms 涨到了 187ms。原因是 3.0.0 在串行的 writeQueue 上一张一张地编码。这次改成编码并行执行，落盘仍按调用顺序执行。

## 改动

`HJCommonCache+SDAdditions.m` 中的 `sd_writeToken:...`：

- 存储一发起，就在共享的编码队列 `SDHJPluginEncodeQueue` 上开始编码。这是一个 NSOperationQueue，user-initiated，并发上限 max(2, 核数/2)。
- writeQueue 仍按调用顺序逐个处理写入：先 `dispatch_group_wait` 等这次写入的编码完成，再把磁盘修改作为 barrier 提交到磁盘队列。之后的流程（序号、removeAll 纪元、待写标记、主队列回调）都和原来一样。
- 线程局部变量 `SDHJPluginInEncoding` 标记编码线程。编码器里发起的同步查询不再等 writeQueue，否则 writeQueue 会等这次编码，形成死锁。

行为保持不变：

- 落盘按调用顺序执行，同一 key 的后一次存储、删除、clear 生效；
- 同步查询能看到还在编码的同 key 存储；
- 完成回调在主队列上调用，顺序与调用顺序一致；
- 等待时不持锁，也不阻塞其他 key 的查询。

## 并发度的选择

S05 的测法：其他 key 的 40 次查询进行的同时，存 10 张需要编码的 512px 图片。设备是真机 iPhone 17 Pro。

| 方案 | 存 10 张总耗时 | 查询 p50 | 查询 max | 轮数 |
|---|---|---|---|---|
| 串行编码（基线 60b1190） | 177ms | 2.6ms | 4.1ms | 5 |
| 全部核心，user-initiated | 61ms | 30ms | 33ms | 5 |
| 全部核心，utility | 135ms | 3.0ms | 4.8ms | 3 |
| **核数/2，user-initiated（采用）** | **87ms** | **3.8ms** | **6.7ms** | 5（下文第二遍） |

- 全部核心都用来编码时，CPU 被占满，查询的解码抢不到 CPU，p50 涨到 30ms。
- 改用 utility 时，主线程上的同步查询可能要等一个低优先级的编码，形成优先级反转。

## 复核：带 imageData、不需要编码的存储是否变慢

上一轮全类对比（672a8f6，5 轮）中有几项看起来变慢：hj.large_store_disk 134 → 197µs，sd_common_store_disk_200KB 142 → 195µs，sdhj.large_store_disk 203 → 226µs。但不经过 HJCommonCache 的 sd.large_store_disk（纯 SDWebImage，作对照）在同一轮也变成了 0.81x，所以这很可能是那一轮的噪声。

这次在真机上重测了两遍，两遍都和 60b1190 交替运行：

| 基准 | 第一遍：只跑 S03 和 C01，7 轮 | 第二遍：两个类全跑，5 轮 |
|---|---|---|
| sd_common_store_disk_200KB（hj 桥接） | 140.4 → 143.2µs（0.98x） | 137.9 → 138.8µs（0.99x） |
| hj.large_store_disk（hj 桥接） | 133.0 → 134.5µs（0.99x） | 131.5 → 132.6µs（0.99x） |
| sd.large_store_disk（对照） | 330.2 → 333.7µs（0.99x） | 331.1 → 334.3µs（0.99x） |
| sdhj.large_store_disk | 198.3 → 197.4µs（1.00x） | 181.8 → 197.9µs（0.92x） |

- 两遍的逐轮数值都有重叠，差距在 1–2% 以内，与对照项（不经过我们代码）的变化相同。
- sdhj 走的是 SDImageCache 加 HJDiskCache，这条路径本次没有改动。它在基线上就是双峰分布，5 轮分别是 195 / 182 / 134 / 205 / 133µs，所以第二遍的 0.92x 是基线中位数被两轮偏快的数据拉低了。

结论：没有可测出的变慢，所以"不需要编码的存储绕过编码队列"这项改动没有做。我试过这个改法，但没有数据支持它，加上它只会多一条代码路径，所以撤回了。

## 最终对比（真机，第二遍，5 轮）

设备是 iPhone 17 Pro（iPhone18,1），系统 iOS 27.2.1，Release 构建。before 为 60b1190，after 为本分支。每轮前主机负载中位数 2.1（最小 1.7，最大 2.8）。

| 基准 | 60b1190 | 本分支 | before/after |
|---|---|---|---|
| sd_common_store_10_encoded_512px_total | 176.5ms | 86.9ms | 2.03x |
| sd_common_query_while_encoding_p50 | 2.50ms | 3.85ms | 0.65x |
| sd_common_query_while_encoding_max | 3.97ms | 6.70ms | 0.59x |
| sd_common_store_disk_200KB | 137.9µs | 138.8µs | 0.99x |
| sd_common_query_disk_sync_200KB | 588.1µs | 594.1µs | 0.99x |
| sd_common_query_data_async_100KB | 21.2µs | 21.1µs | 1.00x |
| hj.large_store_disk | 131.5µs | 132.6µs | 0.99x |
| hj.large_query_disk_sync | 594.1µs | 607.9µs | 0.98x |
| hj.large_query_disk_async_100 | 203.4µs | 207.7µs | 0.98x |
| hj.small_store_disk | 76.1µs | 76.8µs | 0.99x |
| hj.remove | 63.6µs | 63.1µs | 1.01x |

逐轮数据：

- 存 10 张：基线 176.1–176.6ms，本分支 80.0–90.1ms；
- 查询 p50：基线 2.29–2.61ms，本分支 3.73–4.15ms。

代价：存储爆发期间，其他 key 的查询 p50 慢了约 1.3ms。这仍远低于 2.1.0 的 39.9ms，因为 2.1.0 每次存储都派发到全局并发队列，并发没有上限。

内存：同时进行的编码最多 max(2, 核数/2) 个。NSOperationQueue 在满载时不占用线程，所以一次存储爆发不会同时持有所有位图和编码后的数据。

## 稳定性验证（iPhone 17 Pro 模拟器）

- 全部 290 个单元测试通过。
- 新增 5 个测试（HJSDBridgeTests）：
  - 编码不等前一次编码：基线上失败；
  - 同 key 的两次存储按调用顺序落盘：期间的同步查询看到后一次；
  - 编码中的存储之后发起的删除生效；
  - 编码器内发起同步查询不死锁：去掉防护后会超时；
  - 带数据的存储排在编码中的同 key 存储之后：完成回调按调用顺序，同步查询看到带数据的那次。
- TSan：HJSDBridgeTests、HJCommonCacheTests、HJDiskCacheTests 共 111 个测试，连跑 3 次，0 警告。

## 复现

```bash
HJ_BENCH_DEST="id=<设备 UDID>" HJ_BENCH_TEAM=<team> HJ_BENCH_ONLY="HJSDBridgeBenchmarkTests HJSDComparisonBenchmarkTests" Scripts/bench-compare.sh 60b1190 5
```
