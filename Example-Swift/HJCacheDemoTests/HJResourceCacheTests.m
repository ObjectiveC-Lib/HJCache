//
//  HJResourceCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <objc/runtime.h>
#import <ImageIO/ImageIO.h>
#import <AVFoundation/AVFoundation.h>
#import <stdatomic.h>
#if __has_include(<HJCache/HJResourceCache.h>)
#import <HJCache/HJResourceCache.h>
#else
#import "HJResourceCache.h"
#endif

/// Reading `maxPixelSize` is the step between the disk read and the decode: the first read after `arm` signals
/// `reading` and waits for `go`, so a get of the disk can be held there while the test writes.
@interface HJGatedResourceCache : HJResourceCache
@property (nonatomic, strong) dispatch_semaphore_t reading;
@property (nonatomic, strong) dispatch_semaphore_t go;
- (void)arm;
/// Each decode then takes this long (spent in the decode step); `decodes` and `maxConcurrentDecodes` count them.
@property (nonatomic) useconds_t decodeDelay;
@property (readonly) NSInteger decodes;
@property (readonly) NSInteger maxConcurrentDecodes;
@end

@implementation HJGatedResourceCache {
    atomic_bool _armed;
    atomic_long _decodes, _running, _maxRunning;
}
- (NSInteger)decodes { return atomic_load(&_decodes); }
- (NSInteger)maxConcurrentDecodes { return atomic_load(&_maxRunning); }
- (void)arm {
    self.reading = dispatch_semaphore_create(0);
    self.go = dispatch_semaphore_create(0);
    atomic_store(&_armed, true);
}
- (CGFloat)maxPixelSize {
    atomic_fetch_add(&_decodes, 1);
    long running = atomic_fetch_add(&_running, 1) + 1;
    long max = atomic_load(&_maxRunning);
    while (running > max && !atomic_compare_exchange_weak(&_maxRunning, &max, running)) {}
    if (atomic_exchange(&_armed, false)) {
        dispatch_semaphore_signal(self.reading);
        dispatch_semaphore_wait(self.go, DISPATCH_TIME_FOREVER);
    }
    if (self.decodeDelay) usleep(self.decodeDelay);
    atomic_fetch_sub(&_running, 1);
    return [super maxPixelSize];
}
@end

/// An image whose encoding (off the main thread) waits until `gate` is signalled.
@interface HJBlockingEncodeImage : UIImage
@property (nonatomic, strong) dispatch_semaphore_t encoding;
@property (nonatomic, strong) dispatch_semaphore_t gate;
@end

@implementation HJBlockingEncodeImage
- (CGImageRef)CGImage {
    if (![NSThread isMainThread] && self.gate) {
        dispatch_semaphore_t release = self.gate;
        self.gate = nil; // only the first encode waits
        dispatch_semaphore_signal(self.encoding);
        dispatch_semaphore_wait(release, HJTestGateDeadline());
    }
    return [super CGImage];
}
@end

@interface HJTestMediaAsset : NSObject
@property PHAssetMediaType mediaType;
@end

@implementation HJTestMediaAsset
@end

@interface HJDeferredAssetCache : HJResourceCache
@property (copy) void (^imageResult)(NSData *, NSString *);
@property (copy) void (^videoResult)(NSString *, NSString *, BOOL, AVURLAsset *);
@end

@implementation HJDeferredAssetCache
- (void)_requestImageDataForAsset:(PHAsset *)asset handler:(void (^)(NSData *, NSString *))handler {
    self.imageResult = handler;
}
- (void)_exportVideo:(PHAsset *)asset handler:(void (^)(NSString *, NSString *, BOOL, AVURLAsset *))handler {
    self.videoResult = handler;
}
@end

/// Hands the requests to Photos to an array of the test, which so does not depend on the cache being alive.
@interface HJReleasedAssetCache : HJResourceCache
@property (nonatomic, strong) NSMutableArray *requests;
@end

@implementation HJReleasedAssetCache
- (void)_requestImageDataForAsset:(PHAsset *)asset handler:(void (^)(NSData *, NSString *))handler {
    [self.requests addObject:[handler copy]];
}
- (void)_exportVideo:(PHAsset *)asset handler:(void (^)(NSString *, NSString *, BOOL, AVURLAsset *))handler {
    [self.requests addObject:[handler copy]];
}
@end

@interface HJDiskCache (HJTestRawValue)
- (BOOL)_setValue:(NSData *)value filename:(NSString *)filename extendedData:(NSData *)extendedData forKey:(NSString *)key;
@end

@interface HJResourceCache (HJTestStore)
- (BOOL)_storeValue:(NSData *)value filePath:(NSString *)filePath moveFile:(BOOL)moveFile forKey:(NSString *)key
               type:(HJResourceType)type ext:(NSString *)ext extendedData:(NSData *)extendedData sequence:(uint64_t)sequence;
@end

/// Runs `afterStore` once a resource is stored: for a move, between the copy and the removal of the source.
@interface HJInterruptedMoveCache : HJResourceCache
@property (nonatomic, copy) dispatch_block_t afterStore;
@end

@implementation HJInterruptedMoveCache
- (BOOL)_storeValue:(NSData *)value filePath:(NSString *)filePath moveFile:(BOOL)moveFile forKey:(NSString *)key
               type:(HJResourceType)type ext:(NSString *)ext extendedData:(NSData *)extendedData sequence:(uint64_t)sequence {
    BOOL ok = [super _storeValue:value filePath:filePath moveFile:moveFile forKey:key type:type ext:ext extendedData:extendedData sequence:sequence];
    dispatch_block_t block = self.afterStore;
    self.afterStore = nil;
    if (block) block();
    return ok;
}
@end

#import <sqlite3.h>
#import <unistd.h>

@interface HJResourceCacheTests : HJCacheTestCase
@end

@implementation HJResourceCacheTests

- (void)testDeferredImageAssetDoesNotOverwriteANewerWrite {
    HJDeferredAssetCache *cache = [[HJDeferredAssetCache alloc] initWithPath:[self pathNamed:@"assets"]];
    HJTestMediaAsset *asset = [HJTestMediaAsset new];
    asset.mediaType = PHAssetMediaTypeImage;
    NSData *earlier = [self dataOfLength:64 seed:1];
    NSData *later = [self dataOfLength:64 seed:2];
    XCTestExpectation *finished = [self expectationWithDescription:@"asset completed"];
    [cache setAsset:(PHAsset *)asset forKey:@"k" extendedData:nil completion:^(HJResourceType type, BOOL success) {
        XCTAssertTrue(success);
        [finished fulfill];
    }];
    [cache setData:later forKey:@"k" type:HJResourceTypeImage mimeType:nil extendedData:nil completion:nil];
    cache.imageResult(earlier, nil);
    cache.imageResult = nil;
    [self waitForExpectationsWithTimeout:kHJTestHangTimeout handler:nil];
    XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeImage], later);
}

/// A write that stored nothing must not take an earlier pending one with it.
- (void)testFailedAssetKeepsAnEarlierPendingImage {
    HJDeferredAssetCache *cache = [[HJDeferredAssetCache alloc] initWithPath:[self pathNamed:@"assets"]];
    HJBlockingEncodeImage *image = [self blockingImageWithSize:CGSizeMake(20, 20)];
    HJTestMediaAsset *asset = [HJTestMediaAsset new];
    asset.mediaType = PHAssetMediaTypeImage;
    XCTestExpectation *failed = [self expectationWithDescription:@"asset failed"];
    XCTestExpectation *stored = [self expectationWithDescription:@"image stored"];
    dispatch_semaphore_t gate = image.gate;
    [cache setImage:image forKey:@"k" completion:^(HJResourceType type, BOOL success) {
        XCTAssertTrue(success);
        [stored fulfill];
    }];
    [cache setAsset:(PHAsset *)asset forKey:@"k" extendedData:nil completion:^(HJResourceType type, BOOL success) {
        XCTAssertFalse(success);
        [failed fulfill];
    }];
    cache.imageResult(nil, nil);
    cache.imageResult = nil;
    [self waitForExpectations:@[failed] timeout:kHJTestHangTimeout];
    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertNotNil([cache dataForKey:@"k" type:HJResourceTypeImage]);
}

/// The asset is stored while a later image is still encoding: it neither takes that image out of memory nor wins.
- (void)testPendingAssetDoesNotReplaceALaterImage {
    HJDeferredAssetCache *cache = [[HJDeferredAssetCache alloc] initWithPath:[self pathNamed:@"assets"]];
    HJBlockingEncodeImage *image = [self blockingImageWithSize:CGSizeMake(20, 20)];
    HJTestMediaAsset *asset = [HJTestMediaAsset new];
    asset.mediaType = PHAssetMediaTypeImage;
    NSData *earlier = [self dataOfLength:64 seed:1];
    XCTestExpectation *assetDone = [self expectationWithDescription:@"asset completed"];
    XCTestExpectation *imageDone = [self expectationWithDescription:@"image stored"];
    dispatch_semaphore_t gate = image.gate;
    [cache setAsset:(PHAsset *)asset forKey:@"k" extendedData:nil completion:^(HJResourceType type, BOOL success) {
        XCTAssertTrue(success);
        [assetDone fulfill];
    }];
    [cache setImage:image forKey:@"k" completion:^(HJResourceType type, BOOL success) {
        XCTAssertTrue(success);
        [imageDone fulfill];
    }];
    cache.imageResult(earlier, nil);
    cache.imageResult = nil;
    [self waitForExpectations:@[assetDone] timeout:kHJTestHangTimeout];
    XCTAssertTrue([cache imageForKey:@"k"] == image);
    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[imageDone] timeout:kHJTestHangTimeout];
    NSData *stored = [cache dataForKey:@"k" type:HJResourceTypeImage];
    XCTAssertNotNil(stored);
    XCTAssertNotEqualObjects(stored, earlier);
}

/// Two assets of one key delivered out of order: the later call wins; if it fails, the earlier one is kept.
- (void)testAssetsDeliveredOutOfOrder {
    for (NSNumber *laterFails in @[@NO, @YES]) {
        NSString *name = [@"assets" stringByAppendingString:laterFails.stringValue];
        HJDeferredAssetCache *cache = [[HJDeferredAssetCache alloc] initWithPath:[self pathNamed:name]];
        HJTestMediaAsset *asset = [HJTestMediaAsset new];
        asset.mediaType = PHAssetMediaTypeImage;
        NSData *first = [self dataOfLength:64 seed:1], *second = [self dataOfLength:64 seed:2];
        XCTestExpectation *done = [self expectationWithDescription:name];
        done.expectedFulfillmentCount = 2;
        [cache setAsset:(PHAsset *)asset forKey:@"k" extendedData:nil completion:^(HJResourceType type, BOOL success) {
            XCTAssertTrue(success);
            [done fulfill];
        }];
        void (^firstResult)(NSData *, NSString *) = cache.imageResult;
        [cache setAsset:(PHAsset *)asset forKey:@"k" extendedData:nil completion:^(HJResourceType type, BOOL success) {
            XCTAssertEqual(success, !laterFails.boolValue);
            [done fulfill];
        }];
        cache.imageResult(laterFails.boolValue ? nil : second, nil);
        cache.imageResult = nil;
        firstResult(first, nil);
        [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
        XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeImage], laterFails.boolValue ? first : second);
    }
}

