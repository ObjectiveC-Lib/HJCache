//
//  HJCommonCache.m
//  HJCache
//
//  Created by navy on 2019/3/6.
//

#import "HJCommonCache.h"
#import "HJMemoryCache.h"
#import "HJMemoryCache+Private.h"
#import "HJDiskCache.h"
#import "HJKVStorage.h"
#import <os/lock.h>
#import <pthread/pthread.h>
#import <stdatomic.h>

@interface HJDiskCache ()
- (nullable id)_objectForKey:(NSString *)key valueSize:(nullable NSUInteger *)valueSize
                extendedData:(NSData * _Nullable * _Nullable)data;
- (nullable NSData *)_archiveObject:(id)object;
- (nullable NSString *)_customFilenameForKey:(NSString *)key size:(unsigned long long)size;
- (BOOL)_storeArchivedValue:(NSData *)value extendedData:(nullable NSData *)extendedData
                     forKey:(NSString *)key filename:(nullable NSString *)filename;
- (nullable id)_keyChanges;
- (void)_readAsync:(dispatch_block_t)block;
- (void)_writeAsync:(dispatch_block_t)block;
- (BOOL)_writeSync:(dispatch_block_t)block;
- (int)_claimFormat:(int)format fileNameBlock:(nullable NSString *(^)(NSString *key))fileNameBlock;
- (nullable id)_sharedWrapper:(id)wrapper kind:(Class)kind;
- (void)_removeAllObjectsNowWithProgressBlock:(nullable void(^)(int removedCount, int totalCount))progress
                                     endBlock:(nullable void(^)(BOOL error))end;
@end

/*
 Memory / disk consistency
 -------------------------
 A memory miss reads the disk and puts the result in memory. Without care, a set or remove of the same key that
 runs while the disk is read is undone: the reader puts the old value back in memory, after the writer changed it.
 Keys are spread over kHJStripeCount stripes (by hash). Each stripe has a write generation and a count of writes in
 progress. A write (set / remove / removeAll) bumps the generation and counts itself as in progress before it touches
 memory, and stops counting once the disk has it. A reader takes a snapshot before it reads the disk, and puts what it
 read in memory only if no write was in progress at the snapshot and the generation has not changed since; the
 check and the memory update are done under the stripe lock, so they cannot interleave with the start of a write.
 If any write may have overlapped the read, the reader just returns what it read without caching it.
 A write of another key of the same stripe may also skip a population; that only costs a later disk read.
 With several processes a snapshot also has the version of the key (see "Several processes" in HJMemoryCache.m), which
 memory keeps with what was read.
 */

/*
 Order of writes
 ---------------
 A sync write changes the disk on the caller's thread, an async one later on the disk queue. Without care, an async
 write asked for first could reach the disk after a sync write asked for later (memory keeps the later one, the disk
 the earlier one), and an async removeAll asked for first could wipe a later sync write. Memory follows request order
 and disk keeps the latest successful change:
 - Per key: every write takes a sequence number under the stripe lock, in the same critical section as its memory
   change, so memory follows the order asked for. Its disk change runs under a per-key mutex (only for keys with a
   write in progress) and is skipped if a later write has already changed the disk. An async write, while a later
   write is still to come, is kept as a candidate. If the later write fails, eligible candidates are tried newest
   first. Successful bursts change the disk once, or once per kHJKeptBytesPerKey of data: a write that would exceed
   it (or kHJKeptBytesPerCache, for all keys together) runs at once, and its success lets go of the older candidates
   of its key (if it fails, only its data is dropped). A kept write calls back once it runs or is replaced by a newer
   successful write or a removeAll. Sync writes and SD bridge writes run at their own turn.
 - removeAll bumps an epoch before it clears memory. A key's disk change is skipped if a removeAll was asked for
   after it. Disk changes of keys hold `_diskLock` for reading, a removeAll's disk wipe holds it for writing, so an
   older key write in flight cannot land after the wipe.
 - A sync write asked for while an async removeAll is still queued does its disk change on the disk queue, behind the
   removeAll (the call returns without waiting, so it cannot deadlock with a callback that runs on that queue).
 No lock is held while user code runs: callbacks run after the locks are released.
 */

/// Most archived bytes kept per key for the case that later writes fail (see "Order of writes").
static const NSUInteger kHJKeptBytesPerKey = 8 * 1024 * 1024;
/// The same for all keys of a cache together.
static const NSUInteger kHJKeptBytesPerCache = 32 * 1024 * 1024;

enum : NSUInteger { kHJStripeCount = 64 }; // an integer constant expression: sizes the arrays below

typedef void (^HJCommonCacheMemoryChange)(dispatch_block_t __strong *release);

typedef struct {
    os_unfair_lock lock;
    uint64_t generation;
    uint32_t writers; // writes in progress
    uint64_t sequence; // last write sequence number given out
} HJCommonCacheStripe;

/// What a read has to compare: the generation of the stripe (its low half) and the version of the key.
static inline uint64_t HJCommonCacheSnapshot(const HJCommonCacheStripe *stripe, uint32_t version) {
    return stripe->generation << 32 | version;
}

