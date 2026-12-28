//
//  HJMemoryCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <stdatomic.h>
#import <pthread/pthread.h>

@interface HJMemoryCache (TestDuplicateExceptKeys)
- (void)_removeAllObjectsExceptForKeys:(NSArray *)keys;
@end

/// Of HJMemoryCache+Private.h, which the tests do not import.
extern _Atomic(void (* _Nullable)(void)) _HJMemoryCacheDidDispatchRelease;
@interface HJMemoryCache (TestRelease)
- (void)_setObject:(nullable id)object forKey:(id)key cost:(NSUInteger)cost writeToken:(nullable NSObject *)token
      releaseAfter:(dispatch_block_t _Nullable __strong * _Nullable)release;
- (void)_setObject:(nullable id)object forKey:(id)key extendedData:(nullable NSData *)extendedData cost:(NSUInteger)cost
           version:(nullable const uint32_t *)version writeToken:(nullable NSObject *)token
      releaseAfter:(dispatch_block_t _Nullable __strong * _Nullable)release;
- (uint64_t)_serialForKey:(id)key;
- (void)_removeObjectForKey:(id)key serial:(uint64_t)serial;
- (void)_removeAllObjectsExceptForKeys:(NSArray *)keys releaseAfter:(dispatch_block_t _Nullable __strong * _Nullable)release;
- (void)_followChanges:(nullable id)changes;
@end

/// Calls `onDealloc` with the thread it is deallocated on.
@interface HJMemoryCacheDeallocSpy : NSObject
@property (nonatomic, copy) void (^onDealloc)(BOOL isMainThread);
@end

@implementation HJMemoryCacheDeallocSpy
- (void)dealloc {
    if (_onDealloc) _onDealloc([NSThread isMainThread]);
}
@end

/// Counts the rounds of the auto trim.
@interface HJCountingTrimMemoryCache : HJMemoryCache
@property (readonly) NSInteger trims;
@property (readonly) qos_class_t lowestQOS; ///< of the rounds so far
@end
@interface HJMemoryCache (AutoTrim)
- (void)_trimInBackground;
@end
@implementation HJCountingTrimMemoryCache {
    atomic_long _trims;
    atomic_uint _lowestQOS; // 0: no round yet
}
- (qos_class_t)lowestQOS { return atomic_load(&_lowestQOS); }
- (NSInteger)trims { return atomic_load(&_trims); }
- (void)_trimInBackground {
    unsigned lowest = atomic_load(&_lowestQOS);
    if (lowest == 0 || qos_class_self() < lowest) atomic_store(&_lowestQOS, qos_class_self()); // one round at a time
    atomic_fetch_add(&_trims, 1);
    [super _trimInBackground];
}
@end

/// Runs block(0..<iterations) on 4 worker threads and waits. Like dispatch_apply, but built on
/// dispatch_group_async, which Thread Sanitizer models fully (it reports false races on the block
/// captures of dispatch_apply).
static void HJConcurrently(size_t iterations, void (^block)(size_t i)) {
    dispatch_group_t group = dispatch_group_create();
    const size_t workers = 4;
    for (size_t w = 0; w < workers; w++) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (size_t i = w; i < iterations; i += workers) block(i);
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
}

@interface HJMemoryCache ()
- (void)_removeAllObjectsExceptForKeys:(NSArray *)keys;
@end

@interface HJNotificationBlockSpyMemoryCache : HJMemoryCache
@property (nonatomic) NSInteger memoryWarningGetterCalls;
@property (nonatomic) NSInteger backgroundGetterCalls;
@property (nonatomic) NSInteger memoryWarningInvocations;
@property (nonatomic) NSInteger backgroundInvocations;
@property (nonatomic) BOOL secondReadInvoked;
@end

@implementation HJNotificationBlockSpyMemoryCache
- (void (^)(HJMemoryCache *))didReceiveMemoryWarningBlock {
    self.memoryWarningGetterCalls++;
    if (self.memoryWarningGetterCalls == 1) {
        return ^(HJMemoryCache *cache) { self.memoryWarningInvocations++; };
    }
    return ^(HJMemoryCache *cache) { self.secondReadInvoked = YES; };
}
- (void (^)(HJMemoryCache *))didEnterBackgroundBlock {
    self.backgroundGetterCalls++;
    if (self.backgroundGetterCalls == 1) {
        return ^(HJMemoryCache *cache) { self.backgroundInvocations++; };
    }
    return ^(HJMemoryCache *cache) { self.secondReadInvoked = YES; };
}
@end

@interface HJMemoryCacheTests : HJCacheTestCase
@end

@implementation HJMemoryCacheTests

- (void)testSynchronousClearingAllowsValuesToReenterTheCache {
    for (NSUInteger mode = 0; mode < 4; mode++) {
        HJMemoryCache *cache = [HJMemoryCache new];
        cache.releaseAsynchronously = NO;
        cache.releaseOnMainThread = NO;
        __weak HJMemoryCache *weakCache = cache;
        @autoreleasepool {
            HJMemoryCacheDeallocSpy *value = [HJMemoryCacheDeallocSpy new];
            value.onDealloc = ^(BOOL isMainThread) {
                [weakCache setObject:@"reentered" forKey:@"callback"];
            };
            [cache setObject:value forKey:@"value" withCost:1];
        }
        switch (mode) {
            case 0: [cache removeAllObjects]; break;
            case 1: [cache trimToCost:0]; break;
            case 2: [cache trimToAge:0]; break;
            case 3:
                [cache setObject:@"kept" forKey:@"keep"];
                [cache _removeAllObjectsExceptForKeys:@[@"keep"]];
                XCTAssertEqualObjects([cache objectForKey:@"keep"], @"kept");
                break;
        }
        XCTAssertNil([cache objectForKey:@"value"]);
        XCTAssertEqualObjects([cache objectForKey:@"callback"], @"reentered", @"mode %lu", (unsigned long)mode);
    }
}

