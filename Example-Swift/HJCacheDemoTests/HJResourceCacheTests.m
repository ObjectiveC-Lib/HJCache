//
//  HJResourceCacheTests.m
//  HJCacheTests
//

#import "HJCacheTestCase.h"
#import <ImageIO/ImageIO.h>
#import <stdatomic.h>
#if __has_include(<HJCache/HJResourceCache.h>)
#import <HJCache/HJResourceCache.h>
#else
#import "HJResourceCache.h"
#endif

/// Reading `maxPixelSize` is the step between the disk read and the decode: the first read after `arm` signals
/// `reading` and waits for `go`, so a get of the disk can be held there while the test writes.
@interface HJGatedResourceCache : HJResourceCache
@property (nonatomic, strong) dispatch_semaphore_t reading;
@property (nonatomic, strong) dispatch_semaphore_t go;
- (void)arm;
/// Each decode then takes this long (spent in the decode step); `decodes` and `maxConcurrentDecodes` count them.
@property (nonatomic) useconds_t decodeDelay;
@property (readonly) NSInteger decodes;
@property (readonly) NSInteger maxConcurrentDecodes;
@end

@implementation HJGatedResourceCache {
    atomic_bool _armed;
    atomic_long _decodes, _running, _maxRunning;
}
- (NSInteger)decodes { return atomic_load(&_decodes); }
- (NSInteger)maxConcurrentDecodes { return atomic_load(&_maxRunning); }
- (void)arm {
    self.reading = dispatch_semaphore_create(0);
    self.go = dispatch_semaphore_create(0);
    atomic_store(&_armed, true);
}
- (CGFloat)maxPixelSize {
    atomic_fetch_add(&_decodes, 1);
    long running = atomic_fetch_add(&_running, 1) + 1;
    long max = atomic_load(&_maxRunning);
    while (running > max && !atomic_compare_exchange_weak(&_maxRunning, &max, running)) {}
    if (atomic_exchange(&_armed, false)) {
        dispatch_semaphore_signal(self.reading);
        dispatch_semaphore_wait(self.go, DISPATCH_TIME_FOREVER);
    }
    if (self.decodeDelay) usleep(self.decodeDelay);
    atomic_fetch_sub(&_running, 1);
    return [super maxPixelSize];
}
@end

/// An image whose encoding (off the main thread) waits until `gate` is signalled.
@interface HJBlockingEncodeImage : UIImage
@property (nonatomic, strong) dispatch_semaphore_t encoding;
@property (nonatomic, strong) dispatch_semaphore_t gate;
@end

@implementation HJBlockingEncodeImage
- (CGImageRef)CGImage {
    if (![NSThread isMainThread] && self.gate) {
        dispatch_semaphore_t release = self.gate;
        self.gate = nil; // only the first encode waits
        dispatch_semaphore_signal(self.encoding);
        dispatch_semaphore_wait(release, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC));
    }
    return [super CGImage];
}
@end

@interface HJResourceCacheTests : HJCacheTestCase
@end

@implementation HJResourceCacheTests

#pragma mark - Helpers

- (HJResourceCache *)cacheNamed:(NSString *)name {
    HJResourceCache *cache = [[HJResourceCache alloc] initWithPath:[self pathNamed:name]];
    XCTAssertNotNil(cache);
    return cache;
}

/// `bytes` followed by `length` deterministic bytes.
- (NSData *)header:(const void *)bytes length:(NSUInteger)headerLength padTo:(NSUInteger)length {
    NSMutableData *data = [NSMutableData dataWithBytes:bytes length:headerLength];
    if (length > headerLength) [data appendData:[self dataOfLength:length - headerLength seed:3]];
    return data;
}

/// An ISO base media file header: ftyp box with a major brand and compatible brands.
- (NSData *)ftypWithMajor:(const char *)major compatible:(NSArray<NSString *> *)brands padTo:(NSUInteger)length {
    uint32_t size = (uint32_t)(16 + 4 * brands.count);
    uint8_t box[4] = {(uint8_t)(size >> 24), (uint8_t)(size >> 16), (uint8_t)(size >> 8), (uint8_t)size};
    NSMutableData *data = [NSMutableData dataWithBytes:box length:4];
    [data appendBytes:"ftyp" length:4];
    [data appendBytes:major length:4];
    [data appendBytes:"\0\0\0\0" length:4];
    for (NSString *brand in brands) [data appendData:[brand dataUsingEncoding:NSASCIIStringEncoding]];
    if (length > data.length) [data appendData:[self dataOfLength:length - data.length seed:4]];
    return data;
}

- (NSData *)imageDataOfType:(NSString *)uti size:(CGSize)size {
    UIImage *image = [self noiseImageWithSize:size];
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, (__bridge CFStringRef)uti, 1, NULL);
    if (!destination) return nil;
    CGImageDestinationAddImage(destination, image.CGImage, NULL);
    BOOL ok = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    return ok ? data : nil;
}

