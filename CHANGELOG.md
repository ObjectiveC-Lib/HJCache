# Changelog

所有值得注意的接口变更、行为变更和问题修复都会记录在此文件中。

## [3.1.0]

### ⚠️ 不兼容改动与升级步骤

版本号仍是 3.1.0，但从 3.0.x 升级**不是**直接替换。请逐条检查：

| 改动 | 影响谁 | 需要做什么 |
| --- | --- | --- |
| **二进制（ABI）不兼容**：`HJKVStorageItem.modTime` / `accessTime`、`removeItemsEarlierThanTime:` 由 32 位 `int` 改为 `int64_t` | 以预编译形式（framework、静态库、xcframework）链接 HJCache 的代码 | **必须用新头文件重新编译**，不能只替换 HJCache 二进制；否则时间戳可能被截断或读错 |
| 同上，Swift 类型由 `Int32` 变为 `Int64` | Swift 调用方 | 修改变量和参数类型；ObjC 里把结果存进 `int` 的地方改为 `int64_t` |
| `removeItemsEarlierThanTime:INT_MAX` 不再表示全部删除（现为 2038-01-19） | 用 `INT_MAX` 清空的代码 | 改传 `INT64_MAX`，或调用 `removeAllItems` |
| `HJKVStorageItem.value` 可空 | Swift 调用方 | 由 `Data` 变为 `Data?`，需要解包 |
| `HJVideoCache` 的 `getVideoForKey:`、`getImageForVideo:` 返回值可空 | Swift 调用方 | 处理可选返回值（以前没有视频时也返回 nil，只是没有标注） |
| `HJDiskCache` 的 `customArchiveBlock`、`customUnarchiveBlock`、`customFileNameBlock` 返回值可空 | 读取并调用这些 block 的 Swift 代码 | 处理可选返回值；只赋值的代码通常不用改 |
| SDBridge：`maxDiskAge == 0` 由“不限”改为“全部过期” | 把 `maxDiskAge` 设为 0 的代码 | 要永不过期，改设为负数；否则下次清理会删掉全部磁盘缓存 |
| SDBridge：内存缓存进入后台时不再清空 | 依赖退后台释放内存的 App | 需要时把 `shouldRemoveAllObjectsWhenEnteringBackground` 设回 `YES` |
| `HJImageCache` 的 `withType:` 不含内存和磁盘时回调 `NO` | 传 `0` 的代码 | 传有效的 `HJCachesType` |
| `HJKVStorageTypeSQLite` 拒绝不能转成 UTF-8 的 `filename` | 传入这类名字的代码 | 写入返回 `NO`（以前成功但文件名丢失），改传合法名字或 `nil` |
| 同一目录不能换缓存类型；已打开的实例不是所请求的类或模式时，初始化返回 `nil` | 用不同的缓存类打开同一路径的代码 | 每种缓存用各自的路径，并处理初始化返回 `nil` |
| 同一目录的 `HJImageCache` 复用已有实例，共享内存缓存和设置 | 对同一路径多次创建 `HJImageCache` 的代码，以及它的子类 | 需要独立设置时用不同路径；子类的 init 不要重置 `super` 返回的实例 |
| `data/` 里有别人的文件时，不清空也不使用这个目录 | 把缓存目录和其他文件混用的 App | 给缓存一个专用目录 |
| 数据文件的大小和写入时不同（断电、被外部改动）时，读取当作没有并删除这一条；以前返回残缺的数据，空文件则一直读不到也不清理 | 通过 `getItemFilePathForKey:`、`getPathForKey:` 等拿到路径后直接改写文件的代码；用 `fileAtPath:` 存入后仍继续写原文件的代码 | 不要改缓存里的文件：先复制出来再改，改完重新存入；文件写完整后再存入 |
| 条目里有本进程没有的类（包括嵌套在容器里的）时，读取返回 `nil` 但保留条目，以前会删除 | App 和扩展共用缓存、类改过名的 App | `containsObjectForKey:` 为 `YES` 时 `objectForKey:` 也可能是 `nil`，以读取结果为准。不再需要的旧条目要自己删除，或等限额淘汰。类改名后用 `+[NSKeyedUnarchiver setClass:forClassName:]` 对应旧名字即可读出 |
| `removeItemForKeys:`（`HJDiskCache` 的 `removeObjectsForKeys:`）遇到空的或不能转成 UTF-8 的 key 时，跳过它并删除其余的；以前含不能转成 UTF-8 的 key 时整批不删 | 传入这类 key 并检查返回值的代码 | 含这类 key 时返回 `NO`，但其余的已经删除；数据库出错时也返回 `NO`，出错的那一批（最多 256 个）不删。空的 key 以前就会跳过，但返回 `YES`。需要区分时，先过滤 key |
| 数据库文件删不掉（例如没有权限）时，`removeAllItems` 返回 `NO`，什么都不删；以前返回 `YES`，但旧条目还在，总数却是 0。启动时要清空的旧布局（1.0.x、2.x）的库删不掉时，不再当作新库打开，读写都失败，稍后自动重试 | 检查 `removeAllItems` 返回值的代码；调用各缓存“清空”方法的代码 | 返回 `NO` 时稍后重试，或改用 `removeAllItemsWithProgressBlock:endBlock:`（逐条删除）。没有返回值的清空方法在这种情况下会清空内存，磁盘上的条目仍能读到 |
| 动图按所有帧计算内存成本 | 动图多的 App | 内存图片会更早淘汰，需要时调大 `memoryCache.costLimit` |
| SDBridge 要求 SDWebImage 5.4.0 或更高 | 锁定更低版本的 App | 升级 SDWebImage |
| 最低系统版本由 iOS 11 提高到 iOS 15 | 支持更低系统的 App | 提高部署版本，或留在 3.0.x |

