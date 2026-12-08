//
//  HJSDComparisonBenchmarkTests.m
//  HJCacheDemoBenchmarks
//
//  SDWebImage's own image cache against HJCache, through the same SDImageCache protocol calls:
//    sd    SDImageCache with its default SDDiskCache and SDMemoryCache
//    sdhj  SDImageCache with HJDiskCache and HJMemoryCache (SDImageCacheConfig.diskCacheClass / memoryCacheClass)
//    hj    HJCommonCache as the SDImageCache (HJCommonCache+SDAdditions)
//  Decoding is SDWebImage's in every case (SDImageCacheDecodeImageData), so the differences are storage.
//  The weak memory cache of SDImageCache is off: with it, a query after clearing the memory would not read the disk.
//  Prints "BENCH|<config>.<name>|value|unit".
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
#import <sys/stat.h>
#import <fts.h>
#import <QuartzCore/QuartzCore.h>

static const int kCmpReps = 5;

static double HJCmpMedian(NSArray<NSNumber *> *values) {
    NSArray *sorted = [values sortedArrayUsingSelector:@selector(compare:)];
    return sorted.count ? [sorted[sorted.count / 2] doubleValue] : 0;
}

static uint64_t HJCmpFootprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint;
}

/// Bytes allocated on disk (blocks, not file sizes) under `path`.
static uint64_t HJCmpAllocatedBytes(NSString *path) {
    char *paths[] = { (char *)path.fileSystemRepresentation, NULL };
    FTS *fts = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (!fts) return 0;
    uint64_t total = 0;
    FTSENT *entry;
    while ((entry = fts_read(fts))) {
        if (entry->fts_info == FTS_F && entry->fts_statp) total += (uint64_t)entry->fts_statp->st_blocks * 512;
    }
    fts_close(fts);
    return total;
}

/// Bytes allocated by SQLite WAL files ("*-wal") under `path`.
static uint64_t HJCmpWALBytes(NSString *path) {
    uint64_t total = 0;
    NSDirectoryEnumerator *e = [[NSFileManager defaultManager] enumeratorAtPath:path];
    for (NSString *file in e) {
        if (![file hasSuffix:@"-wal"]) continue;
        struct stat st;
        if (stat([path stringByAppendingPathComponent:file].fileSystemRepresentation, &st) == 0) total += (uint64_t)st.st_blocks * 512;
    }
    return total;
}

@interface HJSDComparisonBenchmarkTests : XCTestCase
@end

@implementation HJSDComparisonBenchmarkTests {
    NSString *_workDir;
}

- (void)setUp {
    [super setUp];
    _workDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[@"HJSDCmp-" stringByAppendingString:[NSUUID UUID].UUIDString]];
    [[NSFileManager defaultManager] createDirectoryAtPath:_workDir withIntermediateDirectories:YES attributes:nil error:nil];
}

- (void)tearDown {
    [[NSFileManager defaultManager] removeItemAtPath:_workDir error:nil];
    [super tearDown];
}

- (NSArray<NSString *> *)configs {
    return @[@"sd", @"sdhj", @"hj"];
}

/// A new cache of `config` in its own directory `name`; `outDir` is where its files are.
- (id<SDImageCache>)cacheOfConfig:(NSString *)config named:(NSString *)name directory:(NSString **)outDir {
    NSString *dir = [_workDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@", config, name]];
    if (outDir) *outDir = dir;
    if ([config isEqualToString:@"hj"]) {
        return [[HJCommonCache alloc] initWithPath:dir];
    }
    SDImageCacheConfig *cacheConfig = [SDImageCacheConfig new];
    cacheConfig.shouldUseWeakMemoryCache = NO;
    if ([config isEqualToString:@"sdhj"]) {
        cacheConfig.diskCacheClass = [HJDiskCache class];
        cacheConfig.memoryCacheClass = [HJMemoryCache class];
    }
    return [[SDImageCache alloc] initWithNamespace:@"bench" diskCacheDirectory:dir config:cacheConfig];
}

- (void)report:(NSString *)config name:(NSString *)name value:(double)value unit:(NSString *)unit {
    NSString *full = [NSString stringWithFormat:@"%@.%@", config, name];
    NSLog(@"BENCH|%@|%.3f|%@", full, value, unit);
    printf("BENCH|%s|%.3f|%s\n", full.UTF8String, value, unit.UTF8String);
}

- (double)peakMBDuring:(void (^)(void))block {
    __block atomic_bool running = true;
    __block _Atomic(uint64_t) peak = 0;
    uint64_t base = HJCmpFootprint();
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        while (atomic_load(&running)) {
            uint64_t now = HJCmpFootprint();
            if (now > atomic_load(&peak)) atomic_store(&peak, now);
            usleep(300);
        }
        dispatch_semaphore_signal(done);
    });
    @autoreleasepool { block(); }
    uint64_t now = HJCmpFootprint();
    if (now > atomic_load(&peak)) atomic_store(&peak, now);
    atomic_store(&running, false);
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    uint64_t p = atomic_load(&peak);
    return p > base ? (p - base) / 1048576.0 : 0;
}

