//
//  HJCommonCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <stdatomic.h>
#import <sys/stat.h>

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
    
    __weak HJCommonCache *weakCache = cache; // the test keeps it alive; the block must not
    [cache setObject:@"v" forKey:@"k" withBlock:^{
        [set fulfill];
        [weakCache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) {
            XCTAssertEqualObjects(object, @"v");
            [get fulfill];
        }];
        [weakCache containsObjectForKey:@"k" withBlock:^(NSString *key, BOOL has) {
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

#pragma mark - Reporting write failures

- (void)testStoreObjectReportsDiskFailures {
    NSString *path = [self pathNamed:@"c"];
    HJCommonCache *cache = [self cacheNamed:@"c"];
    cache.diskCache.errorLogsEnabled = NO;
    NSData *big = [self dataOfLength:100000 seed:1];
    XCTAssertTrue([cache storeObject:big forKey:@"k"]);
    XCTAssertEqualObjects([cache.diskCache objectForKey:@"k"], big);
    // the file of a large value cannot be written
    chmod([path stringByAppendingPathComponent:@"tmp"].fileSystemRepresentation, 0555);
    NSData *other = [self dataOfLength:100000 seed:2];
    XCTAssertFalse([cache storeObject:other forKey:@"k"]);
    XCTAssertEqualObjects([cache.memoryCache objectForKey:@"k"], other, @"memory has it in any case");
    XCTestExpectation *done = [self expectationWithDescription:@"async"];
    [cache storeObject:other forKey:@"k2" completion:^(BOOL stored) {
        XCTAssertFalse(stored);
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:5];
    chmod([path stringByAppendingPathComponent:@"tmp"].fileSystemRepresentation, 0755);
    XCTAssertFalse([cache storeObject:(id<NSCoding>)[NSObject new] forKey:@"x"], @"not archivable");
    XCTAssertTrue([cache storeObject:nil forKey:@"k"]);
    XCTAssertNil([cache objectForKey:@"k"]);
    // the old API still calls back
    XCTestExpectation *legacy = [self expectationWithDescription:@"legacy"];
    [cache setObject:big forKey:@"k4" withBlock:^{ [legacy fulfill]; }];
    [self waitForExpectations:@[legacy] timeout:5];
    XCTAssertEqualObjects([cache.diskCache objectForKey:@"k4"], big);
}

/// A sync store asked for while an async removeAll is queued is done after it, and waits for it to report.
- (void)testStoreObjectBehindAQueuedRemoveAll {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    for (int i = 0; i < 200; i++) [cache setObject:[self dataOfLength:2000 seed:(uint8_t)i] forKey:[NSString stringWithFormat:@"k%d", i]];
    [cache removeAllObjectsWithBlock:^{}];
    NSData *value = [self dataOfLength:100 seed:7];
    XCTAssertTrue([cache storeObject:value forKey:@"k1"]);
    XCTAssertEqualObjects([cache.diskCache objectForKey:@"k1"], value, @"on disk when it returns, not wiped by the removeAll");
    XCTAssertEqual(cache.diskCache.totalCount, 1);
}

#pragma mark - Memory / disk consistency

static id HJUnarchive(NSData *data) {
    NSKeyedUnarchiver *unarchiver = [[NSKeyedUnarchiver alloc] initForReadingFromData:data error:NULL];
    unarchiver.requiresSecureCoding = NO;
    return [unarchiver decodeTopLevelObjectForKey:NSKeyedArchiveRootObjectKey error:NULL];
}

static NSUInteger HJArchivedSize(id object) {
    return [NSKeyedArchiver archivedDataWithRootObject:object requiringSecureCoding:NO error:NULL].length;
}

/// The next disk read (unarchiving) of `cache` signals `reading` and waits for `go`; later ones run normally.
- (void)gateNextDiskReadOf:(HJCommonCache *)cache reading:(dispatch_semaphore_t)reading go:(dispatch_semaphore_t)go {
    __block atomic_bool armed = true;
    cache.diskCache.customUnarchiveBlock = ^id(NSData *data) {
        id object = HJUnarchive(data);
        if (atomic_exchange(&armed, false)) {
            dispatch_semaphore_signal(reading);
            dispatch_semaphore_wait(go, DISPATCH_TIME_FOREVER);
        }
        return object;
    };
}

- (HJCommonCache *)cacheWithOldValue:(NSString *)name {
    HJCommonCache *cache = [self cacheNamed:name];
    [cache setObject:@"old" forKey:@"k"];
    [cache.memoryCache removeAllObjects]; // e.g. evicted: the next get reads the disk
    return cache;
}

/// A sync get misses memory and reads "old" from disk; a set of "new" completes meanwhile.
/// The get must not put "old" back in memory over "new".
- (void)testSyncDiskReadDoesNotUndoAConcurrentSet {
    HJCommonCache *cache = [self cacheWithOldValue:@"c"];
    dispatch_semaphore_t reading = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0), done = dispatch_semaphore_create(0);
    [self gateNextDiskReadOf:cache reading:reading go:go];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        (void)[cache objectForKey:@"k"];
        dispatch_semaphore_signal(done);
    });
    XCTAssertEqual(dispatch_semaphore_wait(reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [cache setObject:@"new" forKey:@"k"];
    dispatch_semaphore_signal(go);
    XCTAssertEqual(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);

    XCTAssertEqualObjects([cache.memoryCache objectForKey:@"k"], @"new");
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"new");
}

- (void)testSyncDiskReadDoesNotUndoAConcurrentRemove {
    HJCommonCache *cache = [self cacheWithOldValue:@"c"];
    dispatch_semaphore_t reading = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0), done = dispatch_semaphore_create(0);
    [self gateNextDiskReadOf:cache reading:reading go:go];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        (void)[cache objectForKey:@"k"];
        dispatch_semaphore_signal(done);
    });
    XCTAssertEqual(dispatch_semaphore_wait(reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [cache removeObjectForKey:@"k"];
    dispatch_semaphore_signal(go);
    XCTAssertEqual(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);

    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"], @"a removed value came back in memory");
    XCTAssertNil([cache objectForKey:@"k"]);
}

- (void)testSyncDiskReadDoesNotUndoAConcurrentRemoveAll {
    HJCommonCache *cache = [self cacheWithOldValue:@"c"];
    dispatch_semaphore_t reading = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0), done = dispatch_semaphore_create(0);
    [self gateNextDiskReadOf:cache reading:reading go:go];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        (void)[cache objectForKey:@"k"];
        dispatch_semaphore_signal(done);
    });
    XCTAssertEqual(dispatch_semaphore_wait(reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [cache removeAllObjects];
    dispatch_semaphore_signal(go);
    XCTAssertEqual(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);

    XCTAssertEqual(cache.memoryCache.totalCount, (NSUInteger)0);
    XCTAssertNil([cache objectForKey:@"k"]);
}

- (void)testAsyncDiskReadDoesNotUndoAConcurrentRemove {
    HJCommonCache *cache = [self cacheWithOldValue:@"c"];
    dispatch_semaphore_t reading = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextDiskReadOf:cache reading:reading go:go];
    XCTestExpectation *done = [self expectationWithDescription:@"get"];
    [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) { [done fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [cache removeObjectForKey:@"k"];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[done] timeout:5];

    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"], @"a removed value came back in memory");
    XCTAssertNil([cache objectForKey:@"k"]);
}

- (void)testAsyncDiskReadDoesNotUndoAConcurrentSet {
    HJCommonCache *cache = [self cacheWithOldValue:@"c"];
    dispatch_semaphore_t reading = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextDiskReadOf:cache reading:reading go:go];
    XCTestExpectation *done = [self expectationWithDescription:@"get"];
    [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) { [done fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [cache setObject:@"new" forKey:@"k"];
    [cache.memoryCache removeAllObjects]; // evicted again before the read completes
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[done] timeout:5];

    XCTAssertFalse([[cache.memoryCache objectForKey:@"k"] isEqual:@"old"], @"a stale value went to memory");
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"new");
}

