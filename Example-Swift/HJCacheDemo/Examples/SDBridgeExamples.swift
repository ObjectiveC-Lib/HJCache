//
//  SDBridgeExamples.swift
//  HJCacheDemo
//
//  HJCacheSDBridge: HJCache as the cache of SDWebImage.
//

import SwiftUI
import SDWebImage
import HJCache
import HJCacheSDBridge

// MARK: - HJCommonCache as SDImageCache

struct SDBridgeExample: View {
    @State private var log = ExampleLog()
    /// Used for SDWebImage only: the bridge stores image data as is, HJCommonCache's own objectForKey: expects archived objects.
    @State private var hjCache = HJCommonCache(path: examplePath("SDWebImage"))!
    /// A manager that loads with SDWebImage's downloader and caches with HJCommonCache.
    /// For every load in the app instead: set `SDWebImageManager.defaultImageCache = hjCache` before the first use of
    /// `SDWebImageManager.shared` (for example in the App's init); for one request: context `[.imageCache: hjCache]`.
    @State private var manager: SDWebImageManager?
    /// SDWebImage's own SDImageCache, with HJMemoryCache and HJDiskCache in place of its memory and disk caches.
    @State private var sdCache: SDImageCache = {
        let config = SDImageCacheConfig()
        config.memoryCacheClass = HJMemoryCache.self
        config.diskCacheClass = HJDiskCache.self
        config.maxMemoryCount = 50
        config.maxDiskSize = 50 * 1024 * 1024
        return SDImageCache(namespace: "demo", diskCacheDirectory: examplePath("SDImageCache"), config: config)
    }()

    var body: some View {
        ExamplePage(
            title: "HJCacheSDBridge",
            summary: "让 SDWebImage 用 HJCache 做缓存。两种接法：① HJCommonCache 直接当 SDImageCache（给 SDWebImageManager）；② SDWebImage 自己的 SDImageCache，把内存、磁盘两层换成 HJMemoryCache、HJDiskCache。这里用本地 file:// URL 代替网络图片，不需要联网。",
            actions: [
                ExampleAction(title: "① 用 HJCommonCache 加载图片（三次）") {
                    let manager = manager ?? SDWebImageManager(cache: hjCache, loader: SDWebImageDownloader.shared)
                    self.manager = manager
                    guard let url = sampleImageURL() else { log.add("生成示例图片失败"); return }
                    let hjCache = hjCache
                    let log = log
                    // the first load comes from the loader and is stored in hjCache; the second from memory;
                    // the third, after the memory layer is cleared, from disk
                    load(url, with: manager, label: "第 1 次") {
                        load(url, with: manager, label: "第 2 次") {
                            hjCache.memoryCache.removeAllObjects()
                            log.add("（清掉 HJCommonCache 的内存层）")
                            load(url, with: manager, label: "第 3 次", then: nil)
                        }
                    }
                },
                ExampleAction(title: "① 直接查 HJCommonCache") {
                    guard let url = sampleImageURL(create: false) else { log.add("还没加载过，先点上一项"); return }
                    let key = SDWebImageManager.shared.cacheKey(for: url) ?? url.absoluteString
                    let log = log
                    hjCache.queryImage(forKey: key, options: [], context: nil, cacheType: .disk) { @Sendable image, data, cacheType in
                        log.post("只查磁盘：\(image != nil ? "命中" : "未命中")，数据 \(formatBytes(data?.count ?? 0))，来源 \(cacheTypeName(cacheType))")
                    }
                    log.add("磁盘上共 \(hjCache.diskCache.totalCount() as Int) 张，\(formatBytes(hjCache.diskCache.totalCost()))")
                },
                ExampleAction(title: "② SDImageCache + HJMemoryCache/HJDiskCache") {
                    log.add("memoryCache：\(type(of: sdCache.memoryCache))，diskCache：\(type(of: sdCache.diskCache))")
                    let image = makeSampleImage(size: CGSize(width: 300, height: 200), text: "SDImageCache")
                    let log = log
                    let sdCache = sdCache
                    sdCache.store(image, forKey: "banner") {
                        MainActor.assumeIsolated { // SDImageCache calls its completion blocks on the main queue
                            log.add("store 完成，内存命中：\(sdCache.imageFromMemoryCache(forKey: "banner") != nil)")
                            sdCache.clearMemory()
                            let fromDisk = sdCache.imageFromDiskCache(forKey: "banner")
                            log.image = fromDisk
                            log.add("清内存后从磁盘读：\(fromDisk != nil ? "命中" : "未命中")，磁盘共 \(formatBytes(sdCache.totalDiskSize()))")
                            if let path = sdCache.cachePath(forKey: "banner") {
                                log.add("磁盘文件：\((path as NSString).lastPathComponent)")
                            }
                        }
                    }
                },
                ExampleAction(title: "清空两种缓存") {
                    hjCache.removeAllObjects()
                    sdCache.clearMemory()
                    let message = "已清空：HJCommonCache 共 \(hjCache.diskCache.totalCount() as Int) 张"
                    let log = log
                    let sdCache = sdCache
                    sdCache.clearDisk {
                        MainActor.assumeIsolated {
                            log.add("\(message)，SDImageCache 磁盘 \(formatBytes(sdCache.totalDiskSize()))")
                        }
                    }
                    log.image = nil
                },
            ],
            log: log)
    }

    private func load(_ url: URL, with manager: SDWebImageManager, label: String, then next: (() -> Void)?) {
        let log = log
        manager.loadImage(with: url, options: [], progress: nil) { image, _, error, cacheType, finished, _ in
            guard finished else { return }
            if let error {
                log.add("\(label)：失败 \(error.localizedDescription)")
                return
            }
            log.image = image
            log.add("\(label)：来源 \(cacheTypeName(cacheType))")
            next?()
        }
    }
}

/// A PNG in the temporary directory, loaded through a file:// URL as if it were a remote image.
private func sampleImageURL(create: Bool = true) -> URL? {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("HJCacheDemo-sd-sample.png")
    if FileManager.default.fileExists(atPath: url.path) { return url }
    guard create, let data = makeSampleImage(size: CGSize(width: 300, height: 200), text: "SDWebImage").pngData(),
          (try? data.write(to: url)) != nil else { return nil }
    return url
}

nonisolated private func cacheTypeName(_ type: SDImageCacheType) -> String {
    switch type {
    case .none: return "下载（未命中缓存）"
    case .memory: return "内存"
    case .disk: return "磁盘"
    case .all: return "全部"
    @unknown default: return "\(type.rawValue)"
    }
}
