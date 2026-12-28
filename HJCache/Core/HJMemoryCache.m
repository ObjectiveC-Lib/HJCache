//
//  HJMemoryCache.m
//  HJCache
//
//  Created by navy on 2019/3/3.
//

#import "HJMemoryCache.h"
#import "HJMemoryCache+Private.h"
#import <UIKit/UIKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <pthread.h>
#import <os/lock.h>
#import <stdatomic.h>

/// Number of tail nodes a trim evicts per lock acquisition. Trims take the lock once per batch and release it
/// in between, so a batch bounds how long they keep readers and writers waiting.
static const NSUInteger kHJMemoryCacheTrimBatch = 32;

static inline dispatch_queue_t HJMemoryCacheGetReleaseQueue(void) {
    // Not a lower priority: that may not run for seconds while the cores are busy, and the memory stays in use until then.
    return dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
}

_Atomic(void (*)(void)) _HJMemoryCacheDidDispatchRelease = NULL;

/// Releases what the cache has taken out: a value, a node, or a collection of nodes. It takes over the one reference the
/// cache had (nothing for NULL), following releaseAsynchronously / releaseOnMainThread. Call it after the lock is
/// released, and keep no reference of your own, neither in a variable of ARC nor in a block: the queue may be done with
/// its reference first, and the object would then be deallocated here, on the wrong thread.
static void HJMemoryCacheRelease(CFTypeRef CF_RELEASES_ARGUMENT reference, BOOL asynchronously, BOOL onMainThread) {
    if (!reference) return;
    if (asynchronously || (onMainThread && !pthread_main_np())) {
        dispatch_queue_t queue = onMainThread ? dispatch_get_main_queue() : HJMemoryCacheGetReleaseQueue();
        dispatch_async(queue, ^{ CFRelease(reference); });
        void (*hook)(void) = atomic_load_explicit(&_HJMemoryCacheDidDispatchRelease, memory_order_relaxed);
        if (hook) hook();
    } else {
        CFRelease(reference);
    }
}

/*
 Several processes
 -----------------
 When other processes change the directory of the disk cache (`multiProcess`), an entry here may be outdated. The storage
 counts the changes of other processes by key, in shared memory (_HJKVKeyChanges in HJKVStorage.m). Every entry has the
 count, its version, from when it was put here; for a value read from the disk, from before the read. An entry with
 another version than the key has now is not found, so the caller reads the disk. Keys share counters: a change of
 another key can cost a disk read, never an old value.

 While a write of this process is on its way to the disk, its value is the one to find whatever others write: it will
 replace that. So the entries put here during a write of their key (_beginWriteOfKey:) are valid until it ends.
 */
@interface _HJMemoryKeyWrite : NSObject {
@public
    NSUInteger count;
    uint64_t serial;
}
@end
@implementation _HJMemoryKeyWrite
@end

@interface _HJKeyChanges : NSObject // _HJKVKeyChanges
- (uint32_t)versionOfKey:(NSString *)key;
@end

@interface _HJLinkedMapNode : NSObject {
    @package
    __unsafe_unretained _HJLinkedMapNode *_prev;
    __unsafe_unretained _HJLinkedMapNode *_next;
    id _key;
    id _value;
    NSData *_extendedData;
    NSObject *_writeToken;
    NSUInteger _cost;
    NSTimeInterval _time;
    uint64_t _serial; // of the set that put the value here
}
@end

@implementation _HJLinkedMapNode
@end

/// An entry of a cache that follows the changes of other processes. A class of its own, so the others stay as small.
@interface _HJVersionedMapNode : _HJLinkedMapNode {
    @package
    uint32_t _version;     // see "Several processes"
    uint64_t _writeSerial; // of the _HJMemoryKeyWrite during which it was put here, or 0
}
@end

@implementation _HJVersionedMapNode
@end

/// Whether the entry can be found (see "Several processes"). `writes`: `_writes`, nil when the cache follows no changes:
/// then every entry can, and it is of the plain class. `version`: that of the key, taken before the lock.
/// Takes the node instead of looking it up and returning it: a returned one can end up in the caller's autorelease pool,
/// and what it holds would then outlive its removal.
static inline BOOL HJNodeIsCurrent(__unsafe_unretained _HJLinkedMapNode *found, uint32_t version,
                                   __unsafe_unretained NSDictionary<NSString *, _HJMemoryKeyWrite *> *writes) {
    if (!found || !writes) return found != nil;
    __unsafe_unretained _HJVersionedMapNode *node = (_HJVersionedMapNode *)found;
    if (node->_version == version) return YES;
    if (node->_writeSerial == 0) return NO;
    _HJMemoryKeyWrite *write = writes[node->_key];
    return write && write->serial == node->_writeSerial;
}