- (UIImage *)noiseImageWithSize:(CGSize)size seed:(uint32_t)seed {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(NULL, (size_t)size.width, (size_t)size.height, 8, 0, space,
                                                 kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst);
    CGColorSpaceRelease(space);
    uint8_t *pixels = CGBitmapContextGetData(context);
    size_t total = CGBitmapContextGetBytesPerRow(context) * (size_t)size.height;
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

- (void)store:(int)n image:(UIImage *)image data:(NSData *)data into:(id<SDImageCache>)cache {
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    stored.expectedFulfillmentCount = n;
    for (int i = 0; i < n; i++) {
        [cache storeImage:image imageData:data forKey:[self keyAt:i] cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    }
    [self waitForExpectations:@[stored] timeout:60];
}

- (UIImage *)syncDiskQuery:(id<SDImageCache>)cache key:(NSString *)key data:(NSData **)outData {
    __block UIImage *found = nil;
    __block NSData *foundData = nil;
    [cache queryImageForKey:key options:SDWebImageQueryDiskDataSync context:nil cacheType:SDImageCacheTypeDisk
                 completion:^(UIImage *diskImage, NSData *data, SDImageCacheType cacheType) { found = diskImage; foundData = data; }];
    if (outData) *outData = foundData;
    return found;
}

- (void)clearMemoryOf:(id<SDImageCache>)cache {
    XCTestExpectation *cleared = [self expectationWithDescription:@"cleared"];
    [cache clearWithCacheType:SDImageCacheTypeMemory completion:^{ [cleared fulfill]; }];
    [self waitForExpectations:@[cleared] timeout:10];
}

#pragma mark - Large images (256x256 JPEG, ~200KB)

/// Store to disk, synchronous disk query (decoded), concurrent asynchronous disk queries.
- (void)testC01_LargeImages {
    UIImage *image = [self noiseImageWithSize:CGSizeMake(256, 256) seed:1];
    NSData *jpeg = UIImageJPEGRepresentation(image, 0.9);
    const int n = 100;
    for (NSString *config in self.configs) {
        NSMutableArray *stores = [NSMutableArray array], *syncQueries = [NSMutableArray array];
        NSMutableArray *asyncQueries = [NSMutableArray array], *peaks = [NSMutableArray array];
        for (int r = 0; r < kCmpReps; r++) {
            id<SDImageCache> cache = [self cacheOfConfig:config named:[NSString stringWithFormat:@"c01-%d", r] directory:NULL];
            CFTimeInterval t = CACurrentMediaTime();
            [self store:n image:image data:jpeg into:cache];
            [stores addObject:@((CACurrentMediaTime() - t) / n * 1e6)];

            [self clearMemoryOf:cache];
            t = CACurrentMediaTime();
            for (int i = 0; i < n; i++) @autoreleasepool {
                NSData *data = nil;
                XCTAssertNotNil([self syncDiskQuery:cache key:[self keyAt:i] data:&data]);
                XCTAssertEqual(data.length, jpeg.length);
            }
            [syncQueries addObject:@((CACurrentMediaTime() - t) / n * 1e6)];

            [self clearMemoryOf:cache];
            __block CFTimeInterval elapsed = 0;
            double mb = [self peakMBDuring:^{
                XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
                queried.expectedFulfillmentCount = n;
                CFTimeInterval t2 = CACurrentMediaTime();
                for (int i = 0; i < n; i++) {
                    [cache queryImageForKey:[self keyAt:i] options:0 context:nil cacheType:SDImageCacheTypeAll
                                 completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
                        XCTAssertNotNil(found);
                        [queried fulfill];
                    }];
                }
                [self waitForExpectations:@[queried] timeout:60];
                elapsed = CACurrentMediaTime() - t2;
            }];
            [asyncQueries addObject:@(elapsed / n * 1e6)];
            [peaks addObject:@(mb)];
        }
        [self report:config name:@"large_store_disk" value:HJCmpMedian(stores) unit:@"us/op"];
        [self report:config name:@"large_query_disk_sync" value:HJCmpMedian(syncQueries) unit:@"us/op"];
        [self report:config name:@"large_query_disk_async_100" value:HJCmpMedian(asyncQueries) unit:@"us/op"];
        [self report:config name:@"large_query_disk_async_100_peak" value:HJCmpMedian(peaks) unit:@"MB"];
    }
}

#pragma mark - Small images (48x48 JPEG, ~7KB: thumbnails, avatars)

/// Store, synchronous disk query, space on disk, and opening the cache again with the entries in it.
- (void)testC02_SmallImages {
    UIImage *image = [self noiseImageWithSize:CGSizeMake(48, 48) seed:2];
    NSData *jpeg = UIImageJPEGRepresentation(image, 0.9);
    const int n = 1000;
    [self report:@"all" name:@"small_image_bytes" value:jpeg.length unit:@"B"];
    for (NSString *config in self.configs) {
        NSMutableArray *stores = [NSMutableArray array], *queries = [NSMutableArray array];
        NSMutableArray *disk = [NSMutableArray array], *wal = [NSMutableArray array];
        NSMutableArray *opens = [NSMutableArray array], *firstQueries = [NSMutableArray array], *closes = [NSMutableArray array];
        double idleDisk = 0, idleWAL = 0;
        for (int r = 0; r < kCmpReps; r++) {
            NSString *dir = nil;
            NSString *name = [NSString stringWithFormat:@"c02-%d", r];
            @autoreleasepool {
                id<SDImageCache> cache = [self cacheOfConfig:config named:name directory:&dir];
                CFTimeInterval t = CACurrentMediaTime();
                [self store:n image:image data:jpeg into:cache];
                [stores addObject:@((CACurrentMediaTime() - t) / n * 1e6)];

                [self clearMemoryOf:cache];
                t = CACurrentMediaTime();
                for (int i = 0; i < n; i++) @autoreleasepool {
                    XCTAssertNotNil([self syncDiskQuery:cache key:[self keyAt:i] data:NULL]);
                }
                [queries addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
                [disk addObject:@(HJCmpAllocatedBytes(dir) / 1048576.0)];
                [wal addObject:@(HJCmpWALBytes(dir) / 1048576.0)];
                if (r == 0) {
                    // a few seconds without any access, the cache still open
                    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:4]];
                    idleDisk = HJCmpAllocatedBytes(dir) / 1048576.0;
                    idleWAL = HJCmpWALBytes(dir) / 1048576.0;
                }
            }
            // let the instance go (HJDiskCache keeps one instance per path while it is alive)
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];

            // open, first query, close: separately (closing a database can merge its WAL)
            CFTimeInterval t = CACurrentMediaTime();
            @autoreleasepool {
                id<SDImageCache> cache = [self cacheOfConfig:config named:name directory:NULL];
                [opens addObject:@((CACurrentMediaTime() - t) * 1e3)];
                CFTimeInterval tq = CACurrentMediaTime();
                XCTAssertNotNil([self syncDiskQuery:cache key:[self keyAt:n / 2] data:NULL]);
                [firstQueries addObject:@((CACurrentMediaTime() - tq) * 1e3)];
                t = CACurrentMediaTime();
            }
            [closes addObject:@((CACurrentMediaTime() - t) * 1e3)];
        }
        [self report:config name:@"small_store_disk" value:HJCmpMedian(stores) unit:@"us/op"];
        [self report:config name:@"small_query_disk_sync" value:HJCmpMedian(queries) unit:@"us/op"];
        [self report:config name:@"small_1000_on_disk" value:HJCmpMedian(disk) unit:@"MB"];
        [self report:config name:@"small_1000_wal" value:HJCmpMedian(wal) unit:@"MB"];
        [self report:config name:@"small_1000_on_disk_idle_4s" value:idleDisk unit:@"MB"];
        [self report:config name:@"small_1000_wal_idle_4s" value:idleWAL unit:@"MB"];
        [self report:config name:@"small_reopen_open" value:HJCmpMedian(opens) unit:@"ms"];
        [self report:config name:@"small_reopen_first_query" value:HJCmpMedian(firstQueries) unit:@"ms"];
        [self report:config name:@"small_reopen_close" value:HJCmpMedian(closes) unit:@"ms"];
    }
}

