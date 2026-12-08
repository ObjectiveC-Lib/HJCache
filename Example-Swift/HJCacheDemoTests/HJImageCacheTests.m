//
//  HJImageCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <ImageIO/ImageIO.h>
#import <stdatomic.h>

/// Reading `maxPixelSize` is the step between the disk read and the decode: the first read after `arm` signals
/// `reading` and waits for `go`, so a get of the disk can be held there while the test writes.
@interface HJGatedImageCache : HJImageCache
@property (nonatomic, strong) dispatch_semaphore_t reading;
@property (nonatomic, strong) dispatch_semaphore_t go;
- (void)arm;
/// Each decode then takes this long (spent in the decode step); `decodes` and `maxConcurrentDecodes` count them.
@property (nonatomic) useconds_t decodeDelay;
@property (readonly) NSInteger decodes;
@property (readonly) NSInteger maxConcurrentDecodes;
@end

@implementation HJGatedImageCache {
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

@interface HJDiskCache ()
- (BOOL)_setValue:(NSData *)value filename:(nullable NSString *)filename extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
- (nullable NSData *)_extendedDataForKey:(NSString *)key;
- (nullable HJKVStorageItem *)_itemForKey:(NSString *)key;
@end

@interface HJImageCacheTests : HJCacheTestCase
@end

/// The scale of the app's screen, read from its window scene ([UIScreen mainScreen] is deprecated).
static CGFloat HJTestScreenScale(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) return ((UIWindowScene *)scene).screen.scale;
    }
    return UITraitCollection.currentTraitCollection.displayScale;
}

@implementation HJImageCacheTests

#pragma mark - Helpers

- (HJImageCache *)cacheNamed:(NSString *)name {
    HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:name]];
    XCTAssertNotNil(cache);
    return cache;
}

/// Stores an image on disk and waits until it is written.
- (void)storeImage:(UIImage *)image imageData:(NSData *)imageData key:(NSString *)key type:(HJCachesType)type in:(HJImageCache *)cache {
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache setImage:image imageData:imageData forKey:key withType:type withBlock:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:5];
}

/// Encodes an image through ImageIO. `exifOrientation` 0 means "do not write the tag".
- (NSData *)dataOfType:(NSString *)uti image:(UIImage *)image exifOrientation:(int)exifOrientation {
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)uti, 1, NULL);
    NSDictionary *properties = exifOrientation ? @{(__bridge NSString *)kCGImagePropertyOrientation: @(exifOrientation)} : nil;
    CGImageDestinationAddImage(destination, image.CGImage, (__bridge CFDictionaryRef)properties);
    BOOL ok = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    return ok ? data : nil;
}

- (NSData *)animatedGIFWithFrames:(int)frames size:(CGSize)size {
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("com.compuserve.gif"), frames, NULL);
    for (int i = 0; i < frames; i++) {
        UIImage *frame = [self imageWithSize:size opaque:YES];
        CGImageDestinationAddImage(destination, frame.CGImage, NULL);
    }
    BOOL ok = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    return ok ? data : nil;
}

- (BOOL)data:(NSData *)data startsWith:(const uint8_t *)prefix length:(NSUInteger)length {
    if (data.length < length) return NO;
    return memcmp(data.bytes, prefix, length) == 0;
}

#pragma mark - Store and load

- (void)testImageIsAvailableFromMemoryRightAfterSetting {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *image = [self imageWithSize:CGSizeMake(40, 30) opaque:YES];
    
    [cache setImage:image forKey:@"k"];
    
    XCTAssertNotNil([cache getImageForKey:@"k" withType:HJCachesTypeMemory], @"the memory write must be synchronous");
    XCTAssertTrue([cache containsImageForKey:@"k" withType:HJCachesTypeMemory]);
}

- (void)testDiskRoundTripKeepsPixelSize {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *image = [self imageWithSize:CGSizeMake(40, 30) opaque:YES];
    [self storeImage:image imageData:nil key:@"k" type:HJCachesTypeDisk in:cache];
    
    UIImage *loaded = [cache getImageForKey:@"k" withType:HJCachesTypeDisk];
    
    XCTAssertNotNil(loaded);
    XCTAssertEqual(CGImageGetWidth(loaded.CGImage), (size_t)40);
    XCTAssertEqual(CGImageGetHeight(loaded.CGImage), (size_t)30);
    XCTAssertEqualWithAccuracy(loaded.scale, HJTestScreenScale(), 0.001);
}

- (void)testMemoryOnlyAndDiskOnlyWrites {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *image = [self imageWithSize:CGSizeMake(8, 8) opaque:YES];
    
    [cache setImage:image imageData:nil forKey:@"mem" withType:HJCachesTypeMemory withBlock:nil];
    XCTAssertTrue([cache containsImageForKey:@"mem" withType:HJCachesTypeMemory]);
    XCTAssertFalse([cache containsImageForKey:@"mem" withType:HJCachesTypeDisk]);
    
    [self storeImage:image imageData:nil key:@"disk" type:HJCachesTypeDisk in:cache];
    XCTAssertTrue([cache containsImageForKey:@"disk" withType:HJCachesTypeDisk]);
    XCTAssertFalse([cache containsImageForKey:@"disk" withType:HJCachesTypeMemory]);
}

- (void)testDiskHitFillsTheMemoryCache {
    HJImageCache *cache = [self cacheNamed:@"i"];
    [self storeImage:[self imageWithSize:CGSizeMake(8, 8) opaque:YES] imageData:nil key:@"k" type:HJCachesTypeDisk in:cache];
    XCTAssertFalse([cache containsImageForKey:@"k" withType:HJCachesTypeMemory]);
    
    XCTAssertNotNil([cache getImageForKey:@"k"]);
    
    XCTAssertTrue([cache containsImageForKey:@"k" withType:HJCachesTypeMemory]);
}

- (void)testRemoveImages {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *image = [self imageWithSize:CGSizeMake(8, 8) opaque:YES];
    [self storeImage:image imageData:nil key:@"a" type:HJCachesTypeAll in:cache];
    [self storeImage:image imageData:nil key:@"b" type:HJCachesTypeAll in:cache];
    
    [cache removeImageForKey:@"a"];
    XCTAssertFalse([cache containsImageForKey:@"a"]);
    XCTAssertTrue([cache containsImageForKey:@"b"]);
    
    [cache removeAllImages];
    XCTAssertFalse([cache containsImageForKey:@"b"]);
}

- (void)testAsyncGet {
    HJImageCache *cache = [self cacheNamed:@"i"];
    [self storeImage:[self imageWithSize:CGSizeMake(8, 8) opaque:YES] imageData:nil key:@"k" type:HJCachesTypeDisk in:cache];
    XCTestExpectation *loaded = [self expectationWithDescription:@"loaded"];
    
    [cache getImageForKey:@"k" withType:HJCachesTypeAll withBlock:^(UIImage *image, HJCachesType type) {
        XCTAssertNotNil(image);
        [loaded fulfill];
    }];
    
    [self waitForExpectations:@[loaded] timeout:5];
}

