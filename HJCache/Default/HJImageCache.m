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

/// Best data representation of an image: the original bytes of an animated image when it exposes them
/// ( SDAnimatedImage provide `animatedImageData`), otherwise PNG when it has alpha, JPEG(0.9) if not.
static NSData *HJImageDataRepresentation(UIImage *image) {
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
    return HJImageHasAlpha(cgImage) ? UIImagePNGRepresentation(frame) : UIImageJPEGRepresentation(frame, 0.9);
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
    id obj = nil;
    if (@available(iOS 11.0, *)) {
        obj = [NSKeyedUnarchiver unarchivedObjectOfClass:[NSData class] fromData:data error:nil];
    } else {
        @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            obj = [NSKeyedUnarchiver unarchiveObjectWithData:data];
#pragma clang diagnostic pop
        } @catch (NSException *exception) {}
    }
    return [obj isKindOfClass:[NSData class]] ? obj : nil;
}

static inline dispatch_queue_t HJCacheImageCacheIOQueue(void) {
    return dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
}

@interface HJDiskCache ()
/// Implemented in HJDiskCache.m: reads only the extended data of an entry.
- (nullable NSData *)_extendedDataForKey:(NSString *)key;
@end

@interface HJImageCache ()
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
    memoryCache.costLimit = NSUIntegerMax;
    memoryCache.ageLimit = 12 * 60 * 60;
    
    HJDiskCache *diskCache = [[HJDiskCache alloc] initWithPath:path];
    if (!diskCache) return nil;
    diskCache.name = name;
    diskCache.customArchiveBlock = ^(id object) { return (NSData *)object; };
    diskCache.customUnarchiveBlock = ^(NSData *data) { return (id)data; };
    diskCache.customFileNameBlock = ^NSString * _Nonnull(NSString * _Nonnull key) { return HJImageFileNameForKey(key); };
    if (!memoryCache || !diskCache) return nil;
    
    self = [super init];
    HJImageCacheScreenScaleOnMainThread();
    _memoryCache = memoryCache;
    _diskCache = diskCache;
    _path = [path copy];
    return self;
}

+ (instancetype)sharedCache {
    static HJImageCache *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *cachePath = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory,
                                                                   NSUserDomainMask, YES) firstObject];
        cachePath = [cachePath stringByAppendingPathComponent:@"HJCache"];
        cachePath = [cachePath stringByAppendingPathComponent:@"Images"];
        cache = [[self alloc] initWithPath:cachePath];
    });
    return cache;
}

#pragma mark - Image Access Methods

- (void)setImage:(UIImage *)image forKey:(NSString *)key {
    [self setImage:image imageData:nil forKey:key withType:HJCachesTypeAll withBlock:nil];
}

- (void)setImage:(UIImage *)image imageData:(NSData *)imageData forKey:(NSString *)key withType:(HJCachesType)type withBlock:(nullable void(^)(void))block {
    if (!key || image == nil) return;
    
    __weak typeof(self) _self = self;
    if (type & HJCachesTypeMemory) { // add to memory cache (synchronously: it is cheap, and an immediate get must hit)
        [self.memoryCache setObject:image forKey:key withCost:[self imageCost:image]];
    }
    
    if (type & HJCachesTypeDisk) { // add to disk cache
        dispatch_async(HJCacheImageCacheIOQueue(), ^{
            __strong typeof(_self) self = _self;
            if (!self) return;
            NSData *data = HJImageDataRepresentation(image);
            if (imageData.length) {
                [HJDiskCache setExtendedData:[NSKeyedArchiver archivedDataWithRootObject:imageData] toObject:data];
            }
            if (block) {
                [self.diskCache setObject:data forKey:key withBlock:block];
            } else {
                [self.diskCache setObject:data forKey:key];
            }
        });
    }
}

- (void)setImageWithPath:(nullable NSString *)path
               imageData:(nullable NSData *)imageData
                  forKey:(NSString *)key
                withType:(HJCachesType)type
               withBlock:(nullable void(^)(void))block {
    if (!key || !path) return;
    UIImage *image = [UIImage imageWithContentsOfFile:path];
    [self setImage:image imageData:imageData forKey:key withType:type withBlock:block];
}

- (void)removeAllImages {
    [_memoryCache removeAllObjects];
    [_diskCache removeAllObjects];
}

- (void)removeImageForKey:(NSString *)key {
    [self removeImageForKey:key withType:HJCachesTypeAll];
}

- (void)removeImageForKey:(NSString *)key withType:(HJCachesType)type {
    if (type & HJCachesTypeMemory) [_memoryCache removeObjectForKey:key];
    if (type & HJCachesTypeDisk) [_diskCache removeObjectForKey:key];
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
        NSData *data = (id)[_diskCache objectForKey:key];
        UIImage *image = [self imageFromData:data];
        if (image && (type & HJCachesTypeMemory)) {
            [_memoryCache setObject:image forKey:key withCost:[self imageCost:image]];
        }
        return image;
    }
    return nil;
}

- (void)getImageForKey:(NSString *)key withType:(HJCachesType)type withBlock:(void (^)(UIImage *image, HJCachesType type))block {
    if (!block) return;
    
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        UIImage *image = [self getImageForKey:key withType:type];
        dispatch_async(dispatch_get_main_queue(), ^{
            block(image, type);
        });
    });
}

- (NSData *)getImageDataForKey:(NSString *)key {
    if (!key) return nil;
    
    // Only the extended data file is read, not the (possibly large) image file.
    return HJImageUnarchiveData([_diskCache _extendedDataForKey:key]);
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
    
    NSString *path = [NSString stringWithString:_path];
    path = [path stringByAppendingPathComponent:@"data"];
    return [path stringByAppendingPathComponent:[self getFileNameForKey:key]];
}

- (NSString *)getFileNameForKey:(NSString *)key {
    if (!key) return nil;
    
    return HJImageFileNameForKey(key);
}

+ (unsigned long long)getFileSizeForKey:(NSString *)key {
    if (!key) return 0;
    NSString *path = [[HJImageCache sharedCache] getPathForKey:key];
    if (!path) return 0;
    
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    return [[attributes objectForKey:NSFileSize] unsignedLongLongValue];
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

