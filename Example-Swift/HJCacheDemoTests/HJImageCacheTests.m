//
//  HJImageCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <objc/runtime.h>
#import <ImageIO/ImageIO.h>
#import <stdatomic.h>
#if __has_include(<HJCache/HJResourceCache.h>)
#import <HJCache/HJResourceCache.h>
#else
#import "HJResourceCache.h"
#endif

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

/// An image whose encoding (off the main thread) waits until `gate` is signalled; `encoding` tells it has begun.
@interface HJHeldImage : UIImage
@property (nonatomic, strong) dispatch_semaphore_t encoding;
@property (nonatomic, strong) dispatch_semaphore_t gate;
@end

@implementation HJHeldImage
- (CGImageRef)CGImage {
    dispatch_semaphore_t gate = [NSThread isMainThread] ? nil : self.gate;
    if (gate) {
        self.gate = nil; // only the first encode waits
        dispatch_semaphore_signal(self.encoding);
        dispatch_semaphore_wait(gate, HJTestGateDeadline());
    }
    return [super CGImage];
}
@end

@interface HJDiskCache ()
- (BOOL)_setValue:(NSData *)value filename:(nullable NSString *)filename extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
- (nullable NSData *)_extendedDataForKey:(NSString *)key;
- (nullable HJKVStorageItem *)_itemForKey:(NSString *)key;
@end

@interface HJMemoryCache ()
- (nullable dispatch_block_t)_detachAllForRelease;
@end

@class _HJDiskWriteTicket;
@interface _HJDiskWriteOrder : NSObject
- (_HJDiskWriteTicket *)beginWriteForKey:(NSString *)key;
- (void)endWrite:(_HJDiskWriteTicket *)ticket change:(nullable BOOL (^)(void))change;
@end

@interface HJDiskCache (HJTestWriteOrder)
- (_HJDiskWriteOrder *)_writeOrder;
@end

/// Pause after the clear advanced the disk epoch, just before it detaches the old entries.
@interface HJGatedClearMemoryCache : HJMemoryCache
@property (nonatomic, copy) dispatch_block_t beforeDetach;
@end

@implementation HJGatedClearMemoryCache
- (dispatch_block_t)_detachAllForRelease {
    if (self.beforeDetach) self.beforeDetach();
    return [super _detachAllForRelease];
}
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
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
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
    
    [self waitForExpectations:@[loaded] timeout:kHJTestHangTimeout];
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
    NSData *another = [self dataOfType:@"public.jpeg" image:[self noiseImageWithSize:CGSizeMake(100, 100)] exifOrientation:0];
    [self storeImage:[self imageWithSize:CGSizeMake(12, 12) opaque:YES] imageData:notAnImage key:@"a" type:HJCachesTypeDisk in:cache];
    [self storeImage:[self imageWithSize:CGSizeMake(12, 12) opaque:YES] imageData:another key:@"b" type:HJCachesTypeDisk in:cache];
    
    XCTAssertEqualObjects([cache getImageDataForKey:@"a"], notAnImage);
    XCTAssertEqualObjects([cache getImageDataForKey:@"b"], another, @"an image of another size");
    XCTAssertEqual(CGImageGetWidth([cache getImageForKey:@"a" withType:HJCachesTypeDisk].CGImage), (size_t)12, @"the image, encoded");
    XCTAssertEqual(CGImageGetWidth([cache getImageForKey:@"b" withType:HJCachesTypeDisk].CGImage), (size_t)12);
}

/// Whether `data`, given with `image`, became the value itself. It can be read back in any case.
- (BOOL)storesData:(NSData *)data asTheValueOf:(UIImage *)image {
    HJImageCache *cache = [self cacheNamed:NSUUID.UUID.UUIDString];
    [self storeImage:image imageData:data key:@"k" type:HJCachesTypeDisk in:cache];
    XCTAssertEqualObjects([cache getImageDataForKey:@"k"], data);
    UIImage *read = [cache getImageForKey:@"k" withType:HJCachesTypeDisk];
    XCTAssertEqual(CGImageGetWidth(read.CGImage), CGImageGetWidth(image.CGImage));
    return [(NSData *)[cache.diskCache objectForKey:@"k"] isEqualToData:data];
}

- (NSData *)imageDataOfType:(NSString *)uti images:(NSArray<UIImage *> *)images properties:(NSDictionary *)properties {
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)uti, images.count, NULL);
    if (!destination) return nil;
    for (UIImage *image in images) CGImageDestinationAddImage(destination, image.CGImage, (__bridge CFDictionaryRef)properties);
    BOOL ok = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    return ok ? data : nil;
}

