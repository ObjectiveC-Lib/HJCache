//
//  HJCommonCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <stdatomic.h>
#import <sqlite3.h>
#import <sys/stat.h>
#import <objc/runtime.h>

@interface HJCommonCacheSubclass : HJCommonCache
@end
@implementation HJCommonCacheSubclass
@end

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

- (void)testDisplacedValuesCanReenterAWriteOnTheSameKey {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    cache.memoryCache.releaseAsynchronously = NO;
    __weak HJCommonCache *weakCache = cache;
    for (NSNumber *removing in @[@NO, @YES]) {
        @autoreleasepool {
            HJCacheDeallocProbe *probe = [HJCacheDeallocProbe new];
            probe.onDealloc = ^{ [weakCache setObject:@"from dealloc" forKey:@"k"]; };
            [cache.memoryCache setObject:probe forKey:@"k"];
        }
        if (removing.boolValue) [cache removeObjectForKey:@"k"];
        else [cache setObject:@"replacement" forKey:@"k"];
        XCTAssertEqualObjects([cache.memoryCache objectForKey:@"k"], @"from dealloc");
        XCTAssertEqualObjects([cache.diskCache objectForKey:@"k"], @"from dealloc");
    }
}

- (void)testRemovalClearsBothLayers {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    [cache setObject:@"value" forKey:@"k"];
    
    [cache removeObjectForKey:@"k"];
    
    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"]);
    XCTAssertFalse([cache.diskCache containsObjectForKey:@"k"]);
}

- (void)testClearPreservesWritesFromSynchronousDealloc {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    cache.memoryCache.releaseAsynchronously = NO;
    __weak HJCommonCache *weakCache = cache;
    for (int mode = 0; mode < 3; mode++) {
        __block BOOL stored = NO;
        @autoreleasepool {
            HJCacheDeallocProbe *probe = [HJCacheDeallocProbe new];
            probe.onDealloc = ^{ stored = [weakCache storeObject:@"new" forKey:@"k"]; };
            [cache.memoryCache setObject:probe forKey:@"old"];
        }
        if (mode == 0) {
            [cache removeAllObjects];
        } else {
            XCTestExpectation *done = [self expectationWithDescription:@"cleared"];
            if (mode == 1) {
                [cache removeAllObjectsWithBlock:^{ [done fulfill]; }];
            } else {
                [cache removeAllObjectsWithProgressBlock:nil endBlock:^(BOOL error) {
                    XCTAssertFalse(error);
                    [done fulfill];
                }];
            }
            [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
        }
        XCTAssertTrue(stored);
        XCTAssertEqualObjects([cache.memoryCache objectForKey:@"k"], @"new");
        XCTAssertEqualObjects([cache.diskCache objectForKey:@"k"], @"new");
    }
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
    [self waitForExpectations:@[set, get, contains] timeout:kHJTestHangTimeout];
    
    [cache removeObjectForKey:@"k" withBlock:^(NSString *key) { [remove fulfill]; }];
    [self waitForExpectations:@[remove] timeout:kHJTestHangTimeout];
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
    
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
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
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    chmod([path stringByAppendingPathComponent:@"tmp"].fileSystemRepresentation, 0755);
    XCTAssertFalse([cache storeObject:(id<NSCoding>)[NSObject new] forKey:@"x"], @"not archivable");
    XCTAssertTrue([cache storeObject:nil forKey:@"k"]);
    XCTAssertNil([cache objectForKey:@"k"]);
    // the old API still calls back
    XCTestExpectation *legacy = [self expectationWithDescription:@"legacy"];
    [cache setObject:big forKey:@"k4" withBlock:^{ [legacy fulfill]; }];
    [self waitForExpectations:@[legacy] timeout:kHJTestHangTimeout];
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
    XCTAssertEqual(dispatch_semaphore_wait(reading, HJTestHangDeadline()), 0);
    [cache setObject:@"new" forKey:@"k"];
    dispatch_semaphore_signal(go);
    XCTAssertEqual(dispatch_semaphore_wait(done, HJTestHangDeadline()), 0);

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
    XCTAssertEqual(dispatch_semaphore_wait(reading, HJTestHangDeadline()), 0);
    [cache removeObjectForKey:@"k"];
    dispatch_semaphore_signal(go);
    XCTAssertEqual(dispatch_semaphore_wait(done, HJTestHangDeadline()), 0);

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
    XCTAssertEqual(dispatch_semaphore_wait(reading, HJTestHangDeadline()), 0);
    [cache removeAllObjects];
    dispatch_semaphore_signal(go);
    XCTAssertEqual(dispatch_semaphore_wait(done, HJTestHangDeadline()), 0);

    XCTAssertEqual(cache.memoryCache.totalCount, (NSUInteger)0);
    XCTAssertNil([cache objectForKey:@"k"]);
}

- (void)testAsyncDiskReadDoesNotUndoAConcurrentRemove {
    HJCommonCache *cache = [self cacheWithOldValue:@"c"];
    dispatch_semaphore_t reading = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextDiskReadOf:cache reading:reading go:go];
    XCTestExpectation *done = [self expectationWithDescription:@"get"];
    [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) { [done fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(reading, HJTestHangDeadline()), 0);
    [cache removeObjectForKey:@"k"];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];

    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"], @"a removed value came back in memory");
    XCTAssertNil([cache objectForKey:@"k"]);
}

- (void)testAsyncDiskReadDoesNotUndoAConcurrentSet {
    HJCommonCache *cache = [self cacheWithOldValue:@"c"];
    dispatch_semaphore_t reading = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextDiskReadOf:cache reading:reading go:go];
    XCTestExpectation *done = [self expectationWithDescription:@"get"];
    [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) { [done fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(reading, HJTestHangDeadline()), 0);
    [cache setObject:@"new" forKey:@"k"];
    [cache.memoryCache removeAllObjects]; // evicted again before the read completes
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];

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
    XCTAssertEqual(dispatch_semaphore_wait(archiving, HJTestHangDeadline()), 0);
    [cache.memoryCache removeAllObjects]; // evicted while the set is in progress
    (void)[cache objectForKey:@"k"];      // reads "old" from disk
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];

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
    XCTAssertEqual(dispatch_group_wait(group, HJTestHangDeadline()), 0);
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
    [self waitForExpectations:@[got] timeout:kHJTestHangTimeout];
    XCTAssertEqual(cache.memoryCache.totalCost, size);
}

