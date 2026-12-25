//
//  HJDiskCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <stdatomic.h>
#import <notify.h>
#import <fcntl.h>
#import <unistd.h>
#import <sys/stat.h>

/// Archives fine, cannot be unarchived; the unarchiving waits for `gBrokenGo` when `gBrokenReading` is set.
static dispatch_semaphore_t gBrokenReading, gBrokenGo;
@interface HJSlowBrokenObject : NSObject <NSCoding>
@property (nonatomic, strong) NSData *payload;
@end
@implementation HJSlowBrokenObject
- (void)encodeWithCoder:(NSCoder *)coder { [coder encodeObject:self.payload forKey:@"p"]; }
- (instancetype)initWithCoder:(NSCoder *)coder {
    if (gBrokenReading) {
        dispatch_semaphore_signal(gBrokenReading);
        gBrokenReading = nil;
        dispatch_semaphore_wait(gBrokenGo, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
    }
    return nil;
}
@end

/// Counts the rounds of the auto trim.
@interface HJCountingTrimDiskCache : HJDiskCache
@property (readonly) NSInteger trims;
@end
@interface HJDiskCache (AutoTrim)
- (void)_trimInBackground;
@end
@implementation HJCountingTrimDiskCache {
    atomic_long _trims;
}
- (NSInteger)trims { return atomic_load(&_trims); }
- (void)_trimInBackground {
    atomic_fetch_add(&_trims, 1);
    [super _trimInBackground];
}
@end

@interface HJDiskCacheTests : HJCacheTestCase
@property (nonatomic, readonly) NSMutableArray *keepAlive;
@end

@interface HJDiskCache ()
- (BOOL)_setFileAtPath:(NSString *)path moveFile:(BOOL)moveFile extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
- (BOOL)_setValue:(NSData *)value filename:(nullable NSString *)filename extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
@end

/// HJCacheObservation+Private.h
@protocol HJKeyChanges <NSObject>
- (uint32_t)versionOfKey:(NSString *)key;
- (NSString *)notificationName;
- (NSTimeInterval)quietTime;
- (BOOL)isOtherAtWork;
@end
@interface HJCacheObservation ()
- (instancetype)_initWithCache:(id)cache keys:(NSArray<NSString *> *)keys changes:(id<HJKeyChanges>)changes
                       handler:(void (^)(NSArray<NSString *> *changedKeys))handler;
@end

/// Another process that is at work as long as `working`. Counts how often it is asked. Main thread.
@interface HJTestKeyChanges : NSObject <HJKeyChanges>
@property (nonatomic) BOOL working;
@property (nonatomic) uint32_t version;
@property (nonatomic) NSInteger looks;
@property (nonatomic, copy) dispatch_block_t beforeRegistration;
@end
@implementation HJTestKeyChanges
- (uint32_t)versionOfKey:(NSString *)key { return self.version; }
- (NSString *)notificationName {
    dispatch_block_t action = self.beforeRegistration;
    self.beforeRegistration = nil;
    if (action) action();
    return @"com.hj.cache.test.changes";
}
- (NSTimeInterval)quietTime { return 0.05; }
- (BOOL)isOtherAtWork { self.looks++; return self.working; }
@end

@implementation HJDiskCacheTests {
    NSMutableArray *_keepAlive;
}

- (NSMutableArray *)keepAlive {
    return _keepAlive ?: (_keepAlive = [NSMutableArray new]);
}

- (void)tearDown {
    _keepAlive = nil;
    [super tearDown];
}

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

/// Two instances on one directory would not see each other's changes: after a removeAll of one, the writes of the other
/// went to a deleted database.
- (void)testOtherSpellingsOfAPathReturnTheSameInstance {
    NSString *path = [self pathNamed:@"shared"];
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];
    NSString *link = [self pathNamed:@"link"];
    XCTAssertEqual(symlink(path.fileSystemRepresentation, link.fileSystemRepresentation), 0);
    char real[PATH_MAX];
    XCTAssertTrue(realpath(path.fileSystemRepresentation, real) != NULL);
    NSArray *spellings = @[[path stringByAppendingString:@"/"], [self.workDir stringByAppendingString:@"/./shared"],
                           [self.workDir stringByAppendingString:@"//shared"], link, @(real)];
    for (NSString *other in spellings) {
        HJDiskCache *same = [[HJDiskCache alloc] initWithPath:other];
        XCTAssertTrue(same == cache, @"%@", other);
        [cache removeAllObjects];
        [same setObject:@"v" forKey:@"k"];
        XCTAssertEqualObjects([cache objectForKey:@"k"], @"v", @"%@", other);
    }
    XCTAssertFalse([[HJDiskCache alloc] initWithPath:[self pathNamed:@"another"]] == cache);
}

