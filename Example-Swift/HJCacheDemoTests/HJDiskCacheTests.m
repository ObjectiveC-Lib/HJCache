//
//  HJDiskCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"

@interface HJDiskCacheTests : HJCacheTestCase
@end

@interface HJDiskCache ()
- (BOOL)_setFileAtPath:(NSString *)path moveFile:(BOOL)moveFile extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
@end

@implementation HJDiskCacheTests

- (HJDiskCache *)cacheNamed:(NSString *)name {
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:name]];
    XCTAssertNotNil(cache);
    return cache;
}

#pragma mark - Basic access

- (void)testStoresAnyNSCodingObject {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    NSDictionary *dict = @{@"a": @1, @"b": @[@"x", @"y"]};
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:1000];
    
    [cache setObject:@"string" forKey:@"string"];
    [cache setObject:@42 forKey:@"number"];
    [cache setObject:dict forKey:@"dict"];
    [cache setObject:date forKey:@"date"];
    
    XCTAssertEqualObjects([cache objectForKey:@"string"], @"string");
    XCTAssertEqualObjects([cache objectForKey:@"number"], @42);
    XCTAssertEqualObjects([cache objectForKey:@"dict"], dict);
    XCTAssertEqualObjects([cache objectForKey:@"date"], date);
    XCTAssertEqual([cache totalCount], 4);
}

- (void)testContainsAndRemove {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    [cache setObject:@"v" forKey:@"k"];
    
    XCTAssertTrue([cache containsObjectForKey:@"k"]);
    XCTAssertFalse([cache containsObjectForKey:@"other"]);
    
    [cache removeObjectForKey:@"k"];
    XCTAssertFalse([cache containsObjectForKey:@"k"]);
    XCTAssertNil([cache objectForKey:@"k"]);
}

- (void)testSettingNilRemovesTheEntry {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    [cache setObject:@"v" forKey:@"k"];
    [cache setObject:nil forKey:@"k"];
    XCTAssertFalse([cache containsObjectForKey:@"k"]);
}

- (void)testOverwrite {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    [cache setObject:@"one" forKey:@"k"];
    [cache setObject:@"two" forKey:@"k"];
    
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"two");
    XCTAssertEqual([cache totalCount], 1);
}

- (void)testRemoveAll {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    for (int i = 0; i < 5; i++) {
        [cache setObject:@(i) forKey:[NSString stringWithFormat:@"k%d", i]];
    }
    
    [cache removeAllObjects];
    
    XCTAssertEqual([cache totalCount], 0);
    XCTAssertEqual([cache totalCost], 0);
}

- (void)testSamePathReturnsTheSameInstance {
    NSString *path = [self pathNamed:@"shared"];
    HJDiskCache *a = [[HJDiskCache alloc] initWithPath:path];
    HJDiskCache *b = [[HJDiskCache alloc] initWithPath:path];
    XCTAssertNotNil(a);
    XCTAssertTrue(a == b);
}

- (void)testDataSurvivesTheInstance {
    NSString *path = [self pathNamed:@"persist"];
    @autoreleasepool {
        HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];
        [cache setObject:@"kept" forKey:@"k"];
    }
    
    HJDiskCache *reopened = [[HJDiskCache alloc] initWithPath:path];
    XCTAssertEqualObjects([reopened objectForKey:@"k"], @"kept");
}

#pragma mark - Storage layout

- (void)testLargeValuesUseTheCustomFileName {
    NSString *path = [self pathNamed:@"layout"];
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path inlineThreshold:50];
    cache.customArchiveBlock = ^NSData *(id object) { return object; };
    cache.customUnarchiveBlock = ^id(NSData *data) { return data; };
    cache.customFileNameBlock = ^NSString *(NSString *key) { return [key stringByAppendingString:@".bin"]; };
    NSData *small = [self dataOfLength:10 seed:1];
    NSData *large = [self dataOfLength:500 seed:2];
    
    [cache setObject:small forKey:@"small"];
    [cache setObject:large forKey:@"large"];
    
    NSArray *files = [self filesAtPath:[path stringByAppendingPathComponent:@"data"]];
    XCTAssertTrue([files containsObject:@"large.bin"]);
    XCTAssertFalse([files containsObject:@"small.bin"]);
    XCTAssertEqualObjects([cache objectForKey:@"small"], small);
    XCTAssertEqualObjects([cache objectForKey:@"large"], large);
}

