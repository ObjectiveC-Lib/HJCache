//
//  HJDiskCache.m
//  HJCache
//
//  Created by navy on 2019/3/4.
//

#import "HJDiskCache.h"
#import "HJCacheObservation+Private.h"
#import "HJKVStorage.h"
#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonCrypto.h>
#import <objc/runtime.h>
#import <limits.h>
#import <math.h>
#import <stdlib.h>
#import <time.h>
#import <pthread/pthread.h>
#import <os/lock.h>
#import <stdatomic.h>

@interface HJKVStorage ()
- (nullable id)_keyChanges;
- (void)_startObserving;
- (BOOL)_removeItemIfUnchanged:(HJKVStorageItem *)item;
- (BOOL)_takeItemForKey:(NSString *)key copy:(BOOL (^)(HJKVStorageItem *item, NSString * _Nullable path))copy;
- (BOOL)_valueFormatUnconfirmed;
- (void)_confirmValueFormatWithItem:(HJKVStorageItem *)item;
- (BOOL)_claimValueFormat:(int)format;
- (void)_flushManifestWaitingAtMost:(NSTimeInterval)seconds;
@end

static const int extended_data_key;
/// Marks the disk queue of an instance (value: the instance), see _readSync:.
static const void *const kHJDiskCacheQueueKey = &kHJDiskCacheQueueKey;
/// Delay of the trim a write over costLimit/countLimit dispatches (see _trimToLimitsAfterWrite).
static const NSTimeInterval kLimitTrimDelay = 0.005;

/// Free disk space in bytes for the file system containing `path` (falls back to NSHomeDirectory() if empty).
static int64_t _HJDiskSpaceFree(NSString * _Nullable path) {
    NSString *target = path.length > 0 ? path : NSHomeDirectory();
    NSError *error = nil;
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:target error:&error];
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
    CC_MD5(str, (CC_LONG)[key lengthOfBytesUsingEncoding:NSUTF8StringEncoding], r);
    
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
    if (ext.length > HJ_MAX_FILE_EXTENSION_LENGTH || (ext.length && [ext rangeOfString:@"\0"].location != NSNotFound)) {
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


#pragma mark - Write order (used by HJImageCache, HJVideoCache)

/*
 Order of writes of the wrappers that write the disk later (HJImageCache encodes, HJVideoCache exports)
 ------------------------------------------------------------------------------------------------------
 A write asks for its turn when it is called (`beginWriteForKey:`) and changes the disk later, possibly on another
 thread and after a later call already did (`endWrite:change:`). The last write asked for that succeeds must win:
 - per key, every write takes a sequence number when asked for; its disk change runs under a per-key mutex and is
   skipped if a later write of the key has changed the disk already. One that is still pending does not count: it may
   yet fail, and an earlier write must not be lost to one that stored nothing. If it succeeds, it lands over this one;
 - a removeAll bumps an epoch: a key change asked for before it is skipped. Key changes hold `_allLock` for reading,
   the removeAll's wipe holds it for writing, so an older key change in flight cannot land after the wipe.
 Writes of different keys run concurrently. No lock is held while the caller's code outside `change` runs.
 */
@interface _HJDiskWriteEntry : NSObject {
@public
    pthread_mutex_t mutex; // held during the disk change
    BOOL mutexInitialized;
    uint64_t landed;       // highest sequence number of a write that changed the disk (`mutex`)
    NSUInteger users;      // writes asked for and not ended (`_lock` of the order)
}
@end
@implementation _HJDiskWriteEntry
- (instancetype)init {
    self = [super init];
    if (self) {
        mutexInitialized = (pthread_mutex_init(&mutex, NULL) == 0);
    }
    return self;
}
- (void)dealloc {
    if (mutexInitialized) pthread_mutex_destroy(&mutex);
}
@end

@interface _HJDiskWriteTicket : NSObject {
@public
    NSString *key;
    _HJDiskWriteEntry *entry;
    uint64_t sequence;
    uint64_t epoch;
    atomic_bool ended;
}
@end
@implementation _HJDiskWriteTicket
@end

@interface _HJDiskWriteOrder : NSObject
- (_HJDiskWriteTicket *)beginWriteForKey:(NSString *)key;
- (void)endWrite:(_HJDiskWriteTicket *)ticket change:(nullable BOOL (^)(void))change;
- (void)removeAllWithChange:(void (^)(void))change;
- (void)removeAllWithPrepare:(nullable void (^)(void))prepare change:(nullable void (^)(void))change;
@end

@implementation _HJDiskWriteOrder {
    os_unfair_lock _lock;
    NSMutableDictionary<NSString *, _HJDiskWriteEntry *> *_entries; // keys with a write asked for and not ended
    uint64_t _sequence;
    uint64_t _epoch;
    pthread_rwlock_t _allLock; // key changes: read; removeAll wipe: write
    BOOL _allLockInitialized;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _entries = [NSMutableDictionary new];
        _allLockInitialized = (pthread_rwlock_init(&_allLock, NULL) == 0);
    }
    return self;
}

- (void)dealloc {
    if (_allLockInitialized) pthread_rwlock_destroy(&_allLock);
}

/// Takes the turn of a write of `key` (in call order). Every ticket must be ended with endWrite:change:.
- (_HJDiskWriteTicket *)beginWriteForKey:(NSString *)key {
    _HJDiskWriteTicket *ticket = [_HJDiskWriteTicket new];
    ticket->key = [key copy];
    os_unfair_lock_lock(&_lock);
    _HJDiskWriteEntry *entry = _entries[ticket->key];
    if (!entry) {
        entry = [_HJDiskWriteEntry new];
        _entries[ticket->key] = entry;
    }
    entry->users++;
    ticket->sequence = ++_sequence;
    ticket->epoch = _epoch;
    ticket->entry = entry;
    os_unfair_lock_unlock(&_lock);
    return ticket;
}

