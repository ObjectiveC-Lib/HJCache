//
//  MediaExamples.swift
//  HJCacheDemo
//
//  HJImageCache, HJVideoCache and HJResourceCache (the HJCacheDefault product).
//

import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import HJCache
import HJCacheDefault

// MARK: - HJImageCache

struct ImageCacheExample: View {
    @State private var log = ExampleLog()
    @State private var cache = HJImageCache(path: examplePath("Images"))!

    var body: some View {
        ExamplePage(
            title: "HJImageCache",
            summary: "图片缓存：内存里存解码好的 UIImage，磁盘上存编码数据（PNG/JPEG，或你传入的原始数据）。可以只写内存、只写磁盘或两者都写；maxPixelSize 让磁盘读取时边解码边缩小。",
            actions: [
                ExampleAction(title: "写入图片（内存 + 磁盘），等落盘结果") {
                    let image = makeSampleImage(size: CGSize(width: 1200, height: 800), text: "HJCache")
                    let log = log
                    cache.setImage(image, imageData: nil, forKey: "banner", with: .all) { @Sendable stored in
                        log.post("setImage 完成：stored = \(stored)")
                    }
                    log.add("内存里立即可读：\(cache.getImageForKey("banner", with: .memory) != nil)")
                },
                ExampleAction(title: "传入原始数据（原样落盘，不重新编码）") {
                    let image = makeSampleImage(size: CGSize(width: 600, height: 400), text: "JPEG")
                    let jpeg = image.jpegData(compressionQuality: 0.8)!
                    let log = log
                    cache.setImage(image, imageData: jpeg, forKey: "photo", with: .disk) { @Sendable [cache] stored in
                        let data = cache.getImageData(forKey: "photo")
                        log.post("stored = \(stored)；读回的数据与传入的相同：\(data == jpeg)（\(formatBytes(jpeg.count))）")
                    }
                },
                ExampleAction(title: "只从磁盘读（解码）") {
                    let image = cache.getImageForKey("banner", with: .disk)
                    log.image = image
                    log.add("磁盘读取：\(image != nil ? "命中" : "未命中")；文件：\(cache.getPathForKey("banner").map { ($0 as NSString).lastPathComponent } ?? "无（存在数据库里）")，\(formatBytes(cache.getFileSize(forKey: "banner")))")
                },
                ExampleAction(title: "maxPixelSize = 200：读出缩略图") {
                    cache.maxPixelSize = 200
                    let image = cache.getImageForKey("banner", with: .disk)
                    cache.maxPixelSize = 0
                    log.image = image
                    log.add("降采样读取：\(image.map { "\(Int($0.size.width * $0.scale))×\(Int($0.size.height * $0.scale))" } ?? "未命中")")
                },
                ExampleAction(title: "异步读取（回调在主线程）") {
                    let log = log
                    cache.getImageForKey("banner", with: .all) { @Sendable image, type in
                        log.post(image: image)
                        log.post("异步读取：\(image != nil ? "命中" : "未命中")")
                    }
                },
                ExampleAction(title: "删除 banner、清空全部") {
                    cache.removeImage(forKey: "banner")
                    log.add("删除后 contains = \(cache.containsImage(forKey: "banner"))")
                    cache.removeAllImages()
                    log.image = nil
                    log.add("removeAllImages 完成")
                },
            ],
            log: log)
    }
}

// MARK: - HJVideoCache

struct VideoCacheExample: View {
    @State private var log = ExampleLog()
    @State private var cache = HJVideoCache(path: examplePath("Videos"))!

    var body: some View {
        ExamplePage(
            title: "HJVideoCache",
            summary: "视频缓存：按文件入库（APFS 上是克隆，字节不经过内存），可以附带一段 videoData（例如时长、封面信息）。取路径直接给播放器用，不要把大视频读成 NSData。",
            actions: [
                ExampleAction(title: "生成一段 3 秒视频并入库") {
                    let log = log
                    nonisolated(unsafe) let cache = cache // HJVideoCache is thread-safe
                    log.add("正在生成视频…")
                    makeSampleVideo { @Sendable url in
                        guard let url else { log.post("生成视频失败"); return }
                        let info = "duration=3s".data(using: .utf8)
                        cache.setVideoWithPath(url.path, videoData: info, forKey: "clip", with: .disk) { @Sendable stored in
                            log.post("setVideo 完成：stored = \(stored)，大小 \(formatBytes(cache.getFileSize(forKey: "clip")))")
                            try? FileManager.default.removeItem(at: url) // the cache has its own copy
                        }
                    }
                },
                ExampleAction(title: "取路径、附带数据和第一帧") {
                    guard cache.containsVideo(forKey: "clip") else {
                        log.add("还没有 clip，先入库")
                        return
                    }
                    // Values up to 20KB are stored inline in the database and have no file path
                    guard let path = cache.getPathForKey("clip") else {
                        log.add("clip 小于 20KB，存在数据库里，没有文件路径；用 getVideoData/getVideoForKey 读")
                        return
                    }
                    log.add("文件：\((path as NSString).lastPathComponent)")
                    if let info = cache.getVideoData(forKey: "clip") {
                        log.add("videoData：\(String(decoding: info, as: UTF8.self))")
                    }
                    let frame = HJVideoCache.getImageForVideo(URL(fileURLWithPath: path), maximumSize: CGSize(width: 320, height: 320))
                    log.image = frame
                    log.add("第一帧：\(frame != nil ? "已生成" : "失败")")
                },
                ExampleAction(title: "删除 clip") {
                    cache.removeVideo(forKey: "clip")
                    log.image = nil
                    log.add("删除后 contains = \(cache.containsVideo(forKey: "clip"))")
                },
            ],
            log: log)
    }
}