@interface _HJLinkedMap : NSObject {
    @package
    CFMutableDictionaryRef _dic;
    // At most NSUIntegerMax entries of cost NSUIntegerMax. Keep the excess for later subtractions.
#if __LP64__
    unsigned __int128 _totalCost;
#else
    uint64_t _totalCost;
#endif
    NSUInteger _totalCount;
    _HJLinkedMapNode *_head;
    _HJLinkedMapNode *_tail;
    BOOL _releaseOnMainThread;
    BOOL _releaseAsynchronously;
}
- (void)insertNodeAtHead:(_HJLinkedMapNode *)node;
- (void)bringNodeToHead:(_HJLinkedMapNode *)node;
- (void)removeNode:(_HJLinkedMapNode *)node;
/// What still needs the node, holds it before (see HJMemoryCacheRelease).
- (void)removeTailNode;
- (CFMutableDictionaryRef)detachAll CF_RETURNS_RETAINED;
@end

@implementation _HJLinkedMap

- (void)dealloc {
    if (_dic) CFRelease(_dic);
}

- (instancetype)init {
    self = [super init];
    _dic = CFDictionaryCreateMutable(CFAllocatorGetDefault(), 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    _releaseOnMainThread = NO;
    _releaseAsynchronously = YES;
    return self;
}

- (void)insertNodeAtHead:(_HJLinkedMapNode *)node {
    CFDictionarySetValue(_dic, (__bridge const void *)(node->_key), (__bridge const void *)(node));
    _totalCost += node->_cost;
    _totalCount++;
    if (_head) {
        node->_next = _head;
        _head->_prev = node;
        _head = node;
    } else {
        _head = _tail = node;
    }
}

- (void)bringNodeToHead:(_HJLinkedMapNode *)node {
    if (_head == node) return;
    
    if (_tail == node) {
        _tail = node->_prev;
        _tail->_next = nil;
    } else {
        node->_next->_prev = node->_prev;
        node->_prev->_next = node->_next;
    }
    
    node->_next = _head;
    node->_prev = nil;
    _head->_prev = node;
    _head = node;
}

- (void)removeNode:(_HJLinkedMapNode *)node {
    CFDictionaryRemoveValue(_dic, (__bridge const void*)(node->_key));
    _totalCost -= node->_cost;
    _totalCount--;
    if (node->_next) node->_next->_prev = node->_prev;
    if (node->_prev) node->_prev->_next = node->_next;
    if (_head == node) _head = node->_next;
    if (_tail == node) _tail = node->_prev;
}

- (void)removeTailNode {
    if (!_tail) return;
    
    CFDictionaryRemoveValue(_dic, (__bridge const void *)(_tail->_key));
    _totalCost -= _tail->_cost;
    _totalCount--;
    if (_head == _tail) {
        _head = _tail = nil;
    } else {
        _tail = _tail->_prev;
        _tail->_next = nil;
    }
}

- (CFMutableDictionaryRef)detachAll {
    _totalCost = 0;
    _totalCount = 0;
    _head = nil;
    _tail = nil;
    if (!_dic || CFDictionaryGetCount(_dic) == 0) return NULL;
    CFMutableDictionaryRef old = _dic;
    _dic = CFDictionaryCreateMutable(CFAllocatorGetDefault(), 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    return old;
}

@end


@implementation HJMemoryCache {
    os_unfair_lock _lock;
    _HJLinkedMap *_lru;
    uint64_t _lastSerial; // see _serialForKey:
    dispatch_queue_t _queue;
    NSTimeInterval _autoTrimInterval; // _lock
    uint64_t _autoTrimGeneration; // counts the changes of the interval (_lock)
    // See "Several processes".
    atomic_bool _followsChanges;
    _Atomic(CFTypeRef) _changes;  // retained; set once
    NSMutableDictionary<NSString *, _HJMemoryKeyWrite *> *_writes; // _lock; nil: entries have no version
    uint64_t _lastWriteSerial; // _lock
    BOOL _costTrimPending; // a cost trim from setObject is enqueued on _queue and has not started yet (guarded by _lock)
}

#pragma mark - Private

/// The auto trim: a round every `autoTrimInterval`. A new interval starts a new chain of rounds; the round that waits for
/// the old one finds another generation and ends its chain.
- (void)_scheduleAutoTrimForGeneration:(uint64_t)generation {
    os_unfair_lock_lock(&_lock);
    NSTimeInterval interval = _autoTrimInterval;
    BOOL current = generation == _autoTrimGeneration;
    os_unfair_lock_unlock(&_lock);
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
    os_unfair_lock_lock(&_lock);
    BOOL current = generation == _autoTrimGeneration;
    os_unfair_lock_unlock(&_lock);
    return current;
}

- (NSTimeInterval)autoTrimInterval {
    os_unfair_lock_lock(&_lock);
    NSTimeInterval interval = _autoTrimInterval;
    os_unfair_lock_unlock(&_lock);
    return interval;
}

- (void)setAutoTrimInterval:(NSTimeInterval)autoTrimInterval {
    os_unfair_lock_lock(&_lock);
    BOOL changed = autoTrimInterval != _autoTrimInterval;
    _autoTrimInterval = autoTrimInterval;
    if (changed) _autoTrimGeneration++;
    uint64_t generation = _autoTrimGeneration;
    os_unfair_lock_unlock(&_lock);
    if (changed) [self _scheduleAutoTrimForGeneration:generation];
}

- (void)_trimInBackground {
    // Nothing can be over a limit that is not set: skip the dispatch and the lock acquisitions.
    // The recursive timer keeps running, so limits set later still apply.
    if (self.costLimit == NSUIntegerMax && self.countLimit == NSUIntegerMax && !(self.ageLimit < DBL_MAX)) return;
    dispatch_async(_queue, ^{
        // through the (atomic) getters: the limits are set from other threads without the lock
        NSUInteger limit = self.costLimit;
        if (limit != NSUIntegerMax) [self _trimToCost:limit];
        [self _trimToCount:self.countLimit];
        [self _trimToAge:self.ageLimit];
    });
}

- (void)_trimToCost:(NSUInteger)costLimit {
    if (costLimit == 0) {
        [self removeAllObjects];
        return;
    }
    BOOL finish = NO;
    BOOL releaseOnMainThread = NO;
    BOOL releaseAsynchronously = NO;
    os_unfair_lock_lock(&_lock);
    finish = _lru->_totalCost <= costLimit;
    os_unfair_lock_unlock(&_lock);
    if (finish) return;
    
    CFMutableArrayRef holder = CFArrayCreateMutable(CFAllocatorGetDefault(), 0, &kCFTypeArrayCallBacks);
    while (!finish) {
        os_unfair_lock_lock(&_lock);
        for (NSUInteger i = 0; i < kHJMemoryCacheTrimBatch; i++) {
            if (!(_lru->_totalCost > costLimit)) {
                finish = YES;
                break;
            }
            CFArrayAppendValue(holder, (__bridge CFTypeRef)_lru->_tail);
            [_lru removeTailNode];
        }
        releaseAsynchronously = _lru->_releaseAsynchronously;
        releaseOnMainThread = _lru->_releaseOnMainThread;
        os_unfair_lock_unlock(&_lock);
    }
    if (CFArrayGetCount(holder) > 0) HJMemoryCacheRelease(holder, releaseAsynchronously, releaseOnMainThread);
    else CFRelease(holder);
}

- (void)_trimToCount:(NSUInteger)countLimit {
    if (countLimit == 0) {
        [self removeAllObjects];
        return;
    }
    BOOL finish = NO;
    BOOL releaseOnMainThread = NO;
    BOOL releaseAsynchronously = NO;
    os_unfair_lock_lock(&_lock);
    finish = _lru->_totalCount <= countLimit;
    os_unfair_lock_unlock(&_lock);
    if (finish) return;
    
    CFMutableArrayRef holder = CFArrayCreateMutable(CFAllocatorGetDefault(), 0, &kCFTypeArrayCallBacks);
    while (!finish) {
        os_unfair_lock_lock(&_lock);
        for (NSUInteger i = 0; i < kHJMemoryCacheTrimBatch; i++) {
            if (!(_lru->_totalCount > countLimit)) {
                finish = YES;
                break;
            }
            CFArrayAppendValue(holder, (__bridge CFTypeRef)_lru->_tail);
            [_lru removeTailNode];
        }
        releaseAsynchronously = _lru->_releaseAsynchronously;
        releaseOnMainThread = _lru->_releaseOnMainThread;
        os_unfair_lock_unlock(&_lock);
    }
    if (CFArrayGetCount(holder) > 0) HJMemoryCacheRelease(holder, releaseAsynchronously, releaseOnMainThread);
    else CFRelease(holder);
}

- (void)_trimToAge:(NSTimeInterval)ageLimit {
    if (ageLimit <= 0) {
        [self removeAllObjects];
        return;
    }
    BOOL finish = NO;
    NSTimeInterval now = CACurrentMediaTime();
    BOOL releaseOnMainThread = NO;
    BOOL releaseAsynchronously = NO;
    os_unfair_lock_lock(&_lock);
    finish = !_lru->_tail || (now - _lru->_tail->_time) <= ageLimit;
    os_unfair_lock_unlock(&_lock);
    if (finish) return;
    
    CFMutableArrayRef holder = CFArrayCreateMutable(CFAllocatorGetDefault(), 0, &kCFTypeArrayCallBacks);
    while (!finish) {
        os_unfair_lock_lock(&_lock);
        for (NSUInteger i = 0; i < kHJMemoryCacheTrimBatch; i++) {
            if (!(_lru->_tail && (now - _lru->_tail->_time) > ageLimit)) {
                finish = YES;
                break;
            }
            CFArrayAppendValue(holder, (__bridge CFTypeRef)_lru->_tail);
            [_lru removeTailNode];
        }
        releaseAsynchronously = _lru->_releaseAsynchronously;
        releaseOnMainThread = _lru->_releaseOnMainThread;
        os_unfair_lock_unlock(&_lock);
    }
    if (CFArrayGetCount(holder) > 0) HJMemoryCacheRelease(holder, releaseAsynchronously, releaseOnMainThread);
    else CFRelease(holder);
}

- (void)_appDidReceiveMemoryWarningNotification {
    void (^block)(HJMemoryCache *) = self.didReceiveMemoryWarningBlock;
    if (block) {
        block(self);
    }
    if (self.shouldRemoveAllObjectsOnMemoryWarning) {
        [self removeAllObjects];
    }
}

- (void)_appDidEnterBackgroundNotification {
    void (^block)(HJMemoryCache *) = self.didEnterBackgroundBlock;
    if (block) {
        block(self);
    }
    if (self.shouldRemoveAllObjectsWhenEnteringBackground) {
        [self removeAllObjects];
    }
}

#pragma mark - Initializer

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:UIApplicationDidEnterBackgroundNotification object:nil];
    if (_lru) {
        BOOL releaseAsynchronously = _lru->_releaseAsynchronously;
        BOOL releaseOnMainThread = _lru->_releaseOnMainThread;
        HJMemoryCacheRelease([_lru detachAll], releaseAsynchronously, releaseOnMainThread);
    }
    CFTypeRef changes = atomic_load(&_changes);
    if (changes) CFRelease(changes);
}

