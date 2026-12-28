//
//  HJVideoCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <stdatomic.h>

static atomic_int gPHPlayerItemRequestCount = 0;
static NSURL *gPHMockAssetURL = nil;

@interface PHImageManager (HJTestSingleRequest)
- (PHImageRequestID)hj_testRequestPlayerItemForVideo:(PHAsset *)asset
                                             options:(nullable PHVideoRequestOptions *)options
                                       resultHandler:(void (^)(AVPlayerItem * _Nullable playerItem, NSDictionary * _Nullable info))resultHandler;
@end

@implementation PHImageManager (HJTestSingleRequest)
- (PHImageRequestID)hj_testRequestPlayerItemForVideo:(PHAsset *)asset
                                             options:(nullable PHVideoRequestOptions *)options
                                       resultHandler:(void (^)(AVPlayerItem * _Nullable playerItem, NSDictionary * _Nullable info))resultHandler {
    atomic_fetch_add(&gPHPlayerItemRequestCount, 1);
    NSURL *url = gPHMockAssetURL;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        AVPlayerItem *item = url ? [AVPlayerItem playerItemWithAsset:[AVURLAsset URLAssetWithURL:url options:nil]] : nil;
        if (resultHandler) resultHandler(item, nil);
    });
    return 1;
}
@end

/// Stands for a PHAsset: the cache below never asks Photos.
@interface HJTestVideoAsset : NSObject
@end
@implementation HJTestVideoAsset
@end

/// Exports are delivered by the test: one handler per setVideo:, in call order.
@interface HJDeferredVideoCache : HJVideoCache
@property (readonly) NSMutableArray<void (^)(NSString *path, BOOL temporary)> *exports;
@end
@implementation HJDeferredVideoCache {
    NSMutableArray *_exports;
}
- (NSMutableArray *)exports {
    @synchronized (self) { return _exports ?: (_exports = [NSMutableArray new]); }
}
- (void)exportVideo:(PHAsset *)video handler:(void (^)(NSString *path, BOOL temporary))handler {
    @synchronized (self) { [self.exports addObject:[handler copy]]; }
}
@end

/// Hands its exports to an array of the test, which so does not depend on the cache being alive.
@interface HJReleasedVideoCache : HJVideoCache
@property (nonatomic, strong) NSMutableArray *requests;
@end
@implementation HJReleasedVideoCache
- (void)exportVideo:(PHAsset *)video handler:(void (^)(NSString *path, BOOL temporary))handler {
    @synchronized (self.requests) { [self.requests addObject:[handler copy]]; }
}
@end

@interface HJVideoCacheTests : HJCacheTestCase
@end

extern void _HJVideoFileForAsset(AVAsset *asset, HJVideoAssetStorage storage,
                                 void (^handler)(NSString *path, NSString *ext, BOOL temporary));

@implementation HJVideoCacheTests

#pragma mark - Helpers

- (HJVideoCache *)cacheNamed:(NSString *)name {
    HJVideoCache *cache = [[HJVideoCache alloc] initWithPath:[self pathNamed:name]];
    XCTAssertNotNil(cache);
    return cache;
}

/// Writes a small H.264 movie (64x64, 10 fps). Returns nil if the encoder is not available.
- (NSURL *)makeVideoWithDuration:(int)seconds {
    return [self makeVideoWithDuration:seconds width:64 height:64];
}

- (NSURL *)makeVideoWithDuration:(int)seconds width:(int)width height:(int)height {
    return [self makeVideoWithDuration:seconds width:width height:height fileType:AVFileTypeMPEG4 ext:@"mp4"];
}

- (NSURL *)makeVideoWithDuration:(int)seconds width:(int)width height:(int)height fileType:(AVFileType)fileType ext:(NSString *)ext {
    NSURL *url = [NSURL fileURLWithPath:[self pathNamed:[NSString stringWithFormat:@"sample-%dx%d.%@", width, height, ext]]];
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    
    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:url fileType:fileType error:nil];
    if (!writer) return nil;
    NSDictionary *settings = @{AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @(width), AVVideoHeightKey: @(height)};
    AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];
    NSDictionary *attributes = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                                 (id)kCVPixelBufferWidthKey: @(width),
                                 (id)kCVPixelBufferHeightKey: @(height)};
    AVAssetWriterInputPixelBufferAdaptor *adaptor =
        [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                                                         sourcePixelBufferAttributes:attributes];
    if (![writer canAddInput:input]) return nil;
    [writer addInput:input];
    if (![writer startWriting]) return nil;
    [writer startSessionAtSourceTime:kCMTimeZero];
    
    const int fps = 10;
    for (int i = 0; i < fps * seconds; i++) {
        while (!input.readyForMoreMediaData) {
            [NSThread sleepForTimeInterval:0.005];
        }
        CVPixelBufferRef buffer = NULL;
        if (CVPixelBufferPoolCreatePixelBuffer(NULL, adaptor.pixelBufferPool, &buffer) != kCVReturnSuccess) return nil;
        CVPixelBufferLockBaseAddress(buffer, 0);
        memset(CVPixelBufferGetBaseAddress(buffer), (i * 7) & 0xFF, CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer));
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        [adaptor appendPixelBuffer:buffer withPresentationTime:CMTimeMake(i, fps)];
        CVPixelBufferRelease(buffer);
    }
    [input markAsFinished];
    
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(finished); }];
    dispatch_semaphore_wait(finished, HJTestHangDeadline());
    return writer.status == AVAssetWriterStatusCompleted ? url : nil;
}

