//
//  HJVideoCache.m
//  HJCache
//
//  Created by navy on 2019/3/18.
//  Copyright © 2019 navy. All rights reserved.
//

#import "HJVideoCache.h"
#import <Photos/Photos.h>
#import <AVFoundation/AVAssetImageGenerator.h>
#import "HJMemoryCache.h"
#import "HJDiskCache.h"
#import <CommonCrypto/CommonCrypto.h>

/// Use the key as file name only when it is safe; otherwise fall back to its SHA-256.
static NSString *HJVideoSafeBaseName(NSString *key) {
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

static NSString *HJVideoFileNameForKey(NSString *key) {
    return [NSString stringWithFormat:@"%@.mp4", HJVideoSafeBaseName(key)];
}

static inline dispatch_queue_t HJCacheVideoCacheIOQueue(void) {
    return dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
}

static NSData *HJVideoArchivedExtendedData(NSData *videoData) {
    if (videoData.length == 0) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return [NSKeyedArchiver archivedDataWithRootObject:videoData];
#pragma clang diagnostic pop
}

@interface HJDiskCache ()
/// Implemented in HJDiskCache.m: stores an existing file without reading it into memory.
- (BOOL)_setFileAtPath:(NSString *)path moveFile:(BOOL)moveFile extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
/// Implemented in HJDiskCache.m: reads only the extended data of an entry.
- (nullable NSData *)_extendedDataForKey:(NSString *)key;
@end

@interface HJVideoCache ()
@property (copy, nullable) NSString *path;
- (void)videoFileRepresentation:(PHAsset *)asset handler:(void (^)(NSURL * _Nullable fileURL))handler;
- (void)exportVideo:(PHAsset *)video handler:(void (^)(NSString * _Nullable exportedPath))handler;
@end


@implementation HJVideoCache

#pragma mark - Initializer

- (instancetype)init {
    @throw [NSException exceptionWithName:@"HJVideoCache init error"
                                   reason:@"HJVideoCache must be initialized with a path. Use 'initWithPath:' instead."
                                 userInfo:nil];
    return [self initWithPath:@""];
}

- (instancetype)initWithPath:(NSString *)path {
    if (path.length == 0) return nil;
    NSString *name = [path lastPathComponent];
    
    HJDiskCache *diskCache = [[HJDiskCache alloc] initWithPath:path];
    if (!diskCache) return nil;
    diskCache.name = name;
    diskCache.customArchiveBlock = ^(id object) { return (NSData *)object; };
    diskCache.customUnarchiveBlock = ^(NSData *data) { return (id)data; };
    diskCache.customFileNameBlock = ^NSString * _Nonnull(NSString * _Nonnull key) { return HJVideoFileNameForKey(key); };
    if (!diskCache) return nil;
    
    self = [super init];
    _diskCache = diskCache;
    _path = [path copy];
    return self;
}

+ (instancetype)sharedCache {
    static HJVideoCache *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *cachePath = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory,
                                                                   NSUserDomainMask, YES) firstObject];
        cachePath = [cachePath stringByAppendingPathComponent:@"HJCache"];
        cachePath = [cachePath stringByAppendingPathComponent:@"Videos"];
        cache = [[self alloc] initWithPath:cachePath];
    });
    return cache;
}

#pragma mark - Access Methods

- (void)setVideo:(PHAsset *)video forKey:(NSString *)key {
    [self setVideo:video videoData:nil forKey:key withType:HJCachesTypeDisk withBlock:nil];
}

- (void)setVideo:(PHAsset *)video videoData:(NSData *)videoData forKey:(NSString *)key withType:(HJCachesType)type withBlock:(nullable void(^)(void))block {
    if (!key || video == nil) return;
    
    __weak typeof(self) _self = self;
    dispatch_async(HJCacheVideoCacheIOQueue(), ^{
        __strong typeof(_self) self = _self;
        if (!self) return;
        [self storeAsset:video videoData:videoData forKey:key withBlock:block];
    });
}

