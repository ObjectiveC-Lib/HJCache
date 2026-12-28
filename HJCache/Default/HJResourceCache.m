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
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <pthread/pthread.h>
#import <sys/stat.h>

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
- (instancetype)initWithMemoryCache:(HJMemoryCache *)memoryCache;
- (void)followChanges:(nullable id)changes;
- (uint64_t)snapshotForKey:(NSString *)key valid:(BOOL *)valid;
- (void)fillObject:(id)object forKey:(NSString *)key cost:(NSUInteger)cost snapshot:(uint64_t)snapshot;
- (void)beginWriteForKey:(NSString *)key;
- (void)endWriteForKey:(NSString *)key;
- (void)beginWriteAll;
- (void)endWriteAll;
@end

@interface HJMemoryCache ()
/// See HJMemoryCache+Private.h.
- (void)_setObject:(nullable id)object forKey:(id)key cost:(NSUInteger)cost writeToken:(nullable NSObject *)token
      releaseAfter:(dispatch_block_t _Nullable __strong * _Nullable)release;
- (nullable dispatch_block_t)_detachAllForRelease;
- (void)_removeAllObjectsExceptForKeys:(NSArray *)keys releaseAfter:(dispatch_block_t _Nullable __strong * _Nullable)release;
@end

@interface HJDiskCache ()
/// See "Wrappers of one path" in HJDiskCache.m: 1 claimed, 0 already this format, -1 refused.
- (int)_claimFormat:(int)format fileNameBlock:(nullable NSString *(^)(NSString *key))fileNameBlock;
- (nullable HJKVStorageItem *)_itemForKey:(NSString *)key;
/// Implemented in HJDiskCache.m: for HJMemoryCache's _followChanges:.
- (nullable id)_keyChanges;
- (BOOL)_setValue:(NSData *)value filename:(nullable NSString *)filename extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
- (BOOL)_setFileAtPath:(NSString *)path moveFile:(BOOL)moveFile filename:(nullable NSString *)filename
          extendedData:(nullable NSData *)extendedData forKey:(NSString *)key;
- (nullable NSString *)_dataFilePathForKey:(NSString *)key;
- (unsigned long long)_storedSizeForKey:(NSString *)key;
- (nullable NSData *)_extendedDataForKey:(NSString *)key;
- (BOOL)_takeItemForKey:(NSString *)key copy:(BOOL (^)(HJKVStorageItem *item, NSString * _Nullable path))copy;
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

static NSString *const HJUTIImage = @"public.image";
static NSString *const HJUTIMovie = @"public.movie";
static NSString *const HJUTIAudio = @"public.audio";

/// `tagClass`: UTTagClassMIMEType or UTTagClassFilenameExtension.
static NSString *HJUTIForTag(NSString *tagClass, NSString *tag) {
    if (tag.length == 0) return nil;
    if ([tagClass isEqualToString:UTTagClassMIMEType]) {
        NSRange semicolon = [tag rangeOfString:@";"]; // "image/png; charset=..."
        if (semicolon.location != NSNotFound) tag = [tag substringToIndex:semicolon.location];
        tag = [[tag stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] lowercaseString];
        if (tag.length == 0) return nil;
    }
    UTType *type = [UTType typeWithTag:tag tagClass:tagClass conformingToType:nil];
    return type.isDynamic ? nil : type.identifier; // dynamic: not a known type
}

static BOOL HJUTIConforms(NSString *uti, NSString *to) {
    if (!uti || !to) return NO;
    if ([uti caseInsensitiveCompare:to] == NSOrderedSame) return YES; // also one the system does not know
    UTType *type = [UTType typeWithIdentifier:uti], *other = [UTType typeWithIdentifier:to];
    return type && other && [type conformsToType:other];
}

static NSString *HJExtensionForUTI(NSString *uti) {
    return uti ? [UTType typeWithIdentifier:uti].preferredFilenameExtension : nil;
}

#pragma mark - File names

extern NSString *_HJCacheSafeBaseName(NSString *key); // HJImageCache.m