/// A read that misses memory while an async set has not reached the disk yet must not cache the old disk value:
/// once the set completes, memory would keep "old" while the disk has "new".
- (void)testReadDuringAnInProgressAsyncSetIsNotCached {
    HJCommonCache *cache = [self cacheWithOldValue:@"c"];
    dispatch_semaphore_t archiving = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    __block atomic_bool armed = true;
    cache.diskCache.customArchiveBlock = ^NSData *(id object) {
        if (atomic_exchange(&armed, false)) {
            dispatch_semaphore_signal(archiving);
            dispatch_semaphore_wait(go, DISPATCH_TIME_FOREVER);
        }
        return [NSKeyedArchiver archivedDataWithRootObject:object requiringSecureCoding:NO error:NULL];
    };
    cache.diskCache.customUnarchiveBlock = ^id(NSData *data) { return HJUnarchive(data); };
    XCTestExpectation *stored = [self expectationWithDescription:@"set"];
    [cache setObject:@"new" forKey:@"k" withBlock:^{ [stored fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(archiving, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [cache.memoryCache removeAllObjects]; // evicted while the set is in progress
    (void)[cache objectForKey:@"k"];      // reads "old" from disk
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[stored] timeout:5];

    XCTAssertFalse([[cache.memoryCache objectForKey:@"k"] isEqual:@"old"], @"memory kept the value the set replaced");
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"new");
}

/// Random concurrent sets, removes, evictions and reads; once quiet, memory never holds anything but the disk value.
- (void)testMemoryMatchesDiskAfterConcurrentAccess {
    HJCommonCache *cache = [self cacheNamed:@"stress"];
    cache.diskCache.customUnarchiveBlock = ^id(NSData *data) {
        usleep(20); // widens the window between the disk read and the memory update
        return HJUnarchive(data);
    };
    const int keyCount = 8;
    __block atomic_int counter = 0;
    dispatch_group_t group = dispatch_group_create();
    for (int t = 0; t < 6; t++) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (int i = 0; i < 1500; i++) @autoreleasepool {
                NSString *key = [NSString stringWithFormat:@"k%u", arc4random_uniform(keyCount)];
                switch (arc4random_uniform(8)) {
                    case 0: case 1: [cache setObject:@(atomic_fetch_add(&counter, 1)) forKey:key]; break;
                    case 2: [cache removeObjectForKey:key]; break;
                    case 3: [cache.memoryCache removeObjectForKey:key]; break; // eviction
                    default: (void)[cache objectForKey:key]; break;
                }
            }
        });
    }
    XCTAssertEqual(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC)), 0);
    int mismatches = 0;
    for (int k = 0; k < keyCount; k++) {
        NSString *key = [NSString stringWithFormat:@"k%d", k];
        id memory = [cache.memoryCache objectForKey:key];
        id disk = [cache.diskCache objectForKey:key];
        if (memory && ![memory isEqual:disk]) mismatches++;
    }
    XCTAssertEqual(mismatches, 0, @"memory holds a value the disk no longer has");
}

