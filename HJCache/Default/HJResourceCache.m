//
//  HJResourceCache.m
//  HJCache
//
//  Created by navy on 2026/12/8.
//

#import "HJResourceCache.h"
#import "HJDiskCache.h"
#import "HJMemoryCache.h"
#import <AVFoundation/AVFoundation.h>
#import <CommonCrypto/CommonCrypto.h>
#import <ImageIO/ImageIO.h>
#import <MobileCoreServices/MobileCoreServices.h>
#import <pthread/pthread.h>

HJResourceType const HJResourceTypeImage = @"image";
HJResourceType const HJResourceTypeVideo = @"video";
HJResourceType const HJResourceTypeAudio = @"audio";
HJResourceType const HJResourceTypeOther = @"other";

/// Bytes read from the start of a resource to recognize it.
static const NSUInteger kHJHeaderLength = 64;

#pragma mark - Shared helpers (implemented in HJImageCache.m / HJDiskCache.m)

extern void _HJImageCodecPrepare(void);
extern UIImage *_HJImageCodecDecode(NSData *data, CGFloat maxPixelSize);
extern NSData *_HJImageCodecEncode(UIImage *image, BOOL detectOpaque);
extern NSUInteger _HJImageCodecCost(UIImage *image);
@class _HJMemoryFillGuard;
/// Implemented in HJImageCache.m (see "Async reads of one key" there).
@interface _HJImageReadCoalescer : NSObject
- (void)readKey:(NSString *)key variant:(NSUInteger)variant guard:(_HJMemoryFillGuard *)guard
           read:(UIImage * _Nullable (^)(void))read completion:(void (^)(UIImage * _Nullable image))completion;
@end
/// Implemented in HJVideoCache.m (see "Asset to file" there).
extern void _HJVideoFileForAsset(AVAsset *asset, HJVideoAssetStorage storage,
                                 void (^handler)(NSString * _Nullable path, NSString * _Nullable ext, BOOL temporary));
/// Implemented in HJImageCache.m: the bounded queue decodes and encodes run on (see "Codec queue" there).
extern void _HJImageCodecAsync(dispatch_block_t block);

/// Implemented in HJImageCache.m (see "Memory fill after a disk read" there).
@interface _HJMemoryFillGuard : NSObject
- (uint64_t)snapshotForKey:(NSString *)key valid:(BOOL *)valid;
- (void)fillObject:(id)object forKey:(NSString *)key cost:(NSUInteger)cost snapshot:(uint64_t)snapshot
     inMemoryCache:(HJMemoryCache *)memoryCache;
- (void)beginWriteForKey:(NSString *)key;
- (void)endWriteForKey:(NSString *)key;
- (void)beginWriteAll;
- (void)endWriteAll;
@end

@interface HJDiskCache ()
/// See "Wrappers of one path" in HJDiskCache.m: 1 claimed, 0 already this format, -1 refused.
- (int)_claimFormat:(int)format fileNameBlock:(nullable NSString *(^)(NSString *key))fileNameBlock;
- (nullable HJKVStorageItem *)_itemForKey:(NSString *)key;
- (BOOL)_setValue:(NSData *)value filename:(nullable NSString *)filename extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
- (BOOL)_setFileAtPath:(NSString *)path moveFile:(BOOL)moveFile filename:(nullable NSString *)filename
          extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
- (nullable NSString *)_dataFilePathForKey:(NSString *)key;
- (unsigned long long)_storedSizeForKey:(NSString *)key;
- (nullable NSData *)_extendedDataForKey:(NSString *)key;
@end

#pragma mark - Signatures

static BOOL HJBytesEqual(const uint8_t *b, size_t n, size_t offset, const char *s) {
    size_t len = strlen(s);
    return n >= offset + len && memcmp(b + offset, s, len) == 0;
}

static BOOL HJBrandIn(const uint8_t *brand, const char *const *list) {
    for (int i = 0; list[i]; i++) {
        if (memcmp(brand, list[i], 4) == 0) return YES;
    }
    return NO;
}

/// ISO base media file (MP4, MOV, HEIF, AVIF, M4A ...): the brands tell images, audio and video apart.
static HJResourceType HJSniffISOBMFF(const uint8_t *b, size_t n, NSString **ext) {
    static const char *const imageBrands[] = {"heic", "heix", "heim", "heis", "hevc", "hevx", "hevm", "hevs",
                                              "mif1", "msf1", "avif", "avis", NULL};
    static const char *const audioBrands[] = {"M4A ", "M4B ", "M4P ", NULL};
    uint32_t boxSize = ((uint32_t)b[0] << 24) | ((uint32_t)b[1] << 16) | ((uint32_t)b[2] << 8) | b[3];
    size_t end = MIN((size_t)MAX(boxSize, 16u), n);
    const uint8_t *major = b + 8;

    // the major brand decides; otherwise the first compatible brand that is an image or audio brand
    const uint8_t *imageBrand = HJBrandIn(major, imageBrands) ? major : NULL;
    const uint8_t *audioBrand = HJBrandIn(major, audioBrands) ? major : NULL;
    BOOL majorIsVideo = HJBytesEqual(b, n, 8, "isom") || HJBytesEqual(b, n, 8, "mp41") || HJBytesEqual(b, n, 8, "mp42") ||
                        HJBytesEqual(b, n, 8, "avc1") || HJBytesEqual(b, n, 8, "qt  ") || HJBytesEqual(b, n, 8, "M4V ") ||
                        HJBytesEqual(b, n, 8, "3gp") || HJBytesEqual(b, n, 8, "3g2") || HJBytesEqual(b, n, 8, "dash") ||
                        HJBytesEqual(b, n, 8, "iso");
    if (!imageBrand && !audioBrand && !majorIsVideo) {
        for (size_t i = 16; i + 4 <= end; i += 4) {
            if (!imageBrand && HJBrandIn(b + i, imageBrands)) imageBrand = b + i;
            if (!audioBrand && HJBrandIn(b + i, audioBrands)) audioBrand = b + i;
        }
    }
    if (imageBrand) {
        *ext = (memcmp(imageBrand, "avi", 3) == 0) ? @"avif" : @"heic";
        return HJResourceTypeImage;
    }
    if (audioBrand) {
        *ext = @"m4a";
        return HJResourceTypeAudio;
    }
    if (HJBytesEqual(b, n, 8, "qt  ")) *ext = @"mov";
    else if (HJBytesEqual(b, n, 8, "M4V ")) *ext = @"m4v";
    else if (HJBytesEqual(b, n, 8, "3g2")) *ext = @"3g2";
    else if (HJBytesEqual(b, n, 8, "3gp")) *ext = @"3gp";
    else *ext = @"mp4";
    return HJResourceTypeVideo;
}

