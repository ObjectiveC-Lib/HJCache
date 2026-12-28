//
//  HJCommonCache+SDAdditions.m
//  HJCache
//
//  Created by navy on 2021/3/19.
//

#import "HJCommonCache+SDAdditions.h"
#import "HJMemoryCache+SDAdditions.h"
#import "HJDiskCache+SDAdditions.h"
#import <objc/runtime.h>
#import <os/lock.h>

@interface HJDiskCache ()
- (nullable NSString *)_customFilenameForKey:(NSString *)key size:(unsigned long long)size;
- (BOOL)_storeArchivedValue:(NSData *)value extendedData:(nullable NSData *)extendedData
                     forKey:(NSString *)key filename:(nullable NSString *)filename;
- (void)_readAsync:(dispatch_block_t)block;
- (void)_readSync:(dispatch_block_t)block;
- (void)_writeAsync:(dispatch_block_t)block;
@end

/// Memory / disk consistency of HJCommonCache (HJCommonCache.m, not public): the bridge's writes bump the key's
/// generation for as long as they are in progress, and a disk query fills memory only if none overlapped it.
@interface HJCommonCache ()
- (uint64_t)_beginWriteForKey:(NSString *)key;
- (void)_endWriteForKey:(NSString *)key;
- (void)_beginWriteAll;
- (void)_endWriteAll;
- (BOOL)_readSnapshotForKey:(NSString *)key generation:(uint64_t *)generation;
- (void)_cacheObject:(id)object forKey:(NSString *)key cost:(NSUInteger)cost snapshot:(uint64_t)generation replace:(BOOL)replace;
/// Ordered writes (sequence number per key, removeAll epoch), shared with HJCommonCache's own writes.
- (id)_beginWriteTokenForKey:(NSString *)key
                memoryObject:(nullable id)object
                        cost:(NSUInteger)cost
                updateMemory:(BOOL)updateMemory;
- (void)_finishWriteToken:(id)token diskChange:(nullable BOOL (^)(void))diskChange;
- (void)_removeMemoryReplacedByToken:(id)token;
- (void)_removeAllQueued:(BOOL)queued clearMemory:(BOOL)clearMemory
              diskChange:(BOOL (^)(void))change completion:(nullable dispatch_block_t)completion;
@end

/// Implemented in HJDiskCache+SDAdditions.m, not public.
@interface HJDiskCache (SDAdditionsData)
- (BOOL)_removeAllObjectsNow;
/// The image data as the bridge stores it (see HJSDUnwrapLegacyValue), with its extended data.
- (nullable NSData *)sd_dataForKey:(NSString *)key extendedData:(NSData * _Nullable * _Nullable)extendedData;
@end

static NSData * SDHJPluginCacheDataWithImageData(UIImage *image, NSData *imageData) {
    NSData *data = imageData;
    if (!data && [image conformsToProtocol:@protocol(SDAnimatedImage)]) {
        // If image is custom animated image class, prefer its original animated data
        data = [((id<SDAnimatedImage>)image) animatedImageData];
    }
    if (!data && image) {
        // Check image's associated image format, may return .undefined
        SDImageFormat format = image.sd_imageFormat;
        if (format == SDImageFormatUndefined) {
            // If image is animated, use GIF (APNG may be better, but has bugs before macOS 10.14)
            if (image.sd_isAnimated) {
                format = SDImageFormatGIF;
            } else {
                // If we do not have any data to detect image format, check whether it contains alpha channel to use PNG or JPEG format
                if ([SDImageCoderHelper CGImageContainsAlpha:image.CGImage]) {
                    format = SDImageFormatPNG;
                } else {
                    format = SDImageFormatJPEG;
                }
            }
        }
        data = [[SDImageCodersManager sharedManager] encodedDataWithImage:image format:format options:nil];
    }
    
    return data;
}


static NSData * SDHJPluginArchiveExtendedObject(id extendedObject) {
    if (![extendedObject conformsToProtocol:@protocol(NSCoding)]) return nil;
    NSError *error;
    NSData *extendedData = [NSKeyedArchiver archivedDataWithRootObject:extendedObject requiringSecureCoding:NO error:&error];
    if (error) {
        NSLog(@"NSKeyedArchiver archive failed with error: %@", error);
    }
    return extendedData;
}

