//
//  HJResourceBenchmarkTests.m
//  HJCacheDemoBenchmarks
//
//  HJResourceCache against the direct path it replaces (HJDiskCache / HJImageCache / HJVideoCache),
//  in the same build. Prints "BENCH|name|value|unit" (median of reps). Compiled out on refs without
//  HJResourceCache, so Scripts/bench-compare.sh still builds older checkouts.
//

#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>
#if __has_include(<HJCache/HJResourceCache.h>) || __has_include("HJResourceCache.h")
#if __has_include(<HJCache/HJResourceCache.h>)
#import <HJCache/HJCache.h>
#import <HJCache/HJImageCache.h>
#import <HJCache/HJVideoCache.h>
#import <HJCache/HJResourceCache.h>
#else
#import "HJCache.h"
#import "HJImageCache.h"
#import "HJVideoCache.h"
#import "HJResourceCache.h"
#endif
#import <mach/mach.h>
#import <stdatomic.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>

static const int kResReps = 5;

static double HJResMedian(NSArray<NSNumber *> *values) {
    NSArray *sorted = [values sortedArrayUsingSelector:@selector(compare:)];
    return sorted.count ? [sorted[sorted.count / 2] doubleValue] : 0;
}

static uint64_t HJResFootprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint;
}

@interface HJResourceBenchmarkTests : XCTestCase
@end

@implementation HJResourceBenchmarkTests {
    NSString *_workDir;
}

- (void)setUp {
    [super setUp];
    _workDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"HJResBench-" stringByAppendingString:[NSUUID UUID].UUIDString]];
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

- (double)peakMBDuring:(void (^)(void))block {
    __block atomic_bool running = true;
    __block _Atomic(uint64_t) peak = 0;
    uint64_t base = HJResFootprint();
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        while (atomic_load(&running)) {
            uint64_t now = HJResFootprint();
            if (now > atomic_load(&peak)) atomic_store(&peak, now);
            usleep(300);
        }
        dispatch_semaphore_signal(done);
    });
    @autoreleasepool { block(); }
    uint64_t now = HJResFootprint();
    if (now > atomic_load(&peak)) atomic_store(&peak, now);
    atomic_store(&running, false);
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    uint64_t p = atomic_load(&peak);
    return p > base ? (p - base) / 1048576.0 : 0;
}

- (NSData *)pngOfSize:(CGSize)size {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(NULL, (size_t)size.width, (size_t)size.height, 8, 0, space,
                                                 kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst);
    CGColorSpaceRelease(space);
    uint8_t *pixels = CGBitmapContextGetData(context);
    size_t total = CGBitmapContextGetBytesPerRow(context) * (size_t)size.height;
    uint32_t seed = 12345;
    for (size_t i = 0; i < total; i++) { seed = seed * 1664525u + 1013904223u; pixels[i] = (uint8_t)(seed >> 24); }
    CGImageRef image = CGBitmapContextCreateImage(context);
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(destination, image, NULL);
    CGImageDestinationFinalize(destination);
    CFRelease(destination);
    CGImageRelease(image);
    CGContextRelease(context);
    return data;
}

- (NSData *)mp4OfLength:(NSUInteger)length {
    NSMutableData *data = [NSMutableData dataWithLength:length];
    const uint8_t header[] = {0, 0, 0, 24, 'f', 't', 'y', 'p', 'i', 's', 'o', 'm', 0, 0, 2, 0, 'i', 's', 'o', 'm', 'm', 'p', '4', '1'};
    arc4random_buf(data.mutableBytes, length);
    memcpy(data.mutableBytes, header, sizeof(header));
    return data;
}

- (NSString *)keyAt:(int)i {
    return [NSString stringWithFormat:@"https://example.com/items/%d.bin?x=1", i];
}

/// Waits for every write queued on `cache` (removals run on the same serial queue).
- (void)drain:(HJResourceCache *)cache {
    [cache removeResourceForKey:@"__drain__" type:HJResourceTypeOther];
}

#pragma mark - Recognition

- (void)testR01_RecognizeData {
    NSArray<NSData *> *samples = @[[self pngOfSize:CGSizeMake(8, 8)], [self mp4OfLength:4096],
                                   [@"ID3\4\0 audio..........................." dataUsingEncoding:NSASCIIStringEncoding],
                                   [@"just some text that is not media at all" dataUsingEncoding:NSASCIIStringEncoding]];
    const int n = 100000;
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kResReps; r++) {
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { (void)[HJResourceCache resourceTypeForData:samples[i % samples.count]]; }
        [runs addObject:@((CACurrentMediaTime() - t) / n * 1e9)];
    }
    [self report:@"res_recognize_data" value:HJResMedian(runs) unit:@"ns/op"];
}