- (void)testSetGetContainsRemove {
    HJMemoryCache *cache = [HJMemoryCache new];
    [cache setObject:@"value" forKey:@"key"];
    
    XCTAssertEqualObjects([cache objectForKey:@"key"], @"value");
    XCTAssertTrue([cache containsObjectForKey:@"key"]);
    XCTAssertEqual(cache.totalCount, (NSUInteger)1);
    
    [cache removeObjectForKey:@"key"];
    XCTAssertNil([cache objectForKey:@"key"]);
    XCTAssertFalse([cache containsObjectForKey:@"key"]);
    XCTAssertEqual(cache.totalCount, (NSUInteger)0);
}

- (void)testSettingNilRemovesTheObject {
    HJMemoryCache *cache = [HJMemoryCache new];
    [cache setObject:@"value" forKey:@"key"];
    [cache setObject:nil forKey:@"key"];
    XCTAssertFalse([cache containsObjectForKey:@"key"]);
}

- (void)testOverwriteReplacesValueAndCost {
    HJMemoryCache *cache = [HJMemoryCache new];
    [cache setObject:@"a" forKey:@"key" withCost:10];
    [cache setObject:@"b" forKey:@"key" withCost:30];
    
    XCTAssertEqualObjects([cache objectForKey:@"key"], @"b");
    XCTAssertEqual(cache.totalCount, (NSUInteger)1);
    XCTAssertEqual(cache.totalCost, (NSUInteger)30);
}

- (void)testRemoveAllObjects {
    HJMemoryCache *cache = [HJMemoryCache new];
    for (int i = 0; i < 10; i++) {
        [cache setObject:@(i) forKey:@(i)];
    }
    [cache removeAllObjects];
    XCTAssertEqual(cache.totalCount, (NSUInteger)0);
    XCTAssertEqual(cache.totalCost, (NSUInteger)0);
}

#pragma mark - Limits

- (void)testTrimToCountEvictsLeastRecentlyUsed {
    HJMemoryCache *cache = [HJMemoryCache new];
    [cache setObject:@"A" forKey:@"a"];
    [cache setObject:@"B" forKey:@"b"];
    [cache setObject:@"C" forKey:@"c"];
    [cache objectForKey:@"a"]; // "a" becomes the most recently used, "b" the least
    
    [cache trimToCount:2];
    
    XCTAssertEqual(cache.totalCount, (NSUInteger)2);
    XCTAssertNil([cache objectForKey:@"b"]);
    XCTAssertNotNil([cache objectForKey:@"a"]);
    XCTAssertNotNil([cache objectForKey:@"c"]);
}

- (void)testContainsDoesNotChangeRecency {
    HJMemoryCache *cache = [HJMemoryCache new];
    [cache setObject:@"A" forKey:@"a"];
    [cache setObject:@"B" forKey:@"b"];
    [cache containsObjectForKey:@"a"]; // must not promote "a"
    
    [cache trimToCount:1];
    
    XCTAssertNil([cache objectForKey:@"a"]);
    XCTAssertNotNil([cache objectForKey:@"b"]);
}

- (void)testCountLimitIsEnforcedOnSet {
    HJMemoryCache *cache = [HJMemoryCache new];
    cache.countLimit = 2;
    [cache setObject:@"A" forKey:@"a"];
    [cache setObject:@"B" forKey:@"b"];
    [cache setObject:@"C" forKey:@"c"];
    
    XCTAssertEqual(cache.totalCount, (NSUInteger)2);
    XCTAssertNil([cache objectForKey:@"a"]);
}

- (void)testTrimToCost {
    HJMemoryCache *cache = [HJMemoryCache new];
    [cache setObject:@"A" forKey:@"a" withCost:10];
    [cache setObject:@"B" forKey:@"b" withCost:20];
    [cache setObject:@"C" forKey:@"c" withCost:30];
    
    [cache trimToCost:50];
    
    XCTAssertNil([cache objectForKey:@"a"]);
    XCTAssertEqual(cache.totalCost, (NSUInteger)50);
}

- (void)testCostLimitIsEnforcedAsynchronously {
    HJMemoryCache *cache = [HJMemoryCache new];
    cache.autoTrimInterval = 0; // only the trim after a write can do it
    cache.costLimit = 50;
    [cache setObject:@"A" forKey:@"a" withCost:30];
    [cache setObject:@"B" forKey:@"b" withCost:30];
    
    XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCost <= 50; } timeout:kHJTestHangTimeout]);
    XCTAssertNil([cache objectForKey:@"a"]);
}

- (void)testTrimToAge {
    HJMemoryCache *cache = [HJMemoryCache new];
    cache.autoTrimInterval = 0;
    [self repeatUntilDoneWithin:0.35 step:^(BOOL (^inTime)(void)) { // the new one is not older than 0.1 s then
        [cache setObject:@"old" forKey:@"old"];
        [NSThread sleepForTimeInterval:0.25];
        [cache setObject:@"new" forKey:@"new"];
        [cache trimToAge:0.1];
        XCTAssertNil([cache objectForKey:@"old"]);
        if (inTime()) XCTAssertNotNil([cache objectForKey:@"new"]);
    }];
}

- (void)testTrimToZeroRemovesEverything {
    HJMemoryCache *cache = [HJMemoryCache new];
    [cache setObject:@"A" forKey:@"a" withCost:1];
    [cache setObject:@"B" forKey:@"b" withCost:1];
    
    [cache trimToCount:0];
    XCTAssertEqual(cache.totalCount, (NSUInteger)0);
    
    [cache setObject:@"A" forKey:@"a" withCost:1];
    [cache trimToCost:0];
    XCTAssertEqual(cache.totalCount, (NSUInteger)0);
}

#pragma mark - Notifications