其他行为变化（失败时的返回值、淘汰和清空的细节等）见 README 的“升级说明”。

磁盘上的数据不需要迁移：表结构没有变，旧目录可以直接打开。

### 最低系统版本与功能基线

- 最低支持系统版本提升至 **iOS 15.0**。
- 支持 App 与 App Extension 多进程共用缓存目录（`multiProcess` 模式）及跨进程变更观察（`HJCacheObservation`）。

### Swift 互用与公开接口变更

- **【破坏性 / 64 位升级】`HJKVStorage` 时间戳全面升级为 64 位 `int64_t`**：`HJKVStorageItem.modTime`、`HJKVStorageItem.accessTime` 以及 `-removeItemsEarlierThanTime:(int64_t)time` 由 32 位 `int` 升级为 `int64_t`（**Swift 侧类型由 `Int32` 变为 `Int64`**）。SQLite 读写全面切换为 `sqlite3_bind_int64` / `sqlite3_column_int64`，内部 `HJDiskCache._trimToAge:` 采用 64 位时间戳计算与边界钳制，彻底消除 2038 年时间戳截断/溢出风险；`removeItemsEarlierThanTime:` 全部删除哨兵由 `INT_MAX` 升级为 `INT64_MAX`（`INT_MAX` 现为 2038-01-19 的真实阈值）。
- **【接口签名对齐】`HJDiskCache+SDAdditions` `-totalSize` 返回类型对齐为 `NSUInteger`**：与 `SDDiskCache` 协议声明保持一致，对 `totalCost` 非正值钳制为 `0`；同步修正头文件 `maxDiskAge` 语义注释（`< 0` 不限，`0` 全部过期）。
- **`HJKVStorageItem.value` 空安全修正**：由非空标注改为 `@property (nonatomic, strong, nullable) NSData *value;`。`getItemInfoForKey:` / `getItemInfoForKeys:` 返回的条目 `value` 为 `nil`，此前在 Swift 侧访问非可选 `Data` 会触发运行时崩溃；同时 `saveItem:` 在 `item.value == nil` 时安全返回 `NO`。
- **`HJDiskCache` 自定义 block 返回值可空标注**：`customArchiveBlock`、`customUnarchiveBlock`、`customFileNameBlock` 返回值均补充 `_Nullable` 标注（Swift 侧分别映射为 `((Any) -> Data?)?`、`((Data) -> Any?)?`、`((String) -> String?)?`），允许在 Swift 中返回 `nil` 表示归档/反归档失败或回退默认文件名。
- **`HJKVStorage.errorLogsEnabled` 线程安全**：公开属性改为 `atomic`，内部改用 `atomic_bool` 读写，消除跨线程并发读写触发的 Thread Sanitizer 数据竞争。