/// Recognizes a resource by its first bytes. Returns nil when no signature matches; `ext` is the usual
/// file name extension of the format (also set for a few formats stored as HJResourceTypeOther).
static HJResourceType HJSniff(NSData *header, NSString *__autoreleasing *ext) {
    NSString *__autoreleasing unused = nil;
    if (!ext) ext = &unused;
    *ext = nil;
    const uint8_t *b = header.bytes;
    size_t n = header.length;
    if (n < 2) return nil;

    if (n >= 3 && b[0] == 0xFF && b[1] == 0xD8 && b[2] == 0xFF) { *ext = @"jpg"; return HJResourceTypeImage; }
    if (n >= 8 && memcmp(b, "\x89PNG\r\n\x1a\n", 8) == 0) { *ext = @"png"; return HJResourceTypeImage; }
    if (HJBytesEqual(b, n, 0, "GIF87a") || HJBytesEqual(b, n, 0, "GIF89a")) { *ext = @"gif"; return HJResourceTypeImage; }
    if (HJBytesEqual(b, n, 0, "RIFF") && n >= 12) {
        if (HJBytesEqual(b, n, 8, "WEBP")) { *ext = @"webp"; return HJResourceTypeImage; }
        if (HJBytesEqual(b, n, 8, "WAVE")) { *ext = @"wav"; return HJResourceTypeAudio; }
        if (HJBytesEqual(b, n, 8, "AVI ")) { *ext = @"avi"; return HJResourceTypeVideo; }
        return nil;
    }
    if (n >= 16 && HJBytesEqual(b, n, 4, "ftyp")) return HJSniffISOBMFF(b, n, ext);
    if (n >= 4 && b[0] == 0x1A && b[1] == 0x45 && b[2] == 0xDF && b[3] == 0xA3) {
        NSRange webm = [header rangeOfData:[@"webm" dataUsingEncoding:NSASCIIStringEncoding] options:0 range:NSMakeRange(0, n)];
        *ext = webm.location != NSNotFound ? @"webm" : @"mkv";
        return HJResourceTypeVideo;
    }
    if (HJBytesEqual(b, n, 0, "fLaC")) { *ext = @"flac"; return HJResourceTypeAudio; }
    if (HJBytesEqual(b, n, 0, "OggS")) { *ext = @"ogg"; return HJResourceTypeAudio; }
    if (HJBytesEqual(b, n, 0, "ID3")) { *ext = @"mp3"; return HJResourceTypeAudio; }
    if (HJBytesEqual(b, n, 0, "#!AMR")) { *ext = @"amr"; return HJResourceTypeAudio; }
    if (b[0] == 0xFF && (b[1] & 0xF6) == 0xF0) { *ext = @"aac"; return HJResourceTypeAudio; } // ADTS
    if (b[0] == 0xFF && (b[1] & 0xE6) == 0xE2) { *ext = @"mp3"; return HJResourceTypeAudio; } // MPEG audio frame, layer III
    if (n >= 4 && (memcmp(b, "II*\0", 4) == 0 || memcmp(b, "MM\0*", 4) == 0)) { *ext = @"tiff"; return HJResourceTypeImage; }
    if (n >= 18 && b[0] == 'B' && b[1] == 'M') {
        uint32_t dib = (uint32_t)b[14] | ((uint32_t)b[15] << 8) | ((uint32_t)b[16] << 16) | ((uint32_t)b[17] << 24);
        if (dib == 12 || dib == 40 || dib == 52 || dib == 56 || dib == 108 || dib == 124) { *ext = @"bmp"; return HJResourceTypeImage; }
    }
    // not media, but a known extension helps whoever opens the file
    if (HJBytesEqual(b, n, 0, "%PDF-")) { *ext = @"pdf"; return nil; }
    if (n >= 4 && memcmp(b, "PK\x03\x04", 4) == 0) { *ext = @"zip"; return nil; }
    return nil;
}

static NSData *HJHeaderOfData(NSData *data) {
    if (data.length <= kHJHeaderLength) return data;
    return [data subdataWithRange:NSMakeRange(0, kHJHeaderLength)];
}

static NSData *HJHeaderOfFile(NSString *path) {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!handle) return nil;
    NSData *header = nil;
    @try {
        header = [handle readDataOfLength:kHJHeaderLength];
    } @catch (NSException *exception) {
        header = nil;
    }
    [handle closeFile];
    return header;
}

#pragma mark - Uniform type identifiers