#pragma mark - File names

- (void)testFileNames {
    HJVideoCache *cache = [self cacheNamed:@"v"];
    NSPredicate *hashed = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", @"^[0-9a-f]{64}\\.mp4$"];
    
    XCTAssertEqualObjects([cache getFileNameForKey:@"clip1"], @"clip1.mp4");
    XCTAssertTrue([hashed evaluateWithObject:[cache getFileNameForKey:@"https://example.com/v/clip.mp4"]]);
    XCTAssertNil([cache getPathForKey:@"clip1"], @"nothing cached: no file");
}

- (void)testPathIsOnlyReturnedForAFileThatExists {
    HJVideoCache *cache = [self cacheNamed:@"v"];
    NSString *source = [self pathNamed:@"source.mp4"];
    NSString *small = [self pathNamed:@"small.mp4"];
    [[self dataOfLength:64 * 1024 seed:6] writeToFile:source atomically:YES];
    [[self dataOfLength:4 * 1024 seed:7] writeToFile:small atomically:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    XCTestExpectation *storedSmall = [self expectationWithDescription:@"stored small"];
    
    [cache setVideoWithPath:source videoData:nil forKey:@"clip1" withType:HJCachesTypeDisk withBlock:^{ [stored fulfill]; }];
    [cache setVideoWithPath:small videoData:nil forKey:@"tiny" withType:HJCachesTypeDisk withBlock:^{ [storedSmall fulfill]; }];
    [self waitForExpectations:@[stored, storedSmall] timeout:kHJTestHangTimeout];
    
    NSString *path = [cache getPathForKey:@"clip1"];
    XCTAssertTrue([path hasSuffix:@"/data/clip1.mp4"]);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:path]);
    
    // 4KB is below the inline threshold: kept in the database, no file
    XCTAssertTrue([cache containsVideoForKey:@"tiny"]);
    XCTAssertNil([cache getPathForKey:@"tiny"]);
    XCTAssertEqual([cache getFileSizeForKey:@"tiny"], 4 * 1024ULL);
    XCTAssertEqual([cache getFileSizeForKey:@"clip1"], 64 * 1024ULL);
    
    [cache removeVideoForKey:@"clip1"];
    XCTAssertNil([cache getPathForKey:@"clip1"]);
}

#pragma mark - Caching files

