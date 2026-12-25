//
//  HJKVStorageTests.m
//  HJCacheTests
//
//  Covers the storage layer: SQLite index + data files, where each type puts a value, overwrite/removal
//  bookkeeping (files and running totals), LRU trimming, recovery, file registration and concurrency.
//  The test target links sqlite3 itself to inspect and prepare databases; the library does not.
//

#import "HJCacheTestCase.h"
#import <stdatomic.h>
#import <sqlite3.h>
#import <objc/runtime.h>
#import <sys/stat.h>

@interface HJKVStorage (Testing)
- (void)_scanDataFiles;
- (void)_repairDamage;
- (void)_lock;
- (void)_unlock;
- (void)_dbClose;
- (BOOL)_claimValueFormat:(int)format;
- (BOOL)_takeItemForKey:(NSString *)key copy:(BOOL (^)(HJKVStorageItem *item, NSString *path))copy;
- (BOOL)_dbRun:(NSString *)sql bind:(int (^)(sqlite3_stmt *stmt))bind;
@end

@interface HJBatchBoundaryStorage : HJKVStorage
@property (nonatomic, copy) dispatch_block_t betweenBatches;
@property (nonatomic, weak) NSThread *batchThread;
@end

@implementation HJBatchBoundaryStorage
- (void)_unlock {
    [super _unlock];
    if (NSThread.currentThread == self.batchThread && self.betweenBatches) {
        dispatch_block_t action = self.betweenBatches;
        self.betweenBatches = nil;
        action();
    }
}
@end

/// Stands in for the system: `granted` activities, ended by the storage or by `expire`.
@interface HJActivityStorage : HJKVStorage
@property (atomic) NSInteger started, running;
@property (atomic) BOOL refuses;
@property (atomic, copy) void (^current)(BOOL expired);
@end

@implementation HJActivityStorage
- (void)_performExpiringActivity:(void (^)(BOOL expired))block {
    @synchronized (self) { self.started++; self.running++; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            self.current = block; // it runs by now: only then can its time run out
        });
        block(self.refuses);
        [NSThread sleepForTimeInterval:0.03];
        self.current = nil; // it holds the storage
        @synchronized (self) { self.running--; }
    });
}
@end

/// Calls `opened` each time the database was opened again, under the locks.
@interface HJReopeningStorage : HJKVStorage
@property (nonatomic, copy) dispatch_block_t opened;
@end
@interface HJKVStorage (HJTestOpening)
- (void)_didOpenLocked;
@end
@implementation HJReopeningStorage
- (void)_didOpenLocked {
    [super _didOpenLocked];
    if (self.opened) self.opened();
}
@end

static atomic_int gActivities, gActivitiesStarted, gCloses, gClosesWithoutActivity;

/// Counts the activities that run.
@interface NSProcessInfo (HJTesting)
- (void)hj_performExpiringActivityWithReason:(NSString *)reason usingBlock:(void (^)(BOOL expired))block;
@end
@implementation NSProcessInfo (HJTesting)
- (void)hj_performExpiringActivityWithReason:(NSString *)reason usingBlock:(void (^)(BOOL expired))block {
    [self hj_performExpiringActivityWithReason:reason usingBlock:^(BOOL expired) {
        atomic_fetch_add(&gActivities, 1);
        atomic_fetch_add(&gActivitiesStarted, 1);
        block(expired);
        atomic_fetch_sub(&gActivities, 1);
    }];
}
@end

/// Counts how often its database is closed, and how often while no activity runs.
@interface HJClosingStorage : HJKVStorage
@end
@implementation HJClosingStorage {
    BOOL _opened;
}
- (BOOL)saveItemWithKey:(NSString *)key value:(NSData *)value {
    _opened = YES;
    return [super saveItemWithKey:key value:value];
}
- (void)_dbClose {
    if (_opened) {
        atomic_fetch_add(&gCloses, 1);
        if (atomic_load(&gActivities) == 0) atomic_fetch_add(&gClosesWithoutActivity, 1);
    }
    [super _dbClose];
}
@end

@interface HJDiskCache (Testing)
- (int)_claimFormat:(int)format fileNameBlock:(NSString *(^)(NSString *key))fileNameBlock;
@end

@interface HJKVStorageTests : HJCacheTestCase
@end

@implementation HJKVStorageTests

#pragma mark - Helpers

- (NSString *)dataDirOf:(NSString *)path {
    return [path stringByAppendingPathComponent:@"data"];
}

- (HJKVStorage *)storageNamed:(NSString *)name type:(HJKVStorageType)type {
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:name] type:type];
    XCTAssertNotNil(kv);
    return kv;
}

/// Runs SQL on the database of a storage directory with a separate connection.
- (BOOL)execSQL:(NSString *)sql at:(NSString *)path {
    sqlite3 *db = NULL;
    if (sqlite3_open([path stringByAppendingPathComponent:@"manifest.sqlite"].UTF8String, &db) != SQLITE_OK) return NO;
    sqlite3_busy_timeout(db, 2000);
    int result = sqlite3_exec(db, sql.UTF8String, NULL, NULL, NULL);
    sqlite3_close(db);
    return result == SQLITE_OK;
}

/// One integer read from the database with a separate connection.
- (int64_t)intForSQL:(NSString *)sql at:(NSString *)path {
    sqlite3 *db = NULL;
    sqlite3_open([path stringByAppendingPathComponent:@"manifest.sqlite"].UTF8String, &db);
    sqlite3_busy_timeout(db, 2000); // a storage just released may still be closing on another thread
    sqlite3_stmt *stmt = NULL;
    sqlite3_prepare_v2(db, sql.UTF8String, -1, &stmt, NULL);
    int64_t value = sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : -1;
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    return value;
}

- (void)assertTotalsOf:(HJKVStorage *)kv matchDatabaseAt:(NSString *)path {
    XCTAssertEqual([kv getItemsCount], [self intForSQL:@"select count(*) from manifest;" at:path]);
    XCTAssertEqual([kv getItemsSize], [self intForSQL:@"select ifnull(sum(size), 0) from manifest;" at:path]);
}

- (BOOL)isInline:(NSString *)key at:(NSString *)path {
    NSString *sql = [NSString stringWithFormat:@"select inline_data is not null from manifest where key = '%@';", key];
    return [self intForSQL:sql at:path] == 1;
}

#pragma mark - Types

- (void)testFailedBindingLeavesPreviousMetadataUnchanged {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSData *metadata = [self dataOfLength:16 seed:1];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:metadata filename:nil extendedData:metadata]);
    NSData *large = [self dataOfLength:512 seed:2];
    [kv _lock];
    BOOL updated = [kv _dbRun:@"update manifest set extended_data = ?1 where key = 'k';" bind:^int(sqlite3_stmt *stmt) {
        sqlite3 *db = sqlite3_db_handle(stmt);
        int previous = sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 256);
        int result = sqlite3_bind_blob(stmt, 1, large.bytes, (int)large.length, SQLITE_TRANSIENT);
        sqlite3_limit(db, SQLITE_LIMIT_LENGTH, previous);
        XCTAssertEqual(result, SQLITE_TOOBIG);
        return result;
    }];
    [kv _unlock];
    XCTAssertFalse(updated);
    XCTAssertEqualObjects([kv getItemExtendedDataForKey:@"k"], metadata);
    XCTAssertTrue([kv updateItemExtendedData:large forKey:@"k"]);
    XCTAssertEqualObjects([kv getItemExtendedDataForKey:@"k"], large);
}

- (void)testBatchRemovalDoesNotDeleteKeysFromAReplacementDatabase {
    NSString *path = [self pathNamed:@"original"], *replacement = [self pathNamed:@"replacement"];
    HJBatchBoundaryStorage *kv = [[HJBatchBoundaryStorage alloc] initWithPath:path type:HJKVStorageTypeSQLite];
    NSData *original = [self dataOfLength:8 seed:1], *newValue = [self dataOfLength:8 seed:2];
    NSMutableArray<NSString *> *keys = [NSMutableArray new];
    @autoreleasepool {
        HJKVStorage *other = [[HJKVStorage alloc] initWithPath:replacement type:HJKVStorageTypeSQLite];
        for (NSUInteger i = 0; i < 300; i++) {
            NSString *key = [NSString stringWithFormat:@"k%lu", (unsigned long)i];
            [keys addObject:key];
            XCTAssertTrue([kv saveItemWithKey:key value:original]);
            XCTAssertTrue([other saveItemWithKey:key value:newValue]);
        }
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *retired = [self pathNamed:@"retired"];
    kv.batchThread = NSThread.currentThread;
    kv.betweenBatches = ^{
        XCTAssertTrue([fm moveItemAtPath:path toPath:retired error:nil]);
        XCTAssertTrue([fm moveItemAtPath:replacement toPath:path error:nil]);
    };

    XCTAssertFalse([kv removeItemForKeys:keys]);
    XCTAssertEqual([kv getItemsCount], 300);
    XCTAssertEqualObjects([kv getItemValueForKey:keys.lastObject], newValue);
}

- (void)testKeysWithEmbeddedNULRemainDistinct {
    NSString *first = @"键\0first", *second = @"键\0second";
    NSData *one = [self dataOfLength:16 seed:1], *two = [self dataOfLength:32 seed:2];
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        XCTAssertTrue([kv saveItemWithKey:first value:one]);
        XCTAssertTrue([kv saveItemWithKey:second value:two filename:@"value.bin" extendedData:nil]);
        XCTAssertTrue([kv updateItemExtendedData:one forKey:second]);
    }
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    XCTAssertEqualObjects([kv getItemValueForKey:first], one);
    XCTAssertEqualObjects([kv getItemValueForKey:second], two);
    XCTAssertEqualObjects([kv getItemExtendedDataForKey:second], one);
    XCTAssertFalse([kv itemExistForKey:@"键"]);
    XCTAssertTrue([kv removeItemForKey:first]);
    XCTAssertEqualObjects([kv getItemValueForKey:second], two);
    XCTAssertTrue([kv removeItemsLargerThanSize:16]);
    XCTAssertEqual([kv getItemsCount], 0);
}

- (void)testTypeValues {
    XCTAssertEqual(HJKVStorageTypeFile, 0);
    XCTAssertEqual(HJKVStorageTypeSQLite, 1);
    XCTAssertEqual(HJKVStorageTypeMixed, 2);
    XCTAssertNil([[HJKVStorage alloc] initWithPath:[self pathNamed:@"x"] type:(HJKVStorageType)3]);
    XCTAssertNil([[HJKVStorage alloc] initWithPath:@"" type:HJKVStorageTypeMixed]);
}

- (void)testFileTypeNeedsFilenameAndStoresFiles {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeFile];
    NSData *value = [self dataOfLength:64 seed:1];

    XCTAssertFalse([kv saveItemWithKey:@"k" value:value]);
    XCTAssertTrue([kv saveItemWithKey:@"k" value:value filename:@"k.bin" extendedData:nil]);

    HJKVStorageItem *item = [kv getItemForKey:@"k"];
    XCTAssertEqualObjects(item.value, value);
    XCTAssertEqualObjects(item.filename, @"k.bin");
    XCTAssertEqualObjects([self filesAtPath:[self dataDirOf:path]], @[@"k.bin"]);
    XCTAssertFalse([self isInline:@"k" at:path]);
}

- (void)testSQLiteTypeKeepsEverythingInTheDatabase {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeSQLite];
    NSData *value = [self dataOfLength:50000 seed:1];
    NSData *ext = [self dataOfLength:20 seed:2];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:value filename:@"k.bin" extendedData:ext]);
    XCTAssertTrue([kv saveItemWithKey:@"plain" value:[self dataOfLength:10 seed:3]]);

    HJKVStorageItem *item = [kv getItemForKey:@"k"];
    XCTAssertEqualObjects(item.value, value);
    XCTAssertEqualObjects(item.extendedData, ext);
    XCTAssertEqualObjects(item.filename, @"k.bin"); // metadata only
    XCTAssertEqual(item.size, 50000);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)0);
    XCTAssertTrue([self isInline:@"k" at:path]);
    XCTAssertTrue([[self filesAtPath:path] containsObject:@"manifest.sqlite"]);
}

- (void)testMixedTypeSmallInDatabaseNamedAsFiles {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSData *small = [self dataOfLength:100 seed:1], *large = [self dataOfLength:30000 seed:2];
    XCTAssertTrue([kv saveItemWithKey:@"small" value:small]);
    XCTAssertTrue([kv saveItemWithKey:@"large" value:large filename:@"large.bin" extendedData:[self dataOfLength:4 seed:3]]);

    XCTAssertTrue([self isInline:@"small" at:path]);
    XCTAssertFalse([self isInline:@"large" at:path]);
    XCTAssertEqualObjects([self filesAtPath:[self dataDirOf:path]], @[@"large.bin"]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"small"], small);
    XCTAssertEqualObjects([kv getItemValueForKey:@"large"], large);
    XCTAssertEqualObjects([kv getItemForKey:@"large"].extendedData, [self dataOfLength:4 seed:3]);
    XCTAssertEqual([kv getItemsSize], 30100);
}

#pragma mark - Save / get

- (void)testSaveItemObjectAndMultipleGets {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    HJKVStorageItem *item = [HJKVStorageItem new];
    item.key = @"a";
    item.value = [self dataOfLength:10 seed:3];
    XCTAssertTrue([kv saveItem:item]);
    [kv saveItemWithKey:@"b" value:[self dataOfLength:20 seed:4] filename:@"b.bin" extendedData:nil];

    NSArray *keys = @[@"a", @"b", @"missing"];
    XCTAssertEqual([kv getItemsForKeys:keys].count, (NSUInteger)2);
    XCTAssertEqual([kv getItemInfoForKeys:keys].count, (NSUInteger)2);
    NSDictionary *values = [kv getItemValueForKeys:keys];
    XCTAssertEqualObjects(values[@"a"], item.value);
    XCTAssertEqualObjects(values[@"b"], [self dataOfLength:20 seed:4]);
    XCTAssertNil([kv getItemsForKeys:@[@"missing"]]);
}

- (void)testEmptyKeyOrValueIsRejected {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    XCTAssertFalse([kv saveItemWithKey:@"" value:[self dataOfLength:4 seed:0]]);
    XCTAssertFalse([kv saveItemWithKey:@"k" value:[NSData data]]);
    XCTAssertNil([kv getItemForKey:@""]);
    XCTAssertFalse([kv itemExistForKey:@""]);
}

- (void)testKeysWithQuotesPathCharactersAndLongKeysWork {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSMutableString *longKey = [NSMutableString stringWithString:@"https://example.com/a/b?c='d'&e=\"f\"#"];
    for (int i = 0; i < 200; i++) [longKey appendString:@"x/"];
    NSData *value = [self dataOfLength:40 seed:1];
    XCTAssertTrue([kv saveItemWithKey:longKey value:value]);
    XCTAssertTrue([kv saveItemWithKey:@"键/值:1" value:value filename:@"f.bin" extendedData:nil]);
    XCTAssertEqualObjects([kv getItemValueForKey:longKey], value);
    XCTAssertEqualObjects([kv getItemValueForKey:@"键/值:1"], value);
}

- (void)testInfoDoesNotReadTheValueNorCountAsAccess {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    [kv saveItemWithKey:@"k" value:[self dataOfLength:100 seed:3] filename:nil extendedData:[self dataOfLength:8 seed:4]];
    XCTAssertTrue([self execSQL:@"update manifest set last_access_time = 1000;" at:path]);

    HJKVStorageItem *info = [kv getItemInfoForKey:@"k"];
    XCTAssertNil(info.value);
    XCTAssertEqual(info.size, 100);
    XCTAssertEqualObjects(info.extendedData, [self dataOfLength:8 seed:4]);
    XCTAssertEqual(info.accessTime, 1000);

    XCTAssertGreaterThan([kv getItemForKey:@"k"].accessTime, 1000);
    XCTAssertGreaterThan([kv getItemInfoForKey:@"k"].accessTime, 1000);
}

- (void)testExtendedDataIsReadWithoutTheValue {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSData *ext = [@"meta" dataUsingEncoding:NSUTF8StringEncoding];
    [kv saveItemWithKey:@"k" value:[self dataOfLength:5000 seed:1] filename:@"k.bin" extendedData:ext];
    NSString *dataFile = [[self dataDirOf:path] stringByAppendingPathComponent:@"k.bin"];

    // an unreadable value file proves it is not opened
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0} ofItemAtPath:dataFile error:nil];
    XCTAssertNil([NSData dataWithContentsOfFile:dataFile], @"precondition: the file cannot be read");
    XCTAssertEqualObjects([kv getItemExtendedDataForKey:@"k"], ext);
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0644} ofItemAtPath:dataFile error:nil];

    // but a missing value file is still a miss, and evicts the entry
    [[NSFileManager defaultManager] removeItemAtPath:dataFile error:nil];
    XCTAssertNil([kv getItemExtendedDataForKey:@"k"]);
    XCTAssertFalse([kv itemExistForKey:@"k"]);
    XCTAssertNil([kv getItemExtendedDataForKey:@"missing"]);
}

- (void)testLargeValuesAreReadBack {
    // above 1 MB the file is memory mapped; the content must survive removal of the file
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSData *big = [self dataOfLength:3 * 1024 * 1024 + 7 seed:8];
    [kv saveItemWithKey:@"big" value:big filename:@"big.bin" extendedData:nil];

    NSData *read = [kv getItemValueForKey:@"big"];
    XCTAssertEqualObjects(read, big);
    [kv removeItemForKey:@"big"];
    XCTAssertEqual(read.length, big.length);
    XCTAssertEqual(((const uint8_t *)read.bytes)[read.length - 1], ((const uint8_t *)big.bytes)[big.length - 1]);
}

#pragma mark - Overwrite

- (void)testOverwritingBetweenInlineAndFileLeavesNoOrphan {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    [kv saveItemWithKey:@"k" value:[self dataOfLength:10 seed:1]];
    [kv saveItemWithKey:@"k" value:[self dataOfLength:5000 seed:2] filename:@"big.bin" extendedData:nil];   // inline -> file
    XCTAssertEqualObjects([self filesAtPath:[self dataDirOf:path]], @[@"big.bin"]);
    [kv saveItemWithKey:@"k" value:[self dataOfLength:6000 seed:3] filename:@"other.bin" extendedData:nil]; // file -> file
    XCTAssertEqualObjects([self filesAtPath:[self dataDirOf:path]], @[@"other.bin"]);
    [kv saveItemWithKey:@"k" value:[self dataOfLength:20 seed:4]];                                          // file -> inline
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)0);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], [self dataOfLength:20 seed:4]);
    XCTAssertEqual([kv getItemsCount], 1);
    XCTAssertEqual([kv getItemsSize], 20);
}

- (void)testOverwritingWithoutExtendedDataDropsTheOldOne {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    [kv saveItemWithKey:@"a" value:[self dataOfLength:10 seed:1] filename:nil extendedData:[self dataOfLength:4 seed:1]];
    [kv saveItemWithKey:@"a" value:[self dataOfLength:10 seed:2]];
    XCTAssertNil([kv getItemForKey:@"a"].extendedData);
    [kv saveItemWithKey:@"b" value:[self dataOfLength:10 seed:1] filename:@"b.bin" extendedData:[self dataOfLength:4 seed:1]];
    [kv saveItemWithKey:@"b" value:[self dataOfLength:10 seed:2] filename:@"b.bin" extendedData:nil];
    XCTAssertNil([kv getItemForKey:@"b"].extendedData);
}

#pragma mark - Missing files

- (void)testMissingDataFileEvictsTheEntry {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    [kv saveItemWithKey:@"k" value:[self dataOfLength:100 seed:1] filename:@"k.bin" extendedData:nil];
    [[NSFileManager defaultManager] removeItemAtPath:[[self dataDirOf:path] stringByAppendingPathComponent:@"k.bin"] error:nil];
    XCTAssertNil([kv getItemForKey:@"k"]);
    XCTAssertFalse([kv itemExistForKey:@"k"]);
    XCTAssertEqual([kv getItemsCount], 0);
    XCTAssertEqual([kv getItemsSize], 0);
}

#pragma mark - Removal

- (void)testRemoveKeysDeletesFilesAndRows {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    for (int i = 0; i < 4; i++) {
        [kv saveItemWithKey:[NSString stringWithFormat:@"f%d", i] value:[self dataOfLength:100 seed:(uint8_t)i]
                   filename:[NSString stringWithFormat:@"f%d.bin", i] extendedData:nil];
        [kv saveItemWithKey:[NSString stringWithFormat:@"i%d", i] value:[self dataOfLength:10 seed:(uint8_t)i]];
    }
    XCTAssertTrue([kv removeItemForKey:@"f0"]);
    XCTAssertTrue([kv removeItemForKey:@"missing"]);
    XCTAssertTrue(([kv removeItemForKeys:@[@"f1", @"i1", @"f1", @"nope"]]));
    XCTAssertEqualObjects([self filesAtPath:[self dataDirOf:path]], (@[@"f2.bin", @"f3.bin"]));
    XCTAssertEqual([kv getItemsCount], 5);
    XCTAssertEqual([kv getItemsSize], 230);
}

- (void)testRemoveItemsLargerThanSizeAndEarlierThanTime {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    for (int i = 1; i <= 6; i++) {
        NSString *key = [NSString stringWithFormat:@"k%d", i];
        [kv saveItemWithKey:key value:[self dataOfLength:(NSUInteger)(i * 10) seed:(uint8_t)i]
                   filename:(i % 2 ? [key stringByAppendingString:@".bin"] : nil) extendedData:nil];
    }
    XCTAssertTrue([kv removeItemsLargerThanSize:40]); // k5 (file), k6
    XCTAssertFalse([kv itemExistForKey:@"k5"]);
    XCTAssertFalse([kv itemExistForKey:@"k6"]);
    XCTAssertEqualObjects([self filesAtPath:[self dataDirOf:path]], (@[@"k1.bin", @"k3.bin"]));

    XCTAssertTrue([self execSQL:@"update manifest set last_access_time = 100 where key in ('k1', 'k2');" at:path]);
    XCTAssertTrue([kv removeItemsEarlierThanTime:200]);
    XCTAssertFalse([kv itemExistForKey:@"k1"]);
    XCTAssertTrue([kv itemExistForKey:@"k3"]);
    XCTAssertEqualObjects([self filesAtPath:[self dataDirOf:path]], @[@"k3.bin"]);
    [self assertTotalsOf:kv matchDatabaseAt:path];

    XCTAssertTrue([kv removeItemsLargerThanSize:0]); // all
    XCTAssertEqual([kv getItemsCount], 0);
}

- (void)testTrimRemovesLeastRecentlyAccessedFirst {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    for (int i = 0; i < 10; i++) {
        NSString *key = [NSString stringWithFormat:@"k%d", i];
        [kv saveItemWithKey:key value:[self dataOfLength:100 seed:(uint8_t)i]
                   filename:(i % 2 ? [key stringByAppendingString:@".bin"] : nil) extendedData:nil];
        NSString *sql = [NSString stringWithFormat:@"update manifest set last_access_time = %d where key = '%@';", 1000 + i, key];
        XCTAssertTrue([self execSQL:sql at:path]);
    }
    XCTAssertTrue([kv removeItemsToFitCount:7]);
    XCTAssertEqual([kv getItemsCount], 7);
    for (int i = 0; i < 3; i++) XCTAssertFalse(([kv itemExistForKey:[NSString stringWithFormat:@"k%d", i]]));

    XCTAssertTrue([kv removeItemsToFitSize:450]);
    XCTAssertEqual([kv getItemsSize], 400);
    for (int i = 3; i < 6; i++) XCTAssertFalse(([kv itemExistForKey:[NSString stringWithFormat:@"k%d", i]]));
    for (int i = 6; i < 10; i++) XCTAssertTrue(([kv itemExistForKey:[NSString stringWithFormat:@"k%d", i]]));
    XCTAssertEqualObjects([self filesAtPath:[self dataDirOf:path]], (@[@"k7.bin", @"k9.bin"]));

    XCTAssertTrue([kv removeItemsToFitCount:100]); // nothing to do
    XCTAssertTrue([kv removeItemsToFitSize:0]);    // all
    XCTAssertEqual([kv getItemsCount], 0);
}

- (void)testRemoveAllItems {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    for (int i = 0; i < 5; i++) {
        [kv saveItemWithKey:[NSString stringWithFormat:@"k%d", i] value:[self dataOfLength:10 seed:1]
                   filename:[NSString stringWithFormat:@"k%d.bin", i] extendedData:nil];
        [kv saveItemWithKey:[NSString stringWithFormat:@"i%d", i] value:[self dataOfLength:10 seed:1]];
    }
    XCTAssertTrue([kv removeAllItems]);
    XCTAssertEqual([kv getItemsCount], 0);
    XCTAssertEqual([kv getItemsSize], 0);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)0);
    // still usable afterwards
    XCTAssertTrue([kv saveItemWithKey:@"again" value:[self dataOfLength:10 seed:2]]);
    XCTAssertEqual([kv getItemsCount], 1);
    XCTAssertTrue([self waitUntil:^BOOL{ return [self filesAtPath:[path stringByAppendingPathComponent:@"trash"]].count == 0; } timeout:5]);
}

