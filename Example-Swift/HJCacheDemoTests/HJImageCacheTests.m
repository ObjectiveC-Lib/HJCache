//
//  HJImageCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <ImageIO/ImageIO.h>

@interface HJImageCacheTests : HJCacheTestCase
@end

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
    XCTAssertEqualWithAccuracy(loaded.scale, [UIScreen mainScreen].scale, 0.001);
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
    XCTAssertTrue([[cache getPathForKey:@"abc123"] hasSuffix:@"/data/abc123.jpg"]);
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
    XCTAssertEqualWithAccuracy(loaded.scale, [UIScreen mainScreen].scale, 0.001);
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
    CGContextRef context = CGBitmapContextCreate(NULL, 16, 16, 8, 0, p3, kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst);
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

- (void)testImageDataIsReadWithoutReadingTheImageFile {
    HJImageCache *cache = [self cacheNamed:@"i"];
    NSData *original = [@"original-bytes" dataUsingEncoding:NSUTF8StringEncoding];
    [self storeImage:[self noiseImageWithSize:CGSizeMake(200, 200)] imageData:original key:@"k" type:HJCachesTypeDisk in:cache];
    NSString *file = [cache getPathForKey:@"k"];
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:file]);
    
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0} ofItemAtPath:file error:nil];
    NSData *imageData = [cache getImageDataForKey:@"k"];
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0644} ofItemAtPath:file error:nil];
    
    XCTAssertEqualObjects(imageData, original, @"only the extended data file may be read");
}

@end