- (void)testCachingAFileByPath {
    HJVideoCache *cache = [self cacheNamed:@"v"];
    NSData *content = [self dataOfLength:64 * 1024 seed:9];
    NSString *source = [self pathNamed:@"source.mp4"];
    [content writeToFile:source atomically:YES];
    NSData *meta = [@"thumbnail-info" dataUsingEncoding:NSUTF8StringEncoding];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    
    [cache setVideoWithPath:source videoData:meta forKey:@"clip" withType:HJCachesTypeDisk withBlock:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    
    XCTAssertTrue([cache containsVideoForKey:@"clip"]);
    XCTAssertEqualObjects([cache getVideoForKey:@"clip"], content);
    XCTAssertEqualObjects([cache getVideoDataForKey:@"clip"], meta);
}

- (void)testUnsafeKeysCanBeCached {
    HJVideoCache *cache = [self cacheNamed:@"v"];
    NSData *content = [self dataOfLength:4096 seed:2];
    NSString *source = [self pathNamed:@"source.mp4"];
    [content writeToFile:source atomically:YES];
    NSString *key = @"https://example.com/videos/1.mp4?sig=abc";
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    
    [cache setVideoWithPath:source videoData:nil forKey:key withType:HJCachesTypeDisk withBlock:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    
    XCTAssertEqualObjects([cache getVideoForKey:key], content);
}

- (void)testRemoveVideos {
    HJVideoCache *cache = [self cacheNamed:@"v"];
    NSString *source = [self pathNamed:@"source.mp4"];
    [[self dataOfLength:2048 seed:1] writeToFile:source atomically:YES];
    for (NSString *key in @[@"a", @"b"]) {
        XCTestExpectation *stored = [self expectationWithDescription:key];
        [cache setVideoWithPath:source videoData:nil forKey:key withType:HJCachesTypeDisk withBlock:^{ [stored fulfill]; }];
        [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    }
    
    [cache removeVideoForKey:@"a"];
    XCTAssertFalse([cache containsVideoForKey:@"a"]);
    XCTAssertTrue([cache containsVideoForKey:@"b"]);
    
    [cache removeAllVideos];
    XCTAssertFalse([cache containsVideoForKey:@"b"]);
}

#pragma mark - Thumbnails

- (void)testThumbnailFromVideo {
    NSURL *video = [self makeVideoWithDuration:3];
    if (!video) {
        XCTSkip(@"H.264 encoding is not available in this environment");
    }
    
    XCTAssertNotNil([HJVideoCache getImageForVideo:video]);
}

/// The result of `generate`, which calls the block it is given. Checked after the wait, not in the callback: one that comes
/// too late would fail the test that runs then.
- (void)imageFrom:(void (^)(void (^completed)(UIImage *, BOOL)))generate check:(void (^)(UIImage *image, BOOL isSucc))check {
    XCTestExpectation *finished = [[XCTestExpectation alloc] initWithDescription:@"completed"];
    __block UIImage *result = nil;
    __block BOOL succeeded = NO, onMainThread = NO;
    generate(^(UIImage *image, BOOL isSucc) {
        result = image;
        succeeded = isSucc;
        onMainThread = [NSThread isMainThread];
        [finished fulfill];
    });
    if ([XCTWaiter waitForExpectations:@[finished] timeout:kHJTestHangTimeout] != XCTWaiterResultCompleted) {
        XCTFail(@"no callback");
        return;
    }
    XCTAssertTrue(onMainThread);
    check(result, succeeded);
}

- (void)testGenerateImageFromVideoReportsSuccess {
    NSURL *video = [self makeVideoWithDuration:3];
    if (!video) {
        XCTSkip(@"H.264 encoding is not available in this environment");
    }
    [self imageFrom:^(void (^completed)(UIImage *, BOOL)) {
        [HJVideoCache generateImageFromVideo:video completed:completed];
    } check:^(UIImage *image, BOOL isSucc) {
        XCTAssertTrue(isSucc);
        XCTAssertNotNil(image);
    }];
}

- (void)testGenerateImageFromMissingVideoReportsFailure {
    NSURL *missing = [NSURL fileURLWithPath:[self pathNamed:@"does-not-exist.mp4"]];
    [self imageFrom:^(void (^completed)(UIImage *, BOOL)) {
        [HJVideoCache generateImageFromVideo:missing completed:completed];
    } check:^(UIImage *image, BOOL isSucc) {
        XCTAssertFalse(isSucc);
        XCTAssertNil(image);
    }];
}

/// Somebody waits for the image: not at background (or utility) priority, which may not run at all while the cores are busy.
- (void)testGeneratingAnImageDoesNotRunAtALowPriority {
    NSURL *missing = [NSURL fileURLWithPath:[self pathNamed:@"does-not-exist.mp4"]];
    __block atomic_uint qos = 0;
    Method method = class_getInstanceMethod(AVURLAsset.class, @selector(initWithURL:options:));
    typedef id (*Init)(id, SEL, NSURL *, NSDictionary *);
    Init original = (Init)method_getImplementation(method);
    IMP replacement = imp_implementationWithBlock(^id(id __unsafe_unretained asset, NSURL *url, NSDictionary *options) {
        if ([url isEqual:missing]) atomic_store(&qos, qos_class_self());
        return original(asset, @selector(initWithURL:options:), url, options);
    });
    method_setImplementation(method, replacement);
    [self imageFrom:^(void (^completed)(UIImage *, BOOL)) {
        [HJVideoCache generateImageFromVideo:missing maximumSize:CGSizeMake(200, 200) completed:completed];
    } check:^(UIImage *image, BOOL isSucc) {
        XCTAssertFalse(isSucc);
    }];
    method_setImplementation(method, (IMP)original);
    XCTAssertGreaterThanOrEqual(atomic_load(&qos), (unsigned)QOS_CLASS_USER_INITIATED);
}

#pragma mark - Files are registered, not rewritten

- (void)testCachingAFileByPathClonesItIntoTheDataDirectory {
    HJVideoCache *cache = [self cacheNamed:@"v"];
    NSData *content = [self dataOfLength:256 * 1024 seed:4];
    NSString *source = [self pathNamed:@"source.mp4"];
    [content writeToFile:source atomically:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    
    [cache setVideoWithPath:source videoData:nil forKey:@"clip" withType:HJCachesTypeDisk withBlock:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    
    // the source is kept, the cache has its own file at the documented path
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:source]);
    NSString *cached = [cache getPathForKey:@"clip"];
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:cached], content);
    XCTAssertEqual([cache.diskCache totalCost], (NSInteger)content.length);
    
    // overwriting replaces the file and leaves no orphan behind
    NSData *other = [self dataOfLength:128 * 1024 seed:5];
    [other writeToFile:source atomically:YES];
    XCTestExpectation *again = [self expectationWithDescription:@"again"];
    [cache setVideoWithPath:source videoData:nil forKey:@"clip" withType:HJCachesTypeDisk withBlock:^{ [again fulfill]; }];
    [self waitForExpectations:@[again] timeout:kHJTestHangTimeout];
    XCTAssertEqualObjects([cache getVideoForKey:@"clip"], other);
    XCTAssertEqual([self filesAtPath:[[self pathNamed:@"v"] stringByAppendingPathComponent:@"data"]].count, (NSUInteger)1);
}

- (void)testVideoDataIsReadWithoutReadingTheVideoFile {
    HJVideoCache *cache = [self cacheNamed:@"v"];
    NSString *source = [self pathNamed:@"source.mp4"];
    [[self dataOfLength:64 * 1024 seed:3] writeToFile:source atomically:YES];
    NSData *meta = [@"meta" dataUsingEncoding:NSUTF8StringEncoding];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache setVideoWithPath:source videoData:meta forKey:@"clip" withType:HJCachesTypeDisk withBlock:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    NSString *file = [cache getPathForKey:@"clip"];
    
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0} ofItemAtPath:file error:nil];
    NSData *videoData = [cache getVideoDataForKey:@"clip"];
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0644} ofItemAtPath:file error:nil];
    
    XCTAssertEqualObjects(videoData, meta);
}