- (void)testAsyncSetGetsItsCostBeforeCompletion {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    NSData *value = [self dataOfLength:5000 seed:4];
    NSUInteger expectedCost = HJArchivedSize(value);
    HJMemoryCache *memoryCache = cache.memoryCache;
    XCTestExpectation *stored = [self expectationWithDescription:@"set"];
    [cache setObject:value forKey:@"k" withBlock:^{
        XCTAssertEqual(memoryCache.totalCost, expectedCost);
        XCTAssertEqual(memoryCache.totalCount, 1u);
        [stored fulfill];
    }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
}

- (void)testMemoryCostLimitAppliesToCommonCacheEntries {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    NSUInteger size = HJArchivedSize([self dataOfLength:10000 seed:0]);
    for (int i = 0; i < 20; i++) [cache setObject:[self dataOfLength:10000 seed:(uint8_t)i] forKey:[NSString stringWithFormat:@"k%d", i]];
    [cache.memoryCache removeAllObjects];
    cache.memoryCache.autoTrimInterval = 0; // only the trim after a write can do it
    cache.memoryCache.costLimit = 3 * size;
    for (int i = 0; i < 20; i++) {
        NSString *key = [NSString stringWithFormat:@"k%d", i];
        XCTAssertNotNil([cache objectForKey:key]);
    }
    // the memory cache trims to its cost limit in the background
    XCTAssertTrue([self waitUntil:^BOOL{ return cache.memoryCache.totalCost <= 3 * size; } timeout:kHJTestHangTimeout],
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
    XCTAssertEqual(dispatch_semaphore_wait(reading, HJTestHangDeadline()), 0);
    for (int i = 1; i < n; i++) {
        XCTestExpectation *e = [self expectationWithDescription:[NSString stringWithFormat:@"%d", i]];
        [expectations addObject:e];
        [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) {
            @synchronized (results) { [results addObject:(id)object ?: NSNull.null]; }
            [e fulfill];
        }];
    }
    dispatch_semaphore_signal(go);
    [self waitForExpectations:expectations timeout:kHJTestHangTimeout];
    XCTAssertTrue([self waitUntil:^BOOL{ @synchronized (results) { return results.count == n; } } timeout:kHJTestHangTimeout]);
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
    XCTAssertEqual(dispatch_semaphore_wait(reading, HJTestHangDeadline()), 0);
    [cache removeObjectForKey:@"k"];
    XCTestExpectation *second = [self expectationWithDescription:@"second"];
    [cache objectForKey:@"k" withBlock:^(NSString *key, id<NSCoding> object) {
        XCTAssertNil(object, @"got the value of a read that started before the remove");
        [second fulfill];
    }];
    [self waitForExpectations:@[second] timeout:kHJTestHangTimeout]; // does not wait for the gated read
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[first] timeout:kHJTestHangTimeout];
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
        XCTAssertEqual(dispatch_group_wait(group, HJTestHangDeadline()), 0);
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
    long reached = dispatch_semaphore_wait(started, HJTestHangDeadline());
    XCTAssertEqual(reached, 0L);
    if (reached == 0) [cache removeObjectForKey:other];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];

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
    long reached = dispatch_semaphore_wait(started, HJTestHangDeadline());
    XCTAssertEqual(reached, 0L);
    if (reached == 0) {
        [cache.memoryCache removeObjectForKey:@"k"];
        if (replace) [cache.memoryCache setObject:value forKey:@"k" withCost:7];
    }
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];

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
    [self waitForExpectations:@[drained] timeout:kHJTestHangTimeout];
}

- (void)assertMemoryAndDiskOf:(HJCommonCache *)cache key:(NSString *)key equal:(nullable id)expected {
    id memory = [cache.memoryCache objectForKey:key];
    id disk = [cache.diskCache objectForKey:key];
    if (memory) XCTAssertEqualObjects(memory, expected, @"memory");
    XCTAssertEqualObjects(disk, expected, @"disk");
    XCTAssertEqualObjects([cache objectForKey:key], expected, @"cache");
}

- (void)testAsyncWriteUsesTheKeyAtSubmission {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    [cache setObject:@"existing" forKey:@"other"];
    NSMutableString *key = [@"original" mutableCopy];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:cache started:started go:go];
    [cache setObject:@"incoming" forKey:key withBlock:nil];
    XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
    [key setString:@"other"];
    dispatch_semaphore_signal(go);
    [self drainDiskQueueOf:cache];
    [self assertMemoryAndDiskOf:cache key:@"original" equal:@"incoming"];
    [self assertMemoryAndDiskOf:cache key:@"other" equal:@"existing"];
    [cache.memoryCache removeAllObjects];
    XCTAssertEqualObjects([cache objectForKey:@"original"], @"incoming");
    XCTAssertTrue([cache.memoryCache containsObjectForKey:@"original"]);
}

- (void)testAsyncReadAndBatchRemovalSnapshotMutableKeys {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    [cache.diskCache setObject:@"first" forKey:@"a"];
    [cache.diskCache setObject:@"second" forKey:@"b"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:cache started:started go:go];
    [cache setObject:@"hold" forKey:@"hold" withBlock:nil];
    XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
    NSMutableString *key = [@"a" mutableCopy];
    XCTestExpectation *read = [self expectationWithDescription:@"read"];
    [cache objectForKey:key withBlock:^(NSString *returnedKey, id object) {
        XCTAssertEqualObjects(returnedKey, @"a");
        XCTAssertEqualObjects(object, @"first");
        [read fulfill];
    }];
    [cache.diskCache removeObjectsForKeys:@[key] withBlock:nil];
    [key setString:@"b"];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[read] timeout:kHJTestHangTimeout];
    [self drainDiskQueueOf:cache];
    XCTAssertFalse([cache.diskCache containsObjectForKey:@"a"]);
    XCTAssertEqualObjects([cache.diskCache objectForKey:@"b"], @"second");
}

- (void)testFilenameProviderCanRemoveTheKeyOrClearDuringAWrite {
    for (NSNumber *async in @[@NO, @YES]) {
        HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:async.stringValue] threshold:1];
        __weak HJCommonCache *weakCache = cache;
        XCTestExpectation *entered = [self expectationWithDescription:@"filename"];
        XCTestExpectation *done = [self expectationWithDescription:@"write completed"];
        cache.diskCache.customFileNameBlock = ^NSString *(NSString *key) {
            [entered fulfill];
            if (async.boolValue) [weakCache removeAllObjects];
            else [weakCache removeObjectForKey:key];
            return @"entry.bin";
        };
        void (^completion)(BOOL) = ^(BOOL ok) {
            XCTAssertTrue(ok, @"a later removal superseded the write");
            [done fulfill];
        };
        if (async.boolValue) {
            [cache storeObject:@"value" forKey:@"k" completion:completion];
        } else {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                completion([cache storeObject:@"value" forKey:@"k"]);
            });
        }
        [self waitForExpectations:@[entered, done] timeout:kHJTestHangTimeout];
        XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"]);
        XCTAssertFalse([cache.diskCache containsObjectForKey:@"k"]);
    }
}

- (void)testFallbackPreservesArchivedBytesAndExtendedData {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    NSMutableData *scratch = [NSMutableData data];
    NSData *first = [self dataOfLength:128 seed:1];
    NSData *second = [self dataOfLength:256 seed:2];
    NSData *metadata = [self dataOfLength:16 seed:3];
    NSMutableData *extended = [metadata mutableCopy];
    [HJDiskCache setExtendedData:extended toObject:first];
    dispatch_semaphore_t go = dispatch_semaphore_create(0);
    cache.diskCache.customArchiveBlock = ^NSData *(NSData *value) {
        [scratch setData:value];
        if ([value isEqual:second]) {
            [extended setLength:0];
            return nil;
        }
        dispatch_semaphore_wait(go, HJTestGateDeadline());
        return scratch;
    };
    cache.diskCache.customUnarchiveBlock = ^id(NSData *data) { return data; };
    XCTestExpectation *done = [self expectationWithDescription:@"both results"];
    done.expectedFulfillmentCount = 2;
    [cache storeObject:first forKey:@"k" completion:^(BOOL ok) {
        XCTAssertTrue(ok);
        [done fulfill];
    }];
    [cache storeObject:second forKey:@"k" completion:^(BOOL ok) {
        XCTAssertFalse(ok);
        [done fulfill];
    }];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    NSData *stored = (NSData *)[cache.diskCache objectForKey:@"k"];
    XCTAssertEqualObjects(stored, first);
    XCTAssertEqualObjects([HJDiskCache getExtendedDataFromObject:stored], metadata);
}

