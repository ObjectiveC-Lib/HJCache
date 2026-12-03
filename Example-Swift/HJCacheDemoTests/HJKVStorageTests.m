//
//  HJKVStorageTests.m
//  HJCacheTests
//
//  Covers the plist-manifest storage layer: file layout, overwrite/removal bookkeeping,
//  recovery from a broken manifest, and the deferred manifest writes.
//

#import "HJCacheTestCase.h"
#import <stdatomic.h>

@interface HJKVStorageTests : HJCacheTestCase
@end

@implementation HJKVStorageTests

#pragma mark - Helpers

- (NSString *)dataDirOf:(NSString *)path {
    return [path stringByAppendingPathComponent:@"data"];
}

- (NSString *)manifestOf:(NSString *)path {
    return [path stringByAppendingPathComponent:@"manifest.plist"];
}

/// Number of entries stored in manifest.plist on disk (not in memory).
- (NSUInteger)manifestEntryCountAt:(NSString *)path {
    NSData *data = [NSData dataWithContentsOfFile:[self manifestOf:path]];
    if (!data) return 0;
    NSDictionary *dict = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil];
    return [dict isKindOfClass:[NSDictionary class]] ? dict.count : 0;
}

- (HJKVStorage *)storageNamed:(NSString *)name type:(HJKVStorageType)type {
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:name] type:type];
    XCTAssertNotNil(kv);
    return kv;
}

#pragma mark - Save / get

- (void)testFileTypeNeedsFilename {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeFile];
    NSData *value = [self dataOfLength:64 seed:1];
    
    XCTAssertFalse([kv saveItemWithKey:@"k" value:value]);
    XCTAssertTrue([kv saveItemWithKey:@"k" value:value filename:@"k.bin" extendedData:nil]);
    
    HJKVStorageItem *item = [kv getItemForKey:@"k"];
    XCTAssertEqualObjects(item.value, value);
    XCTAssertEqualObjects(item.filename, @"k.bin");
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:[[self dataDirOf:[self pathNamed:@"s"]] stringByAppendingPathComponent:@"k.bin"]]);
}

- (void)testInlineSaveAndGet {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeInline];
    NSData *value = [self dataOfLength:100 seed:2];
    
    XCTAssertTrue([kv saveItemWithKey:@"k" value:value]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], value);
    XCTAssertEqualObjects([kv getItemForKey:@"k"].value, value);
    XCTAssertTrue([kv itemExistForKey:@"k"]);
    XCTAssertFalse([kv itemExistForKey:@"missing"]);
}

- (void)testSaveItemObject {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    HJKVStorageItem *item = [HJKVStorageItem new];
    item.key = @"k";
    item.value = [self dataOfLength:10 seed:3];
    
    XCTAssertTrue([kv saveItem:item]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], item.value);
}

- (void)testEmptyKeyOrValueIsRejected {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    XCTAssertFalse([kv saveItemWithKey:@"" value:[self dataOfLength:4 seed:0]]);
    XCTAssertFalse([kv saveItemWithKey:@"k" value:[NSData data]]);
    XCTAssertEqual([kv getItemsCount], 0);
}

- (void)testExtendedDataRoundTrip {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSData *ext = [@"meta" dataUsingEncoding:NSUTF8StringEncoding];
    
    [kv saveItemWithKey:@"k" value:[self dataOfLength:10 seed:4] filename:nil extendedData:ext];
    
    XCTAssertEqualObjects([kv getItemForKey:@"k"].extendedData, ext);
}

- (void)testGetMultipleItems {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeInline];
    [kv saveItemWithKey:@"a" value:[self dataOfLength:5 seed:1]];
    [kv saveItemWithKey:@"b" value:[self dataOfLength:5 seed:2]];
    [kv saveItemWithKey:@"c" value:[self dataOfLength:5 seed:3]];
    
    NSArray *items = [kv getItemsForKeys:@[@"a", @"c", @"missing"]];
    XCTAssertEqual(items.count, (NSUInteger)2);
    
    NSDictionary *values = [kv getItemValueForKeys:@[@"a", @"b", @"missing"]];
    XCTAssertEqual(values.count, (NSUInteger)2);
    XCTAssertEqualObjects(values[@"b"], [self dataOfLength:5 seed:2]);
}

