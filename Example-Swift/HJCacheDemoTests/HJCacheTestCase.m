//
//  HJCacheTestCase.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <sys/stat.h>

@implementation HJCacheDeallocProbe
- (void)dealloc {
    if (_onDealloc) _onDealloc();
}
@end

@protocol HJTestProcessLock <NSObject> // _HJKVProcessLock
+ (instancetype)lockInDirectory:(NSString *)directory;
- (BOOL)lock;
- (void)unlock;
- (void)relinquish;
@end

@implementation HJCacheTestCase {
    NSString *_workDir;
}

- (void)setUp {
    [super setUp];
    self.continueAfterFailure = YES;
    UIApplication.sharedApplication.idleTimerDisabled = YES; // a device that locks itself puts the app in the background
    NSString *name = [@"HJCacheTests-" stringByAppendingString:[NSUUID UUID].UUIDString];
    _workDir = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
    [[NSFileManager defaultManager] createDirectoryAtPath:_workDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
}

- (void)tearDown {
    [[NSFileManager defaultManager] removeItemAtPath:_workDir error:nil];
    [super tearDown];
}

- (NSString *)workDir {
    return _workDir;
}

- (NSString *)pathNamed:(NSString *)name {
    return [_workDir stringByAppendingPathComponent:name];
}

- (NSArray<NSString *> *)filesAtPath:(NSString *)path {
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:path error:nil];
    return [files sortedArrayUsingSelector:@selector(compare:)] ?: @[];
}

- (void)setTempDirectoriesUnder:(NSString *)path writable:(BOOL)writable {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *rel in [fm subpathsAtPath:path]) {
        if (![rel.lastPathComponent isEqualToString:@"tmp"]) continue;
        NSString *full = [path stringByAppendingPathComponent:rel];
        BOOL dir = NO;
        if ([fm fileExistsAtPath:full isDirectory:&dir] && dir) chmod(full.fileSystemRepresentation, writable ? 0755 : 0555);
    }
}

- (BOOL)waitUntil:(BOOL (^)(void))condition timeout:(NSTimeInterval)timeout {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!condition()) {
        if ([deadline timeIntervalSinceNow] <= 0) return NO;
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
    return YES;
}

- (NSData *)dataOfLength:(NSUInteger)length seed:(uint8_t)seed {
    NSMutableData *data = [NSMutableData dataWithLength:length];
    uint8_t *bytes = data.mutableBytes;
    for (NSUInteger i = 0; i < length; i++) {
        bytes[i] = (uint8_t)(seed + i * 31);
    }
    return data;
}

- (CGContextRef)newBitmapContextWithSize:(CGSize)size opaque:(BOOL)opaque {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo info = kCGBitmapByteOrder32Little;
    info |= (CGBitmapInfo)(opaque ? kCGImageAlphaNoneSkipFirst : kCGImageAlphaPremultipliedFirst);
    CGContextRef context = CGBitmapContextCreate(NULL, (size_t)size.width, (size_t)size.height, 8, 0, space, info);
    CGColorSpaceRelease(space);
    return context;
}

- (UIImage *)imageFromContext:(CGContextRef)context {
    CGImageRef cgImage = CGBitmapContextCreateImage(context);
    UIImage *image = [UIImage imageWithCGImage:cgImage scale:1 orientation:UIImageOrientationUp];
    CGImageRelease(cgImage);
    CGContextRelease(context);
    return image;
}

- (UIImage *)imageWithSize:(CGSize)size opaque:(BOOL)opaque {
    // The alpha channel is decided explicitly, not by whatever UIKit's renderer would pick.
    CGContextRef context = [self newBitmapContextWithSize:size opaque:opaque];
    CGContextSetRGBFillColor(context, 1, 0, 0, 1);
    CGContextFillRect(context, CGRectMake(0, 0, size.width, size.height));
    CGContextSetRGBFillColor(context, 0, 0, 1, opaque ? 1 : 0.5);
    CGContextFillRect(context, CGRectMake(0, 0, size.width / 2, size.height / 2));
    return [self imageFromContext:context];
}

- (UIImage *)noiseImageWithSize:(CGSize)size {
    CGContextRef context = [self newBitmapContextWithSize:size opaque:YES];
    uint8_t *pixels = CGBitmapContextGetData(context);
    size_t total = CGBitmapContextGetBytesPerRow(context) * (size_t)size.height;
    uint32_t seed = 12345;
    for (size_t i = 0; i < total; i++) {
        seed = seed * 1664525u + 1013904223u;
        pixels[i] = (uint8_t)(seed >> 24);
    }
    return [self imageFromContext:context];
}

- (void)holdProcessLockOf:(NSString *)path forSeconds:(NSTimeInterval)seconds {
    char real[PATH_MAX];
    XCTAssertTrue(realpath(path.fileSystemRepresentation, real) != NULL);
    id<HJTestProcessLock> lock = [(Class<HJTestProcessLock>)NSClassFromString(@"_HJKVProcessLock") lockInDirectory:@(real)];
    XCTAssertNotNil(lock);
    dispatch_semaphore_t held = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        XCTAssertTrue([lock lock]);
        dispatch_semaphore_signal(held);
        [NSThread sleepForTimeInterval:seconds];
        [lock unlock];
        [lock relinquish];
    });
    dispatch_semaphore_wait(held, DISPATCH_TIME_FOREVER);
}

@end