- (void)testR02_RecognizeFile {
    NSString *path = [self pathNamed:@"clip"];
    [[self mp4OfLength:1024 * 1024] writeToFile:path atomically:YES];
    const int n = 2000;
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kResReps; r++) {
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { (void)[HJResourceCache resourceTypeForFileAtPath:path]; }
        [runs addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"res_recognize_file" value:HJResMedian(runs) unit:@"us/op"];
}

#pragma mark - Write

/// 200 images of ~100KB: HJDiskCache (what HJImageCache writes through) vs HJResourceCache setData (recognition included).
- (void)testR03_WriteImageData {
    NSData *png = [self pngOfSize:CGSizeMake(160, 160)];
    const int n = 200;
    NSMutableArray *direct = [NSMutableArray array], *resource = [NSMutableArray array];
    for (int r = 0; r < kResReps; r++) {
        HJDiskCache *disk = [[HJImageCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"d%d", r]]].diskCache;
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { [disk setObject:png forKey:[self keyAt:i]]; }
        [direct addObject:@((CACurrentMediaTime() - t) / n * 1e6)];

        HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"r%d", r]]];
        [cache diskCacheForType:HJResourceTypeImage]; // opening the bucket is measured in R07
        t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool {
            [cache setData:png forKey:[self keyAt:i] type:nil mimeType:nil extendedData:nil completion:nil];
        }
        [self drain:cache];
        [resource addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"write_image_100KB_direct" value:HJResMedian(direct) unit:@"us/op"];
    [self report:@"write_image_100KB_resource" value:HJResMedian(resource) unit:@"us/op"];
}

/// A 50MB video file: HJVideoCache setVideoWithPath vs HJResourceCache setFileAtPath (both clone the file).
- (void)testR04_StoreVideoFile50MB {
    NSString *source = [self pathNamed:@"source.mp4"];
    [[self mp4OfLength:50 * 1024 * 1024] writeToFile:source atomically:YES];
    NSMutableArray *direct = [NSMutableArray array], *resource = [NSMutableArray array];
    NSMutableArray *directMB = [NSMutableArray array], *resourceMB = [NSMutableArray array];
    for (int r = 0; r < kResReps; r++) {
        HJVideoCache *video = [[HJVideoCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"v%d", r]]];
        __block CFTimeInterval elapsed = 0;
        double mb = [self peakMBDuring:^{
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            CFTimeInterval t = CACurrentMediaTime();
            [video setVideoWithPath:source videoData:nil forKey:@"clip" withType:HJCachesTypeDisk withBlock:^{ dispatch_semaphore_signal(done); }];
            dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
            elapsed = CACurrentMediaTime() - t;
        }];
        [direct addObject:@(elapsed * 1e3)];
        [directMB addObject:@(mb)];

        HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"rv%d", r]]];
        [cache diskCacheForType:HJResourceTypeVideo];
        mb = [self peakMBDuring:^{
            CFTimeInterval t = CACurrentMediaTime();
            [cache setFileAtPath:source forKey:@"clip" type:nil extendedData:nil completion:nil];
            [self drain:cache];
            elapsed = CACurrentMediaTime() - t;
        }];
        XCTAssertNotNil([cache fileURLForKey:@"clip" type:HJResourceTypeVideo]);
        [resource addObject:@(elapsed * 1e3)];
        [resourceMB addObject:@(mb)];
    }
    [self report:@"store_video_50MB_direct" value:HJResMedian(direct) unit:@"ms"];
    [self report:@"store_video_50MB_resource" value:HJResMedian(resource) unit:@"ms"];
    [self report:@"store_video_50MB_direct_peak" value:HJResMedian(directMB) unit:@"MB"];
    [self report:@"store_video_50MB_resource_peak" value:HJResMedian(resourceMB) unit:@"MB"];
}

#pragma mark - Read

