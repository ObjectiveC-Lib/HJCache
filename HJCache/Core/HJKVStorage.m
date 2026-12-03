//
//  HJKVStorage.m
//  HJCache
//
//  Created by navy on 2019/3/1.
//

#import "HJKVStorage.h"
#import <UIKit/UIKit.h>
#import <time.h>
#import <sys/stat.h>
#import <pthread/pthread.h>
#import <stdatomic.h>
#import <errno.h>
#import <CommonCrypto/CommonCrypto.h>

static const int kPathLengthMax = PATH_MAX - 64;
/// Data files larger than this are memory mapped instead of copied into memory.
static const int64_t kMappedReadThreshold = 1024 * 1024;
/// Leftover temp files (from a crash) older than this are removed at launch.
static const NSTimeInterval kStaleTempFileAge = 10 * 60;

static NSString *const kDataDirectoryName = @"data";
static NSString *const kTrashDirectoryName = @"trash";
static NSString *const kTempDirectoryName = @"tmp";
static NSString *const kManifestFileName = @"manifest.plist";
static NSString *const kStorageVersionFileName = @"version";
/// Bump when the on-disk layout (file naming etc.) changes; older caches are wiped once.
static NSString *const kStorageVersion = @"2";

// manifest entry keys
static NSString *const kInfoFilename = @"filename";
static NSString *const kInfoSize = @"size";
static NSString *const kInfoModTime = @"modification_time";
static NSString *const kInfoAccessTime = @"last_access_time";
/// YES/NO: whether an `.ext` file exists. Entries written by older versions have no flag: the file is checked.
static NSString *const kInfoHasExt = @"has_ext";

static NSString *HJHexString(const unsigned char *bytes, size_t length) {
    static const char table[] = "0123456789abcdef";
    char buffer[128];
    if (length > sizeof(buffer) / 2) length = sizeof(buffer) / 2;
    for (size_t i = 0; i < length; i++) {
        buffer[i * 2] = table[bytes[i] >> 4];
        buffer[i * 2 + 1] = table[bytes[i] & 0x0F];
    }
    return [[NSString alloc] initWithBytes:buffer length:length * 2 encoding:NSASCIIStringEncoding];
}

static inline NSString *HJSanitizeFileNameString(NSString * _Nullable fileName) {
    if ([fileName length] == 0) {
        return fileName;
    }
    // note: `:` is the only invalid char on Apple file system
    // but `/` or `\` is valid
    // \0 is also special case (which cause Foundation API treat the C string as EOF)
    NSCharacterSet* illegalFileNameCharacters = [NSCharacterSet characterSetWithCharactersInString:@"\0:"];
    return [[fileName componentsSeparatedByCharactersInSet:illegalFileNameCharacters] componentsJoinedByString:@""];
}

static inline NSString * _Nonnull HJFileNameForKey(NSString * _Nullable key) {
    if (key.length == 0) {
        return @"";
    }

    // SHA-256 hex (64 chars): collision resistant and filename safe.
    const char *str = key.UTF8String;
    if (str == NULL) {
        str = "";
    }
    unsigned char r[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(str, (CC_LONG)strlen(str), r);
    NSString *name = HJHexString(r, CC_SHA256_DIGEST_LENGTH);
    NSString *ext = HJSanitizeFileNameString(key.pathExtension);
    // keep the whole file name far below NAME_MAX
    if (ext.length > 0 && [ext lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= 32) {
        name = [name stringByAppendingFormat:@".%@", ext];
    }
    return name;
}

static inline BOOL HJUnlink(NSString *path) {
    if (path.length == 0) return NO;
    return unlink(path.fileSystemRepresentation) == 0;
}

static inline BOOL HJRename(NSString *from, NSString *to) {
    if (from.length == 0 || to.length == 0) return NO;
    return rename(from.fileSystemRepresentation, to.fileSystemRepresentation) == 0;
}

static inline BOOL HJInfoMayHaveExt(NSDictionary *info) {
    NSNumber *flag = info[kInfoHasExt];
    return flag ? flag.boolValue : YES;
}

/// Returns nil in App Extension.
static UIApplication *_HJSharedApplication(void) {
    static BOOL isAppExtension = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = NSClassFromString(@"UIApplication");
        if (!cls || ![cls respondsToSelector:@selector(sharedApplication)]) isAppExtension = YES;
        if ([[[NSBundle mainBundle] bundlePath] hasSuffix:@".appex"]) isAppExtension = YES;
    });
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    return isAppExtension ? nil : [UIApplication performSelector:@selector(sharedApplication)];
#pragma clang diagnostic pop
}