/// A write that cannot reach the disk leaves the image in memory, which may be the only copy.
- (void)testAFailedWriteKeepsTheImageInMemory {
    NSString *path = [self pathNamed:@"assets"];
    HJDeferredAssetCache *cache = [[HJDeferredAssetCache alloc] initWithPath:path];
    [cache diskCacheForType:HJResourceTypeImage].errorLogsEnabled = NO; // opens the bucket
    HJTestMediaAsset *asset = [HJTestMediaAsset new];
    asset.mediaType = PHAssetMediaTypeImage;
    NSData *large = [self dataOfLength:60000 seed:1]; // a file: tmp/ cannot be written
    NSString *file = [self pathNamed:@"file.jpg"];
    XCTAssertTrue([large writeToFile:file atomically:YES]);
    [self setTempDirectoriesUnder:path writable:NO];
    UIImage *image = [self noiseImageWithSize:CGSizeMake(200, 200)];
    XCTestExpectation *failed = [self expectationWithDescription:@"failed"];
    failed.expectedFulfillmentCount = 4;
    void (^completion)(HJResourceType, BOOL) = ^(HJResourceType type, BOOL success) { XCTAssertFalse(success); [failed fulfill]; };
    [cache setImage:image forKey:@"k" completion:completion];
    [cache setAsset:(PHAsset *)asset forKey:@"k" extendedData:nil completion:completion];
    cache.imageResult(large, @"public.jpeg");
    cache.imageResult = nil;
    [cache setData:large forKey:@"k" type:HJResourceTypeImage mimeType:nil extendedData:nil completion:completion];
    [cache setFileAtPath:file forKey:@"k" type:HJResourceTypeImage extendedData:nil completion:completion];
    [self waitForExpectations:@[failed] timeout:kHJTestHangTimeout];
    XCTAssertTrue([cache imageForKey:@"k"] == image);

    // once it can be written, the stored data takes the place of the image in memory
    [self setTempDirectoriesUnder:path writable:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache setData:UIImagePNGRepresentation([self noiseImageWithSize:CGSizeMake(150, 150)]) forKey:@"k" type:HJResourceTypeImage
          mimeType:nil extendedData:nil completion:^(HJResourceType type, BOOL success) { XCTAssertTrue(success); [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertEqual(CGImageGetWidth([cache imageForKey:@"k"].CGImage), (size_t)150);
}

/// Writes that were called before a setImage: but run after it do not take its image out of memory.
- (void)testEarlierWritesStillQueuedDoNotEvictALaterImage {
    HJDeferredAssetCache *cache = [[HJDeferredAssetCache alloc] initWithPath:[self pathNamed:@"assets"]];
    HJTestMediaAsset *asset = [HJTestMediaAsset new];
    asset.mediaType = PHAssetMediaTypeImage;
    NSData *png = UIImagePNGRepresentation([self imageWithSize:CGSizeMake(30, 30) opaque:YES]);
    for (NSNumber *useAsset in @[@YES, @NO]) {
        dispatch_semaphore_t hold = dispatch_semaphore_create(0);
        XCTestExpectation *earlier = [self expectationWithDescription:@"earlier"], *later = [self expectationWithDescription:@"later"];
        HJBlockingEncodeImage *image = [self blockingImageWithSize:CGSizeMake(20, 20)];
        dispatch_semaphore_t gate = image.gate;
        void (^completion)(HJResourceType, BOOL) = ^(HJResourceType type, BOOL success) { XCTAssertTrue(success); [earlier fulfill]; };
        if (useAsset.boolValue) [cache setAsset:(PHAsset *)asset forKey:@"k" extendedData:nil completion:completion];
        dispatch_async([cache valueForKey:@"queue"], ^{ dispatch_semaphore_wait(hold, HJTestGateDeadline()); });
        if (useAsset.boolValue) cache.imageResult(png, @"public.png");
        else [cache setData:png forKey:@"k" type:HJResourceTypeImage mimeType:nil extendedData:nil completion:completion];
        cache.imageResult = nil;
        [cache setImage:image forKey:@"k" completion:^(HJResourceType type, BOOL success) { XCTAssertTrue(success); [later fulfill]; }];
        dispatch_semaphore_signal(hold);
        [self waitForExpectations:@[earlier] timeout:kHJTestHangTimeout];
        XCTAssertTrue([cache imageForKey:@"k"] == image, @"asset %@", useAsset);
        dispatch_semaphore_signal(gate);
        [self waitForExpectations:@[later] timeout:kHJTestHangTimeout];
        XCTAssertTrue([cache imageForKey:@"k"] == image);
    }
    XCTAssertEqual([[cache valueForKey:@"imagesInMemory"] count], 0u, @"nothing is kept once the writes have ended");
}

/// Removals called before a setImage: on another thread, but run after it, do not take its image out of memory. One
/// called after it does.
- (void)testEarlierRemovalsStillQueuedDoNotEvictALaterImage {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    [cache diskCacheForType:HJResourceTypeImage];
    UIImage *before = [self imageWithSize:CGSizeMake(5, 5) opaque:YES];
    for (int mode = 0; mode < 3; mode++) {
        XCTestExpectation *first = [self expectationWithDescription:@"first"];
        first.expectedFulfillmentCount = 2;
        for (NSString *key in @[@"k", @"old"]) [cache setImage:before forKey:key completion:^(HJResourceType type, BOOL ok) { [first fulfill]; }];
        [self waitForExpectations:@[first] timeout:kHJTestHangTimeout];

        dispatch_queue_t queue = [cache valueForKey:@"queue"];
        dispatch_semaphore_t hold = dispatch_semaphore_create(0), started = dispatch_semaphore_create(0);
        dispatch_async(queue, ^{
            dispatch_semaphore_signal(started);
            dispatch_semaphore_wait(hold, HJTestGateDeadline());
        });
        dispatch_semaphore_wait(started, DISPATCH_TIME_FOREVER);
        XCTestExpectation *removed = [self expectationWithDescription:@"removed"], *stored = [self expectationWithDescription:@"stored"];
        [self runUntilItWaits:^{ // in the queue
            if (mode == 0) { [cache removeResourceForKey:@"k" type:nil]; [cache removeResourceForKey:@"old" type:nil]; }
            else if (mode == 1) [cache removeAllResourcesOfType:nil];
            else { [cache moveKey:@"k" fromType:HJResourceTypeImage toType:HJResourceTypeOther]; [cache removeResourceForKey:@"old" type:nil]; }
            [removed fulfill];
        }];
        HJBlockingEncodeImage *image = [self blockingImageWithSize:CGSizeMake(20, 20)];
        dispatch_semaphore_t gate = image.gate;
        [cache setImage:image forKey:@"k" completion:^(HJResourceType type, BOOL ok) { XCTAssertTrue(ok); [stored fulfill]; }];
        dispatch_semaphore_signal(hold);
        [self waitForExpectations:@[removed] timeout:kHJTestHangTimeout];
        XCTAssertTrue([cache imageForKey:@"k"] == image, @"mode %d", mode);
        XCTAssertNil([cache imageForKey:@"old"], @"mode %d", mode);
        dispatch_semaphore_signal(gate);
        [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
        XCTAssertTrue([cache imageForKey:@"k"] == image);
        if (mode == 1) [cache removeAllResourcesOfType:nil];
        else [cache removeResourceForKey:@"k" type:nil];
        XCTAssertNil([cache imageForKey:@"k"], @"called after it");
    }
}

/// A bucket that is a symlink to the one of another type: one of the two is not used, whichever is asked first, and
/// neither a move nor a clear of it touches what the other holds.
- (void)testTwoTypesDoNotShareADirectory {
    for (int otherFirst = 0; otherFirst < 2; otherFirst++) {
        NSString *name = [NSString stringWithFormat:@"r%d", otherFirst], *path = [self pathNamed:name];
        XCTAssertTrue([[NSFileManager defaultManager] createDirectoryAtPath:[path stringByAppendingPathComponent:@"Others"] withIntermediateDirectories:YES attributes:nil error:nil]);
        XCTAssertEqual(symlink("Others", [path stringByAppendingPathComponent:@"Audios"].fileSystemRepresentation), 0);
        HJResourceCache *cache = [self cacheNamed:name];
        if (otherFirst) XCTAssertNil([cache diskCacheForType:HJResourceTypeOther]);
        XCTAssertNotNil([cache diskCacheForType:HJResourceTypeAudio], @"registered first");
        XCTAssertNil([cache diskCacheForType:HJResourceTypeOther]);
        NSData *data = [self dataOfLength:50000 seed:1];
        for (HJResourceType type in @[HJResourceTypeAudio, HJResourceTypeOther]) {
            XCTestExpectation *stored = [self expectationWithDescription:type];
            [cache setData:data forKey:@"k" type:type mimeType:nil extendedData:nil completion:^(HJResourceType t, BOOL ok) {
                XCTAssertEqual(ok, [type isEqualToString:HJResourceTypeAudio]);
                [stored fulfill];
            }];
            [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
        }
        XCTAssertFalse([cache moveKey:@"k" fromType:HJResourceTypeAudio toType:HJResourceTypeOther]);
        [cache removeResourceForKey:@"k" type:HJResourceTypeOther];
        [cache removeAllResourcesOfType:HJResourceTypeOther];
        XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeAudio], data);
        XCTAssertEqualObjects([cache typesForKey:@"k"], @[HJResourceTypeAudio]);
        XCTAssertTrue([cache moveKey:@"k" fromType:HJResourceTypeAudio toType:HJResourceTypeVideo], @"buckets of their own still work");
    }
}

/// A symlink is changed after its bucket was opened: a bucket that leads to the directory it had is not used (it
/// would share that bucket's storage: clearing one would clear the other).
- (void)testABucketDoesNotShareTheStorageOfAnOpenOne {
    NSString *path = [self pathNamed:@"r"];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in @[@"A", @"B"]) XCTAssertTrue([fm createDirectoryAtPath:[path stringByAppendingPathComponent:dir] withIntermediateDirectories:YES attributes:nil error:nil]);
    NSString *audios = [path stringByAppendingPathComponent:@"Audios"];
    XCTAssertEqual(symlink("A", audios.fileSystemRepresentation), 0);
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJDiskCache *audio = [cache diskCacheForType:HJResourceTypeAudio];
    XCTAssertNotNil(audio);
    XCTAssertEqual(unlink(audios.fileSystemRepresentation), 0);
    XCTAssertEqual(symlink("B", audios.fileSystemRepresentation), 0);
    XCTAssertEqual(symlink("A", [path stringByAppendingPathComponent:@"Others"].fileSystemRepresentation), 0);
    HJDiskCache *other = [cache diskCacheForType:HJResourceTypeOther];
    XCTAssertTrue(other == nil || other != audio);
    XCTAssertNil(other);
    NSData *data = [self dataOfLength:500 seed:1];
    XCTestExpectation *stored = [self expectationWithDescription:@"set"];
    [cache setData:data forKey:@"k" type:HJResourceTypeAudio mimeType:nil extendedData:nil completion:^(HJResourceType t, BOOL ok) {
        XCTAssertTrue(ok);
        [stored fulfill];
    }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    [cache removeAllResourcesOfType:HJResourceTypeOther];
    XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeAudio], data);
}

/// The symlink appears after the other bucket was opened: the bucket is not used, the move is refused, nothing is lost.
- (void)testAMoveWithinOneStorageIsRefused {
    NSString *path = [self pathNamed:@"r"];
    HJResourceCache *cache = [self cacheNamed:@"r"];
    XCTAssertNotNil([cache diskCacheForType:HJResourceTypeOther]);
    XCTAssertEqual(symlink("Others", [path stringByAppendingPathComponent:@"Audios"].fileSystemRepresentation), 0);
    XCTAssertNil([cache diskCacheForType:HJResourceTypeAudio], @"it would share the storage of Others");
    NSData *data = [self dataOfLength:50000 seed:1];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache setData:data forKey:@"k" type:HJResourceTypeOther mimeType:nil extendedData:nil completion:^(HJResourceType t, BOOL ok) { [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertFalse([cache moveKey:@"k" fromType:HJResourceTypeOther toType:HJResourceTypeAudio]);
    XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeOther], data);
}

/// The copy succeeds, the removal of the source does not: NO, both are kept, and a second call finishes the move.
- (void)testAMoveThatCannotRemoveTheSourceIsReported {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    UIImage *image = [self imageWithSize:CGSizeMake(20, 20) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache setImage:image forKey:@"k" completion:^(HJResourceType type, BOOL ok) { [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    HJDiskCache *images = [cache diskCacheForType:HJResourceTypeImage];
    images.errorLogsEnabled = NO;
    void (^sql)(const char *) = ^(const char *statement) {
        sqlite3 *db = NULL;
        XCTAssertEqual(sqlite3_open([images.path stringByAppendingPathComponent:@"manifest.sqlite"].UTF8String, &db), SQLITE_OK);
        XCTAssertEqual(sqlite3_exec(db, statement, NULL, NULL, NULL), SQLITE_OK);
        sqlite3_close(db);
    };
    sql("create trigger no_delete before delete on manifest begin select raise(abort, 'test'); end;");
    XCTAssertFalse([cache moveKey:@"k" fromType:HJResourceTypeImage toType:HJResourceTypeOther]);
    XCTAssertEqualObjects([NSSet setWithArray:[cache typesForKey:@"k"]], ([NSSet setWithObjects:HJResourceTypeImage, HJResourceTypeOther, nil]));
    XCTAssertTrue([cache imageForKey:@"k"] == image, @"the source is untouched, in memory too");
    sql("drop trigger no_delete;");
    XCTAssertTrue([cache moveKey:@"k" fromType:HJResourceTypeImage toType:HJResourceTypeOther]);
    XCTAssertEqualObjects([cache typesForKey:@"k"], @[HJResourceTypeOther]);
    XCTAssertNil([cache imageForKey:@"k"]);
}

- (void)testCurrentDeferredAssetStoresItsData {
    HJDeferredAssetCache *cache = [[HJDeferredAssetCache alloc] initWithPath:[self pathNamed:@"assets"]];
    HJTestMediaAsset *asset = [HJTestMediaAsset new];
    asset.mediaType = PHAssetMediaTypeImage;
    NSData *data = [self dataOfLength:64 seed:1];
    XCTestExpectation *finished = [self expectationWithDescription:@"asset stored"];
    [cache setAsset:(PHAsset *)asset forKey:@"k" extendedData:nil completion:^(HJResourceType type, BOOL success) {
        XCTAssertTrue(success);
        XCTAssertEqualObjects(type, HJResourceTypeImage);
        [finished fulfill];
    }];
    cache.imageResult(data, nil);
    cache.imageResult = nil;
    [self waitForExpectationsWithTimeout:kHJTestHangTimeout handler:nil];
    XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeImage], data);
}

/// The file of an asset of Photos may only be readable as long as the asset lives: it is kept until the file was copied,
/// both when that file is what `videoAssetStorage` asks for and when it stands in for a failed export.
- (void)testTheVideoAssetIsKeptUntilItsFileIsCopied {
    NSString *file = [self pathNamed:@"IMG_1.mov"];
    NSData *content = [self dataOfLength:4096 seed:1];
    XCTAssertTrue([content writeToFile:file atomically:YES]);
    for (int fallback = 0; fallback < 2; fallback++) {
        NSString *key = @(fallback).stringValue;
        HJDeferredAssetCache *cache = [[HJDeferredAssetCache alloc] initWithPath:[self pathNamed:@"assets"]];
        HJTestMediaAsset *asset = [HJTestMediaAsset new];
        asset.mediaType = PHAssetMediaTypeVideo;
        XCTestExpectation *finished = [self expectationWithDescription:@"stored"];
        [cache setAsset:(PHAsset *)asset forKey:key extendedData:nil completion:^(HJResourceType type, BOOL success) {
            XCTAssertTrue(success);
            [finished fulfill];
        }];
        dispatch_semaphore_t go = dispatch_semaphore_create(0);
        dispatch_queue_t queue = [cache valueForKey:@"_queue"];
        dispatch_async(queue, ^{ dispatch_semaphore_wait(go, HJTestGateDeadline()); });
        __weak AVURLAsset *kept = nil;
        @autoreleasepool {
            AVURLAsset *original = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:file] options:nil];
            kept = original;
            cache.videoResult(fallback ? nil : file, fallback ? nil : @"mov", NO, original);
            cache.videoResult = nil;
        }
        XCTAssertNotNil(kept, @"the copy has not begun");
        dispatch_semaphore_signal(go);
        [self waitForExpectations:@[finished] timeout:kHJTestHangTimeout];
        XCTAssertTrue([self waitUntil:^BOOL { return kept == nil; } timeout:kHJTestHangTimeout], @"released afterwards");
        XCTAssertEqualObjects([cache dataForKey:key type:HJResourceTypeVideo], content);
        XCTAssertTrue([NSFileManager.defaultManager fileExistsAtPath:file], @"copied, not moved");
    }
}

