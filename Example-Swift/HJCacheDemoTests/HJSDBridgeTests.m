//
//  HJSDBridgeTests.m
//  HJCacheTests
//
//  The SDWebImage adapters: HJMemoryCache as SDMemoryCache, HJDiskCache as SDDiskCache,
//  HJCommonCache as SDImageCache. SDWebImage treats 0 as "no limit" in its configuration.
//

#import "HJCacheTestCase.h"
#import <stdatomic.h>
#import <sys/stat.h>

#if __has_include(<HJCache/HJCacheSDBridge.h>)
#import <HJCache/HJCacheSDBridge.h>
#else
#import "HJCacheSDBridge.h"
#endif

@interface HJDiskCache (HJTestFailedClear)
- (BOOL)_setValue:(NSData *)value filename:(NSString *)filename extendedData:(NSData *)extendedData forKey:(NSString *)key;
- (void)_writeAsync:(dispatch_block_t)block;
@end

@interface HJCommonCache (HJTestFailedClear)
- (id)_beginWriteTokenForKey:(NSString *)key memoryObject:(id)object cost:(NSUInteger)cost updateMemory:(BOOL)updateMemory;
- (void)_finishWriteToken:(id)token diskChange:(BOOL (^)(void))diskChange;
@end

@interface HJSDBridgeTests : HJCacheTestCase
@end

/// Decodes like SDImageIOCoder, but the first decode after `arm` signals `decoding` and waits for `go`:
/// holds a disk query of the bridge between its disk read and its memory update.
@interface HJGateCoder : NSObject <SDImageCoder>
@property (nonatomic, strong) dispatch_semaphore_t decoding;
@property (nonatomic, strong) dispatch_semaphore_t go;
- (void)arm;
@end

@implementation HJGateCoder {
    atomic_bool _armed;
}
- (void)arm { atomic_store(&_armed, true); }
- (BOOL)canDecodeFromData:(NSData *)data { return [SDImageIOCoder.sharedCoder canDecodeFromData:data]; }
- (UIImage *)decodedImageWithData:(NSData *)data options:(SDImageCoderOptions *)options {
    if (atomic_exchange(&_armed, false)) {
        dispatch_semaphore_signal(self.decoding);
        dispatch_semaphore_wait(self.go, DISPATCH_TIME_FOREVER);
    }
    return [SDImageIOCoder.sharedCoder decodedImageWithData:data options:options];
}
- (BOOL)canEncodeToFormat:(SDImageFormat)format { return NO; }
- (NSData *)encodedDataWithImage:(UIImage *)image format:(SDImageFormat)format options:(SDImageCoderOptions *)options { return nil; }
@end

/// Encodes like SDImageIOCoder, but the encoding of `gated` signals `gatedStarted` and waits for `go`; counts the
/// encodings of other images that start while `gated` is held.
@interface HJGateEncoder : NSObject <SDImageCoder>
@property (atomic, strong) UIImage *gated;
@property (nonatomic, strong) dispatch_semaphore_t gatedStarted;
@property (nonatomic, strong) dispatch_semaphore_t go;
@property (readonly) NSInteger othersWhileHeld;
@end

@implementation HJGateEncoder {
    atomic_bool _holding;
    atomic_long _others;
}
- (instancetype)init {
    self = [super init];
    _gatedStarted = dispatch_semaphore_create(0);
    _go = dispatch_semaphore_create(0);
    return self;
}
- (NSInteger)othersWhileHeld { return atomic_load(&_others); }
- (BOOL)canDecodeFromData:(NSData *)data { return NO; }
- (UIImage *)decodedImageWithData:(NSData *)data options:(SDImageCoderOptions *)options { return nil; }
- (BOOL)canEncodeToFormat:(SDImageFormat)format { return format == SDImageFormatPNG || format == SDImageFormatJPEG; }
- (NSData *)encodedDataWithImage:(UIImage *)image format:(SDImageFormat)format options:(SDImageCoderOptions *)options {
    if (image == self.gated) {
        atomic_store(&_holding, true);
        dispatch_semaphore_signal(self.gatedStarted);
        dispatch_semaphore_wait(self.go, HJTestGateDeadline());
        atomic_store(&_holding, false);
    } else if (atomic_load(&_holding)) {
        atomic_fetch_add(&_others, 1);
    }
    return [SDImageIOCoder.sharedCoder encodedDataWithImage:image format:format options:options];
}
@end

/// An encoder that runs a sync disk query of the cache while it encodes (callback into the cache from a coder).
@interface HJQueryingEncoder : NSObject <SDImageCoder>
@property (nonatomic, weak) HJCommonCache *cache;
@property (atomic) BOOL queried;
@end

@implementation HJQueryingEncoder
- (BOOL)canDecodeFromData:(NSData *)data { return NO; }
- (UIImage *)decodedImageWithData:(NSData *)data options:(SDImageCoderOptions *)options { return nil; }
- (BOOL)canEncodeToFormat:(SDImageFormat)format { return format == SDImageFormatPNG || format == SDImageFormatJPEG; }
- (NSData *)encodedDataWithImage:(UIImage *)image format:(SDImageFormat)format options:(SDImageCoderOptions *)options {
    [self.cache queryImageForKey:@"k" options:SDWebImageQueryDiskDataSync context:nil cacheType:SDImageCacheTypeDisk
                      completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) { self.queried = YES; }];
    return [SDImageIOCoder.sharedCoder encodedDataWithImage:image format:format options:options];
}
@end

@implementation HJSDBridgeTests

- (HJDiskCache *)diskCacheNamed:(NSString *)name config:(SDImageCacheConfig *)config {
    HJDiskCache *cache = [[HJDiskCache alloc] initWithCachePath:[self pathNamed:name] config:config];
    XCTAssertNotNil(cache);
    return cache;
}

#pragma mark - SDMemoryCache

- (void)testZeroMemoryLimitsMeanUnlimited {
    SDImageCacheConfig *config = [SDImageCacheConfig new];
    config.maxMemoryCount = 0;
    config.maxMemoryCost = 0;
    HJMemoryCache *cache = [[HJMemoryCache alloc] initWithConfig:config];
    
    for (int i = 0; i < 20; i++) {
        [cache setObject:@(i) forKey:@(i) cost:1024];
    }
    [NSThread sleepForTimeInterval:0.3]; // let any asynchronous trim run
    
    XCTAssertEqual(cache.totalCount, (NSUInteger)20);
    XCTAssertNotNil([cache objectForKey:@5]);
}

- (void)testMemoryCountLimitIsApplied {
    SDImageCacheConfig *config = [SDImageCacheConfig new];
    config.maxMemoryCount = 3;
    HJMemoryCache *cache = [[HJMemoryCache alloc] initWithConfig:config];
    cache.autoTrimInterval = 0; // only the trim after a write can do it
    
    for (int i = 0; i < 6; i++) {
        [cache setObject:@(i) forKey:@(i) cost:1];
    }
    
    XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCount <= 3; } timeout:kHJTestHangTimeout]);
}

- (void)testMemoryCostLimitIsApplied {
    SDImageCacheConfig *config = [SDImageCacheConfig new];
    config.maxMemoryCost = 100;
    HJMemoryCache *cache = [[HJMemoryCache alloc] initWithConfig:config];
    cache.autoTrimInterval = 0; // only the trim after a write can do it
    
    for (int i = 0; i < 6; i++) {
        [cache setObject:@(i) forKey:@(i) cost:60];
    }
    
    XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCost <= 100; } timeout:kHJTestHangTimeout]);
}

#pragma mark - SDDiskCache

- (void)testDiskDataRoundTrip {
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:[SDImageCacheConfig new]];
    NSData *data = [self dataOfLength:300 seed:1];
    
    [cache setData:data forKey:@"k"];
    
    XCTAssertTrue([cache containsDataForKey:@"k"]);
    XCTAssertEqualObjects([cache dataForKey:@"k"], data);
    
    [cache removeDataForKey:@"k"];
    XCTAssertFalse([cache containsDataForKey:@"k"]);
}