/// The directory is deleted while open (e.g. the app clears Caches): the next write starts over instead of failing.
- (void)testADeletedDirectoryIsCreatedAgain {
    for (NSNumber *length in @[@10, @50000]) { // in the database, as a file
        NSString *path = [self pathNamed:[@"gone" stringByAppendingString:length.stringValue]];
        HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];
        NSData *value = [self dataOfLength:length.unsignedIntegerValue seed:1];
        [cache setObject:value forKey:@"old"];
        XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:path error:nil]);
        XCTAssertTrue([cache storeObject:value forKey:@"new"], @"%@", length);
        XCTAssertEqualObjects([cache objectForKey:@"new"], value);
        XCTAssertNil([cache objectForKey:@"old"]);
        XCTAssertEqual(cache.totalCount, 1);
        XCTAssertTrue([[HJDiskCache alloc] initWithPath:path] == cache);
        // only the database, then only data/
        XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:[path stringByAppendingPathComponent:@"manifest.sqlite"] error:nil]);
        XCTAssertTrue([cache storeObject:value forKey:@"a"]);
        XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:[path stringByAppendingPathComponent:@"data"] error:nil]);
        XCTAssertTrue([cache storeObject:value forKey:@"b"]);
        XCTAssertEqualObjects([cache objectForKey:@"b"], value);
        // a removal alone notices too
        XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:path error:nil]);
        [cache removeObjectForKey:@"b"];
        XCTAssertFalse([cache containsObjectForKey:@"b"]);
    }
}

/// Another directory takes the place of an open one: the cache goes on at its path, with nothing of it in the moved one.
- (void)testAReplacedDirectoryIsOpenedAgain {
    NSFileManager *manager = [NSFileManager defaultManager];
    NSString *path = [self pathNamed:@"a"], *moved = [self pathNamed:@"moved"], *other = [self pathNamed:@"other"];
    NSData *large = [self dataOfLength:50000 seed:1], *large2 = [self dataOfLength:50000 seed:2];
    @autoreleasepool {
        HJDiskCache *prepared = [[HJDiskCache alloc] initWithPath:other];
        [prepared setObject:large2 forKey:@"theirs"];
        [prepared setObject:@"small" forKey:@"theirs-small"];
    }
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];
    [cache setObject:large forKey:@"mine"];
    XCTAssertTrue([manager moveItemAtPath:path toPath:moved error:nil]);
    XCTAssertTrue([manager moveItemAtPath:other toPath:path error:nil]);
    XCTAssertTrue([cache storeObject:large forKey:@"k"]);
    XCTAssertTrue([cache storeObject:@"v" forKey:@"s"]);
    XCTAssertEqualObjects([cache objectForKey:@"k"], large);
    XCTAssertEqualObjects([cache objectForKey:@"theirs"], large2);
    XCTAssertEqualObjects([cache objectForKey:@"theirs-small"], @"small");
    XCTAssertNil([cache objectForKey:@"mine"]);
    HJDiskCache *old = [[HJDiskCache alloc] initWithPath:moved];
    XCTAssertFalse(old == cache);
    XCTAssertEqualObjects([old objectForKey:@"mine"], large);
    XCTAssertFalse([old containsObjectForKey:@"k"]);
    XCTAssertFalse([old containsObjectForKey:@"s"]);
}

