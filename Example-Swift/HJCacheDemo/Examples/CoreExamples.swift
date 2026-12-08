//
//  CoreExamples.swift
//  HJCacheDemo
//
//  HJMemoryCache, HJCommonCache (memory + disk), HJDiskCache and HJKVStorage.
//

import SwiftUI
import HJCache

// MARK: - HJMemoryCache

struct MemoryCacheExample: View {
    @State private var log = ExampleLog()
    @State private var cache: HJMemoryCache = {
        let cache = HJMemoryCache()
        cache.name = "demo.memory"
        cache.countLimit = 3            // keeps the 3 most recently used objects
        cache.costLimit = 1024 * 1024   // and at most 1MB of cost
        return cache
    }()

    var body: some View {
        ExamplePage(
            title: "HJMemoryCache",
            summary: "内存 LRU 缓存：线程安全，按数量、成本（cost）、存活时间淘汰，收到内存警告或进入后台时可自动清空。这里 countLimit = 3、costLimit = 1MB。",
            actions: [
                ExampleAction(title: "写入 k1…k4（超过 countLimit）") {
                    for i in 1...4 { cache.setObject("value \(i)", forKey: "k\(i)") }
                    log.add("写入 k1…k4，totalCount = \(cache.totalCount)")
                    for i in 1...4 {
                        log.add("  k\(i): \(cache.object(forKey: "k\(i)") ?? "nil（已被淘汰）")")
                    }
                },
                ExampleAction(title: "读 k2 后再写 k5（读过的不先淘汰）") {
                    _ = cache.object(forKey: "k2")
                    cache.setObject("value 5", forKey: "k5")
                    let alive = (1...5).filter { cache.containsObject(forKey: "k\($0)") }.map { "k\($0)" }
                    log.add("还在缓存里：\(alive.joined(separator: ", "))")
                },
                ExampleAction(title: "按成本写入 3 个 400KB 对象（超过 costLimit）") {
                    cache.removeAllObjects()
                    for i in 1...3 {
                        let data = Data(count: 400 * 1024)
                        cache.setObject(data, forKey: "big\(i)", withCost: UInt(data.count))
                    }
                    // the count limit is applied in the set itself; the cost limit by a trim queued right after it
                    log.add("刚写完 totalCost = \(formatBytes(cache.totalCost))（上限 1MB，超出的部分由随后的后台 trim 淘汰）")
                    let log = log
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [cache] in
                        let alive = (1...3).filter { cache.containsObject(forKey: "big\($0)") }.map { "big\($0)" }
                        log.add("trim 之后 totalCost = \(formatBytes(cache.totalCost))，还在：\(alive.joined(separator: ", "))")
                    }
                },
                ExampleAction(title: "trimToCount(1)") {
                    cache.trim(toCount: 1)
                    log.add("trimToCount(1) 后 totalCount = \(cache.totalCount)")
                },
                ExampleAction(title: "removeAllObjects") {
                    cache.removeAllObjects()
                    log.add("清空后 totalCount = \(cache.totalCount)")
                },
            ],
            log: log)
    }
}

// MARK: - HJCommonCache

struct CommonCacheExample: View {
    @State private var log = ExampleLog()
    @State private var cache = HJCommonCache(path: examplePath("Common"))!

    var body: some View {
        ExamplePage(
            title: "HJCommonCache",
            summary: "内存 + 磁盘两级缓存，值是任何遵守 NSCoding 的对象（NSKeyedArchiver 归档）。读先查内存，未命中再读磁盘并回填内存。storeObject 系列会告诉你磁盘写入是否成功。",
            actions: [
                ExampleAction(title: "storeObject：同步写一个字典") {
                    let profile: NSDictionary = ["name": "navy", "level": 7, "tags": ["swift", "objc"]]
                    let stored = cache.storeObject(profile, forKey: "profile")
                    log.add("storeObject → \(stored ? "已写入磁盘" : "写入失败")")
                },
                ExampleAction(title: "读取（内存命中）") {
                    let object = cache.object(forKey: "profile")
                    log.add("object(forKey:) → \(object.map { String(describing: $0) } ?? "nil")")
                },
                ExampleAction(title: "清掉内存层后再读（从磁盘读回）") {
                    cache.memoryCache.removeAllObjects()
                    log.add("内存里还有吗？\(cache.memoryCache.containsObject(forKey: "profile") ? "有" : "没有")")
                    let object = cache.object(forKey: "profile")
                    log.add("从磁盘读回：\(object.map { String(describing: $0) } ?? "nil")；已回填内存：\(cache.memoryCache.containsObject(forKey: "profile"))")
                },
                ExampleAction(title: "异步写入，回调里拿到结果") {
                    let log = log
                    let note = "写于 \(Date().formatted(date: .omitted, time: .standard))" as NSString
                    cache.storeObject(note, forKey: "note") { @Sendable stored in
                        log.post("异步 storeObject 回调：stored = \(stored)（回调在后台队列）")
                    }
                },
                ExampleAction(title: "异步读取") {
                    let log = log
                    cache.object(forKey: "note") { @Sendable key, object in
                        log.post("异步读取 \(key) → \(object.map { String(describing: $0) } ?? "nil")")
                    }
                },
                ExampleAction(title: "删除 profile，再 removeAll") {
                    cache.removeObject(forKey: "profile")
                    log.add("删除后 contains(profile) = \(cache.containsObject(forKey: "profile"))")
                    let log = log
                    cache.removeAllObjects { @Sendable in log.post("removeAllObjects 完成") }
                },
            ],
            log: log)
    }
}