- (void)testRemoveAllItemsWithProgress {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    for (int i = 0; i < 100; i++) [kv saveItemWithKey:[NSString stringWithFormat:@"k%d", i] value:[self dataOfLength:10 seed:1]];
    __block int lastRemoved = 0, lastTotal = 0, calls = 0;
    __block BOOL ended = NO, endError = YES;
    [kv removeAllItemsWithProgressBlock:^(int removeCount, int totalCount) {
        lastRemoved = removeCount;
        lastTotal = totalCount;
        calls++;
        XCTAssertGreaterThanOrEqual([kv getItemsCount], 0); // the storage may be used from the callback
    } endBlock:^(BOOL error) {
        ended = YES;
        endError = error;
    }];
    XCTAssertTrue(ended);
    XCTAssertFalse(endError);
    XCTAssertEqual(lastRemoved, 100);
    XCTAssertEqual(lastTotal, 100);
    XCTAssertGreaterThan(calls, 1);
    XCTAssertEqual([kv getItemsCount], 0);

    __block BOOL emptyEnded = NO;
    [kv removeAllItemsWithProgressBlock:nil endBlock:^(BOOL error) { emptyEnded = !error; }];
    XCTAssertTrue(emptyEnded);
}

#pragma mark - Running totals

- (void)testRunningTotalsStayInStepWithTheTable {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    for (int i = 0; i < 30; i++) {
        NSString *key = [NSString stringWithFormat:@"k%d", i];
        [kv saveItemWithKey:key value:[self dataOfLength:(NSUInteger)(10 + i) seed:(uint8_t)i]
                   filename:(i % 3 == 0 ? [key stringByAppendingString:@".bin"] : nil) extendedData:nil];
    }
    [self assertTotalsOf:kv matchDatabaseAt:path];
    [kv saveItemWithKey:@"k0" value:[self dataOfLength:500 seed:1]];                              // file -> inline, larger
    [kv saveItemWithKey:@"k1" value:[self dataOfLength:1 seed:1] filename:@"k1.bin" extendedData:nil]; // inline -> file, smaller
    [self assertTotalsOf:kv matchDatabaseAt:path];
    [kv removeItemForKey:@"k2"];
    [kv removeItemForKey:@"missing"];
    [kv removeItemForKeys:@[@"k3", @"k4", @"k3", @"nope"]];
    [self assertTotalsOf:kv matchDatabaseAt:path];
    [kv removeItemsLargerThanSize:35];
    [self assertTotalsOf:kv matchDatabaseAt:path];
    XCTAssertTrue([self execSQL:@"update manifest set last_access_time = 5 where key in ('k5', 'k6');" at:path]);
    [kv removeItemsEarlierThanTime:10];
    [self assertTotalsOf:kv matchDatabaseAt:path];
    [kv removeItemsToFitCount:10];
    [self assertTotalsOf:kv matchDatabaseAt:path];
    [kv removeItemsToFitSize:150];
    [self assertTotalsOf:kv matchDatabaseAt:path];
    // a missing file found on read
    [kv saveItemWithKey:@"lost" value:[self dataOfLength:70 seed:4] filename:@"lost.bin" extendedData:nil];
    [[NSFileManager defaultManager] removeItemAtPath:[[self dataDirOf:path] stringByAppendingPathComponent:@"lost.bin"] error:nil];
    XCTAssertNil([kv getItemValueForKey:@"lost"]);
    [self assertTotalsOf:kv matchDatabaseAt:path];
    [kv removeAllItems];
    XCTAssertEqual([kv getItemsCount], 0);
    XCTAssertEqual([kv getItemsSize], 0);
    [kv saveItemWithKey:@"a" value:[self dataOfLength:42 seed:1]];
    [self assertTotalsOf:kv matchDatabaseAt:path];

    // loaded from the table when opened again
    kv = nil;
    HJKVStorage *reopened = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    XCTAssertEqual([reopened getItemsCount], 1);
    XCTAssertEqual([reopened getItemsSize], 42);
}

#pragma mark - Persistence and recovery

- (void)testDataSurvivesReopen {
    NSString *path = [self pathNamed:@"s"];
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        [kv saveItemWithKey:@"a" value:[self dataOfLength:10 seed:1] filename:nil extendedData:[self dataOfLength:3 seed:1]];
        [kv saveItemWithKey:@"b" value:[self dataOfLength:5000 seed:2] filename:@"b.bin" extendedData:nil];
    }
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    XCTAssertEqualObjects([kv getItemForKey:@"a"].extendedData, [self dataOfLength:3 seed:1]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"b"], [self dataOfLength:5000 seed:2]);
    XCTAssertTrue([kv flushManifest]);
}

- (void)testWriteAheadLogIsMergedOutsideOfTheLock {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeSQLite];
    for (int i = 0; i < 300; i++) [kv saveItemWithKey:[NSString stringWithFormat:@"k%d", i] value:[self dataOfLength:4096 seed:(uint8_t)i]];
    NSString *db = [path stringByAppendingPathComponent:@"manifest.sqlite"];
    // background checkpoints (every 128 writes / 4MB) and flushManifest copy the pages into the database file
    XCTAssertTrue([kv flushManifest]);
    unsigned long long size = [[NSFileManager defaultManager] attributesOfItemAtPath:db error:nil].fileSize;
    XCTAssertGreaterThan(size, 300ull * 4096);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k299"], [self dataOfLength:4096 seed:(uint8_t)299]);
}

- (void)testCorruptedDatabaseResetsTheStorage {
    NSString *path = [self pathNamed:@"s"];
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        [kv saveItemWithKey:@"a" value:[self dataOfLength:5000 seed:2] filename:@"a.bin" extendedData:nil];
    }
    for (NSString *name in @[@"manifest.sqlite-wal", @"manifest.sqlite-shm"]) {
        [[NSFileManager defaultManager] removeItemAtPath:[path stringByAppendingPathComponent:name] error:nil];
    }
    [[@"this is not a database, just garbage bytes that fill the header" dataUsingEncoding:NSUTF8StringEncoding]
        writeToFile:[path stringByAppendingPathComponent:@"manifest.sqlite"] atomically:YES];

    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    XCTAssertNotNil(kv);
    XCTAssertEqual([kv getItemsCount], 0);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)0, @"orphaned data files are dropped");
    XCTAssertTrue([kv saveItemWithKey:@"b" value:[self dataOfLength:10 seed:1]]);
    XCTAssertEqual([kv getItemsCount], 1);
}

/// A storage with one inline and one file item, closed. Returns its path.
- (NSString *)closedStorageWithTwoItemsNamed:(NSString *)name {
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        XCTAssertTrue([kv saveItemWithKey:@"small" value:[self dataOfLength:100 seed:1]]);
        XCTAssertTrue([kv saveItemWithKey:@"big" value:[self dataOfLength:50000 seed:2] filename:@"big.bin" extendedData:nil]);
    }
    return [self pathNamed:name];
}

- (void)assertTwoItemsIn:(HJKVStorage *)kv {
    XCTAssertEqual([kv getItemsCount], 2);
    XCTAssertEqualObjects([kv getItemValueForKey:@"small"], [self dataOfLength:100 seed:1]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"big"], [self dataOfLength:50000 seed:2]);
}

/// An unreadable version file (e.g. data protection before the first unlock): nothing is wiped, the storage opens later.
- (void)testUnreadableVersionFileKeepsTheStorage {
    NSString *path = [self closedStorageWithTwoItemsNamed:@"s"];
    NSString *version = [path stringByAppendingPathComponent:@"version"];
    chmod(version.fileSystemRepresentation, 0);
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    XCTAssertNotNil(kv, @"created unopened, not nil");
    kv.errorLogsEnabled = NO;
    XCTAssertNil([kv getItemValueForKey:@"small"], @"unopened: a miss");
    XCTAssertFalse([kv saveItemWithKey:@"new" value:[self dataOfLength:10 seed:3]], @"unopened: a write fails");
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)1, @"nothing removed");
    chmod(version.fileSystemRepresentation, 0644);
    // opened on an access once kMinReopenInterval (2s) has passed
    XCTAssertTrue([self waitUntil:^BOOL{ return [kv getItemsCount] == 2; } timeout:5]);
    [self assertTwoItemsIn:kv];
    XCTAssertTrue([kv saveItemWithKey:@"new" value:[self dataOfLength:10 seed:3]]);
}

/// A database that cannot be opened now (no permission): nothing is wiped.
- (void)testUnopenableDatabaseKeepsTheStorage {
    NSString *path = [self closedStorageWithTwoItemsNamed:@"s"];
    NSString *db = [path stringByAppendingPathComponent:@"manifest.sqlite"];
    chmod(db.fileSystemRepresentation, 0);
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    XCTAssertNotNil(kv);
    kv.errorLogsEnabled = NO;
    XCTAssertEqual([kv getItemsCount], 0);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)1, @"nothing removed");
    chmod(db.fileSystemRepresentation, 0644);
    XCTAssertTrue([self waitUntil:^BOOL{ return [kv getItemsCount] == 2; } timeout:5]);
    [self assertTwoItemsIn:kv];
    // and the next launch opens it at once
    kv = nil;
    [self assertTwoItemsIn:[self storageNamed:@"s" type:HJKVStorageTypeMixed]];
}

/// removeAllItems on a storage that is not opened yet wipes it (and opens a new one), but not while its version cannot
/// be read: it may be of a later release.
- (void)testRemoveAllOnAnUnopenedStorage {
    NSString *path = [self closedStorageWithTwoItemsNamed:@"s"];
    NSString *version = [path stringByAppendingPathComponent:@"version"];
    chmod(version.fileSystemRepresentation, 0);
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    kv.errorLogsEnabled = NO;
    XCTAssertFalse([kv removeAllItems]);
    __block BOOL failed = NO;
    [kv removeAllItemsWithProgressBlock:nil endBlock:^(BOOL error) { failed = error; }];
    XCTAssertTrue(failed);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)1, @"nothing removed");
    chmod(version.fileSystemRepresentation, 0644);
    XCTAssertEqual([self intForSQL:@"select count(*) from manifest;" at:path], 2);
    XCTAssertTrue([kv removeAllItems]);
    XCTAssertEqual([kv getItemsCount], 0);
    XCTAssertTrue([kv saveItemWithKey:@"new" value:[self dataOfLength:10 seed:3]]);
    XCTAssertEqual([kv getItemsCount], 1);
}

- (void)testFileWritesRequireAValidFilenameComponent {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeFile];
    NSData *value = [self dataOfLength:64 seed:1];
    NSString *longName = [@"" stringByPaddingToLength:256 withString:@"a" startingAtIndex:0];
    for (NSString *filename in @[@".", @"label\0.bin", longName]) {
        XCTAssertFalse([kv saveItemWithKey:@"k" value:value filename:filename extendedData:nil]);
    }
    XCTAssertEqual([kv getItemsCount], 0);
}

/// ':' and '\\' are ordinary characters of a file name, and the limit is 255 characters, not bytes.
- (void)testFilenamesWithColonsBackslashesAndManyBytes {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeFile];
    NSString *cjk = [@"" stringByPaddingToLength:100 withString:@"\u56FE" startingAtIndex:0];
    for (NSString *filename in @[@"a.jpg:large", @"a\\b.bin", cjk]) {
        NSData *first = [self dataOfLength:64 seed:1], *second = [self dataOfLength:64 seed:2];
        XCTAssertTrue([kv saveItemWithKey:filename value:first filename:filename extendedData:nil]);
        XCTAssertEqualObjects([kv getItemFilePathForKey:filename].lastPathComponent, filename);
        XCTAssertEqualObjects([kv getItemValueForKey:filename], first);
        XCTAssertTrue([kv saveItemWithKey:filename value:second filename:filename extendedData:nil]);
        XCTAssertEqualObjects([kv getItemValueForKey:filename], second);
        XCTAssertTrue([kv removeItemForKey:filename]);
    }
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, 0u);
}

/// Entries of earlier versions with such names stay readable, and their files go with them.
- (void)testEarlierEntriesWithColonsAreReadAndCleanedUp {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeFile];
    NSData *value = [self dataOfLength:64 seed:1];
    for (NSString *name in @[@"old.jpg:large", @"orphan.jpg:large"]) {
        XCTAssertTrue([value writeToFile:[[self dataDirOf:path] stringByAppendingPathComponent:name] atomically:NO]);
    }
    XCTAssertTrue([self execSQL:@"insert into manifest (key, filename, size) values ('old', 'old.jpg:large', 64);" at:path]);

    XCTAssertEqualObjects([kv getItemValueForKey:@"old"], value);
    [kv _scanDataFiles];
    XCTAssertEqualObjects([self filesAtPath:[self dataDirOf:path]], @[@"old.jpg:large"]);
    XCTAssertTrue([kv removeItemForKey:@"old"]);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, 0u);
}

- (void)testFailedFileOverwriteKeepsThePreviousFileAndRow {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeFile];
    NSData *original = [self dataOfLength:64 seed:1];
    NSData *metadata = [self dataOfLength:8 seed:3];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:original filename:@"k.bin" extendedData:metadata]);
    NSString *originalPath = [kv getItemFilePathForKey:@"k"];
    XCTAssertTrue([self execSQL:@"create trigger reject_save before update on manifest "
                               "begin select raise(abort, 'test write failure'); end;" at:path]);

    XCTAssertFalse([kv saveItemWithKey:@"k" value:[self dataOfLength:128 seed:2] filename:@"k.bin" extendedData:nil]);
    XCTAssertEqualObjects([kv getItemFilePathForKey:@"k"], originalPath);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], original);
    XCTAssertEqualObjects([kv getItemExtendedDataForKey:@"k"], metadata);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, 1u);
    [self assertTotalsOf:kv matchDatabaseAt:path];
}

- (void)testPreferredFilenameCanBeSharedByCallersWithoutSharingTheirFiles {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeFile];
    NSData *first = [self dataOfLength:64 seed:1];
    NSData *second = [self dataOfLength:64 seed:2];
    XCTAssertTrue([kv saveItemWithKey:@"a" value:first filename:@"shared.bin" extendedData:nil]);
    XCTAssertTrue([kv saveItemWithKey:@"b" value:second filename:@"shared.bin" extendedData:nil]);
    XCTAssertNotEqualObjects([kv getItemFilePathForKey:@"a"], [kv getItemFilePathForKey:@"b"]);
    XCTAssertEqualObjects([kv getItemFilePathForKey:@"b"].pathExtension, @"bin");
    XCTAssertEqualObjects([kv getItemValueForKey:@"a"], first);
    XCTAssertTrue([kv removeItemForKey:@"a"]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"b"], second);
}

- (void)testRemovingALegacySharedRowKeepsTheRemainingFile {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeFile];
    NSData *value = [self dataOfLength:64 seed:1];
    XCTAssertTrue([kv saveItemWithKey:@"owner" value:value filename:@"shared.bin" extendedData:nil]);
    XCTAssertTrue([self execSQL:@"insert into manifest (key, filename, size) values ('legacy', 'shared.bin', 64);" at:path]);

    XCTAssertTrue([kv removeItemForKey:@"legacy"]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"owner"], value);
    XCTAssertTrue([kv removeItemForKey:@"owner"]);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, 0u);
}

/// Two rows of an earlier version that spell one file differently (composed / decomposed): the file belongs to the row
/// that wrote it last, and stays when the other one is removed.
- (void)testRemovingARowWithAnotherSpellingKeepsTheFile {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeFile];
    NSData *value = [self dataOfLength:64 seed:1];
    XCTAssertTrue([kv saveItemWithKey:@"owner" value:value filename:@"\u00e9.bin" extendedData:nil]);
    for (NSString *fileID in @[@"null", @"1"]) { // written before ids existed; replaced by the owner's write
        NSString *sql = [NSString stringWithFormat:@"insert into manifest (key, filename, size, file_id) values ('other', 'e\u0301.bin', 64, %@);", fileID];
        XCTAssertTrue([self execSQL:sql at:path]);
        XCTAssertTrue([kv removeItemForKey:@"other"]);
        XCTAssertEqualObjects([kv getItemValueForKey:@"owner"], value);
    }
    [kv _scanDataFiles];
    XCTAssertEqualObjects([kv getItemValueForKey:@"owner"], value);
    XCTAssertTrue([kv removeItemForKey:@"owner"]);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, 0u);
}

/// Small files are unlinked in place, larger ones go through trash/; neither leaves anything behind, and data that
/// is still mapped stays readable.
- (void)testSmallAndLargeFilesAreRemoved {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeFile];
    for (NSNumber *length in @[@1000, @(256 * 1024), @(256 * 1024 + 1), @(3 * 1024 * 1024)]) {
        NSData *first = [self dataOfLength:length.unsignedIntegerValue seed:1], *second = [self dataOfLength:length.unsignedIntegerValue seed:2];
        XCTAssertTrue([kv saveItemWithKey:@"k" value:first filename:@"k.bin" extendedData:nil]);
        NSData *read = [kv getItemValueForKey:@"k"];
        XCTAssertTrue([kv saveItemWithKey:@"k" value:second filename:@"k.bin" extendedData:nil]);
        XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, 1u);
        XCTAssertTrue([kv removeItemForKey:@"k"]);
        XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, 0u);
        XCTAssertTrue([read isEqualToData:first]);
    }
    XCTAssertTrue([self waitUntil:^BOOL{ return [self filesAtPath:[path stringByAppendingPathComponent:@"trash"]].count == 0; } timeout:5]);
}

/// An overwrite updates the row in place: nothing of the previous value may stay in its columns.
- (void)testOverwriteLeavesNothingOfThePreviousRow {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSData *small = [self dataOfLength:100 seed:1], *large = [self dataOfLength:30000 seed:2], *ext = [self dataOfLength:8 seed:3];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:large filename:@"k.bin" extendedData:ext]);
    XCTAssertTrue([kv saveItemWithKey:@"k" value:small]);
    HJKVStorageItem *item = [kv getItemForKey:@"k"];
    XCTAssertEqualObjects(item.value, small);
    XCTAssertNil(item.filename);
    XCTAssertNil(item.extendedData);
    XCTAssertEqual([self intForSQL:@"select count(*) from manifest where file_id is null and filename is null;" at:path], 1);
    XCTAssertTrue([kv saveItemWithKey:@"k" value:large filename:@"k.bin" extendedData:nil]);
    XCTAssertFalse([self isInline:@"k" at:path]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], large);
    [self assertTotalsOf:kv matchDatabaseAt:path];
}

- (void)testFailedBatchRemovalKeepsFilesOfRolledBackRows {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeFile];
    NSData *first = [self dataOfLength:64 seed:1];
    NSData *second = [self dataOfLength:128 seed:2];
    XCTAssertTrue([kv saveItemWithKey:@"first" value:first filename:@"first.bin" extendedData:nil]);
    XCTAssertTrue([kv saveItemWithKey:@"second" value:second filename:@"second.bin" extendedData:nil]);
    XCTAssertTrue([self execSQL:@"create trigger reject_delete before delete on manifest when old.key = 'second' "
                               "begin select raise(abort, 'test delete failure'); end;" at:path]);

    NSArray<NSString *> *keys = @[@"first", @"second"];
    XCTAssertFalse([kv removeItemForKeys:keys]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"first"], first);
    XCTAssertEqualObjects([kv getItemValueForKey:@"second"], second);
    [self assertTotalsOf:kv matchDatabaseAt:path];
}

/// An externally replaced file must never be read with the old row's metadata.
- (void)testDataFileReplacedWithoutItsRowIsAMiss {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSData *ext = [self dataOfLength:8 seed:9];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:[self dataOfLength:30000 seed:1] filename:@"k.bin" extendedData:ext]);
    XCTAssertTrue([kv saveItemWithKey:@"same" value:[self dataOfLength:30000 seed:1] filename:@"same.bin" extendedData:ext]);
    // Another file of the same size takes the place of the indexed one.
    for (NSString *name in @[@"k.bin", @"same.bin"]) {
        NSString *tmp = [path stringByAppendingPathComponent:@"other"];
        [[self dataOfLength:30000 seed:7] writeToFile:tmp atomically:NO];
        XCTAssertEqual(rename(tmp.fileSystemRepresentation, [[self dataDirOf:path] stringByAppendingPathComponent:name].fileSystemRepresentation), 0);
    }
    XCTAssertNil([kv getItemFilePathForKey:@"k"]);
    XCTAssertNil([kv getItemExtendedDataForKey:@"same"]);
    XCTAssertNil([kv getItemForKey:@"k"], @"not the old value, not the new one with the old metadata");
    XCTAssertNil([kv getItemForKey:@"same"]);
    XCTAssertFalse([kv itemExistForKey:@"k"], @"the row is dropped");
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)0, @"the foreign files go too");
    [self assertTotalsOf:kv matchDatabaseAt:path];
    // a normal overwrite is of course not affected
    XCTAssertTrue([kv saveItemWithKey:@"k" value:[self dataOfLength:30000 seed:3] filename:@"k.bin" extendedData:nil]);
    XCTAssertTrue([kv saveItemWithKey:@"k" value:[self dataOfLength:2000000 seed:4] filename:@"k.bin" extendedData:nil]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], [self dataOfLength:2000000 seed:4], @"mapped read");
}

/// Rows of older versions (no file id) and files restored from a backup (new inodes) are not treated as replaced.
- (void)testRowsWithoutFileIDAndRestoredFilesAreKept {
    NSString *path = [self closedStorageWithTwoItemsNamed:@"s"];
    // an older version's row: no file id
    XCTAssertTrue([self execSQL:@"update manifest set file_id = null;" at:path]);
    [self assertTwoItemsIn:[self storageNamed:@"s" type:HJKVStorageTypeMixed]];
    // a restore: every file recreated (new inodes), the database file included
    NSString *copy = [self pathNamed:@"copy"];
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        XCTAssertTrue([kv saveItemWithKey:@"big" value:[self dataOfLength:50000 seed:2] filename:@"big.bin" extendedData:nil]);
        XCTAssertTrue([kv flushManifest]);
    }
    XCTAssertGreaterThan([self intForSQL:@"select file_id from manifest where key = 'big';" at:path], 0);
    XCTAssertTrue([[NSFileManager defaultManager] copyItemAtPath:path toPath:copy error:nil]);
    // copyItemAtPath clones: make sure every file of the copy is a new file
    for (NSString *rel in [[NSFileManager defaultManager] subpathsAtPath:copy]) {
        NSString *file = [copy stringByAppendingPathComponent:rel];
        BOOL dir = NO;
        if ([[NSFileManager defaultManager] fileExistsAtPath:file isDirectory:&dir] && !dir) {
            NSData *bytes = [NSData dataWithContentsOfFile:file];
            [[NSFileManager defaultManager] removeItemAtPath:file error:nil];
            [bytes writeToFile:file atomically:NO];
        }
    }
    HJKVStorage *restored = [self storageNamed:@"copy" type:HJKVStorageTypeMixed];
    [self assertTwoItemsIn:restored];
    XCTAssertEqual([self intForSQL:@"select count(*) from manifest where file_id is not null;" at:copy], 0, @"ids dropped");
}

/// What killed processes leave (an orphan file, a row whose file is gone, a row with another file) is cleaned up
/// by the scan of the next launch, which leaves everything else alone.
- (void)testScanAtOpenRemovesWhatAKilledProcessLeft {
    NSString *path = [self pathNamed:@"s"];
    NSString *data = [self dataDirOf:path];
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        for (int i = 0; i < 20; i++) {
            NSString *key = [NSString stringWithFormat:@"k%d", i];
            XCTAssertTrue([kv saveItemWithKey:key value:[self dataOfLength:30000 seed:(uint8_t)i] filename:[key stringByAppendingString:@".bin"] extendedData:nil]);
        }
        XCTAssertTrue([kv saveItemWithKey:@"inline" value:[self dataOfLength:10 seed:1]]);
    }
    [[self dataOfLength:5000 seed:1] writeToFile:[data stringByAppendingPathComponent:@"orphan.bin"] atomically:NO];
    [[NSFileManager defaultManager] removeItemAtPath:[data stringByAppendingPathComponent:@"k1.bin"] error:nil];
    NSString *tmp = [path stringByAppendingPathComponent:@"other"];
    [[self dataOfLength:30000 seed:99] writeToFile:tmp atomically:NO];
    rename(tmp.fileSystemRepresentation, [data stringByAppendingPathComponent:@"k2.bin"].fileSystemRepresentation);

    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    XCTAssertEqual([kv getItemsCount], 21, @"not before the scan");
    XCTAssertTrue([self waitUntil:^BOOL{ return [kv getItemsCount] == 19; } timeout:10], @"k1, k2 rows removed");
    XCTAssertTrue([self waitUntil:^BOOL{ return [self filesAtPath:data].count == 18; } timeout:10], @"orphan and k2's foreign file gone");
    XCTAssertFalse([[self filesAtPath:data] containsObject:@"orphan.bin"]);
    for (int i = 3; i < 20; i++) {
        NSString *key = [NSString stringWithFormat:@"k%d", i];
        XCTAssertEqualObjects([kv getItemValueForKey:key], [self dataOfLength:30000 seed:(uint8_t)i]);
    }
    XCTAssertEqualObjects([kv getItemValueForKey:@"k0"], [self dataOfLength:30000 seed:0]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"inline"], [self dataOfLength:10 seed:1]);
    [self assertTotalsOf:kv matchDatabaseAt:path];
}