/// A deferred disk change and its completion.
@interface _HJCommonCacheWriteCandidate : NSObject {
@public
    BOOL (^change)(void); // nil: it ran and failed, only its result is still to come
    void (^done)(BOOL ok);
    NSUInteger size; // archived bytes `change` holds
    uint64_t sequence;
    uint64_t epoch;
    BOOL stored;
}
@end
@implementation _HJCommonCacheWriteCandidate
@end

/// Writes in progress of one key (see "Order of writes"). Lives in its stripe's table while `users` > 0.
@interface _HJCommonCacheKeyWrite : NSObject {
@public
    pthread_mutex_t mutex;          // held during the disk change
    BOOL mutexInitialized;
    NSUInteger stripe;              // index of its stripe
    NSMutableIndexSet *waiting;     // sequence numbers of the writes whose disk change has not run yet (stripe lock)
    uint64_t landed;                // sequence number of the latest successful disk change (mutex)
    NSMutableArray<_HJCommonCacheWriteCandidate *> *candidates; // in ascending sequence order (mutex)
    NSUInteger keptBytes;           // total `size` of the candidates (mutex)
    NSUInteger users;               // writes in progress (stripe lock)
    uint64_t epoch;                 // of the latest write (stripe lock)
    uint64_t removal;               // sequence number of the latest removal, until it or a later write has ended; else 0 (stripe lock)
}
@end
@implementation _HJCommonCacheKeyWrite
- (instancetype)init {
    self = [super init];
    if (self) {
        mutexInitialized = (pthread_mutex_init(&mutex, NULL) == 0);
        waiting = [NSMutableIndexSet new];
    }
    return self;
}
- (void)dealloc {
    if (mutexInitialized) pthread_mutex_destroy(&mutex);
}
@end

/// What a write took when it was asked for.
typedef struct {
    uint64_t sequence;
    uint64_t epoch;
    BOOL behindClear; // an async removeAll was queued: do the disk change on the disk queue
} HJCommonCacheWriteTicket;

/// An ordered write whose disk change comes later, from the SDWebImage bridge (see `_beginWriteTokenForKey:`).
@interface _HJCommonCacheWriteToken : NSObject {
@public
    NSString *key;
    _HJCommonCacheKeyWrite *write;
    HJCommonCacheWriteTicket ticket;
    uint64_t memorySerial; // of the entry that was in memory when a write that leaves memory alone was asked for
}
@end
@implementation _HJCommonCacheWriteToken
@end

/// Async disk reads of one key that run as one (see objectForKey:withBlock:). Guarded by `_readsLock`.
@interface _HJCommonCachePendingRead : NSObject {
@public
    uint64_t generation;
    NSMutableArray *blocks;
}
@end
@implementation _HJCommonCachePendingRead
@end

@implementation HJCommonCache {
    HJCommonCacheStripe _stripes[kHJStripeCount];
    NSMutableDictionary<NSString *, _HJCommonCacheKeyWrite *> *_keyWrites[kHJStripeCount]; // stripe lock
    os_unfair_lock _epochLock;
    uint64_t _epoch;            // removeAll count (_epochLock)
    NSInteger _queuedClears;    // async removeAll not done yet (_epochLock)
    _Atomic(NSUInteger) _keptBytes; // total keptBytes of all keys; only grows on the disk queue (see _diskChangeForKey:)
    pthread_rwlock_t _diskLock; // key disk changes: read; removeAll disk wipe: write
    BOOL _diskLockInitialized;
    os_unfair_lock _readsLock;
    NSMutableDictionary<NSString *, _HJCommonCachePendingRead *> *_pendingReads;
}

#pragma mark - Initializer

- (instancetype)init {
    NSLog(@"Use \"initWithName\" or \"initWithPath\" to create HJCommonCache instance.");
    return [self initWithPath:@""];
}

- (instancetype)initWithName:(NSString *)name {
    if (name.length == 0) return nil;
    NSString *cacheFolder = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
    NSString *path = [cacheFolder stringByAppendingPathComponent:name];
    return [self initWithPath:path];
}

- (instancetype)initWithPath:(NSString *)path {
    return [self initWithPath:path threshold:1024 * 20]; // 20KB
}

// Both initializers are designated, and none calls the other: a Swift subclass that overrides only the older one has a
// stub for the other that traps.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-designated-initializers"
- (instancetype)initWithPath:(NSString *)path threshold:(NSUInteger)threshold {
    return [self _initWithPath:path threshold:threshold multiProcess:NO];
}

- (instancetype)initWithPath:(NSString *)path threshold:(NSUInteger)threshold multiProcess:(BOOL)multiProcess {
    return [self _initWithPath:path threshold:threshold multiProcess:multiProcess];
}