#pragma mark - Encoding

- (void)testOpaqueImagesAreStoredAsJPEGAndTransparentOnesAsPNG {
    HJImageCache *cache = [self cacheNamed:@"i"];
    [self storeImage:[self imageWithSize:CGSizeMake(16, 16) opaque:YES] imageData:nil key:@"opaque" type:HJCachesTypeDisk in:cache];
    [self storeImage:[self imageWithSize:CGSizeMake(16, 16) opaque:NO] imageData:nil key:@"alpha" type:HJCachesTypeDisk in:cache];
    
    NSData *opaque = (NSData *)[cache.diskCache objectForKey:@"opaque"];
    NSData *alpha = (NSData *)[cache.diskCache objectForKey:@"alpha"];
    
    const uint8_t jpeg[] = {0xFF, 0xD8, 0xFF};
    const uint8_t png[] = {0x89, 0x50, 0x4E, 0x47};
    XCTAssertTrue([self data:opaque startsWith:jpeg length:sizeof(jpeg)], @"opaque image should be JPEG");
    XCTAssertTrue([self data:alpha startsWith:png length:sizeof(png)], @"image with alpha should be PNG");
}

- (void)testImageDataIsKeptAsExtendedData {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *image = [self imageWithSize:CGSizeMake(16, 16) opaque:YES];
    NSData *original = [self dataOfType:@"public.jpeg" image:image exifOrientation:0];
    XCTAssertNotNil(original);
    
    [self storeImage:image imageData:original key:@"k" type:HJCachesTypeAll in:cache];
    
    XCTAssertEqualObjects([cache getImageDataForKey:@"k"], original);
}

- (void)testImageDataIsNilWhenNothingWasProvided {
    HJImageCache *cache = [self cacheNamed:@"i"];
    [self storeImage:[self imageWithSize:CGSizeMake(8, 8) opaque:YES] imageData:nil key:@"k" type:HJCachesTypeAll in:cache];
    
    XCTAssertNil([cache getImageDataForKey:@"k"]);
    XCTAssertNil([cache getImageDataForKey:@"missing"]);
}

#pragma mark - Decoding (ImageIO)

- (void)testExifOrientationIsApplied {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *source = [self imageWithSize:CGSizeMake(40, 20) opaque:YES];
    NSData *rotated = [self dataOfType:@"public.jpeg" image:source exifOrientation:6]; // 6 == rotate 90 CW
    XCTAssertNotNil(rotated);
    [cache.diskCache setObject:rotated forKey:@"rotated"];
    
    UIImage *loaded = [cache getImageForKey:@"rotated" withType:HJCachesTypeDisk];
    
    XCTAssertNotNil(loaded);
    XCTAssertEqual(loaded.imageOrientation, UIImageOrientationRight);
    XCTAssertEqual(CGImageGetWidth(loaded.CGImage), (size_t)40);
    XCTAssertEqualWithAccuracy(loaded.size.width * loaded.scale, 20, 1, @"UIImage.size must reflect the rotation");
}

- (void)testPNGWithAlphaDecodes {
    HJImageCache *cache = [self cacheNamed:@"i"];
    NSData *png = [self dataOfType:@"public.png" image:[self imageWithSize:CGSizeMake(24, 24) opaque:NO] exifOrientation:0];
    [cache.diskCache setObject:png forKey:@"png"];
    
    UIImage *loaded = [cache getImageForKey:@"png" withType:HJCachesTypeDisk];
    
    XCTAssertNotNil(loaded);
    XCTAssertEqual(CGImageGetWidth(loaded.CGImage), (size_t)24);
}

- (void)testAnimatedGIFDecodesToItsFirstFrame {
    HJImageCache *cache = [self cacheNamed:@"i"];
    NSData *gif = [self animatedGIFWithFrames:3 size:CGSizeMake(20, 10)];
    XCTAssertNotNil(gif);
    [cache.diskCache setObject:gif forKey:@"gif"];
    
    UIImage *loaded = [cache getImageForKey:@"gif" withType:HJCachesTypeDisk];
    
    XCTAssertNotNil(loaded);
    XCTAssertNil(loaded.images);
    XCTAssertEqual(CGImageGetWidth(loaded.CGImage), (size_t)20);
}

- (void)testGarbageDataDoesNotDecode {
    HJImageCache *cache = [self cacheNamed:@"i"];
    [cache.diskCache setObject:[self dataOfLength:200 seed:5] forKey:@"junk"];
    
    XCTAssertNil([cache getImageForKey:@"junk" withType:HJCachesTypeDisk]);
}

#pragma mark - File names

- (void)testSafeKeysKeepTheirNames {
    HJImageCache *cache = [self cacheNamed:@"i"];
    XCTAssertEqualObjects([cache getFileNameForKey:@"abc123"], @"abc123.jpg");
    XCTAssertNil([cache getPathForKey:@"abc123"], @"nothing cached: no file");
    
    [self storeImage:[self noiseImageWithSize:CGSizeMake(200, 200)] imageData:nil key:@"abc123" type:HJCachesTypeDisk in:cache];
    XCTAssertTrue([[cache getPathForKey:@"abc123"] hasSuffix:@"/data/abc123.jpg"]);
}

- (void)testPathIsOnlyReturnedForAFileThatExists {
    HJImageCache *cache = [self cacheNamed:@"i"];
    
    // above the inline threshold (20KB): a file named after the key
    [self storeImage:[self noiseImageWithSize:CGSizeMake(200, 200)] imageData:nil key:@"big" type:HJCachesTypeDisk in:cache];
    NSString *big = [cache getPathForKey:@"big"];
    XCTAssertNotNil(big);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:big]);
    XCTAssertEqualObjects(big.lastPathComponent, @"big.jpg");
    
    // up to the inline threshold: stored in the database, there is no file to point to
    [self storeImage:[self noiseImageWithSize:CGSizeMake(8, 8)] imageData:nil key:@"small" type:HJCachesTypeDisk in:cache];
    XCTAssertTrue([cache containsImageForKey:@"small" withType:HJCachesTypeDisk]);
    XCTAssertNil([cache getPathForKey:@"small"]);
    XCTAssertGreaterThan([cache getFileSizeForKey:@"small"], 0ULL, @"inline values have a size too");
    XCTAssertEqual([cache getFileSizeForKey:@"big"], [[[NSFileManager defaultManager] attributesOfItemAtPath:big error:nil] fileSize]);
    XCTAssertEqual([cache getFileSizeForKey:@"missing"], 0ULL);
    XCTAssertFalse([[NSFileManager defaultManager] fileExistsAtPath:[[cache.diskCache.path stringByAppendingPathComponent:@"data"] stringByAppendingPathComponent:@"small.jpg"]]);
    
    // hashed names: the path is the stored file
    NSString *url = @"https://example.com/a/b.jpg?x=1";
    [self storeImage:[self noiseImageWithSize:CGSizeMake(200, 200)] imageData:nil key:url type:HJCachesTypeDisk in:cache];
    NSString *hashed = [cache getPathForKey:url];
    XCTAssertEqualObjects(hashed.lastPathComponent, [cache getFileNameForKey:url]);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:hashed]);
    
    // removed: no path any more
    [cache removeImageForKey:@"big"];
    XCTAssertNil([cache getPathForKey:@"big"]);
}