/// A restored backup has rows without a file id. One whose file the directory lists in the other Unicode form is found
/// by the file system, so neither the scan nor the removal of another row may take its file for a leftover.
- (void)testARowWithoutAnIDKeepsItsFileUnderAnotherSpelling {
    NSString *path = [self pathNamed:@"s"], *data = [self dataDirOf:path];
    NSString *composed = @"\u00e9.bin", *decomposed = @"e\u0301.bin";
    NSData *value = [self dataOfLength:30000 seed:1];
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeFile];
        XCTAssertTrue([kv saveItemWithKey:@"k" value:value filename:composed extendedData:nil]);
    }
    XCTAssertEqual(rename([data stringByAppendingPathComponent:composed].fileSystemRepresentation,
                          [data stringByAppendingPathComponent:decomposed].fileSystemRepresentation), 0);
    XCTAssertFalse([[self filesAtPath:data].firstObject isEqualToString:composed], @"listed in the other form");
    XCTAssertTrue([self execSQL:@"update hj_meta set value = 1 where name = 'db_file_id';" at:path]); // as after a restore
    [[self dataOfLength:5000 seed:1] writeToFile:[data stringByAppendingPathComponent:@"orphan.bin"] atomically:NO];

    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeFile];
    XCTAssertEqual([self intForSQL:@"select count(*) from manifest where file_id is not null;" at:path], 0);
    [kv _scanDataFiles];
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], value);
    XCTAssertEqual([self filesAtPath:data].count, 1u, @"the orphan is gone");

    NSString *sql = [NSString stringWithFormat:@"insert into manifest (key, filename, size) values ('stale', '%@', 30000);", decomposed];
    XCTAssertTrue([self execSQL:sql at:path]);
    XCTAssertTrue([kv removeItemForKey:@"stale"]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], value);
    XCTAssertTrue([kv removeItemForKey:@"k"]);
    [kv _scanDataFiles];
    XCTAssertEqual([self filesAtPath:data].count, 0u);
}

/// The storage cannot be opened when the format is claimed, and turns out to hold the other one: it stays closed.
- (void)testAFormatThatDiffersOnceTheStorageOpensKeepsItClosed {
    NSString *path = [self pathNamed:@"s"], *db = [path stringByAppendingPathComponent:@"manifest.sqlite"];
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        XCTAssertTrue([kv _claimValueFormat:2]);
        XCTAssertTrue([kv saveItemWithKey:@"k" value:[self dataOfLength:10 seed:1]]);
    }
    chmod(db.fileSystemRepresentation, 0);
    for (NSNumber *format in @[@1, @2]) @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        kv.errorLogsEnabled = NO;
        XCTAssertNil([kv getItemValueForKey:@"k"], @"not open yet");
        XCTAssertTrue([kv _claimValueFormat:format.intValue], @"it cannot be told yet");
        chmod(db.fileSystemRepresentation, 0644);
        if (format.intValue == 2) {
            XCTAssertTrue([self waitUntil:^BOOL{ return [kv getItemValueForKey:@"k"] != nil; } timeout:10]);
        } else {
            [self waitUntil:^BOOL{ return [kv getItemValueForKey:@"k"] != nil; } timeout:3]; // past the retry interval
            XCTAssertNil([kv getItemValueForKey:@"k"]);
            XCTAssertFalse([kv saveItemWithKey:@"other" value:[self dataOfLength:10 seed:2]]);
            chmod(db.fileSystemRepresentation, 0);
        }
    }
    XCTAssertEqual([self intForSQL:@"select count(*) from manifest;" at:path], 1);
    XCTAssertEqual([self intForSQL:@"select value from hj_meta where name = 'value_format';" at:path], 2);
}

/// Two old rows without ids spell one file in ways the file system takes for one name, neither of them normalized:
/// removing, overwriting or batch-removing one keeps the file of the other.
- (void)testRemovingARowWithoutAnIDKeepsAFileAnotherOneLeadsTo {
    NSArray *spellings = @[@[@"\u1eb9\u0302.bin", @"\u00ea\u0323.bin"], @[@"\u00ea\u0323.bin", @"\u1ec7.bin"], @[@"\u00e9.bin", @"e\u0301.bin"]];
    for (NSUInteger i = 0; i < spellings.count * 3; i++) {
        NSArray *pair = spellings[i / 3];
        NSString *name = [NSString stringWithFormat:@"s%lu", (unsigned long)i], *path = [self pathNamed:name];
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeFile];
        NSData *value = [self dataOfLength:30000 seed:1];
        XCTAssertTrue([kv saveItemWithKey:@"keep" value:value filename:pair[0] extendedData:nil]);
        XCTAssertTrue([kv saveItemWithKey:@"plain" value:value filename:@"plain.bin" extendedData:nil]);
        NSString *sql = [NSString stringWithFormat:@"insert into manifest (key, filename, size) values ('other', '%@', 30000); update manifest set file_id = null;", pair[1]];
        XCTAssertTrue([self execSQL:sql at:path]);
        XCTAssertEqualObjects([kv getItemValueForKey:@"other"], value, @"one file");
        if (i % 3 == 0) XCTAssertTrue([kv removeItemForKey:@"other"]);
        else if (i % 3 == 1) XCTAssertTrue([kv saveItemWithKey:@"other" value:[self dataOfLength:100 seed:2] filename:@"new.bin" extendedData:nil]);
        else XCTAssertTrue([kv removeItemForKeys:(@[@"other", @"plain"])]);
        XCTAssertEqualObjects([kv getItemValueForKey:@"keep"], value, @"%lu", (unsigned long)i);
        XCTAssertTrue([kv removeItemForKeys:(@[@"keep", @"other", @"plain"])]);
        XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, 0u, @"%lu", (unsigned long)i);
    }
}

/// Puts the directory `name` in place of the one of `path`, which is moved to `path`-moved.
- (void)replace:(NSString *)path with:(NSString *)name {
    NSFileManager *manager = [NSFileManager defaultManager];
    XCTAssertTrue([manager moveItemAtPath:path toPath:[path stringByAppendingString:@"-moved"] error:nil]);
    XCTAssertTrue([manager moveItemAtPath:[self pathNamed:name] toPath:path error:nil]);
}

/// Creates a storage of `count` file entries "k0"... in the directory `name`, and closes it.
- (void)fillStorageNamed:(NSString *)name count:(int)count seed:(uint32_t)seed {
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        for (int i = 0; i < count; i++) {
            NSString *key = [NSString stringWithFormat:@"k%d", i];
            NSString *filename = [NSString stringWithFormat:@"%u-%@.bin", seed, key];
            XCTAssertTrue([kv saveItemWithKey:key value:[self dataOfLength:500 seed:seed + i] filename:filename extendedData:nil]);
        }
    }
}

/// The directory is replaced before the scan of the data files runs: nothing is removed, neither the files of the new
/// directory nor the rows of the old one. The next change opens the new one, and its own scan still cleans it.
- (void)testScanLeavesAReplacedDirectoryAlone {
    for (int scheduled = 0; scheduled < 2; scheduled++) {
        NSString *name = [NSString stringWithFormat:@"s%d", scheduled], *next = [name stringByAppendingString:@"-next"], *path = [self pathNamed:name];
        [self fillStorageNamed:name count:3 seed:1];
        [self fillStorageNamed:next count:5 seed:100];
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        XCTAssertEqual([kv getItemsCount], 3);
        [self replace:path with:next];
        if (scheduled) [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.6]];
        else [kv _scanDataFiles];
        XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, 5u);
        XCTAssertEqual([self intForSQL:@"select count(*) from manifest;" at:[path stringByAppendingString:@"-moved"]], 3);

        NSString *orphan = [[self dataDirOf:path] stringByAppendingPathComponent:@"orphan.bin"];
        XCTAssertTrue([[self dataOfLength:10 seed:1] writeToFile:orphan atomically:YES]);
        XCTAssertTrue([kv saveItemWithKey:@"n" value:[self dataOfLength:10 seed:9]]);
        for (int i = 0; i < 5; i++) {
            NSString *key = [NSString stringWithFormat:@"k%d", i];
            XCTAssertEqualObjects([kv getItemValueForKey:key], [self dataOfLength:500 seed:100 + i]);
        }
        XCTAssertTrue([self waitUntil:^BOOL { return access(orphan.fileSystemRepresentation, F_OK) != 0; } timeout:4]);
        XCTAssertEqual([kv getItemsCount], 6);
    }
}

/// The directory is replaced again and again during scans and writes: no crash, and no row is left without its file.
- (void)testScansWhileTheDirectoryIsReplaced {
    for (int round = 0; round < 10; round++) @autoreleasepool {
        NSString *name = [NSString stringWithFormat:@"c%d", round], *next = [name stringByAppendingString:@"-next"], *path = [self pathNamed:name];
        [self fillStorageNamed:name count:60 seed:1];
        [self fillStorageNamed:next count:60 seed:1000];
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        dispatch_group_t group = dispatch_group_create();
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (int i = 0; i < 20; i++) [kv _scanDataFiles];
        });
        usleep((useconds_t)(round * 300));
        [self replace:path with:next];
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
        XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, 60u, @"round %d", round);
        XCTAssertEqual([self intForSQL:@"select count(*) from manifest;" at:[path stringByAppendingString:@"-moved"]], 60, @"round %d", round);
    }
}

/// The directory is replaced between two batches: the clear stops, and entries of the same keys in the new one stay.
- (void)testClearWithProgressStopsWhenTheDirectoryIsReplaced {
    for (int reopened = 0; reopened < 2; reopened++) { // 1: a write has already opened the new one
        NSString *name = [NSString stringWithFormat:@"s%d", reopened], *next = [name stringByAppendingString:@"-next"], *path = [self pathNamed:name];
        [self fillStorageNamed:name count:100 seed:1];
        [self fillStorageNamed:next count:100 seed:1000];
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        __block int calls = 0, ends = 0;
        __block BOOL failed = NO;
        [kv removeAllItemsWithProgressBlock:^(int removed, int total) {
            if (calls++ > 0) return;
            [self replace:path with:next];
            if (reopened) XCTAssertTrue([kv saveItemWithKey:@"n" value:[self dataOfLength:10 seed:9]]);
        } endBlock:^(BOOL error) { ends++; failed = error; }];
        XCTAssertEqual(calls, 1);
        XCTAssertEqual(ends, 1);
        XCTAssertTrue(failed);
        XCTAssertEqual([kv getItemsCount], 100 + reopened);
        XCTAssertEqualObjects([kv getItemValueForKey:@"k99"], [self dataOfLength:500 seed:(uint8_t)1099]);
        XCTAssertEqual([self intForSQL:@"select count(*) from manifest;" at:[path stringByAppendingString:@"-moved"]], 68);
    }
}

/// removeAllItems between two batches: everything the clear wanted is gone, and what is written after it stays.
- (void)testClearWithProgressKeepsWhatIsWrittenAfterARemoveAll {
    [self fillStorageNamed:@"s" count:100 seed:1];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    __block int calls = 0;
    __block BOOL failed = YES;
    [kv removeAllItemsWithProgressBlock:^(int removed, int total) {
        if (calls++ > 0) return;
        XCTAssertTrue([kv removeAllItems]);
        XCTAssertTrue([kv saveItemWithKey:@"k99" value:[self dataOfLength:10 seed:9]]);
    } endBlock:^(BOOL error) { failed = error; }];
    XCTAssertFalse(failed);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k99"], [self dataOfLength:10 seed:9]);
    XCTAssertEqual([kv getItemsCount], 1);
}

static int HJInterruptOnce(void *left) {
    int *n = left;
    if (*n < 0) return 0;
    return --*n < 0;
}

/// SQLite fails while the keys to remove are read: reported, and nothing is removed by a list cut short. The next call works.
- (void)testAFailureWhileReadingTheKeysToRemoveIsReported {
    for (int mode = 0; mode < 5; mode++) {
        NSString *name = [NSString stringWithFormat:@"s%d", mode], *path = [self pathNamed:name];
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        for (int i = 0; i < 1000; i++) [kv saveItemWithKey:[NSString stringWithFormat:@"k%d", i] value:[self dataOfLength:100 seed:1]];
        XCTAssertTrue([self execSQL:@"update manifest set last_access_time = rowid;" at:path]);
        XCTAssertEqual([kv getItemsCount], 1000); // the totals are loaded
        kv.errorLogsEnabled = NO;
        BOOL (^run)(void) = ^BOOL {
            __block BOOL ok = NO;
            switch (mode) {
                case 0: [kv removeAllItemsWithProgressBlock:nil endBlock:^(BOOL error) { ok = !error; }]; return ok;
                case 1: return [kv removeItemsLargerThanSize:50];
                case 2: return [kv removeItemsEarlierThanTime:10000];
                case 3: return [kv removeItemsToFitCount:10];
                default: return [kv removeItemsToFitSize:1000];
            }
        };
        Ivar ivar = class_getInstanceVariable(HJKVStorage.class, "_db");
        sqlite3 *db = *(sqlite3 **)((uint8_t *)(__bridge void *)kv + ivar_getOffset(ivar));
        int left = 10;
        sqlite3_progress_handler(db, 100, HJInterruptOnce, &left);
        BOOL ok = run();
        sqlite3_progress_handler(db, 0, NULL, NULL);
        XCTAssertLessThan(left, 0, @"interrupted");
        XCTAssertFalse(ok, @"mode %d", mode);
        XCTAssertEqual([kv getItemsCount], 1000, @"mode %d", mode);
        XCTAssertTrue(run(), @"mode %d", mode);
        XCTAssertEqual([kv getItemsCount], mode < 3 ? 0 : 10, @"mode %d", mode);
    }
}

/// No version file (writing it failed, or it was deleted), or an empty one: a database of 3.x keeps its entries, its
/// format is checked, and the file is written again.
- (void)testAMissingVersionFileDoesNotWipeACurrentStorage {
    for (int mode = 0; mode < 3; mode++) { // 0: missing, 1: empty, 2: missing, after a crash (the database is still in the WAL)
        NSString *name = [NSString stringWithFormat:@"s%d", mode], *path = [self pathNamed:name], *version = [path stringByAppendingPathComponent:@"version"];
        NSData *small = [self dataOfLength:10 seed:1], *large = [self dataOfLength:30000 seed:1];
        HJKVStorage *live;
        @autoreleasepool {
            NSString *first = mode == 2 ? @"live" : name;
            HJKVStorage *kv = [self storageNamed:first type:HJKVStorageTypeMixed];
            XCTAssertTrue([kv _claimValueFormat:2]);
            XCTAssertTrue([kv saveItemWithKey:@"k" value:small]);
            XCTAssertTrue([kv saveItemWithKey:@"f" value:large filename:@"f.bin" extendedData:nil]);
            if (mode == 2) {
                live = kv;
                XCTAssertTrue([[NSFileManager defaultManager] copyItemAtPath:[self pathNamed:first] toPath:path error:nil]);
            }
        }
        if (mode == 1) XCTAssertTrue([[NSData data] writeToFile:version atomically:YES]);
        else XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:version error:nil]);
        @autoreleasepool {
            HJKVStorage *wrong = [self storageNamed:name type:HJKVStorageTypeMixed];
            XCTAssertFalse([wrong _claimValueFormat:1], @"mode %d", mode);
        }
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        XCTAssertTrue([kv _claimValueFormat:2]);
        XCTAssertEqualObjects([kv getItemValueForKey:@"k"], small, @"mode %d", mode);
        XCTAssertEqualObjects([kv getItemValueForKey:@"f"], large, @"mode %d", mode);
        XCTAssertEqualObjects([NSString stringWithContentsOfFile:version encoding:NSUTF8StringEncoding error:nil], @"3");
        live = nil;
    }
}

/// No version file, and a database that cannot be read now: nothing is removed, it opens later.
- (void)testAMissingVersionFileWithAnUnreadableDatabaseRemovesNothing {
    NSString *path = [self pathNamed:@"s"], *db = [path stringByAppendingPathComponent:@"manifest.sqlite"];
    [self fillStorageNamed:@"s" count:3 seed:1];
    XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:[path stringByAppendingPathComponent:@"version"] error:nil]);
    chmod(db.fileSystemRepresentation, 0);
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    kv.errorLogsEnabled = NO;
    XCTAssertNil([kv getItemValueForKey:@"k0"]);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, 3u);
    chmod(db.fileSystemRepresentation, 0644);
    XCTAssertTrue([self waitUntil:^BOOL { return [kv getItemValueForKey:@"k0"] != nil; } timeout:4]);
    XCTAssertEqual([kv getItemsCount], 3);
}

/// No version file and a database without hj_meta (1.0.x), or one that is damaged: wiped once, as before.
- (void)testAMissingVersionFileStillWipesAnOldOrDamagedStorage {
    for (int damaged = 0; damaged < 2; damaged++) {
        NSString *name = [NSString stringWithFormat:@"s%d", damaged], *path = [self pathNamed:name], *version = [path stringByAppendingPathComponent:@"version"];
        [self fillStorageNamed:name count:3 seed:1];
        XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:version error:nil]);
        if (damaged) XCTAssertTrue([[self dataOfLength:8192 seed:3] writeToFile:[path stringByAppendingPathComponent:@"manifest.sqlite"] atomically:NO]);
        else XCTAssertTrue([self execSQL:@"drop table hj_meta;" at:path]);
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        XCTAssertEqual([kv getItemsCount], 0);
        XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, 0u);
        XCTAssertTrue([kv saveItemWithKey:@"k" value:[self dataOfLength:10 seed:1]]);
        XCTAssertEqualObjects([NSString stringWithContentsOfFile:version encoding:NSUTF8StringEncoding error:nil], @"3");
    }
}

/// Overwrites pages of the btree `name`: its root, or the leaves at these parts (0...1) of it.
- (void)damage:(NSString *)name leaves:(NSArray<NSNumber *> *)parts at:(NSString *)path {
    NSString *file = [path stringByAppendingPathComponent:@"manifest.sqlite"];
    XCTAssertTrue([self execSQL:@"pragma wal_checkpoint(truncate);" at:path]);
    NSString *sql = [NSString stringWithFormat:@"select rootpage from sqlite_master where name = '%@';", name];
    NSUInteger root = (NSUInteger)[self intForSQL:sql at:path];
    XCTAssertGreaterThan(root, 1u);
    NSMutableData *data = [NSMutableData dataWithContentsOfFile:file];
    uint8_t *bytes = data.mutableBytes;
    NSUInteger size = (NSUInteger)((bytes[16] << 8) | bytes[17]);
    NSMutableSet<NSNumber *> *pages = [NSMutableSet new];
    if (!parts) [pages addObject:@(root)];
    for (NSNumber *part in parts) {
        NSUInteger number = root;
        uint8_t *page = bytes + (number - 1) * size;
        while (page[0] == 5 || page[0] == 2) { // interior: down to a child
            NSUInteger count = (NSUInteger)((page[3] << 8) | page[4]), cell = MIN(count - 1, (NSUInteger)(count * part.doubleValue));
            NSUInteger offset = (NSUInteger)((page[12 + cell * 2] << 8) | page[13 + cell * 2]);
            number = ((NSUInteger)page[offset] << 24) | ((NSUInteger)page[offset + 1] << 16) | ((NSUInteger)page[offset + 2] << 8) | page[offset + 3];
            page = bytes + (number - 1) * size;
        }
        [pages addObject:@(number)];
    }
    for (NSNumber *number in pages) memset(bytes + (number.unsignedIntegerValue - 1) * size, 0xFF, size);
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:file];
    [handle writeData:data];
    [handle closeFile];
}

/// 2000 entries, every tenth a file, of the format 2, closed.
- (void)fillStorageToDamage:(NSString *)name {
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        XCTAssertTrue([kv _claimValueFormat:2]);
        for (int i = 0; i < 2000; i++) @autoreleasepool {
            NSString *key = [NSString stringWithFormat:@"key-%04d", i];
            NSData *value = [self dataOfLength:400 seed:i], *extended = [self dataOfLength:8 seed:i];
            if (i % 10) [kv saveItemWithKey:key value:value filename:nil extendedData:extended];
            else [kv saveItemWithKey:key value:value filename:[key stringByAppendingString:@".bin"] extendedData:extended];
        }
    }
    XCTAssertTrue([self execSQL:@"update manifest set last_access_time = 1000 + rowid;" at:[self pathNamed:name]]);
}

/// How many of these entries can be read; each of them must be right.
- (int)readableEntriesOf:(HJKVStorage *)kv {
    int found = 0;
    for (int i = 0; i < 2000; i++) @autoreleasepool {
        HJKVStorageItem *item = [kv getItemForKey:[NSString stringWithFormat:@"key-%04d", i]];
        if (!item) continue;
        found++;
        XCTAssertEqualObjects(item.value, [self dataOfLength:400 seed:i]);
        XCTAssertEqualObjects(item.extendedData, [self dataOfLength:8 seed:i]);
    }
    return found;
}

/// One bad page: the first call that meets it starts a repair. The entries of the other pages stay, and trims work.
- (void)testADamagedDatabaseIsRebuilt {
    NSArray *cases = @[@[@"manifest", @[@0.5], @1900], @[@"manifest", @[@0, @0.3, @0.31, @1], @1900], @[@"last_access_time_idx", @[@0], @2000],
                       @[@"sqlite_autoindex_manifest_1", @[@0], @2000], @[@"manifest_file_idx", @[@0], @2000],
                       @[@"last_access_time_idx", NSNull.null, @2000], @[@"sqlite_autoindex_manifest_1", NSNull.null, @2000]];
    for (NSUInteger i = 0; i < cases.count; i++) @autoreleasepool {
        NSString *name = [NSString stringWithFormat:@"d%lu", (unsigned long)i], *path = [self pathNamed:name];
        [self fillStorageToDamage:name];
        [self damage:cases[i][0] leaves:cases[i][1] == NSNull.null ? nil : cases[i][1] at:path];
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        XCTAssertTrue([kv _claimValueFormat:2]);
        kv.errorLogsEnabled = NO;
        XCTAssertFalse([kv removeItemsToFitCount:1], @"%@", cases[i]);
        // what is written before the repair is kept too, when it could be written
        BOOL written = [kv saveItemWithKey:@"early" value:[self dataOfLength:400 seed:7]];
        XCTAssertTrue([self waitUntil:^BOOL { return ![[kv valueForKey:@"_damaged"] boolValue]; } timeout:5]);
        if (written) XCTAssertEqualObjects([kv getItemValueForKey:@"early"], [self dataOfLength:400 seed:7]);

        int found = [self readableEntriesOf:kv];
        XCTAssertGreaterThanOrEqual(found, [cases[i][2] intValue], @"%@", cases[i]);
        XCTAssertEqual([kv getItemsCount], found + written);
        XCTAssertEqual([self intForSQL:@"select count(*) from manifest where inline_data is null and ifnull(file_id, 0) = 0;" at:path], 0, @"file ids are kept");
        XCTAssertEqual([self intForSQL:@"select value from hj_meta where name = 'value_format';" at:path], 2);
        sqlite3 *db = NULL;
        sqlite3_stmt *stmt = NULL;
        XCTAssertEqual(sqlite3_open([path stringByAppendingPathComponent:@"manifest.sqlite"].UTF8String, &db), SQLITE_OK);
        sqlite3_prepare_v2(db, "pragma integrity_check;", -1, &stmt, NULL);
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW);
        XCTAssertEqual(strcmp((const char *)sqlite3_column_text(stmt, 0), "ok"), 0);
        sqlite3_finalize(stmt);
        sqlite3_close(db);
        XCTAssertEqual([self filesAtPath:[path stringByAppendingPathComponent:@"tmp"]].count, 0u);

        XCTAssertTrue([kv saveItemWithKey:@"late" value:[self dataOfLength:400 seed:8]]);
        XCTAssertTrue([kv removeItemsEarlierThanTime:1500]);
        XCTAssertTrue([kv removeItemsToFitCount:100]);
        XCTAssertEqual([kv getItemsCount], 100);
        XCTAssertTrue([kv removeItemsToFitSize:4000]);
        XCTAssertTrue([kv removeItemsLargerThanSize:10]);
        XCTAssertEqual([kv getItemsCount], 0);
        // the files of entries that were lost are found by the scan
        XCTAssertTrue([self waitUntil:^BOOL { return [self filesAtPath:[self dataDirOf:path]].count == 0; } timeout:4], @"%@", cases[i]);
    }
}