// The values of kUTTypeImage, kUTTagClassMIMEType ... (the C API is used: UTType needs iOS 14)
static NSString *const HJUTIImage = @"public.image";
static NSString *const HJUTIMovie = @"public.movie";
static NSString *const HJUTIAudio = @"public.audio";
#define HJTagMIME CFSTR("public.mime-type")
#define HJTagExtension CFSTR("public.filename-extension")

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static NSString *HJUTIForTag(CFStringRef tagClass, NSString *tag) {
    if (tag.length == 0) return nil;
    if (CFEqual(tagClass, HJTagMIME)) {
        NSRange semicolon = [tag rangeOfString:@";"]; // "image/png; charset=..."
        if (semicolon.location != NSNotFound) tag = [tag substringToIndex:semicolon.location];
        tag = [[tag stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] lowercaseString];
    }
    CFStringRef uti = UTTypeCreatePreferredIdentifierForTag(tagClass, (__bridge CFStringRef)tag, NULL);
    NSString *result = (__bridge_transfer NSString *)uti;
    if ([result hasPrefix:@"dyn."]) return nil; // not a known type
    return result;
}

static BOOL HJUTIConforms(NSString *uti, NSString *to) {
    if (!uti || !to) return NO;
    return UTTypeConformsTo((__bridge CFStringRef)uti, (__bridge CFStringRef)to);
}

static NSString *HJExtensionForUTI(NSString *uti) {
    if (!uti) return nil;
    return (__bridge_transfer NSString *)UTTypeCopyPreferredTagWithClass((__bridge CFStringRef)uti, HJTagExtension);
}

#pragma clang diagnostic pop

#pragma mark - File names