- (void)testDeferredVideoAssetDoesNotReturnAfterClear {
    HJDeferredAssetCache *cache = [[HJDeferredAssetCache alloc] initWithPath:[self pathNamed:@"assets"]];
    HJTestMediaAsset *asset = [HJTestMediaAsset new];
    asset.mediaType = PHAssetMediaTypeVideo;
    NSString *export = [self pathNamed:@"export.mov"];
    XCTAssertTrue([[self dataOfLength:64 seed:1] writeToFile:export atomically:YES]);
    XCTestExpectation *finished = [self expectationWithDescription:@"export completed"];
    [cache setAsset:(PHAsset *)asset forKey:@"k" extendedData:nil completion:^(HJResourceType type, BOOL success) {
        XCTAssertTrue(success);
        [finished fulfill];
    }];
    [cache removeAllResourcesOfType:nil];
    cache.videoResult(export, @"mov", YES, nil);
    cache.videoResult = nil;
    [self waitForExpectationsWithTimeout:kHJTestHangTimeout handler:nil];
    XCTAssertFalse([cache containsResourceForKey:@"k" type:HJResourceTypeVideo]);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:export]);
}

#pragma mark - Helpers

- (HJResourceCache *)cacheNamed:(NSString *)name {
    HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:name]];
    XCTAssertNotNil(cache);
    return cache;
}

/// `bytes` followed by `length` deterministic bytes.
- (NSData *)header:(const void *)bytes length:(NSUInteger)headerLength padTo:(NSUInteger)length {
    NSMutableData *data = [NSMutableData dataWithBytes:bytes length:headerLength];
    if (length > headerLength) [data appendData:[self dataOfLength:length - headerLength seed:3]];
    return data;
}

/// An ISO base media file header: ftyp box with a major brand and compatible brands.
- (NSData *)ftypWithMajor:(const char *)major compatible:(NSArray<NSString *> *)brands padTo:(NSUInteger)length {
    uint32_t size = (uint32_t)(16 + 4 * brands.count);
    uint8_t box[4] = {(uint8_t)(size >> 24), (uint8_t)(size >> 16), (uint8_t)(size >> 8), (uint8_t)size};
    NSMutableData *data = [NSMutableData dataWithBytes:box length:4];
    [data appendBytes:"ftyp" length:4];
    [data appendBytes:major length:4];
    [data appendBytes:"\0\0\0\0" length:4];
    for (NSString *brand in brands) [data appendData:[brand dataUsingEncoding:NSASCIIStringEncoding]];
    if (length > data.length) [data appendData:[self dataOfLength:length - data.length seed:4]];
    return data;
}

- (NSData *)imageDataOfType:(NSString *)uti size:(CGSize)size {
    UIImage *image = [self noiseImageWithSize:size];
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)uti, 1, NULL);
    if (!destination) return nil;
    CGImageDestinationAddImage(destination, image.CGImage, NULL);
    BOOL ok = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    return ok ? data : nil;
}