/// Runs `change` (the disk change; returns whether it was made) unless a later write of the key has changed the disk, or
/// a removeAll was asked for, since the ticket was taken; then ends the ticket. `change` nil (nothing to store) only
/// ends it. The entry lives as long as a write of the key is pending, so `landed` is there for every earlier one.
- (void)endWrite:(_HJDiskWriteTicket *)ticket change:(BOOL (^)(void))change {
    if (!ticket || atomic_exchange(&ticket->ended, true)) return;
    _HJDiskWriteEntry *entry = ticket->entry;
    if (change) {
        pthread_mutex_lock(&entry->mutex);
        pthread_rwlock_rdlock(&_allLock);
        os_unfair_lock_lock(&_lock);
        BOOL sameEpoch = _epoch == ticket->epoch;
        os_unfair_lock_unlock(&_lock);
        if (sameEpoch && ticket->sequence > entry->landed && change()) entry->landed = ticket->sequence;
        pthread_rwlock_unlock(&_allLock);
        pthread_mutex_unlock(&entry->mutex);
    }
    os_unfair_lock_lock(&_lock);
    if (--entry->users == 0 && _entries[ticket->key] == entry) [_entries removeObjectForKey:ticket->key];
    os_unfair_lock_unlock(&_lock);
}

/// A removeAll, now: every key change asked for before it is skipped, none lands after `change`.
- (void)removeAllWithChange:(void (^)(void))change {
    [self removeAllWithPrepare:nil change:change];
}

/// `prepare` runs once no key change is in flight, before the epoch moves: a lock that the caller of a write needs is
/// taken there, not around this call, which would hold it while waiting for the disk.
- (void)removeAllWithPrepare:(void (^)(void))prepare change:(void (^)(void))change {
    // A ticket from the new epoch must wait for the wipe before it can land.
    pthread_rwlock_wrlock(&_allLock);
    if (prepare) prepare();
    os_unfair_lock_lock(&_lock);
    _epoch++;
    os_unfair_lock_unlock(&_lock);
    if (change) change();
    pthread_rwlock_unlock(&_allLock);
}

@end

/// Weak references to all instances, one per directory, so one HJKVStorage (see _HJInstanceKeyForPath).
static NSMapTable *_globalInstances;
static pthread_mutex_t _globalInstancesLock = PTHREAD_MUTEX_INITIALIZER; // for the tables alone, never while a storage opens

/// Held from the lookup of a directory until the new instance is registered, so two threads creating a cache for the same
/// path at the same time get the same instance (two storages on one directory would corrupt it). One per directory:
/// opening can take long (a damaged database is rebuilt, another process is waited for), which concerns no other one.
@interface _HJOpeningLock : NSObject {
@public
    pthread_mutex_t mutex;
    BOOL mutexInitialized;
    NSUInteger users; // _globalInstancesLock
}
@end
@implementation _HJOpeningLock
- (instancetype)init {
    self = [super init];
    if (self) {
        mutexInitialized = (pthread_mutex_init(&mutex, NULL) == 0);
    }
    return self;
}
- (void)dealloc {
    if (mutexInitialized) pthread_mutex_destroy(&mutex);
}
@end
static NSMutableDictionary<NSString *, _HJOpeningLock *> *_openingLocks; // the directories being looked up or opened

static _HJOpeningLock *_HJLockOpening(NSString *instanceKey) {
    pthread_mutex_lock(&_globalInstancesLock);
    if (!_openingLocks) _openingLocks = [NSMutableDictionary new];
    _HJOpeningLock *opening = _openingLocks[instanceKey];
    if (!opening) _openingLocks[instanceKey] = opening = [_HJOpeningLock new];
    opening->users++;
    pthread_mutex_unlock(&_globalInstancesLock);
    pthread_mutex_lock(&opening->mutex);
    return opening;
}

static void _HJUnlockOpening(_HJOpeningLock *opening, NSString *instanceKey) {
    pthread_mutex_unlock(&opening->mutex);
    pthread_mutex_lock(&_globalInstancesLock);
    if (--opening->users == 0) [_openingLocks removeObjectForKey:instanceKey];
    pthread_mutex_unlock(&_globalInstancesLock);
}

/// The key of `path` in _globalInstances: the directory it leads to now, however it is spelled (trailing slash, "/./",
/// symlink). The directory is created if it does not exist. HJKVStorage stays at that path too: see `_root` there, and
/// "Directory replaced" for one that is deleted or replaced while it is open.
static NSString *_HJInstanceKeyForPath(NSString *path) {
    char real[PATH_MAX];
    if (!realpath(path.fileSystemRepresentation, real)) {
        [[NSFileManager defaultManager] createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:NULL];
        if (!realpath(path.fileSystemRepresentation, real)) return path; // HJKVStorage fails, and says why
    }
    return [[NSFileManager defaultManager] stringWithFileSystemRepresentation:real length:strlen(real)];
}

/// Tells whether an archive has an object of a class this process does not have (at any depth). The error does not: it
/// has the code of damaged data.
@interface _HJMissingClassDetector : NSObject <NSKeyedUnarchiverDelegate> {
@public
    BOOL missing;
}
@end
@implementation _HJMissingClassDetector
- (nullable Class)unarchiver:(NSKeyedUnarchiver *)unarchiver cannotDecodeObjectOfClassName:(NSString *)name originalClasses:(NSArray<NSString *> *)classNames {
    missing = YES;
    return Nil; // fails, as without a delegate
}
@end

