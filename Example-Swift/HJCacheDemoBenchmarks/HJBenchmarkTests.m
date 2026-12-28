//
//  HJBenchmarkTests.m
//  HJCacheDemoBenchmarks
//
//  Performance benchmarks, kept out of HJCacheDemoTests (scheme HJCacheBenchmarks, Release).
//  Only API that also exists in older versions is used, so the same file can run against an
//  older checkout: see Scripts/bench-compare.sh. Prints "BENCH|name|value|unit" (median of reps).
//

#import <XCTest/XCTest.h>
#import <sqlite3.h>
#import <UIKit/UIKit.h>
#if __has_include(<HJCache/HJCache.h>)
#import <HJCache/HJCache.h>
#import <HJCache/HJImageCache.h>
#import <HJCache/HJVideoCache.h>
#else
#import "HJCache.h"
#import "HJImageCache.h"
#import "HJVideoCache.h"
#endif
// HJResourceCache exists from 3.0.0: its benchmarks print n/a against older checkouts (2.1.0)
#if __has_include(<HJCache/HJResourceCache.h>)
#import <HJCache/HJResourceCache.h>
#define HJ_BENCH_HAS_RESOURCE_CACHE 1
#elif __has_include("HJResourceCache.h")
#import "HJResourceCache.h"
#define HJ_BENCH_HAS_RESOURCE_CACHE 1
#else
#define HJ_BENCH_HAS_RESOURCE_CACHE 0
#endif
#import <mach/mach.h>
#import <stdatomic.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>

static const int kReps = 5;

static uint64_t HJFootprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint;
}

static double HJMedian(NSArray<NSNumber *> *values) {
    NSArray *sorted = [values sortedArrayUsingSelector:@selector(compare:)];
    if (sorted.count == 0) return 0;
    return [sorted[sorted.count / 2] doubleValue];
}

static double HJPercentile(NSMutableArray<NSNumber *> *values, double p) {
    [values sortUsingSelector:@selector(compare:)];
    if (values.count == 0) return 0;
    NSUInteger idx = MIN(values.count - 1, (NSUInteger)(p * values.count));
    return [values[idx] doubleValue];
}

/// Counts decodes: HJImageCache reads maxPixelSize once per decode, in every version since it exists.
@interface HJCountingImageCache : HJImageCache
@property (readonly) NSInteger decodes;
@end
@implementation HJCountingImageCache {
    atomic_long _decodes;
}
- (NSInteger)decodes { return atomic_load(&_decodes); }
- (CGFloat)maxPixelSize {
    atomic_fetch_add(&_decodes, 1);
    return [super maxPixelSize];
}
@end

@interface HJBenchmarkTests : XCTestCase
@end

@implementation HJBenchmarkTests {
    NSString *_workDir;
}

- (void)setUp {
    [super setUp];
    _workDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"HJCacheBench-" stringByAppendingString:[NSUUID UUID].UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:_workDir withIntermediateDirectories:YES attributes:nil error:nil];
}

- (void)tearDown {
    [[NSFileManager defaultManager] removeItemAtPath:_workDir error:nil];
    [super tearDown];
}

- (NSString *)pathNamed:(NSString *)name {
    return [_workDir stringByAppendingPathComponent:name];
}

/// An opaque image full of pseudo random pixels (does not compress).
- (UIImage *)noiseImageWithSize:(CGSize)size {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(NULL, (size_t)size.width, (size_t)size.height, 8, 0, space,
                                                 kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst);
    CGColorSpaceRelease(space);
    uint8_t *pixels = CGBitmapContextGetData(context);
    size_t total = CGBitmapContextGetBytesPerRow(context) * (size_t)size.height;
    uint32_t seed = 12345;
    for (size_t i = 0; i < total; i++) {
        seed = seed * 1664525u + 1013904223u;
        pixels[i] = (uint8_t)(seed >> 24);
    }
    CGImageRef cgImage = CGBitmapContextCreateImage(context);
    UIImage *image = [UIImage imageWithCGImage:cgImage];
    CGImageRelease(cgImage);
    CGContextRelease(context);
    return image;
}

/// A photo-like opaque image (deterministic): smooth shapes and gradients at a few scales, plus sensor-like grain.
/// Unlike the noise image it compresses as photos do (JPEG 0.8 of 4000x3000: a few MB, not ~10MB), so decode
/// times are near those of real photos. Generated, not a third-party picture.
- (UIImage *)photoImageWithSize:(CGSize)size seed:(uint32_t)seed {
    size_t width = (size_t)size.width, height = (size_t)size.height;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, 0, space,
                                                 kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst);
    CGColorSpaceRelease(space);
    uint8_t *pixels = CGBitmapContextGetData(context);
    size_t bytesPerRow = CGBitmapContextGetBytesPerRow(context);
    // value noise: random lattices of two cell sizes (large shapes, mid detail), bilinear in between
    const size_t cells[2] = {MAX((size_t)8, MAX(width, height) / 12), MAX((size_t)4, MAX(width, height) / 90)};
    float *grids[2];
    size_t gw[2], gh[2];
    uint32_t state = seed * 2654435761u + 1;
    for (int o = 0; o < 2; o++) {
        gw[o] = width / cells[o] + 2; gh[o] = height / cells[o] + 2;
        grids[o] = malloc(gw[o] * gh[o] * 3 * sizeof(float));
        for (size_t i = 0; i < gw[o] * gh[o] * 3; i++) { state = state * 1664525u + 1013904223u; grids[o][i] = (state >> 8) / 16777216.0f; }
    }
    for (size_t y = 0; y < height; y++) {
        uint8_t *row = pixels + y * bytesPerRow;
        for (size_t x = 0; x < width; x++) {
            float c[3] = {0, 0, 0};
            for (int o = 0; o < 2; o++) {
                float fx = (float)x / cells[o], fy = (float)y / cells[o];
                size_t ix = (size_t)fx, iy = (size_t)fy;
                float tx = fx - ix, ty = fy - iy;
                tx = tx * tx * (3 - 2 * tx); ty = ty * ty * (3 - 2 * ty); // smooth
                float weight = o == 0 ? 190.0f : 50.0f;
                for (int k = 0; k < 3; k++) {
                    float a = grids[o][(iy * gw[o] + ix) * 3 + k], b = grids[o][(iy * gw[o] + ix + 1) * 3 + k];
                    float d = grids[o][((iy + 1) * gw[o] + ix) * 3 + k], e = grids[o][((iy + 1) * gw[o] + ix + 1) * 3 + k];
                    c[k] += weight * ((a * (1 - tx) + b * tx) * (1 - ty) + (d * (1 - tx) + e * tx) * ty);
                }
            }
            state = state * 1664525u + 1013904223u;
            float grain = (float)((int)(state >> 28) - 8); // -8..7
            for (int k = 0; k < 3; k++) {
                float v = c[k] + grain;
                row[x * 4 + k] = (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v);
            }
            row[x * 4 + 3] = 255;
        }
    }
    free(grids[0]); free(grids[1]);
    CGImageRef cgImage = CGBitmapContextCreateImage(context);
    UIImage *image = [UIImage imageWithCGImage:cgImage];
    CGImageRelease(cgImage);
    CGContextRelease(context);
    return image;
}

/// `image` encoded by ImageIO as `type` (public.jpeg, public.heic, public.png), or nil when this system cannot.
- (NSData *)encode:(UIImage *)image type:(NSString *)type quality:(double)quality {
    NSArray *types = CFBridgingRelease(CGImageDestinationCopyTypeIdentifiers());
    if (![types containsObject:type]) return nil;
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)type, 1, NULL);
    if (!dest) return nil;
    CGImageDestinationAddImage(dest, image.CGImage, (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(quality)});
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return ok && data.length ? data : nil;
}

/// Thermal state of the device at the end of the run (0 nominal .. 3 critical): a hot device runs slower.
+ (void)tearDown {
    printf("BENCH|env_thermal_state|%ld|state\n", (long)[NSProcessInfo processInfo].thermalState);
    [super tearDown];
}

- (void)report:(NSString *)name value:(double)value unit:(NSString *)unit {
    NSLog(@"BENCH|%@|%.3f|%@", name, value, unit);
    printf("BENCH|%s|%.3f|%s\n", name.UTF8String, value, unit.UTF8String);
}

/// Runs `block` while sampling the memory footprint; returns the peak increase in MB.
- (double)peakMBDuring:(void (^)(void))block {
    __block atomic_bool running = true;
    __block _Atomic(uint64_t) peak = 0;
    uint64_t base = HJFootprint();
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        while (atomic_load(&running)) {
            uint64_t now = HJFootprint();
            if (now > atomic_load(&peak)) atomic_store(&peak, now);
            usleep(300);
        }
        dispatch_semaphore_signal(done);
    });
    @autoreleasepool { block(); }
    uint64_t now = HJFootprint();
    if (now > atomic_load(&peak)) atomic_store(&peak, now);
    atomic_store(&running, false);
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    uint64_t p = atomic_load(&peak);
    return p > base ? (p - base) / 1048576.0 : 0;
}

- (HJDiskCache *)dataCacheNamed:(NSString *)name {
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:name]];
    cache.customArchiveBlock = ^(id object) { return (NSData *)object; };
    cache.customUnarchiveBlock = ^(NSData *data) { return (id)data; };
    return cache;
}

- (NSData *)randomDataOfLength:(NSUInteger)length {
    NSMutableData *data = [NSMutableData dataWithLength:length];
    arc4random_buf(data.mutableBytes, length);
    return data;
}

- (NSString *)keyAt:(int)i {
    return [NSString stringWithFormat:@"https://example.com/items/%d.bin?x=1", i];
}

#pragma mark - Read / write

- (void)testB01_ReadHit4KB {
    HJDiskCache *cache = [self dataCacheNamed:@"b01"];
    const int n = 500;
    for (int i = 0; i < n; i++) [cache setObject:[self randomDataOfLength:4096] forKey:[self keyAt:i]];
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { XCTAssertNotNil([cache objectForKey:[self keyAt:i]]); }
        [runs addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"read_hit_4KB" value:HJMedian(runs) unit:@"us/op"];
}

- (void)testB02_ReadHit100KB {
    HJDiskCache *cache = [self dataCacheNamed:@"b02"];
    const int n = 200;
    for (int i = 0; i < n; i++) [cache setObject:[self randomDataOfLength:100 * 1024] forKey:[self keyAt:i]];
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { XCTAssertNotNil([cache objectForKey:[self keyAt:i]]); }
        [runs addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"read_hit_100KB" value:HJMedian(runs) unit:@"us/op"];
}

- (void)testB03_Write100KB {
    NSMutableArray *runs = [NSMutableArray array];
    NSData *value = [self randomDataOfLength:100 * 1024];
    for (int r = 0; r < kReps; r++) {
        HJDiskCache *cache = [self dataCacheNamed:[NSString stringWithFormat:@"b03-%d", r]];
        const int n = 200;
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { [cache setObject:value forKey:[self keyAt:i]]; }
        [runs addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"write_100KB" value:HJMedian(runs) unit:@"us/op"];
}

- (void)testB04_ParallelReads100KB {
    HJDiskCache *cache = [self dataCacheNamed:@"b04"];
    const int n = 200;
    for (int i = 0; i < n; i++) [cache setObject:[self randomDataOfLength:100 * 1024] forKey:[self keyAt:i]];
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        CFTimeInterval t = CACurrentMediaTime();
        dispatch_apply(8 * n, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
            @autoreleasepool { (void)[cache objectForKey:[self keyAt:(int)(i % n)]]; }
        });
        [runs addObject:@((CACurrentMediaTime() - t) * 1000)];
    }
    [self report:@"parallel_reads_1600x100KB_total" value:HJMedian(runs) unit:@"ms"];
}