### SDBridge 行为变更（对齐 SDWebImage）

- **`HJDiskCache+SDAdditions` `maxDiskAge == 0` 语义修正**：`removeExpiredData` 对齐 `SDDiskCache` 约定——`maxDiskAge < 0` 表示永不过期（不限），`maxDiskAge == 0` 表示全部立即过期并清理（此前误将 `0` 当作不限）；`maxDiskSize == 0` 仍表示不限制磁盘容量。
- **`HJMemoryCache+SDAdditions` 对齐 `SDMemoryCache`**：
  - `initWithConfig:` 默认设置 `shouldRemoveAllObjectsWhenEnteringBackground = NO`（仅在内存警告时清空，不再在进入后台时清空，与 `SDMemoryCache` / `NSCache` 一致）。
  - 通过关联对象挂载轻量私有 KVO 观察者动态同步 `config.maxMemoryCost` 与 `config.maxMemoryCount` 至 `costLimit` / `countLimit`（`0` 映射为 `NSUIntegerMax`），观察者在其 `dealloc` 中自动注销 KVO，不重写分类 `dealloc` 且无循环引用。
  - `sd_config` 关联策略由 `OBJC_ASSOCIATION_RETAIN_NONATOMIC` 改为 `OBJC_ASSOCIATION_RETAIN`（`HJDiskCache+SDAdditions` 同步加固）。

### 稳定性与并发修复

- **未初始化互斥锁销毁 UB 修复**：在 `HJDiskCache`、`HJKVStorage`（含 `_initForClosing:`、`_HJKVProcessLock`、`_HJKVCheckpointer`）、`HJResourceCache` 以及内部锁封装（`_HJDiskWriteEntry`、`_HJOpeningLock`、`_HJDiskWriteOrder`、`_HJCommonCacheKeyWrite`、`HJCommonCache._diskLock`）中记录初始化标志，仅在 `pthread_mutex_init` / `pthread_rwlock_init` 成功后再于 `dealloc` 执行销毁，防止初始化提前失败或复用已有实例时触发未定义行为。
- **`HJMemoryCache` 通知回调 TOCTOU 崩溃修复**：`_appDidReceiveMemoryWarningNotification` 与 `_appDidEnterBackgroundNotification` 先将 `didReceiveMemoryWarningBlock` / `didEnterBackgroundBlock` 读取到局部变量后再判空调用，避免并发清空 block 导致空指针调用崩溃。
- **`HJKVStorage._initForClosing:` 补全关闭超时字段**：主线程延后关闭路径补拷 `_activityStartTimeout`（以及原子拷贝 `_errorLogsEnabled` 与 `_lockInitialized`），确保在 App Group 共享容器中异步关闭数据库时 `_beginClosingActivity` 真正等待系统分配后台活动时间。
- **`HJMemoryCache` 淘汰释放策略一致性修复**：`_trimToCost:`、`_trimToCount:`、`_trimToAge:` 在锁内同时快照 `releaseAsynchronously` 与 `releaseOnMainThread`，锁外按同一套规则释放，修复 `releaseAsynchronously == NO` 时仍强制异步释放的问题；被淘汰的节点也不再落入调用方的 autorelease pool。
- **`HJMemoryCache` 的对象不再偶尔在错误的线程释放**：设置 `releaseOnMainThread` 后，从其他线程替换、删除、淘汰或 trim 的对象，偶尔仍在那个线程上释放；默认的异步释放也偶尔在调用线程上释放。原因是对象交给目标队列后，调用方还留着一份引用，目标队列先执行完时，最后一份就在调用方手里。查找正好和淘汰同时发生时也可能这样。以前的版本都有这个问题，`HJCommonCache`、`HJImageCache`、`HJResourceCache` 的内存缓存同样受影响。现在交出后不再持有，公开接口不变。
  - 缓存只决定自己那份引用在哪里释放：App 还持有对象（包括 `objectForKey:` 刚返回的），或上层缓存还在把它写入磁盘时，在最后一份引用放手的地方析构。头文件补充了 `releaseOnMainThread` 和 `releaseAsynchronously` 的说明。
