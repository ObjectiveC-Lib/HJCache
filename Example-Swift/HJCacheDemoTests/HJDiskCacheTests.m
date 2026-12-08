//
//  HJDiskCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <fcntl.h>
#import <unistd.h>
#import <sys/stat.h>

@interface HJDiskCacheTests : HJCacheTestCase
@end

@interface HJDiskCache ()
- (BOOL)_setFileAtPath:(NSString *)path moveFile:(BOOL)moveFile extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
- (BOOL)_setValue:(NSData *)value filename:(nullable NSString *)filename extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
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

#pragma mark - Reporting write failures

/// Makes the temp directory of a cache unwritable: a value stored as a file cannot be written.
- (void)setTempDirOf:(NSString *)path writable:(BOOL)writable {
    chmod([path stringByAppendingPathComponent:@"tmp"].fileSystemRepresentation, writable ? 0755 : 0555);
}

- (void)testStoreObjectReportsFailures {
    NSString *path = [self pathNamed:@"d"];
    HJDiskCache *cache = [self cacheNamed:@"d"];
    cache.errorLogsEnabled = NO;
    NSData *big = [self dataOfLength:100000 seed:1];
    XCTAssertTrue([cache storeObject:big forKey:@"k"]);
    XCTAssertEqualObjects([cache objectForKey:@"k"], big);
    XCTAssertFalse([cache storeObject:(id<NSCoding>)[NSObject new] forKey:@"x"], @"not archivable");
    [self setTempDirOf:path writable:NO];
    XCTAssertFalse([cache storeObject:[self dataOfLength:100000 seed:2] forKey:@"k"], @"the file cannot be written");
    XCTestExpectation *done = [self expectationWithDescription:@"async"];
    [cache storeObject:[self dataOfLength:100000 seed:3] forKey:@"k2" completion:^(BOOL stored) {
        XCTAssertFalse(stored);
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:5];
    [self setTempDirOf:path writable:YES];
    XCTAssertEqualObjects([cache objectForKey:@"k"], big, @"the failed write left the old value");
    XCTAssertTrue([cache storeObject:nil forKey:@"k"], @"a removal");
    XCTAssertNil([cache objectForKey:@"k"]);
    XCTestExpectation *ok = [self expectationWithDescription:@"async ok"];
    [cache storeObject:big forKey:@"k3" completion:^(BOOL stored) {
        XCTAssertTrue(stored);
        [ok fulfill];
    }];
    [self waitForExpectations:@[ok] timeout:5];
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
    
    __weak HJDiskCache *weakCache = cache; // the test keeps it alive; the block must not
    [cache setObject:@"v" forKey:@"k" withBlock:^{
        [set fulfill];
        [weakCache containsObjectForKey:@"k" withBlock:^(NSString *key, BOOL has) {
            XCTAssertTrue(has);
            [contains fulfill];
        }];
        [weakCache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) {
            XCTAssertEqualObjects(object, @"v");
            [get fulfill];
        }];
        [weakCache totalCountWithBlock:^(NSInteger totalCount) {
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
    
    HJTestConcurrently(400, ^(size_t i) {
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

#pragma mark - Storage types

- (void)testSQLiteTypeKeepsLargeValuesInTheDatabase {
    NSString *path = [self pathNamed:@"sqlite"];
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path storageType:HJKVStorageTypeSQLite];
    XCTAssertNotNil(cache);
    XCTAssertEqual(cache.inlineThreshold, NSUIntegerMax);
    cache.customArchiveBlock = ^NSData *(id object) { return object; };
    cache.customUnarchiveBlock = ^id(NSData *data) { return data; };
    NSData *large = [self dataOfLength:100 * 1024 seed:2];
    NSData *small = [self dataOfLength:10 seed:1];
    [HJDiskCache setExtendedData:[@"ext" dataUsingEncoding:NSUTF8StringEncoding] toObject:small];
    [cache setObject:large forKey:@"large"];
    [cache setObject:small forKey:@"small"];

    XCTAssertEqual([self filesAtPath:[path stringByAppendingPathComponent:@"data"]].count, (NSUInteger)0);
    XCTAssertEqualObjects([cache objectForKey:@"large"], large);
    XCTAssertEqualObjects([HJDiskCache getExtendedDataFromObject:[cache objectForKey:@"small"]], [@"ext" dataUsingEncoding:NSUTF8StringEncoding]);
    XCTAssertEqual([cache totalCount], 2);
    XCTAssertEqual([cache totalCost], (NSInteger)(large.length + small.length));
    [cache trimToCount:1];
    XCTAssertEqual([cache totalCount], 1);
}

- (void)testStorageTypeInitializers {
    HJDiskCache *file = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"f"] storageType:HJKVStorageTypeFile];
    XCTAssertEqual(file.inlineThreshold, 0u);
    HJDiskCache *mixed = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"m"] storageType:HJKVStorageTypeMixed];
    XCTAssertEqual(mixed.inlineThreshold, 20u * 1024);
    HJDiskCache *custom = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"c"] storageType:HJKVStorageTypeMixed inlineThreshold:4096];
    XCTAssertEqual(custom.inlineThreshold, 4096u);
    HJDiskCache *sqlite = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"s"] inlineThreshold:NSUIntegerMax];
    XCTAssertEqual(sqlite.inlineThreshold, NSUIntegerMax);
    XCTAssertNil([[HJDiskCache alloc] initWithPath:[self pathNamed:@"x"] storageType:(HJKVStorageType)9]);
}