@implementation HJDiskCache {
    HJKVStorage *_kv;
    pthread_mutex_t _lock;
    BOOL _lockInitialized;
    NSTimeInterval _autoTrimInterval; // _lock
    uint64_t _autoTrimGeneration; // counts the changes of the interval (_lock)
    dispatch_queue_t _queue;
    /// A limit trim dispatched by a write has not started yet (guarded by `_lock`).
    BOOL _limitTrimPending;
    /// Order of the writes of the wrappers that share this instance (see "Write order").
    _HJDiskWriteOrder *_writeOrder;
    /// Live wrapper of each kind that shares its instance (see `_sharedWrapper:kind:`; values weak, guarded by `_lock`).
    NSMapTable<NSString *, id> *_wrappers;
    /// Format of the values, as claimed by the wrappers (see `_claimFormat:fileNameBlock:`; guarded by `_lock`).
    int _format;
}

#pragma mark - Private

/// The auto trim: a round every `autoTrimInterval`. A new interval starts a new chain of rounds; the round that waits for
/// the old one finds another generation and ends its chain.
- (void)_scheduleAutoTrimForGeneration:(uint64_t)generation {
    pthread_mutex_lock(&_lock);
    NSTimeInterval interval = _autoTrimInterval;
    BOOL current = generation == _autoTrimGeneration;
    pthread_mutex_unlock(&_lock);
    // off: 0, negative, NaN, or longer than dispatch_time can tell
    if (!current || !(interval > 0) || interval >= (double)(INT64_MAX / NSEC_PER_SEC)) return;
    interval = MAX(interval, 0.01);
    __weak typeof(self) _self = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(interval * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        __strong typeof(_self) self = _self;
        if (![self _isAutoTrimGeneration:generation]) return;
        [self _trimInBackground];
        [self _scheduleAutoTrimForGeneration:generation];
    });
}

- (BOOL)_isAutoTrimGeneration:(uint64_t)generation {
    pthread_mutex_lock(&_lock);
    BOOL current = generation == _autoTrimGeneration;
    pthread_mutex_unlock(&_lock);
    return current;
}

- (NSTimeInterval)autoTrimInterval {
    pthread_mutex_lock(&_lock);
    NSTimeInterval interval = _autoTrimInterval;
    pthread_mutex_unlock(&_lock);
    return interval;
}

- (void)setAutoTrimInterval:(NSTimeInterval)autoTrimInterval {
    pthread_mutex_lock(&_lock);
    BOOL changed = autoTrimInterval != _autoTrimInterval;
    _autoTrimInterval = autoTrimInterval;
    if (changed) _autoTrimGeneration++;
    uint64_t generation = _autoTrimGeneration;
    pthread_mutex_unlock(&_lock);
    if (changed) [self _scheduleAutoTrimForGeneration:generation];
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

/// After a write: if the cache is over costLimit or countLimit, dispatches one trim to the limits.
/// Coalesced: while a dispatched trim has not started, further writes dispatch nothing (the trim reads the limits
/// and totals when it runs). Totals are O(1) (HJKVStorage keeps running totals). No cost with the default limits.
- (void)_trimToLimitsAfterWrite {
    NSUInteger costLimit = self.costLimit, countLimit = self.countLimit;
    BOOL hasCostLimit = costLimit < (NSUInteger)INT64_MAX, hasCountLimit = countLimit < INT_MAX;
    if (!hasCostLimit && !hasCountLimit) return;
    pthread_mutex_lock(&_lock);
    BOOL pending = _limitTrimPending;
    pthread_mutex_unlock(&_lock);
    if (pending) return;
    BOOL over = (hasCostLimit && [_kv getItemsSize] > (int64_t)costLimit) ||
                (hasCountLimit && [_kv getItemsCount] > (int)countLimit);
    if (!over) return;
    pthread_mutex_lock(&_lock);
    pending = _limitTrimPending;
    _limitTrimPending = YES;
    pthread_mutex_unlock(&_lock);
    if (pending) return;
    __weak typeof (self) _self = self;
    // not a barrier: HJKVStorage is thread safe, reads go on while it trims.
    // Started kLimitTrimDelay later: one trim (one transaction) then removes what a burst of writes added meanwhile.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kLimitTrimDelay * NSEC_PER_SEC)), _queue, ^{
        __strong typeof (_self) self = _self;
        if (!self) return;
        // cleared first: a write that goes over the limit while this trim runs dispatches the next one
        pthread_mutex_lock(&self->_lock);
        self->_limitTrimPending = NO;
        pthread_mutex_unlock(&self->_lock);
        [self _trimToCost:self.costLimit];
        [self _trimToCount:self.countLimit];
    });
}

- (void)_trimToCost:(NSUInteger)costLimit {
    // 64-bit: a limit above 2GB is a real limit (NSUIntegerMax, the default, means none)
    if (costLimit >= (NSUInteger)INT64_MAX) return;
    [_kv removeItemsToFitSize:(int64_t)costLimit];
}

- (void)_trimToCount:(NSUInteger)countLimit {
    if (countLimit >= INT_MAX) return;
    [_kv removeItemsToFitCount:(int)countLimit];
}

- (void)_trimToAge:(NSTimeInterval)ageLimit {
    if (isnan(ageLimit)) return;
    if (ageLimit <= 0) {
        [_kv removeAllItems];
        return;
    }
    int64_t timestamp = (int64_t)time(NULL);
    if ((double)timestamp <= ageLimit) return;
    double cutoff = (double)timestamp - ageLimit;
    if (cutoff <= 0) return;
    if (cutoff >= (double)INT64_MAX) {
        [_kv removeAllItems];
        return;
    }
    [_kv removeItemsEarlierThanTime:(int64_t)cutoff];
}