#pragma mark - Order of disk writes

- (void)testSyncRemoveWinsOverAnEarlierWriteByPath {
    HJVideoCache *cache = [self cacheNamed:@"v"];
    NSString *source = [self pathNamed:@"source.mp4"];
    [[self dataOfLength:256 * 1024 seed:4] writeToFile:source atomically:YES];
    XCTestExpectation *written = [self expectationWithDescription:@"written"];
    
    [cache setVideoWithPath:source videoData:nil forKey:@"clip" withType:HJCachesTypeDisk withBlock:^{ [written fulfill]; }];
    [cache removeVideoForKey:@"clip"];
    [self waitForExpectations:@[written] timeout:kHJTestHangTimeout];
    
    XCTAssertFalse([cache containsVideoForKey:@"clip"], @"the removal came last");
}

/// Asks for two assets of one key, in order; their exports wait in `cache.exports`.
- (void)requestTwoAssetsIn:(HJDeferredVideoCache *)cache results:(NSMutableDictionary<NSNumber *, NSNumber *> *)results {
    for (NSUInteger i = 0; i < 2; i++) {
        [cache setVideo:(PHAsset *)[HJTestVideoAsset new] videoData:nil forKey:@"clip" withType:HJCachesTypeDisk completion:^(BOOL stored) {
            @synchronized (results) { results[@(i)] = @(stored); }
        }];
        XCTAssertTrue([self waitUntil:^BOOL{ @synchronized (cache) { return cache.exports.count == i + 1; } } timeout:kHJTestHangTimeout]);
    }
}

- (NSString *)exportedFileNamed:(NSString *)name data:(NSData *)data {
    NSString *path = [self pathNamed:name];
    XCTAssertTrue([data writeToFile:path atomically:YES]);
    return path;
}

/// An asset that cannot be fetched (e.g. in iCloud, offline) must not take an earlier export with it.
- (void)testAFailedAssetKeepsAnEarlierOneStillExporting {
    HJDeferredVideoCache *cache = [[HJDeferredVideoCache alloc] initWithPath:[self pathNamed:@"v"]];
    NSMutableDictionary *results = [NSMutableDictionary new];
    [self requestTwoAssetsIn:cache results:results];
    NSData *first = [self dataOfLength:64 * 1024 seed:1];
    NSString *file = [self exportedFileNamed:@"first.mp4" data:first];
    cache.exports[1](nil, NO);
    cache.exports[0](file, YES);
    XCTAssertTrue([self waitUntil:^BOOL{ @synchronized (results) { return results.count == 2; } } timeout:kHJTestHangTimeout]);
    XCTAssertEqualObjects(results, (@{@0: @YES, @1: @NO}));
    XCTAssertEqualObjects([cache getVideoForKey:@"clip"], first);
}

/// Nor the video stored before.
- (void)testAFailedAssetKeepsTheStoredVideo {
    HJDeferredVideoCache *cache = [[HJDeferredVideoCache alloc] initWithPath:[self pathNamed:@"v"]];
    NSMutableDictionary *results = [NSMutableDictionary new];
    [self requestTwoAssetsIn:cache results:results];
    NSData *first = [self dataOfLength:64 * 1024 seed:1];
    NSString *file = [self exportedFileNamed:@"first.mp4" data:first];
    cache.exports[0](file, YES);
    cache.exports[1](nil, NO);
    XCTAssertTrue([self waitUntil:^BOOL{ @synchronized (results) { return results.count == 2; } } timeout:kHJTestHangTimeout]);
    XCTAssertEqualObjects([cache getVideoForKey:@"clip"], first);
}