- (instancetype)init {
    self = super.init;
    _lock = OS_UNFAIR_LOCK_INIT;
    _lru = [_HJLinkedMap new];
    _queue = dispatch_queue_create("com.hj.cache.memory", DISPATCH_QUEUE_SERIAL);
    
    _countLimit = NSUIntegerMax;
    _costLimit = NSUIntegerMax;
    _ageLimit = DBL_MAX;
    _autoTrimInterval = 5.0;
    _shouldRemoveAllObjectsOnMemoryWarning = YES;
    _shouldRemoveAllObjectsWhenEnteringBackground = YES;
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_appDidReceiveMemoryWarningNotification) name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_appDidEnterBackgroundNotification) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [self _scheduleAutoTrimForGeneration:0];
    return self;
}

- (NSUInteger)totalCount {
    os_unfair_lock_lock(&_lock);
    NSUInteger count = _lru->_totalCount;
    os_unfair_lock_unlock(&_lock);
    return count;
}

- (NSUInteger)totalCost {
    os_unfair_lock_lock(&_lock);
    NSUInteger totalCost = (NSUInteger)MIN(_lru->_totalCost, NSUIntegerMax);
    os_unfair_lock_unlock(&_lock);
    return totalCost;
}

- (BOOL)releaseOnMainThread {
    os_unfair_lock_lock(&_lock);
    BOOL releaseOnMainThread = _lru->_releaseOnMainThread;
    os_unfair_lock_unlock(&_lock);
    return releaseOnMainThread;
}