- (void)testOneInstancePerPathWhenCreatedConcurrently {
    for (int round = 0; round < 20; round++) {
        NSString *path = [self pathNamed:[NSString stringWithFormat:@"same-%d", round]];
        NSMutableArray<HJDiskCache *> *caches = [NSMutableArray array];
        HJTestConcurrently(8, ^(size_t i) {
            HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];
            // a fully set up instance: usable right away
            [cache setObject:@"v" forKey:[NSString stringWithFormat:@"k%zu", i]];
            @synchronized (caches) { if (cache) [caches addObject:cache]; }
        });
        XCTAssertEqual(caches.count, 8u);
        for (HJDiskCache *cache in caches) XCTAssertTrue(cache == caches.firstObject, @"round %d: two instances for one path", round);
        XCTAssertEqual([caches.firstObject totalCount], 8);
    }
}

- (void)testSamePathKeepsTheFirstStorageType {
    NSString *path = [self pathNamed:@"keep-type"];
    HJDiskCache *first = [[HJDiskCache alloc] initWithPath:path storageType:HJKVStorageTypeSQLite];
    HJDiskCache *second = [[HJDiskCache alloc] initWithPath:path storageType:HJKVStorageTypeFile];
    XCTAssertTrue(first == second);
    XCTAssertEqual(second.inlineThreshold, NSUIntegerMax);
}

#pragma mark - 64-bit sizes

/// A sparse file of `size` bytes: no blocks are allocated, so the disk does not fill up.
- (NSString *)sparseFileOfSize:(int64_t)size named:(NSString *)name {
    NSString *path = [self pathNamed:name];
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    XCTAssertTrue(fd >= 0);
    XCTAssertEqual(ftruncate(fd, size), 0);
    close(fd);
    return path;
}

- (void)testTotalCostAndTrimToCostAbove2GB {
    const int64_t GB = 1024LL * 1024 * 1024;
    HJDiskCache *cache = [self cacheNamed:@"big"];
    for (int i = 0; i < 3; i++) {
        NSString *file = [self sparseFileOfSize:GB named:[NSString stringWithFormat:@"sparse-%d", i]];
        NSString *key = [NSString stringWithFormat:@"k%d", i];
        BOOL stored = [cache _setFileAtPath:file moveFile:YES extendedData:nil forKey:key];
        XCTAssertTrue(stored);
        if (i == 0) {
            sleep(1); // k0 is the least recently used one (access times have a 1 s resolution)
        }
    }
    XCTAssertEqual([cache totalCount], 3);
    XCTAssertEqual((int64_t)[cache totalCost], 3 * GB, @"totals above 2GB must not be clamped or overflow");

    // a limit above INT_MAX is a real limit
    [cache trimToCost:(NSUInteger)(2.5 * GB)];
    XCTAssertEqual([cache totalCount], 2);
    XCTAssertEqual((int64_t)[cache totalCost], 2 * GB);
    XCTAssertFalse([cache containsObjectForKey:@"k0"], @"the least recently used entry goes first");

    // the post-write path / auto trim use costLimit the same way
    cache.costLimit = (NSUInteger)(1.5 * GB);
    [cache trimToCost:cache.costLimit];
    XCTAssertEqual((int64_t)[cache totalCost], 1 * GB);
}

