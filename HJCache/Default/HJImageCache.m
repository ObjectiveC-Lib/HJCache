//
//  HJImageCache.m
//  HJCache
//
//  Created by navy on 2019/3/13.
//  Copyright © 2019 navy. All rights reserved.
//

#import "HJImageCache.h"
#import "HJMemoryCache.h"
#import "HJDiskCache.h"
#import <CommonCrypto/CommonCrypto.h>

#import <ImageIO/ImageIO.h>
#import <stdatomic.h>
#import <os/lock.h>

/// [UIScreen mainScreen].scale, read once (on the main thread when possible) instead of at every decode.
static _Atomic(double) _HJImageScreenScale = 0;

static CGFloat HJImageScreenScale(void) {
    double scale = atomic_load(&_HJImageScreenScale);
    if (scale > 0) return scale;
    // first use before the main thread had a chance to cache it: read it once, as before
    scale = [UIScreen mainScreen].scale;
    if (scale <= 0) scale = 1;
    atomic_store(&_HJImageScreenScale, scale);
    return scale;
}

static void HJImageCacheScreenScaleOnMainThread(void) {
    if (atomic_load(&_HJImageScreenScale) > 0) return;
    void (^read)(void) = ^{
        double scale = [UIScreen mainScreen].scale;
        if (scale > 0) atomic_store(&_HJImageScreenScale, scale);
    };
    if ([NSThread isMainThread]) read();
    else dispatch_async(dispatch_get_main_queue(), read);
}

#pragma mark - ImageIO helpers

static UIImageOrientation HJImageOrientationFromEXIF(int exif) {
    switch (exif) {
        case 2: return UIImageOrientationUpMirrored;
        case 3: return UIImageOrientationDown;
        case 4: return UIImageOrientationDownMirrored;
        case 5: return UIImageOrientationLeftMirrored;
        case 6: return UIImageOrientationRight;
        case 7: return UIImageOrientationRightMirrored;
        case 8: return UIImageOrientationLeft;
        default: return UIImageOrientationUp;
    }
}

static BOOL HJImageHasAlpha(CGImageRef image) {
    CGImageAlphaInfo alpha = CGImageGetAlphaInfo(image);
    return !(alpha == kCGImageAlphaNone || alpha == kCGImageAlphaNoneSkipFirst || alpha == kCGImageAlphaNoneSkipLast);
}

/// Colour space for the decoded bitmap (+1 reference): the image's own one when it is a plain RGB space,
/// Display P3 for other wide gamut spaces (e.g. extended range), DeviceRGB otherwise.
static CGColorSpaceRef HJImageCreateDecodingColorSpace(CGImageRef image) {
    CGColorSpaceRef space = CGImageGetColorSpace(image);
    if (space && CGColorSpaceGetModel(space) == kCGColorSpaceModelRGB) {
        if (!CGColorSpaceUsesExtendedRange(space)) return CGColorSpaceRetain(space);
        if (CGColorSpaceIsWideGamutRGB(space)) {
            CGColorSpaceRef p3 = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
            if (p3) return p3;
        }
    }
    return CGColorSpaceCreateDeviceRGB();
}

/// Redraws the image into a GPU friendly bitmap, so the decoding happens here (off the main thread)
/// instead of at the first draw. Returns a +1 reference, or NULL on failure.
static CGImageRef HJImageCreateDecodedCopy(CGImageRef image) {
    size_t width = CGImageGetWidth(image);
    size_t height = CGImageGetHeight(image);
    if (width == 0 || height == 0) return NULL;
    
    CGBitmapInfo info = kCGBitmapByteOrder32Host;
    info |= (CGBitmapInfo)(HJImageHasAlpha(image) ? kCGImageAlphaPremultipliedFirst : kCGImageAlphaNoneSkipFirst);
    // Keep the image's own RGB colour space (Display P3 photos stay wide colour) instead of forcing DeviceRGB.
    CGColorSpaceRef space = HJImageCreateDecodingColorSpace(image);
    CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, 0, space, info);
    CGColorSpaceRelease(space);
    if (!context) {
        space = CGColorSpaceCreateDeviceRGB();
        context = CGBitmapContextCreate(NULL, width, height, 8, 0, space, info);
        CGColorSpaceRelease(space);
    }
    if (!context) return NULL;
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
    CGImageRef decoded = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    return decoded;
}