- (void)setReleaseOnMainThread:(BOOL)releaseOnMainThread {
    os_unfair_lock_lock(&_lock);
    _lru->_releaseOnMainThread = releaseOnMainThread;
    os_unfair_lock_unlock(&_lock);
}

- (BOOL)releaseAsynchronously {
    os_unfair_lock_lock(&_lock);
    BOOL releaseAsynchronously = _lru->_releaseAsynchronously;
    os_unfair_lock_unlock(&_lock);
    return releaseAsynchronously;
}

- (void)setReleaseAsynchronously:(BOOL)releaseAsynchronously {
    os_unfair_lock_lock(&_lock);
    _lru->_releaseAsynchronously = releaseAsynchronously;
    os_unfair_lock_unlock(&_lock);
}

#pragma mark - Several processes (see the comment at the top)

- (void)_followChanges:(nullable id)changes {
    dispatch_block_t release = nil;
    os_unfair_lock_lock(&_lock);
    if (changes && !atomic_load(&_changes)) atomic_store(&_changes, CFBridgingRetain(changes));
    if (!_writes) {
        release = [self _detachAllLocked]; // without versions
        _writes = [NSMutableDictionary new];
        atomic_store(&_followsChanges, true);
    }
    os_unfair_lock_unlock(&_lock);
    if (release) release();
}

