//
//  HJDiskCommonBenchmarkTests.m
//  HJCacheDemoBenchmarks
//
//  HJDiskCache limits and HJCommonCache (memory + disk) benchmarks. Only API that also exists in older versions
//  is used (the private `_setValue:...` exists since 2.1), so the file runs against an older checkout too
//  (Scripts/bench-compare.sh). Prints "BENCH|name|value|unit" (median of reps).
//  Run alone with: HJ_BENCH_ONLY="HJDiskCommonBenchmarkTests" Scripts/bench-compare.sh
//

#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>
#if __has_include(<HJCache/HJCache.h>)
#import <HJCache/HJCache.h>
#else
#import "HJCache.h"
#endif
#import <stdatomic.h>
#import <QuartzCore/QuartzCore.h>

static const int kDCReps = 5;

static double HJDCMedian(NSArray<NSNumber *> *values) {
    NSArray *sorted = [values sortedArrayUsingSelector:@selector(compare:)];
    if (sorted.count == 0) return 0;
    return [sorted[sorted.count / 2] doubleValue];
}

static id HJDCUnarchive(NSData *data) {
    NSKeyedUnarchiver *unarchiver = [[NSKeyedUnarchiver alloc] initForReadingFromData:data error:NULL];
    unarchiver.requiresSecureCoding = NO;
    return [unarchiver decodeTopLevelObjectForKey:NSKeyedArchiveRootObjectKey error:NULL];
}

@interface HJDiskCache (HJDCBenchmarkPrivate)
- (BOOL)_setValue:(NSData *)value filename:(nullable NSString *)filename extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
@end

@interface HJDiskCommonBenchmarkTests : XCTestCase
@end

@implementation HJDiskCommonBenchmarkTests {
    NSString *_workDir;
}

- (void)setUp {
    [super setUp];
    _workDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"HJCacheBenchDC-" stringByAppendingString:[NSUUID UUID].UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:_workDir withIntermediateDirectories:YES attributes:nil error:nil];
}

- (void)tearDown {
    [[NSFileManager defaultManager] removeItemAtPath:_workDir error:nil];
    [super tearDown];
}

- (NSString *)pathNamed:(NSString *)name {
    return [_workDir stringByAppendingPathComponent:name];
}

- (void)report:(NSString *)name value:(double)value unit:(NSString *)unit {
    NSLog(@"BENCH|%@|%.3f|%@", name, value, unit);
    printf("BENCH|%s|%.3f|%s\n", name.UTF8String, value, unit.UTF8String);
}

- (NSData *)randomDataOfLength:(NSUInteger)length {
    NSMutableData *data = [NSMutableData dataWithLength:length];
    arc4random_buf(data.mutableBytes, length);
    return data;
}

- (NSString *)keyAt:(int)i {
    return [NSString stringWithFormat:@"https://example.com/items/%d.bin?x=1", i];
}

- (HJDiskCache *)dataCacheNamed:(NSString *)name {
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:name]];
    cache.customArchiveBlock = ^(id object) { return (NSData *)object; };
    cache.customUnarchiveBlock = ^(NSData *data) { return (id)data; };
    return cache;
}

#pragma mark - HJDiskCache limits

/// 2000 writes of 16 KB (32 MB) with costLimit = 1 MB on one thread: how far the stored bytes go over the limit
/// (sampled every 20 writes), and the write time.
- (void)testD01_BurstWritesOverCostLimit {
    NSMutableArray *peaks = [NSMutableArray array], *times = [NSMutableArray array], *settled = [NSMutableArray array];
    NSData *value = [self randomDataOfLength:16 * 1024];
    for (int r = 0; r < kDCReps; r++) {
        HJDiskCache *cache = [self dataCacheNamed:[NSString stringWithFormat:@"d01-%d", r]];
        cache.costLimit = 1024 * 1024;
        NSInteger peak = 0;
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < 2000; i++) @autoreleasepool {
            [cache setObject:value forKey:[self keyAt:i]];
            if (i % 20 == 19) peak = MAX(peak, [cache totalCost]);
        }
        [times addObject:@((CACurrentMediaTime() - t) * 1000)];
        [peaks addObject:@(peak / 1048576.0)];
        usleep(300 * 1000);
        [settled addObject:@([cache totalCost] / 1048576.0)];
    }
    [self report:@"disk_burst_2000x16KB_costLimit_1MB_peak_stored" value:HJDCMedian(peaks) unit:@"MB"];
    [self report:@"disk_burst_2000x16KB_costLimit_1MB_stored_after_300ms" value:HJDCMedian(settled) unit:@"MB"];
    [self report:@"disk_burst_2000x16KB_costLimit_1MB_total" value:HJDCMedian(times) unit:@"ms"];
}

