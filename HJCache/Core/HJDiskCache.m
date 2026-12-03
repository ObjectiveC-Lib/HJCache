//
//  HJDiskCache.m
//  HJCache
//
//  Created by navy on 2019/3/4.
//

#import "HJDiskCache.h"
#import "HJKVStorage.h"
#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonCrypto.h>
#import <objc/runtime.h>
#import <time.h>
#import <pthread/pthread.h>

static const int extended_data_key;

/// Delay used to merge manifest writes into one.
static const NSTimeInterval kHJManifestFlushDelay = 2.0;

/// Free disk space in bytes.
static int64_t _HJDiskSpaceFree(void) {
    NSError *error = nil;
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:NSHomeDirectory() error:&error];
    if (error) return -1;
    int64_t space = [[attrs objectForKey:NSFileSystemFreeSize] longLongValue];
    if (space < 0) space = -1;
    return space;
}

/// String's md5 hash.
#define HJ_MAX_FILE_EXTENSION_LENGTH (NAME_MAX - CC_MD5_DIGEST_LENGTH * 2 - 1)

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static inline NSString * _Nonnull _HJFileNameForKey(NSString * _Nullable key) {
    const char *str = key.UTF8String;
    if (str == NULL) {
        str = "";
    }
    unsigned char r[CC_MD5_DIGEST_LENGTH];
    CC_MD5(str, (CC_LONG)strlen(str), r);
    
    static NSCharacterSet *urlSyntax;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableCharacterSet *set = [NSMutableCharacterSet characterSetWithCharactersInString:@":?#;%"];
        [set formUnionWithCharacterSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        urlSyntax = [set copy];
    });
    // Only a key with URL syntax (scheme, query, fragment...) needs NSURL to find its path extension.
    NSString *ext = nil;
    if (key && [key rangeOfCharacterFromSet:urlSyntax].location != NSNotFound) {
        NSURL *keyURL = [NSURL URLWithString:key];
        ext = keyURL ? keyURL.pathExtension : key.pathExtension;
    } else {
        ext = key.pathExtension;
    }
    // File system has file name length limit, we need to check if ext is too long, we don't add it to the filename
    if (ext.length > HJ_MAX_FILE_EXTENSION_LENGTH) {
        ext = nil;
    }
    
    static const char table[] = "0123456789abcdef";
    char hex[CC_MD5_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) {
        hex[i * 2] = table[r[i] >> 4];
        hex[i * 2 + 1] = table[r[i] & 0x0F];
    }
    NSString *filename = [[NSString alloc] initWithBytes:hex length:sizeof(hex) encoding:NSASCIIStringEncoding];
    if (ext.length > 0) filename = [filename stringByAppendingFormat:@".%@", ext];
    return filename;
}
#pragma clang diagnostic pop


/// weak reference for all instances
static NSMapTable *_globalInstances;
static dispatch_semaphore_t _globalInstancesLock;

static void _HJDiskCacheInitGlobal(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        _globalInstancesLock = dispatch_semaphore_create(1);
        _globalInstances = [[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsStrongMemory valueOptions:NSPointerFunctionsWeakMemory capacity:0];
    });
}

static HJDiskCache *_HJDiskCacheGetGlobal(NSString *path) {
    if (path.length == 0) return nil;
    _HJDiskCacheInitGlobal();
    dispatch_semaphore_wait(_globalInstancesLock, DISPATCH_TIME_FOREVER);
    id cache = [_globalInstances objectForKey:path];
    dispatch_semaphore_signal(_globalInstancesLock);
    return cache;
}

static void _HJDiskCacheSetGlobal(HJDiskCache *cache) {
    if (cache.path.length == 0) return;
    _HJDiskCacheInitGlobal();
    dispatch_semaphore_wait(_globalInstancesLock, DISPATCH_TIME_FOREVER);
    [_globalInstances setObject:cache forKey:cache.path];
    dispatch_semaphore_signal(_globalInstancesLock);
}

@implementation HJDiskCache {
    HJKVStorage *_kv;
    pthread_mutex_t _lock;
    dispatch_queue_t _queue;
}

#pragma mark - Private

- (void)_trimRecursively {
    __weak typeof (self) _self = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(_autoTrimInterval * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        __strong typeof(_self) self = _self;
        if (!self) return;
        [self _trimInBackground];
        [self _trimRecursively];
    });
}

- (void)_trimInBackground {
    __weak typeof (self) _self = self;
    // HJKVStorage is thread safe: a background trim does not need to hold back reads
    dispatch_async(_queue, ^{
        __strong typeof (_self) self = _self;
        if (!self) return;
        [self _trimToCost:self.costLimit];
        [self _trimToCount:self.countLimit];
        [self _trimToAge:self.ageLimit];
        [self _trimToFreeDiskSpace:self.freeDiskSpaceLimit];
    });
}

