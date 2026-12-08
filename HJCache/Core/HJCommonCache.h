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

- (nullable instancetype)initWithName:(NSString *)name;
- (nullable instancetype)initWithPath:(NSString *)path;
- (nullable instancetype)initWithPath:(NSString *)path threshold:(NSUInteger)threshold NS_DESIGNATED_INITIALIZER;

+ (nullable instancetype)cacheWithName:(NSString *)name;
+ (nullable instancetype)cacheWithPath:(NSString *)path;

#pragma mark - Access Methods

- (BOOL)containsObjectForKey:(NSString *)key;
- (void)containsObjectForKey:(NSString *)key withBlock:(nullable void(^)(NSString *key, BOOL contains))block;

- (nullable id<NSCoding>)objectForKey:(NSString *)key;
- (void)objectForKey:(NSString *)key withBlock:(nullable void(^)(NSString *key, id<NSCoding> _Nullable object))block;

- (void)setObject:(nullable id<NSCoding>)object forKey:(NSString *)key;
- (void)setObject:(nullable id<NSCoding>)object forKey:(NSString *)key withBlock:(nullable void(^)(void))block;
/// Like setObject:forKey: (memory has the object in any case), and tells whether the disk write failed: NO when the
/// object cannot be archived or the write failed (disk full, no permission, I/O error, storage not opened yet).
/// A write that a later write of the key (or a removeAll) replaced before it reached the disk is not a failure.
/// Called from a callback on the disk queue while an async removeAll is queued, the write is done after that removeAll
/// and the result is not known yet: NO.
- (BOOL)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key;
/// Like setObject:forKey:withBlock:, and tells whether the disk write failed (see storeObject:forKey:).
- (void)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key completion:(nullable void(^)(BOOL stored))completion;

- (void)removeObjectForKey:(NSString *)key;
- (void)removeObjectForKey:(NSString *)key withBlock:(nullable void(^)(NSString *key))block;

- (void)removeAllObjects;
- (void)removeAllObjectsWithBlock:(void(^)(void))block;

- (void)removeAllObjectsWithProgressBlock:(nullable void(^)(int removedCount, int totalCount))progress
                                 endBlock:(nullable void(^)(BOOL error))end;

@end

NS_ASSUME_NONNULL_END