- (void)testCountAndSize {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeInline];
    [kv saveItemWithKey:@"a" value:[self dataOfLength:100 seed:1]];
    [kv saveItemWithKey:@"b" value:[self dataOfLength:250 seed:2]];
    
    XCTAssertEqual([kv getItemsCount], 2);
    XCTAssertEqual([kv getItemsSize], 350);
}

#pragma mark - File naming

- (void)testGeneratedFileNamesAreSHA256Hex {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeInline];
    [kv saveItemWithKey:@"plain" value:[self dataOfLength:8 seed:1]];
    [kv saveItemWithKey:@"photo.jpg" value:[self dataOfLength:8 seed:2]];
    
    NSArray *files = [self filesAtPath:[self dataDirOf:path]];
    XCTAssertEqual(files.count, (NSUInteger)2);
    
    NSPredicate *plain = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", @"^[0-9a-f]{64}$"];
    NSPredicate *withExt = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", @"^[0-9a-f]{64}\\.jpg$"];
    NSUInteger plainCount = 0, extCount = 0;
    for (NSString *name in files) {
        if ([plain evaluateWithObject:name]) plainCount++;
        if ([withExt evaluateWithObject:name]) extCount++;
    }
    XCTAssertEqual(plainCount, (NSUInteger)1);
    XCTAssertEqual(extCount, (NSUInteger)1);
}

- (void)testKeysWithPathCharactersAndLongKeysWork {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeInline];
    NSString *url = @"https://example.com/a/b/c.png?token=1&x=2";
    NSString *longKey = [@"" stringByPaddingToLength:600 withString:@"long/key:" startingAtIndex:0];
    
    XCTAssertTrue([kv saveItemWithKey:url value:[self dataOfLength:8 seed:1]]);
    XCTAssertTrue([kv saveItemWithKey:longKey value:[self dataOfLength:8 seed:2]]);
    
    XCTAssertEqualObjects([kv getItemValueForKey:url], [self dataOfLength:8 seed:1]);
    XCTAssertEqualObjects([kv getItemValueForKey:longKey], [self dataOfLength:8 seed:2]);
}

#pragma mark - Removal leaves no files behind

- (void)testRemovingInlineItemDeletesItsDataFile {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeInline];
    [kv saveItemWithKey:@"k" value:[self dataOfLength:32 seed:1]];
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)1);
    
    XCTAssertTrue([kv removeItemForKey:@"k"]);
    
    XCTAssertFalse([kv itemExistForKey:@"k"]);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)0);
}

- (void)testRemovingSeveralItemsDeletesTheirFiles {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    [kv saveItemWithKey:@"a" value:[self dataOfLength:8 seed:1]];
    [kv saveItemWithKey:@"b" value:[self dataOfLength:8 seed:2] filename:@"b.bin" extendedData:nil];
    [kv saveItemWithKey:@"c" value:[self dataOfLength:8 seed:3]];
    
    XCTAssertTrue(([kv removeItemForKeys:@[@"a", @"b"]]));
    
    XCTAssertEqual([kv getItemsCount], 1);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)1);
}

- (void)testRemoveAllItems {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    for (int i = 0; i < 5; i++) {
        [kv saveItemWithKey:[NSString stringWithFormat:@"k%d", i] value:[self dataOfLength:8 seed:i]];
    }
    
    XCTAssertTrue([kv removeAllItems]);
    
    XCTAssertEqual([kv getItemsCount], 0);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)0);
    XCTAssertTrue([kv saveItemWithKey:@"again" value:[self dataOfLength:8 seed:9]]); // still usable
}

- (void)testRemoveAllItemsWithProgress {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeInline];
    for (int i = 0; i < 70; i++) {
        [kv saveItemWithKey:[NSString stringWithFormat:@"k%d", i] value:[self dataOfLength:8 seed:i]];
    }
    
    __block int lastRemoved = 0, lastTotal = 0;
    __block BOOL ended = NO, endError = YES;
    [kv removeAllItemsWithProgressBlock:^(int removeCount, int totalCount) {
        lastRemoved = removeCount;
        lastTotal = totalCount;
    } endBlock:^(BOOL error) {
        ended = YES;
        endError = error;
    }];
    
    XCTAssertTrue(ended);
    XCTAssertFalse(endError);
    XCTAssertEqual(lastTotal, 70);
    XCTAssertEqual(lastRemoved, 70);
    XCTAssertEqual([kv getItemsCount], 0);
}

#pragma mark - Overwrite bookkeeping

