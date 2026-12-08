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
#import <os/lock.h>
#import <pthread/pthread.h>

@interface HJDiskCache ()
- (nullable id)_objectForKey:(NSString *)key valueSize:(nullable NSUInteger *)valueSize;
- (NSUInteger)_setObject:(nullable id)object forKey:(NSString *)key;
- (nullable NSData *)_archivedValueForObject:(id)object extendedData:(NSData * _Nullable * _Nonnull)extendedData;
- (BOOL)_storeArchivedValue:(NSData *)value extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
- (void)_readAsync:(dispatch_block_t)block;
- (void)_writeAsync:(dispatch_block_t)block;
- (BOOL)_writeSync:(dispatch_block_t)block;
- (int)_claimFormat:(int)format fileNameBlock:(nullable NSString *(^)(NSString *key))fileNameBlock;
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
 */

/*
 Order of writes
 ---------------
 A sync write changes the disk on the caller's thread, an async one later on the disk queue. Without care, an async
 write asked for first could reach the disk after a sync write asked for later (memory keeps the later one, the disk
 the earlier one), and an async removeAll asked for first could wipe a later sync write. The last write asked for must
 win on both layers:
 - Per key: every write takes a sequence number under the stripe lock, in the same critical section as its memory
   change, so memory follows the order asked for. Its disk change runs under a per-key mutex (only for keys with a
   write in progress) and is skipped if a later write of the key was asked for meanwhile (that one does the disk).
 - removeAll bumps an epoch before it clears memory. A key's disk change is skipped if a removeAll was asked for
   after it. Disk changes of keys hold `_diskLock` for reading, a removeAll's disk wipe holds it for writing, so an
   older key write in flight cannot land after the wipe.
 - A sync write asked for while an async removeAll is still queued does its disk change on the disk queue, behind the
   removeAll (the call returns without waiting, so it cannot deadlock with a callback that runs on that queue).
 No lock is held while user code runs: callbacks run after the locks are released.
 */
enum : NSUInteger { kHJStripeCount = 64 }; // an integer constant expression: sizes the arrays below

typedef struct {
    os_unfair_lock lock;
    uint64_t generation;
    uint32_t writers; // writes in progress
    uint64_t sequence; // last write sequence number given out
} HJCommonCacheStripe;

/// Writes in progress of one key (see "Order of writes"). Lives in its stripe's table while `users` > 0.
@interface _HJCommonCacheKeyWrite : NSObject {
@public
    pthread_mutex_t mutex; // held during the disk change
    uint64_t latest;       // sequence number of the last write asked for (stripe lock)
    uint64_t latestOwn;    // the same, without the bridge's writes (stripe lock)
    NSUInteger users;      // writes in progress (stripe lock)
}
@end
@implementation _HJCommonCacheKeyWrite
- (instancetype)init {
    self = [super init];
    pthread_mutex_init(&mutex, NULL);
    return self;
}
- (void)dealloc {
    pthread_mutex_destroy(&mutex);
}
@end

/// What a write took when it was asked for.
typedef struct {
    uint64_t sequence;
    uint64_t epoch;
    BOOL behindClear; // an async removeAll was queued: do the disk change on the disk queue
    BOOL bridge;      // a write of the SDWebImage bridge (set by the caller before it begins)
} HJCommonCacheWriteTicket;