- (uint32_t)_versionOfKey:(id)key {
    if (!atomic_load_explicit(&_followsChanges, memory_order_acquire)) return 0;
    CFTypeRef changes = atomic_load(&_changes);
    if (!changes || ![key isKindOfClass:[NSString class]]) return 0;
    return [(__bridge _HJKeyChanges *)changes versionOfKey:key];
}

- (void)_beginWriteOfKey:(NSString *)key {
    if (!atomic_load_explicit(&_followsChanges, memory_order_acquire)) return;
    os_unfair_lock_lock(&_lock);
    _HJMemoryKeyWrite *write = _writes[key];
    if (!write) {
        write = [_HJMemoryKeyWrite new];
        write->serial = ++_lastWriteSerial;
        _writes[key] = write;
    }
    write->count++;
    os_unfair_lock_unlock(&_lock);
}

- (void)_endWriteOfKey:(NSString *)key {
    if (!atomic_load_explicit(&_followsChanges, memory_order_acquire)) return;
    os_unfair_lock_lock(&_lock);
    _HJMemoryKeyWrite *write = _writes[key];
    if (write && --write->count == 0) [_writes removeObjectForKey:key];
    os_unfair_lock_unlock(&_lock);
}

#pragma mark - Access Methods


- (BOOL)containsObjectForKey:(id)key {
    if (!key) return NO;
    uint32_t version = atomic_load_explicit(&_followsChanges, memory_order_relaxed) ? [self _versionOfKey:key] : 0;
    os_unfair_lock_lock(&_lock);
    __unsafe_unretained _HJLinkedMapNode *node = CFDictionaryGetValue(_lru->_dic, (__bridge const void *)(key));
    BOOL contains = HJNodeIsCurrent(node, version, _writes);
    os_unfair_lock_unlock(&_lock);
    return contains;
}

- (nullable id)objectForKey:(id)key {
    if (!key) return nil;
    uint32_t version = atomic_load_explicit(&_followsChanges, memory_order_relaxed) ? [self _versionOfKey:key] : 0;
    os_unfair_lock_lock(&_lock);
    __unsafe_unretained _HJLinkedMapNode *node = CFDictionaryGetValue(_lru->_dic, (__bridge const void *)(key));
    if (!HJNodeIsCurrent(node, version, _writes)) node = nil;
    if (node) {
        node->_time = CACurrentMediaTime();
        [_lru bringNodeToHead:node];
    }
    id value = node ? node->_value : nil;
    os_unfair_lock_unlock(&_lock);
    return value;
}