- (void)testMemoryWarningClearsCacheAndCallsBlock {
    HJMemoryCache *cache = [HJMemoryCache new];
    __block BOOL called = NO;
    cache.didReceiveMemoryWarningBlock = ^(HJMemoryCache *c) { called = YES; };
    [cache setObject:@"A" forKey:@"a"];
    
    [[NSNotificationCenter defaultCenter] postNotificationName:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    
    XCTAssertTrue(called);
    XCTAssertEqual(cache.totalCount, (NSUInteger)0);
}

- (void)testMemoryWarningCanBeIgnored {
    HJMemoryCache *cache = [HJMemoryCache new];
    cache.shouldRemoveAllObjectsOnMemoryWarning = NO;
    [cache setObject:@"A" forKey:@"a"];
    
    [[NSNotificationCenter defaultCenter] postNotificationName:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    
    XCTAssertNotNil([cache objectForKey:@"a"]);
}

- (void)testEnteringBackgroundClearsCacheOnlyWhenEnabled {
    HJMemoryCache *clearing = [HJMemoryCache new];
    HJMemoryCache *keeping = [HJMemoryCache new];
    keeping.shouldRemoveAllObjectsWhenEnteringBackground = NO;
    [clearing setObject:@"A" forKey:@"a"];
    [keeping setObject:@"A" forKey:@"a"];
    
    [[NSNotificationCenter defaultCenter] postNotificationName:UIApplicationDidEnterBackgroundNotification object:nil];
    
    XCTAssertEqual(clearing.totalCount, (NSUInteger)0);
    XCTAssertEqual(keeping.totalCount, (NSUInteger)1);
}

#pragma mark - Concurrency

- (void)testConcurrentAccess {
    HJMemoryCache *cache = [HJMemoryCache new];
    cache.countLimit = 50;
    
    HJConcurrently(4000, ^(size_t i) {
        NSString *key = [NSString stringWithFormat:@"k%zu", i % 100];
        switch (i % 4) {
            case 0: [cache setObject:@(i) forKey:key withCost:1]; break;
            case 1: (void)[cache objectForKey:key]; break;
            case 2: [cache removeObjectForKey:key]; break;
            default: (void)[cache containsObjectForKey:key]; break;
        }
    });
    
    XCTAssertLessThanOrEqual(cache.totalCount, (NSUInteger)50);
}

#pragma mark - Overwrite / keys / batched trim / coalesced trim

- (void)testOverwriteReleasesOldValueSynchronouslyWhenNotAsync {
    HJMemoryCache *cache = [HJMemoryCache new];
    cache.releaseAsynchronously = NO;
    __block BOOL released = NO;
    @autoreleasepool {
        HJMemoryCacheDeallocSpy *old = [HJMemoryCacheDeallocSpy new];
        old.onDealloc = ^(BOOL isMain) { released = YES; };
        [cache setObject:old forKey:@"key"];
    }
    XCTAssertFalse(released);
    [cache setObject:@"new" forKey:@"key"];
    XCTAssertTrue(released, @"the old value is released by the time setObject returns");
    XCTAssertEqualObjects([cache objectForKey:@"key"], @"new");
}

- (void)testOverwriteReleasesOldValueAsynchronously {
    HJMemoryCache *cache = [HJMemoryCache new]; // releaseAsynchronously is YES by default
    __block atomic_bool released = false;
    @autoreleasepool {
        HJMemoryCacheDeallocSpy *old = [HJMemoryCacheDeallocSpy new];
        old.onDealloc = ^(BOOL isMain) { atomic_store(&released, true); };
        [cache setObject:old forKey:@"key" withCost:5];
    }
    [cache setObject:@"new" forKey:@"key" withCost:7];
    XCTAssertEqualObjects([cache objectForKey:@"key"], @"new");
    XCTAssertEqual(cache.totalCost, (NSUInteger)7);
    XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&released); } timeout:kHJTestHangTimeout]);
}

/// Not at a low priority: while the cores are busy such work may not run for seconds, and what the cache has evicted would
/// stay in memory. The auto trim likewise.
- (void)testReleasesAndAutoTrimsDoNotRunAtALowPriority {
    HJCountingTrimMemoryCache *cache = [HJCountingTrimMemoryCache new];
    __block atomic_uint lowest = QOS_CLASS_USER_INTERACTIVE;
    __block atomic_int released = 0;
    HJMemoryCacheDeallocSpy *(^spy)(void) = ^{
        HJMemoryCacheDeallocSpy *object = [HJMemoryCacheDeallocSpy new];
        object.onDealloc = ^(BOOL isMain) {
            unsigned qos = qos_class_self(), seen = atomic_load(&lowest);
            while (qos < seen && !atomic_compare_exchange_weak(&lowest, &seen, qos)) {}
            atomic_fetch_add(&released, 1);
        };
        return object;
    };
    dispatch_sync(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ // also when the caller has a low one
        @autoreleasepool {
            [cache setObject:spy() forKey:@"replaced"];
            [cache setObject:@1 forKey:@"replaced"];
            [cache setObject:spy() forKey:@"removed"];
            [cache removeObjectForKey:@"removed"];
            [cache setObject:spy() forKey:@"trimmed"];
            [cache trimToCount:0];
            [cache setObject:spy() forKey:@"trimmed"];
            [cache setObject:@1 forKey:@"last"];
            [cache trimToCount:1];
        }
    });
    XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&released) == 4; } timeout:kHJTestHangTimeout]);
    XCTAssertGreaterThanOrEqual(atomic_load(&lowest), (unsigned)QOS_CLASS_DEFAULT);
    cache.autoTrimInterval = 0.02;
    XCTAssertTrue([self waitUntil:^BOOL { return cache.trims >= 2; } timeout:kHJTestHangTimeout]);
    XCTAssertGreaterThanOrEqual(cache.lowestQOS, QOS_CLASS_DEFAULT);
}

