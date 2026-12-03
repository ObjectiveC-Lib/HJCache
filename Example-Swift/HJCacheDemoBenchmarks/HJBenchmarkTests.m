//
//  HJBenchmarkTests.m
//  HJCacheDemoBenchmarks
//
//  Performance benchmarks, kept out of HJCacheDemoTests (scheme HJCacheBenchmarks, Release).
//  Only API that also exists in older versions is used, so the same file can run against an
//  older checkout: see Scripts/bench-compare.sh. Prints "BENCH|name|value|unit" (median of reps).
//

#import <XCTest/XCTest.h>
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
#import <mach/mach.h>
#import <stdatomic.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>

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
                                                 kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst);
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
    NSMutableArray *times = [NSMutableArray array], *mems = [NSMutableArray array];
    for (int r = 0; r < kReps; r++) {
        __block CFTimeInterval elapsed = 0;
        __block UIImage *image = nil;
        double mb = [self peakMBDuring:^{
            CFTimeInterval t = CACurrentMediaTime();
            image = [cache getImageForKey:@"photo" withType:HJCachesTypeDisk];
            elapsed = CACurrentMediaTime() - t;
        }];
        XCTAssertNotNil(image);
        image = nil;
        [times addObject:@(elapsed * 1000)];
        [mems addObject:@(mb)];
    }
    [self report:[name stringByAppendingString:@"_time"] value:HJMedian(times) unit:@"ms"];
    [self report:[name stringByAppendingString:@"_peak_mem"] value:HJMedian(mems) unit:@"MB"];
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

@end