- (nullable id)_objectForKey:(id)key extendedData:(NSData **)extendedData {
    *extendedData = nil;
    if (!key) return nil;
    NSData *data = nil;
    uint32_t version = atomic_load_explicit(&_followsChanges, memory_order_relaxed) ? [self _versionOfKey:key] : 0;
    os_unfair_lock_lock(&_lock);
    __unsafe_unretained _HJLinkedMapNode *node = CFDictionaryGetValue(_lru->_dic, (__bridge const void *)(key));
    if (!HJNodeIsCurrent(node, version, _writes)) node = nil;
    if (node) {
        node->_time = CACurrentMediaTime();
        [_lru bringNodeToHead:node];
        data = node->_extendedData;
    }
    id value = node ? node->_value : nil;
    os_unfair_lock_unlock(&_lock);
    *extendedData = data;
    return value;
}

- (void)setObject:(nullable id)object forKey:(id)key {
    [self setObject:object forKey:key withCost:0];
}

- (void)setObject:(nullable id)object forKey:(id)key withCost:(NSUInteger)cost {
    // straight to the full version: another call in between costs about a tenth of a set
    [self _setObject:object forKey:key extendedData:nil cost:cost version:NULL writeToken:nil releaseAfter:NULL];
}

- (void)_setObject:(nullable id)object
             forKey:(id)key
               cost:(NSUInteger)cost
         writeToken:(nullable NSObject *)token
      releaseAfter:(dispatch_block_t __strong *)release {
    [self _setObject:object forKey:key extendedData:nil cost:cost version:NULL writeToken:token releaseAfter:release];
}

- (void)_setObject:(nullable id)object
             forKey:(id)key
       extendedData:(nullable NSData *)extendedData
               cost:(NSUInteger)cost
            version:(nullable const uint32_t *)version
         writeToken:(nullable NSObject *)token
      releaseAfter:(dispatch_block_t __strong *)release {
    if (!key) return;
    if (!object) {
        [self _removeObjectForKey:key releaseAfter:release];
        return;
    }
    // Store an immutable copy of the key (like NSDictionary), so mutating the caller's key cannot corrupt
    // the map. For immutable keys (NSString, NSNumber...) copy is just a retain. Done outside the lock.
    // respondsToSelector: is answered from the method cache; conformsToProtocol: walks the protocol lists
    // and doubled the cost of a set.
    id storedKey = [key respondsToSelector:@selector(copyWithZone:)] ? [key copy] : key;
    // the limits are atomic properties set without the lock: read them through the getters, before the lock
    NSUInteger costLimit = self.costLimit, countLimit = self.countLimit;
    // owned, released outside the lock (see HJMemoryCacheRelease)
    CFTypeRef oldValue = NULL, evicted = NULL;
    CFTypeRef oldExtendedData = NULL; // may have a deallocator block
    BOOL enqueueCostTrim = NO;
    uint32_t current = version ? *version : atomic_load_explicit(&_followsChanges, memory_order_relaxed) ? [self _versionOfKey:key] : 0;
    os_unfair_lock_lock(&_lock);
    __unsafe_unretained _HJLinkedMapNode *node = CFDictionaryGetValue(_lru->_dic, (__bridge const void *)(key));
    NSTimeInterval now = CACurrentMediaTime();
    if (node) {
        _lru->_totalCost -= node->_cost;
        _lru->_totalCost += cost;
        node->_cost = cost;
        node->_time = now;
        oldValue = CFBridgingRetain(node->_value);
        node->_value = object;
        if (extendedData || node->_extendedData) { // rare: spares every other set the reference counting
            oldExtendedData = CFBridgingRetain(node->_extendedData);
            node->_extendedData = extendedData;
        }
        [_lru bringNodeToHead:node];
    } else {
        _HJLinkedMapNode *added = _writes ? [_HJVersionedMapNode new] : [_HJLinkedMapNode new];
        added->_cost = cost;
        added->_time = now;
        added->_key = storedKey;
        added->_value = object;
        if (extendedData) added->_extendedData = extendedData;
        [_lru insertNodeAtHead:added]; // which keeps it
        node = added;
    }
    node->_writeToken = token;
    node->_serial = ++_lastSerial;
    if (_writes) {
        _HJVersionedMapNode *versioned = (_HJVersionedMapNode *)node;
        _HJMemoryKeyWrite *write = version ? nil : _writes[key];
        versioned->_version = current;
        versioned->_writeSerial = write ? write->serial : 0;
    }
    enqueueCostTrim = [self _markCostTrimIfNeededLocked:costLimit];
    if (_lru->_totalCount > countLimit) {
        evicted = CFBridgingRetain(_lru->_tail);
        [_lru removeTailNode];
    }
    BOOL releaseAsynchronously = _lru->_releaseAsynchronously;
    BOOL releaseOnMainThread = _lru->_releaseOnMainThread;
    os_unfair_lock_unlock(&_lock);
    
    if (enqueueCostTrim) [self _enqueueCostTrim];
    if (release && (oldValue || evicted)) {
        *release = ^{
            HJMemoryCacheRelease(oldValue, releaseAsynchronously, releaseOnMainThread);
            HJMemoryCacheRelease(oldExtendedData, releaseAsynchronously, releaseOnMainThread);
            HJMemoryCacheRelease(evicted, releaseAsynchronously, releaseOnMainThread);
        };
    } else {
        HJMemoryCacheRelease(oldValue, releaseAsynchronously, releaseOnMainThread);
        HJMemoryCacheRelease(oldExtendedData, releaseAsynchronously, releaseOnMainThread);
        HJMemoryCacheRelease(evicted, releaseAsynchronously, releaseOnMainThread);
    }
}