- (instancetype)_initWithPath:(NSString *)path threshold:(NSUInteger)threshold multiProcess:(BOOL)multiProcess {
    if (path.length == 0) return nil;
    
    NSString *name = [path lastPathComponent];
    
    HJKVStorageType type = threshold == 0 ? HJKVStorageTypeFile : (threshold == NSUIntegerMax ? HJKVStorageTypeSQLite : HJKVStorageTypeMixed);
    HJDiskCache *diskCache = [[HJDiskCache alloc] initWithPath:path storageType:type inlineThreshold:threshold multiProcess:multiProcess];
    if (!diskCache) return nil;
    // archived objects; refused when the path holds raw data of another cache (see "Wrappers of one path" in HJDiskCache.m)
    if ([diskCache _claimFormat:1 fileNameBlock:nil] < 0) return nil;

    HJMemoryCache *memoryCache = [HJMemoryCache new];
    memoryCache.name = name;
    if (diskCache.multiProcess) [memoryCache _followChanges:[diskCache _keyChanges]];
    
    self = [super init];
    _name = name;
    
    _diskCache = diskCache;
    _memoryCache = memoryCache;
    for (NSUInteger i = 0; i < kHJStripeCount; i++) {
        _stripes[i] = (HJCommonCacheStripe){ .lock = OS_UNFAIR_LOCK_INIT, .generation = 0, .writers = 0, .sequence = 0 };
        _keyWrites[i] = [NSMutableDictionary new];
    }
    _epochLock = OS_UNFAIR_LOCK_INIT;
    _diskLockInitialized = (pthread_rwlock_init(&_diskLock, NULL) == 0);
    _readsLock = OS_UNFAIR_LOCK_INIT;
    _pendingReads = [NSMutableDictionary new];

    // Disk identity already resolves path aliases. Publish only fully initialized caches.
    HJCommonCache *shared = [diskCache _sharedWrapper:self kind:[HJCommonCache class]];
    if (shared != self) return shared;
    diskCache.name = name;
    
    return self;
}
#pragma clang diagnostic pop

- (void)dealloc {
    if (_diskLockInitialized) pthread_rwlock_destroy(&_diskLock);
}

+ (instancetype)cacheWithName:(NSString *)name {
    return [[self alloc] initWithName:name];
}

+ (instancetype)cacheWithPath:(NSString *)path {
    return [[self alloc] initWithPath:path];
}

#pragma mark - Consistency (see the comment at the top)

- (HJCommonCacheStripe *)_stripeForKey:(NSString *)key {
    return &_stripes[key.hash & (kHJStripeCount - 1)];
}

/// Starts a write of `key`. Returns the generation it set.
- (uint64_t)_beginWriteForKey:(NSString *)key {
    HJCommonCacheStripe *stripe = [self _stripeForKey:key];
    os_unfair_lock_lock(&stripe->lock);
    uint64_t generation = ++stripe->generation;
    stripe->writers++;
    os_unfair_lock_unlock(&stripe->lock);
    return generation;
}

/// Ends a write of `key`, once the disk has it.
- (void)_endWriteForKey:(NSString *)key {
    HJCommonCacheStripe *stripe = [self _stripeForKey:key];
    os_unfair_lock_lock(&stripe->lock);
    stripe->writers--;
    os_unfair_lock_unlock(&stripe->lock);
}

- (void)_beginWriteAll {
    for (NSUInteger i = 0; i < kHJStripeCount; i++) {
        os_unfair_lock_lock(&_stripes[i].lock);
        _stripes[i].generation++;
        _stripes[i].writers++;
        os_unfair_lock_unlock(&_stripes[i].lock);
    }
}

- (void)_endWriteAll {
    for (NSUInteger i = 0; i < kHJStripeCount; i++) {
        os_unfair_lock_lock(&_stripes[i].lock);
        _stripes[i].writers--;
        os_unfair_lock_unlock(&_stripes[i].lock);
    }
}

/// Snapshot taken before a disk read. NO if a write of the stripe is in progress: what the read returns may
/// then be older than what that write put in memory, so it must not be cached.
- (BOOL)_readSnapshotForKey:(NSString *)key generation:(uint64_t *)generation {
    HJCommonCacheStripe *stripe = [self _stripeForKey:key];
    uint32_t version = [_memoryCache _versionOfKey:key];
    os_unfair_lock_lock(&stripe->lock);
    BOOL valid = stripe->writers == 0;
    *generation = HJCommonCacheSnapshot(stripe, version);
    os_unfair_lock_unlock(&stripe->lock);
    return valid;
}

/// Puts what a disk read returned in memory, unless a write may have overlapped the read, or memory already
/// has the key (then it has the current value). `cost` is the size of the stored value.
- (void)_cacheObject:(id)object extendedData:(nullable NSData *)extendedData forKey:(NSString *)key
                cost:(NSUInteger)cost snapshot:(uint64_t)generation {
    [self _cacheObject:object extendedData:extendedData forKey:key cost:cost snapshot:generation replace:NO];
}

/// `replace` YES: also replaces what memory has (the SDWebImage bridge: e.g. an image of another class).
- (void)_cacheObject:(id)object forKey:(NSString *)key cost:(NSUInteger)cost snapshot:(uint64_t)generation replace:(BOOL)replace {
    [self _cacheObject:object extendedData:nil forKey:key cost:cost snapshot:generation replace:replace];
}