/// A cache with one bad page stays within its limit. (The trims failed for ever, and it grew with every write.)
- (void)testADamagedCacheKeepsItsLimit {
    NSString *path = [self pathNamed:@"s"];
    [self fillStorageToDamage:@"s"];
    [self damage:@"last_access_time_idx" leaves:@[@0] at:path];
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];
    cache.errorLogsEnabled = NO;
    cache.countLimit = 1000;
    for (int i = 0; i < 500; i++) [cache setObject:@(i) forKey:[NSString stringWithFormat:@"a%d", i]];
    XCTAssertTrue([self waitUntil:^BOOL {
        [cache setObject:@1 forKey:@"again"]; // a write over the limit trims
        return cache.totalCount > 0 && cache.totalCount <= 1000;
    } timeout:5], @"%ld", (long)cache.totalCount);
}

/// A damaged storage whose rebuild installs through `hook` (see HJKVStorage _installHook); "w" is written before.
- (HJKVStorage *)damagedStorageNamed:(NSString *)name hook:(BOOL (^)(int stage))hook {
    NSString *path = [self pathNamed:name];
    [self fillStorageToDamage:name];
    [self damage:@"last_access_time_idx" leaves:@[@0] at:path];
    HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
    kv.errorLogsEnabled = NO;
    XCTAssertTrue([kv _claimValueFormat:2]);
    XCTAssertTrue([kv saveItemWithKey:@"w" value:[self dataOfLength:400 seed:9]]); // in the WAL
    [kv setValue:hook forKey:@"_installHook"];
    XCTAssertFalse([kv removeItemsToFitCount:1]);
    XCTAssertTrue([self waitUntil:^BOOL { return [[kv valueForKey:@"_lastRepairTime"] doubleValue] > 0 && ![[kv valueForKey:@"_repairScheduled"] boolValue]; } timeout:5]);
    [kv _lock];
    [kv _unlock]; // the repair is over
    return kv;
}

/// Stopped while the rebuilt database is put in place (killed, or the rename fails): nothing is lost. The old database
/// is not opened again (it may lack its WAL); the next opening puts the new one in place.
- (void)testAnInterruptedInstallLosesNothing {
    for (int stage = 1; stage <= 2; stage++) @autoreleasepool {
        NSString *name = [NSString stringWithFormat:@"s%d", stage], *path = [self pathNamed:name];
        NSString *staged = [path stringByAppendingPathComponent:@"manifest.rebuilt.sqlite"];
        HJKVStorage *kv = [self damagedStorageNamed:name hook:^BOOL(int at) { return at != stage; }];
        XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:staged]);
        XCTAssertEqual([[NSFileManager defaultManager] fileExistsAtPath:[path stringByAppendingPathComponent:@"manifest.sqlite-wal"]], stage == 1);
        XCTAssertNil([kv getItemValueForKey:@"w"], @"not opened at once");
        [kv setValue:nil forKey:@"_installHook"];
        if (stage == 2) {
            [kv setValue:@0 forKey:@"_lastOpenErrorTime"]; // the same instance, later
        } else {
            kv = nil; // a new launch
            kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        }
        XCTAssertEqualObjects([kv getItemValueForKey:@"w"], [self dataOfLength:400 seed:9], @"stage %d", stage);
        XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:staged]);
        XCTAssertEqual([self readableEntriesOf:kv], 2000);
        XCTAssertTrue([kv removeItemsToFitCount:10]);
        XCTAssertEqual([kv getItemsCount], 10);
    }
}

/// The directory, or the database, is replaced while it is rebuilt: what is there now is left alone.
- (void)testARebuildLeavesAReplacedDatabaseAlone {
    NSFileManager *fm = [NSFileManager defaultManager];
    @autoreleasepool {
        HJKVStorage *other = [self storageNamed:@"other" type:HJKVStorageTypeSQLite];
        for (int i = 0; i < 5; i++) {
            NSString *key = [NSString stringWithFormat:@"o%d", i];
            XCTAssertTrue([other saveItemWithKey:key value:[self dataOfLength:10 seed:i]]);
        }
    }
    NSString *otherDB = [[self pathNamed:@"other"] stringByAppendingPathComponent:@"manifest.sqlite"];
    for (int mode = 0; mode < 4; mode++) @autoreleasepool { // the database, the directory; at stage 1, 2
        NSString *name = [NSString stringWithFormat:@"r%d", mode], *path = [self pathNamed:name];
        HJKVStorage *kv = [self damagedStorageNamed:name hook:^BOOL(int stage) {
            if (stage != mode / 2 + 1) return YES;
            if (mode % 2 == 0) {
                NSString *copy = [path stringByAppendingPathComponent:@"copy"];
                XCTAssertTrue([fm copyItemAtPath:otherDB toPath:copy error:nil]);
                XCTAssertEqual(rename(copy.fileSystemRepresentation, [path stringByAppendingPathComponent:@"manifest.sqlite"].fileSystemRepresentation), 0);
            } else {
                XCTAssertTrue([fm moveItemAtPath:path toPath:[path stringByAppendingString:@"-moved"] error:nil]);
                XCTAssertTrue([fm copyItemAtPath:[self pathNamed:@"other"] toPath:path error:nil]);
            }
            return YES;
        }];
        kv = nil;
        XCTAssertEqual([self intForSQL:@"select count(*) from manifest where key like 'o%';" at:path], 5, @"mode %d", mode);
        XCTAssertEqual([self intForSQL:@"select count(*) from manifest;" at:path], 5, @"mode %d", mode);
        XCTAssertFalse([fm fileExistsAtPath:[path stringByAppendingPathComponent:@"manifest.rebuilt.sqlite"]], @"mode %d", mode);
        HJKVStorage *reopened = [self storageNamed:name type:HJKVStorageTypeMixed];
        XCTAssertEqual([reopened getItemsCount], 5, @"mode %d", mode);
    }
}

/// Stopped before the rebuilt database was put in place, then the database is replaced (a copy, a restore): the next
/// opening keeps the one that is there, and removes the staged file.
- (void)testAStagedRebuildDoesNotReplaceAnotherDatabase {
    @autoreleasepool {
        HJKVStorage *other = [self storageNamed:@"other" type:HJKVStorageTypeSQLite];
        for (int i = 0; i < 5; i++) {
            NSString *key = [NSString stringWithFormat:@"o%d", i];
            XCTAssertTrue([other saveItemWithKey:key value:[self dataOfLength:10 seed:i]]);
        }
    }
    NSString *path = [self pathNamed:@"s"], *staged = [path stringByAppendingPathComponent:@"manifest.rebuilt.sqlite"];
    @autoreleasepool {
        HJKVStorage *kv = [self damagedStorageNamed:@"s" hook:^BOOL(int at) { return at != 1; }];
        XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:staged]);
        kv = nil;
    }
    NSString *copy = [path stringByAppendingPathComponent:@"copy"], *db = [path stringByAppendingPathComponent:@"manifest.sqlite"];
    XCTAssertTrue([[NSFileManager defaultManager] copyItemAtPath:[[self pathNamed:@"other"] stringByAppendingPathComponent:@"manifest.sqlite"] toPath:copy error:nil]);
    XCTAssertEqual(rename(copy.fileSystemRepresentation, db.fileSystemRepresentation), 0);
    unlink([db stringByAppendingString:@"-wal"].fileSystemRepresentation);
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    XCTAssertEqual([kv getItemsCount], 5);
    XCTAssertNotNil([kv getItemValueForKey:@"o3"]);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:staged]);
}

/// A resume (the process stopped after staging) flushes before it removes the old WAL: not when that fails.
- (void)testAResumeFlushesBeforeItRemovesTheWAL {
    NSString *path = [self pathNamed:@"s"], *wal = [path stringByAppendingPathComponent:@"manifest.sqlite-wal"];
    HJKVStorage *kv = [self damagedStorageNamed:@"s" hook:^BOOL(int at) { return at != 1; }];
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:wal]);
    [kv setValue:^BOOL(int at) { return at != 3; } forKey:@"_installHook"];
    [kv setValue:@0 forKey:@"_lastOpenErrorTime"];
    XCTAssertNil([kv getItemValueForKey:@"w"], @"not opened");
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:wal], @"the WAL stays");
    [kv setValue:nil forKey:@"_installHook"];
    [kv setValue:@0 forKey:@"_lastOpenErrorTime"];
    XCTAssertEqualObjects([kv getItemValueForKey:@"w"], [self dataOfLength:400 seed:9]);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:[path stringByAppendingPathComponent:@"manifest.rebuilt.sqlite"]]);
    XCTAssertEqual([self readableEntriesOf:kv], 2000);
}

/// The directory cannot be flushed: after staging, nothing changes (the old database keeps its WAL, and stays open);
/// after the rename, the storage opens the new one again.
- (void)testAFailedDirectoryFlushKeepsTheData {
    for (int failing = 1; failing <= 2; failing++) @autoreleasepool { // after staging (before the WAL goes), after the rename
        NSString *name = [NSString stringWithFormat:@"s%d", failing], *path = [self pathNamed:name];
        __block int flushes = 0;
        HJKVStorage *kv = [self damagedStorageNamed:name hook:^BOOL(int at) { return at != 3 || ++flushes != failing; }];
        XCTAssertEqual(flushes, failing);
        XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:[path stringByAppendingPathComponent:@"manifest.rebuilt.sqlite"]]);
        XCTAssertEqual([[NSFileManager defaultManager] fileExistsAtPath:[path stringByAppendingPathComponent:@"manifest.sqlite-wal"]], failing == 1);
        [kv setValue:nil forKey:@"_installHook"];
        if (failing == 1) {
            XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:[path stringByAppendingPathComponent:@"manifest.sqlite-wal"]]);
            XCTAssertEqualObjects([kv getItemValueForKey:@"w"], [self dataOfLength:400 seed:9], @"still open");
            XCTAssertFalse([kv removeItemsToFitCount:10], @"still damaged");
        } else {
            [kv setValue:@0 forKey:@"_lastOpenErrorTime"];
            XCTAssertEqualObjects([kv getItemValueForKey:@"w"], [self dataOfLength:400 seed:9]);
            XCTAssertTrue([kv removeItemsToFitCount:10]);
            XCTAssertEqual([kv getItemsCount], 10);
        }
    }
}

/// Neither clear removes anything of a directory of a later release: not opened (claimed or not), or open when the
/// version changed.
- (void)testClearsKeepADirectoryOfALaterRelease {
    for (int mode = 0; mode < 3; mode++) @autoreleasepool { // 0: unopened, 1: unopened and claimed, 2: open
        NSString *name = [NSString stringWithFormat:@"s%d", mode], *path = [self closedStorageWithTwoItemsNamed:[NSString stringWithFormat:@"s%d", mode]];
        NSString *version = [path stringByAppendingPathComponent:@"version"];
        if (mode < 2) XCTAssertTrue([@"4" writeToFile:version atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        kv.errorLogsEnabled = NO;
        if (mode == 1) [kv setValue:@2 forKey:@"_valueFormat"]; // claimed by a cache before
        if (mode == 2) XCTAssertTrue([@"4" writeToFile:version atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        __block BOOL failed = NO;
        [kv removeAllItemsWithProgressBlock:nil endBlock:^(BOOL error) { failed = error; }];
        XCTAssertTrue(failed, @"mode %d", mode);
        XCTAssertFalse([kv removeAllItems], @"mode %d", mode);
        kv = nil;
        XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)1, @"mode %d", mode);
        XCTAssertEqualObjects([NSString stringWithContentsOfFile:version encoding:NSUTF8StringEncoding error:nil], @"4");
        XCTAssertEqual([self intForSQL:@"select count(*) from manifest;" at:path], 2, @"mode %d", mode);
    }
}

/// A cold rebuild with lost format metadata has no trusted boundary, even if a value can be unarchived.
- (void)testALostFormatMarkPreventsAutomaticEviction {
    for (int archived = 0; archived < 2; archived++) @autoreleasepool {
        NSString *name = [NSString stringWithFormat:@"f%d", archived], *path = [self pathNamed:name];
        @autoreleasepool {
            HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];
            if (!archived) XCTAssertEqual([cache _claimFormat:2 fileNameBlock:nil], 1);
            for (int i = 0; i < 300; i++) {
                NSString *key = [NSString stringWithFormat:@"k%d", i];
                [cache setObject:(archived ? @(i) : [self dataOfLength:300 seed:i]) forKey:key];
            }
        }
        [self damage:@"hj_meta" leaves:nil at:path];
        @autoreleasepool {
            HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];
            cache.errorLogsEnabled = NO;
            XCTAssertEqual([cache _claimFormat:1 fileNameBlock:nil], 1, @"the mark is gone");
            if (!archived) {
                for (int i = 0; i < 50; i++) {
                    NSString *key = [NSString stringWithFormat:@"k%d", i];
                    XCTAssertNil([cache objectForKey:key]);
                }
                XCTAssertEqual([self intForSQL:@"select count(*) from manifest;" at:path], 300, @"nothing removed");
                XCTAssertEqual([self intForSQL:@"select count(*) from hj_meta where name = 'value_format_unconfirmed';" at:path], 1);
                // a value written now unarchives, but does not confirm the old ones: a new key, an old one written
                // again (an update would keep its rowid), a new one after the last rows were removed (a freed rowid)
                XCTAssertEqual([self intForSQL:@"select value from hj_meta where name = 'value_format_unconfirmed';" at:path], -1);
                [cache setObject:@"new" forKey:@"new"];
                [cache setObject:@"again" forKey:@"k10"];
                XCTAssertEqualObjects([cache objectForKey:@"new"], @"new");
                XCTAssertEqualObjects([cache objectForKey:@"k10"], @"again");
                for (int i = 290; i < 300; i++) [cache removeObjectForKey:[NSString stringWithFormat:@"k%d", i]];
                [cache removeObjectForKey:@"new"];
                [cache setObject:@"later" forKey:@"later"];
                XCTAssertEqualObjects([cache objectForKey:@"later"], @"later");
                XCTAssertNil([cache objectForKey:@"k60"]);
                XCTAssertEqual([self intForSQL:@"select count(*) from hj_meta where name = 'value_format_unconfirmed';" at:path], 1, @"not confirmed");
                XCTAssertEqual([self intForSQL:@"select count(*) from manifest;" at:path], 291);
            } else {
                XCTAssertEqualObjects([cache objectForKey:@"k5"], @5);
                XCTAssertEqual([self intForSQL:@"select value from hj_meta where name = 'value_format_unconfirmed';" at:path], -1);
                XCTAssertTrue([self execSQL:@"update manifest set inline_data = x'0102' where key = 'k6';" at:path]);
                XCTAssertNil([cache objectForKey:@"k6"]);
                XCTAssertEqual([self intForSQL:@"select count(*) from manifest where key = 'k6';" at:path], 1);
            }
        }
    }
}

/// Only the marks (hj_meta) are damaged, found on a launch: the entries are kept. The format is claimed anew.
- (void)testDamagedMarksAtLaunchKeepTheEntries {
    NSString *path = [self pathNamed:@"s"];
    [self fillStorageToDamage:@"s"];
    [self damage:@"hj_meta" leaves:nil at:path];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    kv.errorLogsEnabled = NO;
    XCTAssertTrue([kv _claimValueFormat:2]);
    XCTAssertEqual([self readableEntriesOf:kv], 2000);
    XCTAssertEqual([self intForSQL:@"select value from hj_meta where name = 'value_format';" at:path], 2);
    XCTAssertTrue([kv removeItemsToFitCount:10]);
    XCTAssertEqual([kv getItemsCount], 10);
}

/// 300 raw values (format 2) whose format mark is then lost: opened, the storage is rebuilt with the format unconfirmed.
- (NSString *)rawStorageWithALostMarkNamed:(NSString *)name {
    NSString *path = [self pathNamed:name];
    @autoreleasepool {
        HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];
        XCTAssertEqual([cache _claimFormat:2 fileNameBlock:nil], 1);
        for (int i = 0; i < 300; i++) {
            NSString *key = [NSString stringWithFormat:@"k%d", i];
            [cache setObject:[self dataOfLength:300 seed:i] forKey:key];
        }
    }
    [self damage:@"hj_meta" leaves:nil at:path];
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        kv.errorLogsEnabled = NO;
        XCTAssertEqual([kv getItemsCount], 300);
    }
    XCTAssertEqual([self intForSQL:@"select count(*) from hj_meta where name = 'value_format_unconfirmed';" at:path], 1);
    return path;
}

- (void)assertUnconfirmedAt:(NSString *)path afterReading:(NSString *)key as:(id)object {
    @autoreleasepool {
        HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];
        cache.errorLogsEnabled = NO;
        XCTAssertEqual([cache _claimFormat:1 fileNameBlock:nil], 1);
        XCTAssertEqualObjects([cache objectForKey:key], object, @"written after the rebuild");
        XCTAssertNil([cache objectForKey:@"k20"]);
    }
    XCTAssertEqual([self intForSQL:@"select count(*) from hj_meta where name = 'value_format_unconfirmed';" at:path], 1, @"not confirmed");
    XCTAssertEqual([self intForSQL:@"select count(*) from manifest where key = 'k20';" at:path], 1, @"not removed");
}

/// The format is unconfirmed, and the storage is opened again without a claim: an old key written again does not
/// pass for a value of then.
- (void)testARewriteAfterReopeningDoesNotConfirmTheFormat {
    NSString *path = [self rawStorageWithALostMarkNamed:@"s"];
    XCTAssertTrue([self execSQL:@"update hj_meta set value = (select max(rowid) from manifest) "
                               "where name = 'value_format_unconfirmed';" at:path]);
    NSData *archived = [NSKeyedArchiver archivedDataWithRootObject:@"again" requiringSecureCoding:NO error:nil];
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        XCTAssertTrue([kv saveItemWithKey:@"k10" value:archived]);
    }
    [self assertUnconfirmedAt:path afterReading:@"k10" as:@"again"];
}

/// A second rebuild keeps the mark: a value written after the first one does not pass for one of then.
- (void)testASecondRebuildKeepsTheMark {
    NSString *path = [self rawStorageWithALostMarkNamed:@"s"];
    XCTAssertTrue([self execSQL:@"update hj_meta set value = (select max(rowid) from manifest) "
                               "where name = 'value_format_unconfirmed';" at:path]);
    int64_t mark = [self intForSQL:@"select value from hj_meta where name = 'value_format_unconfirmed';" at:path];
    NSData *archived = [NSKeyedArchiver archivedDataWithRootObject:@"later" requiringSecureCoding:NO error:nil];
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        XCTAssertTrue([kv saveItemWithKey:@"later" value:archived]);
    }
    [self damage:@"last_access_time_idx" leaves:@[@0] at:path];
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        kv.errorLogsEnabled = NO;
        XCTAssertFalse([kv removeItemsToFitCount:1]);
        XCTAssertTrue([self waitUntil:^BOOL { return [[kv valueForKey:@"_lastRepairTime"] doubleValue] > 0 && ![[kv valueForKey:@"_damaged"] boolValue]; } timeout:5]);
        [kv _lock];
        [kv _unlock];
    }
    XCTAssertEqual([self intForSQL:@"select value from hj_meta where name = 'value_format_unconfirmed';" at:path], mark);
    [self assertUnconfirmedAt:path afterReading:@"later" as:@"later"];
}

- (void)testASecondRebuildWithUnreadableBoundaryDoesNotConfirmNewRows {
    NSString *path = [self rawStorageWithALostMarkNamed:@"s"];
    XCTAssertTrue([self execSQL:@"update hj_meta set value = (select max(rowid) from manifest) "
                               "where name = 'value_format_unconfirmed';" at:path]);
    NSData *archived = [NSKeyedArchiver archivedDataWithRootObject:@"later" requiringSecureCoding:NO error:nil];
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        XCTAssertTrue([kv saveItemWithKey:@"later" value:archived]);
    }
    [self damage:@"hj_meta" leaves:nil at:path];
    [self assertUnconfirmedAt:path afterReading:@"later" as:@"later"];
    XCTAssertEqual([self intForSQL:@"select value from hj_meta where name = 'value_format_unconfirmed';" at:path], -1);
}

/// Another database (with entries only in its WAL) is put in place while the rebuilt one is installed, after the old
/// WAL was moved aside: it is left whole, its WAL too.
- (void)testAnInstallKeepsTheWALOfADatabasePutThereMeanwhile {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *x = [self pathNamed:@"x"];
    [self fillStorageNamed:@"x" count:5 seed:1];
    sqlite3 *db = NULL;
    XCTAssertEqual(sqlite3_open([x stringByAppendingPathComponent:@"manifest.sqlite"].UTF8String, &db), SQLITE_OK);
    XCTAssertEqual(sqlite3_exec(db, "pragma journal_mode = wal; pragma wal_autocheckpoint = 0; "
                                    "insert into manifest (key, size, inline_data) values ('w0', 1, x'01'), ('w1', 1, x'01'), ('w2', 1, x'01');", NULL, NULL, NULL), SQLITE_OK);
    NSString *path = [self pathNamed:@"s"];
    for (NSString *suffix in @[@"", @"-wal"]) {
        NSString *name = [@"manifest.sqlite" stringByAppendingString:suffix];
        XCTAssertTrue([fm copyItemAtPath:[x stringByAppendingPathComponent:name] toPath:[self pathNamed:[@"copy" stringByAppendingString:suffix]] error:nil]);
    }
    sqlite3_close(db);
    XCTAssertGreaterThan([[fm attributesOfItemAtPath:[self pathNamed:@"copy-wal"] error:nil] fileSize], 0u);
    NSData *asideWAL = [self dataOfLength:128 seed:17];
    @autoreleasepool {
        HJKVStorage *kv = [self damagedStorageNamed:@"s" hook:^BOOL(int stage) {
            if (stage == 1) {
                // The last SQLite close may checkpoint the real WAL. Use known bytes to test file preservation.
                return [asideWAL writeToFile:[path stringByAppendingPathComponent:@"manifest.sqlite-wal"] atomically:YES];
            }
            if (stage != 4) return YES;
            XCTAssertEqualObjects([NSData dataWithContentsOfFile:[path stringByAppendingPathComponent:@"manifest.sqlite-wal.rebuild"]], asideWAL);
            XCTAssertFalse([fm fileExistsAtPath:[path stringByAppendingPathComponent:@"manifest.sqlite-wal"]], @"moved aside");
            for (NSString *suffix in @[@"", @"-wal"]) {
                NSString *to = [path stringByAppendingPathComponent:[@"manifest.sqlite" stringByAppendingString:suffix]];
                XCTAssertEqual(rename([self pathNamed:[@"copy" stringByAppendingString:suffix]].fileSystemRepresentation, to.fileSystemRepresentation), 0);
            }
            return YES;
        }];
        XCTAssertNotNil(kv);
    }
    // kept at once: of the old database or of the one put there, it cannot be told
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:[path stringByAppendingPathComponent:@"manifest.sqlite-wal.recovery"]], asideWAL);
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        XCTAssertEqual([kv getItemsCount], 8, @"the replacement database still has its own WAL entries");
    }
    XCTAssertFalse([fm fileExistsAtPath:[path stringByAppendingPathComponent:@"manifest.sqlite-wal.rebuild"]]);
    XCTAssertFalse([fm fileExistsAtPath:[path stringByAppendingPathComponent:@"manifest.rebuilt.sqlite"]]);
    NSPredicate *retainedWAL = [NSPredicate predicateWithFormat:@"SELF BEGINSWITH %@", @"manifest.sqlite-wal.recovery"];
    NSArray<NSString *> *copies = [[[NSFileManager defaultManager] contentsOfDirectoryAtPath:path error:nil] filteredArrayUsingPredicate:retainedWAL];
    XCTAssertEqual(copies.count, 1u);
    if (copies.count) XCTAssertEqualObjects([NSData dataWithContentsOfFile:[path stringByAppendingPathComponent:copies.firstObject]], asideWAL);
}

