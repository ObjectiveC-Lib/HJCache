//
//  HJDiskCache.h
//  HJCache
//
//  Created by navy on 2019/3/4.
//

#import <Foundation/Foundation.h>
#import "HJKVStorage.h"

NS_ASSUME_NONNULL_BEGIN

@interface HJDiskCache : NSObject

#pragma mark - Attribute

@property (nullable, copy) NSString *name;
@property (readonly) NSString *path;
@property (readonly) NSUInteger inlineThreshold;
@property (nullable, copy) NSData *(^customArchiveBlock)(id object);
@property (nullable, copy) id (^customUnarchiveBlock)(NSData *data);
@property (nullable, copy) NSString *(^customFileNameBlock)(NSString *key);

#pragma mark - Limit

/// The limits are applied by the auto trim (every `autoTrimInterval`) and, for countLimit and costLimit, also right
/// after a write that takes the cache over them: one trim is dispatched in the background (coalesced across writes).
/// costLimit is in bytes of stored values (64-bit; NSUIntegerMax means no limit).
@property NSUInteger countLimit;
@property NSUInteger costLimit;
@property NSTimeInterval ageLimit;
@property NSUInteger freeDiskSpaceLimit;
@property NSTimeInterval autoTrimInterval;
@property BOOL errorLogsEnabled;
/// What a write survives after a power loss (HJKVStorageDurability; the default is the fastest). Every level
/// survives a killed process. Shared by every cache of this path.
@property HJKVStorageDurability durability;

#pragma mark - Initializer

- (instancetype)init UNAVAILABLE_ATTRIBUTE;
+ (instancetype)new UNAVAILABLE_ATTRIBUTE;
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

#pragma mark - Access Methods

- (BOOL)containsObjectForKey:(NSString *)key;
- (void)containsObjectForKey:(NSString *)key withBlock:(void(^)(NSString *key, BOOL contains))block;

- (nullable id<NSCoding>)objectForKey:(NSString *)key;
- (void)objectForKey:(NSString *)key withBlock:(void(^)(NSString *key, id<NSCoding> _Nullable object))block;

- (void)setObject:(nullable id<NSCoding>)object forKey:(NSString *)key;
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
/// writes and calls `block` when done.
- (void)removeObjectsForKeys:(NSArray<NSString *> *)keys;
- (void)removeObjectsForKeys:(NSArray<NSString *> *)keys withBlock:(nullable void(^)(void))block;
- (void)removeAllObjects;
- (void)removeAllObjectsWithBlock:(nullable void(^)(void))block;
- (void)removeAllObjectsWithProgressBlock:(nullable void(^)(int removedCount, int totalCount))progress
                                 endBlock:(nullable void(^)(BOOL error))end;

- (NSInteger)totalCount;
- (void)totalCountWithBlock:(void(^)(NSInteger totalCount))block;
- (NSInteger)totalCost;
- (void)totalCostWithBlock:(void(^)(NSInteger totalCost))block;

#pragma mark - Trim

- (void)trimToCount:(NSUInteger)count;
- (void)trimToCount:(NSUInteger)count withBlock:(nullable void(^)(void))block;

- (void)trimToCost:(NSUInteger)cost;
- (void)trimToCost:(NSUInteger)cost withBlock:(nullable void(^)(void))block;

- (void)trimToAge:(NSTimeInterval)age;
- (void)trimToAge:(NSTimeInterval)age withBlock:(nullable void(^)(void))block;

#pragma mark - Extended Data

+ (nullable NSData *)getExtendedDataFromObject:(id)object;
+ (void)setExtendedData:(nullable NSData *)extendedData toObject:(id)object;

@end

NS_ASSUME_NONNULL_END