- (void)setVideoWithPath:(nullable NSString *)path
               videoData:(nullable NSData *)videoData
                  forKey:(NSString *)key
                withType:(HJCachesType)type
               withBlock:(nullable void(^)(void))block {
    if (!key || path == nil) return;
    
    __weak typeof(self) _self = self;
    dispatch_async(HJCacheVideoCacheIOQueue(), ^{
        __strong typeof(_self) self = _self;
        if (!self) return;
        
        // A plain file path: clone the file into the cache (APFS), its bytes never go through memory.
        if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
            [self.diskCache _setFileAtPath:path moveFile:NO extendedData:HJVideoArchivedExtendedData(videoData) forKey:key];
            if (block) block();
            return;
        }
        
        // Otherwise treat it as an assets-library URL string (deprecated API).
        NSURL *assetURL = [NSURL URLWithString:path];
        if (!assetURL) return;
        PHFetchResult *fetchResult = [PHAsset fetchAssetsWithALAssetURLs:@[assetURL] options:nil];
        PHAsset *asset = fetchResult.firstObject;
        if(!asset) return;
        
        [self exportVideo:asset handler:^(NSString *exportedPath) {
            if (exportedPath) {
                [self.diskCache _setFileAtPath:exportedPath moveFile:YES extendedData:HJVideoArchivedExtendedData(videoData) forKey:key];
                if (block) block();
            }
        }];
    });
}

/// Exports the asset (medium quality MP4) and moves the result into the cache. Falls back to the
/// original file of the asset when it cannot be exported.
- (void)storeAsset:(PHAsset *)video videoData:(NSData *)videoData forKey:(NSString *)key withBlock:(nullable void(^)(void))block {
    NSData *extendedData = HJVideoArchivedExtendedData(videoData);
    [self exportVideo:video handler:^(NSString *exportedPath) {
        if (exportedPath) {
            // the exported file is registered as is: no read back, no rewrite
            [self.diskCache _setFileAtPath:exportedPath moveFile:YES extendedData:extendedData forKey:key];
            if (block) block();
            return;
        }
        [self videoFileRepresentation:video handler:^(NSURL *fileURL) {
            if (!fileURL || ![self.diskCache _setFileAtPath:fileURL.path moveFile:NO extendedData:extendedData forKey:key]) {
                // nothing usable: same as setting a nil object
                [self.diskCache removeObjectForKey:key];
            }
            if (block) block();
        }];
    }];
}

- (void)removeAllVideos {
    [_diskCache removeAllObjects];
}

- (void)removeVideoForKey:(NSString *)key {
    [_diskCache removeObjectForKey:key];
}

- (BOOL)containsVideoForKey:(NSString *)key {
    if ([_diskCache containsObjectForKey:key]) return YES;
    return NO;
}

- (NSData *)getVideoForKey:(NSString *)key {
    if (!key) return nil;
    return (NSData *)[_diskCache objectForKey:key];
}

- (void)getVideoForKey:(NSString *)key withBlock:(void(^)(NSData * _Nullable video, HJCachesType type))block {
    if (!block) return;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSData *video = nil;
        video = (NSData *)[self->_diskCache objectForKey:key];
        if (video) {
            dispatch_async(dispatch_get_main_queue(), ^{
                block(video, HJCachesTypeDisk);
            });
            return;
        }
        
        dispatch_async(dispatch_get_main_queue(), ^{
            block(nil, HJCachesTypeDisk);
        });
    });
}

- (NSData *)getVideoDataForKey:(NSString *)key {
    if (!key) return nil;
    
    // Only the extended data file is read, not the video file.
    id extendedData = nil;
    NSData *data = [_diskCache _extendedDataForKey:key];
    if (data) {
        extendedData = [NSKeyedUnarchiver unarchiveObjectWithData:data];
    }
    
    return extendedData;
}

- (void)getVideoDataForKey:(NSString *)key withBlock:(void (^)(NSData *videoData))block {
    if (!key || !block) return;
    
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSData *data = [self getVideoDataForKey:key];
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
    
    return HJVideoFileNameForKey(key);
}

+ (unsigned long long)getFileSizeForKey:(NSString *)key {
    if (!key) return 0;
    NSString *path = [[HJVideoCache sharedCache] getPathForKey:key];
    if (!path) return 0;
    
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    return [[attributes objectForKey:NSFileSize] unsignedLongLongValue];
}

#pragma mark - Private

- (void)videoFileRepresentation:(PHAsset *)asset handler:(void (^)(NSURL *fileURL))handler {
    if (!asset) return;
    
    [HJVideoCache getVideoWithAsset:asset progressHandler:nil completion:^(AVPlayerItem *playerItem, NSDictionary *info) {
        NSURL *url = nil;
        // slow-motion / edited videos are AVComposition, which has no URL
        if ([playerItem.asset isKindOfClass:[AVURLAsset class]]) {
            url = ((AVURLAsset *)playerItem.asset).URL;
            if (!url.isFileURL) url = nil;
        }
        if (handler) {
            handler(url);
        }
    }];
}

