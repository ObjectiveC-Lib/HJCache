//
//  HJMemoryCache+SDAdditions.m
//  HJCache
//
//  Created by navy on 2021/3/19.
//

#import "HJMemoryCache+SDAdditions.h"
#import <objc/runtime.h>

@interface HJMemoryCache ()
@property (nonatomic, strong, nullable) SDImageCacheConfig *sd_config;
@end

static void *const kHJSDMemoryCacheConfigObserverContext = (void *)&kHJSDMemoryCacheConfigObserverContext;
static const void *const kHJSDMemoryCacheConfigObserverKey = &kHJSDMemoryCacheConfigObserverKey;

/// Lightweight KVO bridge attached as an associated object so the category does not override -dealloc.
/// Strongly retains `_config` until its own dealloc unregisters KVO, preventing dangling KVO crashes.
@interface _HJSDMemoryCacheConfigObserver : NSObject
@end

@implementation _HJSDMemoryCacheConfigObserver {
    __weak HJMemoryCache *_cache;
    SDImageCacheConfig *_config;
}

- (instancetype)initWithCache:(HJMemoryCache *)cache config:(SDImageCacheConfig *)config {
    self = [super init];
    if (self && config) {
        _cache = cache;
        _config = config;
        [_config addObserver:self
                  forKeyPath:NSStringFromSelector(@selector(maxMemoryCost))
                     options:0
                     context:kHJSDMemoryCacheConfigObserverContext];
        [_config addObserver:self
                  forKeyPath:NSStringFromSelector(@selector(maxMemoryCount))
                     options:0
                     context:kHJSDMemoryCacheConfigObserverContext];
    }
    return self;
}

- (void)dealloc {
    if (_config) {
        [_config removeObserver:self
                     forKeyPath:NSStringFromSelector(@selector(maxMemoryCost))
                        context:kHJSDMemoryCacheConfigObserverContext];
        [_config removeObserver:self
                     forKeyPath:NSStringFromSelector(@selector(maxMemoryCount))
                        context:kHJSDMemoryCacheConfigObserverContext];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if (context != kHJSDMemoryCacheConfigObserverContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    HJMemoryCache *cache = _cache;
    if (!cache || object != _config) return;
    if ([keyPath isEqualToString:NSStringFromSelector(@selector(maxMemoryCost))]) {
        cache.costLimit = _config.maxMemoryCost ?: NSUIntegerMax;
    } else if ([keyPath isEqualToString:NSStringFromSelector(@selector(maxMemoryCount))]) {
        cache.countLimit = _config.maxMemoryCount ?: NSUIntegerMax;
    }
}

@end


@implementation HJMemoryCache (SDAdditions)

- (SDImageCacheConfig *)sd_config {
    return objc_getAssociatedObject(self, @selector(sd_config));
}

- (void)setSd_config:(SDImageCacheConfig *)sd_config {
    objc_setAssociatedObject(self, @selector(sd_config), sd_config, OBJC_ASSOCIATION_RETAIN);
}

#pragma mark - SDMemoryCache

- (instancetype)initWithConfig:(SDImageCacheConfig *)config {
    self = [self init];
    if (self) {
        self.sd_config = config;
        // Align with SDMemoryCache (NSCache subclass): clear on memory warning, not on entering background.
        self.shouldRemoveAllObjectsWhenEnteringBackground = NO;
        // In SDWebImage 0 means "no limit"; in HJMemoryCache 0 would evict everything immediately.
        self.countLimit = config.maxMemoryCount ?: NSUIntegerMax;
        self.costLimit = config.maxMemoryCost ?: NSUIntegerMax;
        if (config) {
            _HJSDMemoryCacheConfigObserver *observer = [[_HJSDMemoryCacheConfigObserver alloc] initWithCache:self config:config];
            objc_setAssociatedObject(self, kHJSDMemoryCacheConfigObserverKey, observer, OBJC_ASSOCIATION_RETAIN);
        }
    }
    return self;
}

- (void)setObject:(id)object forKey:(id)key cost:(NSUInteger)cost {
    [self setObject:object forKey:key withCost:cost];
}

@end