/// Writes of one key queued behind each other: only the last one changes the disk.
- (void)testQueuedWritesOfOneKeyChangeTheDiskOnce {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), proceed = dispatch_semaphore_create(0);
    cache.diskCache.customArchiveBlock = ^NSData *(id object) {
        if ([object isEqual:@0]) {
            dispatch_semaphore_signal(started);
            dispatch_semaphore_wait(proceed, HJTestGateDeadline());
        }
        return [NSKeyedArchiver archivedDataWithRootObject:object requiringSecureCoding:NO error:nil];
    };
    SEL selector = NSSelectorFromString(@"_storeArchivedValue:extendedData:forKey:filename:");
    Method method = class_getInstanceMethod([HJDiskCache class], selector);
    XCTAssertTrue(method != NULL);
    BOOL (*original)(id, SEL, NSData *, NSData *, NSString *, NSString *) = (void *)method_getImplementation(method);
    __block atomic_int writes = 0;
    IMP counting = imp_implementationWithBlock(^BOOL(id me, NSData *value, NSData *extended, NSString *key, NSString *filename) {
        if ([key isEqualToString:@"key"]) atomic_fetch_add(&writes, 1);
        return original(me, selector, value, extended, key, filename);
    });
    IMP previous = method_setImplementation(method, counting);
    XCTestExpectation *done = [self expectationWithDescription:@"writes"];
    done.expectedFulfillmentCount = 50;
    for (int i = 0; i < 50; i++) {
        [cache storeObject:@(i) forKey:@"key" completion:^(BOOL stored) {
            XCTAssertTrue(stored);
            [done fulfill];
        }];
        if (i == 0) XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
    }
    dispatch_semaphore_signal(proceed);
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    method_setImplementation(method, previous);
    XCTAssertEqual(atomic_load(&writes), 1);
    XCTAssertEqualObjects([cache.diskCache objectForKey:@"key"], @49);
}

/// Replaces -[HJDiskCache _storeArchivedValue:extendedData:forKey:filename:] while `body` runs: `store` gets the value (as a
/// string, see stringArchive) and returns whether to store it (NO: the write fails).
- (void)withStores:(BOOL (^)(NSString *value))store do:(dispatch_block_t)body {
    SEL selector = NSSelectorFromString(@"_storeArchivedValue:extendedData:forKey:filename:");
    Method method = class_getInstanceMethod([HJDiskCache class], selector);
    BOOL (*original)(id, SEL, NSData *, NSData *, NSString *, NSString *) = (void *)method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^BOOL(id me, NSData *value, NSData *extended, NSString *key, NSString *filename) {
        NSString *string = [[NSString alloc] initWithData:value encoding:NSUTF8StringEncoding];
        return store(string) && original(me, selector, value, extended, key, filename);
    });
    IMP previous = method_setImplementation(method, replacement);
    body();
    method_setImplementation(method, previous);
}

/// A write kept for a later one learns the result of both: NO when the later write and the kept one fail.
- (void)testAKeptWriteReportsWhenItAndTheLaterOneFail {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), proceed = dispatch_semaphore_create(0);
    cache.diskCache.customArchiveBlock = ^NSData *(id object) {
        if ([object isEqual:@"later"]) return nil; // cannot be archived: fails
        if ([object isEqual:@"first"]) {
            dispatch_semaphore_signal(started);
            dispatch_semaphore_wait(proceed, HJTestGateDeadline());
        }
        return [object dataUsingEncoding:NSUTF8StringEncoding];
    };
    __block BOOL firstStored = YES;
    __block atomic_int tries = 0;
    [self withStores:^BOOL(NSString *value) {
        atomic_fetch_add(&tries, 1);
        return NO; // the disk refuses every write
    } do:^{
        XCTestExpectation *first = [self expectationWithDescription:@"first"], *later = [self expectationWithDescription:@"later"];
        [cache storeObject:@"first" forKey:@"key" completion:^(BOOL stored) {
            firstStored = stored;
            [first fulfill];
        }];
        XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
        [cache storeObject:@"later" forKey:@"key" completion:^(BOOL stored) {
            XCTAssertFalse(stored);
            [later fulfill];
        }];
        dispatch_semaphore_signal(proceed);
        [self waitForExpectations:@[first, later] timeout:kHJTestHangTimeout];
    }];
    XCTAssertEqual(atomic_load(&tries), 1, @"the kept one was tried when the later one failed");
    XCTAssertFalse(firstStored);
}

- (void)testTwoLaterDiskFailuresFallBackToTheEarliestWrite {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), proceed = dispatch_semaphore_create(0);
    cache.diskCache.customArchiveBlock = ^NSData *(NSString *object) {
        if ([object isEqualToString:@"first"]) {
            dispatch_semaphore_signal(started);
            dispatch_semaphore_wait(proceed, HJTestGateDeadline());
        }
        return [object dataUsingEncoding:NSUTF8StringEncoding];
    };
    cache.diskCache.customUnarchiveBlock = ^id(NSData *data) {
        return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    };
    NSMutableArray<NSString *> *attempts = [NSMutableArray new];
    [self withStores:^BOOL(NSString *value) {
        @synchronized (attempts) { [attempts addObject:value]; }
        return [value isEqualToString:@"first"];
    } do:^{
        XCTestExpectation *done = [self expectationWithDescription:@"all results"];
        done.expectedFulfillmentCount = 3;
        for (NSString *value in @[@"first", @"second", @"third"]) {
            [cache storeObject:value forKey:@"key" completion:^(BOOL stored) {
                XCTAssertEqual(stored, [value isEqualToString:@"first"], @"%@", value);
                [done fulfill];
            }];
            if ([value isEqualToString:@"first"]) {
                XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
            }
        }
        dispatch_semaphore_signal(proceed);
        [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    }];
    XCTAssertEqualObjects(attempts, (@[@"third", @"second", @"first"]));
    XCTAssertEqualObjects([cache.diskCache objectForKey:@"key"], @"first");
}

/// Ten queued writes of one key, 3 MB each ("0"..."9" plus padding), while the disk takes only the values in `accepted`.
/// Returns the values tried, in order; `results` gets what each write called back.
- (NSArray<NSString *> *)triesOfLargeWritesTo:(HJCommonCache *)cache
                                    accepting:(NSSet<NSString *> *)accepted
                                      results:(NSMutableDictionary<NSString *, NSNumber *> *)results {
    dispatch_semaphore_t started = dispatch_semaphore_create(0), proceed = dispatch_semaphore_create(0);
    cache.diskCache.customArchiveBlock = ^NSData *(NSString *object) {
        if ([object isEqualToString:@"0"]) {
            dispatch_semaphore_signal(started);
            dispatch_semaphore_wait(proceed, HJTestGateDeadline());
        }
        NSMutableData *data = [NSMutableData dataWithLength:3 * 1024 * 1024];
        memset(data.mutableBytes, ' ', data.length);
        [data replaceBytesInRange:NSMakeRange(0, 1) withBytes:object.UTF8String];
        return data;
    };
    cache.diskCache.customUnarchiveBlock = ^id(NSData *data) {
        return [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, 1)] encoding:NSUTF8StringEncoding];
    };
    NSMutableArray<NSString *> *tries = [NSMutableArray new];
    [self withStores:^BOOL(NSString *value) {
        NSString *name = [value substringToIndex:1];
        @synchronized (tries) { [tries addObject:name]; }
        return [accepted containsObject:name];
    } do:^{
        XCTestExpectation *done = [self expectationWithDescription:@"all results"];
        done.expectedFulfillmentCount = 10;
        done.assertForOverFulfill = YES;
        for (int i = 0; i < 10; i++) {
            NSString *value = @(i).stringValue;
            [cache storeObject:value forKey:@"key" completion:^(BOOL stored) {
                @synchronized (results) { results[value] = @(stored); }
                [done fulfill];
            }];
            if (i == 0) XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
        }
        dispatch_semaphore_signal(proceed);
        [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    }];
    return tries;
}

