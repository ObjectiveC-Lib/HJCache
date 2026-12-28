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
   trash/, tmp/      larger files being deleted in the background / files being written
 The system SQLite (/usr/lib/libsqlite3.dylib) is loaded at runtime with dlopen: HJCache does not link
 -lsqlite3, so it never changes how the app's own SQLite (SQLCipher, WCDB, ...) is bound. If it cannot be
 loaded, init returns nil.

 `path` must be a directory of its own: what is in data/, trash/ and tmp/ there is deleted sooner or later. When data/
 has files that are not known to be of a storage (no index, no version file, and not marked as its own), nothing is
 removed and the storage is not used: reads miss, writes and removeAllItems fail.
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
    /// (since the last checkpoint) may be lost, and a data file may have lost its contents: a shorter or empty one is
    /// a miss when it is read (see getItemForKey:), one with zeros in it cannot be told.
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
@property (nonatomic, strong, nullable) NSData *value;
@property (nonatomic, strong, nullable) NSString *filename;
/// Value's size in bytes. 64-bit: a value stored as a file can be larger than 2GB.
@property (nonatomic) int64_t size;
/// Last modification and access times in 64-bit Unix seconds.
@property (nonatomic) int64_t modTime;
@property (nonatomic) int64_t accessTime;
@property (nonatomic, strong, nullable) NSData *extendedData;
@end


/// All methods are thread safe. Files are read and written without holding the internal lock,
/// so reads of other keys are not blocked by a slow write of a large file.
///
/// manifest.sqlite-wal holds the latest changes until they are merged into the index, in the background as a rule. While
/// writes keep coming it is kept at about 32MB. When the background work does not keep up, a write merges it at about 64MB:
/// - Only a write on another thread than the main one. After writes on the main thread the next one elsewhere does it;
///   while only the main thread writes, there is no limit.
/// - It takes some tens of milliseconds (measured in the simulator, not on a device) and holds the internal lock: reads and
///   writes of other threads, the main thread included, wait for it.
/// - The WAL can still get larger: by what is written between two checks (every 128 writes or 4MB), by one very large value
///   stored in the database, and as long as another connection or process reads or merges it. Writes do not fail then; the
///   next try is made after another 32MB.
@interface HJKVStorage : NSObject

#pragma mark - Attribute

@property (nonatomic, readonly) NSString *path;
@property (nonatomic, readonly) HJKVStorageType type;
/// Whether other processes may use the directory too (see initWithPath:type:multiProcess:).
@property (nonatomic, readonly) BOOL multiProcess;
@property (atomic) BOOL errorLogsEnabled;
/// HJKVStorageDurabilityDefault unless set. Applies to the writes that start after it is set.
@property (atomic) HJKVStorageDurability durability;

#pragma mark - Initializer

- (instancetype)init UNAVAILABLE_ATTRIBUTE;
+ (instancetype)new UNAVAILABLE_ATTRIBUTE;

/// One storage per directory at a time: two of them (also through a symlink or another spelling of the path) do not know
/// of each other's changes and lose writes. HJDiskCache and the caches on top see to it; code that creates an HJKVStorage
/// itself must. For one process: an app and its extensions must each use a directory of their own, or all set
/// `multiProcess`. The system kills a process that is suspended while it holds a lock on a file in an App
/// Group container. In such a container the storage therefore asks for time to run while it is used in the background
/// (in an app extension: whenever it is used), and when that time runs out, uses on other threads than the main one
/// wait up to 7 s for the suspension. This makes such a kill unlikely, not impossible.
- (nullable instancetype)initWithPath:(NSString *)path type:(HJKVStorageType)type NS_DESIGNATED_INITIALIZER;

/// `multiProcess` YES: an app and its extensions can read and write the directory (in an App Group container) at the same
/// time. Every one of them must use this version or later and pass YES; one that passes NO there loses writes and may
/// damage what the others store. A write, a removal or a clear holds for all of them once it returned. A change waits
/// for one of another process, also on the main thread; a read does not, not even while a change waits on another
/// thread, nor does releasing the storage on the main thread. Once that change has its turn it goes first: a read that
/// begins then, on the main thread too, waits until the reads before it and the change are done (for the reads up to 1 s).
/// Other processes cannot change anything meanwhile. Each process has its own settings: use the same limits in all. A trim
/// does not know of the last reads (256, or more while the lock is taken) of another process.
- (nullable instancetype)initWithPath:(NSString *)path type:(HJKVStorageType)type multiProcess:(BOOL)multiProcess NS_DESIGNATED_INITIALIZER;

#pragma mark - Save Items