- (void)testB05_ReadLatencyDuring64MBWrite {
    HJDiskCache *cache = [self dataCacheNamed:@"b05"];
    [cache setObject:[self randomDataOfLength:4096] forKey:@"small"];
    NSData *big = [self randomDataOfLength:64 * 1024 * 1024];
    NSMutableArray *p50s = [NSMutableArray array], *p99s = [NSMutableArray array], *maxs = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        __block atomic_bool writing = true;
        dispatch_semaphore_t started = dispatch_semaphore_create(0), finished = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            dispatch_semaphore_signal(started);
            [cache setObject:big forKey:@"big"];
            atomic_store(&writing, false);
            dispatch_semaphore_signal(finished);
        });
        dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);
        NSMutableArray *lat = [NSMutableArray array];
        while (atomic_load(&writing)) {
            CFTimeInterval t = CACurrentMediaTime();
            @autoreleasepool { (void)[cache objectForKey:@"small"]; }
            [lat addObject:@((CACurrentMediaTime() - t) * 1000)];
        }
        dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
        [p50s addObject:@(HJPercentile(lat, 0.5))];
        [p99s addObject:@(HJPercentile(lat, 0.99))];
        [maxs addObject:@(HJPercentile(lat, 1.0))];
    }
    [self report:@"read_during_64MB_write_p50" value:HJMedian(p50s) unit:@"ms"];
    [self report:@"read_during_64MB_write_p99" value:HJMedian(p99s) unit:@"ms"];
    [self report:@"read_during_64MB_write_max" value:HJMedian(maxs) unit:@"ms"];
}

- (void)testB06_LargeRead20MB {
    HJDiskCache *cache = [self dataCacheNamed:@"b06"];
    [cache setObject:[self randomDataOfLength:20 * 1024 * 1024] forKey:@"big"];
    NSMutableArray *times = [NSMutableArray array], *mems = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        __block CFTimeInterval elapsed = 0;
        double mb = [self peakMBDuring:^{
            CFTimeInterval t = CACurrentMediaTime();
            NSData *d = (NSData *)[cache objectForKey:@"big"];
            elapsed = CACurrentMediaTime() - t;
            XCTAssertEqual(d.length, (NSUInteger)20 * 1024 * 1024);
        }];
        [times addObject:@(elapsed * 1000)];
        [mems addObject:@(mb)];
    }
    [self report:@"read_20MB_object_time" value:HJMedian(times) unit:@"ms"];
    [self report:@"read_20MB_object_peak_mem" value:HJMedian(mems) unit:@"MB"];
}

#pragma mark - Image / video extended data

- (void)testB07_GetImageDataFor5MBImage {
    HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:@"b07"]];
    NSData *file = [self randomDataOfLength:5 * 1024 * 1024];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    [HJDiskCache setExtendedData:[NSKeyedArchiver archivedDataWithRootObject:[@"original" dataUsingEncoding:NSUTF8StringEncoding]] toObject:file];
#pragma clang diagnostic pop
    [cache.diskCache setObject:file forKey:@"img"];
    NSMutableArray *times = [NSMutableArray array], *mems = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        __block CFTimeInterval elapsed = 0;
        double mb = [self peakMBDuring:^{
            CFTimeInterval t = CACurrentMediaTime();
            XCTAssertNotNil([cache getImageDataForKey:@"img"]);
            elapsed = CACurrentMediaTime() - t;
        }];
        [times addObject:@(elapsed * 1000)];
        [mems addObject:@(mb)];
    }
    [self report:@"getImageData_5MB_time" value:HJMedian(times) unit:@"ms"];
    [self report:@"getImageData_5MB_peak_mem" value:HJMedian(mems) unit:@"MB"];
}

- (void)testB08_VideoStoreAndGetVideoData100MB {
    NSString *source = [self pathNamed:@"source.mp4"];
    [[self randomDataOfLength:100 * 1024 * 1024] writeToFile:source atomically:YES];
    NSData *meta = [@"meta" dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableArray *storeTimes = [NSMutableArray array], *storeMems = [NSMutableArray array];
    NSMutableArray *getTimes = [NSMutableArray array], *getMems = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        HJVideoCache *cache = [[HJVideoCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"b08-%d", r]]];
        __block CFTimeInterval elapsed = 0;
        double mb = [self peakMBDuring:^{
            dispatch_semaphore_t stored = dispatch_semaphore_create(0);
            CFTimeInterval t = CACurrentMediaTime();
            [cache setVideoWithPath:source videoData:meta forKey:@"clip" withType:HJCachesTypeDisk withBlock:^{ dispatch_semaphore_signal(stored); }];
            dispatch_semaphore_wait(stored, DISPATCH_TIME_FOREVER);
            elapsed = CACurrentMediaTime() - t;
        }];
        [storeTimes addObject:@(elapsed * 1000)];
        [storeMems addObject:@(mb)];

        mb = [self peakMBDuring:^{
            CFTimeInterval t = CACurrentMediaTime();
            XCTAssertEqualObjects([cache getVideoDataForKey:@"clip"], meta);
            elapsed = CACurrentMediaTime() - t;
        }];
        [getTimes addObject:@(elapsed * 1000)];
        [getMems addObject:@(mb)];
        [cache removeAllVideos];
    }
    [self report:@"setVideoWithPath_100MB_time" value:HJMedian(storeTimes) unit:@"ms"];
    [self report:@"setVideoWithPath_100MB_peak_mem" value:HJMedian(storeMems) unit:@"MB"];
    [self report:@"getVideoData_100MB_time" value:HJMedian(getTimes) unit:@"ms"];
    [self report:@"getVideoData_100MB_peak_mem" value:HJMedian(getMems) unit:@"MB"];
}

#pragma mark - Removal, trim, totals, flush

- (void)testB09_Remove1000WhileReading {
    NSMutableArray *totals = [NSMutableArray array], *p99s = [NSMutableArray array], *maxs = [NSMutableArray array];
    NSData *value = [self randomDataOfLength:30 * 1024];
    for (int r = 0; r < kReps; r++) {
        HJDiskCache *cache = [self dataCacheNamed:[NSString stringWithFormat:@"b09-%d", r]];
        for (int i = 0; i < 1000; i++) [cache setObject:value forKey:[self keyAt:i]];
        [cache setObject:[self randomDataOfLength:4096] forKey:@"hot"];
        __block atomic_bool removing = true;
        __block CFTimeInterval total = 0;
        dispatch_semaphore_t started = dispatch_semaphore_create(0), finished = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            dispatch_semaphore_signal(started);
            CFTimeInterval t = CACurrentMediaTime();
            for (int i = 0; i < 1000; i++) [cache removeObjectForKey:[self keyAt:i]];
            total = CACurrentMediaTime() - t;
            atomic_store(&removing, false);
            dispatch_semaphore_signal(finished);
        });
        dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);
        NSMutableArray *lat = [NSMutableArray array];
        while (atomic_load(&removing)) {
            CFTimeInterval t = CACurrentMediaTime();
            @autoreleasepool { (void)[cache objectForKey:@"hot"]; }
            [lat addObject:@((CACurrentMediaTime() - t) * 1000)];
        }
        dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
        [totals addObject:@(total * 1000)];
        [p99s addObject:@(HJPercentile(lat, 0.99))];
        [maxs addObject:@(HJPercentile(lat, 1.0))];
    }
    [self report:@"remove_1000_total" value:HJMedian(totals) unit:@"ms"];
    [self report:@"read_during_remove_p99" value:HJMedian(p99s) unit:@"ms"];
    [self report:@"read_during_remove_max" value:HJMedian(maxs) unit:@"ms"];
}

- (HJDiskCache *)cacheWith10kEntries:(NSString *)name {
    HJDiskCache *cache = [self dataCacheNamed:name];
    NSData *value = [self randomDataOfLength:512];
    for (int i = 0; i < 10000; i++) @autoreleasepool { [cache setObject:value forKey:[self keyAt:i]]; }
    return cache;
}

- (void)testB10_TrimAndTotalCostOn10kEntries {
    NSMutableArray *trims = [NSMutableArray array], *costs = [NSMutableArray array];
    for (int r = 0; r < 3; r++) {
        HJDiskCache *cache = [self cacheWith10kEntries:[NSString stringWithFormat:@"b10-%d", r]];
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < 1000; i++) (void)[cache totalCost];
        [costs addObject:@((CACurrentMediaTime() - t) / 1000 * 1e6)];

        t = CACurrentMediaTime();
        [cache trimToCost:512 * 5000]; // removes half
        [trims addObject:@((CACurrentMediaTime() - t) * 1000)];
        XCTAssertEqual([cache totalCount], 5000);
    }
    [self report:@"totalCost_10k_entries" value:HJMedian(costs) unit:@"us/call"];
    [self report:@"trim_10k_to_5k" value:HJMedian(trims) unit:@"ms"];
}

- (void)testB11_ManifestFlushWith10kEntries {
    HJDiskCache *cache = [self cacheWith10kEntries:@"b11"];
    [cache setObject:[self randomDataOfLength:4096] forKey:@"hot"];
    SEL flush = NSSelectorFromString(@"_appDidEnterBackground"); // flushes the manifest in both versions
    XCTAssertTrue([cache respondsToSelector:flush]);
    NSMutableArray *flushTimes = [NSMutableArray array], *maxs = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        [cache setObject:[self randomDataOfLength:16] forKey:@"dirty"]; // make the manifest dirty
        __block atomic_bool flushing = true;
        __block CFTimeInterval elapsed = 0;
        dispatch_semaphore_t started = dispatch_semaphore_create(0), finished = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            dispatch_semaphore_signal(started);
            CFTimeInterval t = CACurrentMediaTime();
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [cache performSelector:flush];
#pragma clang diagnostic pop
            elapsed = CACurrentMediaTime() - t;
            atomic_store(&flushing, false);
            dispatch_semaphore_signal(finished);
        });
        dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);
        NSMutableArray *lat = [NSMutableArray array];
        while (atomic_load(&flushing)) {
            CFTimeInterval t = CACurrentMediaTime();
            @autoreleasepool { (void)[cache objectForKey:@"hot"]; }
            [lat addObject:@((CACurrentMediaTime() - t) * 1000)];
        }
        dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
        [flushTimes addObject:@(elapsed * 1000)];
        [maxs addObject:@(HJPercentile(lat, 1.0))];
    }
    [self report:@"flush_10k_manifest_time" value:HJMedian(flushTimes) unit:@"ms"];
    [self report:@"read_during_flush_max" value:HJMedian(maxs) unit:@"ms"];
}

#pragma mark - Decoding

- (NSData *)jpegOfSize:(CGSize)size {
    UIImage *image = [self noiseImageWithSize:size];
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("public.jpeg"), 1, NULL);
    CGImageDestinationAddImage(dest, image.CGImage, (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @0.8});
    CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return data;
}

- (void)decodeBenchWithMaxPixelSize:(CGFloat)maxPixelSize name:(NSString *)name jpeg:(NSData *)jpeg {
    HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:name]];
    if (maxPixelSize > 0) {
        if (![cache respondsToSelector:NSSelectorFromString(@"setMaxPixelSize:")]) {
            NSLog(@"BENCH|%@|n/a|-", name);
            printf("BENCH|%s|n/a|-\n", name.UTF8String);
            return;
        }
        [cache setValue:@(maxPixelSize) forKey:@"maxPixelSize"];
    }
    [cache.diskCache setObject:jpeg forKey:@"photo"];
    NSMutableArray *times = [NSMutableArray array], *mems = [NSMutableArray array], *draws = [NSMutableArray array];
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    for (int r = 0; r < kReps; r++) {
        __block CFTimeInterval elapsed = 0;
        __block UIImage *image = nil;
        double mb = [self peakMBDuring:^{
            CFTimeInterval t = CACurrentMediaTime();
            image = [cache getImageForKey:@"photo" withType:HJCachesTypeDisk];
            elapsed = CACurrentMediaTime() - t;
        }];
        XCTAssertNotNil(image);
        // first draw of the result (a display sized RGB bitmap): what is left to do on the main thread
        CGContextRef context = CGBitmapContextCreate(NULL, 1000, 750, 8, 0, space, kCGBitmapByteOrder32Host | (CGBitmapInfo)kCGImageAlphaPremultipliedFirst);
        CFTimeInterval t = CACurrentMediaTime();
        CGContextDrawImage(context, CGRectMake(0, 0, 1000, 750), image.CGImage);
        [draws addObject:@((CACurrentMediaTime() - t) * 1000)];
        CGContextRelease(context);
        image = nil;
        [times addObject:@(elapsed * 1000)];
        [mems addObject:@(mb)];
    }
    CGColorSpaceRelease(space);
    [self report:[name stringByAppendingString:@"_time"] value:HJMedian(times) unit:@"ms"];
    [self report:[name stringByAppendingString:@"_peak_mem"] value:HJMedian(mems) unit:@"MB"];
    [self report:[name stringByAppendingString:@"_first_draw"] value:HJMedian(draws) unit:@"ms"];
}