/// Queued writes keep at most 8 MB of data per key: with 3 MB each, every third one changes the disk.
- (void)testQueuedLargeWritesKeepABoundedAmountOfData {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    NSMutableDictionary *results = [NSMutableDictionary new];
    NSSet *all = [NSSet setWithArray:@[@"0", @"1", @"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9"]];
    NSArray *tries = [self triesOfLargeWritesTo:cache accepting:all results:results];
    XCTAssertEqualObjects(tries, (@[@"2", @"5", @"8", @"9"]));
    for (NSString *value in all) XCTAssertEqualObjects(results[value], @YES, @"%@", value);
    XCTAssertEqualObjects([cache.diskCache objectForKey:@"key"], @"9");
}

/// A large write that ran at once and failed drops its own data only, and calls back with the final result.
- (void)testAFailedLargeWriteStillFallsBackToAKeptOne {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    NSMutableDictionary *results = [NSMutableDictionary new];
    NSArray *tries = [self triesOfLargeWritesTo:cache accepting:[NSSet setWithObject:@"0"] results:results];
    XCTAssertEqualObjects(tries, (@[@"2", @"3", @"4", @"5", @"6", @"7", @"8", @"9", @"1", @"0"]));
    for (int i = 0; i < 10; i++) XCTAssertEqualObjects(results[@(i).stringValue], @(i == 0), @"%d", i);
    XCTAssertEqualObjects([cache.diskCache objectForKey:@"key"], @"0");
}

/// The same, when the last write lands: the failed one was replaced by it, so it calls back YES.
- (void)testAFailedLargeWriteReplacedByALaterOneIsStored {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    NSMutableDictionary *results = [NSMutableDictionary new];
    [self triesOfLargeWritesTo:cache accepting:[NSSet setWithObject:@"9"] results:results];
    for (int i = 0; i < 10; i++) XCTAssertEqualObjects(results[@(i).stringValue], @YES, @"%d", i);
    XCTAssertEqualObjects([cache.diskCache objectForKey:@"key"], @"9");
}

/// Two async writes ("0:key", then "1:key") of 3 MB for each of 12 keys, all queued before the first one runs.
/// Returns the values tried, in order; `results` gets what each write called back.
- (NSArray<NSString *> *)triesOfTwoLargeWritesOf12KeysTo:(HJCommonCache *)cache
                                                accepting:(BOOL (^)(NSString *value))accepts
                                                  results:(NSMutableDictionary<NSString *, NSNumber *> *)results {
    dispatch_semaphore_t started = dispatch_semaphore_create(0), proceed = dispatch_semaphore_create(0);
    cache.diskCache.customArchiveBlock = ^NSData *(NSString *object) {
        if ([object isEqualToString:@"gate"]) {
            dispatch_semaphore_signal(started);
            dispatch_semaphore_wait(proceed, HJTestGateDeadline());
            return [object dataUsingEncoding:NSUTF8StringEncoding];
        }
        NSMutableData *data = [NSMutableData dataWithLength:3 * 1024 * 1024];
        memset(data.mutableBytes, ' ', data.length);
        NSData *name = [object dataUsingEncoding:NSUTF8StringEncoding];
        [data replaceBytesInRange:NSMakeRange(0, name.length) withBytes:name.bytes];
        return data;
    };
    NSString *(^nameOf)(NSString *) = ^(NSString *value) {
        return [[value substringToIndex:MIN(value.length, 8u)] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    };
    cache.diskCache.customUnarchiveBlock = ^id(NSData *data) {
        return nameOf([[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]);
    };
    NSMutableArray<NSString *> *tries = [NSMutableArray new];
    [self withStores:^BOOL(NSString *value) {
        NSString *name = nameOf(value);
        if ([name isEqualToString:@"gate"]) return YES;
        @synchronized (tries) { [tries addObject:name]; }
        return accepts(name);
    } do:^{
        XCTestExpectation *done = [self expectationWithDescription:@"all results"];
        done.expectedFulfillmentCount = 24;
        [cache setObject:@"gate" forKey:@"gate" withBlock:nil];
        XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
        for (int i = 0; i < 24; i++) {
            NSString *key = @(i % 12).stringValue, *value = [NSString stringWithFormat:@"%d:%@", i / 12, key];
            [cache storeObject:value forKey:key completion:^(BOOL stored) {
                @synchronized (results) { results[value] = @(stored); }
                [done fulfill];
            }];
        }
        dispatch_semaphore_signal(proceed);
        [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    }];
    return tries;
}

/// All keys together keep at most 32 MB: of 12 first writes of 3 MB, 10 are kept and 2 change the disk at once.
/// Done twice: the room is given back.
- (void)testQueuedLargeWritesOfManyKeysKeepABoundedAmountOfData {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    NSArray *expected = @[@"0:10", @"0:11", @"1:0", @"1:1", @"1:2", @"1:3", @"1:4", @"1:5", @"1:6", @"1:7", @"1:8", @"1:9", @"1:10", @"1:11"];
    for (int round = 0; round < 2; round++) {
        NSMutableDictionary *results = [NSMutableDictionary new];
        NSArray *tries = [self triesOfTwoLargeWritesOf12KeysTo:cache accepting:^BOOL(NSString *value) { return YES; } results:results];
        XCTAssertEqualObjects(tries, expected, @"round %d", round);
        for (NSString *value in results) XCTAssertEqualObjects(results[value], @YES, @"%@", value);
        for (int i = 0; i < 12; i++) {
            NSString *key = @(i).stringValue, *value = [@"1:" stringByAppendingString:key];
            XCTAssertEqualObjects([cache.diskCache objectForKey:key], value);
        }
    }
}

/// The later write of every key fails: each key falls back to its first one, kept or already on disk.
- (void)testLargeWritesOfManyKeysFallBackWhenTheLaterOnesFail {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    for (int round = 0; round < 2; round++) {
        NSMutableDictionary *results = [NSMutableDictionary new];
        [self triesOfTwoLargeWritesOf12KeysTo:cache accepting:^BOOL(NSString *value) { return [value hasPrefix:@"0:"]; } results:results];
        XCTAssertEqual(results.count, 24u);
        for (int i = 0; i < 12; i++) {
            NSString *key = @(i).stringValue, *first = [@"0:" stringByAppendingString:key], *later = [@"1:" stringByAppendingString:key];
            XCTAssertEqualObjects([cache.diskCache objectForKey:key], first);
            XCTAssertEqualObjects(results[first], @YES, @"%@", first);
            XCTAssertEqualObjects(results[later], @NO, @"%@", later);
        }
    }
}

/// A sync write is never kept for a later one: it changes the disk itself, and returns that result.
- (void)testASyncWriteIsNotKeptForALaterOne {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), proceed = dispatch_semaphore_create(0), syncDone = dispatch_semaphore_create(0);
    cache.diskCache.customArchiveBlock = ^NSData *(id object) {
        // The later write is asked for, but does not reach the disk before the sync one: which of two waiting writes
        // goes first is up to the system, and a sync write that comes last is replaced, not done.
        if ([object isEqual:@"later"]) XCTAssertEqual(dispatch_semaphore_wait(syncDone, HJTestHangDeadline()), 0);
        return [object dataUsingEncoding:NSUTF8StringEncoding];
    };
    NSMutableArray<NSString *> *stored = [NSMutableArray new];
    [self withStores:^BOOL(NSString *value) {
        if ([value isEqualToString:@"running"]) {
            dispatch_semaphore_signal(started);
            dispatch_semaphore_wait(proceed, HJTestGateDeadline());
        }
        @synchronized (stored) { [stored addObject:value]; }
        return YES;
    } do:^{
        XCTestExpectation *done = [self expectationWithDescription:@"writes"];
        done.expectedFulfillmentCount = 2;
        // a write of the key is changing the disk: the sync one waits for it, with a later one asked meanwhile
        [cache storeObject:@"running" forKey:@"key" completion:^(BOOL ok) { [done fulfill]; }];
        XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
        __block BOOL syncResult = NO;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            syncResult = [cache storeObject:@"sync" forKey:@"key"];
            dispatch_semaphore_signal(syncDone);
        });
        // it has its ticket once memory has its value, and waits
        XCTAssertTrue([self waitUntil:^BOOL { return [[cache.memoryCache objectForKey:@"key"] isEqual:@"sync"]; } timeout:kHJTestHangTimeout]);
        [cache storeObject:@"later" forKey:@"key" completion:^(BOOL ok) { [done fulfill]; }];
        dispatch_semaphore_signal(proceed);
        [self waitForExpectations:@[done] timeout:kHJTestHangTimeout]; // the later write came after the sync one
        XCTAssertTrue(syncResult);
    }];
    NSArray *expected = @[@"running", @"sync", @"later"];
    XCTAssertEqualObjects(stored, expected);
}