- (void)testZeroThresholdStoresEverythingInNamedFiles {
    NSString *path = [self pathNamed:@"files"];
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path inlineThreshold:0];
    cache.customArchiveBlock = ^NSData *(id object) { return object; };
    cache.customUnarchiveBlock = ^id(NSData *data) { return data; };
    cache.customFileNameBlock = ^NSString *(NSString *key) { return [key stringByAppendingString:@".dat"]; };
    NSData *value = [self dataOfLength:5 seed:3];
    
    [cache setObject:value forKey:@"tiny"];
    
    XCTAssertEqualObjects([cache objectForKey:@"tiny"], value);
    XCTAssertTrue([[self filesAtPath:[path stringByAppendingPathComponent:@"data"]] containsObject:@"tiny.dat"]);
}

#pragma mark - Extended data

- (void)testExtendedDataIsStoredAndAttachedToTheResult {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    NSData *value = [self dataOfLength:40 seed:1];
    NSData *ext = [@"meta" dataUsingEncoding:NSUTF8StringEncoding];
    [HJDiskCache setExtendedData:ext toObject:value];
    
    [cache setObject:value forKey:@"k"];
    
    NSData *loaded = (NSData *)[cache objectForKey:@"k"];
    XCTAssertEqualObjects(loaded, value);
    XCTAssertEqualObjects([HJDiskCache getExtendedDataFromObject:loaded], ext);
}

#pragma mark - Corrupted data

- (void)testUndecodableEntryIsEvicted {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    cache.customArchiveBlock = ^NSData *(id object) { return [@"not an archive" dataUsingEncoding:NSUTF8StringEncoding]; };
    [cache setObject:@"x" forKey:@"bad"];
    cache.customArchiveBlock = nil;
    cache.customUnarchiveBlock = nil;
    XCTAssertTrue([cache containsObjectForKey:@"bad"]);
    
    XCTAssertNil([cache objectForKey:@"bad"]);
    
    XCTAssertFalse([cache containsObjectForKey:@"bad"], @"a corrupted entry must not stay as a permanent miss");
}

#pragma mark - Trimming

- (void)testTrimToCount {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    for (int i = 0; i < 6; i++) {
        [cache setObject:@(i) forKey:[NSString stringWithFormat:@"k%d", i]];
    }
    
    [cache trimToCount:2];
    
    XCTAssertEqual([cache totalCount], 2);
}

- (void)testTrimToCost {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    for (int i = 0; i < 5; i++) {
        [cache setObject:[self dataOfLength:2000 seed:i] forKey:[NSString stringWithFormat:@"k%d", i]];
    }
    NSInteger total = [cache totalCost];
    XCTAssertGreaterThan(total, 5 * 2000 - 1);
    
    [cache trimToCost:(NSUInteger)(total / 2)];
    
    XCTAssertLessThanOrEqual([cache totalCost], total / 2);
    XCTAssertGreaterThan([cache totalCount], 0);
}

- (void)testTrimToAge {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    [cache setObject:@"old" forKey:@"old"];
    [NSThread sleepForTimeInterval:2.2];
    [cache setObject:@"new" forKey:@"new"];
    
    [cache trimToAge:1];
    
    XCTAssertFalse([cache containsObjectForKey:@"old"]);
    XCTAssertTrue([cache containsObjectForKey:@"new"]);
}

- (void)testTrimToZeroRemovesEverything {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    [cache setObject:@"a" forKey:@"a"];
    [cache trimToCount:0];
    XCTAssertEqual([cache totalCount], 0);
}