// Call with _lock held. A queued trim uses the current limit when it runs.
- (BOOL)_markCostTrimIfNeededLocked:(NSUInteger)costLimit {
    if (costLimit == NSUIntegerMax || _lru->_totalCost <= costLimit || _costTrimPending) return NO;
    _costTrimPending = YES;
    return YES;
}

- (void)_enqueueCostTrim {
    dispatch_async(_queue, ^{
        os_unfair_lock_lock(&self->_lock);
        self->_costTrimPending = NO; // a set that exceeds the limit during trimming can enqueue again
        os_unfair_lock_unlock(&self->_lock);
        NSUInteger limit = self.costLimit;
        if (limit != NSUIntegerMax) [self trimToCost:limit];
    });
}

// Only the original, still-resident entry gets charged. No reinsertion, value replacement, or LRU touch.
- (void)_finalizeCost:(NSUInteger)cost forKey:(id)key writeToken:(NSObject *)token {
    if (!key || !token) return;
    NSUInteger costLimit = self.costLimit;
    BOOL enqueueCostTrim = NO;
    os_unfair_lock_lock(&_lock);
    __unsafe_unretained _HJLinkedMapNode *node = CFDictionaryGetValue(_lru->_dic, (__bridge const void *)(key));
    if (node && node->_writeToken == token) {
        _lru->_totalCost -= node->_cost;
        _lru->_totalCost += cost;
        node->_cost = cost;
        node->_writeToken = nil;
        enqueueCostTrim = [self _markCostTrimIfNeededLocked:costLimit];
    }
    os_unfair_lock_unlock(&_lock);
    if (enqueueCostTrim) [self _enqueueCostTrim];
}

- (void)removeObjectForKey:(id)key {
    [self _removeObjectForKey:key releaseAfter:NULL];
}

- (void)_removeObjectForKey:(id)key releaseAfter:(dispatch_block_t __strong *)release {
    if (!key) return;
    os_unfair_lock_lock(&_lock);
    __unsafe_unretained _HJLinkedMapNode *node = CFDictionaryGetValue(_lru->_dic, (__bridge const void *)(key));
    CFTypeRef removed = node ? CFBridgingRetain(node) : NULL;
    if (node) [_lru removeNode:node];
    BOOL releaseAsynchronously = _lru->_releaseAsynchronously;
    BOOL releaseOnMainThread = _lru->_releaseOnMainThread;
    os_unfair_lock_unlock(&_lock);
    if (release && removed) {
        *release = ^{ HJMemoryCacheRelease(removed, releaseAsynchronously, releaseOnMainThread); };
    } else {
        HJMemoryCacheRelease(removed, releaseAsynchronously, releaseOnMainThread);
    }
}

- (uint64_t)_serialForKey:(id)key {
    if (!key) return 0;
    os_unfair_lock_lock(&_lock);
    __unsafe_unretained _HJLinkedMapNode *node = CFDictionaryGetValue(_lru->_dic, (__bridge const void *)(key));
    uint64_t serial = node ? node->_serial : 0;
    os_unfair_lock_unlock(&_lock);
    return serial;
}