/// Writes a 2 second, 160x160 H.264 movie to a temporary file.
nonisolated func makeSampleVideo(completion: @escaping @Sendable (URL?) -> Void) {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("HJCacheDemo-\(UUID().uuidString).mp4")
    guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { completion(nil); return }
    let size = 320
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size, AVVideoHeightKey: size,
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: size, kCVPixelBufferHeightKey as String: size,
    ])
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    let fps: Int32 = 10
    for frame in 0..<Int(fps) * 3 {
        while !input.isReadyForMoreMediaData { usleep(1000) }
        guard let pool = adaptor.pixelBufferPool else { break }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { break }
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<size {
            for x in 0..<size {
                let p = base + y * bytesPerRow + x * 4
                p[0] = UInt8((x + frame * 8) & 0xff)  // B
                p[1] = UInt8((x * y + frame * 31) & 0xff) // G: busy enough to stay above the 20KB inline threshold
                p[2] = UInt8(frame * 12 & 0xff)        // R
                p[3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps))
    }
    input.markAsFinished()
    nonisolated(unsafe) let writer2 = writer
    writer.finishWriting {
        completion(writer2.status == .completed ? url : nil)
    }
}

// MARK: - HJResourceCache

struct ResourceCacheExample: View {
    @State private var log = ExampleLog()
    @State private var cache: HJResourceCache = {
        let cache = HJResourceCache(path: examplePath("Resources"))!
        // A bucket of your own, registered before the first use: PDF files, recognized by their signature
        let pdf = HJResourceBucketConfiguration()
        pdf.directoryName = "PDFs"
        pdf.storageType = .file
        pdf.costLimit = 50 * 1024 * 1024
        pdf.contentTypes = [UTType.pdf.identifier]
        pdf.headerMatcher = { header in header.starts(with: Array("%PDF".utf8)) }
        cache.registerType(HJResourceType(rawValue: "pdf"), configuration: pdf)
        return cache
    }()

    var body: some View {
        ExamplePage(
            title: "HJResourceCache",
            summary: "按类型自动分桶的资源缓存：图片、视频、音频、其他各有自己的目录和限额；类型由文件头、MIME 或扩展名识别，也可以注册自己的类型（这里注册了 pdf）。同一个 key 可以在每个类型下各存一份。",
            actions: [
                ExampleAction(title: "存几种数据，看自动识别的类型") {
                    let png = makeSampleImage(size: CGSize(width: 64, height: 64), text: "P").pngData()!
                    let pdf = Data("%PDF-1.4\n% demo\n".utf8) + Data(count: 1024)
                    let json = Data(#"{"hello":"HJCache"}"#.utf8)
                    let log = log
                    for (key, data, mime) in [("logo", png, nil), ("manual", pdf, nil), ("config", json, "application/json")] as [(String, Data, String?)] {
                        cache.setData(data, forKey: key, type: nil, mimeType: mime, extendedData: nil) { @Sendable type, success in
                            log.post("\(key) → 类型 \(type?.rawValue ?? "nil")，success = \(success)")
                        }
                    }
                },
                ExampleAction(title: "setImage：编码后存进图片桶") {
                    let image = makeSampleImage(size: CGSize(width: 400, height: 300), text: "Resource")
                    let log = log
                    cache.setImage(image, forKey: "cover") { @Sendable type, success in
                        log.post("setImage 完成：类型 \(type?.rawValue ?? "nil")，success = \(success)")
                    }
                },
                ExampleAction(title: "读取：图片、数据、文件 URL") {
                    let image = cache.image(forKey: "cover") ?? cache.image(forKey: "logo")
                    log.image = image
                    log.add("logo 所在类型：\(cache.types(forKey: "logo").map(\.rawValue))")
                    if let url = cache.fileURL(forKey: "manual", type: HJResourceType(rawValue: "pdf")) {
                        log.add("manual 的文件：\(url.lastPathComponent)，\(formatBytes(cache.size(forKey: "manual", type: HJResourceType(rawValue: "pdf"))))")
                    }
                    if let data = cache.data(forKey: "config", type: .other) {
                        log.add("config：\(String(decoding: data, as: UTF8.self))")
                    }
                },
                ExampleAction(title: "各类型占用") {
                    for type in [HJResourceType.image, .video, .audio, .other, HJResourceType(rawValue: "pdf")] {
                        log.add("\(type.rawValue)：\(formatBytes(cache.totalCost(ofType: type)))")
                    }
                    log.add("合计：\(formatBytes(cache.totalCost(ofType: nil)))")
                },
                ExampleAction(title: "清空全部类型") {
                    cache.removeAllResources(ofType: nil)
                    log.image = nil
                    log.add("removeAllResources 完成，合计 \(formatBytes(cache.totalCost(ofType: nil)))")
                },
            ],
            log: log)
    }
}