- (void)_cacheObject:(id)object extendedData:(nullable NSData *)extendedData forKey:(NSString *)key
                cost:(NSUInteger)cost snapshot:(uint64_t)generation replace:(BOOL)replace {
    HJCommonCacheStripe *stripe = [self _stripeForKey:key];
    dispatch_block_t release = nil;
    os_unfair_lock_lock(&stripe->lock);
    // containsObjectForKey: does not change the LRU order (objectForKey: would)
    uint32_t version = (uint32_t)generation;
    if (HJCommonCacheSnapshot(stripe, version) == generation && (replace || ![_memoryCache containsObjectForKey:key])) {
        [_memoryCache _setObject:object forKey:key extendedData:extendedData cost:cost version:&version writeToken:nil releaseAfter:&release];
    }
    os_unfair_lock_unlock(&stripe->lock);
    if (release) release();
}

/// Whether what the disk holds for `key` is about to be removed: by a removal of the key that has not ended (nor a later
/// write of it), or by an async removeAll still queued (everything on disk is from before it: later writes wait behind it).
/// A sync read then finds nothing, as if the removal had been done.
- (BOOL)_isRemovalPendingForKey:(NSString *)key {
    NSUInteger index = key.hash & (kHJStripeCount - 1);
    HJCommonCacheStripe *stripe = &_stripes[index];
    os_unfair_lock_lock(&stripe->lock);
    BOOL pending = NO;
    if (stripe->writers > 0) { // a removeAll counts in every stripe
        _HJCommonCacheKeyWrite *write = _keyWrites[index][key];
        pending = write && write->removal != 0;
        if (!pending) {
            os_unfair_lock_lock(&_epochLock);
            pending = _queuedClears > 0;
            os_unfair_lock_unlock(&_epochLock);
        }
    }
    os_unfair_lock_unlock(&stripe->lock);
    return pending;
}

#pragma mark - Order of writes (see the comment at the top)

/// Starts a write of `key`: generation, sequence number and epoch, and `memoryChange` in the same critical section.
- (_HJCommonCacheKeyWrite *)_beginOrderedWriteForKey:(NSString *)key
                                              ticket:(HJCommonCacheWriteTicket *)ticket
                                             removal:(BOOL)removal
                                        memoryChange:(HJCommonCacheMemoryChange)memoryChange {
    NSUInteger index = key.hash & (kHJStripeCount - 1);
    HJCommonCacheStripe *stripe = &_stripes[index];
    os_unfair_lock_lock(&stripe->lock);
    os_unfair_lock_lock(&_epochLock);
    ticket->epoch = _epoch;
    ticket->behindClear = _queuedClears > 0;
    os_unfair_lock_unlock(&_epochLock);
    ++stripe->generation;
    stripe->writers++;
    _HJCommonCacheKeyWrite *write = _keyWrites[index][key];
    if (!write) {
        write = [_HJCommonCacheKeyWrite new];
        write->stripe = index;
        _keyWrites[index][key] = write;
    }
    write->users++;
    write->epoch = ticket->epoch;
    ticket->sequence = ++stripe->sequence;
    [write->waiting addIndex:(NSUInteger)ticket->sequence];
    if (removal) write->removal = ticket->sequence;
    [_memoryCache _beginWriteOfKey:key];
    dispatch_block_t release = nil;
    if (memoryChange) memoryChange(&release);
    os_unfair_lock_unlock(&stripe->lock);
    if (release) release();
    return write;
}