- (void)testUnsafeKeysAreHashed {
    HJImageCache *cache = [self cacheNamed:@"i"];
    NSString *url = @"https://example.com/a/b.jpg?x=1";
    NSString *longKey = [@"" stringByPaddingToLength:400 withString:@"k" startingAtIndex:0];
    NSPredicate *hashed = [NSPredicate predicateWithFormat:@"SELF MATCHES %@", @"^[0-9a-f]{64}\\.jpg$"];
    
    XCTAssertTrue([hashed evaluateWithObject:[cache getFileNameForKey:url]]);
    XCTAssertTrue([hashed evaluateWithObject:[cache getFileNameForKey:longKey]]);
    XCTAssertTrue([hashed evaluateWithObject:[cache getFileNameForKey:@".hidden"]]);
}

- (void)testImagesWithURLAndVeryLongKeysReachTheDisk {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *image = [self noiseImageWithSize:CGSizeMake(160, 160)]; // JPEG well above the 20KB inline threshold, so it gets its own file
    NSString *url = @"https://example.com/a/b.jpg?x=1";
    NSString *longKey = [@"" stringByPaddingToLength:400 withString:@"k" startingAtIndex:0];
    
    [self storeImage:image imageData:nil key:url type:HJCachesTypeDisk in:cache];
    [self storeImage:image imageData:nil key:longKey type:HJCachesTypeDisk in:cache];
    
    XCTAssertNotNil([cache getImageForKey:url withType:HJCachesTypeDisk]);
    XCTAssertNotNil([cache getImageForKey:longKey withType:HJCachesTypeDisk]);
    NSArray *files = [self filesAtPath:[[self pathNamed:@"i"] stringByAppendingPathComponent:@"data"]];
    XCTAssertTrue([files containsObject:[cache getFileNameForKey:url]], @"expected %@ in %@", [cache getFileNameForKey:url], files);
}

#pragma mark - Downsampling (maxPixelSize)

- (void)testMaxPixelSizeIsOffByDefault {
    HJImageCache *cache = [self cacheNamed:@"i"];
    XCTAssertEqual(cache.maxPixelSize, 0);
    NSData *jpeg = [self dataOfType:@"public.jpeg" image:[self imageWithSize:CGSizeMake(400, 200) opaque:YES] exifOrientation:0];
    [cache.diskCache setObject:jpeg forKey:@"k"];
    
    UIImage *loaded = [cache getImageForKey:@"k" withType:HJCachesTypeDisk];
    XCTAssertEqual(CGImageGetWidth(loaded.CGImage), (size_t)400);
}

- (void)testMaxPixelSizeDownsamplesWhileDecoding {
    HJImageCache *cache = [self cacheNamed:@"i"];
    cache.maxPixelSize = 100;
    NSData *jpeg = [self dataOfType:@"public.jpeg" image:[self imageWithSize:CGSizeMake(400, 200) opaque:YES] exifOrientation:0];
    [cache.diskCache setObject:jpeg forKey:@"k"];
    
    UIImage *loaded = [cache getImageForKey:@"k" withType:HJCachesTypeDisk];
    
    XCTAssertNotNil(loaded);
    XCTAssertEqual(CGImageGetWidth(loaded.CGImage), (size_t)100);
    XCTAssertEqual(CGImageGetHeight(loaded.CGImage), (size_t)50);
    XCTAssertEqualWithAccuracy(loaded.scale, HJTestScreenScale(), 0.001);
}

- (void)testMaxPixelSizeDoesNotUpscale {
    HJImageCache *cache = [self cacheNamed:@"i"];
    cache.maxPixelSize = 1000;
    NSData *png = [self dataOfType:@"public.png" image:[self imageWithSize:CGSizeMake(24, 12) opaque:NO] exifOrientation:0];
    [cache.diskCache setObject:png forKey:@"k"];
    
    UIImage *loaded = [cache getImageForKey:@"k" withType:HJCachesTypeDisk];
    XCTAssertEqual(CGImageGetWidth(loaded.CGImage), (size_t)24);
    XCTAssertEqual(CGImageGetHeight(loaded.CGImage), (size_t)12);
}

- (void)testMaxPixelSizeAppliesTheExifOrientationToThePixels {
    HJImageCache *cache = [self cacheNamed:@"i"];
    cache.maxPixelSize = 20;
    NSData *rotated = [self dataOfType:@"public.jpeg" image:[self imageWithSize:CGSizeMake(40, 20) opaque:YES] exifOrientation:6];
    [cache.diskCache setObject:rotated forKey:@"rotated"];
    
    UIImage *loaded = [cache getImageForKey:@"rotated" withType:HJCachesTypeDisk];
    
    XCTAssertEqual(loaded.imageOrientation, UIImageOrientationUp);
    XCTAssertEqual(CGImageGetWidth(loaded.CGImage), (size_t)10);
    XCTAssertEqual(CGImageGetHeight(loaded.CGImage), (size_t)20);
    XCTAssertEqualWithAccuracy(loaded.size.width * loaded.scale, 10, 1, @"same displayed shape as without downsampling");
}

- (void)testWideColorImagesKeepTheirColorSpace {
    HJImageCache *cache = [self cacheNamed:@"i"];
    CGColorSpaceRef p3 = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
    CGContextRef context = CGBitmapContextCreate(NULL, 16, 16, 8, 0, p3, kCGBitmapByteOrder32Little | (CGBitmapInfo)kCGImageAlphaNoneSkipFirst);
    CGContextSetRGBFillColor(context, 1, 0, 0, 1);
    CGContextFillRect(context, CGRectMake(0, 0, 16, 16));
    CGImageRef cgImage = CGBitmapContextCreateImage(context);
    UIImage *source = [UIImage imageWithCGImage:cgImage];
    CGImageRelease(cgImage);
    CGContextRelease(context);
    NSData *png = [self dataOfType:@"public.png" image:source exifOrientation:0];
    [cache.diskCache setObject:png forKey:@"p3"];
    
    UIImage *loaded = [cache getImageForKey:@"p3" withType:HJCachesTypeDisk];
    
    XCTAssertNotNil(loaded);
    CGColorSpaceRef space = CGImageGetColorSpace(loaded.CGImage);
    XCTAssertTrue(CGColorSpaceIsWideGamutRGB(space), @"a Display P3 image must not be squeezed into sRGB");
    CGColorSpaceRelease(p3);
}

