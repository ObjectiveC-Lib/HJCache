//
//  Work.swift
//  HJCacheDemo
//
//  What the app and the extension do with a cache in the App Group container, each in its own process.
//

import Foundation
@preconcurrency import HJCache

/// The cache both use at the same time. Every process must open it with `multiProcess`.
nonisolated func sharedCache(_ directory: String) -> HJDiskCache? {
    HJDiskCache(path: directory, storageType: .mixed, inlineThreshold: 20 * 1024, multiProcess: true)
}

/// The same directory with a memory cache in front, for `follow`.
nonisolated func sharedCommonCache(_ directory: String) -> HJCommonCache? {
    HJCommonCache(path: directory, threshold: 20 * 1024, multiProcess: true)
}

/// What the app asks the extension to do. The answer is one line for the log.
@objc nonisolated protocol WorkService {
    func run(_ work: String, directory: String, reply: @escaping @Sendable (String) -> Void)
}

@available(iOS 26, *)
nonisolated enum Work: String {
    /// Writes `count` keys of its own, and keys that the other process writes too, and reads each back.
    case write
    /// Clears the cache again and again.
    case clear
    /// Writes until the process ends.
    case endless

    /// Counts one key up. `follow` in the other process never finds a number lower than one that was stored before.
    case countUp
    /// Stores the time under a key now and then, for `observe`: how long until the other process hears of it?
    case tick
    /// Counts one key up, and ends the process at once.
    case countAndDie
    /// Counts one key up for about 8 seconds: the last changes are made while the app is suspended.
    case countSlowly
    /// Counts one key up until it is killed, at a random moment: at times after a change is stored and before it is counted.
    case countAndBeKilled
    /// Counts one key up once, and is killed during or right after that change.
    case countOnceAndBeKilled
    /// See MediaWork.
    case mediaCount, mediaFollow, mediaRemove, mediaLeft
    /// See SDWebImageWork.
    case webLoad, webLoadAgain, webCount, webFollow, webRemove, webLeft

    static let count = 1500
    static let steps = 3000
    static let sharedCount = 100

    /// The value of a key, the same in both processes. Every fourth is large enough for a file of its own.
    static func value(_ key: String, _ index: Int) -> NSData {
        let seed = key.utf8.reduce(UInt32(5381)) { $0 &* 33 &+ UInt32($1) }
        return Data((0..<(index % 4 == 0 ? 30_000 : 300)).map { UInt8(truncatingIfNeeded: seed &+ UInt32($0 * 7)) }) as NSData
    }

    func run(as name: String, directory: String) -> String {
        switch self {
        case .countUp: return Work.countUp(directory, name)
        case .tick: return Work.tick(directory, name)
        case .countSlowly: return Work.countSlowly(directory, name)
        case .countAndBeKilled:
            guard let cache = sharedCommonCache(directory) else { return "\(name): the cache cannot be created" }
            Thread.detachNewThread {
                usleep(.random(in: 5_000...30_000))
                kill(getpid(), SIGKILL)
            }
            var step = (cache.object(forKey: "counter") as? NSNumber)?.intValue ?? 0
            while true {
                autoreleasepool {
                    step += 1
                    _ = cache.storeObject(NSNumber(value: step), forKey: "counter")
                }
            }
        case .countOnceAndBeKilled:
            guard let cache = sharedCommonCache(directory) else { return "\(name): the cache cannot be created" }
            let step = (cache.object(forKey: "counter") as? NSNumber)?.intValue ?? 0
            // how long a change takes here after a pause: the process is killed around the end of one
            var times: [Double] = []
            for _ in 0..<5 {
                usleep(20_000)
                let start = Work.now()
                _ = cache.storeObject(NSNumber(value: start), forKey: "warm up")
                times.append(Work.now() - start)
            }
            let usual = times.sorted()[2]
            usleep(120_000) // the last notification is long ago
            let begin = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                begin.wait()
                let end = Work.now() + usual * .random(in: 0.5...1.3)
                while Work.now() < end {}
                kill(getpid(), SIGKILL)
            }
            begin.signal()
            _ = cache.storeObject(NSNumber(value: step + 1), forKey: "counter")
            sleep(1)
        case .countAndDie:
            _ = Work.countUp(directory, name)
            exit(0)
        case .mediaCount, .mediaFollow, .mediaRemove, .mediaLeft:
            guard let media = MediaWork.shared(directory) else { return "\(name): the caches cannot be created" }
            switch self {
            case .mediaCount: return media.countUp(name)
            case .mediaFollow: return media.follow(name)
            case .mediaRemove: return media.removeAll(name)
            default: return media.left(name)
            }
        case .webLoad, .webLoadAgain, .webCount, .webFollow, .webRemove, .webLeft:
            guard let web = SDWebImageWork.shared(directory) else { return "\(name): the cache cannot be created" }
            switch self {
            case .webLoad: return web.load(name, first: true)
            case .webLoadAgain: return web.load(name, first: false)
            case .webCount: return web.countUp(name)
            case .webFollow: return web.follow(name)
            case .webRemove: return web.removeAll(name)
            default: return web.left(name)
            }
        default: break
        }
        guard let cache = sharedCache(directory) else { return "\(name): the cache cannot be created" }
        switch self {
        case .write: return Work.write(cache, name)
        case .clear:
            for _ in 0..<60 {
                cache.removeAllObjects()
                usleep(20_000)
            }
            return "\(name): cleared 60 times"
        case .endless:
            Thread.detachNewThread {
                var index = 0
                while true {
                    autoreleasepool {
                        let key = "\(name)-endless-\(index)"
                        _ = cache.storeObject(Work.value(key, index), forKey: key)
                    }
                    index = (index + 1) % 1000
                }
            }
            return "\(name): writes until it ends"
        default: return ""
        }
    }

    /// The number last stored, for the other process: outside of the cache, written once the cache has stored it.
    static func progressFile(_ directory: String) -> URL { URL(filePath: directory + "-progress") }

    private static func countUp(_ directory: String, _ name: String) -> String {
        guard let cache = sharedCommonCache(directory) else { return "\(name): the cache cannot be created" }
        var failed = 0
        for step in 1...steps {
            autoreleasepool {
                guard cache.storeObject(NSNumber(value: step), forKey: "counter") else { failed += 1; return }
                try? Data("\(step)".utf8).write(to: progressFile(directory), options: .atomic)
            }
        }
        return "\(name): counted to \(steps), \(failed) failed"
    }

    /// The same in every process, in seconds.
    static func now() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

    static let slowSteps = 300

    /// Writes "<step> <time>" to the progress file.
    private static func countSlowly(_ directory: String, _ name: String) -> String {
        guard let cache = sharedCommonCache(directory) else { return "\(name): the cache cannot be created" }
        for step in 1...slowSteps {
            _ = cache.storeObject(NSNumber(value: step), forKey: "counter")
            try? Data("\(step) \(now())".utf8).write(to: progressFile(directory), options: .atomic)
            usleep(25_000)
        }
        return "\(name): counted to \(slowSteps)"
    }

    static let ticks = 40

    private static func tick(_ directory: String, _ name: String) -> String {
        guard let cache = sharedCommonCache(directory) else { return "\(name): the cache cannot be created" }
        var failed = 0
        for _ in 0..<ticks {
            if !cache.storeObject(NSNumber(value: now()), forKey: "tick") { failed += 1 }
            usleep(100_000)
        }
        return "\(name): stored the time \(ticks) times, \(failed) failed"
    }

    /// Reads the number, from memory when it can, until the last one is there.
    static func follow(_ directory: String) -> String {
        guard let cache = sharedCommonCache(directory) else { return "app: the cache cannot be created" }
        var reads = 0, old = 0, last = 0, fromMemory = 0
        let end = Date().addingTimeInterval(60)
        while last < steps, Date() < end {
            autoreleasepool {
                let least = (try? Data(contentsOf: progressFile(directory))).flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
                for _ in 0..<5 {
                    if cache.memoryCache.containsObject(forKey: "counter") { fromMemory += 1 }
                    let read = (cache.object(forKey: "counter") as? NSNumber)?.intValue ?? 0
                    reads += 1
                    if read < least || read < last { old += 1 }
                    last = max(last, read)
                }
            }
        }
        try? FileManager.default.removeItem(at: progressFile(directory))
        return "app: \(reads) reads, \(old) old, \(fromMemory) from memory, last \(last) of \(steps)"
    }

    private static func write(_ cache: HJDiskCache, _ name: String) -> String {
        var failed = 0, lost = 0, wrong = 0
        for index in 0..<count {
            autoreleasepool {
                let key = "\(name)-\(index)"
                let stored = cache.storeObject(value(key, index), forKey: key)
                if !stored { failed += 1 }
                if let read = cache.object(forKey: key) as? NSData {
                    if read != value(key, index) { wrong += 1 }
                } else if stored {
                    lost += 1
                }
                let shared = "shared-\(index % sharedCount)"
                _ = cache.storeObject(value(shared, index % sharedCount), forKey: shared)
                if let read = cache.object(forKey: shared) as? NSData, read != value(shared, index % sharedCount) { wrong += 1 }
            }
        }
        return "\(name): \(count) writes, \(failed) failed, \(lost) gone right after, \(wrong) wrong, totalCount \(cache.totalCount())"
    }
}