static id SDHJPluginUnarchiveExtendedObject(NSData *extendedData) {
    NSError *error;
    NSKeyedUnarchiver *unarchiver = [[NSKeyedUnarchiver alloc] initForReadingFromData:extendedData error:&error];
    unarchiver.requiresSecureCoding = NO;
    id extendedObject = [unarchiver decodeTopLevelObjectForKey:NSKeyedArchiveRootObjectKey error:&error];
    if (error) {
        NSLog(@"NSKeyedUnarchiver unarchive failed with error: %@", error);
    }
    return extendedObject;
}

static os_unfair_lock SDHJPluginStateLock = OS_UNFAIR_LOCK_INIT;
static const void *SDHJPluginStateKey = &SDHJPluginStateKey;

static void SDHJPluginCallOnMain(SDWebImageNoParamsBlock block) {
    if (block) dispatch_async(dispatch_get_main_queue(), block);
}

/// Disk work of the SDImageCache interface, one per HJCommonCache.
///
/// - A store, removal or clear is an ordered write of HJCommonCache (sequence number per key, removeAll epoch): the
///   last one asked for wins on memory and disk, also against HJCommonCache's own writes of the same instance.
/// - Stores and removals run on `writeQueue` (serial), in the order they were asked for. Encoding an image does not
///   run there: it starts when the store is asked, on a shared queue of at most max(2, cores / 2) encodings
///   (SDHJPluginEncodeQueue), so the stores asked in a row encode in parallel. `writeQueue` takes each write
///   in turn, waits for its encoding if it is not done yet, and queues its disk change as a barrier on the disk
///   cache's queue: the disk changes keep the order of the calls, as before. Neither waits holds a lock or blocks
///   a query of another key.
/// - A clear's disk wipe is queued on the disk cache's queue when it is asked for (like removeAllObjectsWithBlock:),
///   so the writes asked for after it, the bridge's and HJCommonCache's sync ones, land after the wipe. A store or
///   removal asked before the clear and still on its way is dropped by the clear (removeAll epoch).
/// - Queries run on the disk cache's queue, concurrently. A query of a key with a store or removal still on its way
///   goes behind them on `writeQueue` first: a query asked after a store sees it, the synchronous ones too (they
///   wait). Other queries do not wait for unrelated writes. Such a query can see what was asked after it: a clear
///   (its wipe is not held up by the encoding), or a sync write of HJCommonCache.
@interface SDHJPluginIOState : NSObject {
@public
    dispatch_queue_t writeQueue;
    os_unfair_lock lock;
    NSCountedSet<NSString *> *pendingKeys;
    NSInteger pendingClears;
}
@end

static const void *const SDHJPluginWriteQueueKey = &SDHJPluginWriteQueueKey;

/// Set while a store's `prepare` runs (SDWebImage's coders, which may call back into the cache): a sync query from
/// there must not wait for writeQueue, which may be waiting for this very encoding.
static _Thread_local BOOL SDHJPluginInEncoding = NO;

/// Encodings of stores, shared by every HJCommonCache: bounded, so a burst of stores does not start a thread per
/// image (memory of the bitmaps and the encoded data at once). NSOperationQueue blocks no thread while full.
/// Half of the cores, user initiated (iPhone 17 Pro, 10 stores of 512px images to encode, 40 queries of other keys
/// at the same time): one at a time 177ms for the stores, query p50 2.7ms; every core 61ms but queries 30ms (the
/// encodings took the CPU from the queries' decoding); every core at utility 135ms / 3.0ms, and a sync query on the
/// main thread could wait for an encoding at a low QoS; half the cores 87ms / 3.8ms.
static NSOperationQueue *SDHJPluginEncodeQueue(void) {
    static NSOperationQueue *queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = [NSOperationQueue new];
        queue.name = @"com.hj.cache.sdbridge.encode";
        queue.maxConcurrentOperationCount = MAX(2, (NSInteger)[NSProcessInfo processInfo].activeProcessorCount / 2);
        queue.qualityOfService = NSQualityOfServiceUserInitiated;
    });
    return queue;
}

