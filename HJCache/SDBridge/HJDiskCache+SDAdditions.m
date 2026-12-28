//
//  HJDiskCache+SDAdditions.m
//  HJCache
//
//  Created by navy on 2021/3/19.
//

#import "HJDiskCache+SDAdditions.h"
#import <objc/runtime.h>

@interface HJDiskCache ()
@property (nonatomic, strong, nullable) SDImageCacheConfig *sd_config;

- (NSString *)_filenameForKey:(NSString *)key;
- (int)_claimFormat:(int)format fileNameBlock:(nullable NSString *(^)(NSString *key))fileNameBlock;
- (nullable NSData *)_extendedDataForKey:(NSString *)key;
- (nullable NSString *)_dataFilePathForKey:(NSString *)key;
- (nullable HJKVStorageItem *)_itemForKey:(NSString *)key;
- (BOOL)_updateExtendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
- (BOOL)_setValue:(NSData *)value filename:(nullable NSString *)filename extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
@end

/// Implemented in HJDiskCache+SDAdditions.m, not public.
@interface HJDiskCache (SDAdditionsData)
/// The image data as the bridge stores it (see HJSDUnwrapLegacyValue), with its extended data.
- (nullable NSData *)sd_dataForKey:(NSString *)key extendedData:(NSData * _Nullable * _Nullable)extendedData;
@end

/// Earlier versions of the bridge stored image data wrapped in an NSKeyedArchiver archive (a binary plist).
/// Such entries are unwrapped when read; anything else is the image data itself.
static NSData *HJSDUnwrapLegacyValue(NSData *value) {
    if (value.length < 8 || memcmp(value.bytes, "bplist00", 8) != 0) return value;
    NSError *error = nil;
    NSKeyedUnarchiver *unarchiver = [[NSKeyedUnarchiver alloc] initForReadingFromData:value error:&error];
    if (!unarchiver) return value;
    unarchiver.requiresSecureCoding = NO;
    id object = [unarchiver decodeTopLevelObjectForKey:NSKeyedArchiveRootObjectKey error:&error];
    [unarchiver finishDecoding];
    return [object isKindOfClass:[NSData class]] ? object : value;
}


@implementation HJDiskCache (SDAdditions)

- (SDImageCacheConfig *)sd_config {
    return objc_getAssociatedObject(self, @selector(sd_config));
}

- (void)setSd_config:(SDImageCacheConfig *)sd_config {
    objc_setAssociatedObject(self, @selector(sd_config), sd_config, OBJC_ASSOCIATION_RETAIN);
}

#pragma mark - SDDiskCache

- (instancetype)initWithCachePath:(NSString *)cachePath config:(SDImageCacheConfig *)config {
    self = [self initWithPath:cachePath inlineThreshold:0];
    // raw image data; refused when the path holds HJCommonCache's archived objects (see HJDiskCache.m)
    if (self && [self _claimFormat:2 fileNameBlock:nil] < 0) return nil;
    if (self) {
        self.sd_config = config;
    }
    return self;
}

- (BOOL)containsDataForKey:(NSString *)key {
    return [self containsObjectForKey:key];
}

- (NSData *)dataForKey:(NSString *)key {
    return [self sd_dataForKey:key extendedData:NULL];
}

- (void)setData:(NSData *)data forKey:(NSString *)key {
    if (data.length == 0 || !key) {
        return; // SDImageCache does not remove an entry for nil data
    }
    // stored as is (no archive): the file at `cachePathForKey:` is the image data
    [self _setValue:data filename:nil extendedData:nil forKey:key];
}

- (NSData *)extendedDataForKey:(NSString *)key {
    // read the extended data alone, not the image data it belongs to
    return [self _extendedDataForKey:key];
}

- (void)setExtendedData:(NSData *)extendedData forKey:(NSString *)key {
    // only the extended data column is written, the image data is neither read nor rewritten
    [self _updateExtendedData:extendedData forKey:key];
}

- (void)removeDataForKey:(NSString *)key {
    [self removeObjectForKey:key];
}

- (void)removeAllData {
    [self removeAllObjects];
}

- (void)removeExpiredData {
    NSTimeInterval ageLimit = self.sd_config.maxDiskAge;
    NSUInteger sizeLimit = self.sd_config.maxDiskSize;
    
    // In SDWebImage a negative maxDiskAge means "no limit" and 0 expires all entries; maxDiskSize 0 means "no limit".
    if (ageLimit >= 0) [self trimToAge:ageLimit];
    if (sizeLimit > 0) [self trimToCost:sizeLimit];
}

- (NSString *)cachePathForKey:(NSString *)key {
    if (!key) return nil;
    // the file that holds the entry, when there is one
    NSString *path = [self _dataFilePathForKey:key];
    if (path) return path;
    // stored in the database (a small value): there is no file
    if ([self containsObjectForKey:key]) return nil;
    // not stored: where it would be stored as a file ("data" directory of HJKVStorage)
    NSString *filename = [self _filenameForKey:key];
    if (!filename) return nil;
    return [[self.path stringByAppendingPathComponent:@"data"] stringByAppendingPathComponent:filename];
}

- (NSUInteger)totalSize {
    NSInteger cost = [self totalCost];
    return cost > 0 ? (NSUInteger)cost : 0;
}

#pragma mark - Raw data

- (NSData *)sd_dataForKey:(NSString *)key extendedData:(NSData **)extendedData {
    HJKVStorageItem *item = [self _itemForKey:key];
    if (extendedData) *extendedData = item.extendedData;
    if (!item.value) return nil;
    return HJSDUnwrapLegacyValue(item.value);
}

@end