- (void)testStorageKeeps64BitSizesAcrossReopen {
    const int64_t GB = 1024LL * 1024 * 1024;
    NSString *path = [self pathNamed:@"kv64"];
    @autoreleasepool {
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
        NSString *a = [self sparseFileOfSize:3 * GB named:@"sparse-a"];
        XCTAssertTrue([kv saveItemWithKey:@"a" fileAtPath:a moveFile:YES filename:@"a.bin" extendedData:nil]);
        XCTAssertTrue([kv saveItemWithKey:@"b" value:[self dataOfLength:100 seed:1]]);
        XCTAssertEqual([kv getItemInfoForKey:@"a"].size, 3 * GB);
        XCTAssertEqual([kv getItemsSize], 3 * GB + 100);
        // larger than 2GB: only "a"
        XCTAssertTrue([kv removeItemsLargerThanSize:2 * GB]);
        XCTAssertNil([kv getItemInfoForKey:@"a"]);
        XCTAssertEqual([kv getItemsSize], 100);
        NSString *c = [self sparseFileOfSize:5 * GB named:@"sparse-c"];
        XCTAssertTrue([kv saveItemWithKey:@"c" fileAtPath:c moveFile:YES filename:@"c.bin" extendedData:nil]);
    }
    // reopened: the totals are summed from the table, so the stored size must be the real one
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    XCTAssertEqual([kv getItemsCount], 2);
    XCTAssertEqual([kv getItemsSize], 5 * GB + 100);
    XCTAssertEqual([kv getItemInfoForKey:@"c"].size, 5 * GB);
    XCTAssertTrue([kv removeItemsToFitSize:4 * GB]);
    XCTAssertNil([kv getItemInfoForKey:@"c"]);
    XCTAssertLessThanOrEqual([kv getItemsSize], 4 * GB);
}

#pragma mark - Trim after write

- (HJDiskCache *)dataCacheNamed:(NSString *)name {
    HJDiskCache *cache = [self cacheNamed:name];
    cache.customArchiveBlock = ^(id object) { return (NSData *)object; };
    cache.customUnarchiveBlock = ^(NSData *data) { return (id)data; };
    return cache;
}

- (void)testWriteOverCostLimitTrimsInBackground {
    HJDiskCache *cache = [self dataCacheNamed:@"cost"];
    cache.costLimit = 10 * 4096;
    for (int i = 0; i < 50; i++) {
        [cache setObject:[self dataOfLength:4096 seed:(uint8_t)i] forKey:[NSString stringWithFormat:@"k%d", i]];
    }
    // the auto trim runs every 60 s: only the trim dispatched by the writes can do this
    XCTAssertTrue([self waitUntil:^BOOL{ return [cache totalCost] <= 10 * 4096; } timeout:5],
                  @"totalCost %ld", (long)[cache totalCost]);
    XCTAssertTrue([cache containsObjectForKey:@"k49"], @"the most recent entry stays");

    // the pending flag is cleared: going over the limit again dispatches another trim
    for (int i = 50; i < 80; i++) {
        [cache setObject:[self dataOfLength:4096 seed:(uint8_t)i] forKey:[NSString stringWithFormat:@"k%d", i]];
    }
    XCTAssertTrue([self waitUntil:^BOOL{ return [cache totalCost] <= 10 * 4096; } timeout:5],
                  @"totalCost %ld", (long)[cache totalCost]);
}

- (void)testWriteOverCountLimitTrimsInBackground {
    HJDiskCache *cache = [self cacheNamed:@"count"];
    cache.countLimit = 5;
    for (int i = 0; i < 40; i++) [cache setObject:@(i) forKey:[NSString stringWithFormat:@"k%d", i]];
    XCTAssertTrue([self waitUntil:^BOOL{ return [cache totalCount] <= 5; } timeout:5],
                  @"totalCount %ld", (long)[cache totalCount]);
}

- (void)testValueAndFileWritesAlsoTrim {
    HJDiskCache *cache = [self cacheNamed:@"paths"];
    cache.costLimit = 3 * 30000;
    for (int i = 0; i < 10; i++) {
        NSString *key = [NSString stringWithFormat:@"v%d", i];
        XCTAssertTrue([cache _setValue:[self dataOfLength:30000 seed:(uint8_t)i] filename:nil extendedData:nil forKey:key]);
    }
    XCTAssertTrue([self waitUntil:^BOOL{ return [cache totalCost] <= 3 * 30000; } timeout:5]);
    for (int i = 0; i < 10; i++) {
        NSString *file = [self pathNamed:[NSString stringWithFormat:@"src-%d", i]];
        [[self dataOfLength:30000 seed:(uint8_t)i] writeToFile:file atomically:NO];
        NSString *key = [NSString stringWithFormat:@"f%d", i];
        BOOL stored = [cache _setFileAtPath:file moveFile:YES extendedData:nil forKey:key];
        XCTAssertTrue(stored);
    }
    XCTAssertTrue([self waitUntil:^BOOL{ return [cache totalCost] <= 3 * 30000; } timeout:5]);
}