/// Writes with limits set that are never reached: the cost of checking the totals after a write.
- (void)testD02_WriteWithLimitsNotReached {
    NSMutableArray *runs = [NSMutableArray array], *unlimited = [NSMutableArray array];
    NSData *value = [self randomDataOfLength:4096];
    for (int r = 0; r < kDCReps; r++) {
        for (int limited = 0; limited < 2; limited++) {
            HJDiskCache *cache = [self dataCacheNamed:[NSString stringWithFormat:@"d02-%d-%d", r, limited]];
            if (limited) {
                cache.costLimit = 1024 * 1024 * 1024;
                cache.countLimit = 1000000;
            }
            const int n = 1000;
            CFTimeInterval t = CACurrentMediaTime();
            for (int i = 0; i < n; i++) @autoreleasepool { [cache setObject:value forKey:[self keyAt:i]]; }
            [(limited ? runs : unlimited) addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
        }
    }
    [self report:@"disk_write_4KB_limits_set_not_reached" value:HJDCMedian(runs) unit:@"us/op"];
    [self report:@"disk_write_4KB_no_limits" value:HJDCMedian(unlimited) unit:@"us/op"];
}

/// _setValue with a preferred file name (HJResourceCache's path), large enough to be a file.
- (void)testD03_SetValueWithPreferredFilename {
    NSMutableArray *runs = [NSMutableArray array];
    NSData *value = [self randomDataOfLength:24 * 1024];
    for (int r = 0; r < kDCReps; r++) {
        HJDiskCache *cache = [self dataCacheNamed:[NSString stringWithFormat:@"d03-%d", r]];
        const int n = 500;
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool {
            [cache _setValue:value filename:[NSString stringWithFormat:@"file-%d.bin", i] extendedData:nil forKey:[self keyAt:i]];
        }
        [runs addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"disk_setValue_24KB_preferred_filename" value:HJDCMedian(runs) unit:@"us/op"];
}

#pragma mark - HJCommonCache

- (HJCommonCache *)commonCacheNamed:(NSString *)name {
    return [[HJCommonCache alloc] initWithPath:[self pathNamed:name]];
}

- (void)testC01_CommonGetMemoryHit {
    HJCommonCache *cache = [self commonCacheNamed:@"c01"];
    const int n = 1000;
    for (int i = 0; i < n; i++) [cache setObject:@(i) forKey:[self keyAt:i]];
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kDCReps; r++) {
        CFTimeInterval t = CACurrentMediaTime();
        for (int k = 0; k < 10; k++) for (int i = 0; i < n; i++) @autoreleasepool { (void)[cache objectForKey:[self keyAt:i]]; }
        [runs addObject:@((CACurrentMediaTime() - t) / (10 * n) * 1e6)];
    }
    [self report:@"common_get_memory_hit" value:HJDCMedian(runs) unit:@"us/op"];
}

/// Memory misses: read from disk, unarchive, put in memory.
- (void)testC02_CommonGetDiskHitPopulatesMemory {
    HJCommonCache *cache = [self commonCacheNamed:@"c02"];
    const int n = 500;
    for (int i = 0; i < n; i++) [cache setObject:[self randomDataOfLength:4096] forKey:[self keyAt:i]];
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kDCReps; r++) {
        [cache.memoryCache removeAllObjects];
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { (void)[cache objectForKey:[self keyAt:i]]; }
        [runs addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
        XCTAssertEqual(cache.memoryCache.totalCount, (NSUInteger)n);
    }
    [self report:@"common_get_disk_hit_4KB" value:HJDCMedian(runs) unit:@"us/op"];
}

- (void)testC03_CommonSyncSet4KB {
    NSMutableArray *runs = [NSMutableArray array];
    NSData *value = [self randomDataOfLength:4096];
    for (int r = 0; r < kDCReps; r++) {
        HJCommonCache *cache = [self commonCacheNamed:[NSString stringWithFormat:@"c03-%d", r]];
        const int n = 500;
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { [cache setObject:value forKey:[self keyAt:i]]; }
        [runs addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"common_set_4KB" value:HJDCMedian(runs) unit:@"us/op"];
}

- (void)testC04_CommonAsyncSet4KB {
    NSMutableArray *runs = [NSMutableArray array], *calls = [NSMutableArray array];
    NSData *value = [self randomDataOfLength:4096];
    for (int r = 0; r < kDCReps; r++) {
        HJCommonCache *cache = [self commonCacheNamed:[NSString stringWithFormat:@"c04-%d", r]];
        const int n = 500;
        dispatch_group_t group = dispatch_group_create();
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) {
            dispatch_group_enter(group);
            [cache setObject:value forKey:[self keyAt:i] withBlock:^{ dispatch_group_leave(group); }];
        }
        [calls addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
        [runs addObject:@((CACurrentMediaTime() - t) * 1000)];
    }
    [self report:@"common_async_set_500x4KB_call" value:HJDCMedian(calls) unit:@"us/op"];
    [self report:@"common_async_set_500x4KB_total" value:HJDCMedian(runs) unit:@"ms"];
}

/// 64 async reads of one key that is not in memory, issued at once from 8 threads (e.g. many cells showing
/// the same avatar): time until every block ran, and how many times the value was read and unarchived.
- (void)testC05_ConcurrentAsyncReadsOfOneKey {
    HJCommonCache *cache = [self commonCacheNamed:@"c05"];
    __block atomic_int unarchived = 0;
    cache.diskCache.customUnarchiveBlock = ^id(NSData *data) {
        atomic_fetch_add(&unarchived, 1);
        return HJDCUnarchive(data);
    };
    NSMutableDictionary *value = [NSMutableDictionary dictionary];
    for (int i = 0; i < 2000; i++) value[[NSString stringWithFormat:@"field-%d", i]] = @(i);
    [cache setObject:value forKey:@"avatar"];
    const int n = 64, rounds = 20;
    NSMutableArray *times = [NSMutableArray array], *reads = [NSMutableArray array];
    for (int r = 0; r < kDCReps; r++) {
        double total = 0;
        atomic_store(&unarchived, 0);
        for (int round = 0; round < rounds; round++) {
            [cache.memoryCache removeAllObjects];
            dispatch_group_t group = dispatch_group_create();
            CFTimeInterval t = CACurrentMediaTime();
            dispatch_apply(n, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
                dispatch_group_enter(group);
                [cache objectForKey:@"avatar" withBlock:^(NSString *key, id<NSCoding> object) {
                    dispatch_group_leave(group);
                }];
            });
            dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
            total += CACurrentMediaTime() - t;
        }
        [times addObject:@(total / rounds * 1000)];
        [reads addObject:@(atomic_load(&unarchived) / (double)rounds)];
    }
    [self report:@"common_64_async_reads_same_key_total" value:HJDCMedian(times) unit:@"ms"];
    [self report:@"common_64_async_reads_same_key_disk_reads" value:HJDCMedian(reads) unit:@"reads"];
}

/// memoryCache.costLimit = 1 MB, then 200 values of 64 KB read from disk: how much the memory cache holds.
- (void)testC06_MemoryCostLimitOnDiskReads {
    NSMutableArray *held = [NSMutableArray array];
    for (int r = 0; r < kDCReps; r++) {
        HJCommonCache *cache = [self commonCacheNamed:[NSString stringWithFormat:@"c06-%d", r]];
        const int n = 200;
        for (int i = 0; i < n; i++) @autoreleasepool { [cache setObject:[self randomDataOfLength:64 * 1024] forKey:[self keyAt:i]]; }
        [cache.memoryCache removeAllObjects];
        cache.memoryCache.costLimit = 1024 * 1024;
        for (int i = 0; i < n; i++) @autoreleasepool { (void)[cache objectForKey:[self keyAt:i]]; }
        usleep(200 * 1000); // the memory cache trims in the background
        [held addObject:@(cache.memoryCache.totalCount * 64.0 / 1024)];
    }
    [self report:@"common_memory_held_200x64KB_reads_costLimit_1MB" value:HJDCMedian(held) unit:@"MB"];
}

/// Disk reads of 500 keys (memory misses) while another thread keeps writing other keys: the share of reads
/// whose value went to memory (a write may make a concurrent read skip it), and the read time.
- (void)testC07_DiskReadsWhileWritingOtherKeys {
    NSMutableArray *fractions = [NSMutableArray array], *times = [NSMutableArray array];
    for (int r = 0; r < kDCReps; r++) {
        HJCommonCache *cache = [self commonCacheNamed:[NSString stringWithFormat:@"c07-%d", r]];
        const int n = 500;
        for (int i = 0; i < n; i++) [cache setObject:[self randomDataOfLength:2048] forKey:[self keyAt:i]];
        [cache.memoryCache removeAllObjects];
        __block atomic_bool writing = true;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        NSData *other = [self randomDataOfLength:2048];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            int i = 0;
            while (atomic_load(&writing)) @autoreleasepool {
                [cache setObject:other forKey:[NSString stringWithFormat:@"writer-%d", i++ % 200]];
            }
            dispatch_semaphore_signal(done);
        });
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { (void)[cache objectForKey:[self keyAt:i]]; }
        [times addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
        atomic_store(&writing, false);
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        int cached = 0;
        for (int i = 0; i < n; i++) if ([cache.memoryCache containsObjectForKey:[self keyAt:i]]) cached++;
        [fractions addObject:@(100.0 * cached / n)];
    }
    [self report:@"common_disk_reads_during_writes_cached" value:HJDCMedian(fractions) unit:@"%"];
    [self report:@"common_disk_reads_during_writes_latency" value:HJDCMedian(times) unit:@"us/op"];
}

