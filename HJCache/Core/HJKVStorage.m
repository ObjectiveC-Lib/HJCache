//
//  HJKVStorage.m
//  HJCache
//
//  Created by navy on 2019/3/1.
//
//  An SQLite index (`manifest.sqlite`, same table as HJCache 1.0.x) plus a directory of data files.
//  Small values are stored inline as blobs, large ones as files (see HJKVStorageType).
//
//  Linking
//  -------
//  The system SQLite is loaded at runtime (dlopen + dlsym) instead of being linked:
//  - no `-lsqlite3` in the podspec / Package.swift, and no `#import <sqlite3.h>` (with clang modules on,
//    that import alone adds an autolink `-lsqlite3` to the object file);
//  - in a static link, a `-lsqlite3` placed before a static SQLCipher (WCDB, FMDB/SQLCipher, ...) makes
//    SQLCipher's own calls bind to the system library without any warning, i.e. its databases silently
//    lose encryption. Loading at runtime keeps HJCache out of the app's symbol resolution entirely:
//    HJCache always talks to /usr/lib/libsqlite3.dylib, the app's SQLite (if any) is left alone.
//  Two SQLite copies in one process are fine as long as they never open the same database file.
//

#import "HJKVStorage.h"
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <time.h>
#import <sys/stat.h>
#import <pthread/pthread.h>
#import <stdatomic.h>
#import <errno.h>
#import <fcntl.h>
#import <unistd.h>
#import <sys/mman.h>
#import <dirent.h>

#pragma mark - Minimal SQLite API (resolved at runtime)

typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
typedef void (*sqlite3_destructor_type)(void *);

#define HJ_SQLITE_OK 0
#define HJ_SQLITE_ROW 100
#define HJ_SQLITE_DONE 101
#define HJ_SQLITE_OPEN_READWRITE 0x00000002
#define HJ_SQLITE_OPEN_CREATE 0x00000004
#define HJ_SQLITE_OPEN_NOMUTEX 0x00008000
#define HJ_SQLITE_STATIC ((sqlite3_destructor_type)0)
#define HJ_SQLITE_TRANSIENT ((sqlite3_destructor_type)-1)

typedef struct {
    int (*open_v2)(const char *, sqlite3 **, int, const char *);
    int (*close_v2)(sqlite3 *);
    int (*exec)(sqlite3 *, const char *, int (*)(void *, int, char **, char **), void *, char **);
    void (*free)(void *);
    int (*prepare_v2)(sqlite3 *, const char *, int, sqlite3_stmt **, const char **);
    int (*reset)(sqlite3_stmt *);
    int (*clear_bindings)(sqlite3_stmt *);
    int (*finalize)(sqlite3_stmt *);
    int (*step)(sqlite3_stmt *);
    int (*bind_text)(sqlite3_stmt *, int, const char *, int, sqlite3_destructor_type);
    int (*bind_int)(sqlite3_stmt *, int, int);
    int (*bind_int64)(sqlite3_stmt *, int, int64_t);
    int (*bind_blob)(sqlite3_stmt *, int, const void *, int, sqlite3_destructor_type);
    const unsigned char *(*column_text)(sqlite3_stmt *, int);
    int (*column_int)(sqlite3_stmt *, int);
    int64_t (*column_int64)(sqlite3_stmt *, int);
    const void *(*column_blob)(sqlite3_stmt *, int);
    int (*column_bytes)(sqlite3_stmt *, int);
    const char *(*errmsg)(sqlite3 *);
    int (*wal_checkpoint_v2)(sqlite3 *, const char *, int, int *, int *);
} HJSQLiteAPI;

/// The system SQLite, or NULL if it cannot be loaded.
static const HJSQLiteAPI *HJSQLite(void) {
    static HJSQLiteAPI api;
    static const HJSQLiteAPI *result = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // RTLD_LOCAL: nothing of it is added to the global symbol scope.
        void *handle = dlopen("/usr/lib/libsqlite3.dylib", RTLD_LAZY | RTLD_LOCAL);
        if (!handle) {
            NSLog(@"HJKVStorage: cannot load the system sqlite: %s", dlerror());
            return;
        }
        BOOL ok = YES;
#define HJ_SQLITE_LOAD(field, name) \
        *(void **)(&api.field) = dlsym(handle, name); \
        if (!api.field) { NSLog(@"HJKVStorage: missing sqlite symbol %s", name); ok = NO; }
        HJ_SQLITE_LOAD(open_v2, "sqlite3_open_v2")
        HJ_SQLITE_LOAD(close_v2, "sqlite3_close_v2")
        HJ_SQLITE_LOAD(exec, "sqlite3_exec")
        HJ_SQLITE_LOAD(free, "sqlite3_free")
        HJ_SQLITE_LOAD(prepare_v2, "sqlite3_prepare_v2")
        HJ_SQLITE_LOAD(reset, "sqlite3_reset")
        HJ_SQLITE_LOAD(clear_bindings, "sqlite3_clear_bindings")
        HJ_SQLITE_LOAD(finalize, "sqlite3_finalize")
        HJ_SQLITE_LOAD(step, "sqlite3_step")
        HJ_SQLITE_LOAD(bind_text, "sqlite3_bind_text")
        HJ_SQLITE_LOAD(bind_int, "sqlite3_bind_int")
        HJ_SQLITE_LOAD(bind_int64, "sqlite3_bind_int64")
        HJ_SQLITE_LOAD(bind_blob, "sqlite3_bind_blob")
        HJ_SQLITE_LOAD(column_text, "sqlite3_column_text")
        HJ_SQLITE_LOAD(column_int, "sqlite3_column_int")
        HJ_SQLITE_LOAD(column_int64, "sqlite3_column_int64")
        HJ_SQLITE_LOAD(column_blob, "sqlite3_column_blob")
        HJ_SQLITE_LOAD(column_bytes, "sqlite3_column_bytes")
        HJ_SQLITE_LOAD(errmsg, "sqlite3_errmsg")
        HJ_SQLITE_LOAD(wal_checkpoint_v2, "sqlite3_wal_checkpoint_v2")
#undef HJ_SQLITE_LOAD
        if (ok) result = &api; // the handle stays open for the life of the process
    });
    return result;
}

#pragma mark - Constants

static const int kPathLengthMax = PATH_MAX - 64;
/// Data files larger than this are memory mapped instead of copied into memory.
static const int64_t kMappedReadThreshold = 1024 * 1024;
/// Leftover temp files (from a crash) older than this are removed at launch.
static const NSTimeInterval kStaleTempFileAge = 10 * 60;
static const NSTimeInterval kMinReopenInterval = 2.0;
static const int kMaxReopenCount = 8;
/// Inline values are copied in one go under the lock: anything larger must be a file.
static const int64_t kMaxInlineLength = 256 * 1024 * 1024;
/// Access times of reads are kept in memory and written in one transaction once this many are pending
/// (and before anything that depends on them: trims, flush, close).
static const NSUInteger kMaxPendingAccessTimes = 256;
/// The scan of the data files (see "Data file scan") starts this long after the storage is opened.
static const NSTimeInterval kDataScanDelay = 1.0;

static NSString *const kDBFileName = @"manifest.sqlite";
static NSString *const kDBShmFileName = @"manifest.sqlite-shm";
static NSString *const kDBWalFileName = @"manifest.sqlite-wal";
static NSString *const kDataDirectoryName = @"data";
static NSString *const kTrashDirectoryName = @"trash";
static NSString *const kTempDirectoryName = @"tmp";
static NSString *const kStorageVersionFileName = @"version";
/// Bump when the on-disk layout changes; older caches are wiped once.
/// 3: SQLite index (2.x used manifest.plist, 1.0.x had no version file).
static NSString *const kStorageVersion = @"3";
/// Left by 2.x (plist manifest).
static NSString *const kLegacyManifestFileName = @"manifest.plist";

static inline BOOL HJUnlink(NSString *path) {
    if (path.length == 0) return NO;
    return unlink(path.fileSystemRepresentation) == 0;
}

static inline BOOL HJRename(NSString *from, NSString *to) {
    if (from.length == 0 || to.length == 0) return NO;
    return rename(from.fileSystemRepresentation, to.fileSystemRepresentation) == 0;
}

/// Flushes an open file as `durability` asks (nothing for the default). NO if it could not be flushed.
static BOOL HJSyncFile(int fd, HJKVStorageDurability durability) {
    if (durability == HJKVStorageDurabilityDefault) return YES;
    // F_BARRIERFSYNC: the file's data is written before anything issued later (its row); F_FULLFSYNC: and the drive
    // flushes its cache. Both fall back to fsync where the file system does not have them.
    int command = durability == HJKVStorageDurabilityFull ? F_FULLFSYNC : F_BARRIERFSYNC;
    if (fcntl(fd, command) == 0) return YES;
    return fsync(fd) == 0;
}

/// Flushes the file at `path` (see HJSyncFile).
static BOOL HJSyncFileAtPath(NSString *path, HJKVStorageDurability durability) {
    if (durability == HJKVStorageDurabilityDefault) return YES;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return NO;
    BOOL ok = HJSyncFile(fd, durability);
    close(fd);
    return ok;
}