- (HJResourceType)store:(NSData *)data key:(NSString *)key type:(HJResourceType)type mime:(NSString *)mime
                 extended:(NSData *)extended in:(HJResourceCache *)cache {
    XCTestExpectation *done = [self expectationWithDescription:@"stored"];
    __block HJResourceType stored = nil;
    [cache setData:data forKey:key type:type mimeType:mime extendedData:extended completion:^(HJResourceType storedType, BOOL success) {
        XCTAssertTrue([NSThread isMainThread]);
        stored = success ? storedType : nil;
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:5];
    return stored;
}

- (HJResourceType)storeFile:(NSString *)path key:(NSString *)key type:(HJResourceType)type in:(HJResourceCache *)cache {
    XCTestExpectation *done = [self expectationWithDescription:@"stored"];
    __block HJResourceType stored = nil;
    [cache setFileAtPath:path forKey:key type:type extendedData:nil completion:^(HJResourceType storedType, BOOL success) {
        stored = success ? storedType : nil;
        [done fulfill];
    }];
    [self waitForExpectations:@[done] timeout:5];
    return stored;
}

#pragma mark - Recognition

- (void)testSignatures {
    struct { const char *bytes; NSUInteger length; __unsafe_unretained HJResourceType type; } cases[] = {
        {"\xFF\xD8\xFF\xE0", 4, HJResourceTypeImage},
        {"\x89PNG\r\n\x1a\n", 8, HJResourceTypeImage},
        {"GIF89a", 6, HJResourceTypeImage},
        {"RIFF\0\0\0\0WEBPVP8 ", 16, HJResourceTypeImage},
        {"II*\0", 4, HJResourceTypeImage},
        {"RIFF\0\0\0\0WAVEfmt ", 16, HJResourceTypeAudio},
        {"ID3\x04\0", 5, HJResourceTypeAudio},
        {"\xFF\xFB\x90\x00", 4, HJResourceTypeAudio},   // MPEG-1 layer III frame
        {"\xFF\xF1\x50\x80", 4, HJResourceTypeAudio},   // AAC ADTS
        {"fLaC", 4, HJResourceTypeAudio},
        {"OggS", 4, HJResourceTypeAudio},
        {"RIFF\0\0\0\0AVI LIST", 16, HJResourceTypeVideo},
        {"\x1A\x45\xDF\xA3", 4, HJResourceTypeVideo},
        {"%PDF-1.7", 8, nil},
        {"hello world", 11, nil},
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        NSData *data = [self header:cases[i].bytes length:cases[i].length padTo:128];
        XCTAssertEqualObjects([HJResourceCache resourceTypeForData:data], cases[i].type, @"case %zu", i);
    }
}

- (void)testISOBaseMediaBrandsTellImagesAudioAndVideoApart {
    XCTAssertEqualObjects([HJResourceCache resourceTypeForData:[self ftypWithMajor:"heic" compatible:(@[@"mif1", @"heic"]) padTo:128]], HJResourceTypeImage);
    XCTAssertEqualObjects([HJResourceCache resourceTypeForData:[self ftypWithMajor:"mif1" compatible:(@[@"heic"]) padTo:128]], HJResourceTypeImage);
    XCTAssertEqualObjects([HJResourceCache resourceTypeForData:[self ftypWithMajor:"avif" compatible:(@[@"mif1"]) padTo:128]], HJResourceTypeImage);
    XCTAssertEqualObjects([HJResourceCache resourceTypeForData:[self ftypWithMajor:"M4A " compatible:(@[@"isom"]) padTo:128]], HJResourceTypeAudio);
    XCTAssertEqualObjects([HJResourceCache resourceTypeForData:[self ftypWithMajor:"isom" compatible:(@[@"iso2", @"avc1", @"mp41"]) padTo:128]], HJResourceTypeVideo);
    XCTAssertEqualObjects([HJResourceCache resourceTypeForData:[self ftypWithMajor:"qt  " compatible:(@[@"qt  "]) padTo:128]], HJResourceTypeVideo);
    // an MP4 whose compatible brands happen to list "mif1" is still a video: the major brand decides
    XCTAssertEqualObjects([HJResourceCache resourceTypeForData:[self ftypWithMajor:"mp42" compatible:(@[@"mif1"]) padTo:128]], HJResourceTypeVideo);
}

- (void)testRealEncodedImagesAreImages {
    for (NSString *uti in @[@"public.jpeg", @"public.png", @"com.compuserve.gif", @"public.tiff", @"public.heic"]) {
        NSData *data = [self imageDataOfType:uti size:CGSizeMake(32, 32)];
        if (!data) continue; // encoder not available on this simulator
        XCTAssertEqualObjects([HJResourceCache resourceTypeForData:data], HJResourceTypeImage, @"%@", uti);
    }
}

- (void)testFilesAreRecognizedByContentThenByExtension {
    NSString *png = [self pathNamed:@"no-extension"];
    [[self imageDataOfType:@"public.png" size:CGSizeMake(8, 8)] writeToFile:png atomically:YES];
    XCTAssertEqualObjects([HJResourceCache resourceTypeForFileAtPath:png], HJResourceTypeImage);

    NSString *mp3 = [self pathNamed:@"song.mp3"];
    [[self dataOfLength:200 seed:1] writeToFile:mp3 atomically:YES]; // no recognizable header
    XCTAssertEqualObjects([HJResourceCache resourceTypeForFileAtPath:mp3], HJResourceTypeAudio);

    // the content wins over a lying extension
    NSString *lying = [self pathNamed:@"clip.mp4"];
    [[self imageDataOfType:@"public.png" size:CGSizeMake(8, 8)] writeToFile:lying atomically:YES];
    XCTAssertEqualObjects([HJResourceCache resourceTypeForFileAtPath:lying], HJResourceTypeImage);
}

- (void)testMimeTypeAndFallbackToOther {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *opaque = [self dataOfLength:300 seed:2];
    XCTAssertEqualObjects([cache resourceTypeForData:opaque mimeType:@"video/mp4"], HJResourceTypeVideo);
    XCTAssertEqualObjects([cache resourceTypeForData:opaque mimeType:@"audio/mpeg; charset=binary"], HJResourceTypeAudio);
    XCTAssertEqualObjects([cache resourceTypeForData:opaque mimeType:@"application/x-unknown-thing"], HJResourceTypeOther);
    XCTAssertEqualObjects([cache resourceTypeForData:opaque mimeType:nil], HJResourceTypeOther);
    // a signature wins over the MIME type
    NSData *png = [self imageDataOfType:@"public.png" size:CGSizeMake(8, 8)];
    XCTAssertEqualObjects([cache resourceTypeForData:png mimeType:@"video/mp4"], HJResourceTypeImage);
}

#pragma mark - Store and read

- (void)testDataGoesToTheBucketOfItsType {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *png = [self imageDataOfType:@"public.png" size:CGSizeMake(120, 120)];   // > 20KB: a file
    NSData *mp4 = [self ftypWithMajor:"isom" compatible:(@[@"mp41"]) padTo:4096];      // small, but videos are files
    NSData *mp3 = [self header:"ID3\x04\0" length:5 padTo:64 * 1024];
    NSData *other = [self dataOfLength:1000 seed:7];

    XCTAssertEqualObjects([self store:png key:@"k1" type:nil mime:nil extended:nil in:cache], HJResourceTypeImage);
    XCTAssertEqualObjects([self store:mp4 key:@"k2" type:nil mime:nil extended:nil in:cache], HJResourceTypeVideo);
    XCTAssertEqualObjects([self store:mp3 key:@"k3" type:nil mime:nil extended:nil in:cache], HJResourceTypeAudio);
    XCTAssertEqualObjects([self store:other key:@"k4" type:nil mime:nil extended:nil in:cache], HJResourceTypeOther);

    XCTAssertNotNil([cache imageForKey:@"k1"]);
    XCTAssertEqualObjects([cache dataForKey:@"k1" type:HJResourceTypeImage], png);
    XCTAssertEqualObjects([cache dataForKey:@"k2" type:HJResourceTypeVideo], mp4);
    XCTAssertEqualObjects([cache dataForKey:@"k3" type:HJResourceTypeAudio], mp3);
    XCTAssertEqualObjects([cache dataForKey:@"k4" type:HJResourceTypeOther], other);
    XCTAssertNil([cache dataForKey:@"k1" type:HJResourceTypeVideo]);

    // real file name extensions; the video is a file although it is small (File storage)
    XCTAssertEqualObjects([cache fileURLForKey:@"k1" type:HJResourceTypeImage].lastPathComponent, @"k1.png");
    XCTAssertEqualObjects([cache fileURLForKey:@"k2" type:HJResourceTypeVideo].lastPathComponent, @"k2.mp4");
    XCTAssertEqualObjects([cache fileURLForKey:@"k3" type:HJResourceTypeAudio].lastPathComponent, @"k3.mp3");
    XCTAssertNil([cache fileURLForKey:@"k4" type:HJResourceTypeOther], @"1000 bytes are stored in the database");
    XCTAssertEqual([cache sizeForKey:@"k4" type:HJResourceTypeOther], 1000ULL);
    XCTAssertEqual([cache sizeForKey:@"k2" type:HJResourceTypeVideo], 4096ULL);
    XCTAssertEqual([cache totalCostOfType:nil], (unsigned long long)(png.length + mp4.length + mp3.length + other.length));
}

- (void)testExplicitTypeWinsAndUnknownTypeFails {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *png = [self imageDataOfType:@"public.png" size:CGSizeMake(8, 8)];
    XCTAssertEqualObjects([self store:png key:@"k" type:HJResourceTypeOther mime:nil extended:nil in:cache], HJResourceTypeOther);
    XCTAssertEqualObjects([cache typesForKey:@"k"], @[HJResourceTypeOther]);
    XCTAssertNil([self store:png key:@"k" type:@"not-registered" mime:nil extended:nil in:cache]);
}

- (void)testSameKeyInSeveralTypes {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *cover = [self imageDataOfType:@"public.jpeg" size:CGSizeMake(16, 16)];
    NSData *video = [self ftypWithMajor:"mp42" compatible:(@[@"isom"]) padTo:8192];
    [self store:video key:@"https://example.com/v.mp4" type:nil mime:nil extended:nil in:cache];
    [self store:cover key:@"https://example.com/v.mp4" type:nil mime:nil extended:nil in:cache];

    NSArray *types = @[HJResourceTypeImage, HJResourceTypeVideo];
    XCTAssertEqualObjects([cache typesForKey:@"https://example.com/v.mp4"], types);
    // unsafe keys are hashed, the extension is kept
    NSString *name = [cache fileURLForKey:@"https://example.com/v.mp4" type:HJResourceTypeVideo].lastPathComponent;
    XCTAssertTrue([name hasSuffix:@".mp4"]);
    XCTAssertEqual(name.length, (NSUInteger)(64 + 4));

    [cache removeResourceForKey:@"https://example.com/v.mp4" type:HJResourceTypeVideo];
    XCTAssertEqualObjects([cache typesForKey:@"https://example.com/v.mp4"], @[HJResourceTypeImage]);
    [cache removeResourceForKey:@"https://example.com/v.mp4" type:nil];
    XCTAssertEqualObjects([cache typesForKey:@"https://example.com/v.mp4"], @[]);
    XCTAssertNil([cache imageForKey:@"https://example.com/v.mp4"], @"the memory cache is cleared too");
}

- (void)testFilesAreClonedNotMoved {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSString *source = [self pathNamed:@"movie"];
    NSData *content = [self ftypWithMajor:"qt  " compatible:(@[@"qt  "]) padTo:256 * 1024];
    [content writeToFile:source atomically:YES];

    XCTAssertEqualObjects([self storeFile:source key:@"m" type:nil in:cache], HJResourceTypeVideo);
    XCTAssertTrue([[NSFileManager defaultManager] fileExistsAtPath:source]);
    NSURL *url = [cache fileURLForKey:@"m" type:HJResourceTypeVideo];
    XCTAssertEqualObjects(url.lastPathComponent, @"m.mov");
    XCTAssertEqualObjects([NSData dataWithContentsOfURL:url], content);

    XCTAssertNil([self storeFile:[self pathNamed:@"missing"] key:@"x" type:nil in:cache]);
}

- (void)testExtendedData {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *meta = [@"meta" dataUsingEncoding:NSUTF8StringEncoding];
    [self store:[self dataOfLength:64 * 1024 seed:1] key:@"k" type:nil mime:@"application/pdf" extended:meta in:cache];
    XCTAssertEqualObjects([cache extendedDataForKey:@"k" type:HJResourceTypeOther], meta);
    XCTAssertEqualObjects([cache fileURLForKey:@"k" type:HJResourceTypeOther].pathExtension, @"pdf");
}

- (void)testSetImageIsInMemoryAtOnceAndOnDiskLater {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    UIImage *image = [self imageWithSize:CGSizeMake(10, 10) opaque:NO];
    [cache setImage:image forKey:@"i"];
    XCTAssertEqual([cache imageForKey:@"i"], image);
    XCTAssertTrue([self waitUntil:^BOOL{ return [cache dataForKey:@"i" type:HJResourceTypeImage] != nil; } timeout:5]);
    [cache.imageMemoryCache removeAllObjects];
    UIImage *loaded = [cache imageForKey:@"i"];
    XCTAssertEqual(CGImageGetWidth(loaded.CGImage), (size_t)10);
}

- (void)testOverwritingAnImageDropsTheOldOneFromMemory {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    [cache setImage:[self imageWithSize:CGSizeMake(10, 10) opaque:YES] forKey:@"i"];
    [self store:[self imageDataOfType:@"public.png" size:CGSizeMake(20, 20)] key:@"i" type:nil mime:nil extended:nil in:cache];
    XCTAssertEqual(CGImageGetWidth([cache imageForKey:@"i"].CGImage), (size_t)20);
}

- (void)testRemoveRightAfterSetWins {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    [cache setData:[self dataOfLength:100 seed:1] forKey:@"k" type:nil mimeType:nil extendedData:nil completion:nil];
    [cache removeResourceForKey:@"k" type:nil]; // waits for the pending write
    XCTAssertEqualObjects([cache typesForKey:@"k"], @[]);
}

- (void)testMoveKey {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *big = [self dataOfLength:100 * 1024 seed:5];
    NSData *small = [self dataOfLength:500 seed:6];
    NSData *meta = [@"m" dataUsingEncoding:NSUTF8StringEncoding];
    [self store:big key:@"big" type:HJResourceTypeOther mime:nil extended:meta in:cache];
    [self store:small key:@"small" type:HJResourceTypeOther mime:nil extended:nil in:cache];

    XCTAssertTrue([cache moveKey:@"big" fromType:HJResourceTypeOther toType:HJResourceTypeVideo]);
    XCTAssertTrue([cache moveKey:@"small" fromType:HJResourceTypeOther toType:HJResourceTypeAudio]);
    XCTAssertFalse([cache moveKey:@"absent" fromType:HJResourceTypeOther toType:HJResourceTypeAudio]);

    XCTAssertEqualObjects([cache typesForKey:@"big"], @[HJResourceTypeVideo]);
    XCTAssertEqualObjects([cache dataForKey:@"big" type:HJResourceTypeVideo], big);
    XCTAssertEqualObjects([cache extendedDataForKey:@"big" type:HJResourceTypeVideo], meta);
    XCTAssertEqualObjects([cache dataForKey:@"small" type:HJResourceTypeAudio], small);
    XCTAssertNotNil([cache fileURLForKey:@"small" type:HJResourceTypeAudio], @"File storage: a file even when small");
    XCTAssertEqual([cache totalCostOfType:HJResourceTypeOther], 0ULL);
}

- (void)testRemoveAllOfOneType {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    [self store:[self dataOfLength:100 seed:1] key:@"a" type:HJResourceTypeOther mime:nil extended:nil in:cache];
    [self store:[self dataOfLength:100 seed:1] key:@"a" type:HJResourceTypeAudio mime:nil extended:nil in:cache];
    [cache removeAllResourcesOfType:HJResourceTypeOther];
    XCTAssertEqualObjects([cache typesForKey:@"a"], @[HJResourceTypeAudio]);
    [cache removeAllResourcesOfType:nil];
    XCTAssertEqual([cache totalCostOfType:nil], 0ULL);
}

#pragma mark - Buckets

- (void)testBucketsAreOpenedOnFirstUse {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    XCTAssertNil([cache imageForKey:@"x"]);
    XCTAssertEqualObjects([cache typesForKey:@"x"], @[]);
    XCTAssertEqualObjects([self filesAtPath:[self pathNamed:@"r"]], @[], @"reads create no database");

    [self store:[self dataOfLength:100 seed:1] key:@"x" type:nil mime:nil extended:nil in:cache];
    XCTAssertEqualObjects([self filesAtPath:[self pathNamed:@"r"]], @[@"Others"]);
}

- (void)testDefaultConfigurations {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJResourceBucketConfiguration *image = [cache configurationForType:HJResourceTypeImage];
    HJResourceBucketConfiguration *video = [cache configurationForType:HJResourceTypeVideo];
    XCTAssertEqualObjects(image.directoryName, @"Images");
    XCTAssertEqual(image.storageType, HJKVStorageTypeMixed);
    XCTAssertEqual(image.costLimit, 300UL * 1024 * 1024);
    XCTAssertEqual(video.storageType, HJKVStorageTypeFile);
    XCTAssertEqual(video.costLimit, 1024UL * 1024 * 1024);
    XCTAssertEqual(video.ageLimit, 3 * 24 * 60 * 60.0);
    HJDiskCache *disk = [cache diskCacheForType:HJResourceTypeVideo];
    XCTAssertEqual(disk.costLimit, 1024UL * 1024 * 1024);
    XCTAssertEqual(disk.freeDiskSpaceLimit, 0UL, @"see testBucketsHaveNoFreeDiskSpaceLimitByDefault");
    XCTAssertGreaterThan(cache.imageMemoryCache.costLimit, 0UL);
    XCTAssertLessThanOrEqual(cache.imageMemoryCache.costLimit, 256UL * 1024 * 1024);
}

- (void)testRegisteringACustomType {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJResourceBucketConfiguration *pdf = [HJResourceBucketConfiguration new];
    pdf.directoryName = @"Documents";
    pdf.storageType = HJKVStorageTypeFile;
    pdf.contentTypes = @[@"com.adobe.pdf"];
    pdf.headerMatcher = ^BOOL(NSData *header) {
        return header.length >= 5 && memcmp(header.bytes, "%PDF-", 5) == 0;
    };
    XCTAssertTrue([cache registerType:@"pdf" configuration:pdf]);

    HJResourceBucketConfiguration *clash = [HJResourceBucketConfiguration new];
    clash.directoryName = @"images"; // the image bucket's directory
    XCTAssertFalse([cache registerType:@"clash" configuration:clash]);
    HJResourceBucketConfiguration *sqlite = [HJResourceBucketConfiguration new];
    sqlite.directoryName = @"S";
    sqlite.storageType = HJKVStorageTypeSQLite;
    XCTAssertFalse([cache registerType:@"sqlite" configuration:sqlite]);

    NSData *doc = [self header:"%PDF-1.7\n" length:9 padTo:2048];
    XCTAssertEqualObjects([self store:doc key:@"d" type:nil mime:nil extended:nil in:cache], @"pdf");
    XCTAssertEqualObjects([self store:[self dataOfLength:100 seed:1] key:@"e" type:nil mime:@"application/pdf" extended:nil in:cache], @"pdf");
    XCTAssertEqualObjects([cache fileURLForKey:@"d" type:@"pdf"].lastPathComponent, @"d.pdf");

    // closed once used
    HJResourceBucketConfiguration *late = [HJResourceBucketConfiguration new];
    late.directoryName = @"Late";
    XCTAssertFalse([cache registerType:@"late" configuration:late]);
}

- (void)testConcurrentFirstUse {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSMutableArray *disks = [NSMutableArray array];
    NSLock *lock = [NSLock new];
    // copied before dispatch_apply: TSan reports the copy of a stack block that dispatch_apply makes while its
    // workers already run it (a report about the test's block, not about the cache)
    void (^work)(size_t) = [^(size_t i) {
        HJDiskCache *disk = [cache diskCacheForType:HJResourceTypeImage];
        [lock lock];
        if (disk) [disks addObject:disk];
        [lock unlock];
    } copy];
    dispatch_apply(16, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), work);
    XCTAssertEqual(disks.count, (NSUInteger)16);
    for (HJDiskCache *disk in disks) XCTAssertEqual(disk, disks.firstObject);
}

