//
//  HJMemoryCacheBenchmarkTests.m
//  HJCacheDemoBenchmarks
//
//  HJMemoryCache benchmarks. Only public API that also exists in older versions is used, so the
//  file runs against an older checkout too (Scripts/bench-compare.sh). Prints "BENCH|name|value|unit"
//  (median of reps). Run alone with: HJ_BENCH_ONLY="HJMemoryCacheBenchmarkTests" Scripts/bench-compare.sh
//

#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>
#if __has_include(<HJCache/HJCache.h>)
#import <HJCache/HJCache.h>
#else
#import "HJCache.h"
#endif
#import <mach/mach.h>
#import <stdatomic.h>
#import <sys/resource.h>
#import <QuartzCore/QuartzCore.h>

static const int kMemReps = 5;

static uint64_t HJMemFootprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint;
}

static double HJMemMedian(NSArray<NSNumber *> *values) {
    NSArray *sorted = [values sortedArrayUsingSelector:@selector(compare:)];
    if (sorted.count == 0) return 0;
    return [sorted[sorted.count / 2] doubleValue];
}

static double HJMemPercentile(NSMutableArray<NSNumber *> *values, double p) {
    [values sortUsingSelector:@selector(compare:)];
    if (values.count == 0) return 0;
    NSUInteger idx = MIN(values.count - 1, (NSUInteger)(p * values.count));
    return [values[idx] doubleValue];
}

static double HJProcessCPUSeconds(void) {
    struct rusage u;
    getrusage(RUSAGE_SELF, &u);
    return u.ru_utime.tv_sec + u.ru_utime.tv_usec / 1e6 + u.ru_stime.tv_sec + u.ru_stime.tv_usec / 1e6;
}

@interface HJMemoryCacheBenchmarkTests : XCTestCase
@end

@implementation HJMemoryCacheBenchmarkTests

- (void)report:(NSString *)name value:(double)value unit:(NSString *)unit {
    NSLog(@"BENCH|%@|%.3f|%@", name, value, unit);
    printf("BENCH|%s|%.3f|%s\n", name.UTF8String, value, unit.UTF8String);
}

- (NSArray<NSString *> *)keys:(int)n {
    NSMutableArray *keys = [NSMutableArray arrayWithCapacity:n];
    for (int i = 0; i < n; i++) [keys addObject:[NSString stringWithFormat:@"https://example.com/images/%d.jpg", i]];
    return keys;
}

/// A dirty (touched) buffer, so it really occupies memory and freeing it really unmaps pages.
- (NSMutableData *)dirtyDataOfLength:(NSUInteger)length {
    NSMutableData *data = [NSMutableData dataWithLength:length];
    memset(data.mutableBytes, 0xA5, length);
    return data;
}

/// Waits (up to `timeout`) until the asynchronous trims bring the cache under its cost limit.
- (void)waitForCost:(HJMemoryCache *)cache atMost:(NSUInteger)limit timeout:(NSTimeInterval)timeout {
    CFTimeInterval end = CACurrentMediaTime() + timeout;
    while (cache.totalCost > limit && CACurrentMediaTime() < end) usleep(200);
}

#pragma mark - (a) single-thread get hit

- (void)testM01_GetHit {
    const int n = 10000, ops = 200000;
    NSArray *keys = [self keys:n];
    HJMemoryCache *cache = [HJMemoryCache new];
    for (int i = 0; i < n; i++) [cache setObject:@(i) forKey:keys[i]];
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kMemReps; r++) {
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < ops; i++) {
            (void)[cache objectForKey:keys[(i * 7919) % n]];
        }
        [runs addObject:@((CACurrentMediaTime() - t) / ops * 1e6)];
    }
    [self report:@"mem_get_hit" value:HJMemMedian(runs) unit:@"us/op"];
}

#pragma mark - (b) single-thread set new key

- (void)testM02_SetNewKey {
    const int n = 50000;
    NSArray *keys = [self keys:n];
    NSNumber *value = @42;
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kMemReps; r++) @autoreleasepool {
        HJMemoryCache *cache = [HJMemoryCache new];
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) [cache setObject:value forKey:keys[i]];
        [runs addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"mem_set_new_key" value:HJMemMedian(runs) unit:@"us/op"];
}

#pragma mark - (c) 4-thread concurrent mixed get/set

