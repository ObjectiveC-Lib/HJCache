//
//  HJMemoryCache.h
//  HJCache
//
//  Created by navy on 2019/3/3.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface HJMemoryCache : NSObject

#pragma mark - Attribute

@property (nullable, copy) NSString *name;
@property (readonly) NSUInteger totalCount;
/// Saturates at NSUIntegerMax. Trimming compares the full sum.
@property (readonly) NSUInteger totalCost;

#pragma mark - Limit

@property NSUInteger countLimit;
@property NSUInteger costLimit;
@property NSTimeInterval ageLimit;
/// Seconds between two rounds of the auto trim (default 5), which applies the three limits. 0, a negative value, NaN or
/// infinity turns it off: countLimit and ageLimit are then not applied unless you trim yourself. A value below 0.01
/// counts as 0.01. A new value takes effect at once. A round can be late while the cores are busy.
@property NSTimeInterval autoTrimInterval;
@property BOOL shouldRemoveAllObjectsOnMemoryWarning;
@property BOOL shouldRemoveAllObjectsWhenEnteringBackground;
@property (nullable, copy) void(^didReceiveMemoryWarningBlock)(HJMemoryCache *cache);
@property (nullable, copy) void(^didEnterBackgroundBlock)(HJMemoryCache *cache);
/// Where the cache gives up its reference to an object that was replaced, removed, evicted or cleared. YES: on the main
/// thread (default NO). It is deallocated there unless something else still holds it: your code (also a value that
/// `objectForKey:` returned), or a cache on top that is still writing it to the disk. Then it goes wherever the last
/// reference is given up.
@property BOOL releaseOnMainThread;
/// YES (default): later, on a background queue, or on the main thread with `releaseOnMainThread`; the caller does not
/// wait for the deallocation. NO: at once on the calling thread; with `releaseOnMainThread`, later on the main thread
/// when called on another one. The same exception applies.
@property BOOL releaseAsynchronously;

#pragma mark - Access Methods

- (BOOL)containsObjectForKey:(id)key;
- (nullable id)objectForKey:(id)key;
- (void)setObject:(nullable id)object forKey:(id)key;
- (void)setObject:(nullable id)object forKey:(id)key withCost:(NSUInteger)cost;
- (void)removeObjectForKey:(id)key;
- (void)removeAllObjects;

#pragma mark - Trim

- (void)trimToCount:(NSUInteger)count;
- (void)trimToCost:(NSUInteger)cost;
- (void)trimToAge:(NSTimeInterval)age;

@end

NS_ASSUME_NONNULL_END