/// A symlink pointed elsewhere: the open cache stays with its directory, and each directory has one instance.
- (void)testARetargetedSymlinkDoesNotMoveAnOpenCache {
    NSString *x = [self pathNamed:@"x"], *y = [self pathNamed:@"y"], *link = [self pathNamed:@"l"];
    for (NSString *path in @[x, y]) [[NSFileManager defaultManager] createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
    XCTAssertEqual(symlink(x.fileSystemRepresentation, link.fileSystemRepresentation), 0);
    HJDiskCache *viaLink = [[HJDiskCache alloc] initWithPath:link];
    NSData *large = [self dataOfLength:50000 seed:1];
    [viaLink setObject:large forKey:@"in x"];
    XCTAssertEqual(unlink(link.fileSystemRepresentation), 0);
    XCTAssertEqual(symlink(y.fileSystemRepresentation, link.fileSystemRepresentation), 0);
    HJDiskCache *cacheX = [[HJDiskCache alloc] initWithPath:x], *cacheY = [[HJDiskCache alloc] initWithPath:y];
    XCTAssertTrue(cacheX == viaLink);
    XCTAssertFalse(cacheY == viaLink);
    XCTAssertTrue([[HJDiskCache alloc] initWithPath:link] == cacheY);
    [viaLink setObject:large forKey:@"later"];
    XCTAssertEqualObjects([viaLink objectForKey:@"in x"], large);
    XCTAssertEqualObjects([viaLink objectForKey:@"later"], large);
    XCTAssertEqual(cacheY.totalCount, 0);
    XCTAssertEqual([self filesAtPath:[y stringByAppendingPathComponent:@"data"]].count, 0u);
}

/// The directory is deleted again and again while other threads use the cache: no crash, and it works afterwards.
- (void)testDeletingTheDirectoryWhileInUse {
    NSString *path = [self pathNamed:@"busy"];
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];
    cache.errorLogsEnabled = NO;
    NSData *large = [self dataOfLength:30000 seed:1];
    HJTestConcurrently(800, ^(size_t i) {
        NSString *key = [NSString stringWithFormat:@"k%zu", i % 40];
        if (i % 100 == 7) [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
        else if (i % 5 == 0) [cache removeObjectForKey:key];
        else if (i % 5 == 1) [cache objectForKey:key];
        else [cache setObject:i % 2 ? large : @"small" forKey:key];
    });
    XCTAssertTrue([cache storeObject:large forKey:@"end"]);
    XCTAssertTrue([cache storeObject:@"v" forKey:@"end-small"]);
    XCTAssertEqualObjects([cache objectForKey:@"end"], large);
    XCTAssertEqualObjects([cache objectForKey:@"end-small"], @"v");
}

- (void)testConcurrentInitWithDifferentSpellingsGivesOneInstance {
    for (int round = 0; round < 20; round++) {
        NSString *path = [self pathNamed:[NSString stringWithFormat:@"race-%d", round]];
        NSMutableSet *instances = [NSMutableSet new];
        HJTestConcurrently(8, ^(size_t i) {
            HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:i % 2 ? path : [path stringByAppendingString:@"/"]];
            @synchronized (instances) { [instances addObject:[NSValue valueWithNonretainedObject:cache]]; [self.keepAlive addObject:cache]; }
        });
        XCTAssertEqual(instances.count, 1u);
    }
}

#pragma mark - Entries that cannot be unarchived

/// The unarchiving of a broken value ends after the key was written again: the new value stays.
- (void)testABrokenValueDoesNotTakeANewerOneWithIt {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    cache.errorLogsEnabled = NO;
    for (NSNumber *length in @[@10, @50000]) { // in the database, as a file
        HJSlowBrokenObject *broken = [HJSlowBrokenObject new];
        broken.payload = [self dataOfLength:length.unsignedIntegerValue seed:1];
        [cache setObject:broken forKey:@"k"];
        gBrokenReading = dispatch_semaphore_create(0);
        gBrokenGo = dispatch_semaphore_create(0);
        XCTestExpectation *read = [self expectationWithDescription:@"read"];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            XCTAssertNil([cache objectForKey:@"k"]);
            [read fulfill];
        });
        XCTAssertEqual(dispatch_semaphore_wait(gBrokenReading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0L);
        NSData *newer = [self dataOfLength:length.unsignedIntegerValue seed:2];
        [cache setObject:newer forKey:@"k"];
        dispatch_semaphore_signal(gBrokenGo);
        [self waitForExpectations:@[read] timeout:5];
        XCTAssertEqualObjects([cache objectForKey:@"k"], newer, @"%@", length);
    }
}

/// Unchanged, it is still evicted.
- (void)testABrokenValueIsEvicted {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    cache.errorLogsEnabled = NO;
    for (NSNumber *length in @[@10, @50000]) {
        HJSlowBrokenObject *broken = [HJSlowBrokenObject new];
        broken.payload = [self dataOfLength:length.unsignedIntegerValue seed:1];
        [cache setObject:broken forKey:@"k"];
        XCTAssertTrue([cache containsObjectForKey:@"k"]);
        gBrokenReading = nil;
        XCTAssertNil([cache objectForKey:@"k"]);
        XCTAssertFalse([cache containsObjectForKey:@"k"], @"%@", length);
        XCTAssertEqual(cache.totalCount, 0);
    }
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

/// The default file name keeps the extension of the key, which can hold ':' or '\\'.
- (void)testLargeValuesOfKeysWithUnusualExtensions {
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"names"]];
    NSData *value = [self dataOfLength:30000 seed:1];
    NSArray<NSString *> *keys = @[@"https://example.com/media/a.jpg:large", @"https://example.com/a.jpg:800x600", @"dir.v1\\photo"];
    for (NSString *key in keys) {
        XCTAssertTrue([cache storeObject:value forKey:key], @"%@", key);
        XCTAssertEqualObjects([cache objectForKey:key], value, @"%@", key);
    }
}

