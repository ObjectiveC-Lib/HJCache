//
//  HJMemoryCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"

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
    
    dispatch_apply(4000, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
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

@end
