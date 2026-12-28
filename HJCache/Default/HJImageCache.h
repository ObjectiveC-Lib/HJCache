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

/// Decoded images. Default limits: cost min(physical memory / 8, 256MB) (cost = bytes of the bitmap; of all frames of an animated image), 12 hours,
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
/// Opening the same directory returns the existing live cache, including its memory tier and settings; nil when that
/// one is not of the class asked for (see HJCommonCache.h, also for subclasses).
- (nullable instancetype)initWithPath:(NSString *)path NS_DESIGNATED_INITIALIZER;
/// `multiProcess` YES: an app and its extensions can use the directory (in an App Group container) at the same time; see
/// HJKVStorage's initWithPath:type:multiProcess: for what that needs. nil when the directory is already open in this
/// process without it.
- (nullable instancetype)initWithPath:(NSString *)path multiProcess:(BOOL)multiProcess NS_DESIGNATED_INITIALIZER;

#pragma mark - Access Methods

- (void)setImage:(UIImage *)image forKey:(NSString *)key;
/// `imageData`: the image's own encoded data (e.g. the downloaded bytes). When ImageIO decodes it at the image's pixel
/// size it is stored as is, once (no new encoding; GIF, HEIC... are kept), and returned by `getImageDataForKey:`.
/// Other data is kept apart from the encoded image (PNG with alpha, JPEG otherwise), as in earlier versions.
/// Versions before 2026-12 read the image of such entries but return nil from `getImageDataForKey:`.
/// `type` HJCachesTypeDisk: an older image of the key leaves the memory cache once this one is stored. HJCachesTypeMemory
/// leaves the disk as it is.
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
/// (as `block`): NO when there is no image (nil, or `path` unreadable), `type` contains neither `HJCachesTypeMemory`
/// nor `HJCachesTypeDisk`, it cannot be encoded, or the disk write failed (disk full, no permission, I/O error,
/// storage not opened yet). YES for the memory cache alone, and for a write that a later write or removal of the key
/// (or a removeAll) replaced before it reached the disk: that is not a failure.
/// A write that failed leaves the disk as it was: the image stored before, or an earlier write still encoding, is kept.
/// The withBlock: versions now also call `block` in the cases that used to skip it (nil image, memory cache alone).
/// A write keeps the cache alive until it is done.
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

/// An image from memory is the one that was set. One read from the disk is made of its pixels, with the scale of the
/// screen: its `size` in points differs when the scale of the image that was set was another one (90 x 90 pixels at
/// scale 1 are 30 x 30 points at scale 3). Lay out by a size of your own, or set images with the scale of the screen.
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
/// database. Use the get methods to read the image itself. Do not change the file: the entry would be taken for damaged,
/// and removed.
- (nullable NSString *)getPathForKey:(NSString *)key;
/// Preferred name for this key. Use getPathForKey: for the current file location.
- (nullable NSString *)getFileNameForKey:(NSString *)key;
/// Stored size in bytes of the image cached under `key` (file or database), 0 if absent.
- (unsigned long long)getFileSizeForKey:(NSString *)key;

@end

NS_ASSUME_NONNULL_END