/// 200 images of ~100KB decoded from disk (memory cache cleared): HJImageCache vs HJResourceCache.
- (void)testR05_ReadImageFromDisk {
    NSData *png = [self pngOfSize:CGSizeMake(160, 160)];
    const int n = 200;
    HJImageCache *images = [[HJImageCache alloc] initWithPath:[self pathNamed:@"img"]];
    HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"res"]];
    for (int i = 0; i < n; i++) {
        [images.diskCache setObject:png forKey:[self keyAt:i]];
        [cache setData:png forKey:[self keyAt:i] type:HJResourceTypeImage mimeType:nil extendedData:nil completion:nil];
    }
    [self drain:cache];
    NSMutableArray *direct = [NSMutableArray array], *resource = [NSMutableArray array];
    for (int r = 0; r < kResReps; r++) {
        [images.memoryCache removeAllObjects];
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { XCTAssertNotNil([images getImageForKey:[self keyAt:i] withType:HJCachesTypeAll]); }
        [direct addObject:@((CACurrentMediaTime() - t) / n * 1e6)];

        [cache.imageMemoryCache removeAllObjects];
        t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { XCTAssertNotNil([cache imageForKey:[self keyAt:i]]); }
        [resource addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"read_image_disk_direct" value:HJResMedian(direct) unit:@"us/op"];
    [self report:@"read_image_disk_resource" value:HJResMedian(resource) unit:@"us/op"];
}

/// 500 values of 4KB (stored in the database): HJDiskCache objectForKey vs HJResourceCache dataForKey.
- (void)testR06_ReadData4KB {
    const int n = 500;
    NSMutableData *value = [NSMutableData dataWithLength:4096];
    arc4random_buf(value.mutableBytes, value.length);
    HJDiskCache *disk = [[HJImageCache alloc] initWithPath:[self pathNamed:@"d"]].diskCache;
    HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"r"]];
    for (int i = 0; i < n; i++) {
        [disk setObject:value forKey:[self keyAt:i]];
        [cache setData:value forKey:[self keyAt:i] type:HJResourceTypeOther mimeType:nil extendedData:nil completion:nil];
    }
    [self drain:cache];
    NSMutableArray *direct = [NSMutableArray array], *resource = [NSMutableArray array];
    for (int r = 0; r < kResReps; r++) {
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { XCTAssertNotNil([disk objectForKey:[self keyAt:i]]); }
        [direct addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
        t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { XCTAssertNotNil([cache dataForKey:[self keyAt:i] type:HJResourceTypeOther]); }
        [resource addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"read_4KB_direct" value:HJResMedian(direct) unit:@"us/op"];
    [self report:@"read_4KB_resource" value:HJResMedian(resource) unit:@"us/op"];
}

#pragma mark - Buckets

/// Opening a bucket (its database) on first use, and typesForKey over 4 open buckets.
- (void)testR07_BucketOpenAndTypesForKey {
    NSMutableArray *open = [NSMutableArray array];
    for (int r = 0; r < kResReps; r++) {
        HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"o%d", r]]];
        CFTimeInterval t = CACurrentMediaTime();
        [cache diskCacheForType:HJResourceTypeImage];
        [open addObject:@((CACurrentMediaTime() - t) * 1e3)];
    }
    [self report:@"res_open_bucket" value:HJResMedian(open) unit:@"ms"];

    HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"t"]];
    for (HJResourceType type in @[HJResourceTypeImage, HJResourceTypeVideo, HJResourceTypeAudio, HJResourceTypeOther]) {
        [cache setData:[self mp4OfLength:1024] forKey:[self keyAt:0] type:type mimeType:nil extendedData:nil completion:nil];
    }
    [self drain:cache];
    const int n = 2000;
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kResReps; r++) {
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { XCTAssertEqual([cache typesForKey:[self keyAt:i % 2]].count, (NSUInteger)(i % 2 ? 0 : 4)); }
        [runs addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"res_types_for_key_4_buckets" value:HJResMedian(runs) unit:@"us/op"];
}

/// moveKey:fromType:toType: of a value in the database (4KB) and of files.
- (void)testR08_MoveBetweenTypes {
    HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"m"]];
    NSArray *sizes = @[@4096, @(1024 * 1024), @(20 * 1024 * 1024)];
    NSArray *names = @[@"res_move_4KB", @"res_move_1MB", @"res_move_20MB"];
    for (NSUInteger s = 0; s < sizes.count; s++) {
        NSString *key = [self keyAt:(int)s];
        [cache setData:[self mp4OfLength:[sizes[s] unsignedIntegerValue]] forKey:key type:HJResourceTypeOther mimeType:nil extendedData:nil completion:nil];
        [self drain:cache];
        NSMutableArray *runs = [NSMutableArray array];
        for (int r = 0; r < 200; r++) @autoreleasepool {
            CFTimeInterval t = CACurrentMediaTime();
            BOOL ok = [cache moveKey:key fromType:r % 2 ? HJResourceTypeVideo : HJResourceTypeOther toType:r % 2 ? HJResourceTypeOther : HJResourceTypeVideo];
            [runs addObject:@((CACurrentMediaTime() - t) * 1e6)];
            XCTAssertTrue(ok);
        }
        [self report:names[s] value:HJResMedian(runs) unit:@"us/op"];
    }
}

@end

#endif