- (void)testM03_ConcurrentMixed {
    const int n = 10000, perThread = 100000;
    NSArray *keys = [self keys:n];
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kMemReps; r++) @autoreleasepool {
        HJMemoryCache *cache = [HJMemoryCache new];
        cache.countLimit = n / 2; // sets keep evicting, like a real bounded cache
        for (int i = 0; i < n; i++) [cache setObject:@(i) forKey:keys[i]];
        CFTimeInterval t = CACurrentMediaTime();
        dispatch_apply(4, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t thread) {
            uint32_t seed = (uint32_t)thread * 2654435761u + 1;
            for (int i = 0; i < perThread; i++) {
                seed = seed * 1664525u + 1013904223u;
                NSString *key = keys[(seed >> 8) % n];
                if ((seed >> 4) % 5 == 0) [cache setObject:@(i) forKey:key]; // 20% writes
                else (void)[cache objectForKey:key];
            }
        });
        [runs addObject:@((CACurrentMediaTime() - t) * 1000)];
    }
    [self report:@"mem_concurrent_mixed_4x100k_total" value:HJMemMedian(runs) unit:@"ms"];
}

#pragma mark - (d) get latency while another thread overwrites a key with a 2 MB object

- (void)testM04_GetLatencyDuring2MBOverwrites {
    const int overwrites = 300;
    const NSUInteger size = 2 * 1024 * 1024;
    NSMutableArray *p50s = [NSMutableArray array], *p99s = [NSMutableArray array], *maxs = [NSMutableArray array];
    for (int r = 0; r < kMemReps; r++) @autoreleasepool {
        HJMemoryCache *cache = [HJMemoryCache new];
        [cache setObject:@"small" forKey:@"small"];
        // Values are created up front so the writer thread only does set: the lock hold time is what is measured.
        NSMutableArray *values = [NSMutableArray arrayWithCapacity:overwrites];
        for (int i = 0; i < overwrites; i++) [values addObject:[self dirtyDataOfLength:size]];
        __block atomic_bool writing = true;
        dispatch_semaphore_t started = dispatch_semaphore_create(0), finished = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            dispatch_semaphore_signal(started);
            for (int i = 0; i < overwrites; i++) {
                [cache setObject:values[i] forKey:@"big" withCost:size];
                [values replaceObjectAtIndex:i withObject:[NSNull null]]; // the cache holds the only reference
            }
            atomic_store(&writing, false);
            dispatch_semaphore_signal(finished);
        });
        dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);
        NSMutableArray *lat = [NSMutableArray array];
        while (atomic_load(&writing)) {
            CFTimeInterval t = CACurrentMediaTime();
            (void)[cache objectForKey:@"small"];
            [lat addObject:@((CACurrentMediaTime() - t) * 1e6)];
        }
        dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
        [p50s addObject:@(HJMemPercentile(lat, 0.5))];
        [p99s addObject:@(HJMemPercentile(lat, 0.99))];
        [maxs addObject:@(HJMemPercentile(lat, 0.999))];
    }
    [self report:@"mem_get_during_2MB_overwrite_p50" value:HJMemMedian(p50s) unit:@"us"];
    [self report:@"mem_get_during_2MB_overwrite_p99" value:HJMemMedian(p99s) unit:@"us"];
    [self report:@"mem_get_during_2MB_overwrite_p999" value:HJMemMedian(maxs) unit:@"us"];
}

#pragma mark - (e) trimToCount 10k -> 5k

- (void)testM05_TrimToCount10kTo5k {
    const int n = 10000;
    NSArray *keys = [self keys:n];
    NSMutableArray *runs = [NSMutableArray array], *costRuns = [NSMutableArray array];
    for (int r = 0; r < kMemReps; r++) @autoreleasepool {
        HJMemoryCache *cache = [HJMemoryCache new];
        for (int i = 0; i < n; i++) [cache setObject:@(i) forKey:keys[i] withCost:1];
        CFTimeInterval t = CACurrentMediaTime();
        [cache trimToCount:n / 2];
        [runs addObject:@((CACurrentMediaTime() - t) * 1000)];
        XCTAssertEqual(cache.totalCount, (NSUInteger)(n / 2));

        t = CACurrentMediaTime();
        [cache trimToCost:n / 4];
        [costRuns addObject:@((CACurrentMediaTime() - t) * 1000)];
        XCTAssertEqual(cache.totalCost, (NSUInteger)(n / 4));
    }
    [self report:@"mem_trimToCount_10k_to_5k" value:HJMemMedian(runs) unit:@"ms"];
    [self report:@"mem_trimToCost_5k_to_2_5k" value:HJMemMedian(costRuns) unit:@"ms"];
}

#pragma mark - (f) sustained writes over costLimit