@implementation HJKVStorageItem
@end

/// Shared with the trash queue blocks (not the storage itself, so they never keep it alive).
@interface _HJKVTrashState : NSObject {
@public
    atomic_bool emptyScheduled;
}
@end
@implementation _HJKVTrashState
@end

/*
 Threading
 ---------
 `_lock` only guards the in-memory manifest (`_manifest`, `_manifestDirty`, `_totalSize`) plus the
 cheap metadata syscalls that must stay in step with it (rename into place, unlink). Reading and
 writing the bytes of data files happens outside of it:

 - a write goes to a unique temp file first, then is renamed into place and registered under the lock
   (concurrent writes of the same key: the last one to commit wins);
 - a read snapshots the entry under the lock, reads the file without it, then checks the entry is
   still the same one (otherwise it retries); a concurrent removal just turns into a miss.

 - a removal only renames the files into `trash/` under the lock (a cheap metadata change); they are
   unlinked later on the trash queue. A write to the same path afterwards is never touched by that.
 
 `_flushLock` serializes manifest writes (and resets). Lock order: `_flushLock`, then `_lock`.
 */
@implementation HJKVStorage {
    NSString *_dataPath;
    NSString *_trashPath;
    NSString *_tempPath;
    NSString *_manifestPath;

    NSFileManager *_fileManager;
    NSMutableDictionary<NSString *, NSMutableDictionary *> *_manifest;
    dispatch_queue_t _trashQueue;
    _HJKVTrashState *_trashState;
    BOOL _needsTrashEmpty;

    pthread_mutex_t _lock;
    pthread_mutex_t _flushLock;
    BOOL _manifestDirty;
    BOOL _needsDirtyNotify;
    int64_t _totalSize;
}

@synthesize manifestDirtyBlock = _manifestDirtyBlock;

#pragma mark - Lock

- (void)_lock {
    pthread_mutex_lock(&_lock);
}

/// Unlocks, then (outside the lock) tells the owner if the manifest just became dirty.
- (void)_unlock {
    void (^block)(void) = nil;
    if (_needsDirtyNotify) {
        _needsDirtyNotify = NO;
        block = _manifestDirtyBlock;
    }
    BOOL emptyTrash = _needsTrashEmpty;
    _needsTrashEmpty = NO;
    pthread_mutex_unlock(&_lock);
    if (emptyTrash) [self _fileEmptyTrashInBackground];
    if (block) block();
}

