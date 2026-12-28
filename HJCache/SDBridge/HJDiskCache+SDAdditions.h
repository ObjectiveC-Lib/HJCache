//
//  HJDiskCache+SDAdditions.h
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

/// This allow user who prefer HJDiskCache to be used as SDWebImage's custom disk cache.
///
/// Data is stored as is (entries archived by earlier versions are still read): the file at
/// `cachePathForKey:` is the image data. `cachePathForKey:` is nil for a small value stored in the database.
/// Use the SDDiskCache methods only on such a cache: HJDiskCache's `objectForKey:` expects archived objects.
/// `removeExpiredData` applies `maxDiskAge` (from the last access; `< 0` means no limit, `0` expires all entries)
/// and `maxDiskSize` (`0` means no limit).
/// SDImageCache creates it without `multiProcess`: one process per directory. To share images between an app and its
/// extensions, give SDWebImage an HJCommonCache (HJCommonCache+SDAdditions.h).
@interface HJDiskCache (SDAdditions) <SDDiskCache>

@end

NS_ASSUME_NONNULL_END
