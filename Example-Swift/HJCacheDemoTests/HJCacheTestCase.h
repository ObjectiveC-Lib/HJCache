//
//  HJCacheTestCase.h
//  HJCacheTests
//
//  Shared base class and imports for all HJCache tests.
//

#import <XCTest/XCTest.h>
#import <UIKit/UIKit.h>

#if __has_include(<HJCache/HJCache.h>)
#import <HJCache/HJCache.h>
#import <HJCache/HJImageCache.h>
#import <HJCache/HJVideoCache.h>
#else
#import "HJCache.h"
#import "HJImageCache.h"
#import "HJVideoCache.h"
#endif

NS_ASSUME_NONNULL_BEGIN

/// Runs block(0..<iterations) on min(iterations, 8) worker threads and waits. Like dispatch_apply, but built on
/// dispatch_group_async, which Thread Sanitizer models fully (it reports false races on the block captures of
/// dispatch_apply).
static inline void HJTestConcurrently(size_t iterations, void (^block)(size_t i)) {
    dispatch_group_t group = dispatch_group_create();
    const size_t workers = iterations < 8 ? iterations : 8;
    for (size_t w = 0; w < workers; w++) {
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (size_t i = w; i < iterations; i += workers) block(i);
        });
    }
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
}

/// How long to wait for something that has to happen, but has no promised time: only a hang takes this long. On a CI
/// machine whose cores are all busy, work on a queue has come more than 16 seconds late, and a repair that takes a second
/// has taken 58.
static const NSTimeInterval kHJTestHangTimeout = 180;

/// For dispatch_semaphore_wait and dispatch_group_wait.
static inline dispatch_time_t HJTestHangDeadline(void) {
    return dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kHJTestHangTimeout * NSEC_PER_SEC));
}

/// For work that a test holds until it signals: longer than the test waits for what must not wait for that work, so that
/// it is not let go before the test has failed.
static inline dispatch_time_t HJTestGateDeadline(void) {
    return dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * kHJTestHangTimeout * NSEC_PER_SEC));
}

@interface HJCacheDeallocProbe : NSObject
@property (nullable, nonatomic, copy) dispatch_block_t onDealloc;
@end

/// The lock between processes of a directory, as another process holds it (holdProcessLockOf:).
@interface HJHeldProcessLock : NSObject
/// NO once it was given back: by the test, or by itself after a minute, so that what waits for it by mistake goes on, and
/// the test fails instead of hanging. So "it is still held" tells that something did not wait, on a slow machine too.
@property (atomic, readonly) BOOL held;
/// Returns once others can have it.
- (void)giveBack;
@end

@interface HJCacheTestCase : XCTestCase

/// XCTest counts an assertion in a callback that comes after its test is over for the test that runs then. Here such a
/// one is told by its stack: when its own test has failed already (it waited in vain), it is only logged; else the test
/// that runs fails with the name of the other one.
- (void)recordIssue:(XCTIssue *)issue;

/// A fresh, empty directory for every test. It is removed in tearDown.
@property (nonatomic, copy, readonly) NSString *workDir;

/// workDir/name (the directory itself is not created).
- (NSString *)pathNamed:(NSString *)name;

/// Sorted file names inside a directory (empty array if it does not exist).
- (NSArray<NSString *> *)filesAtPath:(NSString *)path;

/// Makes every storage's tmp/ directory under `path` read only (writes of files then fail) or writable again.
- (void)setTempDirectoriesUnder:(NSString *)path writable:(BOOL)writable;

/// Spins the run loop until `condition` is true or the timeout expires. Returns the final value of `condition`.
- (BOOL)waitUntil:(BOOL (^)(void))condition timeout:(NSTimeInterval)timeout;

/// Holds the lock between processes of the directory `path` (of a cache with `multiProcess`, which exists) on another
/// thread, as another process that is changing it. Returns once it is held.
- (HJHeldProcessLock *)holdProcessLockOf:(NSString *)path;

/// Runs `block` on a new thread and returns once that thread waits for something (or is done), however long it takes to
/// get there: not ready to run in many looks in a row.
- (void)runUntilItWaits:(dispatch_block_t)block;

/// For a step that means something only when it took less than `seconds`, e.g. because what it stored must not be old yet:
/// repeats `step` until it did. `step` starts over each time, and checks only when `inTime()`.
- (void)repeatUntilDoneWithin:(NSTimeInterval)seconds step:(void (^)(BOOL (^inTime)(void)))step;

/// `init` runs an initializer of `cls` that fails before it makes the mutex in `_lock` (nil, or another object): the
/// object it gave up must not destroy what is there. That does no visible harm to the zeros of a new object, so a valid
/// mutex is put there before, and looked at again once -dealloc has run.
- (void)assertFailedInitOf:(Class)cls leavesLockAlone:(id _Nullable (^)(id allocated))init;

/// Deterministic bytes.
- (NSData *)dataOfLength:(NSUInteger)length seed:(uint8_t)seed;

/// A plain image, 1x scale. `opaque` decides whether the bitmap has an alpha channel.
- (UIImage *)imageWithSize:(CGSize)size opaque:(BOOL)opaque;

/// An opaque image full of pseudo random pixels. It does not compress, so its JPEG data is large.
- (UIImage *)noiseImageWithSize:(CGSize)size;

@end

NS_ASSUME_NONNULL_END