- (void)testM06_SustainedWritesOverCostLimit {
    const int n = 10000;
    const NSUInteger size = 64 * 1024, limit = 4 * 1024 * 1024; // 64 entries fit
    NSArray *keys = [self keys:n];
    NSMutableArray *times = [NSMutableArray array], *mems = [NSMutableArray array], *costs = [NSMutableArray array];
    for (int r = 0; r < kMemReps; r++) @autoreleasepool {
        HJMemoryCache *cache = [HJMemoryCache new];
        cache.costLimit = limit;
        __block uint64_t peak = 0;
        __block NSUInteger peakCost = 0;
        __block atomic_bool running = true;
        uint64_t base = HJMemFootprint();
        dispatch_semaphore_t sampled = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            while (atomic_load(&running)) {
                uint64_t now = HJMemFootprint();
                if (now > peak) peak = now;
                NSUInteger cost = cache.totalCost; // what the cache holds above its limit while trims catch up
                if (cost > peakCost) peakCost = cost;
                usleep(300);
            }
            dispatch_semaphore_signal(sampled);
        });
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool {
            [cache setObject:[self dirtyDataOfLength:size] forKey:keys[i] withCost:size];
        }
        [self waitForCost:cache atMost:limit timeout:30];
        [times addObject:@((CACurrentMediaTime() - t) * 1000)];
        atomic_store(&running, false);
        dispatch_semaphore_wait(sampled, DISPATCH_TIME_FOREVER);
        XCTAssertLessThanOrEqual(cache.totalCost, limit);
        [mems addObject:@(peak > base ? (peak - base) / 1048576.0 : 0)];
        [costs addObject:@(peakCost / 1048576.0)];
        [cache removeAllObjects];
        usleep(200 * 1000); // let the asynchronous releases finish before the next round
    }
    [self report:@"mem_sustained_10k_sets_over_cost_limit_total" value:HJMemMedian(times) unit:@"ms"];
    [self report:@"mem_sustained_10k_sets_over_cost_limit_peak" value:HJMemMedian(mems) unit:@"MB"];
    [self report:@"mem_sustained_10k_sets_over_cost_limit_peak_cached" value:HJMemMedian(costs) unit:@"MB"];
}

#pragma mark - (h) get latency while another thread writes over costLimit (trims hold the lock)

- (void)testM08_GetLatencyDuringWritesOverCostLimit {
    const int n = 10000;
    const NSUInteger size = 64 * 1024, limit = 4 * 1024 * 1024;
    NSArray *keys = [self keys:n];
    NSMutableArray *p50s = [NSMutableArray array], *p99s = [NSMutableArray array], *p999s = [NSMutableArray array];
    for (int r = 0; r < kMemReps; r++) @autoreleasepool {
        HJMemoryCache *cache = [HJMemoryCache new];
        cache.costLimit = limit;
        [cache setObject:@"small" forKey:@"small" withCost:0];
        NSMutableArray *values = [NSMutableArray arrayWithCapacity:n];
        for (int i = 0; i < n; i++) [values addObject:[NSMutableData dataWithLength:size]]; // clean pages: allocation is not measured
        __block atomic_bool writing = true;
        dispatch_semaphore_t started = dispatch_semaphore_create(0), finished = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            dispatch_semaphore_signal(started);
            for (int i = 0; i < n; i++) [cache setObject:values[i] forKey:keys[i] withCost:size];
            atomic_store(&writing, false);
            dispatch_semaphore_signal(finished);
        });
        dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);
        NSMutableArray *lat = [NSMutableArray array];
        while (atomic_load(&writing)) {
            CFTimeInterval t = CACurrentMediaTime();
            (void)[cache objectForKey:@"small"];
            [lat addObject:@((CACurrentMediaTime() - t) * 1e6)];
        }
        dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
        [values removeAllObjects];
        [p50s addObject:@(HJMemPercentile(lat, 0.5))];
        [p99s addObject:@(HJMemPercentile(lat, 0.99))];
        [p999s addObject:@(HJMemPercentile(lat, 0.999))];
    }
    [self report:@"mem_get_during_writes_over_cost_limit_p50" value:HJMemMedian(p50s) unit:@"us"];
    [self report:@"mem_get_during_writes_over_cost_limit_p99" value:HJMemMedian(p99s) unit:@"us"];
    [self report:@"mem_get_during_writes_over_cost_limit_p999" value:HJMemMedian(p999s) unit:@"us"];
}

#pragma mark - (g) idle caches with no limits: CPU spent by the auto trim