/// Runs or defers the disk change, then resolves any candidates that can run or have been superseded.
/// `size`: archived bytes that `diskChange` holds, counted while it is deferred.
- (void)_diskChangeForKey:(NSString *)key
                   write:(_HJCommonCacheKeyWrite *)write
                  ticket:(HJCommonCacheWriteTicket)ticket
                keepable:(BOOL)keepable
                    size:(NSUInteger)size
             onDiskQueue:(BOOL)onDiskQueue
                  change:(BOOL (^)(void))diskChange
                    done:(nullable void (^)(BOOL ok))done {
    HJCommonCacheStripe *stripe = &_stripes[write->stripe];
    pthread_mutex_lock(&write->mutex);
    pthread_rwlock_rdlock(&_diskLock);
    os_unfair_lock_lock(&stripe->lock);
    [write->waiting removeIndex:(NSUInteger)ticket.sequence];
    NSUInteger latestWaiting = write->waiting.lastIndex;
    os_unfair_lock_unlock(&stripe->lock);
    os_unfair_lock_lock(&_epochLock);
    uint64_t epoch = _epoch;
    os_unfair_lock_unlock(&_epochLock);

    BOOL deferred = NO;
    BOOL ok = YES;
    if (epoch == ticket.epoch && ticket.sequence > write->landed && diskChange) {
        BOOL laterWaiting = latestWaiting != NSNotFound && latestWaiting > ticket.sequence;
        // Neither total exceeds its limit, so the subtractions cannot wrap: keepable writes come as barriers on the
        // disk queue, one at a time, and other threads only lower _keptBytes between this check and the addition.
        BOOL fits = size <= kHJKeptBytesPerKey - write->keptBytes &&
                    size <= kHJKeptBytesPerCache - atomic_load(&_keptBytes);
        if (!(keepable && laterWaiting && fits) && (ok = diskChange())) {
            write->landed = ticket.sequence;
        } else if (keepable && laterWaiting) {
            _HJCommonCacheWriteCandidate *candidate = [_HJCommonCacheWriteCandidate new];
            candidate->sequence = ticket.sequence;
            candidate->epoch = ticket.epoch;
            if (fits) {
                candidate->change = diskChange;
                candidate->size = size;
                write->keptBytes += size;
                atomic_fetch_add(&_keptBytes, size);
            }
            candidate->done = done;
            if (!write->candidates) write->candidates = [NSMutableArray new];
            NSUInteger index = write->candidates.count;
            while (index > 0 && write->candidates[index - 1]->sequence > ticket.sequence) index--;
            [write->candidates insertObject:candidate atIndex:index];
            deferred = YES;
        }
    }

    NSMutableArray<_HJCommonCacheWriteCandidate *> *resolved = nil;
    for (NSUInteger index = deferred ? 0 : write->candidates.count; index > 0; index--) {
        _HJCommonCacheWriteCandidate *candidate = write->candidates[index - 1];
        if (candidate->epoch != epoch || candidate->sequence <= write->landed) {
            candidate->stored = YES;
        } else if (latestWaiting != NSNotFound && latestWaiting > candidate->sequence) {
            continue;
        } else {
            candidate->stored = candidate->change && candidate->change();
            if (candidate->stored) write->landed = candidate->sequence;
        }
        if (!resolved) resolved = [NSMutableArray new];
        [resolved addObject:candidate];
        write->keptBytes -= candidate->size;
        atomic_fetch_sub(&_keptBytes, candidate->size);
        [write->candidates removeObjectAtIndex:index - 1];
    }
    pthread_rwlock_unlock(&_diskLock);
    pthread_mutex_unlock(&write->mutex);
    // a removal kept for a later write has not ended: that write ends it
    [self _endOrderedWriteForKey:key write:write sequence:deferred ? 0 : ticket.sequence];

    if (resolved.count) {
        // Drop archived payloads after unlocking, before handing the results to callers.
        for (_HJCommonCacheWriteCandidate *candidate in resolved) candidate->change = nil;
        dispatch_block_t call = ^{
            for (_HJCommonCacheWriteCandidate *candidate in resolved.reverseObjectEnumerator) {
                if (candidate->done) candidate->done(candidate->stored);
            }
        };
        if (onDiskQueue) call();
        else [_diskCache _writeAsync:call];
    }
    if (!deferred && done) done(ok);
}

- (void)_endOrderedWriteForKey:(NSString *)key write:(_HJCommonCacheKeyWrite *)write sequence:(uint64_t)sequence {
    NSUInteger index = write->stripe;
    HJCommonCacheStripe *stripe = &_stripes[index];
    os_unfair_lock_lock(&stripe->lock);
    stripe->writers--;
    if (sequence >= write->removal) write->removal = 0;
    [_memoryCache _endWriteOfKey:key];
    if (--write->users == 0) [_keyWrites[index] removeObjectForKey:key];
    os_unfair_lock_unlock(&stripe->lock);
}

/// Reserve before either user callback. Only the entry still bearing our token gets the archived cost.
/// `given` NO: the extended data is the one associated with `object`; YES: it is `extendedData`.
- (BOOL)_storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key
        extendedData:(nullable NSData *)extendedData given:(BOOL)given waitBehindClear:(BOOL)wait {
    if (!key) return NO;
    key = [key copy];
    HJDiskCache *diskCache = _diskCache;
    HJMemoryCache *memoryCache = _memoryCache;
    id metadata = object ? (given ? extendedData : [HJDiskCache getExtendedDataFromObject:object]) : nil;
    BOOL storable = !metadata || [metadata isKindOfClass:[NSData class]];
    extendedData = storable ? [metadata copy] : nil;
    NSObject *costToken = object ? [NSObject new] : nil;
    HJCommonCacheWriteTicket ticket = {0};
    _HJCommonCacheKeyWrite *write = [self _beginOrderedWriteForKey:key ticket:&ticket removal:!object memoryChange:^(dispatch_block_t __strong *release) {
        [memoryCache _setObject:object forKey:key extendedData:extendedData cost:0 version:NULL writeToken:costToken releaseAfter:release];
    }];
    NSData *value = object && storable ? [diskCache _archiveObject:object] : nil;
    if (value) [memoryCache _finalizeCost:value.length forKey:key writeToken:costToken];
    NSString *filename = [diskCache _customFilenameForKey:key size:value.length];
    __block BOOL ok = !object || value != nil;
    BOOL (^diskChange)(void) = ^BOOL{
        ok = object ? value && [diskCache _storeArchivedValue:value extendedData:extendedData forKey:key filename:filename]
                    : [diskCache storeObject:nil forKey:key];
        return ok;
    };
    if (ticket.behindClear) {
        dispatch_block_t change = ^{
            [self _diskChangeForKey:key write:write ticket:ticket keepable:NO size:0 onDiskQueue:YES change:diskChange done:nil];
        };
        // On the disk queue itself, waiting for the queued clear would deadlock.
        if (wait && [diskCache _writeSync:change]) return ok;
        [diskCache _writeAsync:change];
        return NO;
    }
    [self _diskChangeForKey:key write:write ticket:ticket keepable:NO size:0 onDiskQueue:NO change:diskChange done:nil];
    return ok;
}