static NSString *HJResourceFileName(NSString *key, NSString *ext) {
    NSString *base = _HJCacheSafeBaseName(key);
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
    copy.contentTypes = _contentTypes ? [[NSArray alloc] initWithArray:_contentTypes copyItems:YES] : nil;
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

/// A write that changes the disk later (see "Pending writes").
@interface _HJPendingWrite : NSObject {
@public
    uint64_t sequence; // its place among the calls (see "Order of the calls")
}
@end
@implementation _HJPendingWrite
@end

static const void *const kHJResourceQueueKey = &kHJResourceQueueKey;

@implementation HJResourceCache {
    pthread_mutex_t _lock;
    BOOL _lockInitialized;
    NSMutableArray<HJResourceType> *_types;                                         // registration order
    NSMutableDictionary<HJResourceType, HJResourceBucketConfiguration *> *_configs;
    NSMutableDictionary<HJResourceType, HJDiskCache *> *_disks;                     // opened buckets
    NSMutableSet<HJResourceType> *_refused;                                         // buckets whose directory another format holds
    atomic_bool _used;                                                              // registration closed (see `_closeRegistration`)
    dispatch_queue_t _queue;                                                        // writes and removals, in order
    NSMutableDictionary<HJResourceType, NSMutableDictionary<NSString *, NSMutableArray<_HJPendingWrite *> *> *> *_pendingWrites; // on `_queue`: see "Pending writes"
    os_unfair_lock _orderLock;                                                      // see "Order of the calls"
    uint64_t _sequence;
    uint64_t _turn;                                                                 // on `_queue`: sequence of the last write that had its turn
    NSMutableDictionary<NSString *, NSNumber *> *_imagesInMemory;                   // key -> sequence of its last setImage:, until that ended
    _HJMemoryFillGuard *_fillGuard;                                                 // image memory fills after disk reads
    _HJImageReadCoalescer *_readCoalescer;                                          // async image reads of one key
}

#pragma mark Initializer

- (instancetype)init {
    NSString *path = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES) firstObject];
    path = [[path stringByAppendingPathComponent:@"HJCache"] stringByAppendingPathComponent:@"Resource"];
    return [self initWithPath:path];
}

// Both initializers are designated, and none calls the other: a Swift subclass that overrides only the older one has a
// stub for the other that traps.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-designated-initializers"
- (instancetype)initWithPath:(NSString *)path {
    return [self _initWithPath:path multiProcess:NO];
}

- (instancetype)initWithPath:(NSString *)path multiProcess:(BOOL)multiProcess {
    return [self _initWithPath:path multiProcess:multiProcess];
}

- (instancetype)_initWithPath:(NSString *)path multiProcess:(BOOL)multiProcess {
    if (path.length == 0) return nil;
    self = [super init];
    if (!self) return nil;
    _multiProcess = multiProcess;
    _path = [path copy];
    _lockInitialized = (pthread_mutex_init(&_lock, NULL) == 0);
    _types = [NSMutableArray new];
    _configs = [NSMutableDictionary new];
    _disks = [NSMutableDictionary new];
    _refused = [NSMutableSet new];
    _queue = dispatch_queue_create("com.hj.cache.resource", DISPATCH_QUEUE_SERIAL);
    _pendingWrites = [NSMutableDictionary new];
    _orderLock = OS_UNFAIR_LOCK_INIT;
    _imagesInMemory = [NSMutableDictionary new];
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
    _fillGuard = [[_HJMemoryFillGuard alloc] initWithMemoryCache:memory];
    // The bucket is opened later, and may be shared with other processes without `multiProcess` too (another cache of this
    // process has it open so). To follow the changes only from then on would empty the memory, with images just set.
    [_fillGuard followChanges:nil];
    _readCoalescer = [_HJImageReadCoalescer new];
    _HJImageCodecPrepare();
    return self;
}
#pragma clang diagnostic pop

- (void)dealloc {
    if (_lockInitialized) pthread_mutex_destroy(&_lock);
}

- (void)_addType:(HJResourceType)type configuration:(HJResourceBucketConfiguration *)config {
    if (!_configs[type]) [_types addObject:type];
    _configs[type] = [config copy];
}

#pragma mark Types