- (void)testConcurrentWritesAndReadsAcrossTypes {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    NSData *png = [self imageDataOfType:@"public.png" size:CGSizeMake(16, 16)];
    NSData *video = [self ftypWithMajor:"isom" compatible:(@[@"mp41"]) padTo:32 * 1024];
    dispatch_group_t group = dispatch_group_create();
    for (int i = 0; i < 200; i++) {
        NSString *key = [NSString stringWithFormat:@"k%d", i % 20];
        dispatch_group_enter(group);
        [cache setData:(i % 2 ? png : video) forKey:key type:nil mimeType:nil extendedData:nil completion:^(HJResourceType t, BOOL ok) {
            dispatch_group_leave(group);
        }];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            (void)[cache imageForKey:key];
            (void)[cache dataForKey:key type:HJResourceTypeVideo];
            (void)[cache typesForKey:key];
        });
    }
    XCTAssertTrue([self waitUntil:^BOOL{ return dispatch_group_wait(group, DISPATCH_TIME_NOW) == 0; } timeout:20]);
    for (int i = 0; i < 20; i++) {
        NSString *key = [NSString stringWithFormat:@"k%d", i];
        // i % 20 == i: the last write of key k<i> was at index 180 + i
        XCTAssertEqualObjects([cache dataForKey:key type:((180 + i) % 2 ? HJResourceTypeImage : HJResourceTypeVideo)], ((180 + i) % 2 ? png : video));
    }
}