- (void)testImageDataOfAnEntryOfAnEarlierVersionIsReadWithoutReadingTheImageFile {
    // earlier versions: the encoded image as the value, the data archived as extended data
    HJImageCache *cache = [self cacheNamed:@"i"];
    NSData *original = [self dataOfType:@"public.jpeg" image:[self noiseImageWithSize:CGSizeMake(20, 20)] exifOrientation:0];
    NSData *encoded = [self dataOfType:@"public.jpeg" image:[self noiseImageWithSize:CGSizeMake(200, 200)] exifOrientation:0];
    NSData *archived = [NSKeyedArchiver archivedDataWithRootObject:original requiringSecureCoding:NO error:nil];
    XCTAssertTrue([cache.diskCache _setValue:encoded filename:[cache getFileNameForKey:@"k"] extendedData:archived forKey:@"k"]);
    NSString *file = [cache getPathForKey:@"k"];
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:file]);
    
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0} ofItemAtPath:file error:nil];
    NSData *imageData = [cache getImageDataForKey:@"k"];
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0644} ofItemAtPath:file error:nil];
    
    XCTAssertEqualObjects(imageData, original, @"only the extended data file may be read");
    XCTAssertEqual(CGImageGetWidth([cache getImageForKey:@"k" withType:HJCachesTypeDisk].CGImage), (size_t)200);
}

- (void)testImageDataIsStoredOnceAsTheValue {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *image = [self noiseImageWithSize:CGSizeMake(200, 100)];
    NSData *original = [self dataOfType:@"public.png" image:image exifOrientation:0];
    [self storeImage:image imageData:original key:@"k" type:HJCachesTypeDisk in:cache];
    
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:[cache getPathForKey:@"k"]], original, @"the data as is, not encoded again");
    XCTAssertEqual([cache getFileSizeForKey:@"k"], (unsigned long long)original.length);
    XCTAssertLessThan([cache.diskCache _extendedDataForKey:@"k"].length, (NSUInteger)64, @"no second copy");
    XCTAssertEqualObjects([cache getImageDataForKey:@"k"], original);
    XCTAssertEqual(CGImageGetWidth([cache getImageForKey:@"k" withType:HJCachesTypeDisk].CGImage), (size_t)200);
}

- (void)testAnimatedImageDataIsKeptAsIs {
    HJImageCache *cache = [self cacheNamed:@"i"];
    NSMutableData *gif = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)gif, CFSTR("com.compuserve.gif"), 2, NULL);
    CGImageDestinationAddImage(destination, [self imageWithSize:CGSizeMake(10, 10) opaque:YES].CGImage, NULL);
    CGImageDestinationAddImage(destination, [self imageWithSize:CGSizeMake(10, 10) opaque:NO].CGImage, NULL);
    XCTAssertTrue(CGImageDestinationFinalize(destination));
    CFRelease(destination);
    [self storeImage:[self imageWithSize:CGSizeMake(10, 10) opaque:YES] imageData:gif key:@"k" type:HJCachesTypeDisk in:cache];
    
    NSData *read = [cache getImageDataForKey:@"k"];
    XCTAssertEqualObjects(read, gif);
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)read, NULL);
    XCTAssertEqual(CGImageSourceGetCount(source), (size_t)2, @"both frames are kept");
    CFRelease(source);
}

- (void)testDataThatIsNotAnImageIsKeptAsExtendedData {
    HJImageCache *cache = [self cacheNamed:@"i"];
    NSData *notAnImage = [@"metadata, not pixels" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *truncated = [[self dataOfType:@"public.jpeg" image:[self noiseImageWithSize:CGSizeMake(100, 100)] exifOrientation:0] subdataWithRange:NSMakeRange(0, 200)];
    [self storeImage:[self imageWithSize:CGSizeMake(12, 12) opaque:YES] imageData:notAnImage key:@"a" type:HJCachesTypeDisk in:cache];
    [self storeImage:[self imageWithSize:CGSizeMake(12, 12) opaque:YES] imageData:truncated key:@"b" type:HJCachesTypeDisk in:cache];
    
    XCTAssertEqualObjects([cache getImageDataForKey:@"a"], notAnImage);
    XCTAssertEqualObjects([cache getImageDataForKey:@"b"], truncated);
    XCTAssertEqual(CGImageGetWidth([cache getImageForKey:@"a" withType:HJCachesTypeDisk].CGImage), (size_t)12, @"the image, encoded");
    XCTAssertEqual(CGImageGetWidth([cache getImageForKey:@"b" withType:HJCachesTypeDisk].CGImage), (size_t)12);
}

- (void)testAWriteWithoutImageDataReplacesTheOriginal {
    HJImageCache *cache = [self cacheNamed:@"i"];
    NSData *original = [self dataOfType:@"public.png" image:[self noiseImageWithSize:CGSizeMake(30, 30)] exifOrientation:0];
    [self storeImage:[self noiseImageWithSize:CGSizeMake(30, 30)] imageData:original key:@"k" type:HJCachesTypeDisk in:cache];
    [self storeImage:[self imageWithSize:CGSizeMake(8, 8) opaque:YES] imageData:nil key:@"k" type:HJCachesTypeDisk in:cache];
    XCTAssertNil([cache getImageDataForKey:@"k"]);
    XCTAssertEqual(CGImageGetWidth([cache getImageForKey:@"k" withType:HJCachesTypeDisk].CGImage), (size_t)8);
}

#pragma mark - Order of disk writes

/// The first write encodes a large noise image (slow), the second a tiny one: the disk must end with the second.
- (void)testLaterDiskWriteOfAKeyWinsOverAnEarlierOneStillEncoding {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *slow = [self noiseImageWithSize:CGSizeMake(2000, 2000)];
    UIImage *fast = [self imageWithSize:CGSizeMake(7, 5) opaque:YES];
    XCTestExpectation *first = [self expectationWithDescription:@"first"];
    XCTestExpectation *second = [self expectationWithDescription:@"second"];
    
    [cache setImage:slow imageData:nil forKey:@"k" withType:HJCachesTypeDisk withBlock:^{ [first fulfill]; }];
    [cache setImage:fast imageData:nil forKey:@"k" withType:HJCachesTypeDisk withBlock:^{ [second fulfill]; }];
    [self waitForExpectations:@[first, second] timeout:20];
    
    UIImage *stored = [cache getImageForKey:@"k" withType:HJCachesTypeDisk];
    XCTAssertEqual(CGImageGetWidth(stored.CGImage), (size_t)7, @"the write asked for last must win");
}

- (void)testSyncRemoveWinsOverAnEarlierWriteStillEncoding {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *slow = [self noiseImageWithSize:CGSizeMake(2000, 2000)];
    XCTestExpectation *written = [self expectationWithDescription:@"written"];
    
    [cache setImage:slow imageData:nil forKey:@"k" withType:HJCachesTypeAll withBlock:^{ [written fulfill]; }];
    [cache removeImageForKey:@"k"];
    [self waitForExpectations:@[written] timeout:20];
    
    XCTAssertFalse([cache containsImageForKey:@"k" withType:HJCachesTypeDisk], @"the removal came last");
    XCTAssertFalse([cache containsImageForKey:@"k"]);
}

- (void)testRemoveAllWinsOverAnEarlierWriteStillEncoding {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *slow = [self noiseImageWithSize:CGSizeMake(2000, 2000)];
    XCTestExpectation *written = [self expectationWithDescription:@"written"];
    
    [cache setImage:slow imageData:nil forKey:@"k" withType:HJCachesTypeDisk withBlock:^{ [written fulfill]; }];
    [cache removeAllImages];
    [self waitForExpectations:@[written] timeout:20];
    
    XCTAssertFalse([cache containsImageForKey:@"k" withType:HJCachesTypeDisk]);
}

- (void)testWriteAfterARemovalIsKept {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *image = [self imageWithSize:CGSizeMake(9, 9) opaque:YES];
    [cache removeImageForKey:@"k"];
    [cache removeAllImages];
    [self storeImage:image imageData:nil key:@"k" type:HJCachesTypeDisk in:cache];
    XCTAssertTrue([cache containsImageForKey:@"k" withType:HJCachesTypeDisk]);
}

- (void)testConcurrentWritesAndRemovesOfOneKeyEndWithTheLastOne {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *small = [self imageWithSize:CGSizeMake(4, 4) opaque:YES];
    dispatch_group_t group = dispatch_group_create();
    for (int round = 0; round < 50; round++) {
        dispatch_group_enter(group);
        [cache setImage:small imageData:nil forKey:@"k" withType:HJCachesTypeDisk withBlock:^{ dispatch_group_leave(group); }];
        if (round % 3 == 0) [cache removeImageForKey:@"k" withType:HJCachesTypeDisk];
    }
    dispatch_group_enter(group);
    [cache setImage:small imageData:nil forKey:@"k" withType:HJCachesTypeDisk withBlock:^{ dispatch_group_leave(group); }];
    [cache removeImageForKey:@"k" withType:HJCachesTypeDisk];
    XCTAssertEqual(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC)), 0L);
    XCTAssertFalse([cache containsImageForKey:@"k" withType:HJCachesTypeDisk]);
}