- (void)testB12_Decode4000x3000 {
    NSData *jpeg = [self jpegOfSize:CGSizeMake(4000, 3000)];
    [self decodeBenchWithMaxPixelSize:0 name:@"decode_4000x3000_full" jpeg:jpeg];
    [self decodeBenchWithMaxPixelSize:400 name:@"decode_4000x3000_max400" jpeg:jpeg];
}

- (void)testB13_FileNameHashing {
    HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:@"b13"]];
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < 20000; i++) @autoreleasepool { (void)[cache getFileNameForKey:[self keyAt:i]]; }
        [runs addObject:@((CACurrentMediaTime() - t) / 20000 * 1e6)];
    }
    [self report:@"sha256_filename" value:HJMedian(runs) unit:@"us/op"];
}

#pragma mark - HJKVStorage by type

/// Storage type 1 changed from Inline to SQLite in 3.0. Rejection of type 3
/// alone cannot distinguish older Inline-only storage from 3.0.
- (NSUInteger)rawTypeFor:(NSString *)label {
    if ([label isEqualToString:@"file"]) return 0;
    if ([label isEqualToString:@"mixed"]) return 2;

    NSString *path = [self pathNamed:@"kv-version-probe"];
    HJKVStorage *mixed = [[HJKVStorage alloc] initWithPath:path type:(HJKVStorageType)2];
    if (!mixed) {
        XCTFail(@"Cannot initialize Mixed storage for benchmark version detection");
        return NSNotFound;
    }
    NSString *version = [NSString stringWithContentsOfFile:[path stringByAppendingPathComponent:@"version"]
                                                  encoding:NSUTF8StringEncoding error:nil];
    BOOL sqlite = [label isEqualToString:@"sqlite"];
    BOOL inlineStorage = [label isEqualToString:@"inline"];
    if (!sqlite && !inlineStorage) return NSNotFound;

    if ([version isEqualToString:@"3"]) return sqlite ? 1 : NSNotFound;

    // Some earlier revisions exposed a separate SQLite mode at raw value 3.
    // Probe it independently, without reusing the Mixed store's directory.
    BOOL has3 = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"kv-type3-probe"] type:(HJKVStorageType)3] != nil;
    if (has3) return sqlite ? 3 : 1;
    if ([version isEqualToString:@"2"]) return inlineStorage ? 1 : NSNotFound;

    XCTFail(@"Unknown storage version %@; cannot label %@ benchmark safely", version, label);
    return NSNotFound;
}

- (void)reportNA:(NSString *)name {
    NSLog(@"BENCH|%@|n/a|-", name);
    printf("BENCH|%s|n/a|-\n", name.UTF8String);
}

/// Write / read / LRU trim / totals of one storage type, on the storage layer directly (no archiving).
/// Filenames as HJDiskCache gives them: File always, Mixed above 20KB, the others never.
- (void)kvBenchLabel:(NSString *)label {
    NSArray<NSString *> *names = @[@"write_4KB", @"read_4KB", @"write_100KB", @"read_100KB", @"read_100KB_peak_mem",
                                   @"parallel_read_4KB", @"count_size_10k", @"trim_10k_to_5k"];
    NSString *(^name)(NSString *) = ^(NSString *n) { return [NSString stringWithFormat:@"kv_%@_%@", label, n]; };
    NSUInteger raw = [self rawTypeFor:label];
    if (raw == NSNotFound) {
        for (NSString *n in names) [self reportNA:name(n)];
        return;
    }
    HJKVStorageType type = (HJKVStorageType)raw;
    NSString *(^filename)(int, NSUInteger) = ^NSString *(int i, NSUInteger length) {
        BOOL named = [label isEqualToString:@"file"] || ([label isEqualToString:@"mixed"] && length > 20 * 1024);
        return named ? [NSString stringWithFormat:@"f%d.bin", i] : nil;
    };
    NSData *small = [self randomDataOfLength:4096], *large = [self randomDataOfLength:100 * 1024];
    NSMutableArray *ws = [NSMutableArray array], *rs = [NSMutableArray array], *wl = [NSMutableArray array],
                   *rl = [NSMutableArray array], *mem = [NSMutableArray array], *pr = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"kv-%@-%d", label, r]] type:type];
        const int ns = 500, nl = 200;
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < ns; i++) @autoreleasepool { [kv saveItemWithKey:[self keyAt:i] value:small filename:filename(i, small.length) extendedData:nil]; }
        [ws addObject:@((CACurrentMediaTime() - t) / ns * 1e6)];
        t = CACurrentMediaTime();
        for (int i = 0; i < ns; i++) @autoreleasepool { XCTAssertNotNil([kv getItemValueForKey:[self keyAt:i]]); }
        [rs addObject:@((CACurrentMediaTime() - t) / ns * 1e6)];
        // 8 threads, 4000 reads in all
        t = CACurrentMediaTime();
        dispatch_apply(8, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t w) {
            for (int i = 0; i < ns; i++) @autoreleasepool { (void)[kv getItemValueForKey:[self keyAt:(i + (int)w * 61) % ns]]; }
        });
        [pr addObject:@((CACurrentMediaTime() - t) * 1000)];

        t = CACurrentMediaTime();
        for (int i = 0; i < nl; i++) @autoreleasepool { [kv saveItemWithKey:[self keyAt:10000 + i] value:large filename:filename(10000 + i, large.length) extendedData:nil]; }
        [wl addObject:@((CACurrentMediaTime() - t) / nl * 1e6)];
        __block CFTimeInterval elapsed = 0;
        double mb = [self peakMBDuring:^{
            CFTimeInterval t0 = CACurrentMediaTime();
            for (int i = 0; i < nl; i++) @autoreleasepool { XCTAssertNotNil([kv getItemValueForKey:[self keyAt:10000 + i]]); }
            elapsed = CACurrentMediaTime() - t0;
        }];
        [rl addObject:@(elapsed / nl * 1e6)];
        [mem addObject:@(mb)];
        [kv flushManifest];
    }
    [self report:name(@"write_4KB") value:HJMedian(ws) unit:@"us/op"];
    [self report:name(@"read_4KB") value:HJMedian(rs) unit:@"us/op"];
    [self report:name(@"parallel_read_4KB") value:HJMedian(pr) unit:@"ms/4000"];
    [self report:name(@"write_100KB") value:HJMedian(wl) unit:@"us/op"];
    [self report:name(@"read_100KB") value:HJMedian(rl) unit:@"us/op"];
    [self report:name(@"read_100KB_peak_mem") value:HJMedian(mem) unit:@"MB"];

    NSMutableArray *totals = [NSMutableArray array], *trims = [NSMutableArray array];
    NSData *tiny = [self randomDataOfLength:512];
    for (int r = 0; r < 3; r++) {
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"kv10k-%@-%d", label, r]] type:type];
        for (int i = 0; i < 10000; i++) @autoreleasepool { [kv saveItemWithKey:[self keyAt:i] value:tiny filename:filename(i, tiny.length) extendedData:nil]; }
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < 100; i++) { (void)[kv getItemsCount]; (void)[kv getItemsSize]; }
        [totals addObject:@((CACurrentMediaTime() - t) / 100 * 1e6)];
        t = CACurrentMediaTime();
        [kv removeItemsToFitSize:512 * 5000];
        [trims addObject:@((CACurrentMediaTime() - t) * 1000)];
        XCTAssertEqual([kv getItemsCount], 5000);
    }
    [self report:name(@"count_size_10k") value:HJMedian(totals) unit:@"us/call"];
    [self report:name(@"trim_10k_to_5k") value:HJMedian(trims) unit:@"ms"];
}

- (void)testB18_ImageGetPath {
    HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:@"b18"]];
    const int n = 200;
    NSData *value = [self randomDataOfLength:100 * 1024];
    for (int i = 0; i < n; i++) [cache.diskCache setObject:value forKey:[self keyAt:i]];
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        CFTimeInterval t = CACurrentMediaTime();
        for (int k = 0; k < 10; k++) {
            for (int i = 0; i < n; i++) @autoreleasepool { XCTAssertNotNil([cache getPathForKey:[self keyAt:i]]); }
        }
        [runs addObject:@((CACurrentMediaTime() - t) / (n * 10) * 1e6)];
    }
    [self report:@"image_get_path" value:HJMedian(runs) unit:@"us/op"];
}

/// HJImageCache / HJResourceCache image gets: memory hit, disk hit that fills memory, memory-only set, and 4 threads
/// mixing disk-hit gets and sets of 64 keys (the paths of the memory fill guard).
- (void)testB20_ImageGetsAndFills {
    HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:@"b20"]];
#if HJ_BENCH_HAS_RESOURCE_CACHE
    HJResourceCache *res = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"b20r"]];
#endif
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(64, 64)];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *c) {
        [[UIColor orangeColor] setFill]; [c fillRect:CGRectMake(0, 0, 64, 64)];
    }];
    const int n = 64;
    for (int i = 0; i < n; i++) {
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [cache setImage:image imageData:nil forKey:[self keyAt:i] withType:HJCachesTypeAll withBlock:^{ dispatch_semaphore_signal(done); }];
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
#if HJ_BENCH_HAS_RESOURCE_CACHE
        [res setImage:image forKey:[self keyAt:i]];
#endif
    }
#if HJ_BENCH_HAS_RESOURCE_CACHE
    [res removeAllResourcesOfType:@"none"]; // behind the queued image writes of res
#endif
    NSMutableArray *memHits = [NSMutableArray array], *diskHits = [NSMutableArray array], *sets = [NSMutableArray array];
    NSMutableArray *resMem = [NSMutableArray array], *resDisk = [NSMutableArray array], *mixed = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        CFTimeInterval t = CACurrentMediaTime();
        for (int k = 0; k < 50; k++) for (int i = 0; i < n; i++) @autoreleasepool { [cache getImageForKey:[self keyAt:i]]; }
        [memHits addObject:@((CACurrentMediaTime() - t) / (n * 50) * 1e6)];
        double disk = 0;
        for (int k = 0; k < 5; k++) {
            [cache.memoryCache removeAllObjects];
            t = CACurrentMediaTime();
            for (int i = 0; i < n; i++) @autoreleasepool { [cache getImageForKey:[self keyAt:i]]; }
            disk += CACurrentMediaTime() - t;
        }
        [diskHits addObject:@(disk / (n * 5) * 1e6)];
        t = CACurrentMediaTime();
        for (int k = 0; k < 50; k++) for (int i = 0; i < n; i++) {
            [cache setImage:image imageData:nil forKey:[self keyAt:i] withType:HJCachesTypeMemory withBlock:nil];
        }
        [sets addObject:@((CACurrentMediaTime() - t) / (n * 50) * 1e6)];
#if HJ_BENCH_HAS_RESOURCE_CACHE
        t = CACurrentMediaTime();
        for (int k = 0; k < 50; k++) for (int i = 0; i < n; i++) @autoreleasepool { [res imageForKey:[self keyAt:i]]; }
        [resMem addObject:@((CACurrentMediaTime() - t) / (n * 50) * 1e6)];
        disk = 0;
        for (int k = 0; k < 5; k++) {
            [res.imageMemoryCache removeAllObjects];
            t = CACurrentMediaTime();
            for (int i = 0; i < n; i++) @autoreleasepool { [res imageForKey:[self keyAt:i]]; }
            disk += CACurrentMediaTime() - t;
        }
        [resDisk addObject:@(disk / (n * 5) * 1e6)];