/// Writes `data` to a new file at `path` (which must not exist). Plain syscalls: cheaper than -[NSData writeToFile:].
/// `fileID`: the file's inode, which identifies the file in the index (see "File identity").
static BOOL HJWriteNewFile(NSString *path, NSData *data, uint64_t *fileID, HJKVStorageDurability durability) {
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (fd < 0) return NO;
    const uint8_t *bytes = data.bytes;
    size_t left = data.length;
    BOOL ok = YES;
    while (left > 0) {
        ssize_t written = write(fd, bytes, left);
        if (written < 0) {
            if (errno == EINTR) continue;
            ok = NO;
            break;
        }
        bytes += written;
        left -= (size_t)written;
    }
    if (ok) ok = HJSyncFile(fd, durability);
    struct stat st;
    if (ok && fileID) *fileID = fstat(fd, &st) == 0 ? (uint64_t)st.st_ino : 0;
    if (close(fd) != 0) ok = NO;
    if (!ok) unlink(path.fileSystemRepresentation);
    return ok;
}

static void HJUnmapData(void *bytes, NSUInteger length) {
    munmap(bytes, length);
}

/// Contents of a data file: small files are read with plain syscalls (cheaper than +[NSData dataWithContentsOfFile:]),
/// large ones are memory mapped (data files are never written in place, so a mapping stays valid).
/// `fileID` and `fileSize` are those of the file that was read. nil if it cannot be read.
static NSData *HJReadFile(NSString *path, uint64_t *fileID, int64_t *fileSize) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return nil;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0) {
        close(fd);
        return nil;
    }
    *fileID = (uint64_t)st.st_ino;
    *fileSize = (int64_t)st.st_size;
    size_t length = (size_t)st.st_size;
    if (st.st_size > kMappedReadThreshold) {
        void *bytes = mmap(NULL, length, PROT_READ, MAP_PRIVATE, fd, 0);
        close(fd);
        if (bytes == MAP_FAILED) return nil;
        return [[NSData alloc] initWithBytesNoCopy:bytes length:length deallocator:^(void *b, NSUInteger l) { HJUnmapData(b, l); }];
    }
    uint8_t *buffer = malloc(length);
    if (!buffer) {
        close(fd);
        return nil;
    }
    size_t total = 0;
    while (total < length) {
        ssize_t count = read(fd, buffer + total, length - total);
        if (count < 0) {
            if (errno == EINTR) continue;
            break;
        }
        if (count == 0) break; // data files are never written in place: should not happen
        total += (size_t)count;
    }
    close(fd);
    if (total != length) {
        free(buffer);
        return nil;
    }
    return [NSData dataWithBytesNoCopy:buffer length:length freeWhenDone:YES];
}

/// A small text file (the version file). nil with `*error` set (errno) if it cannot be read; ENOENT: there is none.
static NSString *HJReadSmallTextFile(NSString *path, int *error) {
    *error = 0;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        *error = errno;
        return nil;
    }
    char buffer[64];
    ssize_t count;
    do { count = read(fd, buffer, sizeof(buffer)); } while (count < 0 && errno == EINTR);
    int readError = count < 0 ? errno : 0;
    close(fd);
    if (count < 0) {
        *error = readError;
        return nil;
    }
    return [[NSString alloc] initWithBytes:buffer length:(NSUInteger)count encoding:NSUTF8StringEncoding] ?: @"";
}

/// SQLite primary result codes that mean the database file itself is damaged (or not a database): the only
/// errors for which a storage is wiped and started over. Anything else (cannot open, I/O error, disk full,
/// busy, no permission, e.g. data protection before the first unlock) may go away: nothing is removed.
/*
 File identity
 -------------
 A file write renames its temp file over the data file of the key (same name) and then updates the row, under the
 lock. A process killed between the two leaves the new file with the old row (old size, old extended data): the
 rename and the commit cannot be one atomic step. So each row also keeps the id (inode) of its data file, the one of
 the temp file that was renamed into place. A read checks it: a data file with another id is not the row's, and the
 row is dropped like one whose file is missing (a miss: the old value was replaced, the new write never committed).
 0 / NULL (rows of older versions, ids dropped after a restore): not checked.
 */
static inline BOOL HJFileIDMatches(uint64_t rowFileID, uint64_t fileID) {
    return rowFileID == 0 || rowFileID == fileID;
}