- (void)testAnInstallDoesNotAttachAnUnmatchedWALToAReplacementDatabase {
    NSString *other = [self pathNamed:@"other"];
    [self fillStorageNamed:@"other" count:5 seed:1];
    NSString *path = [self pathNamed:@"s"];
    NSString *main = [path stringByAppendingPathComponent:@"manifest.sqlite"];
    NSString *wal = [path stringByAppendingPathComponent:@"manifest.sqlite-wal"];
    NSString *aside = [path stringByAppendingPathComponent:@"manifest.sqlite-wal.rebuild"];
    NSString *recovery = [path stringByAppendingPathComponent:@"manifest.sqlite-wal.recovery"];
    NSData *asideWAL = [self dataOfLength:128 seed:19];
    @autoreleasepool {
        HJKVStorage *kv = [self damagedStorageNamed:@"s" hook:^BOOL(int stage) {
            // one kept earlier: only the latest one is kept
            if (stage == 1) return [asideWAL writeToFile:wal atomically:YES] && [[self dataOfLength:64 seed:20] writeToFile:recovery atomically:YES];
            if (stage != 4) return YES;
            XCTAssertEqualObjects([NSData dataWithContentsOfFile:aside], asideWAL);
            NSString *source = [other stringByAppendingPathComponent:@"manifest.sqlite"];
            XCTAssertEqual(rename(source.fileSystemRepresentation, main.fileSystemRepresentation), 0);
            return YES;
        }];
        XCTAssertNotNil(kv);
        XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:wal]);
        XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:aside]);
        XCTAssertEqualObjects([NSData dataWithContentsOfFile:recovery], asideWAL);
    }
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    XCTAssertEqual([kv getItemsCount], 5);
    NSArray<NSString *> *files = [self filesAtPath:path];
    NSPredicate *isRecovery = [NSPredicate predicateWithFormat:@"SELF BEGINSWITH %@", @"manifest.sqlite-wal.recovery"];
    NSArray<NSString *> *copies = [files filteredArrayUsingPredicate:isRecovery];
    XCTAssertEqual(copies.count, 1u);
    if (copies.count) XCTAssertEqualObjects([NSData dataWithContentsOfFile:[path stringByAppendingPathComponent:copies.firstObject]], asideWAL);
    // a wipe removes it
    XCTAssertTrue([kv removeAllItems]);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:recovery]);
}

/// A WAL aside with no staged database is only left after the rebuilt one was put in place: of the database it
/// replaced, removed on the next opening, not kept.
- (void)testAWALLeftAsideAfterAnInstallIsRemoved {
    NSString *path = [self closedStorageWithTwoItemsNamed:@"s"];
    NSString *aside = [path stringByAppendingPathComponent:@"manifest.sqlite-wal.rebuild"];
    XCTAssertTrue([[self dataOfLength:128 seed:21] writeToFile:aside atomically:YES]);
    [self assertTwoItemsIn:[self storageNamed:@"s" type:HJKVStorageTypeMixed]];
    NSPredicate *left = [NSPredicate predicateWithFormat:@"SELF BEGINSWITH %@", @"manifest.sqlite-wal."];
    XCTAssertEqual([[self filesAtPath:path] filteredArrayUsingPredicate:left].count, 0u);
}

/// A key that is not UTF-8 (half a surrogate pair) is refused: it would be stored as NULL, and not found again.
- (void)testAKeyThatIsNotUTF8IsRefused {
    unichar high = 0xD800, other = 0xDBFF;
    NSString *k1 = [@"a" stringByAppendingString:[NSString stringWithCharacters:&high length:1]];
    NSString *k2 = [@"a" stringByAppendingString:[NSString stringWithCharacters:&other length:1]];
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSString *file = [self pathNamed:@"value"];
    XCTAssertTrue([[self dataOfLength:10 seed:3] writeToFile:file atomically:YES]);
    XCTAssertFalse([kv saveItemWithKey:k1 value:[self dataOfLength:10 seed:1]]);
    XCTAssertFalse([kv saveItemWithKey:k2 value:[self dataOfLength:10 seed:2] filename:@"v.bin" extendedData:nil]);
    XCTAssertFalse([kv saveItemWithKey:k1 fileAtPath:file moveFile:NO filename:@"w.bin" extendedData:nil]);
    XCTAssertFalse([kv updateItemExtendedData:[self dataOfLength:4 seed:4] forKey:k1]);
    XCTAssertNil([kv getItemValueForKey:k1]);
    XCTAssertFalse([kv itemExistForKey:k1]);
    XCTAssertFalse([kv removeItemForKey:k1]);
    XCTAssertEqual([kv getItemsCount], 0);
    XCTAssertEqual([self intForSQL:@"select count(*) from manifest;" at:path], 0);
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"c"]];
    [cache setObject:@"x" forKey:k1];
    XCTAssertFalse([cache containsObjectForKey:k1]);
    XCTAssertEqual([cache totalCount], 0);
}

/// A live storage of a confirmed format loses it with a damaged page: the rows there are all of then, the next unarchived
/// one confirms the format again (on a cold open that cannot be told: see testALostFormatMarkPreventsAutomaticEviction).
- (void)testALiveStorageThatLosesItsFormatCanConfirmItAgain {
    NSString *path = [self pathNamed:@"s"];
    @autoreleasepool {
        HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];
        XCTAssertEqual([cache _claimFormat:1 fileNameBlock:nil], 1);
        for (int i = 0; i < 300; i++) [cache setObject:@(i) forKey:[NSString stringWithFormat:@"k%d", i]];
    }
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        kv.errorLogsEnabled = NO;
        XCTAssertEqual([kv getItemsCount], 300); // opened: no mark
        [self damage:@"hj_meta" leaves:nil at:path];
        [self damage:@"last_access_time_idx" leaves:@[@0] at:path];
        XCTAssertFalse([kv removeItemsToFitCount:1]);
        XCTAssertTrue([self waitUntil:^BOOL { return [[kv valueForKey:@"_lastRepairTime"] doubleValue] > 0 && ![[kv valueForKey:@"_damaged"] boolValue]; } timeout:5]);
        [kv _lock];
        [kv _unlock];
    }
    XCTAssertEqual([self intForSQL:@"select value from hj_meta where name = 'value_format_unconfirmed';" at:path], 300);
    @autoreleasepool {
        HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:path];
        XCTAssertEqual([cache _claimFormat:1 fileNameBlock:nil], 1);
        XCTAssertEqualObjects([cache objectForKey:@"k5"], @5);
    }
    XCTAssertEqual([self intForSQL:@"select count(*) from hj_meta where name = 'value_format_unconfirmed';" at:path], 0, @"confirmed");
}

/// A version file of a later release (an older app opens it again): nothing is removed, the storage is not used.
/// One that is not a number (damaged) counts as missing: the database decides.
- (void)testVersionsOfLaterReleasesAndDamagedOnesKeepTheEntries {
    for (NSString *text in @[@"4", @"12", @"x\u00e9!"]) @autoreleasepool {
        NSString *name = [NSString stringWithFormat:@"v%lu", (unsigned long)text.length], *path = [self closedStorageWithTwoItemsNamed:name];
        NSString *version = [path stringByAppendingPathComponent:@"version"];
        XCTAssertTrue([text writeToFile:version atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        BOOL later = [text isEqualToString:@"4"] || [text isEqualToString:@"12"];
        @autoreleasepool {
            HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
            kv.errorLogsEnabled = NO;
            if (later) {
                XCTAssertNil([kv getItemValueForKey:@"small"], @"%@", text);
                XCTAssertFalse([kv saveItemWithKey:@"new" value:[self dataOfLength:10 seed:3]]);
            } else {
                [self assertTwoItemsIn:kv];
            }
        }
        XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)1, @"%@", text);
        NSString *now = [NSString stringWithContentsOfFile:version encoding:NSUTF8StringEncoding error:nil];
        XCTAssertEqualObjects(now, later ? text : @"3");
        XCTAssertTrue([@"3" writeToFile:version atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        [self assertTwoItemsIn:[self storageNamed:name type:HJKVStorageTypeMixed]];
    }
}

/// Nothing can be read: the storage starts over, and keeps the claim of its format.
- (void)testADatabaseThatCannotBeReadAtAllStartsOver {
    NSString *path = [self pathNamed:@"s"];
    [self fillStorageToDamage:@"s"];
    [self damage:@"manifest" leaves:nil at:path];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    XCTAssertTrue([kv _claimValueFormat:2]);
    kv.errorLogsEnabled = NO;
    XCTAssertFalse([kv saveItemWithKey:@"n" value:[self dataOfLength:10 seed:1]]);
    XCTAssertTrue([self waitUntil:^BOOL { return [kv saveItemWithKey:@"n" value:[self dataOfLength:10 seed:1]]; } timeout:5]);
    XCTAssertEqual([kv getItemsCount], 1);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, 0u);
    XCTAssertEqual([self intForSQL:@"select value from hj_meta where name = 'value_format';" at:path], 2);
}

/// The new database cannot be written (here tmp/ is read-only): nothing is lost, and a later attempt repairs it.
- (void)testARepairThatCannotWriteKeepsEverything {
    NSString *path = [self pathNamed:@"s"], *tmp = [path stringByAppendingPathComponent:@"tmp"];
    [self fillStorageToDamage:@"s"];
    [self damage:@"last_access_time_idx" leaves:@[@0] at:path]; // met by the first batch of a trim: it removes nothing
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    kv.errorLogsEnabled = NO;
    chmod(tmp.fileSystemRepresentation, 0555);
    XCTAssertFalse([kv removeItemsToFitCount:1]);
    XCTAssertTrue([self waitUntil:^BOOL { return [[kv valueForKey:@"_lastRepairTime"] doubleValue] > 0; } timeout:5]);
    XCTAssertEqual([self readableEntriesOf:kv], 2000);
    chmod(tmp.fileSystemRepresentation, 0755);
    XCTAssertFalse([kv removeItemsToFitCount:1], @"not tried again at once");
    XCTAssertFalse([[kv valueForKey:@"_repairScheduled"] boolValue]);
    [kv setValue:@0 forKey:@"_lastRepairTime"]; // a minute later
    XCTAssertFalse([kv removeItemsToFitCount:1]);
    XCTAssertTrue([self waitUntil:^BOOL { return ![[kv valueForKey:@"_damaged"] boolValue]; } timeout:5]);
    XCTAssertEqual([self readableEntriesOf:kv], 2000);
    XCTAssertTrue([kv removeItemsToFitCount:1]);
}

/// Damage met while opening (a restored backup: every row is rewritten then): saved too.
- (void)testDamageFoundWhileOpeningIsRepaired {
    NSString *path = [self pathNamed:@"s"];
    [self fillStorageToDamage:@"s"];
    XCTAssertTrue([self execSQL:@"update hj_meta set value = 1 where name = 'db_file_id';" at:path]);
    [self damage:@"manifest" leaves:@[@0.5] at:path];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    XCTAssertTrue([kv _claimValueFormat:2]);
    XCTAssertGreaterThan([self readableEntriesOf:kv], 1900);
    XCTAssertTrue([kv removeItemsToFitCount:10]);
    XCTAssertEqual([kv getItemsCount], 10);
}

/// Gaps between the rowids (entries removed long ago) do not stop the copy, or make it slow.
- (void)testARepairCopesWithSparseRows {
    NSString *path = [self pathNamed:@"s"];
    [self fillStorageToDamage:@"s"];
    XCTAssertTrue([self execSQL:@"update manifest set rowid = rowid * 1000000000000;" at:path]);
    [self damage:@"manifest" leaves:@[@0.2, @0.7] at:path];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    kv.errorLogsEnabled = NO;
    XCTAssertFalse([kv removeItemsToFitCount:1]);
    XCTAssertTrue([self waitUntil:^BOOL { return ![[kv valueForKey:@"_damaged"] boolValue]; } timeout:5]);
    XCTAssertGreaterThan([self readableEntriesOf:kv], 1900);
}

/// Reads, writes and removals go on while the database is repaired.
- (void)testUseDuringARepair {
    for (int round = 0; round < 3; round++) @autoreleasepool {
        NSString *name = [NSString stringWithFormat:@"u%d", round], *path = [self pathNamed:name];
        [self fillStorageToDamage:name];
        [self damage:@"last_access_time_idx" leaves:@[@0] at:path]; // met by the first batch of a trim: it removes nothing
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        kv.errorLogsEnabled = NO;
        XCTAssertFalse([kv removeItemsToFitCount:1]);
        NSMutableSet<NSString *> *written = [NSMutableSet new];
        HJTestConcurrently(400, ^(size_t i) {
            NSString *key = [NSString stringWithFormat:@"new-%zu", i];
            NSData *value = [self dataOfLength:300 seed:(uint32_t)i];
            NSString *filename = i % 2 ? [key stringByAppendingString:@".bin"] : nil;
            if ([kv saveItemWithKey:key value:value filename:filename extendedData:nil]) {
                XCTAssertEqualObjects([kv getItemValueForKey:key], value);
                @synchronized (written) { [written addObject:key]; }
            }
            [kv getItemValueForKey:[NSString stringWithFormat:@"key-%04zu", i]];
        });
        XCTAssertTrue([self waitUntil:^BOOL { return ![[kv valueForKey:@"_damaged"] boolValue]; } timeout:5]);
        XCTAssertGreaterThan(written.count, 0u);
        for (NSString *key in written) {
            XCTAssertEqualObjects([kv getItemValueForKey:key], [self dataOfLength:300 seed:(uint32_t)[key substringFromIndex:4].intValue]);
        }
        XCTAssertEqual([self readableEntriesOf:kv], 2000);
        XCTAssertEqual([kv getItemsCount], (int)(2000 + written.count));
    }
}

/// A clear with progress goes on with the repaired database: the entries are the same ones.
- (void)testClearWithProgressGoesOnAfterARepair {
    [self fillStorageToDamage:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    __block int calls = 0;
    __block BOOL failed = YES;
    [kv removeAllItemsWithProgressBlock:^(int removed, int total) {
        if (calls++ != 3) return;
        ino_t (^inode)(void) = ^ino_t {
            struct stat st;
            return stat([[self pathNamed:@"s"] stringByAppendingPathComponent:@"manifest.sqlite"].fileSystemRepresentation, &st) == 0 ? st.st_ino : 0;
        };
        ino_t before = inode();
        [kv setValue:@YES forKey:@"_damaged"];
        [kv _repairDamage];
        XCTAssertNotEqual(inode(), before);
    } endBlock:^(BOOL error) { failed = error; }];
    XCTAssertFalse(failed);
    XCTAssertEqual([kv getItemsCount], 0);
}

/// A cache of the other format does not clear the storage, whether the mismatch is known yet or not.
- (void)testClearingDoesNotTouchValuesOfAnotherFormat {
    NSString *path = [self pathNamed:@"s"], *db = [path stringByAppendingPathComponent:@"manifest.sqlite"];
    NSData *small = [self dataOfLength:10 seed:1], *large = [self dataOfLength:30000 seed:1];
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        XCTAssertTrue([kv _claimValueFormat:2]);
        XCTAssertTrue([kv saveItemWithKey:@"k" value:small]);
        XCTAssertTrue([kv saveItemWithKey:@"f" value:large filename:@"f.bin" extendedData:nil]);
    }
    for (int round = 0; round < 3; round++) {
        chmod(db.fileSystemRepresentation, 0);
        @autoreleasepool {
            HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
            kv.errorLogsEnabled = NO;
            XCTAssertTrue([kv _claimValueFormat:1], @"it cannot be told yet");
            if (round == 0) XCTAssertFalse([kv removeAllItems], @"nor now");
            chmod(db.fileSystemRepresentation, round == 1 ? 0444 : 0644); // 1: it can only be read
            XCTAssertFalse([kv removeAllItems]);
            XCTAssertFalse([kv removeItemsToFitSize:0]);
            XCTAssertFalse([kv removeItemsToFitCount:0]);
            XCTAssertFalse([kv removeItemsLargerThanSize:0]);
        }
        chmod(db.fileSystemRepresentation, 0644);
    }
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    XCTAssertTrue([kv _claimValueFormat:2]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], small);
    XCTAssertEqualObjects([kv getItemValueForKey:@"f"], large);
}

/// The format matches: a database that does not open for writing (here: read-only) can still be cleared.
- (void)testAStorageOfTheSameFormatCanBeClearedWhenItDoesNotOpen {
    NSString *path = [self pathNamed:@"s"], *db = [path stringByAppendingPathComponent:@"manifest.sqlite"];
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        XCTAssertTrue([kv _claimValueFormat:2]);
        XCTAssertTrue([kv saveItemWithKey:@"k" value:[self dataOfLength:10 seed:1]]);
    }
    chmod(db.fileSystemRepresentation, 0);
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    kv.errorLogsEnabled = NO;
    XCTAssertTrue([kv _claimValueFormat:2]);
    XCTAssertFalse([kv removeAllItems], @"the format cannot be read");
    chmod(db.fileSystemRepresentation, 0444);
    XCTAssertTrue([kv removeAllItems]);
    XCTAssertEqual([kv getItemsCount], 0);
    XCTAssertTrue([kv saveItemWithKey:@"n" value:[self dataOfLength:10 seed:2]]);
    XCTAssertEqual([self intForSQL:@"select value from hj_meta where name = 'value_format';" at:path], 2);
}

/// Scans while other threads write, overwrite and remove: nothing written is ever taken for a leftover.
- (void)testScanDuringWritesKeepsEveryWrite {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    for (int i = 0; i < 2000; i++) {
        NSString *key = [NSString stringWithFormat:@"k%d", i];
        [kv saveItemWithKey:key value:[self dataOfLength:2000 seed:(uint8_t)i] filename:[key stringByAppendingString:@".bin"] extendedData:nil];
    }
    __block atomic_bool stop = false;
    dispatch_group_t scans = dispatch_group_create();
    dispatch_group_async(scans, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        while (!atomic_load(&stop)) [kv _scanDataFiles];
    });
    // per key: the value of the last successful write, or nil after a removal
    NSMutableDictionary *expected = [NSMutableDictionary new];
    NSLock *lock = [NSLock new];
    HJTestConcurrently(4000, ^(size_t i) {
        NSString *key = [NSString stringWithFormat:@"k%zu", (i * 7919) % 2000];
        NSData *value = [self dataOfLength:1500 + i % 1000 seed:(uint8_t)(i * 13)];
        // a key is written by one worker only (i and i + 2000 share it, and i % 8), so the expected value is well defined
        if (i % 10 == 0) {
            if ([kv removeItemForKey:key]) { [lock lock]; expected[key] = [NSNull null]; [lock unlock]; }
        } else if ([kv saveItemWithKey:key value:value filename:[key stringByAppendingString:@".bin"] extendedData:nil]) {
            [lock lock]; expected[key] = value; [lock unlock];
        }
    });
    atomic_store(&stop, true);
    dispatch_group_wait(scans, DISPATCH_TIME_FOREVER);
    [kv _scanDataFiles];
    for (NSString *key in expected) {
        id want = expected[key];
        NSData *got = [kv getItemValueForKey:key];
        if (want == [NSNull null]) XCTAssertNil(got, @"%@", key);
        else XCTAssertEqualObjects(got, want, @"%@", key);
    }
    [self assertTotalsOf:kv matchDatabaseAt:path];
    XCTAssertEqual((int64_t)[self filesAtPath:[self dataDirOf:path]].count, [self intForSQL:@"select count(*) from manifest where inline_data is null;" at:path]);
}

- (void)testDurabilityLevelsStoreAndRead {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    XCTAssertEqual(kv.durability, HJKVStorageDurabilityDefault);
    NSString *source = [self pathNamed:@"source.bin"];
    for (NSNumber *level in @[@(HJKVStorageDurabilityOrdered), @(HJKVStorageDurabilityFull), @(HJKVStorageDurabilityDefault)]) {
        kv.durability = (HJKVStorageDurability)level.unsignedIntegerValue;
        XCTAssertEqual(kv.durability, (HJKVStorageDurability)level.unsignedIntegerValue);
        uint8_t seed = (uint8_t)level.intValue;
        NSString *file = [NSString stringWithFormat:@"f%@", level];
        NSString *small = [NSString stringWithFormat:@"s%@", level];
        NSString *moved = [NSString stringWithFormat:@"m%@", level];
        XCTAssertTrue([kv saveItemWithKey:file value:[self dataOfLength:50000 seed:seed] filename:[file stringByAppendingString:@".bin"] extendedData:nil]);
        XCTAssertTrue([kv saveItemWithKey:small value:[self dataOfLength:100 seed:seed]]);
        XCTAssertTrue([[self dataOfLength:7000 seed:seed] writeToFile:source atomically:NO]);
        XCTAssertTrue([kv saveItemWithKey:moved fileAtPath:source moveFile:YES filename:[moved stringByAppendingString:@".bin"] extendedData:nil]);
        XCTAssertEqualObjects([kv getItemValueForKey:file], [self dataOfLength:50000 seed:seed]);
        XCTAssertEqualObjects([kv getItemValueForKey:small], [self dataOfLength:100 seed:seed]);
        XCTAssertEqualObjects([kv getItemValueForKey:moved], [self dataOfLength:7000 seed:seed]);
    }
    kv.durability = (HJKVStorageDurability)7;
    XCTAssertEqual(kv.durability, HJKVStorageDurabilityDefault, @"an unknown level is ignored");
    [self assertTotalsOf:kv matchDatabaseAt:path];
    // through the disk cache
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"d"]];
    cache.durability = HJKVStorageDurabilityFull;
    XCTAssertEqual(cache.durability, HJKVStorageDurabilityFull);
    XCTAssertTrue([cache storeObject:[self dataOfLength:40000 seed:5] forKey:@"k"]);
    XCTAssertEqualObjects([cache objectForKey:@"k"], [self dataOfLength:40000 seed:5]);
}

- (void)testCachesOfOlderVersionsAreWipedOnce {
    NSString *path = [self pathNamed:@"s"];
    NSFileManager *fm = [NSFileManager defaultManager];
    // a 2.x directory: plist manifest, data files, version "2"
    [fm createDirectoryAtPath:[self dataDirOf:path] withIntermediateDirectories:YES attributes:nil error:nil];
    [[self dataOfLength:10 seed:1] writeToFile:[[self dataDirOf:path] stringByAppendingPathComponent:@"old"] atomically:YES];
    [@{@"old": @{@"size": @10}} writeToFile:[path stringByAppendingPathComponent:@"manifest.plist"] atomically:YES];
    [@"2" writeToFile:[path stringByAppendingPathComponent:@"version"] atomically:YES encoding:NSUTF8StringEncoding error:nil];

    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
        XCTAssertEqual([kv getItemsCount], 0);
        XCTAssertFalse([fm fileExistsAtPath:[path stringByAppendingPathComponent:@"manifest.plist"]]);
        XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)0);
        [kv saveItemWithKey:@"new" value:[self dataOfLength:10 seed:2]];
    }
    // and only once
    HJKVStorage *again = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    XCTAssertEqualObjects([again getItemValueForKey:@"new"], [self dataOfLength:10 seed:2]);
}

#pragma mark - Registering files

- (void)testRegisteringAFileMovesItWithoutRewriting {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSData *content = [self dataOfLength:5000 seed:5];
    NSString *source = [self pathNamed:@"source.bin"];
    [content writeToFile:source atomically:YES];
    NSNumber *inode = [[NSFileManager defaultManager] attributesOfItemAtPath:source error:nil][NSFileSystemFileNumber];

    XCTAssertTrue([kv saveItemWithKey:@"k" fileAtPath:source moveFile:YES filename:@"k.bin" extendedData:[@"m" dataUsingEncoding:NSUTF8StringEncoding]]);

    NSString *stored = [[self dataDirOf:path] stringByAppendingPathComponent:@"k.bin"];
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:source]);
    XCTAssertEqualObjects([[NSFileManager defaultManager] attributesOfItemAtPath:stored error:nil][NSFileSystemFileNumber], inode,
                          @"the file must be renamed into place, not rewritten");
    HJKVStorageItem *item = [kv getItemForKey:@"k"];
    XCTAssertEqualObjects(item.value, content);
    XCTAssertEqual(item.size, 5000);
    XCTAssertEqualObjects(item.extendedData, [@"m" dataUsingEncoding:NSUTF8StringEncoding]);
    XCTAssertEqual([kv getItemsSize], 5000);
}

- (void)testRegisteringAFileWithoutFilenameStoresItInline {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSData *content = [self dataOfLength:3000 seed:6];
    NSString *source = [self pathNamed:@"source.bin"];
    [content writeToFile:source atomically:YES];

    XCTAssertTrue([kv saveItemWithKey:@"copy" fileAtPath:source moveFile:NO filename:nil extendedData:nil]);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:source]);
    XCTAssertTrue([kv saveItemWithKey:@"move" fileAtPath:source moveFile:YES filename:nil extendedData:nil]);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:source]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"copy"], content);
    XCTAssertEqualObjects([kv getItemValueForKey:@"move"], content);
    XCTAssertTrue([self isInline:@"move" at:path]);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)0);

    XCTAssertFalse([kv saveItemWithKey:@"k2" fileAtPath:[self pathNamed:@"missing"] moveFile:NO filename:nil extendedData:nil]);
    XCTAssertFalse([kv saveItemWithKey:@"k3" fileAtPath:[self pathNamed:@"missing"] moveFile:NO filename:@"k3.bin" extendedData:nil]);
    XCTAssertFalse([kv itemExistForKey:@"k2"]);
}