- (HJResourceType)store:(NSData *)data key:(NSString *)key type:(HJResourceType)type mime:(NSString *)mime
                 extended:(NSData *)extended in:(HJResourceCache *)cache {
    XCTestExpectation *done = [self expectationWithDescription:@"stored"];
    __block HJResourceType stored = nil;
    [cache setData:data forKey:key type:type mimeType:mime extendedData:extended completion:^(HJResourceType storedType, BOOL success) {
        XCTAssertTrue([NSThread isMainThread]);
        stored = success ? storedType : nil;
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    return stored;
}

- (HJResourceType)storeFile:(NSString *)path key:(NSString *)key type:(HJResourceType)type in:(HJResourceCache *)cache {
    XCTestExpectation *done = [self expectationWithDescription:@"stored"];
    __block HJResourceType stored = nil;
    [cache setFileAtPath:path forKey:key type:type extendedData:nil completion:^(HJResourceType storedType, BOOL success) {
        stored = success ? storedType : nil;
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    return stored;
}

#pragma mark - Recognition

- (void)testSignatures {
    struct { const char *bytes; NSUInteger length; __unsafe_unretained HJResourceType type; } cases[] = {
        {"\xFF\xD8\xFF\xE0", 4, HJResourceTypeImage},
        {"\x89PNG\r\n\x1a\n", 8, HJResourceTypeImage},
        {"GIF89a", 6, HJResourceTypeImage},
        {"RIFF\0\0\0\0WEBPVP8 ", 16, HJResourceTypeImage},
        {"II*\0", 4, HJResourceTypeImage},
        {"RIFF\0\0\0\0WAVEfmt ", 16, HJResourceTypeAudio},
        {"ID3\x04\0", 5, HJResourceTypeAudio},
        {"\xFF\xFB\x90\x00", 4, HJResourceTypeAudio},   // MPEG-1 layer III frame
        {"\xFF\xF1\x50\x80", 4, HJResourceTypeAudio},   // AAC ADTS
        {"fLaC", 4, HJResourceTypeAudio},
        {"OggS", 4, HJResourceTypeAudio},
        {"RIFF\0\0\0\0AVI LIST", 16, HJResourceTypeVideo},
        {"\x1A\x45\xDF\xA3", 4, HJResourceTypeVideo},
        {"%PDF-1.7", 8, nil},
        {"hello world", 11, nil},
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        NSData *data = [self header:cases[i].bytes length:cases[i].length padTo:128];
        XCTAssertEqualObjects([HJResourceCache resourceTypeForData:data], cases[i].type, @"case %zu", i);
    }
}

- (void)testISOBaseMediaBrandsTellImagesAudioAndVideoApart {
    XCTAssertEqualObjects([HJResourceCache resourceTypeForData:[self ftypWithMajor:"heic" compatible:(@[@"mif1", @"heic"]) padTo:128]], HJResourceTypeImage);
    XCTAssertEqualObjects([HJResourceCache resourceTypeForData:[self ftypWithMajor:"mif1" compatible:(@[@"heic"]) padTo:128]], HJResourceTypeImage);
    XCTAssertEqualObjects([HJResourceCache resourceTypeForData:[self ftypWithMajor:"avif" compatible:(@[@"mif1"]) padTo:128]], HJResourceTypeImage);
    XCTAssertEqualObjects([HJResourceCache resourceTypeForData:[self ftypWithMajor:"M4A " compatible:(@[@"isom"]) padTo:128]], HJResourceTypeAudio);
    XCTAssertEqualObjects([HJResourceCache resourceTypeForData:[self ftypWithMajor:"isom" compatible:(@[@"iso2", @"avc1", @"mp41"]) padTo:128]], HJResourceTypeVideo);
    XCTAssertEqualObjects([HJResourceCache resourceTypeForData:[self ftypWithMajor:"qt  " compatible:(@[@"qt  "]) padTo:128]], HJResourceTypeVideo);
    // an MP4 whose compatible brands happen to list "mif1" is still a video: the major brand decides
    XCTAssertEqualObjects([HJResourceCache resourceTypeForData:[self ftypWithMajor:"mp42" compatible:(@[@"mif1"]) padTo:128]], HJResourceTypeVideo);
}

- (void)testRealEncodedImagesAreImages {
    for (NSString *uti in @[@"public.jpeg", @"public.png", @"com.compuserve.gif", @"public.tiff", @"public.heic"]) {
        NSData *data = [self imageDataOfType:uti size:CGSizeMake(32, 32)];
        if (!data) continue; // encoder not available on this simulator
        XCTAssertEqualObjects([HJResourceCache resourceTypeForData:data], HJResourceTypeImage, @"%@", uti);
    }
}

- (void)testFilesAreRecognizedByContentThenByExtension {
    NSString *png = [self pathNamed:@"no-extension"];
    [[self imageDataOfType:@"public.png" size:CGSizeMake(8, 8)] writeToFile:png atomically:YES];
    XCTAssertEqualObjects([HJResourceCache resourceTypeForFileAtPath:png], HJResourceTypeImage);

    NSString *mp3 = [self pathNamed:@"song.mp3"];
    [[self dataOfLength:200 seed:1] writeToFile:mp3 atomically:YES]; // no recognizable header
    XCTAssertEqualObjects([HJResourceCache resourceTypeForFileAtPath:mp3], HJResourceTypeAudio);

    // the content wins over a lying extension
    NSString *lying = [self pathNamed:@"clip.mp4"];
    [[self imageDataOfType:@"public.png" size:CGSizeMake(8, 8)] writeToFile:lying atomically:YES];
    XCTAssertEqualObjects([HJResourceCache resourceTypeForFileAtPath:lying], HJResourceTypeImage);
}

- (void)testMimeTypeAndFallbackToOther {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *opaque = [self dataOfLength:300 seed:2];
    XCTAssertEqualObjects([cache resourceTypeForData:opaque mimeType:@"video/mp4"], HJResourceTypeVideo);
    XCTAssertEqualObjects([cache resourceTypeForData:opaque mimeType:@"audio/mpeg; charset=binary"], HJResourceTypeAudio);
    XCTAssertEqualObjects([cache resourceTypeForData:opaque mimeType:@"application/x-unknown-thing"], HJResourceTypeOther);
    XCTAssertEqualObjects([cache resourceTypeForData:opaque mimeType:nil], HJResourceTypeOther);
    // a signature wins over the MIME type
    NSData *png = [self imageDataOfType:@"public.png" size:CGSizeMake(8, 8)];
    XCTAssertEqualObjects([cache resourceTypeForData:png mimeType:@"video/mp4"], HJResourceTypeImage);
}

#pragma mark - Store and read

- (void)testDataGoesToTheBucketOfItsType {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *png = [self imageDataOfType:@"public.png" size:CGSizeMake(120, 120)];   // > 20KB: a file
    NSData *mp4 = [self ftypWithMajor:"isom" compatible:(@[@"mp41"]) padTo:4096];      // small, but videos are files
    NSData *mp3 = [self header:"ID3\x04\0" length:5 padTo:64 * 1024];
    NSData *other = [self dataOfLength:1000 seed:7];

    XCTAssertEqualObjects([self store:png key:@"k1" type:nil mime:nil extended:nil in:cache], HJResourceTypeImage);
    XCTAssertEqualObjects([self store:mp4 key:@"k2" type:nil mime:nil extended:nil in:cache], HJResourceTypeVideo);
    XCTAssertEqualObjects([self store:mp3 key:@"k3" type:nil mime:nil extended:nil in:cache], HJResourceTypeAudio);
    XCTAssertEqualObjects([self store:other key:@"k4" type:nil mime:nil extended:nil in:cache], HJResourceTypeOther);

    XCTAssertNotNil([cache imageForKey:@"k1"]);
    XCTAssertEqualObjects([cache dataForKey:@"k1" type:HJResourceTypeImage], png);
    XCTAssertEqualObjects([cache dataForKey:@"k2" type:HJResourceTypeVideo], mp4);
    XCTAssertEqualObjects([cache dataForKey:@"k3" type:HJResourceTypeAudio], mp3);
    XCTAssertEqualObjects([cache dataForKey:@"k4" type:HJResourceTypeOther], other);
    XCTAssertNil([cache dataForKey:@"k1" type:HJResourceTypeVideo]);

    // real file name extensions; the video is a file although it is small (File storage)
    XCTAssertEqualObjects([cache fileURLForKey:@"k1" type:HJResourceTypeImage].lastPathComponent, @"k1.png");
    XCTAssertEqualObjects([cache fileURLForKey:@"k2" type:HJResourceTypeVideo].lastPathComponent, @"k2.mp4");
    XCTAssertEqualObjects([cache fileURLForKey:@"k3" type:HJResourceTypeAudio].lastPathComponent, @"k3.mp3");
    XCTAssertNil([cache fileURLForKey:@"k4" type:HJResourceTypeOther], @"1000 bytes are stored in the database");
    XCTAssertEqual([cache sizeForKey:@"k4" type:HJResourceTypeOther], 1000ULL);
    XCTAssertEqual([cache sizeForKey:@"k2" type:HJResourceTypeVideo], 4096ULL);
    XCTAssertEqual([cache totalCostOfType:nil], (unsigned long long)(png.length + mp4.length + mp3.length + other.length));
}

- (void)testExplicitTypeWinsAndUnknownTypeFails {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *png = [self imageDataOfType:@"public.png" size:CGSizeMake(8, 8)];
    XCTAssertEqualObjects([self store:png key:@"k" type:HJResourceTypeOther mime:nil extended:nil in:cache], HJResourceTypeOther);
    XCTAssertEqualObjects([cache typesForKey:@"k"], @[HJResourceTypeOther]);
    XCTAssertNil([self store:png key:@"k" type:@"not-registered" mime:nil extended:nil in:cache]);
}

- (void)testSameKeyInSeveralTypes {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *cover = [self imageDataOfType:@"public.jpeg" size:CGSizeMake(16, 16)];
    NSData *video = [self ftypWithMajor:"mp42" compatible:(@[@"isom"]) padTo:8192];
    [self store:video key:@"https://example.com/v.mp4" type:nil mime:nil extended:nil in:cache];
    [self store:cover key:@"https://example.com/v.mp4" type:nil mime:nil extended:nil in:cache];

    NSArray *types = @[HJResourceTypeImage, HJResourceTypeVideo];
    XCTAssertEqualObjects([cache typesForKey:@"https://example.com/v.mp4"], types);
    // unsafe keys are hashed, the extension is kept
    NSString *name = [cache fileURLForKey:@"https://example.com/v.mp4" type:HJResourceTypeVideo].lastPathComponent;
    XCTAssertTrue([name hasSuffix:@".mp4"]);
    XCTAssertEqual(name.length, (NSUInteger)(64 + 4));

    [cache removeResourceForKey:@"https://example.com/v.mp4" type:HJResourceTypeVideo];
    XCTAssertEqualObjects([cache typesForKey:@"https://example.com/v.mp4"], @[HJResourceTypeImage]);
    [cache removeResourceForKey:@"https://example.com/v.mp4" type:nil];
    XCTAssertEqualObjects([cache typesForKey:@"https://example.com/v.mp4"], @[]);
    XCTAssertNil([cache imageForKey:@"https://example.com/v.mp4"], @"the memory cache is cleared too");
}

- (void)testFilesAreClonedNotMoved {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSString *source = [self pathNamed:@"movie"];
    NSData *content = [self ftypWithMajor:"qt  " compatible:(@[@"qt  "]) padTo:256 * 1024];
    [content writeToFile:source atomically:YES];

    XCTAssertEqualObjects([self storeFile:source key:@"m" type:nil in:cache], HJResourceTypeVideo);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:source]);
    NSURL *url = [cache fileURLForKey:@"m" type:HJResourceTypeVideo];
    XCTAssertEqualObjects(url.lastPathComponent, @"m.mov");
    XCTAssertEqualObjects([NSData dataWithContentsOfURL:url], content);

    XCTAssertNil([self storeFile:[self pathNamed:@"missing"] key:@"x" type:nil in:cache]);
}

- (void)testExtendedData {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *meta = [@"meta" dataUsingEncoding:NSUTF8StringEncoding];
    [self store:[self dataOfLength:64 * 1024 seed:1] key:@"k" type:nil mime:@"application/pdf" extended:meta in:cache];
    XCTAssertEqualObjects([cache extendedDataForKey:@"k" type:HJResourceTypeOther], meta);
    XCTAssertEqualObjects([cache fileURLForKey:@"k" type:HJResourceTypeOther].pathExtension, @"pdf");
}

- (void)testSetImageIsInMemoryAtOnceAndOnDiskLater {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    UIImage *image = [self imageWithSize:CGSizeMake(10, 10) opaque:NO];
    [cache setImage:image forKey:@"i"];
    XCTAssertEqual([cache imageForKey:@"i"], image);
    XCTAssertTrue([self waitUntil:^BOOL{ return [cache dataForKey:@"i" type:HJResourceTypeImage] != nil; } timeout:kHJTestHangTimeout]);
    [cache.imageMemoryCache removeAllObjects];
    UIImage *loaded = [cache imageForKey:@"i"];
    XCTAssertEqual(CGImageGetWidth(loaded.CGImage), (size_t)10);
}

- (void)testOverwritingAnImageDropsTheOldOneFromMemory {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    [cache setImage:[self imageWithSize:CGSizeMake(10, 10) opaque:YES] forKey:@"i"];
    [self store:[self imageDataOfType:@"public.png" size:CGSizeMake(20, 20)] key:@"i" type:nil mime:nil extended:nil in:cache];
    XCTAssertEqual(CGImageGetWidth([cache imageForKey:@"i"].CGImage), (size_t)20);
}

- (void)testRemoveRightAfterSetWins {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    [cache setData:[self dataOfLength:100 seed:1] forKey:@"k" type:nil mimeType:nil extendedData:nil completion:nil];
    [cache removeResourceForKey:@"k" type:nil]; // waits for the pending write
    XCTAssertEqualObjects([cache typesForKey:@"k"], @[]);
}

- (void)testMoveKey {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *big = [self dataOfLength:100 * 1024 seed:5];
    NSData *small = [self dataOfLength:500 seed:6];
    NSData *meta = [@"m" dataUsingEncoding:NSUTF8StringEncoding];
    [self store:big key:@"big" type:HJResourceTypeOther mime:nil extended:meta in:cache];
    [self store:small key:@"small" type:HJResourceTypeOther mime:nil extended:nil in:cache];

    XCTAssertTrue([cache moveKey:@"big" fromType:HJResourceTypeOther toType:HJResourceTypeVideo]);
    XCTAssertTrue([cache moveKey:@"small" fromType:HJResourceTypeOther toType:HJResourceTypeAudio]);
    XCTAssertFalse([cache moveKey:@"absent" fromType:HJResourceTypeOther toType:HJResourceTypeAudio]);

    XCTAssertEqualObjects([cache typesForKey:@"big"], @[HJResourceTypeVideo]);
    XCTAssertEqualObjects([cache dataForKey:@"big" type:HJResourceTypeVideo], big);
    XCTAssertEqualObjects([cache extendedDataForKey:@"big" type:HJResourceTypeVideo], meta);
    XCTAssertEqualObjects([cache dataForKey:@"small" type:HJResourceTypeAudio], small);
    XCTAssertNotNil([cache fileURLForKey:@"small" type:HJResourceTypeAudio], @"File storage: a file even when small");
    XCTAssertEqual([cache totalCostOfType:HJResourceTypeOther], 0ULL);
}

- (void)testRemoveAllOfOneType {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    [self store:[self dataOfLength:100 seed:1] key:@"a" type:HJResourceTypeOther mime:nil extended:nil in:cache];
    [self store:[self dataOfLength:100 seed:1] key:@"a" type:HJResourceTypeAudio mime:nil extended:nil in:cache];
    [cache removeAllResourcesOfType:HJResourceTypeOther];
    XCTAssertEqualObjects([cache typesForKey:@"a"], @[HJResourceTypeAudio]);
    [cache removeAllResourcesOfType:nil];
    XCTAssertEqual([cache totalCostOfType:nil], 0ULL);
}

#pragma mark - Buckets

- (void)testBucketsAreOpenedOnFirstUse {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    XCTAssertNil([cache imageForKey:@"x"]);
    XCTAssertEqualObjects([cache typesForKey:@"x"], @[]);
    XCTAssertEqualObjects([self filesAtPath:[self pathNamed:@"r"]], @[], @"reads create no database");

    [self store:[self dataOfLength:100 seed:1] key:@"x" type:nil mime:nil extended:nil in:cache];
    XCTAssertEqualObjects([self filesAtPath:[self pathNamed:@"r"]], @[@"Others"]);
}

- (void)testDefaultConfigurations {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJResourceBucketConfiguration *image = [cache configurationForType:HJResourceTypeImage];
    HJResourceBucketConfiguration *video = [cache configurationForType:HJResourceTypeVideo];
    XCTAssertEqualObjects(image.directoryName, @"Images");
    XCTAssertEqual(image.storageType, HJKVStorageTypeMixed);
    XCTAssertEqual(image.costLimit, 300UL * 1024 * 1024);
    XCTAssertEqual(video.storageType, HJKVStorageTypeFile);
    XCTAssertEqual(video.costLimit, 1024UL * 1024 * 1024);
    XCTAssertEqual(video.ageLimit, 3 * 24 * 60 * 60.0);
    HJDiskCache *disk = [cache diskCacheForType:HJResourceTypeVideo];
    XCTAssertEqual(disk.costLimit, 1024UL * 1024 * 1024);
    XCTAssertEqual(disk.freeDiskSpaceLimit, 0UL, @"see testBucketsHaveNoFreeDiskSpaceLimitByDefault");
    XCTAssertGreaterThan(cache.imageMemoryCache.costLimit, 0UL);
    XCTAssertLessThanOrEqual(cache.imageMemoryCache.costLimit, 256UL * 1024 * 1024);
}

- (void)testRegisteredContentTypesCopyMutableIdentifiers {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJResourceBucketConfiguration *config = [HJResourceBucketConfiguration new];
    config.directoryName = @"Sounds";
    config.storageType = HJKVStorageTypeFile;
    NSMutableString *uti = [@"public.audio" mutableCopy];
    config.contentTypes = @[uti];
    XCTAssertTrue([cache registerType:@"sound" configuration:config]);
    NSData *value = [@"sample" dataUsingEncoding:NSUTF8StringEncoding];
    XCTAssertEqualObjects([cache resourceTypeForData:value mimeType:@"audio/mpeg"], @"sound");
    [uti setString:@"public.image"];
    XCTAssertEqualObjects([cache configurationForType:@"sound"].contentTypes, (@[@"public.audio"]));
    XCTAssertEqualObjects([cache resourceTypeForData:value mimeType:@"audio/mpeg"], @"sound");
}

- (void)testMutableRegisteredTypeSurvivesUntilFullClear {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJResourceBucketConfiguration *config = [HJResourceBucketConfiguration new];
    config.directoryName = @"Documents";
    config.storageType = HJKVStorageTypeFile;
    NSMutableString *type = [@"pdf" mutableCopy];
    XCTAssertTrue([cache registerType:type configuration:config]);
    NSData *data = [self dataOfLength:64 seed:1];
    XCTAssertEqualObjects([self store:data key:@"k" type:@"pdf" mime:nil extended:nil in:cache], @"pdf");
    [type setString:HJResourceTypeOther];
    XCTAssertTrue([[cache typesForKey:@"k"] containsObject:@"pdf"]);
    [cache removeAllResourcesOfType:nil];
    XCTAssertFalse([cache containsResourceForKey:@"k" type:@"pdf"]);
}

/// The string given for a bucket that is not used (its directory is another bucket's) changes to another type's name.
- (void)testMutableRefusedTypeDoesNotRefuseAnotherType {
    NSFileManager *manager = NSFileManager.defaultManager;
    for (int i = 0; i < 40; i++) @autoreleasepool { // where a changed string lands in a set depends on its first hash
        NSString *path = [self pathNamed:[NSString stringWithFormat:@"r%d", i]];
        NSString *others = [path stringByAppendingPathComponent:@"Others"];
        XCTAssertTrue([manager createDirectoryAtPath:others withIntermediateDirectories:YES attributes:nil error:nil]);
        XCTAssertTrue([manager createSymbolicLinkAtPath:[path stringByAppendingPathComponent:@"Link"] withDestinationPath:others error:nil]);
        HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:path];
        HJResourceBucketConfiguration *config = [HJResourceBucketConfiguration new];
        config.directoryName = @"Link";
        config.storageType = HJKVStorageTypeFile;
        NSMutableString *type = [NSMutableString stringWithFormat:@"type%d", i];
        XCTAssertTrue([cache registerType:type configuration:config]);
        XCTAssertNil([cache diskCacheForType:type]);
        [type setString:HJResourceTypeAudio];
        XCTAssertNotNil([cache diskCacheForType:HJResourceTypeAudio], @"%d", i);
    }
}

- (void)testDataAndFileWritesSnapshotExplicitType {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *original = [self dataOfLength:64 seed:1];
    NSData *incoming = [self dataOfLength:64 seed:2];
    NSString *path = [self pathNamed:@"input.bin"];
    XCTAssertTrue([incoming writeToFile:path atomically:YES]);
    for (NSString *key in @[@"data", @"file"]) {
        XCTAssertEqualObjects([self store:original key:key type:HJResourceTypeOther mime:nil extended:nil in:cache],
                              HJResourceTypeOther);
    }
    dispatch_semaphore_t go = dispatch_semaphore_create(0);
    dispatch_async([cache valueForKey:@"queue"], ^{
        dispatch_semaphore_wait(go, HJTestGateDeadline());
    });
    XCTestExpectation *done = [self expectationWithDescription:@"both audio writes"];
    done.expectedFulfillmentCount = 2;
    void (^completion)(HJResourceType, BOOL) = ^(HJResourceType stored, BOOL ok) {
        XCTAssertTrue(ok);
        XCTAssertEqualObjects(stored, HJResourceTypeAudio);
        [done fulfill];
    };
    NSMutableString *type = [HJResourceTypeAudio mutableCopy];
    [cache setData:incoming forKey:@"data" type:type mimeType:nil extendedData:nil completion:completion];
    [cache setFileAtPath:path forKey:@"file" type:type extendedData:nil completion:completion];
    [type setString:HJResourceTypeOther];
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    for (NSString *key in @[@"data", @"file"]) {
        XCTAssertEqualObjects([cache dataForKey:key type:HJResourceTypeOther], original);
        XCTAssertEqualObjects([cache dataForKey:key type:HJResourceTypeAudio], incoming);
    }
}

- (void)testRegisteringACustomType {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJResourceBucketConfiguration *pdf = [HJResourceBucketConfiguration new];
    pdf.directoryName = @"Documents";
    pdf.storageType = HJKVStorageTypeFile;
    pdf.contentTypes = @[@"com.adobe.pdf"];
    pdf.headerMatcher = ^BOOL(NSData *header) {
        return header.length >= 5 && memcmp(header.bytes, "%PDF-", 5) == 0;
    };
    XCTAssertTrue([cache registerType:@"pdf" configuration:pdf]);

    HJResourceBucketConfiguration *clash = [HJResourceBucketConfiguration new];
    clash.directoryName = @"images"; // the image bucket's directory
    XCTAssertFalse([cache registerType:@"clash" configuration:clash]);
    HJResourceBucketConfiguration *sqlite = [HJResourceBucketConfiguration new];
    sqlite.directoryName = @"S";
    sqlite.storageType = HJKVStorageTypeSQLite;
    XCTAssertFalse([cache registerType:@"sqlite" configuration:sqlite]);

    NSData *doc = [self header:"%PDF-1.7\n" length:9 padTo:2048];
    XCTAssertEqualObjects([self store:doc key:@"d" type:nil mime:nil extended:nil in:cache], @"pdf");
    XCTAssertEqualObjects([self store:[self dataOfLength:100 seed:1] key:@"e" type:nil mime:@"application/pdf" extended:nil in:cache], @"pdf");
    XCTAssertEqualObjects([cache fileURLForKey:@"d" type:@"pdf"].lastPathComponent, @"d.pdf");

    // closed once used
    HJResourceBucketConfiguration *late = [HJResourceBucketConfiguration new];
    late.directoryName = @"Late";
    XCTAssertFalse([cache registerType:@"late" configuration:late]);
}

- (void)testConcurrentFirstUse {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSMutableArray *disks = [NSMutableArray array];
    NSLock *lock = [NSLock new];
    // copied before dispatch_apply: TSan reports the copy of a stack block that dispatch_apply makes while its
    // workers already run it (a report about the test's block, not about the cache)
    void (^work)(size_t) = [^(size_t i) {
        HJDiskCache *disk = [cache diskCacheForType:HJResourceTypeImage];
        [lock lock];
        if (disk) [disks addObject:disk];
        [lock unlock];
    } copy];
    dispatch_apply(16, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), work);
    XCTAssertEqual(disks.count, (NSUInteger)16);
    for (HJDiskCache *disk in disks) XCTAssertEqual(disk, disks.firstObject);
}

