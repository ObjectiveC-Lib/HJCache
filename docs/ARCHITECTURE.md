# HJCache 架构说明

适用版本：3.1.0

## 概览

HJCache 3.1.0 是一个 iOS 15+ 的 Objective-C 缓存库，分四层：最底层 HJKVStorage 用 SQLite 索引加数据文件存字节，HJMemoryCache 和 HJDiskCache 在它之上提供内存与磁盘缓存，HJCommonCache 把两者组合成两级缓存，最上层是面向业务的图片、视频、资源缓存和 SDWebImage 桥接。库代码（.h 加 .m）约 11,300 行，分三个子模块发布，CocoaPods 的 subspec 与 SwiftPM 的 product 一一对应、共用同一套源码目录。

| 子模块 | 目录 | 包含 | 依赖 |
| --- | --- | --- | --- |
| Core（默认） | HJCache/Core | HJKVStorage、HJMemoryCache、HJDiskCache、HJCommonCache | UIKit、QuartzCore、CoreFoundation；系统 SQLite 运行时加载 |
| Default | HJCache/Default | HJImageCache、HJVideoCache、HJResourceCache | Core、Photos、AVFoundation、ImageIO、UniformTypeIdentifiers |
| SDBridge | HJCache/SDBridge | HJCommonCache、HJDiskCache、HJMemoryCache 的 SDWebImage 适配分类 | Core、SDWebImage（5.4.0 起） |

主要代码量集中在 HJKVStorage.m（约 4,000 行）、HJDiskCache.m（约 1,100 行）和 HJResourceCache.m（约 1,050 行），其中很大一部分是说明设计的注释。

![HJCache 分层结构](images/architecture.png)

业务缓存（视频缓存只用磁盘）和 HJCommonCache 都直接持有 HJMemoryCache 与 HJDiskCache；所有磁盘读写最终经过 HJKVStorage，再由它调用运行时加载的系统 SQLite。

本文按文件逐个说明：职责、公开接口、内部结构与算法、线程模型、一致性与持久性、淘汰策略、性能要点和使用约束。最后两节汇总全库的同步机制和易错点，并介绍测试与基准工具。

## 发布与头文件

### Package.swift

- swift-tools-version 5.5，平台 iOS 15。三个 product：HJCache（target 路径 HJCache/Core）、HJCacheDefault（HJCache/Default，依赖 HJCache）、HJCacheSDBridge（HJCache/SDBridge，依赖 HJCache 和 SDWebImage `from: "5.4.0"`）。
- 每个 target 的 `publicHeadersPath` 都是 `.`，直接沿用 CocoaPods 的目录布局，所以 podspec 和 Package.swift 共用源码。
- 不链接 sqlite3：Core 只链接 UIKit、QuartzCore、CoreFoundation（原因见 HJKVStorage）；Default 额外链接 Photos、AVFoundation、ImageIO、UniformTypeIdentifiers。

### HJCache.podspec