/// Exports that end in the other order: the asset asked for last stays, and the replaced file is deleted.
- (void)testAnEarlierExportEndingLastNeverLands {
    HJDeferredVideoCache *cache = [[HJDeferredVideoCache alloc] initWithPath:[self pathNamed:@"v"]];
    NSMutableDictionary *results = [NSMutableDictionary new];
    [self requestTwoAssetsIn:cache results:results];
    NSData *second = [self dataOfLength:64 * 1024 seed:2];
    NSString *firstFile = [self exportedFileNamed:@"first.mp4" data:[self dataOfLength:64 * 1024 seed:1]];
    NSString *secondFile = [self exportedFileNamed:@"second.mp4" data:second];
    cache.exports[1](secondFile, YES);
    cache.exports[0](firstFile, YES);
    XCTAssertTrue([self waitUntil:^BOOL{ @synchronized (results) { return results.count == 2; } } timeout:kHJTestHangTimeout]);
    XCTAssertEqualObjects(results, (@{@0: @YES, @1: @YES}));
    XCTAssertEqualObjects([cache getVideoForKey:@"clip"], second);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:firstFile]);
}

- (void)testRemoveAllWinsOverAnEarlierWriteByPath {
    HJVideoCache *cache = [self cacheNamed:@"v"];
    NSString *source = [self pathNamed:@"source.mp4"];
    [[self dataOfLength:256 * 1024 seed:5] writeToFile:source atomically:YES];
    XCTestExpectation *written = [self expectationWithDescription:@"written"];
    
    [cache setVideoWithPath:source videoData:nil forKey:@"clip" withType:HJCachesTypeDisk withBlock:^{ [written fulfill]; }];
    [cache removeAllVideos];
    [self waitForExpectations:@[written] timeout:kHJTestHangTimeout];
    
    XCTAssertFalse([cache containsVideoForKey:@"clip"]);
}

- (void)testLaterWriteByPathWins {
    HJVideoCache *cache = [self cacheNamed:@"v"];
    NSString *a = [self pathNamed:@"a.mp4"], *b = [self pathNamed:@"b.mp4"];
    NSData *contentA = [self dataOfLength:512 * 1024 seed:6], *contentB = [self dataOfLength:64 * 1024 seed:7];
    [contentA writeToFile:a atomically:YES];
    [contentB writeToFile:b atomically:YES];
    for (int round = 0; round < 20; round++) {
        XCTestExpectation *first = [self expectationWithDescription:@"a"];
        XCTestExpectation *second = [self expectationWithDescription:@"b"];
        [cache setVideoWithPath:a videoData:nil forKey:@"clip" withType:HJCachesTypeDisk withBlock:^{ [first fulfill]; }];
        [cache setVideoWithPath:b videoData:nil forKey:@"clip" withType:HJCachesTypeDisk withBlock:^{ [second fulfill]; }];
        [self waitForExpectations:@[first, second] timeout:kHJTestHangTimeout];
        XCTAssertEqualObjects([cache getVideoForKey:@"clip"], contentB, @"round %d", round);
    }
}

#pragma mark - Thumbnails of a maximum size

- (void)testThumbnailFitsTheMaximumSize {
    NSURL *video = [self makeVideoWithDuration:3 width:640 height:360];
    if (!video) XCTSkip(@"H.264 encoding is not available in this environment");
    
    UIImage *full = [HJVideoCache getImageForVideo:video];
    XCTAssertEqual(CGImageGetWidth(full.CGImage), (size_t)640, @"the old method keeps the full size");
    UIImage *small = [HJVideoCache getImageForVideo:video maximumSize:CGSizeMake(160, 160)];
    XCTAssertEqual(CGImageGetWidth(small.CGImage), (size_t)160);
    XCTAssertEqual(CGImageGetHeight(small.CGImage), (size_t)90, @"aspect ratio kept");
    UIImage *same = [HJVideoCache getImageForVideo:video maximumSize:CGSizeZero];
    XCTAssertEqual(CGImageGetWidth(same.CGImage), (size_t)640, @"CGSizeZero: full size");
}

- (void)testGeneratedThumbnailFitsTheMaximumSize {
    NSURL *video = [self makeVideoWithDuration:3 width:640 height:360];
    if (!video) XCTSkip(@"H.264 encoding is not available in this environment");
    [self imageFrom:^(void (^completed)(UIImage *, BOOL)) {
        [HJVideoCache generateImageFromVideo:video maximumSize:CGSizeMake(200, 200) completed:completed];
    } check:^(UIImage *image, BOOL isSucc) {
        XCTAssertTrue(isSucc);
        XCTAssertEqual(CGImageGetWidth(image.CGImage), (size_t)200);
        XCTAssertEqualWithAccuracy((double)CGImageGetHeight(image.CGImage), 112.5, 0.5);
    }];
}

- (void)testGeneratedThumbnailOfAMissingVideoReportsFailure {
    NSURL *missing = [NSURL fileURLWithPath:[self pathNamed:@"does-not-exist.mp4"]];
    [self imageFrom:^(void (^completed)(UIImage *, BOOL)) {
        [HJVideoCache generateImageFromVideo:missing maximumSize:CGSizeMake(200, 200) completed:completed];
    } check:^(UIImage *image, BOOL isSucc) {
        XCTAssertFalse(isSucc);
        XCTAssertNil(image);
    }];
}

