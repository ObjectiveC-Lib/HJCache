//
//  HJResourceCache.h
//  HJCache
//
//  Created by navy on 2026/12/8.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import "HJKVStorage.h"
#import "HJCacheDefine.h"

@class HJDiskCache, HJMemoryCache;

NS_ASSUME_NONNULL_BEGIN

/// The kind of a cached resource. Each type has its own bucket: a directory with its own database,
/// limits and least-recently-used order, so e.g. large videos never evict images.
typedef NSString *HJResourceType NS_TYPED_EXTENSIBLE_ENUM;

FOUNDATION_EXPORT HJResourceType const HJResourceTypeImage;   ///< Images/, Mixed 20KB, memory cache, read as UIImage
FOUNDATION_EXPORT HJResourceType const HJResourceTypeVideo;   ///< Videos/, File
FOUNDATION_EXPORT HJResourceType const HJResourceTypeAudio;   ///< Audios/, File
FOUNDATION_EXPORT HJResourceType const HJResourceTypeOther;   ///< Others/, Mixed 20KB: anything not recognized

/// How a bucket is stored and recognized. Copied when registered.
@interface HJResourceBucketConfiguration : NSObject <NSCopying>

/// Directory of the bucket, inside the cache's root path. Required, a single path component.
@property (nonatomic, copy) NSString *directoryName;
/// HJKVStorageTypeSQLite is not accepted: it would read every file into memory. Default Mixed.
@property (nonatomic) HJKVStorageType storageType;
/// Used by HJKVStorageTypeMixed only. Default 20KB.
@property (nonatomic) NSUInteger inlineThreshold;

/// Disk limits (see HJDiskCache). Defaults: no count limit, 100MB, 7 days, no free disk space limit.
/// freeDiskSpaceLimit is checked by each bucket on its own: when free space is below it, the bucket deletes the whole
/// shortfall from itself. Set it on one bucket (e.g. the video one), not on all: the same limit on N buckets deletes
/// up to N times what is needed. iOS also purges Caches/ when the device runs out of space.
@property (nonatomic) NSUInteger countLimit;
@property (nonatomic) NSUInteger costLimit;
@property (nonatomic) NSTimeInterval ageLimit;
@property (nonatomic) NSUInteger freeDiskSpaceLimit;

/// Uniform type identifiers this bucket accepts (conformance is checked, e.g. "com.adobe.pdf", "public.audio").
/// Used to recognize a MIME type or a file name extension.
@property (nonatomic, copy, nullable) NSArray<NSString *> *contentTypes;
/// Recognizes the first bytes (at most 64) of a resource. Checked before the built-in signatures.
@property (nonatomic, copy, nullable) BOOL (^headerMatcher)(NSData *header);

@end


@interface HJResourceCache : NSObject

#pragma mark - Initializer

+ (instancetype)new UNAVAILABLE_ATTRIBUTE;
/// Root path Caches/HJCache/Resource. Nullable like initWithPath:; NSObject's -init is nonnull,
/// so the nullability is redeclared on purpose.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability"
- (nullable instancetype)init;
#pragma clang diagnostic pop
/// Buckets are subdirectories of `path`. Use one instance per path: two instances on the same path
/// share the disk caches but not the memory cache of images.
- (nullable instancetype)initWithPath:(NSString *)path NS_DESIGNATED_INITIALIZER;
/// `multiProcess` YES: an app and its extensions can use the directory (in an App Group container) at the same time; see
/// HJKVStorage's initWithPath:type:multiProcess: for what that needs. A bucket whose directory is already open in
/// this process without it is not used.
/// Every process has to register the same types.
- (nullable instancetype)initWithPath:(NSString *)path multiProcess:(BOOL)multiProcess NS_DESIGNATED_INITIALIZER;
@property (readonly) BOOL multiProcess;

@property (readonly) NSString *path;

/// Largest width/height, in pixels, of images decoded from disk (0, the default: full size). See HJImageCache.
@property CGFloat maxPixelSize;
/// Memory cache of decoded images.
@property (strong, readonly) HJMemoryCache *imageMemoryCache;

#pragma mark - Types

/// Adds a type, or replaces the configuration of one (built-in types included), before the cache is first used.
/// Returns NO once the cache has been used (a read or a write), or for an invalid configuration.
/// Each type needs a directory of its own: one that leads to the directory of a type registered before it (a symlink)
/// is not used, its reads miss and its writes fail.
- (BOOL)registerType:(HJResourceType)type configuration:(HJResourceBucketConfiguration *)configuration;
- (nullable HJResourceBucketConfiguration *)configurationForType:(HJResourceType)type;
/// The disk cache of a type, created (opened) if needed. nil for an unknown type.
- (nullable HJDiskCache *)diskCacheForType:(HJResourceType)type;