static inline BOOL HJSQLiteIsCorruption(int result) {
    int primary = result & 0xff;
    return primary == 11 /* SQLITE_CORRUPT */ || primary == 26 /* SQLITE_NOTADB */;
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

static inline NSString *HJColumnString(const HJSQLiteAPI *api, sqlite3_stmt *stmt, int column) {
    const char *text = (const char *)api->column_text(stmt, column);
    return (text && *text) ? [NSString stringWithUTF8String:text] : nil;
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

/// Merges the WAL into the database file on its own connection, so no checkpoint ever runs under the
/// storage lock (a checkpoint copies pages and syncs the file: milliseconds). Shared with the queue blocks.
@interface _HJKVCheckpointer : NSObject {
@public
    atomic_bool scheduled;
}
@end

@implementation _HJKVCheckpointer {
    const HJSQLiteAPI *_api;
    NSString *_dbPath;
    sqlite3 *_db;
    pthread_mutex_t _mutex;
    BOOL _invalidated;
}

- (instancetype)initWithAPI:(const HJSQLiteAPI *)api dbPath:(NSString *)dbPath {
    self = [super init];
    _api = api;
    _dbPath = dbPath.copy;
    pthread_mutex_init(&_mutex, NULL);
    return self;
}

- (void)dealloc {
    if (_db) _api->close_v2(_db);
    pthread_mutex_destroy(&_mutex);
}

/// PASSIVE: never blocks the storage's connection, copies what it can.
- (void)checkpoint {
    pthread_mutex_lock(&_mutex);
    if (!_invalidated) {
        if (!_db && _api->open_v2(_dbPath.fileSystemRepresentation, &_db, HJ_SQLITE_OPEN_READWRITE | HJ_SQLITE_OPEN_NOMUTEX, NULL) != HJ_SQLITE_OK) {
            if (_db) _api->close_v2(_db);
            _db = NULL;
        } else if (_db) {
            // a new connection finds out about the WAL only once it reads the database
            _api->exec(_db, "select count(*) from sqlite_master;", NULL, NULL, NULL);
        }
        if (_db) _api->wal_checkpoint_v2(_db, NULL, 0 /* SQLITE_CHECKPOINT_PASSIVE */, NULL, NULL);
    }
    pthread_mutex_unlock(&_mutex);
}

/// Closes the connection (the database is about to be deleted). `invalidate`: never open it again.
- (void)closeInvalidating:(BOOL)invalidate {
    pthread_mutex_lock(&_mutex);
    if (_db) _api->close_v2(_db);
    _db = NULL;
    if (invalidate) _invalidated = YES;
    pthread_mutex_unlock(&_mutex);
}

@end

/// A background checkpoint is scheduled after this many writes or bytes written since the last one.
static const int kCheckpointWriteCount = 128;
static const int64_t kCheckpointWriteBytes = 4 * 1024 * 1024;
/// After this long without a write, the WAL is checkpointed and truncated to zero bytes.
static const NSTimeInterval kIdleCheckpointDelay = 2;
/// A trim to a size or count schedules a checkpoint right away only when it removed at least this many items.
/// Small trims (HJDiskCache trims after each write that goes over a limit) are counted like any other write
/// (kCheckpointWriteCount / kCheckpointWriteBytes, then the idle checkpoint): a checkpoint per trim cost ~20%
/// of the write throughput of a burst over the limit.
static const NSUInteger kCheckpointAfterTrimCount = 32;
/// Rows removed per transaction (and lock hold) by trims and batch removals: see "Removals in batches".
static const NSUInteger kRemoveBatchSize = 256;
// The WAL is cut back to 4MB ("pragma journal_size_limit" in _dbInitialize) when SQLite restarts it, while writes keep coming.
#define HJ_SQLITE_CHECKPOINT_TRUNCATE 3

/*
 Threading
 ---------
 `_lock` guards the database connection, the running totals, and the metadata syscalls that must stay in
 step with the index (rename into place, move to trash). The bytes of data files are read and written
 outside of it:

 - a file write goes to a unique temp file first, then is renamed into place and indexed under the lock
   (concurrent writes of the same key: the last one to commit wins);
 - a file read takes the row under the lock and reads the file without it; if the file is gone, it checks
   the row again and drops it only if it still points to a missing file;
 - a removal only renames files into `trash/` under the lock; they are unlinked later on the trash queue.
 Inline values are copied in and out of the database under the lock. A read never writes to the database:
 its access time is kept in memory and written later in a batch (see kMaxPendingAccessTimes).
 */
@implementation HJKVStorage {
    const HJSQLiteAPI *_api;
    NSString *_dbPath;
    NSString *_dataPath;
    NSString *_trashPath;
    NSString *_tempPath;

    sqlite3 *_db;
    CFMutableDictionaryRef _stmtCache;
    NSTimeInterval _lastOpenErrorTime;
    int _openErrorCount;
    /// Result code of the last failed open / statement run by _dbOpen, _dbInitialize (tells corruption from the rest).
    int _lastSQLiteError;
    /// The storage could not be opened yet (see "Opening"): every access retries, at most every kMinReopenInterval.
    BOOL _needsStartup;
    /// HJKVStorageDurability; read without the lock by the file writes.
    atomic_int _durability;
    // Running totals of the index, so count and size are O(1). Kept in step by every write and delete once
    // loaded; loaded from the table (one scan) the first time they are needed after opening or after a failure,
    // not when opening: a cache is often opened at launch and asked for its totals only by a later trim.
    int64_t _itemCount;
    int64_t _itemSize;
    BOOL _totalsValid;
    /// key -> last access time not yet written to the table. A read never writes to the database.
    NSMutableDictionary<NSString *, NSNumber *> *_pendingAccess;
    _HJKVCheckpointer *_checkpointer;
    dispatch_queue_t _checkpointQueue;
    int _writesSinceCheckpoint;
    int64_t _bytesSinceCheckpoint;
    /// Counts writes, so an idle checkpoint can tell whether one came since it was scheduled.
    uint64_t _writeSerial;
    BOOL _idleCheckpointScheduled;
    BOOL _deallocating;

    NSFileManager *_fileManager;
    dispatch_queue_t _trashQueue;
    _HJKVTrashState *_trashState;
    BOOL _needsTrashEmpty;
    pthread_mutex_t _lock;
}

#pragma mark - Lock

- (void)_lock {
    pthread_mutex_lock(&_lock);
}

/// Unlocks, then (outside the lock) schedules emptying the trash if files were moved into it.
- (void)_unlock {
    BOOL emptyTrash = _needsTrashEmpty;
    _needsTrashEmpty = NO;
    pthread_mutex_unlock(&_lock);
    if (emptyTrash) [self _fileEmptyTrashInBackground];
}

#pragma mark - Files

- (NSString *)_filePathForName:(NSString *)filename {
    return [_dataPath stringByAppendingPathComponent:filename];
}

/// Moves a data file out of the data directory (call with `_lock` held). It is unlinked in the background.
- (void)_trashFileNamedLocked:(NSString *)filename {
    if (filename.length == 0) return;
    NSString *path = [self _filePathForName:filename];
    NSString *target = [_trashPath stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    if (HJRename(path, target)) {
        _needsTrashEmpty = YES;
    } else if (errno != ENOENT) {
        HJUnlink(path); // e.g. the trash directory is gone: fall back to deleting in place
    }
}

- (NSString *)_newTempPath {
    return [_tempPath stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
}

/// Writes `data` to a new temp file (no lock needed). Returns its path (and the file's id), or nil.
- (NSString *)_writeTempData:(NSData *)data fileID:(uint64_t *)fileID {
    NSString *path = [self _newTempPath];
    HJKVStorageDurability durability = self.durability;
    if (HJWriteNewFile(path, data, fileID, durability)) return path;
    // the tmp directory may have been removed behind our back
    [_fileManager createDirectoryAtPath:_tempPath withIntermediateDirectories:YES attributes:nil error:NULL];
    return HJWriteNewFile(path, data, fileID, durability) ? path : nil;
}

- (void)_fileMoveAllToTrash {
    NSString *tmpPath = [_trashPath stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    if (![_fileManager moveItemAtPath:_dataPath toPath:tmpPath error:nil]) {
        [_fileManager removeItemAtPath:_dataPath error:NULL];
    }
    // the data directory must exist afterwards in any case
    [_fileManager createDirectoryAtPath:_dataPath withIntermediateDirectories:YES attributes:nil error:NULL];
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
        for (NSString *name in [manager contentsOfDirectoryAtPath:trashPath error:NULL]) {
            [manager removeItemAtPath:[trashPath stringByAppendingPathComponent:name] error:NULL];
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

#pragma mark - DB (call with _lock held)

- (BOOL)_dbOpen {
    if (_db) return YES;
    int result = _api->open_v2(_dbPath.fileSystemRepresentation, &_db,
                               HJ_SQLITE_OPEN_READWRITE | HJ_SQLITE_OPEN_CREATE | HJ_SQLITE_OPEN_NOMUTEX, NULL);
    if (result == HJ_SQLITE_OK) {
        CFDictionaryKeyCallBacks keyCallbacks = kCFCopyStringDictionaryKeyCallBacks;
        CFDictionaryValueCallBacks valueCallbacks = {0};
        _stmtCache = CFDictionaryCreateMutable(CFAllocatorGetDefault(), 0, &keyCallbacks, &valueCallbacks);
        _lastOpenErrorTime = 0;
        _openErrorCount = 0;
        return YES;
    }
    if (_db) _api->close_v2(_db);
    _db = NULL;
    _lastSQLiteError = result;
    _lastOpenErrorTime = CACurrentMediaTime();
    _openErrorCount++;
    if (_errorLogsEnabled) NSLog(@"%s line:%d sqlite open failed (%d).", __FUNCTION__, __LINE__, result);
    return NO;
}

- (void)_dbClose {
    if (_db) [self _dbFlushAccessTimes];
    [_pendingAccess removeAllObjects];
    _itemCount = 0;
    _itemSize = 0;
    _totalsValid = NO;
    if (!_db) return;
    if (_stmtCache) {
        CFIndex count = CFDictionaryGetCount(_stmtCache);
        if (count > 0) {
            const void **values = malloc(sizeof(void *) * count);
            CFDictionaryGetKeysAndValues(_stmtCache, NULL, values);
            for (CFIndex i = 0; i < count; i++) _api->finalize((sqlite3_stmt *)values[i]);
            free(values);
        }
        CFRelease(_stmtCache);
        _stmtCache = NULL;
    }
    // close_v2: the connection is released once nothing uses it any more (never fails with BUSY)
    int result = _api->close_v2(_db);
    if (result != HJ_SQLITE_OK && _errorLogsEnabled) {
        NSLog(@"%s line:%d sqlite close failed (%d).", __FUNCTION__, __LINE__, result);
    }
    _db = NULL;
}

- (BOOL)_dbInitialize {
    // wal_autocheckpoint = 0: checkpoints run on the checkpointer's connection, outside of the lock
    // journal_size_limit (4MB): a WAL that grew during a burst of writes does not keep its size forever
    // busy_timeout: the checkpointer's connection can hold a WAL lock for a moment; without a busy handler a write
    // that comes then fails at once with SQLITE_BUSY and the item is lost. Waits for it instead (bounded).
    NSString *sql = @"pragma busy_timeout = 1000; pragma journal_mode = wal; pragma synchronous = normal; "
                    "pragma wal_autocheckpoint = 0; pragma journal_size_limit = 4194304; "
                    "create table if not exists manifest (key text, filename text, size integer, inline_data blob, "
                    "modification_time integer, last_access_time integer, extended_data blob, primary key(key)); "
                    "create index if not exists last_access_time_idx on manifest(last_access_time);"
                    "create table if not exists hj_meta (name text primary key, value integer);";
    _totalsValid = NO; // loaded when first needed (_dbEnsureTotals)
    if (![self _dbExecute:sql]) return NO;
    if (![self _dbApplyDurability]) return NO;
    // file_id (see "File identity"): added to the table of older versions, which ignore it (and leave it NULL)
    sqlite3_stmt *probe = NULL;
    if (_api->prepare_v2(_db, "select file_id from manifest limit 0;", -1, &probe, NULL) == HJ_SQLITE_OK) {
        _api->finalize(probe);
    } else {
        if (probe) _api->finalize(probe);
        if (![self _dbExecute:@"alter table manifest add column file_id integer;"]) return NO;
    }
    return [self _dbCheckFileIdentityBase];
}

/// The file ids in the index are inodes: they only mean something on the file system that wrote them. A restore from
/// a backup or a move to another device recreates every file (new inodes): then the database file has a new inode too,
/// and the stored ids are dropped (the rows are kept; their files are checked by size only until rewritten).
- (BOOL)_dbCheckFileIdentityBase {
    struct stat st;
    if (stat(_dbPath.fileSystemRepresentation, &st) != 0) return YES;
    int64_t dbFileID = (int64_t)st.st_ino;
    sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select value from hj_meta where name = 'db_file_id';"];
    if (!stmt) return NO;
    int result = _api->step(stmt);
    BOOL found = result == HJ_SQLITE_ROW;
    int64_t stored = found ? _api->column_int64(stmt, 0) : 0;
    _api->reset(stmt);
    if (result != HJ_SQLITE_ROW && result != HJ_SQLITE_DONE) {
        _lastSQLiteError = result;
        return NO;
    }
    if (found && stored == dbFileID) return YES;
    if (found && ![self _dbExecute:@"update manifest set file_id = null where file_id is not null;"]) return NO;
    const HJSQLiteAPI *api = _api;
    return [self _dbRun:@"insert or replace into hj_meta (name, value) values ('db_file_id', ?1);" bind:^(sqlite3_stmt *s) {
        api->bind_int64(s, 1, dbFileID);
    }];
}

/// The database's part of `durability` (call with `_lock` held, on an open connection).
- (BOOL)_dbApplyDurability {
    if (self.durability == HJKVStorageDurabilityFull) {
        return [self _dbExecute:@"pragma synchronous = full; pragma fullfsync = 1; pragma checkpoint_fullfsync = 1;"];
    }
    return [self _dbExecute:@"pragma synchronous = normal; pragma fullfsync = 0; pragma checkpoint_fullfsync = 0;"];
}

- (HJKVStorageDurability)durability {
    return (HJKVStorageDurability)atomic_load(&_durability);
}

- (void)setDurability:(HJKVStorageDurability)durability {
    if (durability > HJKVStorageDurabilityFull) return;
    [self _lock];
    atomic_store(&_durability, (int)durability);
    if (_db) [self _dbApplyDurability];
    [self _unlock];
}

/*
 Opening
 -------
 A storage is wiped only when its layout is older (a version file that says so, or none: 1.0.x / 2.x) or when SQLite
 says the database file is damaged (SQLITE_CORRUPT / SQLITE_NOTADB). Any other failure may be temporary and loses
 nothing: no permission (data protection before the first unlock, or NSFileProtectionComplete while locked), disk full,
 I/O error, a lock held by another process. Then the storage is created anyway, unopened: reads miss, writes fail, and
 each access tries again (at most every kMinReopenInterval) until it opens.
 */

/// The checks of a launch (call with `_lock` held): version, then the database. YES when open.
- (BOOL)_startupOpenLocked {
    NSString *versionPath = [_path stringByAppendingPathComponent:kStorageVersionFileName];
    int error = 0;
    NSString *oldVersion = HJReadSmallTextFile(versionPath, &error);
    if (!oldVersion && error != ENOENT) {
        if (_errorLogsEnabled) NSLog(@"HJKVStorage: %@ cannot be read now (errno %d); nothing is removed, it is opened later.", versionPath, error);
        return NO;
    }
    if (![oldVersion isEqualToString:kStorageVersion]) {
        // The layout changed (2.x plist manifest, 1.0.x without version file): wipe the old cache once.
        HJUnlink([_path stringByAppendingPathComponent:kLegacyManifestFileName]);
        if (![self _resetLocked]) return NO;
        [kStorageVersion writeToFile:versionPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return YES;
    }
    _lastSQLiteError = 0;
    if ([self _dbOpen] && [self _dbInitialize]) return YES;
    int result = _lastSQLiteError;
    [self _dbClose];
    if (HJSQLiteIsCorruption(result)) {
        if (_errorLogsEnabled) NSLog(@"HJKVStorage: %@ is damaged (%d): starting over.", _dbPath, result);
        return [self _resetLocked];
    }
    if (_errorLogsEnabled) NSLog(@"HJKVStorage: %@ cannot be opened now (%d); nothing is removed, it is opened later.", _dbPath, result);
    return NO;
}

/// Reopens a connection that failed earlier (not too often).
- (BOOL)_dbCheck {
    if (_db) return YES;
    if (_needsStartup) {
        if (CACurrentMediaTime() - _lastOpenErrorTime < kMinReopenInterval) return NO;
        if ([self _startupOpenLocked]) {
            _needsStartup = NO;
            [self _didOpenLocked];
            return YES;
        }
        _lastOpenErrorTime = CACurrentMediaTime();
        return NO;
    }
    if (_openErrorCount >= kMaxReopenCount) return NO;
    if (CACurrentMediaTime() - _lastOpenErrorTime < kMinReopenInterval) return NO;
    if ([self _dbOpen] && [self _dbInitialize]) return YES;
    [self _dbClose];
    return NO;
}

- (BOOL)_dbExecute:(NSString *)sql {
    if (sql.length == 0 || !_db) return NO;
    char *error = NULL;
    int result = _api->exec(_db, sql.UTF8String, NULL, NULL, &error);
    if (result != HJ_SQLITE_OK) _lastSQLiteError = result;
    if (error) {
        if (_errorLogsEnabled) NSLog(@"%s line:%d sqlite exec error (%d): %s", __FUNCTION__, __LINE__, result, error);
        _api->free(error);
    }
    return result == HJ_SQLITE_OK;
}

/// A cached statement, reset and with no bindings.
- (sqlite3_stmt *)_dbPrepareStmt:(NSString *)sql {
    if (![self _dbCheck] || !_stmtCache) return NULL;
    sqlite3_stmt *stmt = (sqlite3_stmt *)CFDictionaryGetValue(_stmtCache, (__bridge const void *)sql);
    if (!stmt) {
        int result = _api->prepare_v2(_db, sql.UTF8String, -1, &stmt, NULL);
        if (result != HJ_SQLITE_OK) {
            if (_errorLogsEnabled) NSLog(@"%s line:%d sqlite stmt prepare error (%d): %s", __FUNCTION__, __LINE__, result, _api->errmsg(_db));
            return NULL;
        }
        CFDictionarySetValue(_stmtCache, (__bridge const void *)sql, stmt);
    } else {
        _api->reset(stmt);
        // bindings survive a reset: an optional parameter left unbound must be NULL, not the last value
        _api->clear_bindings(stmt);
    }
    return stmt;
}

/// Runs a cached statement that returns no rows. `bind` may be nil.
- (BOOL)_dbRun:(NSString *)sql bind:(void (^)(sqlite3_stmt *stmt))bind {
    sqlite3_stmt *stmt = [self _dbPrepareStmt:sql];
    if (!stmt) return NO;
    if (bind) bind(stmt);
    int result = _api->step(stmt);
    _api->reset(stmt); // releases the statement's read/write lock right away
    if (result != HJ_SQLITE_DONE) {
        if (_errorLogsEnabled) NSLog(@"%s line:%d sqlite step error (%d): %s", __FUNCTION__, __LINE__, result, _api->errmsg(_db));
        return NO;
    }
    return YES;
}

/// Loads the running totals from the table (one scan) if they are not loaded. Returns NO on error (totals 0).
- (BOOL)_dbEnsureTotals {
    if (_totalsValid) return YES;
    _itemCount = 0;
    _itemSize = 0;
    if (![self _dbCheck]) return NO;
    sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select count(*), ifnull(sum(size), 0) from manifest;"];
    if (!stmt) return NO;
    if (_api->step(stmt) == HJ_SQLITE_ROW) {
        int64_t count = _api->column_int64(stmt, 0);
        int64_t size = _api->column_int64(stmt, 1);
        if (count >= 0 && size >= 0) {
            _itemCount = count;
            _itemSize = size;
            _totalsValid = YES;
        }
    }
    _api->reset(stmt);
    return _totalsValid;
}

/// Size and data file of `key`'s row. Returns NO if there is none (or on error).
- (BOOL)_dbRowForKey:(NSString *)key size:(int64_t *)size filename:(NSString **)filename {
    return [self _dbRowForKey:key size:size filename:filename fileID:NULL];
}

/// Also the id of the row's data file (0: unknown, see "File identity").
- (BOOL)_dbRowForKey:(NSString *)key size:(int64_t *)size filename:(NSString **)filename fileID:(uint64_t *)fileID {
    sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select size, filename, inline_data is null, file_id from manifest where key = ?1;"];
    if (!stmt) return NO;
    _api->bind_text(stmt, 1, key.UTF8String, -1, HJ_SQLITE_TRANSIENT);
    BOOL found = _api->step(stmt) == HJ_SQLITE_ROW;
    if (found) {
        if (size) *size = _api->column_int64(stmt, 0);
        // only a row without an inline value owns a data file
        BOOL ownsFile = _api->column_int(stmt, 2) != 0;
        if (filename) *filename = ownsFile ? HJColumnString(_api, stmt, 1) : nil;
        if (fileID) *fileID = ownsFile ? (uint64_t)_api->column_int64(stmt, 3) : 0;
    }
    _api->reset(stmt);
    return found;
}

/// Inserts or replaces a row and updates the totals. `inlineValue` nil: the value is the data file `filename`.
/// Returns the data file of the replaced row (if any) in `oldFile`.
- (BOOL)_dbSaveKey:(NSString *)key
              size:(int64_t)size
       inlineValue:(NSData *)inlineValue
          filename:(NSString *)filename
            fileID:(uint64_t)fileID
      extendedData:(NSData *)extendedData
           oldFile:(NSString **)oldFile {
    const HJSQLiteAPI *api = _api;
    int timestamp = (int)time(NULL);
    int64_t oldSize = 0;
    NSString *oldFilename = nil;
    BOOL existed = [self _dbRowForKey:key size:&oldSize filename:&oldFilename];
    BOOL ok = [self _dbRun:@"insert or replace into manifest (key, filename, size, inline_data, modification_time, last_access_time, extended_data, file_id) values (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8);"
                      bind:^(sqlite3_stmt *stmt) {
        api->bind_text(stmt, 1, key.UTF8String, -1, HJ_SQLITE_TRANSIENT);
        if (filename.length) api->bind_text(stmt, 2, filename.UTF8String, -1, HJ_SQLITE_TRANSIENT);
        api->bind_int64(stmt, 3, size); // 64-bit: a value can be larger than 2GB (the column is an SQLite integer)
        if (inlineValue) api->bind_blob(stmt, 4, inlineValue.bytes, (int)inlineValue.length, HJ_SQLITE_STATIC);
        api->bind_int(stmt, 5, timestamp);
        api->bind_int(stmt, 6, timestamp);
        if (extendedData.length) api->bind_blob(stmt, 7, extendedData.bytes, (int)extendedData.length, HJ_SQLITE_STATIC);
        if (!inlineValue && fileID) api->bind_int64(stmt, 8, (int64_t)fileID);
    }];
    if (!ok) return NO;
    [_pendingAccess removeObjectForKey:key];
    [self _noteWriteLocked:(int64_t)inlineValue.length + (int64_t)extendedData.length + 128];
    if (!_totalsValid) {
        // loaded later, from the table
    } else if (existed) {
        _itemSize += size - oldSize;
    } else {
        _itemCount++;
        _itemSize += size;
    }
    if (oldFile) *oldFile = oldFilename;
    return YES;
}

/// Deletes the row of `key`, trashes its data file, updates the totals. YES also if there was nothing to delete.
- (BOOL)_dbRemoveKeyLocked:(NSString *)key {
    const HJSQLiteAPI *api = _api;
    int64_t size = 0;
    NSString *filename = nil;
    if (![self _dbRowForKey:key size:&size filename:&filename]) return _db != NULL;
    BOOL ok = [self _dbRun:@"delete from manifest where key = ?1;" bind:^(sqlite3_stmt *stmt) {
        api->bind_text(stmt, 1, key.UTF8String, -1, HJ_SQLITE_TRANSIENT);
    }];
    if (!ok) return NO;
    [_pendingAccess removeObjectForKey:key];
    [self _noteWriteLocked:128];
    if (_totalsValid) {
        _itemCount = MAX(0, _itemCount - 1);
        _itemSize = MAX(0, _itemSize - size);
    }
    [self _trashFileNamedLocked:filename];
    return YES;
}

/// Deletes several rows in one transaction (one WAL commit).
- (BOOL)_dbRemoveKeysLocked:(NSArray<NSString *> *)keys {
    if (keys.count == 0) return YES;
    if (keys.count == 1) return [self _dbCheck] && [self _dbRemoveKeyLocked:keys.firstObject];
    if (![self _dbCheck] || ![self _dbExecute:@"begin immediate;"]) return NO;
    BOOL ok = YES;
    for (NSString *key in keys) {
        if (![self _dbRemoveKeyLocked:key]) { ok = NO; break; }
    }
    if (ok) ok = [self _dbExecute:@"commit;"];
    if (!ok) {
        // files already trashed stay trashed: their rows are dropped when next read
        [self _dbExecute:@"rollback;"];
        _totalsValid = NO; // reloaded from the table when next needed
    }
    return ok;
}

/// Records an access in memory. Returns the access time.
- (int)_touchKeyLocked:(NSString *)key {
    int timestamp = (int)time(NULL);
    _pendingAccess[key] = @(timestamp);
    if (_pendingAccess.count >= kMaxPendingAccessTimes) [self _dbFlushAccessTimes];
    return timestamp;
}

/// Writes the pending access times in one transaction.
- (void)_dbFlushAccessTimes {
    if (_pendingAccess.count == 0 || !_db) return;
    const HJSQLiteAPI *api = _api;
    BOOL inTransaction = [self _dbExecute:@"begin immediate;"];
    [_pendingAccess enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSNumber *time, BOOL *stop) {
        [self _dbRun:@"update manifest set last_access_time = ?1 where key = ?2;" bind:^(sqlite3_stmt *stmt) {
            api->bind_int(stmt, 1, time.intValue);
            api->bind_text(stmt, 2, key.UTF8String, -1, HJ_SQLITE_TRANSIENT);
        }];
    }];
    if (inTransaction && ![self _dbExecute:@"commit;"]) [self _dbExecute:@"rollback;"];
    [self _noteWriteLocked:(int64_t)_pendingAccess.count * 64];
    [_pendingAccess removeAllObjects];
}

/// Keys matching a query with one integer parameter, or nil on error.
- (NSMutableArray<NSString *> *)_dbKeysForSQL:(NSString *)sql int64Param:(int64_t)param {
    sqlite3_stmt *stmt = [self _dbPrepareStmt:sql];
    if (!stmt) return nil;
    _api->bind_int64(stmt, 1, param);
    NSMutableArray *keys = [NSMutableArray new];
    while (_api->step(stmt) == HJ_SQLITE_ROW) {
        NSString *key = HJColumnString(_api, stmt, 0);
        if (key) [keys addObject:key];
    }
    _api->reset(stmt);
    return keys;
}

/// Keys, least recently accessed first, with their sizes. Stops when `block` returns NO.
- (void)_dbEnumerateByAccessTime:(BOOL (^)(NSString *key, int64_t size))block {
    [self _dbFlushAccessTimes];
    sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select key, size from manifest order by last_access_time asc;"];
    if (!stmt) return;
    while (_api->step(stmt) == HJ_SQLITE_ROW) {
        NSString *key = HJColumnString(_api, stmt, 0);
        if (key && !block(key, _api->column_int64(stmt, 1))) break;
    }
    _api->reset(stmt);
}

/// Schedules a checkpoint on the checkpointer's connection (call with `_lock` held; coalesced).
- (void)_scheduleCheckpointLocked {
    [self _scheduleIdleCheckpointLocked];
    _writesSinceCheckpoint = 0;
    _bytesSinceCheckpoint = 0;
    _HJKVCheckpointer *checkpointer = _checkpointer;
    if (atomic_exchange(&checkpointer->scheduled, true)) return;
    dispatch_async(_checkpointQueue, ^{
        atomic_store(&checkpointer->scheduled, false);
        [checkpointer checkpoint];
    });
}

/// Once writes stop for kIdleCheckpointDelay, checkpoints the WAL and truncates it (call with `_lock` held; coalesced).
/// Without it a WAL keeps the largest size it ever reached, on disk and in the recovery work of the next launch.
- (void)_scheduleIdleCheckpointLocked {
    _writeSerial++;
    if (_idleCheckpointScheduled || _deallocating) return;
    _idleCheckpointScheduled = YES;
    [self _dispatchIdleCheckpointLocked];
}

- (void)_dispatchIdleCheckpointLocked {
    uint64_t serial = _writeSerial;
    __weak HJKVStorage *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kIdleCheckpointDelay * NSEC_PER_SEC)), _checkpointQueue, ^{
        [weakSelf _idleCheckpointAfterWrite:serial];
    });
}

/// Runs on the checkpoint queue.
- (void)_idleCheckpointAfterWrite:(uint64_t)serial {
    [self _lock];
    if (_writeSerial != serial) {
        // still writing: look again later
        [self _dispatchIdleCheckpointLocked];
        [self _unlock];
        return;
    }
    _idleCheckpointScheduled = NO;
    [self _unlock];
    // copies the pages without holding the lock
    [_checkpointer checkpoint];
    [self _lock];
    // Only if nothing was written meanwhile (a write schedules its own idle checkpoint). Under the lock this
    // connection writes nothing, so the checkpoint has little left to copy; it syncs the database file before
    // emptying the WAL. The checkpointer's connection is usually idle here (its scheduled checkpoints run on this
    // queue); only a flushManifest from another thread can overlap, and then this waits for its PASSIVE copy
    // (milliseconds; at most the busy timeout, after which the truncate is skipped).
    if (_db && _writeSerial == serial && !_deallocating) {
        _api->wal_checkpoint_v2(_db, NULL, HJ_SQLITE_CHECKPOINT_TRUNCATE, NULL, NULL);
        _writesSinceCheckpoint = 0;
        _bytesSinceCheckpoint = 0;
    }
    [self _unlock];
}

/// Counts a committed write (call with `_lock` held).
- (void)_noteWriteLocked:(int64_t)bytes {
    [self _scheduleIdleCheckpointLocked];
    _writesSinceCheckpoint++;
    _bytesSinceCheckpoint += bytes;
    if (_writesSinceCheckpoint >= kCheckpointWriteCount || _bytesSinceCheckpoint >= kCheckpointWriteBytes) {
        [self _scheduleCheckpointLocked];
    }
}

/// Wipes everything (call with `_lock` held): database and data files. Reopens the database.
- (BOOL)_resetLocked {
    [_pendingAccess removeAllObjects]; // nothing to keep
    [_checkpointer closeInvalidating:NO];
    [self _dbClose];
    for (NSString *name in @[kDBFileName, kDBShmFileName, kDBWalFileName]) {
        HJUnlink([_path stringByAppendingPathComponent:name]);
    }
    [self _fileMoveAllToTrash];
    _needsTrashEmpty = YES;
    _openErrorCount = 0;
    BOOL ok = [self _dbOpen] && [self _dbInitialize];
    if (ok) {
        // a new, empty database: nothing to scan for the totals
        _itemCount = 0;
        _itemSize = 0;
        _totalsValid = YES;
        _needsStartup = NO; // nothing left to check (removeAllItems while unopened)
    } else {
        [self _dbClose];
    }
    return ok;
}

#pragma mark - Items

- (BOOL)_storesFileForFilename:(NSString *)filename {
    return _type != HJKVStorageTypeSQLite && filename.length > 0;
}

/// Moves the temp file into place as `filename` and indexes it. Consumes the temp file.
- (BOOL)_commitFileWithKey:(NSString *)key tempPath:(NSString *)tempPath size:(int64_t)size fileID:(uint64_t)fileID
                  filename:(NSString *)filename extendedData:(NSData *)extendedData {
    NSString *newPath = [self _filePathForName:filename];
    [self _lock];
    if (![self _dbCheck] || !HJRename(tempPath, newPath)) {
        [self _unlock];
        HJUnlink(tempPath);
        return NO;
    }
    NSString *oldFile = nil;
    BOOL ok = [self _dbSaveKey:key size:size inlineValue:nil filename:filename fileID:fileID extendedData:extendedData oldFile:&oldFile];
    if (ok) {
        // the value moved to another file: drop the stale one
        if (oldFile && ![oldFile isEqualToString:filename]) [self _trashFileNamedLocked:oldFile];
    } else {
        // the new file may have replaced the one of the old row: drop both
        [self _dbRemoveKeyLocked:key];
        [self _trashFileNamedLocked:filename];
    }
    [self _unlock];
    return ok;
}

/// Reads an item: the row under the lock, a data file outside of it.
/// `checkValue`: without reading the value, still treat a missing data file as a miss (one stat call).
- (HJKVStorageItem *)_itemForKey:(NSString *)key
                       readValue:(BOOL)readValue
                      checkValue:(BOOL)checkValue
                         readExt:(BOOL)readExt
                    updateAccess:(BOOL)updateAccess {
    if (key.length == 0) return nil;
    const HJSQLiteAPI *api = _api;
    NSString *sql = readValue
        ? @"select filename, size, modification_time, last_access_time, extended_data, inline_data is null, file_id, inline_data from manifest where key = ?1;"
        : @"select filename, size, modification_time, last_access_time, extended_data, inline_data is null, file_id from manifest where key = ?1;";

    for (int attempt = 0; attempt < 3; attempt++) {
        HJKVStorageItem *item = nil;
        BOOL isFile = NO;
        uint64_t fileID = 0;
        [self _lock];
        sqlite3_stmt *stmt = [self _dbPrepareStmt:sql];
        if (stmt) {
            api->bind_text(stmt, 1, key.UTF8String, -1, HJ_SQLITE_TRANSIENT);
            int result = api->step(stmt);
            if (result == HJ_SQLITE_ROW) {
                item = [HJKVStorageItem new];
                item.key = key;
                item.filename = HJColumnString(api, stmt, 0);
                item.size = api->column_int64(stmt, 1);
                item.modTime = api->column_int(stmt, 2);
                item.accessTime = api->column_int(stmt, 3);
                if (readExt) {
                    const void *bytes = api->column_blob(stmt, 4);
                    int length = api->column_bytes(stmt, 4);
                    if (bytes && length > 0) item.extendedData = [NSData dataWithBytes:bytes length:length];
                }
                isFile = api->column_int(stmt, 5) != 0;
                fileID = isFile ? (uint64_t)api->column_int64(stmt, 6) : 0;
                if (readValue && !isFile) {
                    const void *bytes = api->column_blob(stmt, 7);
                    int length = api->column_bytes(stmt, 7);
                    if (bytes && length > 0) item.value = [NSData dataWithBytes:bytes length:length];
                }
            } else if (result != HJ_SQLITE_DONE && _errorLogsEnabled) {
                NSLog(@"%s line:%d sqlite query error (%d): %s", __FUNCTION__, __LINE__, result, api->errmsg(_db));
            }
            api->reset(stmt);
        }
        if (!item) {
            [self _unlock];
            return nil;
        }
        if ((isFile && item.filename.length == 0) || (!isFile && readValue && !item.value)) {
            // no usable value (e.g. an empty row): drop it
            [self _dbRemoveKeyLocked:key];
            [self _unlock];
            return nil;
        }
        if (updateAccess) {
            item.accessTime = [self _touchKeyLocked:key];
        } else {
            NSNumber *pending = _pendingAccess[key];
            if (pending) item.accessTime = pending.intValue;
        }
        [self _unlock];

        if (!isFile) return item;

        // the data file, without the lock
        NSString *filePath = [self _filePathForName:item.filename];
        BOOL missing = NO;
        if (readValue) {
            uint64_t readID = 0;
            int64_t readSize = 0;
            NSData *value = HJReadFile(filePath, &readID, &readSize);
            // another file than the row's: see "File identity"
            missing = value == nil || !HJFileIDMatches(fileID, readID);
            if (!missing) item.value = value;
        } else if (checkValue) {
            struct stat st;
            missing = stat(filePath.fileSystemRepresentation, &st) != 0 || !HJFileIDMatches(fileID, (uint64_t)st.st_ino);
        }
        if (!missing) return item;

        // gone: removed or replaced meanwhile, or lost (or not the row's file). Drop the row only if it is unchanged
        // and still points to a missing file, or to a file that is not its own.
        [self _lock];
        NSString *filename = nil;
        uint64_t currentID = 0;
        BOOL found = [self _dbRowForKey:key size:NULL filename:&filename fileID:&currentID];
        struct stat st;
        BOOL stillMissing = found && [filename isEqualToString:item.filename] && currentID == fileID
                            && (stat(filePath.fileSystemRepresentation, &st) != 0 || !HJFileIDMatches(fileID, (uint64_t)st.st_ino));
        // its row goes, and the file with it (if it is another file, it is one whose write never committed)
        if (stillMissing) [self _dbRemoveKeyLocked:key];
        [self _unlock];
        if (!found || stillMissing) return nil;
        // overwritten while reading: try again with the current row
    }
    return nil;
}

#pragma mark - Initializer

/// The storage has just been opened (call with `_lock` held).
- (void)_didOpenLocked {
    __weak HJKVStorage *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kDataScanDelay * NSEC_PER_SEC)), _trashQueue, ^{
        [weakSelf _scanDataFiles];
    });
}

/*
 Data file scan
 --------------
 A process killed at the wrong moment can leave a data file without a row (between the rename into place and the
 insert; or a removeAll killed after the database was deleted and before data/ was moved to trash) or a row without
 its file (a batch removal killed before its commit: the rows come back, their files are in trash already), or a row
 with a file that is not its own (see "File identity"). A read drops such a row when it meets it, but an orphan file
 is never read: it would stay forever, outside the totals and the limits. So once per launch, in the background:
 1. data/ is listed (readdir: names and inodes, no stat per file);
 2. the rows that own a file are read in rowid batches, a short lock hold each; a row whose file is not listed, or
    listed with another inode, is checked again under the lock (stat) and removed if it is still broken;
 3. listed files no row named are checked again under one lock hold against every row, and moved to trash.
 Under the lock the data directory and the index agree (renames into place, moves to trash, and their rows change
 together under it), so nothing a write does concurrently is mistaken for something left by a crash.
 */
- (void)_scanDataFiles {
    if (_type == HJKVStorageTypeSQLite) return;
    // 1. the listing, without the lock
    NSMutableDictionary<NSString *, NSNumber *> *listed = [NSMutableDictionary new];
    DIR *dir = opendir(_dataPath.fileSystemRepresentation);
    if (!dir) return;
    struct dirent *entry;
    while ((entry = readdir(dir))) {
        if (entry->d_type != DT_REG) continue;
        NSString *name = [[NSString alloc] initWithBytes:entry->d_name length:entry->d_namlen encoding:NSUTF8StringEncoding];
        if (name) listed[name] = @((uint64_t)entry->d_ino);
    }
    closedir(dir);

    // 2. rows that own a file, in batches
    NSMutableSet<NSString *> *referenced = [NSMutableSet new];
    int64_t lastRowID = 0;
    NSUInteger brokenRows = 0;
    for (;;) {
        @autoreleasepool {
            [self _lock];
            if (!_db) {
                [self _unlock];
                return;
            }
            sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select rowid, key, filename, file_id from manifest "
                                  "where rowid > ?1 and inline_data is null and filename is not null order by rowid limit 1024;"];
            if (!stmt) {
                [self _unlock];
                return;
            }
            _api->bind_int64(stmt, 1, lastRowID);
            NSUInteger rows = 0;
            NSMutableArray<NSString *> *suspects = [NSMutableArray new];
            while (_api->step(stmt) == HJ_SQLITE_ROW) {
                rows++;
                lastRowID = _api->column_int64(stmt, 0);
                NSString *key = HJColumnString(_api, stmt, 1);
                NSString *filename = HJColumnString(_api, stmt, 2);
                uint64_t fileID = (uint64_t)_api->column_int64(stmt, 3);
                if (!key || !filename) continue;
                [referenced addObject:filename];
                NSNumber *inode = listed[filename];
                if (!inode || !HJFileIDMatches(fileID, inode.unsignedLongLongValue)) [suspects addObject:key];
            }
            _api->reset(stmt);
            // checked again now, under the lock: a write may have changed them since the listing
            NSMutableArray<NSString *> *broken = [NSMutableArray new];
            for (NSString *key in suspects) {
                NSString *filename = nil;
                uint64_t fileID = 0;
                if (![self _dbRowForKey:key size:NULL filename:&filename fileID:&fileID] || filename.length == 0) continue;
                struct stat st;
                if (stat([self _filePathForName:filename].fileSystemRepresentation, &st) != 0 ||
                    !HJFileIDMatches(fileID, (uint64_t)st.st_ino)) {
                    [broken addObject:key];
                }
            }
            if (broken.count) {
                [self _dbRemoveKeysLocked:broken];
                brokenRows += broken.count;
            }
            [self _unlock];
            if (rows < 1024) break;
        }
    }

    // 3. files without a row
    NSMutableArray<NSString *> *orphans = [NSMutableArray new];
    for (NSString *name in listed) {
        if (![referenced containsObject:name]) [orphans addObject:name];
    }
    NSUInteger orphanFiles = 0;
    if (orphans.count) {
        [self _lock];
        if (_db) {
            // every row, now: one that names a candidate (written since its batch was read) keeps it
            NSMutableSet *candidates = [NSMutableSet setWithArray:orphans];
            sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select filename from manifest where inline_data is null and filename is not null;"];
            BOOL complete = NO;
            if (stmt) {
                int result;
                while ((result = _api->step(stmt)) == HJ_SQLITE_ROW) {
                    NSString *filename = HJColumnString(_api, stmt, 0);
                    if (filename) [candidates removeObject:filename];
                }
                complete = result == HJ_SQLITE_DONE;
                _api->reset(stmt);
            }
            if (complete) {
                for (NSString *name in candidates) {
                    [self _trashFileNamedLocked:name];
                    orphanFiles++;
                }
            }
        }
        [self _unlock];
    }
    if ((brokenRows || orphanFiles) && _errorLogsEnabled) {
        NSLog(@"HJKVStorage: %@: removed %lu rows without their data file, %lu data files without a row.",
              _path, (unsigned long)brokenRows, (unsigned long)orphanFiles);
    }
}