#pragma mark - Memory cost

- (void)testSetAndDiskReadGiveMemoryTheStoredSizeAsCost {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    NSData *value = [self dataOfLength:5000 seed:3];
    NSUInteger size = HJArchivedSize(value);
    [cache setObject:value forKey:@"k"];
    XCTAssertEqual(cache.memoryCache.totalCost, size);

    [cache.memoryCache removeAllObjects];
    XCTAssertEqualObjects([cache objectForKey:@"k"], value);
    XCTAssertEqual(cache.memoryCache.totalCost, size);

    [cache.memoryCache removeAllObjects];
    XCTestExpectation *got = [self expectationWithDescription:@"get"];
    [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) { [got fulfill]; }];
    [self waitForExpectations:@[got] timeout:5];
    XCTAssertEqual(cache.memoryCache.totalCost, size);
}

- (void)testAsyncSetGetsItsCostOnceStored {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    NSData *value = [self dataOfLength:5000 seed:4];
    XCTestExpectation *stored = [self expectationWithDescription:@"set"];
    [cache setObject:value forKey:@"k" withBlock:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:5];
    XCTAssertEqual(cache.memoryCache.totalCost, HJArchivedSize(value));
    XCTAssertTrue(cache.memoryCache.totalCount == 1);
}

- (void)testMemoryCostLimitAppliesToCommonCacheEntries {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    NSUInteger size = HJArchivedSize([self dataOfLength:10000 seed:0]);
    for (int i = 0; i < 20; i++) [cache setObject:[self dataOfLength:10000 seed:(uint8_t)i] forKey:[NSString stringWithFormat:@"k%d", i]];
    [cache.memoryCache removeAllObjects];
    cache.memoryCache.costLimit = 3 * size;
    for (int i = 0; i < 20; i++) {
        NSString *key = [NSString stringWithFormat:@"k%d", i];
        XCTAssertNotNil([cache objectForKey:key]);
    }
    // the memory cache trims to its cost limit in the background
    XCTAssertTrue([self waitUntil:^BOOL{ return cache.memoryCache.totalCost <= 3 * size; } timeout:5],
                  @"totalCost %lu, count %lu", (unsigned long)cache.memoryCache.totalCost, (unsigned long)cache.memoryCache.totalCount);
    XCTAssertLessThanOrEqual(cache.memoryCache.totalCount, (NSUInteger)3);
}

