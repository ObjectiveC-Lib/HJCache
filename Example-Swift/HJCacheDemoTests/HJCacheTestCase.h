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

@interface HJCacheDeallocProbe : NSObject
@property (nullable, nonatomic, copy) dispatch_block_t onDealloc;
@end

@interface HJCacheTestCase : XCTestCase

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
/// thread, as another process that is changing it. Returns once it is held; it is given back after `seconds`.
- (void)holdProcessLockOf:(NSString *)path forSeconds:(NSTimeInterval)seconds;

/// Deterministic bytes.
- (NSData *)dataOfLength:(NSUInteger)length seed:(uint8_t)seed;

/// A plain image, 1x scale. `opaque` decides whether the bitmap has an alpha channel.
- (UIImage *)imageWithSize:(CGSize)size opaque:(BOOL)opaque;

/// An opaque image full of pseudo random pixels. It does not compress, so its JPEG data is large.
- (UIImage *)noiseImageWithSize:(CGSize)size;

@end

NS_ASSUME_NONNULL_END