- (void)testOverwriteReleasesOldValueOnMainThread {
    HJMemoryCache *cache = [HJMemoryCache new];
    cache.releaseOnMainThread = YES;
    __block atomic_int deallocs = 0;
    __block atomic_bool allOnMain = true;
    dispatch_sync(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (int i = 0; i < 3; i++) @autoreleasepool {
            HJMemoryCacheDeallocSpy *value = [HJMemoryCacheDeallocSpy new];
            value.onDealloc = ^(BOOL isMain) {
                if (!isMain) atomic_store(&allOnMain, false);
                atomic_fetch_add(&deallocs, 1);
            };
            [cache setObject:value forKey:@"key"];
        }
        [cache setObject:@"last" forKey:@"key"];
    });
    XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&deallocs) == 3; } timeout:kHJTestHangTimeout]);
    XCTAssertTrue(atomic_load(&allOnMain));

    // Also with releaseAsynchronously = NO: off the main thread, the old value still goes to the main thread.
    cache.releaseAsynchronously = NO;
    atomic_store(&deallocs, 0);
    dispatch_sync(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            HJMemoryCacheDeallocSpy *value = [HJMemoryCacheDeallocSpy new];
            value.onDealloc = ^(BOOL isMain) {
                if (!isMain) atomic_store(&allOnMain, false);
                atomic_fetch_add(&deallocs, 1);
            };
            [cache setObject:value forKey:@"key"];
        }
        [cache setObject:@"last" forKey:@"key"];
    });
    XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&deallocs) == 1; } timeout:kHJTestHangTimeout]);
    XCTAssertTrue(atomic_load(&allOnMain));
}

- (void)testMutableKeyMutatedAfterSetIsStillFoundByOriginalValue {
    HJMemoryCache *cache = [HJMemoryCache new];
    NSMutableString *key = [NSMutableString stringWithString:@"original"];
    [cache setObject:@"value" forKey:key withCost:3];
    [key appendString:@"-mutated"];

    XCTAssertEqualObjects([cache objectForKey:@"original"], @"value");
    XCTAssertTrue([cache containsObjectForKey:@"original"]);
    XCTAssertNil([cache objectForKey:@"original-mutated"]);

    [cache setObject:@"value2" forKey:@"original" withCost:4];
    XCTAssertEqual(cache.totalCount, (NSUInteger)1);
    XCTAssertEqual(cache.totalCost, (NSUInteger)4);

    [cache removeObjectForKey:@"original"];
    XCTAssertEqual(cache.totalCount, (NSUInteger)0);
    XCTAssertEqual(cache.totalCost, (NSUInteger)0);
}

- (void)testBatchedTrimReachesExactLimitsAndKeepsMostRecent {
    HJMemoryCache *cache = [HJMemoryCache new];
    const int n = 1000; // many batches of 32, not a multiple of 32
    for (int i = 0; i < n; i++) [cache setObject:@(i) forKey:@(i) withCost:3];

    [cache trimToCount:517];
    XCTAssertEqual(cache.totalCount, (NSUInteger)517);
    XCTAssertEqual(cache.totalCost, (NSUInteger)(517 * 3));
    XCTAssertNil([cache objectForKey:@(n - 518)]);
    XCTAssertNotNil([cache objectForKey:@(n - 517)]); // now the most recent

    [cache trimToCost:100]; // 33 entries = 99
    XCTAssertEqual(cache.totalCount, (NSUInteger)33);
    XCTAssertEqual(cache.totalCost, (NSUInteger)99);
    XCTAssertNotNil([cache objectForKey:@(n - 517)]);
    XCTAssertNotNil([cache objectForKey:@(n - 1)]);
    XCTAssertNil([cache objectForKey:@(n - 33)]);

    [cache trimToCount:1];
    XCTAssertEqual(cache.totalCount, (NSUInteger)1);
    XCTAssertNotNil([cache objectForKey:@(n - 1)]);
}

- (void)testBatchedTrimToAgeRemovesOnlyOldEntries {
    HJMemoryCache *cache = [HJMemoryCache new];
    cache.autoTrimInterval = 0;
    [self repeatUntilDoneWithin:0.35 step:^(BOOL (^inTime)(void)) { // the new ones are not older than 0.1 s then
        [cache removeAllObjects];
        for (int i = 0; i < 100; i++) [cache setObject:@(i) forKey:@(i)];
        [NSThread sleepForTimeInterval:0.25];
        for (int i = 100; i < 150; i++) [cache setObject:@(i) forKey:@(i)];
        [cache trimToAge:0.1];
        XCTAssertNil([cache objectForKey:@99]);
        if (!inTime()) return;
        XCTAssertEqual(cache.totalCount, (NSUInteger)50);
        XCTAssertNotNil([cache objectForKey:@100]);
    }];
}

- (void)testCoalescedCostTrimStillBringsCostUnderLimit {
    HJMemoryCache *cache = [HJMemoryCache new];
    cache.autoTrimInterval = 0; // only the trim after a write can do it
    cache.costLimit = 100;
    HJConcurrently(4, ^(size_t t) {
        for (int i = 0; i < 2000; i++) {
            [cache setObject:@(i) forKey:[NSString stringWithFormat:@"%zu-%d", t, i] withCost:10];
        }
    });
    XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCost <= 100; } timeout:kHJTestHangTimeout]);
    XCTAssertEqual(cache.totalCount, cache.totalCost / 10);

    // The pending flag must not get stuck: later sets over the limit are trimmed again.
    for (int round = 0; round < 3; round++) {
        for (int i = 0; i < 50; i++) [cache setObject:@(i) forKey:[NSString stringWithFormat:@"r%d-%d", round, i] withCost:10];
        XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCost <= 100; } timeout:kHJTestHangTimeout]);
        NSString *lastKey = [NSString stringWithFormat:@"r%d-49", round];
        XCTAssertNotNil([cache objectForKey:lastKey]);
    }

    // A lowered limit applies to the next trim.
    cache.costLimit = 30;
    [cache setObject:@"x" forKey:@"x" withCost:10];
    XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCost <= 30; } timeout:kHJTestHangTimeout]);
    XCTAssertNotNil([cache objectForKey:@"x"]);
}

