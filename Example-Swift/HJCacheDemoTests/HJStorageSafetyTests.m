//
//  HJStorageSafetyTests.m
//  HJCacheTests
//
//  Files that are stored, or stand in the way, while something else goes on: nothing that is not known to be left over is
//  deleted, a file that is not stored goes back, and nobody waits for the lock without an end.
//

#import "HJCacheTestCase.h"
#import <stdatomic.h>
#import <sqlite3.h>
#import <sys/stat.h>
#import <sys/time.h>
#if __has_include(<HJCache/HJResourceCache.h>)
#import <HJCache/HJResourceCache.h>
#else
#import "HJResourceCache.h"
#endif

@interface HJKVStorage (SafetyTesting)
- (void)_removeStaleTempFilesInBackground;
- (void)_removeTempFilesOlderThan:(NSTimeInterval)age;
- (void)_fileEmptyTrashInBackground;
- (id)_keyChanges;
@end

@interface NSObject (SafetyTesting) // _HJKVKeyChanges
- (NSString *)notificationName;
@end

@interface HJKVStorage (HJTestOwner)
- (BOOL)_lockInProcessSoon;
- (int)_truncateWALLocked;
@end

/// Counts how often in a row it had the lock between processes, did not get its own, and gave that one back; and times
/// how long emptying the WAL holds the lock.
@interface HJGivingUpStorage : HJKVStorage
@property (atomic) int inARow, mostInARow, truncates;
@property (atomic) NSTimeInterval fastestTruncate;
@end

@implementation HJGivingUpStorage
- (BOOL)_lockInProcessSoon { // by the thread that has the lock between processes: one at a time
    BOOL locked = [super _lockInProcessSoon];
    self.inARow = locked ? 0 : self.inARow + 1;
    self.mostInARow = MAX(self.mostInARow, self.inARow);
    return locked;
}
- (int)_truncateWALLocked {
    CFTimeInterval start = CACurrentMediaTime();
    int result = [super _truncateWALLocked];
    CFTimeInterval took = CACurrentMediaTime() - start;
    self.fastestTruncate = self.truncates ? MIN(self.fastestTruncate, took) : took;
    self.truncates++;
    return result;
}
@end

@interface HJStorageSafetyTests : HJCacheTestCase
@end

@implementation HJStorageSafetyTests

#pragma mark - Helpers

- (HJKVStorage *)multiStorageNamed:(NSString *)name {
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:name] type:HJKVStorageTypeMixed multiProcess:YES];
    XCTAssertNotNil(kv);
    return kv;
}

/// A file last modified in 2023.
- (NSString *)oldFileNamed:(NSString *)name content:(NSData *)content {
    NSString *path = [self pathNamed:name];
    XCTAssertTrue([content writeToFile:path atomically:NO]);
    struct timeval times[2] = {{1700000000, 0}, {1700000000, 0}};
    XCTAssertEqual(utimes(path.fileSystemRepresentation, times), 0);
    return path;
}

- (NSString *)in:(NSString *)directory file:(NSString *)name {
    return [[self pathNamed:directory] stringByAppendingPathComponent:name];
}