- (void)testExtendedDataRoundTrip {
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:[SDImageCacheConfig new]];
    NSData *ext = [@"extra" dataUsingEncoding:NSUTF8StringEncoding];
    [cache setData:[self dataOfLength:100 seed:1] forKey:@"k"];
    
    [cache setExtendedData:ext forKey:@"k"];
    
    XCTAssertEqualObjects([cache extendedDataForKey:@"k"], ext);
}

- (void)testCachePathPointsAtTheStoredFile {
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:[SDImageCacheConfig new]];
    [cache setData:[self dataOfLength:100 seed:1] forKey:@"k"];
    
    NSString *path = [cache cachePathForKey:@"k"];
    
    XCTAssertNotNil(path);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:path], @"no file at %@", path);
}

- (void)testStoredFileIsTheDataItself {
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:[SDImageCacheConfig new]];
    NSData *data = [self dataOfLength:4000 seed:3];
    [cache setData:data forKey:@"k"];
    
    NSString *path = [cache cachePathForKey:@"k"];
    
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:path], data, @"the file should hold the data, not an archive");
}

- (void)testEntriesArchivedByEarlierVersionsAreStillRead {
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:[SDImageCacheConfig new]];
    NSData *data = [self dataOfLength:3000 seed:4];
    [cache setObject:data forKey:@"old"]; // how earlier versions stored it: an NSKeyedArchiver archive
    
    XCTAssertEqualObjects([cache dataForKey:@"old"], data);
    XCTAssertTrue([cache containsDataForKey:@"old"]);
}

- (void)testDataThatLooksLikeAPlistIsReturnedAsIs {
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:[SDImageCacheConfig new]];
    NSMutableData *data = [[@"bplist00" dataUsingEncoding:NSASCIIStringEncoding] mutableCopy];
    [data appendData:[self dataOfLength:100 seed:5]];
    [cache setData:data forKey:@"k"];
    
    XCTAssertEqualObjects([cache dataForKey:@"k"], data);
}

- (void)testSetExtendedDataDoesNotRewriteTheValue {
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:[SDImageCacheConfig new]];
    NSData *data = [self dataOfLength:200 * 1024 seed:6];
    [cache setData:data forKey:@"k"];
    NSString *path = [cache cachePathForKey:@"k"];
    NSNumber *fileNumber = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL][NSFileSystemFileNumber];
    NSData *ext = [@"extra" dataUsingEncoding:NSUTF8StringEncoding];
    
    [cache setExtendedData:ext forKey:@"k"];
    
    XCTAssertEqualObjects([cache cachePathForKey:@"k"], path);
    XCTAssertEqualObjects([[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL][NSFileSystemFileNumber], fileNumber,
                          @"the data file was rewritten");
    XCTAssertEqualObjects([cache extendedDataForKey:@"k"], ext);
    XCTAssertEqualObjects([cache dataForKey:@"k"], data);
    
    [cache setExtendedData:nil forKey:@"k"];
    XCTAssertNil([cache extendedDataForKey:@"k"]);
    XCTAssertEqualObjects([cache dataForKey:@"k"], data);
}

- (void)testSetExtendedDataWithoutAnEntryStoresNothing {
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:[SDImageCacheConfig new]];
    
    [cache setExtendedData:[@"extra" dataUsingEncoding:NSUTF8StringEncoding] forKey:@"missing"];
    
    XCTAssertFalse([cache containsDataForKey:@"missing"]);
    XCTAssertEqual([cache totalCount], 0);
}

- (void)testCachePathOfAValueStoredInTheDatabaseIsNil {
    // a Mixed cache (e.g. HJCommonCache's) keeps small values in the database: there is no file to point at
    HJDiskCache *cache = [[HJDiskCache alloc] initWithPath:[self pathNamed:@"m"] inlineThreshold:1024];
    [cache setData:[self dataOfLength:100 seed:1] forKey:@"small"];
    NSData *large = [self dataOfLength:5000 seed:2];
    [cache setData:large forKey:@"large"];
    
    XCTAssertNil([cache cachePathForKey:@"small"]);
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:[cache cachePathForKey:@"large"]], large);
    XCTAssertNotNil([cache cachePathForKey:@"absent"], @"where an absent key would be stored");
}

- (void)testDefaultConfigDoesNotWipeTheCacheOnExpiry {
    SDImageCacheConfig *config = [SDImageCacheConfig new]; // maxDiskSize == 0 means "no limit"
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:config];
    NSData *data = [self dataOfLength:500 seed:1];
    [cache setData:data forKey:@"k"];
    
    [cache removeExpiredData];
    
    XCTAssertEqualObjects([cache dataForKey:@"k"], data);
}

- (void)testNegativeMaxAgeMeansNeverExpire {
    SDImageCacheConfig *config = [SDImageCacheConfig new];
    config.maxDiskAge = -1;
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:config];
    [cache setData:[self dataOfLength:500 seed:1] forKey:@"k"];
    
    [cache removeExpiredData];
    
    XCTAssertTrue([cache containsDataForKey:@"k"]);
}

- (void)testMaxDiskSizeIsEnforced {
    SDImageCacheConfig *config = [SDImageCacheConfig new];
    config.maxDiskSize = 1500;
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:config];
    for (int i = 0; i < 6; i++) {
        [cache setData:[self dataOfLength:1000 seed:i] forKey:[NSString stringWithFormat:@"k%d", i]];
    }
    
    [cache removeExpiredData];
    
    XCTAssertLessThanOrEqual([cache totalCost], 1500);
    XCTAssertGreaterThan([cache totalCount], 0);
}

- (void)testRemoveAllData {
    HJDiskCache *cache = [self diskCacheNamed:@"d" config:[SDImageCacheConfig new]];
    [cache setData:[self dataOfLength:10 seed:1] forKey:@"a"];
    [cache setData:[self dataOfLength:10 seed:2] forKey:@"b"];
    
    [cache removeAllData];
    
    XCTAssertEqual([cache totalCount], 0);
}

#pragma mark - SDImageCache

- (void)testStoreQueryContainsAndRemoveThroughTheSDInterface {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    XCTAssertNotNil(cache);
    UIImage *image = [self imageWithSize:CGSizeMake(32, 32) opaque:YES];
    
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:image imageData:nil forKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    
    XCTestExpectation *contains = [self expectationWithDescription:@"contains"];
    [cache containsImageForKey:@"k" cacheType:SDImageCacheTypeAll completion:^(SDImageCacheType containsCacheType) {
        XCTAssertNotEqual(containsCacheType, SDImageCacheTypeNone);
        [contains fulfill];
    }];
    [self waitForExpectations:@[contains] timeout:kHJTestHangTimeout];
    
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNotNil(found);
        [queried fulfill];
    }];
    [self waitForExpectations:@[queried] timeout:kHJTestHangTimeout];
    
    XCTestExpectation *removed = [self expectationWithDescription:@"removed"];
    [cache removeImageForKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [removed fulfill]; }];
    [self waitForExpectations:@[removed] timeout:kHJTestHangTimeout];
    
    XCTestExpectation *gone = [self expectationWithDescription:@"gone"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNil(found);
        [gone fulfill];
    }];
    [self waitForExpectations:@[gone] timeout:kHJTestHangTimeout];
}

- (void)testQueryWithoutKeyReportsNoImage {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    
    [cache queryImageForKey:nil options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNil(found);
        XCTAssertEqual(cacheType, SDImageCacheTypeNone);
        [done fulfill];
    }];
    
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
}

- (void)testDiskOnlyQueryAfterMemoryIsCleared {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self imageWithSize:CGSizeMake(32, 32) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:image imageData:nil forKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    [cache.memoryCache removeAllObjects];
    
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNotNil(found);
        [queried fulfill];
    }];
    
    [self waitForExpectations:@[queried] timeout:kHJTestHangTimeout];
}

