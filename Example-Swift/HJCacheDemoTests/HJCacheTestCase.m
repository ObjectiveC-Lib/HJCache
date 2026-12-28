//
//  HJCacheTestCase.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <dlfcn.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <mach/mach.h>
#import <pthread/pthread.h>
#import <stdatomic.h>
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

@implementation HJHeldProcessLock {
    BOOL _held;
    dispatch_semaphore_t _wanted, _given;
}

- (instancetype)init {
    self = [super init];
    _wanted = dispatch_semaphore_create(0);
    _given = dispatch_semaphore_create(0);
    _held = YES;
    return self;
}

- (void)waitAndGiveBack:(id<HJTestProcessLock>)lock {
    dispatch_semaphore_wait(_wanted, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC));
    @synchronized (self) { _held = NO; }
    [lock unlock];
    [lock relinquish];
    dispatch_semaphore_signal(_given);
}

- (BOOL)held {
    @synchronized (self) { return _held; }
}

- (void)giveBack {
    dispatch_semaphore_signal(_wanted);
    dispatch_semaphore_wait(_given, DISPATCH_TIME_FOREVER);
}
@end

@implementation HJCacheTestCase {
    NSString *_workDir;
}

/// The test whose method (or a block in it) is on the stack of the assertion, as "-[Class method]"; nil if none is.
static NSString *HJTestOfIssue(XCTIssue *issue) {
    for (XCTSourceCodeFrame *frame in issue.sourceCodeContext.callStack) {
        Dl_info info;
        if (!dladdr((const void *)(uintptr_t)frame.address, &info) || !info.dli_sname) continue;
        const char *start = strstr(info.dli_sname, "-["), *end = start ? strchr(start, ']') : NULL;
        if (!end) continue;
        NSString *name = [[NSString alloc] initWithBytes:start length:(NSUInteger)(end - start + 1) encoding:NSUTF8StringEncoding];
        if ([name containsString:@" test"]) return name;
    }
    return nil;
}

- (void)recordIssue:(XCTIssue *)issue {
    static NSMutableSet<NSString *> *failed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ failed = [NSMutableSet new]; });
    NSString *test = HJTestOfIssue(issue) ?: self.name;
    BOOL late = ![test isEqualToString:self.name], known;
    @synchronized (failed) {
        known = [failed containsObject:test];
        [failed addObject:test];
    }
    if (!late) {
        [super recordIssue:issue];
        return;
    }
    XCTMutableIssue *named = [issue mutableCopy];
    named.compactDescription = [NSString stringWithFormat:@"after the end of %@: %@", test, issue.compactDescription];
    if (known) NSLog(@"HJCacheTestCase: %@ (it has failed already)", named.compactDescription);
    else [super recordIssue:named];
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

- (void)assertFailedInitOf:(Class)cls leavesLockAlone:(id (^)(id))init {
    Ivar lock = class_getInstanceVariable(cls, "_lock");
    XCTAssertTrue(lock != NULL);
    if (!lock) return;
    static const pthread_mutex_t valid = PTHREAD_MUTEX_INITIALIZER;
    __block BOOL released = NO, untouched = NO;
    @autoreleasepool {
        id object = [cls alloc];
        void *memory = (uint8_t *)(__bridge void *)object + ivar_getOffset(lock);
        memcpy(memory, &valid, sizeof(valid));
        // associated objects go after -dealloc has run, while the memory of the object is still there
        HJCacheDeallocProbe *probe = [HJCacheDeallocProbe new];
        probe.onDealloc = ^{
            released = YES;
            untouched = memcmp(memory, &valid, sizeof(valid)) == 0;
        };
        objc_setAssociatedObject(object, _cmd, probe, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        probe = nil;
        XCTAssertNil(init(object));
        object = nil;
    }
    XCTAssertTrue(released);
    XCTAssertTrue(untouched, @"%@ destroyed a mutex it had not made", cls);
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

- (HJHeldProcessLock *)holdProcessLockOf:(NSString *)path {
    char real[PATH_MAX];
    XCTAssertTrue(realpath(path.fileSystemRepresentation, real) != NULL);
    id<HJTestProcessLock> lock = [(Class<HJTestProcessLock>)NSClassFromString(@"_HJKVProcessLock") lockInDirectory:@(real)];
    XCTAssertNotNil(lock);
    HJHeldProcessLock *hold = [HJHeldProcessLock new];
    dispatch_semaphore_t taken = dispatch_semaphore_create(0);
    [NSThread detachNewThreadWithBlock:^{
        XCTAssertTrue([lock lock]);
        dispatch_semaphore_signal(taken);
        [hold waitAndGiveBack:lock];
    }];
    dispatch_semaphore_wait(taken, DISPATCH_TIME_FOREVER);
    return hold;
}

- (void)runUntilItWaits:(dispatch_block_t)block {
    __block atomic_uint port = 0;
    __block atomic_bool done = false;
    [NSThread detachNewThreadWithBlock:^{
        atomic_store(&port, pthread_mach_thread_np(pthread_self()));
        @autoreleasepool { block(); }
        atomic_store(&done, true);
    }];
    __block int waits = 0;
    XCTAssertTrue([self waitUntil:^BOOL {
        if (atomic_load(&done)) return YES;
        thread_basic_info_data_t info;
        mach_msg_type_number_t count = THREAD_BASIC_INFO_COUNT;
        mach_port_t thread = atomic_load(&port);
        BOOL waiting = thread && thread_info(thread, THREAD_BASIC_INFO, (thread_info_t)&info, &count) == KERN_SUCCESS && info.run_state == TH_STATE_WAITING;
        waits = waiting ? waits + 1 : 0;
        return waits >= 10;
    } timeout:kHJTestHangTimeout]);
}

- (void)repeatUntilDoneWithin:(NSTimeInterval)seconds step:(void (^)(BOOL (^inTime)(void)))step {
    NSDate *end = [NSDate dateWithTimeIntervalSinceNow:kHJTestHangTimeout];
    __block BOOL done = NO;
    while (!done && end.timeIntervalSinceNow > 0) @autoreleasepool {
        CFTimeInterval start = CACurrentMediaTime();
        step(^BOOL { return done = CACurrentMediaTime() - start < seconds; });
    }
    XCTAssertTrue(done, @"never within %g s", seconds);
}

@end