- (void)write:(NSString *)text to:(NSString *)path {
    [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    XCTAssertTrue([text writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil]);
}

- (void)execSQL:(NSString *)sql in:(NSString *)directory {
    sqlite3 *db = NULL;
    XCTAssertEqual(sqlite3_open([self in:directory file:@"manifest.sqlite"].UTF8String, &db), SQLITE_OK);
    sqlite3_busy_timeout(db, 2000);
    XCTAssertEqual(sqlite3_exec(db, sql.UTF8String, NULL, NULL, NULL), SQLITE_OK, @"%s", sqlite3_errmsg(db));
    sqlite3_close(db);
}

- (void)waitForTrashQueueOf:(HJKVStorage *)kv {
    dispatch_sync([kv valueForKey:@"_trashQueue"], ^{});
}

#pragma mark - Temp files

/// A store of an old file waits for the lock, its file in tmp/, while the directory is opened again.
- (void)testAnOldFileBeingStoredIsNotTakenForALeftover {
    HJKVStorage *a = [self multiStorageNamed:@"s"], *b = [self multiStorageNamed:@"s"];
    [self waitForTrashQueueOf:b];
    NSString *tmp = [self in:@"s" file:@"tmp"];
    NSData *content = [self dataOfLength:4000 seed:3];
    for (int move = 0; move < 2; move++) {
        NSString *source = [self oldFileNamed:@"source" content:content];
        HJHeldProcessLock *lock = [self holdProcessLockOf:[self pathNamed:@"s"]];
        __block BOOL stored = NO;
        dispatch_group_t group = dispatch_group_create();
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            stored = [a saveItemWithKey:@"k" fileAtPath:source moveFile:move filename:@"f" extendedData:nil];
        });
        XCTAssertTrue([self waitUntil:^BOOL { return [self filesAtPath:tmp].count == 1; } timeout:kHJTestHangTimeout]);
        [b _removeStaleTempFilesInBackground]; // as each opening does
        [self waitForTrashQueueOf:b];
        XCTAssertEqual([self filesAtPath:tmp].count, 1u, @"move %d", move);
        XCTAssertTrue(lock.held);
        [lock giveBack];
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
        XCTAssertTrue(stored, @"move %d", move);
        XCTAssertEqualObjects([b getItemValueForKey:@"k"], content);
    }
}

- (void)testOnlyOwnLeftoversAreRemovedFromTmpAndTrash {
    HJKVStorage *kv = [self multiStorageNamed:@"s"];
    [self waitForTrashQueueOf:kv];
    for (NSString *directory in @[@"tmp", @"trash"]) {
        [self write:@"left" to:[self in:@"s" file:[directory stringByAppendingPathComponent:NSUUID.UUID.UUIDString]]];
        [self write:@"user" to:[self in:@"s" file:[directory stringByAppendingPathComponent:@"notes.txt"]]];
    }
    [kv _removeStaleTempFilesInBackground];
    [self waitForTrashQueueOf:kv];
    XCTAssertEqual([self filesAtPath:[self in:@"s" file:@"tmp"]].count, 2u, @"too new");
    [NSThread sleepForTimeInterval:1.1]; // the times are in seconds
    [kv _removeTempFilesOlderThan:0];
    [kv _fileEmptyTrashInBackground];
    [self waitForTrashQueueOf:kv];
    XCTAssertEqualObjects([self filesAtPath:[self in:@"s" file:@"tmp"]], @[@"notes.txt"]);
    XCTAssertEqualObjects([self filesAtPath:[self in:@"s" file:@"trash"]], @[@"notes.txt"]);
}

#pragma mark - Files that are not stored

/// The index refuses the row, or data/ the file: the file is back where it was, as it was.
- (void)testAFileThatIsNotStoredIsPutBack {
    NSData *content = [self dataOfLength:4000 seed:3];
    for (int what = 0; what < 2; what++) {
        NSString *name = [NSString stringWithFormat:@"s%d", what], *data = [self in:name file:@"data"];
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:name] type:HJKVStorageTypeMixed];
        kv.errorLogsEnabled = NO;
        XCTAssertTrue([kv saveItemWithKey:@"other" value:content filename:@"o" extendedData:nil]);
        if (what == 0) [self execSQL:@"create trigger refuse before insert on manifest begin select raise(abort, 'refused'); end;" in:name];
        else chmod(data.fileSystemRepresentation, 0555);
        NSString *source = [self oldFileNamed:@"source" content:content];
        struct stat before, after;
        XCTAssertEqual(stat(source.fileSystemRepresentation, &before), 0);
        XCTAssertFalse([kv saveItemWithKey:@"k" fileAtPath:source moveFile:YES filename:@"f" extendedData:nil]);
        if (what == 1) chmod(data.fileSystemRepresentation, 0755);
        XCTAssertEqualObjects([NSData dataWithContentsOfFile:source], content, @"%d", what);
        XCTAssertEqual(stat(source.fileSystemRepresentation, &after), 0);
        XCTAssertEqual(before.st_ino, after.st_ino);
        XCTAssertEqual(before.st_mtimespec.tv_sec, after.st_mtimespec.tv_sec);
        XCTAssertEqualObjects([self filesAtPath:data], @[@"o"]);
        XCTAssertEqual([self filesAtPath:[self in:name file:@"tmp"]].count, 0u);
        if (what == 0) [self execSQL:@"drop trigger refuse;" in:name];
        XCTAssertTrue([kv saveItemWithKey:@"k" fileAtPath:source moveFile:YES filename:@"f" extendedData:nil]);
        XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:source]);
        XCTAssertEqualObjects([kv getItemValueForKey:@"k"], content);
    }
}