// MARK: - HJDiskCache

struct DiskCacheExample: View {
    @State private var log = ExampleLog()
    @State private var cache: HJDiskCache = {
        // Values up to 20KB go into SQLite, larger ones into files (HJKVStorageTypeMixed).
        let cache = HJDiskCache(path: examplePath("Disk"))!
        cache.countLimit = 50            // trimmed after writes that go over the limit
        cache.costLimit = 20 * 1024 * 1024
        cache.ageLimit = 7 * 24 * 3600
        return cache
    }()

    var body: some View {
        ExamplePage(
            title: "HJDiskCache",
            summary: "磁盘缓存：SQLite 索引 + 数据文件，按数量、大小、存活时间和剩余磁盘空间淘汰。同一路径只会有一个实例。这里 countLimit = 50、costLimit = 20MB。",
            actions: [
                ExampleAction(title: "写 60 个小对象（超过 countLimit）") {
                    for i in 0..<60 { cache.setObject("item \(i)" as NSString, forKey: "item\(i)") }
                    log.add("写完 totalCount = \(cache.totalCount())")
                    let log = log
                    // the trim after writes runs shortly after (5ms): count again later
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [cache] in
                        log.add("超限 trim 之后 totalCount = \(cache.totalCount())")
                    }
                },
                ExampleAction(title: "大对象存成文件，查看占用") {
                    let blob = Data(repeating: 7, count: 300 * 1024) as NSData
                    let stored = cache.storeObject(blob, forKey: "blob")
                    log.add("300KB storeObject → \(stored)，totalCost = \(formatBytes(cache.totalCost()))")
                },
                ExampleAction(title: "扩展数据：和值存在同一行") {
                    let value = "主体内容" as NSString
                    HJDiskCache.setExtendedData("etag-12345".data(using: .utf8), to: value)
                    cache.setObject(value, forKey: "withExtra")
                    if let read = cache.object(forKey: "withExtra"),
                       let extra = HJDiskCache.getExtendedData(from: read) {
                        log.add("读回值：\(read)，扩展数据：\(String(decoding: extra, as: UTF8.self))")
                    }
                },
                ExampleAction(title: "持久性等级：Default / Ordered / Full 写入耗时") {
                    let value = Data(count: 100 * 1024) as NSData
                    for (level, name) in [(HJKVStorageDurability.default, "Default"), (.ordered, "Ordered"), (.full, "Full")] {
                        cache.durability = level
                        let start = CFAbsoluteTimeGetCurrent()
                        let stored = cache.storeObject(value, forKey: "durable")
                        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
                        log.add("\(name)：stored = \(stored)，耗时 \(String(format: "%.2f", ms)) ms")
                    }
                    cache.durability = .default
                },
                ExampleAction(title: "trimToCount(10)（异步）") {
                    let log = log
                    cache.trim(toCount: 10) { @Sendable [cache] in
                        log.post("trimToCount(10) 完成，totalCount = \(cache.totalCount())")
                    }
                },
                ExampleAction(title: "removeAllObjects") {
                    cache.removeAllObjects()
                    log.add("清空后 totalCount = \(cache.totalCount())")
                },
            ],
            log: log)
    }
}

// MARK: - HJKVStorage

struct KVStorageExample: View {
    @State private var log = ExampleLog()
    @State private var storage = HJKVStorage(path: examplePath("KV"), type: .mixed)!

    var body: some View {
        ExamplePage(
            title: "HJKVStorage",
            summary: "最底层的键值存储，直接存 NSData。Mixed 类型下：给了 filename 的值存成 data/ 下的文件，不给的存进 SQLite。HJDiskCache 就建立在它之上。",
            actions: [
                ExampleAction(title: "存一个内联值和一个文件") {
                    let small = "hello".data(using: .utf8)!
                    let large = Data(repeating: 1, count: 64 * 1024)
                    let a = storage.saveItem(withKey: "small", value: small)
                    let b = storage.saveItem(withKey: "large", value: large, filename: "large.bin", extendedData: nil)
                    log.add("small（SQLite）→ \(a)，large（文件）→ \(b)")
                    let filePath = storage.getItemFilePath(forKey: "large") ?? "nil"
                    log.add("large 的文件：<存储目录>/\(filePath.replacingOccurrences(of: storage.path + "/", with: ""))")
                    log.add("small 没有文件：\(storage.getItemFilePath(forKey: "small") == nil)")
                },
                ExampleAction(title: "只读元信息（不读值）") {
                    if let info = storage.getItemInfo(forKey: "large") {
                        log.add("large：size = \(formatBytes(info.size))，filename = \(info.filename ?? "-")，修改时间 = \(Date(timeIntervalSince1970: TimeInterval(info.modTime)).formatted(date: .omitted, time: .standard))")
                    } else {
                        log.add("large 不存在")
                    }
                },
                ExampleAction(title: "统计与按大小删除") {
                    log.add("共 \(storage.getItemsCount()) 条，\(formatBytes(storage.getItemsSize()))")
                    _ = storage.removeItemsLargerThanSize(1024)
                    log.add("删除大于 1KB 的之后：\(storage.getItemsCount()) 条")
                },
                ExampleAction(title: "removeAllItems") {
                    log.add("removeAllItems → \(storage.removeAllItems())，剩 \(storage.getItemsCount()) 条")
                },
            ],
            log: log)
    }
}