- (void)testConcurrentWritesAndReadsAcrossTypes {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *png = [self imageDataOfType:@"public.png" size:CGSizeMake(16, 16)];
    NSData *video = [self ftypWithMajor:"isom" compatible:(@[@"mp41"]) padTo:32 * 1024];
    dispatch_group_t group = dispatch_group_create();
    for (int i = 0; i < 200; i++) {
        NSString *key = [NSString stringWithFormat:@"k%d", i % 20];
        dispatch_group_enter(group);
        [cache setData:(i % 2 ? png : video) forKey:key type:nil mimeType:nil extendedData:nil completion:^(HJResourceType t, BOOL ok) {
            dispatch_group_leave(group);
        }];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            (void)[cache imageForKey:key];
            (void)[cache dataForKey:key type:HJResourceTypeVideo];
            (void)[cache typesForKey:key];
        });
    }
    XCTAssertTrue([self waitUntil:^BOOL{ return dispatch_group_wait(group, DISPATCH_TIME_NOW) == 0; } timeout:kHJTestHangTimeout]);
    for (int i = 0; i < 20; i++) {
        NSString *key = [NSString stringWithFormat:@"k%d", i];
        // i % 20 == i: the last write of key k<i> was at index 180 + i
        XCTAssertEqualObjects([cache dataForKey:key type:((180 + i) % 2 ? HJResourceTypeImage : HJResourceTypeVideo)], ((180 + i) % 2 ? png : video));
    }
}

