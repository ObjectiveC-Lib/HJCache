//
//  SDWebImageWork.swift
//  HJCacheDemo
//
//  SDWebImage in the app and in the extension, with one cache for both: an HJCommonCache in the App Group container, opened
//  with `multiProcess` and given to an SDWebImageManager in each process. What one of them has loaded, the other one has.
//
//  Not with SDImageCache and `diskCacheClass = HJDiskCache.self`: SDWebImage then opens the directory itself, without
//  `multiProcess`, so only one process may use it.
//

import CoreGraphics
import Foundation
import SDWebImage
import UIKit
@preconcurrency import HJCache
#if canImport(HJCacheSDBridge) // one module with CocoaPods
@preconcurrency import HJCacheSDBridge
#endif

@available(iOS 26, *)
nonisolated struct SDWebImageWork: @unchecked Sendable {
    static let steps = 400, count = 40
    private static let key = "counter"

    /// For SDWebImage only: the bridge stores image data as it is, HJCommonCache's own objectForKey: expects archived objects.
    private let cache: HJCommonCache
    private let manager: SDWebImageManager
    private let directory: String
    private var progress: URL { URL(filePath: directory + "/progress") }

    /// The same cache for every request, with what it has in memory.
    static func shared(_ directory: String) -> SDWebImageWork? {
        lock.withLock {
            if open[directory] == nil { open[directory] = SDWebImageWork(directory) }
            return open[directory]
        }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var open: [String: SDWebImageWork] = [:]

    private init?(_ directory: String) {
        guard let cache = HJCommonCache(path: directory + "/SDWebImage", threshold: 20 * 1024, multiProcess: true) else { return nil }
        self.cache = cache
        self.directory = directory
        manager = SDWebImageManager(cache: cache, loader: SDWebImageDownloader.shared)
    }

    /// Every fourth is large enough for a file of its own. Random, so that its data is large.
    private static func image(_ step: Int) -> UIImage {
        let width = step + 8, height = height(step)
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for i in pixels.indices where i % 4 != 3 { pixels[i] = UInt8.random(in: 0...255) }
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        return UIImage(cgImage: context!.makeImage()!)
    }

    private static func height(_ step: Int) -> Int { step % 4 == 0 ? 256 : 8 }

    /// 0: nothing there; -1: not what was written.
    private static func step(_ image: UIImage?) -> Int {
        guard let image else { return 0 }
        guard let pixels = image.cgImage, pixels.width > 8, pixels.height == height(pixels.width - 8) else { return -1 }
        return pixels.width - 8
    }

    /// The address of an image, the same in both processes: a file in place of the network.
    private func url(_ index: Int) -> URL { URL(filePath: directory + "/image-\(index).png") }

    /// SDWebImage calls back on the main queue: never called from there.
    private func wait(_ start: (@escaping @Sendable () -> Void) -> Void) {
        let done = DispatchSemaphore(value: 0)
        start { done.signal() }
        done.wait()
    }

    /// Loads images from their address, as an app does. In the process that comes second the address leads to nothing any
    /// more, and all of them must come from the cache.
    func load(_ name: String, first: Bool) -> String {
        nonisolated(unsafe) var loaded = 0, cached = 0, wrong = 0
        for index in 1...Self.count {
            autoreleasepool {
                let url = url(index)
                if first { try? Self.image(index).pngData()?.write(to: url) }
                wait { done in
                    // waitStoreCache: complete once the image is in the cache, for the other process
                    _ = manager.loadImage(with: url, options: [.waitStoreCache], progress: nil) { image, _, _, type, _, _ in
                        if type == .none { loaded += image == nil ? 0 : 1 } else { cached += 1 }
                        if Self.step(image) != index { wrong += 1 }
                        done()
                    }
                }
                if first { try? FileManager.default.removeItem(at: url) }
            }
        }
        return "\(name): loaded \(loaded) images from their address, \(cached) from the cache, \(wrong) wrong"
    }

    func countUp(_ name: String) -> String {
        var failed = 0
        for step in 1...Self.steps {
            autoreleasepool {
                let image = Self.image(step)
                wait { cache.store(image, imageData: nil, forKey: Self.key, cacheType: .all, completion: $0) }
                if !cache.diskCache.containsObject(forKey: Self.key) { failed += 1 }
                try? Data("\(step)".utf8).write(to: progress, options: .atomic)
            }
        }
        return "\(name): counted to \(Self.steps), \(failed) failed"
    }

    private func current(_ key: String) -> (UIImage?, SDImageCacheType) {
        nonisolated(unsafe) var found: (UIImage?, SDImageCacheType) = (nil, .none)
        // on this thread, before it returns
        _ = cache.queryImage(forKey: key, options: .queryDiskDataSync, context: nil, cacheType: .all) { image, _, type in found = (image, type) }
        return found
    }

    /// Asks for the image until the last version is there.
    func follow(_ name: String) -> String {
        var last = 0, old = 0, wrong = 0, queries = 0, fromMemory = 0
        let end = Date().addingTimeInterval(60)
        while last < Self.steps, Date() < end {
            autoreleasepool {
                let least = (try? Data(contentsOf: progress)).flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
                for _ in 0..<5 {
                    let (image, type) = current(Self.key)
                    let step = Self.step(image)
                    queries += 1
                    if type == .memory { fromMemory += 1 }
                    if step < 0 { wrong += 1 } else if step < max(least, last) { old += 1 }
                    last = max(last, step)
                }
            }
        }
        return "\(name): \(queries) queries, \(old) old, \(wrong) wrong, \(fromMemory) from memory, last \(last) of \(Self.steps)"
    }

    func removeAll(_ name: String) -> String {
        wait { cache.clear(with: .all, completion: $0) }
        return "\(name): removed all"
    }

    /// After the other process removed all.
    func left(_ name: String) -> String {
        let keys = [Self.key] + (1...Self.count).compactMap { manager.cacheKey(for: url($0)) }
        return "\(name): still finds \(keys.filter { current($0).0 != nil }.count) of \(keys.count) after the removal"
    }
}