/// About the lock, not about who gets a core: the trim has the same priority as the other threads, and they leave it one.
/// (Three of a higher priority on a machine with three cores: the trim does not run at all.)
- (void)testTrimFinishesWhileOtherThreadsHammerTheLock {
    HJMemoryCache *cache = [HJMemoryCache new];
    for (int i = 0; i < 20000; i++) [cache setObject:@(i) forKey:@(i) withCost:1];
    __block atomic_bool stop = false;
    dispatch_group_t group = dispatch_group_create();
    dispatch_semaphore_t running = dispatch_semaphore_create(0);
    const NSInteger threads = MAX(1, MIN(3, (NSInteger)NSProcessInfo.processInfo.activeProcessorCount - 1));
    for (NSInteger t = 0; t < threads; t++) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            int i = 0;
            while (!atomic_load(&stop)) {
                (void)[cache objectForKey:@(i++ % 20000)];
                [cache setObject:@"hot" forKey:@"hot" withCost:1];
                if (i == 1000) dispatch_semaphore_signal(running);
            }
        });
    }
    for (NSInteger t = 0; t < threads; t++) dispatch_semaphore_wait(running, DISPATCH_TIME_FOREVER);
    XCTestExpectation *trimmed = [self expectationWithDescription:@"trimmed"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [cache trimToCost:100];
        [cache trimToCount:50];
        [trimmed fulfill];
    });
    [self waitForExpectations:@[trimmed] timeout:kHJTestHangTimeout];
    atomic_store(&stop, true);
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    XCTAssertLessThanOrEqual(cache.totalCount, (NSUInteger)50);
    XCTAssertEqual(cache.totalCost, cache.totalCount);
}

/// Keeps the entries with their cost and order; everything else goes.
- (void)testRemoveAllExceptKeepsCostAndOrder {
    HJMemoryCache *cache = [HJMemoryCache new];
    for (int i = 0; i < 10; i++) {
        [cache setObject:@(i) forKey:@(i) withCost:(NSUInteger)i];
        usleep(1000);
    }
    [cache _removeAllObjectsExceptForKeys:@[@7, @2, @5, @"none"]];
    XCTAssertEqual(cache.totalCount, 3u);
    XCTAssertEqual(cache.totalCost, 14u);
    XCTAssertNil([cache objectForKey:@3]);
    [cache trimToCount:2];
    XCTAssertFalse([cache containsObjectForKey:@2], @"the least recently used goes first");
    [cache trimToCount:1];
    XCTAssertFalse([cache containsObjectForKey:@5]);
    XCTAssertEqualObjects([cache objectForKey:@7], @7);
    [cache removeObjectForKey:@7];
    XCTAssertEqual(cache.totalCount, 0u);
    XCTAssertEqual(cache.totalCost, 0u);
    [cache setObject:@1 forKey:@1];
    [cache _removeAllObjectsExceptForKeys:@[]];
    XCTAssertEqual(cache.totalCount, 0u);
}

- (void)testAutoTrimAppliesLimitsSetLater {
    HJMemoryCache *cache = [HJMemoryCache new];
    for (int i = 0; i < 20; i++) [cache setObject:@(i) forKey:@(i)];
    // No limits: the auto trim skips its work, but keeps running so limits set later still apply.
    cache.ageLimit = 0.05;
    XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCount == 0; } timeout:kHJTestHangTimeout]);
}

- (void)testCostOverflowPreservesExcessForReplacementAndTrim {
    HJMemoryCache *cache = [HJMemoryCache new];
    [cache setObject:@"a" forKey:@"a" withCost:NSUIntegerMax];
    [cache setObject:@"b" forKey:@"b" withCost:1];
    XCTAssertEqual(cache.totalCost, NSUIntegerMax);
    [cache setObject:@"small" forKey:@"a" withCost:2];
    XCTAssertEqual(cache.totalCost, (NSUInteger)3);
    [cache setObject:@"large" forKey:@"a" withCost:NSUIntegerMax];
    [cache setObject:@"b" forKey:@"b" withCost:1];
    [cache trimToCost:1];
    XCTAssertEqual(cache.totalCount, (NSUInteger)1);
    XCTAssertEqual(cache.totalCost, (NSUInteger)1);
    XCTAssertEqualObjects([cache objectForKey:@"b"], @"b");
}

#pragma mark - Auto trim interval

- (void)testAutoTrimIntervalCanBeTurnedOffAndOnAgain {
    HJCountingTrimMemoryCache *cache = [HJCountingTrimMemoryCache new];
    NSNumber *nan = @(NAN), *infinity = @(INFINITY), *huge = @(DBL_MAX);
    for (NSNumber *off in @[@0, @(-1), nan, infinity, huge]) {
        cache.autoTrimInterval = 0.02;
        NSInteger before = cache.trims;
        XCTAssertTrue(([self waitUntil:^BOOL { return cache.trims >= before + 3; } timeout:kHJTestHangTimeout]), @"%@", off);
        cache.autoTrimInterval = off.doubleValue;
        before = cache.trims;
        [NSThread sleepForTimeInterval:0.4];
        XCTAssertLessThanOrEqual(cache.trims, before + 1, @"%@: only one that was running", off);
    }
}

- (void)testChangingTheAutoTrimIntervalKeepsOneTimer {
    HJCountingTrimMemoryCache *cache = [HJCountingTrimMemoryCache new];
    HJConcurrently(200, ^(size_t i) { cache.autoTrimInterval = 0.05 + (i % 7) * 0.001; });
    cache.autoTrimInterval = 0.1;
    [NSThread sleepForTimeInterval:0.15];
    CFTimeInterval start = CACurrentMediaTime(); // first: a round after it counts
    NSInteger before = cache.trims;
    [NSThread sleepForTimeInterval:1];
    XCTAssertTrue([self waitUntil:^BOOL { return cache.trims - before >= 2; } timeout:kHJTestHangTimeout], @"the timer goes on");
    NSInteger rounds = cache.trims - before;
    XCTAssertLessThanOrEqual(rounds, (NSInteger)((CACurrentMediaTime() - start) / 0.1) + 1, @"one timer");
}