- (void)testReopeningKeepsEverything {
    @autoreleasepool {
        HJResourceCache *cache = [self cacheNamed:@"r"];
        [self store:[self dataOfLength:50 * 1024 seed:1] key:@"k" type:HJResourceTypeAudio mime:nil extended:nil in:cache];
    }
    HJResourceCache *again = [self cacheNamed:@"r"];
    XCTAssertEqualObjects([again dataForKey:@"k" type:HJResourceTypeAudio], [self dataOfLength:50 * 1024 seed:1]);
}

#pragma mark - Sharing a path

- (void)testASecondInstanceOfThePathKeepsTheLimitsOfTheFirst {
    HJResourceCache *first = [self cacheNamed:@"r"];
    HJDiskCache *disk = [first diskCacheForType:HJResourceTypeImage];
    HJResourceCache *second = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"r"]];
    HJResourceBucketConfiguration *small = [second configurationForType:HJResourceTypeImage];
    small.costLimit = 1024;
    XCTAssertTrue([second registerType:HJResourceTypeImage configuration:small]);

    XCTAssertEqual([second diskCacheForType:HJResourceTypeImage], disk, @"one instance per directory");
    XCTAssertEqual(disk.costLimit, 300UL * 1024 * 1024, @"the second instance must not change the first one's limits");
}

- (void)testBucketsDoNotDependOnTheBlocksOfTheSharedDiskCache {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJDiskCache *disk = [cache diskCacheForType:HJResourceTypeOther];
    disk.customUnarchiveBlock = ^id(NSData *data) { return nil; };
    NSData *value = [self dataOfLength:100 seed:2];
    [self store:value key:@"k" type:HJResourceTypeOther mime:nil extended:nil in:cache];
    XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeOther], value);
}

- (void)testABucketOfAnHJCommonCachePathIsNotUsed {
    HJCommonCache *common = [[HJCommonCache alloc] initWithPath:[[self pathNamed:@"r"] stringByAppendingPathComponent:@"Others"]];
    XCTAssertNotNil(common);
    [common setObject:@"value" forKey:@"k"];
    HJResourceCache *cache = [self cacheNamed:@"r"];
    XCTAssertNil([cache diskCacheForType:HJResourceTypeOther]);
    XCTAssertNil([cache dataForKey:@"k" type:HJResourceTypeOther]);
    [common.memoryCache removeAllObjects];
    XCTAssertEqualObjects([common objectForKey:@"k"], @"value", @"the archived entry must survive");
}

- (void)testBucketsHaveNoFreeDiskSpaceLimitByDefault {
    // Each bucket trims on its own: with the same free disk space limit on every bucket, each one deletes the whole
    // shortfall from itself, so low disk space deleted up to 4 times what was needed (a bucket smaller than it: all).
    HJResourceCache *cache = [self cacheNamed:@"r"];
    for (HJResourceType type in @[HJResourceTypeImage, HJResourceTypeVideo, HJResourceTypeAudio, HJResourceTypeOther]) {
        XCTAssertEqual([cache configurationForType:type].freeDiskSpaceLimit, 0UL, @"%@", type);
        XCTAssertEqual([cache diskCacheForType:type].freeDiskSpaceLimit, 0UL, @"%@", type);
    }
    XCTAssertEqual([HJResourceBucketConfiguration new].freeDiskSpaceLimit, 0UL);
}

#pragma mark - Memory fill after a disk read

- (void)holdAnImageReadOfKey:(NSString *)key in:(HJGatedResourceCache *)cache during:(void (^)(void))write {
    [cache.imageMemoryCache removeAllObjects];
    [cache arm];
    XCTestExpectation *got = [self expectationWithDescription:@"got"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [cache imageForKey:key];
        [got fulfill];
    });
    XCTAssertEqual(dispatch_semaphore_wait(cache.reading, HJTestHangDeadline()), 0);
    write();
    dispatch_semaphore_signal(cache.go);
    [self waitForExpectations:@[got] timeout:kHJTestHangTimeout];
}

- (HJGatedResourceCache *)gatedCacheWithOldImageForKey:(NSString *)key {
    HJGatedResourceCache *cache = [[HJGatedResourceCache alloc] initWithPath:[self pathNamed:@"g"]];
    XCTAssertNotNil(cache);
    [self store:[self imageDataOfType:@"public.png" size:CGSizeMake(4, 4)] key:key type:HJResourceTypeImage mime:nil extended:nil in:cache];
    return cache;
}

- (void)testImageReadDoesNotPutTheOldImageBackOverASet {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    UIImage *newer = [self imageWithSize:CGSizeMake(9, 9) opaque:YES];
    [self holdAnImageReadOfKey:@"k" in:cache during:^{ [cache setImage:newer forKey:@"k"]; }];
    XCTAssertEqual([cache.imageMemoryCache objectForKey:@"k"], newer, @"the set came after the read");
}

- (void)testImageReadDoesNotShadowADataWriteMadeDuringIt {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self holdAnImageReadOfKey:@"k" in:cache during:^{
        [self store:[self imageDataOfType:@"public.png" size:CGSizeMake(9, 9)] key:@"k" type:HJResourceTypeImage mime:nil extended:nil in:cache];
    }];
    UIImage *image = [cache imageForKey:@"k"];
    XCTAssertEqual(CGImageGetWidth(image.CGImage), (size_t)9);
}

- (void)testImageReadDoesNotPutTheOldImageBackAfterARemoval {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self holdAnImageReadOfKey:@"k" in:cache during:^{ [cache removeResourceForKey:@"k" type:HJResourceTypeImage]; }];
    XCTAssertFalse([cache.imageMemoryCache containsObjectForKey:@"k"]);
    XCTAssertNil([cache imageForKey:@"k"]);
}

- (void)testImageReadDoesNotPutTheOldImageBackAfterRemoveAll {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self holdAnImageReadOfKey:@"k" in:cache during:^{ [cache removeAllResourcesOfType:nil]; }];
    XCTAssertFalse([cache.imageMemoryCache containsObjectForKey:@"k"]);
    XCTAssertNil([cache imageForKey:@"k"]);
}

- (void)testImageReadDoesNotPutTheOldImageBackAfterAMove {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self holdAnImageReadOfKey:@"k" in:cache during:^{
        XCTAssertTrue([cache moveKey:@"k" fromType:HJResourceTypeImage toType:HJResourceTypeOther]);
    }];
    XCTAssertFalse([cache.imageMemoryCache containsObjectForKey:@"k"]);
    XCTAssertNil([cache imageForKey:@"k"]);
}

- (void)testImageReadWithNoWriteStillFillsMemory {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self holdAnImageReadOfKey:@"k" in:cache during:^{}];
    XCTAssertTrue([cache.imageMemoryCache containsObjectForKey:@"k"]);
}

#pragma mark - Bounded decoding

- (void)testAsyncImageReadsDecodeOnABoundedNumberOfThreads {
    HJGatedResourceCache *cache = [[HJGatedResourceCache alloc] initWithPath:[self pathNamed:@"g"]];
    const int n = 48;
    NSData *png = [self imageDataOfType:@"public.png" size:CGSizeMake(8, 8)];
    for (int i = 0; i < n; i++) [self store:png key:@(i).stringValue type:HJResourceTypeImage mime:nil extended:nil in:cache];
    cache.decodeDelay = 20000;
    XCTestExpectation *got = [self expectationWithDescription:@"got"];
    got.expectedFulfillmentCount = n;
    for (int i = 0; i < n; i++) {
        [cache imageForKey:@(i).stringValue completion:^(UIImage *image) {
            XCTAssertNotNil(image);
            [got fulfill];
        }];
    }
    [self waitForExpectations:@[got] timeout:kHJTestHangTimeout];
    NSInteger cap = MAX(2, (NSInteger)NSProcessInfo.processInfo.activeProcessorCount);
    XCTAssertLessThanOrEqual(cache.maxConcurrentDecodes, cap);
}

#pragma mark - Concurrent reads of one key

- (void)testConcurrentAsyncImageReadsOfOneKeyDecodeOnce {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [cache.imageMemoryCache removeAllObjects];
    [cache arm];
    const int n = 6;
    XCTestExpectation *got = [self expectationWithDescription:@"got"];
    got.expectedFulfillmentCount = n;
    void (^check)(UIImage *) = ^(UIImage *image) {
        XCTAssertTrue([NSThread isMainThread]);
        XCTAssertNotNil(image);
        [got fulfill];
    };
    [cache imageForKey:@"k" completion:check];
    XCTAssertEqual(dispatch_semaphore_wait(cache.reading, HJTestHangDeadline()), 0);
    for (int i = 1; i < n; i++) [cache imageForKey:@"k" completion:check];
    dispatch_semaphore_signal(cache.go);
    [self waitForExpectations:@[got] timeout:kHJTestHangTimeout];
    XCTAssertEqual(cache.decodes, 1);
}

- (void)testAnImageReadAskedAfterAWriteDoesNotShareAnEarlierRead {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [cache.imageMemoryCache removeAllObjects];
    [cache arm];
    XCTestExpectation *first = [self expectationWithDescription:@"first"];
    XCTestExpectation *second = [self expectationWithDescription:@"second"];
    [cache imageForKey:@"k" completion:^(UIImage *image) { [first fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(cache.reading, HJTestHangDeadline()), 0);
    [self store:[self imageDataOfType:@"public.png" size:CGSizeMake(9, 9)] key:@"k" type:HJResourceTypeImage mime:nil extended:nil in:cache];
    __block UIImage *later = nil;
    [cache imageForKey:@"k" completion:^(UIImage *image) { later = image; [second fulfill]; }];
    dispatch_semaphore_signal(cache.go);
    [self waitForExpectations:@[first, second] timeout:kHJTestHangTimeout];
    XCTAssertEqual(CGImageGetWidth(later.CGImage), (size_t)9);
}

#pragma mark - Image encoding is not on the queue of writes and removals

- (HJBlockingEncodeImage *)blockingImageWithSize:(CGSize)size {
    UIImage *source = [self noiseImageWithSize:size];
    HJBlockingEncodeImage *image = [[HJBlockingEncodeImage alloc] initWithCGImage:source.CGImage];
    image.encoding = dispatch_semaphore_create(0);
    image.gate = dispatch_semaphore_create(0);
    return image;
}

/// Runs `block` on another thread; YES if it returned, while what the test holds is still held.
- (BOOL)returns:(dispatch_block_t)block {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ block(); dispatch_semaphore_signal(done); });
    return dispatch_semaphore_wait(done, HJTestHangDeadline()) == 0;
}