- (void)testOverwritingSmallWithLargeLeavesNoOrphan {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    NSData *small = [self dataOfLength:10 seed:1];
    NSData *large = [self dataOfLength:5000 seed:2];
    
    [kv saveItemWithKey:@"k" value:small];                                          // stored under a generated name
    [kv saveItemWithKey:@"k" value:large filename:@"big.bin" extendedData:nil];     // moves to big.bin
    
    XCTAssertEqualObjects([self filesAtPath:[self dataDirOf:path]], @[@"big.bin"]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], large);
    
    [kv saveItemWithKey:@"k" value:small];                                          // and back
    
    NSArray *files = [self filesAtPath:[self dataDirOf:path]];
    XCTAssertEqual(files.count, (NSUInteger)1);
    XCTAssertFalse([files containsObject:@"big.bin"]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], small);
}

- (void)testOverwritingWithoutExtendedDataDropsTheOldOne {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    NSData *ext = [@"old" dataUsingEncoding:NSUTF8StringEncoding];
    
    [kv saveItemWithKey:@"k" value:[self dataOfLength:10 seed:1] filename:nil extendedData:ext];
    XCTAssertEqualObjects([kv getItemForKey:@"k"].extendedData, ext);
    
    [kv saveItemWithKey:@"k" value:[self dataOfLength:10 seed:2] filename:nil extendedData:nil];
    
    XCTAssertNil([kv getItemForKey:@"k"].extendedData);
    for (NSString *name in [self filesAtPath:[self dataDirOf:path]]) {
        XCTAssertFalse([name hasSuffix:@".ext"], @"stale extended data file left behind: %@", name);
    }
}

#pragma mark - Missing data files

- (void)testMissingInlineFileEvictsTheEntry {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeInline];
    [kv saveItemWithKey:@"k" value:[self dataOfLength:16 seed:1]];
    
    NSString *dataDir = [self dataDirOf:path];
    for (NSString *name in [self filesAtPath:dataDir]) {
        [[NSFileManager defaultManager] removeItemAtPath:[dataDir stringByAppendingPathComponent:name] error:nil];
    }
    
    XCTAssertNil([kv getItemForKey:@"k"]);
    XCTAssertFalse([kv itemExistForKey:@"k"]);
    XCTAssertEqual([kv getItemsCount], 0);
}

- (void)testMissingNamedFileEvictsTheEntry {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeFile];
    [kv saveItemWithKey:@"k" value:[self dataOfLength:16 seed:1] filename:@"k.bin" extendedData:nil];
    [[NSFileManager defaultManager] removeItemAtPath:[[self dataDirOf:path] stringByAppendingPathComponent:@"k.bin"] error:nil];
    
    XCTAssertNil([kv getItemValueForKey:@"k"]);
    XCTAssertFalse([kv itemExistForKey:@"k"]);
}

#pragma mark - Trimming (access times have 1 second resolution, hence the sleeps)

- (void)testRemoveItemsToFitCountDropsTheOldest {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeInline];
    [kv saveItemWithKey:@"k1" value:[self dataOfLength:8 seed:1]];
    [kv saveItemWithKey:@"k2" value:[self dataOfLength:8 seed:2]];
    [NSThread sleepForTimeInterval:1.1];
    [kv saveItemWithKey:@"k3" value:[self dataOfLength:8 seed:3]];
    [kv saveItemWithKey:@"k4" value:[self dataOfLength:8 seed:4]];
    [kv saveItemWithKey:@"k5" value:[self dataOfLength:8 seed:5]];
    
    XCTAssertTrue([kv removeItemsToFitCount:3]);
    
    XCTAssertEqual([kv getItemsCount], 3);
    XCTAssertFalse([kv itemExistForKey:@"k1"]);
    XCTAssertFalse([kv itemExistForKey:@"k2"]);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)3);
}

- (void)testRemoveItemsToFitSizeDropsTheOldest {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeInline];
    [kv saveItemWithKey:@"k1" value:[self dataOfLength:100 seed:1]];
    [kv saveItemWithKey:@"k2" value:[self dataOfLength:100 seed:2]];
    [NSThread sleepForTimeInterval:1.1];
    [kv saveItemWithKey:@"k3" value:[self dataOfLength:100 seed:3]];
    [kv saveItemWithKey:@"k4" value:[self dataOfLength:100 seed:4]];
    [kv saveItemWithKey:@"k5" value:[self dataOfLength:100 seed:5]];
    
    XCTAssertTrue([kv removeItemsToFitSize:300]);
    
    XCTAssertEqual([kv getItemsSize], 300);
    XCTAssertFalse([kv itemExistForKey:@"k1"]);
    XCTAssertFalse([kv itemExistForKey:@"k2"]);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)3);
}