- **`HJCommonCache` 异步写盘失败内存 `cost` 修正**：`storeObject:forKey:completion:` 在 `[diskCache _archiveObject:]` 成功后立即调用 `_finalizeCost:forKey:writeToken:`（与同步路径保持一致），防止磁盘写入失败导致驻留内存条目 `cost` 永久为 `0` 而绕过 `costLimit`。
- **`HJKVStorage` 初始化失败退避修复**：`_dbCheck`、`_resetLocked` 及 `_mayWipeLocked` 在 `_dbOpen` 成功但 `_dbInitialize` 失败并调用 `_dbClose` 后，立即记录 `_lastOpenErrorTime = CACurrentMediaTime()`，避免绕过 `kMinReopenInterval` 退避窗口而高频重试。
- **`HJKVStorage` 多进程损坏重建全量失效广播**：`_repairDamage`（及 `_startupOpenLocked`）在 `multiProcess` 模式下完成损坏库重建后，向其他进程广播全量失效，防止重建丢失的行在其他进程的内存缓存里残留。重建结果延后安装、或装上后没能立即打开时，也会在数据库打开后广播。重建会保留可读条目，所以不算“全部删除”：其他进程进行中的 `removeAllItemsWithProgressBlock:endBlock:` 和批量 `removeItemForKeys:` 会继续删完，不会提前结束。
- **`HJKVStorage` 退后台收尾主线程及时唤醒**：主线程在后台活动过期后的停用期间使用存储时，立即唤醒并结束停用，不再最多阻塞 100 ms；只在停用期间发信号，平时的读写没有额外开销。
- **`HJKVStorage` SQLite 模式 `filename` UTF-8 校验与完整长度绑定**：`HJKVStorageTypeSQLite` 写入非空 `filename` 时拒绝非法 UTF-8（如孤立代理对，避免静默存成 `NULL`）并以显式字节长度绑定（避免嵌入 `NUL` 截断）。
- **`HJDiskCache` 剩余空间查询路径与 `NaN` 裁剪防护**：`_HJDiskSpaceFree` 改为查询实例 `_path` 所在文件系统（空路径回退 `NSHomeDirectory()`）；`_trimToAge:` 入口优先过滤 `isnan(ageLimit)`，消除 `NaN` 转整型未定义行为（保留 `-INFINITY` 清空与 `+INFINITY` 不裁剪）。
- **`HJMemoryCache` 保留键集合去重**：`_removeAllObjectsExceptForKeys:releaseAfter:` 对收集到的节点按指针去重，防止重复 `keys` 造成双向链表自环与计数/成本损坏。
- **`HJImageCache` 与 `HJVideoCache` 回调与写入一致性加固**：
  - `getImageDataForKey:withBlock:` 与 `getVideoDataForKey:withBlock:` 在 `key == nil` 且 `block != nil` 时改为在主队列异步回调 `block(nil)`，保证任意路径都回调一次。
  - `HJImageCache` 的 `setImage:imageData:forKey:withType:completion:` 当 `type` 既不含 `HJCachesTypeMemory` 也不含 `HJCachesTypeDisk` 时直接回调 `NO`，不再误报 `stored = YES`。
  - `HJVideoCache` 的 `storeAsset:` 合并为单次 `PHImageManager` 请求，导出失败时直接复用同一 `playerItem.asset` 的本地文件 URL 回退；头文件明确标注 `withType:` 参数被忽略、始终仅存磁盘。