- (void)_trimToFreeDiskSpace:(NSUInteger)targetFreeDiskSpace {
    if (targetFreeDiskSpace == 0) return;
    
    int64_t totalBytes = [_kv getItemsSize];
    if (totalBytes <= 0) return;
    
    int64_t diskFreeBytes = _HJDiskSpaceFree(_path);
    if (diskFreeBytes < 0) return;
    
    if (targetFreeDiskSpace > (NSUInteger)INT64_MAX) targetFreeDiskSpace = (NSUInteger)INT64_MAX;
    int64_t needTrimBytes = (int64_t)targetFreeDiskSpace - diskFreeBytes;
    if (needTrimBytes <= 0) return;
    
    int64_t costLimit = totalBytes - needTrimBytes;
    if (costLimit < 0) costLimit = 0;
    [self _trimToCost:(NSUInteger)costLimit];
}

- (NSString *)_filenameForKey:(NSString *)key {
    NSString *filename = nil;
    NSString *(^customName)(NSString *) = self.customFileNameBlock;
    if (customName) filename = [customName(key) copy];
    if (!filename) filename = _HJFileNameForKey(key);
    return filename;
}

- (void)_appDidEnterBackground {
    // the main thread does not wait for another process
    if (_multiProcess) [_kv _flushManifestWaitingAtMost:0];
    else [_kv flushManifest];
}

- (void)_appWillBeTerminated {
    // `_kv` is read without a lock by the accessors, so it is kept (not set to nil) here.
    // What is not merged is merged later: not worth the app being killed for a slow end.
    if (_multiProcess) [_kv _flushManifestWaitingAtMost:1];
    else [_kv flushManifest];
}

- (void)_writeAsync:(dispatch_block_t)block {
    // writes are barriers: they keep their order, and a read queued after a write sees it
    // its own pool: a busy queue may drain its pool only after many blocks, keeping their archived data until then
    dispatch_barrier_async(_queue, ^{
        @autoreleasepool { block(); }
    });
}

- (void)_readAsync:(dispatch_block_t)block {
    // reads run concurrently with each other
    dispatch_async(_queue, block);
}

/// Runs `block` once the async writes queued so far are done (on the calling thread's turn of the disk queue).
/// Called on the disk queue itself (e.g. from a callback), it runs at once: waiting there would deadlock.
- (void)_readSync:(dispatch_block_t)block {
    if (dispatch_get_specific(kHJDiskCacheQueueKey) == (__bridge void *)self) block();
    else dispatch_sync(_queue, block);
}

#pragma mark - Initializer

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIApplicationWillTerminateNotification object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self name:UIApplicationDidEnterBackgroundNotification object:nil];
    if (_lockInitialized) pthread_mutex_destroy(&_lock);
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
    HJKVStorageType type;
    if (threshold == 0) {
        type = HJKVStorageTypeFile;
    } else if (threshold == NSUIntegerMax) {
        type = HJKVStorageTypeSQLite;
    } else {
        type = HJKVStorageTypeMixed;
    }
    return [self initWithPath:path storageType:type inlineThreshold:threshold];
}

- (nullable instancetype)initWithPath:(NSString *)path storageType:(HJKVStorageType)type {
    return [self initWithPath:path storageType:type inlineThreshold:1024 * 20]; // 20KB
}

// Both initializers are designated, and none calls the other: a Swift subclass that overrides only the older one has a
// stub for the other that traps.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-designated-initializers"
- (nullable instancetype)initWithPath:(NSString *)path
                          storageType:(HJKVStorageType)type
                      inlineThreshold:(NSUInteger)threshold {
    return [self _initWithPath:path storageType:type inlineThreshold:threshold multiProcess:NO];
}

- (nullable instancetype)initWithPath:(NSString *)path
                          storageType:(HJKVStorageType)type
                      inlineThreshold:(NSUInteger)threshold
                         multiProcess:(BOOL)multiProcess {
    return [self _initWithPath:path storageType:type inlineThreshold:threshold multiProcess:multiProcess];
}

- (nullable instancetype)_initWithPath:(NSString *)path
                           storageType:(HJKVStorageType)type
                       inlineThreshold:(NSUInteger)threshold
                          multiProcess:(BOOL)multiProcess {
    self = [super init];
    if (!self) return nil;
    
    switch (type) {
        case HJKVStorageTypeFile: threshold = 0; break;
        case HJKVStorageTypeSQLite: threshold = NSUIntegerMax; break;
        case HJKVStorageTypeMixed: if (threshold == 0 || threshold == NSUIntegerMax) threshold = 1024 * 20; break;
        default: return nil;
    }
    if (path.length == 0) return nil;
    
    NSString *instanceKey = _HJInstanceKeyForPath(path);
    _HJOpeningLock *opening = _HJLockOpening(instanceKey);
    pthread_mutex_lock(&_globalInstancesLock);
    if (!_globalInstances) {
        _globalInstances = [[NSMapTable alloc] initWithKeyOptions:NSPointerFunctionsCopyIn valueOptions:NSPointerFunctionsWeakMemory capacity:0];
    }
    HJDiskCache *globalCache = [_globalInstances objectForKey:instanceKey];
    pthread_mutex_unlock(&_globalInstancesLock);
    if (globalCache) {
        _HJUnlockOpening(opening, instanceKey);
        if (multiProcess && !globalCache.multiProcess) {
            NSLog(@"HJDiskCache: a cache for %@ is open for this process alone: it cannot be shared with others.", path);
            return nil;
        }
        if (globalCache->_kv.type != type || globalCache.inlineThreshold != threshold) {
            NSLog(@"HJDiskCache: a cache for %@ already exists with storage type %lu, inline threshold %lu; "
                  "the requested type %lu, threshold %lu are ignored.", path,
                  (unsigned long)globalCache->_kv.type, (unsigned long)globalCache.inlineThreshold,
                  (unsigned long)type, (unsigned long)threshold);
        }
        return globalCache;
    }
    HJKVStorage *kv = [[HJKVStorage alloc] initWithPath:path type:type multiProcess:multiProcess];
    if (!kv) {
        _HJUnlockOpening(opening, instanceKey);
        return nil;
    }
    _kv = kv;
    _path = path.copy;
    _multiProcess = multiProcess;

    _lockInitialized = (pthread_mutex_init(&_lock, NULL) == 0);
    _queue = dispatch_queue_create("com.hj.cache.disk", DISPATCH_QUEUE_CONCURRENT);
    dispatch_queue_set_specific(_queue, kHJDiskCacheQueueKey, (__bridge void *)self, NULL);
    _inlineThreshold = threshold;
    _writeOrder = [_HJDiskWriteOrder new];
    _wrappers = [NSMapTable strongToWeakObjectsMapTable];
    
    _countLimit = NSUIntegerMax;
    _costLimit = NSUIntegerMax;
    _ageLimit = DBL_MAX;
    _freeDiskSpaceLimit = 0;
    _autoTrimInterval = 60;
    // registered only once fully set up: another thread may use it as soon as the lock is released
    pthread_mutex_lock(&_globalInstancesLock);
    [_globalInstances setObject:self forKey:instanceKey];
    pthread_mutex_unlock(&_globalInstancesLock);
    _HJUnlockOpening(opening, instanceKey);
    
    [self _scheduleAutoTrimForGeneration:0];
    
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_appWillBeTerminated) name:UIApplicationWillTerminateNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(_appDidEnterBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    
    return self;
}
#pragma clang diagnostic pop