/// Publish the new epoch, detach memory and reserve the disk barrier together. A synchronous wipe
/// takes the disk lock first, matching the disk -> stripe lock order used by key writes.
/// `change` returns whether the disk was wiped; it only matters with `clearMemory` NO (see _clearMemoryAfterFailedWipe).
- (void)_removeAllQueued:(BOOL)queued
             clearMemory:(BOOL)clearMemory
              diskChange:(BOOL (^)(void))change
              completion:(nullable dispatch_block_t)completion {
    if (!queued) pthread_rwlock_wrlock(&_diskLock);
    for (NSUInteger i = 0; i < kHJStripeCount; i++) {
        os_unfair_lock_lock(&_stripes[i].lock);
        _stripes[i].generation++;
        _stripes[i].writers++;
    }
    os_unfair_lock_lock(&_epochLock);
    _epoch++;
    if (queued) _queuedClears++;
    os_unfair_lock_unlock(&_epochLock);
    dispatch_block_t release = clearMemory ? [_memoryCache _detachAllForRelease] : nil;
    if (queued) {
        [_diskCache _writeAsync:^{
            pthread_rwlock_wrlock(&self->_diskLock);
            if (!change() && !clearMemory) [self _clearMemoryAfterFailedWipe];
            pthread_rwlock_unlock(&self->_diskLock);
            os_unfair_lock_lock(&self->_epochLock);
            self->_queuedClears--;
            os_unfair_lock_unlock(&self->_epochLock);
            [self _endWriteAll];
            if (completion) completion();
        }];
    }
    for (NSUInteger i = kHJStripeCount; i > 0; i--) {
        os_unfair_lock_unlock(&_stripes[i - 1].lock);
    }
    if (!queued) {
        change();
        pthread_rwlock_unlock(&_diskLock);
        [self _endWriteAll];
    }
    // A value's dealloc can synchronously write to this cache.
    if (release) release();
}

/// A removeAll that leaves memory alone could not wipe the disk. The writes asked for before it are skipped all the same,
/// so memory may have values the disk never gets, over older ones. Memory lets go of all but the keys written after
/// the removeAll: their writes wait for their turn on the disk behind it (call on the disk queue, in that turn).
- (void)_clearMemoryAfterFailedWipe {
    NSMutableArray<NSString *> *later = [NSMutableArray new];
    dispatch_block_t release = nil;
    for (NSUInteger i = 0; i < kHJStripeCount; i++) os_unfair_lock_lock(&_stripes[i].lock);
    os_unfair_lock_lock(&_epochLock);
    uint64_t epoch = _epoch;
    os_unfair_lock_unlock(&_epochLock);
    for (NSUInteger i = 0; i < kHJStripeCount; i++) {
        [_keyWrites[i] enumerateKeysAndObjectsUsingBlock:^(NSString *key, _HJCommonCacheKeyWrite *write, BOOL *stop) {
            if (write->epoch == epoch) [later addObject:key];
        }];
    }
    [_memoryCache _removeAllObjectsExceptForKeys:later releaseAfter:&release];
    for (NSUInteger i = kHJStripeCount; i > 0; i--) os_unfair_lock_unlock(&_stripes[i - 1].lock);
    if (release) dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), release); // a dealloc may write the cache
}

#pragma mark - Ordered writes of the SDWebImage bridge

/// Starts an ordered write of `key` now, with an optional memory update (a nil object removes the entry).
/// The disk change comes later, with `_finishWriteToken:diskChange:` run as a barrier on the disk queue, so it is
/// ordered with removeAll and with the sync writes queued behind one.
- (id)_beginWriteTokenForKey:(NSString *)key
                memoryObject:(nullable id)object
                        cost:(NSUInteger)cost
                updateMemory:(BOOL)updateMemory {
    _HJCommonCacheWriteToken *token = [_HJCommonCacheWriteToken new];
    token->key = [key copy];
    HJMemoryCache *memoryCache = _memoryCache;
    token->write = [self _beginOrderedWriteForKey:token->key ticket:&token->ticket removal:updateMemory && !object
                                    memoryChange:updateMemory ? ^(dispatch_block_t __strong *release) {
        [memoryCache _setObject:object forKey:token->key cost:cost writeToken:nil releaseAfter:release];
    } : ^(dispatch_block_t __strong *release) {
        token->memorySerial = [memoryCache _serialForKey:token->key];
    }];
    return token;
}

/// The write (begun with `updateMemory` NO) is on disk: the entry that was in memory when it was asked for is outdated.
/// One put there since is newer, and stays.
- (void)_removeMemoryReplacedByToken:(id)token {
    _HJCommonCacheWriteToken *t = token;
    if (t) [_memoryCache _removeObjectForKey:t->key serial:t->memorySerial];
}

/// Runs the disk change if its epoch and successful write sequence still allow it, then ends the write.
- (void)_finishWriteToken:(id)token diskChange:(nullable BOOL (^)(void))diskChange {
    _HJCommonCacheWriteToken *t = token;
    if (!t) return;
    // The bridge's queued reads rely on this barrier to settle the write.
    [self _diskChangeForKey:t->key write:t->write ticket:t->ticket keepable:NO size:0 onDiskQueue:YES change:diskChange done:nil];
}

#pragma mark - Access Methods