/// name -> whole data of an image of 200x200
- (NSDictionary<NSString *, NSData *> *)wholeImageData:(UIImage *)image {
    NSMutableDictionary *whole = [NSMutableDictionary new];
    whole[@"jpeg"] = [self imageDataOfType:@"public.jpeg" images:@[image] properties:nil];
    whole[@"progressive jpeg"] = [self imageDataOfType:@"public.jpeg" images:@[image] properties:
        @{(__bridge NSString *)kCGImagePropertyJFIFDictionary: @{(__bridge NSString *)kCGImagePropertyJFIFIsProgressive: @YES}}];
    whole[@"jpeg with a thumbnail"] = [self imageDataOfType:@"public.jpeg" images:@[image] properties:
        @{(__bridge NSString *)kCGImageDestinationEmbedThumbnail: @YES}];
    whole[@"png"] = [self imageDataOfType:@"public.png" images:@[image] properties:nil];
    whole[@"apng"] = [self imageDataOfType:@"public.png" images:@[image, [self noiseImageWithSize:image.size]] properties:
        @{(__bridge NSString *)kCGImagePropertyPNGDictionary: @{(__bridge NSString *)kCGImagePropertyAPNGDelayTime: @0.1}}];
    whole[@"gif"] = [self imageDataOfType:@"com.compuserve.gif" images:@[image] properties:nil];
    whole[@"animated gif"] = [self imageDataOfType:@"com.compuserve.gif" images:@[image, [self imageWithSize:image.size opaque:NO], image] properties:nil];
    whole[@"heic"] = [self imageDataOfType:@"public.heic" images:@[image] properties:nil]; // nil: no encoder here
    XCTAssertGreaterThanOrEqual(whole.count, 7u);
    return whole;
}

/// ImageIO decodes truncated data at the full size, with the missing part grey: it must not be stored instead of the image.
- (void)testTruncatedImageDataIsNotStoredAsTheValue {
    UIImage *image = [self noiseImageWithSize:CGSizeMake(200, 200)];
    [[self wholeImageData:image] enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSData *data, BOOL *stop) {
        for (NSNumber *part in @[@0.3, @0.6, @0.95]) {
            NSData *cut = [data subdataWithRange:NSMakeRange(0, (NSUInteger)(data.length * part.doubleValue))];
            XCTAssertFalse([self storesData:cut asTheValueOf:image], @"%@ cut at %@", name, part);
        }
        // a GIF without its trailer is whole, see HJGIFIsTruncated
        NSUInteger missing = [name containsString:@"gif"] ? 2 : [name containsString:@"png"] ? 13 : 1;
        NSData *cut = [data subdataWithRange:NSMakeRange(0, data.length - missing)];
        XCTAssertFalse([self storesData:cut asTheValueOf:image], @"%@ without its end", name);
    }];
    // a 1x1 WebP (there is no encoder for it)
    NSData *webp = [[NSData alloc] initWithBase64EncodedString:@"UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA" options:0];
    XCTAssertFalse([self storesData:[webp subdataWithRange:NSMakeRange(0, webp.length - 4)] asTheValueOf:[self noiseImageWithSize:CGSizeMake(1, 1)]]);
}

- (void)testWholeImageDataIsStoredAsTheValue {
    UIImage *image = [self noiseImageWithSize:CGSizeMake(200, 200)];
    NSDictionary<NSString *, NSData *> *all = [self wholeImageData:image];
    [all enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSData *data, BOOL *stop) {
        XCTAssertTrue([self storesData:data asTheValueOf:image], @"%@", name);
        // more after the end: padding, or something else
        for (NSData *more in @[[NSMutableData dataWithLength:100], [self dataOfLength:5000 seed:3]]) {
            NSMutableData *longer = [data mutableCopy];
            [longer appendData:more];
            XCTAssertTrue([self storesData:longer asTheValueOf:image], @"%@ and %lu bytes", name, (unsigned long)more.length);
        }
    }];
    // two pictures in one JPEG file (as an iPhone writes a gain map): the first one is what is decoded
    NSMutableData *two = [all[@"jpeg"] mutableCopy];
    [two appendData:[all[@"jpeg"] subdataWithRange:NSMakeRange(0, all[@"jpeg"].length / 2)]];
    XCTAssertTrue([self storesData:two asTheValueOf:image]);
    // a GIF without its trailer
    NSData *gif = all[@"animated gif"];
    XCTAssertTrue([self storesData:[gif subdataWithRange:NSMakeRange(0, gif.length - 1)] asTheValueOf:image]);
    NSData *webp = [[NSData alloc] initWithBase64EncodedString:@"UklGRiIAAABXRUJQVlA4IBYAAAAwAQCdASoBAAEADsD+JaQAA3AAAAAA" options:0];
    XCTAssertTrue([self storesData:webp asTheValueOf:[self noiseImageWithSize:CGSizeMake(1, 1)]]);
    // not checked: as before
    NSData *tiff = [self imageDataOfType:@"public.tiff" images:@[image] properties:nil];
    XCTAssertTrue([self storesData:tiff asTheValueOf:image]);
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
    [self waitForExpectations:@[first, second] timeout:kHJTestHangTimeout];
    
    UIImage *stored = [cache getImageForKey:@"k" withType:HJCachesTypeDisk];
    XCTAssertEqual(CGImageGetWidth(stored.CGImage), (size_t)7, @"the write asked for last must win");
}

- (HJHeldImage *)heldImageWithSize:(CGSize)size {
    HJHeldImage *image = [[HJHeldImage alloc] initWithCGImage:[self noiseImageWithSize:size].CGImage];
    image.encoding = dispatch_semaphore_create(0);
    image.gate = dispatch_semaphore_create(0);
    return image;
}

