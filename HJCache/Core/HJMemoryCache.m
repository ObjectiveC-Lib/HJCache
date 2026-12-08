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

/// Number of tail nodes a trim evicts per lock acquisition. Trims take the lock once per batch and release it
/// in between, so a batch bounds how long they keep readers and writers waiting.
static const NSUInteger kHJMemoryCacheTrimBatch = 32;

static inline dispatch_queue_t HJMemoryCacheGetReleaseQueue(void) {
    return dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0);
}

/// Hands `object` (a node or a value the cache no longer references) to the queue it must be released on,
/// following releaseAsynchronously / releaseOnMainThread. Call it after the lock is released: when neither
/// applies, the caller's own reference releases the object synchronously, outside the lock.
static inline void HJMemoryCacheReleaseObject(id object, BOOL releaseAsynchronously, BOOL releaseOnMainThread) {
    if (!object) return;
    if (releaseAsynchronously) {
        dispatch_queue_t queue = releaseOnMainThread ? dispatch_get_main_queue() : HJMemoryCacheGetReleaseQueue();
        dispatch_async(queue, ^{
            [object class]; // hold and release in queue
        });
    } else if (releaseOnMainThread && !pthread_main_np()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [object class]; // hold and release in queue
        });
    }
}

@interface _HJLinkedMapNode : NSObject {
    @package
    __unsafe_unretained _HJLinkedMapNode *_prev;
    __unsafe_unretained _HJLinkedMapNode *_next;
    id _key;
    id _value;
    NSObject *_writeToken;
    NSUInteger _cost;
    NSTimeInterval _time;
}
@end

@implementation _HJLinkedMapNode
@end

@interface _HJLinkedMap : NSObject {
    @package
    CFMutableDictionaryRef _dic;
    NSUInteger _totalCost;
    NSUInteger _totalCount;
    _HJLinkedMapNode *_head;
    _HJLinkedMapNode *_tail;
    BOOL _releaseOnMainThread;
    BOOL _releaseAsynchronously;
}
- (void)insertNodeAtHead:(_HJLinkedMapNode *)node;
- (void)bringNodeToHead:(_HJLinkedMapNode *)node;
- (void)removeNode:(_HJLinkedMapNode *)node;
- (_HJLinkedMapNode *)removeTailNode;
- (void)removeAll;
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

- (_HJLinkedMapNode *)removeTailNode {
    if (!_tail) return nil;
    
    _HJLinkedMapNode *tail = _tail;
    CFDictionaryRemoveValue(_dic, (__bridge const void *)(_tail->_key));
    _totalCost -= _tail->_cost;
    _totalCount--;
    if (_head == _tail) {
        _head = _tail = nil;
    } else {
        _tail = _tail->_prev;
        _tail->_next = nil;
    }
    return tail;
}

- (void)removeAll {
    _totalCost = 0;
    _totalCount = 0;
    _head = nil;
    _tail = nil;
    if (_dic && CFDictionaryGetCount(_dic) > 0) {
        CFMutableDictionaryRef holder = _dic;
        _dic = CFDictionaryCreateMutable(CFAllocatorGetDefault(), 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        
        if (_releaseAsynchronously) {
            dispatch_queue_t queue = _releaseOnMainThread ? dispatch_get_main_queue():HJMemoryCacheGetReleaseQueue();
            dispatch_async(queue, ^{
                CFRelease(holder);
            });
        } else if (_releaseOnMainThread && !pthread_main_np()) {
            dispatch_async(dispatch_get_main_queue(), ^{
                CFRelease(holder);
            });
        } else {
            CFRelease(holder);
        }
    }
}

@end


@implementation HJMemoryCache {
    os_unfair_lock _lock;
    _HJLinkedMap *_lru;
    dispatch_queue_t _queue;
    BOOL _costTrimPending; // a cost trim from setObject is enqueued on _queue and has not started yet (guarded by _lock)
}

#pragma mark - Private

- (void)_trimRecursively {
    __weak typeof(self) _self = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(_autoTrimInterval * NSEC_PER_SEC)), dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        __strong typeof(_self) self = _self;
        if (!self) return;
        [self _trimInBackground];
        [self _trimRecursively];
    });
}

- (void)_trimInBackground {
    // Nothing can be over a limit that is not set: skip the dispatch and the lock acquisitions.
    // The recursive timer keeps running, so limits set later still apply.
    if (self.costLimit == NSUIntegerMax && self.countLimit == NSUIntegerMax && !(self.ageLimit < DBL_MAX)) return;
    dispatch_async(_queue, ^{
        // through the (atomic) getters: the limits are set from other threads without the lock
        [self _trimToCost:self.costLimit];
        [self _trimToCount:self.countLimit];
        [self _trimToAge:self.ageLimit];
    });
}