- (void)testRemoveItemsToFitZeroRemovesAll {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeInline];
    [kv saveItemWithKey:@"a" value:[self dataOfLength:8 seed:1]];
    
    [kv removeItemsToFitCount:0];
    
    XCTAssertEqual([kv getItemsCount], 0);
}

- (void)testRemoveItemsLargerThanSize {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    [kv saveItemWithKey:@"small" value:[self dataOfLength:10 seed:1]];
    [kv saveItemWithKey:@"medium" value:[self dataOfLength:100 seed:2]];
    [kv saveItemWithKey:@"big" value:[self dataOfLength:1000 seed:3] filename:@"big.bin" extendedData:nil];
    
    XCTAssertTrue([kv removeItemsLargerThanSize:50]);
    
    XCTAssertTrue([kv itemExistForKey:@"small"]);
    XCTAssertFalse([kv itemExistForKey:@"medium"]);
    XCTAssertFalse([kv itemExistForKey:@"big"]);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)1);
}

- (void)testRemoveItemsEarlierThanTime {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeInline];
    [kv saveItemWithKey:@"old" value:[self dataOfLength:8 seed:1]];
    [NSThread sleepForTimeInterval:1.1];
    [kv saveItemWithKey:@"new" value:[self dataOfLength:8 seed:2]];
    int cutoff = [kv getItemInfoForKey:@"new"].accessTime;
    
    XCTAssertTrue([kv removeitemsEarlierThanTime:cutoff]);
    
    XCTAssertFalse([kv itemExistForKey:@"old"]);
    XCTAssertTrue([kv itemExistForKey:@"new"]);
}

#pragma mark - Deferred manifest writes

- (void)testManifestIsOnlyWrittenOnFlush {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeInline];
    
    [kv saveItemWithKey:@"a" value:[self dataOfLength:8 seed:1]];
    [kv saveItemWithKey:@"b" value:[self dataOfLength:8 seed:2]];
    XCTAssertEqual([self manifestEntryCountAt:path], (NSUInteger)0, @"saving must not rewrite the manifest");
    
    XCTAssertTrue([kv flushManifest]);
    XCTAssertEqual([self manifestEntryCountAt:path], (NSUInteger)2);
}

- (void)testReadsDoNotRewriteTheManifest {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeInline];
    [kv saveItemWithKey:@"a" value:[self dataOfLength:8 seed:1]];
    [kv flushManifest];
    
    NSDate *before = [[[NSFileManager defaultManager] attributesOfItemAtPath:[self manifestOf:path] error:nil] fileModificationDate];
    [NSThread sleepForTimeInterval:0.05];
    for (int i = 0; i < 30; i++) {
        XCTAssertNotNil([kv getItemForKey:@"a"]);
    }
    NSDate *after = [[[NSFileManager defaultManager] attributesOfItemAtPath:[self manifestOf:path] error:nil] fileModificationDate];
    
    XCTAssertEqualObjects(before, after);
}

- (void)testDirtyBlockFiresOncePerDirtyPeriod {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeInline];
    __block int fired = 0;
    kv.manifestDirtyBlock = ^{ fired++; };
    
    [kv saveItemWithKey:@"a" value:[self dataOfLength:8 seed:1]];
    [kv saveItemWithKey:@"b" value:[self dataOfLength:8 seed:2]];
    [kv getItemForKey:@"a"];
    XCTAssertEqual(fired, 1);
    
    XCTAssertTrue([kv flushManifest]);
    [kv saveItemWithKey:@"c" value:[self dataOfLength:8 seed:3]];
    XCTAssertEqual(fired, 2);
}

- (void)testFlushWithoutChangesIsANoOp {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeInline];
    __block int fired = 0;
    kv.manifestDirtyBlock = ^{ fired++; };
    
    XCTAssertTrue([kv flushManifest]);
    XCTAssertEqual(fired, 0);
}

#pragma mark - Persistence and recovery