- (void)testARemovalDoesNotWaitForAnImageBeingEncoded {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    [self store:[self dataOfLength:100 seed:1] key:@"other" type:HJResourceTypeOther mime:nil extended:nil in:cache];
    HJBlockingEncodeImage *image = [self blockingImageWithSize:CGSizeMake(20, 20)];
    dispatch_semaphore_t release = image.gate;
    [cache setImage:image forKey:@"k"];
    XCTAssertEqual(dispatch_semaphore_wait(image.encoding, HJTestHangDeadline()), 0);

    BOOL returned = [self returns:^{ [cache removeResourceForKey:@"other" type:nil]; }];
    dispatch_semaphore_signal(release);
    XCTAssertTrue(returned, @"a removal waits for the disk, not for an image being encoded");
    XCTAssertTrue([self waitUntil:^BOOL{ return [[cache diskCacheForType:HJResourceTypeImage] containsObjectForKey:@"k"]; } timeout:kHJTestHangTimeout]);
    XCTAssertFalse([cache containsResourceForKey:@"other" type:HJResourceTypeOther]);
}

- (void)testARemovalWinsOverAnImageStillEncoding {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJBlockingEncodeImage *image = [self blockingImageWithSize:CGSizeMake(20, 20)];
    dispatch_semaphore_t release = image.gate;
    [cache setImage:image forKey:@"k"];
    XCTAssertEqual(dispatch_semaphore_wait(image.encoding, HJTestHangDeadline()), 0);
    __block atomic_bool returned = false;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        [cache removeResourceForKey:@"k" type:HJResourceTypeImage];
        atomic_store(&returned, true);
    });
    usleep(200000);
    dispatch_semaphore_signal(release);
    XCTAssertTrue([self waitUntil:^BOOL{ return atomic_load(&returned); } timeout:kHJTestHangTimeout]);
    [cache removeAllResourcesOfType:@"none"]; // after every queued write
    usleep(200000);
    [cache removeAllResourcesOfType:@"none"];
    XCTAssertFalse([[cache diskCacheForType:HJResourceTypeImage] containsObjectForKey:@"k"]);
    XCTAssertNil([cache imageForKey:@"k"]);
}

- (void)testALaterWriteWinsOverAnImageStillEncoding {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJBlockingEncodeImage *image = [self blockingImageWithSize:CGSizeMake(20, 20)];
    dispatch_semaphore_t release = image.gate;
    [cache setImage:image forKey:@"k"];
    XCTAssertEqual(dispatch_semaphore_wait(image.encoding, HJTestHangDeadline()), 0);
    NSData *later = [self imageDataOfType:@"public.png" size:CGSizeMake(9, 9)];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache setData:later forKey:@"k" type:HJResourceTypeImage mimeType:nil extendedData:nil completion:^(HJResourceType t, BOOL ok) { [stored fulfill]; }];
    usleep(200000);
    dispatch_semaphore_signal(release);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    usleep(300000);
    [cache removeAllResourcesOfType:@"none"];
    XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeImage], later);
    [cache.imageMemoryCache removeAllObjects];
    XCTAssertEqual(CGImageGetWidth([cache imageForKey:@"k"].CGImage), (size_t)9);
}

- (void)testALaterImageWinsOverAnEarlierOneStillEncoding {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJBlockingEncodeImage *image = [self blockingImageWithSize:CGSizeMake(20, 20)];
    dispatch_semaphore_t release = image.gate;
    [cache setImage:image forKey:@"k"];
    XCTAssertEqual(dispatch_semaphore_wait(image.encoding, HJTestHangDeadline()), 0);
    XCTestExpectation *later = [self expectationWithDescription:@"later"];
    [cache setImage:[self noiseImageWithSize:CGSizeMake(7, 7)] forKey:@"k" completion:^(HJResourceType type, BOOL ok) { [later fulfill]; }];
    usleep(200000);
    dispatch_semaphore_signal(release);
    [self waitForExpectations:@[later] timeout:kHJTestHangTimeout];
    usleep(300000);
    [cache removeAllResourcesOfType:@"none"];
    [cache.imageMemoryCache removeAllObjects];
    XCTAssertEqual(CGImageGetWidth([cache imageForKey:@"k"].CGImage), (size_t)7);
}

- (void)testRemoveAllWinsOverAnImageStillEncoding {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJBlockingEncodeImage *image = [self blockingImageWithSize:CGSizeMake(20, 20)];
    dispatch_semaphore_t release = image.gate;
    [cache setImage:image forKey:@"k"];
    XCTAssertEqual(dispatch_semaphore_wait(image.encoding, HJTestHangDeadline()), 0);
    __block atomic_bool returned = false;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{ [cache removeAllResourcesOfType:nil]; atomic_store(&returned, true); });
    usleep(200000);
    dispatch_semaphore_signal(release);
    XCTAssertTrue([self waitUntil:^BOOL{ return atomic_load(&returned); } timeout:kHJTestHangTimeout]);
    usleep(300000);
    [cache removeAllResourcesOfType:@"none"];
    XCTAssertFalse([[cache diskCacheForType:HJResourceTypeImage] containsObjectForKey:@"k"]);
}


#pragma mark - Write results

- (void)testSetImageReportsWhetherItWasStored {
    NSString *path = [self pathNamed:@"r"];
    HJResourceCache *cache = [self cacheNamed:@"r"];
    __block HJResourceType type = nil;
    __block BOOL ok = NO;
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache setImage:[self noiseImageWithSize:CGSizeMake(200, 200)] forKey:@"k" completion:^(HJResourceType t, BOOL success) {
        XCTAssertTrue(NSThread.isMainThread);
        type = t; ok = success;
        [stored fulfill];
    }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertTrue(ok);
    XCTAssertEqualObjects(type, HJResourceTypeImage);
    NSData *first = [cache dataForKey:@"k" type:HJResourceTypeImage];
    XCTAssertNotNil(first);
    [cache diskCacheForType:HJResourceTypeImage].errorLogsEnabled = NO;

    XCTestExpectation *nilImage = [self expectationWithDescription:@"nil image"];
    UIImage *noImage = nil; // a nil image on purpose: the parameter is nonnull
    [cache setImage:noImage forKey:@"n" completion:^(HJResourceType t, BOOL success) {
        XCTAssertFalse(success);
        XCTAssertNil(t);
        [nilImage fulfill];
    }];
    [self waitForExpectations:@[nilImage] timeout:kHJTestHangTimeout];

    [self setTempDirectoriesUnder:path writable:NO];
    XCTestExpectation *failed = [self expectationWithDescription:@"failed"];
    [cache setImage:[self noiseImageWithSize:CGSizeMake(201, 201)] forKey:@"k" completion:^(HJResourceType t, BOOL success) {
        XCTAssertFalse(success);
        XCTAssertNil(t);
        [failed fulfill];
    }];
    [self waitForExpectations:@[failed] timeout:kHJTestHangTimeout];
    [self setTempDirectoriesUnder:path writable:YES];
    XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeImage], first, @"the old image is kept on disk");
}


#pragma mark - Deallocs that write the cache, mutable arguments

/// Puts an image in `memory` that nothing else holds. `block` runs in its dealloc.
- (void)putImageIn:(HJMemoryCache *)memory key:(NSString *)key onDealloc:(dispatch_block_t)block {
    static char probeKey;
    @autoreleasepool {
        UIImage *image = [self imageWithSize:CGSizeMake(8, 8) opaque:YES];
        HJCacheDeallocProbe *probe = [HJCacheDeallocProbe new];
        probe.onDealloc = block;
        objc_setAssociatedObject(image, &probeKey, probe, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [memory setObject:image forKey:key];
    }
}

- (void)assertDeallocWriteSurvives:(void (^)(HJResourceCache *cache))change {
    HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:NSUUID.UUID.UUIDString]];
    cache.imageMemoryCache.releaseAsynchronously = NO;
    UIImage *later = [self imageWithSize:CGSizeMake(16, 12) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored by the dealloc"];
    __weak HJResourceCache *weakCache = cache;
    [self putImageIn:cache.imageMemoryCache key:@"k" onDealloc:^{
        [weakCache setImage:later forKey:@"new" completion:^(HJResourceType type, BOOL ok) {
            XCTAssertTrue(ok);
            [stored fulfill];
        }];
    }];
    @autoreleasepool { change(cache); } // the image may be autoreleased on its way out of memory
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertEqual([cache.imageMemoryCache objectForKey:@"new"], later);
    XCTAssertNotNil([cache dataForKey:@"new" type:HJResourceTypeImage]);
}

- (void)testReplacingAnImageWhoseDeallocSetsAnImage {
    UIImage *other = [self imageWithSize:CGSizeMake(8, 8) opaque:YES];
    [self assertDeallocWriteSurvives:^(HJResourceCache *cache) { [cache setImage:other forKey:@"k"]; }];
}

- (void)testDataReplacingAnImageWhoseDeallocSetsAnImage {
    NSData *data = UIImagePNGRepresentation([self imageWithSize:CGSizeMake(8, 8) opaque:YES]);
    [self assertDeallocWriteSurvives:^(HJResourceCache *cache) {
        [cache setData:data forKey:@"k" type:HJResourceTypeImage mimeType:nil extendedData:nil completion:nil];
    }];
}

- (void)testRemovingAnImageWhoseDeallocSetsAnImage {
    [self assertDeallocWriteSurvives:^(HJResourceCache *cache) { [cache removeResourceForKey:@"k" type:nil]; }];
}

- (void)testRemovingAllImagesWhoseDeallocSetsAnImage {
    [self assertDeallocWriteSurvives:^(HJResourceCache *cache) { [cache removeAllResourcesOfType:nil]; }];
}

/// Behind a write that holds the queue, so the arguments change before they are used.
- (void)testArgumentsAreTheOnesAtSubmission {
    HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"c"]];
    NSString *file = [self pathNamed:@"file.bin"];
    [[self dataOfLength:64 seed:3] writeToFile:file atomically:YES];
    NSData *big = [self dataOfLength:32 * 1024 * 1024 seed:1], *expected = [self dataOfLength:16 seed:2];
    NSMutableData *extended = [expected mutableCopy];
    NSMutableString *mimeType = [@"audio/mpeg" mutableCopy];
    XCTestExpectation *done = [self expectationWithDescription:@"stored"];
    done.expectedFulfillmentCount = 2;
    [cache setData:big forKey:@"big" type:HJResourceTypeOther mimeType:nil extendedData:nil completion:nil];
    [cache setData:[self dataOfLength:64 seed:4] forKey:@"data" type:nil mimeType:mimeType extendedData:extended completion:^(HJResourceType type, BOOL ok) {
        XCTAssertEqualObjects(type, HJResourceTypeAudio);
        [done fulfill];
    }];
    [cache setFileAtPath:file forKey:@"file" type:HJResourceTypeOther extendedData:extended completion:^(HJResourceType type, BOOL ok) {
        [done fulfill];
    }];
    [extended resetBytesInRange:NSMakeRange(0, extended.length)];
    [mimeType setString:@"video/mp4"];
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    XCTAssertEqualObjects([cache extendedDataForKey:@"data" type:HJResourceTypeAudio], expected);
    XCTAssertEqualObjects([cache extendedDataForKey:@"file" type:HJResourceTypeOther], expected);
}