#pragma mark - Memory hit, contains, remove

- (void)testC03_MemoryContainsRemove {
    UIImage *image = [self noiseImageWithSize:CGSizeMake(48, 48) seed:3];
    NSData *jpeg = UIImageJPEGRepresentation(image, 0.9);
    const int n = 500;
    for (NSString *config in self.configs) {
        NSMutableArray *memory = [NSMutableArray array], *contains = [NSMutableArray array], *removes = [NSMutableArray array];
        for (int r = 0; r < kCmpReps; r++) {
            id<SDImageCache> cache = [self cacheOfConfig:config named:[NSString stringWithFormat:@"c03-%d", r] directory:NULL];
            XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
            stored.expectedFulfillmentCount = n;
            for (int i = 0; i < n; i++) {
                [cache storeImage:image imageData:jpeg forKey:[self keyAt:i] cacheType:SDImageCacheTypeAll completion:^{ [stored fulfill]; }];
            }
            [self waitForExpectations:@[stored] timeout:60];

            // memory hits answer synchronously
            const int rounds = 20;
            CFTimeInterval t = CACurrentMediaTime();
            for (int k = 0; k < rounds; k++) {
                for (int i = 0; i < n; i++) @autoreleasepool {
                    __block UIImage *found = nil;
                    [cache queryImageForKey:[self keyAt:i] options:0 context:nil cacheType:SDImageCacheTypeAll
                                 completion:^(UIImage *memoryImage, NSData *data, SDImageCacheType cacheType) { found = memoryImage; }];
                    XCTAssertNotNil(found);
                }
            }
            [memory addObject:@((CACurrentMediaTime() - t) / (n * rounds) * 1e9)];

            XCTestExpectation *checked = [self expectationWithDescription:@"contains"];
            checked.expectedFulfillmentCount = n;
            t = CACurrentMediaTime();
            for (int i = 0; i < n; i++) {
                [cache containsImageForKey:[self keyAt:i] cacheType:SDImageCacheTypeDisk completion:^(SDImageCacheType type) {
                    XCTAssertEqual(type, SDImageCacheTypeDisk);
                    [checked fulfill];
                }];
            }
            [self waitForExpectations:@[checked] timeout:60];
            [contains addObject:@((CACurrentMediaTime() - t) / n * 1e6)];

            XCTestExpectation *removed = [self expectationWithDescription:@"removed"];
            removed.expectedFulfillmentCount = n;
            t = CACurrentMediaTime();
            for (int i = 0; i < n; i++) {
                [cache removeImageForKey:[self keyAt:i] cacheType:SDImageCacheTypeAll completion:^{ [removed fulfill]; }];
            }
            [self waitForExpectations:@[removed] timeout:60];
            [removes addObject:@((CACurrentMediaTime() - t) / n * 1e6)];
        }
        [self report:config name:@"memory_hit_query" value:HJCmpMedian(memory) unit:@"ns/op"];
        [self report:config name:@"contains_disk" value:HJCmpMedian(contains) unit:@"us/op"];
        [self report:config name:@"remove" value:HJCmpMedian(removes) unit:@"us/op"];
    }
}

@end