#endif
        t = CACurrentMediaTime();
        dispatch_apply(4, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t w) {
            for (int k = 0; k < 400; k++) @autoreleasepool {
                NSString *key = [self keyAt:(int)((k * 7 + w * 13) % n)];
                if (k % 4 == 0) [cache.memoryCache removeObjectForKey:key];
                if (k % 8 == 1) [cache setImage:image imageData:nil forKey:key withType:HJCachesTypeMemory withBlock:nil];
                else [cache getImageForKey:key];
            }
        });
        [mixed addObject:@((CACurrentMediaTime() - t) * 1e3)];
    }
    [self report:@"image_get_memory_hit" value:HJMedian(memHits) unit:@"us/op"];
    [self report:@"image_get_disk_hit_fill_64px" value:HJMedian(diskHits) unit:@"us/op"];
    [self report:@"image_set_memory" value:HJMedian(sets) unit:@"us/op"];
#if HJ_BENCH_HAS_RESOURCE_CACHE
    [self report:@"res_image_memory_hit" value:HJMedian(resMem) unit:@"us/op"];
    [self report:@"res_image_disk_hit_fill_64px" value:HJMedian(resDisk) unit:@"us/op"];
#else
    [self reportNA:@"res_image_memory_hit"];
    [self reportNA:@"res_image_disk_hit_fill_64px"];
#endif
    [self report:@"image_concurrent_gets_sets_4x400_total" value:HJMedian(mixed) unit:@"ms"];
}

/// Opening a storage that holds 10k entries of 4KB (in the database), then its first totals (count, size).
- (void)testB19_Open10kEntries {
    NSString *path = [self pathNamed:@"b19"];
    NSData *value = [self randomDataOfLength:4096];
    @autoreleasepool {
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
        for (int i = 0; i < 10000; i++) @autoreleasepool { [kv saveItemWithKey:[self keyAt:i] value:value]; }
    }
    NSMutableArray *opens = [NSMutableArray array], *totals = [NSMutableArray array], *reads = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) @autoreleasepool {
        CFTimeInterval t = CACurrentMediaTime();
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
        [opens addObject:@((CACurrentMediaTime() - t) * 1e3)];
        t = CACurrentMediaTime();
        XCTAssertNotNil([kv getItemValueForKey:[self keyAt:r * 100]]);
        [reads addObject:@((CACurrentMediaTime() - t) * 1e3)];
        t = CACurrentMediaTime();
        XCTAssertEqual([kv getItemsCount], 10000);
        [totals addObject:@((CACurrentMediaTime() - t) * 1e3)];
    }
    [self report:@"kv_open_10k" value:HJMedian(opens) unit:@"ms"];
    [self report:@"kv_open_10k_first_read" value:HJMedian(reads) unit:@"ms"];
    [self report:@"kv_open_10k_first_totals" value:HJMedian(totals) unit:@"ms"];
}

- (void)testB14_KVStorageInline {
    [self kvBenchLabel:@"inline"];
}

- (void)testB15_KVStorageMixed {
    [self kvBenchLabel:@"mixed"];
}

- (void)testB16_KVStorageSQLite {
    [self kvBenchLabel:@"sqlite"];
}

- (void)testB17_KVStorageFile {
    [self kvBenchLabel:@"file"];
}

#pragma mark - Image, video and resource caches (2026-12 optimizations)

- (BOOL)waitFor:(dispatch_group_t)group timeout:(NSTimeInterval)timeout {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (dispatch_group_wait(group, DISPATCH_TIME_NOW) != 0) {
        if ([end timeIntervalSinceNow] < 0) return NO;
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
    }
    return YES;
}

- (unsigned long long)sizeOfDirectory:(NSString *)path {
    unsigned long long total = 0;
    NSDirectoryEnumerator *e = [[NSFileManager defaultManager] enumeratorAtPath:path];
    for (NSString *file in e) total += [e.fileAttributes[NSFileSize] unsignedLongLongValue];
    return total;
}

/// 32 async gets at once of 32 different 4000x3000 JPEGs (disk only): peak memory and time until the last one.
- (void)testB21_ConcurrentLargeGets {
    NSData *jpeg = [self jpegOfSize:CGSizeMake(4000, 3000)];
    HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:@"b21"]];
    const int n = 32;
    for (int i = 0; i < n; i++) [cache.diskCache setObject:jpeg forKey:[self keyAt:i]];
    NSMutableArray *times = [NSMutableArray array], *mems = [NSMutableArray array];
    for (int r = 0; r < 3; r++) {
        __block CFTimeInterval elapsed = 0;
        double mb = [self peakMBDuring:^{
            dispatch_group_t group = dispatch_group_create();
            CFTimeInterval t = CACurrentMediaTime();
            for (int i = 0; i < n; i++) {
                dispatch_group_enter(group);
                [cache getImageForKey:[self keyAt:i] withType:HJCachesTypeDisk withBlock:^(UIImage *image, HJCachesType type) {
                    XCTAssertNotNil(image);
                    dispatch_group_leave(group);
                }];
            }
            XCTAssertTrue([self waitFor:group timeout:120]);
            elapsed = CACurrentMediaTime() - t;
        }];
        [times addObject:@(elapsed * 1000)];
        [mems addObject:@(mb)];
    }
    [self report:@"image_32_concurrent_4000x3000_gets_time" value:HJMedian(times) unit:@"ms"];
    [self report:@"image_32_concurrent_4000x3000_gets_peak_mem" value:HJMedian(mems) unit:@"MB"];
}

/// 64 async gets at once of one 1000x1000 JPEG (disk only): decodes and time until the last one.
- (void)testB22_SameKeyConcurrentGets {
    HJCountingImageCache *cache = [[HJCountingImageCache alloc] initWithPath:[self pathNamed:@"b22"]];
    [cache.diskCache setObject:[self jpegOfSize:CGSizeMake(1000, 1000)] forKey:@"k"];
    NSMutableArray *times = [NSMutableArray array], *decodes = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        NSInteger before = cache.decodes;
        dispatch_group_t group = dispatch_group_create();
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < 64; i++) {
            dispatch_group_enter(group);
            [cache getImageForKey:@"k" withType:HJCachesTypeDisk withBlock:^(UIImage *image, HJCachesType type) {
                dispatch_group_leave(group);
            }];
        }
        XCTAssertTrue([self waitFor:group timeout:60]);
        [times addObject:@((CACurrentMediaTime() - t) * 1000)];
        [decodes addObject:@(cache.decodes - before)];
    }
    [self report:@"image_64_same_key_gets_time" value:HJMedian(times) unit:@"ms"];
    [self report:@"image_64_same_key_gets_decodes" value:HJMedian(decodes) unit:@"count"];
}

/// 1000 memory writes of distinct 512x512 bitmaps (1MB each), default limits: footprint after, share still in memory.
/// Memory held: the memory cache's own count of bytes (totalCost, what costLimit acts on), after its trims are done.
/// The process footprint (reported before 2026-12-10) did not count these CGImages at all (5-8MB on an iPhone 17 Pro
/// and on the simulator with 256MB of bitmaps cached), whatever their pixels.
- (void)testB23_SustainedMemoryWrites {
    NSMutableArray *mems = [NSMutableArray array], *hits = [NSMutableArray array];
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    for (int r = 0; r < 3; r++) @autoreleasepool {
        HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"b23-%d", r]]];
        const int n = 1000;
        for (int i = 0; i < n; i++) @autoreleasepool {
            CGContextRef c = CGBitmapContextCreate(NULL, 512, 512, 8, 0, space, kCGBitmapByteOrder32Host | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst);
            arc4random_buf(CGBitmapContextGetData(c), CGBitmapContextGetBytesPerRow(c) * 512);
            CGImageRef cg = CGBitmapContextCreateImage(c);
            CGContextRelease(c);
            [cache setImage:[UIImage imageWithCGImage:cg] imageData:nil forKey:[self keyAt:i] withType:HJCachesTypeMemory withBlock:nil];
            CGImageRelease(cg);
        }
        // a write over the limit trims on the memory cache's queue: wait until it is done
        NSUInteger limit = cache.memoryCache.costLimit;
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:5];
        while (cache.memoryCache.totalCost > limit && [end timeIntervalSinceNow] > 0) usleep(1000);
        int contained = 0;
        for (int i = 0; i < n; i++) if ([cache.memoryCache containsObjectForKey:[self keyAt:i]]) contained++;
        [mems addObject:@(cache.memoryCache.totalCost / 1048576.0)];
        [hits addObject:@(contained * 100.0 / n)];
        [cache.memoryCache removeAllObjects];
    }
    CGColorSpaceRelease(space);
    [self report:@"image_1000x512px_memory_writes_cached" value:HJMedian(mems) unit:@"MB"];
    [self report:@"image_1000x512px_memory_writes_kept" value:HJMedian(hits) unit:@"%"];
}

/// Disk writes of a 2000x1500 photo, with its JPEG data and without: time to the completion block, bytes on disk.
- (void)testB24_SetImageWithAndWithoutImageData {
    NSData *jpeg = [self jpegOfSize:CGSizeMake(2000, 1500)];
    UIImage *image = [UIImage imageWithData:jpeg];
    image = [UIImage imageWithCGImage:image.CGImage]; // decoded once, as a caller would have it
    for (NSNumber *withData in @[@YES, @NO]) {
        NSMutableArray *times = [NSMutableArray array], *sizes = [NSMutableArray array];
        for (int r = 0; r < kReps; r++) {
            NSString *path = [self pathNamed:[NSString stringWithFormat:@"b24-%@-%d", withData, r]];
            HJImageCache *cache = [[HJImageCache alloc] initWithPath:path];
            dispatch_group_t group = dispatch_group_create();
            dispatch_group_enter(group);
            CFTimeInterval t = CACurrentMediaTime();
            [cache setImage:image imageData:(withData.boolValue ? jpeg : nil) forKey:@"photo" withType:HJCachesTypeDisk withBlock:^{
                dispatch_group_leave(group);
            }];
            XCTAssertTrue([self waitFor:group timeout:30]);
            [times addObject:@((CACurrentMediaTime() - t) * 1000)];
            [sizes addObject:@([self sizeOfDirectory:path] / 1024.0)];
        }
        NSString *name = withData.boolValue ? @"image_set_with_data_2000x1500" : @"image_set_without_data_2000x1500";
        [self report:[name stringByAppendingString:@"_time"] value:HJMedian(times) unit:@"ms"];
        [self report:[name stringByAppendingString:@"_disk"] value:HJMedian(sizes) unit:@"KB"];
    }
}

/// HJResourceCache: a removal called on the main thread right after 10 setImage: of 2000x2000 photos.
- (void)testB25_RemoveBehindQueuedImageWrites {
#if HJ_BENCH_HAS_RESOURCE_CACHE
    NSMutableArray *latencies = [NSMutableArray array];
    UIImage *photo = [self noiseImageWithSize:CGSizeMake(2000, 2000)];
    for (int r = 0; r < kReps; r++) {
        HJResourceCache *res = [[HJResourceCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"b25-%d", r]]];
        [res setData:[self randomDataOfLength:1000] forKey:@"warm" type:nil mimeType:nil extendedData:nil completion:nil];
        [res removeResourceForKey:@"none" type:nil]; // the buckets are open
        for (int i = 0; i < 10; i++) [res setImage:photo forKey:[self keyAt:i]];
        CFTimeInterval t = CACurrentMediaTime();
        [res removeResourceForKey:@"warm" type:nil];
        [latencies addObject:@((CACurrentMediaTime() - t) * 1000)];
        [res removeAllResourcesOfType:@"none"];
        NSDate *end = [NSDate dateWithTimeIntervalSinceNow:30]; // the images reach the disk before the next round
        while ([end timeIntervalSinceNow] > 0 && ![res containsResourceForKey:[self keyAt:9] type:@"image"]) usleep(10000);
        usleep(300000);
    }
    [self report:@"res_remove_behind_10_image_writes" value:HJMedian(latencies) unit:@"ms"];