#pragma mark - Concurrent async reads of one key

- (void)testConcurrentAsyncReadsOfOneKeyShareOneDiskRead {
    HJCommonCache *cache = [self cacheWithOldValue:@"c"];
    dispatch_semaphore_t reading = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    __block atomic_int unarchived = 0;
    __block atomic_bool armed = true;
    cache.diskCache.customUnarchiveBlock = ^id(NSData *data) {
        atomic_fetch_add(&unarchived, 1);
        id object = HJUnarchive(data);
        if (atomic_exchange(&armed, false)) {
            dispatch_semaphore_signal(reading);
            dispatch_semaphore_wait(go, DISPATCH_TIME_FOREVER);
        }
        return object;
    };
    const int n = 50;
    NSMutableArray *expectations = [NSMutableArray array];
    NSMutableArray *results = [NSMutableArray array];
    [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) {
        @synchronized (results) { [results addObject:(id)object ?: NSNull.null]; }
    }];
    XCTAssertEqual(dispatch_semaphore_wait(reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    for (int i = 1; i < n; i++) {
        XCTestExpectation *e = [self expectationWithDescription:[NSString stringWithFormat:@"%d", i]];
        [expectations addObject:e];
        [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) {
            @synchronized (results) { [results addObject:(id)object ?: NSNull.null]; }
            [e fulfill];
        }];
    }
    dispatch_semaphore_signal(go);
    [self waitForExpectations:expectations timeout:5];
    XCTAssertTrue([self waitUntil:^BOOL{ @synchronized (results) { return results.count == n; } } timeout:5]);
    for (id result in results) XCTAssertEqualObjects(result, @"old");
    XCTAssertEqual(atomic_load(&unarchived), 1, @"one disk read for all the requests");
}

/// A request made after a remove completed must not join a read that started before it.
- (void)testAsyncReadAfterARemoveDoesNotJoinAnOlderRead {
    HJCommonCache *cache = [self cacheWithOldValue:@"c"];
    dispatch_semaphore_t reading = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextDiskReadOf:cache reading:reading go:go];
    XCTestExpectation *first = [self expectationWithDescription:@"first"];
    [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) { [first fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [cache removeObjectForKey:@"k"];
    XCTestExpectation *second = [self expectationWithDescription:@"second"];
    [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) {
        XCTAssertNil(object, @"got the value of a read that started before the remove");
        [second fulfill];
    }];
    [self waitForExpectations:@[second] timeout:5]; // does not wait for the gated read
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[first] timeout:5];
}

- (void)testConcurrentAsyncReadsFromManyThreads {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    for (int k = 0; k < 4; k++) [cache setObject:@(k) forKey:[NSString stringWithFormat:@"k%d", k]];
    for (int round = 0; round < 20; round++) {
        [cache.memoryCache removeAllObjects];
        const int n = 200;
        __block atomic_int calls = 0, wrong = 0;
        dispatch_group_t group = dispatch_group_create();
        for (int t = 0; t < 8; t++) {
            dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                for (int i = 0; i < n / 8; i++) {
                    int k = (t + i) % 4;
                    dispatch_group_enter(group);
                    [cache objectForKey:[NSString stringWithFormat:@"k%d", k] withBlock:^(NSString *key, id<NSCoding> object) {
                        if (![(id)object isEqual:@(k)]) atomic_fetch_add(&wrong, 1);
                        atomic_fetch_add(&calls, 1);
                        dispatch_group_leave(group);
                    }];
                }
            });
        }
        XCTAssertEqual(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)), 0);
        XCTAssertEqual(atomic_load(&calls), n, @"every block is called once");
        XCTAssertEqual(atomic_load(&wrong), 0);
    }
}

