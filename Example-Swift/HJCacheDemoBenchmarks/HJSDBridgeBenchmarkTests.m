//
//  HJSDBridgeBenchmarkTests.m
//  HJCacheDemoBenchmarks
//
//  The SDWebImage bridge through SDWebImage's own protocols only (the same calls exist in older
//  versions), so Scripts/bench-compare.sh can compare refs. Prints "BENCH|name|value|unit".
//

#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>
#if __has_include(<HJCache/HJCacheSDBridge.h>)
#import <HJCache/HJCache.h>
#import <HJCache/HJCacheSDBridge.h>
#else
#import "HJCache.h"
#import "HJCacheSDBridge.h"
#endif
#import <mach/mach.h>
#import <stdatomic.h>
#import <QuartzCore/QuartzCore.h>

static const int kSDReps = 5;

static double HJSDMedian(NSArray<NSNumber *> *values) {
    NSArray *sorted = [values sortedArrayUsingSelector:@selector(compare:)];
    return sorted.count ? [sorted[sorted.count / 2] doubleValue] : 0;
}

static uint64_t HJSDFootprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint;
}

@interface HJSDBridgeBenchmarkTests : XCTestCase
@end

@implementation HJSDBridgeBenchmarkTests {
    NSString *_workDir;
}

- (void)setUp {
    [super setUp];
    _workDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"HJSDBench-" stringByAppendingString:[NSUUID UUID].UUIDString]];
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
    uint64_t base = HJSDFootprint();
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        while (atomic_load(&running)) {
            uint64_t now = HJSDFootprint();
            if (now > atomic_load(&peak)) atomic_store(&peak, now);
            usleep(300);
        }
        dispatch_semaphore_signal(done);
    });
    @autoreleasepool { block(); }
    uint64_t now = HJSDFootprint();
    if (now > atomic_load(&peak)) atomic_store(&peak, now);
    atomic_store(&running, false);
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    uint64_t p = atomic_load(&peak);
    return p > base ? (p - base) / 1048576.0 : 0;
}

- (NSData *)randomDataOfLength:(NSUInteger)length {
    NSMutableData *data = [NSMutableData dataWithLength:length];
    arc4random_buf(data.mutableBytes, length);
    return data;
}

- (UIImage *)noiseImageWithSize:(CGSize)size {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(NULL, (size_t)size.width, (size_t)size.height, 8, 0, space,
                                                 kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst);
    CGColorSpaceRelease(space);
    uint8_t *pixels = CGBitmapContextGetData(context);
    size_t total = CGBitmapContextGetBytesPerRow(context) * (size_t)size.height;
    uint32_t seed = 12345;
    for (size_t i = 0; i < total; i++) { seed = seed * 1664525u + 1013904223u; pixels[i] = (uint8_t)(seed >> 24); }
    CGImageRef cgImage = CGBitmapContextCreateImage(context);
    UIImage *image = [UIImage imageWithCGImage:cgImage];
    CGImageRelease(cgImage);
    CGContextRelease(context);
    return image;
}

- (NSString *)keyAt:(int)i {
    return [NSString stringWithFormat:@"https://example.com/img/%d.jpg?x=1", i];
}

#pragma mark - SDDiskCache (HJDiskCache)