#pragma mark - Sharing a path

- (void)testHJCommonCacheCannotShareThePathOfAnImageCache {
    HJImageCache *images = [self cacheNamed:@"shared"];
    [self storeImage:[self imageWithSize:CGSizeMake(8, 8) opaque:YES] imageData:nil key:@"k" type:HJCachesTypeDisk in:images];
    
    XCTAssertNil([[HJCommonCache alloc] initWithPath:[self pathNamed:@"shared"]],
                 @"it would delete the raw image data it cannot unarchive");
    XCTAssertNotNil([images getImageForKey:@"k" withType:HJCachesTypeDisk]);
}

- (void)testImageCacheCannotShareThePathOfAnHJCommonCache {
    HJCommonCache *common = [[HJCommonCache alloc] initWithPath:[self pathNamed:@"shared"]];
    [common setObject:@"value" forKey:@"k"];
    
    XCTAssertNil([[HJImageCache alloc] initWithPath:[self pathNamed:@"shared"]]);
    XCTAssertEqualObjects([common objectForKey:@"k"], @"value", @"its archive blocks are untouched");
    [common.memoryCache removeAllObjects];
    XCTAssertEqualObjects([common objectForKey:@"k"], @"value");
}

- (void)testImageCacheDoesNotDependOnTheBlocksOfTheSharedDiskCache {
    HJImageCache *cache = [self cacheNamed:@"i"];
    cache.diskCache.customArchiveBlock = ^NSData *(id object) { return [@"garbage" dataUsingEncoding:NSUTF8StringEncoding]; };
    cache.diskCache.customUnarchiveBlock = ^id(NSData *data) { return nil; };
    cache.diskCache.customFileNameBlock = ^NSString *(NSString *key) { return @"same-name-for-every-key"; };
    UIImage *image = [self noiseImageWithSize:CGSizeMake(200, 200)]; // larger than 20KB: a file
    
    [self storeImage:image imageData:nil key:@"k" type:HJCachesTypeDisk in:cache];
    
    UIImage *read = [cache getImageForKey:@"k" withType:HJCachesTypeDisk];
    XCTAssertEqual(CGImageGetWidth(read.CGImage), (size_t)200);
    XCTAssertEqualObjects([cache getPathForKey:@"k"].lastPathComponent, @"k.jpg");
}

- (void)testImageAndVideoCachesOfOnePathKeepTheirOwnFileNames {
    HJImageCache *images = [self cacheNamed:@"shared"];
    HJVideoCache *videos = [[HJVideoCache alloc] initWithPath:[self pathNamed:@"shared"]];
    XCTAssertNotNil(videos, @"both store raw data: sharing is allowed");
    [self storeImage:[self noiseImageWithSize:CGSizeMake(200, 200)] imageData:nil key:@"img" type:HJCachesTypeDisk in:images];
    NSString *source = [self pathNamed:@"source.mp4"];
    [[self dataOfLength:64 * 1024 seed:3] writeToFile:source atomically:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"video"];
    [videos setVideoWithPath:source videoData:nil forKey:@"vid" withType:HJCachesTypeDisk withBlock:^{ [stored fulfill]; }];
    [self waitForExpectations:@[stored] timeout:5];
    
    XCTAssertEqualObjects([images getPathForKey:@"img"].lastPathComponent, @"img.jpg");
    XCTAssertEqualObjects([videos getPathForKey:@"vid"].lastPathComponent, @"vid.mp4");
    XCTAssertNotNil([images getImageForKey:@"img" withType:HJCachesTypeDisk]);
}

#pragma mark - Memory fill after a disk read

/// `key` on disk only (width `width`); then a get of the disk held between its disk read and its decode while
/// `write` runs; returns once the get is done.
- (void)holdADiskGetOfKey:(NSString *)key in:(HJGatedImageCache *)cache during:(void (^)(void))write {
    [cache.memoryCache removeAllObjects];
    [cache arm];
    XCTestExpectation *got = [self expectationWithDescription:@"got"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [cache getImageForKey:key withType:HJCachesTypeAll];
        [got fulfill];
    });
    XCTAssertEqual(dispatch_semaphore_wait(cache.reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    write();
    dispatch_semaphore_signal(cache.go);
    [self waitForExpectations:@[got] timeout:5];
}

- (HJGatedImageCache *)gatedCacheWithOldImageForKey:(NSString *)key {
    HJGatedImageCache *cache = [[HJGatedImageCache alloc] initWithPath:[self pathNamed:@"g"]];
    XCTAssertNotNil(cache);
    [self storeImage:[self imageWithSize:CGSizeMake(4, 4) opaque:YES] imageData:nil key:key type:HJCachesTypeDisk in:cache];
    return cache;
}

- (void)testDiskGetDoesNotPutTheOldImageBackOverAMemorySet {
    HJGatedImageCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    UIImage *newer = [self imageWithSize:CGSizeMake(9, 9) opaque:YES];
    [self holdADiskGetOfKey:@"k" in:cache during:^{
        [cache setImage:newer imageData:nil forKey:@"k" withType:HJCachesTypeMemory withBlock:nil];
    }];
    XCTAssertEqual([cache.memoryCache objectForKey:@"k"], newer, @"the set came after the read");
}

- (void)testDiskGetDoesNotPutTheOldImageBackAfterARemoval {
    HJGatedImageCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self holdADiskGetOfKey:@"k" in:cache during:^{ [cache removeImageForKey:@"k"]; }];
    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"], @"removed after the read");
    XCTAssertNil([cache getImageForKey:@"k"]);
}