- (void)_trimToCost:(NSUInteger)costLimit {
    BOOL finish = NO;
    BOOL releaseOnMainThread = NO;
    os_unfair_lock_lock(&_lock);
    if (costLimit == 0) {
        [_lru removeAll];
        finish = YES;
    } else if (_lru->_totalCost <= costLimit) {
        finish = YES;
    }
    os_unfair_lock_unlock(&_lock);
    if (finish) return;
    
    NSMutableArray *holder = [NSMutableArray new];
    while (!finish) {
        os_unfair_lock_lock(&_lock);
        for (NSUInteger i = 0; i < kHJMemoryCacheTrimBatch; i++) {
            _HJLinkedMapNode *node = (_lru->_totalCost > costLimit) ? [_lru removeTailNode] : nil;
            if (!node) {
                finish = YES;
                break;
            }
            [holder addObject:node];
        }
        releaseOnMainThread = _lru->_releaseOnMainThread;
        os_unfair_lock_unlock(&_lock);
    }
    if (holder.count) {
        dispatch_queue_t queue = releaseOnMainThread ? dispatch_get_main_queue() : HJMemoryCacheGetReleaseQueue();
        dispatch_async(queue, ^{
            [holder count]; // release in queue
        });
    }
}

- (void)_trimToCount:(NSUInteger)countLimit {
    BOOL finish = NO;
    BOOL releaseOnMainThread = NO;
    os_unfair_lock_lock(&_lock);
    if (countLimit == 0) {
        [_lru removeAll];
        finish = YES;
    } else if (_lru->_totalCount <= countLimit) {
        finish = YES;
    }
    os_unfair_lock_unlock(&_lock);
    if (finish) return;
    
    NSMutableArray *holder = [NSMutableArray new];
    while (!finish) {
        os_unfair_lock_lock(&_lock);
        for (NSUInteger i = 0; i < kHJMemoryCacheTrimBatch; i++) {
            _HJLinkedMapNode *node = (_lru->_totalCount > countLimit) ? [_lru removeTailNode] : nil;
            if (!node) {
                finish = YES;
                break;
            }
            [holder addObject:node];
        }
        releaseOnMainThread = _lru->_releaseOnMainThread;
        os_unfair_lock_unlock(&_lock);
    }
    if (holder.count) {
        dispatch_queue_t queue = releaseOnMainThread ? dispatch_get_main_queue() : HJMemoryCacheGetReleaseQueue();
        dispatch_async(queue, ^{
            [holder count]; // release in queue
        });
    }
}

- (void)_trimToAge:(NSTimeInterval)ageLimit {
    BOOL finish = NO;
    NSTimeInterval now = CACurrentMediaTime();
    BOOL releaseOnMainThread = NO;
    os_unfair_lock_lock(&_lock);
    if (ageLimit <= 0) {
        [_lru removeAll];
        finish = YES;
    } else if (!_lru->_tail || (now - _lru->_tail->_time) <= ageLimit) {
        finish = YES;
    }
    os_unfair_lock_unlock(&_lock);
    if (finish) return;
    
    NSMutableArray *holder = [NSMutableArray new];
    while (!finish) {
        os_unfair_lock_lock(&_lock);
        for (NSUInteger i = 0; i < kHJMemoryCacheTrimBatch; i++) {
            _HJLinkedMapNode *node = (_lru->_tail && (now - _lru->_tail->_time) > ageLimit) ? [_lru removeTailNode] : nil;
            if (!node) {
                finish = YES;
                break;
            }
            [holder addObject:node];
        }
        releaseOnMainThread = _lru->_releaseOnMainThread;
        os_unfair_lock_unlock(&_lock);
    }
    if (holder.count) {
        dispatch_queue_t queue = releaseOnMainThread ? dispatch_get_main_queue() : HJMemoryCacheGetReleaseQueue();
        dispatch_async(queue, ^{
            [holder count]; // release in queue
        });
    }
}

- (void)_appDidReceiveMemoryWarningNotification {
    if (self.didReceiveMemoryWarningBlock) {
        self.didReceiveMemoryWarningBlock(self);
    }
    if (self.shouldRemoveAllObjectsOnMemoryWarning) {
        [self removeAllObjects];
    }
}

