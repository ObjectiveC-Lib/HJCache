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
    return [NSKeyedArchiver archivedDataWithRootObject:videoData requiringSecureCoding:NO error:nil];
}

/// Reads what HJVideoArchivedExtendedData wrote (and what earlier versions wrote: the same keyed archive).
static id HJVideoUnarchivedExtendedData(NSData *data) {
    if (data.length == 0) return nil;
    NSKeyedUnarchiver *unarchiver = [[NSKeyedUnarchiver alloc] initForReadingFromData:data error:nil];
    unarchiver.requiresSecureCoding = NO;
    id object = [unarchiver decodeTopLevelObjectForKey:NSKeyedArchiveRootObjectKey error:nil];
    [unarchiver finishDecoding];
    return object;
}

/// Implemented in HJDiskCache.m: order of writes that change the disk later (see "Write order" there).
@interface _HJDiskWriteTicket : NSObject
@end
@interface _HJDiskWriteOrder : NSObject
- (_HJDiskWriteTicket *)beginWriteForKey:(NSString *)key;
- (void)endWrite:(_HJDiskWriteTicket *)ticket change:(nullable void (^)(void))change;
- (void)removeAllWithChange:(void (^)(void))change;
@end

@interface HJDiskCache ()
/// Implemented in HJDiskCache.m (see "Wrappers of one path"): 1 claimed, 0 already this format, -1 refused.
- (int)_claimFormat:(int)format fileNameBlock:(nullable NSString *(^)(NSString *key))fileNameBlock;
/// Implemented in HJDiskCache.m: the stored value and extended data, without unarchiving.
- (nullable HJKVStorageItem *)_itemForKey:(NSString *)key;
/// Implemented in HJDiskCache.m: stores `value` as is, in a file named `filename` when it is stored as a file.
- (BOOL)_setValue:(NSData *)value filename:(nullable NSString *)filename extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
- (BOOL)_setFileAtPath:(NSString *)path moveFile:(BOOL)moveFile filename:(nullable NSString *)filename
          extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
/// Implemented in HJDiskCache.m: shared by every wrapper of the path.
- (_HJDiskWriteOrder *)_writeOrder;
/// Implemented in HJDiskCache.m: the data file of an entry, nil when it is stored inline or absent.
- (nullable NSString *)_dataFilePathForKey:(NSString *)key;
/// Implemented in HJDiskCache.m: stored size of an entry (file or inline), 0 when absent.
- (unsigned long long)_storedSizeForKey:(NSString *)key;
/// Implemented in HJDiskCache.m: reads only the extended data of an entry.
- (nullable NSData *)_extendedDataForKey:(NSString *)key;
@end

@interface HJVideoCache ()
@property (copy, nullable) NSString *path;
- (void)videoFileRepresentation:(PHAsset *)asset handler:(void (^)(NSURL * _Nullable fileURL))handler;
- (void)storeAsset:(PHAsset *)video videoData:(nullable NSData *)videoData forKey:(NSString *)key
            ticket:(_HJDiskWriteTicket *)ticket completion:(nullable void(^)(BOOL stored))completion;
- (void)exportVideo:(PHAsset *)video handler:(void (^)(NSString * _Nullable path, BOOL temporary))handler;
@end


#pragma mark - Asset to file (shared with HJResourceCache, declared there)

/*
 Asset to file
 -------------
 `HJVideoAssetStorage` chooses how an AVAsset of the photo library becomes a file: a medium quality export (the
 default, as before), the asset's own file, or an export without re-encoding. `handler` gets the file and its
 extension, and whether the file is a temporary one the caller owns (an export: move it into the cache, delete it
 if not moved) or the asset's own file (copy it, never move or delete it); nil when nothing worked. Exports go to
 temporary files, so a half written file is never in a cache directory.
 */