#else
    [self reportNA:@"res_remove_behind_10_image_writes"];
#endif
}

- (NSURL *)videoOfWidth:(int)width height:(int)height seconds:(int)seconds name:(NSString *)name {
    NSURL *url = [NSURL fileURLWithPath:[self pathNamed:name]];
    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:url fileType:AVFileTypeMPEG4 error:nil];
    NSDictionary *settings = @{AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(width), AVVideoHeightKey: @(height)};
    AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];
    NSDictionary *attributes = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                                 (id)kCVPixelBufferWidthKey: @(width), (id)kCVPixelBufferHeightKey: @(height)};
    AVAssetWriterInputPixelBufferAdaptor *adaptor =
        [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input sourcePixelBufferAttributes:attributes];
    if (!writer || ![writer canAddInput:input]) return nil;
    [writer addInput:input];
    if (![writer startWriting]) return nil;
    [writer startSessionAtSourceTime:kCMTimeZero];
    const int fps = 10;
    for (int i = 0; i < fps * seconds; i++) {
        while (!input.readyForMoreMediaData) [NSThread sleepForTimeInterval:0.005];
        CVPixelBufferRef buffer = NULL;
        if (CVPixelBufferPoolCreatePixelBuffer(NULL, adaptor.pixelBufferPool, &buffer) != kCVReturnSuccess) return nil;
        CVPixelBufferLockBaseAddress(buffer, 0);
        uint8_t *base = CVPixelBufferGetBaseAddress(buffer);
        size_t bytes = CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer);
        for (size_t k = 0; k < bytes; k += 64) base[k] = (uint8_t)(k * 31 + i * 7);
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        [adaptor appendPixelBuffer:buffer withPresentationTime:CMTimeMake(i, fps)];
        CVPixelBufferRelease(buffer);
    }
    [input markAsFinished];
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(finished); }];
    dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC));
    return writer.status == AVAssetWriterStatusCompleted ? url : nil;
}

/// First frame of a 4K (3840x2160) video: full size (the existing method), and fitted to 400x400 (new method).
- (void)testB26_VideoThumbnail4K {
    NSURL *video = [self videoOfWidth:3840 height:2160 seconds:2 name:@"b26.mp4"];
    if (!video) { [self reportNA:@"video_thumb_4k_full_time"]; return; }
    SEL sized = NSSelectorFromString(@"getImageForVideo:maximumSize:");
    for (int mode = 0; mode < 2; mode++) {
        NSString *name = mode == 0 ? @"video_thumb_4k_full" : @"video_thumb_4k_max400";
        if (mode == 1 && ![HJVideoCache respondsToSelector:sized]) {
            [self reportNA:[name stringByAppendingString:@"_time"]];
            [self reportNA:[name stringByAppendingString:@"_peak_mem"]];
            continue;
        }
        NSMutableArray *times = [NSMutableArray array], *mems = [NSMutableArray array];
        for (int r = 0; r < kReps; r++) {
            __block CFTimeInterval elapsed = 0;
            double mb = [self peakMBDuring:^{
                CFTimeInterval t = CACurrentMediaTime();
                UIImage *image = mode == 0 ? [HJVideoCache getImageForVideo:video]
                    : ((UIImage *(*)(id, SEL, NSURL *, CGSize))objc_msgSend)([HJVideoCache class], sized, video, CGSizeMake(400, 400));
                elapsed = CACurrentMediaTime() - t;
                XCTAssertNotNil(image);
            }];
            [times addObject:@(elapsed * 1000)];
            [mems addObject:@(mb)];
        }
        [self report:[name stringByAppendingString:@"_time"] value:HJMedian(times) unit:@"ms"];
        [self report:[name stringByAppendingString:@"_peak_mem"] value:HJMedian(mems) unit:@"MB"];
    }
}

/// The step HJVideoAssetStorage chooses, on a local 1080p file (the simulator has no photo library assets):
/// medium quality export (default), passthrough export, the original file cloned. Same in both versions: it
/// measures AVFoundation, not the cache.
- (void)testB27_VideoAssetStorageModes {
    NSURL *video = [self videoOfWidth:1920 height:1080 seconds:5 name:@"b27.mp4"];
    if (!video) { [self reportNA:@"video_store_medium_time"]; return; }
    NSArray *presets = @[AVAssetExportPresetMediumQuality, AVAssetExportPresetPassthrough, @"clone"];
    NSArray *names = @[@"video_store_medium", @"video_store_passthrough", @"video_store_original_clone"];
    unsigned long long sourceSize = [[[NSFileManager defaultManager] attributesOfItemAtPath:video.path error:nil] fileSize];
    for (NSUInteger m = 0; m < presets.count; m++) {
        NSMutableArray *times = [NSMutableArray array], *sizes = [NSMutableArray array];
        for (int r = 0; r < 3; r++) {
            NSString *out = [self pathNamed:[NSString stringWithFormat:@"b27-%lu-%d.mp4", (unsigned long)m, r]];
            CFTimeInterval t = CACurrentMediaTime();
            if ([presets[m] isEqualToString:@"clone"]) {
                XCTAssertTrue([[NSFileManager defaultManager] copyItemAtPath:video.path toPath:out error:nil]);
            } else {
                AVAssetExportSession *session = [[AVAssetExportSession alloc] initWithAsset:[AVURLAsset URLAssetWithURL:video options:nil] presetName:presets[m]];
                session.outputURL = [NSURL fileURLWithPath:out];
                session.outputFileType = AVFileTypeMPEG4;
                session.shouldOptimizeForNetworkUse = YES;
                dispatch_semaphore_t done = dispatch_semaphore_create(0);
                [session exportAsynchronouslyWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
                dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_SEC));
                XCTAssertEqual(session.status, AVAssetExportSessionStatusCompleted, @"%@", session.error);
            }
            [times addObject:@((CACurrentMediaTime() - t) * 1000)];
            [sizes addObject:@([[[NSFileManager defaultManager] attributesOfItemAtPath:out error:nil] fileSize] * 100.0 / sourceSize)];
        }
        [self report:[names[m] stringByAppendingString:@"_time"] value:HJMedian(times) unit:@"ms"];
        [self report:[names[m] stringByAppendingString:@"_size"] value:HJMedian(sizes) unit:@"% of source"];
    }
}

/// A 1000x1000 opaque image flagged with alpha (UIGraphicsImageRenderer's default), written to disk: time, bytes,
/// with detectsOpaqueImages off (default; PNG) and on (JPEG). "on" is n/a before the option existed.
- (void)testB28_OpaqueImageFlaggedWithAlpha {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(1000, 1000) format:format];
    UIImage *photo = [self noiseImageWithSize:CGSizeMake(1000, 1000)];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *c) { [photo drawAtPoint:CGPointZero]; }];
    for (NSNumber *detect in @[@NO, @YES]) {
        NSString *name = detect.boolValue ? @"image_set_opaque_flagged_alpha_detect_on" : @"image_set_opaque_flagged_alpha_detect_off";
        HJImageCache *probe = [[HJImageCache alloc] initWithPath:[self pathNamed:@"b28-probe"]];
        if (detect.boolValue && ![probe respondsToSelector:NSSelectorFromString(@"setDetectsOpaqueImages:")]) {
            [self reportNA:[name stringByAppendingString:@"_time"]];
            [self reportNA:[name stringByAppendingString:@"_disk"]];
            continue;
        }
        NSMutableArray *times = [NSMutableArray array], *sizes = [NSMutableArray array];
        for (int r = 0; r < kReps; r++) {
            NSString *path = [self pathNamed:[NSString stringWithFormat:@"b28-%@-%d", detect, r]];
            HJImageCache *cache = [[HJImageCache alloc] initWithPath:path];
            if (detect.boolValue) [cache setValue:@YES forKey:@"detectsOpaqueImages"];
            dispatch_group_t group = dispatch_group_create();
            dispatch_group_enter(group);
            CFTimeInterval t = CACurrentMediaTime();
            [cache setImage:image imageData:nil forKey:@"k" withType:HJCachesTypeDisk withBlock:^{ dispatch_group_leave(group); }];
            XCTAssertTrue([self waitFor:group timeout:30]);
            [times addObject:@((CACurrentMediaTime() - t) * 1000)];
            [sizes addObject:@([self sizeOfDirectory:path] / 1024.0)];
        }
        [self report:[name stringByAppendingString:@"_time"] value:HJMedian(times) unit:@"ms"];
        [self report:[name stringByAppendingString:@"_disk"] value:HJMedian(sizes) unit:@"KB"];
    }
}

#pragma mark - Trims and removals in batches (2026-12)

/// A trim 10k -> 5k on the storage layer, File (every value a file) and Mixed (512B values in the database), while
/// another thread reads one key in a loop: read latency p50 / p99 / max during the trim, and the trim's total time.
- (void)testB29_ReadsDuringTrim10kTo5k {
    for (NSString *label in @[@"file", @"mixed"]) {
        HJKVStorageType type = [label isEqualToString:@"file"] ? HJKVStorageTypeFile : (HJKVStorageType)2;
        NSData *tiny = [self randomDataOfLength:512];
        NSMutableArray *totals = [NSMutableArray array], *p50s = [NSMutableArray array], *p99s = [NSMutableArray array], *maxs = [NSMutableArray array];
        for (int r = 0; r < 3; r++) {
            HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"b29-%@-%d", label, r]] type:type];
            for (int i = 0; i < 10000; i++) @autoreleasepool {
                [kv saveItemWithKey:[self keyAt:i] value:tiny filename:([label isEqualToString:@"file"] ? [NSString stringWithFormat:@"f%d.bin", i] : nil) extendedData:nil];
            }
            NSString *hot = [self keyAt:9999]; // most recent: never trimmed
            __block atomic_bool trimming = true;
            __block CFTimeInterval total = 0;
            dispatch_semaphore_t started = dispatch_semaphore_create(0), finished = dispatch_semaphore_create(0);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                dispatch_semaphore_signal(started);
                CFTimeInterval t = CACurrentMediaTime();
                [kv removeItemsToFitSize:512 * 5000];
                total = CACurrentMediaTime() - t;
                atomic_store(&trimming, false);
                dispatch_semaphore_signal(finished);
            });
            dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);
            NSMutableArray *lat = [NSMutableArray array];
            while (atomic_load(&trimming)) {
                CFTimeInterval t = CACurrentMediaTime();
                @autoreleasepool { (void)[kv getItemValueForKey:hot]; }
                [lat addObject:@((CACurrentMediaTime() - t) * 1000)];
            }
            dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
            XCTAssertEqual([kv getItemsCount], 5000);
            [totals addObject:@(total * 1000)];
            [p50s addObject:@(HJPercentile(lat, 0.5))];
            [p99s addObject:@(HJPercentile(lat, 0.99))];
            [maxs addObject:@(HJPercentile(lat, 1.0))];
        }
        NSString *prefix = [NSString stringWithFormat:@"kv_%@_trim_10k_to_5k_", label];
        [self report:[prefix stringByAppendingString:@"total"] value:HJMedian(totals) unit:@"ms"];
        [self report:[prefix stringByAppendingString:@"read_p50"] value:HJMedian(p50s) unit:@"ms"];
        [self report:[prefix stringByAppendingString:@"read_p99"] value:HJMedian(p99s) unit:@"ms"];
        [self report:[prefix stringByAppendingString:@"read_max"] value:HJMedian(maxs) unit:@"ms"];
    }
}