/// An ordered write whose disk change comes later, from the SDWebImage bridge (see `_beginWriteTokenForKey:`).
@interface _HJCommonCacheWriteToken : NSObject {
@public
    NSString *key;
    _HJCommonCacheKeyWrite *write;
    HJCommonCacheWriteTicket ticket;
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
    pthread_rwlock_t _diskLock; // key disk changes: read; removeAll disk wipe: write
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

- (instancetype)initWithPath:(NSString *)path threshold:(NSUInteger)threshold {
    if (path.length == 0) return nil;
    
    NSString *name = [path lastPathComponent];
    
    HJDiskCache *diskCache = [[HJDiskCache alloc] initWithPath:path inlineThreshold:threshold];
    if (!diskCache) return nil;
    // archived objects; refused when the path holds raw data of another cache (see "Wrappers of one path" in HJDiskCache.m)
    if ([diskCache _claimFormat:1 fileNameBlock:nil] < 0) return nil;
    diskCache.name = name;
    
    HJMemoryCache *memoryCache = [HJMemoryCache new];
    memoryCache.name = name;
    
    self = [super init];
    _name = name;
    
    _diskCache = diskCache;
    _memoryCache = memoryCache;
    for (NSUInteger i = 0; i < kHJStripeCount; i++) {
        _stripes[i] = (HJCommonCacheStripe){ .lock = OS_UNFAIR_LOCK_INIT, .generation = 0, .writers = 0, .sequence = 0 };
        _keyWrites[i] = [NSMutableDictionary new];
    }
    _epochLock = OS_UNFAIR_LOCK_INIT;
    pthread_rwlock_init(&_diskLock, NULL);
    _readsLock = OS_UNFAIR_LOCK_INIT;
    _pendingReads = [NSMutableDictionary new];
    
    return self;
}

- (void)dealloc {
    pthread_rwlock_destroy(&_diskLock);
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
    os_unfair_lock_lock(&stripe->lock);
    BOOL valid = stripe->writers == 0;
    *generation = stripe->generation;
    os_unfair_lock_unlock(&stripe->lock);
    return valid;
}

/// Puts what a disk read returned in memory, unless a write may have overlapped the read, or memory already
/// has the key (then it has the current value). `cost` is the size of the stored value.
- (void)_cacheObject:(id)object forKey:(NSString *)key cost:(NSUInteger)cost snapshot:(uint64_t)generation {
    [self _cacheObject:object forKey:key cost:cost snapshot:generation replace:NO];
}

/// `replace` YES: also replaces what memory has (the SDWebImage bridge: e.g. an image of another class).
- (void)_cacheObject:(id)object forKey:(NSString *)key cost:(NSUInteger)cost snapshot:(uint64_t)generation replace:(BOOL)replace {
    HJCommonCacheStripe *stripe = [self _stripeForKey:key];
    os_unfair_lock_lock(&stripe->lock);
    // containsObjectForKey: does not change the LRU order (objectForKey: would)
    if (stripe->generation == generation && (replace || ![_memoryCache containsObjectForKey:key])) {
        [_memoryCache setObject:object forKey:key withCost:cost];
    }
    os_unfair_lock_unlock(&stripe->lock);
}

#pragma mark - Order of writes (see the comment at the top)

/// Starts a write of `key`: generation, sequence number and epoch, and `memoryChange` in the same critical section.
- (_HJCommonCacheKeyWrite *)_beginOrderedWriteForKey:(NSString *)key
                                              ticket:(HJCommonCacheWriteTicket *)ticket
                                        memoryChange:(void (^)(void))memoryChange {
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
        _keyWrites[index][key] = write;
    }
    write->users++;
    ticket->sequence = ++stripe->sequence;
    write->latest = ticket->sequence;
    if (!ticket->bridge) write->latestOwn = ticket->sequence;
    if (memoryChange) memoryChange();
    os_unfair_lock_unlock(&stripe->lock);
    return write;
}

/// Runs `diskChange` unless a later write of the key, or a removeAll, was asked for since the ticket was taken.
- (void)_diskChangeForKey:(NSString *)key write:(_HJCommonCacheKeyWrite *)write
                   ticket:(HJCommonCacheWriteTicket)ticket change:(void (^)(void))diskChange {
    HJCommonCacheStripe *stripe = [self _stripeForKey:key];
    pthread_mutex_lock(&write->mutex);
    pthread_rwlock_rdlock(&_diskLock);
    os_unfair_lock_lock(&stripe->lock);
    // The bridge applies its own writes in the order they were asked for (one serial queue, then the disk queue),
    // so a later write of the bridge does not cancel an earlier one: only a later write of HJCommonCache does.
    BOOL current = ticket.bridge ? write->latestOwn < ticket.sequence : write->latest == ticket.sequence;
    os_unfair_lock_unlock(&stripe->lock);
    os_unfair_lock_lock(&_epochLock);
    current = current && _epoch == ticket.epoch;
    os_unfair_lock_unlock(&_epochLock);
    if (current && diskChange) diskChange();
    pthread_rwlock_unlock(&_diskLock);
    pthread_mutex_unlock(&write->mutex);
}

- (void)_endOrderedWriteForKey:(NSString *)key write:(_HJCommonCacheKeyWrite *)write {
    NSUInteger index = key.hash & (kHJStripeCount - 1);
    HJCommonCacheStripe *stripe = &_stripes[index];
    os_unfair_lock_lock(&stripe->lock);
    stripe->writers--;
    if (--write->users == 0) [_keyWrites[index] removeObjectForKey:key];
    os_unfair_lock_unlock(&stripe->lock);
}

