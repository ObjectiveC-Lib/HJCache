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
        if (@available(iOS 12.0, tvOS 12.0, *)) {
            if (!CGColorSpaceUsesExtendedRange(space)) return CGColorSpaceRetain(space);
            if (CGColorSpaceIsWideGamutRGB(space)) {
                CGColorSpaceRef p3 = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
                if (p3) return p3;
            }
        } else {
            return CGColorSpaceRetain(space);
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

/// Decodes the first frame of any format ImageIO supports (JPEG, PNG, GIF, APNG, HEIC, WebP on iOS 14+, ...).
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
static NSString *HJImageSafeBaseName(NSString *key) {
    BOOL safe = key.length > 0 &&
                [key lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= 200 &&
                ![key hasPrefix:@"."] &&
                [key rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/\\:"]].location == NSNotFound;
    if (safe) return key;
    const char *str = key.UTF8String ?: "";
    unsigned char r[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(str, (CC_LONG)strlen(str), r);
    static const char table[] = "0123456789abcdef";
    char hex[CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        hex[i * 2] = table[r[i] >> 4];
        hex[i * 2 + 1] = table[r[i] & 0x0F];
    }
    return [[NSString alloc] initWithBytes:hex length:sizeof(hex) encoding:NSASCIIStringEncoding];
}

static NSString *HJImageFileNameForKey(NSString *key) {
    return [NSString stringWithFormat:@"%@.jpg", HJImageSafeBaseName(key)];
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

/// `data` is stored for `image` only when it is the same picture as far as a get can tell: ImageIO decodes it
/// (a small decode of the pixels themselves, so truncated data is refused; the status of ImageIO does not tell)
/// at the image's pixel size (either way round: EXIF orientation). Otherwise the image is encoded, as before.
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
        if ((w == iw && h == ih) || (w == ih && h == iw)) {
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

NSUInteger _HJImageCodecCost(UIImage *image) {
    CGImageRef cgImage = image.CGImage;
    if (!cgImage) return 1;
    NSUInteger cost = CGImageGetBytesPerRow(cgImage) * CGImageGetHeight(cgImage);
    return cost ?: 1;
}

/// Implemented in HJImageCache.m: keeps a disk read from putting an image in memory over a write that overlapped it.
@interface _HJMemoryFillGuard : NSObject
- (uint64_t)snapshotForKey:(NSString *)key valid:(BOOL *)valid;
- (void)fillObject:(id)object forKey:(NSString *)key cost:(NSUInteger)cost snapshot:(uint64_t)snapshot
     inMemoryCache:(HJMemoryCache *)memoryCache;
- (void)beginWriteForKey:(NSString *)key;
- (void)endWriteForKey:(NSString *)key;
/// A write that is only `change` (a memory change): one critical section instead of a begin and an end.
- (void)writeKey:(NSString *)key change:(void (^NS_NOESCAPE)(void))change;
- (void)beginWriteAll;
- (void)endWriteAll;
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
 decoding or calling back. A fill that is skipped only costs a later disk read.
 */
enum : NSUInteger { kHJFillStripeCount = 64 }; // a power of 2; an integer constant expression: sizes _stripes

typedef struct {
    os_unfair_lock lock;
    uint64_t generation;
    uint32_t writers;
} HJFillStripe;

@implementation _HJMemoryFillGuard {
    HJFillStripe _stripes[kHJFillStripeCount];
}

- (instancetype)init {
    self = [super init];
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
    os_unfair_lock_lock(&stripe->lock);
    uint64_t generation = stripe->generation;
    *valid = stripe->writers == 0;
    os_unfair_lock_unlock(&stripe->lock);
    return generation;
}

- (void)fillObject:(id)object forKey:(NSString *)key cost:(NSUInteger)cost snapshot:(uint64_t)snapshot
     inMemoryCache:(HJMemoryCache *)memoryCache {
    HJFillStripe *stripe = [self _stripeForKey:key];
    os_unfair_lock_lock(&stripe->lock);
    // writers == 0 follows: a write that started since the snapshot moved the generation
    if (stripe->generation == snapshot && ![memoryCache containsObjectForKey:key]) {
        [memoryCache setObject:object forKey:key withCost:cost];
    }
    os_unfair_lock_unlock(&stripe->lock);
}

- (void)beginWriteForKey:(NSString *)key {
    HJFillStripe *stripe = [self _stripeForKey:key];
    os_unfair_lock_lock(&stripe->lock);
    stripe->generation++;
    stripe->writers++;
    os_unfair_lock_unlock(&stripe->lock);
}

- (void)endWriteForKey:(NSString *)key {
    HJFillStripe *stripe = [self _stripeForKey:key];
    os_unfair_lock_lock(&stripe->lock);
    stripe->generation++;
    stripe->writers--;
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
    for (NSUInteger i = 0; i < kHJFillStripeCount; i++) {
        os_unfair_lock_lock(&_stripes[i].lock);
        _stripes[i].generation++;
        _stripes[i].writers++;
        os_unfair_lock_unlock(&_stripes[i].lock);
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
- (void)endWrite:(_HJDiskWriteTicket *)ticket change:(nullable void (^)(void))change;
- (void)removeAllWithChange:(void (^)(void))change;
@end

@interface HJDiskCache ()
/// Implemented in HJDiskCache.m (see "Wrappers of one path"): 1 claimed, 0 already this format, -1 refused.
- (int)_claimFormat:(int)format fileNameBlock:(nullable NSString *(^)(NSString *key))fileNameBlock;
/// Implemented in HJDiskCache.m: the stored value and extended data, without unarchiving.
- (nullable HJKVStorageItem *)_itemForKey:(NSString *)key;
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

- (instancetype)initWithPath:(NSString *)path {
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
    
    HJDiskCache *diskCache = [[HJDiskCache alloc] initWithPath:path];
    if (!diskCache) return nil;
    // raw image data; refused when the path holds HJCommonCache's archived objects (see HJDiskCache.m)
    if ([diskCache _claimFormat:2 fileNameBlock:^NSString *(NSString *key) { return HJImageFileNameForKey(key); }] < 0) return nil;
    if (!diskCache.name) diskCache.name = name;
    if (!memoryCache || !diskCache) return nil;
    
    self = [super init];
    HJImageCacheScreenScaleOnMainThread();
    _memoryCache = memoryCache;
    _diskCache = diskCache;
    _fillGuard = [_HJMemoryFillGuard new];
    _readCoalescer = [_HJImageReadCoalescer new];
    _path = [path copy];
    return self;
}

#pragma mark - Image Access Methods

- (void)setImage:(UIImage *)image forKey:(NSString *)key {
    [self setImage:image imageData:nil forKey:key withType:HJCachesTypeAll withBlock:nil];
}

- (void)setImage:(UIImage *)image imageData:(NSData *)imageData forKey:(NSString *)key withType:(HJCachesType)type withBlock:(nullable void(^)(void))block {
    [self setImage:image imageData:imageData forKey:key withType:type completion:block ? ^(BOOL stored) { block(); } : nil];
}

- (void)setImage:(UIImage *)image imageData:(NSData *)imageData forKey:(NSString *)key withType:(HJCachesType)type
      completion:(nullable void(^)(BOOL stored))completion {
    if (!key || image == nil) { HJImageCacheCallBack(completion, NO); return; }
    
    __weak typeof(self) _self = self;
    _HJMemoryFillGuard *guard = _fillGuard;
    if (type & HJCachesTypeMemory) { // add to memory cache (synchronously: it is cheap, and an immediate get must hit)
        NSUInteger cost = [self imageCost:image];
        HJMemoryCache *memoryCache = self.memoryCache;
        [guard writeKey:key change:^{ [memoryCache setObject:image forKey:key withCost:cost]; }];
    }
    if (!(type & HJCachesTypeDisk)) { HJImageCacheCallBack(completion, YES); return; }
    
    if (type & HJCachesTypeDisk) { // add to disk cache
        // The turn is taken now, the disk is changed once encoded (concurrently with other writes): a later write
        // or removal of the key wins even if this one is still encoding (see "Write order" in HJDiskCache.m).
        HJDiskCache *diskCache = self.diskCache;
        _HJDiskWriteOrder *order = [diskCache _writeOrder];
        _HJDiskWriteTicket *ticket = [order beginWriteForKey:key];
        [guard beginWriteForKey:key]; // until the disk has changed: a get meanwhile does not fill memory
        BOOL detectOpaque = self.detectsOpaqueImages;
        _HJImageCodecAsync(^{
            __strong typeof(_self) self = _self;
            if (!self) {
                [order endWrite:ticket change:nil];
                [guard endWriteForKey:key];
                HJImageCacheCallBack(completion, NO);
                return;
            }
            // see "Original image data"
            NSData *data = nil, *extendedData = nil;
            if (HJImageDataMatchesImage(imageData, image)) {
                data = [imageData copy];
                extendedData = HJImageOriginalMarker();
            } else {
                data = HJImageDataRepresentation(image, detectOpaque);
                if (data && imageData.length) extendedData = HJImageArchiveData(imageData);
            }
            // YES unless the change ran and failed: one skipped because a later write replaced it is not a failure
            __block BOOL ok = data != nil;
            [order endWrite:ticket change:^{
                // the bytes as is, named after the key; not through the shared instance's blocks
                if (data) ok = [diskCache _setValue:data filename:HJImageFileNameForKey(key) extendedData:extendedData forKey:key];
                else [diskCache removeObjectForKey:key]; // not encodable: removes the entry, as before
            }];
            [guard endWriteForKey:key];
            HJImageCacheCallBack(completion, ok);
        });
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
    [_fillGuard beginWriteAll];
    [_memoryCache removeAllObjects];
    HJDiskCache *diskCache = _diskCache;
    [[diskCache _writeOrder] removeAllWithChange:^{ [diskCache removeAllObjects]; }];
    [_fillGuard endWriteAll];
}

- (void)removeImageForKey:(NSString *)key {
    [self removeImageForKey:key withType:HJCachesTypeAll];
}

- (void)removeImageForKey:(NSString *)key withType:(HJCachesType)type {
    if (!key) return;
    [_fillGuard beginWriteForKey:key];
    if (type & HJCachesTypeMemory) [_memoryCache removeObjectForKey:key];
    if (type & HJCachesTypeDisk) {
        // in turn: a write asked for earlier and still encoding does not land after this removal
        HJDiskCache *diskCache = _diskCache;
        _HJDiskWriteOrder *order = [diskCache _writeOrder];
        [order endWrite:[order beginWriteForKey:key] change:^{ [diskCache removeObjectForKey:key]; }];
    }
    [_fillGuard endWriteForKey:key];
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
            [_fillGuard fillObject:image forKey:key cost:[self imageCost:image] snapshot:snapshot inMemoryCache:_memoryCache];
        }
        return image;
    }
    return nil;
}

- (void)getImageForKey:(NSString *)key withType:(HJCachesType)type withBlock:(void (^)(UIImage *image, HJCachesType type))block {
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
    if (!key || !block) return;
    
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
    CGImageRef cgImage = image.CGImage;
    if (!cgImage) return 1;
    CGFloat height = CGImageGetHeight(cgImage);
    size_t bytesPerRow = CGImageGetBytesPerRow(cgImage);
    NSUInteger cost = bytesPerRow * height;
    if (cost == 0) cost = 1;
    return cost;
}

- (UIImage *)imageFromData:(NSData *)data {
    return HJImageDecodeFirstFrame(data, HJImageScreenScale(), self.maxPixelSize);
}

@end