static void HJVideoExport(AVAsset *asset, NSString *preset, void (^handler)(NSString *, NSString *, BOOL)) {
    // Passthrough is not always in the compatible presets (it is not on the simulator), though it exports: its
    // failure is reported by the export itself
    BOOL passthrough = [preset isEqualToString:AVAssetExportPresetPassthrough];
    if (!asset || (!passthrough && ![[AVAssetExportSession exportPresetsCompatibleWithAsset:asset] containsObject:preset])) {
        handler(nil, nil, NO);
        return;
    }
    AVAssetExportSession *session = [[AVAssetExportSession alloc] initWithAsset:asset presetName:preset];
    if (!session) { handler(nil, nil, NO); return; }
    AVFileType fileType = AVFileTypeMPEG4;
    NSString *ext = @"mp4";
    if (passthrough && ![session.supportedFileTypes containsObject:AVFileTypeMPEG4]) {
        // tracks MP4 cannot hold as they are (e.g. some audio formats): the QuickTime container holds them all
        fileType = [session.supportedFileTypes containsObject:AVFileTypeQuickTimeMovie] ? AVFileTypeQuickTimeMovie : session.supportedFileTypes.firstObject;
        ext = [fileType isEqualToString:AVFileTypeQuickTimeMovie] ? @"mov" : nil;
        if (!fileType || !ext) { handler(nil, nil, NO); return; }
    }
    NSString *name = [NSString stringWithFormat:@"HJCacheVideo-%@.%@", [NSUUID UUID].UUIDString, ext];
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
    session.outputURL = [NSURL fileURLWithPath:path];
    session.outputFileType = fileType;
    session.shouldOptimizeForNetworkUse = YES;
    [session exportAsynchronouslyWithCompletionHandler:^{
        // Completed, Failed and Cancelled must all reach the caller
        BOOL ok = session.status == AVAssetExportSessionStatusCompleted;
        if (!ok) [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
        handler(ok ? path : nil, ok ? ext : nil, ok);
    }];
}

void _HJVideoFileForAsset(AVAsset *asset, HJVideoAssetStorage storage,
                          void (^handler)(NSString *path, NSString *ext, BOOL temporary)) {
    if (storage == HJVideoAssetStorageOriginal) {
        NSURL *url = [asset isKindOfClass:[AVURLAsset class]] ? ((AVURLAsset *)asset).URL : nil;
        if (url.isFileURL && [[NSFileManager defaultManager] isReadableFileAtPath:url.path]) {
            NSString *ext = url.pathExtension.lowercaseString;
            handler(url.path, ext.length ? ext : @"mp4", NO);
            return;
        }
        storage = HJVideoAssetStoragePassthrough;
    }
    NSString *preset = storage == HJVideoAssetStoragePassthrough ? AVAssetExportPresetPassthrough : AVAssetExportPresetMediumQuality;
    HJVideoExport(asset, preset, handler);
}

/// Write completions run once, on a global queue (not on the export or IO queues).
static inline void HJVideoCacheCallBack(void (^completion)(BOOL stored), BOOL stored) {
    if (completion) dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{ completion(stored); });
}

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
    // raw video data; refused when the path holds HJCommonCache's archived objects (see HJDiskCache.m)
    if ([diskCache _claimFormat:2 fileNameBlock:^NSString *(NSString *key) { return HJVideoFileNameForKey(key); }] < 0) return nil;
    if (!diskCache.name) diskCache.name = name;
    
    self = [super init];
    _diskCache = diskCache;
    _path = [path copy];
    return self;
}

#pragma mark - Access Methods

- (void)setVideo:(PHAsset *)video forKey:(NSString *)key {
    [self setVideo:video videoData:nil forKey:key withType:HJCachesTypeDisk withBlock:nil];
}

- (void)setVideo:(PHAsset *)video videoData:(NSData *)videoData forKey:(NSString *)key withType:(HJCachesType)type withBlock:(nullable void(^)(void))block {
    [self setVideo:video videoData:videoData forKey:key withType:type completion:block ? ^(BOOL stored) { block(); } : nil];
}

- (void)setVideo:(PHAsset *)video videoData:(NSData *)videoData forKey:(NSString *)key withType:(HJCachesType)type
      completion:(nullable void(^)(BOOL stored))completion {
    if (!key || video == nil) { HJVideoCacheCallBack(completion, NO); return; }
    
    // The turn is taken now, the disk is changed once exported: a later write or removal of the key wins
    // even if this one is still exporting (see "Write order" in HJDiskCache.m).
    _HJDiskWriteOrder *order = [_diskCache _writeOrder];
    _HJDiskWriteTicket *ticket = [order beginWriteForKey:key];
    __weak typeof(self) _self = self;
    dispatch_async(HJCacheVideoCacheIOQueue(), ^{
        __strong typeof(_self) self = _self;
        if (!self) {
            [order endWrite:ticket change:nil];
            HJVideoCacheCallBack(completion, NO);
            return;
        }
        [self storeAsset:video videoData:videoData forKey:key ticket:ticket completion:completion];
    });
}

- (void)setVideoWithPath:(nullable NSString *)path
               videoData:(nullable NSData *)videoData
                  forKey:(NSString *)key
                withType:(HJCachesType)type
               withBlock:(nullable void(^)(void))block {
    [self setVideoWithPath:path videoData:videoData forKey:key withType:type completion:block ? ^(BOOL stored) { block(); } : nil];
}