- (BOOL)saveItem:(HJKVStorageItem *)item;
- (BOOL)saveItemWithKey:(NSString *)key value:(NSData *)value;
/// `filename` of a file-backed value is a single path component of up to 255 characters, without '/' or NUL. It is the
/// preferred name: when it is taken (also by the value being overwritten), or the file system refuses its characters
/// (U+FFFE, unassigned code points), the new file gets a unique one. The path of
/// a value therefore changes when it is overwritten: ask getItemFilePathForKey: each time.
- (BOOL)saveItemWithKey:(NSString *)key value:(NSData *)value
               filename:(nullable NSString *)filename extendedData:(nullable NSData *)extendedData;

/// Stores the file at `path` as the value of `key`. When the value is stored as a file (it has a filename and the
/// type is not SQLite), it is moved (`moveFile` YES) or cloned/copied (NO) into the storage without being read into
/// memory; otherwise it is read and stored inline, and removed afterwards if `moveFile` is YES.
/// The file must be complete: one that grows or shrinks after this call is taken for damaged.
/// The same filename rules apply. On failure a file that was to be moved is still at `path`, or put back there (not if
/// something else is at `path` by then, or the process ends in between).
- (BOOL)saveItemWithKey:(NSString *)key
             fileAtPath:(NSString *)path
               moveFile:(BOOL)moveFile
               filename:(nullable NSString *)filename
           extendedData:(nullable NSData *)extendedData;

/// Replaces the extended data of an existing item (nil removes it, empty data is kept as such) without reading or rewriting its value.
/// Returns NO if there is no item for `key` (nothing is stored then) or on error.
- (BOOL)updateItemExtendedData:(nullable NSData *)extendedData forKey:(NSString *)key;

#pragma mark - Remove Items

- (BOOL)removeItemForKey:(NSString *)key;
/// Keys that cannot be keys (empty, or not UTF-8: half a surrogate pair) are skipped, the others removed, and the result
/// is NO. Keys without an entry are no failure. On a database error the batch it happens in (up to 256 keys) is kept.
- (BOOL)removeItemForKeys:(NSArray<NSString *> *)keys;
/// Sizes are in bytes and 64-bit (the total of a cache can exceed 2GB). INT64_MAX means no limit.
- (BOOL)removeItemsLargerThanSize:(int64_t)size;
/// The next three go by the access times. When those of recent reads cannot be written, they remove nothing (more) and
/// return NO, rather than remove what was just read.
/// 64-bit Unix seconds: <= 0 is a no-op (returns YES); INT64_MAX removes all items.
- (BOOL)removeItemsEarlierThanTime:(int64_t)time;
- (BOOL)removeItemsToFitSize:(int64_t)maxSize;
/// Counts stay `int` (INT_MAX means no limit): 2^31 entries cannot exist in one cache in practice.
- (BOOL)removeItemsToFitCount:(int)maxCount;
/// NO, with nothing removed, for a storage that a cache uses when it holds, or may hold (the database cannot be read
/// now), the values of a cache of another format, and when the database file cannot be deleted (no permission): the
/// entries can still be read. So do the calls above when they leave nothing.
- (BOOL)removeAllItems;
/// Stops with `error` YES when a batch fails, or when the storage's directory is replaced meanwhile (what was not yet
/// removed is in the old directory; nothing of the new one is removed).
/// Processes the original entries in batches. Progress includes entries superseded by successful
/// writes or metadata updates during the clear. Those newer versions are kept.
- (void)removeAllItemsWithProgressBlock:(nullable void(^)(int removeCount, int totalCount))progress
                               endBlock:(nullable void(^)(BOOL error))end;

#pragma mark - Get Items

/// An entry whose data file is missing, empty, or not of the size that was stored (a power loss, or something changed the
/// file) is a miss, and is removed: so for all calls that read the value or the extended data. getItemInfoForKey(s): and
/// itemExistForKey: do not look at the file. For entries written by 1.0.x, or restored from a backup, the size is not
/// compared: only an empty file is damaged.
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
/// stored in the database (inline), or the file is missing or damaged. Reads neither the value nor the extended data,
/// and does not count as an access. Do not change the file: the entry would be taken for damaged, and removed.
- (nullable NSString *)getItemFilePathForKey:(NSString *)key;

#pragma mark - Manifest

/// Merges the database's write-ahead log into the database file (e.g. when the app goes to the background).
/// Every change is already durable without it, except the access times of recent reads, which it writes too.
/// NO when the access times could not be written (they are kept, and written by a later flush) or the merge failed.
- (BOOL)flushManifest;

#pragma mark - Get Storage Status

- (BOOL)itemExistForKey:(NSString *)key;
- (int)getItemsCount;
/// Total size in bytes of all values (64-bit). O(1) once the running total is loaded (one scan, the first time).
- (int64_t)getItemsSize;

@end

NS_ASSUME_NONNULL_END
