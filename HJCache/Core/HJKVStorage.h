//
//  HJKVStorage.h
//  HJCache
//
//  Created by navy on 2019/3/1.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/*
 Storage layout of `path`:
   manifest.sqlite   index of all items (key, filename, size, times, extended data) and the values stored inline
   data/             one file per value stored as a file
   trash/, tmp/      files being deleted in the background / being written
 The system SQLite (/usr/lib/libsqlite3.dylib) is loaded at runtime with dlopen: HJCache does not link
 -lsqlite3, so it never changes how the app's own SQLite (SQLCipher, WCDB, ...) is bound. If it cannot be
 loaded, init returns nil.
 */
typedef NS_ENUM(NSUInteger, HJKVStorageType) {
    /// Every value is a file in `data/`; a filename is required.
    HJKVStorageTypeFile = 0,
    /// Every value is a blob in the database; `filename` is only kept as metadata.
    HJKVStorageTypeSQLite = 1,
    /// A value with a filename is a file, one without is a blob in the database
    /// (HJDiskCache gives a filename to values larger than its inline threshold).
    HJKVStorageTypeMixed = 2,
};

/// What a write survives. Every level survives a killed process (swipe to quit, crash, jetsam): a write that returned
/// YES is in the file system. The levels differ after a power loss or a kernel panic (see docs/ARCHITECTURE.md).
typedef NS_ENUM(NSUInteger, HJKVStorageDurability) {
    /// The default, the fastest. After a power loss the database is intact, but the writes of the last moments
    /// (since the last checkpoint) may be lost, and a data file may have lost its contents (empty, or zeros).
    HJKVStorageDurabilityDefault = 0,
    /// Each data file reaches the disk before its row is written (F_BARRIERFSYNC): after a power loss a row never
    /// points to a file without its contents. The writes of the last moments may still be lost.
    HJKVStorageDurabilityOrdered = 1,
    /// A write that returned YES survives a power loss: data files are flushed with F_FULLFSYNC, the database
    /// with synchronous=FULL and fullfsync. The slowest: every write waits for the disk.
    HJKVStorageDurabilityFull = 2,
};

@interface HJKVStorageItem : NSObject
@property (nonatomic, strong) NSString *key;
@property (nonatomic, strong) NSData *value;
@property (nonatomic, strong, nullable) NSString *filename;
/// Value's size in bytes. 64-bit: a value stored as a file can be larger than 2GB.
@property (nonatomic) int64_t size;
@property (nonatomic) int modTime;
@property (nonatomic) int accessTime;
@property (nonatomic, strong, nullable) NSData *extendedData;
@end


/// All methods are thread safe. Files are read and written without holding the internal lock,
/// so reads of other keys are not blocked by a slow write of a large file.
@interface HJKVStorage : NSObject

#pragma mark - Attribute

@property (nonatomic, readonly) NSString *path;
@property (nonatomic, readonly) HJKVStorageType type;
@property (nonatomic) BOOL errorLogsEnabled;
/// HJKVStorageDurabilityDefault unless set. Applies to the writes that start after it is set.
@property (atomic) HJKVStorageDurability durability;

#pragma mark - Initializer

- (instancetype)init UNAVAILABLE_ATTRIBUTE;
+ (instancetype)new UNAVAILABLE_ATTRIBUTE;

- (nullable instancetype)initWithPath:(NSString *)path type:(HJKVStorageType)type NS_DESIGNATED_INITIALIZER;

#pragma mark - Save Items

- (BOOL)saveItem:(HJKVStorageItem *)item;
- (BOOL)saveItemWithKey:(NSString *)key value:(NSData *)value;
- (BOOL)saveItemWithKey:(NSString *)key value:(NSData *)value
               filename:(nullable NSString *)filename extendedData:(nullable NSData *)extendedData;

/// Stores the file at `path` as the value of `key`. When the value is stored as a file (it has a filename and the
/// type is not SQLite), it is moved (`moveFile` YES) or cloned/copied (NO) into the storage without being read into
/// memory; otherwise it is read and stored inline, and removed afterwards if `moveFile` is YES.
/// A moved file is not put back on failure.
- (BOOL)saveItemWithKey:(NSString *)key
             fileAtPath:(NSString *)path
               moveFile:(BOOL)moveFile
               filename:(nullable NSString *)filename
           extendedData:(nullable NSData *)extendedData;

/// Replaces the extended data of an existing item (nil removes it) without reading or rewriting its value.
/// Returns NO if there is no item for `key` (nothing is stored then) or on error.
- (BOOL)updateItemExtendedData:(nullable NSData *)extendedData forKey:(NSString *)key;

#pragma mark - Remove Items

- (BOOL)removeItemForKey:(NSString *)key;
- (BOOL)removeItemForKeys:(NSArray<NSString *> *)keys;
/// Sizes are in bytes and 64-bit (the total of a cache can exceed 2GB). INT64_MAX means no limit.
- (BOOL)removeItemsLargerThanSize:(int64_t)size;
- (BOOL)removeItemsEarlierThanTime:(int)time;
- (BOOL)removeItemsToFitSize:(int64_t)maxSize;
/// Counts stay `int` (INT_MAX means no limit): 2^31 entries cannot exist in one cache in practice.
- (BOOL)removeItemsToFitCount:(int)maxCount;
- (BOOL)removeAllItems;
- (void)removeAllItemsWithProgressBlock:(nullable void(^)(int removeCount, int totalCount))progress
                               endBlock:(nullable void(^)(BOOL error))end;

#pragma mark - Get Items

- (nullable HJKVStorageItem *)getItemForKey:(NSString *)key;
- (nullable HJKVStorageItem *)getItemInfoForKey:(NSString *)key;
- (nullable NSData *)getItemValueForKey:(NSString *)key;
/// Extended data of an item, without reading its value (the data file is only checked to exist).
/// Counts as an access, like `getItemForKey:`.
- (nullable NSData *)getItemExtendedDataForKey:(NSString *)key;
/// The batch getters return the entries found, in the order of `keys` (missing keys are skipped), or nil when none
/// is found or `keys` is empty: never an empty collection.
- (nullable NSArray<HJKVStorageItem *> *)getItemsForKeys:(NSArray<NSString *> *)keys;
- (nullable NSArray<HJKVStorageItem *> *)getItemInfoForKeys:(NSArray<NSString *> *)keys;
- (nullable NSDictionary<NSString *, NSData *> *)getItemValueForKeys:(NSArray<NSString *> *)keys;
/// Path of the data file that holds the value of `key`, or nil when there is no such entry, its value is
/// stored in the database (inline), or the file is missing. Reads neither the value nor the extended data,
/// and does not count as an access.
- (nullable NSString *)getItemFilePathForKey:(NSString *)key;

#pragma mark - Manifest

/// Merges the database's write-ahead log into the database file (e.g. when the app goes to the background).
/// Every change is already durable without it.
- (BOOL)flushManifest;

#pragma mark - Get Storage Status

- (BOOL)itemExistForKey:(NSString *)key;
- (int)getItemsCount;
/// Total size in bytes of all values (64-bit). O(1) once the running total is loaded (one scan, the first time).
- (int64_t)getItemsSize;

@end

NS_ASSUME_NONNULL_END