- (void)setVideoWithPath:(nullable NSString *)path
               videoData:(nullable NSData *)videoData
                  forKey:(NSString *)key
                withType:(HJCachesType)type
              completion:(nullable void(^)(BOOL stored))completion {
    if (!key || path == nil) { HJVideoCacheCallBack(completion, NO); return; }
    
    HJDiskCache *diskCache = _diskCache;
    _HJDiskWriteOrder *order = [diskCache _writeOrder];
    _HJDiskWriteTicket *ticket = [order beginWriteForKey:key]; // in turn, see setVideo:
    __weak typeof(self) _self = self;
    dispatch_async(HJCacheVideoCacheIOQueue(), ^{
        __strong typeof(_self) self = _self;
        if (!self) {
            [order endWrite:ticket change:nil];
            HJVideoCacheCallBack(completion, NO);
            return;
        }
        
        // A plain file path: clone the file into the cache (APFS), its bytes never go through memory.
        if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
            // YES unless the change ran and failed: one skipped because a later write replaced it is not a failure
            __block BOOL ok = YES;
            [order endWrite:ticket change:^{
                ok = [diskCache _setFileAtPath:path moveFile:NO filename:HJVideoFileNameForKey(key) extendedData:HJVideoArchivedExtendedData(videoData) forKey:key];
            }];
            HJVideoCacheCallBack(completion, ok);
            return;
        }
        
        // Otherwise treat it as an assets-library URL string (deprecated API).
        NSURL *assetURL = [NSURL URLWithString:path];
        if (!assetURL) {
            [order endWrite:ticket change:nil];
            HJVideoCacheCallBack(completion, NO);
            return;
        }
        // No replacement exists for assets-library URLs: kept for the callers that still pass them.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        PHFetchResult *fetchResult = [PHAsset fetchAssetsWithALAssetURLs:@[assetURL] options:nil];
#pragma clang diagnostic pop
        PHAsset *asset = fetchResult.firstObject;
        if (!asset) {
            [order endWrite:ticket change:nil];
            HJVideoCacheCallBack(completion, NO);
            return;
        }
        
        [self exportVideo:asset handler:^(NSString *exportedPath, BOOL temporary) {
            if (!exportedPath) {
                [order endWrite:ticket change:nil];
                HJVideoCacheCallBack(completion, NO);
                return;
            }
            __block BOOL ok = YES; // as above
            [order endWrite:ticket change:^{
                ok = [diskCache _setFileAtPath:exportedPath moveFile:temporary filename:HJVideoFileNameForKey(key) extendedData:HJVideoArchivedExtendedData(videoData) forKey:key];
            }];
            // not moved (a later write won, or the move failed): the temp file is ours to delete
            if (temporary) [[NSFileManager defaultManager] removeItemAtPath:exportedPath error:NULL];
            HJVideoCacheCallBack(completion, ok);
        }];
    });
}

/// Exports the asset (per `assetStorage`) and moves the result into the cache. Falls back to the
/// original file of the asset when it cannot be exported.
/// Ends `ticket` with the disk change, whichever way the asset could be stored.
- (void)storeAsset:(PHAsset *)video videoData:(NSData *)videoData forKey:(NSString *)key
            ticket:(_HJDiskWriteTicket *)ticket completion:(nullable void(^)(BOOL stored))completion {
    NSData *extendedData = HJVideoArchivedExtendedData(videoData);
    HJDiskCache *diskCache = self.diskCache;
    _HJDiskWriteOrder *order = [diskCache _writeOrder];
    [self exportVideo:video handler:^(NSString *exportedPath, BOOL temporary) {
        // YES unless the change ran and failed: one skipped because a later write replaced it is not a failure
        if (exportedPath) {
            __block BOOL ok = YES;
            [order endWrite:ticket change:^{
                // the exported file is registered as is (moved, or the asset's own file cloned): no read back
                ok = [diskCache _setFileAtPath:exportedPath moveFile:temporary filename:HJVideoFileNameForKey(key) extendedData:extendedData forKey:key];
            }];
            // not moved (a later write won, or the move failed): the temp file is ours to delete
            if (temporary) [[NSFileManager defaultManager] removeItemAtPath:exportedPath error:NULL];
            HJVideoCacheCallBack(completion, ok);
            return;
        }
        [self videoFileRepresentation:video handler:^(NSURL *fileURL) {
            __block BOOL ok = fileURL != nil;
            [order endWrite:ticket change:^{
                ok = fileURL && [diskCache _setFileAtPath:fileURL.path moveFile:NO filename:HJVideoFileNameForKey(key) extendedData:extendedData forKey:key];
                // nothing usable: same as setting a nil object
                if (!ok) [diskCache removeObjectForKey:key];
            }];
            HJVideoCacheCallBack(completion, ok);
        }];
    }];
}

