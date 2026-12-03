# HJCache

iOS 高性能缓存库：内存缓存、磁盘缓存，以及图片、视频缓存和 SDWebImage 桥接。

## 集成

### CocoaPods

```ruby
pod 'HJCache'              # Core
pod 'HJCache/Default'      # HJImageCache / HJVideoCache（无第三方依赖）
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
    .package(url: "https://github.com/ObjectiveC-Lib/HJCache.git", from: "2.1.0")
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
| `HJCacheDefault` | Core + HJImageCache、HJVideoCache | `HJCache/Default` |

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

## 测试

单元测试在 `Example-Swift/HJCacheDemoTests`，用 `HJCacheDemo` scheme 运行（Xcode 里 ⌘U）：

```bash
cd Example-Swift
xcodebuild test -project HJCacheDemo.xcodeproj -scheme HJCacheDemo \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -only-testing:HJCacheDemoTests
```

## 性能基准测试

基准测试是单独的 target `HJCacheDemoBenchmarks`（`Example-Swift/HJCacheDemoBenchmarks`），只在 `HJCacheBenchmarks` scheme 里，⌘U 跑单元测试时不会执行。这个 scheme 的测试用 Release 编译，并关闭了代码覆盖率。每项结果输出一行 `BENCH|名称|数值|单位`，数值是多次重复的中位数。

只跑当前代码：

```bash
cd Example-Swift
xcodebuild test -project HJCacheDemo.xcodeproj -scheme HJCacheBenchmarks \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' | grep '^BENCH|'
```

优化前后对比（性能优化都要附上这份对比数据）：

```bash
Scripts/bench-compare.sh [基准 git ref，默认 HEAD] [轮数，默认 3]
# 例：在分支上提交了优化，和 master 对比
Scripts/bench-compare.sh master 3
```

脚本把基准 ref 的库代码和当前工作区的库代码分别拷到临时目录，用同一份基准测试代码交替跑多轮，最后打印 Markdown 表格（中位数和 before/after 倍数，大于 1 表示当前代码更快或更省内存）。可选环境变量：

- `HJ_BENCH_DEVICE`：模拟器名，默认 `iPhone 18 Pro`
- `HJ_BENCH_ONLY`：只跑部分用例，例如 `HJ_BENCH_ONLY="testB05_ReadLatencyDuring64MBWrite testB09_Remove1000WhileReading"`
- `HJ_BENCH_KEEP=1`：保留临时目录和日志

注意：

- 基准 ref 必须包含 `Package.swift`（2.1.0 及以后）。2.0.2 及更早的版本无法用这个工程构建。
- 模拟器的数据不等于真机，请看倍数而不是绝对值。同一份代码两边对比，单轮的波动大约在 ±20% 以内，所以建议至少跑 3 轮，小于这个幅度的差异按噪声处理。
- 新增的基准测试只能使用新旧版本都有的 API（新 API 用 `respondsToSelector:` 判断），否则旧版本那一侧会编译失败。