/// Exports into a temp file (not into the cache directory, so a half written file is never visible there).
- (void)exportVideo:(PHAsset *)video handler:(void (^)(NSString *exportedPath))handler {
    if (!video) return;
    
    NSString *name = [NSString stringWithFormat:@"HJVideoCache-%@.mp4", [NSUUID UUID].UUIDString];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
    
    [HJVideoCache getVideoWithAsset:video progressHandler:nil completion:^(AVPlayerItem *playerItem, NSDictionary *info) {
        AVAsset *asset = playerItem.asset;
        NSString *quality = AVAssetExportPresetMediumQuality;
        if (!asset || ![[AVAssetExportSession exportPresetsCompatibleWithAsset:asset] containsObject:quality]) {
            if (handler) handler(nil);
            return;
        }
        
        AVAssetExportSession *exportSession = [[AVAssetExportSession alloc] initWithAsset:asset presetName:quality];
        exportSession.outputURL = [NSURL fileURLWithPath:path];
        exportSession.shouldOptimizeForNetworkUse = YES;
        exportSession.outputFileType = AVFileTypeMPEG4;
        [exportSession exportAsynchronouslyWithCompletionHandler:^{
            // Completed, Failed and Cancelled must all reach the caller
            BOOL ok = exportSession.status == AVAssetExportSessionStatusCompleted;
            if (!ok) [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
            if (handler) handler(ok ? path : nil);
        }];
    }];
}

+ (void)getVideoWithAsset:(PHAsset *)asset
          progressHandler:(void (^)(double progress, NSError *error, BOOL *stop, NSDictionary *info))progressHandler
               completion:(void (^)(AVPlayerItem *playerItem, NSDictionary *info))completion {
    PHVideoRequestOptions *option = [[PHVideoRequestOptions alloc] init];
    option.networkAccessAllowed = YES;
    option.progressHandler = ^(double progress, NSError *error, BOOL *stop, NSDictionary *info) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (progressHandler) {
                progressHandler(progress, error, stop, info);
            }
        });
    };
    [[PHImageManager defaultManager] requestPlayerItemForVideo:asset
                                                       options:option
                                                 resultHandler:^(AVPlayerItem *playerItem, NSDictionary *info) {
        if (completion) completion(playerItem,info);
    }];
}

+ (UIImage *)getImageForVideo:(NSURL *)videoURL {
    if (!videoURL) return nil;
    
    AVURLAsset *asset = [[AVURLAsset alloc] initWithURL:videoURL options:nil];
    if (!asset) return nil;
    
    AVAssetImageGenerator *assetImageGenerator = [[AVAssetImageGenerator alloc] initWithAsset:asset];
    assetImageGenerator.appliesPreferredTrackTransform = YES;
    assetImageGenerator.apertureMode = AVAssetImageGeneratorApertureModeEncodedPixels;
    
    CFTimeInterval imageTime = 0;
    NSError *error = nil;
    CGImageRef imageRef = [assetImageGenerator copyCGImageAtTime:CMTimeMake(imageTime, 60) actualTime:NULL error:&error];
    if (!imageRef) return nil;
    
    UIImage *image = [[UIImage alloc] initWithCGImage:imageRef];
    CGImageRelease(imageRef); // "copy" returns a +1 reference
    return image;
}

+ (void)generateImageFromVideo:(NSURL *)url
                     completed:(void (^)(UIImage * _Nullable image, BOOL isSucc))completed {
    if (!url) {
        if (completed) {
            completed(nil, NO);
        }
        return;
    }
    
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        AVURLAsset *asset = [[AVURLAsset alloc] initWithURL:url options:nil];
        if (!asset.isExportable) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completed) {
                    completed(nil, NO);
                }
            });
            return;
        }
        
        AVAssetImageGenerator *generator = [[AVAssetImageGenerator alloc] initWithAsset:asset];
        generator.appliesPreferredTrackTransform = YES;
        generator.apertureMode = AVAssetImageGeneratorApertureModeEncodedPixels;
        [generator generateCGImagesAsynchronouslyForTimes:@[[NSValue valueWithCMTime:CMTimeMake(2, 1)]]
                                        completionHandler:^(CMTime requestedTime, CGImageRef  _Nullable image, CMTime actualTime, AVAssetImageGeneratorResult result, NSError * _Nullable error) {
            // Referencing the generator keeps it alive until this callback fires.
            (void)[generator self];
            // The CGImage is only valid inside this callback: build the UIImage here.
            UIImage *uiImage = (image && result == AVAssetImageGeneratorSucceeded) ? [[UIImage alloc] initWithCGImage:image] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completed) {
                    completed(uiImage, uiImage != nil);
                }
            });
        }];
    });
}

@end