- (void)testPendingChangesAreWrittenWhenTheStorageIsReleased {
    NSString *path = [self pathNamed:@"s"];
    NSData *value = [self dataOfLength:64 seed:7];
    @autoreleasepool {
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
        [kv saveItemWithKey:@"persisted" value:value];
        // no explicit flush
    }
    
    HJKVStorage *reopened = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    XCTAssertEqualObjects([reopened getItemValueForKey:@"persisted"], value);
}

- (void)testDataSurvivesReopenAfterFlush {
    NSString *path = [self pathNamed:@"s"];
    NSData *big = [self dataOfLength:3000 seed:1];
    @autoreleasepool {
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
        [kv saveItemWithKey:@"inline" value:[self dataOfLength:10 seed:2]];
        [kv saveItemWithKey:@"file" value:big filename:@"f.bin" extendedData:[@"x" dataUsingEncoding:NSUTF8StringEncoding]];
        [kv flushManifest];
    }
    
    HJKVStorage *reopened = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    XCTAssertEqual([reopened getItemsCount], 2);
    HJKVStorageItem *item = [reopened getItemForKey:@"file"];
    XCTAssertEqualObjects(item.value, big);
    XCTAssertEqualObjects(item.extendedData, [@"x" dataUsingEncoding:NSUTF8StringEncoding]);
}

- (void)testCorruptedManifestResetsTheStorage {
    NSString *path = [self pathNamed:@"s"];
    @autoreleasepool {
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeInline];
        [kv saveItemWithKey:@"a" value:[self dataOfLength:32 seed:1]];
        [kv saveItemWithKey:@"b" value:[self dataOfLength:32 seed:2]];
        [kv flushManifest];
    }
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)2);
    
    [@"definitely not a plist" writeToFile:[self manifestOf:path] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    
    HJKVStorage *reopened = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeInline];
    XCTAssertNotNil(reopened);
    XCTAssertEqual([reopened getItemsCount], 0);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)0, @"orphaned files must be cleaned up");
    XCTAssertTrue([reopened saveItemWithKey:@"c" value:[self dataOfLength:8 seed:3]]);
}

- (void)testMissingManifestWithLeftoverFilesResetsTheStorage {
    NSString *path = [self pathNamed:@"s"];
    @autoreleasepool {
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeInline];
        [kv saveItemWithKey:@"a" value:[self dataOfLength:32 seed:1]];
        [kv flushManifest];
    }
    [[NSFileManager defaultManager] removeItemAtPath:[self manifestOf:path] error:nil];
    
    HJKVStorage *reopened = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeInline];
    
    XCTAssertEqual([reopened getItemsCount], 0);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)0);
}

- (void)testOlderStorageVersionIsWipedOnce {
    NSString *path = [self pathNamed:@"s"];
    @autoreleasepool {
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeInline];
        [kv saveItemWithKey:@"a" value:[self dataOfLength:32 seed:1]];
        [kv flushManifest];
    }
    NSString *versionFile = [path stringByAppendingPathComponent:@"version"];
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:versionFile]);
    [@"0" writeToFile:versionFile atomically:YES encoding:NSUTF8StringEncoding error:nil];
    
    HJKVStorage *upgraded = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeInline];
    XCTAssertEqual([upgraded getItemsCount], 0);
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)0);
    
    // from now on the data is kept
    [upgraded saveItemWithKey:@"b" value:[self dataOfLength:8 seed:2]];
    [upgraded flushManifest];
    upgraded = nil;
    HJKVStorage *again = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeInline];
    XCTAssertEqual([again getItemsCount], 1);
}

#pragma mark - Performance changes (has_ext, running total, file registration, mapped reads, concurrency)

- (NSDictionary *)manifestOnDiskAt:(NSString *)path {
    NSData *data = [NSData dataWithContentsOfFile:[self manifestOf:path]];
    return data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:nil] : nil;
}

- (void)testHasExtFlagIsStoredInTheManifest {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    [kv saveItemWithKey:@"with" value:[self dataOfLength:10 seed:1] filename:nil extendedData:[@"e" dataUsingEncoding:NSUTF8StringEncoding]];
    [kv saveItemWithKey:@"without" value:[self dataOfLength:10 seed:2]];
    XCTAssertTrue([kv flushManifest]);
    
    NSDictionary *manifest = [self manifestOnDiskAt:path];
    XCTAssertEqualObjects(manifest[@"with"][@"has_ext"], @YES);
    XCTAssertEqualObjects(manifest[@"without"][@"has_ext"], @NO);
}

