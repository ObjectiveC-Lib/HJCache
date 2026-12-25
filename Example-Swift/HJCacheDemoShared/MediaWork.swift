//
//  MediaWork.swift
//  HJCacheDemo
//
//  The image, video and resource caches, used by the app and the extension at the same time: one process counts a key of
//  each up, the other reads them all the while. Which version it finds shows in the width of an image, or in the data.
//

import CoreGraphics
import Foundation
import UIKit
@preconcurrency import HJCache
#if canImport(HJCacheDefault) // one module with CocoaPods
@preconcurrency import HJCacheDefault
#endif

@available(iOS 26, *)
nonisolated struct MediaWork {
    static let steps = 400
    private static let key = "counter"

    private let images: HJImageCache
    private let videos: HJVideoCache
    private let resources: HJResourceCache
    private let progress: URL

    /// The same caches for every request, with what they have in memory.
    static func shared(_ directory: String) -> MediaWork? {
        lock.withLock {
            if open[directory] == nil { open[directory] = MediaWork(directory) }
            return open[directory]
        }
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var open: [String: MediaWork] = [:]

    private init?(_ directory: String) {
        guard let images = HJImageCache(path: directory + "/Image", multiProcess: true),
              let videos = HJVideoCache(path: directory + "/Video", multiProcess: true),
              let resources = HJResourceCache(path: directory + "/Resource", multiProcess: true) else { return nil }
        (self.images, self.videos, self.resources) = (images, videos, resources)
        progress = URL(filePath: directory + "/progress")
    }

    /// Every fourth is large enough for a file of its own.
    private static func image(_ step: Int) -> UIImage {
        let width = step + 8, height = step % 4 == 0 ? 256 : 8
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for i in pixels.indices where i % 4 != 3 { pixels[i] = UInt8.random(in: 0...255) }
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        return UIImage(cgImage: context!.makeImage()!)
    }

    private static func data(_ step: Int) -> Data {
        var data = Data("\(step) ".utf8)
        data.append(Data(repeating: UInt8(step % 251), count: step % 4 == 0 ? 30_000 : 300))
        return data
    }

    private static func step(_ image: UIImage?) -> Int { image?.cgImage.map { $0.width - 8 } ?? 0 }

    /// 0: nothing there; -1: not what was written.
    private static func step(_ data: Data?) -> Int {
        guard let data else { return 0 }
        guard let step = Int(String(decoding: data.prefix { $0 != 32 }, as: UTF8.self)), data == self.data(step) else { return -1 }
        return step
    }

    private func wait(_ write: (@escaping @Sendable (Bool) -> Void) -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var stored = false
        write { stored = $0; done.signal() }
        done.wait()
        return stored
    }

    func countUp(_ name: String) -> String {
        var failed = 0
        for step in 1...Self.steps {
            autoreleasepool {
                let image = Self.image(step), data = Self.data(step), key = Self.key
                let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mp4")
                try? data.write(to: file)
                let stored = [
                    wait { done in images.setImage(image, imageData: nil, forKey: key, with: .all) { done($0) } },
                    wait { done in videos.setVideoWithPath(file.path, videoData: nil, forKey: key, with: .all) { done($0) } },
                    wait { done in resources.setImage(image, forKey: key) { done($1) } },
                    wait { done in resources.setData(data, forKey: key, type: .other, mimeType: nil, extendedData: nil) { done($1) } },
                ]
                try? FileManager.default.removeItem(at: file)
                failed += stored.filter { !$0 }.count
                try? Data("\(step)".utf8).write(to: progress, options: .atomic)
            }
        }
        return "\(name): counted images, videos and resources to \(Self.steps), \(failed) failed"
    }

    /// Reads all of them until the last version of each is there.
    func follow(_ name: String) -> String {
        let readers: [(String, () -> Int)] = [
            ("image", { Self.step(images.getImageForKey(Self.key)) }),
            ("video", { Self.step(videos.getVideoForKey(Self.key)) }),
            ("resource image", { Self.step(resources.image(forKey: Self.key)) }),
            ("resource data", { Self.step(resources.data(forKey: Self.key, type: .other)) }),
        ]
        var last = [Int](repeating: 0, count: readers.count), old = last, wrong = last
        var rounds = 0, fromMemory = 0
        let end = Date().addingTimeInterval(60)
        while last.contains(where: { $0 < Self.steps }), Date() < end {
            autoreleasepool {
                let least = (try? Data(contentsOf: progress)).flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
                for _ in 0..<5 {
                    rounds += 1
                    if images.memoryCache.containsObject(forKey: Self.key) { fromMemory += 1 }
                    for (index, reader) in readers.enumerated() {
                        let step = reader.1()
                        if step < 0 { wrong[index] += 1 } else if step < max(least, last[index]) { old[index] += 1 }
                        last[index] = max(last[index], step)
                    }
                }
            }
        }
        let parts = readers.enumerated().map { "\($1.0) \(old[$0]) old, \(wrong[$0]) wrong, last \(last[$0])" }
        return "\(name): \(rounds) reads of each, \(fromMemory) images from memory; " + parts.joined(separator: "; ")
    }

    func removeAll(_ name: String) -> String {
        images.removeAllImages()
        videos.removeVideo(forKey: Self.key)
        resources.removeAllResources(ofType: nil)
        return "\(name): removed all"
    }

    /// After the other process removed all.
    func left(_ name: String) -> String {
        let found = [images.getImageForKey(Self.key) != nil, videos.containsVideo(forKey: Self.key),
                     resources.image(forKey: Self.key) != nil, resources.data(forKey: Self.key, type: .other) != nil]
        return "\(name): still finds \(found.filter { $0 }.count) of 4 after the removal"
    }
}