- (BOOL)containsObjectForKey:(NSString *)key {
    if ([_memoryCache containsObjectForKey:key]) return YES;
    if (!key || [self _isRemovalPendingForKey:key]) return NO;
    return [_diskCache containsObjectForKey:key];
}

- (void)containsObjectForKey:(NSString *)key withBlock:(nullable void(^)(NSString *key, BOOL contains))block {
    key = [key copy];
    if (!block) return;
    
    if ([_memoryCache containsObjectForKey:key]) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            block(key, YES);
        });
    } else {
        [_diskCache containsObjectForKey:key withBlock:block];
    }
}

- (nullable id<NSCoding>)objectForKey:(NSString *)key {
    id<NSCoding> object = [_memoryCache objectForKey:key];
    if (object || !key) return object;
    NSData *extendedData = nil;
    return [self _readObjectForKey:key extendedData:&extendedData associate:YES];
}

- (nullable id<NSCoding>)objectForKey:(NSString *)key extendedData:(NSData **)extendedData {
    id<NSCoding> object = [_memoryCache _objectForKey:key extendedData:extendedData];
    if (object || !key) return object;
    return [self _readObjectForKey:key extendedData:extendedData associate:NO];
}

/// Reads the disk and fills memory, with the extended data of the entry. `associate`: also sets or clears it on the
/// object, as HJDiskCache's objectForKey: does (before other threads can get the object from memory).
- (nullable id)_readObjectForKey:(NSString *)key extendedData:(NSData **)extendedData associate:(BOOL)associate {
    uint64_t generation = 0;
    BOOL valid = [self _readSnapshotForKey:key generation:&generation];
    if (!valid && [self _isRemovalPendingForKey:key]) {
        *extendedData = nil;
        return nil;
    }
    NSUInteger size = 0;
    id object = [_diskCache _objectForKey:key valueSize:&size extendedData:extendedData];
    if (object && associate) [HJDiskCache setExtendedData:*extendedData toObject:object];
    if (object && valid) [self _cacheObject:object extendedData:*extendedData forKey:key cost:size snapshot:generation];
    return object;
}

/// Concurrent async reads of a key that misses memory share one disk read and one unarchiving: a request joins
/// the read in progress if it has the same snapshot (no write of the stripe started in between, none in progress).
/// Every block is called, with the same object; the first one on the reading thread, the others dispatched.
- (void)objectForKey:(NSString *)key withBlock:(nullable void(^)(NSString *key, id<NSCoding> _Nullable object))block {
    key = [key copy];
    if (!block) return;
    id<NSCoding> object = [_memoryCache objectForKey:key];
    if (object || !key) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            block(key, object);
        });
        return;
    }
    uint64_t generation = 0;
    BOOL valid = [self _readSnapshotForKey:key generation:&generation];
    _HJCommonCachePendingRead *read = [_HJCommonCachePendingRead new];
    read->generation = generation;
    read->blocks = [NSMutableArray arrayWithObject:[block copy]];
    if (valid) {
        os_unfair_lock_lock(&_readsLock);
        _HJCommonCachePendingRead *current = _pendingReads[key];
        if (current && current->generation == generation) {
            [current->blocks addObject:read->blocks.firstObject];
            os_unfair_lock_unlock(&_readsLock);
            return;
        }
        _pendingReads[key] = read; // replaces one from an older snapshot, which completes on its own
        os_unfair_lock_unlock(&_readsLock);
    }
    
    __weak typeof(self) _self = self;
    HJDiskCache *diskCache = _diskCache;
    [diskCache _readAsync:^{
        NSUInteger size = 0;
        NSData *extendedData = nil;
        id object = [diskCache _objectForKey:key valueSize:&size extendedData:&extendedData];
        if (object) [HJDiskCache setExtendedData:extendedData toObject:object];
        NSArray *blocks = nil;
        __strong typeof(_self) self = _self;
        if (self && valid) {
            os_unfair_lock_lock(&self->_readsLock);
            if (self->_pendingReads[key] == read) [self->_pendingReads removeObjectForKey:key];
            blocks = [read->blocks copy]; // no one can join any more
            os_unfair_lock_unlock(&self->_readsLock);
            if (object) [self _cacheObject:object extendedData:extendedData forKey:key cost:size snapshot:generation];
        } else {
            // not registered (or the cache is gone, and nothing can join it): only its own block
            blocks = [read->blocks copy];
        }
        for (NSUInteger i = 1; i < blocks.count; i++) {
            void (^waiter)(NSString *, id<NSCoding>) = blocks[i];
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                waiter(key, object);
            });
        }
        void (^first)(NSString *, id<NSCoding>) = blocks.firstObject;
        first(key, object);
    }];
}

- (void)setObject:(nullable id<NSCoding>)object forKey:(NSString *)key {
    [self _storeObject:object forKey:key extendedData:nil given:NO waitBehindClear:NO];
}

- (BOOL)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key {
    return [self _storeObject:object forKey:key extendedData:nil given:NO waitBehindClear:YES];
}

- (BOOL)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key extendedData:(nullable NSData *)extendedData {
    return [self _storeObject:object forKey:key extendedData:extendedData given:YES waitBehindClear:YES];
}