#pragma mark - Async API

- (void)testAsyncAccessors {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    XCTestExpectation *set = [self expectationWithDescription:@"set"];
    XCTestExpectation *contains = [self expectationWithDescription:@"contains"];
    XCTestExpectation *get = [self expectationWithDescription:@"get"];
    XCTestExpectation *count = [self expectationWithDescription:@"count"];
    XCTestExpectation *remove = [self expectationWithDescription:@"remove"];
    
    [cache setObject:@"v" forKey:@"k" withBlock:^{
        [set fulfill];
        [cache containsObjectForKey:@"k" withBlock:^(NSString *key, BOOL has) {
            XCTAssertTrue(has);
            [contains fulfill];
        }];
        [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) {
            XCTAssertEqualObjects(object, @"v");
            [get fulfill];
        }];
        [cache totalCountWithBlock:^(NSInteger totalCount) {
            XCTAssertEqual(totalCount, 1);
            [count fulfill];
        }];
    }];
    [self waitForExpectations:@[set, contains, get, count] timeout:5];
    
    [cache removeObjectForKey:@"k" withBlock:^(NSString *key) {
        [remove fulfill];
    }];
    [self waitForExpectations:@[remove] timeout:5];
    XCTAssertFalse([cache containsObjectForKey:@"k"]);
}

- (void)testAsyncTrimAndRemoveAll {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    for (int i = 0; i < 5; i++) {
        [cache setObject:@(i) forKey:[NSString stringWithFormat:@"k%d", i]];
    }
    XCTestExpectation *trimmed = [self expectationWithDescription:@"trim"];
    [cache trimToCount:3 withBlock:^{ [trimmed fulfill]; }];
    [self waitForExpectations:@[trimmed] timeout:5];
    XCTAssertEqual([cache totalCount], 3);
    
    XCTestExpectation *removed = [self expectationWithDescription:@"removeAll"];
    [cache removeAllObjectsWithBlock:^{ [removed fulfill]; }];
    [self waitForExpectations:@[removed] timeout:5];
    XCTAssertEqual([cache totalCount], 0);
}

- (void)testRemoveAllWithProgress {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    for (int i = 0; i < 70; i++) {
        [cache setObject:@(i) forKey:[NSString stringWithFormat:@"k%d", i]];
    }
    XCTestExpectation *done = [self expectationWithDescription:@"end"];
    __block int lastRemoved = 0, lastTotal = 0;
    
    [cache removeAllObjectsWithProgressBlock:^(int removedCount, int totalCount) {
        lastRemoved = removedCount;
        lastTotal = totalCount;
    } endBlock:^(BOOL error) {
        XCTAssertFalse(error);
        [done fulfill];
    }];
    
    [self waitForExpectations:@[done] timeout:5];
    XCTAssertEqual(lastTotal, 70);
    XCTAssertEqual(lastRemoved, 70);
    XCTAssertEqual([cache totalCount], 0);
}

#pragma mark - Concurrency and performance

- (void)testConcurrentAccess {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    
    dispatch_apply(400, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
        NSString *key = [NSString stringWithFormat:@"k%zu", i % 20];
        switch (i % 4) {
            case 0: [cache setObject:@(i) forKey:key]; break;
            case 1: (void)[cache objectForKey:key]; break;
            case 2: [cache removeObjectForKey:key]; break;
            default: (void)[cache containsObjectForKey:key]; break;
        }
    });
    
    XCTAssertLessThanOrEqual([cache totalCount], 20);
}

- (void)testReadPerformance {
    HJDiskCache *cache = [self cacheNamed:@"perf"];
    for (int i = 0; i < 300; i++) {
        [cache setObject:[self dataOfLength:512 seed:i] forKey:[NSString stringWithFormat:@"k%d", i]];
    }
    
    [self measureBlock:^{
        for (int i = 0; i < 300; i++) {
            (void)[cache objectForKey:[NSString stringWithFormat:@"k%d", i]];
        }
    }];
}