- (void)testConcurrentWritesOverLimitEndUnderIt {
    HJDiskCache *cache = [self dataCacheNamed:@"concurrent"];
    cache.costLimit = 64 * 1024;
    dispatch_group_t group = dispatch_group_create();
    for (int t = 0; t < 4; t++) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (int i = 0; i < 200; i++) @autoreleasepool {
                [cache setObject:[self dataOfLength:2048 seed:(uint8_t)i] forKey:[NSString stringWithFormat:@"t%d-%d", t, i]];
            }
        });
    }
    XCTAssertEqual(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)), 0);
    // ends under the limit, with running totals that still match the entries
    XCTAssertTrue([self waitUntil:^BOOL{
        return [cache totalCost] <= 64 * 1024 && [cache totalCost] == [cache totalCount] * 2048;
    } timeout:5], @"totalCost %ld, totalCount %ld", (long)[cache totalCost], (long)[cache totalCount]);
}

#pragma mark - Batch removal

- (void)testRemoveObjectsForKeys {
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"d"]];
    for (int i = 0; i < 600; i++) [cache setObject:@(i) forKey:@(i).stringValue];
    NSMutableArray *keys = [NSMutableArray array];
    for (int i = 0; i < 600; i += 2) [keys addObject:@(i).stringValue];
    [keys addObject:@"missing"];
    [cache removeObjectsForKeys:keys];
    XCTAssertEqual([cache totalCount], 300);
    XCTAssertFalse([cache containsObjectForKey:@"0"]);
    XCTAssertTrue([cache containsObjectForKey:@"1"]);
    XCTAssertFalse([cache containsObjectForKey:@"598"]);
    XCTAssertTrue([cache containsObjectForKey:@"599"]);
    [cache removeObjectsForKeys:@[]]; // nothing
    XCTAssertEqual([cache totalCount], 300);
}

- (void)testAsyncRemoveObjectsForKeysRunsInTurnWithOtherAsyncWrites {
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"d"]];
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    NSMutableArray *order = [NSMutableArray array];
    [cache setObject:@"a" forKey:@"a" withBlock:nil];
    [cache setObject:@"b" forKey:@"b" withBlock:nil];
    [cache removeObjectsForKeys:@[@"a", @"b"] withBlock:^{
        @synchronized (order) { [order addObject:@"removed"]; }
    }];
    [cache setObject:@"b2" forKey:@"b" withBlock:^{
        @synchronized (order) { [order addObject:@"set"]; }
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:5];
    XCTAssertEqualObjects(order, (@[@"removed", @"set"]));
    XCTAssertFalse([cache containsObjectForKey:@"a"], @"set before the removal: removed");
    XCTAssertEqualObjects([cache objectForKey:@"b"], @"b2", @"set after the removal: kept");
}

- (void)testAsyncRemoveObjectsForKeysCopiesTheArray {
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"d"]];
    [cache setObject:@"a" forKey:@"a"];
    [cache setObject:@"b" forKey:@"b"];
    NSMutableArray *keys = [NSMutableArray arrayWithObject:@"a"];
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    [cache removeObjectsForKeys:keys withBlock:^{ [done fulfill]; }];
    [keys addObject:@"b"];
    [self waitForExpectations:@[done] timeout:5];
    XCTAssertFalse([cache containsObjectForKey:@"a"]);
    XCTAssertTrue([cache containsObjectForKey:@"b"]);
}

- (void)testConcurrentBatchRemovalsAndSetsKeepTheTotals {
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"d"]];
    HJTestConcurrently(4, ^(NSUInteger worker) {
        for (int round = 0; round < 20; round++) {
            NSMutableArray *keys = [NSMutableArray array];
            for (int i = 0; i < 50; i++) {
                NSString *key = [NSString stringWithFormat:@"%lu-%d", (unsigned long)(worker + round) % 3, i];
                [cache setObject:@(i) forKey:key];
                if (i % 2) [keys addObject:key];
            }
            [cache removeObjectsForKeys:keys];
        }
    });
    NSInteger count = 0;
    for (int w = 0; w < 3; w++) for (int i = 0; i < 50; i++) {
        if ([cache containsObjectForKey:[NSString stringWithFormat:@"%d-%d", w, i]]) count++;
    }
    XCTAssertEqual([cache totalCount], count);
}

@end