/// A write that stored nothing must not take an earlier one, still encoding, with it.
- (void)testAFailedWriteKeepsAnEarlierOneStillEncoding {
    HJImageCache *cache = [self cacheNamed:@"i"];
    cache.diskCache.errorLogsEnabled = NO;
    HJHeldImage *earlier = [self heldImageWithSize:CGSizeMake(200, 200)];
    dispatch_semaphore_t gate = earlier.gate;
    XCTestExpectation *stored = [self expectationWithDescription:@"earlier"], *failed = [self expectationWithDescription:@"later"];
    [cache setImage:earlier imageData:nil forKey:@"k" withType:HJCachesTypeDisk completion:^(BOOL ok) { XCTAssertTrue(ok); [stored fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(earlier.encoding, HJTestHangDeadline()), 0L);

    [self setTempDirectoriesUnder:[self pathNamed:@"i"] writable:NO];
    [cache setImage:[self noiseImageWithSize:CGSizeMake(201, 201)] imageData:nil forKey:@"k" withType:HJCachesTypeDisk
         completion:^(BOOL ok) { XCTAssertFalse(ok); [failed fulfill]; }];
    [self waitForExpectations:@[failed] timeout:kHJTestHangTimeout];
    [self setTempDirectoriesUnder:[self pathNamed:@"i"] writable:YES];

    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertEqual(CGImageGetWidth([cache getImageForKey:@"k" withType:HJCachesTypeDisk].CGImage), (size_t)200);
}

/// An image that cannot be encoded is reported, and leaves the stored image and an earlier write alone.
- (void)testAnImageThatCannotBeEncodedChangesNothingOnDisk {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *unencodable = [UIImage new];
    [self storeImage:[self imageWithSize:CGSizeMake(9, 9) opaque:YES] imageData:nil key:@"k" type:HJCachesTypeDisk in:cache];
    XCTAssertFalse([self storeResultOf:^(void (^c)(BOOL)) {
        [cache setImage:unencodable imageData:nil forKey:@"k" withType:HJCachesTypeDisk completion:c];
    }]);
    XCTAssertEqual(CGImageGetWidth([cache getImageForKey:@"k" withType:HJCachesTypeDisk].CGImage), (size_t)9);

    HJHeldImage *earlier = [self heldImageWithSize:CGSizeMake(20, 20)];
    dispatch_semaphore_t gate = earlier.gate;
    XCTestExpectation *stored = [self expectationWithDescription:@"earlier"];
    [cache setImage:earlier imageData:nil forKey:@"k" withType:HJCachesTypeDisk completion:^(BOOL ok) { XCTAssertTrue(ok); [stored fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(earlier.encoding, HJTestHangDeadline()), 0L);
    XCTAssertFalse([self storeResultOf:^(void (^c)(BOOL)) {
        [cache setImage:unencodable imageData:nil forKey:@"k" withType:HJCachesTypeDisk completion:c];
    }]);
    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertEqual(CGImageGetWidth([cache getImageForKey:@"k" withType:HJCachesTypeDisk].CGImage), (size_t)20);
}

/// The order of the calls holds whichever write ends first, also across a removal and a later write.
- (void)testAnEarlierWriteEndingLastNeverLands {
    HJImageCache *cache = [self cacheNamed:@"i"];
    for (NSNumber *thenRemove in @[@NO, @YES]) {
        HJHeldImage *earlier = [self heldImageWithSize:CGSizeMake(200, 200)];
        dispatch_semaphore_t gate = earlier.gate;
        XCTestExpectation *ended = [self expectationWithDescription:@"earlier"];
        [cache setImage:earlier imageData:nil forKey:@"k" withType:HJCachesTypeDisk completion:^(BOOL ok) { XCTAssertTrue(ok); [ended fulfill]; }];
        XCTAssertEqual(dispatch_semaphore_wait(earlier.encoding, HJTestHangDeadline()), 0L);
        [cache removeImageForKey:@"k"];
        [self storeImage:[self imageWithSize:CGSizeMake(9, 9) opaque:YES] imageData:nil key:@"k" type:HJCachesTypeDisk in:cache];
        if (thenRemove.boolValue) [cache removeImageForKey:@"k"];
        dispatch_semaphore_signal(gate);
        [self waitForExpectations:@[ended] timeout:kHJTestHangTimeout];
        XCTAssertEqual(CGImageGetWidth([cache getImageForKey:@"k" withType:HJCachesTypeDisk].CGImage), (size_t)(thenRemove.boolValue ? 0 : 9));
    }
}

- (void)testSyncRemoveWinsOverAnEarlierWriteStillEncoding {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *slow = [self noiseImageWithSize:CGSizeMake(2000, 2000)];
    XCTestExpectation *written = [self expectationWithDescription:@"written"];
    
    [cache setImage:slow imageData:nil forKey:@"k" withType:HJCachesTypeAll withBlock:^{ [written fulfill]; }];
    [cache removeImageForKey:@"k"];
    [self waitForExpectations:@[written] timeout:kHJTestHangTimeout];
    
    XCTAssertFalse([cache containsImageForKey:@"k" withType:HJCachesTypeDisk], @"the removal came last");
    XCTAssertFalse([cache containsImageForKey:@"k"]);
}

- (void)testRemoveAllWinsOverAnEarlierWriteStillEncoding {
    HJImageCache *cache = [self cacheNamed:@"i"];
    UIImage *slow = [self noiseImageWithSize:CGSizeMake(2000, 2000)];
    XCTestExpectation *written = [self expectationWithDescription:@"written"];
    
    [cache setImage:slow imageData:nil forKey:@"k" withType:HJCachesTypeDisk withBlock:^{ [written fulfill]; }];
    [cache removeAllImages];
    [self waitForExpectations:@[written] timeout:kHJTestHangTimeout];
    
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
    XCTAssertEqual(dispatch_group_wait(group, HJTestHangDeadline()), 0L);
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

/// The format is kept in the database: it also holds once the first cache is gone (closed, or the app relaunched).
- (void)testTheFormatOfAPathOutlivesTheCache {
    NSString *path = [self pathNamed:@"raw"], *archived = [self pathNamed:@"archived"];
    @autoreleasepool {
        [self storeImage:[self imageWithSize:CGSizeMake(8, 8) opaque:YES] imageData:nil key:@"k" type:HJCachesTypeDisk in:[self cacheNamed:@"raw"]];
        HJCommonCache *common = [[HJCommonCache alloc] initWithPath:archived];
        [common.diskCache setObject:@"v" forKey:@"k"];
    }
    for (int round = 0; round < 2; round++) @autoreleasepool {
        XCTAssertNil([[HJCommonCache alloc] initWithPath:path]);
        XCTAssertNil([[HJImageCache alloc] initWithPath:archived]);
        XCTAssertNil([[HJVideoCache alloc] initWithPath:archived]);
        // a plain HJDiskCache claims nothing: it cannot read the image, and leaves it
        HJDiskCache *plain = [[HJDiskCache alloc] initWithPath:path];
        plain.errorLogsEnabled = NO;
        XCTAssertNil([plain objectForKey:@"k"]);
        XCTAssertTrue([plain containsObjectForKey:@"k"]);
        plain = nil;
        XCTAssertNotNil([[self cacheNamed:@"raw"] getImageForKey:@"k" withType:HJCachesTypeDisk]);
        XCTAssertEqualObjects([[[HJCommonCache alloc] initWithPath:archived] objectForKey:@"k"], @"v");
    }
}

/// removeAllImages starts a new database, which is marked again.
- (void)testTheFormatOfAPathOutlivesRemoveAll {
    @autoreleasepool { [[self cacheNamed:@"raw"] removeAllImages]; }
    @autoreleasepool { XCTAssertNil([[HJCommonCache alloc] initWithPath:[self pathNamed:@"raw"]]); }
    XCTAssertNotNil([self cacheNamed:@"raw"]);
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
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    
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
    XCTAssertEqual(dispatch_semaphore_wait(cache.reading, HJTestHangDeadline()), 0);
    write();
    dispatch_semaphore_signal(cache.go);
    [self waitForExpectations:@[got] timeout:kHJTestHangTimeout];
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
    [self waitForExpectations:@[got] timeout:kHJTestHangTimeout];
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
            if (i == 0) dispatch_semaphore_wait(release, HJTestGateDeadline());
            [stored fulfill];
        }];
    }
    XCTAssertTrue([self waitUntil:^BOOL{
        for (int i = 1; i < n; i++) if (![cache containsImageForKey:@(i).stringValue withType:HJCachesTypeDisk]) return NO;
        return YES;
    } timeout:kHJTestHangTimeout], @"a waiting completion block must not stop the other writes");
    dispatch_semaphore_signal(release);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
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
    XCTAssertEqual(dispatch_semaphore_wait(cache.reading, HJTestHangDeadline()), 0);
    for (int i = 1; i < n; i++) [cache getImageForKey:@"k" withType:HJCachesTypeAll withBlock:check];
    dispatch_semaphore_signal(cache.go);
    [self waitForExpectations:@[got] timeout:kHJTestHangTimeout];
    XCTAssertEqual(cache.decodes, 1, @"the gets asked while one was reading share its result");
}

- (void)testAGetAskedAfterAWriteDoesNotShareAnEarlierRead {
    HJGatedImageCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [cache arm];
    XCTestExpectation *first = [self expectationWithDescription:@"first"];
    XCTestExpectation *second = [self expectationWithDescription:@"second"];
    [cache getImageForKey:@"k" withType:HJCachesTypeDisk withBlock:^(UIImage *image, HJCachesType type) { [first fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(cache.reading, HJTestHangDeadline()), 0);
    [self storeImage:[self imageWithSize:CGSizeMake(9, 9) opaque:YES] imageData:nil key:@"k" type:HJCachesTypeDisk in:cache];
    __block UIImage *later = nil;
    [cache getImageForKey:@"k" withType:HJCachesTypeDisk withBlock:^(UIImage *image, HJCachesType type) {
        later = image;
        [second fulfill];
    }];
    dispatch_semaphore_signal(cache.go);
    [self waitForExpectations:@[first, second] timeout:kHJTestHangTimeout];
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
    XCTAssertEqual(dispatch_semaphore_wait(cache.reading, HJTestHangDeadline()), 0);
    [cache getImageForKey:@"k" withType:HJCachesTypeMemory withBlock:^(UIImage *image, HJCachesType type) {
        XCTAssertNil(image, @"memory only: not the disk read's result");
        [got fulfill];
    }];
    [cache getImageForKey:@"other" withType:HJCachesTypeAll withBlock:^(UIImage *image, HJCachesType type) {
        XCTAssertEqual(CGImageGetWidth(image.CGImage), (size_t)5);
        [got fulfill];
    }];
    dispatch_semaphore_signal(cache.go);
    [self waitForExpectations:@[got] timeout:kHJTestHangTimeout];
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
    XCTAssertTrue([self waitUntil:^BOOL{ return [cache dataForKey:@"k" type:HJResourceTypeImage] != nil; } timeout:kHJTestHangTimeout]);
    const uint8_t jpeg[] = {0xFF, 0xD8, 0xFF};
    XCTAssertTrue([self data:[cache dataForKey:@"k" type:HJResourceTypeImage] startsWith:jpeg length:sizeof(jpeg)]);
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
    [self waitForExpectations:@[legacy] timeout:kHJTestHangTimeout];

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
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    XCTAssertTrue(result);
    XCTAssertFalse([cache containsImageForKey:@"k" withType:HJCachesTypeDisk]);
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

/// Each change of memory that releases an image whose dealloc sets an image: no lock is held, and the image set by the
/// dealloc is the later write, in memory and on disk.
- (void)assertDeallocWriteOfKey:(NSString *)key survives:(void (^)(HJImageCache *cache))change {
    HJImageCache *cache = [self cacheNamed:NSUUID.UUID.UUIDString];
    cache.memoryCache.releaseAsynchronously = NO;
    UIImage *later = [self imageWithSize:CGSizeMake(16, 12) opaque:YES];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored by the dealloc"];
    __weak HJImageCache *weakCache = cache;
    [self putImageIn:cache.memoryCache key:@"k" onDealloc:^{
        [weakCache setImage:later imageData:nil forKey:key withType:HJCachesTypeAll completion:^(BOOL ok) {
            XCTAssertTrue(ok);
            [stored fulfill];
        }];
    }];
    @autoreleasepool { change(cache); } // the image may be autoreleased on its way out of memory
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTestExpectation *drained = [self expectationWithDescription:@"writes done"]; // the write of `change` too
    [cache setImage:later imageData:nil forKey:@"last" withType:HJCachesTypeDisk completion:^(BOOL ok) { [drained fulfill]; }];
    [self waitForExpectations:@[drained] timeout:kHJTestHangTimeout];
    XCTAssertEqual([cache.memoryCache objectForKey:key], later);
    BOOL onDisk = [self waitUntil:^BOOL{
        UIImage *stored = [cache getImageForKey:key withType:HJCachesTypeDisk];
        return CGImageGetWidth(stored.CGImage) == CGImageGetWidth(later.CGImage);
    } timeout:kHJTestHangTimeout];
    XCTAssertTrue(onDisk);
}

- (void)testReplacingAnImageWhoseDeallocSetsTheSameKey {
    UIImage *other = [self imageWithSize:CGSizeMake(8, 8) opaque:YES];
    for (NSNumber *type in @[@(HJCachesTypeMemory), @(HJCachesTypeAll)]) {
        [self assertDeallocWriteOfKey:@"k" survives:^(HJImageCache *cache) {
            [cache setImage:other imageData:nil forKey:@"k" withType:type.unsignedIntegerValue withBlock:nil];
        }];
    }
}

- (void)testRemovingAnImageWhoseDeallocSetsTheSameKey {
    [self assertDeallocWriteOfKey:@"k" survives:^(HJImageCache *cache) { [cache removeImageForKey:@"k"]; }];
}

- (void)testWriteDuringClearKeepsBothNewEntries {
    HJImageCache *cache = [self cacheNamed:@"c"];
    HJGatedClearMemoryCache *memory = [HJGatedClearMemoryCache new];
    [cache setValue:memory forKey:@"memoryCache"];
    UIImage *image = [self imageWithSize:CGSizeMake(24, 16) opaque:YES];
    dispatch_semaphore_t clearing = dispatch_semaphore_create(0);
    dispatch_semaphore_t submitted = dispatch_semaphore_create(0);
    memory.beforeDetach = ^{
        dispatch_semaphore_signal(clearing);
        // A write on the new epoch must wait to update memory until after the detach.
        dispatch_semaphore_wait(submitted, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC));
    };
    XCTestExpectation *cleared = [self expectationWithDescription:@"clear"];
    XCTestExpectation *stored = [self expectationWithDescription:@"store"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [cache removeAllImages];
        [cleared fulfill];
    });
    XCTAssertEqual(dispatch_semaphore_wait(clearing, HJTestHangDeadline()), 0);
    [cache setImage:image imageData:nil forKey:@"k" withType:HJCachesTypeAll completion:^(BOOL ok) {
        XCTAssertTrue(ok);
        [stored fulfill];
    }];
    dispatch_semaphore_signal(submitted);
    [self waitForExpectations:@[cleared, stored] timeout:kHJTestHangTimeout];
    XCTAssertEqual([memory objectForKey:@"k"], image);
    XCTAssertTrue([cache.diskCache containsObjectForKey:@"k"]);
}

/// A clear that waits for a disk write in flight does not hold back a set of the memory cache.
- (void)testMemorySetDoesNotWaitForAClearWaitingForTheDisk {
    HJImageCache *cache = [self cacheNamed:@"c"];
    UIImage *image = [self imageWithSize:CGSizeMake(8, 8) opaque:YES];
    _HJDiskWriteOrder *order = [cache.diskCache _writeOrder];
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_semaphore_t writing = dispatch_semaphore_create(0), go = dispatch_semaphore_create(0), set = dispatch_semaphore_create(0);
    XCTestExpectation *cleared = [self expectationWithDescription:@"cleared"];
    dispatch_async(queue, ^{
        [order endWrite:[order beginWriteForKey:@"slow"] change:^BOOL{ // a disk write in flight
            dispatch_semaphore_signal(writing);
            dispatch_semaphore_wait(go, HJTestGateDeadline());
            return YES;
        }];
    });
    XCTAssertEqual(dispatch_semaphore_wait(writing, HJTestHangDeadline()), 0);
    dispatch_async(queue, ^{ [cache removeAllImages]; [cleared fulfill]; });
    usleep(100 * 1000); // the clear waits by now
    dispatch_async(queue, ^{
        [cache setImage:image imageData:nil forKey:@"k" withType:HJCachesTypeMemory withBlock:nil];
        dispatch_semaphore_signal(set);
    });
    XCTAssertEqual(dispatch_semaphore_wait(set, HJTestHangDeadline()), 0);
    dispatch_semaphore_signal(go);
    [self waitForExpectations:@[cleared] timeout:kHJTestHangTimeout];
}

- (void)testRemovingAllImagesKeepsAWriteFromADealloc {
    [self assertDeallocWriteOfKey:@"new" survives:^(HJImageCache *cache) { [cache removeAllImages]; }];
}

/// A fill after a disk read evicts an image whose dealloc sets the key just read.
- (void)testAFillEvictingAnImageWhoseDeallocSetsTheReadKey {
    UIImage *image = [self imageWithSize:CGSizeMake(8, 8) opaque:YES];
    [self assertDeallocWriteOfKey:@"read" survives:^(HJImageCache *cache) {
        [self storeImage:image imageData:nil key:@"read" type:HJCachesTypeDisk in:cache];
        cache.memoryCache.countLimit = 1;
        XCTAssertNotNil([cache getImageForKey:@"read"]);
    }];
}

/// Sets of one key from several threads: once done, memory and disk have the same image.
- (void)testConcurrentSetsOfOneKeyLeaveTheSameImageInMemoryAndOnDisk {
    HJImageCache *cache = [self cacheNamed:@"c"];
    NSMutableArray<UIImage *> *images = [NSMutableArray new];
    for (int i = 0; i < 4; i++) [images addObject:[self imageWithSize:CGSizeMake(8 + i, 8) opaque:YES]];
    for (int round = 0; round < 200; round++) @autoreleasepool {
        NSString *key = [NSString stringWithFormat:@"k%d", round];
        dispatch_group_t group = dispatch_group_create();
        for (UIImage *image in images) {
            dispatch_group_enter(group);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                [cache setImage:image imageData:nil forKey:key withType:HJCachesTypeAll completion:^(BOOL ok) { dispatch_group_leave(group); }];
            });
        }
        XCTAssertEqual(dispatch_group_wait(group, HJTestHangDeadline()), 0);
        UIImage *memory = [cache.memoryCache objectForKey:key], *disk = [cache getImageForKey:key withType:HJCachesTypeDisk];
        XCTAssertEqual(CGImageGetWidth(memory.CGImage), CGImageGetWidth(disk.CGImage), @"round %d", round);
    }
}

- (void)testSetImageKeepsTheImageDataAtSubmission {
    HJImageCache *cache = [self cacheNamed:@"c"];
    HJHeldImage *image = [[HJHeldImage alloc] initWithCGImage:[self imageWithSize:CGSizeMake(20, 20) opaque:YES].CGImage];
    image.encoding = dispatch_semaphore_create(0);
    image.gate = dispatch_semaphore_create(0);
    dispatch_semaphore_t gate = image.gate;
    NSData *expected = [@"some data of the caller" dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *data = [expected mutableCopy];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache setImage:image imageData:data forKey:@"k" withType:HJCachesTypeDisk completion:^(BOOL ok) { [stored fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(image.encoding, HJTestHangDeadline()), 0);
    [data resetBytesInRange:NSMakeRange(0, data.length)];
    dispatch_semaphore_signal(gate);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertEqualObjects([cache getImageDataForKey:@"k"], expected);
}

#pragma mark - One instance per directory

- (void)testImageCachesOfOnePathShareTheirMemory {
    HJImageCache *first = [self cacheNamed:@"i"];
    HJImageCache *second = [[HJImageCache alloc] initWithPath:[[self pathNamed:@"i"] stringByAppendingString:@"/./"]];
    UIImage *image = [self imageWithSize:CGSizeMake(8, 8) opaque:YES];
    [self storeImage:image imageData:nil key:@"k" type:HJCachesTypeAll in:first];
    XCTAssertEqual([second getImageForKey:@"k" withType:HJCachesTypeMemory], image);
    [second removeImageForKey:@"k"];
    XCTAssertNil([first getImageForKey:@"k"], @"removed for both");
    XCTAssertEqual(first, second);
}

- (void)testASubclassCannotTakeOverAnOpenImageCache {
    HJImageCache *base = [self cacheNamed:@"i"];
    XCTAssertNil([[HJGatedImageCache alloc] initWithPath:[self pathNamed:@"i"]]);
    HJImageCache *subclass = [[HJGatedImageCache alloc] initWithPath:[self pathNamed:@"s"]];
    XCTAssertNotNil(subclass);
    XCTAssertEqual([self cacheNamed:@"s"], subclass);
    XCTAssertNotNil(base);
}

- (void)testAnImageIsStoredWhenTheCacheIsReleasedBeforeItIsEncoded {
    UIImage *image = [self noiseImageWithSize:CGSizeMake(200, 200)];
    for (int i = 0; i < 10; i++) {
        NSString *name = [NSString stringWithFormat:@"i%d", i];
        XCTestExpectation *stored = [self expectationWithDescription:name];
        @autoreleasepool {
            [[self cacheNamed:name] setImage:image imageData:nil forKey:@"k" withType:HJCachesTypeDisk completion:^(BOOL ok) {
                XCTAssertTrue(ok);
                [stored fulfill];
            }];
        }
        [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
        XCTAssertTrue([[self cacheNamed:name] containsImageForKey:@"k" withType:HJCachesTypeDisk]);
    }
}

- (void)testDiskImageWithEmbeddedNULInKey {
    HJImageCache *cache = [self cacheNamed:@"i"];
    NSString *key = @"a\0b";
    XCTAssertNotEqualObjects([cache getFileNameForKey:key], [cache getFileNameForKey:@"a\0c"]);
    UIImage *image = [self noiseImageWithSize:CGSizeMake(256, 256)];
    XCTestExpectation *done = [self expectationWithDescription:@"stored"];
    [cache setImage:image imageData:nil forKey:key withType:HJCachesTypeDisk completion:^(BOOL stored) {
        XCTAssertTrue(stored);
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    XCTAssertNotNil([cache getImageForKey:key withType:HJCachesTypeDisk]);
}

/// Also of the video and resource caches: they name their files after the key in the same way.
- (void)testAKeyTheFileSystemRefusesAsAFileNameIsStored {
    unichar refused = 0xFFFE;
    NSString *key = [@"k" stringByAppendingString:[NSString stringWithCharacters:&refused length:1]];
    NSData *data = [self dataOfLength:64 * 1024 seed:1];
    NSString *source = [self pathNamed:@"source.mp4"];
    XCTAssertTrue([data writeToFile:source atomically:YES]);
    HJImageCache *images = [self cacheNamed:@"i"];
    HJVideoCache *videos = [[HJVideoCache alloc] initWithPath:[self pathNamed:@"v"]];
    HJResourceCache *resources = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"r"]];
    XCTestExpectation *done = [self expectationWithDescription:@"stored"];
    done.expectedFulfillmentCount = 3;
    [images setImage:[self noiseImageWithSize:CGSizeMake(256, 256)] imageData:nil forKey:key withType:HJCachesTypeDisk completion:^(BOOL stored) {
        XCTAssertTrue(stored);
        [done fulfill];
    }];
    [videos setVideoWithPath:source videoData:nil forKey:key withType:HJCachesTypeDisk completion:^(BOOL stored) {
        XCTAssertTrue(stored);
        [done fulfill];
    }];
    [resources setData:data forKey:key type:HJResourceTypeVideo mimeType:nil extendedData:nil completion:^(HJResourceType type, BOOL stored) {
        XCTAssertTrue(stored);
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    XCTAssertNotNil([images getImageForKey:key withType:HJCachesTypeDisk]);
    XCTAssertEqualObjects([NSData dataWithContentsOfFile:[videos getPathForKey:key]], data);
    XCTAssertEqualObjects([videos getPathForKey:key].pathExtension, @"mp4");
    XCTAssertEqualObjects([resources dataForKey:key type:HJResourceTypeVideo], data);
}

#pragma mark - Several processes

- (void)testImagesFollowTheOtherProcess {
    HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:@"m"] multiProcess:YES];
    HJKVStorage *other = [[HJKVStorage alloc] initWithPath:[self pathNamed:@"m"] type:HJKVStorageTypeMixed multiProcess:YES];
    UIImage *small = [self imageWithSize:CGSizeMake(10, 10) opaque:YES], *large = [self imageWithSize:CGSizeMake(30, 30) opaque:YES];
    NSData *data = UIImagePNGRepresentation(large);
    CGFloat pixels = CGImageGetWidth([UIImage imageWithData:data].CGImage);
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache setImage:small imageData:nil forKey:@"k" withType:HJCachesTypeAll completion:^(BOOL ok) {
        XCTAssertTrue(ok);
        [stored fulfill];
    }];
    XCTAssertEqual([cache getImageForKey:@"k"], small);
    [self waitForExpectations:@[stored] timeout:kHJTestHangTimeout];
    XCTAssertEqual([cache getImageForKey:@"k"], small, @"still the one in memory");
    XCTAssertTrue([other saveItemWithKey:@"k" value:data]);
    XCTAssertFalse([cache containsImageForKey:@"k" withType:HJCachesTypeMemory]);
    XCTAssertEqual(CGImageGetWidth([cache getImageForKey:@"k"].CGImage), (size_t)pixels);
    XCTAssertTrue([cache containsImageForKey:@"k" withType:HJCachesTypeMemory]);
    XCTAssertTrue([other removeAllItems]);
    XCTAssertNil([cache getImageForKey:@"k"]);
    XCTAssertEqual([[HJImageCache alloc] initWithPath:[self pathNamed:@"m"]], cache);
}

- (void)testAnImageStoredOnDiskAloneReplacesTheOldOneInMemory {
    HJImageCache *cache = [[HJImageCache alloc] initWithPath:[self pathNamed:@"disk-alone"]];
    UIImage *(^sized)(CGFloat) = ^(CGFloat side) { return [self imageWithSize:CGSizeMake(side, side) opaque:YES]; };
    size_t (^width)(HJCachesType) = ^size_t(HJCachesType type) { return CGImageGetWidth([cache getImageForKey:@"k" withType:type].CGImage); };
    __block int done = 0;
    void (^count)(BOOL) = ^(BOOL stored) { XCTAssertTrue(stored); dispatch_async(dispatch_get_main_queue(), ^{ done++; }); };
    [cache setImage:sized(10) imageData:nil forKey:@"k" withType:HJCachesTypeAll completion:count];
    [cache setImage:sized(20) imageData:nil forKey:@"k" withType:HJCachesTypeDisk completion:count];
    XCTAssertTrue([self waitUntil:^BOOL { return done == 2; } timeout:kHJTestHangTimeout]);
    XCTAssertEqual(width(HJCachesTypeMemory), 0);
    XCTAssertEqual(width(HJCachesTypeAll), 20);
    // one put in memory after the call is newer
    [cache setImage:sized(30) imageData:nil forKey:@"k" withType:HJCachesTypeDisk completion:count];
    [cache setImage:sized(40) imageData:nil forKey:@"k" withType:HJCachesTypeMemory completion:count];
    XCTAssertTrue([self waitUntil:^BOOL { return done == 4; } timeout:kHJTestHangTimeout]);
    XCTAssertEqual(width(HJCachesTypeAll), 40);
    XCTAssertEqual(width(HJCachesTypeDisk), 30);
    // a write that fails changes nothing
    [cache setImage:[UIImage new] imageData:nil forKey:@"k" withType:HJCachesTypeDisk completion:^(BOOL stored) {
        XCTAssertFalse(stored);
        dispatch_async(dispatch_get_main_queue(), ^{ done++; });
    }];
    XCTAssertTrue([self waitUntil:^BOOL { return done == 5; } timeout:kHJTestHangTimeout]);
    XCTAssertEqual(width(HJCachesTypeAll), 40);
}

- (void)testGetImageDataForNilKeyInvokesCallbackOnMainQueue {
    HJImageCache *cache = [self cacheNamed:@"nil_img_data"];
    XCTestExpectation *called = [self expectationWithDescription:@"callback called for nil key"];
    __block int calls = 0;
    __block NSData *received = [NSData dataWithBytes:"x" length:1];
    __block BOOL onMain = NO;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnonnull"
    [cache getImageDataForKey:nil withBlock:^(NSData *imageData) {
        calls++;
        received = imageData;
        onMain = [NSThread isMainThread];
        [called fulfill];
    }];
#pragma clang diagnostic pop
    [self waitForExpectations:@[called] timeout:kHJTestHangTimeout];
    XCTAssertEqual(calls, 1);
    XCTAssertNil(received);
    XCTAssertTrue(onMain);
}

- (void)testSetImageWithEmptyTypeReportsStoredNO {
    HJImageCache *cache = [self cacheNamed:@"empty_type"];
    UIImage *image = [self imageWithSize:CGSizeMake(16, 16) opaque:YES];
    XCTestExpectation *done = [self expectationWithDescription:@"completion"];
    __block BOOL storedResult = YES;
    [cache setImage:image imageData:nil forKey:@"k" withType:(HJCachesType)0 completion:^(BOOL stored) {
        storedResult = stored;
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:kHJTestHangTimeout];
    XCTAssertFalse(storedResult, @"C-L8: type with neither Memory nor Disk must report stored = NO");
    XCTAssertFalse([cache containsImageForKey:@"k" withType:HJCachesTypeAll]);
}

@end