/// A write kept for a later one is not done after a removeAll, even if a write asked for after that fails.
- (void)testAKeptWriteIsNotDoneAfterARemoveAll {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), proceed = dispatch_semaphore_create(0);
    XCTestExpectation *failed = [self expectationWithDescription:@"the write after the removeAll"];
    __weak HJCommonCache *weakCache = cache;
    cache.diskCache.customArchiveBlock = ^NSData *(id object) {
        if ([object isEqual:@"first"]) {
            dispatch_semaphore_signal(started);
            dispatch_semaphore_wait(proceed, HJTestGateDeadline());
        } else if ([object isEqual:@"second"]) {
            // "first" was kept for this one: now a removeAll, and a write after it that fails
            [weakCache removeAllObjectsWithBlock:^{}];
            [weakCache storeObject:@"fails" forKey:@"key" completion:^(BOOL stored) {
                XCTAssertFalse(stored);
                [failed fulfill];
            }];
        } else if ([object isEqual:@"fails"]) {
            return nil;
        }
        return [NSKeyedArchiver archivedDataWithRootObject:object requiringSecureCoding:NO error:nil];
    };
    [cache storeObject:@"first" forKey:@"key" completion:nil];
    XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
    [cache storeObject:@"second" forKey:@"key" completion:nil];
    dispatch_semaphore_signal(proceed);
    [self waitForExpectations:@[failed] timeout:kHJTestHangTimeout];
    XCTAssertNil([cache.diskCache objectForKey:@"key"]);
}

- (void)testFailedLaterWriteDoesNotDiscardTheEarlierPendingWrite {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    dispatch_semaphore_t proceed = dispatch_semaphore_create(0);
    cache.diskCache.customArchiveBlock = ^NSData *(id object) {
        if ([object isEqual:@"later"]) return nil;
        dispatch_semaphore_signal(started);
        dispatch_semaphore_wait(proceed, HJTestGateDeadline());
        return [NSKeyedArchiver archivedDataWithRootObject:object requiringSecureCoding:NO error:nil];
    };
    XCTestExpectation *first = [self expectationWithDescription:@"first write"];
    XCTestExpectation *second = [self expectationWithDescription:@"failed later write"];
    [cache storeObject:@"first" forKey:@"key" completion:^(BOOL stored) {
        XCTAssertTrue(stored);
        [first fulfill];
    }];
    XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
    [cache storeObject:@"later" forKey:@"key" completion:^(BOOL stored) {
        XCTAssertFalse(stored);
        [second fulfill];
    }];
    dispatch_semaphore_signal(proceed);
    [self waitForExpectations:@[first, second] timeout:kHJTestHangTimeout];
    XCTAssertEqualObjects([cache.diskCache objectForKey:@"key"], @"first");
}