- (void)testReopeningKeepsEverything {
    @autoreleasepool {
        HJResourceCache *cache = [self cacheNamed:@"r"];
        [self store:[self dataOfLength:50 * 1024 seed:1] key:@"k" type:HJResourceTypeAudio mime:nil extended:nil in:cache];
    }
    HJResourceCache *again = [self cacheNamed:@"r"];
    XCTAssertEqualObjects([again dataForKey:@"k" type:HJResourceTypeAudio], [self dataOfLength:50 * 1024 seed:1]);
}

#pragma mark - Sharing a path

- (void)testASecondInstanceOfThePathKeepsTheLimitsOfTheFirst {
    HJResourceCache *first = [self cacheNamed:@"r"];
    HJDiskCache *disk = [first diskCacheForType:HJResourceTypeImage];
    HJResourceCache *second = [[HJResourceCache alloc] initWithPath:[self pathNamed:@"r"]];
    HJResourceBucketConfiguration *small = [second configurationForType:HJResourceTypeImage];
    small.costLimit = 1024;
    XCTAssertTrue([second registerType:HJResourceTypeImage configuration:small]);
    
    XCTAssertEqual([second diskCacheForType:HJResourceTypeImage], disk, @"one instance per directory");
    XCTAssertEqual(disk.costLimit, 300UL * 1024 * 1024, @"the second instance must not change the first one's limits");
}

