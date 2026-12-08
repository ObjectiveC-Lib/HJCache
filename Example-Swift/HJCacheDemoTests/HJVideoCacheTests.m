//
//  HJVideoCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <AVFoundation/AVFoundation.h>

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
    dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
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
    [self waitForExpectations:@[stored, storedSmall] timeout:5];
    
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
    [self waitForExpectations:@[stored] timeout:5];
    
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
    [self waitForExpectations:@[stored] timeout:5];
    
    XCTAssertEqualObjects([cache getVideoForKey:key], content);
}

- (void)testRemoveVideos {
    HJVideoCache *cache = [self cacheNamed:@"v"];
    NSString *source = [self pathNamed:@"source.mp4"];
    [[self dataOfLength:2048 seed:1] writeToFile:source atomically:YES];
    for (NSString *key in @[@"a", @"b"]) {
        XCTestExpectation *stored = [self expectationWithDescription:key];
        [cache setVideoWithPath:source videoData:nil forKey:key withType:HJCachesTypeDisk withBlock:^{ [stored fulfill]; }];
        [self waitForExpectations:@[stored] timeout:5];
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

- (void)testGenerateImageFromVideoReportsSuccess {
    NSURL *video = [self makeVideoWithDuration:3];
    if (!video) {
        XCTSkip(@"H.264 encoding is not available in this environment");
    }
    XCTestExpectation *finished = [self expectationWithDescription:@"generated"];
    
    [HJVideoCache generateImageFromVideo:video completed:^(UIImage *image, BOOL isSucc) {
        XCTAssertTrue(isSucc);
        XCTAssertNotNil(image);
        [finished fulfill];
    }];
    
    [self waitForExpectations:@[finished] timeout:15];
}

- (void)testGenerateImageFromMissingVideoReportsFailure {
    NSURL *missing = [NSURL fileURLWithPath:[self pathNamed:@"does-not-exist.mp4"]];
    XCTestExpectation *finished = [self expectationWithDescription:@"completed"];
    
    [HJVideoCache generateImageFromVideo:missing completed:^(UIImage *image, BOOL isSucc) {
        XCTAssertFalse(isSucc);
        XCTAssertNil(image);
        [finished fulfill];
    }];
    
    [self waitForExpectations:@[finished] timeout:15];
}

#pragma mark - Files are registered, not rewritten

- (void)testCachingAFileByPathClonesItIntoTheDataDirectory {
    HJVideoCache *cache = [self cacheNamed:@"v"];
    NSData *content = [self dataOfLength:256 * 1024 seed:4];
    NSString *source = [self pathNamed:@"source.mp4"];
    [content writeToFile:source atomically:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    
    [cache setVideoWithPath:source videoData:nil forKey:@"clip" withType:HJCachesTypeDisk withBlock:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:5];
    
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
    [self waitForExpectations:@[again] timeout:5];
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
    [self waitForExpectations:@[stored] timeout:5];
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
    [self waitForExpectations:@[written] timeout:5];
    
    XCTAssertFalse([cache containsVideoForKey:@"clip"], @"the removal came last");
}

- (void)testRemoveAllWinsOverAnEarlierWriteByPath {
    HJVideoCache *cache = [self cacheNamed:@"v"];
    NSString *source = [self pathNamed:@"source.mp4"];
    [[self dataOfLength:256 * 1024 seed:5] writeToFile:source atomically:YES];
    XCTestExpectation *written = [self expectationWithDescription:@"written"];
    
    [cache setVideoWithPath:source videoData:nil forKey:@"clip" withType:HJCachesTypeDisk withBlock:^{ [written fulfill]; }];
    [cache removeAllVideos];
    [self waitForExpectations:@[written] timeout:5];
    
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
        [self waitForExpectations:@[first, second] timeout:5];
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
    XCTestExpectation *finished = [self expectationWithDescription:@"generated"];
    [HJVideoCache generateImageFromVideo:video maximumSize:CGSizeMake(200, 200) completed:^(UIImage *image, BOOL isSucc) {
        XCTAssertTrue([NSThread isMainThread]);
        XCTAssertTrue(isSucc);
        XCTAssertEqual(CGImageGetWidth(image.CGImage), (size_t)200);
        XCTAssertEqualWithAccuracy((double)CGImageGetHeight(image.CGImage), 112.5, 0.5);
        [finished fulfill];
    }];
    [self waitForExpectations:@[finished] timeout:15];
}

- (void)testGeneratedThumbnailOfAMissingVideoReportsFailure {
    NSURL *missing = [NSURL fileURLWithPath:[self pathNamed:@"does-not-exist.mp4"]];
    XCTestExpectation *finished = [self expectationWithDescription:@"completed"];
    [HJVideoCache generateImageFromVideo:missing maximumSize:CGSizeMake(200, 200) completed:^(UIImage *image, BOOL isSucc) {
        XCTAssertTrue([NSThread isMainThread]);
        XCTAssertFalse(isSucc);
        XCTAssertNil(image);
        [finished fulfill];
    }];
    [self waitForExpectations:@[finished] timeout:15];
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
    [self waitForExpectations:@[done] timeout:60];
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
    [self waitForExpectations:@[done] timeout:5];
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
    [self waitForExpectations:@[legacy] timeout:5];

    [self setTempDirectoriesUnder:path writable:NO];
    NSString *other = [self pathNamed:@"other.mp4"];
    [[self dataOfLength:64 * 1024 seed:10] writeToFile:other atomically:YES];
    XCTAssertFalse([self storeResultOf:^(void (^c)(BOOL)) {
        [cache setVideoWithPath:other videoData:nil forKey:@"clip" withType:HJCachesTypeDisk completion:c];
    }], @"the file cannot be written");
    [self setTempDirectoriesUnder:path writable:YES];
    XCTAssertEqualObjects([cache getVideoForKey:@"clip"], content, @"the old video is kept");
}

@end