- (void)testExtFileIsNotReadWhenTheFlagSaysThereIsNone {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    [kv saveItemWithKey:@"k" value:[self dataOfLength:10 seed:1]];
    
    // a stray .ext file next to an entry flagged has_ext = NO must be ignored (it is never even opened)
    NSString *dataDir = [self dataDirOf:path];
    NSString *dataName = [self filesAtPath:dataDir].firstObject;
    [[@"stray" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:[dataDir stringByAppendingPathComponent:[dataName stringByAppendingString:@".ext"]] atomically:YES];
    
    XCTAssertNil([kv getItemForKey:@"k"].extendedData);
    XCTAssertNil([kv getItemInfoForKey:@"k"].extendedData);
}

- (void)testManifestWithoutHasExtFlagStillFindsTheExtFile {
    NSString *path = [self pathNamed:@"s"];
    NSData *ext = [@"legacy" dataUsingEncoding:NSUTF8StringEncoding];
    @autoreleasepool {
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
        [kv saveItemWithKey:@"a" value:[self dataOfLength:10 seed:1] filename:nil extendedData:ext];
        [kv saveItemWithKey:@"b" value:[self dataOfLength:10 seed:2]];
        [kv flushManifest];
    }
    // rewrite the manifest the way older versions wrote it: no has_ext
    NSMutableDictionary *manifest = [[self manifestOnDiskAt:path] mutableCopy];
    for (NSString *key in manifest.allKeys) {
        NSMutableDictionary *info = [manifest[key] mutableCopy];
        [info removeObjectForKey:@"has_ext"];
        manifest[key] = info;
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:manifest format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    [data writeToFile:[self manifestOf:path] atomically:YES];
    
    HJKVStorage *reopened = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    XCTAssertEqualObjects([reopened getItemForKey:@"a"].extendedData, ext);
    XCTAssertNil([reopened getItemForKey:@"b"].extendedData);
    
    // the answer is remembered
    [reopened flushManifest];
    NSDictionary *upgraded = [self manifestOnDiskAt:path];
    XCTAssertEqualObjects(upgraded[@"a"][@"has_ext"], @YES);
    XCTAssertEqualObjects(upgraded[@"b"][@"has_ext"], @NO);
    
    // removal still deletes the legacy .ext file
    [reopened removeItemForKey:@"a"];
    for (NSString *name in [self filesAtPath:[self dataDirOf:path]]) {
        XCTAssertFalse([name hasSuffix:@".ext"], @"%@", name);
    }
}

- (void)testRunningTotalSizeFollowsEveryChange {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    [kv saveItemWithKey:@"a" value:[self dataOfLength:100 seed:1]];
    [kv saveItemWithKey:@"b" value:[self dataOfLength:200 seed:2] filename:@"b.bin" extendedData:nil];
    XCTAssertEqual([kv getItemsSize], 300);
    
    [kv saveItemWithKey:@"a" value:[self dataOfLength:50 seed:3]];          // overwrite
    XCTAssertEqual([kv getItemsSize], 250);
    
    [kv removeItemForKey:@"b"];
    XCTAssertEqual([kv getItemsSize], 50);
    
    [kv removeItemForKey:@"missing"];
    XCTAssertEqual([kv getItemsSize], 50);
    
    // a missing data file found on read is evicted, and its size with it
    [kv saveItemWithKey:@"c" value:[self dataOfLength:70 seed:4] filename:@"c.bin" extendedData:nil];
    [[NSFileManager defaultManager] removeItemAtPath:[[self dataDirOf:path] stringByAppendingPathComponent:@"c.bin"] error:nil];
    XCTAssertNil([kv getItemValueForKey:@"c"]);
    XCTAssertEqual([kv getItemsSize], 50);
    
    [kv flushManifest];
    kv = nil;
    HJKVStorage *reopened = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    XCTAssertEqual([reopened getItemsSize], 50, @"the total is rebuilt from the manifest on load");
    
    [reopened removeAllItems];
    XCTAssertEqual([reopened getItemsSize], 0);
}

- (void)testRegisteringAFileMovesItWithoutRewriting {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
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

- (void)testRegisteringAFileByCopyKeepsTheSource {
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSData *content = [self dataOfLength:3000 seed:6];
    NSString *source = [self pathNamed:@"source.bin"];
    [content writeToFile:source atomically:YES];
    
    XCTAssertTrue([kv saveItemWithKey:@"k" fileAtPath:source moveFile:NO filename:nil extendedData:nil]);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:source]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"k"], content);
    
    XCTAssertFalse([kv saveItemWithKey:@"k2" fileAtPath:[self pathNamed:@"missing"] moveFile:NO filename:nil extendedData:nil]);
    XCTAssertFalse([kv itemExistForKey:@"k2"]);
}