- (void)testNoTempFilesAreLeftBehind {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    for (int i = 0; i < 10; i++) {
        NSData *value = [self dataOfLength:(NSUInteger)(100 + i) seed:(uint8_t)i];
        XCTAssertTrue([kv saveItemWithKey:@"same" value:value filename:@"same.bin" extendedData:nil]);
    }
    NSString *currentName = [kv getItemFilePathForKey:@"same"].lastPathComponent;
    XCTAssertNotNil(currentName);
    if (currentName) XCTAssertEqualObjects([self filesAtPath:[self dataDirOf:path]], @[currentName]);
    XCTAssertEqual([self filesAtPath:[path stringByAppendingPathComponent:@"tmp"]].count, (NSUInteger)0);
    XCTAssertEqualObjects([kv getItemValueForKey:@"same"], [self dataOfLength:109 seed:9]);
}

#pragma mark - Trash

- (void)testRemovedFilesGoToTheTrashAndAreDeletedInTheBackground {
    NSString *path = [self pathNamed:@"s"];
    NSString *trash = [path stringByAppendingPathComponent:@"trash"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    XCTAssertTrue([self waitUntil:^BOOL{ return [self filesAtPath:trash].count == 0; } timeout:5]);
    for (int i = 0; i < 50; i++) {
        [kv saveItemWithKey:[NSString stringWithFormat:@"k%d", i] value:[self dataOfLength:2000 seed:(uint8_t)i]
                   filename:[NSString stringWithFormat:@"k%d.bin", i] extendedData:[self dataOfLength:4 seed:(uint8_t)i]];
    }
    XCTAssertTrue([kv removeItemsLargerThanSize:1000]);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)0, @"files leave the data directory at once");
    XCTAssertEqual([kv getItemsCount], 0);
    XCTAssertTrue([self waitUntil:^BOOL{ return [self filesAtPath:trash].count == 0; } timeout:5], @"and are unlinked in the background");
}

- (void)testEmptyingTheTrashNeverTouchesANewWriteToTheSamePath {
    NSString *path = [self pathNamed:@"s"];
    NSString *trash = [path stringByAppendingPathComponent:@"trash"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSData *fresh = [self dataOfLength:3000 seed:9];
    for (int round = 0; round < 20; round++) {
        [kv saveItemWithKey:@"k" value:[self dataOfLength:3000 seed:(uint8_t)round] filename:@"k.bin" extendedData:nil];
        [kv removeItemForKey:@"k"];
        [kv saveItemWithKey:@"k" value:fresh filename:@"k.bin" extendedData:nil]; // same path, right after the removal
    }
    XCTAssertTrue([self waitUntil:^BOOL{ return [self filesAtPath:trash].count == 0; } timeout:5]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], fresh);
    XCTAssertEqualObjects([self filesAtPath:[self dataDirOf:path]], @[@"k.bin"]);
}

#pragma mark - Threads

- (void)testConcurrentSameKeyWritesLeaveOneConsistentEntry {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    HJTestConcurrently(200, ^(size_t i) {
        NSData *value = [self dataOfLength:(i % 2 ? 64 : 4096) seed:(uint8_t)i];
        if (i % 3 == 0) {
            [kv saveItemWithKey:@"k" value:value filename:(i % 2 ? @"a.bin" : @"b.bin") extendedData:nil];
        } else if (i % 3 == 1) {
            [kv saveItemWithKey:@"k" value:value filename:nil extendedData:[self dataOfLength:8 seed:1]];
        } else {
            (void)[kv getItemForKey:@"k"];
        }
    });
    XCTAssertEqual([kv getItemsCount], 1);
    HJKVStorageItem *item = [kv getItemForKey:@"k"];
    XCTAssertNotNil(item.value);
    XCTAssertEqual((int)item.value.length, item.size);
    XCTAssertEqual([kv getItemsSize], item.size);
    NSUInteger expectedFiles = [self isInline:@"k" at:path] ? 0 : 1;
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, expectedFiles, @"no orphan files");
}

- (void)testConcurrentMixedAccess {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    const int n = 200;
    HJTestConcurrently(8, ^(size_t worker) {
        for (int i = 0; i < n; i++) {
            int k = i % 50;
            NSString *key = [NSString stringWithFormat:@"k%d", k];
            NSString *filename = k % 2 ? [key stringByAppendingString:@".bin"] : nil;
            switch ((i + (int)worker) % 4) {
                case 0: [kv saveItemWithKey:key value:[self dataOfLength:256 seed:(uint8_t)k] filename:filename extendedData:nil]; break;
                case 1: {
                    NSData *value = [kv getItemValueForKey:key];
                    if (value) XCTAssertEqualObjects(value, ([self dataOfLength:256 seed:(uint8_t)k]));
                } break;
                case 2: (void)[kv getItemsSize]; break;
                default: if (i % 20 == 0) [kv removeItemForKey:key]; else (void)[kv getItemInfoForKey:key]; break;
            }
        }
    });
    XCTAssertLessThanOrEqual([kv getItemsCount], 50);
    XCTAssertEqual([kv getItemsSize], [kv getItemsCount] * 256);
    [self assertTotalsOf:kv matchDatabaseAt:path];
    NSUInteger files = (NSUInteger)[self intForSQL:@"select count(*) from manifest where inline_data is null;" at:path];
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, files, @"one file per file row, no orphans");
}

- (void)testReadsAreNotBlockedByASlowFileWrite {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSData *small = [self dataOfLength:64 seed:1];
    [kv saveItemWithKey:@"small" value:small];
    NSData *big = [self dataOfLength:64 * 1024 * 1024 seed:2];

    __block NSTimeInterval writeDuration = 0;
    __block atomic_bool writing = YES;
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        dispatch_semaphore_signal(started);
        CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
        for (int i = 0; i < 3; i++) {
            [kv saveItemWithKey:@"big" value:big filename:@"big.bin" extendedData:nil];
        }
        writeDuration = (CFAbsoluteTimeGetCurrent() - start) / 3;
        atomic_store(&writing, NO);
        dispatch_semaphore_signal(finished);
    });
    dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);

    NSTimeInterval slowestRead = 0;
    int readsDuringWrite = 0;
    while (atomic_load(&writing)) {
        CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
        XCTAssertEqualObjects([kv getItemValueForKey:@"small"], small);
        slowestRead = MAX(slowestRead, CFAbsoluteTimeGetCurrent() - start);
        readsDuringWrite++;
    }
    dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);

    XCTAssertGreaterThan(readsDuringWrite, 10);
    // with the lock held during file I/O a read would wait for a whole 64 MB write
    XCTAssertLessThan(slowestRead, writeDuration / 2, @"slowest read %.4fs, one write %.4fs", slowestRead, writeDuration);
}

#pragma mark - WAL size

- (unsigned long long)walSizeAt:(NSString *)name {
    NSString *wal = [[self pathNamed:name] stringByAppendingPathComponent:@"manifest.sqlite-wal"];
    return [[NSFileManager defaultManager] attributesOfItemAtPath:wal error:NULL].fileSize;
}

- (void)testWALIsEmptiedOnceWritesStop {
    HJKVStorage *kv = [self storageNamed:@"wal" type:HJKVStorageTypeSQLite];
    NSData *value = [self dataOfLength:4000 seed:1];
    for (int i = 0; i < 1500; i++) {
        XCTAssertTrue(([kv saveItemWithKey:[NSString stringWithFormat:@"k%d", i] value:value]));
    }
    XCTAssertGreaterThan([self walSizeAt:@"wal"], 1024 * 1024ull, @"the burst should have grown the WAL");
    
    BOOL emptied = [self waitUntil:^BOOL { return [self walSizeAt:@"wal"] == 0; } timeout:8];
    XCTAssertTrue(emptied, @"WAL still %llu bytes", [self walSizeAt:@"wal"]);
    
    // nothing lost, here or after reopening
    XCTAssertEqual([kv getItemsCount], 1500);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k1499"], value);
    kv = nil;
    HJKVStorage *reopened = [self storageNamed:@"wal" type:HJKVStorageTypeSQLite];
    XCTAssertEqual([reopened getItemsCount], 1500);
    XCTAssertEqualObjects([reopened getItemValueForKey:@"k0"], value);
}

- (void)testWritesDuringTheIdleCheckpointAreKept {
    HJKVStorage *kv = [self storageNamed:@"wal2" type:HJKVStorageTypeMixed];
    NSData *value = [self dataOfLength:2000 seed:2];
    // writes spread over the idle delay, so idle checkpoints run between them
    for (int round = 0; round < 6; round++) {
        for (int i = 0; i < 50; i++) {
            XCTAssertTrue(([kv saveItemWithKey:[NSString stringWithFormat:@"r%d-%d", round, i] value:value]));
        }
        [NSThread sleepForTimeInterval:0.6];
    }
    [NSThread sleepForTimeInterval:2.5];
    XCTAssertEqual([kv getItemsCount], 300);
    kv = nil;
    HJKVStorage *reopened = [self storageNamed:@"wal2" type:HJKVStorageTypeMixed];
    XCTAssertEqual([reopened getItemsCount], 300);
    XCTAssertEqualObjects([reopened getItemValueForKey:@"r5-49"], value);
}

/// Another connection holds the database briefly (as the checkpointer's connection can): a save waits for it
/// instead of failing at once with SQLITE_BUSY and losing the item.
- (void)testSaveWaitsForABrieflyLockedDatabase {
    NSString *path = [self pathNamed:@"busy"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeSQLite];
    XCTAssertTrue(([kv saveItemWithKey:@"a" value:[self dataOfLength:100 seed:1]]));
    sqlite3 *other = NULL;
    XCTAssertEqual(sqlite3_open([path stringByAppendingPathComponent:@"manifest.sqlite"].fileSystemRepresentation, &other), SQLITE_OK);
    XCTAssertEqual(sqlite3_exec(other, "begin immediate;", NULL, NULL, NULL), SQLITE_OK); // holds the write lock
    dispatch_semaphore_t released = dispatch_semaphore_create(0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        sqlite3_exec(other, "commit;", NULL, NULL, NULL);
        dispatch_semaphore_signal(released);
    });
    BOOL saved = [kv saveItemWithKey:@"b" value:[self dataOfLength:100 seed:2]];
    dispatch_semaphore_wait(released, DISPATCH_TIME_FOREVER);
    sqlite3_close(other);
    XCTAssertTrue(saved, @"the save failed with SQLITE_BUSY instead of waiting");
    XCTAssertEqual([kv getItemsCount], 2);
}

#pragma mark - Totals loaded when first needed

- (void)testTotalsAfterReopeningWithWritesAndRemovalsBeforeTheFirstCount {
    NSString *name = @"totals";
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        for (int i = 0; i < 10; i++) {
            XCTAssertTrue(([kv saveItemWithKey:[NSString stringWithFormat:@"k%d", i] value:[self dataOfLength:100 seed:(uint8_t)i]]));
        }
    }
    HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
    // before any count: a new key, a replaced key (other size), a removed key
    XCTAssertTrue([kv saveItemWithKey:@"new" value:[self dataOfLength:50 seed:1]]);
    XCTAssertTrue([kv saveItemWithKey:@"k0" value:[self dataOfLength:300 seed:2]]);
    XCTAssertTrue([kv removeItemForKey:@"k1"]);
    
    XCTAssertEqual([kv getItemsCount], 10);
    XCTAssertEqual([kv getItemsSize], 8 * 100 + 300 + 50);
    
    // kept in step afterwards
    XCTAssertTrue([kv removeItemForKey:@"new"]);
    XCTAssertTrue([kv saveItemWithKey:@"k2" value:[self dataOfLength:10 seed:3]]);
    XCTAssertEqual([kv getItemsCount], 9);
    XCTAssertEqual([kv getItemsSize], 7 * 100 + 300 + 10);
}

- (void)testTrimAfterReopeningWithoutACountFirst {
    NSString *name = @"totals-trim";
    @autoreleasepool {
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
        for (int i = 0; i < 20; i++) {
            XCTAssertTrue(([kv saveItemWithKey:[NSString stringWithFormat:@"k%d", i] value:[self dataOfLength:100 seed:(uint8_t)i]]));
        }
    }
    HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeMixed];
    XCTAssertTrue([kv removeItemsToFitSize:1000]);
    XCTAssertEqual([kv getItemsSize], 1000);
    XCTAssertTrue([kv removeItemsToFitCount:4]);
    XCTAssertEqual([kv getItemsCount], 4);
}

- (void)testBatchGettersReturnNilWhenNothingIsFound {
    for (NSNumber *type in @[@(HJKVStorageTypeFile), @(HJKVStorageTypeSQLite), @(HJKVStorageTypeMixed)]) {
        HJKVStorage *storage = [[HJKVStorage alloc] initWithPath:[self pathNamed:type.stringValue] type:type.integerValue];
        XCTAssertNil([storage getItemsForKeys:@[@"none"]]);
        XCTAssertNil([storage getItemInfoForKeys:@[@"none"]], @"the same as getItemsForKeys:");
        XCTAssertNil([storage getItemValueForKeys:@[@"none"]]);
        XCTAssertNil([storage getItemInfoForKeys:@[]]);
        [storage saveItemWithKey:@"a" value:[self dataOfLength:10 seed:1] filename:(type.integerValue == HJKVStorageTypeFile ? @"a" : nil) extendedData:nil];
        NSArray *keys = @[@"a", @"none"];
        XCTAssertEqual([storage getItemInfoForKeys:keys].count, 1u);
    }
}

#pragma mark - Trims in batches

- (HJKVStorage *)fileStorageWith:(int)n named:(NSString *)name {
    HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeFile];
    NSData *value = [self dataOfLength:64 seed:1];
    for (int i = 0; i < n; i++) {
        NSString *key = [NSString stringWithFormat:@"k%05d", i];
        XCTAssertTrue([kv saveItemWithKey:key value:value filename:[key stringByAppendingString:@".bin"] extendedData:nil]);
    }
    return kv;
}

/// While a large trim runs on another thread, the storage is not held for the whole trim: another caller gets the
/// lock between batches and sees a count between the start and the end.
- (void)assertTrimOf:(HJKVStorage *)kv from:(int)n releasesTheLockBetweenBatches:(void (^)(HJKVStorage *kv))trim to:(int)end {
    __block atomic_bool done = false;
    dispatch_semaphore_t started = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        dispatch_semaphore_signal(started);
        trim(kv);
        atomic_store(&done, true);
    });
    dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);
    BOOL between = NO;
    while (!atomic_load(&done)) {
        int count = [kv getItemsCount];
        if (count > end && count < n) between = YES;
    }
    XCTAssertTrue(between, @"a caller must get in while the trim runs");
    XCTAssertEqual([kv getItemsCount], end);
}

- (void)testTrimToCountReleasesTheLockBetweenBatches {
    HJKVStorage *kv = [self fileStorageWith:3000 named:@"t"];
    [self assertTrimOf:kv from:3000 releasesTheLockBetweenBatches:^(HJKVStorage *s) { XCTAssertTrue([s removeItemsToFitCount:500]); } to:500];
}

- (void)testTrimToSizeReleasesTheLockBetweenBatches {
    HJKVStorage *kv = [self fileStorageWith:3000 named:@"t"];
    [self assertTrimOf:kv from:3000 releasesTheLockBetweenBatches:^(HJKVStorage *s) { XCTAssertTrue([s removeItemsToFitSize:64 * 500]); } to:500];
}

- (void)testRemovingManyKeysReleasesTheLockBetweenBatches {
    HJKVStorage *kv = [self fileStorageWith:3000 named:@"t"];
    NSMutableArray *keys = [NSMutableArray array];
    for (int i = 0; i < 2500; i++) [keys addObject:[NSString stringWithFormat:@"k%05d", i]];
    [self assertTrimOf:kv from:3000 releasesTheLockBetweenBatches:^(HJKVStorage *s) { XCTAssertTrue([s removeItemForKeys:keys]); } to:500];
    XCTAssertNil([kv getItemForKey:@"k00000"]);
    XCTAssertNotNil([kv getItemForKey:@"k02999"]);
}

- (void)testBatchedTrimsRemoveTheLeastRecentlyUsedAndKeepTheTotals {
    for (NSNumber *type in @[@(HJKVStorageTypeFile), @(HJKVStorageTypeMixed), @(HJKVStorageTypeSQLite)]) {
        NSString *name = [NSString stringWithFormat:@"t%@", type];
        HJKVStorage *kv = [self storageNamed:name type:type.integerValue];
        for (int i = 0; i < 1100; i++) {
            NSString *key = [NSString stringWithFormat:@"k%05d", i];
            XCTAssertTrue([kv saveItemWithKey:key value:[self dataOfLength:100 seed:2] filename:[key stringByAppendingString:@".bin"] extendedData:nil]);
        }
        [self execSQL:@"update manifest set last_access_time = cast(substr(key, 2) as integer) + 1000;" at:[self pathNamed:name]];
        HJKVStorage *reopened = kv; kv = nil; reopened = nil;
        kv = [self storageNamed:name type:type.integerValue];
        XCTAssertTrue([kv removeItemsToFitCount:700]);
        XCTAssertEqual([kv getItemsCount], 700);
        XCTAssertNil([kv getItemInfoForKey:@"k00399"]);
        XCTAssertNotNil([kv getItemInfoForKey:@"k00400"]);
        XCTAssertTrue([kv removeItemsToFitSize:100 * 300]);
        XCTAssertEqual([kv getItemsCount], 300);
        XCTAssertNil([kv getItemInfoForKey:@"k00799"]);
        XCTAssertNotNil([kv getItemInfoForKey:@"k00800"]);
        XCTAssertTrue([kv removeItemsEarlierThanTime:1000 + 1000]);
        XCTAssertEqual([kv getItemsCount], 100);
        XCTAssertNotNil([kv getItemInfoForKey:@"k01000"]);
        [self assertTotalsOf:kv matchDatabaseAt:[self pathNamed:name]];
        if (type.integerValue == HJKVStorageTypeFile) {
            XCTAssertTrue([self waitUntil:^BOOL{
                return [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[self dataDirOf:[self pathNamed:name]] error:nil].count == 100;
            } timeout:5], @"one file per remaining entry");
        }
    }
}

- (void)testAWriteDuringABatchedTrimIsKept {
    HJKVStorage *kv = [self fileStorageWith:3000 named:@"t"];
    __block atomic_bool done = false;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [kv removeItemsToFitCount:1000];
        atomic_store(&done, true);
    });
    // rewrites of the oldest keys while the trim runs: a rewrite is a new access, not something to trim
    int rewritten = 0;
    for (int i = 0; i < 3000 && !atomic_load(&done); i += 7) {
        NSString *key = [NSString stringWithFormat:@"k%05d", i];
        if ([kv saveItemWithKey:key value:[self dataOfLength:64 seed:9] filename:[key stringByAppendingString:@".bin"] extendedData:nil]) rewritten++;
    }
    XCTAssertTrue([self waitUntil:^BOOL{ return atomic_load(&done); } timeout:30]);
    XCTAssertLessThanOrEqual([kv getItemsCount], 1000 + rewritten, @"writes that landed after the trim may add to it");
    [self assertTotalsOf:kv matchDatabaseAt:[self pathNamed:@"t"]];
    // every row has its file, and the data of each is one of the two values written
    for (int i = 0; i < 3000; i++) {
        HJKVStorageItem *item = [kv getItemForKey:[NSString stringWithFormat:@"k%05d", i]];
        if (item) XCTAssertEqual(item.value.length, (NSUInteger)64);
    }
}

- (void)testProgressClearPreservesRewritesAndMetadataUpdates {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeSQLite];
    NSData *original = [self dataOfLength:3 seed:1];
    NSData *updated = [self dataOfLength:3 seed:2];
    for (int i = 0; i < 64; i++) {
        XCTAssertTrue([kv saveItemWithKey:@(i).stringValue value:original]);
    }
    __block int processed = 0;
    [kv removeAllItemsWithProgressBlock:^(int count, int total) {
        processed = count;
        if (count != 32) return;
        for (int i = 0; i < total; i++) {
            NSString *key = @(i).stringValue;
            if (i % 2 && [kv itemExistForKey:key]) {
                XCTAssertTrue([kv updateItemExtendedData:updated forKey:key]);
            } else {
                XCTAssertTrue([kv saveItemWithKey:key value:updated]);
            }
        }
    } endBlock:^(BOOL error) {
        XCTAssertFalse(error);
    }];
    XCTAssertEqual(processed, 64);
    XCTAssertEqual([kv getItemsCount], 64);
    for (int i = 0; i < 64; i++) {
        HJKVStorageItem *item = [kv getItemForKey:@(i).stringValue];
        XCTAssertEqualObjects(item.extendedData ?: item.value, updated);
    }
}

- (void)testNestedProgressClearsKeepIndependentSnapshots {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeSQLite];
    NSData *value = [self dataOfLength:8 seed:4];
    for (int i = 0; i < 96; i++) {
        XCTAssertTrue([kv saveItemWithKey:@(i).stringValue value:value]);
    }
    [kv removeAllItemsWithProgressBlock:^(int count, int total) {
        if (count != 32) return;
        XCTAssertTrue([kv saveItemWithKey:@"between" value:value]);
        [kv removeAllItemsWithProgressBlock:^(int innerCount, int innerTotal) {
            if (innerCount != 32) return;
            for (int i = 0; i < total; i++) {
                // Even a byte-identical rewrite is newer than both snapshots.
                XCTAssertTrue([kv saveItemWithKey:@(i).stringValue value:value]);
            }
        } endBlock:^(BOOL error) {
            XCTAssertFalse(error);
        }];
    } endBlock:^(BOOL error) {
        XCTAssertFalse(error);
    }];
    XCTAssertFalse([kv itemExistForKey:@"between"]);
    XCTAssertEqual([kv getItemsCount], 96);
}

- (void)testTrimAndProgressClearPreserveLeadingFEFFInKeys {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeSQLite];
    NSString *key = @"\uFEFFk";
    NSData *small = [self dataOfLength:1 seed:1];
    NSData *large = [self dataOfLength:5 seed:2];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:small]);
    XCTAssertTrue([kv saveItemWithKey:key value:large]);
    XCTAssertTrue([kv removeItemsLargerThanSize:3]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], small);
    XCTAssertFalse([kv itemExistForKey:key]);
    for (NSString *other in @[key, @"\uFEFF", @"\uFEFF\uFEFFk"]) {
        XCTAssertTrue([kv saveItemWithKey:other value:large]);
    }
    XCTAssertEqual([kv getItemsCount], 4);
    [kv removeAllItemsWithProgressBlock:nil endBlock:^(BOOL error) { XCTAssertFalse(error); }];
    XCTAssertEqual([kv getItemsCount], 0);
}

- (void)testLeadingFEFFInFilenameSurvivesReadAndScan {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeFile];
    NSData *data = [self dataOfLength:8 seed:1];
    NSString *name = @"\uFEFFfile.bin";
    XCTAssertTrue([kv saveItemWithKey:@"key" value:data filename:name extendedData:nil]);
    XCTAssertEqualObjects([kv getItemForKey:@"key"].filename, name);
    [kv _scanDataFiles];
    XCTAssertEqualObjects([kv getItemValueForKey:@"key"], data);
}

/// The file system refuses these characters (EILSEQ): in the name, in the extension only, in both.
- (void)testFilenamesTheFileSystemRefusesFallBackToAGeneratedOne {
    NSData *data = [self dataOfLength:64 seed:1];
    NSString *source = [self pathNamed:@"source"];
    XCTAssertTrue([data writeToFile:source atomically:YES]);
    // literals cannot spell a noncharacter or an unassigned code point
    for (NSNumber *codePoint in @[@0xFFFE, @0xFFFF, @0x0378]) {
        unichar c = codePoint.unsignedShortValue;
        NSString *refused = [NSString stringWithCharacters:&c length:1];
        HJKVStorage *kv = [self storageNamed:[NSString stringWithFormat:@"s%x", c] type:HJKVStorageTypeFile];
        NSArray<NSString *> *names = @[[refused stringByAppendingString:@".bin"], [@"file." stringByAppendingString:refused],
                                       [NSString stringWithFormat:@"%@.%@", refused, refused]];
        for (NSString *name in names) {
            XCTAssertTrue([kv saveItemWithKey:name value:data filename:name extendedData:nil]);
            XCTAssertTrue([kv saveItemWithKey:name value:data filename:name extendedData:nil], @"overwrite");
            XCTAssertTrue([kv saveItemWithKey:[@"file " stringByAppendingString:name] fileAtPath:source moveFile:NO filename:name extendedData:nil]);
            XCTAssertEqualObjects([kv getItemValueForKey:name], data);
        }
        XCTAssertEqualObjects([kv getItemForKey:names[0]].filename.pathExtension, @"bin", @"a usable extension is kept");
        XCTAssertEqualObjects([kv getItemForKey:names[1]].filename.pathExtension, @"");
        [kv _scanDataFiles];
        XCTAssertEqual([self filesAtPath:[kv.path stringByAppendingPathComponent:@"data"]].count, (NSUInteger)6, @"overwritten files are gone");
        for (NSString *name in names) {
            XCTAssertEqualObjects([kv getItemValueForKey:name], data);
            XCTAssertTrue([kv removeItemForKey:name]);
        }
        XCTAssertEqual([self filesAtPath:[kv.path stringByAppendingPathComponent:@"data"]].count, (NSUInteger)3);
    }
}

