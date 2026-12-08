//
//  HJMemoryCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <stdatomic.h>

/// Calls `onDealloc` with the thread it is deallocated on.
@interface HJMemoryCacheDeallocSpy : NSObject
@property (nonatomic, copy) void (^onDealloc)(BOOL isMainThread);
@end

@implementation HJMemoryCacheDeallocSpy
- (void)dealloc {
    if (_onDealloc) _onDealloc([NSThread isMainThread]);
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

@interface HJMemoryCacheTests : HJCacheTestCase
@end

@implementation HJMemoryCacheTests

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
    cache.costLimit = 50;
    [cache setObject:@"A" forKey:@"a" withCost:30];
    [cache setObject:@"B" forKey:@"b" withCost:30];
    
    XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCost <= 50; } timeout:3]);
    XCTAssertNil([cache objectForKey:@"a"]);
}

- (void)testTrimToAge {
    HJMemoryCache *cache = [HJMemoryCache new];
    [cache setObject:@"old" forKey:@"old"];
    [NSThread sleepForTimeInterval:0.25];
    [cache setObject:@"new" forKey:@"new"];
    
    [cache trimToAge:0.1];
    
    XCTAssertNil([cache objectForKey:@"old"]);
    XCTAssertNotNil([cache objectForKey:@"new"]);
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
    XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&released); } timeout:3]);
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
    XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&deallocs) == 3; } timeout:3]);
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
    XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&deallocs) == 1; } timeout:3]);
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
    for (int i = 0; i < 100; i++) [cache setObject:@(i) forKey:@(i)];
    [NSThread sleepForTimeInterval:0.25];
    for (int i = 100; i < 150; i++) [cache setObject:@(i) forKey:@(i)];
    [cache trimToAge:0.1];
    XCTAssertEqual(cache.totalCount, (NSUInteger)50);
    XCTAssertNil([cache objectForKey:@99]);
    XCTAssertNotNil([cache objectForKey:@100]);
}

- (void)testCoalescedCostTrimStillBringsCostUnderLimit {
    HJMemoryCache *cache = [HJMemoryCache new];
    cache.costLimit = 100;
    HJConcurrently(4, ^(size_t t) {
        for (int i = 0; i < 2000; i++) {
            [cache setObject:@(i) forKey:[NSString stringWithFormat:@"%zu-%d", t, i] withCost:10];
        }
    });
    XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCost <= 100; } timeout:5]);
    XCTAssertEqual(cache.totalCount, cache.totalCost / 10);

    // The pending flag must not get stuck: later sets over the limit are trimmed again.
    for (int round = 0; round < 3; round++) {
        for (int i = 0; i < 50; i++) [cache setObject:@(i) forKey:[NSString stringWithFormat:@"r%d-%d", round, i] withCost:10];
        XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCost <= 100; } timeout:5]);
        NSString *lastKey = [NSString stringWithFormat:@"r%d-49", round];
        XCTAssertNotNil([cache objectForKey:lastKey]);
    }

    // A lowered limit applies to the next trim.
    cache.costLimit = 30;
    [cache setObject:@"x" forKey:@"x" withCost:10];
    XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCost <= 30; } timeout:5]);
    XCTAssertNotNil([cache objectForKey:@"x"]);
}

- (void)testTrimFinishesWhileOtherThreadsHammerTheLock {
    HJMemoryCache *cache = [HJMemoryCache new];
    for (int i = 0; i < 20000; i++) [cache setObject:@(i) forKey:@(i) withCost:1];
    __block atomic_bool stop = false;
    dispatch_group_t group = dispatch_group_create();
    for (int t = 0; t < 3; t++) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            int i = 0;
            while (!atomic_load(&stop)) {
                (void)[cache objectForKey:@(i++ % 20000)];
                [cache setObject:@"hot" forKey:@"hot" withCost:1];
            }
        });
    }
    XCTestExpectation *trimmed = [self expectationWithDescription:@"trimmed"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [cache trimToCost:100];
        [cache trimToCount:50];
        [trimmed fulfill];
    });
    [self waitForExpectations:@[trimmed] timeout:10];
    atomic_store(&stop, true);
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    XCTAssertLessThanOrEqual(cache.totalCount, (NSUInteger)50);
    XCTAssertEqual(cache.totalCost, cache.totalCount);
}

- (void)testAutoTrimAppliesLimitsSetLater {
    HJMemoryCache *cache = [HJMemoryCache new];
    for (int i = 0; i < 20; i++) [cache setObject:@(i) forKey:@(i)];
    // No limits: the auto trim skips its work, but keeps running so limits set later still apply.
    cache.ageLimit = 0.05;
    XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCount == 0; } timeout:8]);
}

@end