- (void)testNoTempFilesAreLeftInTheDataDirectory {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    for (int i = 0; i < 10; i++) {
        [kv saveItemWithKey:@"same" value:[self dataOfLength:100 + i seed:i] filename:nil extendedData:[self dataOfLength:4 seed:i]];
    }
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)2); // data + .ext
    XCTAssertEqual([self filesAtPath:[path stringByAppendingPathComponent:@"tmp"]].count, (NSUInteger)0);
    XCTAssertEqualObjects([kv getItemValueForKey:@"same"], [self dataOfLength:109 seed:9]);
}

- (void)testLargeValuesAreReadBack {
    // above 1 MB the file is memory mapped; the content must be identical and survive removal of the file
    HJKVStorage *kv = [self storageNamed:@"s" type:HJKVStorageTypeMixed];
    NSData *big = [self dataOfLength:3 * 1024 * 1024 + 7 seed:8];
    [kv saveItemWithKey:@"big" value:big filename:@"big.bin" extendedData:nil];
    
    NSData *read = [kv getItemValueForKey:@"big"];
    XCTAssertEqualObjects(read, big);
    [kv removeItemForKey:@"big"];
    XCTAssertEqual(read.length, big.length);
    XCTAssertEqual(((const uint8_t *)read.bytes)[read.length - 1], ((const uint8_t *)big.bytes)[big.length - 1]);
}

- (void)testConcurrentSameKeyWritesLeaveOneConsistentEntry {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    dispatch_apply(200, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
        NSData *value = [self dataOfLength:(i % 2 ? 64 : 4096) seed:(uint8_t)i];
        if (i % 3 == 0) {
            [kv saveItemWithKey:@"k" value:value filename:@"k.bin" extendedData:nil];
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
    NSUInteger expectedFiles = item.extendedData ? 2 : 1;
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, expectedFiles, @"no orphan files");
}

- (void)testReadsAreNotBlockedByASlowWrite {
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

#pragma mark - Removal goes through the trash, extended data alone

- (void)testRemovedFilesGoToTheTrashAndAreDeletedInTheBackground {
    NSString *path = [self pathNamed:@"s"];
    NSString *trash = [path stringByAppendingPathComponent:@"trash"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    XCTAssertTrue([self waitUntil:^BOOL{ return [self filesAtPath:trash].count == 0; } timeout:5]);
    for (int i = 0; i < 50; i++) {
        [kv saveItemWithKey:[NSString stringWithFormat:@"k%d", i] value:[self dataOfLength:2000 seed:i]
                   filename:[NSString stringWithFormat:@"k%d.bin", i] extendedData:[self dataOfLength:4 seed:i]];
    }
    
    XCTAssertTrue([kv removeItemsLargerThanSize:1000]);
    
    XCTAssertEqual([self filesAtPath:[self dataDirOf:path]].count, (NSUInteger)0, @"files leave the data directory at once");
    XCTAssertEqual([kv getItemsCount], 0);
    XCTAssertTrue([self waitUntil:^BOOL{ return [self filesAtPath:trash].count == 0; } timeout:5], @"and are unlinked in the background");
}

- (void)testEmptyingTheTrashNeverTouchesANewWriteToTheSamePath {
    NSString *path = [self pathNamed:@"s"];
    NSString *trash = [path stringByAppendingPathComponent:@"trash"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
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

- (void)testOverwrittenFilesAlsoGoThroughTheTrash {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    [kv saveItemWithKey:@"k" value:[self dataOfLength:10 seed:1] filename:nil extendedData:[self dataOfLength:4 seed:1]];
    [kv saveItemWithKey:@"k" value:[self dataOfLength:5000 seed:2] filename:@"big.bin" extendedData:nil];
    
    XCTAssertEqualObjects([self filesAtPath:[self dataDirOf:path]], @[@"big.bin"]);
    XCTAssertTrue([self waitUntil:^BOOL{ return [self filesAtPath:[path stringByAppendingPathComponent:@"trash"]].count == 0; } timeout:5]);
}

- (void)testExtendedDataIsReadWithoutTheValue {
    NSString *path = [self pathNamed:@"s"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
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

@end