/// Decodes the first frame of any format ImageIO supports (JPEG, PNG, GIF, APNG, HEIC, WebP, ...).
/// `maxPixelSize` > 0 downsamples while decoding (the full size bitmap is never created); the EXIF
/// orientation is then applied to the pixels, so the result is `UIImageOrientationUp`.
static UIImage *HJImageDecodeFirstFrame(NSData *data, CGFloat scale, CGFloat maxPixelSize) {
    if (data.length == 0) return nil;
    
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return nil;
    
    UIImage *result = nil;
    if (CGImageSourceGetCount(source) > 0 && maxPixelSize > 0) {
        NSDictionary *options = @{(__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                                  (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
                                  (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
                                  (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(maxPixelSize)};
        CGImageRef thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
        if (thumbnail) {
            result = [UIImage imageWithCGImage:thumbnail scale:(scale > 0 ? scale : 1) orientation:UIImageOrientationUp];
            CGImageRelease(thumbnail);
        }
    } else if (CGImageSourceGetCount(source) > 0) {
        CGImageRef cgImage = CGImageSourceCreateImageAtIndex(source, 0, NULL);
        if (cgImage) {
            UIImageOrientation orientation = UIImageOrientationUp;
            CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
            if (props) {
                CFTypeRef value = CFDictionaryGetValue(props, kCGImagePropertyOrientation);
                int exif = 0;
                if (value && CFGetTypeID(value) == CFNumberGetTypeID()) {
                    CFNumberGetValue((CFNumberRef)value, kCFNumberIntType, &exif);
                }
                orientation = HJImageOrientationFromEXIF(exif);
                CFRelease(props);
            }
            CGImageRef decoded = HJImageCreateDecodedCopy(cgImage);
            result = [UIImage imageWithCGImage:(decoded ?: cgImage) scale:(scale > 0 ? scale : 1) orientation:orientation];
            if (decoded) CGImageRelease(decoded);
            CGImageRelease(cgImage);
        }
    }
    CFRelease(source);
    return result;
}

/// YES when every pixel is opaque (alpha 255), however the bitmap is flagged. UIGraphicsImageRenderer, for one, makes
/// images with an alpha channel unless told `opaque`. The alpha is drawn into an 8 bit alpha only bitmap
/// (width x height bytes) and read in full: exact, never YES for an image with one translucent pixel.
static BOOL HJImageIsFullyOpaque(CGImageRef image) {
    size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    if (width == 0 || height == 0) return NO;
    size_t bytesPerRow = (width + 7) & ~(size_t)7;
    uint8_t *alpha = calloc(bytesPerRow, height); // 0: anything not drawn reads as transparent
    if (!alpha) return NO;
    CGContextRef context = CGBitmapContextCreate(alpha, width, height, 8, bytesPerRow, NULL, (CGBitmapInfo)kCGImageAlphaOnly);
    BOOL opaque = NO;
    if (context) {
        CGContextSetBlendMode(context, kCGBlendModeCopy);
        CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
        opaque = YES;
        for (size_t y = 0; y < height && opaque; y++) {
            const uint8_t *row = alpha + y * bytesPerRow;
            size_t x = 0;
            for (; x + 8 <= width; x += 8) {
                uint64_t word;
                memcpy(&word, row + x, 8);
                if (word != UINT64_MAX) { opaque = NO; break; }
            }
            for (; opaque && x < width; x++) if (row[x] != 0xFF) opaque = NO;
        }
        CGContextRelease(context);
    }
    free(alpha);
    return opaque;
}

/// Best data representation of an image: the original bytes of an animated image when it exposes them
/// ( SDAnimatedImage provide `animatedImageData`), otherwise PNG when it has alpha, JPEG(0.9) if not.
/// `detectOpaque`: an image flagged with alpha whose pixels are all opaque is encoded as JPEG too.
static NSData *HJImageDataRepresentation(UIImage *image, BOOL detectOpaque) {
    if (!image) return nil;
    
    if ([image respondsToSelector:NSSelectorFromString(@"animatedImageData")]) {
        id value = [image valueForKey:@"animatedImageData"];
        if ([value isKindOfClass:[NSData class]] && [(NSData *)value length] > 0) {
            return value;
        }
    }
    
    UIImage *frame = image;
    if (!frame.CGImage && frame.images.count > 0) {
        frame = frame.images.firstObject; // UIImage.animatedImage: use its first frame
    }
    CGImageRef cgImage = frame.CGImage;
    if (!cgImage) return nil;
    BOOL alpha = HJImageHasAlpha(cgImage) && !(detectOpaque && HJImageIsFullyOpaque(cgImage));
    return alpha ? UIImagePNGRepresentation(frame) : UIImageJPEGRepresentation(frame, 0.9);
}

/// Use the key as file name only when it is safe; otherwise fall back to its SHA-256.
NSString *_HJCacheSafeBaseName(NSString *key) {
    NSUInteger length = [key lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    BOOL safe = key.length > 0 &&
                length <= 200 &&
                ![key hasPrefix:@"."] &&
                [key rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/\\:\0"]].location == NSNotFound;
    if (safe) return key;
    const char *str = key.UTF8String ?: "";
    unsigned char r[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(str, (CC_LONG)length, r);
    static const char table[] = "0123456789abcdef";
    char hex[CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        hex[i * 2] = table[r[i] >> 4];
        hex[i * 2 + 1] = table[r[i] & 0x0F];
    }
    return [[NSString alloc] initWithBytes:hex length:sizeof(hex) encoding:NSASCIIStringEncoding];
}

static NSString *HJImageFileNameForKey(NSString *key) {
    return [NSString stringWithFormat:@"%@.jpg", _HJCacheSafeBaseName(key)];
}

static NSData *HJImageUnarchiveData(NSData *data) {
    if (!data) return nil;
    id obj = [NSKeyedUnarchiver unarchivedObjectOfClass:[NSData class] fromData:data error:nil];
    return [obj isKindOfClass:[NSData class]] ? obj : nil;
}

/*
 Original image data
 -------------------
 `setImage:imageData:` with data of the image (ImageIO decodes it, at the image's pixel size: see
 HJImageDataMatchesImage) stores that data as the value (it is what a later get decodes),
 instead of encoding the image again and keeping a second copy of the data as extended data. The extended data is
 then this marker, so `getImageDataForKey:` knows the value is the original. Other data (not an image) is kept as
 before: the encoded image as the value, the data archived as extended data; entries of earlier versions too.
 An earlier version reading an entry written so decodes the image, but its getImageDataForKey: returns nil (the
 marker does not unarchive).
 */
static NSData *HJImageOriginalMarker(void) {
    static NSData *marker;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ marker = [@"HJImageCache.value-is-image-data.1" dataUsingEncoding:NSASCIIStringEncoding]; });
    return marker;
}

static inline uint32_t HJBigEndian32(const uint8_t *p) {
    return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3];
}

/// Whether a JPEG ends before its end marker. Data after that marker (padding, a second picture) is fine.
static BOOL HJJPEGIsTruncated(const uint8_t *bytes, size_t length) {
    size_t pos = 2;
    while (pos < length) {
        // the next marker; before it: the coded pixels after a start of scan, where an FF is followed by 00 or a restart
        const uint8_t *found = memchr(bytes + pos, 0xFF, length - pos);
        if (!found) return YES;
        pos = (size_t)(found - bytes) + 1;
        while (pos < length && bytes[pos] == 0xFF) pos++; // fill bytes
        if (pos >= length) return YES;
        uint8_t marker = bytes[pos++];
        if (marker == 0xD9) return NO;
        if (marker <= 0x01 || (marker >= 0xD0 && marker <= 0xD8)) continue; // these have no length
        if (length - pos < 2) return YES;
        size_t size = (size_t)bytes[pos] << 8 | bytes[pos + 1];
        if (size < 2) return NO; // not understood
        if (size > length - pos) return YES;
        pos += size; // a thumbnail in the metadata has an end marker too: skipped with it
        // In the coded pixels these two bytes are always the end marker: saves going through all of them.
        if (marker == 0xDA && length - pos >= 2 && bytes[length - 2] == 0xFF && bytes[length - 1] == 0xD9) return NO;
    }
    return YES;
}

/// Whether a PNG (or APNG) ends before its IEND chunk.
static BOOL HJPNGIsTruncated(const uint8_t *bytes, size_t length) {
    for (size_t pos = 8;;) {
        if (length - pos < 8) return YES;
        size_t size = HJBigEndian32(bytes + pos);
        if (memcmp(bytes + pos + 4, "IEND", 4) == 0 || size > INT32_MAX) return NO; // at the end, or not understood
        if (length - pos < size + 12) return YES;
        pos += size + 12;
    }
}

/// Whether a GIF ends within a block. One that only lacks its trailer is not: some encoders leave it out.
static BOOL HJGIFIsTruncated(const uint8_t *bytes, size_t length) {
    if (length < 13) return YES;
    size_t pos = 13;
    if (bytes[10] & 0x80) pos += (size_t)3 << ((bytes[10] & 7) + 1); // global colors
    while (pos < length) {
        uint8_t block = bytes[pos];
        if (block == 0x21) { // extension
            pos += 2;
        } else if (block == 0x2C) { // image: descriptor, colors, code size
            if (length - pos < 10) return YES;
            uint8_t flags = bytes[pos + 9];
            pos += 11;
            if (flags & 0x80) pos += (size_t)3 << ((flags & 7) + 1);
        } else {
            return NO; // the trailer, or not understood
        }
        uint8_t size;
        do { // the data, in pieces; an empty one ends it
            if (pos >= length) return YES;
            size = bytes[pos];
            pos += (size_t)size + 1;
        } while (size);
    }
    return pos > length;
}

/// Whether the last box of an ISO media file (HEIC, AVIF) is longer than what is there.
static BOOL HJISOMediaIsTruncated(const uint8_t *bytes, size_t length) {
    size_t pos = 0;
    while (length - pos >= 8) {
        uint64_t size = HJBigEndian32(bytes + pos);
        for (int i = 4; i < 8; i++) if (bytes[pos + i] < 0x20 || bytes[pos + i] > 0x7E) return NO; // no box: something appended
        if (size == 1) {
            if (length - pos < 16) return YES;
            size = (uint64_t)HJBigEndian32(bytes + pos + 8) << 32 | HJBigEndian32(bytes + pos + 12);
        }
        if (size < 8) return NO; // 0: up to the end of the file; else not understood
        if (size > length - pos) return YES;
        pos += (size_t)size;
    }
    return NO;
}

/// Whether encoded image data ends too early, as its own structure tells. ImageIO decodes such data without an error (the
/// missing part is grey), and its status does not tell. NO for formats that are not checked: TIFF, BMP...
static BOOL HJImageDataIsTruncated(NSData *data) {
    const uint8_t *bytes = data.bytes;
    size_t length = data.length;
    if (length < 12) return NO; // ImageIO tells
    if (bytes[0] == 0xFF && bytes[1] == 0xD8) return HJJPEGIsTruncated(bytes, length);
    if (memcmp(bytes, "\x89PNG\r\n\x1a\n", 8) == 0) return HJPNGIsTruncated(bytes, length);
    if (memcmp(bytes, "GIF8", 4) == 0) return HJGIFIsTruncated(bytes, length);
    if (memcmp(bytes, "RIFF", 4) == 0 && memcmp(bytes + 8, "WEBP", 4) == 0) {
        uint64_t size = (uint32_t)bytes[4] | (uint32_t)bytes[5] << 8 | (uint32_t)bytes[6] << 16 | (uint32_t)bytes[7] << 24;
        return size + 8 > length;
    }
    if (memcmp(bytes + 4, "ftyp", 4) == 0) return HJISOMediaIsTruncated(bytes, length);
    return NO;
}

/// `data` is stored for `image` only when it is the same picture as far as a get can tell: ImageIO decodes it (a small
/// decode of the pixels themselves) at the image's pixel size (either way round: EXIF orientation), and it is not
/// truncated. Otherwise the image is encoded, as before.
static BOOL HJImageDataMatchesImage(NSData *data, UIImage *image) {
    CGImageRef cgImage = image.CGImage;
    if (data.length == 0 || !cgImage) return NO;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return NO;
    BOOL ok = NO;
    if (CGImageSourceGetType(source) && CGImageSourceGetCount(source) > 0) {
        NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
        NSUInteger w = [props[(__bridge NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue];
        NSUInteger h = [props[(__bridge NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue];
        size_t iw = CGImageGetWidth(cgImage), ih = CGImageGetHeight(cgImage);
        if (((w == iw && h == ih) || (w == ih && h == iw)) && !HJImageDataIsTruncated(data)) {
            NSDictionary *options = @{(__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
                                      (__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES,
                                      (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @32};
            CGImageRef probe = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
            ok = probe != NULL;
            if (probe) CGImageRelease(probe);
        }
    }
    CFRelease(source);
    return ok;
}

/// The archive HJImageUnarchiveData reads (the format of earlier versions).
static NSData *HJImageArchiveData(NSData *data) {
    if (!data) return nil;
    return [NSKeyedArchiver archivedDataWithRootObject:data requiringSecureCoding:NO error:nil];
}

#pragma mark - Shared with HJResourceCache (declared there, not public)

void _HJImageCodecPrepare(void) {
    HJImageCacheScreenScaleOnMainThread();
}

UIImage *_HJImageCodecDecode(NSData *data, CGFloat maxPixelSize) {
    return HJImageDecodeFirstFrame(data, HJImageScreenScale(), maxPixelSize);
}

NSData *_HJImageCodecEncode(UIImage *image, BOOL detectOpaque) {
    return HJImageDataRepresentation(image, detectOpaque);
}

static NSUInteger HJBitmapCost(CGImageRef cgImage) {
    return cgImage ? CGImageGetBytesPerRow(cgImage) * CGImageGetHeight(cgImage) : 0;
}

/// Bytes of the bitmaps, of all frames of an animated image. A frame that is there several times (to be shown longer)
/// counts once.
NSUInteger _HJImageCodecCost(UIImage *image) {
    NSArray<UIImage *> *frames = image.images;
    NSUInteger cost = 0;
    if (frames.count > 1) {
        NSMutableSet *bitmaps = [NSMutableSet setWithCapacity:frames.count];
        for (UIImage *frame in frames) {
            CGImageRef cgImage = frame.CGImage;
            if (!cgImage) continue;
            NSValue *bitmap = [NSValue valueWithPointer:cgImage];
            if ([bitmaps containsObject:bitmap]) continue;
            [bitmaps addObject:bitmap];
            cost += HJBitmapCost(cgImage);
        }
    }
    if (cost == 0) cost = HJBitmapCost(image.CGImage);
    return cost ?: 1;
}

/// Implemented in HJImageCache.m: keeps a disk read from putting an image in memory over a write that overlapped it.
@interface _HJMemoryFillGuard : NSObject
- (instancetype)initWithMemoryCache:(HJMemoryCache *)memoryCache;
/// HJMemoryCache's _followChanges:. Only then it is told of the writes.
- (void)followChanges:(nullable id)changes;
- (uint64_t)snapshotForKey:(NSString *)key valid:(BOOL *)valid;
- (void)fillObject:(id)object forKey:(NSString *)key cost:(NSUInteger)cost snapshot:(uint64_t)snapshot;
/// A write that also changes the disk: begun before memory is changed.
- (void)beginWriteForKey:(NSString *)key;
- (void)endWriteForKey:(NSString *)key;
/// A write that is only `change` (a memory change): one critical section instead of a begin and an end.
/// `change` runs under a lock: what it takes out of memory must be released by the caller, afterwards.
- (void)writeKey:(NSString *)key change:(void (^NS_NOESCAPE)(void))change;
- (void)beginWriteAll;
- (void)beginWriteAllKeepingLocks;
- (void)unlockAll;
- (void)endWriteAll;
@end

@interface HJMemoryCache ()
/// See HJMemoryCache+Private.h.
- (void)_setObject:(nullable id)object forKey:(id)key cost:(NSUInteger)cost writeToken:(nullable NSObject *)token
      releaseAfter:(dispatch_block_t _Nullable __strong * _Nullable)release;
- (void)_setObject:(nullable id)object forKey:(id)key extendedData:(nullable NSData *)extendedData cost:(NSUInteger)cost
           version:(nullable const uint32_t *)version writeToken:(nullable NSObject *)token
      releaseAfter:(dispatch_block_t _Nullable __strong * _Nullable)release;
- (nullable dispatch_block_t)_detachAllForRelease;
- (void)_followChanges:(nullable id)changes;
- (uint32_t)_versionOfKey:(NSString *)key;
- (void)_beginWriteOfKey:(NSString *)key;
- (void)_endWriteOfKey:(NSString *)key;
- (uint64_t)_serialForKey:(id)key;
- (void)_removeObjectForKey:(id)key serial:(uint64_t)serial;
@end

#pragma mark - Memory fill guard

/*
 Memory fill after a disk read
 -----------------------------
 A get that misses memory reads the disk, decodes, then puts the image in memory. A write of the key (memory set,
 disk write, removal, removeAll) that overlaps the read must not be undone by that fill: the old image would stay in
 memory over the new one, or over a removal, and hide the disk. As in HJCommonCache, keys are spread over stripes,
 each with a generation and a count of writes in progress. A write bumps the generation and counts itself when it
 starts, and bumps it again when it ends (for a disk write: once the disk has changed or the write was dropped). The
 read takes a snapshot before the disk read; the fill happens, under the stripe lock, only if no write was in
 progress at the snapshot, the generation has not moved and the key is not in memory. No lock is held while reading,
 decoding or calling back, nor while an image taken out of memory is released: its dealloc may run user code that
 writes the cache (HJMemoryCache's releaseAsynchronously off). A fill that is skipped only costs a later disk read.
 A snapshot is the generation (its low half) and the version of the key, which memory keeps with the image: with several
 processes, one that another process replaces is not found any more (see "Several processes" in HJMemoryCache.m).
 */
enum : NSUInteger { kHJFillStripeCount = 64 }; // a power of 2; an integer constant expression: sizes _stripes

typedef struct {
    os_unfair_lock lock;
    uint64_t generation;
    uint32_t writers;
} HJFillStripe;

@implementation _HJMemoryFillGuard {
    HJFillStripe _stripes[kHJFillStripeCount];
    HJMemoryCache *_memoryCache;
    atomic_bool _followsChanges;
}

- (void)followChanges:(id)changes {
    [_memoryCache _followChanges:changes];
    atomic_store(&_followsChanges, true);
}

- (instancetype)initWithMemoryCache:(HJMemoryCache *)memoryCache {
    self = [super init];
    _memoryCache = memoryCache;
    for (NSUInteger i = 0; i < kHJFillStripeCount; i++) {
        _stripes[i] = (HJFillStripe){ .lock = OS_UNFAIR_LOCK_INIT, .generation = 0, .writers = 0 };
    }
    return self;
}

- (HJFillStripe *)_stripeForKey:(NSString *)key {
    return &_stripes[key.hash & (kHJFillStripeCount - 1)];
}

- (uint64_t)snapshotForKey:(NSString *)key valid:(BOOL *)valid {
    HJFillStripe *stripe = [self _stripeForKey:key];
    uint32_t version = atomic_load_explicit(&_followsChanges, memory_order_relaxed) ? [_memoryCache _versionOfKey:key] : 0;
    os_unfair_lock_lock(&stripe->lock);
    uint64_t generation = stripe->generation << 32 | version;
    *valid = stripe->writers == 0;
    os_unfair_lock_unlock(&stripe->lock);
    return generation;
}

- (void)fillObject:(id)object forKey:(NSString *)key cost:(NSUInteger)cost snapshot:(uint64_t)snapshot {
    HJFillStripe *stripe = [self _stripeForKey:key];
    dispatch_block_t release = nil;
    os_unfair_lock_lock(&stripe->lock);
    // writers == 0 follows: a write that started since the snapshot moved the generation
    uint32_t version = (uint32_t)snapshot;
    if ((stripe->generation << 32 | version) == snapshot && ![_memoryCache containsObjectForKey:key]) {
        [_memoryCache _setObject:object forKey:key extendedData:nil cost:cost version:&version writeToken:nil releaseAfter:&release];
    }
    os_unfair_lock_unlock(&stripe->lock);
    if (release) release(); // evicted by the limits
}

- (void)beginWriteForKey:(NSString *)key {
    HJFillStripe *stripe = [self _stripeForKey:key];
    os_unfair_lock_lock(&stripe->lock);
    stripe->generation++;
    stripe->writers++;
    if (atomic_load_explicit(&_followsChanges, memory_order_relaxed)) [_memoryCache _beginWriteOfKey:key];
    os_unfair_lock_unlock(&stripe->lock);
}

- (void)endWriteForKey:(NSString *)key {
    HJFillStripe *stripe = [self _stripeForKey:key];
    os_unfair_lock_lock(&stripe->lock);
    stripe->generation++;
    stripe->writers--;
    if (atomic_load_explicit(&_followsChanges, memory_order_relaxed)) [_memoryCache _endWriteOfKey:key];
    os_unfair_lock_unlock(&stripe->lock);
}

- (void)writeKey:(NSString *)key change:(void (^NS_NOESCAPE)(void))change {
    HJFillStripe *stripe = [self _stripeForKey:key];
    os_unfair_lock_lock(&stripe->lock);
    stripe->generation++; // a fill checked before this ran before the change, which then replaces it
    change();
    os_unfair_lock_unlock(&stripe->lock);
}

- (void)beginWriteAll {
    [self beginWriteAllKeepingLocks];
    [self unlockAll];
}

- (void)beginWriteAllKeepingLocks {
    for (NSUInteger i = 0; i < kHJFillStripeCount; i++) {
        os_unfair_lock_lock(&_stripes[i].lock);
        _stripes[i].generation++;
        _stripes[i].writers++;
    }
}

- (void)unlockAll {
    for (NSUInteger i = kHJFillStripeCount; i > 0; i--) {
        os_unfair_lock_unlock(&_stripes[i - 1].lock);
    }
}

- (void)endWriteAll {
    for (NSUInteger i = 0; i < kHJFillStripeCount; i++) {
        os_unfair_lock_lock(&_stripes[i].lock);
        _stripes[i].generation++;
        _stripes[i].writers--;
        os_unfair_lock_unlock(&_stripes[i].lock);
    }
}

@end

/*
 Codec queue
 -----------
 Decoding and encoding run on one operation queue shared by HJImageCache and HJResourceCache, with one operation per
 active core. A decode of a 12MP photo peaks at ~90MB: on a global queue, a screen of async gets started as many
 threads as there were requests (GCD adds threads while others block on the disk), each with its own bitmap.
 Nothing on this queue waits for another of its operations, and no caller code runs on it (completion blocks are
 dispatched to the main queue or to a global queue), so the bound cannot deadlock.
 */
NSOperationQueue *_HJImageCodecQueue(void) {
    static NSOperationQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = [NSOperationQueue new];
        queue.name = @"com.hj.cache.image.codec";
        queue.maxConcurrentOperationCount = MAX(2, (NSInteger)[NSProcessInfo processInfo].activeProcessorCount);
        queue.qualityOfService = NSQualityOfServiceUserInitiated;
    });
    return queue;
}

void _HJImageCodecAsync(dispatch_block_t block) {
    [_HJImageCodecQueue() addOperationWithBlock:block];
}

/// Implemented in HJImageCache.m: async reads of one key asked while one is running share its result.
@interface _HJImageReadCoalescer : NSObject
- (void)readKey:(NSString *)key variant:(NSUInteger)variant guard:(_HJMemoryFillGuard *)guard
           read:(UIImage * _Nullable (^)(void))read completion:(void (^)(UIImage * _Nullable image))completion;
@end

#pragma mark - Read coalescing

/*
 Async reads of one key
 ----------------------
 A list showing one image in many cells asks for it many times at once: each get used to read and decode it. An
 async read now registers itself per key (with the variant, e.g. the cache type asked for, and the fill guard's
 generation of the key's stripe when it was asked). A read asked while a registered one is running joins it when
 the variant is the same and no write of the stripe started since the registered read was asked (same generation,
 none in progress): the running read starts its own read of the disk after that, so it sees at least what the
 joiner would. Otherwise the read runs on its own (and replaces the registration, if any). The joined callbacks are
 taken under the lock when the read ends, after which no one can join it.
 */
@interface _HJPendingImageRead : NSObject {
@public
    NSUInteger variant;
    uint64_t generation;
    NSMutableArray<void (^)(UIImage *)> *callbacks;
}
@end
@implementation _HJPendingImageRead
@end

@implementation _HJImageReadCoalescer {
    os_unfair_lock _lock;
    NSMutableDictionary<NSString *, _HJPendingImageRead *> *_pending;
}

- (instancetype)init {
    self = [super init];
    _lock = OS_UNFAIR_LOCK_INIT;
    _pending = [NSMutableDictionary new];
    return self;
}

- (void)readKey:(NSString *)key variant:(NSUInteger)variant guard:(_HJMemoryFillGuard *)guard
           read:(UIImage * (^)(void))read completion:(void (^)(UIImage *))completion {
    key = [key copy];
    BOOL valid = NO;
    uint64_t generation = [guard snapshotForKey:key valid:&valid];
    os_unfair_lock_lock(&_lock);
    _HJPendingImageRead *running = _pending[key];
    if (valid && running && running->variant == variant && running->generation == generation) {
        [running->callbacks addObject:completion];
        os_unfair_lock_unlock(&_lock);
        return;
    }
    _HJPendingImageRead *mine = [_HJPendingImageRead new];
    mine->variant = variant;
    mine->generation = generation;
    mine->callbacks = [NSMutableArray arrayWithObject:completion];
    if (valid) _pending[key] = mine; // a write in progress: nobody may join this one
    os_unfair_lock_unlock(&_lock);

    _HJImageCodecAsync(^{
        UIImage *image = read();
        os_unfair_lock_lock(&self->_lock);
        if (self->_pending[key] == mine) [self->_pending removeObjectForKey:key];
        NSArray<void (^)(UIImage *)> *callbacks = [mine->callbacks copy];
        os_unfair_lock_unlock(&self->_lock);
        dispatch_async(dispatch_get_main_queue(), ^{
            for (void (^callback)(UIImage *) in callbacks) callback(image);
        });
    });
}

@end

/// Caller code (completion blocks of writes) does not run on the codec queue.
static inline void HJImageCacheCallBack(void (^block)(BOOL stored), BOOL stored) {
    if (block) dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{ block(stored); });
}

/// Implemented in HJDiskCache.m: order of writes that change the disk later (see "Write order" there).
@interface _HJDiskWriteTicket : NSObject
@end
@interface _HJDiskWriteOrder : NSObject
- (_HJDiskWriteTicket *)beginWriteForKey:(NSString *)key;
- (void)endWrite:(_HJDiskWriteTicket *)ticket change:(nullable BOOL (^)(void))change;
- (void)removeAllWithPrepare:(nullable void (^)(void))prepare change:(nullable void (^)(void))change;
@end

@interface HJDiskCache ()
/// Implemented in HJDiskCache.m (see "Wrappers of one path"): 1 claimed, 0 already this format, -1 refused.
- (int)_claimFormat:(int)format fileNameBlock:(nullable NSString *(^)(NSString *key))fileNameBlock;
/// Implemented in HJDiskCache.m: the live wrapper of the directory, `wrapper` if there is none, nil if of another class.
- (nullable id)_sharedWrapper:(id)wrapper kind:(Class)kind;
/// Implemented in HJDiskCache.m: the stored value and extended data, without unarchiving.
- (nullable HJKVStorageItem *)_itemForKey:(NSString *)key;
/// Implemented in HJDiskCache.m: for HJMemoryCache's _followChanges:.
- (nullable id)_keyChanges;
/// Implemented in HJDiskCache.m: stores `value` as is, in a file named `filename` when it is stored as a file.
- (BOOL)_setValue:(NSData *)value filename:(nullable NSString *)filename extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
/// Implemented in HJDiskCache.m: shared by every wrapper of the path.
- (_HJDiskWriteOrder *)_writeOrder;
/// Implemented in HJDiskCache.m: the data file of an entry, nil when it is stored inline or absent.
- (nullable NSString *)_dataFilePathForKey:(NSString *)key;
/// Implemented in HJDiskCache.m: stored size of an entry (file or inline), 0 when absent.
- (unsigned long long)_storedSizeForKey:(NSString *)key;
/// Implemented in HJDiskCache.m: reads only the extended data of an entry.
- (nullable NSData *)_extendedDataForKey:(NSString *)key;
@end

@interface HJImageCache () {
    _HJMemoryFillGuard *_fillGuard;        // see "Memory fill after a disk read"
    _HJImageReadCoalescer *_readCoalescer; // see "Async reads of one key"
}
@property (nullable, copy) NSString *path;

- (NSUInteger)imageCost:(UIImage *)image;
- (UIImage *)imageFromData:(NSData *)data;
@end


@implementation HJImageCache

#pragma mark - Initializer

- (instancetype)init {
    @throw [NSException exceptionWithName:@"HJImageCache init error"
                                   reason:@"HJImageCache must be initialized with a path. Use 'initWithPath:' instead."
                                 userInfo:nil];
    return [self initWithPath:@""];
}

// Both initializers are designated, and none calls the other: a Swift subclass that overrides only the older one has a
// stub for the other that traps.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-designated-initializers"
- (instancetype)initWithPath:(NSString *)path {
    return [self _initWithPath:path multiProcess:NO];
}

- (instancetype)initWithPath:(NSString *)path multiProcess:(BOOL)multiProcess {
    return [self _initWithPath:path multiProcess:multiProcess];
}

- (instancetype)_initWithPath:(NSString *)path multiProcess:(BOOL)multiProcess {
    if (path.length == 0) return nil;
    NSString *name = [path lastPathComponent];
    
    HJMemoryCache *memoryCache = [HJMemoryCache new];
    memoryCache.name = name;
    memoryCache.shouldRemoveAllObjectsOnMemoryWarning = YES;
    memoryCache.shouldRemoveAllObjectsWhenEnteringBackground = YES;
    memoryCache.countLimit = NSUIntegerMax;
    // decoded bitmaps (width x height x 4): bounded like HJResourceCache's, not only by memory warnings
    memoryCache.costLimit = (NSUInteger)MIN([NSProcessInfo processInfo].physicalMemory / 8, 256ULL * 1024 * 1024);
    memoryCache.ageLimit = 12 * 60 * 60;
    
    HJDiskCache *diskCache = [[HJDiskCache alloc] initWithPath:path storageType:HJKVStorageTypeMixed inlineThreshold:20 * 1024 multiProcess:multiProcess];
    if (!diskCache) return nil;
    // raw image data; refused when the path holds HJCommonCache's archived objects (see HJDiskCache.m)
    if ([diskCache _claimFormat:2 fileNameBlock:^NSString *(NSString *key) { return HJImageFileNameForKey(key); }] < 0) return nil;
    
    self = [super init];
    HJImageCacheScreenScaleOnMainThread();
    _memoryCache = memoryCache;
    _diskCache = diskCache;
    _fillGuard = [[_HJMemoryFillGuard alloc] initWithMemoryCache:memoryCache];
    if (diskCache.multiProcess) [_fillGuard followChanges:[diskCache _keyChanges]];
    _readCoalescer = [_HJImageReadCoalescer new];
    _path = [path copy];
    HJImageCache *shared = [diskCache _sharedWrapper:self kind:[HJImageCache class]];
    if (shared != self) return shared;
    if (!diskCache.name) diskCache.name = name;
    return self;
}
#pragma clang diagnostic pop

#pragma mark - Image Access Methods

- (void)setImage:(UIImage *)image forKey:(NSString *)key {
    [self setImage:image imageData:nil forKey:key withType:HJCachesTypeAll withBlock:nil];
}

- (void)setImage:(UIImage *)image imageData:(NSData *)imageData forKey:(NSString *)key withType:(HJCachesType)type withBlock:(nullable void(^)(void))block {
    [self setImage:image imageData:imageData forKey:key withType:type completion:block ? ^(BOOL stored) { block(); } : nil];
}

- (void)setImage:(UIImage *)image imageData:(NSData *)imageData forKey:(NSString *)key withType:(HJCachesType)type
      completion:(nullable void(^)(BOOL stored))completion {
    key = [key copy];
    if (!key || image == nil || (type & (HJCachesTypeMemory | HJCachesTypeDisk)) == 0) {
        HJImageCacheCallBack(completion, NO);
        return;
    }
    imageData = [imageData copy]; // used later, on the codec queue
    
    _HJMemoryFillGuard *guard = _fillGuard;
    // The turn on disk is taken now, the disk is changed once encoded (concurrently with other writes): a later write
    // or removal of the key wins even if this one is still encoding (see "Write order" in HJDiskCache.m).
    HJDiskCache *diskCache = self.diskCache;
    _HJDiskWriteOrder *order = (type & HJCachesTypeDisk) ? [diskCache _writeOrder] : nil;
    __block _HJDiskWriteTicket *ticket = nil;
    __block dispatch_block_t release = nil; // the image replaced in memory
    HJMemoryCache *memoryCache = self.memoryCache;
    __block uint64_t replaced = 0; // for the disk alone: identifies the image in memory now, outdated once this one is stored
    if (type & HJCachesTypeDisk) [guard beginWriteForKey:key]; // until the disk has changed: a get meanwhile does not fill memory
    if (type & HJCachesTypeMemory) { // add to memory cache (synchronously: it is cheap, and an immediate get must hit)
        NSUInteger cost = [self imageCost:image];
        [guard writeKey:key change:^{
            ticket = [order beginWriteForKey:key]; // with the memory change: both follow the same order
            [memoryCache _setObject:image forKey:key cost:cost writeToken:nil releaseAfter:&release];
        }];
    } else {
        [guard writeKey:key change:^{
            ticket = [order beginWriteForKey:key];
            replaced = [memoryCache _serialForKey:key];
        }];
    }
    if (!(type & HJCachesTypeDisk)) {
        if (release) release();
        HJImageCacheCallBack(completion, YES);
        return;
    }
    
    if (type & HJCachesTypeDisk) { // add to disk cache
        BOOL detectOpaque = self.detectsOpaqueImages;
        _HJImageCodecAsync(^{
            (void)self; // the cache stays alive until the image is on disk: it may be opened again meanwhile
            // see "Original image data"
            NSData *data = nil, *extendedData = nil;
            if (HJImageDataMatchesImage(imageData, image)) {
                data = imageData;
                extendedData = HJImageOriginalMarker();
            } else {
                data = HJImageDataRepresentation(image, detectOpaque);
                if (data && imageData.length) extendedData = HJImageArchiveData(imageData);
            }
            // YES unless the change ran and failed: one skipped because a later write replaced it is not a failure
            __block BOOL ok = data != nil, stored = NO;
            // Not encodable: nothing changes. The image stored under the key, or an earlier write still encoding, is kept.
            [order endWrite:ticket change:!data ? nil : ^BOOL{
                // the bytes as is, named after the key; not through the shared instance's blocks
                ok = [diskCache _setValue:data filename:HJImageFileNameForKey(key) extendedData:extendedData forKey:key];
                return stored = ok;
            }];
            if (stored) [memoryCache _removeObjectForKey:key serial:replaced]; // one put there since is newer, and stays
            [guard endWriteForKey:key];
            HJImageCacheCallBack(completion, ok);
        });
        if (release) release(); // last: its dealloc may write the key again, which then is the later write
    }
}

- (void)setImageWithPath:(nullable NSString *)path
               imageData:(nullable NSData *)imageData
                  forKey:(NSString *)key
                withType:(HJCachesType)type
               withBlock:(nullable void(^)(void))block {
    [self setImageWithPath:path imageData:imageData forKey:key withType:type completion:block ? ^(BOOL stored) { block(); } : nil];
}

- (void)setImageWithPath:(nullable NSString *)path
               imageData:(nullable NSData *)imageData
                  forKey:(NSString *)key
                withType:(HJCachesType)type
              completion:(nullable void(^)(BOOL stored))completion {
    UIImage *image = key && path ? [UIImage imageWithContentsOfFile:path] : nil;
    [self setImage:image imageData:imageData forKey:key withType:type completion:completion];
}

- (void)removeAllImages {
    HJMemoryCache *memoryCache = _memoryCache;
    HJDiskCache *diskCache = _diskCache;
    _HJDiskWriteOrder *order = [diskCache _writeOrder];
    _HJMemoryFillGuard *guard = _fillGuard;
    __block dispatch_block_t release = nil;
    // Exclude writeKey:change: across both the epoch change and memory detach.
    // The stripes are locked after the wait for disk writes in flight, and unlocked before the wipe: a set on the main
    // thread waits for neither. New tickets can be issued during disk I/O, but their writes wait for the wipe.
    [order removeAllWithPrepare:^{ [guard beginWriteAllKeepingLocks]; } change:^{
        release = [memoryCache _detachAllForRelease];
        [guard unlockAll];
        [diskCache removeAllObjects];
    }];
    [guard endWriteAll];
    if (release) release(); // last: a dealloc may write the cache, which then is after this
}

- (void)removeImageForKey:(NSString *)key {
    [self removeImageForKey:key withType:HJCachesTypeAll];
}

- (void)removeImageForKey:(NSString *)key withType:(HJCachesType)type {
    if (!key) return;
    [_fillGuard beginWriteForKey:key];
    HJMemoryCache *memoryCache = _memoryCache;
    HJDiskCache *diskCache = _diskCache;
    // in turn: a write asked for earlier and still encoding does not land after this removal
    _HJDiskWriteOrder *order = (type & HJCachesTypeDisk) ? [diskCache _writeOrder] : nil;
    __block _HJDiskWriteTicket *ticket = nil;
    __block dispatch_block_t release = nil;
    [_fillGuard writeKey:key change:^{
        ticket = [order beginWriteForKey:key];
        if (type & HJCachesTypeMemory) [memoryCache _setObject:nil forKey:key cost:0 writeToken:nil releaseAfter:&release];
    }];
    [order endWrite:ticket change:^BOOL{ [diskCache removeObjectForKey:key]; return YES; }];
    [_fillGuard endWriteForKey:key];
    if (release) release(); // last, as in setImage:
}

- (BOOL)containsImageForKey:(NSString *)key {
    return [self containsImageForKey:key withType:HJCachesTypeAll];
}

- (BOOL)containsImageForKey:(NSString *)key withType:(HJCachesType)type {
    if (type & HJCachesTypeMemory) {
        if ([_memoryCache containsObjectForKey:key]) return YES;
    }
    if (type & HJCachesTypeDisk) {
        if ([_diskCache containsObjectForKey:key]) return YES;
    }
    return NO;
}

- (UIImage *)getImageForKey:(NSString *)key {
    return [self getImageForKey:key withType:HJCachesTypeAll];
}

- (UIImage *)getImageForKey:(NSString *)key withType:(HJCachesType)type {
    if (!key) return nil;
    
    if (type & HJCachesTypeMemory) {
        UIImage *image = [_memoryCache objectForKey:key];
        if (image) return image;
    }
    
    if (type & HJCachesTypeDisk) {
        // snapshot before the disk read: the fill below is skipped if a write of the key overlapped the read
        BOOL valid = NO;
        uint64_t snapshot = [_fillGuard snapshotForKey:key valid:&valid];
        NSData *data = [_diskCache _itemForKey:key].value;
        UIImage *image = [self imageFromData:data];
        if (image && valid && (type & HJCachesTypeMemory)) {
            [_fillGuard fillObject:image forKey:key cost:[self imageCost:image] snapshot:snapshot];
        }
        return image;
    }
    return nil;
}

- (void)getImageForKey:(NSString *)key withType:(HJCachesType)type withBlock:(void (^)(UIImage *image, HJCachesType type))block {
    key = [key copy];
    if (!block) return;
    
    if (!key) {
        dispatch_async(dispatch_get_main_queue(), ^{ block(nil, type); });
        return;
    }
    // the cache is kept alive until the read is done, as before
    [_readCoalescer readKey:key variant:type guard:_fillGuard read:^UIImage *{
        return [self getImageForKey:key withType:type];
    } completion:^(UIImage *image) {
        block(image, type);
    }];
}

- (NSData *)getImageDataForKey:(NSString *)key {
    if (!key) return nil;
    
    // The extended data says where the data is (see "Original image data"): in it (archived, read without the
    // possibly large image file), or the value itself.
    NSData *extendedData = [_diskCache _extendedDataForKey:key];
    if (![extendedData isEqualToData:HJImageOriginalMarker()]) return HJImageUnarchiveData(extendedData);
    HJKVStorageItem *item = [_diskCache _itemForKey:key]; // value and extended data of one version of the entry
    return [item.extendedData isEqualToData:HJImageOriginalMarker()] ? item.value : HJImageUnarchiveData(item.extendedData);
}

- (void)getImageDataForKey:(NSString *)key withBlock:(void (^)(NSData *imageData))block {
    key = [key copy];
    if (!block) return;
    if (!key) {
        dispatch_async(dispatch_get_main_queue(), ^{
            block(nil);
        });
        return;
    }
    
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSData *data = [self getImageDataForKey:key];
        dispatch_async(dispatch_get_main_queue(), ^{
            block(data);
        });
    });
}

- (NSString *)getPathForKey:(NSString *)key {
    if (!key) return nil;
    
    // Small values (up to the inline threshold) live in the database and have no file:
    // only a file that holds the cached value is returned.
    return [_diskCache _dataFilePathForKey:key];
}

- (NSString *)getFileNameForKey:(NSString *)key {
    if (!key) return nil;
    
    return HJImageFileNameForKey(key);
}

- (unsigned long long)getFileSizeForKey:(NSString *)key {
    if (!key) return 0;
    // also right for values stored inline in the database
    return [_diskCache _storedSizeForKey:key];
}

#pragma mark - Private

- (NSUInteger)imageCost:(UIImage *)image {
    return _HJImageCodecCost(image);
}

- (UIImage *)imageFromData:(NSData *)data {
    return HJImageDecodeFirstFrame(data, HJImageScreenScale(), self.maxPixelSize);
}

@end