#pragma mark - Order of sync and async writes of one key

/// The next archive call (customArchiveBlock) signals `started` and waits for `go`. An async write archives in its
/// block on the disk queue, so this holds the disk queue (writes are barriers) until `go`.
- (void)gateNextArchiveOf:(HJCommonCache *)cache started:(dispatch_semaphore_t)started go:(dispatch_semaphore_t)go {
    __block atomic_bool armed = true;
    cache.diskCache.customArchiveBlock = ^NSData *(id object) {
        if (atomic_exchange(&armed, false)) {
            dispatch_semaphore_signal(started);
            dispatch_semaphore_wait(go, DISPATCH_TIME_FOREVER);
        }
        return [NSKeyedArchiver archivedDataWithRootObject:object requiringSecureCoding:NO error:NULL];
    };
}

- (void)assertAsyncSetCostAfterRemovingAnotherKeyOnSameStripe:(BOOL)sameStripe {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    NSData *value = [self dataOfLength:5000 seed:4];
    NSString *key = @"async-set", *other = nil;
    for (NSUInteger i = 0; i < 4096; ++i) {
        NSString *candidate = [NSString stringWithFormat:@"remove-%lu", (unsigned long)i];
        if ((((key.hash ^ candidate.hash) & 63) == 0) == sameStripe) {
            other = candidate;
            break;
        }
    }
    XCTAssertNotNil(other);
    if (!other) return;

    dispatch_semaphore_t started = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:cache started:started go:go];
    XCTestExpectation *stored = [self expectationWithDescription:@"set"];
    [cache setObject:value forKey:key withBlock:^{ [stored fulfill]; }];
    long reached = dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    XCTAssertEqual(reached, 0L);
    if (reached == 0) [cache removeObjectForKey:other];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[stored] timeout:5];

    XCTAssertEqualObjects([cache.diskCache objectForKey:key], value);
    XCTAssertEqualObjects([cache.memoryCache objectForKey:key], value);
    XCTAssertEqual(cache.memoryCache.totalCount, (NSUInteger)1);
    XCTAssertEqual(cache.memoryCache.totalCost, HJArchivedSize(value));
}

- (void)testAsyncSetKeepsCostAfterRemovingAnotherKeyOnSameStripe {
    [self assertAsyncSetCostAfterRemovingAnotherKeyOnSameStripe:YES];
}

- (void)testAsyncSetKeepsCostAfterRemovingAnotherKeyOnDifferentStripe {
    [self assertAsyncSetCostAfterRemovingAnotherKeyOnSameStripe:NO];
}

- (void)assertAsyncSetDoesNotChargeEvictedEntryWithReplacement:(BOOL)replace {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    NSData *value = [self dataOfLength:5000 seed:4];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:cache started:started go:go];
    XCTestExpectation *stored = [self expectationWithDescription:@"set"];
    [cache setObject:value forKey:@"k" withBlock:^{ [stored fulfill]; }];
    long reached = dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    XCTAssertEqual(reached, 0L);
    if (reached == 0) {
        [cache.memoryCache removeObjectForKey:@"k"];
        if (replace) [cache.memoryCache setObject:value forKey:@"k" withCost:7];
    }
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[stored] timeout:5];

    XCTAssertEqualObjects([cache.diskCache objectForKey:@"k"], value);
    XCTAssertEqualObjects([cache.memoryCache objectForKey:@"k"], (replace ? value : nil));
    XCTAssertEqual(cache.memoryCache.totalCost, (NSUInteger)(replace ? 7 : 0));
}

- (void)testAsyncSetCostDoesNotResurrectEvictedEntry {
    [self assertAsyncSetDoesNotChargeEvictedEntryWithReplacement:NO];
}

