//
//  HJCommonCache.h
//  HJCache
//
//  Created by navy on 2019/3/6.
//

#import <Foundation/Foundation.h>

@class HJMemoryCache, HJDiskCache;

NS_ASSUME_NONNULL_BEGIN

@interface HJCommonCache : NSObject

#pragma mark - Attribute

@property (copy, readonly) NSString *name;
@property (strong, readonly) HJMemoryCache *memoryCache;
@property (strong, readonly) HJDiskCache *diskCache;

#pragma mark - Initializer

+ (instancetype)new UNAVAILABLE_ATTRIBUTE;
- (instancetype)init UNAVAILABLE_ATTRIBUTE;

/// Opening the same directory returns the existing live cache, including its memory tier and limits. nil when that one
/// is not of the class asked for (a subclass, while the directory is open as HJCommonCache). A subclass's init may
/// thus get a cache that is in use from `super`: it must not reset the state of one it has already set up.
- (nullable instancetype)initWithName:(NSString *)name;
- (nullable instancetype)initWithPath:(NSString *)path;
- (nullable instancetype)initWithPath:(NSString *)path threshold:(NSUInteger)threshold NS_DESIGNATED_INITIALIZER;
/// `multiProcess` YES: an app and its extensions can use the directory (in an App Group container) at the same time; see
/// HJKVStorage's initWithPath:type:multiProcess: for what that needs. An entry in memory that another process has since
/// changed or removed is read from the disk again. nil when the directory is already open in this process without it.
- (nullable instancetype)initWithPath:(NSString *)path
                            threshold:(NSUInteger)threshold
                         multiProcess:(BOOL)multiProcess NS_DESIGNATED_INITIALIZER;

+ (nullable instancetype)cacheWithName:(NSString *)name;
+ (nullable instancetype)cacheWithPath:(NSString *)path;

#pragma mark - Access Methods

- (BOOL)containsObjectForKey:(NSString *)key;
- (void)containsObjectForKey:(NSString *)key withBlock:(nullable void(^)(NSString *key, BOOL contains))block;

- (nullable id<NSCoding>)objectForKey:(NSString *)key;
- (void)objectForKey:(NSString *)key withBlock:(nullable void(^)(NSString *key, id<NSCoding> _Nullable object))block;

/// Memory and write order are updated before archiving. A reentrant clear or removal supersedes the write.
- (void)setObject:(nullable id<NSCoding>)object forKey:(NSString *)key;
- (void)setObject:(nullable id<NSCoding>)object forKey:(NSString *)key withBlock:(nullable void(^)(void))block;
/// Like setObject:forKey: (memory has the object in any case), and tells whether the disk write failed: NO when the
/// object cannot be archived or the write failed (disk full, no permission, I/O error, storage not opened yet).
/// A write that a later write of the key (or a removeAll) replaced before it reached the disk is not a failure.
/// Called from a callback on the disk queue while an async removeAll is queued, the write is done after that removeAll
/// and the result is not known yet: NO.
- (BOOL)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key;
/// Like setObject:forKey:withBlock:, and tells whether the disk write failed (see storeObject:forKey:). Writes of a key
/// queued behind each other change the disk once, with the last one (large values: about once per 8 MB, more often
/// when over 32 MB of all keys wait, so the data of queued writes does not pile up in memory): an earlier one calls
/// back when it is written itself, or when the later ones are done, with YES if one of them (or, after they failed,
/// the earlier one) was written, NO if none could be.
- (void)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key completion:(nullable void(^)(BOOL stored))completion;

/// Value and extended data of one entry, from memory or disk, without touching object associations (see HJDiskCache.h):
/// use these when keys may share an object (@42). A miss clears *extendedData. An entry put in `memoryCache` directly
/// or by the SDWebImage bridge has no extended data while it is in memory.
- (nullable id<NSCoding>)objectForKey:(NSString *)key extendedData:(NSData * _Nullable * _Nonnull)extendedData;
/// storeObject:forKey: with this extended data; an association of the object is ignored. nil object: removes the entry.
- (BOOL)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key extendedData:(nullable NSData *)extendedData;

- (void)removeObjectForKey:(NSString *)key;
/// Async: `block` runs once the disk is done. Reads of this cache asked for after the call, sync ones too, no longer
/// find the entry (if the disk then refuses the removal, they do again). `diskCache` itself has it until `block` runs.
/// So it is for removeAllObjectsWithBlock: and its version with progress.
- (void)removeObjectForKey:(NSString *)key withBlock:(nullable void(^)(NSString *key))block;

/// Memory is always cleared. When the disk cannot be (see HJDiskCache), its entries can be read again.
- (void)removeAllObjects;
- (void)removeAllObjectsWithBlock:(void(^)(void))block;

- (void)removeAllObjectsWithProgressBlock:(nullable void(^)(int removedCount, int totalCount))progress
                                 endBlock:(nullable void(^)(BOOL error))end;

@end

NS_ASSUME_NONNULL_END