/// HJDiskCache: removing 1000 entries (30KB, files) one by one, and with removeObjectsForKeys: (n/a before it existed).
- (void)testB30_Remove1000OneByOneVsBatch {
    NSData *value = [self randomDataOfLength:30 * 1024];
    SEL batch = NSSelectorFromString(@"removeObjectsForKeys:");
    NSMutableArray *keys = [NSMutableArray array];
    for (int i = 0; i < 1000; i++) [keys addObject:[self keyAt:i]];
    for (int mode = 0; mode < 2; mode++) {
        NSString *name = mode == 0 ? @"disk_remove_1000_one_by_one" : @"disk_remove_1000_batch";
        if (mode == 1 && ![HJDiskCache instancesRespondToSelector:batch]) { [self reportNA:name]; continue; }
        NSMutableArray *totals = [NSMutableArray array];
        for (int r = 0; r < kReps; r++) {
            HJDiskCache *cache = [self dataCacheNamed:[NSString stringWithFormat:@"b30-%d-%d", mode, r]];
            for (int i = 0; i < 1000; i++) [cache setObject:value forKey:keys[i]];
            CFTimeInterval t = CACurrentMediaTime();
            if (mode == 0) for (NSString *key in keys) [cache removeObjectForKey:key];
            else ((void (*)(id, SEL, NSArray *))objc_msgSend)(cache, batch, keys);
            [totals addObject:@((CACurrentMediaTime() - t) * 1000)];
            XCTAssertEqual([cache totalCount], 0);
        }
        [self report:name value:HJMedian(totals) unit:@"ms"];
    }
}

#pragma mark - Photo-like content, HEIC, small images (2026-12-10)

/// B12 with a photo-like 4000x3000 picture instead of noise, as JPEG 0.8 and HEIC 0.8 (n/a where ImageIO cannot
/// encode HEIC): disk get at full size and fitted to 400, peak memory, first draw; and the file size.
- (void)testB31_PhotoDecode4000x3000 {
    UIImage *photo = [self photoImageWithSize:CGSizeMake(4000, 3000) seed:1];
    for (NSString *type in @[@"public.jpeg", @"public.heic"]) {
        NSString *label = [type isEqualToString:@"public.jpeg"] ? @"jpeg" : @"heic";
        NSData *data = [self encode:photo type:type quality:0.8];
        NSString *prefix = [NSString stringWithFormat:@"photo_%@_4000x3000", label];
        if (!data) {
            for (NSString *n in @[@"_full_time", @"_full_peak_mem", @"_full_first_draw", @"_max400_time", @"_max400_peak_mem", @"_max400_first_draw", @"_file"]) {
                [self reportNA:[prefix stringByAppendingString:n]];
            }
            continue;
        }
        [self report:[prefix stringByAppendingString:@"_file"] value:data.length / 1024.0 unit:@"KB"];
        [self decodeBenchWithMaxPixelSize:0 name:[prefix stringByAppendingString:@"_full"] jpeg:data];
        [self decodeBenchWithMaxPixelSize:400 name:[prefix stringByAppendingString:@"_max400"] jpeg:data];
    }
}

/// Small images (64x64 photo-like, as avatars and list thumbnails) read from disk by HJImageCache, PNG / JPEG /
/// HEIC: the whole get, then each step of the full size decode as HJImageDecodeFirstFrame does it (read the value,
/// create the source, create the image, read the properties for the EXIF orientation, redraw into a bitmap, which
/// is where the pixels are decoded), and the alternative of one thumbnail call at the image's size (decoded,
/// orientation applied) with its first draw. Measures ImageIO; the same in every version.
- (void)testB32_SmallImageDiskHitBreakdown {
    UIImage *photo = [self photoImageWithSize:CGSizeMake(64, 64) seed:2];
    const int n = 64;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    for (NSString *type in @[@"public.png", @"public.jpeg", @"public.heic"]) {
        NSString *label = [type componentsSeparatedByString:@"."].lastObject;
        NSString *prefix = [NSString stringWithFormat:@"small64_%@_", label];
        NSArray *steps = @[@"get_disk_hit", @"read", @"source", @"create_image", @"properties", @"redraw", @"steps_total",
                           @"thumb_at_size", @"thumb_first_draw", @"redraw_first_draw"];
        NSData *data = [self encode:photo type:type quality:0.8];
        if (!data) { for (NSString *step in steps) [self reportNA:[prefix stringByAppendingString:step]]; continue; }
        HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:[@"b32-" stringByAppendingString:label]]];
        for (int i = 0; i < n; i++) [cache.diskCache setObject:data forKey:[self keyAt:i]];
        NSMutableDictionary<NSString *, NSMutableArray *> *runs = [NSMutableDictionary dictionary];
        for (NSString *step in steps) runs[step] = [NSMutableArray array];
        for (int r = 0; r < kReps; r++) {
            [cache.memoryCache removeAllObjects];
            CFTimeInterval t = CACurrentMediaTime();
            for (int i = 0; i < n; i++) @autoreleasepool { XCTAssertNotNil([cache getImageForKey:[self keyAt:i] withType:HJCachesTypeDisk]); }
            [runs[@"get_disk_hit"] addObject:@((CACurrentMediaTime() - t) / n * 1e6)];

            double sums[6] = {0}, thumb = 0, thumbDraw = 0, redrawDraw = 0;
            for (int i = 0; i < n; i++) @autoreleasepool {
                CFTimeInterval t0 = CACurrentMediaTime();
                NSData *value = (NSData *)[cache.diskCache objectForKey:[self keyAt:i]];
                CFTimeInterval t1 = CACurrentMediaTime();
                XCTAssertTrue([value isKindOfClass:[NSData class]] && value.length == data.length);
                CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)value, NULL);
                CFTimeInterval t2 = CACurrentMediaTime();
                CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
                CFTimeInterval t3 = CACurrentMediaTime();
                CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
                CFTimeInterval t4 = CACurrentMediaTime();
                size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
                CGContextRef c = CGBitmapContextCreate(NULL, w, h, 8, 0, space, kCGBitmapByteOrder32Host | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst);
                CGContextDrawImage(c, CGRectMake(0, 0, w, h), image);
                CGImageRef decoded = CGBitmapContextCreateImage(c);
                CGContextRelease(c);
                CFTimeInterval t5 = CACurrentMediaTime();
                sums[0] += t1 - t0; sums[1] += t2 - t1; sums[2] += t3 - t2; sums[3] += t4 - t3; sums[4] += t5 - t4; sums[5] += t5 - t0;
                if (props) CFRelease(props);
                CGImageRelease(image);
                CFRelease(source);
                // the first draw of each result, into a display sized bitmap (what the main thread would do)
                CGContextRef screen = CGBitmapContextCreate(NULL, w, h, 8, 0, space, kCGBitmapByteOrder32Host | (CGBitmapInfo)kCGImageAlphaPremultipliedFirst);
                CFTimeInterval d0 = CACurrentMediaTime();
                CGContextDrawImage(screen, CGRectMake(0, 0, w, h), decoded);
                redrawDraw += CACurrentMediaTime() - d0;
                CGImageRelease(decoded);

                CFTimeInterval a0 = CACurrentMediaTime();
                CGImageSourceRef s2 = CGImageSourceCreateWithData((__bridge CFDataRef)value, NULL);
                NSDictionary *options = @{(__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                                          (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
                                          (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
                                          (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(MAX(w, h))};
                CGImageRef thumbnail = CGImageSourceCreateThumbnailAtIndex(s2, 0, (__bridge CFDictionaryRef)options);
                CFRelease(s2);
                thumb += CACurrentMediaTime() - a0 + (t1 - t0); // with the read, as the decode path
                CFTimeInterval d1 = CACurrentMediaTime();
                CGContextDrawImage(screen, CGRectMake(0, 0, w, h), thumbnail);
                thumbDraw += CACurrentMediaTime() - d1;
                CGImageRelease(thumbnail);
                CGContextRelease(screen);
            }
            NSArray *names = @[@"read", @"source", @"create_image", @"properties", @"redraw", @"steps_total"];
            for (int k = 0; k < 6; k++) [runs[names[k]] addObject:@(sums[k] / n * 1e6)];
            [runs[@"thumb_at_size"] addObject:@(thumb / n * 1e6)];
            [runs[@"thumb_first_draw"] addObject:@(thumbDraw / n * 1e6)];
            [runs[@"redraw_first_draw"] addObject:@(redrawDraw / n * 1e6)];
        }
        for (NSString *step in steps) [self report:[prefix stringByAppendingString:step] value:HJMedian(runs[step]) unit:@"us/op"];
        [self report:[prefix stringByAppendingString:@"file"] value:data.length unit:@"bytes"];
    }
    CGColorSpaceRelease(space);
}

#pragma mark - Durability (2026-12-11)

/// The scan of the data files a storage runs once per launch (see HJKVStorage "Data file scan"): 10k files, nothing
/// to remove. Run directly (it normally runs in the background, 1s after opening). n/a before the scan existed.
- (void)testB33_DataFileScan10kFiles {
    SEL scan = NSSelectorFromString(@"_scanDataFiles");
    NSString *path = [self pathNamed:@"b33"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeFile];
    if (![kv respondsToSelector:scan]) {
        [self reportNA:@"kv_scan_10k_files"];
        return;
    }
    NSData *value = [self randomDataOfLength:1024];
    for (int i = 0; i < 10000; i++) @autoreleasepool {
        NSString *key = [self keyAt:i];
        [kv saveItemWithKey:key value:value filename:[NSString stringWithFormat:@"f%d.bin", i] extendedData:nil];
    }
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) @autoreleasepool {
        CFTimeInterval t = CACurrentMediaTime();
        ((void (*)(id, SEL))[kv methodForSelector:scan])(kv, scan);
        [runs addObject:@((CACurrentMediaTime() - t) * 1e3)];
    }
    XCTAssertEqual([kv getItemsCount], 10000);
    [self report:@"kv_scan_10k_files" value:HJMedian(runs) unit:@"ms"];
}

/// Writes of 100KB values (files) and 4KB values (inline) at each durability level. n/a for the levels a version lacks.
- (void)testB34_WriteAtDurabilityLevels {
    NSData *file = [self randomDataOfLength:100 * 1024];
    NSData *small = [self randomDataOfLength:4096];
    for (NSUInteger level = 0; level <= 2; level++) {
        NSString *name = level == 0 ? @"default" : level == 1 ? @"ordered" : @"full";
        HJKVStorage *probe = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"b34-probe"] type:HJKVStorageTypeMixed];
        if (level > 0 && ![probe respondsToSelector:NSSelectorFromString(@"setDurability:")]) {
            [self reportNA:[NSString stringWithFormat:@"kv_write_100KB_file_%@", name]];
            [self reportNA:[NSString stringWithFormat:@"kv_write_4KB_inline_%@", name]];
            continue;
        }
        NSMutableArray *files = [NSMutableArray array], *inlines = [NSMutableArray array];
        for (int r = 0; r < kReps; r++) @autoreleasepool {
            HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"b34-%lu-%d", (unsigned long)level, r]] type:HJKVStorageTypeMixed];
            if (level > 0) [kv setValue:@(level) forKey:@"durability"];
            const int n = 100;
            CFTimeInterval t = CACurrentMediaTime();
            for (int i = 0; i < n; i++) @autoreleasepool {
                [kv saveItemWithKey:[self keyAt:i] value:file filename:[NSString stringWithFormat:@"f%d.bin", i] extendedData:nil];
            }
            [files addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
            t = CACurrentMediaTime();
            for (int i = 0; i < n; i++) @autoreleasepool { [kv saveItemWithKey:[self keyAt:n + i] value:small]; }
            [inlines addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
        }
        [self report:[NSString stringWithFormat:@"kv_write_100KB_file_%@", name] value:HJMedian(files) unit:@"us/op"];
        [self report:[NSString stringWithFormat:@"kv_write_4KB_inline_%@", name] value:HJMedian(inlines) unit:@"us/op"];
    }
}