/// setData / dataForKey of 1MB values (the bytes SDImageCache hands to its disk cache).
- (void)testS01_DiskCacheData1MB {
    const int n = 50;
    NSData *value = [self randomDataOfLength:1024 * 1024];
    NSMutableArray *writes = [NSMutableArray array], *reads = [NSMutableArray array], *peaks = [NSMutableArray array];
    for (int r = 0; r < kSDReps; r++) {
        HJDiskCache *disk = [[HJDiskCache alloc] initWithCachePath:[self pathNamed:[NSString stringWithFormat:@"s01-%d", r]] config:[SDImageCacheConfig new]];
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { [disk setData:value forKey:[self keyAt:i]]; }
        [writes addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
        __block CFTimeInterval elapsed = 0;
        double mb = [self peakMBDuring:^{
            CFTimeInterval t2 = CACurrentMediaTime();
            for (int i = 0; i < n; i++) @autoreleasepool { XCTAssertEqual([disk dataForKey:[self keyAt:i]].length, value.length); }
            elapsed = CACurrentMediaTime() - t2;
        }];
        [reads addObject:@(elapsed / n * 1e6)];
        [peaks addObject:@(mb)];
    }
    [self report:@"sd_disk_setData_1MB" value:HJSDMedian(writes) unit:@"us/op"];
    [self report:@"sd_disk_dataForKey_1MB" value:HJSDMedian(reads) unit:@"us/op"];
    [self report:@"sd_disk_dataForKey_1MB_peak" value:HJSDMedian(peaks) unit:@"MB"];
}

/// setExtendedData:forKey: on 5MB entries (SDImageCache does this when an image has sd_extendedObject).
- (void)testS02_DiskCacheSetExtendedData5MB {
    const int n = 10;
    NSData *value = [self randomDataOfLength:5 * 1024 * 1024];
    NSData *extended = [@"extended" dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kSDReps; r++) {
        HJDiskCache *disk = [[HJDiskCache alloc] initWithCachePath:[self pathNamed:[NSString stringWithFormat:@"s02-%d", r]] config:[SDImageCacheConfig new]];
        for (int i = 0; i < n; i++) [disk setData:value forKey:[self keyAt:i]];
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool { [disk setExtendedData:extended forKey:[self keyAt:i]]; }
        [runs addObject:@((CACurrentMediaTime() - t) / n * 1e3)];
        XCTAssertEqualObjects([disk extendedDataForKey:[self keyAt:0]], extended);
    }
    [self report:@"sd_disk_setExtendedData_5MB" value:HJSDMedian(runs) unit:@"ms/op"];
}

#pragma mark - SDImageCache (HJCommonCache)

/// storeImage to disk with its 200KB JPEG data, then a synchronous disk query (memory cleared) that decodes it.
- (void)testS03_CommonCacheStoreAndQueryDisk {
    UIImage *image = [self noiseImageWithSize:CGSizeMake(256, 256)];
    NSData *jpeg = UIImageJPEGRepresentation(image, 0.9);
    const int n = 100;
    NSMutableArray *stores = [NSMutableArray array], *queries = [NSMutableArray array];
    for (int r = 0; r < kSDReps; r++) {
        HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"s03-%d", r]]];
        XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
        stored.expectedFulfillmentCount = n;
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) {
            [cache storeImage:image imageData:jpeg forKey:[self keyAt:i] cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
        }
        [self waitForExpectations:@[stored] timeout:30];
        [stores addObject:@((CACurrentMediaTime() - t) / n * 1e6)];

        [cache.memoryCache removeAllObjects];
        t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) @autoreleasepool {
            __block UIImage *found = nil;
            [cache queryImageForKey:[self keyAt:i] options:SDWebImageQueryDiskDataSync context:nil cacheType:SDImageCacheTypeDisk
                         completion:^(UIImage *diskImage, NSData *data, SDImageCacheType cacheType) { found = diskImage; }];
            XCTAssertNotNil(found);
        }
        [queries addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"sd_common_store_disk_200KB" value:HJSDMedian(stores) unit:@"us/op"];
    [self report:@"sd_common_query_disk_sync_200KB" value:HJSDMedian(queries) unit:@"us/op"];
}

/// Asynchronous disk query of the data only (memory hit, SDWebImageQueryMemoryData), 100KB values.
- (void)testS04_CommonCacheQueryDiskDataAsync {
    UIImage *image = [self noiseImageWithSize:CGSizeMake(8, 8)];
    NSData *value = [self randomDataOfLength:100 * 1024];
    const int n = 200;
    NSMutableArray *runs = [NSMutableArray array];
    for (int r = 0; r < kSDReps; r++) {
        HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"s04-%d", r]]];
        XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
        stored.expectedFulfillmentCount = n;
        for (int i = 0; i < n; i++) {
            [cache storeImage:image imageData:value forKey:[self keyAt:i] cacheType:SDImageCacheTypeAll completion:^{ [stored fulfill]; }];
        }
        [self waitForExpectations:@[stored] timeout:30];

        XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
        queried.expectedFulfillmentCount = n;
        CFTimeInterval t = CACurrentMediaTime();
        for (int i = 0; i < n; i++) {
            [cache queryImageForKey:[self keyAt:i] options:SDWebImageQueryMemoryData context:nil cacheType:SDImageCacheTypeAll
                         completion:^(UIImage *memoryImage, NSData *data, SDImageCacheType cacheType) {
                XCTAssertEqual(data.length, value.length);
                [queried fulfill];
            }];
        }
        [self waitForExpectations:@[queried] timeout:30];
        [runs addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
    }
    [self report:@"sd_common_query_data_async_100KB" value:HJSDMedian(runs) unit:@"us/op"];
}