/// A sync write: the disk change now, or on the disk queue behind a queued async removeAll.
- (void)_syncWriteForKey:(NSString *)key
            memoryChange:(void (^)(void))memoryChange
              diskChange:(void (^)(void))diskChange {
    (void)[self _syncWriteForKey:key memoryChange:memoryChange diskChange:diskChange waitBehindClear:NO];
}

/// `wait`: behind a queued removeAll, wait for the disk change (in turn on the disk queue) instead of returning at once.
/// Returns YES when the disk change has run (or was skipped as replaced) when this returns.
- (BOOL)_syncWriteForKey:(NSString *)key
            memoryChange:(void (^)(void))memoryChange
              diskChange:(void (^)(void))diskChange
         waitBehindClear:(BOOL)wait {
    HJCommonCacheWriteTicket ticket = {0};
    _HJCommonCacheKeyWrite *write = [self _beginOrderedWriteForKey:key ticket:&ticket memoryChange:memoryChange];
    if (ticket.behindClear) {
        dispatch_block_t change = ^{
            [self _diskChangeForKey:key write:write ticket:ticket change:diskChange];
            [self _endOrderedWriteForKey:key write:write];
        };
        // not on the disk queue itself: the removeAll queued there would wait for this
        if (wait && [_diskCache _writeSync:change]) return YES;
        [_diskCache _writeAsync:change];
        return NO;
    }
    [self _diskChangeForKey:key write:write ticket:ticket change:diskChange];
    [self _endOrderedWriteForKey:key write:write];
    return YES;
}

/// Starts a removeAll: epoch, generations of every stripe, memory. `queued`: an async one (see _queuedClears).
- (void)_beginRemoveAllQueued:(BOOL)queued {
    [self _beginRemoveAllQueued:queued clearMemory:YES];
}

- (void)_beginRemoveAllQueued:(BOOL)queued clearMemory:(BOOL)clearMemory {
    os_unfair_lock_lock(&_epochLock);
    _epoch++;
    if (queued) _queuedClears++;
    os_unfair_lock_unlock(&_epochLock);
    // after the epoch: a write that took the old epoch has made its memory change, which this clears
    [self _beginWriteAll];
    if (clearMemory) [_memoryCache removeAllObjects];
}

#pragma mark - Ordered writes of the SDWebImage bridge

/// Starts an ordered write of `key` now (sequence number, epoch, `memoryChange`), like the async writes above.
/// The disk change comes later, with `_finishWriteToken:diskChange:` run as a barrier on the disk queue, so it is
/// ordered with removeAll and with the sync writes queued behind one.
- (id)_beginWriteTokenForKey:(NSString *)key memoryChange:(nullable void (^)(void))memoryChange {
    _HJCommonCacheWriteToken *token = [_HJCommonCacheWriteToken new];
    token->key = [key copy];
    token->ticket.bridge = YES;
    token->write = [self _beginOrderedWriteForKey:token->key ticket:&token->ticket memoryChange:memoryChange];
    return token;
}

/// Runs `diskChange` unless a later write of the key, or a removeAll, was asked for since; ends the write.
- (void)_finishWriteToken:(id)token diskChange:(nullable void (^)(void))diskChange {
    _HJCommonCacheWriteToken *t = token;
    if (!t) return;
    [self _diskChangeForKey:t->key write:t->write ticket:t->ticket change:diskChange];
    [self _endOrderedWriteForKey:t->key write:t->write];
}

/// The disk part of a removeAll started with `_beginRemoveAllQueued:YES clearMemory:`, run as a barrier on the disk
/// queue: `change` (the wipe) under the disk write lock, then the removeAll ends.
- (void)_finishQueuedRemoveAllWithDiskChange:(void (^)(void))change {
    pthread_rwlock_wrlock(&_diskLock);
    if (change) change();
    pthread_rwlock_unlock(&_diskLock);
    [self _endRemoveAllQueued:YES];
}

- (void)_endRemoveAllQueued:(BOOL)queued {
    if (queued) {
        os_unfair_lock_lock(&_epochLock);
        _queuedClears--;
        os_unfair_lock_unlock(&_epochLock);
    }
    [self _endWriteAll];
}

#pragma mark - Access Methods