#pragma mark - Audit P0/P1 Regressions

- (void)testNotificationCallbackSnapshotsBlockOnce {
    HJNotificationBlockSpyMemoryCache *spy = [HJNotificationBlockSpyMemoryCache new];
    spy.shouldRemoveAllObjectsOnMemoryWarning = NO;
    spy.shouldRemoveAllObjectsWhenEnteringBackground = NO;

    [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    XCTAssertEqual(spy.memoryWarningGetterCalls, 1, @"didReceiveMemoryWarningBlock must be read once into a local");
    XCTAssertEqual(spy.memoryWarningInvocations, 1);
    XCTAssertFalse(spy.secondReadInvoked);

    [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidEnterBackgroundNotification object:nil];
    XCTAssertEqual(spy.backgroundGetterCalls, 1, @"didEnterBackgroundBlock must be read once into a local");
    XCTAssertEqual(spy.backgroundInvocations, 1);
    XCTAssertFalse(spy.secondReadInvoked);

    // Concurrent toggle stress test for H2 (no TOCTOU crash or race).
    HJMemoryCache *cache = [HJMemoryCache new];
    cache.shouldRemoveAllObjectsOnMemoryWarning = NO;
    cache.shouldRemoveAllObjectsWhenEnteringBackground = NO;
    dispatch_group_t group = dispatch_group_create();
    __block atomic_bool stop = false;
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (int i = 0; i < 2000; i++) {
            cache.didReceiveMemoryWarningBlock = (i % 2 == 0) ? ^(HJMemoryCache *c) {} : nil;
            cache.didEnterBackgroundBlock = (i % 2 == 0) ? ^(HJMemoryCache *c) {} : nil;
        }
        atomic_store(&stop, true);
    });
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while (!atomic_load(&stop)) {
            [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidReceiveMemoryWarningNotification object:nil];
            [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidEnterBackgroundNotification object:nil];
        }
    });
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
}

- (void)testTrimRespectsReleaseAsynchronouslyNO {
    // Mode 0: trimToCost, Mode 1: trimToCount, Mode 2: trimToAge (positive age, non-removeAll path).
    for (int mode = 0; mode < 3; mode++) [self repeatUntilDoneWithin:mode == 2 ? 0.13 : DBL_MAX step:^(BOOL (^inTime)(void)) {
        HJMemoryCache *cache = [HJMemoryCache new];
        cache.autoTrimInterval = 0;
        cache.releaseAsynchronously = NO;
        cache.releaseOnMainThread = NO;
        __block BOOL deallocated = NO;
        __block NSThread *deallocThread = nil;
        __weak HJMemoryCache *weakCache = cache;
        @autoreleasepool {
            HJMemoryCacheDeallocSpy *victim = [HJMemoryCacheDeallocSpy new];
            victim.onDealloc = ^(BOOL isMainThread) {
                deallocated = YES;
                deallocThread = [NSThread currentThread];
                [weakCache setObject:@"reentered" forKey:@"reentry"];
            };
            [cache setObject:victim forKey:@"victim" withCost:100];
            if (mode == 2) {
                // Ensure victim is strictly older than survivor without taking the ageLimit <= 0 shortcut.
                CFTimeInterval start = CACurrentMediaTime();
                while (CACurrentMediaTime() - start < 0.07) {}
            }
            [cache setObject:@"keep" forKey:@"survivor" withCost:10];
        }
        XCTAssertFalse(deallocated, @"mode %d: victim should still be retained by cache", mode);
        switch (mode) {
            case 0: [cache trimToCost:50]; break;
            case 1: [cache trimToCount:1]; break;
            case 2: [cache trimToAge:0.06]; break;
        }
        BOOL survives = inTime(); // else it was older than 0.06 s too
        XCTAssertTrue(deallocated, @"mode %d: evicted object must be released synchronously when releaseAsynchronously == NO", mode);
        XCTAssertEqual(deallocThread, [NSThread currentThread], @"mode %d: must release on caller thread", mode);
        XCTAssertEqualObjects([cache objectForKey:@"reentry"], @"reentered", @"mode %d: re-entry from dealloc must work", mode);
        if (survives) XCTAssertEqualObjects([cache objectForKey:@"survivor"], @"keep", @"mode %d", mode);
    }];

    // releaseAsynchronously == NO && releaseOnMainThread == YES: from background thread, must still dispatch to main thread.
    HJMemoryCache *mainCache = [HJMemoryCache new];
    mainCache.autoTrimInterval = 0;
    mainCache.releaseAsynchronously = NO;
    mainCache.releaseOnMainThread = YES;
    XCTestExpectation *releasedOnMain = [self expectationWithDescription:@"released on main"];
    @autoreleasepool {
        HJMemoryCacheDeallocSpy *victim = [HJMemoryCacheDeallocSpy new];
        victim.onDealloc = ^(BOOL isMainThread) {
            XCTAssertTrue(isMainThread);
            [releasedOnMain fulfill];
        };
        [mainCache setObject:victim forKey:@"v" withCost:100];
        [mainCache setObject:@"keep" forKey:@"s" withCost:10];
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [mainCache trimToCount:1];
    });
    [self waitForExpectations:@[releasedOnMain] timeout:kHJTestHangTimeout];
}

