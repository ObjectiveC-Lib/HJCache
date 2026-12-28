//
//  HJDiskCache.h
//  HJCache
//
//  Created by navy on 2019/3/4.
//

#import <Foundation/Foundation.h>
#import "HJKVStorage.h"
#import "HJCacheObservation.h"

NS_ASSUME_NONNULL_BEGIN

@interface HJDiskCache : NSObject

#pragma mark - Attribute

@property (nullable, copy) NSString *name;
@property (readonly) NSString *path;
@property (readonly) NSUInteger inlineThreshold;
/// See initWithPath:storageType:inlineThreshold:multiProcess:.
@property (readonly) BOOL multiProcess;
@property (nullable, copy) NSData * _Nullable (^customArchiveBlock)(id object);
@property (nullable, copy) id _Nullable (^customUnarchiveBlock)(NSData *data);
@property (nullable, copy) NSString * _Nullable (^customFileNameBlock)(NSString *key);

#pragma mark - Limit

/// The limits are applied by the auto trim (every `autoTrimInterval`) and, for countLimit and costLimit, also right
/// after a write that takes the cache over them: one trim is dispatched in the background (coalesced across writes).
/// costLimit is in bytes of stored values (64-bit; NSUIntegerMax means no limit).
@property NSUInteger countLimit;
@property NSUInteger costLimit;
@property NSTimeInterval ageLimit;
@property NSUInteger freeDiskSpaceLimit;
/// Seconds between two rounds of the auto trim (default 60). 0, a negative value, NaN or infinity turns it off: ageLimit
/// and freeDiskSpaceLimit are then not applied unless you trim yourself. A value below 0.01 counts as 0.01. A new value
/// takes effect at once. A round can be late while the cores are busy.
@property NSTimeInterval autoTrimInterval;
@property BOOL errorLogsEnabled;
/// What a write survives after a power loss (HJKVStorageDurability; the default is the fastest). Every level
/// survives a killed process. Shared by every cache of this path.
@property HJKVStorageDurability durability;

#pragma mark - Initializer

- (instancetype)init UNAVAILABLE_ATTRIBUTE;
+ (instancetype)new UNAVAILABLE_ATTRIBUTE;
/// One process per directory: an app and its extensions must not open the same one (an App Group container), unless all
/// of them use initWithPath:storageType:inlineThreshold:multiProcess: with YES.
- (nullable instancetype)initWithPath:(NSString *)path;
/// threshold 0: HJKVStorageTypeFile, NSUIntegerMax: HJKVStorageTypeSQLite, otherwise HJKVStorageTypeMixed
/// (values larger than the threshold are files, the others are stored in the database).
- (nullable instancetype)initWithPath:(NSString *)path inlineThreshold:(NSUInteger)threshold;
/// HJKVStorageTypeMixed uses an inline threshold of 20KB.
- (nullable instancetype)initWithPath:(NSString *)path storageType:(HJKVStorageType)type;
/// `threshold` is only used by HJKVStorageTypeMixed (values larger than it get a named file).
/// The other types ignore it: `inlineThreshold` is then 0 (File) or NSUIntegerMax (SQLite).
- (nullable instancetype)initWithPath:(NSString *)path
                          storageType:(HJKVStorageType)type
                      inlineThreshold:(NSUInteger)threshold NS_DESIGNATED_INITIALIZER;
/// `multiProcess` YES: an app and its extensions can use the directory at the same time; see HJKVStorage's
/// initWithPath:type:multiProcess: for what that needs. nil when a cache of this path is already open without it.
- (nullable instancetype)initWithPath:(NSString *)path
                          storageType:(HJKVStorageType)type
                      inlineThreshold:(NSUInteger)threshold
                         multiProcess:(BOOL)multiProcess NS_DESIGNATED_INITIALIZER;

#pragma mark - Access Methods

/// Enqueued client operations retain the cache through their callbacks.

- (BOOL)containsObjectForKey:(NSString *)key;
- (void)containsObjectForKey:(NSString *)key withBlock:(void(^)(NSString *key, BOOL contains))block;

/// Without a customUnarchiveBlock: an entry that cannot be unarchived is damaged, and is removed. One with an object, at
/// any depth, of a class that this process does not have (stored by the app, read by its extension; a renamed class) is
/// nil too, but is kept: containsObjectForKey: is YES, and a process with the class can read it.
- (nullable id<NSCoding>)objectForKey:(NSString *)key;
- (void)objectForKey:(NSString *)key withBlock:(void(^)(NSString *key, id<NSCoding> _Nullable object))block;