#pragma mark - How assets are stored

- (void)testAssetStorageIsMediumQualityByDefault {
    XCTAssertEqual([self cacheNamed:@"v"].assetStorage, HJVideoAssetStorageMediumQuality);
    XCTAssertEqual([[HJResourceCache alloc] initWithPath:[self pathNamed:@"r"]].videoAssetStorage, HJVideoAssetStorageMediumQuality);
}

- (void)fileForAsset:(NSURL *)url storage:(HJVideoAssetStorage)storage
               check:(void (^)(NSString *path, NSString *ext, BOOL temporary))check {
    XCTestExpectation *done = [self expectationWithDescription:@"file"];
    _HJVideoFileForAsset([AVURLAsset URLAssetWithURL:url options:nil], storage, ^(NSString *path, NSString *ext, BOOL temporary) {
        check(path, ext, temporary);
        if (temporary) [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
        [done fulfill];
    });
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
}

- (void)testOriginalStorageGivesTheAssetsOwnFile {
    NSURL *mp4 = [self makeVideoWithDuration:2 width:160 height:90];
    NSURL *mov = [self makeVideoWithDuration:2 width:160 height:90 fileType:AVFileTypeQuickTimeMovie ext:@"MOV"];
    if (!mp4 || !mov) XCTSkip(@"H.264 encoding is not available in this environment");
    [self fileForAsset:mp4 storage:HJVideoAssetStorageOriginal check:^(NSString *path, NSString *ext, BOOL temporary) {
        XCTAssertEqualObjects(path, mp4.path);
        XCTAssertEqualObjects(ext, @"mp4");
        XCTAssertFalse(temporary, @"the asset's own file: never moved or deleted");
    }];
    [self fileForAsset:mov storage:HJVideoAssetStorageOriginal check:^(NSString *path, NSString *ext, BOOL temporary) {
        XCTAssertEqualObjects(path, mov.path);
        XCTAssertEqualObjects(ext, @"mov", @"the extension of the file, not mp4");
    }];
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:mp4.path]);
}

- (void)testPassthroughAndMediumQualityExportTemporaryFiles {
    NSURL *mp4 = [self makeVideoWithDuration:2 width:160 height:90];
    if (!mp4) XCTSkip(@"H.264 encoding is not available in this environment");
    for (NSNumber *storage in @[@(HJVideoAssetStoragePassthrough), @(HJVideoAssetStorageMediumQuality)]) {
        [self fileForAsset:mp4 storage:storage.integerValue check:^(NSString *path, NSString *ext, BOOL temporary) {
            XCTAssertNotNil(path, @"storage %@", storage);
            if (!path) return;
            XCTAssertTrue(temporary);
            XCTAssertEqualObjects(ext, @"mp4");
            XCTAssertNotEqualObjects(path, mp4.path);
            XCTAssertTrue([path hasPrefix:NSTemporaryDirectory()] || [path hasPrefix:[NSTemporaryDirectory() stringByResolvingSymlinksInPath]]);
            AVURLAsset *exported = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
            XCTAssertEqualWithAccuracy(CMTimeGetSeconds(exported.duration), 2, 0.2);
        }];
    }
}

- (void)testExportOfSomethingThatIsNotAVideoFails {
    NSString *path = [self pathNamed:@"garbage.mp4"];
    [[self dataOfLength:4096 seed:9] writeToFile:path atomically:YES];
    for (NSNumber *storage in @[@(HJVideoAssetStoragePassthrough), @(HJVideoAssetStorageMediumQuality)]) {
        [self fileForAsset:[NSURL fileURLWithPath:path] storage:storage.integerValue check:^(NSString *p, NSString *ext, BOOL temporary) {
            XCTAssertNil(p);
            XCTAssertFalse(temporary);
        }];
    }
}


#pragma mark - Write results

- (BOOL)storeResultOf:(void (^)(void (^completion)(BOOL stored)))write {
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    __block BOOL result = NO;
    __block int calls = 0;
    write(^(BOOL stored) { result = stored; calls++; [done fulfill]; });
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    XCTAssertEqual(calls, 1);
    return result;
}