- (BOOL)registerType:(HJResourceType)type configuration:(HJResourceBucketConfiguration *)configuration {
    if (type.length == 0 || ![configuration isValid]) return NO;
    type = [type copy];
    pthread_mutex_lock(&_lock);
    BOOL ok = !atomic_load(&_used);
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

/// Called when a read or a write is asked for, not when it runs: it must find the configurations of that moment.
/// Without `_lock`, which is held while a bucket is opened. A registration going on at the same time ends first: the
/// request needs `_lock` to get at the configurations.
- (void)_closeRegistration {
    atomic_store(&_used, true);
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

/// The type registered before `type` whose directory is the same one (a symlink), nil if there is none. Two buckets
/// in one directory would be one storage: a move between them, or clearing one, would delete what the other holds.
/// Call with `_lock` held.
- (HJResourceType)_typeSharingDirectory:(NSString *)directory ofType:(HJResourceType)type {
    struct stat st, other;
    if (stat(directory.fileSystemRepresentation, &st) != 0) return nil;
    for (HJResourceType earlier in _types) {
        if ([earlier isEqualToString:type]) break;
        NSString *path = [_path stringByAppendingPathComponent:_configs[earlier].directoryName];
        if (stat(path.fileSystemRepresentation, &other) == 0 && other.st_ino == st.st_ino && other.st_dev == st.st_dev) return earlier;
    }
    return nil;
}

/// The disk cache of a bucket, opened on first use. `create` NO: nil when the bucket's directory does not exist
/// (a read never creates an empty database).
- (HJDiskCache *)_diskForType:(HJResourceType)type create:(BOOL)create {
    if (!type) return nil;
    pthread_mutex_lock(&_lock);
    [self _closeRegistration];
    HJDiskCache *disk = _disks[type];
    HJResourceBucketConfiguration *config = (disk || [_refused containsObject:type]) ? nil : _configs[type];
    if (config) {
        NSString *directory = [_path stringByAppendingPathComponent:config.directoryName];
        HJResourceType shared = [self _typeSharingDirectory:directory ofType:type];
        if (shared) {
            NSLog(@"HJResourceCache: the bucket %@ (%@) is the directory of %@ too; it is not used.", directory, type, shared);
            [_refused addObject:[type copy]];
        } else if (create || [[NSFileManager defaultManager] fileExistsAtPath:directory]) {
            disk = [[HJDiskCache alloc] initWithPath:directory storageType:config.storageType inlineThreshold:config.inlineThreshold multiProcess:_multiProcess];
            // One instance per real directory: a bucket of this cache may have it already, when a symlink was changed
            // after that bucket was opened (the check above sees where the links point now).
            for (HJResourceType other in _disks) {
                if (disk && _disks[other] == disk) {
                    NSLog(@"HJResourceCache: the bucket %@ (%@) is the directory of %@ too; it is not used.", directory, type, other);
                    [_refused addObject:[type copy]];
                    disk = nil;
                }
            }
            // raw data; refused when the directory holds HJCommonCache's archived objects (see HJDiskCache.m)
            int claim = disk ? [disk _claimFormat:2 fileNameBlock:^NSString *(NSString *key) { return _HJCacheSafeBaseName(key); }] : -1;
            if (claim < 0) {
                if (disk) [_refused addObject:[type copy]]; // logged once by HJDiskCache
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
    if (config && disk.multiProcess && [type isEqualToString:HJResourceTypeImage]) [_fillGuard followChanges:[disk _keyChanges]];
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
    NSString *uti = HJUTIForTag(UTTagClassFilenameExtension, path.pathExtension);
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
    NSString *mimeUTI = HJUTIForTag(UTTagClassMIMEType, mimeType);
    NSString *extUTI = HJUTIForTag(UTTagClassFilenameExtension, fileExtension);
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

/*
 Order of the calls
 ------------------
 A change of an image on disk takes the previous image out of memory, but only once the disk has changed: a write that
 failed must leave the image readable (it may be nowhere else). `setImage:` puts its image in memory at once, before
 its turn on `_queue`, so by then memory may hold an image newer than the change, which has to stay. So every write
 takes a sequence number when it is called, under `_orderLock` together with the memory change and the dispatch to
 `_queue`: the numbers, the memory cache and the queue agree on the order. `_imagesInMemory` has the number of the
 last `setImage:` of a key until that write has ended. Removals and moves wait for their turn with dispatch_sync, outside
 of the lock: what was called before them is what has had its turn when they run (`_turn`).
 An image taken out of memory is released after `_orderLock`: its dealloc may run user code that writes the cache.
 */

/// Dispatches `block` to `_queue` with the next sequence number. `image`: put in memory now (setImage:).
- (void)_enqueueWrite:(void (^)(uint64_t sequence))block image:(UIImage *)image cost:(NSUInteger)cost forKey:(NSString *)key {
    [self _closeRegistration];
    dispatch_block_t release = nil;
    os_unfair_lock_lock(&_orderLock);
    uint64_t sequence = ++_sequence;
    if (image) {
        _imagesInMemory[key] = @(sequence);
        [_imageMemoryCache _setObject:image forKey:key cost:cost writeToken:nil releaseAfter:&release];
    }
    dispatch_async(_queue, ^{
        self->_turn = sequence;
        block(sequence);
    });
    os_unfair_lock_unlock(&_orderLock);
    if (release) release();
}

/// A `setImage:` has ended (stored, failed or replaced).
- (void)_endImageInMemory:(uint64_t)sequence forKey:(NSString *)key {
    os_unfair_lock_lock(&_orderLock);
    if (_imagesInMemory[key].unsignedLongLongValue == sequence) [_imagesInMemory removeObjectForKey:key];
    os_unfair_lock_unlock(&_orderLock);
}

/// The write `sequence` changed the image on disk: the one in memory goes, unless a later `setImage:` put it there.
- (void)_removeImageInMemoryBefore:(uint64_t)sequence forKey:(NSString *)key {
    dispatch_block_t release = nil;
    os_unfair_lock_lock(&_orderLock);
    if (_imagesInMemory[key].unsignedLongLongValue < sequence) {
        [_imageMemoryCache _setObject:nil forKey:key cost:0 writeToken:nil releaseAfter:&release];
    }
    os_unfair_lock_unlock(&_orderLock);
    if (release) release();
}

/// removeAllObjects for the images, except those of a `setImage:` that has not had its turn. Runs on `_queue`.
- (void)_removeAllImagesInMemory {
    dispatch_block_t release = nil;
    os_unfair_lock_lock(&_orderLock);
    NSMutableArray<NSString *> *later = [NSMutableArray new];
    for (NSString *key in _imagesInMemory) {
        if (_imagesInMemory[key].unsignedLongLongValue > _turn) [later addObject:key];
    }
    if (later.count) [_imageMemoryCache _removeAllObjectsExceptForKeys:later releaseAfter:&release];
    else release = [_imageMemoryCache _detachAllForRelease];
    os_unfair_lock_unlock(&_orderLock);
    if (release) release();
}

- (void)setData:(NSData *)data forKey:(NSString *)key type:(HJResourceType)type mimeType:(NSString *)mimeType
   extendedData:(NSData *)extendedData completion:(void (^)(HJResourceType, BOOL))completion {
    if (!key || data.length == 0) { HJComplete(completion, nil, NO); return; }
    key = [key copy];
    type = [type copy];
    NSData *value = [data copy];
    mimeType = [mimeType copy];
    extendedData = [extendedData copy];
    [self _enqueueWrite:^(uint64_t sequence) {
        NSString *ext = nil;
        HJResourceType stored = [self _resolveType:type header:HJHeaderOfData(value) data:value mimeType:mimeType fileExtension:nil ext:&ext];
        BOOL ok = [self _storeNow:value filePath:nil forKey:key type:stored ext:ext extendedData:extendedData sequence:sequence];
        HJComplete(completion, stored, ok);
    } image:nil cost:0 forKey:key];
}

- (void)setFileAtPath:(NSString *)path forKey:(NSString *)key type:(HJResourceType)type
         extendedData:(NSData *)extendedData completion:(void (^)(HJResourceType, BOOL))completion {
    if (!key || path.length == 0) { HJComplete(completion, nil, NO); return; }
    key = [key copy];
    type = [type copy];
    NSString *source = [path copy];
    extendedData = [extendedData copy];
    [self _enqueueWrite:^(uint64_t sequence) {
        NSData *header = HJHeaderOfFile(source);
        if (!header) { HJComplete(completion, nil, NO); return; } // missing or unreadable
        NSString *ext = nil;
        HJResourceType stored = [self _resolveType:type header:header data:nil mimeType:nil fileExtension:source.pathExtension ext:&ext];
        BOOL ok = [self _storeNow:nil filePath:source forKey:key type:stored ext:ext extendedData:extendedData sequence:sequence];
        HJComplete(completion, stored, ok);
    } image:nil cost:0 forKey:key];
}

/*
 Pending writes
 --------------
 `setImage:` encodes and `setAsset:` fetches outside of `_queue`, so removals and other writes do not wait for them.
 The order of the changes of a key is kept by a list per bucket and key, in call order (everything here runs on
 `_queue`): the call appends a write, and the data is stored later only if the write is still in the list.
 - A change that succeeded (a write, a removal, removeAll) takes out the writes asked for before it: the later wins.
 - A write that failed (Photos could not deliver, encoding or disk error) takes out only itself. An earlier one still
   pending is stored: it must not be lost to a write that stored nothing.
 */
- (void)_addPendingWrite:(_HJPendingWrite *)write forKey:(NSString *)key type:(HJResourceType)type {
    NSMutableDictionary *keys = _pendingWrites[type];
    if (!keys) _pendingWrites[type] = keys = [NSMutableDictionary new];
    NSMutableArray *writes = keys[key];
    if (!writes) keys[key] = writes = [NSMutableArray new];
    [writes addObject:write];
}

- (BOOL)_isPendingWrite:(_HJPendingWrite *)write forKey:(NSString *)key type:(HJResourceType)type {
    NSArray *writes = _pendingWrites[type][key]; // nil when there is none: a message to it would return index 0
    return writes && [writes indexOfObjectIdenticalTo:write] != NSNotFound;
}

/// Takes `write` out, and the earlier ones too if it was stored.
- (void)_endPendingWrite:(_HJPendingWrite *)write stored:(BOOL)stored forKey:(NSString *)key type:(HJResourceType)type {
    NSMutableArray *writes = _pendingWrites[type][key];
    NSUInteger index = writes ? [writes indexOfObjectIdenticalTo:write] : NSNotFound;
    if (index == NSNotFound) return;
    [writes removeObjectsInRange:stored ? NSMakeRange(0, index + 1) : NSMakeRange(index, 1)];
    if (writes.count == 0) [_pendingWrites[type] removeObjectForKey:key];
}

/// Every pending write of the key (nil: of the bucket) was asked for before the change that runs now.
- (void)_cancelPendingWritesForKey:(NSString *)key type:(HJResourceType)type {
    if (key) [_pendingWrites[type] removeObjectForKey:key];
    else [_pendingWrites removeObjectForKey:type];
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
    _HJPendingWrite *write = [_HJPendingWrite new];
    BOOL detectOpaque = self.detectsOpaqueImages;
    [self _enqueueWrite:^(uint64_t sequence) { // the turn
        write->sequence = sequence;
        [self _addPendingWrite:write forKey:key type:HJResourceTypeImage];
        _HJImageCodecAsync(^{
            NSData *data = _HJImageCodecEncode(image, detectOpaque);
            dispatch_async(self->_queue, ^{
                // YES unless the write ran and failed, or the image cannot be encoded: a write skipped because a
                // later change of the key replaced it is not a failure
                BOOL ok = data.length > 0;
                if ([self _isPendingWrite:write forKey:key type:HJResourceTypeImage]) {
                    if (data.length > 0) {
                        NSString *ext = nil;
                        HJSniff(HJHeaderOfData(data), &ext);
                        HJDiskCache *disk = [self _diskForType:HJResourceTypeImage create:YES];
                        // not `_storeValue:`: the memory cache already holds this very image
                        ok = [disk _setValue:data filename:HJResourceFileName(key, ext) extendedData:nil forKey:key];
                    }
                    [self _endPendingWrite:write stored:ok forKey:key type:HJResourceTypeImage];
                }
                [self _endImageInMemory:sequence forKey:key];
                [guard endWriteForKey:key];
                HJComplete(completion, HJResourceTypeImage, ok);
            });
        });
    } image:image cost:cost forKey:key];
}

- (void)_requestImageDataForAsset:(PHAsset *)asset handler:(void (^)(NSData *, NSString *))handler {
    PHImageRequestOptions *options = [PHImageRequestOptions new];
    options.networkAccessAllowed = YES;
    options.version = PHImageRequestOptionsVersionCurrent;
    [[PHImageManager defaultManager] requestImageDataAndOrientationForAsset:asset options:options
        resultHandler:^(NSData *data, NSString *uti, CGImagePropertyOrientation orientation, NSDictionary *info) {
        handler(data, uti);
    }];
}

- (void)setAsset:(PHAsset *)asset forKey:(NSString *)key extendedData:(NSData *)extendedData
      completion:(void (^)(HJResourceType, BOOL))completion {
    if (!key || !asset) { HJComplete(completion, nil, NO); return; }
    PHAssetMediaType mediaType = asset.mediaType;
    if (mediaType != PHAssetMediaTypeImage && mediaType != PHAssetMediaTypeVideo) {
        HJComplete(completion, nil, NO);
        return;
    }

    key = [key copy];
    extendedData = [extendedData copy];
    HJResourceType type = mediaType == PHAssetMediaTypeImage ? HJResourceTypeImage : HJResourceTypeVideo;
    _HJPendingWrite *write = [_HJPendingWrite new];
    // the cache stays alive until Photos has delivered and the resource is stored
    [self _enqueueWrite:^(uint64_t sequence) {
        write->sequence = sequence;
        [self _addPendingWrite:write forKey:key type:type];
    } image:nil cost:0 forKey:key];

    if (mediaType == PHAssetMediaTypeImage) {
        [self _requestImageDataForAsset:asset handler:^(NSData *data, NSString *uti) {
            dispatch_async(self->_queue, ^{
                BOOL current = [self _isPendingWrite:write forKey:key type:type];
                BOOL ok = data.length > 0;
                if (current && ok) {
                    NSString *ext = nil;
                    HJSniff(HJHeaderOfData(data), &ext);
                    if (!ext) ext = HJExtensionForUTI(uti);
                    ok = [self _storeValue:data filePath:nil moveFile:NO forKey:key type:type ext:ext extendedData:extendedData sequence:write->sequence];
                }
                if (current) [self _endPendingWrite:write stored:ok forKey:key type:type];
                HJComplete(completion, type, ok);
            });
        }];
    } else {
        [self _exportVideo:asset handler:^(NSString *exportedPath, NSString *exportedExt, BOOL temporary, AVURLAsset *original) {
            dispatch_async(self->_queue, ^{
                NSURL *originalURL = original.URL; // the block keeps the asset: see _exportVideo:handler:
                BOOL current = [self _isPendingWrite:write forKey:key type:type];
                NSString *path = exportedPath ?: originalURL.path;
                BOOL ok = path.length > 0;
                if (current && ok) {
                    NSString *ext = exportedPath ? exportedExt : originalURL.pathExtension;
                    ok = [self _storeValue:nil filePath:path moveFile:temporary forKey:key type:type ext:ext extendedData:extendedData sequence:write->sequence];
                }
                if (current) [self _endPendingWrite:write stored:ok forKey:key type:type];
                if (exportedPath && temporary) [[NSFileManager defaultManager] removeItemAtPath:exportedPath error:NULL];
                HJComplete(completion, type, ok);
            });
        }];
    }
}

/// Runs on `_queue`, for a write that runs in its turn: those asked for before it are done.
- (BOOL)_storeNow:(NSData *)value filePath:(NSString *)filePath forKey:(NSString *)key type:(HJResourceType)type
              ext:(NSString *)ext extendedData:(NSData *)extendedData sequence:(uint64_t)sequence {
    BOOL ok = [self _storeValue:value filePath:filePath moveFile:NO forKey:key type:type ext:ext extendedData:extendedData sequence:sequence];
    if (ok) [self _cancelPendingWritesForKey:key type:type];
    return ok;
}

/// Runs on `_queue`. Exactly one of `value`, `filePath`. `sequence`: see "Order of the calls". The caller ends the
/// pending write this stores, if it is one.
- (BOOL)_storeValue:(NSData *)value filePath:(NSString *)filePath moveFile:(BOOL)moveFile forKey:(NSString *)key
               type:(HJResourceType)type ext:(NSString *)ext extendedData:(NSData *)extendedData sequence:(uint64_t)sequence {
    if (!type) return NO;
    HJDiskCache *disk = [self _diskForType:type create:YES];
    if (!disk) return NO;
    BOOL isImage = [type isEqualToString:HJResourceTypeImage];
    // an image read overlapping the write does not put the previous image back in memory
    if (isImage) [_fillGuard beginWriteForKey:key];
    NSString *filename = HJResourceFileName(key, ext);
    BOOL ok = value ? [disk _setValue:value filename:filename extendedData:extendedData forKey:key]
                    : [disk _setFileAtPath:filePath moveFile:moveFile filename:filename extendedData:extendedData forKey:key];
    if (isImage) {
        if (ok) [self _removeImageInMemoryBefore:sequence forKey:key];
        [_fillGuard endWriteForKey:key];
    }
    return ok;
}

/// The file of the video per `videoAssetStorage` (see "Asset to file" in HJVideoCache.m); the asset too when it is a file
/// itself, whose URL is used when that gave nothing. That file (which `path` may be too) belongs to Photos, and may only
/// be readable as long as the asset lives: whoever copies it later keeps the asset until then.
- (void)_exportVideo:(PHAsset *)asset handler:(void (^)(NSString *path, NSString *ext, BOOL temporary, AVURLAsset *original))handler {
    PHVideoRequestOptions *options = [PHVideoRequestOptions new];
    options.networkAccessAllowed = YES;
    HJVideoAssetStorage storage = self.videoAssetStorage;
    [[PHImageManager defaultManager] requestAVAssetForVideo:asset options:options
        resultHandler:^(AVAsset *avAsset, AVAudioMix *audioMix, NSDictionary *info) {
        AVURLAsset *original = nil;
        if ([avAsset isKindOfClass:[AVURLAsset class]] && ((AVURLAsset *)avAsset).URL.isFileURL) original = (AVURLAsset *)avAsset;
        _HJVideoFileForAsset(avAsset, storage, ^(NSString *path, NSString *ext, BOOL temporary) {
            handler(path, ext, temporary, original);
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
        [_fillGuard fillObject:image forKey:key cost:_HJImageCodecCost(image) snapshot:snapshot];
    }
    return image;
}

- (void)imageForKey:(NSString *)key completion:(void (^)(UIImage *))completion {
    key = [key copy];
    if (!completion) return;
    if (!key) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return;
    }
    [self _closeRegistration];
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
    [self _closeRegistration];
    __block BOOL ok = NO;
    [self _sync:^{
        HJDiskCache *from = [self _diskForType:fromType create:NO];
        if (![from containsObjectForKey:key]) return;
        if ([self _diskForType:toType create:YES] == from) return; // one storage: removing the source would remove the copy
        uint64_t sequence = self->_turn + 1;
        BOOL fromImage = [fromType isEqualToString:HJResourceTypeImage];
        if (fromImage) [self->_fillGuard beginWriteForKey:key];
        // The source is removed only if it is still the version that was copied: `diskCacheForType:` can write it outside
        // of `_queue`. NO when it is not, or the removal failed: both are kept, nothing is lost.
        ok = [from _takeItemForKey:key copy:^BOOL(HJKVStorageItem *item, NSString *path) {
            NSString *ext = path ? item.filename.pathExtension : nil;
            if (!path) HJSniff(HJHeaderOfData(item.value), &ext);
            // the file is a copy (clone) of its own: it is moved into the bucket
            BOOL stored = [self _storeValue:path ? nil : item.value filePath:path moveFile:YES forKey:key type:toType ext:ext
                               extendedData:item.extendedData sequence:sequence];
            if (stored) [self _cancelPendingWritesForKey:key type:toType];
            return stored;
        }];
        if (ok) {
            [self _cancelPendingWritesForKey:key type:fromType];
            if (fromImage) [self _removeImageInMemoryBefore:sequence forKey:key];
        }
        if (fromImage) [self->_fillGuard endWriteForKey:key];
    }];
    return ok;
}

- (void)removeResourceForKey:(NSString *)key type:(HJResourceType)type {
    if (!key) return;
    [self _closeRegistration];
    NSArray *types = type ? @[type] : [self _allTypes];
    [self _sync:^{
        for (HJResourceType t in types) {
            [self _cancelPendingWritesForKey:key type:t];
            BOOL image = [t isEqualToString:HJResourceTypeImage];
            if (image) {
                [self->_fillGuard beginWriteForKey:key];
                [self _removeImageInMemoryBefore:self->_turn + 1 forKey:key];
            }
            [[self _diskForType:t create:NO] removeObjectForKey:key];
            if (image) [self->_fillGuard endWriteForKey:key];
        }
    }];
}

- (void)removeAllResourcesOfType:(HJResourceType)type {
    [self _closeRegistration];
    NSArray *types = type ? @[type] : [self _allTypes];
    [self _sync:^{
        for (HJResourceType t in types) {
            [self _cancelPendingWritesForKey:nil type:t];
            BOOL image = [t isEqualToString:HJResourceTypeImage];
            if (image) {
                [self->_fillGuard beginWriteAll];
                [self _removeAllImagesInMemory];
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