- (void)testBucketsDoNotDependOnTheBlocksOfTheSharedDiskCache {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJDiskCache *disk = [cache diskCacheForType:HJResourceTypeOther];
    disk.customUnarchiveBlock = ^id(NSData *data) { return nil; };
    NSData *value = [self dataOfLength:100 seed:2];
    [self store:value key:@"k" type:HJResourceTypeOther mime:nil extended:nil in:cache];
    XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeOther], value);
}

- (void)testABucketOfAnHJCommonCachePathIsNotUsed {
    HJCommonCache *common = [[HJCommonCache alloc] initWithPath:[[self pathNamed:@"r"] stringByAppendingPathComponent:@"Others"]];
    XCTAssertNotNil(common);
    [common setObject:@"value" forKey:@"k"];
    HJResourceCache *cache = [self cacheNamed:@"r"];
    XCTAssertNil([cache diskCacheForType:HJResourceTypeOther]);
    XCTAssertNil([cache dataForKey:@"k" type:HJResourceTypeOther]);
    [common.memoryCache removeAllObjects];
    XCTAssertEqualObjects([common objectForKey:@"k"], @"value", @"the archived entry must survive");
}

- (void)testBucketsHaveNoFreeDiskSpaceLimitByDefault {
    // Each bucket trims on its own: with the same free disk space limit on every bucket, each one deletes the whole
    // shortfall from itself, so low disk space deleted up to 4 times what was needed (a bucket smaller than it: all).
    HJResourceCache *cache = [self cacheNamed:@"r"];
    for (HJResourceType type in @[HJResourceTypeImage, HJResourceTypeVideo, HJResourceTypeAudio, HJResourceTypeOther]) {
        XCTAssertEqual([cache configurationForType:type].freeDiskSpaceLimit, 0UL, @"%@", type);
        XCTAssertEqual([cache diskCacheForType:type].freeDiskSpaceLimit, 0UL, @"%@", type);
    }
    XCTAssertEqual([HJResourceBucketConfiguration new].freeDiskSpaceLimit, 0UL);
}