@implementation SDHJPluginIOState
- (instancetype)init {
    self = [super init];
    writeQueue = dispatch_queue_create("com.hj.cache.sdbridge.write",
                                       dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    dispatch_queue_set_specific(writeQueue, SDHJPluginWriteQueueKey, (__bridge void *)self, NULL);
    lock = OS_UNFAIR_LOCK_INIT;
    pendingKeys = [NSCountedSet new];
    return self;
}

- (BOOL)isPendingKey:(NSString *)key {
    os_unfair_lock_lock(&lock);
    BOOL pending = [pendingKeys countForObject:key] > 0;
    os_unfair_lock_unlock(&lock);
    return pending;
}

- (BOOL)isClearPending {
    os_unfair_lock_lock(&lock);
    BOOL pending = pendingClears > 0;
    os_unfair_lock_unlock(&lock);
    return pending;
}

/// `key` nil: a clear.
- (void)setPending:(BOOL)pending key:(NSString *)key {
    os_unfair_lock_lock(&lock);
    if (!key) {
        pendingClears += pending ? 1 : -1;
    } else if (pending) {
        [pendingKeys addObject:key];
    } else {
        [pendingKeys removeObject:key];
    }
    os_unfair_lock_unlock(&lock);
}

- (BOOL)isOnWriteQueue {
    return dispatch_get_specific(SDHJPluginWriteQueueKey) == (__bridge void *)self;
}
@end

@implementation HJCommonCache (SDAdditions)

- (SDHJPluginIOState *)sd_ioState {
    os_unfair_lock_lock(&SDHJPluginStateLock);
    SDHJPluginIOState *state = objc_getAssociatedObject(self, SDHJPluginStateKey);
    if (!state) {
        state = [SDHJPluginIOState new];
        objc_setAssociatedObject(self, SDHJPluginStateKey, state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    os_unfair_lock_unlock(&SDHJPluginStateLock);
    return state;
}

/// Queues an ordered write of `key` taken with `_beginWriteTokenForKey:`. `prepare` (encoding) starts at once on the
/// encode queue, in parallel with the other writes' and without holding up queries; on `writeQueue`, in the order
/// of the calls, the write waits for it, then applies the disk change as a barrier on the disk cache's queue
/// (skipped if a later write of the key succeeded or a clear was requested). Then `completion` is called on the main queue.
/// `dropMemory`: once stored, the entry that was in memory when the write was asked for goes.
- (void)sd_writeToken:(id)token
               forKey:(NSString *)key
           dropMemory:(BOOL)dropMemory
              prepare:(nullable NSArray<NSData *> * (^)(void))prepare
           completion:(SDWebImageNoParamsBlock)completion {
    SDHJPluginIOState *state = [self sd_ioState];
    HJDiskCache *diskCache = self.diskCache;
    [state setPending:YES key:key];
    // the result of `prepare`, written by the encode queue before it leaves the group, read after the wait
    __block NSArray<NSData *> *prepared = nil;
    dispatch_group_t encoded = nil;
    BOOL removing = prepare == nil;
    if (prepare) {
        encoded = dispatch_group_create();
        dispatch_group_enter(encoded);
        [SDHJPluginEncodeQueue() addOperationWithBlock:^{
            @autoreleasepool {
                SDHJPluginInEncoding = YES;
                prepared = prepare();
                SDHJPluginInEncoding = NO;
            }
            dispatch_group_leave(encoded);
        }];
    }
    dispatch_async(state->writeQueue, ^{
        // the encoding does not depend on writeQueue (nor on the disk queue): no deadlock
        if (encoded) dispatch_group_wait(encoded, DISPATCH_TIME_FOREVER);
        // queued before this block returns: a query that went behind it on writeQueue reads after the change
        [diskCache _writeAsync:^{
            @autoreleasepool {
                NSData *data = prepared.firstObject;
                NSString *filename = [diskCache _customFilenameForKey:key size:data.length];
                __block BOOL stored = NO;
                [self _finishWriteToken:token diskChange:^BOOL{
                    if (removing) return [diskCache storeObject:nil forKey:key];
                    if (!data) return NO;
                    NSData *extendedData = prepared.count > 1 ? prepared[1] : nil;
                    return stored = [diskCache _storeArchivedValue:data extendedData:extendedData forKey:key filename:filename];
                }];
                if (stored && dropMemory) [self _removeMemoryReplacedByToken:token];
            }
            // after the change: a query that no longer sees the key as pending reads the new state
            [state setPending:NO key:key];
            SDHJPluginCallOnMain(completion);
        }];
    });
}

/// Runs `block` on the disk cache's queue, behind the writes of `key` (or a clear) still on their way.
- (void)sd_readForKey:(NSString *)key block:(dispatch_block_t)block {
    SDHJPluginIOState *state = [self sd_ioState];
    HJDiskCache *diskCache = self.diskCache;
    dispatch_block_t read = ^{
        @autoreleasepool { block(); }
    };
    if ([state isPendingKey:key]) {
        // behind the writes asked for before this query: they queue their disk change before their block ends
        dispatch_async(state->writeQueue, ^{ [diskCache _readAsync:read]; });
    } else {
        [diskCache _readAsync:read];
    }
}

/// The same, on the calling thread: waits for the writes of `key` (or a clear) still on their way.
/// Called from `writeQueue`, an encoding or the disk queue (e.g. from a callback) it does not wait for what runs
/// there after it.
- (void)sd_readSyncForKey:(NSString *)key block:(dispatch_block_t)block {
    SDHJPluginIOState *state = [self sd_ioState];
    if ([state isPendingKey:key]) {
        // their disk changes are queued now; from writeQueue or an encoding it does not wait (it would wait for itself)
        if (!state.isOnWriteQueue && !SDHJPluginInEncoding) dispatch_sync(state->writeQueue, ^{});
        [self.diskCache _readSync:block];
    } else if ([state isClearPending]) {
        [self.diskCache _readSync:block]; // behind the wipe
    } else {
        block();
    }
}

- (id<SDWebImageOperation>)queryImageForKey:(NSString *)key
                                    options:(SDWebImageOptions)options
                                    context:(SDWebImageContext *)context
                                 completion:(SDImageCacheQueryCompletionBlock)doneBlock {
    return [self queryImageForKey:key options:options context:context cacheType:SDImageCacheTypeAll completion:doneBlock];
}

- (id<SDWebImageOperation>)queryImageForKey:(NSString *)key
                                    options:(SDWebImageOptions)options
                                    context:(SDWebImageContext *)context
                                  cacheType:(SDImageCacheType)queryCacheType
                                 completion:(SDImageCacheQueryCompletionBlock)doneBlock {
    key = [key copy];
    if (!key) {
        if (doneBlock) {
            doneBlock(nil, nil, SDImageCacheTypeNone);
        }
        return nil;
    }
    // Invalid cache type
    if (queryCacheType == SDImageCacheTypeNone) {
        if (doneBlock) {
            doneBlock(nil, nil, SDImageCacheTypeNone);
        }
        return nil;
    }
    
    // `options` are SDWebImageOptions (SDImageCache converts them to SDImageCacheOptions itself)
    // First check the in-memory cache...
    UIImage *image;
    if (queryCacheType != SDImageCacheTypeDisk) {
        image = [self.memoryCache objectForKey:key];
    }
    
    if (image) {
        if (options & SDWebImageDecodeFirstFrameOnly) {
            // Ensure static image
            Class animatedImageClass = image.class;
            if (image.sd_isAnimated || ([animatedImageClass isSubclassOfClass:[UIImage class]] && [animatedImageClass conformsToProtocol:@protocol(SDAnimatedImage)])) {
#if SD_MAC
                image = [[NSImage alloc] initWithCGImage:image.CGImage scale:image.scale orientation:kCGImagePropertyOrientationUp];
#else
                image = [[UIImage alloc] initWithCGImage:image.CGImage scale:image.scale orientation:image.imageOrientation];
#endif
            }
        } else if (options & SDWebImageMatchAnimatedImageClass) {
            // Check image class matching
            Class animatedImageClass = image.class;
            Class desiredImageClass = context[SDWebImageContextAnimatedImageClass];
            if (desiredImageClass && ![animatedImageClass isSubclassOfClass:desiredImageClass]) {
                image = nil;
            }
        }
    }
    
    BOOL shouldQueryMemoryOnly = (queryCacheType == SDImageCacheTypeMemory) || (image && !(options & SDWebImageQueryMemoryData));
    if (shouldQueryMemoryOnly) {
        if (doneBlock) {
            doneBlock(image, nil, SDImageCacheTypeMemory);
        }
        return nil;
    }
    
    // Second check the disk cache...
    NSOperation *operation = [NSOperation new];
    // Check whether we need to synchronously query disk
    // 1. in-memory cache hit & memoryDataSync
    // 2. in-memory cache miss & diskDataSync
    BOOL shouldQueryDiskSync = ((image && options & SDWebImageQueryMemoryDataSync) ||
                                (!image && options & SDWebImageQueryDiskDataSync));
    // Reads the data and decodes it (when the memory cache missed). Returns the image to hand to `doneBlock`.
    UIImage *(^queryDiskBlock)(NSData **) = ^UIImage *(NSData **outData) {
        // before the disk read: a store, removal or clear that overlaps it keeps the decoded image out of memory
        uint64_t generation = 0;
        BOOL snapshotValid = [self _readSnapshotForKey:key generation:&generation];
        NSData *extendedData = nil;
        NSData *diskData = [self.diskCache sd_dataForKey:key extendedData:&extendedData];
        *outData = diskData;
        if (image) {
            // the image is from in-memory cache, but need image data
            return image;
        }
        if (!diskData) return nil;
        BOOL shouldCacheToMemory = YES;
        if (context[SDWebImageContextStoreCacheType]) {
            SDImageCacheType cacheType = [context[SDWebImageContextStoreCacheType] integerValue];
            shouldCacheToMemory = (cacheType == SDImageCacheTypeAll || cacheType == SDImageCacheTypeMemory);
        }
        // decode image data only if in-memory cache missed
        UIImage *diskImage = SDImageCacheDecodeImageData(diskData, key, options, context);
        if (diskImage && extendedData.length) {
            diskImage.sd_extendedObject = SDHJPluginUnarchiveExtendedObject(extendedData);
        }
        if (shouldCacheToMemory && diskImage && snapshotValid) {
            NSUInteger cost = diskImage.sd_memoryCost;
            // replaces what memory has, like SDImageCache (e.g. an image of another class)
            [self _cacheObject:diskImage forKey:key cost:cost snapshot:generation replace:YES];
        }
        return diskImage;
    };
    
    if (shouldQueryDiskSync) {
        __block NSData *diskData = nil;
        __block UIImage *diskImage;
        // waits for a store / removal / clear of the key still on its way: the query sees what was asked before it
        [self sd_readSyncForKey:key block:^{
            @autoreleasepool {
                NSData *data = nil;
                diskImage = queryDiskBlock(&data);
                diskData = data;
            }
        }];
        if (doneBlock) {
            doneBlock(diskImage, diskData, SDImageCacheTypeDisk);
        }
        return operation;
    }
    
    [self sd_readForKey:key block:^{
        if (operation.isCancelled) {
            // cancelled before the disk was read: report it once, on the main queue, like SDImageCache
            if (doneBlock) SDHJPluginCallOnMain(^{ doneBlock(nil, nil, SDImageCacheTypeNone); });
            return;
        }
        NSData *diskData = nil;
        UIImage *diskImage = queryDiskBlock(&diskData);
        if (doneBlock) {
            SDHJPluginCallOnMain(^{
                // a cancel that came while the disk was read still wins
                if (operation.isCancelled) {
                    doneBlock(nil, nil, SDImageCacheTypeNone);
                } else {
                    doneBlock(diskImage, diskData, SDImageCacheTypeDisk);
                }
            });
        }
    }];
    
    return operation;
}


- (void)storeImage:(UIImage *)image imageData:(NSData *)imageData forKey:(NSString *)key cacheType:(SDImageCacheType)cacheType completion:(SDWebImageNoParamsBlock)completionBlock {
    key = [key copy];
    if (!key || (cacheType != SDImageCacheTypeMemory && cacheType != SDImageCacheTypeDisk && cacheType != SDImageCacheTypeAll)) {
        if (completionBlock) {
            completionBlock();
        }
        return;
    }
    HJMemoryCache *memoryCache = self.memoryCache;
    BOOL updateMemory = image && cacheType != SDImageCacheTypeDisk;
    NSUInteger cost = updateMemory ? image.sd_memoryCost : 0;
    if (cacheType == SDImageCacheTypeMemory) {
        // memory only: not an ordered disk write (it must not cancel a store of the disk still on its way)
        [self _beginWriteForKey:key];
        if (updateMemory) [memoryCache setObject:image forKey:key cost:cost];
        [self _endWriteForKey:key];
        if (completionBlock) {
            completionBlock();
        }
        return;
    }
    imageData = [imageData copy]; // used later, on the encode queue
    // archived now: the object, or what it holds, may be another by the time the image is encoded
    NSData *extendedData = image ? SDHJPluginArchiveExtendedObject(image.sd_extendedObject) : nil;
    // the turn is taken now (memory changed in it), the disk is changed once encoded
    id token = [self _beginWriteTokenForKey:key memoryObject:image cost:cost updateMemory:updateMemory];
    // data alone: there is no image to put in memory, but the one there is of the data that this replaces
    [self sd_writeToken:token forKey:key dropMemory:!image && cacheType == SDImageCacheTypeAll prepare:^NSArray<NSData *> *{
        // encoded (when there is no data) before the barrier: queries go on meanwhile
        NSData *data = SDHJPluginCacheDataWithImageData(image, imageData);
        if (!data) return nil; // SDImageCache does not remove the entry if `data` is nil
        return extendedData ? @[data, extendedData] : @[data];
    } completion:completionBlock];
}

- (void)removeImageForKey:(NSString *)key cacheType:(SDImageCacheType)cacheType completion:(SDWebImageNoParamsBlock)completionBlock {
    key = [key copy];
    if (!key || (cacheType != SDImageCacheTypeMemory && cacheType != SDImageCacheTypeDisk && cacheType != SDImageCacheTypeAll)) {
        if (completionBlock) {
            completionBlock();
        }
        return;
    }
    HJMemoryCache *memoryCache = self.memoryCache;
    if (cacheType == SDImageCacheTypeMemory) {
        [self _beginWriteForKey:key];
        [memoryCache removeObjectForKey:key];
        [self _endWriteForKey:key];
        if (completionBlock) {
            completionBlock();
        }
        return;
    }
    id token = [self _beginWriteTokenForKey:key memoryObject:nil cost:0 updateMemory:cacheType == SDImageCacheTypeAll];
    [self sd_writeToken:token forKey:key dropMemory:NO prepare:nil completion:completionBlock];
}

- (void)containsImageForKey:(NSString *)key cacheType:(SDImageCacheType)cacheType completion:(SDImageCacheContainsCompletionBlock)completionBlock {
    key = [key copy];
    if (!key || (cacheType != SDImageCacheTypeMemory && cacheType != SDImageCacheTypeDisk && cacheType != SDImageCacheTypeAll)) {
        if (completionBlock) {
            completionBlock(SDImageCacheTypeNone);
        }
        return;
    }
    if (cacheType == SDImageCacheTypeMemory || cacheType == SDImageCacheTypeAll) {
        BOOL isInMemoryCache = [self.memoryCache containsObjectForKey:key];
        if (isInMemoryCache || cacheType == SDImageCacheTypeMemory) {
            if (completionBlock) {
                completionBlock(isInMemoryCache ? SDImageCacheTypeMemory : SDImageCacheTypeNone);
            }
            return;
        }
    }
    [self sd_readForKey:key block:^{
        BOOL contains = [self.diskCache containsObjectForKey:key];
        if (completionBlock) {
            SDHJPluginCallOnMain(^{ completionBlock(contains ? SDImageCacheTypeDisk : SDImageCacheTypeNone); });
        }
    }];
}

- (void)clearWithCacheType:(SDImageCacheType)cacheType completion:(SDWebImageNoParamsBlock)completionBlock {
    if (cacheType != SDImageCacheTypeMemory && cacheType != SDImageCacheTypeDisk && cacheType != SDImageCacheTypeAll) {
        if (completionBlock) {
            completionBlock();
        }
        return;
    }
    if (cacheType == SDImageCacheTypeMemory) {
        [self _beginWriteAll];
        [self.memoryCache removeAllObjects];
        [self _endWriteAll];
        if (completionBlock) {
            completionBlock();
        }
        return;
    }
    // A removeAll of HJCommonCache: the epoch now, the wipe queued now on the disk cache's queue, so every write
    // asked for after this lands after the wipe and none asked before it lands after it.
    SDHJPluginIOState *state = [self sd_ioState];
    HJDiskCache *diskCache = self.diskCache;
    [state setPending:YES key:nil];
    [self _removeAllQueued:YES clearMemory:(cacheType == SDImageCacheTypeAll) diskChange:^BOOL{
        return [diskCache _removeAllObjectsNow];
    } completion:^{
        [state setPending:NO key:nil];
        SDHJPluginCallOnMain(completionBlock);
    }];
}

@end
