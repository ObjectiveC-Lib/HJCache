//
//  HJSDBridgeTests.m
//  HJCacheTests
//
//  The SDWebImage adapters: HJMemoryCache as SDMemoryCache, HJDiskCache as SDDiskCache,
//  HJCommonCache as SDImageCache. SDWebImage treats 0 as "no limit" in its configuration.
//

#import "HJCacheTestCase.h"

#if __has_include(<HJCache/HJCacheSDBridge.h>)
#import <HJCache/HJCacheSDBridge.h>
#else
#import "HJCacheSDBridge.h"
#endif

@interface HJSDBridgeTests : HJCacheTestCase
@end

@implementation HJSDBridgeTests

- (HJDiskCache *)diskCacheNamed:(NSString *)name config:(SDImageCacheConfig *)config {
    HJDiskCache *cache = [[HJDiskCache alloc] initWithCachePath:[self pathNamed:name] config:config];
    XCTAssertNotNil(cache);
    return cache;
}

#pragma mark - SDMemoryCache

- (void)testZeroMemoryLimitsMeanUnlimited {
    SDImageCacheConfig *config = [SDImageCacheConfig new];
    config.maxMemoryCount = 0;
    config.maxMemoryCost = 0;
    HJMemoryCache *cache = [[HJMemoryCache alloc] initWithConfig:config];
    
    for (int i = 0; i < 20; i++) {
        [cache setObject:@(i) forKey:@(i) cost:1024];
    }
    [NSThread sleepForTimeInterval:0.3]; // let any asynchronous trim run
    
    XCTAssertEqual(cache.totalCount, (NSUInteger)20);
    XCTAssertNotNil([cache objectForKey:@5]);
}

- (void)testMemoryCountLimitIsApplied {
    SDImageCacheConfig *config = [SDImageCacheConfig new];
    config.maxMemoryCount = 3;
    HJMemoryCache *cache = [[HJMemoryCache alloc] initWithConfig:config];
    
    for (int i = 0; i < 6; i++) {
        [cache setObject:@(i) forKey:@(i) cost:1];
    }
    
    XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCount <= 3; } timeout:3]);
}

- (void)testMemoryCostLimitIsApplied {
    SDImageCacheConfig *config = [SDImageCacheConfig new];
    config.maxMemoryCost = 100;
    HJMemoryCache *cache = [[HJMemoryCache alloc] initWithConfig:config];
    
    for (int i = 0; i < 6; i++) {
        [cache setObject:@(i) forKey:@(i) cost:60];
    }
    
    XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCost <= 100; } timeout:3]);
}

#pragma mark - SDDiskCache

- (void)testDiskDataRoundTrip {
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:[SDImageCacheConfig new]];
    NSData *data = [self dataOfLength:300 seed:1];
    
    [cache setData:data forKey:@"k"];
    
    XCTAssertTrue([cache containsDataForKey:@"k"]);
    XCTAssertEqualObjects([cache dataForKey:@"k"], data);
    
    [cache removeDataForKey:@"k"];
    XCTAssertFalse([cache containsDataForKey:@"k"]);
}

- (void)testExtendedDataRoundTrip {
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:[SDImageCacheConfig new]];
    NSData *ext = [@"extra" dataUsingEncoding:NSUTF8StringEncoding];
    [cache setData:[self dataOfLength:100 seed:1] forKey:@"k"];
    
    [cache setExtendedData:ext forKey:@"k"];
    
    XCTAssertEqualObjects([cache extendedDataForKey:@"k"], ext);
}

- (void)testCachePathPointsAtTheStoredFile {
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:[SDImageCacheConfig new]];
    [cache setData:[self dataOfLength:100 seed:1] forKey:@"k"];
    
    NSString *path = [cache cachePathForKey:@"k"];
    
    XCTAssertNotNil(path);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:path], @"no file at %@", path);
}

- (void)testDefaultConfigDoesNotWipeTheCacheOnExpiry {
    SDImageCacheConfig *config = [SDImageCacheConfig new]; // maxDiskSize == 0 means "no limit"
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:config];
    NSData *data = [self dataOfLength:500 seed:1];
    [cache setData:data forKey:@"k"];
    
    [cache removeExpiredData];
    
    XCTAssertEqualObjects([cache dataForKey:@"k"], data);
}

- (void)testNegativeMaxAgeMeansNeverExpire {
    SDImageCacheConfig *config = [SDImageCacheConfig new];
    config.maxDiskAge = -1;
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:config];
    [cache setData:[self dataOfLength:500 seed:1] forKey:@"k"];
    
    [cache removeExpiredData];
    
    XCTAssertTrue([cache containsDataForKey:@"k"]);
}

- (void)testMaxDiskSizeIsEnforced {
    SDImageCacheConfig *config = [SDImageCacheConfig new];
    config.maxDiskSize = 1500;
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:config];
    for (int i = 0; i < 6; i++) {
        [cache setData:[self dataOfLength:1000 seed:i] forKey:[NSString stringWithFormat:@"k%d", i]];
    }
    
    [cache removeExpiredData];
    
    XCTAssertLessThanOrEqual([cache totalCost], 1500);
    XCTAssertGreaterThan([cache totalCount], 0);
}

- (void)testRemoveAllData {
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:[SDImageCacheConfig new]];
    [cache setData:[self dataOfLength:10 seed:1] forKey:@"a"];
    [cache setData:[self dataOfLength:10 seed:2] forKey:@"b"];
    
    [cache removeAllData];
    
    XCTAssertEqual([cache totalCount], 0);
}

#pragma mark - SDImageCache

- (void)testStoreQueryContainsAndRemoveThroughTheSDInterface {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    XCTAssertNotNil(cache);
    UIImage *image = [self imageWithSize:CGSizeMake(32, 32) opaque:YES];
    
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:image imageData:nil forKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:5];
    
    XCTestExpectation *contains = [self expectationWithDescription:@"contains"];
    [cache containsImageForKey:@"k" cacheType:SDImageCacheTypeAll completion:^(SDImageCacheType containsCacheType) {
        XCTAssertNotEqual(containsCacheType, SDImageCacheTypeNone);
        [contains fulfill];
    }];
    [self waitForExpectations:@[contains] timeout:5];
    
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNotNil(found);
        [queried fulfill];
    }];
    [self waitForExpectations:@[queried] timeout:5];
    
    XCTestExpectation *removed = [self expectationWithDescription:@"removed"];
    [cache removeImageForKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [removed fulfill]; }];
    [self waitForExpectations:@[removed] timeout:5];
    
    XCTestExpectation *gone = [self expectationWithDescription:@"gone"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNil(found);
        [gone fulfill];
    }];
    [self waitForExpectations:@[gone] timeout:5];
}

- (void)testQueryWithoutKeyReportsNoImage {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    
    [cache queryImageForKey:nil options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNil(found);
        XCTAssertEqual(cacheType, SDImageCacheTypeNone);
        [done fulfill];
    }];
    
    [self waitForExpectations:@[done] timeout:5];
}

- (void)testDiskOnlyQueryAfterMemoryIsCleared {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self imageWithSize:CGSizeMake(32, 32) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:image imageData:nil forKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:5];
    [cache.memoryCache removeAllObjects];
    
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNotNil(found);
        [queried fulfill];
    }];
    
    [self waitForExpectations:@[queried] timeout:5];
}

@end