/// The unarchive block is replaced while other threads read (run with Thread Sanitizer to see the race).
- (void)testUnarchiveBlockCanBeReplacedDuringReads {
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"d"]];
    cache.customArchiveBlock = ^NSData *(NSString *string) { return [string dataUsingEncoding:NSUTF8StringEncoding]; };
    id (^makeBlock)(void) = ^id {
        NSObject *captured = [NSObject new]; // a heap block, freed once replaced
        return ^id(NSData *data) {
            return captured ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
        };
    };
    cache.customUnarchiveBlock = makeBlock();
    [cache setObject:@"value" forKey:@"k"];
    __block atomic_int wrong = 0;
    HJTestConcurrently(8, ^(size_t worker) {
        for (int i = 0; i < 2000; i++) @autoreleasepool {
            if (worker == 0) cache.customUnarchiveBlock = makeBlock();
            else if (![(NSObject *)[cache objectForKey:@"k"] isEqual:@"value"]) atomic_fetch_add(&wrong, 1);
        }
    });
    XCTAssertEqual(atomic_load(&wrong), 0);
}

/// One read uses one block: removing it in the middle must not take the entry for a corrupted archive and evict it.
- (void)testUnarchiveBlockRemovedByItselfDoesNotEvictTheEntry {
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"d"]];
    __weak HJDiskCache *weakCache = cache;
    cache.customArchiveBlock = ^NSData *(NSString *string) { return [string dataUsingEncoding:NSUTF8StringEncoding]; };
    cache.customUnarchiveBlock = ^id(NSData *data) {
        weakCache.customUnarchiveBlock = nil;
        return nil;
    };
    [cache setObject:@"value" forKey:@"k"];
    XCTAssertNil([cache objectForKey:@"k"]);
    XCTAssertTrue([cache containsObjectForKey:@"k"]);
}

/// Without a usable custom name a large value is stored in a file with the generated name.
- (void)testFilenameProviderReturningNilUsesTheGeneratedName {
    NSData *value = [self dataOfLength:64 * 1024 seed:1];
    NSMutableArray *names = [NSMutableArray array];
    for (NSNumber *provider in @[@NO, @YES]) {
        HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:provider.stringValue]];
        if (provider.boolValue) cache.diskCache.customFileNameBlock = ^NSString *(NSString *key) { return nil; };
        XCTAssertTrue([cache storeObject:value forKey:@"photo.png"]);
        NSString *path = cache.diskCache.path;
        NSMutableArray *found = [NSMutableArray array];
        for (NSString *file in [[NSFileManager defaultManager] enumeratorAtPath:path]) {
            if ([file.pathExtension isEqualToString:@"png"]) [found addObject:file.lastPathComponent];
        }
        XCTAssertEqual(found.count, 1u);
        [names addObject:found.firstObject ?: @""];
        [cache.memoryCache removeAllObjects];
        XCTAssertEqualObjects([cache objectForKey:@"photo.png"], value);
    }
    XCTAssertEqualObjects(names[0], names[1]);
}

- (void)testSharedNumberMetadataIsReadWithItsEntry {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    NSData *metadata = [self dataOfLength:8 seed:4];
    XCTAssertTrue([cache storeObject:@42 forKey:@"a" extendedData:metadata]);
    XCTAssertTrue([cache storeObject:@42 forKey:@"b" extendedData:nil]);
    id first = [cache objectForKey:@"a"];
    XCTAssertEqualObjects([HJDiskCache getExtendedDataFromObject:first], metadata);
    NSData *a = nil, *b = metadata;
    XCTAssertEqualObjects([cache objectForKey:@"a" extendedData:&a], @42);
    XCTAssertEqualObjects([cache objectForKey:@"b" extendedData:&b], @42);
    XCTAssertNil(b);
    XCTAssertEqualObjects([HJDiskCache getExtendedDataFromObject:first], metadata);
    XCTAssertNil([HJDiskCache getExtendedDataFromObject:[cache objectForKey:@"b"]]);
    XCTAssertEqualObjects(a, metadata);
    XCTAssertNil([cache objectForKey:@"missing" extendedData:&a]);
    XCTAssertNil(a);
    [HJDiskCache setExtendedData:nil toObject:first];
}