/// Moves a file out of the data directory (call with `_lock` held). It is unlinked in the background.
- (void)_trashFileLocked:(NSString *)path {
    if (path.length == 0) return;
    NSString *target = [_trashPath stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    if (HJRename(path, target)) {
        _needsTrashEmpty = YES;
    } else if (errno != ENOENT) {
        HJUnlink(path); // e.g. the trash directory is gone: fall back to deleting in place
    }
}

- (void)_markManifestDirtyLocked {
    if (!_manifestDirty) {
        _manifestDirty = YES;
        _needsDirtyNotify = YES;
    }
}

- (void (^)(void))manifestDirtyBlock {
    pthread_mutex_lock(&_lock);
    void (^block)(void) = _manifestDirtyBlock;
    pthread_mutex_unlock(&_lock);
    return block;
}

- (void)setManifestDirtyBlock:(void (^)(void))manifestDirtyBlock {
    void (^block)(void) = [manifestDirtyBlock copy];
    pthread_mutex_lock(&_lock);
    _manifestDirtyBlock = block;
    pthread_mutex_unlock(&_lock);
}

#pragma mark - Paths

- (NSString *)_inlinePathForKey:(NSString *)key {
    return [_dataPath stringByAppendingPathComponent:HJFileNameForKey(key)];
}

- (NSString *)_extendedDataPathForKey:(NSString *)key {
    return [_dataPath stringByAppendingPathComponent:[HJFileNameForKey(key) stringByAppendingString:@".ext"]];
}

/// Path of the data file of a manifest entry.
- (NSString *)_dataPathForKey:(NSString *)key info:(NSDictionary *)info {
    NSString *filename = info[kInfoFilename];
    if (filename.length > 0) return [_dataPath stringByAppendingPathComponent:filename];
    return [self _inlinePathForKey:key];
}

- (NSString *)_newTempPath {
    return [_tempPath stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
}

/// Writes `data` to a new temp file (no lock needed). Returns its path, or nil.
- (NSString *)_writeTempData:(NSData *)data {
    NSString *path = [self _newTempPath];
    if ([data writeToFile:path options:0 error:NULL]) return path;
    // the tmp directory may have been removed behind our back
    [_fileManager createDirectoryAtPath:_tempPath withIntermediateDirectories:YES attributes:nil error:NULL];
    if ([data writeToFile:path options:0 error:NULL]) return path;
    HJUnlink(path);
    return nil;
}

#pragma mark - Manifest Management

- (BOOL)_loadManifest {
    if (!_manifestPath) return NO;

    NSData *data = [NSData dataWithContentsOfFile:_manifestPath];
    if (data) {
        // NSPropertyListMutableContainers makes every nested dictionary mutable, no extra deep copy needed
        NSDictionary *dict = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListMutableContainers format:NULL error:nil];
        if (![dict isKindOfClass:[NSMutableDictionary class]]) return NO; // corrupted: let the caller reset
        int64_t total = 0;
        for (id info in dict.objectEnumerator) {
            if (![info isKindOfClass:[NSMutableDictionary class]]) return NO;
            total += [info[kInfoSize] longLongValue];
        }
        _manifest = (NSMutableDictionary *)dict;
        _totalSize = total;
        return YES;
    }

    // no manifest but data files exist: they are unreachable orphans, reset as well
    if ([_fileManager contentsOfDirectoryAtPath:_dataPath error:NULL].count > 0) return NO;

    _manifest = [NSMutableDictionary new];
    _totalSize = 0;
    return YES;
}

/// Real disk write of a manifest (or a snapshot of it).
- (BOOL)_writeManifestToDisk:(NSDictionary *)manifest {
    if (!_manifestPath || !manifest) return NO;

    NSData *data = [NSPropertyListSerialization dataWithPropertyList:manifest format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
    if (!data) return NO;
    return [data writeToFile:_manifestPath atomically:YES];
}

- (BOOL)flushManifest {
    pthread_mutex_lock(&_flushLock);
    [self _lock];
    if (!_manifestDirty || !_manifest) {
        [self _unlock];
        pthread_mutex_unlock(&_flushLock);
        return YES;
    }
    // Entries are mutable (access time): copy them, so serialization never sees a change in progress.
    NSDictionary *snapshot = [[NSDictionary alloc] initWithDictionary:_manifest copyItems:YES];
    // Changes from now on dirty the manifest again (and schedule another flush).
    _manifestDirty = NO;
    [self _unlock];

    BOOL ok = [self _writeManifestToDisk:snapshot];
    if (ok) {
        pthread_mutex_unlock(&_flushLock);
        return YES;
    }

    // keep it dirty and ask the owner to try again later (e.g. disk full)
    [self _lock];
    _manifestDirty = YES;
    _needsDirtyNotify = YES;
    pthread_mutex_unlock(&_flushLock);
    [self _unlock];
    return NO;
}

#pragma mark - Entries (call with _lock held)

- (void)_removeEntryLocked:(NSString *)key info:(NSDictionary *)info {
    [self _trashFileLocked:[self _dataPathForKey:key info:info]];
    if (HJInfoMayHaveExt(info)) [self _trashFileLocked:[self _extendedDataPathForKey:key]];
    _totalSize -= [info[kInfoSize] longLongValue];
    if (_totalSize < 0) _totalSize = 0;
    [_manifest removeObjectForKey:key];
    [self _markManifestDirtyLocked];
}

/// All keys, least recently accessed first. Sorted once per trim.
- (NSArray<NSString *> *)_keysOrderByAccessTimeAscLocked {
    return [_manifest keysSortedByValueUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        int t1 = [a[kInfoAccessTime] intValue];
        int t2 = [b[kInfoAccessTime] intValue];
        if (t1 < t2) return NSOrderedAscending;
        if (t1 > t2) return NSOrderedDescending;
        return NSOrderedSame;
    }];
}

#pragma mark - File Operations

- (BOOL)_fileMoveAllToTrash {
    NSString *tmpPath = [_trashPath stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    BOOL suc = [_fileManager moveItemAtPath:_dataPath toPath:tmpPath error:nil];
    // the data directory must exist afterwards in any case
    BOOL created = [_fileManager createDirectoryAtPath:_dataPath withIntermediateDirectories:YES attributes:nil error:NULL];
    return suc && created;
}

- (void)_fileEmptyTrashInBackground {
    // coalesced: many removals in a row schedule one pass
    _HJKVTrashState *state = _trashState;
    if (atomic_exchange(&state->emptyScheduled, true)) return;
    NSString *trashPath = _trashPath;
    dispatch_async(_trashQueue, ^{
        // cleared first: files trashed while this pass runs schedule another one
        atomic_store(&state->emptyScheduled, false);
        NSFileManager *manager = [NSFileManager new];
        NSArray *directoryContents = [manager contentsOfDirectoryAtPath:trashPath error:NULL];
        for (NSString *path in directoryContents) {
            NSString *fullPath = [trashPath stringByAppendingPathComponent:path];
            [manager removeItemAtPath:fullPath error:NULL];
        }
    });
}

/// Temp files of writes interrupted by a crash. Recent ones may belong to a write in progress.
- (void)_removeStaleTempFilesInBackground {
    NSString *tempPath = _tempPath;
    dispatch_async(_trashQueue, ^{
        NSFileManager *manager = [NSFileManager new];
        NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:-kStaleTempFileAge];
        for (NSString *name in [manager contentsOfDirectoryAtPath:tempPath error:NULL]) {
            NSString *fullPath = [tempPath stringByAppendingPathComponent:name];
            NSDate *date = [[manager attributesOfItemAtPath:fullPath error:NULL] fileModificationDate];
            if (date && [date compare:limit] == NSOrderedAscending) {
                [manager removeItemAtPath:fullPath error:NULL];
            }
        }
    });
}

#pragma mark - Private

/// Must not be called with `_lock` held.
- (void)_reset {
    pthread_mutex_lock(&_flushLock);
    [self _lock];
    [_fileManager removeItemAtPath:_manifestPath error:nil];

    [self _fileMoveAllToTrash];
    [self _fileEmptyTrashInBackground];

    // 重新初始化 manifest（立即落盘，因为数据目录已经被清空）
    _manifest = [NSMutableDictionary new];
    _totalSize = 0;
    _manifestDirty = NO;
    [self _writeManifestToDisk:_manifest];
    [self _unlock];
    pthread_mutex_unlock(&_flushLock);
}

/// Moves the temp file(s) into place and registers the entry. Consumes the temp files.
- (BOOL)_commitItemWithKey:(NSString *)key
                  tempPath:(NSString *)tempPath
                      size:(int64_t)size
                  filename:(NSString *)filename
              tempExtPath:(NSString *)tempExtPath {
    NSString *newPath = filename.length ? [_dataPath stringByAppendingPathComponent:filename] : [self _inlinePathForKey:key];
    NSString *extPath = [self _extendedDataPathForKey:key];

    [self _lock];
    NSMutableDictionary *old = _manifest[key];
    NSString *oldPath = old ? [self _dataPathForKey:key info:old] : nil;

    if (!HJRename(tempPath, newPath)) {
        [self _unlock];
        HJUnlink(tempPath);
        HJUnlink(tempExtPath);
        return NO;
    }
    if (tempExtPath) {
        if (!HJRename(tempExtPath, extPath)) {
            // the new data file may already have replaced the old one: drop the entry altogether
            if (old) [self _removeEntryLocked:key info:old];
            HJUnlink(newPath);
            [self _unlock];
            HJUnlink(tempExtPath);
            return NO;
        }
    } else if (old && HJInfoMayHaveExt(old)) {
        // overwriting without extended data must not keep the old one
        [self _trashFileLocked:extPath];
    }
    // data moved to another file (e.g. small -> large): drop the stale one
    if (oldPath && ![oldPath isEqualToString:newPath]) [self _trashFileLocked:oldPath];

    int timestamp = (int)time(NULL);
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithCapacity:5];
    info[kInfoFilename] = filename ?: @"";
    info[kInfoSize] = @(size);
    info[kInfoModTime] = @(timestamp);
    info[kInfoAccessTime] = @(timestamp);
    info[kInfoHasExt] = @(tempExtPath != nil);

    _totalSize += size - [old[kInfoSize] longLongValue];
    if (_totalSize < 0) _totalSize = 0;
    _manifest[key] = info;
    [self _markManifestDirtyLocked];
    [self _unlock];
    return YES;
}

