# HJCache

iOS 高性能缓存库：内存缓存、磁盘缓存，以及图片、视频缓存和 SDWebImage 桥接。

架构说明（分层、存储格式、线程模型）见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

## 集成

最低支持 iOS 15。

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
    .package(url: "https://github.com/ObjectiveC-Lib/HJCache.git", from: "3.1.0")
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
- 图片的解码和编码使用系统的 ImageIO。支持解码 WebP；动图只取第一帧（与之前一致）。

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
HJResourceCache *cache = [[HJResourceCache alloc] init];  // Caches/HJCache/Resource
[cache setData:data forKey:url type:nil mimeType:response.MIMEType extendedData:nil completion:nil];
[cache setFileAtPath:downloadedPath forKey:url type:nil extendedData:nil completion:nil];
UIImage *image = [cache imageForKey:url];
NSURL *file = [cache fileURLForKey:url type:HJResourceTypeVideo];
```

- 同一个 key 在不同类型里可以各存一份（例如视频和它的封面图），读取时要带上类型；`typesForKey:` 返回 key 所在的类型。
- 桶在第一次用到时才打开数据库；只读操作不会创建空数据库。
- 写入按调用顺序在一个串行队列上执行；`removeResourceForKey:type:`、`moveKey:fromType:toType:` 会等之前的写入完成。`setImage:forKey:` 的编码不在这个队列上（在共享的编解码队列上并行），所以删除不用等排在前面的图片编码；同一个 key 之后的写入或删除仍然优先。
- `videoAssetStorage` 决定 `setAsset:` 怎么存视频：默认 `HJVideoAssetStorageMediumQuality`（中等质量重新编码成 MP4，和之前一样）；`HJVideoAssetStorageOriginal` 直接复制原文件（APFS 克隆，快、无损、文件更大）；`HJVideoAssetStoragePassthrough` 不重新编码导出（MP4 装不下时用 MOV）。文件扩展名跟实际容器一致。
- 自定义类型（例如 PDF）用 `registerType:configuration:` 注册，必须在提交第一次读写之前完成。
## HJImageCache / HJVideoCache

- 解码和编码在一个共享队列上进行，同时运行的数量等于活跃核心数（HJImageCache 和 HJResourceCache 共用）。一屏大图同时请求时，内存峰值不会随请求数增长。
- 同一个 key 的异步读取如果在另一个读取进行中发起，会共用那次读取的结果（只读一次盘、解码一次）。读取发起前有写入时不会共用。
- 内存缓存默认上限：`min(物理内存 / 8, 256MB)`（按位图字节数计），和 HJResourceCache 一样。以前没有上限，只靠 12 小时、内存警告和进入后台清理。需要其他上限时设置 `memoryCache.costLimit`。
- `setImage:imageData:...` 传入的 `imageData` 如果是这张图本身的数据（ImageIO 能解码，像素尺寸一致），直接存这份数据，不再重新编码，也不再额外存一份副本（GIF、HEIC 原样保留）。其他数据仍按以前的方式存。**降级注意**：用 2026-12 之前的版本读取这样写入的条目，图片能正常读出，但 `getImageDataForKey:` 返回 nil。
- `detectsOpaqueImages`（HJImageCache、HJResourceCache，默认 NO）：位图带 alpha 通道、但像素全部不透明的图（UIGraphicsImageRenderer 默认就会生成这种图）存成 JPEG，而不是 PNG。判断是精确的（逐像素检查 alpha），代价是每次写入多扫描一遍 alpha。
- `+getImageForVideo:maximumSize:`、`+generateImageFromVideo:maximumSize:completed:`：解码时直接缩小视频帧（4K 视频的一帧完整位图约 33MB）。原来的两个方法用法不变。`generateImageFromVideo:` 不承诺完成时间，取决于视频和设备当时的负载。
- HJVideoCache 的 `assetStorage` 和上面的 `videoAssetStorage` 一样，默认不变；扩展名始终是 `.mp4`。
- `getFileNameForKey:` 给出的是首选文件名。覆盖写会先写入新文件，索引提交后才删除旧文件，所以实际文件名可能不同，覆盖后旧路径失效。需要文件位置时每次用 `getPathForKey:`（HJResourceCache 用 `fileURLForKey:type:`）重新取，不要自己拼接或长期保存路径。

## 按键保存扩展数据

如果不同键可能解出同一个对象（例如 `@42`），可用 `HJDiskCache` 的显式接口一次读写值和扩展数据。它们不读写对象上的关联数据。

```objc
NSData *metadata = [@"answer" dataUsingEncoding:NSUTF8StringEncoding];
if ([diskCache storeObject:@42 forKey:@"a" extendedData:metadata]) {
    NSData *loadedMetadata = nil;
    NSNumber *value = (NSNumber *)[diskCache objectForKey:@"a" extendedData:&loadedMetadata];
    NSLog(@"%@ %@", value, loadedMetadata);
}
```

旧接口 `getExtendedDataFromObject:` 读取对象当前的关联数据。普通 `objectForKey:` 读盘成功时会设置或清除这个关联。同一对象只能保留最后一次设置的结果。

`HJCommonCache` 有同名的一组接口：`objectForKey:extendedData:` 和 `storeObject:forKey:extendedData:`。扩展数据随内存条目保存，命中内存时也返回这个键自己的数据。直接写进 `memoryCache` 的条目，以及 SDWebImage 桥接写入的条目，在内存中时没有扩展数据。

`HJDiskCache` 和 `HJCommonCache` 都在提交异步写入时复制对象关联的扩展数据。提交后可以替换关联数据，等待归档的对象本身仍应保持不变。

## 升级说明

3.1.0 相对 3.0.0 的行为变化：

- **SDBridge 要求 SDWebImage 5.4.0 或更高。** 以前写的是 5.1.0，但 5.1.0 到 5.3.x 缺少用到的接口，本来就编译不过。
- **目录里有别的文件时不再清空它。** 缓存目录必须专用。`data/` 里有文件，又没有任何 HJCache 的标记（索引、版本文件、目录标记）时，说明路径很可能传错了：不删除任何文件，也不使用这个目录（读未命中，写入和 `removeAllItems` 返回 NO，并打印日志）。以前会清空 `data/`。`tmp/`、`trash/` 里不是 HJCache 起的文件名也不再删除。
- **动图按所有帧计算内存成本。** `HJImageCache` 和 `HJResourceCache` 以前只算第一帧，会远远超出 `costLimit`。动图多的 App 会更早淘汰内存中的图片，需要时调大 `memoryCache.costLimit`。
- **数据文件的大小和写入时不同时，读取当作没有，并删除这一条。** 断电或文件被外部改动会造成这种情况，以前会返回残缺的数据。不要直接改写通过路径接口拿到的文件：先复制出来再改，改完重新存入。用 `fileAtPath:` 存入文件前，要先把文件写完整。
- **条目里有本进程没有的类时，读取返回 nil，但保留条目**，包括嵌套在数组、字典或其他对象里的类。以前会删除，扩展读一次就会删掉 App 存的数据。所以 `containsObjectForKey:` 为 YES 时，`objectForKey:` 也可能返回 nil。类改名后，用 `+[NSKeyedUnarchiver setClass:forClassName:]` 对应旧名字即可读出；不再需要的旧条目要自己删除，或等限额淘汰。
- **批量删除会跳过无效的 key**（空的，或不能转成 UTF-8）。其余的照常删除，`removeItemForKeys:` 返回 NO。以前含不能转成 UTF-8 的 key 时整批不删。数据库出错时，出错的那一批（最多 256 个）仍然都不删。
- **数据库文件删不掉时，`removeAllItems` 返回 NO，什么都不删。** 以前返回 YES，但旧条目还在。可以稍后重试，或改用逐条删除的 `removeAllItemsWithProgressBlock:endBlock:`。没有返回值的清空方法在这种情况下只清空内存，磁盘上的条目仍能读到。
- **移动文件入库（`moveFile:YES`）失败时，源文件会放回原处**，除非原处已有新文件，或进程中途结束。以前会丢失。
- **单个值可以超过 2GB。** 以前以 `NSData` 写入会失败。
- **附带隐私清单。** Core 和 Default 各带一份 `PrivacyInfo.xcprivacy`，声明读取剩余磁盘空间（E174.1）和文件元数据（C617.1）。SPM 和 CocoaPods 都会把它打进 App，不需要另外配置。
- **旧版留下的 NULL 键行会被清掉。** 3.0.0 把无法转成 UTF-8 的 key 存成 NULL 键，这些行读不到，却占用数量和大小上限，淘汰时还会挤掉正常条目。现在打开约 1 秒后自动删除；其他键无法解码的行，在淘汰或清空遇到时删除。
- **`autoTrimInterval` 设为 0、负数、NaN 或无穷大时关闭自动清理。** 以前会不停空转。新的间隔立即生效，不再等当前一轮（磁盘缓存最长 60 秒）结束。CPU 繁忙时，某一轮可能推迟。
- **持续密集写入时，SQLite 的 WAL 文件（`manifest.sqlite-wal`）有大小上限。** 以前会随写入量一直增长。平时由后台保持在 32MB 左右；后台来不及时，由主线程以外的写入在约 64MB 时清空：
  - 触发清空的那次写入会慢几十毫秒（模拟器约 60ms，真机没有测）。这期间其他线程的读写要等它结束，主线程也一样。
  - 主线程的写入不清空，留给下一次其他线程的写入。只在主线程写入、后台又来不及时，WAL 没有上限，所以大量写入应放在其他线程。
  - 以下情况仍可能超过 64MB：两次检查（128 次写入或 4MB）之间写入的部分、存进数据库的单个大值，以及一直有其他连接或进程在读或合并 WAL 时。这时写入不会失败，WAL 再增长 32MB 后重试。
- **`HJCommonCache` 异步删除或清空之后，同步读立即读不到被删的内容。** 以前在磁盘删除完成之前仍会读到旧值。磁盘删除失败时，条目会重新读到。
- **App Group 容器里的缓存，后台读写时会申请后台时间**，减少 App 挂起时被系统终止；关闭数据库时也会申请。App 自己目录里的缓存行为不变。
- **所有缓存新增多进程模式**（`multiProcess:YES`），App 和扩展可以同时读写同一个目录。默认关闭。
  - 写入要等其他进程的写入结束。轮到它之后，新来的读取会先等它，所以多个线程不停读取也挡不住写入。前面的读取很慢、加起来超过 1 秒时，写入会先让其他进程写，再重新等，不会丢失。
- **多进程模式下可以监听其他进程的修改**：`HJDiskCache` 的 `observeKeys:changeHandler:`。
- **`getVideoForKey:` 和 `getImageForVideo:` 标为可空。** 没有内容时本来就返回 nil，但 Swift 会拿到空 `Data`，或者崩溃。现在 Swift 中的返回类型是 `Data?` 和 `UIImage?`，调用处要改成可选值处理；ObjC 不受影响。
- **数据库打不开时一直重试**，每次使用时至多每 2 秒一次。以前在重置失败后，连续 8 次打不开就停用到重启。
- **`moveKey:fromType:toType:` 不会删掉移动期间写入的新值。** 复制之后源条目又被写过（通过 `diskCacheForType:`）时，保留新值并返回 NO，再调用一次即可完成移动。
- **访问时间写不进数据库时，按时间、数量、大小的淘汰会停止并返回 NO**，`flushManifest` 也返回 NO。这些访问时间会保留，下次再写。以前会照常淘汰，可能删掉刚读过的条目。显式删除和清空不受影响。
- **长度为 0 的扩展数据按空数据保存和读出**，不再变成 nil。旧版本写入的空数据已存为 NULL，仍读作 nil。
- **资源缓存从第一次提交读写起就不能再注册类型**，包括还没执行的异步请求，例如 `setAsset:`。
- **SDWebImage 只用数据存储（image 为 nil，类型为 All）时，写盘成功后移除提交时内存里的旧图片。** 期间放进内存的新图片会保留。
- **`sd_extendedObject` 在调用存储时归档。** 调用后修改或替换它不影响这次写入；归档在调用线程上执行，对象很大时会占用该线程。
- **`HJImageCache` 只写磁盘（`HJCachesTypeDisk`）成功后，移除提交时内存里的旧图片。** 以前默认读取仍会得到旧图。期间放进内存的新图片会保留，写入失败时内存不变。
- **Default 改为链接 `UniformTypeIdentifiers`**，不再链接 `MobileCoreServices`。类型识别的结果不变。SPM 和 CocoaPods 会自动处理。
- 键开头的 U+FEFF 和键中的 NUL 都会保留。图片、视频和资源缓存会为含 NUL 的键生成摘要文件名。
- 键里含文件系统拒绝的字符（例如 U+FFFE、未分配的码位）时，文件改用随机名存储，扩展名可用时保留。以前这种写入会失败。
- `HJCommonCache` 同步写入在归档前更新内存。归档回调中对同一键的删除、覆盖或清空会生效，旧写入不会重新填入已清空的缓存。

- **最低系统版本从 iOS 11 提高到 iOS 15。** 仍要支持 iOS 11 到 14 的 App 请停留在 3.0.0。
- **同一路径不能换缓存类型。** 目录会记住存的是归档对象（HJCommonCache）还是原样数据（HJImageCache、HJVideoCache、HJResourceCache、SDWebImage 磁盘缓存）。用另一种打开时，初始化返回 nil（以前只在前一个实例还存活时拒绝）。确实要换时，换一个路径，或先删除整个目录。旧目录没有标记，由升级后第一个打开它的缓存写入。
- **写入失败不再影响已有的内容。** HJImageCache 的图片无法编码时，保留已存的图片（以前会删除）；HJVideoCache 取不到相册视频时，保留已存的视频；HJResourceCache 落盘失败时，保留内存里的图片。
- **同一目录的不同写法得到同一个 HJDiskCache**（末尾斜杠、符号链接等），它们共享限额。同目录的 `HJCommonCache` 也复用已有实例，共享内存、配置和写入顺序。
- **同目录的 `HJImageCache` 复用已有实例。** 以前每次初始化得到独立的内存缓存，一处删除后另一处仍能从内存读到。现在同目录的调用者共享内存、限额等配置，一处改配置会影响其他调用者；需要独立配置时用不同的路径。
- **已打开的缓存不是所请求的类型时，初始化返回 nil。** 例如目录已用 `HJCommonCache` 打开，再用它的子类打开会返回 nil 并打印日志（以前返回基类对象）；`HJImageCache` 相同。先打开子类、再用基类打开，得到子类实例。子类的 init 可能从 `super` 拿到正在使用的实例，不要重置它的状态。
- **图片、视频、资源的异步写入会持有缓存。** 写入后立即释放缓存，数据仍会写完并回调；以前可能丢失并回调 NO。`setAsset:` 会持有到 Photos 返回结果并写完。
- 磁盘缓存的异步请求会持有缓存直到回调返回。带进度的清空会保留清空期间成功改写的条目，进度按已处理的原始条目计数。
- **`HJMemoryCache` 按 `releaseOnMainThread`、`releaseAsynchronously` 释放对象。** 以前偶尔会在调用线程上释放。缓存只决定自己那份引用在哪里释放：App 还持有对象，或上层缓存还在把它写入磁盘时，在最后一份引用放手的地方析构。
- `HJMemoryCache.totalCost` 最大显示 `NSUIntegerMax`，淘汰时使用完整总和。
- **使用中的目录被删除或替换后会自动恢复。** 下一次写入或删除时，缓存在原路径重新打开；原来的内容不在了，就从空的开始（以前写入会一直失败）。符号链接改指别处，不影响已经打开的缓存。
  - 重新打开的过程中目录又被删掉时，下一次使用会马上再试，连续最多 16 次，打开成功后重新计数。碰上的那一次写入可能返回失败。
  - 这些情况仍可能有最多约 2 秒存不进、读不到：连续 16 次都没成功；第一次创建缓存或调用 `removeAllItems` 的过程中目录被删；目录或数据库文件建不出来（没有权限、磁盘满）。
- **清空前会核对缓存类型。** 目录里是另一类缓存的数据，或数据库读不出来（例如设备锁屏）时，`removeAllItems` 返回 NO，`removeAllObjects` 不删任何内容（以前会清空）。磁盘满时仍可以清空。
- **`moveKey:fromType:toType:` 在源条目删除失败时返回 NO**（以前返回 YES）。这时两个类型下都有这个资源，再调用一次即可完成移动。
- **`HJResourceCache` 的两个类型不能共用一个目录。** 用符号链接让两个类型指向同一目录时（包括已打开后才改指链接），后注册的那个不使用（读未命中、写失败，已有数据不删）。以前在它们之间移动资源会把资源删掉。
- **`version` 文件缺失不再清空 3.0.0 及以后的缓存。** 数据库完好时照常打开，并补写这个文件。
- **清空和裁剪会如实报告失败。** 读取要删的 key 出错时，`removeItems…` 返回 NO；`removeAllItemsWithProgressBlock:endBlock:` 在出错或目录中途被替换时，以 error = YES 结束（以前可能只删了一部分却报告成功）。
- **数据库部分损坏时自动重建。** 使用中或打开时发现坏页，会保留还能读的条目，只丢坏掉的部分；一条都读不出来才清空。以前坏一页后裁剪会一直失败，缓存会超出上限。重建期间读写要等待，库越大越久（模拟器上 200MB 约 0.6 秒）。重建中途被杀不丢数据，下次打开时完成。
- **无法转成 UTF-8 的 key 会被拒绝。** 含半个代理对的 key，写入返回 NO，读取返回 nil；以前写入返回 YES，但存成了读不回来的 NULL 键。含 NUL 的 key 现在按完整内容区分。
- **降级不再清空缓存。** 旧版 App 读到新版本写的目录时不删除也不使用它（这期间没有磁盘缓存），`removeAllItems` 也不会清空它，再升级后数据还在。版本文件读不了时（例如首次解锁前），`removeAllItems` 同样返回 NO，不删除任何东西，以前会照样清空。版本文件损坏时按缺失处理，不再清空。

## 图片的点尺寸

内存里的图片就是存入的那一张。从磁盘读出的图片按屏幕的 scale 生成，如果存入的图片用了别的 scale，两者的 `size`（点）会不同：90×90 像素、scale 1 的图片，在 3x 屏幕上从磁盘读出是 30×30 点。请用自己确定的尺寸布局，或存入 scale 与屏幕相同的图片。`HJImageCache` 和 `HJResourceCache` 都是这样，3.1.0 没有改变这个行为。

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

**App 和扩展共用一个目录，要用多进程模式。** 默认一个目录只能由一个进程使用，否则会丢写入。所有缓存都可以打开多进程模式，两边就能同时读写 App Group 容器里的同一个目录，写入、删除、清空和总数对双方立即生效：

```objc
HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:path threshold:20 * 1024 multiProcess:YES];
// HJImageCache、HJVideoCache、HJResourceCache：initWithPath:multiProcess:
// HJDiskCache：initWithPath:storageType:inlineThreshold:multiProcess:
```

- 所有使用这个目录的进程都要用 3.1.0 或更高版本，并且都传 `YES`。有一方没有打开，仍会丢写入。
- 各进程传入的路径写法可以不同（例如 `/var/…` 和 `/private/var/…`、符号链接）。
- 写入会等对方正在进行的一次修改，主线程也会等。读取一般不等，其他线程的写入正在等对方时也一样。在主线程上释放缓存、App 进后台时也不等，收尾工作在后台线程完成。
- 数量、大小等限额由每个进程各自设置，两边应设成一样。
- 一方没有的类，那一方读取返回 nil，条目会保留，不影响另一方。
- 对方改过或删除的内容，本进程内存里的旧值不再返回，会重新读磁盘。界面上已经取出的对象不会自动更新，要更新就监听它的 key：

```objc
// 先监听，再读当前内容，这样不会漏掉中间的修改。observation 释放或 invalidate 后停止
self.observation = [cache.diskCache observeKeys:@[key] changeHandler:^(NSArray<NSString *> *changedKeys) {
    // 主线程；此时再读就是对方写入的新内容
}];
```

  只报告其他进程的写入和删除，连续的修改会合并成一次。极少数情况下会多回调一次（另一个 key 的哈希相同）。挂起的进程恢复运行后才会知道；App 回到前台时会再检查一遍。`HJResourceCache` 用 `diskCacheForType:` 返回的磁盘缓存监听。
- 本进程的异步写入还没落盘时，读到的是本进程的新值；它落盘后会覆盖对方在此之前的写入。
- 目录在本进程里已经用默认模式打开时，用 `YES` 再打开会返回 nil。
- 用 SDWebImage 时，把多进程模式的 `HJCommonCache` 直接作为 `SDWebImageManager` 的缓存，这个目录只给 SDWebImage 用。通过 `SDImageCache` 和 `diskCacheClass = HJDiskCache.class` 接入时，目录由 SDWebImage 按默认模式打开，**不能**和其他进程共用：

```objc
HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:path threshold:20 * 1024 multiProcess:YES]; // App 和扩展都这样写
SDWebImageManager *manager = [[SDWebImageManager alloc] initWithCache:cache loader:SDWebImageDownloader.sharedDownloader];
```

单个 App 或扩展独占的目录可以放在 App Group 容器里。App 挂起时如果还占着那里的文件锁，会被系统终止（`0xDEAD10CC`），所以缓存在后台读写这种目录时会向系统申请后台时间，用完放开；时间用完后，主线程以外的读写最多等 7 秒，避开挂起的时刻。这样很少再被终止，但不能完全保证，大量写入最好在进后台前做完。

## 持久性保证

| 场景 | 结果 |
| --- | --- |
| 手动杀 App、崩溃、被系统强杀（SIGKILL） | 已经写入完成（同步方法返回、异步回调执行）的数据不丢，数据库不损坏。中途的写入要么是旧值要么是新值；被打断的覆盖写按未命中处理，不会返回新值配旧的扩展数据。残留的孤儿文件、悬空行在下次打开后约 1 秒自动清理 |
| 断电、系统崩溃 | 默认：数据库不损坏，但最近的写入可能丢失。`durability = HJKVStorageDurabilityOrdered` 保证文件不会以空内容出现；`HJKVStorageDurabilityFull` 保证写入完成后断电也不丢（文件写入明显变慢） |
| 首次解锁前、锁屏时受数据保护的文件、磁盘满、权限错误 | 不删除任何数据。存储暂时不可用（读未命中、写失败），每次使用时至多每 2 秒重试打开，条件恢复后原有数据照常可用 |
| 数据库部分损坏（坏页） | 自动重建，保留还能读的条目 |
| 数据库损坏且读不出任何条目、2.x / 1.0.x 留下的目录 | 整个目录清空后重新开始 |
| 更新版本的 HJCache 留下的目录（降级） | 不删除，也不使用 |
| `data/` 里是别的程序的文件（路径传错） | 不删除，也不使用 |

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

两个示例 `Example-Swift`（SwiftPM）和 `Example`（CocoaPods）都带自定义扩展、小组件和操作扩展，用 `Scripts/test-on-device.sh` 在真机上测 App Group 容器里的缓存：几个进程用多进程模式同时读写、写入途中挂起、被强制结束。用法见 [docs/APP-GROUP.md](docs/APP-GROUP.md)。

推送到 master 和提交 PR 时，GitHub Actions（`.github/workflows/ci.yml`）会跑单元测试、Thread Sanitizer、Core 和 Default 的 `pod lib lint`，用最低版本的 SDWebImage 编译 SDBridge，并用 `Example` 编译包含 SDBridge 的全部 subspec。两个示例的扩展随 App 一起编译。SDBridge 不能单独 lint：SDWebImage 声明的最低版本是 iOS 9，Xcode 27 不接受。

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