- (void)testQueuedRemovalSurvivesLastOwner {
    dispatch_semaphore_t entered = dispatch_semaphore_create(0);
    dispatch_semaphore_t go = dispatch_semaphore_create(0);
    XCTestExpectation *done = [self expectationWithDescription:@"removed"];
    @autoreleasepool {
        HJDiskCache *cache = [self cacheNamed:@"d"];
        XCTAssertTrue([cache storeObject:@"persisted" forKey:@"k"]);
        [cache setObject:@"hold" forKey:@"other" withBlock:^{
            dispatch_semaphore_signal(entered);
            dispatch_semaphore_wait(go, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
        }];
        XCTAssertEqual(dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
        [cache removeObjectForKey:@"k" withBlock:^(NSString *key) { [done fulfill]; }];
    }
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[done] timeout:6];
    XCTAssertFalse([[self cacheNamed:@"d"] containsObjectForKey:@"k"]);
}

- (void)testBothAsyncWritesSnapshotExtendedDataAtSubmission {
    HJDiskCache *cache = [self cacheNamed:@"d"];
    dispatch_semaphore_t go = dispatch_semaphore_create(0);
    [cache setObject:@"hold" forKey:@"other" withBlock:^{
        dispatch_semaphore_wait(go, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    }];
    XCTestExpectation *done = [self expectationWithDescription:@"stored"];
    NSMutableString *object = [@"value" mutableCopy];
    NSData *first = [self dataOfLength:8 seed:1], *second = [self dataOfLength:8 seed:2];
    NSMutableData *metadata = [first mutableCopy];
    [HJDiskCache setExtendedData:metadata toObject:object];
    [cache setObject:object forKey:@"a" withBlock:nil];
    [metadata setData:second];
    [cache storeObject:object forKey:@"b" completion:^(BOOL stored) {
        XCTAssertTrue(stored);
        [done fulfill];
    }];
    [HJDiskCache setExtendedData:nil toObject:object];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[done] timeout:6];
    NSData *a = nil, *b = nil;
    XCTAssertEqualObjects([cache objectForKey:@"a" extendedData:&a], object);
    XCTAssertEqualObjects([cache objectForKey:@"b" extendedData:&b], object);
    XCTAssertEqualObjects(a, first);
    XCTAssertEqualObjects(b, second);
}

- (void)testFileKeysWithEmbeddedNULHaveDistinctPreferredNames {
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"d"] storageType:HJKVStorageTypeFile];
    XCTAssertTrue([cache storeObject:@"value" forKey:@"file.a\0b"]);
    XCTAssertEqualObjects([cache objectForKey:@"file.a\0b"], @"value");
    XCTAssertTrue([cache storeObject:@"value" forKey:@"file.a\0c"]);
    XCTAssertEqualObjects([cache objectForKey:@"file.a\0c"], @"value");
    NSArray *files = [self filesAtPath:[cache.path stringByAppendingPathComponent:@"data"]];
    XCTAssertEqual(files.count, (NSUInteger)2);
    // A truncated digest would collide and force a UUID fallback for the second file.
    for (NSString *name in files) XCTAssertEqual(name.length, (NSUInteger)32);
}

#pragma mark - Auto trim interval

- (void)testAutoTrimIntervalCanBeTurnedOffAndOnAgain {
    HJCountingTrimDiskCache *cache = [[HJCountingTrimDiskCache alloc] initWithPath:[self pathNamed:@"interval"]];
    NSNumber *nan = @(NAN), *infinity = @(INFINITY), *huge = @(DBL_MAX);
    for (NSNumber *off in @[@0, @(-1), nan, infinity, huge]) {
        cache.autoTrimInterval = 0.02; // takes effect now, not after the 60 seconds of the default
        NSInteger before = cache.trims;
        XCTAssertTrue(([self waitUntil:^BOOL { return cache.trims >= before + 3; } timeout:5]), @"%@", off);
        cache.autoTrimInterval = off.doubleValue;
        [NSThread sleepForTimeInterval:0.1]; // one that was running
        before = cache.trims;
        [NSThread sleepForTimeInterval:0.3];
        XCTAssertEqual(cache.trims, before, @"%@", off);
    }
}

/// A cache that is open for one process cannot become one for several; the other way round it is the same cache.
- (void)testMultiProcessNeedsACacheOpenedForIt {
    NSString *path = [self pathNamed:@"one"], *shared = [self pathNamed:@"shared"];
    HJDiskCache *one = [[HJDiskCache alloc] initWithPath:path];
    XCTAssertFalse(one.multiProcess);
    XCTAssertNil([[HJDiskCache alloc] initWithPath:path storageType:HJKVStorageTypeMixed inlineThreshold:20480 multiProcess:YES]);
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:shared storageType:HJKVStorageTypeMixed inlineThreshold:20480 multiProcess:YES];
    XCTAssertTrue(cache.multiProcess);
    XCTAssertEqual([[HJDiskCache alloc] initWithPath:shared], cache);
    // another process
    HJKVStorage *other = [[HJKVStorage alloc] initWithPath:shared type:HJKVStorageTypeMixed multiProcess:YES];
    XCTAssertTrue([cache storeObject:@"v" forKey:@"k"]);
    XCTAssertEqual([other getItemsCount], 1);
    XCTAssertTrue([other removeAllItems]);
    XCTAssertNil([cache objectForKey:@"k"]);
    XCTAssertEqual([cache totalCount], 0);
}

#pragma mark - Changes by other processes

// The other process is a storage of its own on the same directory (see HJKVStorageTests.m).

- (HJDiskCache *)multiCacheNamed:(NSString *)name {
    return [[HJDiskCache alloc] initWithPath:[self pathNamed:name] storageType:HJKVStorageTypeMixed inlineThreshold:20480 multiProcess:YES];
}