- (void)_trimToCost:(NSUInteger)costLimit {
    if (costLimit >= INT_MAX) return;
    [_kv removeItemsToFitSize:(int)costLimit];
}

- (void)_trimToCount:(NSUInteger)countLimit {
    if (countLimit >= INT_MAX) return;
    [_kv removeItemsToFitCount:(int)countLimit];
}

- (void)_trimToAge:(NSTimeInterval)ageLimit {
    if (ageLimit <= 0) {
        [_kv removeAllItems];
        return;
    }
    long timestamp = time(NULL);
    if (timestamp <= ageLimit) return;
    long age = timestamp - ageLimit;
    if (age >= INT_MAX) return;
    [_kv removeitemsEarlierThanTime:(int)age];
}

- (void)_trimToFreeDiskSpace:(NSUInteger)targetFreeDiskSpace {
    if (targetFreeDiskSpace == 0) return;
    
    int64_t totalBytes = [_kv getItemsSize];
    if (totalBytes <= 0) return;
    
    int64_t diskFreeBytes = _HJDiskSpaceFree();
    if (diskFreeBytes < 0) return;
    
    int64_t needTrimBytes = targetFreeDiskSpace - diskFreeBytes;
    if (needTrimBytes <= 0) return;
    
    int64_t costLimit = totalBytes - needTrimBytes;
    if (costLimit < 0) costLimit = 0;
    [self _trimToCost:(int)costLimit];
}

- (NSString *)_filenameForKey:(NSString *)key {
    NSString *filename = nil;
    if (_customFileNameBlock)  filename = _customFileNameBlock(key);
    if (!filename) filename = _HJFileNameForKey(key);
    return filename;
}

- (void)_scheduleManifestFlush {
    __weak typeof(self) _self = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kHJManifestFlushDelay * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        __strong typeof(_self) self = _self;
        if (!self) return;
        [self->_kv flushManifest]; // serializes and writes outside of the storage lock
    });
}

- (void)_appDidEnterBackground {
    [_kv flushManifest];
}

- (void)_appWillBeTerminated {
    // `_kv` is read without a lock by the accessors, so it is kept (not set to nil) here.
    [_kv flushManifest];
}

- (void)_writeAsync:(dispatch_block_t)block {
    // writes are barriers: they keep their order, and a read queued after a write sees it
    dispatch_barrier_async(_queue, block);
}

- (void)_readAsync:(dispatch_block_t)block {
    // reads run concurrently with each other
    dispatch_async(_queue, block);
}

#pragma mark - Initializer

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIApplicationWillTerminateNotification object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIApplicationDidEnterBackgroundNotification object:nil];
    pthread_mutex_destroy(&_lock);
}

- (instancetype)init {
    @throw [NSException exceptionWithName:@"HJDiskCache init error"
                                   reason:@"HJDiskCache must be initialized with a path. Use 'initWithPath:' or 'initWithPath:inlineThreshold:' instead."
                                 userInfo:nil];
    return [self initWithPath:@"" inlineThreshold:0];
}

- (nullable instancetype)initWithPath:(NSString *)path {
    return [self initWithPath:path inlineThreshold:1024 * 20]; // 20KB
}

- (nullable instancetype)initWithPath:(NSString *)path inlineThreshold:(NSUInteger)threshold {
    self = [super init];
    if (!self) return nil;
    
    HJDiskCache *globalCache = _HJDiskCacheGetGlobal(path);
    if (globalCache) return globalCache;
    
    HJKVStorageType type;
    if (threshold == 0) {
        type = HJKVStorageTypeFile;
    } else if (threshold == NSUIntegerMax) {
        type = HJKVStorageTypeInline;
    } else {
        type = HJKVStorageTypeMixed;
    }
    
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:type];
    if (!kv) return nil;
    
    _kv = kv;
    _path = path;
    pthread_mutex_init(&_lock, NULL);
    _queue = dispatch_queue_create("com.hj.cache.disk", DISPATCH_QUEUE_CONCURRENT);
    _inlineThreshold = threshold;
    
    __weak typeof(self) weakSelf = self;
    kv.manifestDirtyBlock = ^{
        [weakSelf _scheduleManifestFlush];
    };
    _countLimit = NSUIntegerMax;
    _costLimit = NSUIntegerMax;
    _ageLimit = DBL_MAX;
    _freeDiskSpaceLimit = 0;
    _autoTrimInterval = 60;
    
    [self _trimRecursively];
    _HJDiskCacheSetGlobal(self);
    
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_appWillBeTerminated) name:UIApplicationWillTerminateNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_appDidEnterBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    
    return self;
}

#pragma mark - Access Methods

- (BOOL)containsObjectForKey:(NSString *)key {
    if (!key) return NO;
    return [_kv itemExistForKey:key];
}