- (void)testCancelledQueryReportsOnceOnTheMainQueue {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self imageWithSize:CGSizeMake(32, 32) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:image imageData:nil forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    
    XCTestExpectation *done = [self expectationWithDescription:@"done"]; // fails if fulfilled twice
    id<SDWebImageOperation> operation = [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertTrue([NSThread isMainThread]);
        XCTAssertNil(found);
        XCTAssertEqual(cacheType, SDImageCacheTypeNone);
        [done fulfill];
    }];
    [operation cancel];
    
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]]; // a second call would show up here
}

- (void)testCompletionsRunOnTheMainQueue {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self imageWithSize:CGSizeMake(16, 16) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    XCTestExpectation *contains = [self expectationWithDescription:@"contains"];
    XCTestExpectation *removed = [self expectationWithDescription:@"removed"];
    XCTestExpectation *cleared = [self expectationWithDescription:@"cleared"];
    
    [cache storeImage:image imageData:nil forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{
        XCTAssertTrue([NSThread isMainThread]); [stored fulfill];
    }];
    [cache queryImageForKey:@"k" options:0 context:nil cacheType:SDImageCacheTypeDisk completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertTrue([NSThread isMainThread]);
        XCTAssertNotNil(found, @"a query after a store sees it");
        [queried fulfill];
    }];
    [cache containsImageForKey:@"k" cacheType:SDImageCacheTypeDisk completion:^(SDImageCacheType containsCacheType) {
        XCTAssertTrue([NSThread isMainThread]);
        XCTAssertEqual(containsCacheType, SDImageCacheTypeDisk);
        [contains fulfill];
    }];
    [cache removeImageForKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{
        XCTAssertTrue([NSThread isMainThread]); [removed fulfill];
    }];
    [self waitForExpectations:@[stored, queried, contains, removed] timeout:kHJTestHangTimeout];
    // after the others: a clear is not held up by a store still encoding, a query asked before it can see it
    [cache clearWithCacheType:SDImageCacheTypeDisk completion:^{
        XCTAssertTrue([NSThread isMainThread]); [cleared fulfill];
    }];
    [self waitForExpectations:@[cleared] timeout:kHJTestHangTimeout];
}

- (void)testRemoveRightAfterStoreLeavesNothing {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self imageWithSize:CGSizeMake(16, 16) opaque:YES];
    NSData *data = [self dataOfLength:50 * 1024 seed:7];
    const int n = 30;
    XCTestExpectation *removed = [self expectationWithDescription:@"removed"];
    removed.expectedFulfillmentCount = n;
    
    for (int i = 0; i < n; i++) {
        NSString *key = [NSString stringWithFormat:@"k%d", i];
        [cache storeImage:image imageData:data forKey:key cacheType:SDImageCacheTypeAll completion:nil];
        [cache removeImageForKey:key cacheType:SDImageCacheTypeAll completion:^{ [removed fulfill]; }];
    }
    [self waitForExpectations:@[removed] timeout:kHJTestHangTimeout];
    
    XCTAssertEqual([cache.diskCache totalCount], 0, @"a store overtook the removal that followed it");
}

- (void)testClearRightAfterStoreLeavesNothing {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self imageWithSize:CGSizeMake(16, 16) opaque:YES];
    for (int i = 0; i < 10; i++) {
        [cache storeImage:image imageData:nil forKey:[NSString stringWithFormat:@"k%d", i] cacheType:SDImageCacheTypeDisk completion:nil];
    }
    XCTestExpectation *cleared = [self expectationWithDescription:@"cleared"];
    [cache clearWithCacheType:SDImageCacheTypeDisk completion:^{ [cleared fulfill]; }];
    [self waitForExpectations:@[cleared] timeout:kHJTestHangTimeout];
    
    XCTAssertEqual([cache.diskCache totalCount], 0);
}

- (void)testImageDataAndExtendedObjectRoundTrip {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self noiseImageWithSize:CGSizeMake(64, 64)];
    NSData *jpeg = UIImageJPEGRepresentation(image, 0.9);
    image.sd_extendedObject = @{@"source": @"test"};
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:image imageData:jpeg forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    
    __block UIImage *found = nil;
    __block NSData *foundData = nil;
    [cache queryImageForKey:@"k" options:SDWebImageQueryDiskDataSync context:nil cacheType:SDImageCacheTypeDisk
                 completion:^(UIImage *diskImage, NSData *data, SDImageCacheType cacheType) { found = diskImage; foundData = data; }];
    
    XCTAssertNotNil(found);
    XCTAssertEqualObjects(foundData, jpeg, @"stored as is");
    XCTAssertEqualObjects(found.sd_extendedObject, (@{@"source": @"test"}));
}

- (void)testImagesArchivedByEarlierVersionsAreStillRead {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self noiseImageWithSize:CGSizeMake(64, 64)];
    NSData *jpeg = UIImageJPEGRepresentation(image, 0.9);
    [cache.diskCache setObject:jpeg forKey:@"old"]; // how earlier versions stored it: an NSKeyedArchiver archive
    
    __block UIImage *found = nil;
    __block NSData *foundData = nil;
    [cache queryImageForKey:@"old" options:SDWebImageQueryDiskDataSync context:nil cacheType:SDImageCacheTypeDisk
                 completion:^(UIImage *diskImage, NSData *data, SDImageCacheType cacheType) { found = diskImage; foundData = data; }];
    
    XCTAssertNotNil(found);
    XCTAssertEqualObjects(foundData, jpeg);
}

- (void)testQueryRightAfterRemoveSeesNothing {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self imageWithSize:CGSizeMake(16, 16) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:image imageData:nil forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    
    [cache removeImageForKey:@"k" cacheType:SDImageCacheTypeDisk completion:nil];
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    [cache queryImageForKey:@"k" options:0 context:nil cacheType:SDImageCacheTypeDisk completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNil(found, @"a query after a removal must not see the removed image");
        [queried fulfill];
    }];
    XCTestExpectation *contains = [self expectationWithDescription:@"contains"];
    [cache containsImageForKey:@"k" cacheType:SDImageCacheTypeDisk completion:^(SDImageCacheType type) {
        XCTAssertEqual(type, SDImageCacheTypeNone);
        [contains fulfill];
    }];
    [self waitForExpectations:@[queried, contains] timeout:kHJTestHangTimeout];
}

- (void)testQueriesRightAfterEncodedStoresSeeThem {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    const int n = 20;
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    queried.expectedFulfillmentCount = n;
    for (int i = 0; i < n; i++) {
        NSString *key = [NSString stringWithFormat:@"k%d", i];
        UIImage *image = [self imageWithSize:CGSizeMake(64, 64) opaque:(i % 2 == 0)]; // JPEG and PNG
        [cache storeImage:image imageData:nil forKey:key cacheType:SDImageCacheTypeDisk completion:nil];
        [cache queryImageForKey:key options:0 context:nil cacheType:SDImageCacheTypeDisk completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
            XCTAssertNotNil(found, @"%@", key);
            XCTAssertGreaterThan(data.length, 0u);
            [queried fulfill];
        }];
    }
    [self waitForExpectations:@[queried] timeout:kHJTestHangTimeout];
}

- (void)testClearThenQueryOfAnotherKeySeesTheClear {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self imageWithSize:CGSizeMake(16, 16) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:image imageData:nil forKey:@"a" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    
    [cache clearWithCacheType:SDImageCacheTypeDisk completion:nil];
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    [cache queryImageForKey:@"a" options:0 context:nil cacheType:SDImageCacheTypeDisk completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNil(found);
        [queried fulfill];
    }];
    [self waitForExpectations:@[queried] timeout:kHJTestHangTimeout];
}

#pragma mark - Memory / disk consistency of the SDImageCache interface

- (HJGateCoder *)installGateCoder {
    HJGateCoder *coder = [HJGateCoder new];
    coder.decoding = dispatch_semaphore_create(0);
    coder.go = dispatch_semaphore_create(0);
    [SDImageCodersManager.sharedManager addCoder:coder];
    [self addTeardownBlock:^{ [SDImageCodersManager.sharedManager removeCoder:coder]; }];
    return coder;
}

