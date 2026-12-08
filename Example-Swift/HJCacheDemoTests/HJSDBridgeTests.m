//
//  HJSDBridgeTests.m
//  HJCacheTests
//
//  The SDWebImage adapters: HJMemoryCache as SDMemoryCache, HJDiskCache as SDDiskCache,
//  HJCommonCache as SDImageCache. SDWebImage treats 0 as "no limit" in its configuration.
//

#import "HJCacheTestCase.h"
#import <stdatomic.h>

#if __has_include(<HJCache/HJCacheSDBridge.h>)
#import <HJCache/HJCacheSDBridge.h>
#else
#import "HJCacheSDBridge.h"
#endif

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
        dispatch_semaphore_wait(self.go, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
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
    
    for (int i = 0; i < 6; i++) {
        [cache setObject:@(i) forKey:@(i) cost:1];
    }
    
    XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCount <= 3; } timeout:3]);
}

- (void)testMemoryCostLimitIsApplied {
    SDImageCacheConfig *config = [SDImageCacheConfig new];
    config.maxMemoryCost = 100;
    HJMemoryCache *cache = [[HJMemoryCache alloc] initWithConfig:config];
    
    for (int i = 0; i < 6; i++) {
        [cache setObject:@(i) forKey:@(i) cost:60];
    }
    
    XCTAssertTrue([self waitUntil:^BOOL { return cache.totalCost <= 100; } timeout:3]);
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
    [self waitForExpectations:@[stored] timeout:5];
    
    XCTestExpectation *contains = [self expectationWithDescription:@"contains"];
    [cache containsImageForKey:@"k" cacheType:SDImageCacheTypeAll completion:^(SDImageCacheType containsCacheType) {
        XCTAssertNotEqual(containsCacheType, SDImageCacheTypeNone);
        [contains fulfill];
    }];
    [self waitForExpectations:@[contains] timeout:5];
    
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNotNil(found);
        [queried fulfill];
    }];
    [self waitForExpectations:@[queried] timeout:5];
    
    XCTestExpectation *removed = [self expectationWithDescription:@"removed"];
    [cache removeImageForKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [removed fulfill]; }];
    [self waitForExpectations:@[removed] timeout:5];
    
    XCTestExpectation *gone = [self expectationWithDescription:@"gone"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNil(found);
        [gone fulfill];
    }];
    [self waitForExpectations:@[gone] timeout:5];
}

- (void)testQueryWithoutKeyReportsNoImage {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    XCTestExpectation *done = [self expectationWithDescription:@"done"];
    
    [cache queryImageForKey:nil options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNil(found);
        XCTAssertEqual(cacheType, SDImageCacheTypeNone);
        [done fulfill];
    }];
    
    [self waitForExpectations:@[done] timeout:5];
}

- (void)testDiskOnlyQueryAfterMemoryIsCleared {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self imageWithSize:CGSizeMake(32, 32) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:image imageData:nil forKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:5];
    [cache.memoryCache removeAllObjects];
    
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNotNil(found);
        [queried fulfill];
    }];
    
    [self waitForExpectations:@[queried] timeout:5];
}

- (void)testCancelledQueryReportsOnceOnTheMainQueue {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self imageWithSize:CGSizeMake(32, 32) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:image imageData:nil forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:5];
    
    XCTestExpectation *done = [self expectationWithDescription:@"done"]; // fails if fulfilled twice
    id<SDWebImageOperation> operation = [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertTrue([NSThread isMainThread]);
        XCTAssertNil(found);
        XCTAssertEqual(cacheType, SDImageCacheTypeNone);
        [done fulfill];
    }];
    [operation cancel];
    
    [self waitForExpectations:@[done] timeout:5];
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
    [self waitForExpectations:@[stored, queried, contains, removed] timeout:5];
    // after the others: a clear is not held up by a store still encoding, a query asked before it can see it
    [cache clearWithCacheType:SDImageCacheTypeDisk completion:^{
        XCTAssertTrue([NSThread isMainThread]); [cleared fulfill];
    }];
    [self waitForExpectations:@[cleared] timeout:5];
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
    [self waitForExpectations:@[removed] timeout:10];
    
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
    [self waitForExpectations:@[cleared] timeout:10];
    
    XCTAssertEqual([cache.diskCache totalCount], 0);
}

- (void)testImageDataAndExtendedObjectRoundTrip {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self noiseImageWithSize:CGSizeMake(64, 64)];
    NSData *jpeg = UIImageJPEGRepresentation(image, 0.9);
    image.sd_extendedObject = @{@"source": @"test"};
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:image imageData:jpeg forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:5];
    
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
    [self waitForExpectations:@[stored] timeout:5];
    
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
    [self waitForExpectations:@[queried, contains] timeout:5];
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
    [self waitForExpectations:@[queried] timeout:10];
}

- (void)testClearThenQueryOfAnotherKeySeesTheClear {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    UIImage *image = [self imageWithSize:CGSizeMake(16, 16) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:image imageData:nil forKey:@"a" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:5];
    
    [cache clearWithCacheType:SDImageCacheTypeDisk completion:nil];
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    [cache queryImageForKey:@"a" options:0 context:nil cacheType:SDImageCacheTypeDisk completion:^(UIImage *found, NSData *data, SDImageCacheType cacheType) {
        XCTAssertNil(found);
        [queried fulfill];
    }];
    [self waitForExpectations:@[queried] timeout:5];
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
    [self waitForExpectations:@[stored] timeout:5];
    return cache;
}