- (void)containsObjectForKey:(NSString *)key withBlock:(void(^)(NSString *key, BOOL contains))block {
    if (!block) return;
    __weak typeof (self) _self = self;
    [self _readAsync:^{
        __strong typeof (_self) self = _self;
        BOOL contains = [self containsObjectForKey:key];
        block(key, contains);
    }];
}

- (nullable id<NSCoding>)objectForKey:(NSString *)key {
    if (!key) return nil;
    // the file is read without holding any cache-wide lock
    HJKVStorageItem *item = [_kv getItemForKey:key];
    if (!item.value) return nil;
    
    id object = nil;
    if (_customUnarchiveBlock) {
        object = _customUnarchiveBlock(item.value);
    } else {
        if (@available(iOS 11, tvOS 11, macOS 10.13, watchOS 4, *)) {
            NSError *error;
            NSKeyedUnarchiver *unarchiver = [[NSKeyedUnarchiver alloc] initForReadingFromData:item.value error:&error];
            unarchiver.requiresSecureCoding = NO;
            object = [unarchiver decodeTopLevelObjectForKey:NSKeyedArchiveRootObjectKey error:&error];
            if (error) {
                if (self.errorLogsEnabled) NSLog(@"NSKeyedUnarchiver unarchive failed with error: %@", error);
            }
        } else {
            @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                object = [NSKeyedUnarchiver unarchiveObjectWithData:item.value];
#pragma clang diagnostic pop
            } @catch (NSException *exception) {
                if (self.errorLogsEnabled) NSLog(@"NSKeyedUnarchiver unarchive failed with exception: %@", exception);
            }
        }
        
    }
    if (!object && !_customUnarchiveBlock) {
        // corrupted entry: evict it, otherwise it stays as a permanent miss
        [self removeObjectForKey:key];
        return nil;
    }
    if (object && item.extendedData) {
        [HJDiskCache setExtendedData:item.extendedData toObject:object];
    }
    return object;
}

- (void)objectForKey:(NSString *)key withBlock:(void(^)(NSString *key, id<NSCoding> _Nullable object))block {
    if (!block) return;
    __weak typeof(self) _self = self;
    [self _readAsync:^{
        __strong typeof(_self) self = _self;
        id<NSCoding> object = [self objectForKey:key];
        block(key, object);
    }];
}


- (void)setObject:(id)object forKey:(NSString *)key {
    if (!key) return;
    if (!object) {
        [self removeObjectForKey:key];
        return;
    }
    
    if (![object conformsToProtocol:@protocol(NSCoding)]) return;
    
    NSData *extendedData = [HJDiskCache getExtendedDataFromObject:object];
    if (extendedData) if (![extendedData conformsToProtocol:@protocol(NSCoding)]) return;
    
    NSData *value = nil;
    if (_customArchiveBlock) {
        value = _customArchiveBlock(object);
    } else {
        if (@available(iOS 11, tvOS 11, macOS 10.13, watchOS 4, *)) {
            NSError *error;
            value = [NSKeyedArchiver archivedDataWithRootObject:object requiringSecureCoding:NO error:&error];
            if (error) {
                if (self.errorLogsEnabled) NSLog(@"NSKeyedArchiver archive failed with error: %@", error);
            }
        } else {
            @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                value = [NSKeyedArchiver archivedDataWithRootObject:object];
#pragma clang diagnostic pop
            } @catch (NSException *exception) {
                if (self.errorLogsEnabled) NSLog(@"NSKeyedArchiver archive failed with exception: %@", exception);
            }
        }
    }
    if (!value) return;
    
    NSString *filename = [self _filenameForKey:key size:value.length];
    // the bytes are written outside of the storage lock, then registered
    [_kv saveItemWithKey:key value:value filename:filename extendedData:extendedData];
}

/// Named file for values larger than the inline threshold, nil (generated name) otherwise.
- (nullable NSString *)_filenameForKey:(NSString *)key size:(unsigned long long)size {
    if (_kv.type == HJKVStorageTypeInline) return nil;
    if (size <= _inlineThreshold) return nil;
    return [self _filenameForKey:key];
}

/// Extended data stored with `key`, without reading (or unarchiving) the value itself.
/// Used by HJImageCache, HJVideoCache and the SDWebImage bridge.
- (nullable NSData *)_extendedDataForKey:(NSString *)key {
    if (!key) return nil;
    return [_kv getItemExtendedDataForKey:key];
}

/// Stores an existing file as the value of `key` without reading it into memory (see HJKVStorage).
/// Used by HJVideoCache. `extendedData` is stored as is.
- (BOOL)_setFileAtPath:(NSString *)path moveFile:(BOOL)moveFile extendedData:(nullable NSData *)extendedData forKey:(NSString *)key {
    if (!key || !path) return NO;
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    if (!attributes) return NO;
    NSString *filename = [self _filenameForKey:key size:attributes.fileSize];
    return [_kv saveItemWithKey:key fileAtPath:path moveFile:moveFile filename:filename extendedData:extendedData];
}