/// A cache with an image stored for "k" on disk only (memory empty).
- (HJCommonCache *)sdCacheWithStoredImage:(UIImage *)image {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    NSData *png = UIImagePNGRepresentation(image);
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:image imageData:png forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    return cache;
}

/// A query decodes the old disk data while a remove completes in memory: the query must not put the image back.
- (void)testQueryDecodingDuringARemoveDoesNotPutTheImageBack {
    HJGateCoder *coder = [self installGateCoder];
    HJCommonCache *cache = [self sdCacheWithStoredImage:[self imageWithSize:CGSizeMake(8, 8) opaque:YES]];
    [coder arm];
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType type) { [queried fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(coder.decoding, HJTestHangDeadline()), 0);
    XCTestExpectation *removed = [self expectationWithDescription:@"removed"];
    [cache removeImageForKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [removed fulfill]; }];
    dispatch_semaphore_signal(coder.go);
    [self waitForExpectations:@[queried, removed] timeout:kHJTestHangTimeout];

    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"], @"a removed image came back in memory");
    XCTestExpectation *gone = [self expectationWithDescription:@"gone"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType type) {
        XCTAssertNil(found);
        [gone fulfill];
    }];
    [self waitForExpectations:@[gone] timeout:kHJTestHangTimeout];
}

/// A query decodes the old disk data while a store of a new image completes in memory: memory keeps the new one.
- (void)testQueryDecodingDuringAStoreDoesNotReplaceTheNewImage {
    HJGateCoder *coder = [self installGateCoder];
    HJCommonCache *cache = [self sdCacheWithStoredImage:[self imageWithSize:CGSizeMake(8, 8) opaque:YES]];
    [coder arm];
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType type) { [queried fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(coder.decoding, HJTestHangDeadline()), 0);
    UIImage *newImage = [self imageWithSize:CGSizeMake(16, 16) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:newImage imageData:UIImagePNGRepresentation(newImage) forKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [stored fulfill]; }];
    dispatch_semaphore_signal(coder.go);
    [self waitForExpectations:@[queried, stored] timeout:kHJTestHangTimeout];

    UIImage *inMemory = [cache.memoryCache objectForKey:@"k"];
    XCTAssertTrue(inMemory == nil || inMemory == newImage, @"memory holds the image the store replaced");
}

/// Same with a synchronous disk query (SDWebImageQueryDiskDataSync) on another thread and a clear.
- (void)testSyncQueryDecodingDuringAClearDoesNotPutTheImageBack {
    HJGateCoder *coder = [self installGateCoder];
    HJCommonCache *cache = [self sdCacheWithStoredImage:[self imageWithSize:CGSizeMake(8, 8) opaque:YES]];
    [coder arm];
    dispatch_semaphore_t queried = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [cache queryImageForKey:@"k" options:SDWebImageQueryDiskDataSync context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType type) {
            dispatch_semaphore_signal(queried);
        }];
    });
    XCTAssertEqual(dispatch_semaphore_wait(coder.decoding, HJTestHangDeadline()), 0);
    XCTestExpectation *cleared = [self expectationWithDescription:@"cleared"];
    [cache clearWithCacheType:SDImageCacheTypeAll completion:^{ [cleared fulfill]; }];
    dispatch_semaphore_signal(coder.go);
    XCTAssertEqual(dispatch_semaphore_wait(queried, HJTestHangDeadline()), 0);
    [self waitForExpectations:@[cleared] timeout:kHJTestHangTimeout];

    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"], @"a cleared image came back in memory");
}

#pragma mark - Sync queries and the order of writes

- (void)testSyncDiskQueryRightAfterAStoreStillEncodingSeesIt {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *slow = [self noiseImageWithSize:CGSizeMake(1500, 1500)]; // encoding takes a while
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:slow imageData:nil forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    
    __block UIImage *found = nil;
    __block NSData *foundData = nil;
    __block BOOL called = NO;
    [cache queryImageForKey:@"k" options:SDWebImageQueryDiskDataSync context:nil cacheType:SDImageCacheTypeAll
                 completion:^(UIImage *image, NSData *data, SDImageCacheType cacheType) {
        found = image; foundData = data; called = YES;
    }];
    
    XCTAssertTrue(called, @"a sync query calls back before it returns");
    XCTAssertNotNil(found, @"asked after the store: it must see it");
    XCTAssertGreaterThan(foundData.length, 0u);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
}

- (void)testSyncDiskQueryRightAfterARemovalSeesIt {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:[self imageWithSize:CGSizeMake(16, 16) opaque:YES] imageData:nil forKey:@"k"
            cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    
    [cache storeImage:[self noiseImageWithSize:CGSizeMake(1500, 1500)] imageData:nil forKey:@"other"
            cacheType:SDImageCacheTypeDisk completion:nil]; // holds up writeQueue
    [cache removeImageForKey:@"k" cacheType:SDImageCacheTypeDisk completion:nil];
    __block UIImage *found = (id)@"not called";
    [cache queryImageForKey:@"k" options:SDWebImageQueryDiskDataSync context:nil cacheType:SDImageCacheTypeDisk
                 completion:^(UIImage *image, NSData *data, SDImageCacheType cacheType) { found = image; }];
    XCTAssertNil(found);
}

- (void)testSyncQueryFromACallbackOnTheDiskQueueDoesNotDeadlock {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    [cache storeImage:[self noiseImageWithSize:CGSizeMake(800, 800)] imageData:nil forKey:@"k"
            cacheType:SDImageCacheTypeDisk completion:nil];
    // HJCommonCache's own async callbacks run on the disk queue; the test keeps the cache alive until done
    __weak HJCommonCache *weakCache = cache;
    [cache setObject:@"x" forKey:@"native" withBlock:^{
        [weakCache queryImageForKey:@"k" options:SDWebImageQueryDiskDataSync context:nil cacheType:SDImageCacheTypeDisk
                     completion:^(UIImage *image, NSData *data, SDImageCacheType cacheType) { [done fulfill]; }];
    }];
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
}

- (void)testBridgeFilenameProviderCanRemoveTheSameKey {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"] threshold:1];
    __weak HJCommonCache *weakCache = cache;
    XCTestExpectation *entered = [self expectationWithDescription:@"filename"];
    XCTestExpectation *done = [self expectationWithDescription:@"store"];
    cache.diskCache.customFileNameBlock = ^NSString *(NSString *key) {
        [entered fulfill];
        [weakCache removeObjectForKey:key];
        return @"image.png";
    };
    UIImage *image = [self imageWithSize:CGSizeMake(16, 16) opaque:YES];
    [cache storeImage:image imageData:UIImagePNGRepresentation(image) forKey:@"k"
            cacheType:SDImageCacheTypeAll completion:^{ [done fulfill]; }];
    [self waitForExpectations:@[entered, done] timeout:kHJTestHangTimeout];
    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"]);
    XCTAssertFalse([cache.diskCache containsObjectForKey:@"k"]);
}

- (void)testBridgeStoreSnapshotsKeyBeforeEncoding {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    HJGateEncoder *encoder = [self installGateEncoder];
    encoder.gated = [self imageWithSize:CGSizeMake(20, 20) opaque:YES];
    NSMutableString *key = [@"original" mutableCopy];
    XCTestExpectation *done = [self expectationWithDescription:@"stored"];
    [cache storeImage:encoder.gated imageData:nil forKey:key cacheType:SDImageCacheTypeAll completion:^{
        [done fulfill];
    }];
    XCTAssertEqual(dispatch_semaphore_wait(encoder.gatedStarted, HJTestHangDeadline()), 0);
    [key setString:@"other"];
    dispatch_semaphore_signal(encoder.go);
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    XCTAssertNotNil([cache.diskCache dataForKey:@"original"]);
    XCTAssertNil([cache.diskCache dataForKey:@"other"]);
}