/// A query decodes the old disk data while a remove completes in memory: the query must not put the image back.
- (void)testQueryDecodingDuringARemoveDoesNotPutTheImageBack {
    HJGateCoder *coder = [self installGateCoder];
    HJCommonCache *cache = [self sdCacheWithStoredImage:[self imageWithSize:CGSizeMake(8, 8) opaque:YES]];
    [coder arm];
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType type) { [queried fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(coder.decoding, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    XCTestExpectation *removed = [self expectationWithDescription:@"removed"];
    [cache removeImageForKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [removed fulfill]; }];
    dispatch_semaphore_signal(coder.go);
    [self waitForExpectations:@[queried, removed] timeout:5];

    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"], @"a removed image came back in memory");
    XCTestExpectation *gone = [self expectationWithDescription:@"gone"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType type) {
        XCTAssertNil(found);
        [gone fulfill];
    }];
    [self waitForExpectations:@[gone] timeout:5];
}

/// A query decodes the old disk data while a store of a new image completes in memory: memory keeps the new one.
- (void)testQueryDecodingDuringAStoreDoesNotReplaceTheNewImage {
    HJGateCoder *coder = [self installGateCoder];
    HJCommonCache *cache = [self sdCacheWithStoredImage:[self imageWithSize:CGSizeMake(8, 8) opaque:YES]];
    [coder arm];
    XCTestExpectation *queried = [self expectationWithDescription:@"queried"];
    [cache queryImageForKey:@"k" options:0 context:nil completion:^(UIImage *found, NSData *data, SDImageCacheType type) { [queried fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(coder.decoding, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    UIImage *newImage = [self imageWithSize:CGSizeMake(16, 16) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:newImage imageData:UIImagePNGRepresentation(newImage) forKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [stored fulfill]; }];
    dispatch_semaphore_signal(coder.go);
    [self waitForExpectations:@[queried, stored] timeout:5];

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
    XCTAssertEqual(dispatch_semaphore_wait(coder.decoding, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    XCTestExpectation *cleared = [self expectationWithDescription:@"cleared"];
    [cache clearWithCacheType:SDImageCacheTypeAll completion:^{ [cleared fulfill]; }];
    dispatch_semaphore_signal(coder.go);
    XCTAssertEqual(dispatch_semaphore_wait(queried, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [self waitForExpectations:@[cleared] timeout:5];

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
    [self waitForExpectations:@[stored] timeout:20];
}

- (void)testSyncDiskQueryRightAfterARemovalSeesIt {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:[self imageWithSize:CGSizeMake(16, 16) opaque:YES] imageData:nil forKey:@"k"
            cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:5];
    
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
    [self waitForExpectations:@[done] timeout:20];
}

- (void)testHJCommonCacheSyncRemoveAfterABridgeStoreStillEncodingWins {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:[self noiseImageWithSize:CGSizeMake(1500, 1500)] imageData:nil forKey:@"k"
            cacheType:SDImageCacheTypeAll completion:^{ [stored fulfill]; }];
    [cache removeObjectForKey:@"k"];
    [self waitForExpectations:@[stored] timeout:20];
    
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
    [self waitForExpectations:@[cleared] timeout:20];
    
    XCTestExpectation *flushed = [self expectationWithDescription:@"flushed"];
    [cache.diskCache removeObjectForKey:@"none" withBlock:^(NSString *key) { [flushed fulfill]; }]; // behind queued writes
    [self waitForExpectations:@[flushed] timeout:20];
    XCTAssertTrue([cache.diskCache containsObjectForKey:@"b"], @"asked after the clear: it must survive the wipe");
    XCTAssertFalse([cache.diskCache containsObjectForKey:@"a"], @"asked before the clear");
}

- (void)testBridgeStoreAfterAClearIsKept {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    [cache clearWithCacheType:SDImageCacheTypeDisk completion:nil];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache storeImage:[self imageWithSize:CGSizeMake(16, 16) opaque:YES] imageData:nil forKey:@"k"
            cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:5];
    XCTAssertTrue([cache.diskCache containsObjectForKey:@"k"]);
}

- (void)testMemoryOnlyStoreDoesNotCancelADiskStoreOnItsWay {
    HJCommonCache *cache = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"c"]];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    UIImage *image = [self noiseImageWithSize:CGSizeMake(800, 800)];
    [cache storeImage:image imageData:nil forKey:@"k" cacheType:SDImageCacheTypeDisk completion:^{ [stored fulfill]; }];
    [cache storeImage:image imageData:nil forKey:@"k" cacheType:SDImageCacheTypeMemory completion:nil];
    [self waitForExpectations:@[stored] timeout:20];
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
    XCTAssertEqual(dispatch_semaphore_wait(encoder.gatedStarted, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [cache storeImage:[self imageWithSize:CGSizeMake(30, 30) opaque:NO] imageData:nil forKey:@"b" cacheType:SDImageCacheTypeDisk completion:^{ [order addObject:@"b"]; [stored fulfill]; }];
    XCTAssertTrue([self waitUntil:^BOOL{ return encoder.othersWhileHeld > 0; } timeout:3], @"b is encoded while a is still encoding");
    dispatch_semaphore_signal(encoder.go);
    [self waitForExpectations:@[stored] timeout:10];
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
    XCTAssertEqual(dispatch_semaphore_wait(encoder.gatedStarted, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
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
    [self waitForExpectations:@[stored] timeout:10];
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
    XCTAssertEqual(dispatch_semaphore_wait(encoder.gatedStarted, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [cache removeImageForKey:@"k" cacheType:SDImageCacheTypeAll completion:^{ [done fulfill]; }];
    dispatch_semaphore_signal(encoder.go);
    [self waitForExpectations:@[done] timeout:10];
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
    XCTAssertEqual(dispatch_semaphore_wait(encoder.gatedStarted, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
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
    [self waitForExpectations:@[stored] timeout:10];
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
    [self waitForExpectations:@[stored] timeout:10];
    XCTAssertTrue(encoder.queried);
}

@end