- (void)setObject:(nullable id<NSCoding>)object forKey:(NSString *)key withBlock:(void(^)(void))block {
    __weak typeof(self) _self = self;
    [self _writeAsync:^{
        __strong typeof(_self) self = _self;
        [self setObject:object forKey:key];
        if (block) block();
    }];
}

- (void)removeObjectForKey:(NSString *)key {
    if (!key) return;
    [_kv removeItemForKey:key];
}

- (void)removeObjectForKey:(NSString *)key withBlock:(void(^)(NSString *key))block {
    __weak typeof(self) _self = self;
    [self _writeAsync:^{
        __strong typeof(_self) self = _self;
        [self removeObjectForKey:key];
        if (block) block(key);
    }];
}

- (void)removeAllObjects {
    [_kv removeAllItems];
}

- (void)removeAllObjectsWithBlock:(void(^)(void))block {
    __weak typeof(self) _self = self;
    [self _writeAsync:^{
        __strong typeof(_self) self = _self;
        [self removeAllObjects];
        if (block) block();
    }];
}

- (void)removeAllObjectsWithProgressBlock:(nullable void(^)(int removedCount, int totalCount))progress
                                 endBlock:(nullable void(^)(BOOL error))end {
    __weak typeof(self) _self = self;
    [self _writeAsync:^{
        __strong typeof(_self) self = _self;
        if (!self) {
            if (end) end(YES);
            return;
        }
        [self->_kv removeAllItemsWithProgressBlock:progress endBlock:end];
    }];
}

- (NSInteger)totalCount {
    return [_kv getItemsCount];
}

- (void)totalCountWithBlock:(void(^)(NSInteger totalCount))block {
    if (!block) return;
    __weak typeof(self) _self = self;
    [self _readAsync:^{
        __strong typeof(_self) self = _self;
        NSInteger totalCount = [self totalCount];
        block(totalCount);
    }];
}

- (NSInteger)totalCost {
    return [_kv getItemsSize]; // O(1): HJKVStorage keeps a running total
}

- (void)totalCostWithBlock:(void(^)(NSInteger totalCost))block {
    if (!block) return;
    __weak typeof(self) _self = self;
    [self _readAsync:^{
        __strong typeof(_self) self = _self;
        NSInteger totalCost = [self totalCost];
        block(totalCost);
    }];
}

#pragma mark - Trim

- (void)trimToCount:(NSUInteger)count {
    [self _trimToCount:count];
}

- (void)trimToCount:(NSUInteger)count withBlock:(void(^)(void))block {
    __weak typeof(self) _self = self;
    [self _writeAsync:^{
        __strong typeof(_self) self = _self;
        [self trimToCount:count];
        if (block) block();
    }];
}

- (void)trimToCost:(NSUInteger)cost {
    [self _trimToCost:cost];
}

- (void)trimToCost:(NSUInteger)cost withBlock:(void(^)(void))block {
    __weak typeof(self) _self = self;
    [self _writeAsync:^{
        __strong typeof(_self) self = _self;
        [self trimToCost:cost];
        if (block) block();
    }];
}

- (void)trimToAge:(NSTimeInterval)age {
    [self _trimToAge:age];
}

- (void)trimToAge:(NSTimeInterval)age withBlock:(void(^)(void))block {
    __weak typeof(self) _self = self;
    [self _writeAsync:^{
        __strong typeof(_self) self = _self;
        [self trimToAge:age];
        if (block) block();
    }];
}

#pragma mark - Extended Data

+ (nullable NSData *)getExtendedDataFromObject:(id)object {
    if (!object) return nil;
    return (NSData *)objc_getAssociatedObject(object, &extended_data_key);
}

+ (void)setExtendedData:(nullable NSData *)extendedData toObject:(id)object {
    if (!object) return;
    objc_setAssociatedObject(object, &extended_data_key, extendedData, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (NSString *)description {
    if (_name) return [NSString stringWithFormat:@"<%@: %p> (%@:%@)", self.class, self, _name, _path];
    else return [NSString stringWithFormat:@"<%@: %p> (%@)", self.class, self, _path];
}

- (BOOL)errorLogsEnabled {
    pthread_mutex_lock(&_lock);
    BOOL enabled = _kv.errorLogsEnabled;
    pthread_mutex_unlock(&_lock);
    return enabled;
}

- (void)setErrorLogsEnabled:(BOOL)errorLogsEnabled {
    pthread_mutex_lock(&_lock);
    _kv.errorLogsEnabled = errorLogsEnabled;
    pthread_mutex_unlock(&_lock);
}

@end