- (void)testRemoveAllObjectsExceptForDuplicateKeysDoesNotCorruptList {
    HJMemoryCache *cache = [HJMemoryCache new];
    cache.autoTrimInterval = 0;
    cache.releaseAsynchronously = NO;
    [cache setObject:@"v1" forKey:@"k1" withCost:100];
    [cache setObject:@"v2" forKey:@"k2" withCost:200];
    [cache setObject:@"v3" forKey:@"k3" withCost:300];

    // C-L4: duplicate keys in the kept list must not re-insert the same node and form a self-loop.
    [cache _removeAllObjectsExceptForKeys:@[@"k1", @"k1", @"k2", @"k1"]];

    XCTAssertEqual(cache.totalCount, (NSUInteger)2);
    XCTAssertEqual(cache.totalCost, (NSUInteger)300);
    XCTAssertEqualObjects([cache objectForKey:@"k1"], @"v1");
    XCTAssertEqualObjects([cache objectForKey:@"k2"], @"v2");
    XCTAssertNil([cache objectForKey:@"k3"]);

    // Subsequent trim and removals must traverse cleanly without looping or underflowing counts.
    [cache trimToCount:1];
    XCTAssertEqual(cache.totalCount, (NSUInteger)1);
    [cache removeObjectForKey:@"k1"];
    [cache removeObjectForKey:@"k2"];
    XCTAssertEqual(cache.totalCount, (NSUInteger)0);
    XCTAssertEqual(cache.totalCost, (NSUInteger)0);
}

#pragma mark - Thread of the release

typedef NS_ENUM(int, HJReleaseThread) { HJReleaseThreadNone, HJReleaseThreadMain, HJReleaseThreadCaller, HJReleaseThreadOther };

static _Atomic(pthread_t) gReleaseCaller;
static atomic_int gReleasedOn, gReleaseDispatches;

static void HJNoteRelease(void) {
    pthread_t caller = atomic_load(&gReleaseCaller);
    atomic_store(&gReleasedOn, caller && pthread_equal(caller, pthread_self()) ? HJReleaseThreadCaller
                               : NSThread.isMainThread ? HJReleaseThreadMain : HJReleaseThreadOther);
}

/// The thread that gave the object away goes on only once the other queue is done with it (or, on a background queue, does
/// not get rid of it): a reference that thread still had would be the last one.
static void HJWaitForRelease(void) {
    pthread_t caller = atomic_load(&gReleaseCaller);
    if (!caller || !pthread_equal(caller, pthread_self())) return;
    atomic_fetch_add(&gReleaseDispatches, 1);
    if (!NSThread.isMainThread) dispatch_sync(dispatch_get_main_queue(), ^{});
    for (int i = 0; i < 200 && atomic_load(&gReleasedOn) == HJReleaseThreadNone; i++) usleep(1000);
}

/// Where the object that `change` takes out of a cache is deallocated. `prepare` puts it there, and returns `change`.
- (HJReleaseThread)threadOfReleaseCalledOnMain:(BOOL)onMain prepare:(dispatch_block_t (^)(void (^released)(void)))prepare {
    atomic_store(&gReleaseCaller, NULL);
    atomic_store(&gReleasedOn, HJReleaseThreadNone);
    atomic_store(&gReleaseDispatches, 0);
    dispatch_block_t change;
    @autoreleasepool { change = prepare(^{ HJNoteRelease(); }); }
    XCTAssertEqual(atomic_load(&gReleasedOn), HJReleaseThreadNone);
    __block atomic_bool done = false;
    dispatch_block_t run = ^{
        atomic_store(&gReleaseCaller, pthread_self());
        @autoreleasepool { change(); }
        atomic_store(&done, true);
    };
    atomic_store(&_HJMemoryCacheDidDispatchRelease, HJWaitForRelease);
    if (onMain) run();
    else [NSThread detachNewThreadWithBlock:run];
    XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&done) && atomic_load(&gReleasedOn) != HJReleaseThreadNone; } timeout:kHJTestHangTimeout]);
    atomic_store(&_HJMemoryCacheDidDispatchRelease, NULL);
    atomic_store(&gReleaseCaller, NULL);
    return atomic_load(&gReleasedOn);
}