/// See HJMemoryCache+Private.h. nil with one process.
- (nullable id)_keyChanges {
    return [_kv _keyChanges];
}

- (nullable HJCacheObservation *)observeKeys:(NSArray<NSString *> *)keys changeHandler:(void (^)(NSArray<NSString *> *))handler {
    id<HJKeyChanges> changes = [_kv _keyChanges];
    if (!changes || keys.count == 0 || !handler) return nil;
    [_kv _startObserving];
    return [[HJCacheObservation alloc] _initWithCache:self keys:keys changes:changes handler:handler];
}

#pragma mark - Access Methods

- (BOOL)containsObjectForKey:(NSString *)key {
    if (!key) return NO;
    return [_kv itemExistForKey:key];
}

- (void)containsObjectForKey:(NSString *)key withBlock:(void(^)(NSString *key, BOOL contains))block {
    key = [key copy];
    if (!block) return;
    [self _readAsync:^{
        BOOL contains = [self containsObjectForKey:key];
        block(key, contains);
    }];
}

- (nullable id<NSCoding>)objectForKey:(NSString *)key {
    return [self _objectForKey:key valueSize:NULL];
}

/// objectForKey:, also giving the size in bytes of the stored (archived) value. Used by HJCommonCache as the memory cost.
- (nullable id)_objectForKey:(NSString *)key valueSize:(nullable NSUInteger *)valueSize {
    return [self _objectForKey:key valueSize:valueSize extendedData:NULL];
}

- (nullable id<NSCoding>)objectForKey:(NSString *)key extendedData:(NSData * _Nullable * _Nonnull)data {
    return [self _objectForKey:key valueSize:NULL extendedData:data];
}

- (nullable id)_objectForKey:(NSString *)key valueSize:(nullable NSUInteger *)valueSize
                extendedData:(NSData * _Nullable * _Nullable)data {
    if (data) *data = nil;
    if (valueSize) *valueSize = 0;
    if (!key) return nil;
    // the file is read without holding any cache-wide lock
    HJKVStorageItem *item = [_kv getItemForKey:key];
    if (!item.value) return nil;
    
    id object = nil;
    BOOL classMissing = NO;
    // read once, through the atomic property: another thread may replace the block during the read
    id (^unarchive)(NSData *) = self.customUnarchiveBlock;
    if (unarchive) {
        object = unarchive(item.value);
    } else {
        NSError *error;
        NSKeyedUnarchiver *unarchiver = [[NSKeyedUnarchiver alloc] initForReadingFromData:item.value error:&error];
        unarchiver.requiresSecureCoding = NO;
        __attribute__((objc_precise_lifetime)) _HJMissingClassDetector *detector = [_HJMissingClassDetector new];
        unarchiver.delegate = detector; // not retained
        object = [unarchiver decodeTopLevelObjectForKey:NSKeyedArchiveRootObjectKey error:&error];
        unarchiver.delegate = nil;
        classMissing = detector->missing;
        if (error) {
            if (self.errorLogsEnabled) NSLog(@"NSKeyedUnarchiver unarchive failed with error: %@", error);
        }
    }
    // An app and its extension, or two versions of an app, need not have the same classes: the entry is good, only not
    // for this process. Nothing of it is returned: the object may lack what could not be decoded.
    if (classMissing) return nil;
    if (!object && !unarchive) {
        // corrupted entry: evict it, otherwise it stays as a permanent miss. Only this version of it: the key may
        // have been written again while this value was being unarchived.
        [_kv _removeItemIfUnchanged:item];
        return nil;
    }
    // after a damaged database lost its format mark (see HJKVStorage "Damaged database")
    if (object && !unarchive && [_kv _valueFormatUnconfirmed]) [_kv _confirmValueFormatWithItem:item];
    if (data) {
        if (object) *data = item.extendedData;
    } else if (object) {
        // Legacy association follows the last read, including a read without metadata.
        [HJDiskCache setExtendedData:item.extendedData toObject:object];
    }
    if (object && valueSize) *valueSize = item.value.length;
    return object;
}

- (void)objectForKey:(NSString *)key withBlock:(void(^)(NSString *key, id<NSCoding> _Nullable object))block {
    key = [key copy];
    if (!block) return;
    [self _readAsync:^{
        id<NSCoding> object = [self objectForKey:key];
        block(key, object);
    }];
}