- (void)testBridgeCompletionSeesDiskChangeWithALaterCommonWritePending {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    HJGateEncoder *encoder = [self installGateEncoder];
    encoder.gated = [self imageWithSize:CGSizeMake(20, 20) opaque:YES];
    cache.memoryCache.releaseAsynchronously = NO;
    cache.diskCache.customArchiveBlock = ^NSData *(id object) { return nil; };

    dispatch_semaphore_t pending = dispatch_semaphore_create(0), proceed = dispatch_semaphore_create(0);
    @autoreleasepool {
        HJCacheDeallocProbe *probe = [HJCacheDeallocProbe new];
        probe.onDealloc = ^{
            // The common write has a sequence number and changed memory, but has not queued its disk work.
            dispatch_semaphore_signal(pending);
            dispatch_semaphore_wait(proceed, HJTestGateDeadline());
        };
        [cache.memoryCache setObject:probe forKey:@"k"];
    }
    HJDiskCache *diskCache = cache.diskCache;
    XCTestExpectation *bridgeDone = [self expectationWithDescription:@"bridge store"];
    [cache storeImage:encoder.gated imageData:nil forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{
        XCTAssertNotNil([diskCache dataForKey:@"k"]);
        [bridgeDone fulfill];
    }];
    XCTAssertEqual(dispatch_semaphore_wait(encoder.gatedStarted, HJTestHangDeadline()), 0);
    XCTestExpectation *commonDone = [self expectationWithDescription:@"common store"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [cache storeObject:@"later" forKey:@"k" completion:^(BOOL stored) {
            XCTAssertFalse(stored);
            [commonDone fulfill];
        }];
    });
    XCTAssertEqual(dispatch_semaphore_wait(pending, HJTestHangDeadline()), 0);
    dispatch_semaphore_signal(encoder.go);
    [self waitForExpectations:@[bridgeDone] timeout:kHJTestHangTimeout];
    dispatch_semaphore_signal(proceed);
    [self waitForExpectations:@[commonDone] timeout:kHJTestHangTimeout];
    XCTAssertNotNil([cache.diskCache dataForKey:@"k"]);
}

- (void)testHJCommonCacheSyncRemoveAfterABridgeStoreStillEncodingWins {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:[self noiseImageWithSize:CGSizeMake(1500, 1500)] imageData:nil forKey:@"k"
            cacheType:SDImageCacheTypeAll completion:^{ [stored fulfill]; }];
    [cache removeObjectForKey:@"k"];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    
    XCTAssertFalse([cache.diskCache containsObjectForKey:@"k"], @"the removal was asked for last");
    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"]);
}

- (void)testHJCommonCacheSyncWriteAfterAQueuedBridgeClearIsKept {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    [cache storeImage:[self noiseImageWithSize:CGSizeMake(1500, 1500)] imageData:nil forKey:@"a"
            cacheType:SDImageCacheTypeDisk completion:nil]; // holds up writeQueue
    XCTestExpectation *cleared = [self expectationWithDescription:@"cleared"];
    [cache clearWithCacheType:SDImageCacheTypeDisk completion:^{ [cleared fulfill]; }];
    [cache setObject:@"value" forKey:@"b"];
    [self waitForExpectations:@[cleared] timeout:kHJTestHangTimeout];
    
    XCTestExpectation *flushed = [self expectationWithDescription:@"flushed"];
    [cache.diskCache removeObjectForKey:@"none" withBlock:^(NSString *key) { [flushed fulfill]; }]; // behind queued writes
    [self waitForExpectations:@[flushed] timeout:kHJTestHangTimeout];
    XCTAssertTrue([cache.diskCache containsObjectForKey:@"b"], @"asked after the clear: it must survive the wipe");
    XCTAssertFalse([cache.diskCache containsObjectForKey:@"a"], @"asked before the clear");
}

- (void)testBridgeStoreAfterAClearIsKept {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    [cache clearWithCacheType:SDImageCacheTypeDisk completion:nil];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:[self imageWithSize:CGSizeMake(16, 16) opaque:YES] imageData:nil forKey:@"k"
            cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertTrue([cache.diskCache containsObjectForKey:@"k"]);
}