/// Overwrites of the same keys (files renamed over files) and reads of them: the paths that check the file id.
- (void)testB35_OverwriteAndReadFiles {
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"b35"] type:HJKVStorageTypeMixed];
    NSData *a = [self randomDataOfLength:100 * 1024], *b = [self randomDataOfLength:100 * 1024];
    NSData *big = [self randomDataOfLength:2 * 1024 * 1024];
    const int n = 200;
    for (int i = 0; i < n; i++) [kv saveItemWithKey:[self keyAt:i] value:a filename:[NSString stringWithFormat:@"f%d.bin", i] extendedData:nil];
    [kv saveItemWithKey:@"big" value:big filename:@"big.bin" extendedData:nil];
    NSMutableArray *writes = [NSMutableArray array], *reads = [NSMutableArray array], *mapped = [NSMutableArray array], *paths = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) @autoreleasepool {
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool {
            [kv saveItemWithKey:[self keyAt:i] value:(r % 2 ? a : b) filename:[NSString stringWithFormat:@"f%d.bin", i] extendedData:nil];
        }
        [writes addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
        t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { XCTAssertNotNil([kv getItemValueForKey:[self keyAt:i]]); }
        [reads addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
        t = CACurrentMediaTime();
        for (int i = 0; i < 50; i++) @autoreleasepool { XCTAssertEqual([kv getItemValueForKey:@"big"].length, big.length); }
        [mapped addObject:@((CACurrentMediaTime() - t) / 50 * 1e6)];
        t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { XCTAssertNotNil([kv getItemFilePathForKey:[self keyAt:i]]); }
        [paths addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"kv_overwrite_100KB_file" value:HJMedian(writes) unit:@"us/op"];
    [self report:@"kv_read_100KB_file" value:HJMedian(reads) unit:@"us/op"];
    [self report:@"kv_read_2MB_mapped" value:HJMedian(mapped) unit:@"us/op"];
    [self report:@"kv_file_path_for_key" value:HJMedian(paths) unit:@"us/op"];
}

/// 100 sets of one key in a row (each may be written, the last must win) and of 100 keys, until all are on disk.
- (void)testB36_ImageSetsOfOneKeyInARow {
    UIImage *image = [self noiseImageWithSize:CGSizeMake(256, 256)];
    HJImageCache *images = [[HJImageCache alloc] initWithPath:[self pathNamed:@"b36i"]];
#if HJ_BENCH_HAS_RESOURCE_CACHE
    HJResourceCache *resources = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"b36r"]];
#endif
    for (NSNumber *oneKey in @[@YES, @NO]) {
        NSMutableArray *imageTimes = [NSMutableArray array], *resourceTimes = [NSMutableArray array];
        for (int r = 0; r < kReps; r++) @autoreleasepool {
            dispatch_group_t group = dispatch_group_create();
            CFTimeInterval t = CACurrentMediaTime();
            for (int i = 0; i < 100; i++) {
                dispatch_group_enter(group);
                [images setImage:image imageData:nil forKey:[self keyAt:oneKey.boolValue ? 0 : i] withType:HJCachesTypeDisk
                       withBlock:^{ dispatch_group_leave(group); }];
            }
            dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
            [imageTimes addObject:@((CACurrentMediaTime() - t) * 1000)];
#if HJ_BENCH_HAS_RESOURCE_CACHE
            t = CACurrentMediaTime();
            __block int left = 100; // completions run on the main thread
            for (int i = 0; i < 100; i++) {
                [resources setImage:image forKey:[self keyAt:oneKey.boolValue ? 0 : i] completion:^(HJResourceType type, BOOL ok) { left--; }];
            }
            while (left > 0) [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
            [resourceTimes addObject:@((CACurrentMediaTime() - t) * 1000)];
#endif
        }
        NSString *suffix = oneKey.boolValue ? @"same_key" : @"100_keys";
        [self report:[@"image_set_100_" stringByAppendingString:suffix] value:HJMedian(imageTimes) unit:@"ms"];
        if (resourceTimes.count) [self report:[@"resource_set_100_" stringByAppendingString:suffix] value:HJMedian(resourceTimes) unit:@"ms"];
    }
}

/// Opening an HJImageCache: a new directory, an existing one, an existing one while 20 other caches are open. And the
/// time setImage: of HJResourceCache holds its caller.
- (void)testB37_OpenCachesAndSetImageCall {
    NSMutableArray *created = [NSMutableArray array], *opened = [NSMutableArray array], *crowded = [NSMutableArray array];
    for (int i = 0; i < 40; i++) @autoreleasepool {
        CFTimeInterval t = CACurrentMediaTime();
        HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"b37-%d", i]]];
        [created addObject:@((CACurrentMediaTime() - t) * 1e6)];
        XCTAssertNotNil(cache);
    }
    NSMutableArray *others = [NSMutableArray array];
    for (NSMutableArray *times in @[opened, crowded]) {
        for (int i = 0; i < 40; i++) @autoreleasepool {
            CFTimeInterval t = CACurrentMediaTime();
            HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"b37-%d", i]]];
            [times addObject:@((CACurrentMediaTime() - t) * 1e6)];
            XCTAssertNotNil(cache);
        }
        for (int i = 0; i < 20 && others.count < 20; i++) {
            [others addObject:[[HJDiskCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"b37-o%d", i]]]];
        }
    }
    [self report:@"image_cache_open_new" value:HJMedian(created) unit:@"us"];
    [self report:@"image_cache_open_existing" value:HJMedian(opened) unit:@"us"];
    [self report:@"image_cache_open_existing_20_others" value:HJMedian(crowded) unit:@"us"];
#if HJ_BENCH_HAS_RESOURCE_CACHE
    HJResourceCache *resources = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"b37r"]];
    UIImage *image = [self noiseImageWithSize:CGSizeMake(8, 8)];
    NSMutableArray *calls = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) @autoreleasepool {
        __block int left = 1;
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < 500; i++) [resources setImage:image forKey:[self keyAt:i]];
        [calls addObject:@((CACurrentMediaTime() - t) * 1e6 / 500)];
        [resources setImage:image forKey:@"last" completion:^(HJResourceType type, BOOL ok) { left = 0; }];
        while (left > 0) [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    [self report:@"resource_set_image_call" value:HJMedian(calls) unit:@"us/op"];
#endif
}

#pragma mark - Directory, format and ownership checks (2026-12-17)

/// The worst case of the ownership check of a removal: 10k files with Chinese names whose rows have no file id (written
/// by an earlier version, or a restored backup). One by one, and as a batch. And removals of small inline values.
- (void)testB38_RemovalChecks {
    NSMutableArray *single = [NSMutableArray array], *batch = [NSMutableArray array], *inlines = [NSMutableArray array];
    NSString *path = [self pathNamed:@"b38"];
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeMixed];
    NSData *value = [self randomDataOfLength:512];
    for (int i = 0; i < 10000; i++) @autoreleasepool {
        [kv saveItemWithKey:[self keyAt:i] value:value filename:[NSString stringWithFormat:@"\u56fe%d.bin", i] extendedData:nil];
    }
    sqlite3 *db = NULL;
    XCTAssertEqual(sqlite3_open([path stringByAppendingPathComponent:@"manifest.sqlite"].UTF8String, &db), SQLITE_OK);
    sqlite3_busy_timeout(db, 5000);
    XCTAssertEqual(sqlite3_exec(db, "update manifest set file_id = null;", NULL, NULL, NULL), SQLITE_OK);
    sqlite3_close(db);
    for (int i = 0; i < 50; i++) @autoreleasepool {
        CFTimeInterval t = CACurrentMediaTime();
        XCTAssertTrue([kv removeItemForKey:[self keyAt:i]]);
        [single addObject:@((CACurrentMediaTime() - t) * 1e3)];
    }
    for (int r = 0; r < kReps; r++) @autoreleasepool {
        NSMutableArray *keys = [NSMutableArray array];
        for (int i = 0; i < 200; i++) [keys addObject:[self keyAt:50 + r * 200 + i]];
        CFTimeInterval t = CACurrentMediaTime();
        XCTAssertTrue([kv removeItemForKeys:keys]);
        [batch addObject:@((CACurrentMediaTime() - t) * 1e3)];
    }
    HJKVStorage *small = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"b38i"] type:HJKVStorageTypeSQLite];
    for (int r = 0; r < kReps; r++) @autoreleasepool {
        for (int i = 0; i < 500; i++) [small saveItemWithKey:[self keyAt:i] value:value];
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < 500; i++) [small removeItemForKey:[self keyAt:i]];
        [inlines addObject:@((CACurrentMediaTime() - t) * 1e6 / 500)];
    }
    [self report:@"kv_remove_no_id_unicode_10k_first" value:[single.firstObject doubleValue] unit:@"ms"];
    [self report:@"kv_remove_no_id_unicode_10k" value:HJMedian(single) unit:@"ms/op"];
    [self report:@"kv_remove_200_no_id_unicode_10k" value:HJMedian(batch) unit:@"ms"];
    [self report:@"kv_remove_inline" value:HJMedian(inlines) unit:@"us/op"];
}

/// The rebuild of a damaged database (see HJKVStorage "Damaged database"): the storage is locked that long. Run on a
/// sound one: the copy is the same. n/a before it existed.
- (void)testB39_DatabaseRebuild {
    SEL repair = NSSelectorFromString(@"_repairDamage");
    const int counts[] = {10000, 20000}, lengths[] = {2000, 10000};
    NSArray *names = @[@"kv_rebuild_20MB", @"kv_rebuild_200MB"];
    for (int c = 0; c < 2; c++) @autoreleasepool {
        HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"b39-%d", c]] type:HJKVStorageTypeSQLite];
        if (![kv respondsToSelector:repair]) {
            [self reportNA:names[c]];
            continue;
        }
        for (int i = 0; i < counts[c]; i++) @autoreleasepool {
            [kv saveItemWithKey:[self keyAt:i] value:[self randomDataOfLength:lengths[c]]];
        }
        NSMutableArray *runs = [NSMutableArray array];
        for (int r = 0; r < kReps; r++) @autoreleasepool {
            [kv setValue:@YES forKey:@"_damaged"];
            CFTimeInterval t = CACurrentMediaTime();
            ((void (*)(id, SEL))[kv methodForSelector:repair])(kv, repair);
            [runs addObject:@((CACurrentMediaTime() - t) * 1e3)];
        }
        XCTAssertEqual([kv getItemsCount], counts[c]);
        [self report:names[c] value:HJMedian(runs) unit:@"ms"];
    }
}

/// Reads of archived objects (the default NSKeyedArchiver path of HJDiskCache, as HJCommonCache uses it).
/// HJCommonCache: 100 async stores of one key in a row (queued writes of a key change the disk once), of 100 keys, and
/// 100 sync sets of one key (each changes the disk).
- (void)testB41_CommonCacheSetsOfOneKey {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"b41"]];
    NSMutableData *blob = [NSMutableData dataWithLength:40 * 1024];
    arc4random_buf(blob.mutableBytes, blob.length);
    for (NSNumber *oneKey in @[@YES, @NO]) {
        NSMutableArray *times = [NSMutableArray array];
        for (int r = 0; r < kReps; r++) @autoreleasepool {
            dispatch_group_t group = dispatch_group_create();
            CFTimeInterval t = CACurrentMediaTime();
            for (int i = 0; i < 100; i++) {
                dispatch_group_enter(group);
                [cache storeObject:blob forKey:[self keyAt:oneKey.boolValue ? 0 : i] completion:^(BOOL stored) { dispatch_group_leave(group); }];
            }
            dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
            [times addObject:@((CACurrentMediaTime() - t) * 1000)];
        }
        [self report:[@"common_store_100_" stringByAppendingString:oneKey.boolValue ? @"same_key" : @"100_keys"] value:HJMedian(times) unit:@"ms"];
    }
    NSMutableArray *times = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) @autoreleasepool {
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < 100; i++) [cache setObject:blob forKey:[self keyAt:0]];
        [times addObject:@((CACurrentMediaTime() - t) * 1000)];
    }
    [self report:@"common_set_sync_100_same_key" value:HJMedian(times) unit:@"ms"];
}

- (void)testB40_ReadHitArchived {
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"b40"]];
    const int n = 500;
    for (int i = 0; i < n; i++) [cache setObject:@{@"index": @(i), @"name": [self keyAt:i]} forKey:[self keyAt:i]];
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { XCTAssertNotNil([cache objectForKey:[self keyAt:i]]); }
        [runs addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"read_hit_archived" value:HJMedian(runs) unit:@"us/op"];
}