- (void)testSyncSetAfterAPendingAsyncSetWins {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:cache started:started go:go];
    XCTestExpectation *done = [self expectationWithDescription:@"async set"];
    [cache setObject:@"A" forKey:@"k" withBlock:^{ [done fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
    [cache setObject:@"B" forKey:@"k"]; // asked for later: must win
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    [self assertMemoryAndDiskOf:cache key:@"k" equal:@"B"];
}

- (void)testSyncRemoveAfterAPendingAsyncSetWins {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:cache started:started go:go];
    XCTestExpectation *done = [self expectationWithDescription:@"async set"];
    [cache setObject:@"A" forKey:@"k" withBlock:^{ [done fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
    [cache removeObjectForKey:@"k"];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    [self assertMemoryAndDiskOf:cache key:@"k" equal:nil];
}

- (void)testSyncRemoveAllAfterAPendingAsyncSetWins {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:cache started:started go:go];
    XCTestExpectation *done = [self expectationWithDescription:@"async set"];
    [cache setObject:@"A" forKey:@"k" withBlock:^{ [done fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
    [cache removeAllObjects];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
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
    XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
    XCTestExpectation *removed = [self expectationWithDescription:@"async remove"];
    [cache removeObjectForKey:@"k" withBlock:^(NSString *key) { [removed fulfill]; }];
    [cache setObject:@"B" forKey:@"k"];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[held, removed] timeout:kHJTestHangTimeout];
    [self assertMemoryAndDiskOf:cache key:@"k" equal:@"B"];
}

- (void)testSyncSetAfterAPendingAsyncRemoveAllWins {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    [cache setObject:@"old" forKey:@"k"];
    dispatch_semaphore_t started = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:cache started:started go:go];
    XCTestExpectation *held = [self expectationWithDescription:@"holding write"];
    [cache setObject:@"x" forKey:@"other" withBlock:^{ [held fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
    XCTestExpectation *cleared = [self expectationWithDescription:@"async removeAll"];
    [cache removeAllObjectsWithBlock:^{ [cleared fulfill]; }];
    [cache setObject:@"B" forKey:@"k"];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[held, cleared] timeout:kHJTestHangTimeout];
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
    XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
    XCTestExpectation *cleared = [self expectationWithDescription:@"async removeAll"];
    __block atomic_int lastRemoved = 0;
    [cache removeAllObjectsWithProgressBlock:^(int removedCount, int totalCount) { atomic_store(&lastRemoved, removedCount); }
                                    endBlock:^(BOOL error) { XCTAssertFalse(error); [cleared fulfill]; }];
    [cache setObject:@"B" forKey:@"k3"];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[held, cleared] timeout:kHJTestHangTimeout];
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
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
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
    XCTAssertEqual(dispatch_group_wait(group, HJTestHangDeadline()), 0);
    [self drainDiskQueueOf:cache];
    for (int k = 0; k < keyCount; k++) {
        NSString *key = [NSString stringWithFormat:@"k%d", k];
        [self assertMemoryAndDiskOf:cache key:key equal:last[key]];
    }
}

- (void)testPathAliasesOrderWritesAcrossBothTiers {
    HJCommonCache *first = [self cacheNamed:@"c"];
    HJCommonCache *second = [[HJCommonCache alloc] initWithPath:[[self pathNamed:@"c"] stringByAppendingString:@"/./"]];
    XCTAssertEqual(first, second);
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    dispatch_semaphore_t go = dispatch_semaphore_create(0);
    [self gateNextArchiveOf:first started:started go:go];
    [first setObject:@"older" forKey:@"k" withBlock:nil];
    XCTAssertEqual(dispatch_semaphore_wait(started, HJTestHangDeadline()), 0);
    XCTAssertTrue([second storeObject:@"newer" forKey:@"k"]);
    dispatch_semaphore_signal(go);
    [self drainDiskQueueOf:first];
    [self assertMemoryAndDiskOf:first key:@"k" equal:@"newer"];
    [second removeAllObjects];
    XCTAssertNil([first objectForKey:@"k"]);
}

#pragma mark - One instance per directory

- (void)testASubclassCannotTakeOverAnOpenCache {
    HJCommonCache *base = [self cacheNamed:@"c"];
    [base setObject:@"value" forKey:@"k"];
    XCTAssertNil([[HJCommonCacheSubclass alloc] initWithPath:[self pathNamed:@"c"]], @"never a base class object typed as the subclass");
    XCTAssertEqualObjects([base objectForKey:@"k"], @"value");

    HJCommonCacheSubclass *subclass = [[HJCommonCacheSubclass alloc] initWithPath:[self pathNamed:@"s"]];
    XCTAssertNotNil(subclass);
    XCTAssertEqual([[HJCommonCacheSubclass alloc] initWithPath:[self pathNamed:@"s"]], subclass);
    XCTAssertEqual([self cacheNamed:@"s"], subclass, @"an instance of a subclass is a HJCommonCache");
}

- (void)testASubclassCanOpenThePathOnceTheOtherCacheIsGone {
    @autoreleasepool { [[self cacheNamed:@"c"] setObject:@"value" forKey:@"k"]; }
    HJCommonCacheSubclass *subclass = [[HJCommonCacheSubclass alloc] initWithPath:[self pathNamed:@"c"]];
    XCTAssertEqualObjects([subclass objectForKey:@"k"], @"value");
}

- (void)testOpeningAndClosingOnePathConcurrentlyLosesNoWrite {
    NSString *path = [self pathNamed:@"c"];
    HJTestConcurrently(8, ^(size_t worker) {
        NSString *key = [NSString stringWithFormat:@"w%zu", worker];
        for (int i = 0; i < 100; i++) @autoreleasepool {
            [[[HJCommonCache alloc] initWithPath:path] setObject:@(i) forKey:key withBlock:nil];
            if (i % 3 == 0) [[[HJCommonCache alloc] initWithPath:path] setObject:@(i) forKey:key];
        }
    });
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:path];
    [self drainDiskQueueOf:cache];
    for (int worker = 0; worker < 8; worker++) {
        [self assertMemoryAndDiskOf:cache key:[NSString stringWithFormat:@"w%d", worker] equal:@99];
    }
}

#pragma mark - Extended data per entry

/// Both keys unarchive to one object (a tagged number): an association can only hold the data of one of them.
- (void)testExtendedDataBelongsToTheEntryInMemoryAndOnDisk {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    NSData *metadata = [self dataOfLength:8 seed:1];
    XCTAssertTrue([cache storeObject:@42 forKey:@"a" extendedData:metadata]);
    XCTAssertTrue([cache storeObject:@42 forKey:@"b" extendedData:nil]);
    for (NSString *tier in @[@"memory", @"disk", @"memory, filled from the disk"]) {
        if ([tier isEqualToString:@"disk"]) [cache.memoryCache removeAllObjects];
        NSData *a = nil, *b = metadata;
        XCTAssertEqualObjects([cache objectForKey:@"b" extendedData:&b], @42);
        XCTAssertEqualObjects([cache objectForKey:@"a" extendedData:&a], @42);
        XCTAssertNil(b, @"%@", tier);
        XCTAssertEqualObjects(a, metadata, @"%@", tier);
    }
    // an entry read by the ordinary methods fills memory with its extended data too
    [cache.memoryCache removeAllObjects];
    XCTAssertEqualObjects([HJDiskCache getExtendedDataFromObject:[cache objectForKey:@"a"]], metadata);
    [HJDiskCache setExtendedData:nil toObject:[cache objectForKey:@"a"]];
    NSData *a = nil;
    XCTAssertEqualObjects([cache objectForKey:@"a" extendedData:&a], @42);
    XCTAssertEqualObjects(a, metadata);

    [cache setObject:@43 forKey:@"a"];
    XCTAssertEqualObjects([cache objectForKey:@"a" extendedData:&a], @43);
    XCTAssertNil(a, @"replaced with the value");
    a = metadata;
    XCTAssertNil([cache objectForKey:@"missing" extendedData:&a]);
    XCTAssertNil(a);
    XCTAssertTrue([cache storeObject:nil forKey:@"b" extendedData:metadata]);
    XCTAssertFalse([cache containsObjectForKey:@"b"]);
}

/// An async write takes the association when it is called: it may be another entry's by the time it is archived.
- (void)testAsyncWriteTakesTheExtendedDataOfTheCall {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    NSData *metadata = [self dataOfLength:8 seed:1];
    NSMutableString *object = [@"value" mutableCopy];
    [HJDiskCache setExtendedData:metadata toObject:object];
    dispatch_semaphore_t go = dispatch_semaphore_create(0);
    [cache.diskCache setObject:@"hold" forKey:@"other" withBlock:^{
        dispatch_semaphore_wait(go, HJTestGateDeadline());
    }];
    [cache setObject:object forKey:@"k" withBlock:nil];
    [HJDiskCache setExtendedData:[self dataOfLength:8 seed:2] toObject:object];
    dispatch_semaphore_signal(go);
    [self drainDiskQueueOf:cache];
    NSData *inMemory = nil, *onDisk = nil;
    XCTAssertEqualObjects([cache objectForKey:@"k" extendedData:&inMemory], @"value");
    XCTAssertEqualObjects([cache.diskCache objectForKey:@"k" extendedData:&onDisk], @"value");
    XCTAssertEqualObjects(inMemory, metadata);
    XCTAssertEqualObjects(onDisk, metadata);
}

- (void)testSyncArchiveCannotUndoReentrantClearOrOverwrite {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    __weak HJCommonCache *weakCache = cache;
    cache.diskCache.customArchiveBlock = ^NSData *(id object) {
        if ([object isEqual:@"clear"]) [weakCache removeAllObjects];
        if ([object isEqual:@"overwrite"]) [weakCache setObject:@"new" forKey:@"k"];
        return [NSKeyedArchiver archivedDataWithRootObject:object requiringSecureCoding:NO error:NULL];
    };
    XCTAssertTrue([cache storeObject:@"clear" forKey:@"k"]);
    [self assertMemoryAndDiskOf:cache key:@"k" equal:nil];
    XCTAssertTrue([cache storeObject:@"overwrite" forKey:@"k" extendedData:[self dataOfLength:4 seed:1]]);
    [self assertMemoryAndDiskOf:cache key:@"k" equal:@"new"];
    XCTAssertEqual(cache.memoryCache.totalCost, (NSUInteger)cache.diskCache.totalCost);
}

- (void)testEmptyExtendedDataIsTheSameFromMemoryAndDisk {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    XCTAssertTrue([cache storeObject:@"v" forKey:@"k" extendedData:[NSData data]]);
    NSData *inMemory = nil, *onDisk = nil, *filled = nil;
    XCTAssertEqualObjects([cache objectForKey:@"k" extendedData:&inMemory], @"v");
    [cache.memoryCache removeAllObjects];
    XCTAssertEqualObjects([cache objectForKey:@"k" extendedData:&onDisk], @"v");
    XCTAssertEqualObjects([cache objectForKey:@"k" extendedData:&filled], @"v");
    XCTAssertEqualObjects(inMemory, [NSData data]);
    XCTAssertEqualObjects(onDisk, [NSData data]);
    XCTAssertEqualObjects(filled, [NSData data]);
}

#pragma mark - Sync reads behind an async removal

/// Holds the disk queue of `cache` until the returned semaphore is signalled.
- (dispatch_semaphore_t)holdDiskQueueOf:(HJCommonCache *)cache {
    dispatch_semaphore_t go = dispatch_semaphore_create(0), held = dispatch_semaphore_create(0);
    [cache.diskCache removeObjectForKey:@"not there" withBlock:^(NSString *key) {
        dispatch_semaphore_signal(held);
        dispatch_semaphore_wait(go, HJTestGateDeadline());
    }];
    dispatch_semaphore_wait(held, DISPATCH_TIME_FOREVER);
    return go;
}

- (void)testSyncReadsDoNotSeeWhatAnAsyncRemovalIsAboutToRemove {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    [cache setObject:@"old" forKey:@"k"];
    [cache setObject:@"other" forKey:@"other"];
    [cache.memoryCache removeAllObjects];
    dispatch_semaphore_t go = [self holdDiskQueueOf:cache];
    XCTestExpectation *removed = [self expectationWithDescription:@"removed"];
    [cache removeObjectForKey:@"k" withBlock:^(NSString *key) {
        XCTAssertNil([cache objectForKey:key]);
        [removed fulfill];
    }];
    NSData *extendedData = [NSData data];
    XCTAssertNil([cache objectForKey:@"k"]);
    XCTAssertNil([cache objectForKey:@"k" extendedData:&extendedData]);
    XCTAssertNil(extendedData);
    XCTAssertFalse([cache containsObjectForKey:@"k"]);
    XCTAssertEqualObjects([cache objectForKey:@"other"], @"other");
    // a later write of the key is seen
    [cache setObject:@"new" forKey:@"k" withBlock:nil];
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"new");
    [cache removeObjectForKey:@"k" withBlock:nil];
    XCTAssertNil([cache objectForKey:@"k"]);
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[removed] timeout:kHJTestHangTimeout];
    [cache setObject:@"again" forKey:@"k"];
    [cache.memoryCache removeAllObjects];
    XCTAssertTrue([cache containsObjectForKey:@"k"]);
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"again");
}

- (void)testSyncReadsDoNotSeeWhatAnAsyncClearIsAboutToRemove {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    [cache setObject:@"old" forKey:@"k"];
    dispatch_semaphore_t go = [self holdDiskQueueOf:cache];
    XCTestExpectation *cleared = [self expectationWithDescription:@"cleared"];
    [cache removeAllObjectsWithBlock:^{ [cleared fulfill]; }];
    XCTAssertNil([cache objectForKey:@"k"]);
    XCTAssertFalse([cache containsObjectForKey:@"k"]);
    [cache setObject:@"new" forKey:@"n"];
    XCTAssertEqualObjects([cache objectForKey:@"n"], @"new");
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[cleared] timeout:kHJTestHangTimeout];
    XCTAssertTrue(([self waitUntil:^BOOL { return [cache.diskCache containsObjectForKey:@"n"]; } timeout:kHJTestHangTimeout]));
    [cache.memoryCache removeAllObjects];
    XCTAssertEqualObjects([cache objectForKey:@"n"], @"new");
    XCTAssertNil([cache objectForKey:@"k"]);
}