- (void)testDiskGetDoesNotPutTheOldImageBackAfterRemoveAll {
    HJGatedImageCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self holdADiskGetOfKey:@"k" in:cache during:^{ [cache removeAllImages]; }];
    XCTAssertFalse([cache.memoryCache containsObjectForKey:@"k"]);
    XCTAssertNil([cache getImageForKey:@"k"]);
}

- (void)testDiskGetDoesNotShadowADiskWriteMadeDuringIt {
    HJGatedImageCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self holdADiskGetOfKey:@"k" in:cache during:^{
        [self storeImage:[self imageWithSize:CGSizeMake(9, 9) opaque:YES] imageData:nil key:@"k" type:HJCachesTypeDisk in:cache];
    }];
    UIImage *image = [cache getImageForKey:@"k"];
    XCTAssertEqual(CGImageGetWidth(image.CGImage), (size_t)9, @"memory must not keep the image the disk no longer has");
}

- (void)testDiskGetWithNoWriteStillFillsMemory {
    HJGatedImageCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self holdADiskGetOfKey:@"k" in:cache during:^{}];
    XCTAssertTrue([cache.memoryCache containsObjectForKey:@"k"]);
}

#pragma mark - Bounded decoding

- (void)testAsyncGetsDecodeOnABoundedNumberOfThreads {
    HJGatedImageCache *cache = [[HJGatedImageCache alloc] initWithPath:[self pathNamed:@"g"]];
    const int n = 48;
    for (int i = 0; i < n; i++) {
        [self storeImage:[self imageWithSize:CGSizeMake(8, 8) opaque:YES] imageData:nil key:@(i).stringValue type:HJCachesTypeDisk in:cache];
    }
    cache.decodeDelay = 20000;
    XCTestExpectation *got = [self expectationWithDescription:@"got"];
    got.expectedFulfillmentCount = n;
    for (int i = 0; i < n; i++) {
        [cache getImageForKey:@(i).stringValue withType:HJCachesTypeDisk withBlock:^(UIImage *image, HJCachesType type) {
            XCTAssertNotNil(image);
            [got fulfill];
        }];
    }
    [self waitForExpectations:@[got] timeout:30];
    NSInteger cap = MAX(2, (NSInteger)NSProcessInfo.processInfo.activeProcessorCount);
    XCTAssertLessThanOrEqual(cache.maxConcurrentDecodes, cap, @"one decode per core at most");
}