- **`HJKVStorage` 清空后检查点一直失败的修复**：清空、重建或目录被替换期间，已排队的后台检查点可能重新打开正在删除的数据库，之后 `flushManifest` 返回 `NO`，后台检查点也不再生效（数据不丢，仍在 WAL 里）。现在从关闭旧库到打开新库之间，检查点不能打开数据库；检查点的连接首次读取失败时也会关闭，下次重试。
- **`HJKVStorage` 持续密集写入时 WAL 不再无限增长**：写入一直比后台检查点快时，WAL 会随写入量增长，停止写入 2 秒后才截断。现在后台检查点发现超过 32MB 就在锁内清空一次。写入高峰中偶尔会多等几毫秒到十几毫秒（模拟器实测最长 15ms），吞吐不变。
- **`HJKVStorage` 后台检查点来不及执行时，主线程以外的写入会限制 WAL 的大小**：CPU 占满时后台检查点可能很久得不到执行，上一条不起作用，WAL 仍会随写入量增长。现在写入方每 128 次写入或 4MB 检查一次，超过 64MB 就自己在锁内清空。
  - 触发清空的那次写入会慢几十毫秒（模拟器实测约 60ms，真机没有测）。清空时持有锁，其他线程的读写要等它结束，主线程也一样（模拟器实测最长约 60ms）。后台检查点跟得上时不会发生。
  - 主线程的写入不清空，由下一次其他线程的写入马上处理。只在主线程写入、后台检查点又跟不上时，WAL 没有上限。
  - 有其他连接或进程正在读或合并 WAL 时不等待，写入照常成功，WAL 再增长 32MB 后重试，这段时间会超过 64MB；两次检查之间写入的部分和单个大值也可能超过。
- **`HJMemoryCache` 在 CPU 繁忙时及时释放内存**：异步释放和自动清理以前用低优先级队列，CPU 占满时可能很久得不到执行，淘汰或清空后内存仍被占用。现在改用默认优先级，`HJDiskCache` 的自动清理也一样。`releaseOnMainThread`、`releaseAsynchronously` 的含义不变。自动清理的某一轮仍可能推迟。
- **`HJVideoCache` 的 `generateImageFromVideo:` 改用用户发起级优先级**：以前用后台优先级，CPU 繁忙时可能很久没有回调。仍不承诺完成时间。
- **`HJKVStorage` 多进程模式下，写入不再被慢读取一直挡住**：多个线程不停读取、单次读取又慢（慢磁盘、很大的内联值），同时其他进程也在频繁写入时，写入可能很久都不返回。原因是写入轮到之后只等约 10 毫秒，前面的读取没读完就放弃重来。现在新来的读取会先等这次写入，写入等前面的读取读完就能执行。读取快时速度没有可测出的变化，单进程模式不受影响。
  - 代价：读取慢时，刚开始的读取（包括主线程上的）要多等这一次写入；写入等待期间，其他进程不能写入。模拟器实测：5 个线程连续读、每次 3 毫秒时，单次读取最长从约 29 毫秒变为约 34 毫秒。每次读取最多让一次写入先走，不会反过来被连续的写入挡住。
  - 仍可能等待的情况：前面的读取加起来超过 1 秒时，写入会先让其他进程写，再重新等，可能重复多次；它不会丢失，也不会没写成就返回成功。在后台没有运行时间时，仍只等约 10 毫秒；运行时间用完时立刻放开，避免带着文件锁被挂起。