- (void)testAFailedAsyncRemovalLeavesTheValueReadable {
    HJCommonCache *cache = [self cacheNamed:@"c"];
    [cache setObject:@"old" forKey:@"k"];
    sqlite3 *db = NULL;
    XCTAssertEqual(sqlite3_open([cache.diskCache.path stringByAppendingPathComponent:@"manifest.sqlite"].UTF8String, &db), SQLITE_OK);
    XCTAssertEqual(sqlite3_exec(db, "create trigger keep before delete on manifest begin select raise(abort, 'kept'); end;", NULL, NULL, NULL), SQLITE_OK);
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    [cache removeObjectForKey:@"k" withBlock:^(NSString *key) { [done fulfill]; }];
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"old");
    sqlite3_exec(db, "drop trigger keep;", NULL, NULL, NULL);
    sqlite3_close(db);
}

#pragma mark - Several processes

// The other process is a storage of its own on the same directory (see HJKVStorageTests.m).

- (HJCommonCache *)multiCacheNamed:(NSString *)name {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:name] threshold:20480 multiProcess:YES];
    XCTAssertTrue(cache.diskCache.multiProcess);
    return cache;
}

- (HJKVStorage *)otherProcessNamed:(NSString *)name {
    return [[HJKVStorage alloc] initWithPath:[self pathNamed:name] type:HJKVStorageTypeMixed multiProcess:YES];
}

/// What a cache stores for each of `objects`. With one pair of storages for all: hundreds that are closed at the same time
/// keep a machine with few cores busy for most of a minute, and the tests that follow wait.
- (NSArray<NSData *> *)storedBytesOfObjects:(NSArray<id<NSCoding>> *)objects {
    HJCommonCache *cache = [self multiCacheNamed:@"bytes"];
    HJKVStorage *other = [self otherProcessNamed:@"bytes"];
    NSMutableArray<NSData *> *bytes = [NSMutableArray array];
    for (id<NSCoding> object in objects) {
        XCTAssertTrue([cache storeObject:object forKey:@"k"]);
        [bytes addObject:[other getItemValueForKey:@"k"] ?: [NSData data]];
    }
    return bytes;
}

- (NSData *)storedBytesOf:(id<NSCoding>)object {
    return [self storedBytesOfObjects:@[object]].firstObject;
}

- (void)testMemoryFollowsTheOtherProcess {
    HJCommonCache *cache = [self multiCacheNamed:@"m"];
    HJKVStorage *other = [self otherProcessNamed:@"m"];
    NSData *new = [self storedBytesOf:@"new"];
    XCTAssertTrue([cache storeObject:@"old" forKey:@"k"]);
    XCTAssertTrue([cache storeObject:@"mine" forKey:@"k2"]);
    XCTAssertEqualObjects([cache.memoryCache objectForKey:@"k"], @"old");
    XCTAssertTrue([other saveItemWithKey:@"k" value:new]);
    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"]);
    XCTAssertNil([cache.memoryCache objectForKey:@"k"]);
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"new");
    XCTAssertEqualObjects([cache.memoryCache objectForKey:@"k"], @"new", @"in memory again");
    XCTAssertEqualObjects([cache.memoryCache objectForKey:@"k2"], @"mine", @"another key stays");
    XCTAssertTrue([other removeItemForKey:@"k"]);
    XCTAssertNil([cache objectForKey:@"k"]);
    XCTAssertFalse([cache containsObjectForKey:@"k"]);
    XCTAssertTrue([other removeAllItems]);
    XCTAssertNil([cache objectForKey:@"k2"]);
    XCTAssertTrue([cache storeObject:@"again" forKey:@"k2"]);
    XCTAssertEqualObjects([cache.memoryCache objectForKey:@"k2"], @"again");
    // extended data, asynchronous reads
    XCTAssertTrue([other saveItemWithKey:@"k2" value:new filename:nil extendedData:[self dataOfLength:3 seed:1]]);
    NSData *extended = nil;
    XCTAssertEqualObjects([cache objectForKey:@"k2" extendedData:&extended], @"new");
    XCTAssertEqualObjects(extended, [self dataOfLength:3 seed:1]);
    XCTAssertTrue([other removeItemForKey:@"k2"]);
    XCTestExpectation *read = [self expectationWithDescription:@"read"];
    [cache objectForKey:@"k2" withBlock:^(NSString *key, id object) {
        XCTAssertNil(object);
        [read fulfill];
    }];
    [self waitForExpectations:@[read] timeout:kHJTestHangTimeout];
}

/// This process' own changes cost no disk read, also of keys that share the counter.
- (void)testOwnWritesStayInMemoryWithSeveralProcesses {
    HJCommonCache *cache = [self multiCacheNamed:@"m"];
    for (int i = 0; i < 6000; i++) [cache.memoryCache setObject:@(i) forKey:@(i).stringValue];
    for (int i = 0; i < 300; i++) XCTAssertTrue([cache storeObject:@(i) forKey:@(i).stringValue]);
    for (int i = 0; i < 6000; i++) XCTAssertEqualObjects([cache.memoryCache objectForKey:@(i).stringValue], @(i));
    [cache removeAllObjects];
    [cache.memoryCache setObject:@"v" forKey:@"direct"];
    XCTAssertEqualObjects([cache.memoryCache objectForKey:@"direct"], @"v");
}

