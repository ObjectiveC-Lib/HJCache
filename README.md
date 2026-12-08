# HJCache

iOS 高性能缓存库：内存缓存、磁盘缓存，以及图片、视频缓存和 SDWebImage 桥接。

架构说明（分层、存储格式、线程模型）见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

## 集成

### CocoaPods

```ruby
pod 'HJCache'              # Core
pod 'HJCache/Default'      # HJImageCache / HJVideoCache / HJResourceCache
pod 'HJCache/SDBridge'     # SDWebImage 桥接（依赖 SDWebImage）
```

### Swift Package Manager

在 Xcode 中选择 File → Add Package Dependencies，输入仓库地址：

```
https://github.com/ObjectiveC-Lib/HJCache.git
```

或者写进 `Package.swift`：

```swift
dependencies: [
    .package(url: "https://github.com/ObjectiveC-Lib/HJCache.git", from: "3.0.0")
],
targets: [
    .target(name: "YourApp", dependencies: [
        .product(name: "HJCache", package: "HJCache"),
        // 需要图片/视频缓存、或 SDWebImage 桥接时再加：
        .product(name: "HJCacheDefault", package: "HJCache"),
        .product(name: "HJCacheSDBridge", package: "HJCache"),
    ])
]
```

| Product | 内容 | 对应 CocoaPods |
| --- | --- | --- |
| `HJCache` | HJMemoryCache、HJDiskCache、HJKVStorage、HJCommonCache | `HJCache` |
| `HJCacheSDBridge` | Core + SDWebImage 桥接 | `HJCache/SDBridge` |
| `HJCacheDefault` | Core + HJImageCache、HJVideoCache、HJResourceCache | `HJCache/Default` |

使用：

```swift
import HJCache            // Swift
import HJCacheSDBridge    // 使用桥接时
```

```objc
@import HJCache;          // Objective-C
@import HJCacheSDBridge;
```

注意：

- 仅支持 iOS（依赖 UIKit），请用 Xcode 或 `xcodebuild -destination 'generic/platform=iOS'` 构建，不要用 macOS 上的 `swift build`。
- 图片的解码和编码使用系统的 ImageIO。WebP 需要 iOS 14 及以上才能解码；动图只取第一帧（与之前一致）。

## HJResourceCache：按类型自动分类

`HJResourceCache` 一个入口存图片、视频、音频和其他数据，按内容自动分到不同的桶。每个桶是一个独立的 `HJDiskCache`（一个子目录、一份数据库），各自有上限和淘汰顺序，大视频不会把图片挤掉。

| 类型 | 目录 | 存储类型 | 磁盘上限 | 存活时间 |
| --- | --- | --- | --- | --- |
| `HJResourceTypeImage` | Images/ | Mixed 20KB，另有内存缓存 | 300MB | 7 天 |
| `HJResourceTypeVideo` | Videos/ | File | 1GB | 3 天 |
| `HJResourceTypeAudio` | Audios/ | File | 200MB | 7 天 |
| `HJResourceTypeOther` | Others/ | Mixed 20KB | 100MB | 7 天 |

所有桶的 `freeDiskSpaceLimit` 默认 0（不按剩余空间清理）：每个桶独立检查，剩余空间不足时各自删掉全部差额，同一个值设在 N 个桶上会删掉最多 N 倍所需。需要时只给一个桶（如视频桶）设置；系统在空间不足时也会清理 Caches/。识别顺序：显式指定的类型 > 注册的 `headerMatcher` > 文件头签名 > MIME 类型 > 扩展名 > ImageIO > Other。文件名带真实扩展名（`.png`、`.mp4` ...）。

```objc
HJResourceCache *cache = [HJResourceCache new];  // Caches/HJCache/Resource
[cache setData:data forKey:url type:nil mimeType:response.MIMEType extendedData:nil completion:nil];
[cache setFileAtPath:downloadedPath forKey:url type:nil extendedData:nil completion:nil];
UIImage *image = [cache imageForKey:url];
NSURL *file = [cache fileURLForKey:url type:HJResourceTypeVideo];
```

