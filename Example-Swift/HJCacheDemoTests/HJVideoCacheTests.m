//
//  HJVideoCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <AVFoundation/AVFoundation.h>

@interface HJVideoCacheTests : HJCacheTestCase
@end

@implementation HJVideoCacheTests

#pragma mark - Helpers

- (HJVideoCache *)cacheNamed:(NSString *)name {
    HJVideoCache *cache = [[HJVideoCache alloc] initWithPath:[self pathNamed:name]];
    XCTAssertNotNil(cache);
    return cache;
}

/// Writes a small H.264 movie (64x64, 10 fps). Returns nil if the encoder is not available.
- (NSURL *)makeVideoWithDuration:(int)seconds {
    NSURL *url = [NSURL fileURLWithPath:[self pathNamed:@"sample.mp4"]];
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    
    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithURL:url fileType:AVFileTypeMPEG4 error:nil];
    if (!writer) return nil;
    NSDictionary *settings = @{AVVideoCodecKey: AVVideoCodecTypeH264, AVVideoWidthKey: @64, AVVideoHeightKey: @64};
    AVAssetWriterInput *input = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:settings];
    NSDictionary *attributes = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
                                 (id)kCVPixelBufferWidthKey: @64,
                                 (id)kCVPixelBufferHeightKey: @64};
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
    XCTAssertTrue([[cache getPathForKey:@"clip1"] hasSuffix:@"/data/clip1.mp4"]);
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

@end