- (void)setObject:(nullable id<NSCoding>)object forKey:(NSString *)key;
/// Async writes snapshot associated extended data at submission. Keep the object stable until completion.
- (void)setObject:(nullable id<NSCoding>)object forKey:(NSString *)key withBlock:(nullable void(^)(void))block;
/// Like setObject:forKey:, and tells whether the value could be written: NO when it cannot be archived or the
/// write failed (disk full, no permission, I/O error, storage not opened yet: see HJKVStorage "Opening").
/// A nil object removes the entry (NO if the removal failed). YES means the value is on disk when this returns.
- (BOOL)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key;
/// Like setObject:forKey:withBlock: (in turn with the other async writes), and tells whether the value could be written.
- (void)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key completion:(nullable void(^)(BOOL stored))completion;

- (void)removeObjectForKey:(NSString *)key;
- (void)removeObjectForKey:(NSString *)key withBlock:(nullable void(^)(NSString *key))block;
/// Removes the keys in one go: one transaction per 256 keys instead of one per key (the lock is released between
/// them). Same ordering as removeObjectForKey: for each key; the async variant runs in turn with the other async
/// writes and calls `block` when done. Keys that cannot be keys (empty, not UTF-8) are skipped.
- (void)removeObjectsForKeys:(NSArray<NSString *> *)keys;
- (void)removeObjectsForKeys:(NSArray<NSString *> *)keys withBlock:(nullable void(^)(void))block;
/// Removes nothing when the database file cannot be deleted (no permission): the entries can still be read. The version
/// with progress does not delete the file, and reports errors.
- (void)removeAllObjects;
- (void)removeAllObjectsWithBlock:(nullable void(^)(void))block;
- (void)removeAllObjectsWithProgressBlock:(nullable void(^)(int removedCount, int totalCount))progress
                                 endBlock:(nullable void(^)(BOOL error))end;

- (NSInteger)totalCount;
- (void)totalCountWithBlock:(void(^)(NSInteger totalCount))block;
- (NSInteger)totalCost;
- (void)totalCostWithBlock:(void(^)(NSInteger totalCost))block;

#pragma mark - Changes by other processes

/// Calls `handler` on the main queue after another process has stored or removed `keys` (also by a limit, or with
/// removeAllObjects), with those of them that changed. Reads that start then find the new value, in the memory cache of
/// an HJCommonCache or HJImageCache on this disk cache too. Lasts until the returned object is invalidated or released.
/// nil unless `multiProcess`, and with no keys.
/// - Changes made by this process are not reported.
/// - Observe first, then read what is there now: so no change is missed.
/// - Several changes of a key can be one call. Rarely (another key with the same hash) there is one without a change.
/// - A suspended process hears of changes when it runs again; they are also looked for when the app enters the foreground.
- (nullable HJCacheObservation *)observeKeys:(NSArray<NSString *> *)keys
                               changeHandler:(void(NS_SWIFT_UI_ACTOR ^)(NSArray<NSString *> *changedKeys))handler;

#pragma mark - Trim

- (void)trimToCount:(NSUInteger)count;
- (void)trimToCount:(NSUInteger)count withBlock:(nullable void(^)(void))block;

- (void)trimToCost:(NSUInteger)cost;
- (void)trimToCost:(NSUInteger)cost withBlock:(nullable void(^)(void))block;

- (void)trimToAge:(NSTimeInterval)age;
- (void)trimToAge:(NSTimeInterval)age withBlock:(nullable void(^)(void))block;

#pragma mark - Extended Data

/// Read the value and metadata from one entry without touching object associations. A miss clears *data.
- (nullable id<NSCoding>)objectForKey:(NSString *)key extendedData:(NSData * _Nullable * _Nonnull)data;
/// Write metadata with this entry only, ignoring any association on the object. A nil object removes the entry.
- (BOOL)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key extendedData:(nullable NSData *)data;

/// Legacy association belongs to the object. The last ordinary disk read sets or clears it.
/// For shared instances (including tagged numbers) use the explicit per-key methods above.
+ (nullable NSData *)getExtendedDataFromObject:(id)object;
+ (void)setExtendedData:(nullable NSData *)extendedData toObject:(id)object;

@end

NS_ASSUME_NONNULL_END