/// Type of the resource by its content (signatures). nil when not recognized.
+ (nullable HJResourceType)resourceTypeForData:(NSData *)data;
/// Type of the file by its first bytes, then by its extension. nil when not recognized.
+ (nullable HJResourceType)resourceTypeForFileAtPath:(NSString *)path;
/// The same, with the types registered on this cache.
- (HJResourceType)resourceTypeForData:(NSData *)data mimeType:(nullable NSString *)mimeType;
- (HJResourceType)resourceTypeForFileAtPath:(NSString *)path mimeType:(nullable NSString *)mimeType;

#pragma mark - Write

/// Stores `data` as is. `type` nil: recognized by explicit type, signature, `mimeType`, then HJResourceTypeOther.
/// The same key may be stored once per type. `completion` runs on the main queue with the type stored into.
- (void)setData:(NSData *)data
         forKey:(NSString *)key
           type:(nullable HJResourceType)type
       mimeType:(nullable NSString *)mimeType
   extendedData:(nullable NSData *)extendedData
     completion:(nullable void(^)(HJResourceType _Nullable storedType, BOOL success))completion;

/// Stores a copy (an APFS clone when possible) of the file: its bytes do not go through memory,
/// except for values small enough to be stored in the database.
- (void)setFileAtPath:(NSString *)path
               forKey:(NSString *)key
                 type:(nullable HJResourceType)type
         extendedData:(nullable NSData *)extendedData
           completion:(nullable void(^)(HJResourceType _Nullable storedType, BOOL success))completion;

/// How `setAsset:` stores videos. Default HJVideoAssetStorageMediumQuality (re-encoded MP4, as in earlier versions).
/// The stored file name has the extension of its container (mp4, mov).
@property HJVideoAssetStorage videoAssetStorage;

/// Image assets are stored as their original data, videos per `videoAssetStorage` (falling back to the original file).
/// A later write (once stored) or removal of the key in the same bucket supersedes a pending asset write. If the asset
/// was retrieved, a superseded write still reports success, as with setImage:forKey:completion:. An asset that cannot
/// be retrieved or stored changes nothing: what the key held, or an earlier write still pending, is kept.
- (void)setAsset:(PHAsset *)asset
          forKey:(NSString *)key
    extendedData:(nullable NSData *)extendedData
      completion:(nullable void(^)(HJResourceType _Nullable storedType, BOOL success))completion;

/// Opaque images with an alpha channel are encoded as JPEG (see HJImageCache's detectsOpaqueImages). Default NO.
@property BOOL detectsOpaqueImages;

/// Puts `image` in the memory cache at once, then encodes it (PNG with alpha, JPEG otherwise) to disk.
- (void)setImage:(UIImage *)image forKey:(NSString *)key;
/// Like setImage:forKey:, and tells whether the encoded image was stored (main queue, as the other writes): NO when the
/// image cannot be encoded or the disk write failed (disk full, no permission, I/O error, storage not opened yet).
/// A write that a later change of the key (or a removeAll) replaced before it reached the disk is not a failure.
- (void)setImage:(UIImage *)image forKey:(NSString *)key
      completion:(nullable void(^)(HJResourceType _Nullable storedType, BOOL success))completion;

#pragma mark - Read

/// Types the key is stored with, in registration order.
- (NSArray<HJResourceType> *)typesForKey:(NSString *)key;
- (BOOL)containsResourceForKey:(NSString *)key type:(HJResourceType)type;

/// Memory, then disk (the decoded image is put in the memory cache).
/// One read from the disk has the scale of the screen, whatever the scale of the image that was set: see
/// HJImageCache's getImageForKey:.
- (nullable UIImage *)imageForKey:(NSString *)key;
- (void)imageForKey:(NSString *)key completion:(void(^)(UIImage * _Nullable image))completion;

/// The stored bytes. For a video this reads the whole file: prefer `fileURLForKey:type:`.
- (nullable NSData *)dataForKey:(NSString *)key type:(HJResourceType)type;
/// The file that holds the resource; nil when it is stored in the database (small values) or absent.
- (nullable NSURL *)fileURLForKey:(NSString *)key type:(HJResourceType)type;
- (nullable NSData *)extendedDataForKey:(NSString *)key type:(HJResourceType)type;
/// Stored size in bytes, 0 when absent.
- (unsigned long long)sizeForKey:(NSString *)key type:(HJResourceType)type;

#pragma mark - Maintenance

/// Moves a resource stored with the wrong type. Returns NO if there was nothing to move or it failed. When only the
/// removal from `fromType` failed, or the resource was written there again meanwhile (through `diskCacheForType:`; the
/// newer one is kept), the key is then stored in both: call it again to finish the move.
- (BOOL)moveKey:(NSString *)key fromType:(HJResourceType)fromType toType:(HJResourceType)toType;
/// `type` nil: from every type.
- (void)removeResourceForKey:(NSString *)key type:(nullable HJResourceType)type;
/// `type` nil: every type.
- (void)removeAllResourcesOfType:(nullable HJResourceType)type;
/// Total stored bytes of a type, or of every type (nil).
- (unsigned long long)totalCostOfType:(nullable HJResourceType)type;

@end

NS_ASSUME_NONNULL_END
