//
//  HJCommonCache+SDAdditions.h
//  HJCache
//
//  Created by navy on 2021/3/19.
//

#if __has_include(<HJCache/HJCache.h>)
#import <HJCache/HJCache.h>
#else
#import "HJCache.h"
#endif

#if __has_include(<SDWebImage/SDWebImage.h>)
#import <SDWebImage/SDWebImage.h>
#else
@import SDWebImage;
#endif


NS_ASSUME_NONNULL_BEGIN

/// This allow user who prefer HJCommonCache to be used as SDWebImage's custom image cache.
///
/// - Image data is stored as is (entries archived by earlier versions are still read), so keys stored through
///   this interface are read through it too: HJCommonCache's own `objectForKey:` expects archived objects and
///   removes an entry it cannot unarchive. Use one cache instance (and path) for SDWebImage only.
/// - Stores, removals and clears run in the order they were called, on one queue per instance; completion blocks
///   run on the main queue. A cancelled asynchronous query reports (nil, nil, SDImageCacheTypeNone) once, on the main queue.
/// - When a clear of the disk alone fails (no permission to delete the database), the images in memory from before it go
///   too, so that memory and disk do not differ.
/// - The disk limits are HJDiskCache's (`diskCache.costLimit`, `ageLimit`...), counted from the last access,
///   not SDImageCacheConfig's; `shouldCacheImagesInMemory` and other SDImageCacheConfig options are not read.
/// - An app and its extensions can share the images: each creates the cache with `multiProcess` YES, on one directory in
///   the App Group container.
@interface HJCommonCache (SDAdditions) <SDImageCache>

@end

NS_ASSUME_NONNULL_END