- (void)testDiskWritesEncodeOnABoundedNumberOfThreads {
    // the completion blocks run off the codec queue: one that waits does not hold up the others
    HJImageCache *cache = [self cacheNamed:@"i"];
    const int n = 24;
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    stored.expectedFulfillmentCount = n;
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    for (int i = 0; i < n; i++) {
        [cache setImage:[self imageWithSize:CGSizeMake(8, 8) opaque:YES] imageData:nil forKey:@(i).stringValue
               withType:HJCachesTypeDisk withBlock:^{
            if (i == 0) dispatch_semaphore_wait(release, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
            [stored fulfill];
        }];
    }
    XCTAssertTrue([self waitUntil:^BOOL{
        for (int i = 1; i < n; i++) if (![cache containsImageForKey:@(i).stringValue withType:HJCachesTypeDisk]) return NO;
        return YES;
    } timeout:10], @"a waiting completion block must not stop the other writes");
    dispatch_semaphore_signal(release);
    [self waitForExpectations:@[stored] timeout:10];
}

#pragma mark - Concurrent gets of one key

- (void)testConcurrentAsyncGetsOfOneKeyDecodeOnce {
    HJGatedImageCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [cache arm];
    const int n = 6;
    XCTestExpectation *got = [self expectationWithDescription:@"got"];
    got.expectedFulfillmentCount = n;
    void (^check)(UIImage *, HJCachesType) = ^(UIImage *image, HJCachesType type) {
        XCTAssertTrue([NSThread isMainThread]);
        XCTAssertEqual(CGImageGetWidth(image.CGImage), (size_t)4);
        [got fulfill];
    };
    [cache getImageForKey:@"k" withType:HJCachesTypeAll withBlock:check];
    XCTAssertEqual(dispatch_semaphore_wait(cache.reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    for (int i = 1; i < n; i++) [cache getImageForKey:@"k" withType:HJCachesTypeAll withBlock:check];
    dispatch_semaphore_signal(cache.go);
    [self waitForExpectations:@[got] timeout:5];
    XCTAssertEqual(cache.decodes, 1, @"the gets asked while one was reading share its result");
}

- (void)testAGetAskedAfterAWriteDoesNotShareAnEarlierRead {
    HJGatedImageCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [cache arm];
    XCTestExpectation *first = [self expectationWithDescription:@"first"];
    XCTestExpectation *second = [self expectationWithDescription:@"second"];
    [cache getImageForKey:@"k" withType:HJCachesTypeDisk withBlock:^(UIImage *image, HJCachesType type) { [first fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(cache.reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [self storeImage:[self imageWithSize:CGSizeMake(9, 9) opaque:YES] imageData:nil key:@"k" type:HJCachesTypeDisk in:cache];
    __block UIImage *later = nil;
    [cache getImageForKey:@"k" withType:HJCachesTypeDisk withBlock:^(UIImage *image, HJCachesType type) {
        later = image;
        [second fulfill];
    }];
    dispatch_semaphore_signal(cache.go);
    [self waitForExpectations:@[first, second] timeout:5];
    XCTAssertEqual(CGImageGetWidth(later.CGImage), (size_t)9, @"asked after the write: it must see it");
}

- (void)testGetsOfOtherTypesOrKeysAreNotShared {
    HJGatedImageCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self storeImage:[self imageWithSize:CGSizeMake(5, 5) opaque:YES] imageData:nil key:@"other" type:HJCachesTypeDisk in:cache];
    [cache.memoryCache removeAllObjects];
    [cache arm];
    XCTestExpectation *got = [self expectationWithDescription:@"got"];
    got.expectedFulfillmentCount = 3;
    [cache getImageForKey:@"k" withType:HJCachesTypeAll withBlock:^(UIImage *image, HJCachesType type) { [got fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(cache.reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [cache getImageForKey:@"k" withType:HJCachesTypeMemory withBlock:^(UIImage *image, HJCachesType type) {
        XCTAssertNil(image, @"memory only: not the disk read's result");
        [got fulfill];
    }];
    [cache getImageForKey:@"other" withType:HJCachesTypeAll withBlock:^(UIImage *image, HJCachesType type) {
        XCTAssertEqual(CGImageGetWidth(image.CGImage), (size_t)5);
        [got fulfill];
    }];
    dispatch_semaphore_signal(cache.go);
    [self waitForExpectations:@[got] timeout:5];
}

- (void)testMemoryCacheHasACostLimitByDefault {
    HJImageCache *cache = [self cacheNamed:@"i"];
    NSUInteger expected = (NSUInteger)MIN([NSProcessInfo processInfo].physicalMemory / 8, 256ULL * 1024 * 1024);
    XCTAssertEqual(cache.memoryCache.costLimit, expected, @"decoded bitmaps: the same bound as HJResourceCache");
}

#pragma mark - Full size decode output

/// An image drawn in a bitmap context of the given format, encoded as `uti`.
- (NSData *)dataOfType:(NSString *)uti width:(size_t)w height:(size_t)h bitsPerComponent:(size_t)bpc
                 space:(CGColorSpaceRef)space info:(CGBitmapInfo)info {
    CGContextRef context = CGBitmapContextCreate(NULL, w, h, bpc, 0, space, info);
    XCTAssert(context != NULL);
    CGContextSetRGBFillColor(context, 0.2, 0.5, 0.8, 1);
    CGContextFillRect(context, CGRectMake(0, 0, w, h));
    CGImageRef image = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)uti, 1, NULL);
    CGImageDestinationAddImage(destination, image, NULL);
    XCTAssertTrue(CGImageDestinationFinalize(destination));
    CFRelease(destination);
    CGImageRelease(image);
    return data;
}

/// Full size decodes are 8 bits per component, 32 bits per pixel RGB with premultiplied (or no) alpha: what Core
/// Animation draws without converting the image again at the first draw.
- (void)assertDisplayReady:(UIImage *)image width:(size_t)w height:(size_t)h hasAlpha:(BOOL)alpha {
    CGImageRef cg = image.CGImage;
    XCTAssert(cg != NULL);
    XCTAssertEqual(CGImageGetWidth(cg), w);
    XCTAssertEqual(CGImageGetHeight(cg), h);
    XCTAssertEqual(CGImageGetBitsPerComponent(cg), (size_t)8);
    XCTAssertEqual(CGImageGetBitsPerPixel(cg), (size_t)32);
    XCTAssertEqual(CGColorSpaceGetModel(CGImageGetColorSpace(cg)), kCGColorSpaceModelRGB);
    CGImageAlphaInfo info = CGImageGetAlphaInfo(cg);
    if (alpha) {
        XCTAssertTrue(info == kCGImageAlphaPremultipliedFirst || info == kCGImageAlphaPremultipliedLast, @"alpha %d", info);
    } else {
        XCTAssertTrue(info == kCGImageAlphaNoneSkipFirst || info == kCGImageAlphaNoneSkipLast || info == kCGImageAlphaNone, @"alpha %d", info);
    }
}

- (void)testFullSizeDecodesAreDisplayReady {
    HJImageCache *cache = [self cacheNamed:@"i"];
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    struct { NSString *uti; size_t bpc; CGColorSpaceRef space; CGBitmapInfo info; BOOL alpha; } cases[] = {
        { @"public.jpeg", 8, rgb, (CGBitmapInfo)kCGImageAlphaNoneSkipLast, NO },
        { @"public.png", 8, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast, YES },
        { @"public.png", 16, rgb, (CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder16Little, YES },
        { @"public.png", 8, gray, (CGBitmapInfo)kCGImageAlphaNone, NO },
        { @"public.jpeg", 8, gray, (CGBitmapInfo)kCGImageAlphaNone, NO },
        { @"public.heic", 8, rgb, (CGBitmapInfo)kCGImageAlphaNoneSkipLast, NO },
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        NSData *data = [self dataOfType:cases[i].uti width:30 height:20 bitsPerComponent:cases[i].bpc space:cases[i].space info:cases[i].info];
        if (data.length == 0) continue; // e.g. no HEIC encoder
        NSString *key = @(i).stringValue;
        [cache.diskCache setObject:data forKey:key];
        UIImage *image = [cache getImageForKey:key withType:HJCachesTypeDisk];
        [self assertDisplayReady:image width:30 height:20 hasAlpha:cases[i].alpha];
    }
    CGColorSpaceRelease(rgb);
    CGColorSpaceRelease(gray);
}

/// The decoded pixels are the stored ones (a lossless PNG of noise with alpha, compared after drawing both the same way).
- (void)testFullSizeDecodeKeepsThePixels {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *noise = [self noiseImageWithSize:CGSizeMake(64, 48)];
    NSData *png = [self dataOfType:@"public.png" image:noise exifOrientation:0];
    [cache.diskCache setObject:png forKey:@"k"];
    UIImage *decoded = [cache getImageForKey:@"k" withType:HJCachesTypeDisk];
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)png, NULL);
    CGImageRef reference = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    CFRelease(source);
    NSData *(^pixels)(CGImageRef) = ^NSData *(CGImageRef image) {
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        NSMutableData *buffer = [NSMutableData dataWithLength:64 * 48 * 4];
        CGContextRef c = CGBitmapContextCreate(buffer.mutableBytes, 64, 48, 8, 64 * 4, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
        CGContextDrawImage(c, CGRectMake(0, 0, 64, 48), image);
        CGContextRelease(c);
        CGColorSpaceRelease(space);
        return buffer;
    };
    XCTAssertEqualObjects(pixels(decoded.CGImage), pixels(reference));
    CGImageRelease(reference);
}

- (void)testImageDataOfAnotherSizeIsNotStoredAsTheValue {
    HJImageCache *cache = [self cacheNamed:@"i"];
    NSData *large = [self dataOfType:@"public.png" image:[self noiseImageWithSize:CGSizeMake(60, 40)] exifOrientation:0];
    [self storeImage:[self imageWithSize:CGSizeMake(15, 10) opaque:YES] imageData:large key:@"k" type:HJCachesTypeDisk in:cache];
    XCTAssertEqual(CGImageGetWidth([cache getImageForKey:@"k" withType:HJCachesTypeDisk].CGImage), (size_t)15, @"a get returns the image set, as before");
    XCTAssertEqualObjects([cache getImageDataForKey:@"k"], large);
}

- (void)testImageDataWithAnExifRotationIsStoredAsTheValue {
    HJImageCache *cache = [self cacheNamed:@"i"];
    NSData *rotated = [self dataOfType:@"public.jpeg" image:[self imageWithSize:CGSizeMake(40, 20) opaque:YES] exifOrientation:6];
    UIImage *image = [UIImage imageWithData:rotated]; // 20 x 40 as displayed, CGImage 40 x 20
    [self storeImage:image imageData:rotated key:@"k" type:HJCachesTypeDisk in:cache];
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:[cache getPathForKey:@"k"]] ?: [cache getImageDataForKey:@"k"], rotated);
    XCTAssertEqual([cache getImageForKey:@"k" withType:HJCachesTypeDisk].imageOrientation, UIImageOrientationRight);
}

#pragma mark - Opaque images flagged with alpha

/// What UIGraphicsImageRenderer makes by default: an alpha channel, `translucentPixel` NO: every pixel opaque.
- (UIImage *)rendererImageOfSize:(CGSize)size translucentPixel:(BOOL)translucentPixel {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = 1;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *c) {
        [[UIColor colorWithRed:0.3 green:0.6 blue:0.2 alpha:1] setFill];
        [c fillRect:CGRectMake(0, 0, size.width, size.height)];
        if (translucentPixel) {
            CGContextClearRect(c.CGContext, CGRectMake(size.width - 1, size.height - 1, 1, 1));
        }
    }];
}

- (NSData *)storedBytesOf:(UIImage *)image key:(NSString *)key in:(HJImageCache *)cache {
    [self storeImage:image imageData:nil key:key type:HJCachesTypeDisk in:cache];
    return [cache.diskCache _itemForKey:key].value; // file or database
}

- (void)testOpaqueDetectionIsOffByDefault {
    HJImageCache *cache = [self cacheNamed:@"i"];
    XCTAssertFalse(cache.detectsOpaqueImages);
    UIImage *image = [self rendererImageOfSize:CGSizeMake(300, 200) translucentPixel:NO];
    XCTAssertNotEqual(CGImageGetAlphaInfo(image.CGImage), kCGImageAlphaNoneSkipFirst, @"the renderer flags alpha");
    const uint8_t png[] = {0x89, 0x50, 0x4E, 0x47};
    XCTAssertTrue([self data:[self storedBytesOf:image key:@"k" in:cache] startsWith:png length:sizeof(png)], @"as before: PNG");
}

- (void)testOpaqueImagesFlaggedWithAlphaAreStoredAsJPEGWhenDetecting {
    HJImageCache *cache = [self cacheNamed:@"i"];
    cache.detectsOpaqueImages = YES;
    const uint8_t jpeg[] = {0xFF, 0xD8, 0xFF};
    const uint8_t png[] = {0x89, 0x50, 0x4E, 0x47};
    XCTAssertTrue([self data:[self storedBytesOf:[self rendererImageOfSize:CGSizeMake(301, 203) translucentPixel:NO] key:@"opaque" in:cache]
                   startsWith:jpeg length:sizeof(jpeg)]);
    XCTAssertTrue([self data:[self storedBytesOf:[self rendererImageOfSize:CGSizeMake(301, 203) translucentPixel:YES] key:@"one" in:cache]
                   startsWith:png length:sizeof(png)], @"one translucent pixel (the last one) keeps PNG");
    [cache.memoryCache removeAllObjects];
    UIImage *loaded = [cache getImageForKey:@"opaque" withType:HJCachesTypeDisk];
    XCTAssertEqual(CGImageGetWidth(loaded.CGImage), (size_t)301);
    XCTAssertEqual(CGImageGetHeight(loaded.CGImage), (size_t)203);
}

- (void)testResourceCacheDetectsOpaqueImagesWhenAsked {
    HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"r"]];
    XCTAssertFalse(cache.detectsOpaqueImages);
    cache.detectsOpaqueImages = YES;
    [cache setImage:[self rendererImageOfSize:CGSizeMake(50, 40) translucentPixel:NO] forKey:@"k"];
    XCTAssertTrue([self waitUntil:^BOOL{ return [cache dataForKey:@"k" type:HJResourceTypeImage] != nil; } timeout:5]);
    const uint8_t jpeg[] = {0xFF, 0xD8, 0xFF};
    XCTAssertTrue([self data:[cache dataForKey:@"k" type:HJResourceTypeImage] startsWith:jpeg length:sizeof(jpeg)]);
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

- (void)testSetImageReportsWhetherItWasStored {
    NSString *path = [self pathNamed:@"i"];
    HJImageCache *cache = [self cacheNamed:@"i"];
    cache.diskCache.errorLogsEnabled = NO;
    UIImage *first = [self noiseImageWithSize:CGSizeMake(200, 200)]; // a file: above the inline threshold
    XCTAssertTrue([self storeResultOf:^(void (^c)(BOOL)) {
        [cache setImage:first imageData:nil forKey:@"k" withType:HJCachesTypeAll completion:c];
    }]);
    NSString *firstPath = [cache getPathForKey:@"k"];
    XCTAssertNotNil(firstPath);
    NSData *firstData = [NSData dataWithContentsOfFile:firstPath];

    XCTAssertFalse([self storeResultOf:^(void (^c)(BOOL)) {
        [cache setImage:nil imageData:nil forKey:@"n" withType:HJCachesTypeAll completion:c];
    }], @"no image");
    XCTAssertFalse([self storeResultOf:^(void (^c)(BOOL)) {
        [cache setImageWithPath:[self pathNamed:@"missing.png"] imageData:nil forKey:@"n" withType:HJCachesTypeAll completion:c];
    }], @"unreadable path");
    XCTAssertTrue([self storeResultOf:^(void (^c)(BOOL)) {
        [cache setImage:first imageData:nil forKey:@"m" withType:HJCachesTypeMemory completion:c];
    }], @"memory alone");
    XCTestExpectation *legacy = [self expectationWithDescription:@"withBlock is called for a nil image too"];
    [cache setImage:nil imageData:nil forKey:@"n" withType:HJCachesTypeAll withBlock:^{ [legacy fulfill]; }];
    [self waitForExpectations:@[legacy] timeout:5];

    [self setTempDirectoriesUnder:path writable:NO];
    XCTAssertFalse([self storeResultOf:^(void (^c)(BOOL)) {
        [cache setImage:[self noiseImageWithSize:CGSizeMake(201, 201)] imageData:nil forKey:@"k" withType:HJCachesTypeDisk completion:c];
    }], @"the file cannot be written");
    [self setTempDirectoriesUnder:path writable:YES];
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:[cache getPathForKey:@"k"]], firstData, @"the old image is kept");
}

- (void)testAWriteReplacedBeforeReachingTheDiskIsNotAFailure {
    HJImageCache *cache = [self cacheNamed:@"i"];
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    __block BOOL result = NO;
    [cache setImage:[self noiseImageWithSize:CGSizeMake(300, 300)] imageData:nil forKey:@"k" withType:HJCachesTypeDisk
         completion:^(BOOL stored) { result = stored; [done fulfill]; }];
    [cache removeImageForKey:@"k"]; // takes the turn while the image is encoding
    [self waitForExpectations:@[done] timeout:5];
    XCTAssertTrue(result);
    XCTAssertFalse([cache containsImageForKey:@"k" withType:HJCachesTypeDisk]);
}

@end