- (void)testAFilePutBackReplacesNothing {
    HJKVStorage *kv = [self multiStorageNamed:@"s"];
    kv.errorLogsEnabled = NO;
    [self execSQL:@"create trigger refuse before insert on manifest begin select raise(abort, 'refused'); end;" in:@"s"];
    NSString *source = [self oldFileNamed:@"source" content:[self dataOfLength:4000 seed:3]];
    HJHeldProcessLock *lock = [self holdProcessLockOf:[self pathNamed:@"s"]];
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        XCTAssertFalse([kv saveItemWithKey:@"k" fileAtPath:source moveFile:YES filename:@"f" extendedData:nil]);
    });
    XCTAssertTrue([self waitUntil:^BOOL { return access(source.fileSystemRepresentation, F_OK) != 0; } timeout:kHJTestHangTimeout]);
    [self write:@"new" to:source];
    XCTAssertTrue(lock.held);
    [lock giveBack];
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:source encoding:NSUTF8StringEncoding error:nil], @"new");
    XCTAssertEqual([self filesAtPath:[self in:@"s" file:@"tmp"]].count, 0u);
}

/// write() takes at most INT_MAX bytes at a time.
- (void)testAValueLargerThan2GB {
    const off_t length = 2200000000;
    NSNumber *space = nil;
    [[NSURL fileURLWithPath:self.workDir] getResourceValue:&space forKey:NSURLVolumeAvailableCapacityKey error:nil];
    if (space.longLongValue < 3 * length) XCTSkip(@"needs more free space");
    NSString *source = [self pathNamed:@"big"]; // a hole
    int fd = open(source.fileSystemRepresentation, O_CREAT | O_RDWR, 0644);
    XCTAssertEqual(ftruncate(fd, length), 0);
    XCTAssertEqual(pwrite(fd, "end", 3, length - 3), 3);
    close(fd);
    NSData *big = [NSData dataWithContentsOfFile:source options:NSDataReadingMappedAlways error:nil];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"s"] type:HJKVStorageTypeFile];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:big filename:@"f" extendedData:nil]);
    NSData *read = [kv getItemValueForKey:@"k"];
    XCTAssertEqual(read.length, (NSUInteger)length);
    if (read.length == (NSUInteger)length) XCTAssertEqual(memcmp((const char *)read.bytes + length - 3, "end", 3), 0);
}

#pragma mark - Directories of something else

- (void)testADirectoryWithFilesOfSomethingElseIsLeftAlone {
    for (int multi = 0; multi < 2; multi++) {
        NSString *name = multi ? @"m" : @"s", *file = [self in:name file:@"data/user.txt"];
        [self write:@"user" to:file];
        [self write:@"1.2" to:[self in:name file:@"version"]]; // not one of ours
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:name] type:HJKVStorageTypeMixed multiProcess:multi];
        XCTAssertNotNil(kv);
        kv.errorLogsEnabled = NO;
        NSData *value = [self dataOfLength:100 seed:1];
        XCTAssertFalse([kv saveItemWithKey:@"k" value:value]);
        XCTAssertFalse([kv saveItemWithKey:@"k" value:value filename:@"f" extendedData:nil]);
        XCTAssertFalse([kv removeAllItems]);
        __block BOOL failed = NO;
        [kv removeAllItemsWithProgressBlock:nil endBlock:^(BOOL error) { failed = error; }];
        XCTAssertTrue(failed);
        [self waitForTrashQueueOf:kv];
        XCTAssertEqualObjects([NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:nil], @"user");
        XCTAssertEqualObjects([NSString stringWithContentsOfFile:[self in:name file:@"version"] encoding:NSUTF8StringEncoding error:nil], @"1.2");
        // once they are gone it is used
        XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:file error:nil]);
        [kv setValue:@(-10) forKey:@"_lastOpenErrorTime"];
        XCTAssertTrue([kv saveItemWithKey:@"k" value:value]);
        XCTAssertEqualObjects([kv getItemValueForKey:@"k"], value);
    }
}