#pragma mark - Access times that cannot be written

static NSString *const kRejectAccessTimes = @"create trigger reject_access before update of last_access_time on manifest "
                                             "begin select raise(abort, 'test'); end;";

/// What was just read must not be taken for the oldest entry because its access time could not be written.
- (void)testTrimsStopWhenAccessTimesCannotBeWritten {
    NSData *value = [self dataOfLength:100 seed:1];
    int recent = (int)time(NULL) - 1000;
    NSDictionary<NSString *, BOOL (^)(HJKVStorage *)> *trims = @{
        @"age": ^BOOL(HJKVStorage *kv) { return [kv removeItemsEarlierThanTime:recent]; },
        @"count": ^BOOL(HJKVStorage *kv) { return [kv removeItemsToFitCount:1]; },
        @"size": ^BOOL(HJKVStorage *kv) { return [kv removeItemsToFitSize:100]; },
    };
    for (NSString *name in trims) {
        NSString *path = [self pathNamed:name];
        HJKVStorage *kv = [self storageNamed:name type:HJKVStorageTypeSQLite];
        kv.errorLogsEnabled = NO;
        XCTAssertTrue([kv saveItemWithKey:@"read" value:value]);
        XCTAssertTrue([kv saveItemWithKey:@"old" value:value]);
        XCTAssertTrue([self execSQL:@"update manifest set last_access_time = case key when 'read' then 100 else 200 end;" at:path]);
        XCTAssertNotNil([kv getItemValueForKey:@"read"]);
        XCTAssertTrue([self execSQL:kRejectAccessTimes at:path]);
        XCTAssertFalse(trims[name](kv), @"%@", name);
        XCTAssertEqual([kv getItemsCount], 2, @"%@", name);
        XCTAssertFalse([kv flushManifest]);
        XCTAssertTrue([self execSQL:@"drop trigger reject_access;" at:path]);
        XCTAssertTrue(trims[name](kv), @"%@", name);
        XCTAssertTrue([kv itemExistForKey:@"read"], @"%@: its access time was kept", name);
        XCTAssertFalse([kv itemExistForKey:@"old"], @"%@", name);
        XCTAssertTrue([kv flushManifest]);
    }
}

/// One row that cannot be updated: none is written, all are kept, also past the number that starts a flush.
- (void)testAccessTimesAreWrittenAllOrNoneAndKeptForTheNextFlush {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeSQLite];
    kv.errorLogsEnabled = NO;
    const int count = 600;
    for (int i = 0; i < count; i++) XCTAssertTrue(([kv saveItemWithKey:[NSString stringWithFormat:@"k%d", i] value:[self dataOfLength:8 seed:i]]));
    XCTAssertTrue([self execSQL:@"update manifest set last_access_time = 100;" at:path]);
    XCTAssertTrue([self execSQL:@"create trigger reject_access before update of last_access_time on manifest when old.key = 'k7' "
                               "begin select raise(abort, 'test'); end;" at:path]);
    for (int i = 0; i < count; i++) XCTAssertNotNil(([kv getItemValueForKey:[NSString stringWithFormat:@"k%d", i]]));
    XCTAssertFalse([kv flushManifest]);
    XCTAssertEqual([self intForSQL:@"select count(*) from manifest where last_access_time > 100;" at:path], 0);
    XCTAssertTrue([self execSQL:@"drop trigger reject_access;" at:path]);
    XCTAssertTrue([kv flushManifest]);
    XCTAssertEqual([self intForSQL:@"select count(*) from manifest where last_access_time > 100;" at:path], count);
    XCTAssertTrue([kv flushManifest], @"nothing left to write");
}

- (void)testEmptyExtendedDataIsNotNoExtendedData {
    for (NSNumber *type in @[@(HJKVStorageTypeFile), @(HJKVStorageTypeSQLite), @(HJKVStorageTypeMixed)]) {
        NSString *name = [NSString stringWithFormat:@"s%@", type];
        NSData *value = [self dataOfLength:64 seed:1];
        @autoreleasepool {
            HJKVStorage *kv = [self storageNamed:name type:type.unsignedIntegerValue];
            XCTAssertTrue([kv saveItemWithKey:@"empty" value:value filename:@"empty" extendedData:[NSData data]]);
            XCTAssertTrue([kv saveItemWithKey:@"none" value:value filename:@"none" extendedData:nil]);
            XCTAssertTrue([kv saveItemWithKey:@"updated" value:value filename:@"updated" extendedData:value]);
            XCTAssertTrue([kv updateItemExtendedData:[NSMutableData data] forKey:@"updated"]);
        }
        HJKVStorage *kv = [self storageNamed:name type:type.unsignedIntegerValue];
        for (NSString *key in @[@"empty", @"updated"]) {
            XCTAssertEqualObjects([kv getItemForKey:key].extendedData, [NSData data]);
            XCTAssertEqualObjects([kv getItemInfoForKey:key].extendedData, [NSData data]);
            XCTAssertEqualObjects([kv getItemExtendedDataForKey:key], [NSData data]);
        }
        XCTAssertNil([kv getItemForKey:@"none"].extendedData);
        XCTAssertTrue([kv updateItemExtendedData:nil forKey:@"empty"]);
        XCTAssertNil([kv getItemExtendedDataForKey:@"empty"]);
        XCTAssertEqualObjects([kv getItemValueForKey:@"empty"], value);
    }
}

#pragma mark - Rows without a usable key

/// `count` old rows whose key is the SQL expression `key` (NULL: what 3.0.0 stored for a key that is not UTF-8).
- (void)insertRows:(int)count key:(NSString *)key size:(int)size at:(NSString *)path {
    NSString *sql = [NSString stringWithFormat:@"with recursive n(i) as (select 1 union all select i + 1 from n where i < %d) "
        "insert into manifest (key, size, inline_data, modification_time, last_access_time) select %@, %d, zeroblob(%d), 1, 1 from n;",
        count, key, size, size];
    XCTAssertTrue([self execSQL:sql at:path]);
}

- (void)testRowsWithNullKeysAreRemovedAfterOpening {
    for (NSNumber *type in @[@(HJKVStorageTypeSQLite), @(HJKVStorageTypeMixed)]) {
        NSString *path = [self pathNamed:[@"s" stringByAppendingString:type.stringValue]];
        @autoreleasepool {
            HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:type.unsignedIntegerValue];
            XCTAssertTrue([kv saveItemWithKey:@"good" value:[self dataOfLength:100 seed:1]]);
        }
        [self insertRows:600 key:@"NULL" size:10 at:path];
        // one that owns a file
        NSString *file = [[self dataDirOf:path] stringByAppendingPathComponent:@"lost"];
        XCTAssertTrue([[self dataOfLength:10 seed:2] writeToFile:file atomically:NO]);
        XCTAssertTrue([self execSQL:@"insert into manifest (key, filename, size, modification_time, last_access_time) values (NULL, 'lost', 10, 1, 1);" at:path]);

        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:type.unsignedIntegerValue];
        XCTAssertEqual([kv getItemsCount], 602);
        XCTAssertTrue(([self waitUntil:^BOOL { return [kv getItemsCount] == 1; } timeout:5]));
        [self assertTotalsOf:kv matchDatabaseAt:path];
        XCTAssertEqualObjects([kv getItemValueForKey:@"good"], [self dataOfLength:100 seed:1]);
        XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:file]);
    }
}

- (void)testTrimsRemoveRowsWithoutAUsableKeyInsteadOfGoodOnes {
    NSArray<BOOL (^)(HJKVStorage *)> *trims = @[
        ^BOOL(HJKVStorage *kv) { return [kv removeItemsToFitCount:10]; },
        ^BOOL(HJKVStorage *kv) { return [kv removeItemsToFitSize:1000]; },
        ^BOOL(HJKVStorage *kv) { return [kv removeItemsEarlierThanTime:100]; },
        ^BOOL(HJKVStorage *kv) { return [kv removeItemsLargerThanSize:40]; },
    ];
    // NULL, and bytes that are not UTF-8; more than one batch
    NSArray<NSString *> *keys = @[@"NULL", @"cast(x'ff' || cast(i as blob) as text)"];
    for (NSUInteger t = 0; t < trims.count; t++) {
        for (NSUInteger k = 0; k < keys.count; k++) {
            NSString *path = [self pathNamed:[NSString stringWithFormat:@"t%lu-%lu", (unsigned long)t, (unsigned long)k]];
            @autoreleasepool {
                HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
                for (int i = 0; i < 5; i++) {
                    XCTAssertTrue(([kv saveItemWithKey:[NSString stringWithFormat:@"good%d", i] value:[self dataOfLength:30 seed:i]]));
                }
            }
            [self insertRows:600 key:keys[k] size:50 at:path];
            HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed]; // counts them
            XCTAssertTrue(trims[t](kv), @"trim %lu", (unsigned long)t);
            XCTAssertEqual([kv getItemsCount], 5, @"trim %lu key %lu", (unsigned long)t, (unsigned long)k);
            for (int i = 0; i < 5; i++) {
                XCTAssertTrue(([kv itemExistForKey:[NSString stringWithFormat:@"good%d", i]]));
            }
            [self assertTotalsOf:kv matchDatabaseAt:path];
        }
    }
}

- (void)testClearWithProgressRemovesRowsWithoutAUsableKey {
    for (int good = 0; good < 2; good++) {
        NSString *path = [self pathNamed:[NSString stringWithFormat:@"p%d", good]];
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
        if (good) XCTAssertTrue([kv saveItemWithKey:@"good" value:[self dataOfLength:30 seed:1]]);
        [self insertRows:300 key:@"cast(x'ff' || cast(i as blob) as text)" size:50 at:path];
        __block int ended = 0;
        [kv removeAllItemsWithProgressBlock:nil endBlock:^(BOOL error) {
            XCTAssertFalse(error);
            ended++;
        }];
        XCTAssertEqual(ended, 1);
        XCTAssertEqual([self intForSQL:@"select count(*) from manifest;" at:path], 0);
        XCTAssertEqual([kv getItemsCount], 0);
    }
}

#pragma mark - Opening again

- (void)testAStorageOpensAgainAfterAnyNumberOfFailures {
    NSString *path = [self pathNamed:@"reopen"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeSQLite];
    NSData *value = [self dataOfLength:10 seed:1];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:value]);
    [kv _lock];
    [kv _dbClose];
    [kv _unlock];
    // a directory in the place of the database: SQLite cannot open it
    NSFileManager *manager = [NSFileManager defaultManager];
    NSString *database = [path stringByAppendingPathComponent:@"manifest.sqlite"], *aside = [self pathNamed:@"aside"];
    XCTAssertTrue([manager moveItemAtPath:database toPath:aside error:NULL]);
    XCTAssertTrue([manager createDirectoryAtPath:database withIntermediateDirectories:NO attributes:nil error:NULL]);
    for (int i = 0; i < 12; i++) {
        [kv setValue:@(-10) forKey:@"_lastOpenErrorTime"]; // as if the two seconds between attempts had passed
        XCTAssertNil([kv getItemValueForKey:@"k"]);
    }
    XCTAssertTrue([manager removeItemAtPath:database error:NULL]);
    XCTAssertTrue([manager moveItemAtPath:aside toPath:database error:NULL]);
    [kv setValue:@(-10) forKey:@"_lastOpenErrorTime"];
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], value);
}

#pragma mark - Suspension

- (void)postAppNotification:(NSNotificationName)name {
    [[NSNotificationCenter defaultCenter] postNotificationName:name object:UIApplication.sharedApplication];
}

- (HJActivityStorage *)sharedStorageNamed:(NSString *)name {
    NSString *path = [[self pathNamed:@"Containers/Shared/AppGroup"] stringByAppendingPathComponent:name];
    HJActivityStorage *kv = [[HJActivityStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    XCTAssertNotNil(kv);
    return kv;
}

- (void)testUsesInTheBackgroundOfASharedContainerRunInAnActivity {
    HJActivityStorage *kv = [self sharedStorageNamed:@"s"];
    NSData *value = [self dataOfLength:100 seed:1];
    XCTAssertTrue([kv saveItemWithKey:@"foreground" value:value]);
    XCTAssertEqual(kv.started, 0);
    [self postAppNotification:UIApplicationDidEnterBackgroundNotification];
    XCTAssertEqual(kv.started, 1, @"for what runs just then");
    XCTAssertTrue([self waitUntil:^BOOL { return kv.running == 0; } timeout:5], @"it ends when the storage is not used");
    // every use from here on finds one running, and uses close to each other share it; the last is a checkpoint 2 s later
    NSInteger before = kv.started;
    for (int i = 0; i < 50; i++) {
        XCTAssertTrue(([kv saveItemWithKey:[NSString stringWithFormat:@"%d", i] value:value]));
        XCTAssertEqual(kv.running, 1);
        XCTAssertNotNil([kv getItemValueForKey:@"foreground"]);
    }
    XCTAssertEqual(kv.started, before + 1);
    XCTAssertTrue([self waitUntil:^BOOL { return kv.running == 0; } timeout:5]);
    [self postAppNotification:UIApplicationWillEnterForegroundNotification];
    before = kv.started;
    XCTAssertTrue([kv saveItemWithKey:@"foreground" value:value]);
    XCTAssertEqual(kv.started, before);
}

- (void)testAnActivityEndsAtOnceInTheForeground {
    HJActivityStorage *kv = [self sharedStorageNamed:@"s"];
    [kv setValue:@(60 * NSEC_PER_SEC) forKey:@"_activityIdleTime"]; // it does not end by itself
    [self postAppNotification:UIApplicationDidEnterBackgroundNotification];
    XCTAssertEqual(kv.running, 1);
    [self postAppNotification:UIApplicationWillEnterForegroundNotification];
    XCTAssertTrue([self waitUntil:^BOOL { return kv.running == 0; } timeout:10]);
}

/// The time runs out while a thread keeps writing: the activity ends between two writes, nothing uses the database for
/// a moment, and then the writes go on. None fails.
- (void)testAnExpiredActivityEndsWithTheDatabaseUnused {
    for (int refused = 0; refused < 2; refused++) {
        HJActivityStorage *kv = [self sharedStorageNamed:refused ? @"r" : @"s"];
        [kv setValue:@(2 * NSEC_PER_SEC) forKey:@"_expiredPause"];
        NSData *value = [self dataOfLength:100 seed:1];
        __block atomic_int written = 0, failed = 0;
        __block atomic_bool stop = false;
        dispatch_group_t writer = dispatch_group_create();
        dispatch_group_async(writer, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            for (int i = 0; !atomic_load(&stop); i++) @autoreleasepool {
                if (![kv saveItemWithKey:@(i % 100).stringValue value:value]) atomic_fetch_add(&failed, 1);
                atomic_fetch_add(&written, 1);
            }
        });
        XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&written) > 10; } timeout:5]);
        kv.refuses = refused;
        [self postAppNotification:UIApplicationDidEnterBackgroundNotification];
        if (!refused) {
            [NSThread sleepForTimeInterval:0.5];
            XCTAssertEqual(kv.running, 1, @"still used");
            XCTAssertEqual(kv.started, 1);
            kv.current(YES);
        }
        XCTAssertTrue([self waitUntil:^BOOL { return kv.running == 0; } timeout:5]);
        int atEnd = atomic_load(&written);
        [NSThread sleepForTimeInterval:0.4];
        XCTAssertLessThanOrEqual(atomic_load(&written), atEnd + 1, @"unused after the end (one write may just have been counted)");
        // not suspended after all: the uses go on by themselves, without asking for time again
        XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&written) > atEnd + 10; } timeout:15]);
        XCTAssertEqual(kv.started, 1);
        [self postAppNotification:UIApplicationWillEnterForegroundNotification];
        kv.refuses = NO;
        // and the next time in the background it asks again
        [self postAppNotification:UIApplicationDidEnterBackgroundNotification];
        XCTAssertTrue([self waitUntil:^BOOL { return kv.started == 2; } timeout:10]);
        [self postAppNotification:UIApplicationWillEnterForegroundNotification];
        atomic_store(&stop, true);
        XCTAssertEqual(dispatch_group_wait(writer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
        XCTAssertEqual(atomic_load(&failed), 0);
    }
}

/// Another thread waits for the end of the pause; the main thread does not, and ends it.
- (void)testTheMainThreadDoesNotWaitForThePause {
    HJActivityStorage *kv = [self sharedStorageNamed:@"s"];
    [kv setValue:@(30 * NSEC_PER_SEC) forKey:@"_expiredPause"];
    NSData *value = [self dataOfLength:100 seed:1];
    [self postAppNotification:UIApplicationDidEnterBackgroundNotification];
    XCTAssertTrue([self waitUntil:^BOOL { return kv.current != nil; } timeout:10]);
    kv.current(YES);
    XCTAssertTrue([self waitUntil:^BOOL { return kv.running == 0; } timeout:10]);
    dispatch_semaphore_t written = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        XCTAssertTrue([kv saveItemWithKey:@"other" value:value]);
        dispatch_semaphore_signal(written);
    });
    XCTAssertNotEqual(dispatch_semaphore_wait(written, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
    NSDate *start = [NSDate date];
    XCTAssertTrue([kv saveItemWithKey:@"main" value:value]);
    XCTAssertLessThan(-start.timeIntervalSinceNow, 15, @"the pause is 30 s here");
    XCTAssertEqual(dispatch_semaphore_wait(written, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)), 0);
    [self postAppNotification:UIApplicationWillEnterForegroundNotification];
}

/// The app comes back during the pause after an expired activity: the uses go on at once.
- (void)testThePauseEndsInTheForeground {
    HJActivityStorage *kv = [self sharedStorageNamed:@"s"];
    [kv setValue:@(30 * NSEC_PER_SEC) forKey:@"_expiredPause"];
    NSData *value = [self dataOfLength:100 seed:1];
    [self postAppNotification:UIApplicationDidEnterBackgroundNotification];
    XCTAssertTrue([self waitUntil:^BOOL { return kv.current != nil; } timeout:10]);
    kv.current(YES);
    XCTAssertTrue([self waitUntil:^BOOL { return kv.running == 0; } timeout:10]);
    [self postAppNotification:UIApplicationWillEnterForegroundNotification];
    dispatch_semaphore_t written = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ // the main thread would not wait anyway
        XCTAssertTrue([kv saveItemWithKey:@"k" value:value]);
        dispatch_semaphore_signal(written);
    });
    XCTAssertEqual(dispatch_semaphore_wait(written, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)), 0, @"the pause is 30 s here");
}

- (void)testAnotherDirectoryTakesNoActivity {
    HJActivityStorage *kv = [[HJActivityStorage alloc] initWithPath:[self pathNamed:@"own"] type:HJKVStorageTypeMixed];
    [self postAppNotification:UIApplicationDidEnterBackgroundNotification];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:[self dataOfLength:100 seed:1]]);
    XCTAssertEqual(kv.started, 0);
    [self postAppNotification:UIApplicationWillEnterForegroundNotification];
}

- (void)testAnActivityKeepsTheStorageOnlyUntilItEnds {
    __weak HJActivityStorage *weakKV = nil;
    @autoreleasepool {
        HJActivityStorage *kv = [self sharedStorageNamed:@"s"];
        weakKV = kv;
        [self postAppNotification:UIApplicationDidEnterBackgroundNotification];
        XCTAssertTrue([kv saveItemWithKey:@"k" value:[self dataOfLength:100 seed:1]]);
    }
    XCTAssertTrue([self waitUntil:^BOOL { return weakKV == nil; } timeout:5]);
    [self postAppNotification:UIApplicationWillEnterForegroundNotification];
}

/// An activity keeps the storage while it runs, so it is often released just as that ends.
- (void)testClosingInTheBackgroundOfASharedContainerRunsInAnActivity {
    Class processInfo = object_getClass(NSProcessInfo.processInfo); // may be a subclass with its own implementation
    Method real = class_getInstanceMethod(processInfo, @selector(performExpiringActivityWithReason:usingBlock:));
    Method counting = class_getInstanceMethod(processInfo, @selector(hj_performExpiringActivityWithReason:usingBlock:));
    atomic_store(&gCloses, 0);
    atomic_store(&gClosesWithoutActivity, 0);
    method_exchangeImplementations(real, counting);
    atomic_store(&gActivitiesStarted, 0);
    NSData *value = [self dataOfLength:2000 seed:1];
    for (int round = 0; round < 10; round++) {
        NSString *path = [[self pathNamed:@"Containers/Shared/AppGroup"] stringByAppendingPathComponent:@(round % 5).stringValue];
        @autoreleasepool {
            HJClosingStorage *kv = [[HJClosingStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
            [kv setValue:@(10 * NSEC_PER_SEC) forKey:@"_activityStartTimeout"]; // the system may be slow to answer
            [self postAppNotification:UIApplicationDidEnterBackgroundNotification];
            for (int i = 0; i < 20; i++) XCTAssertTrue(([kv saveItemWithKey:@(i).stringValue value:value]));
        }
        if (round % 2) continue; // opened again while the last one may still be closing
        XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&gCloses) == round + 1; } timeout:20]);
    }
    XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&gCloses) == 10; } timeout:20]);
    XCTAssertGreaterThanOrEqual(atomic_load(&gActivitiesStarted), 10, @"they are counted");
    XCTAssertEqual(atomic_load(&gClosesWithoutActivity), 0);
    XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&gActivities) == 0; } timeout:5], @"they end");
    method_exchangeImplementations(real, counting);
    [self postAppNotification:UIApplicationWillEnterForegroundNotification];
    HJKVStorage *kv = [self sharedStorageNamed:@"0"];
    XCTAssertEqual([kv getItemsCount], 20);
    XCTAssertEqualObjects([kv getItemValueForKey:@"7"], value);
}

#pragma mark - Several processes

// Two storages on one directory stand for two processes: they share nothing but the files (in the library, storages with
// `multiProcess` do not look at each other in any other way). The examples run an app and extensions (docs/APP-GROUP.md).

- (HJKVStorage *)multiStorageNamed:(NSString *)name {
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:name] type:HJKVStorageTypeMixed multiProcess:YES];
    XCTAssertNotNil(kv);
    return kv;
}

- (void)onThreads:(size_t)count run:(void (^)(size_t thread))block {
    dispatch_group_t group = dispatch_group_create();
    for (size_t i = 0; i < count; i++) dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ block(i); });
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
}

- (void)testBothProcessesCreateTheDirectory {
    for (int round = 0; round < 10; round++) @autoreleasepool {
        NSString *name = [NSString stringWithFormat:@"m%d", round];
        [self pathNamed:name];
        __block atomic_int failed = 0;
        [self onThreads:2 run:^(size_t process) {
            HJKVStorage *kv = [self multiStorageNamed:name];
            for (int i = 0; i < 60; i++) @autoreleasepool {
                NSString *key = [NSString stringWithFormat:@"%zu-%d", process, i];
                NSData *value = [self dataOfLength:200 + i seed:i];
                if (![kv saveItemWithKey:key value:value filename:i % 3 ? nil : key extendedData:nil]) atomic_fetch_add(&failed, 1);
                if (![[kv getItemValueForKey:key] isEqual:value]) atomic_fetch_add(&failed, 1);
            }
        }];
        XCTAssertEqual(atomic_load(&failed), 0);
        HJKVStorage *kv = [self multiStorageNamed:name];
        XCTAssertEqual([kv getItemsCount], 120);
        for (int i = 0; i < 60; i++) {
            for (int process = 0; process < 2; process++) {
                XCTAssertEqualObjects(([kv getItemValueForKey:[NSString stringWithFormat:@"%d-%d", process, i]]), [self dataOfLength:200 + i seed:i]);
            }
        }
    }
}

