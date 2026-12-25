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
/// counts as 0.01. A new value takes effect at once.
@property NSTimeInterval autoTrimInterval;
@property BOOL shouldRemoveAllObjectsOnMemoryWarning;
@property BOOL shouldRemoveAllObjectsWhenEnteringBackground;
@property (nullable, copy) void(^didReceiveMemoryWarningBlock)(HJMemoryCache *cache);
@property (nullable, copy) void(^didEnterBackgroundBlock)(HJMemoryCache *cache);
@property BOOL releaseOnMainThread;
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