/// What a storage leaves when the system (or the user) deleted part of it starts over, as before.
- (void)testAStorageThatLostItsIndexStartsOver {
    NSString *path = [self pathNamed:@"s"];
    NSData *value = [self dataOfLength:100 seed:1];
    @autoreleasepool {
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
        XCTAssertTrue([kv saveItemWithKey:@"k" value:value filename:@"f" extendedData:nil]);
        XCTAssertTrue([kv removeAllItems]); // a new data/
        XCTAssertTrue([kv saveItemWithKey:@"k" value:value filename:@"f" extendedData:nil]);
    }
    for (NSString *file in [self filesAtPath:path]) {
        if ([file hasPrefix:@"manifest"] || [file isEqualToString:@"version"]) XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:[path stringByAppendingPathComponent:file] error:nil]);
    }
    XCTAssertEqual([self filesAtPath:[self in:@"s" file:@"data"]].count, 1u);
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    XCTAssertEqual([self filesAtPath:[self in:@"s" file:@"data"]].count, 0u);
    XCTAssertTrue([kv saveItemWithKey:@"k" value:value]);
}

/// The directory is deleted from outside while the storage is open: data/ first, which a write makes again, then the rest.
- (void)testAStorageDeletedInPartsWhileOpenStartsOver {
    NSString *path = [self pathNamed:@"s"];
    NSData *value = [self dataOfLength:100 seed:1];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:[self in:@"s" file:@"data"] error:nil]);
    XCTAssertTrue([kv saveItemWithKey:@"a" value:value filename:@"a" extendedData:nil]);
    for (NSString *file in [self filesAtPath:path]) {
        if ([file hasPrefix:@"manifest"] || [file isEqualToString:@"version"]) XCTAssertTrue([[NSFileManager defaultManager] removeItemAtPath:[path stringByAppendingPathComponent:file] error:nil]);
    }
    kv = nil;
    kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    XCTAssertTrue([kv saveItemWithKey:@"b" value:value filename:@"b" extendedData:nil]);
    XCTAssertEqualObjects([kv getItemValueForKey:@"b"], value);
}

/// 2.x: a version file and a plist.
- (void)testAStorageOf2xIsStillReplaced {
    [self write:@"2" to:[self in:@"s" file:@"version"]];
    [self write:@"<plist/>" to:[self in:@"s" file:@"manifest.plist"]];
    [self write:@"old" to:[self in:@"s" file:@"data/f"]];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"s"] type:HJKVStorageTypeMixed];
    XCTAssertEqual([self filesAtPath:[self in:@"s" file:@"data"]].count, 0u);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:[self in:@"s" file:@"manifest.plist"]]);
    XCTAssertTrue([kv saveItemWithKey:@"k" value:[self dataOfLength:10 seed:1]]);
}

/// `shared` is the file the processes share: one of another size, with something in it, is not that.
- (void)testAFileNamedSharedOfSomethingElseIsNotOverwritten {
    NSString *shared = [self in:@"s" file:@"shared"];
    [self write:@"user" to:shared];
    HJKVStorage *kv = [self multiStorageNamed:@"s"];
    kv.errorLogsEnabled = NO;
    XCTAssertFalse([kv saveItemWithKey:@"k" value:[self dataOfLength:10 seed:1]]);
    XCTAssertEqualObjects([NSString stringWithContentsOfFile:shared encoding:NSUTF8StringEncoding error:nil], @"user");
    // its own, from a first write that the disk had no room for
    XCTAssertTrue([[NSMutableData dataWithLength:4096] writeToFile:shared atomically:NO]);
    HJKVStorage *other = [self multiStorageNamed:@"s"];
    XCTAssertTrue([other saveItemWithKey:@"k" value:[self dataOfLength:10 seed:1]]);
}