/// Stores of images without data (encoded by the cache: PNG, 512x512 with alpha) while other images are queried
/// from disk: latency of those queries, from the call to the completion.
- (void)testS05_QueryLatencyWhileEncodingStores {
    UIImage *small = [self noiseImageWithSize:CGSizeMake(64, 64)];
    NSData *smallJPEG = UIImageJPEGRepresentation(small, 0.9);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.opaque = NO;
    format.scale = 1;
    UIImage *noise = [self noiseImageWithSize:CGSizeMake(512, 512)];
    UIImage *withAlpha = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(512, 512) format:format] imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [noise drawAtPoint:CGPointZero blendMode:kCGBlendModeNormal alpha:0.6];
    }];
    const int stores = 10, queries = 40;
    NSMutableArray *p50s = [NSMutableArray array], *maxs = [NSMutableArray array], *storeTimes = [NSMutableArray array];
    for (int r = 0; r < kSDReps; r++) {
        HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"s05-%d", r]]];
        XCTestExpectation *prepared = [self expectationWithDescription:@"prepared"];
        prepared.expectedFulfillmentCount = queries;
        for (int i = 0; i < queries; i++) {
            [cache storeImage:small imageData:smallJPEG forKey:[self keyAt:i] cacheType:SDImageCacheTypeDisk completion:^{ [prepared fulfill]; }];
        }
        [self waitForExpectations:@[prepared] timeout:30];

        XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
        stored.expectedFulfillmentCount = stores;
        XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
        queried.expectedFulfillmentCount = queries;
        NSMutableArray<NSNumber *> *latencies = [NSMutableArray array];
        CFTimeInterval start = CACurrentMediaTime();
        __block CFTimeInterval storesDone = 0;
        __block int storedCount = 0;
        for (int i = 0; i < stores; i++) {
            [cache storeImage:withAlpha imageData:nil forKey:[NSString stringWithFormat:@"encoded-%d", i] cacheType:SDImageCacheTypeDisk completion:^{
                if (++storedCount == stores) storesDone = CACurrentMediaTime() - start;
                [stored fulfill];
            }];
        }
        for (int i = 0; i < queries; i++) {
            CFTimeInterval asked = CACurrentMediaTime();
            [cache queryImageForKey:[self keyAt:i] options:0 context:nil cacheType:SDImageCacheTypeDisk
                         completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
                XCTAssertNotNil(found);
                [latencies addObject:@((CACurrentMediaTime() - asked) * 1e3)];
                [queried fulfill];
            }];
        }
        [self waitForExpectations:@[stored, queried] timeout:60];
        NSArray *sorted = [latencies sortedArrayUsingSelector:@selector(compare:)];
        [p50s addObject:sorted[sorted.count / 2]];
        [maxs addObject:sorted.lastObject];
        [storeTimes addObject:@(storesDone * 1e3)];
    }
    [self report:@"sd_common_query_while_encoding_p50" value:HJSDMedian(p50s) unit:@"ms"];
    [self report:@"sd_common_query_while_encoding_max" value:HJSDMedian(maxs) unit:@"ms"];
    [self report:@"sd_common_store_10_encoded_512px_total" value:HJSDMedian(storeTimes) unit:@"ms"];
}

/// The call itself (what the calling thread waits for) and the whole store, with and without an extended object, and
/// for data without an image.
- (void)testS06_StoreCallWithExtendedObject {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"s06"]];
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(32, 32)];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) { [context fillRect:CGRectMake(0, 0, 16, 16)]; }];
    NSData *data = UIImagePNGRepresentation(image);
    NSArray *names = @[@"plain", @"extended", @"data_only"];
    const int n = 100;
    for (int mode = 0; mode < 3; mode++) {
        image.sd_extendedObject = mode == 1 ? @{@"url": @"https://example.com/a.png", @"etag": @"0123456789abcdef", @"size": @1024} : nil;
        NSMutableArray *calls = [NSMutableArray array], *totals = [NSMutableArray array];
        for (int r = 0; r < 20; r++) @autoreleasepool {
            XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
            stored.expectedFulfillmentCount = n;
            CFTimeInterval t = CACurrentMediaTime();
            for (int i = 0; i < n; i++) {
                [cache storeImage:mode == 2 ? nil : image imageData:data forKey:[NSString stringWithFormat:@"k%d", i]
                        cacheType:SDImageCacheTypeAll completion:^{ [stored fulfill]; }];
            }
            [calls addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
            [self waitForExpectations:@[stored] timeout:30];
            [totals addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
        }
        [self report:[@"sd_store_call_" stringByAppendingString:names[mode]] value:HJSDMedian(calls) unit:@"us/op"];
        [self report:[@"sd_store_total_" stringByAppendingString:names[mode]] value:HJSDMedian(totals) unit:@"us/op"];
    }
}

@end