#pragma mark - Memory fill after a disk read

- (void)holdAnImageReadOfKey:(NSString *)key in:(HJGatedResourceCache *)cache during:(void (^)(void))write {
    [cache.imageMemoryCache removeAllObjects];
    [cache arm];
    XCTestExpectation *got = [self expectationWithDescription:@"got"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [cache imageForKey:key];
        [got fulfill];
    });
    XCTAssertEqual(dispatch_semaphore_wait(cache.reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    write();
    dispatch_semaphore_signal(cache.go);
    [self waitForExpectations:@[got] timeout:5];
}

- (HJGatedResourceCache *)gatedCacheWithOldImageForKey:(NSString *)key {
    HJGatedResourceCache *cache = [[HJGatedResourceCache alloc] initWithPath:[self pathNamed:@"g"]];
    XCTAssertNotNil(cache);
    [self store:[self imageDataOfType:@"public.png" size:CGSizeMake(4, 4)] key:key type:HJResourceTypeImage mime:nil extended:nil in:cache];
    return cache;
}

- (void)testImageReadDoesNotPutTheOldImageBackOverASet {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    UIImage *newer = [self imageWithSize:CGSizeMake(9, 9) opaque:YES];
    [self holdAnImageReadOfKey:@"k" in:cache during:^{ [cache setImage:newer forKey:@"k"]; }];
    XCTAssertEqual([cache.imageMemoryCache objectForKey:@"k"], newer, @"the set came after the read");
}

- (void)testImageReadDoesNotShadowADataWriteMadeDuringIt {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self holdAnImageReadOfKey:@"k" in:cache during:^{
        [self store:[self imageDataOfType:@"public.png" size:CGSizeMake(9, 9)] key:@"k" type:HJResourceTypeImage mime:nil extended:nil in:cache];
    }];
    UIImage *image = [cache imageForKey:@"k"];
    XCTAssertEqual(CGImageGetWidth(image.CGImage), (size_t)9);
}

- (void)testImageReadDoesNotPutTheOldImageBackAfterARemoval {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self holdAnImageReadOfKey:@"k" in:cache during:^{ [cache removeResourceForKey:@"k" type:HJResourceTypeImage]; }];
    XCTAssertFalse([cache.imageMemoryCache containsObjectForKey:@"k"]);
    XCTAssertNil([cache imageForKey:@"k"]);
}

- (void)testImageReadDoesNotPutTheOldImageBackAfterRemoveAll {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self holdAnImageReadOfKey:@"k" in:cache during:^{ [cache removeAllResourcesOfType:nil]; }];
    XCTAssertFalse([cache.imageMemoryCache containsObjectForKey:@"k"]);
    XCTAssertNil([cache imageForKey:@"k"]);
}

- (void)testImageReadDoesNotPutTheOldImageBackAfterAMove {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self holdAnImageReadOfKey:@"k" in:cache during:^{
        XCTAssertTrue([cache moveKey:@"k" fromType:HJResourceTypeImage toType:HJResourceTypeOther]);
    }];
    XCTAssertFalse([cache.imageMemoryCache containsObjectForKey:@"k"]);
    XCTAssertNil([cache imageForKey:@"k"]);
}