#pragma mark - Several processes

/// One gives /tmp/x, the other /private/tmp/x.
- (void)testChangesAreHeardWhateverThePathIsSpelledLike {
    NSString *name = [@"HJCacheTests-" stringByAppendingString:NSUUID.UUID.UUIDString];
    NSString *path = [@"/tmp" stringByAppendingPathComponent:name], *other = [@"/private/tmp" stringByAppendingPathComponent:name];
    for (int swapped = 0; swapped < 2; swapped++) @autoreleasepool {
        HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:swapped ? other : path storageType:HJKVStorageTypeMixed inlineThreshold:20480 multiProcess:YES];
        if (!cache) XCTSkip(@"/tmp cannot be written here"); // a device
        __block int calls = 0;
        HJCacheObservation *observation = [cache observeKeys:@[@"k"] changeHandler:^(NSArray<NSString *> *keys) { calls++; }];
        HJKVStorage *writer = [[HJKVStorage alloc] initWithPath:swapped ? path : other type:HJKVStorageTypeMixed multiProcess:YES];
        HJKVStorage *same = [[HJKVStorage alloc] initWithPath:swapped ? other : path type:HJKVStorageTypeMixed multiProcess:YES];
        XCTAssertEqualObjects([[same _keyChanges] notificationName], [[writer _keyChanges] notificationName]);
        // two locks of one file in a process would not exclude each other, and closing one would drop the other
        XCTAssertEqual([same valueForKey:@"_processLock"], [writer valueForKey:@"_processLock"]);
        for (int i = 0; i < 4; i++) {
            XCTAssertTrue([writer saveItemWithKey:@"k" value:[self dataOfLength:10 seed:i]]);
            XCTAssertTrue([self waitUntil:^BOOL { return calls == i + 1; } timeout:kHJTestHangTimeout], @"change %d, swapped %d", i, swapped);
        }
        [observation invalidate];
    }
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
}

/// Threads that read without a pause leave no gap in the lock; the other process keeps the lock between processes busy.
/// Tells by how often in a row a write had that lock and gave it back for nothing, not by how fast the machine is.
- (void)testWritesGoOnWhileThreadsReadWithoutAPause {
    HJGivingUpStorage *a = [[HJGivingUpStorage alloc] initWithPath:[self pathNamed:@"s"] type:HJKVStorageTypeMixed multiProcess:YES];
    HJKVStorage *b = [self multiStorageNamed:@"s"];
    NSData *value = [self dataOfLength:1000 seed:1];
    for (int i = 0; i < 100; i++) XCTAssertTrue(([a saveItemWithKey:@(i).stringValue value:value]));
    __block atomic_bool stop = false;
    __block atomic_int failed = 0;
    __block atomic_int written = 0;
    dispatch_group_t group = dispatch_group_create();
    for (int t = 0; t < 7; t++) dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (int i = t; !atomic_load(&stop); i++) @autoreleasepool {
            if (t == 0) {
                if (![b saveItemWithKey:@"other" value:value]) atomic_fetch_add(&failed, 1);
            } else if (t == 1) {
                if (![a saveItemWithKey:@"mine" value:value]) atomic_fetch_add(&failed, 1);
                atomic_fetch_add(&written, 1);
            } else if (![a getItemValueForKey:@(i % 100).stringValue]) atomic_fetch_add(&failed, 1);
        }
    });
    XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&written) >= 100 || a.mostInARow >= 10; } timeout:kHJTestHangTimeout]);
    atomic_store(&stop, true);
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    XCTAssertLessThan(a.mostInARow, 10, @"after %d writes", atomic_load(&written));
    XCTAssertEqual(atomic_load(&failed), 0);
}