#pragma mark - Performance changes

- (void)testRegisteringAnExistingFileDoesNotRewriteIt {
    NSString *path = [self pathNamed:@"d"];
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];
    cache.customArchiveBlock = ^(id object) { return (NSData *)object; };
    cache.customUnarchiveBlock = ^(NSData *data) { return (id)data; };
    cache.customFileNameBlock = ^NSString *(NSString *key) { return [key stringByAppendingString:@".bin"]; };
    NSData *content = [self dataOfLength:100 * 1024 seed:3];
    NSString *source = [self pathNamed:@"source.bin"];
    [content writeToFile:source atomically:YES];
    NSNumber *inode = [[NSFileManager defaultManager] attributesOfItemAtPath:source error:nil][NSFileSystemFileNumber];
    
    XCTAssertTrue([cache _setFileAtPath:source moveFile:YES extendedData:[@"x" dataUsingEncoding:NSUTF8StringEncoding] forKey:@"k"]);
    
    NSString *stored = [[path stringByAppendingPathComponent:@"data"] stringByAppendingPathComponent:@"k.bin"];
    XCTAssertEqualObjects([[NSFileManager defaultManager] attributesOfItemAtPath:stored error:nil][NSFileSystemFileNumber], inode);
    NSData *object = (NSData *)[cache objectForKey:@"k"];
    XCTAssertEqualObjects(object, content);
    XCTAssertEqualObjects([HJDiskCache getExtendedDataFromObject:object], [@"x" dataUsingEncoding:NSUTF8StringEncoding]);
    XCTAssertEqual([cache totalCost], (NSInteger)content.length);
}

- (void)testAsyncReadQueuedAfterAnAsyncWriteSeesIt {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    XCTestExpectation *done = [self expectationWithDescription:@"read"];
    __block id read = nil;
    
    [cache setObject:@"value" forKey:@"k" withBlock:nil];
    [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) {
        read = object;
        [done fulfill];
    }];
    
    [self waitForExpectations:@[done] timeout:5];
    XCTAssertEqualObjects(read, @"value");
}

- (void)testAsyncReadsRunConcurrently {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    cache.customArchiveBlock = ^(id object) { return (NSData *)object; };
    __block int inside = 0, maxInside = 0;
    NSLock *lock = [NSLock new];
    cache.customUnarchiveBlock = ^id(NSData *data) {
        [lock lock]; inside++; maxInside = MAX(maxInside, inside); [lock unlock];
        [NSThread sleepForTimeInterval:0.2];
        [lock lock]; inside--; [lock unlock];
        return data;
    };
    [cache setObject:[self dataOfLength:16 seed:1] forKey:@"k"];
    
    NSMutableArray *expectations = [NSMutableArray array];
    for (int i = 0; i < 4; i++) {
        XCTestExpectation *e = [self expectationWithDescription:[NSString stringWithFormat:@"read %d", i]];
        [expectations addObject:e];
        [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) {
            XCTAssertNotNil(object);
            [e fulfill];
        }];
    }
    [self waitForExpectations:expectations timeout:5];
    XCTAssertGreaterThan(maxInside, 1, @"async reads must not be serialized");
}

- (void)testTotalCostIsTheSumOfStoredSizes {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    cache.customArchiveBlock = ^(id object) { return (NSData *)object; };
    cache.customUnarchiveBlock = ^(NSData *data) { return (id)data; };
    [cache setObject:[self dataOfLength:1000 seed:1] forKey:@"a"];
    [cache setObject:[self dataOfLength:30000 seed:2] forKey:@"b"];
    XCTAssertEqual([cache totalCost], 31000);
    [cache removeObjectForKey:@"a"];
    XCTAssertEqual([cache totalCost], 30000);
    [cache trimToCost:0];
    XCTAssertEqual([cache totalCost], 0);
}

@end