- (void)runMainFor:(NSTimeInterval)seconds {
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

- (void)waitUntil:(BOOL (^)(void))condition {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:10];
    while (!condition() && end.timeIntervalSinceNow > 0) [self runMainFor:0.01];
    XCTAssertTrue(condition());
}

/// Overwrites the number at `offset` of the file the processes share. Not while the storage is in use: closing the file drops the lock.
- (void)setShared:(uint32_t)value at:(off_t)offset ofCacheNamed:(NSString *)name {
    int fd = open([[self pathNamed:name] stringByAppendingPathComponent:@"shared"].fileSystemRepresentation, O_RDWR);
    XCTAssertEqual(pwrite(fd, &value, sizeof(value), offset), (ssize_t)sizeof(value));
    close(fd);
}

- (void)testObserverHearsTheOtherProcess {
    HJDiskCache *cache = [self multiCacheNamed:@"o"];
    HJKVStorage *other = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"o"] type:HJKVStorageTypeMixed multiProcess:YES];
    NSData *value = [self dataOfLength:100 seed:1];
    NSMutableArray<NSString *> *heard = [NSMutableArray array];
    HJCacheObservation *observation = [cache observeKeys:@[@"a", @"b", @"a"] changeHandler:^(NSArray<NSString *> *keys) {
        XCTAssertTrue(NSThread.isMainThread);
        [heard addObjectsFromArray:keys];
    }];
    XCTAssertEqualObjects(observation.keys, (@[@"a", @"b"]));
    XCTAssertTrue([other saveItemWithKey:@"a" value:value]);
    [self waitUntil:^BOOL { return heard.count == 1; }];
    XCTAssertTrue([other removeItemForKey:@"a"]);
    [self waitUntil:^BOOL { return heard.count == 2; }];
    XCTAssertEqualObjects(heard, (@[@"a", @"a"]));
    // not another key, nor what this process does
    XCTAssertTrue([other saveItemWithKey:@"c" value:value]);
    XCTAssertTrue([cache storeObject:@"mine" forKey:@"a"]);
    [cache removeObjectForKey:@"b"];
    [self runMainFor:0.3];
    XCTAssertEqual(heard.count, 2);
    [heard removeAllObjects];
    XCTAssertTrue([other removeAllItems]);
    [self waitUntil:^BOOL { return heard.count == 2; }];
    XCTAssertEqualObjects(heard, (@[@"a", @"b"]));
    [observation invalidate];
    [observation invalidate];
    XCTAssertTrue([other saveItemWithKey:@"a" value:value]);
    [self runMainFor:0.3];
    XCTAssertEqual(heard.count, 2);
}

- (void)testObserverFindsTheLastOfManyChanges {
    HJDiskCache *cache = [self multiCacheNamed:@"o"];
    HJKVStorage *other = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"o"] type:HJKVStorageTypeMixed multiProcess:YES];
    for (int round = 0; round < 5; round++) @autoreleasepool {
        __block NSData *last = nil;
        __block int calls = 0;
        HJCacheObservation *observation = [cache observeKeys:@[@"k"] changeHandler:^(NSArray<NSString *> *keys) {
            calls++;
            last = [other getItemValueForKey:@"k"];
        }];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (int i = 1; i <= 400; i++) @autoreleasepool { [other saveItemWithKey:@"k" value:[self dataOfLength:100 + i seed:round]]; }
        });
        [self waitUntil:^BOOL { return last.length == 500; }];
        XCTAssertLessThan(calls, 100, @"coalesced");
        [observation invalidate];
    }
}

- (void)testObservationEndsWhenItIsReleased {
    __weak HJDiskCache *weakCache = nil;
    __weak HJCacheObservation *weakObservation = nil;
    HJKVStorage *other = nil;
    __block int calls = 0;
    @autoreleasepool {
        HJDiskCache *cache = [self multiCacheNamed:@"o"];
        other = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"o"] type:HJKVStorageTypeMixed multiProcess:YES];
        HJCacheObservation *observation = [cache observeKeys:@[@"k"] changeHandler:^(NSArray<NSString *> *keys) { calls++; }];
        weakCache = cache;
        weakObservation = observation;
        cache = nil;
        XCTAssertNotNil(weakCache, @"kept by the observation");
        observation = nil;
    }
    XCTAssertNil(weakObservation);
    XCTAssertTrue([other saveItemWithKey:@"k" value:[self dataOfLength:10 seed:1]]);
    [self runMainFor:0.2];
    XCTAssertEqual(calls, 0);
    [self waitUntil:^BOOL { return weakCache == nil; }];
}