/// Reads an entry: metadata under the lock, file content outside of it.
- (HJKVStorageItem *)_itemForKey:(NSString *)key
                       readValue:(BOOL)readValue
                         readExt:(BOOL)readExt
                    updateAccess:(BOOL)updateAccess {
    return [self _itemForKey:key readValue:readValue checkValue:NO readExt:readExt updateAccess:updateAccess];
}

/// `checkValue`: without reading the value, still treat a missing data file as a miss (one stat call).
- (HJKVStorageItem *)_itemForKey:(NSString *)key
                       readValue:(BOOL)readValue
                      checkValue:(BOOL)checkValue
                         readExt:(BOOL)readExt
                    updateAccess:(BOOL)updateAccess {
    if (key.length == 0) return nil;

    for (int attempt = 0; attempt < 3; attempt++) {
        [self _lock];
        NSMutableDictionary *info = _manifest[key];
        if (!info) {
            [self _unlock];
            return nil;
        }
        NSString *filename = info[kInfoFilename];
        int64_t size = [info[kInfoSize] longLongValue];
        int modTime = [info[kInfoModTime] intValue];
        int accessTime = [info[kInfoAccessTime] intValue];
        BOOL hasExtFlag = info[kInfoHasExt] != nil;
        BOOL mayHaveExt = HJInfoMayHaveExt(info);
        NSString *dataPath = [self _dataPathForKey:key info:info];
        [self _unlock];

        NSData *value = nil;
        if (readValue) {
            NSDataReadingOptions options = size > kMappedReadThreshold ? NSDataReadingMappedIfSafe : 0;
            value = [NSData dataWithContentsOfFile:dataPath options:options error:NULL];
        }
        BOOL valueMissing = readValue ? (value == nil) : NO;
        if (!readValue && checkValue) {
            struct stat st;
            valueMissing = stat(dataPath.fileSystemRepresentation, &st) != 0;
        }
        NSData *extendedData = nil;
        if (readExt && mayHaveExt) {
            extendedData = [NSData dataWithContentsOfFile:[self _extendedDataPathForKey:key]];
        }

        [self _lock];
        if (_manifest[key] != info) {
            // overwritten or removed while reading: try again with the current entry
            [self _unlock];
            continue;
        }
        if (valueMissing) {
            // data file is gone: drop the stale entry
            [self _removeEntryLocked:key info:info];
            [self _unlock];
            return nil;
        }
        if (readExt && !hasExtFlag) {
            // entry from an older version: remember the answer, no more file checks next time
            info[kInfoHasExt] = @(extendedData != nil);
            [self _markManifestDirtyLocked];
        }
        if (updateAccess) {
            accessTime = (int)time(NULL);
            info[kInfoAccessTime] = @(accessTime);
            [self _markManifestDirtyLocked];
        }
        [self _unlock];

        HJKVStorageItem *item = [HJKVStorageItem new];
        item.key = key;
        item.filename = filename;
        item.size = size > INT_MAX ? INT_MAX : (int)size;
        item.modTime = modTime;
        item.accessTime = accessTime;
        item.extendedData = extendedData;
        item.value = value;
        return item;
    }
    return nil;
}