- (void)testMemoryOnlyStoreDoesNotCancelADiskStoreOnItsWay {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    UIImage *image = [self noiseImageWithSize:CGSizeMake(800, 800)];
    [cache storeImage:image imageData:nil forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [cache storeImage:image imageData:nil forKey:@"k" cacheType:SDImageCacheTypeMemory completion:nil];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertTrue([cache.diskCache containsObjectForKey:@"k"]);
}

#pragma mark - Stores encode in parallel, land in order

- (UIImage *)syncImageOf:(HJCommonCache *)cache key:(NSString *)key type:(SDImageCacheType)type {
    __block UIImage *found = nil;
    [cache queryImageForKey:key options:SDWebImageQueryDiskDataSync context:nil cacheType:type
                 completion:^(UIImage *image, NSData *data, SDImageCacheType cacheType) { found = image; }];
    return found;
}

- (HJGateEncoder *)installGateEncoder {
    HJGateEncoder *encoder = [HJGateEncoder new];
    [SDImageCodersManager.sharedManager addCoder:encoder];
    [self addTeardownBlock:^{ [SDImageCodersManager.sharedManager removeCoder:encoder]; }];
    return encoder;
}

/// The encoding of a store does not wait for the encoding of the store asked before it (another key).
- (void)testTheEncodingOfAStoreDoesNotWaitForAnEarlierOne {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    HJGateEncoder *encoder = [self installGateEncoder];
    encoder.gated = [self imageWithSize:CGSizeMake(40, 40) opaque:YES];
    NSMutableArray *order = [NSMutableArray array];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    stored.expectedFulfillmentCount = 2;
    [cache storeImage:encoder.gated imageData:nil forKey:@"a" cacheType:SDImageCacheTypeDisk completion:^{ [order addObject:@"a"]; [stored fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(encoder.gatedStarted, HJTestHangDeadline()), 0);
    [cache storeImage:[self imageWithSize:CGSizeMake(30, 30) opaque:NO] imageData:nil forKey:@"b" cacheType:SDImageCacheTypeDisk completion:^{ [order addObject:@"b"]; [stored fulfill]; }];
    XCTAssertTrue([self waitUntil:^BOOL{ return encoder.othersWhileHeld > 0; } timeout:kHJTestHangTimeout], @"b is encoded while a is still encoding");
    dispatch_semaphore_signal(encoder.go);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertEqualObjects(order, (@[@"a", @"b"]), @"completions in the order of the calls (main queue)");
    XCTAssertNotNil([self syncImageOf:cache key:@"a" type:SDImageCacheTypeDisk]);
    XCTAssertNotNil([self syncImageOf:cache key:@"b" type:SDImageCacheTypeDisk]);
}

/// Two stores of one key: the second one wins, though its encoding ends first.
- (void)testStoresOfOneKeyLandInCallOrderWhateverTheirEncodingTime {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    HJGateEncoder *encoder = [self installGateEncoder];
    encoder.gated = [self imageWithSize:CGSizeMake(40, 40) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    stored.expectedFulfillmentCount = 2;
    [cache storeImage:encoder.gated imageData:nil forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(encoder.gatedStarted, HJTestHangDeadline()), 0);
    [cache storeImage:[self imageWithSize:CGSizeMake(30, 30) opaque:NO] imageData:nil forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    // a sync query asked now sees the last store (it waits for both)
    __block UIImage *seen = nil;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        usleep(200 * 1000);
        dispatch_semaphore_signal(encoder.go);
    });
    [cache queryImageForKey:@"k" options:SDWebImageQueryDiskDataSync context:nil cacheType:SDImageCacheTypeDisk
                 completion:^(UIImage *image, NSData *data, SDImageCacheType cacheType) { seen = image; }];
    XCTAssertEqual(seen.size.width * seen.scale, 30, @"the sync query sees the later store");
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    UIImage *found = [self syncImageOf:cache key:@"k" type:SDImageCacheTypeDisk];
    XCTAssertEqual(found.size.width * found.scale, 30);
}

/// A removal asked after a store still encoding wins.
- (void)testARemovalAfterAStoreStillEncodingWins {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    HJGateEncoder *encoder = [self installGateEncoder];
    encoder.gated = [self imageWithSize:CGSizeMake(40, 40) opaque:YES];
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    done.expectedFulfillmentCount = 2;
    [cache storeImage:encoder.gated imageData:nil forKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [done fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(encoder.gatedStarted, HJTestHangDeadline()), 0);
    [cache removeImageForKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [done fulfill]; }];
    dispatch_semaphore_signal(encoder.go);
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    XCTAssertNil([self syncImageOf:cache key:@"k" type:SDImageCacheTypeAll]);
    XCTAssertFalse([cache.diskCache containsObjectForKey:@"k"]);
}

/// A store with its data (not encoded, prepared on writeQueue) asked after a store of the key still encoding wins,
/// and the completions keep the order of the calls.
- (void)testAStoreWithDataAfterAStoreStillEncodingWins {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    HJGateEncoder *encoder = [self installGateEncoder];
    encoder.gated = [self imageWithSize:CGSizeMake(40, 40) opaque:YES];
    NSData *png = UIImagePNGRepresentation([self imageWithSize:CGSizeMake(30, 30) opaque:NO]);
    NSMutableArray *order = [NSMutableArray array];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    stored.expectedFulfillmentCount = 2;
    [cache storeImage:encoder.gated imageData:nil forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [order addObject:@"encoded"]; [stored fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(encoder.gatedStarted, HJTestHangDeadline()), 0);
    [cache storeImage:[UIImage imageWithData:png] imageData:png forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [order addObject:@"data"]; [stored fulfill]; }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        usleep(200 * 1000);
        dispatch_semaphore_signal(encoder.go);
    });
    // a sync query asked now waits for both and sees the store with data
    __block NSData *seen = nil;
    [cache queryImageForKey:@"k" options:SDWebImageQueryDiskDataSync context:nil cacheType:SDImageCacheTypeDisk
                 completion:^(UIImage *image, NSData *data, SDImageCacheType cacheType) { seen = data; }];
    XCTAssertEqualObjects(seen, png, @"the sync query sees the later store");
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertEqualObjects(order, (@[@"encoded", @"data"]), @"completions in the order of the calls");
    XCTAssertEqual(encoder.othersWhileHeld, 0, @"the store with data encodes nothing");
    XCTAssertEqualObjects([cache.diskCache dataForKey:@"k"], png);
}

/// A coder that queries the cache (sync) while it encodes a store of the same key does not deadlock.
- (void)testASyncQueryFromAnEncoderDoesNotDeadlock {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    HJQueryingEncoder *encoder = [HJQueryingEncoder new];
    encoder.cache = cache;
    [SDImageCodersManager.sharedManager addCoder:encoder];
    [self addTeardownBlock:^{ [SDImageCodersManager.sharedManager removeCoder:encoder]; }];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:[self imageWithSize:CGSizeMake(20, 20) opaque:YES] imageData:nil forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertTrue(encoder.queried);
}


- (void)testBridgeStoreKeepsTheImageDataAtSubmission {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    HJGateEncoder *encoder = [self installGateEncoder];
    encoder.gated = [self imageWithSize:CGSizeMake(20, 20) opaque:YES];
    XCTestExpectation *held = [self expectationWithDescription:@"held"], *done = [self expectationWithDescription:@"stored"];
    [cache storeImage:encoder.gated imageData:nil forKey:@"held" cacheType:SDImageCacheTypeDisk completion:^{ [held fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(encoder.gatedStarted, HJTestHangDeadline()), 0);
    NSData *expected = UIImagePNGRepresentation([self imageWithSize:CGSizeMake(8, 8) opaque:YES]);
    NSMutableData *data = [expected mutableCopy];
    [cache storeImage:nil imageData:data forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [done fulfill]; }];
    [data resetBytesInRange:NSMakeRange(0, data.length)]; // its disk change waits for the held one
    dispatch_semaphore_signal(encoder.go);
    [self waitForExpectations:@[held, done] timeout:kHJTestHangTimeout];
    XCTAssertEqualObjects([cache.diskCache dataForKey:@"k"], expected);
}

#pragma mark - Data without an image, extended object

- (CGFloat)widthOf:(NSString *)key in:(HJCommonCache *)cache {
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    __block CGFloat width = 0;
    [cache queryImageForKey:key options:0 context:nil cacheType:SDImageCacheTypeAll completion:^(UIImage *image, NSData *data, SDImageCacheType type) {
        width = image.size.width * image.scale;
        [queried fulfill];
    }];
    [self waitForExpectations:@[queried] timeout:kHJTestHangTimeout];
    return width;
}

- (void)testDataStoredWithoutAnImageReplacesTheImageInMemory {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *old = [self imageWithSize:CGSizeMake(20, 20) opaque:YES];
    CGFloat oldWidth = old.size.width * old.scale;
    UIImage *new = [self imageWithSize:CGSizeMake(8, 8) opaque:YES];
    NSData *data = UIImagePNGRepresentation(new);
    void (^store)(NSData *, SDImageCacheType) = ^(NSData *imageData, SDImageCacheType type) {
        XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
        [cache storeImage:nil imageData:imageData forKey:@"k" cacheType:type completion:^{ [stored fulfill]; }];
        [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    };
    [cache storeImage:old imageData:nil forKey:@"k" cacheType:SDImageCacheTypeMemory completion:nil];
    store(nil, SDImageCacheTypeAll);
    XCTAssertEqual([self widthOf:@"k" in:cache], oldWidth, @"nothing was stored");
    store(data, SDImageCacheTypeDisk);
    XCTAssertEqual([self widthOf:@"k" in:cache], oldWidth, @"the disk alone was asked for");
    store(data, SDImageCacheTypeAll);
    XCTAssertEqual([self widthOf:@"k" in:cache], new.size.width * new.scale);
}

/// Only the image that was in memory when the data was stored goes, not one stored while the data was on its way.
- (void)testDataStoredWithoutAnImageKeepsANewerImageInMemory {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    HJGateEncoder *encoder = [self installGateEncoder];
    encoder.gated = [self imageWithSize:CGSizeMake(20, 20) opaque:YES];
    UIImage *image = [self imageWithSize:CGSizeMake(16, 16) opaque:YES];
    NSData *data = UIImagePNGRepresentation([self imageWithSize:CGSizeMake(8, 8) opaque:YES]);
    for (NSString *key in @[@"same", @"other", @"replaced"]) {
        [cache storeImage:image imageData:nil forKey:key cacheType:SDImageCacheTypeMemory completion:nil];
    }
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    stored.expectedFulfillmentCount = 4;
    [cache storeImage:encoder.gated imageData:nil forKey:@"held" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(encoder.gatedStarted, HJTestHangDeadline()), 0);
    for (NSString *key in @[@"same", @"other", @"replaced"]) { // their disk changes wait for the held one
        [cache storeImage:nil imageData:data forKey:key cacheType:SDImageCacheTypeAll completion:^{ [stored fulfill]; }];
    }
    UIImage *other = [self imageWithSize:CGSizeMake(12, 12) opaque:YES];
    [cache storeImage:image imageData:nil forKey:@"same" cacheType:SDImageCacheTypeMemory completion:nil]; // the very same object
    [cache storeImage:other imageData:nil forKey:@"other" cacheType:SDImageCacheTypeMemory completion:nil];
    dispatch_semaphore_signal(encoder.go);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertEqual([cache.memoryCache objectForKey:@"same"], image);
    XCTAssertEqual([cache.memoryCache objectForKey:@"other"], other);
    XCTAssertNil([cache.memoryCache objectForKey:@"replaced"]);
}

- (void)testBridgeStoresTheExtendedObjectOfTheCall {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    HJGateEncoder *encoder = [self installGateEncoder];
    UIImage *image = [self imageWithSize:CGSizeMake(20, 20) opaque:YES];
    encoder.gated = image;
    NSMutableDictionary *first = [@{@"v": @"first"} mutableCopy];
    image.sd_extendedObject = first;
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:image imageData:nil forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(encoder.gatedStarted, HJTestHangDeadline()), 0);
    first[@"v"] = @"changed"; // the object itself
    image.sd_extendedObject = @{@"v": @"second"};
    dispatch_semaphore_signal(encoder.go);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    __block UIImage *found = nil;
    [cache queryImageForKey:@"k" options:SDWebImageQueryDiskDataSync context:nil cacheType:SDImageCacheTypeDisk
                 completion:^(UIImage *diskImage, NSData *data, SDImageCacheType cacheType) { found = diskImage; }];
    XCTAssertEqualObjects(found.sd_extendedObject, (@{@"v": @"first"}));
}

#pragma mark - Several processes

// The other process is a storage of its own on the same directory (see HJKVStorageTests.m).

- (HJCommonCache *)multiCacheNamed:(NSString *)name {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:name] threshold:20480 multiProcess:YES];
    XCTAssertTrue(cache.diskCache.multiProcess);
    return cache;
}

- (HJKVStorage *)otherProcessNamed:(NSString *)name {
    return [[HJKVStorage alloc] initWithPath:[self pathNamed:name] type:HJKVStorageTypeMixed multiProcess:YES];
}

/// The width of what a query finds, 0 if nothing.
- (NSInteger)widthInCache:(HJCommonCache *)cache type:(SDImageCacheType)type from:(SDImageCacheType *)from {
    __block NSInteger width = 0;
    [cache queryImageForKey:@"k" options:SDWebImageQueryDiskDataSync context:nil cacheType:type
                 completion:^(UIImage *image, NSData *data, SDImageCacheType cacheType) {
        width = (NSInteger)image.size.width;
        if (from) *from = cacheType;
    }];
    return width;
}

- (NSData *)pngOfWidth:(NSInteger)width {
    return UIImagePNGRepresentation([self imageWithSize:CGSizeMake(width, 4) opaque:YES]);
}

- (void)storeWidth:(NSInteger)width in:(HJCommonCache *)cache {
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:[self imageWithSize:CGSizeMake(width, 4) opaque:YES] imageData:[self pngOfWidth:width] forKey:@"k"
            cacheType:SDImageCacheTypeAll completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
}

- (void)testBridgeQueriesFollowTheOtherProcess {
    HJCommonCache *cache = [self multiCacheNamed:@"m"];
    HJKVStorage *other = [self otherProcessNamed:@"m"];
    SDImageCacheType from = SDImageCacheTypeNone;
    [self storeWidth:10 in:cache];
    XCTAssertEqual([self widthInCache:cache type:SDImageCacheTypeAll from:&from], 10);
    XCTAssertEqual(from, SDImageCacheTypeMemory);
    // replaced: not from memory any more, then in memory again
    XCTAssertTrue([other saveItemWithKey:@"k" value:[self pngOfWidth:11]]);
    XCTAssertEqual([self widthInCache:cache type:SDImageCacheTypeMemory from:NULL], 0);
    XCTAssertEqual([self widthInCache:cache type:SDImageCacheTypeAll from:&from], 11);
    XCTAssertEqual(from, SDImageCacheTypeDisk);
    XCTAssertEqual([self widthInCache:cache type:SDImageCacheTypeAll from:&from], 11);
    XCTAssertEqual(from, SDImageCacheTypeMemory);
    // removed, in the ways a cache is asked
    XCTAssertTrue([other removeItemForKey:@"k"]);
    XCTestExpectation *contains = [self expectationWithDescription:@"contains"];
    [cache containsImageForKey:@"k" cacheType:SDImageCacheTypeAll completion:^(SDImageCacheType type) {
        XCTAssertEqual(type, SDImageCacheTypeNone);
        [contains fulfill];
    }];
    XCTestExpectation *query = [self expectationWithDescription:@"query"];
    [cache queryImageForKey:@"k" options:0 context:nil cacheType:SDImageCacheTypeAll
                 completion:^(UIImage *image, NSData *data, SDImageCacheType type) {
        XCTAssertNil(image);
        XCTAssertNil(data);
        [query fulfill];
    }];
    [self waitForExpectations:@[contains, query] timeout:kHJTestHangTimeout];
    // cleared
    [self storeWidth:12 in:cache];
    XCTAssertEqual([self widthInCache:cache type:SDImageCacheTypeMemory from:NULL], 12);
    XCTAssertTrue([other removeAllItems]);
    XCTAssertEqual([self widthInCache:cache type:SDImageCacheTypeAll from:NULL], 0);
}

/// Once the completion of a store, removal or clear is called, the other process finds the change.
- (void)testTheOtherProcessFindsWhatTheBridgeDid {
    HJCommonCache *cache = [self multiCacheNamed:@"m"];
    HJKVStorage *other = [self otherProcessNamed:@"m"];
    [self storeWidth:10 in:cache];
    XCTAssertEqualObjects([other getItemValueForKey:@"k"], [self pngOfWidth:10], @"the image data as it is");
    XCTestExpectation *removed = [self expectationWithDescription:@"removed"];
    [cache removeImageForKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [removed fulfill]; }];
    [self waitForExpectations:@[removed] timeout:kHJTestHangTimeout];
    XCTAssertNil([other getItemValueForKey:@"k"]);
    [self storeWidth:11 in:cache];
    XCTAssertTrue([other saveItemWithKey:@"theirs" value:[self pngOfWidth:12]]);
    XCTestExpectation *cleared = [self expectationWithDescription:@"cleared"];
    [cache clearWithCacheType:SDImageCacheTypeAll completion:^{ [cleared fulfill]; }];
    [self waitForExpectations:@[cleared] timeout:kHJTestHangTimeout];
    XCTAssertEqual([other getItemsCount], 0);
}

