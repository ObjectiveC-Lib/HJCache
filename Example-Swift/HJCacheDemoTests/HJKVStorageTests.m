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
#import <sys/stat.h>

@interface HJKVStorage (Testing)
- (void)_scanDataFiles;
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

/// removeAllItems on a storage that is not opened yet still wipes it (and opens a new one).
- (void)testRemoveAllOnAnUnopenedStorage {
    NSString *path = [self closedStorageWithTwoItemsNamed:@"s"];
    NSString *version = [path stringByAppendingPathComponent:@"version"];
    chmod(version.fileSystemRepresentation, 0);
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    kv.errorLogsEnabled = NO;
    XCTAssertTrue([kv removeAllItems]);
    chmod(version.fileSystemRepresentation, 0644);
    XCTAssertEqual([kv getItemsCount], 0);
    XCTAssertTrue([kv saveItemWithKey:@"new" value:[self dataOfLength:10 seed:3]]);
    XCTAssertEqual([kv getItemsCount], 1);
}

/// A process killed between the rename of a new data file and the update of its row leaves the old row
/// (old size, old extended data) with the new file: the file id tells it, and the row is dropped (a miss).
- (void)testDataFileReplacedWithoutItsRowIsAMiss {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSData *ext = [self dataOfLength:8 seed:9];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:[self dataOfLength:30000 seed:1] filename:@"k.bin" extendedData:ext]);
    XCTAssertTrue([kv saveItemWithKey:@"same" value:[self dataOfLength:30000 seed:1] filename:@"same.bin" extendedData:ext]);
    // what the killed write left: another file (same size even) renamed over the row's one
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
        [kv saveItemWithKey:@"same" value:[self dataOfLength:(NSUInteger)(100 + i) seed:(uint8_t)i] filename:@"same.bin" extendedData:nil];
    }
    XCTAssertEqualObjects([self filesAtPath:[self dataDirOf:path]], @[@"same.bin"]);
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

@end