/// Photos may deliver long after the call: the cache lives until then.
- (void)testAssetsAreStoredWhenTheCacheIsReleasedBeforePhotosDelivers {
    NSString *export = [self pathNamed:@"export.mov"];
    XCTAssertTrue([[self dataOfLength:4096 seed:2] writeToFile:export atomically:YES]);
    NSMutableArray *requests = [NSMutableArray new];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    stored.expectedFulfillmentCount = 2;
    __weak HJResourceCache *weakCache = nil;
    @autoreleasepool {
        HJReleasedAssetCache *cache = [[HJReleasedAssetCache alloc] initWithPath:[self pathNamed:@"r"]];
        cache.requests = requests;
        weakCache = cache;
        for (NSNumber *mediaType in @[@(PHAssetMediaTypeImage), @(PHAssetMediaTypeVideo)]) {
            HJTestMediaAsset *asset = [HJTestMediaAsset new];
            asset.mediaType = mediaType.integerValue;
            [cache setAsset:(PHAsset *)asset forKey:@"k" extendedData:nil completion:^(HJResourceType type, BOOL success) {
                XCTAssertTrue(success);
                [stored fulfill];
            }];
        }
    }
    // the calls have had their turn: only the requests to Photos are left
    XCTAssertFalse([self waitUntil:^BOOL{ return weakCache == nil; } timeout:0.3], @"kept for Photos");
    @autoreleasepool {
        void (^image)(NSData *, NSString *) = requests[0];
        void (^video)(NSString *, NSString *, BOOL, AVURLAsset *) = requests[1];
        image([self dataOfLength:64 seed:1], @"public.jpeg");
        video(export, @"mov", YES, nil);
        [requests removeAllObjects];
    }
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertTrue([self waitUntil:^BOOL{ return weakCache == nil; } timeout:kHJTestHangTimeout], @"released once done");
    HJResourceCache *cache = [self cacheNamed:@"r"];
    XCTAssertTrue([cache containsResourceForKey:@"k" type:HJResourceTypeImage]);
    XCTAssertTrue([cache containsResourceForKey:@"k" type:HJResourceTypeVideo]);
}

- (void)testResourceFileWithEmbeddedNULInKey {
    HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"r"]];
    NSData *data = [self dataOfLength:64 * 1024 seed:6];
    XCTestExpectation *done = [self expectationWithDescription:@"stored"];
    [cache setData:data forKey:@"a\0b" type:HJResourceTypeVideo mimeType:nil extendedData:nil completion:^(HJResourceType type, BOOL ok) {
        XCTAssertTrue(ok);
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    XCTAssertEqualObjects([cache dataForKey:@"a\0b" type:HJResourceTypeVideo], data);
}

/// `diskCacheForType:` writes the source of a move after it was copied, before it is removed: that value stays.
- (void)testAMoveKeepsWhatWasWrittenToTheSourceMeanwhile {
    NSData *extendedData = [self dataOfLength:4 seed:9];
    for (NSNumber *size in @[@64, @(64 * 1024)]) { // inline, file
        NSData *first = [self dataOfLength:size.unsignedIntegerValue seed:1];
        NSData *second = [self dataOfLength:size.unsignedIntegerValue seed:2];
        // another value; the same value with other extended data; the very same entry written again
        NSArray *writes = @[@[second, extendedData], @[first, [self dataOfLength:4 seed:8]], @[first, extendedData]];
        for (NSUInteger i = 0; i < writes.count; i++) {
            HJInterruptedMoveCache *cache = [[HJInterruptedMoveCache alloc] initWithPath:[self pathNamed:[NSString stringWithFormat:@"r%@-%lu", size, i]]];
            XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
            [cache setData:first forKey:@"k" type:HJResourceTypeOther mimeType:nil extendedData:extendedData completion:^(HJResourceType type, BOOL ok) {
                XCTAssertTrue(ok);
                [stored fulfill];
            }];
            [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
            HJDiskCache *source = [cache diskCacheForType:HJResourceTypeOther];
            cache.afterStore = ^{
                XCTAssertTrue([source _setValue:writes[i][0] filename:@"k" extendedData:writes[i][1] forKey:@"k"]);
            };
            XCTAssertFalse([cache moveKey:@"k" fromType:HJResourceTypeOther toType:HJResourceTypeAudio], @"not complete");
            XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeOther], writes[i][0]);
            XCTAssertEqualObjects([cache extendedDataForKey:@"k" type:HJResourceTypeOther], writes[i][1]);
            XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeAudio], first);

            XCTAssertTrue([cache moveKey:@"k" fromType:HJResourceTypeOther toType:HJResourceTypeAudio], @"the next one finishes it");
            XCTAssertFalse([cache containsResourceForKey:@"k" type:HJResourceTypeOther]);
            XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeAudio], writes[i][0]);
            XCTAssertEqualObjects([cache extendedDataForKey:@"k" type:HJResourceTypeAudio], writes[i][1]);
            XCTAssertEqual([self filesAtPath:[source.path stringByAppendingPathComponent:@"tmp"]].count, (NSUInteger)0);
        }
    }
}

/// Registration closes when a request is made: it would otherwise be stored by a configuration registered after it.
- (void)testRegistrationClosesWhenARequestIsMade {
    HJResourceBucketConfiguration *late = [HJResourceBucketConfiguration new];
    late.directoryName = @"Late";
    HJDeferredAssetCache *cache = [[HJDeferredAssetCache alloc] initWithPath:[self pathNamed:@"r"]];
    NSData *none = nil;
    [cache setData:none forKey:@"k" type:nil mimeType:nil extendedData:nil completion:nil];
    XCTAssertTrue([cache registerType:HJResourceTypeOther configuration:late], @"a request without data is none");
    HJTestMediaAsset *asset = [HJTestMediaAsset new];
    asset.mediaType = PHAssetMediaTypeImage;
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache setAsset:(PHAsset *)asset forKey:@"k" extendedData:nil completion:^(HJResourceType type, BOOL ok) {
        XCTAssertTrue(ok);
        [stored fulfill];
    }];
    late.directoryName = @"Later";
    XCTAssertFalse([cache registerType:HJResourceTypeImage configuration:late]);
    cache.imageResult([self dataOfLength:64 seed:1], @"public.jpeg");
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertEqualObjects([cache diskCacheForType:HJResourceTypeImage].path.lastPathComponent, @"Images");

    HJResourceCache *reading = [self cacheNamed:@"r2"];
    XCTestExpectation *read = [self expectationWithDescription:@"read"];
    [reading imageForKey:@"k" completion:^(UIImage *image) { [read fulfill]; }];
    XCTAssertFalse([reading registerType:HJResourceTypeImage configuration:late]);
    [self waitForExpectations:@[read] timeout:kHJTestHangTimeout];
}

#pragma mark - Several processes

- (void)testImagesAndDataFollowTheOtherProcess {
    NSString *path = [self pathNamed:@"m"], *images = [path stringByAppendingPathComponent:@"Images"];
    HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:path multiProcess:YES];
    XCTAssertTrue(cache.multiProcess);
    UIImage *small = [self imageWithSize:CGSizeMake(10, 10) opaque:YES], *large = [self imageWithSize:CGSizeMake(30, 30) opaque:YES];
    NSData *data = UIImagePNGRepresentation(large);
    CGFloat pixels = CGImageGetWidth([UIImage imageWithData:data].CGImage);
    XCTAssertNil([cache imageForKey:@"k"], @"before the bucket exists");
    // the other process creates it
    HJKVStorage *other = [[HJKVStorage alloc] initWithPath:images type:HJKVStorageTypeMixed multiProcess:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache setImage:small forKey:@"k" completion:^(HJResourceType type, BOOL ok) {
        XCTAssertTrue(ok);
        [stored fulfill];
    }];
    XCTAssertEqual([cache imageForKey:@"k"], small);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertNotNil([cache imageForKey:@"k"]);
    XCTAssertTrue([cache diskCacheForType:HJResourceTypeImage].multiProcess);
    XCTAssertTrue([cache diskCacheForType:HJResourceTypeOther].multiProcess);
    XCTAssertTrue([other saveItemWithKey:@"k" value:data]);
    XCTAssertEqual(CGImageGetWidth([cache imageForKey:@"k"].CGImage), (size_t)pixels);
    XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeImage], data);
    XCTAssertTrue([cache.imageMemoryCache containsObjectForKey:@"k"]);
    XCTAssertTrue([other removeItemForKey:@"k"]);
    XCTAssertNil([cache imageForKey:@"k"]);
}

- (void)testTypesOfMIMETypesAndExtensions {
    HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"mime"]];
    HJResourceBucketConfiguration *documents = [HJResourceBucketConfiguration new];
    documents.directoryName = @"Documents";
    documents.storageType = HJKVStorageTypeMixed;
    documents.contentTypes = @[@"com.example.not-declared", @"COM.adobe.PDF"];
    XCTAssertTrue([cache registerType:@"document" configuration:documents]);
    NSData *unknown = [@"no signature here" dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary<NSString *, HJResourceType> *expected = @{
        @"image/png": HJResourceTypeImage, @"IMAGE/JPEG": HJResourceTypeImage, @" image/webp ; charset=binary": HJResourceTypeImage,
        @"video/mp4": HJResourceTypeVideo, @"video/quicktime": HJResourceTypeVideo, @"audio/mpeg": HJResourceTypeAudio,
        @"audio/wav": HJResourceTypeAudio, @"application/pdf": @"document", @"text/plain": HJResourceTypeOther,
        @"application/x-not-a-type": HJResourceTypeOther, @"": HJResourceTypeOther, @" ; ": HJResourceTypeOther,
    };
    for (NSString *mime in expected) XCTAssertEqualObjects([cache resourceTypeForData:unknown mimeType:mime], expected[mime], @"%@", mime);
    XCTAssertEqualObjects([HJResourceCache resourceTypeForFileAtPath:@"/none/a.HEIC"], HJResourceTypeImage);
    XCTAssertEqualObjects([HJResourceCache resourceTypeForFileAtPath:@"/none/a.mov"], HJResourceTypeVideo);
    XCTAssertEqualObjects([HJResourceCache resourceTypeForFileAtPath:@"/none/a.m4a"], HJResourceTypeAudio);
    XCTAssertNil([HJResourceCache resourceTypeForFileAtPath:@"/none/a.unknownext"]);
}

- (void)testFailedInitDoesNotTouchTheMutex {
    [self assertFailedInitOf:HJResourceCache.class leavesLockAlone:^id(id cache) {
        return [(HJResourceCache *)cache initWithPath:@""];
    }];
    [self assertFailedInitOf:HJResourceCache.class leavesLockAlone:^id(id cache) {
        return [(HJResourceCache *)cache initWithPath:@"" multiProcess:YES];
    }];
}

@end