/// The other process replaces the image after a query read it and before the query puts it in memory.
- (void)testAQueryOverlappedByTheOtherProcessLeavesNoOldImageInMemory {
    HJCommonCache *cache = [self multiCacheNamed:@"m"];
    HJKVStorage *other = [self otherProcessNamed:@"m"];
    XCTAssertTrue([other saveItemWithKey:@"k" value:[self pngOfWidth:10]]);
    HJGateCoder *coder = [HJGateCoder new];
    coder.decoding = dispatch_semaphore_create(0);
    coder.go = dispatch_semaphore_create(0);
    [coder arm];
    XCTestExpectation *query = [self expectationWithDescription:@"query"];
    [cache queryImageForKey:@"k" options:0 context:@{SDWebImageContextImageCoder: coder} cacheType:SDImageCacheTypeAll
                 completion:^(UIImage *image, NSData *data, SDImageCacheType type) {
        XCTAssertEqual(image.size.width, 10, @"what was there when it was read");
        [query fulfill];
    }];
    XCTAssertEqual(dispatch_semaphore_wait(coder.decoding, HJTestHangDeadline()), 0);
    XCTAssertTrue([other saveItemWithKey:@"k" value:[self pngOfWidth:11]]);
    dispatch_semaphore_signal(coder.go);
    [self waitForExpectations:@[query] timeout:kHJTestHangTimeout];
    XCTAssertEqual([self widthInCache:cache type:SDImageCacheTypeMemory from:NULL], 0);
    XCTAssertEqual([self widthInCache:cache type:SDImageCacheTypeAll from:NULL], 11);
}

/// Queries on several threads while the other process replaces the image: none finds one older than what was stored
/// before the query began.
- (void)testNoBridgeQueryIsOlderThanTheOtherProcess {
    HJCommonCache *cache = [self multiCacheNamed:@"m"];
    HJKVStorage *other = [self otherProcessNamed:@"m"];
    const int steps = 300;
    NSMutableArray<NSData *> *images = [NSMutableArray new];
    for (int i = 1; i <= steps; i++) [images addObject:[self pngOfWidth:i]];
    __block atomic_int stored = 0, old = 0, failed = 0;
    dispatch_group_t group = dispatch_group_create();
    dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (int i = 1; i <= steps; i++) {
            if (![other saveItemWithKey:@"k" value:images[i - 1]]) atomic_fetch_add(&failed, 1);
            atomic_store(&stored, i);
        }
    });
    for (int t = 0; t < 3; t++) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            int least = 0;
            NSDate *end = [NSDate dateWithTimeIntervalSinceNow:kHJTestHangTimeout];
            while (least < steps && end.timeIntervalSinceNow > 0) {
                @autoreleasepool {
                    least = atomic_load(&stored);
                    if ([self widthInCache:cache type:SDImageCacheTypeAll from:NULL] < least) atomic_fetch_add(&old, 1);
                }
            }
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    XCTAssertEqual(atomic_load(&failed), 0);
    XCTAssertEqual(atomic_load(&old), 0);
    XCTAssertEqual([self widthInCache:cache type:SDImageCacheTypeAll from:NULL], steps);
}