- (void)setObject:(id)object forKey:(NSString *)key {
    (void)[self storeObject:object forKey:key];
}

- (BOOL)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key extendedData:(nullable NSData *)data {
    if (!key) return NO;
    if (!object) return [_kv removeItemForKey:key];
    NSData *extendedData = [data copy];
    NSData *value = [self _archiveObject:object];
    if (!value) return NO;
    NSString *filename = [self _customFilenameForKey:key size:value.length];
    return [self _storeArchivedValue:value extendedData:extendedData forKey:key filename:filename];
}

- (nullable NSData *)_archiveObject:(id)object {
    if (![object conformsToProtocol:@protocol(NSCoding)]) return nil;

    NSData *value = nil;
    NSData *(^archive)(id) = self.customArchiveBlock;
    if (archive) {
        // A later call may reuse the encoder's scratch buffer while this write is deferred.
        value = [archive(object) copy];
    } else {
        NSError *error;
        value = [NSKeyedArchiver archivedDataWithRootObject:object requiringSecureCoding:NO error:&error];
        if (error) {
            if (self.errorLogsEnabled) NSLog(@"NSKeyedArchiver archive failed with error: %@", error);
        }
    }
    return value;
}

/// `filename`: from `_customFilenameForKey:size:`, which the caller calls before entering the ordered write's critical
/// section. nil: the generated name (no user code), made only here, so a write that is skipped does not pay for it.
- (BOOL)_storeArchivedValue:(NSData *)value extendedData:(nullable NSData *)extendedData
                     forKey:(NSString *)key filename:(nullable NSString *)filename {
    if (!key || !value.length) return NO;
    if (!filename && [self _usesFileForSize:value.length]) filename = _HJFileNameForKey(key);
    // the bytes are written outside of the storage lock, then registered
    BOOL ok = [_kv saveItemWithKey:key value:value filename:filename extendedData:extendedData];
    if (ok) [self _trimToLimitsAfterWrite];
    return ok;
}

/// Whether a value of `size` bytes is stored as a file (larger than the inline threshold).
- (BOOL)_usesFileForSize:(unsigned long long)size {
    return _kv.type != HJKVStorageTypeSQLite && size > _inlineThreshold;
}

/// Named file for values larger than the inline threshold, nil otherwise.
- (nullable NSString *)_filenameForKey:(NSString *)key size:(unsigned long long)size {
    return [self _usesFileForSize:size] ? [self _filenameForKey:key] : nil;
}

/// The name customFileNameBlock gives a value stored as a file; nil without a block, or when it gives none.
/// Runs user code: call it without holding a lock.
- (nullable NSString *)_customFilenameForKey:(NSString *)key size:(unsigned long long)size {
    if (![self _usesFileForSize:size]) return nil;
    NSString *(^customName)(NSString *) = self.customFileNameBlock;
    return customName ? [customName(key) copy] : nil;
}

/*
 Wrappers of one path
 --------------------
 There is one instance per directory, so every wrapper of a path (HJCommonCache, HJImageCache, HJVideoCache, the
 buckets of HJResourceCache, the SDWebImage disk cache) shares it, its limits and its blocks. Two formats exist:
 archived objects (HJCommonCache) and values stored as is (the others). A wrapper claims the format when it is
 created; it is kept in the database (see "Value format" in HJKVStorage.m), so it also holds after the instance is
 gone. The first raw wrapper installs pass-through archive blocks (and its file name block) only if none are
 set, for code that reads `diskCache` directly; the wrappers themselves read and write the stored bytes through
 the private methods, never through the blocks, so a block set later by someone else cannot break them.
 A wrapper of the other format is refused (its init returns nil): HJCommonCache would delete the raw entries it
 cannot unarchive, and pass-through blocks would make it store objects that are not data.
 */
static const int kHJDiskFormatArchived = 1;
static const int kHJDiskFormatRaw = 2;

/// 1: claimed now; 0: already claimed with this format; -1: claimed with the other format (the wrapper must not use it).
- (int)_claimFormat:(int)format fileNameBlock:(nullable NSString *(^)(NSString *key))fileNameBlock {
    if (format != kHJDiskFormatArchived && format != kHJDiskFormatRaw) return -1;
    int result;
    BOOL foreignBlocks = NO;
    pthread_mutex_lock(&_lock);
    int current = _format;
    if (_format == 0 && ![_kv _claimValueFormat:format]) {
        result = -1; // claimed by a cache that is gone
        current = format == kHJDiskFormatRaw ? kHJDiskFormatArchived : kHJDiskFormatRaw;
    } else if (_format == 0) {
        _format = format;
        result = 1;
        if (format == kHJDiskFormatRaw) {
            if (!self.customArchiveBlock && !self.customUnarchiveBlock) {
                self.customArchiveBlock = ^(id object) { return [object isKindOfClass:[NSData class]] ? (NSData *)object : nil; };
                self.customUnarchiveBlock = ^(NSData *data) { return (id)data; };
            } else {
                foreignBlocks = YES;
            }
            if (fileNameBlock && !self.customFileNameBlock) self.customFileNameBlock = fileNameBlock;
        }
    } else {
        result = _format == format ? 0 : -1;
    }
    pthread_mutex_unlock(&_lock);
    if (result < 0) {
        NSLog(@"HJDiskCache: %@ is already used to store %@; a cache storing %@ cannot share it. Use another path.",
              _path, current == kHJDiskFormatRaw ? @"raw data (image/video/resource/SDWebImage cache)" : @"archived objects (HJCommonCache)",
              format == kHJDiskFormatRaw ? @"raw data" : @"archived objects");
    } else if (foreignBlocks) {
        NSLog(@"HJDiskCache: %@ already has custom archive blocks; they are kept (the raw data caches do not use them).", _path);
    }
    return result;
}