- (void)testAsyncSetCostDoesNotChargeReplacementReusingSameObject {
    [self assertAsyncSetDoesNotChargeEvictedEntryWithReplacement:YES];
}

/// Waits until every write queued on the disk queue so far is done (a sync write asked for while an async removeAll
/// is queued does its disk change there, behind the removeAll).
- (void)drainDiskQueueOf:(HJCommonCache *)cache {
    XCTestExpectation *drained = [self expectationWithDescription:@"drained"];
    [cache.diskCache containsObjectForKey:@"" withBlock:^(NSString *key, BOOL contains) { [drained fulfill]; }];
    [self waitForExpectations:@[drained] timeout:5];
}

- (void)assertMemoryAndDiskOf:(HJCommonCache *)cache key:(NSString *)key equal:(nullable id)expected {
    id memory = [cache.memoryCache objectForKey:key];
    id disk = [cache.diskCache objectForKey:key];
    if (memory) XCTAssertEqualObjects(memory, expected, @"memory");
    XCTAssertEqualObjects(disk, expected, @"disk");
    XCTAssertEqualObjects([cache objectForKey:key], expected, @"cache");
}

- (void)testSyncSetAfterAPendingAsyncSetWins {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:cache started:started go:go];
    XCTestExpectation *done = [self expectationWithDescription:@"async set"];
    [cache setObject:@"A" forKey:@"k" withBlock:^{ [done fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [cache setObject:@"B" forKey:@"k"]; // asked for later: must win
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[done] timeout:5];
    [self assertMemoryAndDiskOf:cache key:@"k" equal:@"B"];
}

- (void)testSyncRemoveAfterAPendingAsyncSetWins {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:cache started:started go:go];
    XCTestExpectation *done = [self expectationWithDescription:@"async set"];
    [cache setObject:@"A" forKey:@"k" withBlock:^{ [done fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [cache removeObjectForKey:@"k"];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[done] timeout:5];
    [self assertMemoryAndDiskOf:cache key:@"k" equal:nil];
}

- (void)testSyncRemoveAllAfterAPendingAsyncSetWins {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:cache started:started go:go];
    XCTestExpectation *done = [self expectationWithDescription:@"async set"];
    [cache setObject:@"A" forKey:@"k" withBlock:^{ [done fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [cache removeAllObjects];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[done] timeout:5];
    [self assertMemoryAndDiskOf:cache key:@"k" equal:nil];
}

/// An async remove queued behind another write, then a sync set of the same key: the set was asked for later.
- (void)testSyncSetAfterAPendingAsyncRemoveWins {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    [cache setObject:@"old" forKey:@"k"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:cache started:started go:go];
    XCTestExpectation *held = [self expectationWithDescription:@"holding write"];
    [cache setObject:@"x" forKey:@"other" withBlock:^{ [held fulfill]; }]; // holds the disk queue
    XCTAssertEqual(dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    XCTestExpectation *removed = [self expectationWithDescription:@"async remove"];
    [cache removeObjectForKey:@"k" withBlock:^(NSString *key) { [removed fulfill]; }];
    [cache setObject:@"B" forKey:@"k"];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[held, removed] timeout:5];
    [self assertMemoryAndDiskOf:cache key:@"k" equal:@"B"];
}

- (void)testSyncSetAfterAPendingAsyncRemoveAllWins {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    [cache setObject:@"old" forKey:@"k"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:cache started:started go:go];
    XCTestExpectation *held = [self expectationWithDescription:@"holding write"];
    [cache setObject:@"x" forKey:@"other" withBlock:^{ [held fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    XCTestExpectation *cleared = [self expectationWithDescription:@"async removeAll"];
    [cache removeAllObjectsWithBlock:^{ [cleared fulfill]; }];
    [cache setObject:@"B" forKey:@"k"];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[held, cleared] timeout:5];
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"B", @"visible right away through the cache");
    [self drainDiskQueueOf:cache];
    [self assertMemoryAndDiskOf:cache key:@"k" equal:@"B"];
    [self assertMemoryAndDiskOf:cache key:@"other" equal:nil]; // written before the removeAll
}

- (void)testSyncSetAfterAPendingAsyncRemoveAllWithProgressWins {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    for (int i = 0; i < 40; i++) [cache setObject:@(i) forKey:[NSString stringWithFormat:@"k%d", i]];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:cache started:started go:go];
    XCTestExpectation *held = [self expectationWithDescription:@"holding write"];
    [cache setObject:@"x" forKey:@"other" withBlock:^{ [held fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(started, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    XCTestExpectation *cleared = [self expectationWithDescription:@"async removeAll"];
    __block atomic_int lastRemoved = 0;
    [cache removeAllObjectsWithProgressBlock:^(int removedCount, int totalCount) { atomic_store(&lastRemoved, removedCount); }
                                    endBlock:^(BOOL error) { XCTAssertFalse(error); [cleared fulfill]; }];
    [cache setObject:@"B" forKey:@"k3"];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[held, cleared] timeout:5];
    XCTAssertGreaterThan(atomic_load(&lastRemoved), 0, @"progress was reported before the end");
    [self drainDiskQueueOf:cache];
    [self assertMemoryAndDiskOf:cache key:@"k3" equal:@"B"];
    XCTAssertEqual([cache.diskCache totalCount], 1);
}

/// A sync write from a callback that runs on the disk queue, while more async writes are queued, must not deadlock.
- (void)testSyncWritesFromCallbacksWithQueuedAsyncWrites {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    done.expectedFulfillmentCount = 3;
    __weak HJCommonCache *weakCache = cache;
    [cache setObject:@"A" forKey:@"k" withBlock:^{
        [weakCache setObject:@"B" forKey:@"k"];
        [weakCache removeObjectForKey:@"j"];
        [done fulfill];
    }];
    [cache removeAllObjectsWithBlock:^{
        [weakCache setObject:@"C" forKey:@"k"];
        [done fulfill];
    }];
    [cache setObject:@"D" forKey:@"j" withBlock:^{ [done fulfill]; }];
    [self waitForExpectations:@[done] timeout:10];
    [self drainDiskQueueOf:cache];
    // Asked for in this order: set k=A, removeAll, set j=D (all three right away), then from A's callback set k=B and
    // remove j, then from the removeAll callback set k=C. The last write of each key wins: k = C, j = nil.
    [self assertMemoryAndDiskOf:cache key:@"k" equal:@"C"];
    [self assertMemoryAndDiskOf:cache key:@"j" equal:nil];
}

/// Random sync and async writes of a few keys; once everything completed, memory and disk agree with the last
/// write asked for (tracked per key).
- (void)testMixedSyncAndAsyncWritesEndWithTheLastOne {
    HJCommonCache *cache = [self cacheNamed:@"mixed"];
    const int keyCount = 4;
    NSMutableDictionary *last = [NSMutableDictionary dictionary];
    NSLock *lastLock = [NSLock new];
    dispatch_group_t group = dispatch_group_create();
    for (int t = 0; t < 4; t++) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (int i = 0; i < 300; i++) @autoreleasepool {
                NSString *key = [NSString stringWithFormat:@"k%u", arc4random_uniform(keyCount)];
                NSString *value = [NSString stringWithFormat:@"%d-%d", t, i];
                uint32_t op = arc4random_uniform(4);
                // the lock makes "the order asked for" well defined across threads
                [lastLock lock];
                switch (op) {
                    case 0: [cache setObject:value forKey:key]; last[key] = value; break;
                    case 1: {
                        dispatch_group_enter(group);
                        [cache setObject:value forKey:key withBlock:^{ dispatch_group_leave(group); }];
                        last[key] = value;
                    } break;
                    case 2: [cache removeObjectForKey:key]; [last removeObjectForKey:key]; break;
                    default: {
                        dispatch_group_enter(group);
                        [cache removeObjectForKey:key withBlock:^(NSString *k) { dispatch_group_leave(group); }];
                        [last removeObjectForKey:key];
                    } break;
                }
                [lastLock unlock];
            }
        });
    }
    XCTAssertEqual(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC)), 0);
    [self drainDiskQueueOf:cache];
    for (int k = 0; k < keyCount; k++) {
        NSString *key = [NSString stringWithFormat:@"k%d", k];
        [self assertMemoryAndDiskOf:cache key:key equal:last[key]];
    }
}

@end