#pragma mark - Audit P0/P1 Regressions

- (void)testZeroMaxAgeExpiresAllData {
    SDImageCacheConfig *config = [SDImageCacheConfig new];
    config.maxDiskAge = 0;
    HJDiskCache *cache = [self diskCacheNamed:@"zero_age" config:config];
    [cache setData:[self dataOfLength:500 seed:1] forKey:@"k"];
    XCTAssertTrue([cache containsDataForKey:@"k"]);

    [cache removeExpiredData];

    XCTAssertFalse([cache containsDataForKey:@"k"], @"SDWebImage convention: maxDiskAge == 0 expires all entries");
    XCTAssertEqual([cache totalCount], 0);
}

- (void)testSDMemoryCacheAlignsWithSDMemoryCacheBehaviorAndObservesConfig {
    SDImageCacheConfig *config = [SDImageCacheConfig new];
    config.maxMemoryCount = 10;
    config.maxMemoryCost = 1000;
    HJMemoryCache *cache = [[HJMemoryCache alloc] initWithConfig:config];

    XCTAssertFalse(cache.shouldRemoveAllObjectsWhenEnteringBackground,
                   @"SDMemoryCache does not clear memory cache on entering background");
    [cache setObject:@"v" forKey:@"k" cost:10];
    [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidEnterBackgroundNotification object:nil];
    XCTAssertEqualObjects([cache objectForKey:@"k"], @"v", @"entry must survive background transition");

    [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    XCTAssertNil([cache objectForKey:@"k"], @"memory warning should still clear cache");

    config.maxMemoryCount = 5;
    XCTAssertEqual(cache.countLimit, (NSUInteger)5);
    config.maxMemoryCount = 0;
    XCTAssertEqual(cache.countLimit, NSUIntegerMax);

    config.maxMemoryCost = 2048;
    XCTAssertEqual(cache.costLimit, (NSUInteger)2048);
    config.maxMemoryCost = 0;
    XCTAssertEqual(cache.costLimit, NSUIntegerMax);
}

- (void)testSDMemoryCacheAndConfigDeallocateCleanlyWithoutKVOCrash {
    __weak HJMemoryCache *weakCache = nil;
    __weak SDImageCacheConfig *weakConfig = nil;
    @autoreleasepool {
        SDImageCacheConfig *config = [SDImageCacheConfig new];
        HJMemoryCache *cache = [[HJMemoryCache alloc] initWithConfig:config];
        weakCache = cache;
        weakConfig = config;
        config.maxMemoryCost = 512;
        XCTAssertEqual(cache.costLimit, (NSUInteger)512);
    }
    XCTAssertNil(weakCache, @"HJMemoryCache must not retain itself through KVO observer");
    XCTAssertNil(weakConfig, @"SDImageCacheConfig must be released once cache is gone");

    // Cache released while config outlives it: subsequent config mutations must not crash.
    SDImageCacheConfig *longLivedConfig = [SDImageCacheConfig new];
    @autoreleasepool {
        HJMemoryCache *ephemeral = [[HJMemoryCache alloc] initWithConfig:longLivedConfig];
        XCTAssertNotNil(ephemeral);
    }
    longLivedConfig.maxMemoryCost = 1234;
    longLivedConfig.maxMemoryCount = 56;
    XCTAssertEqual(longLivedConfig.maxMemoryCost, (NSUInteger)1234);
}

- (void)testSDDiskCacheTotalSizeMatchesProtocolUnsignedType {
    SDImageCacheConfig *config = [SDImageCacheConfig new];
    HJDiskCache *cache = [self diskCacheNamed:@"total_size" config:config];
    id<SDDiskCache> sdCache = cache;
    XCTAssertEqual([sdCache totalSize], (NSUInteger)0);
    NSData *payload = [self dataOfLength:1024 seed:5];
    [sdCache setData:payload forKey:@"k"];
    XCTAssertEqual([sdCache totalSize], (NSUInteger)1024);
    XCTAssertEqual([cache totalSize], (NSUInteger)1024);
}

#pragma mark - A disk that cannot be cleared

/// Clearing the disk alone fails, and a store asked for before it is skipped as always: memory must not keep a value that
/// the disk, which still has the one before, never gets. One stored after the clear stays.
- (void)testAFailedDiskClearLeavesMemoryAndDiskAlike {
    NSString *path = [self pathNamed:@"c"];
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:path];
    HJDiskCache *disk = cache.diskCache;
    UIImage *first = [self imageWithSize:CGSizeMake(10, 10) opaque:YES], *second = [self imageWithSize:CGSizeMake(20, 20) opaque:YES];
    NSData *firstData = UIImagePNGRepresentation(first), *secondData = UIImagePNGRepresentation(second);
    for (NSString *key in @[@"before", @"after"]) XCTAssertTrue([disk _setValue:firstData filename:nil extendedData:nil forKey:key]);

    dispatch_semaphore_t go = dispatch_semaphore_create(0);
    [disk _writeAsync:^{ dispatch_semaphore_wait(go, HJTestGateDeadline()); }];
    XCTAssertEqual(chmod(path.fileSystemRepresentation, 0555), 0);
    id before = [cache _beginWriteTokenForKey:@"before" memoryObject:second cost:1 updateMemory:YES];
    XCTestExpectation *cleared = [self expectationWithDescription:@"cleared"];
    [cache clearWithCacheType:SDImageCacheTypeDisk completion:^{ [cleared fulfill]; }];
    id after = [cache _beginWriteTokenForKey:@"after" memoryObject:second cost:1 updateMemory:YES];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[cleared] timeout:kHJTestHangTimeout];
    XCTAssertEqual(chmod(path.fileSystemRepresentation, 0755), 0);
    XCTAssertEqual([cache.memoryCache objectForKey:@"after"], second);

    XCTestExpectation *written = [self expectationWithDescription:@"written"];
    [disk _writeAsync:^{
        [cache _finishWriteToken:before diskChange:^BOOL{ return [disk _setValue:secondData filename:nil extendedData:nil forKey:@"before"]; }];
        [cache _finishWriteToken:after diskChange:^BOOL{ return [disk _setValue:secondData filename:nil extendedData:nil forKey:@"after"]; }];
        [written fulfill];
    }];
    [self waitForExpectations:@[written] timeout:kHJTestHangTimeout];
    XCTAssertEqualObjects([disk dataForKey:@"before"], firstData, @"not cleared");
    XCTAssertNil([cache.memoryCache objectForKey:@"before"], @"the disk has another one");
    XCTAssertEqualObjects([disk dataForKey:@"after"], secondData);
    XCTAssertEqual([cache.memoryCache objectForKey:@"after"], second);
}

/// A clear of the disk that works leaves memory alone, as before.
- (void)testADiskClearKeepsMemory {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self imageWithSize:CGSizeMake(10, 10) opaque:YES];
    [cache.memoryCache setObject:image forKey:@"k"];
    XCTAssertTrue([cache.diskCache _setValue:UIImagePNGRepresentation(image) filename:nil extendedData:nil forKey:@"k"]);
    XCTestExpectation *cleared = [self expectationWithDescription:@"cleared"];
    [cache clearWithCacheType:SDImageCacheTypeDisk completion:^{ [cleared fulfill]; }];
    [self waitForExpectations:@[cleared] timeout:kHJTestHangTimeout];
    XCTAssertFalse([cache.diskCache containsObjectForKey:@"k"]);
    XCTAssertEqual([cache.memoryCache objectForKey:@"k"], image);
}

@end
