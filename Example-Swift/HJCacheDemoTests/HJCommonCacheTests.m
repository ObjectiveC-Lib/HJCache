//
//  HJCommonCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"

@interface HJCommonCacheTests : HJCacheTestCase
@end

@implementation HJCommonCacheTests

- (HJCommonCache *)cacheNamed:(NSString *)name {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:name]];
    XCTAssertNotNil(cache);
    return cache;
}

- (void)testInvalidNamesAreRejected {
    XCTAssertNil([[HJCommonCache alloc] initWithName:@""]);
    XCTAssertNil([HJCommonCache cacheWithName:@""]);
}

- (void)testFactoryMethods {
    XCTAssertNotNil([HJCommonCache cacheWithPath:[self pathNamed:@"c"]]);
}

- (void)testSetGetRemove {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    [cache setObject:@"value" forKey:@"k"];
    
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"value");
    XCTAssertTrue([cache containsObjectForKey:@"k"]);
    
    [cache removeObjectForKey:@"k"];
    XCTAssertNil([cache objectForKey:@"k"]);
    XCTAssertFalse([cache containsObjectForKey:@"k"]);
}

- (void)testWritesGoToMemoryAndDisk {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    [cache setObject:@"value" forKey:@"k"];
    
    XCTAssertTrue([cache.memoryCache containsObjectForKey:@"k"]);
    XCTAssertTrue([cache.diskCache containsObjectForKey:@"k"]);
}

- (void)testDiskHitRepopulatesMemory {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    [cache setObject:@"value" forKey:@"k"];
    [cache.memoryCache removeAllObjects];
    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"]);
    
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"value");
    
    XCTAssertTrue([cache.memoryCache containsObjectForKey:@"k"]);
}

- (void)testRemovalClearsBothLayers {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    [cache setObject:@"value" forKey:@"k"];
    
    [cache removeObjectForKey:@"k"];
    
    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"]);
    XCTAssertFalse([cache.diskCache containsObjectForKey:@"k"]);
}

- (void)testRemoveAllClearsBothLayers {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    [cache setObject:@"a" forKey:@"a"];
    [cache setObject:@"b" forKey:@"b"];
    
    [cache removeAllObjects];
    
    XCTAssertEqual(cache.memoryCache.totalCount, (NSUInteger)0);
    XCTAssertEqual([cache.diskCache totalCount], 0);
}

- (void)testAsyncAccessors {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    XCTestExpectation *set = [self expectationWithDescription:@"set"];
    XCTestExpectation *get = [self expectationWithDescription:@"get"];
    XCTestExpectation *contains = [self expectationWithDescription:@"contains"];
    XCTestExpectation *remove = [self expectationWithDescription:@"remove"];
    
    [cache setObject:@"v" forKey:@"k" withBlock:^{
        [set fulfill];
        [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) {
            XCTAssertEqualObjects(object, @"v");
            [get fulfill];
        }];
        [cache containsObjectForKey:@"k" withBlock:^(NSString *key, BOOL has) {
            XCTAssertTrue(has);
            [contains fulfill];
        }];
    }];
    [self waitForExpectations:@[set, get, contains] timeout:5];
    
    [cache removeObjectForKey:@"k" withBlock:^(NSString *key) { [remove fulfill]; }];
    [self waitForExpectations:@[remove] timeout:5];
    XCTAssertFalse([cache containsObjectForKey:@"k"]);
}

- (void)testRemoveAllWithProgress {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    for (int i = 0; i < 40; i++) {
        [cache setObject:@(i) forKey:[NSString stringWithFormat:@"k%d", i]];
    }
    XCTestExpectation *done = [self expectationWithDescription:@"end"];
    
    [cache removeAllObjectsWithProgressBlock:nil endBlock:^(BOOL error) {
        XCTAssertFalse(error);
        [done fulfill];
    }];
    
    [self waitForExpectations:@[done] timeout:5];
    XCTAssertEqual([cache.diskCache totalCount], 0);
}

@end