/// One live wrapper of a kind (HJCommonCache, HJImageCache: they have a memory tier, which two instances would let
/// drift apart) per directory. Called at the end of the wrapper's init, fully set up: returns `wrapper` once
/// registered, or the live one to return instead. nil (init fails) when the live one is not of the class asked for:
/// a subclass's init would go on with an object that lacks its methods and instance variables.
- (nullable id)_sharedWrapper:(id)wrapper kind:(Class)kind {
    NSString *name = NSStringFromClass(kind);
    pthread_mutex_lock(&_lock);
    id existing = [_wrappers objectForKey:name];
    if (!existing) [_wrappers setObject:wrapper forKey:name];
    pthread_mutex_unlock(&_lock);
    if (!existing) return wrapper;
    if ([existing isKindOfClass:[wrapper class]]) return existing;
    NSLog(@"HJDiskCache: %@ is already open as %@; it cannot be opened as %@ at the same time. Use another path, or open the subclass first.",
          _path, [existing class], [wrapper class]);
    return nil;
}

/// Order of the writes of HJImageCache / HJVideoCache on this instance (shared by every wrapper of the path).
- (_HJDiskWriteOrder *)_writeOrder {
    return _writeOrder;
}

/// Extended data stored with `key`, without reading (or unarchiving) the value itself.
/// Used by HJImageCache, HJVideoCache and the SDWebImage bridge.
- (nullable NSData *)_extendedDataForKey:(NSString *)key {
    if (!key) return nil;
    return [_kv getItemExtendedDataForKey:key];
}

/// Value and extended data of `key` as stored (no unarchiving); nil when absent. Counts as an access.
/// Used by the SDWebImage bridge.
- (nullable HJKVStorageItem *)_itemForKey:(NSString *)key {
    if (!key) return nil;
    return [_kv getItemForKey:key];
}

/// Moves an entry elsewhere: `copy` stores it, then it is removed unless it was written meanwhile (see HJKVStorage).
/// Used by HJResourceCache.
- (BOOL)_takeItemForKey:(NSString *)key copy:(BOOL (^)(HJKVStorageItem *item, NSString * _Nullable path))copy {
    if (!key) return NO;
    return [_kv _takeItemForKey:key copy:copy];
}

/// Replaces the extended data of an existing entry without rewriting its value. NO when there is no entry.
/// Used by the SDWebImage bridge.
- (BOOL)_updateExtendedData:(nullable NSData *)extendedData forKey:(NSString *)key {
    if (!key) return NO;
    return [_kv updateItemExtendedData:extendedData forKey:key];
}

/// Path of the data file that holds the value of `key`; nil when it is stored in the database (inline),
/// absent, or its file is missing. Used by HJImageCache and HJVideoCache.
- (nullable NSString *)_dataFilePathForKey:(NSString *)key {
    if (!key) return nil;
    return [_kv getItemFilePathForKey:key];
}

/// Size in bytes of the value of `key` as stored (file or inline), 0 when absent.
- (unsigned long long)_storedSizeForKey:(NSString *)key {
    if (!key) return 0;
    NSString *path = [_kv getItemFilePathForKey:key];
    if (path) {
        // the file itself (the database's size is the size when it was stored)
        NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
        if (attributes) return attributes.fileSize;
    }
    HJKVStorageItem *info = [_kv getItemInfoForKey:key];
    return info ? (unsigned long long)MAX(info.size, 0) : 0;
}

/// Stores an existing file as the value of `key` without reading it into memory (see HJKVStorage).
/// Used by HJVideoCache. `extendedData` is stored as is.
- (BOOL)_setFileAtPath:(NSString *)path moveFile:(BOOL)moveFile extendedData:(nullable NSData *)extendedData forKey:(NSString *)key {
    if (!key || !path) return NO;
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    if (!attributes) return NO;
    NSString *filename = [self _filenameForKey:key size:attributes.fileSize];
    BOOL ok = [_kv saveItemWithKey:key fileAtPath:path moveFile:moveFile filename:filename extendedData:extendedData];
    if (ok) [self _trimToLimitsAfterWrite];
    return ok;
}

/// Like `_filenameForKey:size:`, with the caller's file name instead of the generated one (when it is usable).
- (nullable NSString *)_filenameForKey:(NSString *)key size:(unsigned long long)size preferred:(nullable NSString *)preferred {
    if (![self _usesFileForSize:size]) return nil;
    static NSCharacterSet *separators;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        separators = [NSCharacterSet characterSetWithCharactersInString:@"/\\:\0"];
    });
    BOOL usable = preferred.length > 0 && preferred.length <= 255 && ![preferred hasPrefix:@"."] &&
                  [preferred rangeOfCharacterFromSet:separators].location == NSNotFound;
    return usable ? preferred : [self _filenameForKey:key];
}

/// Stores `value` as is (no archiving), named `filename` when it is stored as a file. `extendedData` is stored as is.
/// Used by HJResourceCache.
- (BOOL)_setValue:(NSData *)value filename:(nullable NSString *)filename extendedData:(nullable NSData *)extendedData forKey:(NSString *)key {
    if (!key || value.length == 0) return NO;
    NSString *name = [self _filenameForKey:key size:value.length preferred:filename];
    BOOL ok = [_kv saveItemWithKey:key value:value filename:name extendedData:extendedData];
    if (ok) [self _trimToLimitsAfterWrite];
    return ok;
}

/// `_setFileAtPath:moveFile:extendedData:forKey:`, named `filename` when it is stored as a file. Used by HJResourceCache.
- (BOOL)_setFileAtPath:(NSString *)path moveFile:(BOOL)moveFile filename:(nullable NSString *)filename
          extendedData:(nullable NSData *)extendedData forKey:(NSString *)key {
    if (!key || !path) return NO;
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    if (!attributes) return NO;
    NSString *name = [self _filenameForKey:key size:attributes.fileSize preferred:filename];
    BOOL ok = [_kv saveItemWithKey:key fileAtPath:path moveFile:moveFile filename:name extendedData:extendedData];
    if (ok) [self _trimToLimitsAfterWrite];
    return ok;
}