- (void)setObject:(nullable id<NSCoding>)object forKey:(NSString *)key withBlock:(nullable void(^)(void))block {
    [self storeObject:object forKey:key completion:block ? ^(BOOL stored) { block(); } : nil];
}

- (void)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key completion:(nullable void(^)(BOOL stored))completion {
    key = [key copy];
    if (!key) {
        if (completion) [_diskCache storeObject:object forKey:key completion:completion]; // calls back, stores nothing
        return;
    }
    HJMemoryCache *memoryCache = _memoryCache;
    HJDiskCache *diskCache = _diskCache;
    HJCommonCacheWriteTicket ticket = {0};
    NSObject *costToken = object ? [NSObject new] : nil;
    // taken now, for memory and disk alike: the association may belong to another entry by the time this is archived
    id associated = object ? [HJDiskCache getExtendedDataFromObject:object] : nil;
    BOOL storable = !associated || [associated isKindOfClass:[NSData class]];
    NSData *extendedData = storable ? [associated copy] : nil;
    _HJCommonCacheKeyWrite *write = [self _beginOrderedWriteForKey:key ticket:&ticket removal:!object memoryChange:^(dispatch_block_t __strong *release) {
        [memoryCache _setObject:object forKey:key extendedData:extendedData cost:0 version:NULL writeToken:costToken releaseAfter:release];
    }];
    // the cache stays alive until its queued writes are done
    [diskCache _writeAsync:^{
        // archived outside of the locks: customArchiveBlock is user code
        BOOL removing = object == nil;
        NSData *value = removing || !storable ? nil : [diskCache _archiveObject:object];
        if (value) [memoryCache _finalizeCost:value.length forKey:key writeToken:costToken];
        // one that cannot be archived is not kept for a later one: it fails now (as storeObject:forKey:)
        BOOL archived = removing || value != nil;
        NSString *filename = [diskCache _customFilenameForKey:key size:value.length];
        NSUInteger size = value.length + extendedData.length;
        [self _diskChangeForKey:key write:write ticket:ticket keepable:archived size:size onDiskQueue:YES change:^BOOL{
            if (removing) return [diskCache storeObject:nil forKey:key];
            if (!value || ![diskCache _storeArchivedValue:value extendedData:extendedData forKey:key filename:filename]) return NO;
            return YES;
        } done:archived || !completion ? completion : ^(BOOL ok) { completion(NO); }];
    }];
}

- (void)removeObjectForKey:(NSString *)key {
    [self _storeObject:nil forKey:key extendedData:nil given:NO waitBehindClear:NO];
}

- (void)removeObjectForKey:(NSString *)key withBlock:(nullable void(^)(NSString *key))block {
    key = [key copy];
    if (!key) {
        [_diskCache removeObjectForKey:key withBlock:block];
        return;
    }
    HJMemoryCache *memoryCache = _memoryCache;
    HJDiskCache *diskCache = _diskCache;
    HJCommonCacheWriteTicket ticket = {0};
    _HJCommonCacheKeyWrite *write = [self _beginOrderedWriteForKey:key ticket:&ticket removal:YES memoryChange:^(dispatch_block_t __strong *release) {
        [memoryCache _setObject:nil forKey:key cost:0 writeToken:nil releaseAfter:release];
    }];
    [diskCache _writeAsync:^{
        [self _diskChangeForKey:key write:write ticket:ticket keepable:YES size:0 onDiskQueue:YES change:^BOOL{
            return [diskCache storeObject:nil forKey:key];
        } done:block ? ^(BOOL ok) { block(key); } : nil];
    }];
}

- (void)removeAllObjects {
    [self _removeAllQueued:NO clearMemory:YES diskChange:^BOOL{ [self->_diskCache removeAllObjects]; return YES; } completion:nil];
}

- (void)removeAllObjectsWithBlock:(void(^)(void))block {
    [self _removeAllQueued:YES clearMemory:YES diskChange:^BOOL{ [self->_diskCache removeAllObjects]; return YES; } completion:block];
}

/// `progress` and `end` are called in order on a private serial queue (not while the disk is locked for the wipe).
- (void)removeAllObjectsWithProgressBlock:(nullable void(^)(int removedCount, int totalCount))progress
                                 endBlock:(nullable void(^)(BOOL error))end {
    HJDiskCache *diskCache = _diskCache;
    dispatch_queue_t callbacks = dispatch_queue_create("com.hj.cache.common.removeall", DISPATCH_QUEUE_SERIAL);
    __block BOOL failed = YES;
    [self _removeAllQueued:YES clearMemory:YES diskChange:^BOOL{
        [diskCache _removeAllObjectsNowWithProgressBlock:progress ? ^(int removedCount, int totalCount) {
            dispatch_async(callbacks, ^{ progress(removedCount, totalCount); });
        } : nil endBlock:^(BOOL error) {
            failed = error;
        }];
        return !failed;
    } completion:^{
        if (end) dispatch_async(callbacks, ^{ end(failed); });
    }];
}

- (NSString *)description {
    if (_name) return [NSString stringWithFormat:@"<%@: %p> (%@)", self.class, self, _name];
    else return [NSString stringWithFormat:@"<%@: %p>", self.class, self];
}

@end
