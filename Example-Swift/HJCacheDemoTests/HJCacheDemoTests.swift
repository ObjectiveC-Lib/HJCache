//
//  HJCacheDemoTests.swift
//  HJCacheDemoTests
//
//  Created by navy on 12/7/26.
//

import Foundation
import Testing
import HJCache

struct HJCacheDemoTests {

    private func makeTempDir(_ name: String) throws -> String {
        let dir = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("HJCacheSwiftTests-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func kvStorageItemInfoValueIsNilSafeInSwift() throws {
        let dir = try makeTempDir("kv-info-nil")
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let storage = try #require(HJKVStorage(path: dir, type: .mixed))
        let payload = Data([1, 2, 3, 4])
        #expect(storage.saveItem(withKey: "k", value: payload))

        // H3: getItemInfoForKey: returns an item whose value is nil.
        // Before H3 fix, `item.value` was bridged as non-optional `Data` and crashed at runtime.
        let info = try #require(storage.getItemInfo(forKey: "k"))
        let value: Data? = info.value
        #expect(value == nil)
        #expect(info.key == "k")
        #expect(info.size == Int64(payload.count))

        let full = try #require(storage.getItemForKey("k"))
        #expect(full.value == payload)
    }

    @Test func diskCacheCustomBlocksAcceptNilReturnInSwift() throws {
        let dir = try makeTempDir("disk-custom-blocks")
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let cache = try #require(HJDiskCache(path: dir, inlineThreshold: 0))

        // M7: All 3 custom blocks must allow returning nil in Swift.
        cache.customFileNameBlock = { key in
            return key == "fallback" ? nil : "custom_\(key)"
        }
        cache.customArchiveBlock = { object in
            guard let text = object as? String, text != "reject" else { return nil }
            return text.data(using: .utf8)
        }
        cache.customUnarchiveBlock = { data in
            guard let text = String(data: data, encoding: .utf8), text != "corrupt" else { return nil }
            return text
        }

        // Archive returns nil -> storeObject fails cleanly.
        #expect(cache.storeObject("reject" as NSString, forKey: "k_reject") == false)
        #expect(cache.containsObject(forKey: "k_reject") == false)

        // FileName returns nil -> falls back to default MD5 filename and stores normally.
        #expect(cache.storeObject("hello" as NSString, forKey: "fallback") == true)
        #expect(cache.object(forKey: "fallback") as? String == "hello")

        // Unarchive returns nil -> objectForKey returns nil cleanly.
        #expect(cache.storeObject("corrupt" as NSString, forKey: "k_corrupt") == true)
        #expect(cache.object(forKey: "k_corrupt") == nil)
    }

    @Test func commonCacheBasicSwiftUsage() throws {
        let dir = try makeTempDir("common-swift")
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let cache = try #require(HJCommonCache(path: dir))
        #expect(cache.storeObject("swift-value" as NSString, forKey: "swift-key"))
        #expect(cache.containsObject(forKey: "swift-key"))
        #expect(cache.object(forKey: "swift-key") as? String == "swift-value")

        cache.memoryCache.removeAllObjects()
        #expect(cache.object(forKey: "swift-key") as? String == "swift-value")

        cache.removeObject(forKey: "swift-key")
        #expect(cache.containsObject(forKey: "swift-key") == false)
        #expect(cache.object(forKey: "swift-key") == nil)
    }

    @Test func kvStorageTimestampsBridgeAsInt64PastYear2038() throws {
        let dir = try makeTempDir("kv-int64-timestamps")
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let storage = try #require(HJKVStorage(path: dir, type: .mixed))
        let payload = Data([9, 8, 7, 6])
        #expect(storage.saveItem(withKey: "now", value: payload))

        // C-L11: modTime, accessTime and removeItemsEarlierThanTime: bridge as Int64 in Swift.
        let info = try #require(storage.getItemInfo(forKey: "now"))
        let modTime: Int64 = info.modTime
        let accessTime: Int64 = info.accessTime
        #expect(modTime > 0)
        #expect(accessTime > 0)

        // Setting a post-2038 timestamp directly on HJKVStorageItem verifies Int64 property storage.
        let item = HJKVStorageItem()
        item.key = "future"
        item.modTime = 2_500_000_000
        item.accessTime = 2_600_000_000
        #expect(item.modTime == 2_500_000_000)
        #expect(item.accessTime == 2_600_000_000)

        // Passing a 64-bit timestamp past 2038 (2_500_000_000 > Int32.max) removes older items cleanly.
        let futureCutoff: Int64 = 2_500_000_000
        #expect(storage.removeItemsEarlierThanTime(futureCutoff))
        #expect(storage.itemExist(forKey: "now") == false)

        // Verify INT64_MAX removes all items and <= 0 is a no-op.
        #expect(storage.saveItem(withKey: "keep", value: payload))
        #expect(storage.removeItemsEarlierThanTime(0))
        #expect(storage.itemExist(forKey: "keep"))
        #expect(storage.removeItemsEarlierThanTime(Int64.max))
        #expect(storage.getItemsCount() == 0)
    }
}