- 版本 3.1.0，`default_subspec = 'Core'`；顶层 `source_files` 只有 HJCache/Core/HJCache.h。
- subspec Core（HJCache/Core/*.{h,m}）、Default（依赖 Core，加 Photos、AVFoundation、ImageIO、UniformTypeIdentifiers）、SDBridge（依赖 Core 和 `SDWebImage', '~> 5.4'`）。
- SDWebImage 的下限与 SwiftPM 一致（5.4.0 起，不跨到 6.x；更早的版本没有 `sd_extendedObject`）；桥接代码用到的 SD 接口按 5.x 编写。

### HJCache.h（伞头文件）

- 引入 Core 的六个头文件。框架形式（`<HJCache/...>`）和引号形式都支持。
- Default 和 SDBridge 的伞头只在 `__has_include(<HJCache/HJCacheDefault.h>)` / `<HJCache/HJCacheSDBridge.h>` 成立时引入，**只用尖括号形式**：在 SwiftPM 下，引号形式会找到其他 target 的头文件，把它们拉进 HJCache 模块，造成 HJCache → HJCacheDefault → HJCache 的模块循环。

### HJCacheDefine.h

- 定义 `HJCachesType`（NS_OPTIONS）：`Memory = 1 << 1`、`Disk = 1 << 2`、`All = Memory | Disk`。注意取值从 2 开始，不是 1。图片缓存和视频缓存的 `withType:` 参数用它。
- 定义 `HJVideoAssetStorage`（视频 PHAsset 的存法）：`MediumQuality = 0`（默认，中等质量重新编码成 MP4）、`Original = 1`（复制资源自己的文件；没有本地文件时用 Passthrough 导出）、`Passthrough = 2`（不重新编码导出，MP4 装不下时用 MOV）。HJVideoCache 的 `assetStorage` 和 HJResourceCache 的 `videoAssetStorage` 用它。

### HJCacheDefault.h、HJCacheSDBridge.h

- 各自子模块的伞头文件，同样同时支持框架形式和引号形式。

## Core

### HJKVStorage（HJKVStorage.h / HJKVStorage.m）

**职责。** 唯一直接碰磁盘的类。一个目录对应一个实例，负责把 key 对应的字节存进 SQLite 索引或数据文件，并维护计数、大小和访问时间。不做归档、不做限额判断，只提供按大小、时间、数量删除的原语。

**目录布局**

| 路径 | 内容 |
| --- | --- |
| manifest.sqlite（及 -wal、-shm） | manifest 表：key、filename、size、inline_data、modification_time、last_access_time、extended_data、file_id（数据文件的 inode，旧库打开时自动加列）；主键 key，按 last_access_time 建索引，文件行另按 filename 建部分索引（查文件名是否被占用；旧库打开时自动补建）。hj_meta 表记录数据库文件自身的 inode |
| data/ | 每个以文件存储的值一个文件 |
| trash/ | 待删除的文件，后台串行队列批量删除 |
| tmp/ | 写入中的临时文件，写完后 rename 进 data/；崩溃残留超过 10 分钟的在启动时清理。按 ctime 判断：移动、克隆进来的文件保留原来的修改时间，可能很旧，而 ctime 是进入 tmp/ 的时刻。只清理 UUID 名字的文件（trash/ 也一样） |
| shared | 只在多进程模式下有：跨进程锁和共享内存，见“多进程” |
| version | 布局版本号，当前为 "3"；更早的版本号（2.x 的 manifest.plist）整体清空一次，再写入版本号；更新的版本号（新版 App 写的，降级后读到）不删除也不打开；文件不存在、为空或不是数字时，先看现有数据库是不是 3.0.0 及以后的布局（1.0.x 没有版本文件）。读不了（EPERM 等，不是“不存在”）时不清空，见下文“打开” |

**三种存储类型（HJKVStorageType）**

| 类型 | 值存在哪 | 约束 | 典型使用者 |
| --- | --- | --- | --- |
| File = 0 | 全部是 data/ 下的文件 | 必须给 filename，否则保存返回 NO | HJResourceCache 的视频、音频桶；SD 桥接的 HJDiskCache |
| SQLite = 1 | 全部是数据库 blob | filename 只作为元数据保存 | 小对象缓存 |
| Mixed = 2 | 有 filename 的存文件，没有的存 blob | HJDiskCache 只给超过内联阈值（默认 20KB）的值分配文件名 | HJDiskCache 默认、图片缓存、资源缓存的图片和 Other 桶 |

一行是否拥有数据文件，以 `inline_data is null` 判断，而不是看 filename 列：SQLite 类型的行也可能有 filename。

**公开接口要点**

- 保存：`saveItemWithKey:value:filename:extendedData:`；`saveItemWithKey:fileAtPath:moveFile:filename:extendedData:` 把已有文件入库，存为文件时用 rename（moveFile YES）或复制（APFS 上是 clone），字节不经过内存；存为内联值时先映射读入，成功后按需删除源文件。移动后没能入库（索引写入失败、目录不可写等）时，用 `RENAME_EXCL` 把文件放回原处（`_discardTempFile:source:`），inode 和修改时间不变；原处已有新文件时不覆盖，删除移来的文件。进程在两步之间结束时放不回去。
- `updateItemExtendedData:forKey:` 只改扩展数据列，不读写值；key 不存在时返回 NO，什么也不写。
- 扩展数据为 nil 时存 NULL，长度为 0 时存空 BLOB，读取时分别得到 nil 和空的 NSData。
- 删除：`removeItemForKey(s):`、`removeItemsLargerThanSize:`、`removeItemsEarlierThanTime:`、`removeItemsToFitSize:`、`removeItemsToFitCount:`、`removeAllItems`、`removeAllItemsWithProgressBlock:endBlock:`。
- 读取：`getItemForKey:`（值和扩展数据，算一次访问）、`getItemInfoForKey:`（只要元信息，不算访问）、`getItemValueForKey:`、`getItemExtendedDataForKey:`（不读值，但会 stat 数据文件确认存在，算一次访问）、`getItemFilePathForKey:`（数据文件路径；内联值、不存在或文件丢失时为 nil，不算访问）。
- 状态：`itemExistForKey:`、`getItemsCount`（int，超过 INT_MAX 时截断）、`getItemsSize`（int64_t）。
- `flushManifest`：写回待写的访问时间，并在 checkpointer 连接上做一次 PASSIVE 检查点。访问时间没写成或检查点出错时返回 NO；其他连接正忙不算出错。不调用它也不会丢已提交的修改。

**运行时加载系统 SQLite。** `HJSQLite()` 用 `dlopen("/usr/lib/libsqlite3.dylib", RTLD_LAZY | RTLD_LOCAL)` 加 `dlsym` 取得 20 个函数，只做一次（dispatch_once），句柄不关闭。源码里不 `#import <sqlite3.h>`（开启 clang modules 时这一句就会给目标文件加上 `-lsqlite3` 自动链接），工程配置里也不链接 `-lsqlite3`。原因：静态链接时，排在静态 SQLCipher（WCDB、FMDB/SQLCipher 等）前面的 `-lsqlite3` 会让 SQLCipher 自己的调用绑定到系统库，数据库静默失去加密。RTLD_LOCAL 让 HJCache 完全不参与 App 的符号解析。一个进程里两份 SQLite 是安全的，只要它们不打开同一个数据库文件。任何符号缺失或加载失败，`initWithPath:type:` 返回 nil。

**SQLite 配置**（`_dbInitialize`）

| pragma | 值 | 作用 |
| --- | --- | --- |
| busy_timeout | 1000 毫秒 | checkpointer 连接可能短暂持有 WAL 锁；没有 busy handler 时，这一刻的写入会立即以 SQLITE_BUSY 失败、条目丢失。设置后改为有上限地等待 |
| journal_mode | wal | 读写不互相阻塞，提交只追加 WAL |
| synchronous | normal（`durability` 为 Full 时是 full，并开 fullfsync、checkpoint_fullfsync） | WAL 下断电可能丢最后几次提交，但不会损坏 |
| wal_autocheckpoint | 0 | 关闭自动检查点，检查点由下面的机制在锁外执行 |
| journal_size_limit | 4MB | SQLite 重新开始 WAL 时截回 4MB。只有某次写入开始时 WAL 已全部合并，才会重新开始；写入一直比检查点快时不会发生，由下面的大小上限处理 |

连接以 `SQLITE_OPEN_NOMUTEX` 打开（同步由 HJKVStorage 自己的锁负责）。预编译语句按 SQL 文本缓存在 CFDictionary 里，取出时先 reset 再 `clear_bindings`：可选参数没绑定时必须是 NULL，不能残留上一次的值。每条语句执行完立即 reset，尽快释放读写锁。

**线程模型。** 一把 `pthread_mutex_t`，属性为 `PTHREAD_MUTEX_POLICY_FAIRSHARE_NP`（公平锁）：连续的删除或写入不会饿死读，反之亦然。锁保护数据库连接、计数、待写访问时间，以及必须和索引保持一致的元数据系统调用（rename 进 data/、删除或移进 trash/）。数据文件的字节读写不持锁：

- 写文件：先写到 tmp/ 下的唯一文件（`open(O_CREAT | O_EXCL)` 加循环 `write`，比 `-[NSData writeToFile:]` 便宜；tmp/ 被外部删掉时重建一次再试），再在锁内 rename 到 data/ 并登记索引。key 不能为空，且必须能转成 UTF-8（含半个代理对的会被拒绝：否则会被存成 NULL，再也读不到）；key 按完整的 UTF-8 字节绑定，含 NUL 的 key 互不混淆。读取 SQLite 文本及枚举文件时保留键和文件名开头的 U+FEFF 字符。文件名必须是单个路径组件：不含 `/` 和 NUL，不是 `.` 或 `..`，不超过 255 个字符（UTF-16）；`:`、`\` 是普通字符，HJDiskCache 为 `a.jpg:large` 这类 key 生成的默认文件名就带有它们。首选名已占用，或文件系统因字符拒绝它时（EILSEQ，例如 U+FFFE 和未分配的码位，事先无法判断），改用唯一文件名，尽量保留扩展名；扩展名也被拒绝时不带扩展名。同一个 key 的并发写以最后一次成功提交为准。已有的行用 UPDATE 原地更新，不重写没有变化的索引。提交成功后才清理旧文件，失败时清理本次写入的文件。所以每次覆盖写都会换一个文件：之前取得的路径随之失效，需要时重新取。
- 读文件：锁内查行，锁外读文件。文件不存在时再次进锁检查：行仍指向同一个文件且文件仍然缺失才删除该行；行已被替换就用新行重试，最多 3 次。
- 核对大小（`HJFileMatchesRow`）：读值、读扩展数据、取路径和分批移动时，文件长度要和行里的 size 相同，否则和文件缺失一样处理：持锁重新读行、重新 stat，用这一刻的行和文件比较，仍不一致才删除该行。写入总是换新文件，再在锁内登记，所以正在被覆盖的条目不会误删。没有 file_id 的行只要求文件不为空：1.0.x（降级后可能写同一个库）把 size 存成 32 位，并且先原地覆盖文件、再更新行，长度不同不能说明损坏；而任何版本都不会存空值。启动扫描不逐个 stat 文件，所以只在读到时发现。`itemExistForKey:` 和 `getItemInfoForKey:` 不看文件。
- 删除：文件确认没有被其他行引用后，不超过 256KB（`kUnlinkInPlaceSize`）的在锁内直接 unlink，耗时和一次 rename 相当，还省掉后台再删一遍；更大的释放空间较慢，锁内只 rename 进 trash/（rename 失败且不是 ENOENT 时就地 unlink）；解锁时如有需要，调度一次清空 trash 的任务。清空任务用原子标志合并，连续多次删除只调度一遍；任务开始时先清标志，执行期间新进 trash 的文件会再调度一遍。
- 内联值在锁内整体拷入拷出，所以单个内联值和扩展数据都限制在 256MB 以内，超过返回 NO。
- 数据文件超过 1MB 时用 `NSDataReadingMappedIfSafe` 内存映射；更小的用 `open/fstat/read` 读进 malloc 的缓冲区，再 `dataWithBytesNoCopy`。

**读操作不写库。** 访问时间先记在内存字典 `_pendingAccess` 里，攒到 256 条时用一个事务写回；在按访问时间删除之前（`_dbEnumerateByAccessTime`、`removeItemsEarlierThanTime:`）、`flushManifest` 和关闭连接时也会先写回。保存或删除某个 key 时，会丢掉它待写的访问时间。写回失败时整个事务回滚，待写的访问时间全部保留，依赖它的淘汰停止并返回 NO；读操作触发的写回失败后，再攒 256 条才重试。`getItemInfoForKey:` 返回的 accessTime 会优先取内存里待写的值。

**计数与总大小。** `_itemCount`、`_itemSize` 是 int64 运行总计，读取 O(1)。打开时不计算（缓存常在启动时打开，往往到后来的 trim 才需要总计），第一次被用到时用 `select count(*), ifnull(sum(size), 0)` 扫一遍加载，之后每次插入、替换、删除同步更新。批量删除事务回滚时标记为失效，下次用到再重新加载；重置后的新库直接置为 0 且有效。

**WAL 检查点**

1. 后台被动检查点：每次提交都计数，累计 128 次写入或 4MB 写入量时，在 checkpoint 串行队列上、用独立的 `_HJKVCheckpointer` 连接做 PASSIVE 检查点，不占存储锁。调度用原子标志合并。新连接先执行一次 `select count(*) from sqlite_master` 才能发现 WAL；这一步失败就关掉连接，下次检查点再试。数据库要被删除、替换或重新打开时，先关闭这个连接并禁止它再打开（`closeInvalidating:`），等存储自己打开数据库后才放开（`allowOpening`）：已经排队的检查点若在中间打开，会一直连着已删除的旧库，之后的检查点都会失败。
2. 空闲截断：每次写入递增 `_writeSerial`，并确保有一个 2 秒后的空闲检查任务。任务发现期间又有写入就再推迟 2 秒；否则先在锁外做一次 PASSIVE 检查点，再进锁，确认这期间仍无写入后，在主连接上做 TRUNCATE 检查点，把 WAL 清到 0 字节。此时 checkpointer 连接通常空闲，只有另一个线程的 `flushManifest` 可能重叠，这时跳过本次截断。没有空闲截断，WAL 会一直保持历史最大尺寸，也增加下次启动的恢复工作。 TRUNCATE 期间 `busy_timeout` 设为 0：另一个进程正在读 WAL 时立即放弃，不让其他线程和进程等（以前最多占锁 1 秒），2 秒后再试，最多 5 次。
3. 大小上限（`_limitWALSize`）：写入一直比检查点快时，WAL 不会重新开始，会随写入量一直增长（实测连续写 300MB 时到 380MB）。所以每次后台检查点之后，WAL 超过 32MB（`kMaxWALSize`）就先在锁外再合并一次，再在锁内做 TRUNCATE，只需合并这期间新写入的部分。模拟器上 Release 实测：WAL 最大 34–38MB，读写最长等待 1.4–15ms（不设上限时多为 1–4ms），吞吐没有下降。有连接正在读 WAL 时放弃这次，下次检查点再试，所以那段时间仍可能超过上限。
4. 写入方的上限（`_emptyLargeWALLocked`）：CPU 占满时后台检查点可能很久得不到执行，前三条都不起作用（实测检查点队列停住时，写 117MB 数据 WAL 到 343MB）。所以写入方安排检查点时（128 次写入或 4MB）先 `stat` 一次 WAL，超过 64MB（`2 * kMaxWALSize`）就自己在锁内做 TRUNCATE（只在主线程以外），此时事务已经提交，批量写入也一样。
   - 本进程的后台检查点正在进行时，先等它这一次结束（`pause`），再清空：它不会等存储锁，不会死锁。
   - 其他连接正在读，或其他进程正在合并时，TRUNCATE 立即返回忙（`busy_timeout` 为 0），写入照常成功。没清空时记下当时的大小，WAL 再增长 32MB 才试下一次，不会每次写入都试。
   - 主线程的写入不清空，只记下 `_emptyWALAtNextWrite`；下一次其他线程的写入马上清空，不必等满 128 次或 4MB。按实际执行的线程判断，批量写入和 `dispatch_sync` 也一样。主线程仍照常安排后台检查点。所以只在主线程写入、后台检查点又跟不上时，WAL 没有上限。
   - 清空由触发它的那次写入承担，期间持有 `_lock`，其他线程的读写都要等，主线程也一样。模拟器 Release 实测（真机没有测），检查点队列停住、连续写 10KB 的值：写入方最长一次约 60ms，主线程的读和写最长也等约 60ms；写入方的吞吐低约 7%（以前把合并推迟到以后；各轮波动约一成），WAL 最大由 342MB 降到 66MB。检查点正常时不会触发。
   - 仍可能超过 64MB 的情况：两次检查之间写入的部分、一次写入的单个大值，以及一直有连接在读的时候。
5. 按大小或数量的 trim 只有删除不少于 32 条时才立即调度检查点；小 trim（HJDiskCache 每次超限写入后都会触发）按普通写入计数。每次 trim 都做检查点曾让超限写入高峰的吞吐下降约 20%。按大小删除（`removeItemsLargerThanSize:`）、按时间删除和带进度的全部删除只要删了条目就调度检查点。

**删除原语的边界值**

| 方法 | 不限制 | 小于等于 0 |
| --- | --- | --- |
| `removeItemsToFitSize:`（int64_t） | INT64_MAX 直接返回 YES | 等同 `removeAllItems` |
| `removeItemsToFitCount:`（int） | INT_MAX 直接返回 YES | 等同 `removeAllItems` |
| `removeItemsLargerThanSize:`（int64_t） | INT64_MAX 直接返回 YES | 等同 `removeAllItems` |
| `removeItemsEarlierThanTime:`（int64_t，Unix 秒） | 小于等于 0 直接返回 YES | INT64_MAX 等同 `removeAllItems` |

按大小、数量淘汰时先写回访问时间，再按 last_access_time 升序遍历（走 last_access_time 索引，取够一批就停）。访问时间精度是秒，同一秒内的条目顺序不确定。

**分批删除**（"Removals in batches"，`_removeInBatches:`，每批 `kRemoveBatchSize` = 256 行）：按数量、大小、时间、"大于某大小"的 trim，以及 `removeItemForKeys:` 超过 256 个 key 时，每批一个事务，提交后才删除该批不再被引用的文件（大文件移进 trash/），批与批之间释放锁。以前一次 trim 在一个事务、一次持锁里删完：File 类型 1 万删到 5 千要约 0.5 秒的 rename（移入 trash/），期间这个存储的读写全部等待。 取 key 的查询必须完整读完（`SQLITE_DONE`，或本批已取够）才算数：中途出错时这一批不删，接口返回 NO。 按键删除在各批之间检查数据库是否被替换或重置，发现变化即返回 NO。
- 批内：一个事务删行，提交成功后在同一次持锁里删除文件，所以其他线程看到行和文件一起消失。事务失败时回滚，文件不动；提交后、删文件前进程被杀，留下的孤儿文件由启动扫描清理。
- 每批单独提交：中途中断只会少删几批，不会有删了一半的行；下次 trim 补上。
- trim 每批重新选择：用当时的总计和访问时间（按时间删除时每批先写回访问时间），所以期间写入的 key 是新访问，不会被当作旧条目删掉，限额按每批执行时的实际内容判断。给定 key 列表的删除按列表切片。
- 检查点：一次删除累计不少于 32 条时调度。
- trash/ 只在最后一批之后清空一次：每批放锁后就清，会和后续批次往 trash/ 的 rename 争用目录（真机 File 1 万→5 千 399ms 变 484ms）。大文件已经移出 data/，这只把释放空间推迟到整个删除结束。
- 2026-12-17 起删除文件的方式变了（小文件直接 unlink），模拟器上 File 1 万→5 千比之前快约 16%。
- 效果与代价（iPhone 17 Pro 真机）：File trim 期间读最长 350ms → 25ms，Mixed 15.5ms → 2.2ms；trim 总耗时 File +15%（351 → 405ms），Mixed/SQLite 多 4–11ms，来自每批一次加锁、提交和重新选取。

**全部删除的两种方式。** `removeAllItems` 是重置：关闭 checkpointer 和主连接，先删主库文件；删不掉时（不是文件不存在）其他文件一概不动，重新打开原来的库，总数重新统计，返回 NO。清空后库仍打不开时（原来的库或新库），下次访问按启动流程打开（`_needsStartup`）：只有启动流程会重建损坏的库、补齐目录；只是暂时打不开的库不会被删除。删掉后再删 WAL 等其他文件，把整个 data/ 移进 trash/ 后重建，再重新打开并初始化，速度与条目数无关。`removeAllItemsWithProgressBlock:endBlock:` 则先取出全部 key，每 32 个一批、每批一个事务删除，批与批之间释放锁，进度回调在锁外调用（回调里可以使用这个存储），全部成功后调度检查点。每次清空单独记录原始键集合。写入值或更新扩展数据成功后，从所有进行中的集合移除该键。每批持锁筛选仍在集合内的键并删除，跳过的键也计入进度。key 只属于取出它们的那个数据库：批与批之间目录被替换时停止并报告错误，新目录里的同名条目不动；期间调用了 `removeAllItems` 时，要删的已经都没了，直接正常结束，之后写入的条目保留。

**持久性与恢复**

- 文件先写 tmp/ 再 rename，不会出现半个文件。进程在一次写入或删除期间被杀，可能留下临时文件或没有行的数据文件，分别由临时文件清理和数据文件扫描处理。已提交的修改在 WAL 里，进程被杀不会丢，不依赖进入后台或终止通知。
- 值为空（length 0）的保存一律拒绝；读到没有可用值的行（例如空行）时将其删除。
- 打开连接失败会记录时间，`_dbCheck` 两次重试至少间隔 2 秒，不限次数。例外：重新打开时目录又被删除，见下面的“目录被删除或替换”。

**打开**（"Opening"，`_startupOpenLocked`）。只有确认数据不可用时才清空目录，暂时打不开时保留一切：

| 情况 | 处理 |
| --- | --- |
| version 文件的版本号比 3 小 | 旧布局：重置目录，写入版本号 |
| version 文件的版本号比 3 大 | 更新版本的布局：不删除任何东西，存储保持未打开（降级期间没有磁盘缓存）。两种清空也都返回失败：`_resetLocked` 每次先读版本文件（`_mustKeepDirectoryLocked`），任何整体清空的路径都过这一关；版本文件读不了（不是“不存在”）时同样拒绝，因为它可能是更新的版本 |
| version 文件里不是数字（损坏） | 按文件不存在处理 |
| version 文件不存在或为空，数据库有 hj_meta 表（3.0.0 起一直有） | 当前布局，只是标记丢了（例如当时磁盘满，没写成）：照常打开并检查值的格式，补写版本号 |
| version 文件不存在或为空，没有数据库，或数据库没有 hj_meta 表、已损坏 | 新目录或旧布局（1.0.x）：重置目录，写入版本号 |
| 没有数据库、没有 manifest.plist，version 不是 3，data/ 没有标记（扩展属性 `com.hj.cache.data`，创建 data/ 时和每次打开时写），但 data/ 里有文件 | 不是 HJCache 的目录，路径很可能传错了：不删除任何东西，存储保持未打开，整体清空也返回失败（`_holdsForeignDataLocked`）。HJCache 自己的目录即使只剩 data/（例如系统清理 Caches 时删了一部分），也能凭标记认出来，照常重新开始。升级前就只剩 data/ 的旧目录没有标记，会被当成别人的而不使用，需要手动删除 |
| version 文件不存在或为空，数据库现在读不了 | 不删除任何东西，存储保持未打开 |
| version 文件读不了（errno 不是 ENOENT，例如首次解锁前的 EPERM、磁盘满时的错误） | 不删除任何东西，存储保持未打开 |
| 数据库打开或初始化失败，错误码是 SQLITE_CORRUPT / SQLITE_NOTADB | 真的损坏：先重建数据库，保留还能读的条目（见“数据库损坏”）；读不出任何条目，或读不出值的格式，才重置目录 |
| 数据库打开或初始化失败，其他错误（CANTOPEN、FULL、IOERR、AUTH 等） | 不删除任何东西，存储保持未打开 |

`initWithPath:type:` 在“暂时失败”时仍返回实例（以前是重置或返回 nil）：未打开期间读返回未命中、写返回 NO，`_dbCheck` 每次使用时至多每 2 秒重试一次，不设上限；条件恢复（解锁、空间释放、权限恢复）后自动打开并照常使用原有数据。打开成功之前调用 `removeAllItems` 也会重置，但声明过值的格式的实例要先核对标记（见“值的格式”）。

**目录被删除或替换**（"Directory replaced"，`_lockForChange`）。App 清理 Caches 时可能删掉正在使用的目录，或在原位置放上另一个目录；这时旧连接指向已不在原处的数据库，数据文件却按路径打开。所以每次改动（写入、删除、trim、清空）加锁后先 stat 一次数据库文件，和打开时的设备号、inode 比较；不同就关闭旧连接，在原路径按启动流程重新打开（补齐目录、检查版本和格式），那里什么都没有时从空的开始。读取不检查：在下一次改动之前，仍可能读到旧数据库里的小值。`_root` 是创建时解析掉符号链接的真实路径，之后符号链接改指别处，不会让一个存储分散在两个目录里。

重新打开时目录可能又被删除（`_openAgainLocked`）：删除一个目录要很多步，先删掉旧数据库、后删其余文件，写入在中间打开的新数据库会被同一次删除带走。这不算“打不开”：下一次使用马上再试（`_quickReopens`，连续最多 `kMaxQuickReopens` = 16 次；写入先由 `_lockForChange` 打开，失败后 `_dbCheck` 还会再试，所以单进程时碰上的那次写入通常就能成功），之后恢复 2 秒间隔，打开成功后重新计数。判断条件是目录补齐了，这次尝试期间见过数据库文件（或根目录本身已不在），而现在文件不在。从来没有建出来的（没有权限、磁盘满）、自己在重置时删掉的、损坏、值的格式被拒绝、没拿到进程间的锁，都不算，仍等 2 秒。首次创建存储和 `removeAllItems` 期间目录被删也仍等 2 秒。

多进程模式下，锁文件也随目录被删，这时手里的锁已经管不住新目录：另一个进程可能拿到新的锁文件并建好了数据库，而启动流程会重置布局不对的库。所以马上重试之前先核对锁是不是目录里现在的那一个，不是就让这次使用失败，由下一次使用先换锁再打开。`_dbCheck` 每次只试一次，不在持锁时循环或睡眠。

**文件标识**（"File identity"）。每个文件行在 file_id 列记录数据文件的 inode（写 tmp/ 时 fstat 得到，rename 不改变 inode）。读文件时用同一个 fd 的 fstat 对比：文件被外部替换或旧版本中断覆盖写时，inode 可能不匹配。此时按未命中处理，并在锁内确认后删除失效的行，清理没有被其他条目引用的文件。删除文件时也用它判断归属：inode 与被删的行一致就是这一行自己的文件；不一致（或没有 file_id 且文件名含非 ASCII 字符）时才查整张表，避免误删旧版本里用另一种 Unicode 写法指向同一文件的条目；没有 file_id 且文件名含非 ASCII 字符的行，以文件系统实际找到的文件为准：第一次用到时列一次 data/，建立“inode → 这些行的文件名”的表（`_namesWithoutID`），之后每次只按索引核对表里的名字是否还在使用；启动扫描用同一张表。写入总会记录 file_id，所以打开期间这类行只减不增，表最多多留文件，不会漏掉。`getItemFilePathForKey:` 和 `getItemExtendedDataForKey:` 同样比较。file_id 为空（旧版本写入的行）时不比较。数据库文件自身的 inode 记在 hj_meta 表里：目录被备份恢复或迁移到新设备后 inode 全部改变，打开时发现数据库 inode 不同，就把所有 file_id 置空，而不是把整个缓存当成不一致。

**值的格式**（"Value format"）。上层缓存存的要么是归档对象，要么是原样数据，读对方的数据只会得到“损坏”的条目。格式记在 hj_meta 表的 value_format 行（1 归档，2 原样），由第一个声明格式的缓存写入；没有标记的旧目录也是这样，不猜测已有内容，也不拒绝。声明时数据库还打不开（例如设备锁屏），就在打开时再比较，不一致则保持关闭：读未命中、写失败，不动已有数据。`removeAllItems`（包括 trim 到 0）删除之前同样要核对（`_mayWipeLocked`）：数据库还没打开时立即再试一次，仍打不开就以只读方式读标记（磁盘满时也能读，可以照常清空腾出空间）；格式不同或读不出标记时返回 NO，什么都不删。没有声明格式的 HJKVStorage 不受限制。重建数据库后重新写入标记。

**数据库损坏**（"Damaged database"，`_noteDamageLocked`、`_repairDamage`、`_rebuildLockedAtStartup:`）。坏一页时数据库仍能打开，大部分条目也能读，但要遍历表或索引的操作都会失败，包括所有 trim，缓存会无限增长。所以使用中只要 SQLite 返回 SQLITE_CORRUPT / SQLITE_NOTADB（磁盘满、忙、权限等错误不算），就在 trash 队列上安排一次修复：
1. 用两个独立连接，按 rowid 只从表里（不用索引）把还能读的行复制到 tmp/ 下的新数据库，跳过坏的位置，再重建索引。两个连接是必要的：同一连接读到坏页会连同写入一起回滚。
2. 复制完整并 F_FULLFSYNC 后将新库改名为 `manifest.rebuilt.sqlite`，再完整刷新目录。新库记录源库的设备号和 inode（`rebuilt_from_device`、`rebuilt_from_inode`）。安装前关闭旧库，将 WAL 移到 `manifest.sqlite-wal.rebuild`，再复核主库身份。若身份变更，旁存 WAL 可能属于旧库，也可能属于换进来的库，无法确认，所以既不放回也不删除，而是改名为 `manifest.sqlite-wal.recovery` 留给人工恢复（代码不读它）。只保留最新的一个，`removeAllItems` 等整体清空时一并删除。安装新库并成功刷新目录后，删除本次的旁存 WAL；打开时如果只剩旁存 WAL、没有暂存库，说明新库已经装上，它属于被替换的旧库，直接删除。数据文件保留，孤立文件由后续扫描清理。
3. 打开时遇到损坏也走同样的重建流程。若值格式或恢复边界无法读取：运行中的实例打开时已读到边界，就沿用它；读到的是“没有边界”（格式已确认），丢了格式就以当前最大 rowid 为边界，只丢了边界那一行就不设边界。冷启动时无法区分首次和再次重建，将 `value_format_unconfirmed` 记为 -1，保留可读条目。解档失败按未命中处理，成功解档也无法解除这项保护。正值边界仍允许用可识别的原有条目确认格式。边界每次打开时加载，重建时随原始 rowid 一起保留。有正值边界时，写入使用高于边界和当前最大值的 rowid。按大小、时间、数量的裁剪照常执行。

整个过程绑定在开始时打开的目录描述符上，删除和改名都相对它进行；改名前核对根目录和数据库仍是复制的那一个（设备号和 inode），变了（目录或数据库被替换）就丢弃重建结果，不碰换进来的库，由下一次修改按“目录被替换”重新打开。核对与改名之间的几微秒里发生的替换仍可能被覆盖。

**安装没完成**（`_finishRebuildLocked`）。改名失败，或进程在 `manifest.rebuilt.sqlite` 写好之后、替换之前被杀，旧库可能已经没有 WAL，所以不再打开它：每次打开前若看到这个文件，先以只读方式读出它记的源库身份，和现在的主库核对：一致才把旧 WAL 挪开并把它装上（挪开之前，正常安装和续装都先完整刷新暂存文件和目录，失败就停：上次可能在暂存改名之后、刷新之前退出），装不上就保持未打开，稍后再试；不一致、主库已不存在或它读不出来，就删掉它，打开现有的库。装上后的目录刷新失败也算没装上：存储关闭，下次访问重新打开。它只在复制完成后出现，复制期间持锁，没有之后的写入，所以它总是最新的。`removeAllItems` 会把它一起删除。多进程模式下，延后装上的新库同样会让其他进程的内存缓存失效。

复制因其他原因失败（例如磁盘满）时旧库原样保留，至少 60 秒后（`kMinRepairInterval`）再次遇到损坏时重试。整个过程持锁，读写要等它完成，否则期间的写入会随旧库丢掉；模拟器上 20MB 的库约 0.13 秒，200MB 约 0.6 秒，并需要与旧库相当的临时空间。任何时刻被杀都不丢已提交的写入：要么旧库和它的 WAL 都在，要么新库已经写好，下次打开时装上。SQLite 自带的 `reindex` 遇到坏页直接失败，所以不用。内容被改写、但页结构仍然合法的损坏，SQLite 发现不了，这里也处理不了。

**没有可用键的行**（"Rows without a usable key"）。3.0.0 及更早版本把无法转成 UTF-8 的键存成 NULL，每写一次多一行；损坏也可能留下不是文本的键。这些行读不到，却计入总量。打开 1 秒后先删除 NULL 键的行（走键的索引）；其他的在淘汰或带进度的清空读到时按 rowid 删除，然后重新选取这一批，所以不会先淘汰正常条目。

**数据文件扫描**（"Data file scan"，`_scanDataFiles`）。每次打开成功后 1 秒，在 trash 队列上扫描一次 data/（SQLite 类型跳过）：`readdir` 取文件名和 d_ino，不 stat 每个文件；在锁内每次取 1024 行比对，行没有对应文件或 inode 不符的，锁内重新 stat 确认后删除这一行（悬空行）；没有行的文件（例如进程在安装新文件后、提交索引前被杀），在一次持锁内对照全部文件名和 file_id 确认后删除。没有 file_id 的行（旧版本写入，或备份恢复后）所指的文件，即使目录用另一种 Unicode 写法列出，也不算孤儿（见“文件标识”）。目录在扫描前或扫描中被替换时，索引和 data/ 不再是一套：扫描开始时记下数据库的设备号和 inode，每次持锁、删除悬空行之前、删除每个文件之前都再核对，变了就中止，什么都不删；下一次改动重新打开存储时，会再安排一次扫描。删除文件前还要求它的 inode 与目录列表里的一致。扫描与写入并发安全：候选都在锁内复核，刚写入的文件已经有行。模拟器上 1 万个文件约 11ms。

**持久性等级**（`durability`，HJKVStorageDurability，默认 Default，行为与以前相同）

| 等级 | 数据文件 | 数据库 | 保证 |
| --- | --- | --- | --- |
| Default = 0 | 不同步 | synchronous=normal | 进程被杀不丢已提交的写入；断电可能丢最近的写入，或留下变短、变空的文件（读取时按大小发现，当作没有并删除这一条）；长度不变而内容变成 0 的发现不了，由上层解档失败删除，原样存储的数据则会照常返回 |
| Ordered = 1 | rename 前 `F_BARRIERFSYNC` | 同 Default | 断电后文件要么是完整的新内容，要么不存在；最近的写入仍可能丢 |
| Full = 2 | rename 前 `F_FULLFSYNC`（失败时退回 fsync） | synchronous=full、fullfsync、checkpoint_fullfsync | 写入返回 YES 后断电也不丢；每次写入多一次落盘，模拟器上 100KB 文件写入约慢 17 倍 |

HJDiskCache 有同名属性转发。缓存的数据可以重新获取，默认不付这个代价；存放不可重建数据的路径再开启。
- **挂起**（"Suspension"）。目录在 App Group 容器里时，进程挂起时占着文件锁会被系统终止（0xdead10cc）。App 进后台后（扩展里则始终如此），`_lock` 先确保有一个 expiring activity 在运行；0.3 秒没有使用就结束它。时间用完时，等当前操作和 checkpoint 做完，持锁停用数据库最多 7 秒（实测结束后约 5 秒才挂起）。主线程要用、或 App 回到前台时立即恢复，之后 30 秒内不再申请。主线程只在停用期间（`_pausing`）发信号唤醒，平时不发：没有人等待时信号会越积越多。停用方先置 `_pausing` 再看 `_mainThreadWaits`，主线程顺序相反，所以不会漏唤醒。其他目录只多一次原子读。
- **多进程**（"Several processes"，`multiProcess:YES`，默认关闭）。目录里的 `shared` 文件（32KB）有两个作用。
  - 锁对象和通知名都由目录的 `realpath` 决定（`HJCanonicalPath`），所以 `/var` 和 `/private/var` 两种写法是同一个。`shared` 大小不对且有内容时不是自己的文件，不覆盖，存储不可用。
  - 跨进程锁：`fcntl` 锁，在 `_lock` 之前放开。空闲时在持有 `_lock` 的情况下直接取得；被占用时先放开 `_lock` 再等（`_lockProcesses`），所以本进程的写入、收尾在等对方时，读取照常进行。等到之后只能尝试（`trylock`）取回 `_lock`，见下一条。等待期间 expiring activity 不结束。目录恢复失败的分支也会放开已持有的锁；换用新目录的锁之后，会在新的 `shared` 里重新写上 `changing`。所有修改、打开，以及会替换数据库文件的步骤都在锁内。不用 `flock`：真机上 App 会因为扩展持有的 `flock` 锁在挂起时被终止（5 次 3 次），`fcntl` 锁记录持有进程，10 次 0 次。进程关闭该文件的任何一个描述符都会丢掉 `fcntl` 锁，所以一个目录在进程内只有一个 `_HJKVProcessLock`，别处不能再打开这个文件（包括用 NSFileManager 设置它的属性）。
  - 读取和拿着跨进程锁的线程（"Reads and the owner of the lock between processes"）：公平锁在有线程排队时 `trylock` 不会成功，多个线程连续读取会让写入一直等。所以等待期间（`_ownerWaits`）新来的读取先等它，直到它拿到 `_lock` 或放弃（`_ownerTurns`）；排在前面的读取依次读完，锁就空出来，和每次读取多慢无关。以前双方都只等约 10 毫秒，前面的读取加起来超过约 12 毫秒时，写入每次都等不到。
    - 每次读取只让一个线程先走，然后按公平锁排队，所以连续的写入不会反过来饿住读取。主线程上的读取也一样，多等的时间是前面的读取加上这一次写入。
    - 双方最多等 `kOwnerPatience` = 1 秒。超过时放开跨进程锁，让其他进程先写，再从头等。修改只会晚，不会丢，也不会没做成就返回成功；前面的读取总是超过 1 秒时，重来的次数没有上限。
    - 不能带着文件锁被挂起：停用开始前先置 `_pausing`，等待的线程看到就立刻放开跨进程锁（试验程序实测约 0.1 毫秒）；在后台又没有 activity 时（刚用完的 30 秒内）没有通知可等，只等约 10 毫秒（`kUnprotectedOwnerPatience`）。
    - 不会死锁：持有 `_lock` 的线程从不阻塞着等现有的跨进程锁，都是先放开 `_lock`。
  - 共享内存（`HJSharedState`，mmap）：当前数据库的 inode、清空次数、总数，以及按 key 哈希分成 4096 组的修改计数。读只取 `_lock`，比对 inode 就知道数据库有没有被对方换掉；要删除坏条目或写回访问时间时才取跨进程锁。总数在取得锁时立即标为无效（本进程当时没有打开数据库也一样），放锁时写回，所以持锁进程被杀后会重新统计；每次打开也重新统计。
  - 分批清空和类型间移动用修改计数发现对方的写入，不删对方刚写的内容。每次写入值或更新扩展数据都取一个递增的修改序号（`shared` 里的 `lastChange`），存在 `change_id` 列；清空开始时记下当前序号，序号更大的条目是之后写的，予以保留。单进程模式不加这一列，也不写序号。
  - checkpointer 的连接只在跨进程锁内打开，避免把新的 WAL 当成旧库的。
  - 上层的内存缓存（HJMemoryCache.m 的 "Several processes"）：每个条目带一个版本，即放入时对方对这个 key 所在组的修改次数（从磁盘读到的值用读之前的次数）。查找时版本不同就当作没有，调用方去读磁盘。同组其他 key 的修改可能多读一次磁盘，不会返回旧值。清空和重建损坏的数据库都会让所有组的计数加一（重建可能丢掉坏页里的条目），在新数据库的 inode 发布之后才加；这时数据库还没能打开，就在打开后再加一次，因为在那之前对方读到的仍是旧库。重建不算清空，不加“清空次数”：条目还在，对方进行中的分批清空和批量删除要继续删完。
  - 本进程的写入在落盘之前（`_beginWriteOfKey:` 到 `_endWriteOfKey:`），内存里的值一直有效：它落盘后会覆盖对方此前的写入。
  - HJCommonCache 和图片填充保护的读取快照由代数（低 32 位）和版本拼成，所以对方修改之后发起的异步读取，不会合并到修改之前开始的读取上。
  - 对方修改的监听（`HJCacheObservation`，由 HJDiskCache 的 `observeKeys:changeHandler:` 创建）：有进程监听后，`shared` 里的 `observed` 置 1，此后修改计数之后会发一个 Darwin 通知；没有人监听就不发。通知不带内容，监听方比对自己那些 key 的计数，不同才回调。
  - 每个写入方 50 毫秒内最多发一个通知。监听方收到后立即检查，75 毫秒后再检查一次，如果那时对方仍在修改，再过 75 毫秒继续检查。同时只安排一次“稍后检查”，期间又来通知就把它推迟到该通知之后 75 毫秒，所以检查次数不随通知数增加。注册通知之后也立即检查一次、75 毫秒后再检查一次，覆盖读取初始计数到注册完成之间的修改。写入方取得锁之后、改动之前也会发一个通知（同样受 50 毫秒限制；发过的话，改完后的那个不受限制）。所以最后一次修改不会漏，写入方在修改途中或刚改完就被终止也一样，写入方也不需要定时器。App 进入前台时再检查一次。
  - 持锁期间 `shared` 里的 `changing` 是持锁进程的 pid。进程在提交之后、计数之前被终止时，它会留在那里，而锁已经放开。任何读取（包括只查内存的）和监听方看到其他进程的 pid 时，会试着取一次锁（不等待）；取得到就说明对方已经退出，于是把所有 key 都算作已修改，内存里的旧值随即失效。之后第一次读写磁盘时再检查数据库文件是否被替换。
  - 取不到锁（文件无法打开、磁盘满）时存储视为不可用：读不到、写失败、不清空。
  - 限制：对方内存里还没写回的访问时间不参与淘汰。读取攒满 256 条要写回时，如果对方正占着锁就不等，再攒 256 条后重试。
- **关闭**（"Closing"）。dealloc 时先设置 `_deallocating`（关闭连接会写回访问时间，这次写入不能再调度任何任务），关闭 checkpointer，再在后台任务保护下关闭主连接；最后关闭的连接会自行合并 WAL。目录在共享容器里、进程可能挂起时，关闭期间另有一个 expiring activity：上一个 activity 结束时往往正好释放最后一个引用。多进程模式下关闭要持跨进程锁：主线程上只尝试一次，对方正占着锁时，把连接转交给一个专门用来关闭的实例（`_initForClosing:`），在后台等锁并关闭；锁空闲时 dealloc 返回前就已关闭。

**约束**

- 尺寸和时间戳接口都是 64 位（`HJKVStorageItem.size`、`modTime`、`accessTime`、`getItemsSize`、`removeItemsLargerThanSize:`、`removeItemsEarlierThanTime:`、`removeItemsToFitSize:`）。这是相对旧版本的接口变化：Swift 里这些类型从 Int32 变成 Int64，调用方需要改类型；旧代码里用 INT_MAX 表示“不限”或“全部删除”的地方，现在分别是 2GB 与 2038-01-19 的真实阈值，应改传 `INT64_MAX`。计数仍是 int，INT_MAX 表示不限。
- `modTime`、`accessTime` 是 `int64_t` 型 Unix 秒（64 位，无 2038 年截断）。
- 同一个目录只能有一个实例，两个实例同时操作一个目录会损坏数据（都用多进程模式的除外）。HJDiskCache 用全局表保证这一点；直接使用 HJKVStorage 时由调用方保证。
- 三个批量读取（`getItemsForKeys:`、`getItemInfoForKeys:`、`getItemValueForKeys:`）按 keys 的顺序返回找到的条目，跳过不存在的；一个都没找到或 keys 为空时返回 nil，不返回空集合。

### HJMemoryCache（HJMemoryCache.h / HJMemoryCache.m）

**职责。** 线程安全的 LRU 内存缓存，按数量（countLimit）、成本（costLimit）、存活时间（ageLimit）淘汰。key 可以是任意对象，不限于字符串。

**数据结构。** `_HJLinkedMap`：一个 CFMutableDictionary（key → 节点，key 和值都 retain）加一条双向链表。节点 `_HJLinkedMapNode` 保存 key、value、cost、最后访问时间（CACurrentMediaTime），prev、next 用 `__unsafe_unretained`，节点的所有权在字典里。表头是最近使用的，表尾最久未用；命中或覆盖时把节点移到表头，淘汰总是从表尾摘。

**默认配置**

| 属性 | 默认值 |
| --- | --- |
| countLimit、costLimit | NSUIntegerMax（不限） |
| ageLimit | DBL_MAX（不限） |
| autoTrimInterval | 5 秒（0、负数、NaN、无穷大：关闭） |
| shouldRemoveAllObjectsOnMemoryWarning、shouldRemoveAllObjectsWhenEnteringBackground | YES |
| releaseAsynchronously | YES（在默认优先级全局队列释放） |
| releaseOnMainThread | NO |

**线程模型**

- 内部用两倍于 `NSUInteger` 的位宽累计成本，替换、删除和裁剪都按完整总和计算。`totalCost` 超出表示范围时返回 `NSUIntegerMax`。
- 一把 `os_unfair_lock` 保护链表和字典；另有一个串行队列 `com.hj.cache.memory` 执行 trim。
- `setObject:forKey:withCost:` 先在锁外复制 key：响应 `copyWithZone:` 的 key 存不可变副本（和 NSDictionary 一样，调用方之后修改自己的 key 不会破坏映射；NSString、NSNumber 这类不可变 key 的 copy 只是 retain）。判断用 `respondsToSelector:`，它走方法缓存；`conformsToProtocol:` 要遍历协议列表，曾让一次 set 的耗时翻倍。查找仍用调用方传入的 key。
- 被替换的旧值、被淘汰的节点都在解锁后交给 `HJMemoryCacheRelease`：releaseAsynchronously 时派发到释放队列（主队列或默认优先级全局队列），否则在主线程要求下派发到主队列，再否则在锁外同步释放。不会在锁内释放用户对象。
- 交出去的是缓存唯一的那份引用（`CFTypeRef`，不经过 ARC），调用方自己不再持有：派发之后，释放队列可能先执行完，调用方若还有一份，对象就会在调用方的线程上析构。所以取出的值、节点和 trim 的数组都不放在 ARC 变量或 block 的强引用里；`releaseAfter:` 返回的 block 拥有这份引用，必须恰好执行一次。查找时的节点用 `__unsafe_unretained`：否则解锁后到返回前，别的线程正好淘汰它时，最后一份引用会落在查找的线程上。
- 缓存只能决定自己那份引用在哪里释放。App 还持有对象，或上层缓存还在把它写入磁盘时，在最后一份引用放手的地方析构。
- `removeAllObjects` 在锁内只是换一个新字典，旧字典按同样的规则在别处释放，所以清空的锁内耗时与条目数无关。

**淘汰策略**

- 写入超过 countLimit 时，在同一次加锁内同步淘汰表尾一个节点。
- 写入超过 costLimit 时，不在写线程里淘汰，而是向串行队列提交一次 `trimToCost:`。用 `_costTrimPending` 合并：已有一个尚未开始的 cost trim 时不再提交；trim 开始时先清标志，trim 期间再次超限的写入会再提交一次。trim 按执行时的限额裁剪。
- 自动 trim：每 `autoTrimInterval` 秒（定时器在默认优先级全局队列上、对 self 弱引用；CPU 繁忙时可能推迟。低优先级队列在 CPU 占满时可能很久得不到执行，内存会一直降不下来，所以释放和计时都不用它）把 cost、count、age 三项 trim 依次提交到串行队列。三项限额都没设置时直接跳过，不派发也不加锁；定时器继续运行，之后设置的限额仍会生效。修改 `autoTrimInterval` 立即开始新的一轮计时，旧的计时按代次作废（HJDiskCache 相同）。
- 三种 trim 都分批：每次加锁最多摘 32 个表尾节点，批与批之间释放锁，限制单次持锁时间，让读写可以插进来。摘下的节点收集到数组里，最后一次性派发到释放队列。
- countLimit、costLimit、ageLimit 是 atomic 属性，设置时不加锁；写入和 trim 一律通过 getter 读取（写入在加锁前读），不直接读 ivar。
- 限额为 0（age 为小于等于 0）时直接清空；`trimToCount:0` 同样等于 `removeAllObjects`。
- 收到内存警告、进入后台时，先调用对应的 block，再按开关清空。

**注意**

- 读取不检查 ageLimit：过期对象在下一次 age trim 之前仍能读到。
- cost 是调用方给的抽象数值，缓存不理解它的含义。HJCommonCache 用归档后的字节数，图片缓存用位图的 `bytesPerRow × height`，动图是所有帧之和（重复出现的同一帧只算一次）。

### HJDiskCache（HJDiskCache.h / HJDiskCache.m）

**职责。** 对象磁盘缓存。把对象归档（默认 NSKeyedArchiver，`requiringSecureCoding:NO`，可换成 customArchiveBlock / customUnarchiveBlock）后交给 HJKVStorage，按数量、成本、存活时间和剩余磁盘空间淘汰，并提供同步和异步两套接口。

**初始化与存储类型**

| 初始化方法 | 结果 |
| --- | --- |
| `initWithPath:` | Mixed，内联阈值 20KB |
| `initWithPath:inlineThreshold:` | 阈值 0 → File；NSUIntegerMax → SQLite；其他 → Mixed |
| `initWithPath:storageType:` | 该类型，Mixed 用 20KB |
| `initWithPath:storageType:inlineThreshold:`（指定初始化方法） | File 的阈值强制为 0，SQLite 为 NSUIntegerMax；Mixed 收到 0 或 NSUIntegerMax 时改用 20KB；非法类型返回 nil |

Mixed 下，归档后大小超过阈值的值才分配文件名（存为文件），小于等于阈值的存进数据库；SQLite 类型从不分配文件名；File 类型阈值为 0，所以每个非空值都有文件名。文件名默认是 key 的 MD5（32 位十六进制）加上 key 的扩展名：只有含 URL 语法字符（`:?#;%` 或空白）的 key 才用 NSURL 解析扩展名，否则直接取 `pathExtension`；摘要使用完整 UTF-8 字节，扩展名过长或含 NUL 时省略。customFileNameBlock 返回非 nil 时用它的结果。

**同一路径只有一个实例。** 全局 `NSMapTable`（key 复制、value 弱引用）按目录的真实路径（`realpath`，目录不存在时先创建）登记实例，从查找到登记一直持有该目录自己的互斥锁（`_HJOpeningLock`，用完即删）：两个线程同时为同一路径创建缓存，拿到的是同一个实例，避免两个 HJKVStorage 同时操作一个目录。全局锁只保护这两张表，不在打开存储期间持有，所以一个目录要等对方进程或重建数据库时，不影响打开其他目录。所以末尾斜杠、`/./`、符号链接等不同写法都得到同一个实例。实例始终留在打开时的真实路径上：符号链接改指别处后，再用它打开得到的是新目录的实例；目录被删除或替换后，原路径仍是同一个实例，它在下一次改动时重新打开。公开的 `path` 保持传入的写法。直接创建 HJKVStorage 不经过这张表，需要使用者自己保证一个目录只开一个。实例在完全初始化之后才登记，解锁后别的线程马上可以使用它。路径已有实例时，初始化方法返回那个已有实例；如果请求的存储类型或阈值不同，打印一条警告，沿用已有实例的配置。

**同一路径的多个包装类。** 同一路径上的所有使用者（HJCommonCache、HJImageCache、HJVideoCache、HJResourceCache 的桶、SDWebImage 的磁盘缓存）共享这个对象和它的限额。为了不让它们互相干扰：

- 存储格式只有两种：归档对象（HJCommonCache）和原样数据（其他几个）。包装类创建时用私有方法 `_claimFormat:fileNameBlock:` 声明格式。路径已被另一种格式占用时，后创建的包装类初始化返回 nil 并打印日志（格式同时记在数据库里，见“值的格式”，所以实例释放或 App 重启后仍然有效）：HJCommonCache 会删除它解档不了的原样数据，恒等 block 又会让它存下不是 NSData 的对象。两个原样格式的包装类（例如图片和视频缓存）可以共用一个路径。
- 原样格式的包装类读写都走私有方法（`_setValue:filename:...`、`_setFileAtPath:moveFile:filename:...`、`_itemForKey:`），显式传自己的文件名，不经过共享对象的 customArchiveBlock / customUnarchiveBlock / customFileNameBlock。所以别人之后改了这些 block，也不影响它们。第一个原样格式的包装类只在 block 尚未设置时装上恒等 block（和它的文件名 block），保证直接用 `diskCache` 的旧代码照常工作。
- 限额仍然只有一份：后创建的 HJResourceCache 沿用已打开的桶的限额，限额不同时打印警告。
- 同一个对象还持有图片、视频缓存的写入顺序表（见 HJImageCache），所以同一路径上的这些包装类按同一个顺序写入。

**默认限额**

| 属性 | 默认值 | 含义 |
| --- | --- | --- |
| countLimit | NSUIntegerMax | 大于等于 INT_MAX 视为不限 |
| costLimit | NSUIntegerMax | 已存值的字节数，64 位；大于等于 INT64_MAX 视为不限，超过 2GB 的值是真实限额 |
| ageLimit | DBL_MAX | 从最后一次访问算起 |
| freeDiskSpaceLimit | 0 | 0 表示不检查剩余磁盘空间 |
| autoTrimInterval | 60 秒 | 0、负数、NaN、无穷大：关闭 |
| errorLogsEnabled | YES | 转发给 HJKVStorage，读写时持实例锁 |

**线程模型**

- 同步接口直接调用 HJKVStorage（它本身线程安全），在调用线程上执行，不经过队列，也不持有缓存级的锁。
- 异步接口使用一个并发队列 `com.hj.cache.disk`：读（contains、objectForKey、totalCount、totalCost 的 block 版本）用 `dispatch_async`，可以并发；写（set、remove、removeAll、带 block 的 trim）用 `dispatch_barrier_async`，按调用顺序生效，写之后排队的异步读一定能看到结果。
- 自动 trim 和写后限额 trim 都以普通任务（非 barrier）提交到这个队列，trim 期间读照常进行（存储层分批放锁，见 HJKVStorage 的分批删除）。
- `removeObjectsForKeys:` 批量删除：交给 HJKVStorage `removeItemForKeys:`，每 256 个 key 一个事务，而不是每个 key 一个事务。开始前先跳过无效 key（空的，或不能转成 UTF-8），这时返回 NO；数据库出错则回滚那一批。顺序语义和逐个调用 `removeObjectForKey:` 相同；异步版本作为 barrier 任务和其他异步写按调用顺序执行，并复制传入的数组和其中的每个键。HJCommonCache 没有提供批量版本：它的删除要给每个 key 取写入次序、动内存和代际，批量化只省事务，收益不抵复杂度。
- 实例自身的 pthread 互斥锁只保护 `_limitTrimPending` 和 errorLogsEnabled。
- 用户提交的异步操作持有缓存直到回调返回。自动清理的定时任务仍使用弱引用。

**淘汰策略**

- 写后限额 trim：每次成功写入（`setObject`、内部的 `_setValue`、`_setFileAtPath`）之后，如果设置了 costLimit 或 countLimit 且已超限（总计是 O(1) 的），就在 5 毫秒后提交一次 trim 到限额。用 `_limitTrimPending` 合并：已派发、尚未开始的 trim 存在时，后续写入什么也不做；trim 开始时先清标志。延迟 5 毫秒是为了让一次 trim（一个事务）处理掉一阵连续写入新增的内容。默认限额下这段逻辑没有开销。
- 自动 trim：每 60 秒依次做 cost、count、age、剩余磁盘空间四项 trim。
- 剩余磁盘空间 trim：用实例 `_path` 所在文件系统的 `NSFileSystemFreeSize`（仅 `_path` 为空时回退 `NSHomeDirectory()`），算出还差多少字节，把 costLimit 临时设为“当前总大小减去差额”后裁剪。
- `ageLimit` 为 `NaN` 时直接返回（不做浮点转整型）；小于等于 0（含 `-INFINITY`）时清空；大于等于当前时间戳（含 `+INFINITY`）时不裁剪；其余按 64 位时间戳换算成“早于某个 Unix 时间”后调用 `removeItemsEarlierThanTime:`。

**读写细节**

- `objectForKey:`：读出值后解档。没有自定义解档 block 而解档失败（条目损坏）时删除该条目，避免它永久成为未命中。缺类例外：错误码和损坏一样（4864），所以用 `NSKeyedUnarchiver` 的 delegate（`_HJMissingClassDetector`）判断，任何一层有本进程没有的类，就返回 nil 并保留条目。只在索引仍是刚才读到的那个版本时才删（锁内比较：文件比较文件名和 file_id，库内的值比较内容），解档期间写入的新值不受影响；数据库标记为原样格式时不删。读取成功时设置或清除对象上的扩展数据关联（`+getExtendedDataFromObject:` 读取）。同一对象只保留最后一次关联。
- `storeObject:forKey:extendedData:` 和 `objectForKey:extendedData:` 直接读写同一版本的值和扩展数据，不访问对象关联。多个键可能解出同一个对象时应使用这组接口。
- `setObject:forKey:`：对象为 nil 等同删除；对象不遵守 NSCoding 或关联数据不是 NSData 时不写盘。两个异步写入接口都在提交时复制关联的扩展数据。扩展数据与值存在同一行、同一次写入，读取时可以单独取扩展数据而不解档值。
- `storeObject:forKey:`（返回 BOOL）和 `storeObject:forKey:completion:`（`stored` 参数）与 setObject 相同，但报告结果：归档失败、磁盘写入失败（空间不足、权限、存储未打开）时为 NO；对象为 nil 时报告删除是否成功。setObject 保持不报告，兼容旧代码。
- `removeAllObjects` 走 HJKVStorage 的重置；带进度的版本逐批删除。
- 进入后台和 App 即将终止时调用 `flushManifest`。多进程模式下它在后台线程执行，主线程不等对方进程的锁：进后台时不等待，即将终止时最多等 1 秒。没做完的只是合并 WAL 和写回访问时间，已提交的数据不受影响。

**仅供库内使用的方法**（在 .m 里实现，由其他类通过类扩展声明调用）：`_sharedWrapper:kind:`（登记和查找同目录的 HJCommonCache、HJImageCache）、`_objectForKey:valueSize:extendedData:`、`_archiveObject:`（HJCommonCache）、`_customFilenameForKey:size:`、`_storeArchivedValue:extendedData:forKey:filename:`（HJCommonCache 和 SD 桥接；前者会运行 `customFileNameBlock`，要在锁外调用，没有自定义文件名时返回 nil，由后者在真正写盘时生成默认文件名）；`_extendedDataForKey:`、`_dataFilePathForKey:`、`_storedSizeForKey:`、`_setFileAtPath:moveFile:extendedData:forKey:`（图片、视频缓存）；`_setValue:filename:extendedData:forKey:`、`_setFileAtPath:moveFile:filename:extendedData:forKey:`（资源缓存、图片和视频缓存，`filename` 是调用方偏好的文件名，只在可用时采用：非空、不超过 255 字符、不以点开头、不含 `/\:`）；`_itemForKey:`、`_updateExtendedData:forKey:`（SD 桥接）；`_readAsync:`、`_writeAsync:`、`_removeAllObjectsNowWithProgressBlock:endBlock:`（HJCommonCache）。`_storedSizeForKey:` 对文件存储的值返回文件本身的大小，对内联值返回索引里的 size。

### HJCommonCache（HJCommonCache.h / HJCommonCache.m）

**职责。** 两级缓存：读时先查内存，未命中再查磁盘并回填内存；写时两级都写。`initWithName:` 的路径是 Caches/&lt;name&gt;；`initWithPath:` 的内联阈值是 20KB；`name` 取路径最后一段。内部的 HJMemoryCache 用默认配置（不限数量和大小）。

**同目录复用。** HJDiskCache 每个目录只有一个实例，它用弱引用表登记该目录存活的 HJCommonCache 和 HJImageCache（`_sharedWrapper:kind:`，由磁盘缓存的锁保护）。初始化完成后才登记；已有实例时返回它，同目录的调用者共享内存、配置、写入顺序和清空纪元。已有实例不是所请求的类时返回 nil 并打印日志：否则子类的 init 会在缺少其方法和实例变量的对象上继续执行。HJVideoCache 没有内存缓存，HJResourceCache 要求每个目录只用一个实例，两者不登记。

**扩展数据随内存条目保存。** 内存节点有 `_extendedData` 字段，与值在同一把锁内写入和读取。`storeObject:forKey:extendedData:` 和 `objectForKey:extendedData:` 不访问对象关联；普通写入在调用时取一次关联数据，内存和磁盘用同一份；普通读取从磁盘回填时，把该条目的扩展数据写入内存节点，并照旧设置或清除对象关联。没有扩展数据时不写这个字段，避免多余的引用计数操作。

**内存成本。** 内存条目的 cost 是归档后的字节数，所以 `memoryCache.costLimit` 按磁盘上的大小限制内存。同步和异步 set 都在归档前登记写入顺序，先以 cost 0 写内存，并给这个内存条目打上本次写入的 token（`_setObject:forKey:cost:writeToken:`）；同步写和异步写都在 `[diskCache _archiveObject:]` 归档成功后立即检查 token，只有内存里仍是带这个 token 的条目，才把 cost 改成归档大小（`_finalizeCost:forKey:writeToken:`，在 HJMemoryCache 的锁内，不重新插入、不替换值、不改变 LRU 顺序，超出 costLimit 时照常排一次 trim），避免磁盘写入失败导致驻留内存条目的 cost 永久停在 0。这期间该 key 被再次 set（token 被替换）、删除或淘汰，都不再改它；同一分片里其他 key 的写入不影响它。归档失败时 cost 保持 0。这两个方法声明在私有头文件 HJCache/PrivateHeaders/HJMemoryCache+Private.h（在 HJCache/Core 之外：SwiftPM 会把 Core 下所有头文件公开，也不允许伞头文件旁有子目录；podspec 中是 private header；源码按文件名 import，Package.swift 的 HJCache target 用 `headerSearchPath("../PrivateHeaders")` 找到它，CocoaPods 把它放进 pod 的私有头文件目录）。对象不能归档时，内存里仍有它，磁盘不变。

**内存与磁盘的一致性（写代际与分片快照）。** 问题：内存未命中时读磁盘再回填，如果同一个 key 的 set 或 remove 恰好在读磁盘期间执行，读者会把旧值放回内存，覆盖写者的结果。做法：

- key 按 `hash & 63` 分到 64 个分片，每个分片有一把 `os_unfair_lock`、一个写代际 generation、一个进行中写入计数 writers。
- 写入（set、remove、removeAll）在修改内存之前递增 generation 并把自己计入 writers，磁盘写完后才减去。removeAll 对全部分片这样做。
- 读者读磁盘前取快照：当时 writers 为 0 才有效，并记下 generation。读完后在分片锁内检查 generation 未变、内存里也没有这个 key（`containsObjectForKey:` 不改变 LRU 顺序），才回填内存。检查和回填在同一把锁内，不会和写入的开始交错。
- 只要可能有写入重叠，读者就只返回读到的值、不缓存。同一分片里其他 key 的写入也可能让一次回填作废，代价只是之后多读一次磁盘。

**可变键。** 普通缓存、磁盘缓存、图片和视频缓存、资源缓存及 SDWebImage 桥接层在提交异步请求时复制字符串键。调用方随后修改原字符串时，内存、磁盘、回调和写入登记仍使用提交时的键。图片、视频、资源缓存和桥接层的异步写入同样复制 `imageData`、`videoData`、`extendedData`、`mimeType` 和文件路径（不可变对象只是 retain；可变的大数据在调用线程多一次内存拷贝）。

**写入顺序（每 key 序号与 removeAll 纪元）。** 同步写在调用线程上改磁盘，异步写稍后在磁盘队列上改。若不处理，先请求的异步写可能晚于后请求的同步写落盘（内存是新值、磁盘是旧值），先请求的异步 removeAll 也可能抹掉后来的同步写。规则是内存按请求顺序变化，磁盘保留最后一次成功的修改：

- 每 key 在分片锁内领取序号、修改内存并登记待执行的磁盘修改。被替换或淘汰的对象在分片锁释放后，按内存缓存的释放配置处理。磁盘修改在每 key 互斥锁下执行，成功后记录序号（landed）。已有更晚的修改落盘时，跳过较早的修改。普通异步写入遇到同 key 更晚的待执行修改时，以候选形式暂存。后续写入失败后，在同一个 removeAll 纪元内从新到旧尝试可执行的候选，直到成功。每个 key 的候选最多保留 8 MB 归档数据（`kHJKeptBytesPerKey`），一个缓存的所有 key 合计最多 32 MB（`kHJKeptBytesPerCache`）：任一项会超过时，当前这次立即写盘，成功后更早的候选随即释放；失败时只丢掉它自己的数据，回调仍等最终结果。磁盘队列上的每次异步写入有自己的自动释放池，归档数据不会积压到队列空闲时才释放（`testB42`、`testB43`）。候选自身、更新的修改或清空操作成功取代它时回调 YES，否则回调 NO。成功的异步写入在回调前更新仍在内存中的同一条目的成本，并结束对应的写入登记。同步写入和 SDWebImage 桥接写入在各自的磁盘轮次处理。桥接层此后清除待处理标记并派发完成回调，排在该轮次之后的磁盘查询可读取相应结果。
- 清空时按固定顺序锁住全部分片，更新 `_epoch` 和分片代际，按需分离旧内存条目。异步清空在解锁前提交磁盘 barrier，同步清空先取磁盘写锁，再锁分片，释放分片锁后执行磁盘清空。两条路径都在调用线程释放相关锁后才处理旧对象，析构函数中发起的新写入排在清空之后。旧纪元的写入会跳过磁盘修改。
- 同步读（contains、objectForKey）未命中内存时，先看有没有未完成的删除：这个键的删除还没结束，或者有排队的清空，就直接按未命中返回，不读磁盘上即将删除的旧值。删除失败时，结束后又能读到。
- `_queuedClears` 记录未完成的异步清空。此时同步 set 和 remove 将磁盘修改排在清空之后并立即返回。`storeObject:forKey:` 会等待磁盘结果，在磁盘队列内调用时则排队并返回 NO，避免等待自身。
- 完成回调在解锁后调用。普通写入和 SDWebImage 桥接写入先登记写入顺序，再在锁外运行 `customFileNameBlock`；默认文件名不涉及用户代码，写盘时才生成，被合并掉的写入不用计算。若普通缓存的归档回调或文件名回调同步删除同一键或清空缓存，原写入会在取得锁后核对序号和纪元，跳过已被取代的修改。
- 自定义归档回调返回后，缓存复制归档字节和扩展数据。合并写入的候选按这份快照计算大小并执行回退，后续归档可以复用可变缓冲区。

**并发读合并。** `objectForKey:withBlock:` 未命中内存时，同一个 key、同一快照（期间该分片没有写入开始、也没有写入进行中）的并发异步读共用一次磁盘读取和一次解档：后来的请求把 block 加进 `_pendingReads` 里正在进行的那次读取（由 `os_unfair_lock _readsLock` 保护）。所有 block 拿到同一个对象，第一个在读磁盘的线程上调用，其余派发到全局队列。快照无效时不登记、不合并，只回调自己的 block。

**回调线程**

| 接口 | 回调在哪里执行 |
| --- | --- |
| `containsObjectForKey:withBlock:` | 内存命中：全局队列；否则：磁盘并发队列 |
| `objectForKey:withBlock:` | 内存命中：全局队列；否则：第一个 block 在磁盘队列，其余在全局队列 |
| `setObject:forKey:withBlock:`、`removeObjectForKey:withBlock:`、`removeObjectsForKeys:withBlock:`、`removeAllObjectsWithBlock:` | 磁盘队列（barrier 任务内，锁已释放） |
| `removeAllObjectsWithProgressBlock:endBlock:` | 每次调用新建的私有串行队列，按顺序执行；不在磁盘写锁内 |

**注意**

- `containsObjectForKey:` 只要内存或磁盘任一处有就返回 YES。
- 异步 set 的 key 为 nil 时不存任何东西，但仍会回调 block。
- 排在异步 removeAll 之后的同步写返回时磁盘还没有写完（内存已经是新值）；此时直接读 `diskCache` 可能读不到。
- 初始化时声明“归档对象”格式：路径已被图片、视频、资源缓存或 SDWebImage 磁盘缓存占用时返回 nil（见 HJDiskCache）。
- SDBridge 的 store / remove / clear 也是这里的有序写入（`_beginWriteTokenForKey:memoryChange:` / `_finishWriteToken:diskChange:`，票据带 bridge 标记）：桥接的写入之间按调用顺序生效，只有 HJCommonCache 自己在其后发起的写入（`latestOwn`）或 removeAll 才使它作废。

## Default

### HJImageCache（HJImageCache.h / HJImageCache.m）

**职责。** 图片的两级缓存：内存里是解码后的 UIImage，磁盘上是编码后的图片数据。直接持有 HJMemoryCache 和 HJDiskCache，不经过 HJCommonCache。

**配置**

- 内存：12 小时过期，内存警告和进入后台时清空，不限数量；成本上限 `min(物理内存 / 8, 256MB)`（和 HJResourceCache 的图片内存缓存一样；以前不限）。cost 为 `bytesPerRow × height`（至少 1），动图是所有帧之和（`_HJImageCodecCost`，HJResourceCache 也用）。
- 磁盘：`initWithPath:` 创建的 HJDiskCache（Mixed，20KB）；归档和解档 block 都是恒等函数（不经 NSKeyedArchiver），文件名为“安全的 key”加 `.jpg`。key 不超过 200 字节、不以点开头、不含 `/\:` 和 NUL 时直接用作文件名，否则对完整 UTF-8 字节计算 SHA-256。图片、视频、资源缓存共用这一规则。

**存储格式**

- 传入的 `imageData` 是这张图本身的数据时（`HJImageDataMatchesImage`：ImageIO 能解码，像素尺寸与 `image.CGImage` 一致，宽高互换也算，即 EXIF 旋转；再按格式自身的结构确认数据没有提前结束，最后用 32px 的缩略图解码一次像素），这份数据原样作为值存储，扩展数据是一个固定的标记（"Original image data"）。不再重新编码，也不再存第二份；GIF、HEIC 等原样保留。
- 截断的判断（`HJImageDataIsTruncated`）：ImageIO 解码截断的数据不报错，缺的部分是灰的，status 也看不出来，所以按结构检查：JPEG 要走到 EOI（按段跳过，元数据里缩略图的 EOI 不算；EOI 之后的填充或第二张图没有关系），PNG 和 APNG 要有 IEND，GIF 不能断在块的中间（只缺结尾标记不算截断），WebP 看 RIFF 长度，HEIC、AVIF 看顶层 box 的长度。TIFF、BMP 等其他格式不检查。判为截断时按“其他情况”处理，传入的数据仍然能取回。
- 其他情况，值是 `HJImageDataRepresentation(image, detectOpaque)` 的结果：图片暴露了 `animatedImageData`（例如 SDAnimatedImage）时用原始动图数据；否则取第一帧（`UIImage.animatedImage` 用 images 的第一张），有 alpha 时编码为 PNG，没有时编码为 JPEG（质量 0.9）。传入的 `imageData`（不是图片、截断、尺寸不符）用 NSKeyedArchiver 归档后作为扩展数据存储，和旧版本格式一样。
- `getImageDataForKey:` 先读扩展数据：是标记时返回值本身（读一次条目，值和扩展数据来自同一版本）；否则解档扩展数据，不读图片文件（旧条目也这样读）。
- 降级：旧版本读新格式的条目，图片能解码，但 `getImageDataForKey:` 返回 nil（标记解档失败）。
- `detectsOpaqueImages`（默认 NO）：为 YES 时，位图带 alpha 通道但像素全部不透明的图也编码为 JPEG（`HJImageIsFullyOpaque`：把 alpha 画进一张 8 位 alpha-only 位图，宽×高字节，逐字节检查全为 255；精确，一个半透明像素就保持 PNG）。UIGraphicsImageRenderer 默认生成的就是这种图。

**解码**

- 用 ImageIO 解码第一帧，支持 ImageIO 能读的格式（JPEG、PNG、GIF、APNG、HEIC、WebP 等）。
- `maxPixelSize` 为 0（默认）时按原尺寸解码：读取 EXIF 方向，并把图片重绘进一张适合 GPU 的位图（BGRA、32 位主机字节序），让解码发生在调用线程而不是首次绘制时。颜色空间保留图片自己的普通 RGB 空间（Display P3 照片仍是广色域）；扩展范围的广色域空间改用 Display P3；其他情况用 DeviceRGB；创建位图失败时退回 DeviceRGB 再试。
- `maxPixelSize` 大于 0 时用 `CGImageSourceCreateThumbnailAtIndex` 边解码边降采样，不会生成原尺寸位图；EXIF 方向应用到像素上，结果的方向为 Up；小图不放大。`setImage:` 放进内存的图片不受影响。
- 从磁盘读出的图片用屏幕的 scale，不是存入时的 scale，所以点尺寸可能与内存里的不同（头文件和 README 有说明）。没有改成保存 scale：现有 App 的布局依赖磁盘读出的尺寸，扩展数据的格式也要跟着变。
- 屏幕 scale 只读一次：初始化时在主线程读取并原子保存；在那之前就要解码的话，当场读一次。
- 试过但没有采用的单次解码（2026-12）：原尺寸的 `CGImageSourceCreateThumbnailAtIndex` 峰值 137MB（重绘方案 91MB）；`CGImageSourceCreateImageAtIndex` + `ShouldCacheImmediately` 峰值 62～74MB，但返回 RGBX（字节序不是主机序），首次绘制 64ms（重绘后 17ms），并在绘制时再缓存一份转换后的位图。测试 `testFullSizeDecodesAreDisplayReady`、`testFullSizeDecodeKeepsThePixels` 固定了当前输出的格式和像素。

**编解码队列**（"Codec queue"）

- 解码和编码都在一个共享的 NSOperationQueue 上（`_HJImageCodecQueue`，`maxConcurrentOperationCount = max(2, activeProcessorCount)`，userInitiated），HJImageCache 和 HJResourceCache 共用。以前在全局队列上：读盘阻塞时 GCD 会不断加线程，48 个请求同时解码（测试里测到），每个都持有自己的位图。
- 队列上的任务不等待队列上的其他任务，调用方代码也不在这里运行（写入的完成 block 派发到全局队列，读取的回调派发到主线程），所以限流不会死锁。

**同 key 并发读合并**（"Async reads of one key"，`_HJImageReadCoalescer`，HJResourceCache 也用）

- 异步读按 key 登记（带变体：HJImageCache 是请求的缓存类型；还有发起时该 key 所在 fill guard 分片的 generation）。正在进行的读取期间，对同一 key、同一变体发起的读，如果分片的 generation 没变、也没有进行中的写，就加入它，共用结果；否则单独读（并替换登记）。正在进行的读在登记之后才读盘，所以它至少能看到加入者应看到的内容。读完时在锁内取走回调，之后没人能再加入。
- 只合并异步接口；同步的 `getImageForKey:` 不变。

**接口行为**

- `setImage:...withType:`：当 `type` 既不包含 `HJCachesTypeMemory` 也不包含 `HJCachesTypeDisk` 时直接回调 NO；Memory 位同步写内存（立即可读）；Disk 位在调用时取得写入次序，再派发到编解码队列上编码；编码完成后，只有在这期间没有同一 key 的更晚写入、删除已经落盘、也没有 removeAll 时才写磁盘。block 在磁盘写完（或被跳过）后在全局队列上调用。`completion:(BOOL stored)` 版本同时报告结果：没有图片（nil、路径读不出）、`type` 不含任何有效缓存位、编码失败、磁盘写入失败（空间不足、权限、存储未打开）为 NO；只写内存、或被更晚的写入/删除/removeAll 取代而跳过的写入为 YES（不是失败）。每次调用都恰好回调一次：withBlock: 版本以前在 nil 图片、只写内存、缓存已释放时不调用 block，现在也会调用。
- 写入次序（HJDiskCache.m 里的 `_HJDiskWriteOrder`）：每个 key 一个序号和互斥锁，加一个 removeAll 纪元和读写锁。`removeImageForKey:` 和 `removeAllImages` 也是同步地按这个次序执行。编码仍然并发、不在调用线程上，只是落盘时比较序号：比它晚的写入已经成功改过磁盘才跳过；更晚的写入还没完成时不跳过，因为它可能失败，成功时会再覆盖一次。失败的写入不占次序，更早的、仍在等待的写入照常落盘。
- `getImageForKey:withType:` 同步执行：先查内存，再读磁盘并解码，类型包含 Memory 时回填内存。`getImageForKey:withType:withBlock:` 在编解码队列上执行（同 key 的并发读会合并），回调在主线程。
- `getPathForKey:` 只在图片存为文件时返回路径；小于等于 20KB 的图片在数据库里，返回 nil。`getFileNameForKey:` 只是按规则算出文件名，不表示文件存在。`getFileSizeForKey:` 对文件和内联值都适用。

**注意**

- 同一个 key 的多次写入以最后发起且成功的为准；在编码完成前调用的同步删除或 removeAll 也会胜出（更早的写入被丢弃）。
- 编码失败（数据为 nil）或磁盘写入失败时，磁盘上什么都不改变：已存的图片和更早的、仍在编码的写入都保留（以前编码失败会删除该 key）。新图若也写了内存，内存清掉后读到的是旧图。
- 从内存里换下、删除或淘汰的图片在锁外释放（`releaseAfter:`）：关掉 `releaseAsynchronously` 时，它的析构可能执行使用者代码并再次写入缓存。HJImageCache 的内存修改和磁盘次序在同一个分片锁内取得，所以同 key 并发写入后内存和磁盘是同一张图；旧图片最后才释放，析构里的写入排在当前操作之后。`removeAllImages` 先取得磁盘写锁（等进行中的磁盘写入结束），再锁住全部回填分片，切换纪元并分离旧内存条目，随后释放分片锁，清空磁盘。等待磁盘和清空磁盘时都不持分片锁，所以主线程上的 `setImage:` 不会被它们卡住。此时新写入可以更新内存，落盘则要等清空完成。HJResourceCache 的 `_orderLock` 同样不在持锁时释放图片。
- 读磁盘后回填内存有代际保护（HJImageCache.m 里的 `_HJMemoryFillGuard`，HJResourceCache 也用它）：64 个分片，每个分片有 generation 和进行中写入数。内存 set、磁盘写入（从调用到磁盘改完或被丢弃）、删除、removeAll 开始和结束时各把 generation 加一，期间计为进行中。读者在读磁盘前取快照，解码后在分片锁内检查 generation 未变、内存里也没有这个 key，才回填；否则只返回读到的图、不缓存。读盘、解码时不持锁。代价：同一分片里其他 key 的写入也会让一次回填作废，只是之后多读一次磁盘。
- 直接操作 `memoryCache` 属性不经过这个保护。
- `setImageWithPath:` 用 `imageWithContentsOfFile:` 读入后按 UIImage 存储，同样会重新编码（传入的 `imageData` 是这张图的数据时除外，见存储格式）。

### HJVideoCache（HJVideoCache.h / HJVideoCache.m）

**职责。** 视频的磁盘缓存，没有内存层。持有一个 HJDiskCache（`initWithPath:`，Mixed 20KB），归档和解档 block 为恒等函数，文件名为“安全的 key”加 `.mp4`（规则同图片缓存）。

**写入**（在调用时取得写入次序，规则同图片缓存；之后在默认优先级的全局队列上异步执行；`withType:` 参数被忽略，总是只存磁盘）

- `setVideo:...`（PHAsset）：只发起一次 `PHImageManager` 请求取得播放项（允许网络），按 `assetStorage` 生成文件（"Asset to file"，`_HJVideoFileForAsset`，HJResourceCache 也用）。默认以中等质量导出为 MP4 到 `NSTemporaryDirectory()` 下的临时文件（不导出到缓存目录，缓存里永远看不到写了一半的文件），再移动入库，不读回、不重写。导出失败时直接复用本次请求拿到的 `playerItem.asset` 的原始文件 URL（只接受 file URL；慢动作、编辑过的视频是 AVComposition，没有 URL）以复制方式入库，不再二次请求 `PHImageManager`；都失败时（例如资源在 iCloud、设备离线）回调 NO，什么都不改变：已存的视频和更早的、仍在导出的写入都保留（以前会删除该 key）。导出状态为完成、失败或取消都会回调。
- `setVideoWithPath:`：路径是已存在的文件时，以复制（APFS 上是 clone）方式入库，字节不经过内存；否则当作 assets-library URL 字符串，用已废弃的 `fetchAssetsWithALAssetURLs:` 取得资源再导出。
- 传入的 `videoData` 归档后作为扩展数据，`getVideoDataForKey:` 只读并解档这份数据，不读视频文件。

**读取**

- `getVideoForKey:` 把整个视频读成 NSData（超过 1MB 时是内存映射）。大文件应优先用 `getPathForKey:` 拿文件路径。异步版本的回调在主线程，类型总是 Disk。
- `getPathForKey:` 只在视频存为文件时返回路径（小于等于 20KB 的在数据库里）。

**工具方法**

- `assetStorage`：`Original` 时直接用资源自己的文件（file URL 且可读），以复制（clone）方式入库，不移动也不删除它；没有本地文件时改用 `Passthrough`。`Passthrough` 不重新编码导出；MP4 装不下这些轨道时用 QuickTime（`.mov`）。`Passthrough` 不一定出现在 `exportPresetsCompatibleWithAsset:` 的结果里（模拟器上就不在），所以不预先检查，失败由导出本身报告。HJVideoCache 的文件名始终是 `<key>.mp4`（`getFileNameForKey:` 是公开的规则），与容器无关。
- `+getImageForVideo:` 同步取第 0 秒的画面（应用轨道方向），原尺寸。
- `+generateImageFromVideo:completed:` 在后台队列异步取第 2 秒的画面，原尺寸，资源不可导出时直接失败，回调在主线程。
- `+getImageForVideo:maximumSize:`、`+generateImageFromVideo:maximumSize:completed:`：同样的帧，用 `AVAssetImageGenerator.maximumSize` 在解码时缩小（保持宽高比；CGSizeZero 为原尺寸）。异步的新方法不检查 `isExportable`（已废弃、会阻塞，也不说明能不能读帧），读不出帧时照样失败。旧方法行为不变。

**注意**

- `completion:(BOOL stored)` 版本报告结果：没有可存的内容（nil 视频或路径、assets-library URL 找不到资源、导出和原始文件都不可用）或磁盘写入失败为 NO；被更晚的写入、删除或 removeAll 取代为 YES。回调在全局队列上、恰好一次；withBlock: 版本包装它，所以以前不调用 block 的失败情况（找不到资源、导出失败、缓存已释放）现在也会调用。
- 与图片缓存一样，最后发起且成功的写入、删除或 removeAll 胜出；被更晚的操作取代的导出，临时文件会被删除，不会入库。

### HJResourceCache（HJResourceCache.h / HJResourceCache.m）

**职责。** 按内容类型分桶的资源缓存。每种类型一个桶，每个桶是根目录下一个独立的 HJDiskCache，有自己的数据库、限额和 LRU，所以大视频不会把图片挤出缓存。图片另有一个解码后图片的内存缓存。默认根目录是 Caches/HJCache/Resource。

**内置桶**

| 类型 | 目录 | 存储类型 | 容量上限 | 保留时间 | contentTypes |
| --- | --- | --- | --- | --- | --- |
| image | Images/ | Mixed 20KB | 300MB | 7 天 | public.image |
| video | Videos/ | File | 1GB | 3 天 | public.movie |
| audio | Audios/ | File | 200MB | 7 天 | public.audio |
| other | Others/ | Mixed 20KB | 100MB | 7 天 | 无 |

`HJResourceBucketConfiguration` 的默认值：Mixed、内联阈值 20KB、不限数量、100MB、7 天、freeDiskSpaceLimit 0（不按剩余空间清理）。每个桶独立检查 freeDiskSpaceLimit：剩余空间不足时，桶会从自己身上删掉全部差额。以前每个桶都继承 500MB，空间不足时四个桶各删一份差额，最多删掉所需的 4 倍（比差额小的桶会被清空）。需要时只给一个桶（例如视频桶）设置；系统在空间不足时也会清理 Caches/。

**图片内存缓存。** `imageMemoryCache` 的 costLimit 为 `min(物理内存 / 8, 256MB)`，12 小时过期，内存警告和进入后台时清空，cost 为位图字节数（动图算所有帧）。从创建起就按多进程的方式跟踪修改（`followChanges:`），与 `multiProcess` 无关：图片桶可能已被本进程的另一个缓存以多进程模式打开，若到打开桶时才开始跟踪，会清空内存，刚存入的图片会短暂读不到。

**类型注册**

- `registerType:configuration:` 可以新增类型，或替换内置类型的配置，注册时复制类型名和配置，包括 `contentTypes` 数组中的每个字符串。停用名单 `_refused` 也保存类型名副本。目录名相同（不区分大小写）的类型不能注册；目录名不同但实际指向同一目录（符号链接）的，打开桶时按设备号和 inode 判断，后注册的那个不使用：读未命中、写失败，并打印日志。已打开的桶的符号链接之后被改指，按链接现在的指向就看不出来了，所以新桶打开后还要看拿到的 `HJDiskCache` 实例是否已被另一个桶使用，是就同样不使用。
- 只能在第一次使用之前注册：任何读或写都会打开某个桶（`_diskForType:`），同时把 `_used` 置为 YES；异步读写、移动和删除在提交时就置（`_closeRegistration`），不等后台执行。之后注册一律返回 NO。这样一次读写不会跨越两套配置。
- 配置无效时拒绝：目录名为空、是 `.` 或 `..`、含 `/`；存储类型为 SQLite（会把每个文件都读进内存）。两个类型的目录名大小写不敏感地相同时也拒绝（会共用一个数据库）。
- 桶在第一次用到时才打开。读操作以 `create:NO` 打开：桶目录不存在就返回 nil，不会为一次读创建空数据库。

- `setData` 和 `setFileAtPath` 在提交时复制显式类型名。调用方随后修改原字符串时，写入和完成回调仍使用提交时的类型。

**类型识别**（`_resolveType:`）

1. 调用方显式指定的类型（未注册的类型返回 nil，写入失败）。
2. 各类型的 `headerMatcher`（检查最多前 64 字节），注册类型先于内置类型。
3. 内置文件头签名：JPEG、PNG、GIF、WebP、TIFF、BMP 为图片；RIFF 的 WAVE、AVI；ISO 基础媒体文件（ftyp）按 major brand 和兼容 brand 区分 HEIC/AVIF 图片、M4A 音频和 MP4/MOV/M4V/3GP 视频；Matroska/WebM 视频；FLAC、Ogg、ID3/MP3、AMR、ADTS AAC、MPEG 音频帧。PDF 和 ZIP 只用于推断扩展名，不决定类型。
4. MIME 类型对应的 UTI，再到文件扩展名对应的 UTI，与各类型的 contentTypes 做一致性检查（`UTType` 的 `conformsToType:`）。MIME 先去掉分号之后的参数、去空白并转小写；`dyn.` 开头的动态 UTI 视为未知。
5. 对数据（不是文件）再试一次 ImageIO：能解码的归为图片（例如 ICO、RAW 等没有内置签名的格式）。
6. 最后归为 Other。

**文件名。** “安全的 key”（规则同图片缓存）加推断出的扩展名；扩展名来自签名、MIME、原文件扩展名或 UTI，只有 1 到 16 个字母数字才使用，并转为小写。

**线程模型**

- 一把 pthread 互斥锁保护类型表、配置表和已打开的桶；`_used` 是原子变量，提交请求时不必等待正在打开的桶。
- 一个串行队列 `com.hj.cache.resource`：`setData:`、`setFileAtPath:`、`setImage:` 的磁盘写入和 `setAsset:` 的登记和落盘都在这里异步执行，按入队顺序进行，完成回调在主线程。`setImage:` 的编码不在这里（见下）。
- `moveKey:`、`removeResourceForKey:type:`、`removeAllResourcesOfType:` 用 `dispatch_sync` 在这个队列上同步执行，会等待之前排队的写入完成；已经在队列上时直接执行（用 queue-specific 识别，避免死锁）。它们只清除比自己早的内存图片：在等待期间由其他线程的 `setImage:` 放进内存的图，次序在后，予以保留（`_turn` 是队列上最近轮到的写入的序号；清空时由 `_removeAllObjectsExceptForKeys:` 一步完成，读取不会中途落空）。
- 读接口（`imageForKey:`、`dataForKey:type:`、`fileURLForKey:type:` 等）不经过队列，直接读对应的桶。

**写入与一致性**

- `setData:` 先复制数据再入队。`setFileAtPath:` 读文件头识别类型，以复制（clone）方式入库，只有小于等于内联阈值的值才读进内存。
- `setImage:` 立即写内存，然后在队列上取得次序：在图片桶这个 key 的待写列表末尾登记（"Pending writes"），到编解码队列上编码，编完再回到队列上写磁盘，前提是它还在列表里。之后对这个 key 图片的改动（写入图片桶、删除、移出图片桶、removeAll）成功后，会取消比它早的待写，所以不论它在编码结束前还是后执行，更晚的改动都胜出。失败的写入只移除自己：更早的、仍在等待的写入照常落盘。这样 `dispatch_sync` 的删除只等磁盘操作，不等排在前面的编码。`detectsOpaqueImages` 同 HJImageCache。`setImage:forKey:completion:` 报告结果（主线程，与其他写入一致）：编码失败或磁盘写入失败为 NO；被更晚的改动取代为 YES。`setData:`、`setFileAtPath:` 的 success 是磁盘写入的结果。
- `imageForKey:completion:` 在编解码队列上执行，同 key 的并发读合并（规则同图片缓存）。
- `setAsset:`：图片资源取原始数据（`requestImageDataAndOrientationForAsset:`）存入图片桶；视频资源按 `videoAssetStorage` 生成文件（同 HJVideoCache，默认中等质量 MP4），临时文件移动入库，资源自己的文件复制入库，扩展名用实际容器的（mp4、mov，以前固定 mp4）；都不行时复制原始文件；其他媒体类型直接失败。
- 写入图片桶时，落盘成功后才删除内存里的这个 key：写入失败时原图仍可读（它可能只在内存里）。每次写入在调用时取得序号，与内存写入、入队在同一把锁内完成（"Order of the calls"），所以比这次写入更晚的 `setImage:` 放进内存的图不会被删掉。`imageForKey:` 的回填用与 HJImageCache 相同的代际保护：`setImage:`（从调用到磁盘写完）、写入图片桶、删除、removeAll、移出图片桶都计为写入，与之重叠的读不会把旧图放回内存。
- 同一个 key 可以在每种类型下各存一份；`typesForKey:` 按注册顺序列出它所在的类型。
- `moveKey:fromType:toType:` 把存错类型的资源移到另一个桶：由 `HJKVStorage` 的 `_takeItemForKey:copy:` 取出同一版本的值和扩展数据（文件先克隆到 tmp/，再移入目标桶），写入目标桶后，只在源条目自读取以来没有被写过时才删除它。判断方式与带进度的清空相同：任何写入都会把 key 移出登记的快照，内容相同的重写也算。源条目期间被改写或删除失败时返回 NO：两边都有这个资源，源桶的内存图片和待写都不动，再调用一次即可完成移动。

**注意**

- 同一路径请使用一个实例：两个实例共用磁盘缓存（HJDiskCache 每路径一个实例），但不共用图片内存缓存；后打开的实例沿用先打开的桶的限额。
- 桶目录已被 HJCommonCache 占用时（归档格式），这个桶不可用：`diskCacheForType:` 返回 nil，读写失败，日志只打印一次。
- `setAsset:` 在调用时登记到同一个待写列表，规则与 `setImage:` 相同。取资源或写入失败时磁盘上原有的内容和更早的待写都保留。它落盘时如果内存里已有更晚的 `setImage:` 的图，不会把那张图移出内存。资源成功获取但写入已被取代时回调 YES，临时导出文件照常清理。
- `dataForKey:type:` 对视频会读整个文件，应优先用 `fileURLForKey:type:`。

## SDBridge

接入方式：把一个 HJCommonCache 实例设为 `SDWebImageManager` 的 imageCache；或者在 `SDImageCacheConfig` 里把 diskCacheClass 设为 HJDiskCache、memoryCacheClass 设为 HJMemoryCache，让 SDImageCache 使用它们。

**多进程。** 第一种接法可以和其他进程共用目录：用 `multiProcess:YES` 创建 HJCommonCache 即可，桥接的查询和写入走同一套按 key 的修改计数，对方改过的图片不会再从内存返回。第二种接法不行：SDImageCache 用 `initWithCachePath:config:` 创建 HJDiskCache，总是默认模式。示例见 `Example-Swift/HJCacheDemoShared/SDWebImageWork.swift`。

**存储格式（三个分类共同遵守）。** 图片数据原样存储，不归档；旧版本桥接归档过的条目（以 `bplist00` 开头、解档后是 NSData）读取时自动解包，其他数据视为图片数据本身。因此经桥接写入的 key 只能经桥接读取：HJCommonCache / HJDiskCache 自己的 `objectForKey:` 期望归档对象，遇到无法解档的条目会将其删除。建议为 SDWebImage 单独使用一个缓存实例和路径。

### HJMemoryCache+SDAdditions

- 实现 `SDMemoryCache`。`initWithConfig:` 调用 `init`，把配置存为原子保留关联对象（`OBJC_ASSOCIATION_RETAIN`），默认设 `shouldRemoveAllObjectsWhenEnteringBackground = NO`（仅在内存警告时清空，不随退后台清空，对齐 `SDMemoryCache`），并通过挂载在关联对象上的轻量私有 KVO 观察者动态同步 `config.maxMemoryCount`、`config.maxMemoryCost` 到 `countLimit`、`costLimit`（SDWebImage 里 0 表示不限，映射为 `NSUIntegerMax`；观察者在自身 `dealloc` 自动注销，不重写分类 `dealloc` 且无循环引用）。
- `setObject:forKey:cost:` 转发到 `setObject:forKey:withCost:`。SDImageCacheConfig 的其他内存选项（如弱引用内存缓存）不读取。

### HJDiskCache+SDAdditions

- 实现 `SDDiskCache`。`initWithCachePath:config:` 声明“原样数据”格式（路径被 HJCommonCache 占用时返回 nil），以内联阈值 0 初始化，即 File 类型，每个值都是 data/ 下的一个文件，`cachePathForKey:` 指向的文件就是图片数据。但如果这个路径已经有 HJDiskCache 实例，会返回已有实例并沿用它的类型（见 HJDiskCache 的单实例规则），这时小值可能在数据库里。
- `setData:forKey:` 原样存储；数据为空时什么也不做（SDImageCache 不会因为 nil 数据删除条目）。
- `extendedDataForKey:` 只读扩展数据；`setExtendedData:forKey:` 只改扩展数据列，不读写图片数据。
- `cachePathForKey:`：有数据文件时返回它；条目存在但存在数据库里时返回 nil；条目不存在时返回它若以文件存储会在的位置（data/ 下按文件名规则生成的名字）。
- `removeExpiredData` 按 `maxDiskAge`（从最后访问算起，不是 SD 的修改时间；`< 0` 表示不限，`0` 表示全部立即过期，与 `SDDiskCache` 一致）和 `maxDiskSize`（`0` 表示不限）同步裁剪。
- `totalSize` 返回 `NSUInteger`（对齐 `SDDiskCache` 协议，将 `totalCost` 非正值钳制为 `0`）。`dataForKey:` 算一次访问。

### HJCommonCache+SDAdditions

**职责。** 让 HJCommonCache 实现 `SDImageCache`：查询、存储、删除、包含判断、清空。

**队列模型。** 每个 HJCommonCache 实例在第一次使用时（全局 `os_unfair_lock` 保护）创建一份 `SDHJPluginIOState`，作为关联对象保存：

| 成员 | 类型 | 作用 |
| --- | --- | --- |
| writeQueue | 串行，user-initiated | store、remove 按调用顺序执行：每次写入先等自己的编码完成，再把磁盘修改以 barrier 提交到 HJDiskCache 的磁盘队列（`_writeAsync:`），不阻塞查询 |
| SDHJPluginEncodeQueue | NSOperationQueue，所有实例共享，user-initiated，并发上限 max(2, 核数/2) | store 的编码和扩展对象归档：store 一发起就在这里开始，多次 store 的编码并行执行 |
| HJDiskCache 的磁盘队列 | 并发 | 磁盘查询并发执行（`_readAsync:`）；store / remove 的磁盘修改和 clear 的清空作为 barrier |
| pendingKeys（NSCountedSet）、pendingClears | 由 `os_unfair_lock` 保护 | 写入发起时登记，磁盘修改完成后注销 |

**读写一致性。**

- 桥接的 store 和 remove 与 HJCommonCache 共用写入序号和 removeAll 纪元。磁盘修改在 barrier 内执行，规则同上，只有一点不同：桥接自己的写入之间不互相代替（它们本来就按调用顺序落盘），只有 HJCommonCache 自己更晚的写入才代替桥接的写入。清空已使纪元失效时跳过。只写内存的操作使用分片代际，磁盘写入仍可继续。
- clear（包含磁盘）是 HJCommonCache 的异步 removeAll：调用时纪元加一、计入 `_queuedClears`，并立即把清空作为 barrier 排进磁盘队列（在 `_diskLock` 写锁内执行）。之后发起的写入，无论是桥接的还是 HJCommonCache 的同步写，都落在清空之后；之前发起、还在编码的写入被纪元作废。
- 查询前检查 key 是否待写（pendingKeys 里有它）：不待写就直接进磁盘队列；待写就先经过 writeQueue 再进磁盘队列，保证能读到在它之前发起的写入。编码只拖慢同一 key 的查询，其他 key 不受影响。
- 同步磁盘查询（`QueryDiskDataSync` 等）同样等待：key 待写时先 `dispatch_sync` 到 writeQueue（已在 writeQueue 上或在编码线程上则跳过），再用 `_readSync:` 排到磁盘队列已有的 barrier 之后读（已在磁盘队列上则直接读，避免死锁）；只有 clear 待完成时只做后一步。磁盘查询读之前取快照，解码后只有快照有效才写回内存，并用 `replace:YES` 覆盖内存里已有的对象（和 SDImageCache 一样，例如已有的是另一个图片类）。所以与之重叠的写入不会被查询回填的旧图覆盖。
- 编码并行、落盘按序：store 发起时把编码交给 SDHJPluginEncodeQueue，同时把写入排进 writeQueue；writeQueue 轮到这次写入时 `dispatch_group_wait` 它的编码，再提交磁盘修改。所以落盘顺序、完成回调顺序（主队列）都与调用顺序一致，等待时不持锁。并发上限取核数的一半：真机 iPhone 17 Pro 上，存 10 张需要编码的 512px 图从 177ms 降到 87ms，同时其他 key 的查询 p50 从 2.5ms 变为 3.8ms；用满全部核心时是 61ms / 30ms，查询抢不到 CPU。user-initiated 而不是 utility，避免主线程同步查询等低优先级编码。
- 编码线程用线程局部标记 `SDHJPluginInEncoding` 标识：编码器（SDWebImage 的 coder，可能回调缓存）里发起的同步查询不再 `dispatch_sync` 到 writeQueue，因为 writeQueue 可能正在等这次编码。
- 存储时，没有 imageData 就编码：优先 SDAnimatedImage 的原始动图数据；否则按 `sd_imageFormat`，未知时动图用 GIF，静态图有 alpha 用 PNG、没有用 JPEG。编码结果为 nil 时不改磁盘（SDImageCache 也不删除）。`sd_extendedObject` 在调用时归档（之后修改对象不影响这次写入），与图片数据在同一次写入中存为扩展数据，查询时解档回填到图片上。
- image 为 nil、只有 imageData 且类型为 All 时，内存里没有新图可放。提交时记下内存条目的序号（`HJMemoryCache` 每次写入递增），写盘成功后只移除序号仍相同的条目；写入失败、被后来的写入取代时内存不变。
- 内存 cost 用 `sd_memoryCost`。

**查询选项。** options 按 SDWebImageOptions 解释（SDImageCache 会自己转换为 SDImageCacheOptions）：支持 `DecodeFirstFrameOnly`、`MatchAnimatedImageClass`、`QueryMemoryData`、`QueryMemoryDataSync`、`QueryDiskDataSync`；`SDWebImageContextStoreCacheType` 决定磁盘命中后是否写回内存。

**回调约定**

- 异步的磁盘查询、磁盘 store、remove、contains、clear，完成回调都在主线程。
- 被取消的异步查询只回调一次 (nil, nil, SDImageCacheTypeNone)，在主线程：读磁盘前已取消就不读；读期间取消的，回调时仍以取消为准。
- 同步返回的情况在调用线程上回调：key 为 nil、缓存类型无效、内存命中且不需要数据、只操作内存的 store / remove / clear / contains，以及同步磁盘查询（`QueryMemoryDataSync` / `QueryDiskDataSync`）。
- 磁盘限额使用 HJDiskCache 自己的 costLimit、ageLimit 等，按最后访问时间计算，不读 SDImageCacheConfig；`shouldCacheImagesInMemory` 等选项也不读取。

**注意**

- 同步磁盘查询会等待同一 key 还在编码的写入，耗时可能是一次编码的时间（大图几十到几百毫秒）；在主线程上用 `QueryDiskDataSync` 时要考虑这一点。
- 待写 key 的查询经过 writeQueue 才读，所以它可能看到在它之后发起的 clear（clear 不等编码）或 HJCommonCache 的同步写。读到的是更新的状态，不是旧数据。
- 混用桥接接口和 HJCommonCache 自己的 set/remove 时，顺序有保证，但存储格式仍不兼容（见上）：经桥接写入的 key 只能经桥接读取。

## 线程安全、持久性与一致性汇总

每一层的同步机制有明确的归属：字节读写的正确性由 HJKVStorage 的锁保证，异步操作之间的顺序由上层的队列和代际保证。

| 层 | 同步机制 | 保证 |
| --- | --- | --- |
| HJKVStorage | 公平 pthread 互斥锁；文件字节在锁外读写；trash、checkpoint 两个串行队列和原子标志 | 索引、计数与文件始终一致；连续写入不会饿死读，反之亦然；检查点和文件删除不占锁 |
| HJMemoryCache | os_unfair_lock；trim 串行队列；每批 32 个节点 | 链表和字典同步更新；对象不在锁内释放；trim 不会长时间阻塞读写 |
| HJDiskCache | 全局路径表加互斥锁；并发队列加 barrier 写；合并的写后 trim；格式声明；图片/视频写入次序表 | 同一路径只有一个实例，两种格式不共用；异步写按调用顺序生效，之后排队的异步读能看到结果 |
| HJCommonCache | 64 个分片锁（代际、进行中写入、序号）；每 key 互斥锁；纪元锁；磁盘读写锁；读合并锁 | 回填不会覆盖重叠的写入；最后请求的写入在内存和磁盘两层都胜出；removeAll 之后不会有旧写入落盘 |
| HJResourceCache | 配置互斥锁；串行写队列；同步删除；图片回填的分片代际 | 写入、删除、移动按顺序执行；首次使用后配置不再变化；回填不覆盖重叠的写入 |
| HJImageCache / HJVideoCache | 每 key 序号和互斥锁、removeAll 纪元和读写锁（存于共享的 HJDiskCache）；图片回填的分片代际 | 最后发起的写入、删除、removeAll 胜出；回填不覆盖重叠的写入 |
| SDBridge | 串行 writeQueue、磁盘队列、待写标记；HJCommonCache 的有序写入和纪元 | 查询（含同步查询）能看到它之前发起的写入；与 HJCommonCache 自身写入的顺序一致；查询回填不覆盖重叠的写入 |

**持久性**

- 文件先写入 tmp/，再以 rename 原子地移到 data/，不会出现半个文件。写入或删除的中途崩溃（含手动杀 App 的 SIGKILL），只会留下临时文件、孤儿文件或悬空行，由打开后的数据文件扫描清理。覆盖写在新索引提交前被打断时，先前提交的文件仍由旧索引引用。
- SQLite 用 WAL 加 synchronous=normal：断电可能丢失最后几次提交，但数据库不会损坏。对缓存来说，这个取舍可以接受；需要断电也不丢的路径把 `durability` 设为 Full。busy_timeout 让与检查点重叠的写入等待而不是丢失。
- 内存中暂存的访问时间只影响 LRU 顺序，在按访问时间淘汰、进入后台、终止和关闭之前都会写回；进程被强杀时最多丢失最近不到 256 条访问时间。
- 只有布局版本不符，或数据库确实损坏（SQLITE_CORRUPT / SQLITE_NOTADB）且救不回任何条目时，整个目录重置；部分损坏时重建数据库，只丢坏页里的条目。首次解锁前、磁盘满、权限错误等暂时打不开的情况不删除任何数据，存储保持未打开并定期重试，恢复后原有数据照常可用。
- 写入失败可以用 HJDiskCache / HJCommonCache 的 `storeObject:` 系列方法、HJImageCache / HJVideoCache 的 `completion:(BOOL stored)` 写入方法，以及 HJResourceCache 写入方法的 success 参数得知。

**性能与稳定性的关系。** 本项目规定，性能优化不得削弱持久性、数据一致性和线程安全，有取舍时优先稳定性。延迟写回访问时间、延迟加载计数、后台删除文件、锁外检查点、空闲截断 WAL、合并的写后 trim、分批的内存 trim、编码移出 barrier、并发读合并等优化，都附有对应的一致性测试和前后对比基准。

## 约束与易错点

- **同一路径同一实例。** HJDiskCache 按路径返回已有实例，限额被所有使用者共享；包装类不依赖共享的 custom block。归档格式（HJCommonCache）和原样格式（其他）不能共用路径，后创建的返回 nil。HJResourceCache 同一路径也只用一个实例。
- **一个目录一个进程，除非用多进程模式。** 单实例表只在进程内有效。App 和扩展共用目录时，双方都要用 `multiProcess:YES` 打开。
- **先注册再使用。** HJResourceCache 的 `registerType:configuration:` 必须在第一次读写之前调用，之后返回 NO。
- **64 位尺寸与时间戳。** HJKVStorage 的尺寸接口和时间戳接口（`modTime`、`accessTime`、`removeItemsEarlierThanTime:`）均为 `int64_t`（Swift 里是 `Int64`）；“不限 / 全部删除”哨兵是 `INT64_MAX`，`removeItemsToFitSize:INT_MAX` 表示 2GB 上限，`removeItemsEarlierThanTime:INT_MAX` 表示 2038-01-19 真实时间戳。HJDiskCache 的 costLimit 大于等于 INT64_MAX 才视为不限。计数接口仍是 int，INT_MAX 表示不限。
- **0 的含义。** HJMemoryCache 和 HJDiskCache 里限额为 0（或 age 小于等于 0）意味着清空；SDWebImage 里 0 意味着不限，桥接分类已做转换，自己设置限额时要注意。
- **key 复制。** HJMemoryCache 会复制可复制的 key，之后修改原 key 不影响缓存。
- **桥接格式。** 经 SDBridge 写入的条目只能经 SDBridge 读取。
- **回调线程不统一。** HJCommonCache 的异步回调在全局队列或磁盘队列；图片、视频缓存的写入回调在全局队列，读取回调在主线程；资源缓存和 SDBridge 的异步回调在主线程；SDBridge 的同步路径在调用线程。
- **图片、视频缓存的写入顺序。** 最后发起的写入、删除、removeAll 胜出；读磁盘后的回填不会覆盖与之重叠的写入（直接操作 `memoryCache` 的除外）。
- **剩余空间限制。** HJResourceCache 的桶默认不按剩余空间清理；只给一个桶设 freeDiskSpaceLimit。
- **同步查询会等编码。** SDBridge 的 `QueryDiskDataSync` 遇到同一 key 还在编码的写入时会等待它。
- **大文件。** 视频和大资源用 `getPathForKey:` / `fileURLForKey:type:` 取路径，不要读成 NSData。

## 测试、基准与发布

### 测试布局

单元测试在 Example-Swift/HJCacheDemoTests，用 HJCacheDemo scheme 运行，含下表中的 629 个 Objective-C XCTest 方法和 `HJCacheDemoTests.swift` 中的 4 个 Swift Testing 互用回归用例（覆盖 `HJKVStorageItem.value` 空安全、`HJDiskCache` 自定义 block 可空返回值、`HJCommonCache` 基础读写及 64 位时间戳 `Int64` 桥接）。基类 `HJCacheTestCase` 为每个测试准备一个全新的空目录（tearDown 时删除），并提供 `waitUntil:timeout:`、确定性数据、普通图片和噪声图片（不可压缩，JPEG 很大）等工具；`HJTestConcurrently` 在最多 8 个工作线程上并发执行，用 `dispatch_group_async` 实现，因为 Thread Sanitizer 对 `dispatch_apply` 的 block 捕获会误报数据竞争。

| 测试类 | 数量 | 覆盖 |
| --- | --- | --- |
| HJKVStorageTests | 187 | 访问时间写回失败、空扩展数据、系统拒绝的文件名、SQLite 非法 UTF-8 与含 NUL 的 filename 绑定、64 位时间戳（2038 年后）、前导 U+FEFF、嵌套清空、清空期间改写、三种存储类型、内联与文件互相覆盖、缺失文件、长度不符的文件、批量删除中的无效 key、数据库删不掉时的清空、清空失败后的恢复、重新打开期间目录又被删除（次数上限、权限不足时不变、多进程换锁）、trim 顺序、运行总计、WAL 的空闲截断与大小上限（含后台检查点停住、正在进行、有连接在读、两个进程同时写、主线程写入不清空）、清空和重新打开期间的检查点、busy 等待、慢读取时的写入（让出、放弃后重来、停用时放锁、读取只让一次）、持锁进程被杀后的总数、损坏重置与多进程广播（含延后安装）、清空和批量删除途中对方重建、旧版本清空、trash 与临时文件、并发、分批 trim 放锁与期间写入、暂时打不开时保留数据、文件标识与恢复后的文件、启动扫描（孤儿文件、悬空行、与写入并发）、持久性等级、文件名规则、写入和批量删除失败时保留旧文件、共用文件名、清空前核对格式、扫描和清空期间目录被替换、枚举 key 出错、版本文件缺失、数据库坏页的重建与中断后的安装、更新版本的目录、后台活动主线程唤醒（不漏、不积累信号）与延后关闭超时、初始化提前失败不碰互斥锁、errorLogsEnabled 并发读写 |
| HJStorageSafetyTests | 15 | 入库期间的临时文件清理、移动失败放回源文件、超过 2GB 的值、非专用目录、索引丢失或使用中目录被删除后重新开始、路径写法、连续读取时的写入、空闲截断不占锁、动图成本、资源缓存打开期间的内存图片 |
| HJDiskCacheTests | 75 | 异步元数据快照、含 NUL 的键、共享对象的扩展数据、异步请求生命周期、归档、读取期间更换解档回调、默认文件名、异步顺序、单实例、目录被删除或替换、符号链接改指、限额 trim（含 NaN/±INFINITY）、64 位尺寸、批量删除、写入失败的返回值、初始化提前失败不碰互斥锁、缺类与损坏的条目、自动清理的优先级 |
| HJSDBridgeTests | 60 | 只存数据时的旧内存图片、扩展对象快照、SD 协议行为（含 `maxDiskAge == 0`、`totalSize` 无符号类型、`HJMemoryCache+SDAdditions` 退后台不清空与 KVO 动态同步）、取消、写入顺序、读写一致性、同步查询等待、与 HJCommonCache 写入的顺序、旧格式解包、多进程、磁盘清空失败时的内存 |
| HJCommonCacheTests | 73 | 空扩展数据、同步归档重入、异步写盘失败内存 cost 更新、路径别名下的写入顺序、两级查询与回填、代际一致性、写入顺序、removeAll 纪元、清空时析构重入、可变键、并发读合并、磁盘写入失败的返回值、同目录的子类、按键的扩展数据、并发开关同一路径、磁盘清空失败 |
| HJMemoryCacheTests | 36 | 成本溢出、LRU、限额、分批 trim、同步/主线程释放策略、派发释放后调用方不再持有（所有取出途径、上层缓存）、通知回调并发清空安全、重复 key 保留去重、key 复制、释放线程、释放与自动清理的优先级 |
| HJImageCacheTests | 80 | 系统拒绝的文件名（含视频和资源缓存）、含 NUL 的键、`key == nil` 回调、空 `withType:0` 返回 NO、解码、降采样、颜色空间、原尺寸解码的格式与像素、内存/磁盘分类写入、写入顺序、同路径的格式与文件名、回填与重叠写入、编解码限流、同 key 读合并、默认内存上限、原始数据存储与旧条目、截断的原始数据、不透明检测、写入结果回调、同目录复用实例、释放缓存后写完 |
| HJResourceCacheTests | 70 | 移动期间的写入、提交时锁定注册、含 NUL 的键、类型识别、桶隔离（含符号链接）、注册、移动、同路径共享、默认剩余空间限制、图片回填与重叠写入、编解码限流、同 key 读合并、编码不阻塞删除且保持顺序、图片写入结果回调、资源写入的次序与失败、复制期间持有视频资产、释放缓存后写完 |
| HJVideoCacheTests | 33 | 含 NUL 的键、`key == nil` 回调、导出失败单次 `PHImageManager` 回退、文件入库、扩展数据、写入顺序、限定尺寸的缩略图、截图的优先级、视频资源的三种存法、写入结果回调、释放缓存后写完 |
| HJCacheDemoTests（Swift Testing） | 4 | `HJKVStorageItem.value` 可空安全、`HJDiskCache` 自定义 block 返回 `nil`、`HJCommonCache` Swift 基础读写、`HJKVStorage` 64 位时间戳 `Int64` 桥接与 2038 年后淘汰 |

有两个示例工程：Example 是 CocoaPods 示例；Example-Swift 通过 SwiftPM 引用本地源码（`..`，相对于 Example-Swift），单元测试和基准都在这个工程里。两者都带自定义扩展、小组件和操作扩展（共用 Example-Swift 里的代码），用 Scripts/test-on-device.sh 在真机上测 App Group 容器里的缓存，见 APP-GROUP.md。

### 基准测试

基准是独立的 target HJCacheDemoBenchmarks，只在 HJCacheBenchmarks scheme 里（Release 编译、关闭代码覆盖率），⌘U 跑单元测试时不会执行。每项结果输出一行 `BENCH|名称|数值|单位`，数值是多次重复（HJBenchmarkTests 里是 5 次）的中位数；不适用时输出 `n/a`。

| 基准类 | 用例数 | 内容 |
| --- | --- | --- |
| HJBenchmarkTests | 48 | 读写命中、并行读、64MB 写入期间的读延迟、20MB 大读、图片数据与解码（含首次绘制）、100MB 视频、读取中删除 1000 条、1 万条的 trim/总计/flush/打开、文件名哈希、图片读取与回填；B21–B28：32 张大图并发读、同 key 64 次并发读、1000 次内存写入、带/不带 imageData 的写入、排队编码后的删除延迟、4K 视频缩略图、视频三种存法（AVFoundation 代理测量）、带 alpha 标记的不透明图；B29 trim 1 万→5 千期间的读延迟（File、Mixed）、B30 删除 1000 条逐个与批量；B31 类照片 4000×3000 的 JPEG/HEIC 解码；B32 64px 小图磁盘命中的分步耗时（PNG/JPEG/HEIC，读取、建 source、建图、读属性、重绘，以及一次缩略图调用的替代做法）；B46、B47 持续密集写入的吞吐与单次耗时（检查点正常、检查点停住；主线程、其他线程），B48 其他线程清空 WAL 时主线程读写的等待；运行结束输出设备热状态 env_thermal_state；存储层按 inline、mixed、sqlite、file 四个标签测（当前版本没有 inline，输出 n/a） |
| HJDiskCommonBenchmarkTests | 11 | HJDiskCache 与 HJCommonCache：超限写入高峰、异步 set、并发读合并、内存成本限制等 |
| HJMemoryCacheBenchmarkTests | 9 | 内存缓存：set/get、并发混合负载、大对象覆盖期间的读延迟、空闲自动 trim 的 CPU、大量释放时的调用耗时与释放延迟（空闲、CPU 占满）等 |
| HJResourceBenchmarkTests | 7 | 资源缓存：数据和文件的类型识别、写图片数据、存 50MB 视频文件、读图片和小数据、打开桶与 typesForKey |
| HJSDBridgeBenchmarkTests | 5 | SD 桥接：1MB 数据读写、5MB 条目的 setExtendedData、存储与磁盘查询、异步查询、编码存储期间的查询延迟 |
| HJSDComparisonBenchmarkTests | 3 | 与 SDWebImage 自带缓存对比：大图、小图、内存 contains/remove |

基准代码只使用新旧版本都有的 API，新 API 用 `respondsToSelector:` 判断；存储层基准还在运行时探测存储类型的枚举取值（读 version 文件，并在独立目录里试探旧版本的原始值 3），保证同一份代码能在旧版本上编译和正确标注。

**Scripts/bench-compare.sh [base-ref] [rounds]**

- base-ref 默认 HEAD（即比较未提交的改动），rounds 默认 3。base-ref 必须包含 Package.swift（2.1.0 及以后），否则退出码 2。
- 工作目录在 `$TMPDIR/hjcache-bench.XXXXXX/work.noindex`：Spotlight 不索引名为 *.noindex 的目录，之前索引两份源码和构建产物曾在运行期间把机器负载拉高。脚本退出时删除整个目录，`HJ_BENCH_KEEP=1` 时保留；构建失败时自动保留日志。
- before 一侧用 `git archive base-ref` 解出，after 一侧用 rsync 复制工作区（排除 .git、Example/Pods、.build、xcuserdata）。两侧都换成工作区的 Example-Swift，只有库代码 HJCache/ 不同。两侧各用自己的 derivedDataPath，共享一个 SwiftPM 克隆目录。
- before 与 after 逐轮交替运行，抓取 `BENCH|` 行；最后用 Python 计算每项在所有轮次上的中位数，输出 Markdown 表格和 before/after 比值，大于 1 表示工作区更快或更省内存。
- 环境变量：`HJ_BENCH_DEVICE`（模拟器名，默认 iPhone 17 Pro，与测试用真机同型号）；`HJ_BENCH_DEST`（完整的 xcodebuild destination，例如 `id=<已连接 iPhone 的 UDID>`，在真机上跑）；`HJ_BENCH_TEAM`（真机签名用的开发团队，自动签名）；`HJ_BENCH_ONLY`（以 test 开头的名字映射到 HJBenchmarkTests 下的用例，其他写法是 `类名` 或 `类名/用例名`）；`HJ_BENCH_KEEP`。
- 每轮运行前记录主机负载（1 分钟平均），结果表后打印；xcodebuild 失败（包解析、设备连接等）自动重试一次。
- 解码基准：B12 用噪声 JPEG（最坏情况，不可压缩），B31 用程序生成的类照片图像（平滑形状加颗粒，压缩率接近真实照片），不使用第三方图片。B23 报内存缓存自己记账的字节数（totalCost）和保留比例：进程 footprint 不计这些 CGImage 的内存（真机和模拟器都只有 5–8MB），已不再使用。
- 模拟器上的数字不等于真机，只看比值。单轮波动约 ±20%，建议至少 3 轮，小于这个幅度的差异按噪声处理。运行期间机器负载会明显影响时间类结果，内存和计数类结果更稳定。本项目要求每项性能改动都用它给出前后对比。

**docs/benchmarks** 保存版本对比 2.1.0-vs-3.0.0.md。

### 发布

版本 3.1.0，支持 iOS 15+。通过 CocoaPods（HJCache.podspec，默认 subspec 为 Core）和 SwiftPM（Package.swift，product 为 HJCache、HJCacheDefault、HJCacheSDBridge）发布。