- (void)testObserverLooksAgainInTheForeground {
    HJDiskCache *cache = [self multiCacheNamed:@"o"];
    HJKVStorage *other = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"o"] type:HJKVStorageTypeMixed multiProcess:YES];
    __block int calls = 0;
    HJCacheObservation *observation = [cache observeKeys:@[@"k"] changeHandler:^(NSArray<NSString *> *keys) { calls++; }];
    XCTAssertTrue([other saveItemWithKey:@"k" value:[self dataOfLength:10 seed:1]]);
    [self waitUntil:^BOOL { return calls == 1; }];
    [self runMainFor:0.2];
    // too soon after a notification to send another, and the one that looks later is gone: as if it was lost
    HJCacheObservation *late = [cache observeKeys:@[@"k"] changeHandler:^(NSArray<NSString *> *keys) { calls += 10; }];
    [observation invalidate];
    [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationWillEnterForegroundNotification object:nil];
    [self runMainFor:0.05];
    XCTAssertEqual(calls, 1, @"nothing has changed");
    XCTAssertTrue([other saveItemWithKey:@"k" value:[self dataOfLength:10 seed:2]]);
    [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationWillEnterForegroundNotification object:nil];
    XCTAssertEqual(calls, 11, @"at once, before the notification has arrived");
    [self runMainFor:0.3];
    XCTAssertEqual(calls, 11, @"once");
    [late invalidate];
}

- (void)testObserveNeedsMultiProcess {
    void (^handler)(NSArray<NSString *> *) = ^(NSArray<NSString *> *keys) {};
    HJDiskCache *one = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"one"]];
    XCTAssertNil([one observeKeys:@[@"k"] changeHandler:handler]);
    XCTAssertNil([[self multiCacheNamed:@"o"] observeKeys:@[] changeHandler:handler]);
}

- (void)testObserversOnManyThreads {
    HJDiskCache *cache = [self multiCacheNamed:@"o"];
    HJKVStorage *other = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"o"] type:HJKVStorageTypeMixed multiProcess:YES];
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    NSData *value = [self dataOfLength:50 seed:1];
    for (int t = 0; t < 4; t++) dispatch_group_async(group, queue, ^{
        for (int i = 0; i < 100; i++) @autoreleasepool {
            NSString *key = @(i % 7).stringValue;
            HJCacheObservation *observation = [cache observeKeys:@[key] changeHandler:^(NSArray<NSString *> *keys) { [cache containsObjectForKey:keys[0]]; }];
            [other saveItemWithKey:key value:value];
            if (i % 2) [observation invalidate];
        }
    });
    __block BOOL done = NO;
    dispatch_group_notify(group, dispatch_get_main_queue(), ^{ done = YES; });
    [self waitUntil:^BOOL { return done; }];
}

/// A process killed after it committed a change and before it counted it: whoever looks at the counters next counts it.
- (void)testChangesOfAKilledProcessAreCounted {
    HJDiskCache *cache = [self multiCacheNamed:@"o"];
    __block int calls = 0;
    HJCacheObservation *observation = [cache observeKeys:@[@"k"] changeHandler:^(NSArray<NSString *> *keys) { calls++; }];
    XCTAssertTrue([cache storeObject:@"x" forKey:@"x"]);
    [self runMainFor:0.2];
    XCTAssertEqual(calls, 0);
    [self setShared:1 at:40 ofCacheNamed:@"o"]; // `changing`: a process that does not hold the lock
    [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationWillEnterForegroundNotification object:nil];
    XCTAssertEqual(calls, 1, @"without a write");
    XCTAssertEqualObjects([cache objectForKey:@"x"], @"x"); // a read looks after the storage: counted once more
    [self runMainFor:0.2];
    XCTAssertEqual(calls, 2);
    calls = 0;
    [self setShared:1 at:40 ofCacheNamed:@"o"];
    XCTAssertTrue([cache storeObject:@"y" forKey:@"x"]);
    [self waitUntil:^BOOL { return calls == 1; }];
    XCTAssertTrue([cache storeObject:@"z" forKey:@"x"]);
    [self runMainFor:0.2];
    XCTAssertEqual(calls, 1, @"once");
    [observation invalidate];
}

/// The other process is killed in its first change for long, before it counted it: it has sent a notification before.
- (void)testObserverHearsOfTheOnlyChangeOfAKilledProcess {
    HJDiskCache *cache = [self multiCacheNamed:@"o"];
    HJKVStorage *other = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"o"] type:HJKVStorageTypeMixed multiProcess:YES];
    __block int calls = 0;
    HJCacheObservation *observation = [cache observeKeys:@[@"k"] changeHandler:^(NSArray<NSString *> *keys) { calls++; }];
    [self runMainFor:0.3];
    XCTAssertTrue([other removeItemForKey:@"not there"]); // takes the lock, counts nothing
    [self setShared:1 at:40 ofCacheNamed:@"o"];
    [self waitUntil:^BOOL { return calls == 1; }];
    [observation invalidate];
}

