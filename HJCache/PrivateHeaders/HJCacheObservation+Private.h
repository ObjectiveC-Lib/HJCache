//
//  HJCacheObservation+Private.h
//  HJCache
//

#import "HJCacheObservation.h"

NS_ASSUME_NONNULL_BEGIN

/// What HJKVStorage counts, see "Several processes" there.
@protocol HJKeyChanges <NSObject>
/// Another number once another process has changed `key`. Takes no lock.
- (uint32_t)versionOfKey:(NSString *)key;
/// Of the Darwin notification that follows a change.
- (NSString *)notificationName;
/// How long after a notification there may be changes without another one.
- (NSTimeInterval)quietTime;
/// Whether another process is changing something now (or was killed while it did).
- (BOOL)isOtherAtWork;
@end

@interface HJCacheObservation ()
/// `cache` is kept: its own changes are told from those of others only while it is there.
- (instancetype)_initWithCache:(id)cache keys:(NSArray<NSString *> *)keys changes:(id<HJKeyChanges>)changes
                       handler:(void (^)(NSArray<NSString *> *changedKeys))handler NS_DESIGNATED_INITIALIZER;
@end

NS_ASSUME_NONNULL_END