- 同一个 key 在不同类型里可以各存一份（例如视频和它的封面图），读取时要带上类型；`typesForKey:` 返回 key 所在的类型。
- 桶在第一次用到时才打开数据库；只读操作不会创建空数据库。
- 写入按调用顺序在一个串行队列上执行；`removeResourceForKey:type:`、`moveKey:fromType:toType:` 会等之前的写入完成。`setImage:forKey:` 的编码不在这个队列上（在共享的编解码队列上并行），所以删除不用等排在前面的图片编码；同一个 key 之后的写入或删除仍然优先。
- `videoAssetStorage` 决定 `setAsset:` 怎么存视频：默认 `HJVideoAssetStorageMediumQuality`（中等质量重新编码成 MP4，和之前一样）；`HJVideoAssetStorageOriginal` 直接复制原文件（APFS 克隆，快、无损、文件更大）；`HJVideoAssetStoragePassthrough` 不重新编码导出（MP4 装不下时用 MOV）。文件扩展名跟实际容器一致。
- 自定义类型（例如 PDF）用 `registerType:configuration:` 注册，必须在第一次读写之前完成。
## HJImageCache / HJVideoCache

- 解码和编码在一个共享队列上进行，同时运行的数量等于活跃核心数（HJImageCache 和 HJResourceCache 共用）。一屏大图同时请求时，内存峰值不会随请求数增长。
- 同一个 key 的异步读取如果在另一个读取进行中发起，会共用那次读取的结果（只读一次盘、解码一次）。读取发起前有写入时不会共用。
- 内存缓存默认上限：`min(物理内存 / 8, 256MB)`（按位图字节数计），和 HJResourceCache 一样。以前没有上限，只靠 12 小时、内存警告和进入后台清理。需要其他上限时设置 `memoryCache.costLimit`。
- `setImage:imageData:...` 传入的 `imageData` 如果是这张图本身的数据（ImageIO 能解码，像素尺寸一致），直接存这份数据，不再重新编码，也不再额外存一份副本（GIF、HEIC 原样保留）。其他数据仍按以前的方式存。**降级注意**：用 2026-12 之前的版本读取这样写入的条目，图片能正常读出，但 `getImageDataForKey:` 返回 nil。
- `detectsOpaqueImages`（HJImageCache、HJResourceCache，默认 NO）：位图带 alpha 通道、但像素全部不透明的图（UIGraphicsImageRenderer 默认就会生成这种图）存成 JPEG，而不是 PNG。判断是精确的（逐像素检查 alpha），代价是每次写入多扫描一遍 alpha。
- `+getImageForVideo:maximumSize:`、`+generateImageFromVideo:maximumSize:completed:`：解码时直接缩小视频帧（4K 视频的一帧完整位图约 33MB）。原来的两个方法行为不变。
- HJVideoCache 的 `assetStorage` 和上面的 `videoAssetStorage` 一样，默认不变；文件名始终是 `getFileNameForKey:` 给出的 `<key>.mp4`。

## 存储类型

`HJKVStorage`（以及 `HJDiskCache`）的索引保存在 `manifest.sqlite` 中，表结构与 1.0.x 相同。值按存储类型放在数据库里或 `data/` 目录下的文件中：

| 类型 | 值 | 说明 |
| --- | --- | --- |
| `HJKVStorageTypeFile` | 0 | 所有值都存成文件，必须提供 filename |
| `HJKVStorageTypeSQLite` | 1 | 所有值都以 blob 形式存进数据库，适合大量小数据 |
| `HJKVStorageTypeMixed` | 2 | 带 filename 的值存成文件，不带的存进数据库。`HJDiskCache` 默认用这个类型，超过阈值（默认 20KB）的值会带上 filename |

```objc
HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];                                   // Mixed, 20KB
HJDiskCache *small = [[HJDiskCache alloc] initWithPath:path storageType:HJKVStorageTypeSQLite];
HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
```

`initWithPath:inlineThreshold:` 的对应关系：0 对应 File，`NSUIntegerMax` 对应 SQLite，其他值对应 Mixed。

3.0 去掉了 2.x 的 `HJKVStorageTypeInline` 和 `manifest.plist`。2.x 和 1.0.x 留下的缓存目录在第一次打开时会清空一次。

关于 sqlite3：HJCache **不链接** `libsqlite3`，也不 `#import <sqlite3.h>`（开启 clang modules 时，这个 import 会自动加上 `-lsqlite3`）。系统的 `/usr/lib/libsqlite3.dylib` 在第一次创建存储时用 `dlopen` 加载。这样 HJCache 不参与 App 的符号绑定，可以放心地和 SQLCipher、WCDB、FMDB/SQLCipher、GRDB 等自带 sqlite 的库一起使用。静态链接时，如果 `-lsqlite3` 排在 SQLCipher 前面，SQLCipher 的调用会被绑定到系统 sqlite，加密就会悄悄失效。不要让两份 sqlite 打开同一个数据库文件。

## 持久性保证