/// Another connection reads the WAL when it is to be emptied: nobody waits for that, and it is emptied later.
- (void)testEmptyingTheWALDoesNotHoldTheLockForAReader {
    NSString *wal = [self in:@"s" file:@"manifest.sqlite-wal"];
    HJGivingUpStorage *kv = [[HJGivingUpStorage alloc] initWithPath:[self pathNamed:@"s"] type:HJKVStorageTypeMixed multiProcess:YES];
    NSData *value = [self dataOfLength:1000 seed:1];
    XCTAssertTrue([kv saveItemWithKey:@"k" value:value]);
    sqlite3 *db = NULL;
    XCTAssertEqual(sqlite3_open([self in:@"s" file:@"manifest.sqlite"].UTF8String, &db), SQLITE_OK);
    XCTAssertEqual(sqlite3_exec(db, "begin; select count(*) from manifest;", NULL, NULL, NULL), SQLITE_OK);
    // It is due after 2 s, and then every 2 s. Each would take the busy timeout of 1 s; a slow machine makes some longer.
    XCTAssertTrue([self waitUntil:^BOOL { return kv.truncates >= 1 && (kv.fastestTruncate < 0.7 || kv.truncates >= 4); } timeout:kHJTestHangTimeout]);
    XCTAssertLessThan(kv.fastestTruncate, 0.7);
    XCTAssertNotNil([kv getItemValueForKey:@"k"]);
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:wal error:nil];
    XCTAssertGreaterThan(attributes.fileSize, 0ULL, @"it is still read");
    XCTAssertEqual(sqlite3_exec(db, "commit;", NULL, NULL, NULL), SQLITE_OK);
    XCTAssertTrue([self waitUntil:^BOOL {
        return [[NSFileManager defaultManager] attributesOfItemAtPath:wal error:nil].fileSize == 0;
    } timeout:kHJTestHangTimeout]);
    sqlite3_close(db);
}

#pragma mark - Images

- (void)testTheCostOfAnAnimatedImageIsThatOfItsFrames {
    UIImage *one = [self imageWithSize:CGSizeMake(100, 100) opaque:YES], *two = [self imageWithSize:CGSizeMake(100, 50) opaque:YES];
    NSUInteger bytes = CGImageGetBytesPerRow(one.CGImage) * 100, bytesOfTwo = CGImageGetBytesPerRow(two.CGImage) * 50;
    UIImage *animated = [UIImage animatedImageWithImages:@[one, two, one] duration:1]; // `one` is shown twice, and there once
    HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:@"i"]];
    [cache setImage:animated imageData:nil forKey:@"k" withType:HJCachesTypeMemory withBlock:nil];
    XCTAssertEqual(cache.memoryCache.totalCost, bytes + bytesOfTwo);
    [cache setImage:one imageData:nil forKey:@"k" withType:HJCachesTypeMemory withBlock:nil];
    XCTAssertEqual(cache.memoryCache.totalCost, bytes);
    HJResourceCache *resources = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"r"]];
    [resources setImage:animated forKey:@"k"];
    XCTAssertEqual(resources.imageMemoryCache.totalCost, bytes + bytesOfTwo);
}

/// Without `multiProcess`, on a directory that another cache of this process has open with it.
- (void)testAnImageJustSetIsFoundWhileTheBucketIsOpened {
    HJResourceCache *multi = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"r"] multiProcess:YES];
    XCTestExpectation *first = [self expectationWithDescription:@"first"];
    [multi setImage:[self imageWithSize:CGSizeMake(50, 50) opaque:YES] forKey:@"x" completion:^(HJResourceType type, BOOL stored) { [first fulfill]; }];
    [self waitForExpectations:@[first] timeout:kHJTestHangTimeout];
    UIImage *image = [self noiseImageWithSize:CGSizeMake(1500, 1500)];
    for (int round = 0; round < 5; round++) {
        HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"r"]];
        NSString *key = @(round).stringValue;
        __block atomic_bool done = false;
        [cache setImage:image forKey:key completion:^(HJResourceType type, BOOL stored) { atomic_store(&done, true); }];
        int missing = 0;
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:0.3];
        while (end.timeIntervalSinceNow > 0) @autoreleasepool { if (![cache.imageMemoryCache containsObjectForKey:key]) missing++; }
        XCTAssertEqual(missing, 0, @"round %d", round);
        XCTAssertTrue([self waitUntil:^BOOL { return atomic_load(&done); } timeout:kHJTestHangTimeout]);
        XCTAssertNotNil([cache imageForKey:key]);
    }
}

@end
