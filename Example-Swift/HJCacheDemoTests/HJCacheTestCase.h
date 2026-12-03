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

@interface HJCacheTestCase : XCTestCase

/// A fresh, empty directory for every test. It is removed in tearDown.
@property (nonatomic, copy, readonly) NSString *workDir;

/// workDir/name (the directory itself is not created).
- (NSString *)pathNamed:(NSString *)name;

/// Sorted file names inside a directory (empty array if it does not exist).
- (NSArray<NSString *> *)filesAtPath:(NSString *)path;

/// Spins the run loop until `condition` is true or the timeout expires. Returns the final value of `condition`.
- (BOOL)waitUntil:(BOOL (^)(void))condition timeout:(NSTimeInterval)timeout;

/// Deterministic bytes.
- (NSData *)dataOfLength:(NSUInteger)length seed:(uint8_t)seed;

/// A plain image, 1x scale. `opaque` decides whether the bitmap has an alpha channel.
- (UIImage *)imageWithSize:(CGSize)size opaque:(BOOL)opaque;

/// An opaque image full of pseudo random pixels. It does not compress, so its JPEG data is large.
- (UIImage *)noiseImageWithSize:(CGSize)size;

@end

NS_ASSUME_NONNULL_END