static NSString *HJResourceSafeBaseName(NSString *key) {
    BOOL safe = key.length > 0 &&
                [key lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= 200 &&
                ![key hasPrefix:@"."] &&
                [key rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/\\:"]].location == NSNotFound;
    if (safe) return key;
    const char *str = key.UTF8String ?: "";
    unsigned char r[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(str, (CC_LONG)strlen(str), r);
    static const char table[] = "0123456789abcdef";
    char hex[CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        hex[i * 2] = table[r[i] >> 4];
        hex[i * 2 + 1] = table[r[i] & 0x0F];
    }
    return [[NSString alloc] initWithBytes:hex length:sizeof(hex) encoding:NSASCIIStringEncoding];
}

static NSString *HJResourceFileName(NSString *key, NSString *ext) {
    NSString *base = HJResourceSafeBaseName(key);
    BOOL usableExt = ext.length > 0 && ext.length <= 16 &&
                     [ext rangeOfCharacterFromSet:[NSCharacterSet alphanumericCharacterSet].invertedSet].location == NSNotFound;
    return usableExt ? [base stringByAppendingFormat:@".%@", ext.lowercaseString] : base;
}

#pragma mark - HJResourceBucketConfiguration

@implementation HJResourceBucketConfiguration

- (instancetype)init {
    self = [super init];
    if (self) {
        _storageType = HJKVStorageTypeMixed;
        _inlineThreshold = 20 * 1024;
        _countLimit = NSUIntegerMax;
        _costLimit = 100 * 1024 * 1024;
        _ageLimit = 7 * 24 * 60 * 60;
        _freeDiskSpaceLimit = 0; // per bucket: see the header
    }
    return self;
}

+ (instancetype)configurationWithDirectory:(NSString *)directory
                               storageType:(HJKVStorageType)storageType
                                 costLimit:(NSUInteger)costLimit
                                  ageLimit:(NSTimeInterval)ageLimit
                              contentTypes:(NSArray<NSString *> *)contentTypes {
    HJResourceBucketConfiguration *config = [self new];
    config.directoryName = directory;
    config.storageType = storageType;
    config.costLimit = costLimit;
    config.ageLimit = ageLimit;
    config.contentTypes = contentTypes;
    return config;
}

- (id)copyWithZone:(NSZone *)zone {
    HJResourceBucketConfiguration *copy = [[[self class] allocWithZone:zone] init];
    copy.directoryName = _directoryName;
    copy.storageType = _storageType;
    copy.inlineThreshold = _inlineThreshold;
    copy.countLimit = _countLimit;
    copy.costLimit = _costLimit;
    copy.ageLimit = _ageLimit;
    copy.freeDiskSpaceLimit = _freeDiskSpaceLimit;
    copy.contentTypes = _contentTypes;
    copy.headerMatcher = _headerMatcher;
    return copy;
}

- (BOOL)isValid {
    if (_directoryName.length == 0 || [_directoryName isEqualToString:@"."] || [_directoryName isEqualToString:@".."]) return NO;
    if ([_directoryName rangeOfString:@"/"].location != NSNotFound) return NO;
    return _storageType == HJKVStorageTypeFile || _storageType == HJKVStorageTypeMixed;
}

@end

#pragma mark - HJResourceCache

static const void *const kHJResourceQueueKey = &kHJResourceQueueKey;

@implementation HJResourceCache {
    pthread_mutex_t _lock;
    NSMutableArray<HJResourceType> *_types;                                         // registration order
    NSMutableDictionary<HJResourceType, HJResourceBucketConfiguration *> *_configs;
    NSMutableDictionary<HJResourceType, HJDiskCache *> *_disks;                     // opened buckets
    NSMutableSet<HJResourceType> *_refused;                                         // buckets whose directory another format holds
    BOOL _used;                                                                     // registration closed
    dispatch_queue_t _queue;                                                        // writes and removals, in order
    NSMutableDictionary<NSString *, id> *_encodingImages;                           // on `_queue`: see "Image encoding"
    _HJMemoryFillGuard *_fillGuard;                                                 // image memory fills after disk reads
    _HJImageReadCoalescer *_readCoalescer;                                          // async image reads of one key
}

#pragma mark Initializer

- (instancetype)init {
    NSString *path = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
    path = [[path stringByAppendingPathComponent:@"HJCache"] stringByAppendingPathComponent:@"Resource"];
    return [self initWithPath:path];
}

- (instancetype)initWithPath:(NSString *)path {
    if (path.length == 0) return nil;
    self = [super init];
    if (!self) return nil;
    _path = [path copy];
    pthread_mutex_init(&_lock, NULL);
    _types = [NSMutableArray new];
    _configs = [NSMutableDictionary new];
    _disks = [NSMutableDictionary new];
    _refused = [NSMutableSet new];
    _queue = dispatch_queue_create("com.hj.cache.resource", DISPATCH_QUEUE_SERIAL);
    _encodingImages = [NSMutableDictionary new];
    dispatch_queue_set_specific(_queue, kHJResourceQueueKey, (__bridge void *)self, NULL);

    const NSUInteger MB = 1024 * 1024;
    const NSTimeInterval day = 24 * 60 * 60;
    [self _addType:HJResourceTypeImage configuration:[HJResourceBucketConfiguration configurationWithDirectory:@"Images"
        storageType:HJKVStorageTypeMixed costLimit:300 * MB ageLimit:7 * day contentTypes:@[HJUTIImage]]];
    [self _addType:HJResourceTypeVideo configuration:[HJResourceBucketConfiguration configurationWithDirectory:@"Videos"
        storageType:HJKVStorageTypeFile costLimit:1024 * MB ageLimit:3 * day contentTypes:@[HJUTIMovie]]];
    [self _addType:HJResourceTypeAudio configuration:[HJResourceBucketConfiguration configurationWithDirectory:@"Audios"
        storageType:HJKVStorageTypeFile costLimit:200 * MB ageLimit:7 * day contentTypes:@[HJUTIAudio]]];
    [self _addType:HJResourceTypeOther configuration:[HJResourceBucketConfiguration configurationWithDirectory:@"Others"
        storageType:HJKVStorageTypeMixed costLimit:100 * MB ageLimit:7 * day contentTypes:nil]];

    HJMemoryCache *memory = [HJMemoryCache new];
    memory.name = [@"HJResourceCache-images-" stringByAppendingString:path.lastPathComponent];
    memory.shouldRemoveAllObjectsOnMemoryWarning = YES;
    memory.shouldRemoveAllObjectsWhenEnteringBackground = YES;
    memory.countLimit = NSUIntegerMax;
    memory.costLimit = (NSUInteger)MIN([NSProcessInfo processInfo].physicalMemory / 8, 256ULL * MB);
    memory.ageLimit = 12 * 60 * 60;
    _imageMemoryCache = memory;
    _fillGuard = [_HJMemoryFillGuard new];
    _readCoalescer = [_HJImageReadCoalescer new];
    _HJImageCodecPrepare();
    return self;
}

- (void)dealloc {
    pthread_mutex_destroy(&_lock);
}

- (void)_addType:(HJResourceType)type configuration:(HJResourceBucketConfiguration *)config {
    if (!_configs[type]) [_types addObject:type];
    _configs[type] = [config copy];
}

#pragma mark Types

- (BOOL)registerType:(HJResourceType)type configuration:(HJResourceBucketConfiguration *)configuration {
    if (type.length == 0 || ![configuration isValid]) return NO;
    pthread_mutex_lock(&_lock);
    BOOL ok = !_used;
    if (ok) {
        for (HJResourceType other in _types) {
            // two types in one directory would share one database
            if (![other isEqualToString:type] &&
                [_configs[other].directoryName caseInsensitiveCompare:configuration.directoryName] == NSOrderedSame) {
                ok = NO;
                break;
            }
        }
    }
    if (ok) [self _addType:type configuration:configuration];
    pthread_mutex_unlock(&_lock);
    return ok;
}

- (HJResourceBucketConfiguration *)configurationForType:(HJResourceType)type {
    if (!type) return nil;
    pthread_mutex_lock(&_lock);
    HJResourceBucketConfiguration *config = [_configs[type] copy];
    pthread_mutex_unlock(&_lock);
    return config;
}

- (HJDiskCache *)diskCacheForType:(HJResourceType)type {
    return [self _diskForType:type create:YES];
}

/// The disk cache of a bucket, opened on first use. `create` NO: nil when the bucket's directory does not exist
/// (a read never creates an empty database).
- (HJDiskCache *)_diskForType:(HJResourceType)type create:(BOOL)create {
    if (!type) return nil;
    pthread_mutex_lock(&_lock);
    _used = YES;
    HJDiskCache *disk = _disks[type];
    HJResourceBucketConfiguration *config = (disk || [_refused containsObject:type]) ? nil : _configs[type];
    if (config) {
        NSString *directory = [_path stringByAppendingPathComponent:config.directoryName];
        if (create || [[NSFileManager defaultManager] fileExistsAtPath:directory]) {
            disk = [[HJDiskCache alloc] initWithPath:directory storageType:config.storageType inlineThreshold:config.inlineThreshold];
            // raw data; refused when the directory holds HJCommonCache's archived objects (see HJDiskCache.m)
            int claim = disk ? [disk _claimFormat:2 fileNameBlock:^NSString *(NSString *key) { return HJResourceSafeBaseName(key); }] : -1;
            if (claim < 0) {
                if (disk) [_refused addObject:type]; // logged once by HJDiskCache
                disk = nil;
            } else if (claim == 0) {
                // Another HJResourceCache (or a raw cache) of this path opened it first: its limits are kept, one
                // shared instance cannot have two sets of limits.
                if (disk.countLimit != config.countLimit || disk.costLimit != config.costLimit ||
                    disk.ageLimit != config.ageLimit || disk.freeDiskSpaceLimit != config.freeDiskSpaceLimit) {
                    NSLog(@"HJResourceCache: the bucket %@ is already open with other limits; they are kept. "
                          "Use one HJResourceCache per path.", directory);
                }
                _disks[type] = disk;
            } else {
                disk.name = [NSString stringWithFormat:@"HJResourceCache-%@", type];
                disk.countLimit = config.countLimit;
                disk.costLimit = config.costLimit;
                disk.ageLimit = config.ageLimit;
                disk.freeDiskSpaceLimit = config.freeDiskSpaceLimit;
                _disks[type] = disk;
            }
        }
    }
    pthread_mutex_unlock(&_lock);
    return disk;
}

- (NSArray<HJResourceType> *)_typesInMatchingOrder {
    pthread_mutex_lock(&_lock);
    NSMutableArray *custom = [NSMutableArray new];
    NSMutableArray *builtIn = [NSMutableArray new];
    for (HJResourceType type in _types) {
        BOOL isBuiltIn = [type isEqualToString:HJResourceTypeImage] || [type isEqualToString:HJResourceTypeVideo] ||
                         [type isEqualToString:HJResourceTypeAudio] || [type isEqualToString:HJResourceTypeOther];
        [(isBuiltIn ? builtIn : custom) addObject:type];
    }
    pthread_mutex_unlock(&_lock);
    // registered types are more specific than the built-in ones
    return [custom arrayByAddingObjectsFromArray:builtIn];
}

- (NSArray<HJResourceType> *)_allTypes {
    pthread_mutex_lock(&_lock);
    NSArray *types = [_types copy];
    pthread_mutex_unlock(&_lock);
    return types;
}

- (BOOL)_hasType:(HJResourceType)type {
    if (!type) return NO;
    pthread_mutex_lock(&_lock);
    BOOL has = _configs[type] != nil;
    pthread_mutex_unlock(&_lock);
    return has;
}

#pragma mark Recognition

+ (HJResourceType)resourceTypeForData:(NSData *)data {
    if (data.length == 0) return nil;
    return HJSniff(HJHeaderOfData(data), NULL);
}

+ (HJResourceType)resourceTypeForFileAtPath:(NSString *)path {
    if (path.length == 0) return nil;
    HJResourceType type = HJSniff(HJHeaderOfFile(path), NULL);
    if (type) return type;
    NSString *uti = HJUTIForTag(HJTagExtension, path.pathExtension);
    if (HJUTIConforms(uti, HJUTIImage)) return HJResourceTypeImage;
    if (HJUTIConforms(uti, HJUTIMovie)) return HJResourceTypeVideo;
    if (HJUTIConforms(uti, HJUTIAudio)) return HJResourceTypeAudio;
    return nil;
}

- (HJResourceType)resourceTypeForData:(NSData *)data mimeType:(NSString *)mimeType {
    return [self _resolveType:nil header:HJHeaderOfData(data) data:data mimeType:mimeType fileExtension:nil ext:NULL];
}

- (HJResourceType)resourceTypeForFileAtPath:(NSString *)path mimeType:(NSString *)mimeType {
    return [self _resolveType:nil header:HJHeaderOfFile(path) data:nil mimeType:mimeType fileExtension:path.pathExtension ext:NULL];
}

/// The bucket of a resource, and the extension of its file name:
/// explicit type > registered header matchers > signatures > MIME type > file extension > ImageIO > Other.
/// Returns nil only for an explicit type that is not registered.
- (HJResourceType)_resolveType:(HJResourceType)explicitType
                        header:(NSData *)header
                          data:(NSData *)data
                      mimeType:(NSString *)mimeType
                 fileExtension:(NSString *)fileExtension
                           ext:(NSString **)extOut {
    NSString *sniffedExt = nil;
    HJResourceType sniffed = header.length ? HJSniff(header, &sniffedExt) : nil;
    NSString *mimeUTI = HJUTIForTag(HJTagMIME, mimeType);
    NSString *extUTI = HJUTIForTag(HJTagExtension, fileExtension);
    NSString *ext = sniffedExt ?: (HJExtensionForUTI(mimeUTI) ?: (fileExtension.length ? fileExtension : HJExtensionForUTI(extUTI)));
    if (extOut) *extOut = ext;

    if (explicitType) return [self _hasType:explicitType] ? explicitType : nil;

    NSArray<HJResourceType> *types = [self _typesInMatchingOrder];
    NSMutableDictionary<HJResourceType, HJResourceBucketConfiguration *> *configs = [NSMutableDictionary new];
    for (HJResourceType type in types) {
        HJResourceBucketConfiguration *config = [self configurationForType:type];
        if (config) configs[type] = config;
    }

    if (header.length) {
        for (HJResourceType type in types) {
            BOOL (^matcher)(NSData *) = configs[type].headerMatcher;
            if (matcher && matcher(header)) return type;
        }
    }
    if (sniffed && configs[sniffed]) return sniffed;
    for (NSString *uti in @[mimeUTI ?: @"", extUTI ?: @""]) {
        if (uti.length == 0) continue;
        for (HJResourceType type in types) {
            for (NSString *contentType in configs[type].contentTypes) {
                if (HJUTIConforms(uti, contentType)) return type;
            }
        }
    }
    if (data.length && configs[HJResourceTypeImage]) {
        // a format without a signature here that ImageIO still reads (e.g. ICO, raw formats)
        CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (source) {
            NSString *uti = (__bridge NSString *)CGImageSourceGetType(source);
            BOOL isImage = uti && CGImageSourceGetCount(source) > 0 && HJUTIConforms(uti, HJUTIImage);
            if (isImage && extOut && !*extOut) *extOut = HJExtensionForUTI(uti);
            CFRelease(source);
            if (isImage) return HJResourceTypeImage;
        }
    }
    return configs[HJResourceTypeOther] ? HJResourceTypeOther : nil;
}

#pragma mark Queue

- (void)_sync:(dispatch_block_t)block {
    if (dispatch_get_specific(kHJResourceQueueKey) == (__bridge void *)self) block();
    else dispatch_sync(_queue, block);
}

static void HJComplete(void (^completion)(HJResourceType, BOOL), HJResourceType type, BOOL ok) {
    if (!completion) return;
    dispatch_async(dispatch_get_main_queue(), ^{ completion(ok ? type : nil, ok); });
}

#pragma mark Write

- (void)setData:(NSData *)data forKey:(NSString *)key type:(HJResourceType)type mimeType:(NSString *)mimeType
   extendedData:(NSData *)extendedData completion:(void (^)(HJResourceType, BOOL))completion {
    if (!key || data.length == 0) { HJComplete(completion, nil, NO); return; }
    NSData *value = [data copy];
    __weak typeof(self) _self = self;
    dispatch_async(_queue, ^{
        __strong typeof(_self) self = _self;
        if (!self) { HJComplete(completion, nil, NO); return; }
        NSString *ext = nil;
        HJResourceType stored = [self _resolveType:type header:HJHeaderOfData(value) data:value mimeType:mimeType fileExtension:nil ext:&ext];
        BOOL ok = [self _storeValue:value filePath:nil moveFile:NO forKey:key type:stored ext:ext extendedData:extendedData];
        HJComplete(completion, stored, ok);
    });
}

- (void)setFileAtPath:(NSString *)path forKey:(NSString *)key type:(HJResourceType)type
         extendedData:(NSData *)extendedData completion:(void (^)(HJResourceType, BOOL))completion {
    if (!key || path.length == 0) { HJComplete(completion, nil, NO); return; }
    NSString *source = [path copy];
    __weak typeof(self) _self = self;
    dispatch_async(_queue, ^{
        __strong typeof(_self) self = _self;
        if (!self) { HJComplete(completion, nil, NO); return; }
        NSData *header = HJHeaderOfFile(source);
        if (!header) { HJComplete(completion, nil, NO); return; } // missing or unreadable
        NSString *ext = nil;
        HJResourceType stored = [self _resolveType:type header:header data:nil mimeType:nil fileExtension:source.pathExtension ext:&ext];
        BOOL ok = [self _storeValue:nil filePath:source moveFile:NO forKey:key type:stored ext:ext extendedData:extendedData];
        HJComplete(completion, stored, ok);
    });
}

/*
 Image encoding
 --------------
 `setImage:` encodes on the codec queue (see HJImageCache.m), not on `_queue`: a removal or a write asked meanwhile
 (`_sync` from the main thread included) waits for the disk only, not for the encodes queued before it. The order of
 the writes and removals of a key is kept by a turn taken on `_queue` in call order: the set puts a token for the
 key in `_encodingImages` there, every later change of the image of the key (a write, a removal, removeAll) takes it
 out when it runs there, and the encoded data is written, on `_queue`, only if its token is still in place. A later
 change therefore wins whether it runs before or after the encode ends; an earlier one has run before the token.
 */
- (void)_invalidateEncodingImageForKey:(NSString *)key {
    if (key) [_encodingImages removeObjectForKey:key];
    else [_encodingImages removeAllObjects];
}

- (void)setImage:(UIImage *)image forKey:(NSString *)key {
    [self setImage:image forKey:key completion:nil];
}

- (void)setImage:(UIImage *)image forKey:(NSString *)key completion:(void (^)(HJResourceType, BOOL))completion {
    if (!key || !image) { HJComplete(completion, nil, NO); return; }
    key = [key copy];
    // in memory at once (a get right after must hit), on disk later; an image read meanwhile does not fill memory
    _HJMemoryFillGuard *guard = _fillGuard;
    NSUInteger cost = _HJImageCodecCost(image);
    [guard beginWriteForKey:key];
    [_imageMemoryCache setObject:image forKey:key withCost:cost];
    id token = [NSObject new];
    BOOL detectOpaque = self.detectsOpaqueImages;
    __weak typeof(self) _self = self;
    dispatch_async(_queue, ^{ // the turn
        __strong typeof(_self) self = _self;
        if (!self) { [guard endWriteForKey:key]; HJComplete(completion, nil, NO); return; }
        self->_encodingImages[key] = token;
        _HJImageCodecAsync(^{
            NSData *data = _HJImageCodecEncode(image, detectOpaque);
            dispatch_async(self->_queue, ^{
                // YES unless the write ran and failed, or the image cannot be encoded: a write skipped because a
                // later change of the key replaced it is not a failure
                BOOL ok = data.length > 0;
                if (self->_encodingImages[key] == token) {
                    [self->_encodingImages removeObjectForKey:key];
                    if (data.length > 0) {
                        NSString *ext = nil;
                        HJSniff(HJHeaderOfData(data), &ext);
                        HJDiskCache *disk = [self _diskForType:HJResourceTypeImage create:YES];
                        // not `_storeValue:`: the memory cache already holds this very image
                        ok = [disk _setValue:data filename:HJResourceFileName(key, ext) extendedData:nil forKey:key];
                    }
                }
                [guard endWriteForKey:key];
                HJComplete(completion, HJResourceTypeImage, ok);
            });
        });
    });
}

- (void)setAsset:(PHAsset *)asset forKey:(NSString *)key extendedData:(NSData *)extendedData
      completion:(void (^)(HJResourceType, BOOL))completion {
    if (!key || !asset) { HJComplete(completion, nil, NO); return; }
    __weak typeof(self) _self = self;
    if (asset.mediaType == PHAssetMediaTypeImage) {
        PHImageRequestOptions *options = [PHImageRequestOptions new];
        options.networkAccessAllowed = YES;
        options.version = PHImageRequestOptionsVersionCurrent;
        void (^handler)(NSData *, NSString *) = ^(NSData *data, NSString *uti) {
            __strong typeof(_self) self = _self;
            if (!self || data.length == 0) { HJComplete(completion, nil, NO); return; }
            dispatch_async(self->_queue, ^{
                NSString *ext = nil;
                HJSniff(HJHeaderOfData(data), &ext);
                if (!ext) ext = HJExtensionForUTI(uti);
                BOOL ok = [self _storeValue:data filePath:nil moveFile:NO forKey:key type:HJResourceTypeImage ext:ext extendedData:extendedData];
                HJComplete(completion, HJResourceTypeImage, ok);
            });
        };
        if (@available(iOS 13, *)) {
            [[PHImageManager defaultManager] requestImageDataAndOrientationForAsset:asset options:options
                resultHandler:^(NSData *data, NSString *uti, CGImagePropertyOrientation orientation, NSDictionary *info) {
                handler(data, uti);
            }];
        } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            [[PHImageManager defaultManager] requestImageDataForAsset:asset options:options
                resultHandler:^(NSData *data, NSString *uti, UIImageOrientation orientation, NSDictionary *info) {
                handler(data, uti);
            }];
#pragma clang diagnostic pop
        }
        return;
    }
    if (asset.mediaType == PHAssetMediaTypeVideo) {
        [self _exportVideo:asset handler:^(NSString *exportedPath, NSString *exportedExt, BOOL temporary, NSURL *originalURL) {
            __strong typeof(_self) self = _self;
            if (!self) {
                if (exportedPath && temporary) [[NSFileManager defaultManager] removeItemAtPath:exportedPath error:NULL];
                HJComplete(completion, nil, NO);
                return;
            }
            dispatch_async(self->_queue, ^{
                BOOL ok = NO;
                if (exportedPath) {
                    // the extension of the file's container (mp4, mov...), not a fixed one
                    ok = [self _storeValue:nil filePath:exportedPath moveFile:temporary forKey:key type:HJResourceTypeVideo ext:exportedExt extendedData:extendedData];
                    if (temporary) [[NSFileManager defaultManager] removeItemAtPath:exportedPath error:NULL]; // when it could not be moved
                } else if (originalURL) {
                    ok = [self _storeValue:nil filePath:originalURL.path moveFile:NO forKey:key type:HJResourceTypeVideo
                                       ext:originalURL.pathExtension extendedData:extendedData];
                }
                HJComplete(completion, HJResourceTypeVideo, ok);
            });
        }];
        return;
    }
    HJComplete(completion, nil, NO);
}

/// Runs on `_queue`. Exactly one of `value`, `filePath`.
- (BOOL)_storeValue:(NSData *)value filePath:(NSString *)filePath moveFile:(BOOL)moveFile forKey:(NSString *)key
               type:(HJResourceType)type ext:(NSString *)ext extendedData:(NSData *)extendedData {
    if (!type) return NO;
    HJDiskCache *disk = [self _diskForType:type create:YES];
    if (!disk) return NO;
    BOOL isImage = [type isEqualToString:HJResourceTypeImage];
    if (isImage) {
        [self _invalidateEncodingImageForKey:key]; // an earlier setImage: still encoding does not land after this
        // an image read overlapping the write does not put the previous image back in memory
        [_fillGuard beginWriteForKey:key];
        [_imageMemoryCache removeObjectForKey:key];
    }
    NSString *filename = HJResourceFileName(key, ext);
    BOOL ok = value ? [disk _setValue:value filename:filename extendedData:extendedData forKey:key]
                    : [disk _setFileAtPath:filePath moveFile:moveFile filename:filename extendedData:extendedData forKey:key];
    if (isImage) [_fillGuard endWriteForKey:key];
    return ok;
}

/// The file of the video per `videoAssetStorage` (see "Asset to file" in HJVideoCache.m); the asset's original file
/// URL too, used when that gave nothing.
- (void)_exportVideo:(PHAsset *)asset handler:(void (^)(NSString *path, NSString *ext, BOOL temporary, NSURL *originalURL))handler {
    PHVideoRequestOptions *options = [PHVideoRequestOptions new];
    options.networkAccessAllowed = YES;
    HJVideoAssetStorage storage = self.videoAssetStorage;
    [[PHImageManager defaultManager] requestAVAssetForVideo:asset options:options
        resultHandler:^(AVAsset *avAsset, AVAudioMix *audioMix, NSDictionary *info) {
        NSURL *originalURL = nil;
        if ([avAsset isKindOfClass:[AVURLAsset class]] && ((AVURLAsset *)avAsset).URL.isFileURL) {
            originalURL = ((AVURLAsset *)avAsset).URL;
        }
        _HJVideoFileForAsset(avAsset, storage, ^(NSString *path, NSString *ext, BOOL temporary) {
            handler(path, ext, temporary, originalURL);
        });
    }];
}

#pragma mark Read

- (NSArray<HJResourceType> *)typesForKey:(NSString *)key {
    if (!key) return @[];
    NSMutableArray *found = [NSMutableArray new];
    for (HJResourceType type in [self _allTypes]) {
        if ([[self _diskForType:type create:NO] containsObjectForKey:key]) [found addObject:type];
    }
    return found;
}

- (BOOL)containsResourceForKey:(NSString *)key type:(HJResourceType)type {
    if (!key) return NO;
    if ([type isEqualToString:HJResourceTypeImage] && [_imageMemoryCache containsObjectForKey:key]) return YES;
    return [[self _diskForType:type create:NO] containsObjectForKey:key];
}

- (UIImage *)imageForKey:(NSString *)key {
    if (!key) return nil;
    UIImage *image = [_imageMemoryCache objectForKey:key];
    if (image) return image;
    // snapshot before the disk read: no fill if a write of the key overlapped the read (see HJImageCache.m)
    BOOL valid = NO;
    uint64_t snapshot = [_fillGuard snapshotForKey:key valid:&valid];
    NSData *data = [[self _diskForType:HJResourceTypeImage create:NO] _itemForKey:key].value;
    image = _HJImageCodecDecode(data, self.maxPixelSize);
    if (image && valid) {
        [_fillGuard fillObject:image forKey:key cost:_HJImageCodecCost(image) snapshot:snapshot inMemoryCache:_imageMemoryCache];
    }
    return image;
}

- (void)imageForKey:(NSString *)key completion:(void (^)(UIImage *))completion {
    if (!completion) return;
    if (!key) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return;
    }
    [_readCoalescer readKey:key variant:0 guard:_fillGuard read:^UIImage *{
        return [self imageForKey:key];
    } completion:completion];
}

- (NSData *)dataForKey:(NSString *)key type:(HJResourceType)type {
    if (!key) return nil;
    return [[self _diskForType:type create:NO] _itemForKey:key].value;
}

- (NSURL *)fileURLForKey:(NSString *)key type:(HJResourceType)type {
    if (!key) return nil;
    NSString *path = [[self _diskForType:type create:NO] _dataFilePathForKey:key];
    return path ? [NSURL fileURLWithPath:path] : nil;
}

- (NSData *)extendedDataForKey:(NSString *)key type:(HJResourceType)type {
    if (!key) return nil;
    return [[self _diskForType:type create:NO] _extendedDataForKey:key];
}

- (unsigned long long)sizeForKey:(NSString *)key type:(HJResourceType)type {
    if (!key) return 0;
    return [[self _diskForType:type create:NO] _storedSizeForKey:key];
}

#pragma mark Maintenance

- (BOOL)moveKey:(NSString *)key fromType:(HJResourceType)fromType toType:(HJResourceType)toType {
    if (!key || !fromType || !toType || [fromType isEqualToString:toType] || ![self _hasType:toType]) return NO;
    __block BOOL ok = NO;
    [self _sync:^{
        HJDiskCache *from = [self _diskForType:fromType create:NO];
        if (![from containsObjectForKey:key]) return;
        NSData *extendedData = [from _extendedDataForKey:key];
        NSString *path = [from _dataFilePathForKey:key];
        if (path) {
            // a copy (clone) of the file: the source entry still owns it until it is removed below
            ok = [self _storeValue:nil filePath:path moveFile:NO forKey:key type:toType ext:path.pathExtension extendedData:extendedData];
        } else {
            NSData *value = [from _itemForKey:key].value;
            NSString *ext = nil;
            HJSniff(HJHeaderOfData(value), &ext);
            if (value.length) ok = [self _storeValue:value filePath:nil moveFile:NO forKey:key type:toType ext:ext extendedData:extendedData];
        }
        if (ok) {
            BOOL fromImage = [fromType isEqualToString:HJResourceTypeImage];
            if (fromImage) {
                [self _invalidateEncodingImageForKey:key];
                [self->_fillGuard beginWriteForKey:key];
            }
            [from removeObjectForKey:key];
            if (fromImage) {
                [self->_imageMemoryCache removeObjectForKey:key];
                [self->_fillGuard endWriteForKey:key];
            }
        }
    }];
    return ok;
}

- (void)removeResourceForKey:(NSString *)key type:(HJResourceType)type {
    if (!key) return;
    NSArray *types = type ? @[type] : [self _allTypes];
    [self _sync:^{
        for (HJResourceType t in types) {
            BOOL image = [t isEqualToString:HJResourceTypeImage];
            if (image) {
                [self _invalidateEncodingImageForKey:key];
                [self->_fillGuard beginWriteForKey:key];
                [self->_imageMemoryCache removeObjectForKey:key];
            }
            [[self _diskForType:t create:NO] removeObjectForKey:key];
            if (image) [self->_fillGuard endWriteForKey:key];
        }
    }];
}

- (void)removeAllResourcesOfType:(HJResourceType)type {
    NSArray *types = type ? @[type] : [self _allTypes];
    [self _sync:^{
        for (HJResourceType t in types) {
            BOOL image = [t isEqualToString:HJResourceTypeImage];
            if (image) {
                [self _invalidateEncodingImageForKey:nil];
                [self->_fillGuard beginWriteAll];
                [self->_imageMemoryCache removeAllObjects];
            }
            [[self _diskForType:t create:NO] removeAllObjects];
            if (image) [self->_fillGuard endWriteAll];
        }
    }];
}

- (unsigned long long)totalCostOfType:(HJResourceType)type {
    NSArray *types = type ? @[type] : [self _allTypes];
    unsigned long long total = 0;
    for (HJResourceType t in types) {
        NSInteger cost = [[self _diskForType:t create:NO] totalCost];
        if (cost > 0) total += (unsigned long long)cost;
    }
    return total;
}

@end
