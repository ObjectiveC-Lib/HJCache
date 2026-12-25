//
//  ContentView.swift
//  HJCacheDemo
//
//  Created by navy on 12/7/26.
//

import SwiftUI

/// Examples of HJCache, one page per class. Each page has its own directory under Caches/HJCacheDemo.
struct ContentView: View {
    var body: some View {
        NavigationStack {
            List {
                Section("核心（HJCache）") {
                    NavigationLink("HJMemoryCache：内存 LRU") { MemoryCacheExample() }
                    NavigationLink("HJCommonCache：内存 + 磁盘") { CommonCacheExample() }
                    NavigationLink("HJDiskCache：磁盘缓存与限额") { DiskCacheExample() }
                    NavigationLink("HJKVStorage：底层键值存储") { KVStorageExample() }
                }
                Section("媒体（HJCacheDefault）") {
                    NavigationLink("HJImageCache：图片") { ImageCacheExample() }
                    NavigationLink("HJVideoCache：视频文件") { VideoCacheExample() }
                    NavigationLink("HJResourceCache：按类型分桶") { ResourceCacheExample() }
                }
                Section("多进程（App Group）") {
                    NavigationLink("App 和扩展同时使用一个缓存") { AppGroupExample() }
                }
                Section("SDWebImage 桥接（HJCacheSDBridge）") {
                    NavigationLink("HJCache 作为 SDWebImage 的缓存") { SDBridgeExample() }
                }
            }
            .navigationTitle("HJCache 示例")
        }
    }
}

#Preview {
    ContentView()
}