- (void)testImageReadWithNoWriteStillFillsMemory {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [self holdAnImageReadOfKey:@"k" in:cache during:^{}];
    XCTAssertTrue([cache.imageMemoryCache containsObjectForKey:@"k"]);
}

#pragma mark - Bounded decoding

- (void)testAsyncImageReadsDecodeOnABoundedNumberOfThreads {
    HJGatedResourceCache *cache = [[HJGatedResourceCache alloc] initWithPath:[self pathNamed:@"g"]];
    const int n = 48;
    NSData *png = [self imageDataOfType:@"public.png" size:CGSizeMake(8, 8)];
    for (int i = 0; i < n; i++) [self store:png key:@(i).stringValue type:HJResourceTypeImage mime:nil extended:nil in:cache];
    cache.decodeDelay = 20000;
    XCTestExpectation *got = [self expectationWithDescription:@"got"];
    got.expectedFulfillmentCount = n;
    for (int i = 0; i < n; i++) {
        [cache imageForKey:@(i).stringValue completion:^(UIImage *image) {
            XCTAssertNotNil(image);
            [got fulfill];
        }];
    }
    [self waitForExpectations:@[got] timeout:30];
    NSInteger cap = MAX(2, (NSInteger)NSProcessInfo.processInfo.activeProcessorCount);
    XCTAssertLessThanOrEqual(cache.maxConcurrentDecodes, cap);
}

#pragma mark - Concurrent reads of one key

- (void)testConcurrentAsyncImageReadsOfOneKeyDecodeOnce {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [cache.imageMemoryCache removeAllObjects];
    [cache arm];
    const int n = 6;
    XCTestExpectation *got = [self expectationWithDescription:@"got"];
    got.expectedFulfillmentCount = n;
    void (^check)(UIImage *) = ^(UIImage *image) {
        XCTAssertTrue([NSThread isMainThread]);
        XCTAssertNotNil(image);
        [got fulfill];
    };
    [cache imageForKey:@"k" completion:check];
    XCTAssertEqual(dispatch_semaphore_wait(cache.reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    for (int i = 1; i < n; i++) [cache imageForKey:@"k" completion:check];
    dispatch_semaphore_signal(cache.go);
    [self waitForExpectations:@[got] timeout:5];
    XCTAssertEqual(cache.decodes, 1);
}

- (void)testAnImageReadAskedAfterAWriteDoesNotShareAnEarlierRead {
    HJGatedResourceCache *cache = [self gatedCacheWithOldImageForKey:@"k"];
    [cache.imageMemoryCache removeAllObjects];
    [cache arm];
    XCTestExpectation *first = [self expectationWithDescription:@"first"];
    XCTestExpectation *second = [self expectationWithDescription:@"second"];
    [cache imageForKey:@"k" completion:^(UIImage *image) { [first fulfill]; }];
    XCTAssertEqual(dispatch_semaphore_wait(cache.reading, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [self store:[self imageDataOfType:@"public.png" size:CGSizeMake(9, 9)] key:@"k" type:HJResourceTypeImage mime:nil extended:nil in:cache];
    __block UIImage *later = nil;
    [cache imageForKey:@"k" completion:^(UIImage *image) { later = image; [second fulfill]; }];
    dispatch_semaphore_signal(cache.go);
    [self waitForExpectations:@[first, second] timeout:5];
    XCTAssertEqual(CGImageGetWidth(later.CGImage), (size_t)9);
}

#pragma mark - Image encoding is not on the queue of writes and removals

- (HJBlockingEncodeImage *)blockingImageWithSize:(CGSize)size {
    UIImage *source = [self noiseImageWithSize:size];
    HJBlockingEncodeImage *image = [[HJBlockingEncodeImage alloc] initWithCGImage:source.CGImage];
    image.encoding = dispatch_semaphore_create(0);
    image.gate = dispatch_semaphore_create(0);
    return image;
}

/// Runs `block` on another thread; YES if it returned within `timeout`.
- (BOOL)returnsWithin:(NSTimeInterval)timeout block:(dispatch_block_t)block {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ block(); dispatch_semaphore_signal(done); });
    return dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC))) == 0;
}