- (void)_removeObjectForKey:(id)key serial:(uint64_t)serial {
    if (!key || serial == 0) return;
    os_unfair_lock_lock(&_lock);
    __unsafe_unretained _HJLinkedMapNode *node = CFDictionaryGetValue(_lru->_dic, (__bridge const void *)(key));
    if (node && node->_serial != serial) node = nil;
    CFTypeRef removed = node ? CFBridgingRetain(node) : NULL;
    if (node) [_lru removeNode:node];
    BOOL releaseAsynchronously = _lru->_releaseAsynchronously;
    BOOL releaseOnMainThread = _lru->_releaseOnMainThread;
    os_unfair_lock_unlock(&_lock);
    HJMemoryCacheRelease(removed, releaseAsynchronously, releaseOnMainThread);
}

- (void)removeAllObjects {
    dispatch_block_t release = [self _detachAllForRelease];
    if (release) release();
}

- (dispatch_block_t)_detachAllForRelease {
    os_unfair_lock_lock(&_lock);
    dispatch_block_t release = [self _detachAllLocked];
    os_unfair_lock_unlock(&_lock);
    return release;
}

- (dispatch_block_t)_detachAllLocked {
    CFMutableDictionaryRef oldDictionary = [_lru detachAll];
    BOOL releaseAsynchronously = _lru->_releaseAsynchronously;
    BOOL releaseOnMainThread = _lru->_releaseOnMainThread;
    if (!oldDictionary) return nil;
    return ^{ HJMemoryCacheRelease(oldDictionary, releaseAsynchronously, releaseOnMainThread); };
}

- (void)_removeAllObjectsExceptForKeys:(NSArray *)keys {
    [self _removeAllObjectsExceptForKeys:keys releaseAfter:NULL];
}

- (void)_removeAllObjectsExceptForKeys:(NSArray *)keys releaseAfter:(dispatch_block_t __strong *)release {
    os_unfair_lock_lock(&_lock);
    NSMutableArray<_HJLinkedMapNode *> *kept = [NSMutableArray new];
    NSHashTable<_HJLinkedMapNode *> *seen = keys.count > 1
        ? [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality | NSPointerFunctionsStrongMemory]
        : nil;
    for (id key in keys) {
        __unsafe_unretained _HJLinkedMapNode *node = CFDictionaryGetValue(_lru->_dic, (__bridge const void *)(key));
        if (node && (!seen || ![seen containsObject:node])) {
            [seen addObject:node];
            [kept addObject:node];
        }
    }
    CFMutableDictionaryRef oldDictionary = [_lru detachAll];
    BOOL releaseAsynchronously = _lru->_releaseAsynchronously;
    BOOL releaseOnMainThread = _lru->_releaseOnMainThread;
    // the least recently used first, so the order stays the same
    [kept sortUsingComparator:^NSComparisonResult(_HJLinkedMapNode *a, _HJLinkedMapNode *b) {
        return a->_time < b->_time ? NSOrderedAscending : (a->_time > b->_time ? NSOrderedDescending : NSOrderedSame);
    }];
    for (_HJLinkedMapNode *node in kept) {
        node->_prev = node->_next = nil;
        [_lru insertNodeAtHead:node];
    }
    // not after the lock is released: another thread may remove one of them, and this would be the last reference
    kept = nil;
    seen = nil;
    os_unfair_lock_unlock(&_lock);
    if (release && oldDictionary) {
        *release = ^{ HJMemoryCacheRelease(oldDictionary, releaseAsynchronously, releaseOnMainThread); };
    } else {
        HJMemoryCacheRelease(oldDictionary, releaseAsynchronously, releaseOnMainThread);
    }
}

#pragma mark - Trim

- (void)trimToCount:(NSUInteger)count {
    if (count == 0) {
        [self removeAllObjects];
        return;
    }
    [self _trimToCount:count];
}

- (void)trimToCost:(NSUInteger)cost {
    [self _trimToCost:cost];
}

- (void)trimToAge:(NSTimeInterval)age {
    [self _trimToAge:age];
}

- (NSString *)description {
    if (_name) return [NSString stringWithFormat:@"<%@: %p> (%@)", self.class, self, _name];
    else return [NSString stringWithFormat:@"<%@: %p>", self.class, self];
}

@end