- (void)testM07_IdleAutoTrimCPU {
    // 200 idle caches without limits, auto trim every 10 ms, for 2 s: the process CPU time is
    // dominated by the auto trim wakeups (dispatch + lock acquisitions), the test thread sleeps.
    // ~200 caches x 200 ticks = ~40k wakeups in the window.
    NSMutableArray *runs = [NSMutableArray array];
    NSArray *keys = [self keys:1000];
    for (int r = 0; r < 3; r++) @autoreleasepool {
        NSMutableArray *caches = [NSMutableArray array];
        for (int c = 0; c < 200; c++) {
            HJMemoryCache *cache = [HJMemoryCache new];
            cache.autoTrimInterval = 0.01;
            for (int i = 0; i < 1000; i++) [cache setObject:@(i) forKey:keys[i]];
            [caches addObject:cache];
        }
        // The first auto trim was scheduled by init with the default 5 s interval; after it the 10 ms interval applies.
        usleep(5300 * 1000);
        double cpu = HJProcessCPUSeconds();
        usleep(2 * 1000 * 1000);
        [runs addObject:@((HJProcessCPUSeconds() - cpu) * 1000)];
        [caches removeAllObjects];
        usleep(100 * 1000);
    }
    [self report:@"mem_idle_autotrim_200caches_2s_cpu" value:HJMemMedian(runs) unit:@"ms"];
}

#pragma mark - Releases in the background

/// A cache of 4000 dirty 64 KB buffers is cleared, or replaced by evictions: what the caller waits for, how long the same
/// work on the main thread takes meanwhile, and how long until the last buffer is freed; idle, and with every core busy.
- (void)testM20_ReleasesInTheBackground {
    const int n = 4000;
    NSArray *keys = [self keys:n];
    double (^work)(void) = ^double {
        CFTimeInterval t = CACurrentMediaTime();
        volatile double x = 0;
        for (int i = 0; i < 20000000; i++) x += i;
        return (CACurrentMediaTime() - t) * 1e3;
    };
    for (int busy = 0; busy < 2; busy++) {
        NSMutableArray *clear = [NSMutableArray array], *evict = [NSMutableArray array], *foreground = [NSMutableArray array], *freed = [NSMutableArray array];
        __block atomic_bool stop = false;
        dispatch_group_t spinning = dispatch_group_create();
        if (busy) for (NSUInteger i = 0; i < NSProcessInfo.processInfo.activeProcessorCount; i++) {
            dispatch_group_enter(spinning);
            NSThread *thread = [[NSThread alloc] initWithBlock:^{
                while (!atomic_load_explicit(&stop, memory_order_relaxed)) {}
                dispatch_group_leave(spinning);
            }];
            thread.qualityOfService = NSQualityOfServiceUserInitiated;
            [thread start];
        }
        for (int r = 0; r < 7; r++) @autoreleasepool {
            __block atomic_int left = n;
            HJMemoryCache *cache = [HJMemoryCache new];
            void (^fill)(void) = ^{
                for (int i = 0; i < n; i++) @autoreleasepool {
                    void *bytes = malloc(65536);
                    memset(bytes, i | 1, 65536);
                    NSData *data = [[NSData alloc] initWithBytesNoCopy:bytes length:65536 deallocator:^(void *b, NSUInteger length) {
                        free(b);
                        atomic_fetch_sub(&left, 1);
                    }];
                    [cache setObject:data forKey:keys[i] withCost:1];
                }
            };
            fill();
            CFTimeInterval t = CACurrentMediaTime();
            [cache removeAllObjects];
            [clear addObject:@((CACurrentMediaTime() - t) * 1e6)];
            [foreground addObject:@(work())];
            while (atomic_load(&left) > 0) usleep(100);
            atomic_store(&left, n);
            fill();
            t = CACurrentMediaTime();
            [cache removeAllObjects];
            while (atomic_load(&left) > 0) usleep(100);
            [freed addObject:@((CACurrentMediaTime() - t) * 1e3)];
            atomic_store(&left, n);
            fill();
            cache.costLimit = n;
            t = CACurrentMediaTime();
            for (int i = 0; i < n; i++) [cache setObject:@(i) forKey:@(i) withCost:1]; // each evicts one
            [evict addObject:@((CACurrentMediaTime() - t) * 1e6 / n)];
            while (atomic_load(&left) > 0) usleep(100);
        }
        atomic_store(&stop, true);
        dispatch_group_wait(spinning, DISPATCH_TIME_FOREVER);
        NSString *name = busy ? @"busy" : @"idle";
        [self report:[NSString stringWithFormat:@"release_%@_clear_call", name] value:HJMemMedian(clear) unit:@"us"];
        [self report:[NSString stringWithFormat:@"release_%@_evicting_set", name] value:HJMemMedian(evict) unit:@"us/op"];
        [self report:[NSString stringWithFormat:@"release_%@_main_thread_work", name] value:HJMemMedian(foreground) unit:@"ms"];
        [self report:[NSString stringWithFormat:@"release_%@_all_freed", name] value:HJMemMedian(freed) unit:@"ms"];
    }
}

@end