- (void)testSetVideoReportsWhetherItWasStored {
    NSString *path = [self pathNamed:@"v"];
    HJVideoCache *cache = [self cacheNamed:@"v"];
    cache.diskCache.errorLogsEnabled = NO;
    NSData *content = [self dataOfLength:64 * 1024 seed:9];
    NSString *source = [self pathNamed:@"source.mp4"];
    [content writeToFile:source atomically:YES];
    XCTAssertTrue([self storeResultOf:^(void (^c)(BOOL)) {
        [cache setVideoWithPath:source videoData:nil forKey:@"clip" withType:HJCachesTypeDisk completion:c];
    }]);
    XCTAssertEqualObjects([cache getVideoForKey:@"clip"], content);

    XCTAssertFalse([self storeResultOf:^(void (^c)(BOOL)) {
        [cache setVideoWithPath:nil videoData:nil forKey:@"x" withType:HJCachesTypeDisk completion:c];
    }], @"no path");
    // (a path that is not a file is looked up as an assets-library URL: needs photo library access, not tested here)
    XCTAssertFalse([self storeResultOf:^(void (^c)(BOOL)) {
        [cache setVideo:nil videoData:nil forKey:@"x" withType:HJCachesTypeDisk completion:c];
    }], @"no asset");
    XCTestExpectation *legacy = [self expectationWithDescription:@"withBlock is called for a failure too"];
    [cache setVideoWithPath:nil videoData:nil forKey:@"x" withType:HJCachesTypeDisk withBlock:^{ [legacy fulfill]; }];
    [self waitForExpectations:@[legacy] timeout:kHJTestHangTimeout];

    [self setTempDirectoriesUnder:path writable:NO];
    NSString *other = [self pathNamed:@"other.mp4"];
    [[self dataOfLength:64 * 1024 seed:10] writeToFile:other atomically:YES];
    XCTAssertFalse([self storeResultOf:^(void (^c)(BOOL)) {
        [cache setVideoWithPath:other videoData:nil forKey:@"clip" withType:HJCachesTypeDisk completion:c];
    }], @"the file cannot be written");
    [self setTempDirectoriesUnder:path writable:YES];
    XCTAssertEqualObjects([cache getVideoForKey:@"clip"], content, @"the old video is kept");
}


- (void)testArgumentsAreTheOnesAtSubmission {
    HJDeferredVideoCache *cache = [[HJDeferredVideoCache alloc] initWithPath:[self pathNamed:@"c"]];
    NSString *first = [self pathNamed:@"a.mp4"], *second = [self pathNamed:@"b.mp4"];
    NSData *video = [self dataOfLength:4096 seed:1], *expected = [self dataOfLength:16 seed:2];
    [video writeToFile:first atomically:YES];
    [[self dataOfLength:4096 seed:3] writeToFile:second atomically:YES];
    for (int i = 0; i < 50; i++) { // the IO queue may win the race once, not each time
        NSString *key = [NSString stringWithFormat:@"k%d", i];
        NSMutableString *path = [first mutableCopy];
        NSMutableData *extra = [expected mutableCopy];
        XCTestExpectation *done = [self expectationWithDescription:key];
        [cache setVideoWithPath:path videoData:extra forKey:key withType:HJCachesTypeDisk completion:^(BOOL ok) { [done fulfill]; }];
        [path setString:second];
        [extra resetBytesInRange:NSMakeRange(0, extra.length)];
        [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
        XCTAssertEqualObjects([cache getVideoForKey:key], video);
        XCTAssertEqualObjects([cache getVideoDataForKey:key], expected);
    }
}

- (void)testAVideoIsStoredWhenTheCacheIsReleasedRightAfterTheCall {
    NSString *source = [self pathNamed:@"source.mp4"];
    XCTAssertTrue([[self dataOfLength:100 * 1024 seed:1] writeToFile:source atomically:YES]);
    for (int i = 0; i < 10; i++) {
        NSString *name = [NSString stringWithFormat:@"v%d", i];
        XCTestExpectation *stored = [self expectationWithDescription:name];
        @autoreleasepool {
            [[self cacheNamed:name] setVideoWithPath:source videoData:nil forKey:@"k" withType:HJCachesTypeDisk completion:^(BOOL ok) {
                XCTAssertTrue(ok);
                [stored fulfill];
            }];
        }
        [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
        XCTAssertTrue([[self cacheNamed:name] containsVideoForKey:@"k"]);
    }
}

- (void)testAVideoAssetIsStoredWhenTheCacheIsReleasedRightAfterTheCall {
    NSString *export = [self pathNamed:@"export.mp4"];
    XCTAssertTrue([[self dataOfLength:100 * 1024 seed:1] writeToFile:export atomically:YES]);
    NSMutableArray *requests = [NSMutableArray new];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    @autoreleasepool {
        HJReleasedVideoCache *cache = [[HJReleasedVideoCache alloc] initWithPath:[self pathNamed:@"v"]];
        cache.requests = requests;
        [cache setVideo:(PHAsset *)[HJTestVideoAsset new] videoData:nil forKey:@"k" withType:HJCachesTypeDisk completion:^(BOOL ok) {
            XCTAssertTrue(ok);
            [stored fulfill];
        }];
    }
    XCTAssertTrue([self waitUntil:^BOOL{ @synchronized (requests) { return requests.count == 1; } } timeout:kHJTestHangTimeout]);
    void (^deliver)(NSString *, BOOL) = requests.firstObject;
    deliver(export, YES);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertTrue([[self cacheNamed:@"v"] containsVideoForKey:@"k"]);
}

- (void)testVideoFileWithEmbeddedNULInKey {
    HJVideoCache *cache = [self cacheNamed:@"v"];
    NSString *source = [self pathNamed:@"source.mp4"];
    NSData *data = [self dataOfLength:64 * 1024 seed:6];
    XCTAssertTrue([data writeToFile:source atomically:YES]);
    XCTestExpectation *done = [self expectationWithDescription:@"stored"];
    [cache setVideoWithPath:source videoData:nil forKey:@"a\0b" withType:HJCachesTypeDisk completion:^(BOOL stored) {
        XCTAssertTrue(stored);
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:[cache getPathForKey:@"a\0b"]], data);
}

- (void)testVideosFollowTheOtherProcess {
    HJVideoCache *cache = [[HJVideoCache alloc] initWithPath:[self pathNamed:@"m"] multiProcess:YES];
    XCTAssertTrue(cache.diskCache.multiProcess);
    HJKVStorage *other = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"m"] type:HJKVStorageTypeMixed multiProcess:YES];
    NSData *data = [self dataOfLength:30000 seed:1];
    XCTAssertTrue([other saveItemWithKey:@"k" value:data filename:@"k.mp4" extendedData:nil]);
    XCTAssertTrue([cache containsVideoForKey:@"k"]);
    XCTAssertTrue([other removeAllItems]);
    XCTAssertFalse([cache containsVideoForKey:@"k"]);
}

