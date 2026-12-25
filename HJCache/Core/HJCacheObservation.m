//
//  HJCacheObservation.m
//  HJCache
//

#import "HJCacheObservation+Private.h"
#import <UIKit/UIKit.h>
#import <notify.h>
#import <os/lock.h>

/// Added to the quiet time of the writers, for their clock and the timer here.
static const NSTimeInterval kQuietTimeMargin = 0.025;

@implementation HJCacheObservation {
    id<HJKeyChanges> _changes;
    NSMutableData *_versions; // uint32_t for each key, main thread
    BOOL _looksLater;    // a look is scheduled, main thread
    uint64_t _nextLook;  // the time it is due (CLOCK_UPTIME_RAW, ns), main thread
    os_unfair_lock _lock;
    // guarded by _lock, gone once invalidated
    id _cache;
    void (^_handler)(NSArray<NSString *> *);
    int _token;
    NSArray *_foregroundObservers;
}

- (instancetype)_initWithCache:(id)cache keys:(NSArray<NSString *> *)keys changes:(id<HJKeyChanges>)changes
                       handler:(void (^)(NSArray<NSString *> *))handler {
    self = [super init];
    if (!self) return nil;
    _lock = OS_UNFAIR_LOCK_INIT;
    _keys = [[NSArray alloc] initWithArray:[NSOrderedSet orderedSetWithArray:keys].array copyItems:YES];
    _changes = changes;
    _cache = cache;
    _handler = [handler copy];
    _versions = [NSMutableData dataWithLength:_keys.count * sizeof(uint32_t)];
    uint32_t *versions = _versions.mutableBytes;
    for (NSUInteger i = 0; i < _keys.count; i++) versions[i] = [changes versionOfKey:_keys[i]];

    __weak HJCacheObservation *weakSelf = self;
    _token = NOTIFY_TOKEN_INVALID;
    uint32_t status = notify_register_dispatch(changes.notificationName.UTF8String, &_token, dispatch_get_main_queue(), ^(int token) {
        [weakSelf _check];
        [weakSelf _checkLater];
    });
    if (status != NOTIFY_STATUS_OK) {
        _token = NOTIFY_TOKEN_INVALID;
        NSLog(@"HJCacheObservation: no notifications (%u): changes are only looked for when the app enters the foreground.", status);
    }
    NSMutableArray *observers = [NSMutableArray new];
    for (NSString *name in @[UIApplicationWillEnterForegroundNotification, NSExtensionHostWillEnterForegroundNotification]) {
        [observers addObject:[NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
                                                                         usingBlock:^(NSNotification *note) { [weakSelf _check]; }]];
    }
    _foregroundObservers = observers;
    // for what changed since the versions were read, and before the notifications arrive; and, as after a notification,
    // for a change that sends none because one was sent just before this
    dispatch_async(dispatch_get_main_queue(), ^{
        [weakSelf _check];
        [weakSelf _checkLater];
    });
    return self;
}

- (void)dealloc {
    [self invalidate];
}

- (void)invalidate {
    os_unfair_lock_lock(&_lock);
    id cache = _cache;
    id handler = _handler;
    NSArray *observers = _foregroundObservers;
    int token = _token;
    _cache = nil;
    _handler = nil;
    _foregroundObservers = nil;
    _token = NOTIFY_TOKEN_INVALID;
    os_unfair_lock_unlock(&_lock);
    if (token != NOTIFY_TOKEN_INVALID) notify_cancel(token);
    for (id observer in observers) [NSNotificationCenter.defaultCenter removeObserver:observer];
    // released here, without the lock: they may be the last references
    handler = nil;
    cache = nil;
}

/// For changes that were made too soon after a notification for one of their own, or that are still under way. One look
/// at a time: a notification that comes before it puts it off, as it is that one's quiet time that has to pass then.
- (void)_checkLater {
    uint64_t delay = (uint64_t)((_changes.quietTime + kQuietTimeMargin) * NSEC_PER_SEC);
    _nextLook = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + delay;
    if (_looksLater) return;
    _looksLater = YES;
    [self _checkAfter:delay];
}

- (void)_checkAfter:(uint64_t)delay {
    __weak HJCacheObservation *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)delay), dispatch_get_main_queue(), ^{
        HJCacheObservation *observation = weakSelf;
        if (!observation || ![observation _isValid]) return;
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now < observation->_nextLook) {
            [observation _checkAfter:observation->_nextLook - now];
            return;
        }
        observation->_looksLater = NO;
        BOOL underWay = [observation->_changes isOtherAtWork]; // asked first: what ends after that is found by the next look
        [observation _check];
        if (underWay && [observation _isValid]) [observation _checkLater];
    });
}

- (BOOL)_isValid {
    os_unfair_lock_lock(&_lock);
    BOOL valid = _handler != nil;
    os_unfair_lock_unlock(&_lock);
    return valid;
}

/// On the main thread.
- (void)_check {
    os_unfair_lock_lock(&_lock);
    void (^handler)(NSArray<NSString *> *) = _handler;
    os_unfair_lock_unlock(&_lock);
    if (!handler) return;
    uint32_t *versions = _versions.mutableBytes;
    NSMutableArray<NSString *> *changed = nil;
    for (NSUInteger i = 0; i < _keys.count; i++) {
        uint32_t version = [_changes versionOfKey:_keys[i]];
        if (version == versions[i]) continue;
        versions[i] = version;
        if (!changed) changed = [NSMutableArray new];
        [changed addObject:_keys[i]];
    }
    if (changed) handler(changed);
}

@end