- (void)testChangesAndTotalsHoldInBothProcesses {
    HJKVStorage *a = [self multiStorageNamed:@"m"], *b = [self multiStorageNamed:@"m"];
    NSData *small = [self dataOfLength:100 seed:1], *large = [self dataOfLength:5000 seed:2];
    XCTAssertEqual([b getItemsCount], 0);
    XCTAssertTrue([a saveItemWithKey:@"k" value:small]);
    XCTAssertEqualObjects([b getItemValueForKey:@"k"], small);
    XCTAssertEqual([b getItemsCount], 1);
    XCTAssertTrue([b saveItemWithKey:@"k" value:large filename:@"f" extendedData:small]);
    XCTAssertEqualObjects([a getItemValueForKey:@"k"], large);
    XCTAssertEqualObjects([a getItemExtendedDataForKey:@"k"], small);
    XCTAssertEqual([a getItemsSize], 5000);
    XCTAssertEqual([a getItemsCount], 1);
    XCTAssertTrue([a removeItemForKey:@"k"]);
    XCTAssertFalse([b itemExistForKey:@"k"]);
    XCTAssertEqual([b getItemsSize], 0);
    // a trim in one goes by what both have stored
    for (int i = 0; i < 20; i++) XCTAssertTrue(([(i % 2 ? a : b) saveItemWithKey:@(i).stringValue value:small]));
    XCTAssertTrue([b removeItemsToFitCount:5]);
    XCTAssertEqual([a getItemsCount], 5);
    XCTAssertTrue([a removeAllItems]);
    XCTAssertEqual([b getItemsCount], 0);
    XCTAssertNil([b getItemForKey:@"19"]);
    XCTAssertTrue([b saveItemWithKey:@"new" value:small], @"to the new database");
    XCTAssertEqualObjects([a getItemValueForKey:@"new"], small);
}

- (void)testNoWriteFailsWhileTheOtherProcessClears {
    HJKVStorage *a = [self multiStorageNamed:@"m"], *b = [self multiStorageNamed:@"m"];
    __block atomic_int failed = 0, wrong = 0;
    [self onThreads:3 run:^(size_t thread) {
        for (int i = 0; i < (thread ? 300 : 40); i++) @autoreleasepool {
            if (thread == 0) {
                if (![a removeAllItems]) atomic_fetch_add(&failed, 1);
                [NSThread sleepForTimeInterval:0.003];
                continue;
            }
            NSString *key = [NSString stringWithFormat:@"%zu-%d", thread, i % 50];
            NSData *value = [self dataOfLength:300 + i % 50 seed:i % 50];
            HJKVStorage *kv = thread == 1 ? b : a;
            if (![kv saveItemWithKey:key value:value filename:i % 2 ? nil : key extendedData:nil]) atomic_fetch_add(&failed, 1);
            NSData *read = [(thread == 1 ? a : b) getItemValueForKey:key];
            if (read && ![read isEqual:value]) atomic_fetch_add(&wrong, 1);
        }
    }];
    XCTAssertEqual(atomic_load(&failed), 0);
    XCTAssertEqual(atomic_load(&wrong), 0);
    XCTAssertEqual([a getItemsCount], [self intForSQL:@"select count(*) from manifest;" at:[self pathNamed:@"m"]]);
    XCTAssertEqual([b getItemsSize], [self intForSQL:@"select ifnull(sum(size), 0) from manifest;" at:[self pathNamed:@"m"]]);
}

- (void)testAReadDoesNotWaitForTheOtherProcess {
    HJKVStorage *a = [self multiStorageNamed:@"m"], *b = [self multiStorageNamed:@"m"];
    NSData *value = [self dataOfLength:100 seed:1];
    XCTAssertTrue([a saveItemWithKey:@"k" value:value]);
    XCTAssertEqual([b getItemsCount], 1);
    [a _lock];
    dispatch_semaphore_t read = dispatch_semaphore_create(0), written = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        XCTAssertEqualObjects([b getItemValueForKey:@"k"], value);
        XCTAssertTrue([b itemExistForKey:@"k"]);
        dispatch_semaphore_signal(read);
        XCTAssertTrue([b saveItemWithKey:@"k2" value:value]);
        dispatch_semaphore_signal(written);
    });
    XCTAssertEqual(dispatch_semaphore_wait(read, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    XCTAssertNotEqual(dispatch_semaphore_wait(written, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 5)), 0, @"a write does");
    [a _unlock];
    XCTAssertEqual(dispatch_semaphore_wait(written, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    XCTAssertEqual([a getItemsCount], 2);
}

- (void)testAProgressClearKeepsWhatTheOtherProcessWritesMeanwhile {
    HJKVStorage *a = [self multiStorageNamed:@"m"], *b = [self multiStorageNamed:@"m"];
    NSData *old = [self dataOfLength:100 seed:1], *new = [self dataOfLength:120 seed:2];
    for (int i = 0; i < 200; i++) XCTAssertTrue([a saveItemWithKey:@(i).stringValue value:old]); // in the very second of the clear
    __block BOOL written = NO;
    [a removeAllItemsWithProgressBlock:^(int removeCount, int totalCount) {
        if (written) return;
        written = YES;
        for (int i = 0; i < 200; i += 10) XCTAssertTrue([b saveItemWithKey:@(i).stringValue value:new]);
        XCTAssertTrue([b saveItemWithKey:@"added" value:new]);
    } endBlock:^(BOOL error) {
        XCTAssertFalse(error);
    }];
    for (int i = 0; i < 200; i += 10) XCTAssertEqualObjects([a getItemValueForKey:@(i).stringValue], new);
    XCTAssertEqualObjects([a getItemValueForKey:@"added"], new);
    // an old entry may stay when its hash is that of a new one
    XCTAssertLessThanOrEqual([a getItemsCount], 25);

    // the other process removes everything in the middle: nothing is left to do
    for (int i = 0; i < 200; i++) XCTAssertTrue([a saveItemWithKey:@(i).stringValue value:old]);
    written = NO;
    [a removeAllItemsWithProgressBlock:^(int removeCount, int totalCount) {
        if (written) return;
        written = YES;
        XCTAssertTrue([b removeAllItems]);
        XCTAssertTrue([b saveItemWithKey:@"199" value:new]);
    } endBlock:^(BOOL error) {
        XCTAssertFalse(error);
    }];
    XCTAssertEqualObjects([a getItemValueForKey:@"199"], new);
    XCTAssertEqual([a getItemsCount], 1);
}

- (void)testAMoveKeepsWhatTheOtherProcessWritesMeanwhile {
    HJKVStorage *a = [self multiStorageNamed:@"m"], *b = [self multiStorageNamed:@"m"];
    NSData *old = [self dataOfLength:100 seed:1], *new = [self dataOfLength:100 seed:2];
    XCTAssertTrue([a saveItemWithKey:@"k" value:old]);
    XCTAssertFalse([a _takeItemForKey:@"k" copy:^BOOL(HJKVStorageItem *item, NSString *path) {
        XCTAssertEqualObjects(item.value, old);
        return [b saveItemWithKey:@"k" value:new];
    }]);
    XCTAssertEqualObjects([a getItemValueForKey:@"k"], new);
    XCTAssertTrue(([a _takeItemForKey:@"k" copy:^BOOL(HJKVStorageItem *item, NSString *path) { return YES; }]));
    XCTAssertFalse([b itemExistForKey:@"k"]);
}

/// What the memory of the last run says is not trusted: it may be from before a power loss, or of a backup.
- (void)testTotalsAreCountedAgainOnOpening {
    NSString *path = [self pathNamed:@"m"];
    @autoreleasepool {
        HJKVStorage *a = [self multiStorageNamed:@"m"];
        for (int i = 0; i < 3; i++) XCTAssertTrue([a saveItemWithKey:@(i).stringValue value:[self dataOfLength:10 seed:i]]);
        XCTAssertEqual([a getItemsCount], 3);
    }
    XCTAssertTrue([self execSQL:@"delete from manifest where key = '1';" at:path]);
    HJKVStorage *a = [self multiStorageNamed:@"m"];
    XCTAssertEqual([a getItemsCount], 2);
    XCTAssertEqual([a getItemsSize], 20);
}

- (void)testARebuildInTheOtherProcessLosesNothing {
    HJKVStorage *a = [self multiStorageNamed:@"m"], *b = [self multiStorageNamed:@"m"];
    NSData *value = [self dataOfLength:100 seed:1];
    for (int i = 0; i < 50; i++) XCTAssertTrue([(i % 2 ? a : b) saveItemWithKey:@(i).stringValue value:value filename:i % 3 ? nil : @(i).stringValue extendedData:nil]);
    [a setValue:@YES forKey:@"_damaged"];
    [a _repairDamage];
    for (int i = 0; i < 50; i++) XCTAssertEqualObjects([b getItemValueForKey:@(i).stringValue], value);
    XCTAssertTrue([b saveItemWithKey:@"b" value:value]);
    XCTAssertTrue([b flushManifest]);
    XCTAssertTrue([a saveItemWithKey:@"a" value:value]);
    XCTAssertTrue([a flushManifest]);
    XCTAssertEqual([a getItemsCount], 52);
    XCTAssertEqual([b getItemsCount], 52);
    XCTAssertEqual([self intForSQL:@"select count(*) from pragma_integrity_check where integrity_check = 'ok';" at:[self pathNamed:@"m"]], 1);
}

- (void)testBothProcessesFollowAReplacedDirectory {
    HJKVStorage *a = [self multiStorageNamed:@"m"], *b = [self multiStorageNamed:@"m"];
    NSData *value = [self dataOfLength:100 seed:1];
    XCTAssertTrue([a saveItemWithKey:@"old" value:value]);
    XCTAssertTrue([NSFileManager.defaultManager removeItemAtPath:[self pathNamed:@"m"] error:NULL]);
    XCTAssertTrue([a saveItemWithKey:@"a" value:value]);
    XCTAssertTrue([b saveItemWithKey:@"b" value:value]);
    XCTAssertTrue([a saveItemWithKey:@"a2" value:value]);
    for (HJKVStorage *kv in @[a, b]) {
        XCTAssertEqualObjects([kv getItemValueForKey:@"a"], value);
        XCTAssertEqualObjects([kv getItemValueForKey:@"b"], value);
        XCTAssertFalse([kv itemExistForKey:@"old"]);
        XCTAssertEqual([kv getItemsCount], 3);
    }
}

/// Without the lock nothing is changed, and nothing removed.
- (void)testAStorageWhoseLockCannotBeTakenIsNotUsed {
    NSString *path = [self pathNamed:@"m"], *shared = [path stringByAppendingPathComponent:@"shared"];
    NSData *value = [self dataOfLength:100 seed:1];
    @autoreleasepool {
        XCTAssertTrue([[self multiStorageNamed:@"m"] saveItemWithKey:@"k" value:value]);
    }
    XCTAssertTrue([NSFileManager.defaultManager removeItemAtPath:shared error:NULL]);
    XCTAssertTrue([NSFileManager.defaultManager createDirectoryAtPath:shared withIntermediateDirectories:NO attributes:nil error:NULL]);
    HJKVStorage *kv = [self multiStorageNamed:@"m"];
    XCTAssertFalse([kv saveItemWithKey:@"k2" value:value]);
    XCTAssertFalse([kv removeAllItems]);
    XCTAssertFalse([kv removeItemForKey:@"k"]);
    XCTAssertNil([kv getItemForKey:@"k"]);
    XCTAssertEqual([kv getItemsCount], 0);
    XCTAssertTrue([NSFileManager.defaultManager removeItemAtPath:shared error:NULL]);
    XCTAssertTrue([self waitUntil:^BOOL { return [kv saveItemWithKey:@"k2" value:value]; } timeout:5]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], value);
    XCTAssertEqual([kv getItemsCount], 2);
}

- (void)testManyChangesInBothProcesses {
    NSString *path = [self pathNamed:@"m"];
    __block atomic_int failed = 0, wrong = 0;
    @autoreleasepool {
        HJKVStorage *a = [self multiStorageNamed:@"m"], *b = [self multiStorageNamed:@"m"];
        [self onThreads:6 run:^(size_t thread) {
            HJKVStorage *kv = thread % 2 ? a : b;
            uint32_t random = (uint32_t)thread + 1;
            for (int i = 0; i < 400; i++) @autoreleasepool {
                random = random * 1664525u + 1013904223u;
                int n = (random >> 8) % 80;
                NSString *key = @(n).stringValue;
                NSData *value = [self dataOfLength:n % 4 ? 50 + n : 30000 + n seed:n];
                switch ((random >> 20) % 10) {
                    case 0: if (![kv removeItemForKey:key]) atomic_fetch_add(&failed, 1); break;
                    case 1: if (![kv removeItemsToFitCount:40]) atomic_fetch_add(&failed, 1); break;
                    case 2: [kv getItemsSize]; [kv flushManifest]; break;
                    case 3: case 4: case 5:
                        if (![kv saveItemWithKey:key value:value filename:n % 4 ? nil : key extendedData:nil]) atomic_fetch_add(&failed, 1);
                        break;
                    default: {
                        NSData *read = [kv getItemValueForKey:key];
                        if (read && ![read isEqual:value]) atomic_fetch_add(&wrong, 1);
                    }
                }
            }
        }];
        XCTAssertEqual([a getItemsCount], [self intForSQL:@"select count(*) from manifest;" at:path]);
        XCTAssertEqual([b getItemsSize], [self intForSQL:@"select ifnull(sum(size), 0) from manifest;" at:path]);
    }
    XCTAssertEqual(atomic_load(&failed), 0);
    XCTAssertEqual(atomic_load(&wrong), 0);
    XCTAssertEqual([self intForSQL:@"select count(*) from pragma_integrity_check where integrity_check = 'ok';" at:path], 1);
    XCTAssertEqual((int)[NSFileManager.defaultManager contentsOfDirectoryAtPath:[self dataDirOf:path] error:NULL].count,
                   [self intForSQL:@"select count(*) from manifest where inline_data is null;" at:path]);
}

- (void)testOneProcessLeavesNoSharedFile {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    XCTAssertFalse(kv.multiProcess);
    XCTAssertTrue([kv saveItemWithKey:@"k" value:[self dataOfLength:10 seed:1]]);
    XCTAssertFalse([NSFileManager.defaultManager fileExistsAtPath:[[self pathNamed:@"s"] stringByAppendingPathComponent:@"shared"]]);
}

/// A process killed after it replaced the database, before it told the others: a read finds the new one.
- (void)testAReadFindsTheDatabaseOfAKilledProcess {
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"s"] type:HJKVStorageTypeMixed multiProcess:YES];
    HJKVStorage *other = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"s"] type:HJKVStorageTypeMixed multiProcess:YES];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:[self dataOfLength:10 seed:1]]);
    XCTAssertNotNil([other getItemValueForKey:@"k"]);
    NSString *shared = [[self pathNamed:@"s"] stringByAppendingPathComponent:@"shared"];
    int fd = open(shared.fileSystemRepresentation, O_RDWR);
    uint64_t inode = 0;
    XCTAssertEqual(pread(fd, &inode, sizeof(inode), 24), (ssize_t)sizeof(inode));
    close(fd);
    XCTAssertTrue([other removeAllItems]);
    fd = open(shared.fileSystemRepresentation, O_RDWR);
    uint32_t holder = 1;
    XCTAssertEqual(pwrite(fd, &inode, sizeof(inode), 24), (ssize_t)sizeof(inode)); // as before the removal
    XCTAssertEqual(pwrite(fd, &holder, sizeof(holder), 40), (ssize_t)sizeof(holder));
    close(fd);
    XCTAssertNil([kv getItemValueForKey:@"k"]);
    XCTAssertEqual([kv getItemsCount], 0);
    XCTAssertTrue([kv saveItemWithKey:@"k2" value:[self dataOfLength:10 seed:2]]);
    XCTAssertNotNil([other getItemValueForKey:@"k2"]);
}

- (void)testReleasingOnTheMainThreadDoesNotWaitForTheOtherProcess {
    NSString *path = [self pathNamed:@"m"], *wal = [path stringByAppendingPathComponent:@"manifest.sqlite-wal"];
    NSData *value = [self dataOfLength:3000 seed:1];
    CFTimeInterval start = 0;
    @autoreleasepool {
        HJKVStorage *kv = [self multiStorageNamed:@"m"];
        for (int i = 0; i < 50; i++) XCTAssertTrue(([kv saveItemWithKey:@(i).stringValue value:value]));
        XCTAssertNotNil([kv getItemForKey:@"0"]); // an access time to write
        [self holdProcessLockOf:path forSeconds:1];
        start = CACurrentMediaTime();
    }
    XCTAssertLessThan(CACurrentMediaTime() - start, 0.5);
    XCTAssertGreaterThan([[NSFileManager defaultManager] attributesOfItemAtPath:wal error:NULL].fileSize, 0ULL, @"not while the other has the lock");
    XCTAssertTrue([self waitUntil:^BOOL { return [[NSFileManager defaultManager] attributesOfItemAtPath:wal error:NULL].fileSize == 0; } timeout:5], @"closed afterwards");
    // opened again while the last one waits to be closed
    for (int round = 0; round < 20; round++) @autoreleasepool {
        HJKVStorage *kv = [self multiStorageNamed:@"m"];
        XCTAssertEqual([kv getItemsCount], 50);
        XCTAssertEqualObjects([kv getItemValueForKey:@"49"], value);
        if (round % 5 == 4) { // the database is replaced
            XCTAssertTrue([kv removeAllItems]);
            for (int i = 0; i < 50; i++) XCTAssertTrue(([kv saveItemWithKey:@(i).stringValue value:value]));
        }
    }
}

/// Something that is no directory is at the path for a while: no lock is kept by the change that fails then.
- (void)testAFailedRecoveryGivesTheLockBack {
    NSString *path = [self pathNamed:@"m"];
    NSFileManager *manager = NSFileManager.defaultManager;
    HJKVStorage *kv = [self multiStorageNamed:@"m"];
    NSData *value = [self dataOfLength:10 seed:1];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:value]);
    XCTAssertTrue([manager removeItemAtPath:path error:NULL]);
    XCTAssertTrue([[NSData data] writeToFile:path atomically:NO]);
    XCTAssertFalse([kv saveItemWithKey:@"k" value:value]);
    XCTAssertTrue([manager removeItemAtPath:path error:NULL]);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL stored = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (int i = 0; i < 40 && !stored; i++) { // it opens again after a pause
            stored = [kv saveItemWithKey:@"k" value:value];
            if (!stored) [NSThread sleepForTimeInterval:0.1];
        }
        dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC)) != 0) {
        CFBridgingRetain(kv); // it could not be closed
        XCTFail(@"the lock was kept");
        return;
    }
    XCTAssertTrue(stored);
    XCTAssertEqualObjects([[self multiStorageNamed:@"m"] getItemValueForKey:@"k"], value);
}

/// A process that is killed after it made the directory again must be found out as well.
- (void)testTheLockOfANewDirectoryIsMarked {
    NSString *path = [self pathNamed:@"m"];
    HJReopeningStorage *kv = [[HJReopeningStorage alloc] initWithPath:path type:HJKVStorageTypeMixed multiProcess:YES];
    NSData *value = [self dataOfLength:10 seed:1];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:value]);
    __block uint32_t changing = 0;
    __block int opened = 0;
    kv.opened = ^{
        opened++;
        int fd = open([path stringByAppendingPathComponent:@"shared"].fileSystemRepresentation, O_RDONLY);
        pread(fd, &changing, sizeof(changing), 40);
        close(fd);
    };
    XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:path error:NULL]);
    XCTAssertTrue([kv saveItemWithKey:@"k" value:value]);
    XCTAssertEqual(opened, 1);
    XCTAssertEqual(changing, (uint32_t)getpid());
    kv.opened = nil;
    int fd = open([path stringByAppendingPathComponent:@"shared"].fileSystemRepresentation, O_RDONLY);
    pread(fd, &changing, sizeof(changing), 40);
    close(fd);
    XCTAssertEqual(changing, 0u, @"until it is given back");
}

- (void)testReadsGoOnWhileAChangeWaitsForTheOtherProcess {
    HJKVStorage *kv = [self multiStorageNamed:@"m"];
    NSData *value = [self dataOfLength:100 seed:1];
    for (int i = 0; i < 300; i++) XCTAssertTrue(([kv saveItemWithKey:@(i).stringValue value:value]));
    dispatch_group_t group = dispatch_group_create();
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    [self holdProcessLockOf:[self pathNamed:@"m"] forSeconds:1.5];
    __block atomic_int done = 0;
    dispatch_group_async(group, queue, ^{ XCTAssertTrue([kv flushManifest]); atomic_fetch_add(&done, 1); });
    dispatch_group_async(group, queue, ^{ XCTAssertTrue([kv saveItemWithKey:@"new" value:value]); atomic_fetch_add(&done, 1); });
    dispatch_group_async(group, queue, ^{ XCTAssertTrue([kv removeItemForKey:@"0"]); atomic_fetch_add(&done, 1); });
    [NSThread sleepForTimeInterval:0.1];
    CFTimeInterval start = CACurrentMediaTime();
    for (int i = 0; i < 300; i++) XCTAssertNotNil(([kv getItemForKey:@(i).stringValue])); // more than the access times that are kept before they are written
    XCTAssertLessThan(CACurrentMediaTime() - start, 0.7);
    XCTAssertEqual(atomic_load(&done), 0, @"they wait");
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    XCTAssertEqualObjects([kv getItemValueForKey:@"new"], value);
    XCTAssertNil([kv getItemValueForKey:@"0"]);
    XCTAssertEqual([kv getItemsCount], 300);
}

/// A change that waits for the other process without `_lock` is a use as well.
- (void)testAnActivityLastsWhileAChangeWaitsForTheOtherProcess {
    NSString *path = [[self pathNamed:@"Containers/Shared/AppGroup"] stringByAppendingPathComponent:@"m"];
    HJActivityStorage *kv = [[HJActivityStorage alloc] initWithPath:path type:HJKVStorageTypeMixed multiProcess:YES];
    NSData *value = [self dataOfLength:100 seed:1];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:value]);
    [self holdProcessLockOf:path forSeconds:1.2];
    [self postAppNotification:UIApplicationDidEnterBackgroundNotification];
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ XCTAssertTrue([kv saveItemWithKey:@"k" value:value]); });
    [NSThread sleepForTimeInterval:0.8];
    XCTAssertEqual(kv.running, 1);
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    XCTAssertTrue([self waitUntil:^BOOL { return kv.running == 0; } timeout:5]);
    [self postAppNotification:UIApplicationWillEnterForegroundNotification];
}

- (void)testAClearInBatchesKeepsWhatAnotherProcessStoresMeanwhile {
    for (int what = 0; what < 3; what++) {
        NSString *name = [NSString stringWithFormat:@"m%d", what];
        HJKVStorage *a = [self multiStorageNamed:name], *b = [self multiStorageNamed:name];
        for (int i = 0; i < 200; i++) XCTAssertTrue(([a saveItemWithKey:@(i).stringValue value:[self dataOfLength:50 seed:i]]));
        if (what == 0) [NSThread sleepForTimeInterval:1.1]; // the times are in seconds: these were stored well before
        NSData *extended = [self dataOfLength:9 seed:7], *value = [self dataOfLength:60 seed:8];
        NSMutableSet<NSString *> *stored = [NSMutableSet new];
        __block BOOL failed = YES;
        [a removeAllItemsWithProgressBlock:^(int removed, int total) {
            if (removed != 32) return;
            for (int i = 0; i < 200 && stored.count < 20; i++) {
                NSString *key = @(i).stringValue;
                if (![b itemExistForKey:key]) continue;
                BOOL ok = what == 0 ? [b updateItemExtendedData:extended forKey:key]
                        : what == 1 ? [b saveItemWithKey:key value:value]
                                    : [b removeItemForKey:key] && [b saveItemWithKey:key value:value]; // a new row
                XCTAssertTrue(ok);
                [stored addObject:key];
            }
        } endBlock:^(BOOL error) { failed = error; }];
        XCTAssertFalse(failed);
        XCTAssertEqual(stored.count, 20u);
        XCTAssertEqual([a getItemsCount], 20, @"those, and nothing that was only stored in the same second (%d)", what);
        for (NSString *key in stored) {
            if (what == 0) XCTAssertEqualObjects([a getItemExtendedDataForKey:key], extended);
            else XCTAssertEqualObjects([a getItemValueForKey:key], value);
        }
    }
}

/// A directory used by one process before, whose table does not have the numbers of the changes.
- (void)testADirectoryOfOneProcessIsUsedByTwo {
    NSString *path = [self pathNamed:@"m"];
    NSData *value = [self dataOfLength:50 seed:1];
    for (int round = 0; round < 2; round++) @autoreleasepool {
        HJKVStorage *one = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
        for (int i = 0; i < 100; i++) XCTAssertTrue(([one saveItemWithKey:@(i).stringValue value:value]));
        one = nil;
        if (round == 0) [NSThread sleepForTimeInterval:1.1];
        HJKVStorage *a = [self multiStorageNamed:@"m"], *b = [self multiStorageNamed:@"m"];
        __block int updated = 0;
        [a removeAllItemsWithProgressBlock:^(int removed, int total) {
            if (removed != 32) return;
            for (int i = 0; i < 100; i++) if ([b updateItemExtendedData:value forKey:@(i).stringValue]) updated++;
        } endBlock:nil];
        XCTAssertEqual(updated, 68);
        XCTAssertEqual([b getItemsCount], 68);
    }
}

@end