| 场景 | 结果 |
| --- | --- |
| 手动杀 App、崩溃、被系统强杀（SIGKILL） | 已经写入完成（同步方法返回、异步回调执行）的数据不丢，数据库不损坏。中途的写入要么是旧值要么是新值；被打断的覆盖写按未命中处理，不会返回新值配旧的扩展数据。残留的孤儿文件、悬空行在下次打开后约 1 秒自动清理 |
| 断电、系统崩溃 | 默认：数据库不损坏，但最近的写入可能丢失。`durability = HJKVStorageDurabilityOrdered` 保证文件不会以空内容出现；`HJKVStorageDurabilityFull` 保证写入完成后断电也不丢（文件写入明显变慢） |
| 首次解锁前、锁屏时受数据保护的文件、磁盘满、权限错误 | 不删除任何数据。存储暂时不可用（读未命中、写失败），每次使用时至多每 2 秒重试打开，条件恢复后原有数据照常可用 |
| 数据库确实损坏、2.x / 1.0.x 留下的目录 | 整个目录清空后重新开始 |

写入是否成功：`setObject:forKey:` 不报告结果；需要知道时用 `storeObject:forKey:`（返回 BOOL）或 `storeObject:forKey:completion:`（HJDiskCache、HJCommonCache 都有）。图片、视频缓存用带 `completion:(BOOL stored)` 的 `setImage…` / `setVideo…`；资源缓存的写入回调本来就有 `success`，`setImage:forKey:completion:` 补上了图片编码写入的结果。被同一个 key 更晚的写入、删除或 removeAll 取代的写入不算失败。

```objc
cache.diskCache.durability = HJKVStorageDurabilityFull;   // 不可重建的数据才需要
if (![cache storeObject:draft forKey:@"draft"]) { /* 空间不足、权限等 */ }
```

## 测试

单元测试在 `Example-Swift/HJCacheDemoTests`，用 `HJCacheDemo` scheme 运行（Xcode 里 ⌘U）：

```bash
cd Example-Swift
xcodebuild test -project HJCacheDemo.xcodeproj -scheme HJCacheDemo \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -only-testing:HJCacheDemoTests
```

## 性能基准测试

基准测试是单独的 target `HJCacheDemoBenchmarks`（`Example-Swift/HJCacheDemoBenchmarks`），只在 `HJCacheBenchmarks` scheme 里，⌘U 跑单元测试时不会执行。这个 scheme 的测试用 Release 编译，并关闭了代码覆盖率。每项结果输出一行 `BENCH|名称|数值|单位`，数值是多次重复的中位数。

只跑当前代码：

```bash
cd Example-Swift
xcodebuild test -project HJCacheDemo.xcodeproj -scheme HJCacheBenchmarks \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro' | grep '^BENCH|'
```

优化前后对比（性能优化都要附上这份对比数据）：

```bash
Scripts/bench-compare.sh [基准 git ref，默认 HEAD] [轮数，默认 3]
# 例：在分支上提交了优化，和 master 对比
Scripts/bench-compare.sh master 3
```

脚本把基准 ref 的库代码和当前工作区的库代码分别拷到临时目录，用同一份基准测试代码交替跑多轮，最后打印 Markdown 表格（中位数和 before/after 倍数，大于 1 表示当前代码更快或更省内存）。可选环境变量：

- `HJ_BENCH_DEVICE`：模拟器名，默认 `iPhone 17 Pro`
- `HJ_BENCH_DEST`：完整的 xcodebuild destination，在真机上跑，例如 `HJ_BENCH_DEST="id=<设备 UDID>"`（`xcrun xctrace list devices` 可查）
- `HJ_BENCH_TEAM`：真机签名的开发团队 ID（自动签名，同时加 `-allowProvisioningUpdates`）；首次在设备上运行需要在 设置 → 通用 → VPN 与设备管理 中信任开发者
- `HJ_BENCH_ONLY`：只跑部分用例，例如 `HJ_BENCH_ONLY="testB05_ReadLatencyDuring64MBWrite testB09_Remove1000WhileReading"`
- `HJ_BENCH_KEEP=1`：保留临时目录和日志

注意：

- 基准 ref 必须包含 `Package.swift`（2.1.0 及以后）。2.0.2 及更早的版本无法用这个工程构建。
- 模拟器的数据不等于真机，请看倍数而不是绝对值。同一份代码两边对比，单轮的波动大约在 ±20% 以内，所以建议至少跑 3 轮，小于这个幅度的差异按噪声处理。
- 新增的基准测试只能使用新旧版本都有的 API（新 API 用 `respondsToSelector:` 判断），否则旧版本那一侧会编译失败。