/// Each notification used to start a series of looks of its own, for as long as the other process was at work.
- (void)testObserverLooksOnceAtATime {
    HJTestKeyChanges *changes = [HJTestKeyChanges new];
    changes.working = YES;
    __block int calls = 0;
    HJCacheObservation *observation = [[HJCacheObservation alloc] _initWithCache:self keys:@[@"k"] changes:changes
                                                                         handler:^(NSArray<NSString *> *keys) { calls++; }];
    for (int i = 0; i < 40; i++) {
        notify_post(changes.notificationName.UTF8String);
        [self runMainFor:0.02];
    }
    [self runMainFor:0.1];
    changes.looks = 0;
    [self runMainFor:0.75];
    XCTAssertGreaterThan(changes.looks, 1, @"as long as it is at work");
    XCTAssertLessThan(changes.looks, 15, @"about 10");
    changes.version = 1; // the last change, without a notification
    changes.working = NO;
    [self waitUntil:^BOOL { return calls == 1; }];
    [self runMainFor:0.1];
    changes.looks = 0;
    [self runMainFor:0.3];
    XCTAssertEqual(changes.looks, 0, @"it has ended");
    XCTAssertEqual(calls, 1);
    // a change within the quiet time of the last of several notifications
    notify_post(changes.notificationName.UTF8String);
    [self runMainFor:0.045];
    notify_post(changes.notificationName.UTF8String);
    [self runMainFor:0.045];
    changes.version = 2;
    [self waitUntil:^BOOL { return calls == 2; }];
    [observation invalidate];
}

- (void)testTheMainThreadDoesNotWaitForTheOtherProcessInTheBackground {
    for (NSNotificationName name in @[UIApplicationDidEnterBackgroundNotification, UIApplicationWillTerminateNotification]) {
        HJDiskCache *cache = [self multiCacheNamed:name];
        XCTAssertTrue([cache storeObject:@"v" forKey:@"k"]);
        [self holdProcessLockOf:[self pathNamed:name] forSeconds:2];
        CFTimeInterval start = CACurrentMediaTime();
        [NSNotificationCenter.defaultCenter postNotificationName:name object:UIApplication.sharedApplication];
        // when the app ends there is no later: up to 1 s
        XCTAssertLessThan(CACurrentMediaTime() - start, [name isEqual:UIApplicationWillTerminateNotification] ? 1.5 : 0.5);
        XCTAssertEqualObjects([cache objectForKey:@"k"], @"v");
        XCTAssertTrue([cache storeObject:@"w" forKey:@"k"]);
    }
}

- (void)testOpeningDoesNotHoldUpOtherDirectories {
    @autoreleasepool { XCTAssertTrue([[self multiCacheNamed:@"a"] storeObject:@"v" forKey:@"k"]); }
    [self runMainFor:0.3];
    [self holdProcessLockOf:[self pathNamed:@"a"] forSeconds:1.5];
    dispatch_group_t group = dispatch_group_create();
    NSMutableArray<HJDiskCache *> *opened = [NSMutableArray new];
    for (int i = 0; i < 4; i++) dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        HJDiskCache *cache = [self multiCacheNamed:@"a"];
        @synchronized (opened) { [opened addObject:cache]; }
    });
    [NSThread sleepForTimeInterval:0.2];
    CFTimeInterval start = CACurrentMediaTime();
    HJDiskCache *other = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"b"]];
    XCTAssertTrue([other storeObject:@"o" forKey:@"k"]);
    XCTAssertLessThan(CACurrentMediaTime() - start, 0.5);
    @synchronized (opened) { XCTAssertEqual(opened.count, 0, @"still waiting"); }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    XCTAssertEqual(opened.count, 4);
    for (HJDiskCache *cache in opened) XCTAssertEqual(cache, opened[0]);
    XCTAssertEqualObjects([opened[0] objectForKey:@"k"], @"v");
}

- (void)testAChangeWhileTheObservationIsMadeIsFound {
    for (int late = 0; late < 2; late++) {
        HJTestKeyChanges *changes = [HJTestKeyChanges new];
        __weak HJTestKeyChanges *weakChanges = changes;
        changes.beforeRegistration = ^{ // the versions were read, and the notification does not arrive
            if (!late) weakChanges.version++;
            notify_post("com.hj.cache.test.changes");
        };
        __block int calls = 0;
        HJCacheObservation *observation = [[HJCacheObservation alloc] _initWithCache:self keys:@[@"k"] changes:changes
                                                                             handler:^(NSArray<NSString *> *keys) { calls++; }];
        XCTAssertEqual(calls, 0, @"not before it is returned");
        if (late) { // too soon after that notification to send another
            [self runMainFor:0.03];
            changes.version++;
        }
        [self waitUntil:^BOOL { return calls == 1; }];
        [self runMainFor:0.2];
        XCTAssertEqual(calls, 1);
        [observation invalidate];
    }
}

@end