- (void)_appDidEnterBackgroundNotification {
    if (self.didEnterBackgroundBlock) {
        self.didEnterBackgroundBlock(self);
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
    [_lru removeAll];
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
    [self _trimRecursively];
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
    NSUInteger totalCost = _lru->_totalCost;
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

#pragma mark - Access Methods


- (BOOL)containsObjectForKey:(id)key {
    if (!key) return NO;
    os_unfair_lock_lock(&_lock);
    BOOL contains = CFDictionaryContainsKey(_lru->_dic, (__bridge const void *)(key));
    os_unfair_lock_unlock(&_lock);
    return contains;
}

- (nullable id)objectForKey:(id)key {
    if (!key) return nil;
    os_unfair_lock_lock(&_lock);
    _HJLinkedMapNode *node = CFDictionaryGetValue(_lru->_dic, (__bridge const void *)(key));
    if (node) {
        node->_time = CACurrentMediaTime();
        [_lru bringNodeToHead:node];
    }
    id value = node ? node->_value : nil;
    os_unfair_lock_unlock(&_lock);
    return value;
}

- (void)setObject:(nullable id)object forKey:(id)key {
    [self setObject:object forKey:key withCost:0];
}

- (void)setObject:(nullable id)object forKey:(id)key withCost:(NSUInteger)cost {
    [self _setObject:object forKey:key cost:cost writeToken:nil];
}

- (void)_setObject:(nullable id)object forKey:(id)key cost:(NSUInteger)cost writeToken:(nullable NSObject *)token {
    if (!key) return;
    if (!object) {
        [self removeObjectForKey:key];
        return;
    }
    // Store an immutable copy of the key (like NSDictionary), so mutating the caller's key cannot corrupt
    // the map. For immutable keys (NSString, NSNumber...) copy is just a retain. Done outside the lock.
    // respondsToSelector: is answered from the method cache; conformsToProtocol: walks the protocol lists
    // and doubled the cost of a set.
    id storedKey = [key respondsToSelector:@selector(copyWithZone:)] ? [key copy] : key;
    // the limits are atomic properties set without the lock: read them through the getters, before the lock
    NSUInteger costLimit = self.costLimit, countLimit = self.countLimit;
    id oldValue = nil;
    _HJLinkedMapNode *evicted = nil;
    BOOL enqueueCostTrim = NO;
    os_unfair_lock_lock(&_lock);
    _HJLinkedMapNode *node = CFDictionaryGetValue(_lru->_dic, (__bridge const void *)(key));
    NSTimeInterval now = CACurrentMediaTime();
    if (node) {
        _lru->_totalCost -= node->_cost;
        _lru->_totalCost += cost;
        node->_cost = cost;
        node->_time = now;
        oldValue = node->_value; // released below, outside the lock
        node->_value = object;
        [_lru bringNodeToHead:node];
    } else {
        node = [_HJLinkedMapNode new];
        node->_cost = cost;
        node->_time = now;
        node->_key = storedKey;
        node->_value = object;
        [_lru insertNodeAtHead:node];
    }
    node->_writeToken = token;
    enqueueCostTrim = [self _markCostTrimIfNeededLocked:costLimit];
    if (_lru->_totalCount > countLimit) {
        evicted = [_lru removeTailNode];
    }
    BOOL releaseAsynchronously = _lru->_releaseAsynchronously;
    BOOL releaseOnMainThread = _lru->_releaseOnMainThread;
    os_unfair_lock_unlock(&_lock);
    
    if (enqueueCostTrim) [self _enqueueCostTrim];
    HJMemoryCacheReleaseObject(oldValue, releaseAsynchronously, releaseOnMainThread);
    HJMemoryCacheReleaseObject(evicted, releaseAsynchronously, releaseOnMainThread);
}

// Call with _lock held. A queued trim uses the current limit when it runs.
- (BOOL)_markCostTrimIfNeededLocked:(NSUInteger)costLimit {
    if (_lru->_totalCost <= costLimit || _costTrimPending) return NO;
    _costTrimPending = YES;
    return YES;
}

- (void)_enqueueCostTrim {
    dispatch_async(_queue, ^{
        os_unfair_lock_lock(&self->_lock);
        self->_costTrimPending = NO; // a set that exceeds the limit during trimming can enqueue again
        os_unfair_lock_unlock(&self->_lock);
        [self trimToCost:self.costLimit];
    });
}

// Only the original, still-resident entry gets charged. No reinsertion, value replacement, or LRU touch.
- (void)_finalizeCost:(NSUInteger)cost forKey:(id)key writeToken:(NSObject *)token {
    if (!key || !token) return;
    NSUInteger costLimit = self.costLimit;
    BOOL enqueueCostTrim = NO;
    os_unfair_lock_lock(&_lock);
    _HJLinkedMapNode *node = CFDictionaryGetValue(_lru->_dic, (__bridge const void *)(key));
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
    if (!key) return;
    os_unfair_lock_lock(&_lock);
    _HJLinkedMapNode *node = CFDictionaryGetValue(_lru->_dic, (__bridge const void *)(key));
    if (node) [_lru removeNode:node];
    BOOL releaseAsynchronously = _lru->_releaseAsynchronously;
    BOOL releaseOnMainThread = _lru->_releaseOnMainThread;
    os_unfair_lock_unlock(&_lock);
    HJMemoryCacheReleaseObject(node, releaseAsynchronously, releaseOnMainThread);
}

- (void)removeAllObjects {
    os_unfair_lock_lock(&_lock);
    [_lru removeAll];
    os_unfair_lock_unlock(&_lock);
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