- (void)dealloc {
    _deallocating = YES; // closing flushes access times, a write: it must not schedule anything (no weak reference to self now)
    [_checkpointer closeInvalidating:YES];
    if (_db) {
        UIApplication *app = _HJSharedApplication();
        UIBackgroundTaskIdentifier taskID = [app beginBackgroundTaskWithExpirationHandler:^{}];
        [self _dbClose]; // the last connection to close merges the WAL itself
        if (taskID != UIBackgroundTaskInvalid) [app endBackgroundTask:taskID];
    }
    pthread_mutex_destroy(&_lock);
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
    const HJSQLiteAPI *api = HJSQLite();
    if (!api) {
        NSLog(@"HJKVStorage init error: the system sqlite is not available.");
        return nil;
    }

    self = [super init];
    if (!self) return nil;
    _api = api;
    _path = path.copy;
    _type = type;
    _dbPath = [path stringByAppendingPathComponent:kDBFileName];
    _dataPath = [path stringByAppendingPathComponent:kDataDirectoryName];
    _trashPath = [path stringByAppendingPathComponent:kTrashDirectoryName];
    _tempPath = [path stringByAppendingPathComponent:kTempDirectoryName];
    _trashQueue = dispatch_queue_create("com.hj.cache.disk.trash", DISPATCH_QUEUE_SERIAL);
    _trashState = [_HJKVTrashState new];
    _fileManager = [NSFileManager new];
    _pendingAccess = [NSMutableDictionary new];
    _checkpointer = [[_HJKVCheckpointer alloc] initWithAPI:api dbPath:_dbPath];
    _checkpointQueue = dispatch_queue_create("com.hj.cache.disk.checkpoint", DISPATCH_QUEUE_SERIAL);
    _errorLogsEnabled = YES;
    // Fair lock: back-to-back removals (or writes) must not starve readers, and vice versa.
    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    pthread_mutexattr_setpolicy_np(&attr, PTHREAD_MUTEX_POLICY_FAIRSHARE_NP);
    pthread_mutex_init(&_lock, &attr);
    pthread_mutexattr_destroy(&attr);

    NSError *error = nil;
    for (NSString *dir in @[path, _dataPath, _trashPath, _tempPath]) {
        // the usual case on a launch: the directory exists (one system call instead of NSFileManager's checks)
        if (mkdir(dir.fileSystemRepresentation, 0755) == 0 || errno == EEXIST) {
            struct stat st;
            if (stat(dir.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) continue;
        }
        if (![_fileManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&error]) {
            NSLog(@"HJKVStorage init error:%@", error);
            return nil;
        }
    }

    [self _lock];
    // see "Opening": a storage that cannot be opened now is still created, and opened later
    if ([self _startupOpenLocked]) {
        [self _didOpenLocked];
    } else {
        _needsStartup = YES;
        _lastOpenErrorTime = CACurrentMediaTime();
        NSLog(@"HJKVStorage: %@ cannot be opened now; it is opened on a later access (nothing was removed).", path);
    }
    [self _unlock];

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
    if ((int64_t)extendedData.length > kMaxInlineLength) return NO;

    if ([self _storesFileForFilename:filename]) {
        // the bytes are written without holding the lock
        uint64_t fileID = 0;
        NSString *tempPath = [self _writeTempData:value fileID:&fileID];
        if (!tempPath) return NO;
        return [self _commitFileWithKey:key tempPath:tempPath size:(int64_t)value.length fileID:fileID filename:filename extendedData:extendedData];
    }

    if ((int64_t)value.length > kMaxInlineLength) return NO;
    [self _lock];
    NSString *oldFile = nil;
    BOOL ok = [self _dbSaveKey:key size:(int64_t)value.length inlineValue:value filename:filename fileID:0 extendedData:extendedData oldFile:&oldFile];
    if (ok) [self _trashFileNamedLocked:oldFile]; // e.g. large -> small
    [self _unlock];
    return ok;
}

- (BOOL)saveItemWithKey:(NSString *)key
             fileAtPath:(NSString *)path
               moveFile:(BOOL)moveFile
               filename:(nullable NSString *)filename
           extendedData:(nullable NSData *)extendedData {
    if (key.length == 0 || path.length == 0) return NO;
    if (_type == HJKVStorageTypeFile && filename.length == 0) return NO;
    if ((int64_t)extendedData.length > kMaxInlineLength) return NO;

    if (![self _storesFileForFilename:filename]) {
        // stored inline: read (mapped) before taking the lock
        struct stat st;
        if (stat(path.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0) return NO;
        NSData *value = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:NULL];
        if (!value) return NO;
        BOOL ok = [self saveItemWithKey:key value:value filename:filename extendedData:extendedData];
        value = nil;
        if (ok && moveFile) [_fileManager removeItemAtPath:path error:NULL];
        return ok;
    }

    // a rename when moving on the same volume, a clone (APFS) when copying: no bytes go through memory
    NSString *tempPath = [self _newTempPath];
    BOOL ok = moveFile ? [_fileManager moveItemAtPath:path toPath:tempPath error:NULL]
                       : [_fileManager copyItemAtPath:path toPath:tempPath error:NULL];
    if (!ok) return NO;

    struct stat st;
    if (stat(tempPath.fileSystemRepresentation, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 ||
        !HJSyncFileAtPath(tempPath, self.durability)) {
        [_fileManager removeItemAtPath:tempPath error:NULL];
        return NO;
    }
    return [self _commitFileWithKey:key tempPath:tempPath size:(int64_t)st.st_size fileID:(uint64_t)st.st_ino filename:filename extendedData:extendedData];
}

- (BOOL)updateItemExtendedData:(NSData *)extendedData forKey:(NSString *)key {
    if (key.length == 0) return NO;
    const HJSQLiteAPI *api = _api;
    [self _lock];
    // one statement under the lock: the row cannot be replaced or removed between the check and the update
    BOOL ok = [self _dbCheck] && [self _dbRowForKey:key size:NULL filename:NULL] &&
              [self _dbRun:@"update manifest set extended_data = ?1 where key = ?2;" bind:^(sqlite3_stmt *stmt) {
        if (extendedData.length) api->bind_blob(stmt, 1, extendedData.bytes, (int)extendedData.length, HJ_SQLITE_STATIC);
        api->bind_text(stmt, 2, key.UTF8String, -1, HJ_SQLITE_TRANSIENT);
    }];
    if (ok) [self _noteWriteLocked:(int64_t)extendedData.length + 128];
    [self _unlock];
    return ok;
}

#pragma mark - Remove Items

- (BOOL)removeItemForKey:(NSString *)key {
    if (key.length == 0) return NO;
    [self _lock];
    BOOL ok = [self _dbCheck] && [self _dbRemoveKeyLocked:key];
    [self _unlock];
    return ok;
}

/*
 Removals in batches
 -------------------
 A trim or a removal of many keys removes at most kRemoveBatchSize rows per transaction, and releases the lock
 between batches: reads and writes of the storage wait for one batch (a few ms), not for the whole removal (10k files:
 ~0.5s of renames into trash/). Within a batch nothing changes: the rows are deleted and their files moved to trash/
 under one lock hold, in one transaction, so a row and its file still go together. Each batch is committed on its
 own: an interrupted removal leaves fewer rows removed, never a half removed one; the next trim does the rest.
 A trim picks each batch anew (least recently used first, from the totals of that moment), so a key written
 meanwhile is a recent access, not a victim, and the limit is met against what is stored when the batch runs.
 A removal of given keys removes them in slices of the list.
 */

/// Runs `batch` under the lock until it returns NO (nothing left) or fails. `batch` returns the keys it chose to
/// remove (nil: done, or the failure in *ok). Returns NO when a batch could not be removed.
- (BOOL)_removeInBatches:(NSArray<NSString *> * (^)(BOOL *ok))batch {
    NSUInteger removed = 0;
    BOOL ok = YES, trashed = NO;
    for (;;) {
        [self _lock];
        NSArray<NSString *> *keys = batch(&ok);
        if (ok && keys.count) ok = [self _dbRemoveKeysLocked:keys];
        if (ok) removed += keys.count;
        BOOL last = !ok || keys.count < kRemoveBatchSize;
        if (last && removed >= kCheckpointAfterTrimCount) [self _scheduleCheckpointLocked];
        // The trash is emptied once, after the last batch (as with a removal in one go): unlinking in trash/ while
        // the next batches rename into it made a 10k -> 5k File trim ~40% slower. Files are in trash/ already, so
        // this only delays freeing their space by the length of the removal.
        trashed |= _needsTrashEmpty;
        _needsTrashEmpty = last && trashed;
        [self _unlock];
        if (last) return ok;
    }
}

- (BOOL)removeItemForKeys:(NSArray<NSString *> *)keys {
    if (keys.count == 0) return NO;
    if (keys.count <= kRemoveBatchSize) {
        [self _lock];
        BOOL ok = [self _dbRemoveKeysLocked:keys];
        [self _unlock];
        return ok;
    }
    NSArray *all = [keys copy];
    __block NSUInteger next = 0;
    return [self _removeInBatches:^NSArray *(BOOL *ok) {
        if (![self _dbCheck]) { *ok = NO; return nil; }
        NSUInteger length = MIN(kRemoveBatchSize, all.count - next);
        NSArray *slice = [all subarrayWithRange:NSMakeRange(next, length)];
        next += length;
        // a full last slice: the next round finds nothing and stops
        return slice;
    }];
}

/// Up to kRemoveBatchSize keys of `sql` (one int64 parameter, a `limit` of the batch size). Call with `_lock` held.
- (NSArray *)_dbBatchForSQL:(NSString *)sql param:(int64_t)param ok:(BOOL *)ok {
    if (![self _dbCheck]) { *ok = NO; return nil; }
    NSArray *keys = [self _dbKeysForSQL:sql int64Param:param];
    if (!keys) *ok = NO;
    return keys;
}

- (BOOL)removeItemsLargerThanSize:(int64_t)size {
    if (size == INT64_MAX) return YES;
    if (size <= 0) return [self removeAllItems];
    NSString *sql = [NSString stringWithFormat:@"select key from manifest where size > ?1 limit %lu;", (unsigned long)kRemoveBatchSize];
    return [self _removeInBatches:^NSArray *(BOOL *ok) {
        return [self _dbBatchForSQL:sql param:size ok:ok];
    }];
}

- (BOOL)removeItemsEarlierThanTime:(int)time {
    if (time <= 0) return YES;
    if (time == INT_MAX) return [self removeAllItems];
    NSString *sql = [NSString stringWithFormat:@"select key from manifest where last_access_time < ?1 limit %lu;", (unsigned long)kRemoveBatchSize];
    return [self _removeInBatches:^NSArray *(BOOL *ok) {
        [self _dbFlushAccessTimes]; // accesses since the last batch count
        return [self _dbBatchForSQL:sql param:time ok:ok];
    }];
}

- (BOOL)removeItemsToFitSize:(int64_t)maxSize {
    if (maxSize == INT64_MAX) return YES;
    if (maxSize <= 0) return [self removeAllItems];
    return [self _removeInBatches:^NSArray *(BOOL *ok) {
        if (![self _dbCheck] || ![self _dbEnsureTotals]) { *ok = NO; return nil; }
        __block int64_t total = self->_itemSize;
        if (total <= maxSize) return nil;
        NSMutableArray *keys = [NSMutableArray new];
        [self _dbEnumerateByAccessTime:^BOOL(NSString *key, int64_t size) {
            [keys addObject:key];
            total -= size;
            return total > maxSize && keys.count < kRemoveBatchSize;
        }];
        return keys;
    }];
}

- (BOOL)removeItemsToFitCount:(int)maxCount {
    if (maxCount == INT_MAX) return YES;
    if (maxCount <= 0) return [self removeAllItems];
    return [self _removeInBatches:^NSArray *(BOOL *ok) {
        if (![self _dbCheck] || ![self _dbEnsureTotals]) { *ok = NO; return nil; }
        if (self->_itemCount <= maxCount) return nil;
        __block int64_t remove = MIN((int64_t)kRemoveBatchSize, self->_itemCount - maxCount);
        NSMutableArray *keys = [NSMutableArray new];
        [self _dbEnumerateByAccessTime:^BOOL(NSString *key, int64_t size) {
            [keys addObject:key];
            return --remove > 0;
        }];
        return keys;
    }];
}

- (BOOL)removeAllItems {
    [self _lock];
    BOOL ok = [self _resetLocked];
    [self _unlock];
    return ok;
}

- (void)removeAllItemsWithProgressBlock:(nullable void(^)(int removeCount, int totalCount))progress
                               endBlock:(nullable void(^)(BOOL error))end {
    [self _lock];
    // every row (sizes are never negative)
    NSArray<NSString *> *keys = [self _dbKeysForSQL:@"select key from manifest where size > ?1;" int64Param:-1];
    [self _unlock];
    if (!keys) {
        if (end) end(YES);
        return;
    }
    int total = (int)keys.count;
    if (total == 0) {
        if (end) end(NO);
        return;
    }
    // batches of 32; the callbacks run without the lock held, so they may use the storage
    int removed = 0;
    BOOL error = NO;
    for (NSUInteger i = 0; i < keys.count; i += 32) {
        NSArray *batch = [keys subarrayWithRange:NSMakeRange(i, MIN((NSUInteger)32, keys.count - i))];
        [self _lock];
        BOOL ok = [self _dbRemoveKeysLocked:batch];
        [self _unlock];
        if (!ok) {
            error = YES;
            break;
        }
        removed += (int)batch.count;
        if (progress) progress(removed, total);
    }
    if (!error) {
        [self _lock];
        [self _scheduleCheckpointLocked];
        [self _unlock];
    }
    if (end) end(error);
}

#pragma mark - Get Items

- (nullable HJKVStorageItem *)getItemForKey:(NSString *)key {
    return [self _itemForKey:key readValue:YES checkValue:NO readExt:YES updateAccess:YES];
}

- (nullable HJKVStorageItem *)getItemInfoForKey:(NSString *)key {
    return [self _itemForKey:key readValue:NO checkValue:NO readExt:YES updateAccess:NO];
}

- (nullable NSData *)getItemExtendedDataForKey:(NSString *)key {
    return [self _itemForKey:key readValue:NO checkValue:YES readExt:YES updateAccess:YES].extendedData;
}

- (nullable NSString *)getItemFilePathForKey:(NSString *)key {
    if (key.length == 0) return nil;
    NSString *filename = nil;
    uint64_t fileID = 0;
    [self _lock];
    BOOL found = [self _dbRowForKey:key size:NULL filename:&filename fileID:&fileID];
    [self _unlock];
    // `filename` is only set for a row without an inline value, i.e. one that owns a data file
    if (!found || filename.length == 0) return nil;
    NSString *path = [self _filePathForName:filename];
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 || !HJFileIDMatches(fileID, (uint64_t)st.st_ino)) return nil;
    return path;
}

- (nullable NSData *)getItemValueForKey:(NSString *)key {
    return [self _itemForKey:key readValue:YES checkValue:NO readExt:NO updateAccess:YES].value;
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
    return items.count ? items : nil; // like getItemsForKeys:
}

- (nullable NSDictionary<NSString *, NSData *> *)getItemValueForKeys:(NSArray<NSString *> *)keys {
    NSArray *items = [self getItemsForKeys:keys];
    NSMutableDictionary *kv = [NSMutableDictionary new];
    for (HJKVStorageItem *item in items) {
        if (item.key && item.value) kv[item.key] = item.value;
    }
    return kv.count ? kv : nil;
}

#pragma mark - Manifest

- (BOOL)flushManifest {
    [self _lock];
    [self _dbFlushAccessTimes];
    _writesSinceCheckpoint = 0;
    _bytesSinceCheckpoint = 0;
    [self _unlock];
    [_checkpointer checkpoint]; // not under the lock
    return YES;
}

#pragma mark - Get Storage Status

- (BOOL)itemExistForKey:(NSString *)key {
    if (key.length == 0) return NO;
    [self _lock];
    BOOL exists = [self _dbRowForKey:key size:NULL filename:NULL];
    [self _unlock];
    return exists;
}

- (int)getItemsCount {
    [self _lock];
    [self _dbEnsureTotals];
    int64_t count = _itemCount;
    [self _unlock];
    return count > INT_MAX ? INT_MAX : (int)count;
}

- (int64_t)getItemsSize {
    [self _lock];
    [self _dbEnsureTotals];
    int64_t size = _itemSize;
    [self _unlock];
    return size;
}

@end