- (void)setObject:(nullable id<NSCoding>)object forKey:(NSString *)key withBlock:(void(^)(void))block {
    [self storeObject:object forKey:key completion:block ? ^(BOOL stored) { block(); } : nil];
}

- (BOOL)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key {
    NSData *data = object ? [HJDiskCache getExtendedDataFromObject:object] : nil;
    if (data && ![data isKindOfClass:[NSData class]]) return NO;
    return [self storeObject:object forKey:key extendedData:data];
}

- (void)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key completion:(void(^)(BOOL stored))completion {
    key = [key copy];
    // The same object can be submitted again with another association before this barrier runs.
    NSData *data = object ? [HJDiskCache getExtendedDataFromObject:object] : nil;
    BOOL storable = !data || [data isKindOfClass:[NSData class]];
    NSData *snapshot = storable ? [data copy] : nil;
    [self _writeAsync:^{
        BOOL stored = storable && [self storeObject:object forKey:key extendedData:snapshot];
        if (completion) completion(stored);
    }];
}

/// Runs `block` in turn with the async writes and waits for it. NO (nothing run) when called on the disk queue itself:
/// a queued write would then run after it. Used by HJCommonCache.
- (BOOL)_writeSync:(dispatch_block_t)block {
    if (dispatch_get_specific(kHJDiskCacheQueueKey) == (__bridge void *)self) return NO;
    dispatch_barrier_sync(_queue, block);
    return YES;
}

- (void)removeObjectForKey:(NSString *)key {
    if (!key) return;
    [_kv removeItemForKey:key];
}

- (void)removeObjectForKey:(NSString *)key withBlock:(void(^)(NSString *key))block {
    key = [key copy];
    [self _writeAsync:^{
        [self removeObjectForKey:key];
        if (block) block(key);
    }];
}

- (void)removeObjectsForKeys:(NSArray<NSString *> *)keys {
    if (keys.count == 0) return;
    [_kv removeItemForKeys:keys];
}

- (void)removeObjectsForKeys:(NSArray<NSString *> *)keys withBlock:(void(^)(void))block {
    NSArray *copied = keys ? [[NSArray alloc] initWithArray:keys copyItems:YES] : nil;
    [self _writeAsync:^{
        [self removeObjectsForKeys:copied];
        if (block) block();
    }];
}

- (void)removeAllObjects {
    [_kv removeAllItems];
}

/// removeAllObjects, telling whether it was done. Used by the SDWebImage bridge.
- (BOOL)_removeAllObjectsNow {
    return [_kv removeAllItems];
}

- (void)removeAllObjectsWithBlock:(void(^)(void))block {
    [self _writeAsync:^{
        [self removeAllObjects];
        if (block) block();
    }];
}

- (void)removeAllObjectsWithProgressBlock:(nullable void(^)(int removedCount, int totalCount))progress
                                 endBlock:(nullable void(^)(BOOL error))end {
    [self _writeAsync:^{
        [self->_kv removeAllItemsWithProgressBlock:progress endBlock:end];
    }];
}

/// removeAllObjectsWithProgressBlock:endBlock: on the calling thread. Used by HJCommonCache.
- (void)_removeAllObjectsNowWithProgressBlock:(nullable void(^)(int removedCount, int totalCount))progress
                                     endBlock:(nullable void(^)(BOOL error))end {
    [_kv removeAllItemsWithProgressBlock:progress endBlock:end];
}

- (NSInteger)totalCount {
    return [_kv getItemsCount];
}

- (void)totalCountWithBlock:(void(^)(NSInteger totalCount))block {
    if (!block) return;
    [self _readAsync:^{
        NSInteger totalCount = [self totalCount];
        block(totalCount);
    }];
}

- (NSInteger)totalCost {
    return (NSInteger)[_kv getItemsSize]; // O(1) once HJKVStorage has loaded its running total (one scan, the first time)
}

- (void)totalCostWithBlock:(void(^)(NSInteger totalCost))block {
    if (!block) return;
    [self _readAsync:^{
        NSInteger totalCost = [self totalCost];
        block(totalCost);
    }];
}

#pragma mark - Trim

- (void)trimToCount:(NSUInteger)count {
    [self _trimToCount:count];
}

- (void)trimToCount:(NSUInteger)count withBlock:(void(^)(void))block {
    [self _writeAsync:^{
        [self trimToCount:count];
        if (block) block();
    }];
}

- (void)trimToCost:(NSUInteger)cost {
    [self _trimToCost:cost];
}

- (void)trimToCost:(NSUInteger)cost withBlock:(void(^)(void))block {
    [self _writeAsync:^{
        [self trimToCost:cost];
        if (block) block();
    }];
}

- (void)trimToAge:(NSTimeInterval)age {
    [self _trimToAge:age];
}

- (void)trimToAge:(NSTimeInterval)age withBlock:(void(^)(void))block {
    [self _writeAsync:^{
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
    objc_setAssociatedObject(object, &extended_data_key, extendedData, OBJC_ASSOCIATION_RETAIN);
}

- (NSString *)description {
    if (_name) return [NSString stringWithFormat:@"<%@: %p> (%@:%@)", self.class, self, _name, _path];
    else return [NSString stringWithFormat:@"<%@: %p> (%@)", self.class, self, _path];
}

- (HJKVStorageDurability)durability {
    return _kv.durability;
}

- (void)setDurability:(HJKVStorageDurability)durability {
    _kv.durability = durability;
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