/// 4 threads, mixed get (80%) / set (15%) / remove (5%) on 256 keys, memory and disk.
- (void)testC08_ConcurrentMixed {
    NSMutableArray *runs = [NSMutableArray array];
    NSData *value = [self randomDataOfLength:1024];
    for (int r = 0; r < kDCReps; r++) {
        HJCommonCache *cache = [self commonCacheNamed:[NSString stringWithFormat:@"c08-%d", r]];
        for (int i = 0; i < 256; i++) [cache setObject:value forKey:[self keyAt:i]];
        CFTimeInterval t = CACurrentMediaTime();
        dispatch_apply(4, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t thread) {
            uint32_t seed = (uint32_t)thread * 7919 + 1;
            for (int i = 0; i < 2000; i++) @autoreleasepool {
                seed = seed * 1664525u + 1013904223u;
                NSString *key = [self keyAt:(int)((seed >> 8) % 256)];
                uint32_t op = (seed >> 24) % 100;
                if (op < 80) (void)[cache objectForKey:key];
                else if (op < 95) [cache setObject:value forKey:key];
                else [cache removeObjectForKey:key];
            }
        });
        [runs addObject:@((CACurrentMediaTime() - t) * 1000)];
    }
    [self report:@"common_concurrent_mixed_4x2000_total" value:HJDCMedian(runs) unit:@"ms"];
}

@end
