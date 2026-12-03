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

/// This allow user who prefer HJCommonCache to be used as SDWebImage's custom image cache
@interface HJCommonCache (SDAdditions) <SDImageCache>

@end

NS_ASSUME_NONNULL_END