- **`HJKVStorage` 多进程总数修复**：进程取得跨进程锁时还没有打开数据库，打开并写入后在放锁前被终止时，其他进程会继续使用旧的条数和总大小。现在一取得锁就把共享的总数标为无效，之后重新统计。
- **`HJImageCache` 不再把截断的图片数据当作图片存储**：传入的 `imageData` 不完整（例如下载中断）时，以前可能原样存为图片，之后读出来下半部分是灰的。现在按格式的结构检查 JPEG、PNG、GIF、WebP、HEIC 和 AVIF 是否提前结束；截断时改存 `image` 的编码结果，`getImageDataForKey:` 仍返回传入的数据。已经存下的条目不受影响。
- **`HJResourceCache` 存储视频资产时持有资产到复制结束**：以前复制相册原文件前只留了 URL，资产可能已释放，文件的读取权限可能随之失效。
- **`HJKVStorage` 读取时核对数据文件的大小**：默认持久性下断电，或文件被外部截短、加长时，以前会把残缺的数据当作完整的值返回；空文件则一直读不到，却一直占着条目。现在读取值、扩展数据和文件路径时，大小和索引不一致就当作没有，持锁复核后删除这一条；期间写入的新值不受影响。没有文件标识的条目（1.0.x 写入，或从备份恢复）只检查是否为空，因为 1.0.x 记录的大小不一定等于文件长度。
- **`HJDiskCache` 不再删除本进程缺少类的条目**：例如扩展读取 App 存的模型。这类条目读取为 `nil` 并保留，有这个类的进程仍能读到；真正损坏的条目照旧删除。
- **`HJKVStorage` 批量删除不再因一个无效 key 整批失败**：跳过无效 key，删除其余的，返回 `NO`；数据库出错时仍整批回滚。
- **`HJKVStorage` 清空失败后能自动恢复**：数据库已损坏、当时又删不掉时清空失败，以前即使后来有了权限，本次运行里也一直不能写。清空后新库暂时打不开、期间目录又被删除或文件损坏时也一样。现在下次访问按启动流程打开，会重建损坏的库、补齐目录；只是暂时打不开的库不会被删除，旧数据保留。
- **`HJKVStorage` 重新打开时目录又被删除，不再停用 2 秒**：使用中的目录被删除后，下一次写入会重新打开数据库。这时目录若又被删掉（例如同一次删除还没结束），以前按“打不开”处理，约 2 秒内写入都失败、读取都未命中。现在下一次使用马上再试，连续最多 16 次，之后恢复每 2 秒一次，打开成功后重新计数。
  - 碰上的那一次写入仍可能返回失败。多进程模式下它不在原来的锁里重试，由下一次使用先取得新目录的锁再打开，不影响其他进程刚建好的数据库。
  - 仍可能等 2 秒的情况：连续 16 次都没成功；第一次创建缓存或调用 `removeAllItems` 的过程中目录被删；目录或数据库文件建不出来（没有权限、磁盘满）。数据库损坏、值的格式不符、取不到进程间的锁时，处理也和以前一样。
- **`HJKVStorage` 清空失败如实返回**：数据库文件删不掉时不动 WAL 和数据文件，重新打开原来的库，重新统计总数，返回 `NO`。SDWebImage 桥接只清磁盘而失败时，同时移除内存里清空之前的图片，避免内存和磁盘不一致。
- **文档与 CI 完整性增强**：修正 `README.md` 中 `HJResourceCache` 不可用 `+new` 示例；同步更新 `docs/ARCHITECTURE.md` 全部过期架构描述与测试布局；`.github/workflows/ci.yml` 增加对 `HJCacheDemoTests.swift`（Swift Testing）实际执行通过的校验。

## [3.0.0]

- 历史版本基线（详见 Git 历史记录）。
