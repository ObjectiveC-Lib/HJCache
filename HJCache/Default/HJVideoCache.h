//
//  HJVideoCache.h
//  HJCache
//
//  Created by navy on 2019/3/18.
//  Copyright © 2019 navy. All rights reserved.
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import "HJCacheDefine.h"

@class HJMemoryCache, HJDiskCache;

NS_ASSUME_NONNULL_BEGIN

@interface HJVideoCache : NSObject

#pragma mark - Attribute

@property (strong, readonly) HJDiskCache *diskCache;
/// How `setVideo:` stores a PHAsset. Default HJVideoAssetStorageMediumQuality (re-encoded, as in earlier versions).
/// The preferred filename has the `.mp4` extension for both MP4 and QuickTime containers.
@property HJVideoAssetStorage assetStorage;

#pragma mark - Initializer

+ (instancetype)new UNAVAILABLE_ATTRIBUTE;
- (instancetype)init UNAVAILABLE_ATTRIBUTE;
- (nullable instancetype)initWithPath:(NSString *)path NS_DESIGNATED_INITIALIZER;
/// `multiProcess` YES: an app and its extensions can use the directory (in an App Group container) at the same time; see
/// HJKVStorage's initWithPath:type:multiProcess: for what that needs. nil when the directory is already open in this
/// process without it.
- (nullable instancetype)initWithPath:(NSString *)path multiProcess:(BOOL)multiProcess NS_DESIGNATED_INITIALIZER;

#pragma mark - Video Access Methods

- (void)setVideo:(PHAsset *)video forKey:(NSString *)key;
/// Note: `withType:` is ignored; `HJVideoCache` always stores videos to disk only.
- (void)setVideo:(nullable PHAsset *)video
       videoData:(nullable NSData *)videoData
          forKey:(NSString *)key
        withType:(HJCachesType)type
       withBlock:(nullable void(^)(void))block;
/// Note: `withType:` is ignored; `HJVideoCache` always stores videos to disk only.
- (void)setVideoWithPath:(nullable NSString *)path
               videoData:(nullable NSData *)videoData
                  forKey:(NSString *)key
                withType:(HJCachesType)type
               withBlock:(nullable void(^)(void))block;
/// Like the withBlock: versions, and tells whether the video was stored. `withType:` is ignored; `HJVideoCache` always
/// stores videos to disk only. `completion` runs once, on a global queue (`block` now does too, and is also called in
/// the cases that used to skip it): NO when there is nothing to store (nil video or path, asset not found, export and
/// original file both unavailable) or the disk write failed (disk full, no permission, I/O error, storage not opened
/// yet). A write that a later write or removal of the key (or a removeAll) replaced before it reached the disk is not
/// a failure: YES.
/// A write that failed changes nothing: the video stored before, or an earlier write still exporting, is kept.
- (void)setVideo:(nullable PHAsset *)video
       videoData:(nullable NSData *)videoData
          forKey:(NSString *)key
        withType:(HJCachesType)type
      completion:(nullable void(^)(BOOL stored))completion;
/// Note: `withType:` is ignored; `HJVideoCache` always stores videos to disk only.
- (void)setVideoWithPath:(nullable NSString *)path
               videoData:(nullable NSData *)videoData
                  forKey:(NSString *)key
                withType:(HJCachesType)type
              completion:(nullable void(^)(BOOL stored))completion;

- (void)removeAllVideos;
- (void)removeVideoForKey:(NSString *)key;

- (BOOL)containsVideoForKey:(NSString *)key;

/// nil when there is no video.
- (nullable NSData *)getVideoForKey:(NSString *)key;
- (void)getVideoForKey:(NSString *)key withBlock:(void(^)(NSData * _Nullable video, HJCachesType type))block;

- (nullable NSData *)getVideoDataForKey:(NSString *)key;
- (void)getVideoDataForKey:(NSString *)key
                 withBlock:(void(^)(NSData * _Nullable imageData))block;

/// Path of the file that holds the cached video, or nil when there is none: the key is not cached, or the
/// video is small enough (up to the disk cache's `inlineThreshold`, 20KB by default) to be stored in the
/// database. Use the get methods to read the video itself. Do not change the file: the entry would be taken for damaged,
/// and removed.
- (nullable NSString *)getPathForKey:(NSString *)key;
/// Preferred name for this key. Use getPathForKey: for the current file location.
- (nullable NSString *)getFileNameForKey:(NSString *)key;
/// Stored size in bytes of the video cached under `key` (file or database), 0 if absent.
- (unsigned long long)getFileSizeForKey:(NSString *)key;

/// First frame, at full size (a 4K video: a ~33MB bitmap). Prefer `getImageForVideo:maximumSize:`.
/// nil when it cannot be decoded.
+ (nullable UIImage *)getImageForVideo:(NSURL *)videoURL;
/// First frame, scaled down while decoding to fit `maximumSize` (pixels, aspect ratio kept; CGSizeZero: full size).
+ (nullable UIImage *)getImageForVideo:(NSURL *)videoURL maximumSize:(CGSize)maximumSize;
/// Frame at 2s, at full size, off the main thread (user-initiated priority); `completed` runs once, on the main queue.
/// There is no time limit: how long it takes depends on the video and on what else the device is doing. Fails for an
/// asset that is not exportable.
+ (void)generateImageFromVideo:(NSURL *)url
                     completed:(void (^)(UIImage * _Nullable image, BOOL isSucc))completed;
/// The same frame scaled down to fit `maximumSize` (CGSizeZero: full size). Fails when the frame cannot be decoded;
/// exportability is not checked (it does not tell whether a frame can be read, and loading it blocks).
+ (void)generateImageFromVideo:(NSURL *)url
                   maximumSize:(CGSize)maximumSize
                     completed:(void (^)(UIImage * _Nullable image, BOOL isSucc))completed;
@end

NS_ASSUME_NONNULL_END