- (void)removeAllVideos {
    HJDiskCache *diskCache = _diskCache;
    [[diskCache _writeOrder] removeAllWithChange:^{ [diskCache removeAllObjects]; }];
}

- (void)removeVideoForKey:(NSString *)key {
    if (!key) return;
    // in turn: a write asked for earlier and still exporting does not land after this removal
    HJDiskCache *diskCache = _diskCache;
    _HJDiskWriteOrder *order = [diskCache _writeOrder];
    [order endWrite:[order beginWriteForKey:key] change:^{ [diskCache removeObjectForKey:key]; }];
}

- (BOOL)containsVideoForKey:(NSString *)key {
    if ([_diskCache containsObjectForKey:key]) return YES;
    return NO;
}

- (NSData *)getVideoForKey:(NSString *)key {
    if (!key) return nil;
    return [_diskCache _itemForKey:key].value;
}

- (void)getVideoForKey:(NSString *)key withBlock:(void(^)(NSData * _Nullable video, HJCachesType type))block {
    if (!block) return;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSData *video = nil;
        video = [self->_diskCache _itemForKey:key].value;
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
        extendedData = HJVideoUnarchivedExtendedData(data);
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
    
    // Small values (up to the inline threshold) live in the database and have no file:
    // only a file that holds the cached value is returned.
    return [_diskCache _dataFilePathForKey:key];
}

- (NSString *)getFileNameForKey:(NSString *)key {
    if (!key) return nil;
    
    return HJVideoFileNameForKey(key);
}

- (unsigned long long)getFileSizeForKey:(NSString *)key {
    if (!key) return 0;
    // also right for values stored inline in the database
    return [_diskCache _storedSizeForKey:key];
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
/// The file to store for the asset, per `assetStorage` (see "Asset to file"). `temporary`: the caller owns it.
/// The file name in the cache stays `<key>.mp4` (getFileNameForKey:), whatever the container.
- (void)exportVideo:(PHAsset *)video handler:(void (^)(NSString *path, BOOL temporary))handler {
    if (!video) return;
    HJVideoAssetStorage storage = self.assetStorage;
    [HJVideoCache getVideoWithAsset:video progressHandler:nil completion:^(AVPlayerItem *playerItem, NSDictionary *info) {
        _HJVideoFileForAsset(playerItem.asset, storage, ^(NSString *path, NSString *ext, BOOL temporary) {
            if (handler) handler(path, temporary);
        });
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
    return [self getImageForVideo:videoURL maximumSize:CGSizeZero];
}

/// maximumSize: the decoder scales the frame down (no full size bitmap); after the preferred track transform.
static AVAssetImageGenerator *HJVideoImageGenerator(AVAsset *asset, CGSize maximumSize) {
    AVAssetImageGenerator *generator = [[AVAssetImageGenerator alloc] initWithAsset:asset];
    generator.appliesPreferredTrackTransform = YES;
    generator.apertureMode = AVAssetImageGeneratorApertureModeEncodedPixels;
    if (maximumSize.width > 0 && maximumSize.height > 0) generator.maximumSize = maximumSize;
    return generator;
}

+ (UIImage *)getImageForVideo:(NSURL *)videoURL maximumSize:(CGSize)maximumSize {
    if (!videoURL) return nil;
    
    AVURLAsset *asset = [[AVURLAsset alloc] initWithURL:videoURL options:nil];
    if (!asset) return nil;
    
    AVAssetImageGenerator *assetImageGenerator = HJVideoImageGenerator(asset, maximumSize);
    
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
    [self _generateImageFromVideo:url maximumSize:CGSizeZero checkExportable:YES completed:completed];
}

+ (void)generateImageFromVideo:(NSURL *)url
                   maximumSize:(CGSize)maximumSize
                     completed:(void (^)(UIImage * _Nullable image, BOOL isSucc))completed {
    [self _generateImageFromVideo:url maximumSize:maximumSize checkExportable:NO completed:completed];
}

+ (void)_generateImageFromVideo:(NSURL *)url
                    maximumSize:(CGSize)maximumSize
                checkExportable:(BOOL)checkExportable
                      completed:(void (^)(UIImage * _Nullable image, BOOL isSucc))completed {
    if (!url) {
        if (completed) {
            completed(nil, NO);
        }
        return;
    }
    
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        AVURLAsset *asset = [[AVURLAsset alloc] initWithURL:url options:nil];
        if (checkExportable && !asset.isExportable) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completed) {
                    completed(nil, NO);
                }
            });
            return;
        }
        
        AVAssetImageGenerator *generator = HJVideoImageGenerator(asset, maximumSize);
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