/// An asynchronous write is found right after the call, whatever the other process writes before it reaches the disk.
- (void)testAQueuedWriteIsFoundDespiteTheOtherProcess {
    HJCommonCache *cache = [self multiCacheNamed:@"m"];
    HJKVStorage *other = [self otherProcessNamed:@"m"];
    NSData *new = [self storedBytesOf:@"new"];
    dispatch_semaphore_t blocked = dispatch_semaphore_create(0);
    cache.diskCache.customArchiveBlock = ^NSData *(id object) {
        dispatch_semaphore_wait(blocked, DISPATCH_TIME_FOREVER);
        return [NSKeyedArchiver archivedDataWithRootObject:object requiringSecureCoding:NO error:NULL];
    };
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeObject:@"mine" forKey:@"k" completion:^(BOOL ok) {
        XCTAssertTrue(ok);
        [stored fulfill];
    }];
    XCTAssertTrue([other saveItemWithKey:@"k" value:new]);
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"mine");
    dispatch_semaphore_signal(blocked);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"mine", @"written last");
    XCTAssertTrue([other saveItemWithKey:@"k" value:new]);
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"new");
}

/// Once a write of the other process has returned, no read finds an older value; whatever is read and written meanwhile.
- (void)testNoReadIsOlderThanTheOtherProcess {
    HJCommonCache *cache = [self multiCacheNamed:@"m"];
    HJKVStorage *other = [self otherProcessNamed:@"m"];
    NSMutableArray<NSNumber *> *numbers = [NSMutableArray array];
    for (int i = 0; i < 300; i++) [numbers addObject:@(i)];
    NSArray<NSData *> *bytes = [self storedBytesOfObjects:numbers];
    __block atomic_int written = -1, stale = 0;
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    for (int thread = 0; thread < 3; thread++) dispatch_group_async(group, queue, ^{
        for (int n = 0; atomic_load(&written) < 299; n++) @autoreleasepool {
            int least = atomic_load(&written);
            NSNumber *read = (NSNumber *)[cache objectForKey:@"k"];
            if (least >= 0 && (!read || read.intValue < least)) atomic_fetch_add(&stale, 1);
            if (thread == 0) [cache setObject:@(n) forKey:@(n % 20).stringValue];
        }
    });
    dispatch_group_async(group, queue, ^{
        for (int i = 0; i < 300; i++) @autoreleasepool {
            [other removeItemForKey:@(i % 20).stringValue];
            if ([other saveItemWithKey:@"k" value:bytes[i]]) atomic_store(&written, i);
        }
    });
    XCTAssertEqual(dispatch_group_wait(group, HJTestHangDeadline()), 0);
    XCTAssertEqual(atomic_load(&stale), 0);
    XCTAssertEqualObjects([cache objectForKey:@"k"], @299);
}

- (void)testMultiProcessNeedsADirectoryOpenedForIt {
    HJCommonCache *one = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"one"]];
    XCTAssertFalse(one.diskCache.multiProcess);
    XCTAssertNil([[HJCommonCache alloc] initWithPath:[self pathNamed:@"one"] threshold:20480 multiProcess:YES]);
    HJCommonCache *cache = [self multiCacheNamed:@"m"];
    XCTAssertEqual([[HJCommonCache alloc] initWithPath:[self pathNamed:@"m"]], cache);
}

/// When the handler is called a read finds the new value, although the old one is in memory.
- (void)testAnObserverReadsTheNewValue {
    HJCommonCache *cache = [self multiCacheNamed:@"m"];
    HJKVStorage *other = [self otherProcessNamed:@"m"];
    NSData *new = [self storedBytesOf:@"new"];
    XCTAssertTrue([cache storeObject:@"old" forKey:@"k"]);
    XCTestExpectation *heard = [self expectationWithDescription:@"heard"];
    HJCacheObservation *observation = [cache.diskCache observeKeys:@[@"k"] changeHandler:^(NSArray<NSString *> *keys) {
        XCTAssertEqualObjects(keys, @[@"k"]);
        XCTAssertEqualObjects([cache objectForKey:@"k"], @"new");
        [heard fulfill];
    }];
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"old");
    XCTAssertTrue([other saveItemWithKey:@"k" value:new]);
    [self waitForExpectations:@[heard] timeout:kHJTestHangTimeout];
    [observation invalidate];
}

/// See testChangesOfAKilledProcessAreCounted in HJDiskCacheTests.m.
- (void)testMemoryIsNotTrustedAfterAProcessWasKilled {
    HJCommonCache *cache = [self multiCacheNamed:@"m"];
    XCTAssertTrue([cache storeObject:@"old" forKey:@"k"]);
    int fd = open([cache.diskCache.path stringByAppendingPathComponent:@"shared"].fileSystemRepresentation, O_RDWR);
    uint32_t changing = 1;
    XCTAssertEqual(pwrite(fd, &changing, sizeof(changing), 40), (ssize_t)sizeof(changing));
    close(fd);
    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"], @"at once, without a write");
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"old", @"from the disk");
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"old");
    XCTAssertTrue([cache.memoryCache containsObjectForKey:@"k"], @"stays in memory again");
}

- (void)testAsyncStoreFinalizesMemoryCostEvenWhenDiskWriteFails {
    NSString *path = [self pathNamed:@"async_cost_fail"];
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:path threshold:0];
    XCTAssertNotNil(cache);
    NSData *payload = [self dataOfLength:8192 seed:9];
    [self setTempDirectoriesUnder:path writable:NO];
    __weak typeof(self) weakSelf = self;
    [self addTeardownBlock:^{ [weakSelf setTempDirectoriesUnder:path writable:YES]; }];

    XCTestExpectation *done = [self expectationWithDescription:@"store"];
    __block BOOL didStore = YES;
    [cache storeObject:payload forKey:@"k" completion:^(BOOL stored) {
        didStore = stored;
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    [self setTempDirectoriesUnder:path writable:YES];

    XCTAssertFalse(didStore, @"disk write must fail when tmp/ is read-only");
    XCTAssertTrue([cache.memoryCache containsObjectForKey:@"k"]);
    XCTAssertGreaterThanOrEqual(cache.memoryCache.totalCost, payload.length,
                                @"memory cost must be finalized after archiving even when disk write fails");
}

/// The disk cannot be cleared: memory and disk agree on what is still there.
- (void)testAClearThatFailsOnDiskLeavesTheEntriesReadable {
    for (int async = 0; async < 2; async++) {
        NSString *path = [self pathNamed:@(async).stringValue];
        HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:path];
        for (int i = 0; i < 5; i++) XCTAssertTrue([cache storeObject:@(i) forKey:@(i).stringValue]);
        XCTAssertEqual(chmod(path.fileSystemRepresentation, 0555), 0);
        if (async) {
            XCTestExpectation *cleared = [self expectationWithDescription:@"cleared"];
            [cache removeAllObjectsWithBlock:^{ [cleared fulfill]; }];
            [self waitForExpectations:@[cleared] timeout:kHJTestHangTimeout];
        } else {
            [cache removeAllObjects];
        }
        XCTAssertEqual(chmod(path.fileSystemRepresentation, 0755), 0);
        XCTAssertEqual(cache.memoryCache.totalCount, 0u);
        XCTAssertEqual(cache.diskCache.totalCount, 5);
        for (int i = 0; i < 5; i++) {
            NSString *key = @(i).stringValue;
            XCTAssertTrue([cache containsObjectForKey:key]);
            XCTAssertEqualObjects([cache objectForKey:key], @(i));
            XCTAssertEqualObjects([cache.memoryCache objectForKey:key], @(i));
        }
        [cache removeAllObjects];
        XCTAssertNil([cache objectForKey:@"0"]);
        XCTAssertEqual(cache.diskCache.totalCount, 0);
    }
}

@end