/// HJCommonCache: 100 async stores of one key in a row, 2 MB each: time until all called back, and the highest
/// footprint of all rounds above the start of the first one (sampled every 0.2 ms; memory a round leaves behind counts).
- (void)testB42_CommonCacheLargeSetsOfOneKey {
    [self measureLargeSetsOfKeys:1 times:100 name:@"common_store_100x2MB_same_key"];
}

/// The same for 50 keys, each written 4 times in turn (key 0...49, then again).
- (void)testB43_CommonCacheLargeSetsOfManyKeys {
    [self measureLargeSetsOfKeys:50 times:4 name:@"common_store_50_keys_4x2MB"];
}

- (void)measureLargeSetsOfKeys:(int)keys times:(int)count name:(NSString *)name {
    NSMutableArray *times = [NSMutableArray array];
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:name]];
    NSMutableData *blob = [NSMutableData dataWithLength:2 * 1024 * 1024];
    arc4random_buf(blob.mutableBytes, blob.length);
    uint64_t before = HJFootprint();
    __block uint64_t peak = before;
    for (int r = 0; r < kReps; r++) @autoreleasepool {
        __block atomic_bool stop = false;
        dispatch_semaphore_t sampled = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
            while (!atomic_load(&stop)) {
                peak = MAX(peak, HJFootprint());
                usleep(200);
            }
            dispatch_semaphore_signal(sampled);
        });
        dispatch_group_t group = dispatch_group_create();
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < keys * count; i++) {
            dispatch_group_enter(group);
            [cache storeObject:blob forKey:[self keyAt:i % keys] completion:^(BOOL stored) { dispatch_group_leave(group); }];
        }
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
        [times addObject:@((CACurrentMediaTime() - t) * 1000)];
        atomic_store(&stop, true);
        dispatch_semaphore_wait(sampled, DISPATCH_TIME_FOREVER);
    }
    [self report:name value:HJMedian(times) unit:@"ms"];
    [self report:[name stringByAppendingString:@"_peak"] value:(peak - before) / 1048576.0 unit:@"MB"];
}


/// HJImageCache / HJResourceCache calls that change memory (the time of the call): replacing an image in memory, setting
/// it in memory and on disk, removing it.
- (void)testB44_ImageMemoryChangeCalls {
    UIImage *image = [self noiseImageWithSize:CGSizeMake(16, 16)];
    HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:@"b44"]];
    NSMutableArray *replace = [NSMutableArray array], *all = [NSMutableArray array], *remove = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) @autoreleasepool {
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < 20000; i++) [cache setImage:image imageData:nil forKey:[self keyAt:i % 100] withType:HJCachesTypeMemory withBlock:nil];
        [replace addObject:@((CACurrentMediaTime() - t) * 1e6 / 20000)];
        t = CACurrentMediaTime();
        for (int i = 0; i < 20000; i++) [cache removeImageForKey:[self keyAt:i % 100] withType:HJCachesTypeMemory];
        [remove addObject:@((CACurrentMediaTime() - t) * 1e6 / 20000)];
        dispatch_group_t group = dispatch_group_create();
        t = CACurrentMediaTime();
        for (int i = 0; i < 200; i++) {
            dispatch_group_enter(group);
            [cache setImage:image imageData:nil forKey:[self keyAt:i % 100] withType:HJCachesTypeAll withBlock:^{ dispatch_group_leave(group); }];
        }
        [all addObject:@((CACurrentMediaTime() - t) * 1e6 / 200)];
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    }
    [self report:@"image_set_memory_call" value:HJMedian(replace) unit:@"us/op"];
    [self report:@"image_remove_memory_call" value:HJMedian(remove) unit:@"us/op"];
    [self report:@"image_set_all_call" value:HJMedian(all) unit:@"us/op"];
}


/// removeAllImages while a 100 MB image is written, and memory sets on the main thread meanwhile (the longest one).
- (void)testB45_MemorySetsDuringAClear {
    UIImage *image = [self noiseImageWithSize:CGSizeMake(16, 16)];
    NSMutableData *data = [UIImageJPEGRepresentation(image, 0.9) mutableCopy];
    [data increaseLengthBy:100 * 1024 * 1024]; // still decodes: the bytes after the image are ignored
    UIImage *big = [UIImage imageWithData:data];
    HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:@"b45"]];
    NSMutableArray *worst = [NSMutableArray array], *clear = [NSMutableArray array], *clearIdle = [NSMutableArray array];
    for (int r = 0; r < 11; r++) @autoreleasepool {
        dispatch_group_t group = dispatch_group_create();
        dispatch_group_enter(group);
        [cache setImage:big imageData:data forKey:@"big" withType:HJCachesTypeDisk withBlock:^{ dispatch_group_leave(group); }];
        __block CFTimeInterval cleared = 0;
        dispatch_group_enter(group);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_MSEC), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            CFTimeInterval t = CACurrentMediaTime();
            [cache removeAllImages];
            cleared = CACurrentMediaTime() - t;
            dispatch_group_leave(group);
        });
        CFTimeInterval longest = 0;
        for (int i = 0; dispatch_group_wait(group, DISPATCH_TIME_NOW) != 0; i++) {
            CFTimeInterval t = CACurrentMediaTime();
            [cache setImage:image imageData:nil forKey:[self keyAt:i % 100] withType:HJCachesTypeMemory withBlock:nil];
            longest = MAX(longest, CACurrentMediaTime() - t);
            [NSRunLoop.mainRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.distantPast]; // completions
            usleep(50);
        }
        [worst addObject:@(longest * 1e3)];
        [clear addObject:@(cleared * 1e3)];
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < 20; i++) [cache removeAllImages];
        [clearIdle addObject:@((CACurrentMediaTime() - t) * 1e3 / 20)];
    }
    [self report:@"image_memory_set_longest_during_clear" value:HJMedian(worst) unit:@"ms"];
    [self report:@"image_clear_during_large_write" value:HJMedian(clear) unit:@"ms"];
    [self report:@"image_clear_idle" value:HJMedian(clearIdle) unit:@"ms"];
}

/// Writes without a pause, with the checkpoints as usual.
- (void)testB46_DenseWrites {
    [self benchDenseWritesWithoutCheckpoints:NO onTheMainThread:YES];
    [self benchDenseWritesWithoutCheckpoints:NO onTheMainThread:NO];
}

/// The same with the queue of the checkpoints stopped, as when the cores are busy: a write on another thread than the main one
/// empties the WAL itself (without that it grows by all that is written). The longest write is the one that does.
- (void)testB47_DenseWritesWithoutCheckpoints {
    [self benchDenseWritesWithoutCheckpoints:YES onTheMainThread:YES];
    [self benchDenseWritesWithoutCheckpoints:YES onTheMainThread:NO];
}

- (void)benchDenseWritesWithoutCheckpoints:(BOOL)stopped onTheMainThread:(BOOL)onMain {
    if (!onMain && NSThread.isMainThread) {
        dispatch_group_t group = dispatch_group_create();
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [self benchDenseWritesWithoutCheckpoints:stopped onTheMainThread:NO];
        });
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
        return;
    }
    for (NSNumber *size in @[@100, @10240]) {
        const int n = size.intValue > 1000 ? 12000 : 30000;
        NSMutableData *value = [NSMutableData dataWithLength:size.unsignedIntegerValue];
        arc4random_buf(value.mutableBytes, value.length);
        NSMutableArray *total = [NSMutableArray array], *p50 = [NSMutableArray array], *p99 = [NSMutableArray array], *longest = [NSMutableArray array], *wal = [NSMutableArray array];
        for (int r = 0; r < 3; r++) @autoreleasepool {
            NSString *path = [self pathNamed:[NSString stringWithFormat:@"b46-%d-%d-%@-%d", onMain, stopped, size, r]];
            HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:HJKVStorageTypeSQLite];
            dispatch_queue_t queue = [kv valueForKey:@"_checkpointQueue"];
            if (stopped) dispatch_suspend(queue);
            NSMutableArray<NSNumber *> *times = [NSMutableArray arrayWithCapacity:n];
            NSString *file = [path stringByAppendingPathComponent:@"manifest.sqlite-wal"];
            unsigned long long largest = 0;
            CFTimeInterval sum = 0;
            for (int i = 0; i < n; i++) @autoreleasepool {
                NSString *key = [NSString stringWithFormat:@"k%d", i];
                CFTimeInterval t = CACurrentMediaTime();
                [kv saveItemWithKey:key value:value];
                t = CACurrentMediaTime() - t;
                sum += t;
                [times addObject:@(t * 1e6)];
                if (i % 50 == 0) largest = MAX(largest, [NSFileManager.defaultManager attributesOfItemAtPath:file error:NULL].fileSize);
            }
            if (stopped) dispatch_resume(queue);
            [total addObject:@(n / sum)];
            [p50 addObject:@(HJPercentile(times, 0.5))];
            [p99 addObject:@(HJPercentile(times, 0.99))];
            [longest addObject:@([times.lastObject doubleValue] / 1e3)];
            [wal addObject:@(largest / 1048576.0)];
        }
        NSString *name = [NSString stringWithFormat:@"dense_%@_%@B_%@", onMain ? @"main" : @"other", size, stopped ? @"no_checkpoints" : @"writes"];
        [self report:[name stringByAppendingString:@"_rate"] value:HJMedian(total) unit:@"op/s"];
        [self report:[name stringByAppendingString:@"_p50"] value:HJMedian(p50) unit:@"us"];
        [self report:[name stringByAppendingString:@"_p99"] value:HJMedian(p99) unit:@"us"];
        [self report:[name stringByAppendingString:@"_max"] value:HJMedian(longest) unit:@"ms"];
        [self report:[name stringByAppendingString:@"_wal"] value:HJMedian(wal) unit:@"MB"];
    }
}

/// What the main thread waits for while another thread writes 10 KB values without a pause and the checkpoints are stopped:
/// the longest read and write in 3 rounds of about 340 MB of WAL. The thread that empties the WAL holds the lock.
- (void)testB48_MainThreadWhileTheWALIsEmptied {
    NSMutableData *value = [NSMutableData dataWithLength:10240];
    arc4random_buf(value.mutableBytes, value.length);
    for (int writing = 0; writing < 2; writing++) {
        NSMutableArray *longest = [NSMutableArray array], *p99 = [NSMutableArray array], *other = [NSMutableArray array];
        for (int r = 0; r < 3; r++) @autoreleasepool {
            HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"b48-%d-%d", writing, r]] type:HJKVStorageTypeSQLite];
            [kv saveItemWithKey:@"read" value:value];
            dispatch_queue_t queue = [kv valueForKey:@"_checkpointQueue"];
            dispatch_suspend(queue);
            __block atomic_bool done = false;
            __block CFTimeInterval slowest = 0;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                for (int i = 0; i < 12000; i++) @autoreleasepool {
                    CFTimeInterval t = CACurrentMediaTime();
                    [kv saveItemWithKey:[NSString stringWithFormat:@"k%d", i] value:value];
                    slowest = MAX(slowest, CACurrentMediaTime() - t);
                }
                atomic_store(&done, true);
            });
            NSMutableArray<NSNumber *> *times = [NSMutableArray array];
            while (!atomic_load(&done)) @autoreleasepool {
                CFTimeInterval t = CACurrentMediaTime();
                if (writing) [kv saveItemWithKey:@"main" value:value];
                else [kv getItemValueForKey:@"read"];
                [times addObject:@((CACurrentMediaTime() - t) * 1e3)];
                usleep(500);
            }
            dispatch_resume(queue);
            [p99 addObject:@(HJPercentile(times, 0.99))];
            [longest addObject:times.lastObject];
            [other addObject:@(slowest * 1e3)];
        }
        NSString *name = writing ? @"main_write_while_emptied" : @"main_read_while_emptied";
        [self report:[name stringByAppendingString:@"_max"] value:HJMedian(longest) unit:@"ms"];
        [self report:[name stringByAppendingString:@"_p99"] value:HJMedian(p99) unit:@"ms"];
        [self report:[name stringByAppendingString:@"_other_thread_max"] value:HJMedian(other) unit:@"ms"];
    }
}

@end