/// Whichever way an object leaves the cache: who hands it over to the main thread, or to a background queue, keeps nothing.
- (void)testTheCallerKeepsNoReferenceToWhatItHandsOver {
    typedef void (^Change)(HJMemoryCache *);
    NSData *extendedData = [self dataOfLength:10 seed:1];
    NSDictionary<NSString *, Change> *changes = @{
        @"replaced": ^(HJMemoryCache *c) { [c setObject:@1 forKey:@"k"]; },
        @"extended data replaced": ^(HJMemoryCache *c) { [c _setObject:@1 forKey:@"k" extendedData:extendedData cost:0 version:NULL writeToken:nil releaseAfter:NULL]; },
        @"removed": ^(HJMemoryCache *c) { [c removeObjectForKey:@"k"]; },
        @"set to nil": ^(HJMemoryCache *c) { id none = nil; [c setObject:none forKey:@"k"]; },
        @"removed by serial": ^(HJMemoryCache *c) { [c _removeObjectForKey:@"k" serial:[c _serialForKey:@"k"]]; },
        @"trimToCost:": ^(HJMemoryCache *c) { [c trimToCost:50]; },
        @"trimToCount:": ^(HJMemoryCache *c) { [c trimToCount:1]; },
        @"trimToAge:": ^(HJMemoryCache *c) { [c trimToAge:0.01]; },
        @"over the countLimit": ^(HJMemoryCache *c) { c.countLimit = 2; [c setObject:@1 forKey:@"new"]; },
        @"later: replaced": ^(HJMemoryCache *c) {
            dispatch_block_t release = nil;
            [c _setObject:@1 forKey:@"k" cost:0 writeToken:nil releaseAfter:&release];
            release();
        },
        @"later: extended data replaced": ^(HJMemoryCache *c) {
            dispatch_block_t release = nil;
            [c _setObject:@1 forKey:@"k" cost:0 writeToken:nil releaseAfter:&release];
            release();
        },
        @"later: evicted": ^(HJMemoryCache *c) {
            c.countLimit = 2;
            dispatch_block_t release = nil;
            [c _setObject:@1 forKey:@"new" cost:0 writeToken:nil releaseAfter:&release];
            release();
        },
        @"later: removed": ^(HJMemoryCache *c) {
            dispatch_block_t release = nil;
            [c _setObject:nil forKey:@"k" cost:0 writeToken:nil releaseAfter:&release];
            release();
        },
        @"later: all but some": ^(HJMemoryCache *c) {
            dispatch_block_t release = nil;
            [c _removeAllObjectsExceptForKeys:@[@"other", @"none"] releaseAfter:&release];
            release();
        },
        @"all but some": ^(HJMemoryCache *c) { [c _removeAllObjectsExceptForKeys:@[@"other"]]; },
        @"removeAllObjects": ^(HJMemoryCache *c) { [c removeAllObjects]; },
        @"trimToCount:0": ^(HJMemoryCache *c) { [c trimToCount:0]; },
        @"_followChanges:": ^(HJMemoryCache *c) { [c _followChanges:nil]; },
    };
    // releaseAsynchronously, releaseOnMainThread, called on the main thread, where it is deallocated
    const int settings[][4] = {{NO, YES, NO, HJReleaseThreadMain}, {YES, YES, NO, HJReleaseThreadMain},
                               {YES, NO, NO, HJReleaseThreadOther}, {YES, NO, YES, HJReleaseThreadOther}, {NO, NO, NO, HJReleaseThreadCaller}};
    for (int i = 0; i < 5; i++) {
        const int *setting = settings[i];
        [changes enumerateKeysAndObjectsUsingBlock:^(NSString *name, Change change, BOOL *stop) {
            HJMemoryCache *cache = [HJMemoryCache new];
            cache.autoTrimInterval = 0;
            cache.releaseAsynchronously = setting[0];
            cache.releaseOnMainThread = setting[1];
            HJReleaseThread thread = [self threadOfReleaseCalledOnMain:setting[2] prepare:^dispatch_block_t(void (^released)(void)) {
                HJMemoryCacheDeallocSpy *object = [HJMemoryCacheDeallocSpy new];
                NSData *data = nil;
                if ([name containsString:@"extended data"]) {
                    data = [[NSData alloc] initWithBytesNoCopy:malloc(1000) length:1000 deallocator:^(void *bytes, NSUInteger length) {
                        free(bytes);
                        released();
                    }];
                } else {
                    object.onDealloc = ^(BOOL isMainThread) { released(); };
                }
                [cache _setObject:object forKey:@"k" extendedData:data cost:100 version:NULL writeToken:nil releaseAfter:NULL];
                [NSThread sleepForTimeInterval:0.012]; // older than trimToAge: allows
                [cache setObject:@"other" forKey:@"other" withCost:10];
                return ^{ change(cache); };
            }];
            XCTAssertEqual(thread, (HJReleaseThread)setting[3], @"%@, setting %d", name, i);
            BOOL dispatched = setting[0] || setting[1];
            XCTAssertEqual(atomic_load(&gReleaseDispatches) > 0, dispatched, @"%@, setting %d", name, i);
        }];
    }
}

/// The trim that a set over the costLimit starts runs on the queue of the cache.
- (void)testTheTrimOfTheCostLimitKeepsNoReferenceToWhatItHandsOver {
    HJMemoryCache *cache = [HJMemoryCache new];
    cache.autoTrimInterval = 0;
    cache.releaseOnMainThread = YES;
    HJReleaseThread thread = [self threadOfReleaseCalledOnMain:NO prepare:^dispatch_block_t(void (^released)(void)) {
        HJMemoryCacheDeallocSpy *object = [HJMemoryCacheDeallocSpy new];
        object.onDealloc = ^(BOOL isMainThread) { released(); };
        [cache setObject:object forKey:@"k" withCost:100];
        cache.costLimit = 50;
        return ^{
            dispatch_queue_t queue = [cache valueForKey:@"_queue"];
            dispatch_suspend(queue); // then both blocks run one after the other, on one thread
            dispatch_async(queue, ^{ atomic_store(&gReleaseCaller, pthread_self()); });
            [cache setObject:@1 forKey:@"new" withCost:10];
            dispatch_resume(queue);
        };
    }];
    XCTAssertEqual(thread, HJReleaseThreadMain);
}

/// The caches on top release what their memory cache gave them outside of their own locks.
- (void)testTheCachesOnTopKeepNoReferenceToWhatTheyHandOver {
    HJCommonCache *common = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"common"]];
    HJImageCache *images = [[HJImageCache alloc] initWithPath:[self pathNamed:@"images"]];
    UIImage *other = [self imageWithSize:CGSizeMake(4, 4) opaque:YES];
    NSDictionary<NSString *, dispatch_block_t> *changes = @{
        @"common: replaced": ^{ [common setObject:@"new" forKey:@"k"]; },
        @"common: replaced asynchronously": ^{ [common setObject:@"new" forKey:@"k" withBlock:nil]; },
        @"common: removed": ^{ [common removeObjectForKey:@"k"]; },
        @"common: cleared": ^{ [common removeAllObjects]; },
        @"images: replaced": ^{ [images setImage:other imageData:nil forKey:@"k" withType:HJCachesTypeAll withBlock:nil]; },
        @"images: replaced in memory": ^{ [images setImage:other imageData:nil forKey:@"k" withType:HJCachesTypeMemory withBlock:nil]; },
        @"images: removed": ^{ [images removeImageForKey:@"k"]; },
        @"images: cleared": ^{ [images removeAllImages]; },
    };
    [changes enumerateKeysAndObjectsUsingBlock:^(NSString *name, dispatch_block_t change, BOOL *stop) {
        HJMemoryCache *memory = [name hasPrefix:@"common"] ? common.memoryCache : images.memoryCache;
        memory.releaseOnMainThread = YES;
        [memory removeAllObjects];
        HJReleaseThread thread = [self threadOfReleaseCalledOnMain:NO prepare:^dispatch_block_t(void (^released)(void)) {
            HJMemoryCacheDeallocSpy *object = [HJMemoryCacheDeallocSpy new];
            object.onDealloc = ^(BOOL isMainThread) { released(); };
            [memory setObject:object forKey:@"k"]; // only there: nothing on top holds it
            return change;
        }];
        XCTAssertEqual(thread, HJReleaseThreadMain, @"%@", name);
    }];
}

@end