- (void)testNoVideoIsNil {
    HJVideoCache *cache = [[HJVideoCache alloc] initWithPath:[self pathNamed:@"none"]];
    XCTAssertNil([cache getVideoForKey:@"clip"]);
    XCTAssertNil([HJVideoCache getImageForVideo:[NSURL fileURLWithPath:[self pathNamed:@"none.mp4"]]]);
}

- (void)testGetVideoDataForNilKeyInvokesCallbackOnMainQueue {
    HJVideoCache *cache = [self cacheNamed:@"nil_video_data"];
    XCTestExpectation *called = [self expectationWithDescription:@"callback called for nil key"];
    __block int calls = 0;
    __block NSData *received = [NSData dataWithBytes:"x" length:1];
    __block BOOL onMain = NO;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
    [cache getVideoDataForKey:nil withBlock:^(NSData *videoData) {
        calls++;
        received = videoData;
        onMain = [NSThread isMainThread];
        [called fulfill];
    }];
#pragma clang diagnostic pop
    [self waitForExpectations:@[called] timeout:kHJTestHangTimeout];
    XCTAssertEqual(calls, 1);
    XCTAssertNil(received);
    XCTAssertTrue(onMain);
}

- (void)testStoreAssetFallsBackToOriginalURLWithoutSecondPHImageManagerRequest {
    HJVideoCache *cache = [self cacheNamed:@"single_ph_req"];
    NSData *payload = [self dataOfLength:32 * 1024 seed:42];
    NSString *nonVideoPath = [self pathNamed:@"not-exportable.mp4"];
    XCTAssertTrue([payload writeToFile:nonVideoPath atomically:YES]);

    Method orig = class_getInstanceMethod([PHImageManager class], @selector(requestPlayerItemForVideo:options:resultHandler:));
    Method mock = class_getInstanceMethod([PHImageManager class], @selector(hj_testRequestPlayerItemForVideo:options:resultHandler:));
    XCTAssertTrue(orig != NULL && mock != NULL);

    method_exchangeImplementations(orig, mock);
    @try {
        // Case 1: export fails on non-video file, falls back to local AVURLAsset.URL from the same request.
        atomic_store(&gPHPlayerItemRequestCount, 0);
        gPHMockAssetURL = [NSURL fileURLWithPath:nonVideoPath];
        XCTAssertTrue([self storeResultOf:^(void (^c)(BOOL)) {
            [cache setVideo:(PHAsset *)[HJTestVideoAsset new] videoData:nil forKey:@"clip" withType:HJCachesTypeDisk completion:c];
        }]);
        XCTAssertEqual(atomic_load(&gPHPlayerItemRequestCount), 1, @"C-L6: must request PHImageManager only once");
        XCTAssertEqualObjects([cache getVideoForKey:@"clip"], payload);

        // Case 2: nil playerItem -> fails cleanly with only one PHImageManager request.
        atomic_store(&gPHPlayerItemRequestCount, 0);
        gPHMockAssetURL = nil;
        XCTAssertFalse([self storeResultOf:^(void (^c)(BOOL)) {
            [cache setVideo:(PHAsset *)[HJTestVideoAsset new] videoData:nil forKey:@"missing" withType:HJCachesTypeDisk completion:c];
        }]);
        XCTAssertEqual(atomic_load(&gPHPlayerItemRequestCount), 1, @"C-L6: failed asset must not retry PHImageManager");
    } @finally {
        gPHMockAssetURL = nil;
        method_exchangeImplementations(orig, mock);
    }
}

@end