#pragma mark - Initializer

- (void)dealloc {
    // persist pending manifest changes
    if (_manifestDirty) {
        UIApplication *app = _HJSharedApplication();
        UIBackgroundTaskIdentifier taskID = [app beginBackgroundTaskWithExpirationHandler:^{}];
        [self _writeManifestToDisk:_manifest];
        if (taskID != UIBackgroundTaskInvalid) {
            [app endBackgroundTask:taskID];
        }
    }
    pthread_mutex_destroy(&_lock);
    pthread_mutex_destroy(&_flushLock);
}

- (instancetype)init {
    @throw [NSException exceptionWithName:@"HJKVStorage init error"
                                   reason:@"Please use the designated initializer and pass the 'path' and 'type'."
                                 userInfo:nil];
    return [self initWithPath:@"" type:HJKVStorageTypeFile];
}

- (nullable instancetype)initWithPath:(NSString *)path type:(HJKVStorageType)type {
    if (path.length == 0 || path.length > kPathLengthMax) {
        NSLog(@"HJKVStorage init error: invalid path: [%@].", path);
        return nil;
    }
    if (type > HJKVStorageTypeMixed) {
        NSLog(@"HJKVStorage init error: invalid type: %lu.", (unsigned long)type);
        return nil;
    }

    self = [super init];
    _path = path.copy;
    _type = type;
    _dataPath = [path stringByAppendingPathComponent:kDataDirectoryName];
    _trashPath = [path stringByAppendingPathComponent:kTrashDirectoryName];
    _tempPath = [path stringByAppendingPathComponent:kTempDirectoryName];
    _manifestPath = [path stringByAppendingPathComponent:kManifestFileName];
    _trashQueue = dispatch_queue_create("com.hj.cache.disk.trash", DISPATCH_QUEUE_SERIAL);
    _trashState = [_HJKVTrashState new];
    _fileManager = [NSFileManager new];
    _errorLogsEnabled = YES;
    // Fair lock: back-to-back removals (or writes) must not starve readers, and vice versa.
    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    pthread_mutexattr_setpolicy_np(&attr, PTHREAD_MUTEX_POLICY_FAIRSHARE_NP);
    pthread_mutex_init(&_lock, &attr);
    pthread_mutexattr_destroy(&attr);
    pthread_mutex_init(&_flushLock, NULL);

    NSError *error = nil;
    for (NSString *dir in @[path, _dataPath, _trashPath, _tempPath]) {
        if (![_fileManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&error]) {
            NSLog(@"HJKVStorage init error:%@", error);
            return nil;
        }
    }

    // The file naming changed: wipe caches written by older versions once.
    NSString *versionPath = [path stringByAppendingPathComponent:kStorageVersionFileName];
    NSString *oldVersion = [NSString stringWithContentsOfFile:versionPath encoding:NSUTF8StringEncoding error:nil];
    if (![oldVersion isEqualToString:kStorageVersion]) {
        [self _reset];
        [kStorageVersion writeToFile:versionPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }

    // 初始化 manifest
    if (![self _loadManifest]) {
        [self _reset];
        if (![self _loadManifest]) {
            NSLog(@"HJKVStorage init error: fail to load manifest.");
            return nil;
        }
    }

    [self _fileEmptyTrashInBackground];
    [self _removeStaleTempFilesInBackground];
    return self;
}

#pragma mark - Save Items

- (BOOL)saveItem:(HJKVStorageItem *)item {
    return [self saveItemWithKey:item.key value:item.value
                        filename:item.filename extendedData:item.extendedData];
}

- (BOOL)saveItemWithKey:(NSString *)key value:(NSData *)value {
    return [self saveItemWithKey:key value:value filename:nil extendedData:nil];
}

- (BOOL)saveItemWithKey:(NSString *)key
                  value:(NSData *)value
               filename:(nullable NSString *)filename
           extendedData:(nullable NSData *)extendedData {
    if (key.length == 0 || value.length == 0) return NO;
    if (_type == HJKVStorageTypeFile && filename.length == 0) return NO;

    // the bytes are written without holding the lock
    NSString *tempPath = [self _writeTempData:value];
    if (!tempPath) return NO;
    NSString *tempExtPath = nil;
    if (extendedData) {
        tempExtPath = [self _writeTempData:extendedData];
        if (!tempExtPath) {
            HJUnlink(tempPath);
            return NO;
        }
    }
    return [self _commitItemWithKey:key tempPath:tempPath size:(int64_t)value.length filename:filename tempExtPath:tempExtPath];
}

- (BOOL)saveItemWithKey:(NSString *)key
             fileAtPath:(NSString *)path
               moveFile:(BOOL)moveFile
               filename:(nullable NSString *)filename
           extendedData:(nullable NSData *)extendedData {
    if (key.length == 0 || path.length == 0) return NO;
    if (_type == HJKVStorageTypeFile && filename.length == 0) return NO;

    // a rename when moving on the same volume, a clone (APFS) when copying: no bytes go through memory
    NSString *tempPath = [self _newTempPath];
    BOOL ok = moveFile ? [_fileManager moveItemAtPath:path toPath:tempPath error:NULL]
                       : [_fileManager copyItemAtPath:path toPath:tempPath error:NULL];
    if (!ok) return NO;

    struct stat st;
    if (stat(tempPath.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0) {
        [_fileManager removeItemAtPath:tempPath error:NULL];
        return NO;
    }
    NSString *tempExtPath = nil;
    if (extendedData) {
        tempExtPath = [self _writeTempData:extendedData];
        if (!tempExtPath) {
            HJUnlink(tempPath);
            return NO;
        }
    }
    return [self _commitItemWithKey:key tempPath:tempPath size:(int64_t)st.st_size filename:filename tempExtPath:tempExtPath];
}

#pragma mark - Remove Items

- (BOOL)removeItemForKey:(NSString *)key {
    if (key.length == 0) return NO;
    [self _lock];
    NSMutableDictionary *info = _manifest[key];
    if (info) [self _removeEntryLocked:key info:info];
    [self _unlock];
    return YES;
}

- (BOOL)removeItemForKeys:(NSArray<NSString *> *)keys {
    if (keys.count == 0) return NO;
    [self _lock];
    for (NSString *key in keys) {
        NSMutableDictionary *info = _manifest[key];
        if (info) [self _removeEntryLocked:key info:info];
    }
    [self _unlock];
    return YES;
}

- (BOOL)removeItemsLargerThanSize:(int)size {
    if (size == INT_MAX) return YES;
    if (size <= 0) return [self removeAllItems];

    // each file is deleted exactly once, together with its entry
    [self _lock];
    for (NSString *key in _manifest.allKeys) {
        NSMutableDictionary *info = _manifest[key];
        if ([info[kInfoSize] longLongValue] > size) [self _removeEntryLocked:key info:info];
    }
    [self _unlock];
    return YES;
}

- (BOOL)removeitemsEarlierThanTime:(int)time {
    if (time <= 0) return YES;
    if (time == INT_MAX) return [self removeAllItems];

    [self _lock];
    for (NSString *key in _manifest.allKeys) {
        NSMutableDictionary *info = _manifest[key];
        if ([info[kInfoAccessTime] intValue] < time) [self _removeEntryLocked:key info:info];
    }
    [self _unlock];
    return YES;
}

- (BOOL)removeItemsToFitSize:(int)maxSize {
    if (maxSize == INT_MAX) return YES;
    if (maxSize <= 0) return [self removeAllItems];

    [self _lock];
    if (_totalSize > maxSize) {
        // sort once, delete in memory, one deferred manifest write
        for (NSString *key in [self _keysOrderByAccessTimeAscLocked]) {
            if (_totalSize <= maxSize) break;
            [self _removeEntryLocked:key info:_manifest[key]];
        }
    }
    [self _unlock];
    return YES;
}

- (BOOL)removeItemsToFitCount:(int)maxCount {
    if (maxCount == INT_MAX) return YES;
    if (maxCount <= 0) return [self removeAllItems];

    [self _lock];
    if ((int)_manifest.count > maxCount) {
        for (NSString *key in [self _keysOrderByAccessTimeAscLocked]) {
            if ((int)_manifest.count <= maxCount) break;
            [self _removeEntryLocked:key info:_manifest[key]];
        }
    }
    [self _unlock];
    return YES;
}

- (BOOL)removeAllItems {
    [self _reset];
    return YES;
}

- (void)removeAllItemsWithProgressBlock:(nullable void(^)(int removeCount, int totalCount))progress
                               endBlock:(nullable void(^)(BOOL error))end {
    [self _lock];
    NSArray<NSString *> *keys = _manifest.allKeys;
    [self _unlock];

    int total = (int)keys.count;
    if (total <= 0) {
        if (end) end(NO);
        return;
    }

    // the callbacks run without the lock held, so they may use the storage
    int removed = 0;
    for (NSString *key in keys) {
        [self _lock];
        NSMutableDictionary *info = _manifest[key];
        if (info) [self _removeEntryLocked:key info:info];
        [self _unlock];
        removed++;
        if (progress && removed % 32 == 0) progress(removed, total);
    }
    if (progress && removed % 32 != 0) progress(removed, total);
    if (end) end(NO);
}

#pragma mark - Get Items

- (nullable HJKVStorageItem *)getItemForKey:(NSString *)key {
    return [self _itemForKey:key readValue:YES readExt:YES updateAccess:YES];
}

- (nullable HJKVStorageItem *)getItemInfoForKey:(NSString *)key {
    return [self _itemForKey:key readValue:NO readExt:YES updateAccess:NO];
}

- (nullable NSData *)getItemExtendedDataForKey:(NSString *)key {
    return [self _itemForKey:key readValue:NO checkValue:YES readExt:YES updateAccess:YES].extendedData;
}

- (nullable NSData *)getItemValueForKey:(NSString *)key {
    return [self _itemForKey:key readValue:YES readExt:NO updateAccess:YES].value;
}

- (nullable NSArray<HJKVStorageItem *> *)getItemsForKeys:(NSArray<NSString *> *)keys {
    if (keys.count == 0) return nil;

    NSMutableArray *items = [NSMutableArray new];
    for (NSString *key in keys) {
        HJKVStorageItem *item = [self getItemForKey:key];
        if (item) [items addObject:item];
    }
    return items.count ? items : nil;
}

- (nullable NSArray<HJKVStorageItem *> *)getItemInfoForKeys:(NSArray<NSString *> *)keys {
    if (keys.count == 0) return nil;

    NSMutableArray *items = [NSMutableArray new];
    for (NSString *key in keys) {
        HJKVStorageItem *item = [self getItemInfoForKey:key];
        if (item) [items addObject:item];
    }
    return items;
}

- (nullable NSDictionary<NSString *, NSData *> *)getItemValueForKeys:(NSArray<NSString *> *)keys {
    NSArray *items = [self getItemsForKeys:keys];
    NSMutableDictionary *kv = [NSMutableDictionary new];
    for (HJKVStorageItem *item in items) {
        if (item.key && item.value) {
            [kv setObject:item.value forKey:item.key];
        }
    }
    return kv.count ? kv : nil;
}

#pragma mark - Get Storage Status

- (BOOL)itemExistForKey:(NSString *)key {
    if (key.length == 0) return NO;
    [self _lock];
    BOOL exists = _manifest[key] != nil;
    [self _unlock];
    return exists;
}

- (int)getItemsCount {
    [self _lock];
    int count = (int)_manifest.count;
    [self _unlock];
    return count;
}

- (int)getItemsSize {
    [self _lock];
    int64_t total = _totalSize;
    [self _unlock];
    return total > INT_MAX ? INT_MAX : (int)total;
}

@end