- (BOOL)containsObjectForKey:(NSString *)key {
    return [_memoryCache containsObjectForKey:key] || [_diskCache containsObjectForKey:key];
}

- (void)containsObjectForKey:(NSString *)key withBlock:(nullable void(^)(NSString *key, BOOL contains))block {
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
    uint64_t generation = 0;
    BOOL valid = [self _readSnapshotForKey:key generation:&generation];
    NSUInteger size = 0;
    object = [_diskCache _objectForKey:key valueSize:&size];
    if (object && valid) [self _cacheObject:object forKey:key cost:size snapshot:generation];
    return object;
}

/// Concurrent async reads of a key that misses memory share one disk read and one unarchiving: a request joins
/// the read in progress if it has the same snapshot (no write of the stripe started in between, none in progress).
/// Every block is called, with the same object; the first one on the reading thread, the others dispatched.
- (void)objectForKey:(NSString *)key withBlock:(nullable void(^)(NSString *key, id<NSCoding> _Nullable object))block {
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
        id object = [diskCache _objectForKey:key valueSize:&size];
        NSArray *blocks = nil;
        __strong typeof(_self) self = _self;
        if (self && valid) {
            os_unfair_lock_lock(&self->_readsLock);
            if (self->_pendingReads[key] == read) [self->_pendingReads removeObjectForKey:key];
            blocks = [read->blocks copy]; // no one can join any more
            os_unfair_lock_unlock(&self->_readsLock);
            if (object) [self _cacheObject:object forKey:key cost:size snapshot:generation];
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

/// The memory cost of an entry is the size of its stored (archived) value, so memoryCache.costLimit applies.
/// A sync set archives first (the disk needs it anyway) and sets memory with that cost.
- (void)setObject:(nullable id<NSCoding>)object forKey:(NSString *)key {
    if (!key) return;
    if (!object) {
        [self removeObjectForKey:key];
        return;
    }
    NSData *extendedData = nil;
    NSData *value = [_diskCache _archivedValueForObject:object extendedData:&extendedData];
    HJMemoryCache *memoryCache = _memoryCache;
    HJDiskCache *diskCache = _diskCache;
    [self _syncWriteForKey:key memoryChange:^{
        [memoryCache setObject:object forKey:key withCost:value.length];
    } diskChange:^{
        // not archivable: memory has it, the disk is left as it is (as before)
        if (value) [diskCache _storeArchivedValue:value extendedData:extendedData forKey:key];
    }];
}

/// An async set archives in the background: memory gets the object right away with cost 0, and its cost
/// (the archived size) once the value is stored, if no other write of the key came in between.
- (BOOL)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key {
    if (!key) return NO;
    NSData *extendedData = nil;
    NSData *value = object ? [_diskCache _archivedValueForObject:object extendedData:&extendedData] : nil;
    HJMemoryCache *memoryCache = _memoryCache;
    HJDiskCache *diskCache = _diskCache;
    // YES unless the change ran and failed: a change skipped because a later write replaced it is not a failure
    __block BOOL ok = YES;
    BOOL done = [self _syncWriteForKey:key memoryChange:^{
        if (object) [memoryCache setObject:object forKey:key withCost:value.length];
        else [memoryCache removeObjectForKey:key];
    } diskChange:^{
        if (!object) ok = [diskCache storeObject:nil forKey:key];
        else ok = value && [diskCache _storeArchivedValue:value extendedData:extendedData forKey:key];
    } waitBehindClear:YES];
    // not archivable: memory has it, the disk cannot (as setObject:forKey:)
    if (object && !value) return NO;
    return done && ok;
}

- (void)setObject:(nullable id<NSCoding>)object forKey:(NSString *)key withBlock:(nullable void(^)(void))block {
    [self storeObject:object forKey:key completion:block ? ^(BOOL stored) { block(); } : nil];
}

- (void)storeObject:(nullable id<NSCoding>)object forKey:(NSString *)key completion:(nullable void(^)(BOOL stored))completion {
    if (!key) {
        if (completion) [_diskCache storeObject:object forKey:key completion:completion]; // calls back, stores nothing
        return;
    }
    HJMemoryCache *memoryCache = _memoryCache;
    HJDiskCache *diskCache = _diskCache;
    HJCommonCacheWriteTicket ticket = {0};
    NSObject *costToken = object ? [NSObject new] : nil;
    _HJCommonCacheKeyWrite *write = [self _beginOrderedWriteForKey:key ticket:&ticket memoryChange:^{
        [memoryCache _setObject:object forKey:key cost:0 writeToken:costToken];
    }];
    // the cache stays alive until its queued writes are done
    [diskCache _writeAsync:^{
        // archived outside of the locks: customArchiveBlock is user code
        NSData *extendedData = nil;
        NSData *value = object ? [diskCache _archivedValueForObject:object extendedData:&extendedData] : nil;
        __block BOOL stored = NO;
        // YES unless the change ran and failed (as storeObject:forKey:)
        __block BOOL ok = object == nil || value != nil;
        [self _diskChangeForKey:key write:write ticket:ticket change:^{
            if (!object) ok = [diskCache storeObject:nil forKey:key];
            else if (value) ok = stored = [diskCache _storeArchivedValue:value extendedData:extendedData forKey:key];
        }];
        if (stored) [memoryCache _finalizeCost:value.length forKey:key writeToken:costToken];
        [self _endOrderedWriteForKey:key write:write];
        if (completion) completion(ok);
    }];
}

- (void)removeObjectForKey:(NSString *)key {
    if (!key) return;
    HJMemoryCache *memoryCache = _memoryCache;
    HJDiskCache *diskCache = _diskCache;
    [self _syncWriteForKey:key memoryChange:^{
        [memoryCache removeObjectForKey:key];
    } diskChange:^{
        [diskCache removeObjectForKey:key];
    }];
}

- (void)removeObjectForKey:(NSString *)key withBlock:(nullable void(^)(NSString *key))block {
    if (!key) {
        [_diskCache removeObjectForKey:key withBlock:block];
        return;
    }
    HJMemoryCache *memoryCache = _memoryCache;
    HJDiskCache *diskCache = _diskCache;
    HJCommonCacheWriteTicket ticket = {0};
    _HJCommonCacheKeyWrite *write = [self _beginOrderedWriteForKey:key ticket:&ticket memoryChange:^{
        [memoryCache removeObjectForKey:key];
    }];
    [diskCache _writeAsync:^{
        [self _diskChangeForKey:key write:write ticket:ticket change:^{
            [diskCache removeObjectForKey:key];
        }];
        [self _endOrderedWriteForKey:key write:write];
        if (block) block(key);
    }];
}

- (void)removeAllObjects {
    [self _beginRemoveAllQueued:NO];
    pthread_rwlock_wrlock(&_diskLock);
    [_diskCache removeAllObjects];
    pthread_rwlock_unlock(&_diskLock);
    [self _endRemoveAllQueued:NO];
}

- (void)removeAllObjectsWithBlock:(void(^)(void))block {
    [self _beginRemoveAllQueued:YES];
    HJDiskCache *diskCache = _diskCache;
    [diskCache _writeAsync:^{
        pthread_rwlock_wrlock(&self->_diskLock);
        [diskCache removeAllObjects];
        pthread_rwlock_unlock(&self->_diskLock);
        [self _endRemoveAllQueued:YES];
        if (block) block();
    }];
}

/// `progress` and `end` are called in order on a private serial queue (not while the disk is locked for the wipe).
- (void)removeAllObjectsWithProgressBlock:(nullable void(^)(int removedCount, int totalCount))progress
                                 endBlock:(nullable void(^)(BOOL error))end {
    [self _beginRemoveAllQueued:YES];
    HJDiskCache *diskCache = _diskCache;
    dispatch_queue_t callbacks = dispatch_queue_create("com.hj.cache.common.removeall", DISPATCH_QUEUE_SERIAL);
    [diskCache _writeAsync:^{
        __block BOOL failed = YES;
        pthread_rwlock_wrlock(&self->_diskLock);
        [diskCache _removeAllObjectsNowWithProgressBlock:progress ? ^(int removedCount, int totalCount) {
            dispatch_async(callbacks, ^{ progress(removedCount, totalCount); });
        } : nil endBlock:^(BOOL error) {
            failed = error;
        }];
        pthread_rwlock_unlock(&self->_diskLock);
        [self _endRemoveAllQueued:YES];
        if (end) dispatch_async(callbacks, ^{ end(failed); });
    }];
}

- (NSString *)description {
    if (_name) return [NSString stringWithFormat:@"<%@: %p> (%@)", self.class, self, _name];
    else return [NSString stringWithFormat:@"<%@: %p>", self.class, self];
}

@end
