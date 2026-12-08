//
//  HJImageCache.h
//  HJCache
//
//  Created by navy on 2019/3/13.
//  Copyright © 2019 navy. All rights reserved.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import "HJCacheDefine.h"

@class HJMemoryCache, HJDiskCache;

NS_ASSUME_NONNULL_BEGIN

@interface HJImageCache : NSObject

#pragma mark - Attribute

/// Decoded images. Default limits: cost min(physical memory / 8, 256MB) (cost = bytes of the bitmap), 12 hours,
/// emptied on memory warnings and in the background. Set `memoryCache.costLimit` to change the bound.
@property (strong, readonly) HJMemoryCache *memoryCache;
@property (strong, readonly) HJDiskCache *diskCache;

/// Largest width/height, in pixels, of images decoded from the disk cache. 0 (default) decodes at full size.
/// When set, images are downsampled while decoding (CGImageSourceCreateThumbnailAtIndex), which avoids
/// the full size bitmap; the EXIF orientation is then applied to the pixels (imageOrientation is Up).
/// Smaller images are not upscaled. Images put in the memory cache by `setImage:` are not affected.
@property CGFloat maxPixelSize;

/// NO (default): images are encoded to disk as PNG when their bitmap has an alpha channel, JPEG (0.9) otherwise.
/// YES: an image with an alpha channel whose pixels are all opaque is encoded as JPEG (smaller, faster to encode and
/// decode); UIGraphicsImageRenderer makes such images unless its format is `opaque`. Costs one pass over the alpha
/// (width x height bytes) per write of an image with an alpha channel; exact (one translucent pixel keeps PNG).
@property BOOL detectsOpaqueImages;

#pragma mark - Initializer

+ (instancetype)new UNAVAILABLE_ATTRIBUTE;
- (instancetype)init UNAVAILABLE_ATTRIBUTE;
- (nullable instancetype)initWithPath:(NSString *)path NS_DESIGNATED_INITIALIZER;

#pragma mark - Access Methods

- (void)setImage:(UIImage *)image forKey:(NSString *)key;
/// `imageData`: the image's own encoded data (e.g. the downloaded bytes). When ImageIO decodes it at the image's pixel
/// size it is stored as is, once (no new encoding; GIF, HEIC... are kept), and returned by `getImageDataForKey:`.
/// Other data is kept apart from the encoded image (PNG with alpha, JPEG otherwise), as in earlier versions.
/// Versions before 2026-12 read the image of such entries but return nil from `getImageDataForKey:`.
- (void)setImage:(nullable UIImage *)image
       imageData:(nullable NSData *)imageData
          forKey:(NSString *)key
        withType:(HJCachesType)type
       withBlock:(nullable void(^)(void))block;
- (void)setImageWithPath:(nullable NSString *)path
               imageData:(nullable NSData *)imageData
                  forKey:(NSString *)key
                withType:(HJCachesType)type
               withBlock:(nullable void(^)(void))block;
/// Like the withBlock: versions, and tells whether the image was stored. `completion` runs once, on a global queue
/// (as `block`): NO when there is no image (nil, or `path` unreadable), it cannot be encoded, or the disk write failed
/// (disk full, no permission, I/O error, storage not opened yet). YES for the memory cache alone, and for a write that
/// a later write or removal of the key (or a removeAll) replaced before it reached the disk: that is not a failure.
/// The withBlock: versions now also call `block` in the cases that used to skip it (nil image, memory cache alone, deallocated cache).
- (void)setImage:(nullable UIImage *)image
       imageData:(nullable NSData *)imageData
          forKey:(NSString *)key
        withType:(HJCachesType)type
      completion:(nullable void(^)(BOOL stored))completion;
- (void)setImageWithPath:(nullable NSString *)path
               imageData:(nullable NSData *)imageData
                  forKey:(NSString *)key
                withType:(HJCachesType)type
              completion:(nullable void(^)(BOOL stored))completion;

- (void)removeAllImages;
- (void)removeImageForKey:(NSString *)key;
- (void)removeImageForKey:(NSString *)key withType:(HJCachesType)type;

- (BOOL)containsImageForKey:(NSString *)key;
- (BOOL)containsImageForKey:(NSString *)key withType:(HJCachesType)type;

- (nullable UIImage *)getImageForKey:(NSString *)key;
- (nullable UIImage *)getImageForKey:(NSString *)key withType:(HJCachesType)type;
- (void)getImageForKey:(NSString *)key
              withType:(HJCachesType)type
             withBlock:(void(^)(UIImage * _Nullable image, HJCachesType type))block;

- (nullable NSData *)getImageDataForKey:(NSString *)key;
- (void)getImageDataForKey:(NSString *)key
                 withBlock:(void(^)(NSData * _Nullable imageData))block;

/// Path of the file that holds the cached image, or nil when there is none: the key is not cached, or the
/// image is small enough (up to the disk cache's `inlineThreshold`, 20KB by default) to be stored in the
/// database. Use the get methods to read the image itself.
- (nullable NSString *)getPathForKey:(NSString *)key;
- (nullable NSString *)getFileNameForKey:(NSString *)key;
/// Stored size in bytes of the image cached under `key` (file or database), 0 if absent.
- (unsigned long long)getFileSizeForKey:(NSString *)key;

@end

NS_ASSUME_NONNULL_END