- (void)testARemovalDoesNotWaitForAnImageBeingEncoded {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    [self store:[self dataOfLength:100 seed:1] key:@"other" type:HJResourceTypeOther mime:nil extended:nil in:cache];
    HJBlockingEncodeImage *image = [self blockingImageWithSize:CGSizeMake(20, 20)];
    dispatch_semaphore_t release = image.gate;
    [cache setImage:image forKey:@"k"];
    XCTAssertEqual(dispatch_semaphore_wait(image.encoding, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    
    BOOL returned = [self returnsWithin:2 block:^{ [cache removeResourceForKey:@"other" type:nil]; }];
    dispatch_semaphore_signal(release);
    XCTAssertTrue(returned, @"a removal waits for the disk, not for an image being encoded");
    XCTAssertTrue([self waitUntil:^BOOL{ return [[cache diskCacheForType:HJResourceTypeImage] containsObjectForKey:@"k"]; } timeout:5]);
    XCTAssertFalse([cache containsResourceForKey:@"other" type:HJResourceTypeOther]);
}

- (void)testARemovalWinsOverAnImageStillEncoding {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJBlockingEncodeImage *image = [self blockingImageWithSize:CGSizeMake(20, 20)];
    dispatch_semaphore_t release = image.gate;
    [cache setImage:image forKey:@"k"];
    XCTAssertEqual(dispatch_semaphore_wait(image.encoding, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    __block atomic_bool returned = false;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        [cache removeResourceForKey:@"k" type:HJResourceTypeImage];
        atomic_store(&returned, true);
    });
    usleep(200000);
    dispatch_semaphore_signal(release);
    XCTAssertTrue([self waitUntil:^BOOL{ return atomic_load(&returned); } timeout:25]);
    [cache removeAllResourcesOfType:@"none"]; // after every queued write
    usleep(200000);
    [cache removeAllResourcesOfType:@"none"];
    XCTAssertFalse([[cache diskCacheForType:HJResourceTypeImage] containsObjectForKey:@"k"]);
    XCTAssertNil([cache imageForKey:@"k"]);
}

- (void)testALaterWriteWinsOverAnImageStillEncoding {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJBlockingEncodeImage *image = [self blockingImageWithSize:CGSizeMake(20, 20)];
    dispatch_semaphore_t release = image.gate;
    [cache setImage:image forKey:@"k"];
    XCTAssertEqual(dispatch_semaphore_wait(image.encoding, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    NSData *later = [self imageDataOfType:@"public.png" size:CGSizeMake(9, 9)];
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache setData:later forKey:@"k" type:HJResourceTypeImage mimeType:nil extendedData:nil completion:^(HJResourceType t, BOOL ok) { [stored fulfill]; }];
    usleep(200000);
    dispatch_semaphore_signal(release);
    [self waitForExpectations:@[stored] timeout:25];
    usleep(300000);
    [cache removeAllResourcesOfType:@"none"];
    XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeImage], later);
    [cache.imageMemoryCache removeAllObjects];
    XCTAssertEqual(CGImageGetWidth([cache imageForKey:@"k"].CGImage), (size_t)9);
}

- (void)testALaterImageWinsOverAnEarlierOneStillEncoding {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJBlockingEncodeImage *image = [self blockingImageWithSize:CGSizeMake(20, 20)];
    dispatch_semaphore_t release = image.gate;
    [cache setImage:image forKey:@"k"];
    XCTAssertEqual(dispatch_semaphore_wait(image.encoding, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    [cache setImage:[self noiseImageWithSize:CGSizeMake(7, 7)] forKey:@"k"];
    usleep(200000);
    dispatch_semaphore_signal(release);
    usleep(300000);
    [cache removeAllResourcesOfType:@"none"];
    [cache.imageMemoryCache removeAllObjects];
    XCTAssertEqual(CGImageGetWidth([cache imageForKey:@"k"].CGImage), (size_t)7);
}

- (void)testRemoveAllWinsOverAnImageStillEncoding {
    HJResourceCache *cache = [self cacheNamed:@"r"];
    HJBlockingEncodeImage *image = [self blockingImageWithSize:CGSizeMake(20, 20)];
    dispatch_semaphore_t release = image.gate;
    [cache setImage:image forKey:@"k"];
    XCTAssertEqual(dispatch_semaphore_wait(image.encoding, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), 0);
    __block atomic_bool returned = false;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{ [cache removeAllResourcesOfType:nil]; atomic_store(&returned, true); });
    usleep(200000);
    dispatch_semaphore_signal(release);
    XCTAssertTrue([self waitUntil:^BOOL{ return atomic_load(&returned); } timeout:25]);
    usleep(300000);
    [cache removeAllResourcesOfType:@"none"];
    XCTAssertFalse([[cache diskCacheForType:HJResourceTypeImage] containsObjectForKey:@"k"]);
}


#pragma mark - Write results

- (void)testSetImageReportsWhetherItWasStored {
    NSString *path = [self pathNamed:@"r"];
    HJResourceCache *cache = [self cacheNamed:@"r"];
    __block HJResourceType type = nil;
    __block BOOL ok = NO;
    XCTestExpectation *stored = [self expectationWithDescription:@"stored"];
    [cache setImage:[self noiseImageWithSize:CGSizeMake(200, 200)] forKey:@"k" completion:^(HJResourceType t, BOOL success) {
        XCTAssertTrue(NSThread.isMainThread);
        type = t; ok = success;
        [stored fulfill];
    }];
    [self waitForExpectations:@[stored] timeout:5];
    XCTAssertTrue(ok);
    XCTAssertEqualObjects(type, HJResourceTypeImage);
    NSData *first = [cache dataForKey:@"k" type:HJResourceTypeImage];
    XCTAssertNotNil(first);
    [cache diskCacheForType:HJResourceTypeImage].errorLogsEnabled = NO;

    XCTestExpectation *nilImage = [self expectationWithDescription:@"nil image"];
    UIImage *noImage = nil; // a nil image on purpose: the parameter is nonnull
    [cache setImage:noImage forKey:@"n" completion:^(HJResourceType t, BOOL success) {
        XCTAssertFalse(success);
        XCTAssertNil(t);
        [nilImage fulfill];
    }];
    [self waitForExpectations:@[nilImage] timeout:5];

    [self setTempDirectoriesUnder:path writable:NO];
    XCTestExpectation *failed = [self expectationWithDescription:@"failed"];
    [cache setImage:[self noiseImageWithSize:CGSizeMake(201, 201)] forKey:@"k" completion:^(HJResourceType t, BOOL success) {
        XCTAssertFalse(success);
        XCTAssertNil(t);
        [failed fulfill];
    }];
    [self waitForExpectations:@[failed] timeout:5];
    [self setTempDirectoriesUnder:path writable:YES];
    XCTAssertEqualObjects([cache dataForKey:@"k" type:HJResourceTypeImage], first, @"the old image is kept on disk");
}

@end
