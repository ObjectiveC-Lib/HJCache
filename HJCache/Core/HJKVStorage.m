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
#import <notify.h>
#import <sys/stat.h>
#import <sys/xattr.h>
#import <pthread/pthread.h>
#import <stdatomic.h>
#import <errno.h>
#import <fcntl.h>
#import <unistd.h>
#import <sys/mman.h>
#import <dirent.h>
#import <limits.h>
#import <stdio.h>

#pragma mark - Minimal SQLite API (resolved at runtime)

typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
typedef void (*sqlite3_destructor_type)(void *);

#define HJ_SQLITE_OK 0
#define HJ_SQLITE_ERROR 1
#define HJ_SQLITE_TOOBIG 18
#define HJ_SQLITE_ROW 100
#define HJ_SQLITE_DONE 101
#define HJ_SQLITE_OPEN_READONLY 0x00000001
#define HJ_SQLITE_OPEN_URI 0x00000040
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
    int (*bind_value)(sqlite3_stmt *, int, const void *);
    void *(*column_value)(sqlite3_stmt *, int);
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

/// Whether `key` can be a key: not empty, and UTF-8 (half a surrogate pair is not: it would be bound as NULL).
static inline BOOL HJIsKey(NSString *key) {
    return key.length > 0 && [key lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 0;
}

/// Binds the complete UTF-8 text, including any embedded NUL characters, rejecting strings that cannot convert to UTF-8.
static int HJBindUTF8Text(const HJSQLiteAPI *api, sqlite3_stmt *stmt, int index, NSString *text) {
    NSUInteger length = [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (length == 0 && text.length > 0) return HJ_SQLITE_ERROR;
    if (length > INT_MAX) return HJ_SQLITE_TOOBIG;
    const char *utf8 = text.UTF8String;
    if (!utf8) return HJ_SQLITE_ERROR;
    return api->bind_text(stmt, index, utf8, (int)length, HJ_SQLITE_TRANSIENT);
}

/// Binds the complete UTF-8 key, including any embedded NUL characters.
static int HJBindCacheKey(const HJSQLiteAPI *api, sqlite3_stmt *stmt, int index, NSString *key) {
    return HJBindUTF8Text(api, stmt, index, key);
}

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
        HJ_SQLITE_LOAD(bind_value, "sqlite3_bind_value")
        HJ_SQLITE_LOAD(column_value, "sqlite3_column_value")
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
/// How long a thread with the lock between processes waits for the one of this process, and reads for that thread (see
/// "Reads and the owner of the lock between processes"). Other processes cannot write meanwhile.
static const uint64_t kOwnerPatience = 1000 * NSEC_PER_MSEC;
/// The same where the process may be suspended without notice.
static const uint64_t kUnprotectedOwnerPatience = 10 * NSEC_PER_MSEC;
static const NSTimeInterval kMinReopenInterval = 2.0;
/// How often in a row that pause is left out, because the directory was removed while the storage was opened again.
static const int kMaxQuickReopens = 16;
/// Inline values are copied in one go under the lock: anything larger must be a file.
static const int64_t kMaxInlineLength = 256 * 1024 * 1024;
/// Access times of reads are kept in memory and written in one transaction once this many are pending
/// (and before anything that depends on them: trims, flush, close).
static const NSUInteger kMaxPendingAccessTimes = 256;
/// A damaged database is rebuilt (see "Damaged database") at most this often.
static const NSTimeInterval kMinRepairInterval = 60;
/// The scan of the data files (see "Data file scan") starts this long after the storage is opened.
static const NSTimeInterval kDataScanDelay = 1.0;

static NSString *const kTableSQL =
    @"create table if not exists manifest (key text, filename text, size integer, inline_data blob, "
    "modification_time integer, last_access_time integer, extended_data blob, primary key(key)); ";
static NSString *const kIndexSQL =
    @"create index if not exists last_access_time_idx on manifest(last_access_time);"
    "create index if not exists manifest_file_idx on manifest(filename collate nocase) where inline_data is null;";
static NSString *const kMetaSQL = @"create table if not exists hj_meta (name text primary key, value integer);";

static NSString *const kDBFileName = @"manifest.sqlite";
static NSString *const kDBShmFileName = @"manifest.sqlite-shm";
static NSString *const kDBWalFileName = @"manifest.sqlite-wal";
/// A rebuilt database that is complete but not yet in place (see "Damaged database").
static NSString *const kDBRebuiltFileName = @"manifest.rebuilt.sqlite";
/// The old WAL, moved aside while a rebuilt database is put in place.
static NSString *const kDBWalAsideFileName = @"manifest.sqlite-wal.rebuild";
/// The WAL moved aside when the database was replaced meanwhile: of the old one or of the new one, it cannot be told.
/// Kept as it is, for a manual recovery: one, the latest; removed by a wipe. Nothing reads it.
static NSString *const kDBWalRecoveryFileName = @"manifest.sqlite-wal.recovery";

/// The old and new rows cannot be distinguished when the format boundary was lost.
static const int64_t kFormatBoundaryUnknown = -1;
static NSString *const kDataDirectoryName = @"data";
/// Extended attribute of data/ (see _holdsForeignDataLocked).
static const char kDataMarkName[] = "com.hj.cache.data";
static NSString *const kTrashDirectoryName = @"trash";
static NSString *const kTempDirectoryName = @"tmp";
static NSString *const kStorageVersionFileName = @"version";
/// Bump when the on-disk layout changes; older caches are wiped once.
/// 3: SQLite index (2.x used manifest.plist, 1.0.x had no version file).
static NSString *const kStorageVersion = @"3";
/// Left by 2.x (plist manifest).
static NSString *const kLegacyManifestFileName = @"manifest.plist";

/// YES for a name that can be a single entry of data/. Only what can leave the directory or cannot be a file name is
/// refused: ':' and '\\' are ordinary characters here, and the default names of HJDiskCache contain them for keys such
/// as "https://host/a.jpg:large". The file systems of iOS limit a name to 255 UTF-16 units, not 255 UTF-8 bytes.
static BOOL HJIsDataFilename(NSString *filename) {
    NSUInteger length = filename.length;
    if (length == 0 || length > NAME_MAX || [filename isEqualToString:@"."] || [filename isEqualToString:@".."]) return NO;
    if (![filename canBeConvertedToEncoding:NSUTF8StringEncoding]) return NO; // e.g. half a surrogate pair
    static NSCharacterSet *invalidCharacters;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        invalidCharacters = [NSCharacterSet characterSetWithCharactersInString:@"/\0"];
    });
    return [filename rangeOfCharacterFromSet:invalidCharacters].location == NSNotFound;
}

/// `path` without symlinks. One that only differs by the system's /var -> /private/var stays as given, so that the
/// paths of data files look like the caller's own.
static NSString *HJResolvedPath(NSString *path) {
    char buffer[PATH_MAX];
    if (!realpath(path.fileSystemRepresentation, buffer)) return path;
    NSString *real = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:buffer length:strlen(buffer)];
    if ([real isEqualToString:path] || [real isEqualToString:[@"/private" stringByAppendingString:path]]) return path;
    return real;
}

/// The one path of a directory, however it was given: what identifies it between storages and processes. The same as
/// HJResolvedPath, but /private/var and /var are one here.
static NSString *HJCanonicalPath(NSString *path) {
    char buffer[PATH_MAX];
    if (!realpath(path.fileSystemRepresentation, buffer)) return path;
    return [[NSFileManager defaultManager] stringWithFileSystemRepresentation:buffer length:strlen(buffer)];
}

static BOOL HJStatDataFile(NSString *path, struct stat *st) {
    return path && lstat(path.fileSystemRepresentation, st) == 0 && S_ISREG(st->st_mode);
}

// NSString consumes a UTF-8 BOM. In a key or file name the first U+FEFF is part of the identity.
static NSString *HJDecodeIdentifier(const void *bytes, NSUInteger length) {
    NSString *text = [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
    if (text && length >= 3 && memcmp(bytes, "\xEF\xBB\xBF", 3) == 0) {
        return [@"\uFEFF" stringByAppendingString:text];
    }
    return text;
}

/// The files in `path`: name -> inode (readdir, no stat per file). nil if it cannot be read.
static NSDictionary<NSString *, NSNumber *> *HJListDataFiles(NSString *path) {
    DIR *dir = opendir(path.fileSystemRepresentation);
    if (!dir) return nil;
    NSMutableDictionary<NSString *, NSNumber *> *listed = [NSMutableDictionary new];
    struct dirent *entry;
    while ((entry = readdir(dir))) {
        if (entry->d_type != DT_REG) continue;
        NSString *name = HJDecodeIdentifier(entry->d_name, entry->d_namlen);
        if (name) listed[name] = @((uint64_t)entry->d_ino);
    }
    closedir(dir);
    return listed;
}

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
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
    if (fd < 0) return NO;
    BOOL ok = HJSyncFile(fd, durability);
    close(fd);
    return ok;
}

/// write() refuses more than INT_MAX bytes at a time (EINVAL).
static const size_t kMaxWriteLength = 1024 * 1024 * 1024;

/// Writes `data` to a new file at `path` (which must not exist). Plain syscalls: cheaper than -[NSData writeToFile:].
/// `fileID`: the file's inode, which identifies the file in the index (see "File identity").
static BOOL HJWriteNewFile(NSString *path, NSData *data, uint64_t *fileID, HJKVStorageDurability durability) {
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
    if (fd < 0) return NO;
    const uint8_t *bytes = data.bytes;
    size_t left = data.length;
    BOOL ok = YES;
    while (left > 0) {
        ssize_t written = write(fd, bytes, MIN(left, kMaxWriteLength));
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
    if (!path) return nil;
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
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

/*
 File identity
 -------------
 A write installs its new file at an unused path before updating the index. Each row also keeps the inode of
 its file. This lets reads detect files replaced externally or left behind by older versions.
 0 / NULL (rows of older versions, ids dropped after a restore): not checked.

 A file of another length than the row says lost data (a power loss, somebody changed it): it is not the value either.
 Every version that writes ids stores the length of the file. A row without an id does not prove that: 1.0.x (which can
 use the same database after a downgrade) stored the size as an int, and wrote a new value over the old file before
 its row. Such a file is only refused when it is empty, which no version stores.
 */
static inline BOOL HJFileIDMatches(uint64_t rowFileID, uint64_t fileID) {
    return rowFileID == 0 || rowFileID == fileID;
}

/// Whether the file with this id and length is the value of a row.
static inline BOOL HJFileMatchesRow(uint64_t rowFileID, int64_t rowSize, uint64_t fileID, int64_t fileSize) {
    return HJFileIDMatches(rowFileID, fileID) && fileSize > 0 && (rowFileID == 0 || fileSize == rowSize);
}

/// The same for the file at `path` now.
static BOOL HJIsFileOfRow(NSString *path, uint64_t rowFileID, int64_t rowSize) {
    struct stat st;
    return HJStatDataFile(path, &st) && HJFileMatchesRow(rowFileID, rowSize, (uint64_t)st.st_ino, (int64_t)st.st_size);
}

/// SQLite primary result codes that mean the database file itself is damaged (or not a database): the only
/// errors for which a storage is wiped and started over. Anything else (cannot open, I/O error, disk full,
/// busy, no permission, e.g. data protection before the first unlock) may go away: nothing is removed.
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
    const unsigned char *text = api->column_text(stmt, column);
    int length = api->column_bytes(stmt, column);
    return text && length > 0 ? HJDecodeIdentifier(text, (NSUInteger)length) : nil;
}

@interface HJKVStorageItem () {
@package
    // of the row it was read from, see _removeItemIfUnchanged:
    BOOL _isFile;
    uint64_t _fileID;
}
@end

@implementation HJKVStorageItem
@end

/// Values of the mark in hj_meta (see "Value format"); the same numbers as in HJDiskCache.m.
static const int kHJValueFormatRaw = 2;

/// Shared with the trash queue blocks (not the storage itself, so they never keep it alive).
@interface _HJKVTrashState : NSObject {
@public
    atomic_bool emptyScheduled;
}
@end
@implementation _HJKVTrashState
@end

/// Extended data of a row: nil for NULL, an empty NSData for an empty blob (sqlite3_column_blob gives NULL for both).
static inline int HJBindExtendedData(const HJSQLiteAPI *api, sqlite3_stmt *stmt, int index, NSData *data) {
    if (!data) return HJ_SQLITE_OK; // left unbound: NULL
    return api->bind_blob(stmt, index, data.length ? data.bytes : "", (int)data.length, HJ_SQLITE_STATIC);
}

#pragma mark - Several processes

/*
 Several processes
 -----------------
 With `multiProcess` an app and its extensions can use one directory. The file `shared` in it does two things:

 1. A lock (fcntl, one byte) that one process at a time holds. Every change of the storage, every opening, and every
    step that replaces the database file runs under it, so all that `_lock` keeps in step within a process is kept in
    step between them. It is given back before `_lock` (_unlock). Taken after it if it is free; otherwise `_lock` is
    given up for the wait, so that reads here go on while another process is at work (_lockProcesses). Not flock(): with
    that an app was killed on suspension (0xdead10cc) for the lock its extension held; an fcntl lock has an owner.
 2. Memory mapped by all (HJSharedState): which database file is in use, the totals, and counters of changes. A read
    takes only `_lock`, and finds out from there whether the database it has open was replaced. SQLite lets it read
    while another process writes. One that finds a broken entry, or has access times to write, takes the lock then.

 The totals are marked invalid while a process holds the lock, and written back when it lets go. So one that was killed
 in between leaves them invalid, and the next that needs them counts again. So does one that opens the storage: what
 is in the file may be from before a restart of the device, or a restored backup.

 A process may be killed after it committed a change and before it counted it. `changing`, the process that holds the
 lock, is then still set although the lock is free. Whoever looks at a counter and finds another process there tries the
 lock (while the other is at work, a look costs that system call); if it is free, a change of every key is counted (kChangesCounted). The next one
 that takes the lock for the storage, which a read then does too, looks whether the database file was replaced, and
 counts once more.

 A process that wants to hear of changes (HJCacheObservation) sets `observed`. From then on a change is followed by a
 Darwin notification, which carries nothing: the observer compares the counters. At most one per kPostInterval: a change
 that is counted within that time after a notification sends none, and the observer looks again once it has passed, and
 again as long as a change is under way then. One is also sent once the lock is taken, before anything is changed (the
 one after the change then does not wait for the interval). So the last change is found even if its writer is killed
 before or right after it counts it, and no timer runs in the writer.

 Each value and extended data stored get a number higher than all before (`lastChange`, column change_id). A clear in
 batches takes the last one when it begins, and keeps the entries with a higher one: they were stored since. Within
 one process nothing needs it (see _clearSnapshots), and it is not written.

 The checkpointer opens its connection only under the lock (see openIfNeeded): one opened while the database is
 replaced could take the new WAL for that of the old file.

 What was not made to work: access times still in memory (at most 256) are not known to a trim of the other process,
 and the settings (limits, durability) are those of each process.
 */

#define HJ_KEY_BUCKETS 4096

typedef struct {
    _Atomic(uint32_t) version; // of this layout
    _Atomic(uint32_t) totalsValid;
    _Atomic(int64_t) count;
    _Atomic(int64_t) size;
    _Atomic(uint64_t) dbInode; // of the database in use, 0: none yet
    _Atomic(uint64_t) resets;  // how many times everything was removed
    _Atomic(uint32_t) changing; // pid of the process that holds the lock, 0: none, or kChangesCounted
    _Atomic(uint32_t) observed; // some process has wanted to hear of changes
    _Atomic(uint64_t) lastChange; // number of the last value or extended data stored, 0: none since the file was made
    uint64_t reserved[121];
    _Atomic(uint32_t) changes[HJ_KEY_BUCKETS]; // of the keys with this hash, counted after they are committed
} HJSharedState;

static const uint32_t kSharedStateVersion = 1;
static const uint64_t kPostInterval = 50 * NSEC_PER_MSEC;
static const uint32_t kChangesCounted = UINT32_MAX;
static const size_t kSharedFileSize = 32 * 1024;
_Static_assert(sizeof(HJSharedState) <= 32 * 1024, "larger than the file");

/// The same in every process (FNV-1a of the UTF-8 bytes).
static NSUInteger HJKeyBucket(NSString *key) {
    const char *bytes = key.UTF8String;
    NSUInteger length = bytes ? [key lengthOfBytesUsingEncoding:NSUTF8StringEncoding] : 0;
    uint32_t hash = 2166136261u;
    for (NSUInteger i = 0; i < length; i++) hash = (hash ^ (uint8_t)bytes[i]) * 16777619u;
    return (hash ^ (hash >> 16)) % HJ_KEY_BUCKETS;
}

/// The lock and the memory of one directory. One object per directory in a process, shared by all storages there: the
/// system drops an fcntl lock when the process closes any descriptor of the file. So nothing else may open it here.
@interface _HJKVProcessLock : NSObject {
@public
    _Atomic(HJSharedState *) state; // set once `lock` has succeeded
}
@end

@implementation _HJKVProcessLock {
    NSString *_path;
    int _fd;
    NSUInteger _users; // guarded by _HJProcessLocksMutex
    pthread_mutex_t _mutex; // fcntl locks do not exclude threads (or two storages) of one process
    BOOL _mutexInitialized;
}

static NSMutableDictionary<NSString *, _HJKVProcessLock *> *_HJProcessLocks;
static pthread_mutex_t _HJProcessLocksMutex = PTHREAD_MUTEX_INITIALIZER;

/// `directory`: its HJCanonicalPath. Ended with `relinquish`.
+ (instancetype)lockInDirectory:(NSString *)directory {
    pthread_mutex_lock(&_HJProcessLocksMutex);
    if (!_HJProcessLocks) _HJProcessLocks = [NSMutableDictionary new];
    _HJKVProcessLock *lock = _HJProcessLocks[directory];
    if (!lock) {
        lock = [_HJKVProcessLock new];
        lock->_path = [directory stringByAppendingPathComponent:@"shared"];
        lock->_fd = -1;
        // Fair, as the lock of the file is between processes: a storage that writes without a pause must not take it
        // again and again before another one of this process that waits.
        pthread_mutexattr_t attr;
        pthread_mutexattr_init(&attr);
        pthread_mutexattr_setpolicy_np(&attr, PTHREAD_MUTEX_POLICY_FAIRSHARE_NP);
        lock->_mutexInitialized = (pthread_mutex_init(&lock->_mutex, &attr) == 0);
        pthread_mutexattr_destroy(&attr);
        _HJProcessLocks[directory] = lock;
    }
    lock->_users++;
    pthread_mutex_unlock(&_HJProcessLocksMutex);
    return lock;
}

- (void)relinquish {
    pthread_mutex_lock(&_HJProcessLocksMutex);
    if (--_users == 0) {
        [_HJProcessLocks removeObjectForKey:_path.stringByDeletingLastPathComponent];
        if (_fd >= 0) close(_fd); // before another one can open it
        _fd = -1;
        HJSharedState *old = atomic_load(&state);
        if (old) munmap(old, kSharedFileSize);
        atomic_store(&state, NULL);
    }
    pthread_mutex_unlock(&_HJProcessLocksMutex);
}

- (void)dealloc {
    if (_mutexInitialized) pthread_mutex_destroy(&_mutex);
}

/// Waits for the lock. NO when the file cannot be used (no permission, disk full): then it is not held.
- (BOOL)lock {
    pthread_mutex_lock(&_mutex);
    if (_fd >= 0 ? [self _setLock:F_WRLCK] : [self _open]) return YES;
    pthread_mutex_unlock(&_mutex);
    return NO;
}

- (void)unlock {
    [self _setLock:F_UNLCK];
    pthread_mutex_unlock(&_mutex);
}

/// `lock` if nobody has it, in this process or another. Does not wait, and does not open the file.
- (BOOL)tryLock {
    if (pthread_mutex_trylock(&_mutex) != 0) return NO;
    struct flock range = {.l_type = F_WRLCK, .l_whence = SEEK_SET, .l_start = 0, .l_len = 1};
    if (_fd >= 0 && fcntl(_fd, F_SETLK, &range) == 0) return YES;
    pthread_mutex_unlock(&_mutex);
    return NO;
}

/// With the lock held: whether its file is still the one in the directory.
- (BOOL)isCurrent {
    struct stat mine, there;
    return fstat(_fd, &mine) == 0 && stat(_path.fileSystemRepresentation, &there) == 0 && mine.st_ino == there.st_ino && mine.st_dev == there.st_dev;
}

/// With the lock held, after the directory was replaced: the lock of the file there now. NO: no lock is held any more.
- (BOOL)renew {
    if (_fd >= 0) close(_fd);
    _fd = -1;
    // the old memory stays mapped: another storage of this process may be reading it. Few directories are replaced
    if ([self _open]) return YES;
    pthread_mutex_unlock(&_mutex);
    return NO;
}

- (BOOL)_setLock:(short)type {
    struct flock range = {.l_type = type, .l_whence = SEEK_SET, .l_start = 0, .l_len = 1};
    while (fcntl(_fd, F_SETLKW, &range) != 0) {
        // EDEADLK: the system looks at processes, not threads, so two that each wait for a lock the other holds in
        // another thread look like a deadlock. It is none: no thread waits for one while it holds another.
        if (errno == EDEADLK) usleep(500);
        else if (errno != EINTR) return NO;
    }
    return YES;
}

/// Whether the open file may be used, i.e. overwritten: of our size, or shorter and nothing in it (its first write was
/// interrupted). Otherwise something else has a file of this name here.
- (BOOL)_isOwnFileOfSize:(off_t)size {
    if (size == 0 || size == (off_t)kSharedFileSize) return YES;
    if (size > (off_t)kSharedFileSize) return NO;
    uint8_t *bytes = calloc(1, kSharedFileSize);
    BOOL empty = bytes && pread(_fd, bytes, (size_t)size, 0) == (ssize_t)size;
    for (off_t i = 0; empty && i < size; i++) empty = bytes[i] == 0;
    free(bytes);
    return empty;
}

/// Opens the file, takes the lock, and maps the memory.
- (BOOL)_open {
    for (int attempt = 0; attempt < 10; attempt++) {
        _fd = open(_path.fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
        if (_fd < 0) return NO;
        struct stat st;
        BOOL ok = [self _setLock:F_WRLCK];
        if (ok && ![self isCurrent]) { // replaced before it was locked
            close(_fd);
            _fd = -1;
            continue;
        }
        ok = ok && fstat(_fd, &st) == 0 && [self _isOwnFileOfSize:st.st_size];
        if (ok && st.st_size < (off_t)kSharedFileSize) {
            // written, not only made longer: a write to mapped memory must not find the disk full
            void *zeros = calloc(1, kSharedFileSize);
            ok = zeros && pwrite(_fd, zeros, kSharedFileSize, 0) == (ssize_t)kSharedFileSize;
            free(zeros);
            // It holds no content of the cache, and must stay readable while the device is locked: class D, i.e.
            // NSFileProtectionNone. Not with NSFileManager: that opens and closes the file, which drops the lock.
            (void)fcntl(_fd, F_SETPROTECTIONCLASS, 4);
        }
        void *memory = ok ? mmap(NULL, kSharedFileSize, PROT_READ | PROT_WRITE, MAP_SHARED, _fd, 0) : MAP_FAILED;
        if (memory == MAP_FAILED) {
            close(_fd);
            _fd = -1;
            return NO;
        }
        HJSharedState *shared = memory;
        if (atomic_load(&shared->version) != kSharedStateVersion) {
            memset(memory, 0, kSharedFileSize);
            atomic_store(&shared->version, kSharedStateVersion);
        }
        atomic_store(&state, shared);
        return YES;
    }
    return NO;
}

@end

/// Counts the changes that other processes make, by key. Of one storage; the memory caches above it use it too, and may
/// outlive the storage.
@interface _HJKVKeyChanges : NSObject {
@public
    _HJKVProcessLock *lock;
    _Atomic(uint32_t) *own; // the part of HJSharedState.changes made by this storage
    atomic_bool observing;  // this process wants to hear of changes
    _Atomic(uint64_t) _lastPost; // CLOCK_MONOTONIC, ns
    uint32_t _pid;
    char _notificationName[48];
}
@end

@implementation _HJKVKeyChanges

- (instancetype)initWithLock:(_HJKVProcessLock *)processLock directory:(NSString *)directory {
    self = [super init];
    lock = processLock;
    _pid = (uint32_t)getpid();
    // the same in every process; two directories with one name would only look at their counters once too often
    uint64_t hash = 14695981039346656037ull;
    for (const char *c = directory.fileSystemRepresentation; *c; c++) hash = (hash ^ (uint8_t)*c) * 1099511628211ull;
    snprintf(_notificationName, sizeof(_notificationName), "com.hj.cache.changed.%016llx", hash);
    own = calloc(HJ_KEY_BUCKETS, sizeof(*own));
    return self;
}

- (void)dealloc {
    [lock relinquish];
    free(own);
}

/// Call with the lock between processes held.
- (void)noteBucket:(NSUInteger)bucket {
    // `own` first, and read last below: a change made here never looks like one of another process that is then missed
    atomic_fetch_add(&own[bucket], 1);
    atomic_fetch_add(&atomic_load(&lock->state)->changes[bucket], 1);
}

/// Counts a change of every key by a process that is gone. Not in `own`: it is one for this process too.
- (void)noteChangesOfOther {
    HJSharedState *state = atomic_load(&lock->state);
    for (NSUInteger i = 0; i < HJ_KEY_BUCKETS; i++) atomic_fetch_add(&state->changes[i], 1);
}

/// Before anything is changed, or after changes were counted. See "Several processes". `always`: also within the interval.
/// Returns whether it sent the notification.
- (BOOL)postNow:(BOOL)always {
    HJSharedState *state = atomic_load(&lock->state);
    if (!state || !atomic_load(&state->observed)) return NO;
    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    uint64_t last = atomic_load(&_lastPost);
    do {
        if (!always && last != 0 && now < last + kPostInterval) return NO;
    } while (!atomic_compare_exchange_weak(&_lastPost, &last, now));
    return notify_post(_notificationName) == NOTIFY_STATUS_OK;
}

/// Whether another process holds the lock.
- (BOOL)isOtherAtWork {
    HJSharedState *state = atomic_load(&lock->state);
    uint32_t holder = state ? atomic_load(&state->changing) : 0;
    return holder != 0 && holder != _pid && holder != kChangesCounted;
}

- (NSString *)notificationName {
    return @(_notificationName);
}

/// How long after a notification there may be changes without another one.
- (NSTimeInterval)quietTime {
    return (double)kPostInterval / NSEC_PER_SEC;
}

- (uint32_t)foreignChangesOfBucket:(NSUInteger)bucket {
    HJSharedState *state = atomic_load(&lock->state);
    uint32_t all = state ? atomic_load(&state->changes[bucket]) : 0;
    return all - atomic_load(&own[bucket]);
}

/// Whether another process was killed while it held the lock, and the storage has not been looked after since. Counts
/// what that process may have changed. See "Several processes".
- (BOOL)otherWasInterrupted {
    HJSharedState *state = atomic_load(&lock->state);
    uint32_t holder = state ? atomic_load(&state->changing) : 0;
    if (holder == 0 || holder == _pid) return NO;
    if (holder == kChangesCounted) return YES;
    if (![lock tryLock]) return NO; // it is at work
    state = atomic_load(&lock->state);
    BOOL interrupted = atomic_load(&state->changing) != 0;
    if (interrupted) {
        [self noteChangesOfOther];
        atomic_store(&state->changing, kChangesCounted); // last: if this process is killed too, the next one counts
    }
    [lock unlock];
    if (interrupted) [self postNow:NO];
    return interrupted;
}

/// Does not wait for a lock.
- (uint32_t)versionOfKey:(NSString *)key {
    [self otherWasInterrupted];
    return [self foreignChangesOfBucket:HJKeyBucket(key)];
}

@end

/// Merges the WAL into the database file on its own connection, so no checkpoint ever runs under the
/// storage lock (a checkpoint copies pages and syncs the file: milliseconds). Shared with the queue blocks.
@interface _HJKVCheckpointer : NSObject {
@public
    atomic_bool scheduled;
    BOOL opensUnderLock; // see "Several processes": only openIfNeeded opens the connection
}
@end

@implementation _HJKVCheckpointer {
    const HJSQLiteAPI *_api;
    NSString *_dbPath;
    sqlite3 *_db;
    pthread_mutex_t _mutex;
    BOOL _mutexInitialized;
    BOOL _invalidated;
    BOOL _mayOpen; // NO from closeInvalidating: until the storage has its database open again
    atomic_bool _isOpen;
}

- (instancetype)initWithAPI:(const HJSQLiteAPI *)api dbPath:(NSString *)dbPath {
    self = [super init];
    if (self) {
        _api = api;
        _dbPath = dbPath.copy;
        _mayOpen = YES;
        _mutexInitialized = (pthread_mutex_init(&_mutex, NULL) == 0);
    }
    return self;
}

- (void)dealloc {
    if (_db) _api->close_v2(_db);
    if (_mutexInitialized) pthread_mutex_destroy(&_mutex);
}

/// PASSIVE: never blocks the storage's connection, copies what it can. NO on an error; another connection that is
/// busy is none (what is left in the WAL is merged later).
- (BOOL)checkpoint {
    int result = HJ_SQLITE_ERROR;
    pthread_mutex_lock(&_mutex);
    if (!_invalidated) {
        if (!opensUnderLock) [self _open];
        if (_db) result = _api->wal_checkpoint_v2(_db, NULL, 0 /* SQLITE_CHECKPOINT_PASSIVE */, NULL, NULL);
    }
    pthread_mutex_unlock(&_mutex);
    int primary = result & 0xFF;
    return primary == HJ_SQLITE_OK || primary == 5 /* SQLITE_BUSY */ || primary == 6 /* SQLITE_LOCKED */;
}

/// Call with `_mutex` held. A connection that cannot read the database is not kept: the next checkpoint tries again.
- (void)_open {
    if (_db || !_mayOpen) return;
    int result = _api->open_v2(_dbPath.fileSystemRepresentation, &_db, HJ_SQLITE_OPEN_READWRITE | HJ_SQLITE_OPEN_NOMUTEX, NULL);
    // a new connection finds out about the WAL only once it reads the database
    if (result == HJ_SQLITE_OK) result = _api->exec(_db, "select count(*) from sqlite_master;", NULL, NULL, NULL);
    if (result == HJ_SQLITE_OK) return;
    if (_db) _api->close_v2(_db);
    _db = NULL;
}

/// Call with the lock between processes held. Does not wait for a checkpoint once the connection is open.
- (void)openIfNeeded {
    if (!opensUnderLock || atomic_load(&_isOpen)) return;
    pthread_mutex_lock(&_mutex);
    if (!_invalidated) [self _open];
    atomic_store(&_isOpen, _db != NULL);
    pthread_mutex_unlock(&_mutex);
}

/// Between these no checkpoint runs. On one thread.
- (void)pause {
    pthread_mutex_lock(&_mutex);
}

- (void)resume {
    pthread_mutex_unlock(&_mutex);
}

/// Closes the connection (the database is about to be deleted or replaced). A checkpoint that is already queued must
/// not open it meanwhile: it would keep the deleted file, and fail from then on. So none does before allowOpening.
/// `invalidate`: never open it again.
- (void)closeInvalidating:(BOOL)invalidate {
    pthread_mutex_lock(&_mutex);
    if (_db) _api->close_v2(_db);
    _db = NULL;
    _mayOpen = NO;
    atomic_store(&_isOpen, false);
    if (invalidate) _invalidated = YES;
    pthread_mutex_unlock(&_mutex);
}

/// The storage has opened the database at the path.
- (void)allowOpening {
    pthread_mutex_lock(&_mutex);
    _mayOpen = YES;
    pthread_mutex_unlock(&_mutex);
}

@end

/// A background checkpoint is scheduled after this many writes or bytes written since the last one.
static const int kCheckpointWriteCount = 128;
static const int64_t kCheckpointWriteBytes = 4 * 1024 * 1024;
/// After this long without a write, the WAL is checkpointed and truncated to zero bytes.
static const NSTimeInterval kIdleCheckpointDelay = 2;
/// A WAL larger than this is emptied while writes keep coming (see _limitWALSize); one of twice the size by the write
/// itself (see _emptyLargeWALLocked).
static const off_t kMaxWALSize = 32 * 1024 * 1024;
/// How often that is tried again when somebody reads the WAL at that moment.
static const int kIdleCheckpointRetries = 5;
static NSString *const kBusyTimeoutSQL = @"pragma busy_timeout = 1000;";
/// A trim to a size or count schedules a checkpoint right away only when it removed at least this many items.
/// Small trims (HJDiskCache trims after each write that goes over a limit) are counted like any other write
/// (kCheckpointWriteCount / kCheckpointWriteBytes, then the idle checkpoint): a checkpoint per trim cost ~20%
/// of the write throughput of a burst over the limit.
static const NSUInteger kCheckpointAfterTrimCount = 32;
/// Rows removed per transaction (and lock hold) by trims and batch removals: see "Removals in batches".
static const NSUInteger kRemoveBatchSize = 256;
/// Data files up to this size are unlinked in place, under the lock: for them it costs no more than the rename into
/// trash/ would, and saves the second pass that empties it. Larger ones take longer to free (1MB: ~3x a rename) and go to trash/.
static const off_t kUnlinkInPlaceSize = 256 * 1024;
// The WAL is cut back to 4MB ("pragma journal_size_limit" in _dbInitialize) when SQLite restarts it, i.e. when a write
// finds all of it merged; see _limitWALSize and _emptyLargeWALLocked for writes that come too fast for that.
#define HJ_SQLITE_CHECKPOINT_TRUNCATE 3

/*
 Threading
 ---------
 `_lock` guards the database connection, the running totals, and the metadata syscalls that must stay in
 step with the index (rename into place, unlink or move to trash). The bytes of data files are read and written
 outside of it:

 - a file write goes to a unique temp file first, then is renamed into place and indexed under the lock
   (concurrent writes of the same key: the last one to commit wins);
 - a file read takes the row under the lock and reads the file without it; if the file is gone, it checks
   the row again and drops it only if it still points to a missing file;
 - a removal unlinks small files under the lock, and only renames larger ones (kUnlinkInPlaceSize) into `trash/`;
   those are unlinked later on the trash queue.
 Inline values are copied in and out of the database under the lock. A read never writes to the database:
 its access time is kept in memory and written later in a batch (see kMaxPendingAccessTimes).
 */
@implementation HJKVStorage {
    const HJSQLiteAPI *_api;
    /// `path` with its symlinks resolved when the storage was created, so that one pointed elsewhere later does not
    /// split the storage over two directories. Every path below is in it.
    NSString *_root;
    NSString *_dbPath;
    NSString *_dataPath;
    NSString *_trashPath;
    NSString *_tempPath;

    sqlite3 *_db;
    char *_dbPathForStat; // _dbPath, converted once: every change uses it
    char *_walPathForStat;
    /// Identity of the open database file, 0: unknown (see "Directory replaced").
    dev_t _dbDevice;
    ino_t _dbInode;
    /// How many times the directory was found replaced.
    NSUInteger _replacedCount;
    /// How many times everything was removed (_resetLocked).
    NSUInteger _resetCount;
    // One set per active progress clear or move. Writes invalidate the old version in every outstanding snapshot.
    NSMutableArray<NSMutableSet<NSString *> *> *_clearSnapshots;
    /// See "Damaged database". The time of the last attempt, 0: none.
    BOOL _damaged;
    BOOL _repairScheduled;
    NSTimeInterval _lastRepairTime;
    /// Tests only: called while a rebuilt database is installed, at stage 1 (staged), 4 (old WAL moved aside), 2
    /// (checked, about to be renamed) and 3 (a flush of the directory). NO stops there, as if the process had been
    /// killed (3: as if the flush failed).
    BOOL (^_installHook)(int stage);
    /// A positive boundary identifies pre-recovery rows. A negative boundary means their provenance was lost and
    /// reading a row must never confirm the format. Loaded by _dbStoredValueFormat.
    atomic_bool _formatUnconfirmed;
    int64_t _unconfirmedMaxRow;
    CFMutableDictionaryRef _stmtCache;
    NSTimeInterval _lastOpenErrorTime;
    /// Result code of the last failed open / statement run by _dbOpen, _dbInitialize (tells corruption from the rest).
    int _lastSQLiteError;
    /// The storage could not be opened yet (see "Opening"): every access retries, at most every kMinReopenInterval.
    BOOL _needsStartup;
    /// Failed attempts since the storage was last open after which the next access may try at once (see _openAgainLocked).
    int _quickReopens;
    /// The database file was there during the attempt that runs, and was not deleted by it.
    BOOL _sawDatabase;
    /// Format of the values claimed by the cache on top, 0: none. Refused: the database turned out to hold the other
    /// one, and stays closed (see "Value format").
    int _valueFormat;
    BOOL _valueFormatRefused;
    /// HJKVStorageDurability; read without the lock by the file writes.
    atomic_int _durability;
    /// Cross-thread error logging flag.
    atomic_bool _errorLogsEnabled;
    // Running totals of the index, so count and size are O(1). Kept in step by every write and delete once
    // loaded; loaded from the table (one scan) the first time they are needed after opening or after a failure,
    // not when opening: a cache is often opened at launch and asked for its totals only by a later trim.
    int64_t _itemCount;
    int64_t _itemSize;
    BOOL _totalsValid;
    /// File id -> names of the rows without an id that lead to that file, for names that are not plain ASCII: the file
    /// system takes different spellings of those for one name, and SQLite does not. Loaded when a removal first needs it,
    /// nil before. Writes store an id, so such rows only get fewer while open: a name listed here may be out of use
    /// (it is looked up again before it counts), but none is missing.
    NSDictionary<NSNumber *, NSArray<NSString *> *> *_namesWithoutID;
    /// key -> last access time not yet written to the table. A read never writes to the database.
    NSMutableDictionary<NSString *, NSNumber *> *_pendingAccess;
    /// A read writes them once there are this many: raised after a failure, so not every read tries again.
    NSUInteger _pendingAccessFlushCount;
    /// Collects the rowids of rows without a usable key while a trim or a clear reads the table (see there), else nil.
    NSMutableArray<NSNumber *> *_rowsWithoutKey;
    _HJKVCheckpointer *_checkpointer;
    dispatch_queue_t _checkpointQueue;
    int _writesSinceCheckpoint;
    int64_t _bytesSinceCheckpoint;
    /// Counts writes, so an idle checkpoint can tell whether one came since it was scheduled.
    uint64_t _writeSerial;
    off_t _maxWALSize; // kMaxWALSize; tests set another
    off_t _notEmptiedWALSize; // the size at which a write could not empty the WAL, or 0
    BOOL _emptyWALAtNextWrite; // a write on the main thread left it to the next one on another thread
    BOOL _idleCheckpointScheduled;
    int _idleCheckpointRetries; // since the last write
    BOOL _deallocating;

    NSFileManager *_fileManager;
    dispatch_queue_t _trashQueue;
    _HJKVTrashState *_trashState;
    BOOL _needsTrashEmpty;
    pthread_mutex_t _lock;
    BOOL _lockInitialized;

    // See "Several processes".
    _HJKVProcessLock *_processLock; // nil: one process
    BOOL _processLocked;
    BOOL _processLockFailed; // since `_lock` was taken: the storage cannot be used now
    uint64_t _seenResets;
    _HJKVKeyChanges *_keyChanges;
    BOOL _allKeysChanged; // since the lock was taken
    BOOL _tellsOnceOpen;  // _allKeysChanged was counted while no database was open: see _unlockProcesses
    BOOL _changedByOther; // by a process that was killed before it counted what it changed
    BOOL _postsChanges;   // changes were counted since `_lock` was taken
    BOOL _announced;      // a notification was sent since then, before they were made

    // See "Suspension". Times are of CLOCK_MONOTONIC, in ns.
    /// The process may be suspended at any time, and the storage is in a shared container.
    atomic_bool _maySuspend;
    atomic_bool _activityRunning;
    atomic_bool _activityExpired;
    _Atomic(uint64_t) _lastUse;
    /// The system gave no more time: none is asked for before this time.
    _Atomic(uint64_t) _noActivityBefore;
    dispatch_semaphore_t _activityWake;
    atomic_int _mainThreadWaits;
    atomic_bool _pausing;     // a pause after an expired activity holds `_lock`, or waits for it
    atomic_int _processWaits; // threads that wait for the lock between processes, without `_lock`
    atomic_int _ownerWaits;   // threads that have the lock between processes and wait for `_lock`
    atomic_uint _ownerTurns;  // how many of these waits have ended
    uint64_t _ownerPatience; // kOwnerPatience; tests set another one
    uint64_t _expiredPause; // kExpiredPause; tests set a shorter one
    uint64_t _pauseCheckInterval; // kActivityCheckInterval; tests set a longer one
    uint64_t _activityIdleTime;     // kActivityIdleTime; tests set a longer one
    uint64_t _activityStartTimeout; // kActivityStartTimeout; tests set a longer one
}

#pragma mark - Lock

static inline uint64_t HJMonotonicTime(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC); // goes on while the process is suspended
}

- (void)_lock {
    [self _lockInProcess];
    [self _lockProcesses];
}

/*
 Reads and the owner of the lock between processes
 -------------------------------------------------
 The owner, a thread that has the lock between processes, can only try `_lock` (see _lockProcesses). That never succeeds
 while reads follow each other without a gap. So while an owner waits (`_ownerWaits`):
 - a read that begins now waits until that owner has had its turn (`_ownerTurns`): it has `_lock`, or has given up. The
   reads that were here before are then done one after the other, and the lock is free, however long each of them takes.
 - A read lets one owner go first, not the next one too: then it queues for `_lock`, which is fair. So writes without a
   pause do not keep reads from going on, and an owner lets each thread go first about once.
 Neither waits longer than kOwnerPatience. An owner that has not got `_lock` by then gives the other lock back, for the
 other processes, and starts again (_lockProcesses): a change waits, it is not lost.
 */

/// Before a read. Waits only while an owner does.
- (void)_letOwnerGoFirst {
    if (atomic_load(&_ownerWaits) == 0) return;
    unsigned turns = atomic_load(&_ownerTurns);
    uint64_t end = HJMonotonicTime() + _ownerPatience;
    while (atomic_load(&_ownerWaits) > 0 && atomic_load(&_ownerTurns) == turns && HJMonotonicTime() < end) usleep(50);
}

/// `_lock`, for a read: other processes may go on changing the storage. What is written after all needs _lockProcesses.
- (void)_lockForReading {
    if (_processLock) [self _letOwnerGoFirst];
    [self _lockInProcess];
    if (_processLock && (!_db || [self _isReplacedByOtherLocked] || [_keyChanges otherWasInterrupted])) [self _lockProcesses];
}

- (void)_lockInProcess {
    if (!atomic_load_explicit(&_maySuspend, memory_order_relaxed)) {
        pthread_mutex_lock(&_lock);
        return;
    }
    BOOL main = [NSThread isMainThread]; // see "Suspension": it ends a pause, whether that has begun or is about to
    if (main) {
        atomic_fetch_add(&_mainThreadWaits, 1);
        // Only a pause waits for it: without one the signals would add up. None is missed: a pause sets `_pausing`
        // before it looks at `_mainThreadWaits`, here it is the other way round (both sequentially consistent).
        if (atomic_load(&_pausing)) dispatch_semaphore_signal(_activityWake);
    }
    [self _keepProcessRunning:YES];
    pthread_mutex_lock(&_lock);
    if (main) atomic_fetch_sub(&_mainThreadWaits, 1);
}

/// Unlocks, then (outside the lock) schedules emptying the trash if files were moved into it.
- (void)_unlock {
    BOOL emptyTrash = _needsTrashEmpty;
    _needsTrashEmpty = NO;
    _processLockFailed = NO;
    if (_processLocked) [self _unlockProcesses];
    BOOL post = _postsChanges, announced = _announced;
    _postsChanges = _announced = NO;
    pthread_mutex_unlock(&_lock);
    if (post) [_keyChanges postNow:announced];
    if (emptyTrash) [self _fileEmptyTrashInBackground];
}

/// Call with `_lock` held, before anything was read or changed: while another process (or storage) has the lock, `_lock`
/// is given up, so that reads go on. Nobody waits for the lock between processes while holding `_lock`; so who has
/// that one may wait for `_lock`. Not while a pause (see "Suspension") holds it, for seconds: that must not find the lock
/// of the file held.
/// Once it returns this storage has open what the other processes left.
- (void)_lockProcesses {
    if (!_processLock || _processLocked) return;
    BOOL locked = [_processLock tryLock], usable = YES;
    while (!locked && usable) {
        atomic_fetch_add(&_processWaits, 1);
        pthread_mutex_unlock(&_lock);
        usable = [_processLock lock];
        if (usable) {
            locked = [self _lockInProcessSoon];
            if (!locked) [_processLock unlock];
        }
        if (!locked) [self _lockInProcess];
        atomic_fetch_sub(&_processWaits, 1);
        if (!locked && usable) locked = [_processLock tryLock];
    }
    [self _didLockProcesses:locked];
}

/// For a read that has something to write, which can wait: does not wait, and keeps `_lock`.
- (BOOL)_tryLockProcesses {
    if (!_processLock || _processLocked) return YES;
    if (![_processLock tryLock]) return NO;
    [self _didLockProcesses:YES];
    return _processLocked;
}

/// How long an owner may go on waiting for `_lock` since `start`. Not at all once a pause begins; and only for a moment
/// when the process may be suspended at any time (in the background, without an activity): it would keep the lock then.
- (BOOL)_mayOwnerWaitSince:(uint64_t)start {
    if (atomic_load(&_pausing)) return NO;
    BOOL unprotected = atomic_load(&_maySuspend) && !atomic_load(&_activityRunning);
    return HJMonotonicTime() - start < (unprotected ? MIN(kUnprotectedOwnerPatience, _ownerPatience) : _ownerPatience);
}

/// `_lock`, with the lock between processes held (see "Reads and the owner of the lock between processes"). NO: not now.
- (BOOL)_lockInProcessSoon {
    if (atomic_load(&_maySuspend)) [self _keepProcessRunning:YES];
    BOOL locked = pthread_mutex_trylock(&_lock) == 0;
    if (locked) return YES;
    atomic_fetch_add(&_ownerWaits, 1); // reads that begin now wait: see _lockForReading
    uint64_t start = HJMonotonicTime();
    while (!locked && [self _mayOwnerWaitSince:start]) {
        usleep(100);
        locked = pthread_mutex_trylock(&_lock) == 0;
    }
    atomic_fetch_add(&_ownerTurns, 1);
    atomic_fetch_sub(&_ownerWaits, 1);
    return locked;
}

- (void)_didLockProcesses:(BOOL)locked {
    _processLocked = locked;
    _processLockFailed = !_processLocked;
    if (!_processLocked) return;
    HJSharedState *found = atomic_load(&_processLock->state);
    // Until _unlockProcesses. Before anything can be changed, also without a database open here: it may be opened and
    // written with this lock, and should the process be killed then, the others must count again.
    BOOL totalsValid = atomic_exchange(&found->totalsValid, 0) != 0;
    BOOL interrupted = atomic_exchange(&found->changing, _keyChanges->_pid) != 0;
    if (interrupted) _changedByOther = YES;
    if (atomic_load(&_keyChanges->observing)) atomic_store(&found->observed, 1);
    if ([_keyChanges postNow:NO]) _announced = YES;
    if (!_db) {
        if (![_processLock isCurrent]) [self _renewProcessLock];
        return;
    }
    if ([self _isReplacedByOtherLocked] || (interrupted && [self _isReplacedLockedUnknown:NO])) {
        uint64_t resets = atomic_load(&atomic_load(&_processLock->state)->resets);
        if (resets != _seenResets) _resetCount++; // as if removed here
        [self _reopenLocked];
        return; // opening may have removed entries (a damaged database): its own totals, or none, are right
    }
    _totalsValid = totalsValid;
    _itemCount = atomic_load(&found->count);
    _itemSize = atomic_load(&found->size);
}

- (void)_unlockProcesses {
    HJSharedState *state = atomic_load(&_processLock->state);
    if (_db) {
        if (_dbInode) atomic_store(&state->dbInode, (uint64_t)_dbInode);
        atomic_store(&state->count, _itemCount);
        atomic_store(&state->size, _itemSize);
        atomic_store(&state->totalsValid, _totalsValid ? 1 : 0);
    }
    if (_allKeysChanged || (_tellsOnceOpen && _db)) {
        // after the inode: who sees the new count finds the new database. Without one open here there is no new inode,
        // and the others read the old database again: they are told once more when it is.
        for (NSUInteger i = 0; i < HJ_KEY_BUCKETS; i++) [_keyChanges noteBucket:i];
        _allKeysChanged = NO;
        _tellsOnceOpen = !_db;
        _postsChanges = YES;
    }
    if (_changedByOther) {
        [_keyChanges noteChangesOfOther];
        _changedByOther = NO;
        _postsChanges = YES;
    }
    atomic_store(&state->changing, 0);
    _totalsValid = NO; // what is here is only good while the lock is held
    _processLocked = NO;
    [_processLock unlock];
}

/// The directory was replaced: the lock of the one there now. NO: no lock is held any more.
- (BOOL)_renewProcessLock {
    atomic_store(&atomic_load(&_processLock->state)->changing, 0); // of the old one
    if ([self _createDirectories]) {
        _processLocked = [_processLock renew]; // gives the old one back in any case
    } else {
        [_processLock unlock];
        _processLocked = NO;
    }
    if (!_processLocked) {
        _processLockFailed = YES;
        return NO;
    }
    // as in _didLockProcesses:
    HJSharedState *state = atomic_load(&_processLock->state);
    if (atomic_exchange(&state->changing, _keyChanges->_pid) != 0) _changedByOther = YES;
    if (atomic_load(&_keyChanges->observing)) atomic_store(&state->observed, 1);
    atomic_store(&state->totalsValid, 0);
    return YES;
}

/// Whether another process has put another database in place of the open one.
- (BOOL)_isReplacedByOtherLocked {
    HJSharedState *state = atomic_load(&_processLock->state);
    uint64_t inode = state ? atomic_load(&state->dbInode) : 0;
    return inode != 0 && _dbInode != 0 && inode != (uint64_t)_dbInode;
}

/// Tells the other processes that `key` has changed. Once that is committed: one that reads the old value after it
/// saw the new count would take it for current.
- (void)_noteKeyChanged:(NSString *)key {
    if (!_processLocked) return;
    [_keyChanges noteBucket:HJKeyBucket(key)];
    _postsChanges = YES;
}

/// A number that changes when another process changes `key` (or, rarely, another key).
- (uint32_t)_foreignChangesOfKey:(NSString *)key {
    return _processLocked ? [_keyChanges versionOfKey:key] : 0;
}

/// The same for all, by bucket. nil with one process.
- (NSData *)_foreignChanges {
    if (!_processLocked) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:HJ_KEY_BUCKETS * sizeof(uint32_t)];
    uint32_t *counts = data.mutableBytes;
    for (NSUInteger i = 0; i < HJ_KEY_BUCKETS; i++) counts[i] = [_keyChanges foreignChangesOfBucket:i];
    return data;
}

/// The number of a change that is about to be made, 0 with one process. Goes on from the time if the file is new: the
/// numbers in the database, one for each change, are lower than that.
- (int64_t)_nextChangeNumber {
    if (!_processLocked) return 0;
    HJSharedState *state = atomic_load(&_processLock->state);
    uint64_t number = atomic_load(&state->lastChange);
    number = number ? number + 1 : clock_gettime_nsec_np(CLOCK_REALTIME);
    atomic_store(&state->lastChange, number);
    return (int64_t)number;
}

/// Whether another process has stored a value or extended data for `key` since `changes` was taken, when the last change
/// had the number `last`. The count tells most that were not; it may differ for another key.
- (BOOL)_isKey:(NSString *)key writtenByOtherSince:(NSData *)changes number:(int64_t)last {
    if (!changes || ((const uint32_t *)changes.bytes)[HJKeyBucket(key)] == [self _foreignChangesOfKey:key]) return NO;
    sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select 1 from manifest where key = ?1 and change_id > ?2;"];
    if (!stmt) return NO;
    HJBindCacheKey(_api, stmt, 1, key);
    _api->bind_int64(stmt, 2, last);
    BOOL newer = [self _dbStep:stmt] == HJ_SQLITE_ROW;
    _api->reset(stmt);
    return newer;
}

/*
 Suspension
 ----------
 The system kills a process (0xdead10cc) that holds a lock on a file in a shared container (App Group) when it is
 suspended, and SQLite holds some during each read, write and checkpoint. So a storage there asks for time to run
 (an expiring activity) while it is used in the background, or at any time in an app extension, which is not told in a
 reliable way when it may be suspended. One activity covers all uses until there was none for kActivityIdleTime.

 When the time runs out while the storage is still used, the activity ends with the database unused, and it stays so
 for up to kExpiredPause: the process is suspended within that time (5 s after the end, measured on iOS 27). Uses
 wait meanwhile, except on the main thread, which ends the pause: the app may be coming back. They never wait longer,
 as the process may keep running for another reason. After that they run without an activity for kNoActivityTime, or
 until the app is in the foreground. This makes a kill unlikely, not impossible.

 Elsewhere (the app's own container) nothing of this is done: no such rule applies there.
 */

static const uint64_t kActivityIdleTime = 300 * NSEC_PER_MSEC;
static const uint64_t kActivityCheckInterval = 100 * NSEC_PER_MSEC;
static const uint64_t kActivityStartTimeout = 100 * NSEC_PER_MSEC;
static const uint64_t kExpiredPause = 7 * NSEC_PER_SEC;
static const uint64_t kNoActivityTime = 30 * NSEC_PER_SEC;

/// Called once, while the storage is created.
- (void)_watchSuspension {
    if (![_root containsString:@"/Containers/Shared/AppGroup/"]) return;
    _activityWake = dispatch_semaphore_create(0);
    _expiredPause = kExpiredPause;
    _pauseCheckInterval = kActivityCheckInterval;
    _activityIdleTime = kActivityIdleTime;
    _activityStartTimeout = kActivityStartTimeout;
    UIApplication *app = _HJSharedApplication();
    if (!app) {
        atomic_store(&_maySuspend, true); // an app extension: always
        return;
    }
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(_mayBeSuspended) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:self selector:@selector(_willNotBeSuspended) name:UIApplicationWillEnterForegroundNotification object:nil];
    // an app launched in the background gets no notification
    __weak HJKVStorage *weakSelf = self;
    dispatch_block_t check = ^{
        if (app.applicationState == UIApplicationStateBackground) [weakSelf _mayBeSuspended];
    };
    if ([NSThread isMainThread]) check();
    else dispatch_async(dispatch_get_main_queue(), check);
}

- (void)_mayBeSuspended {
    atomic_store(&_maySuspend, true);
    [self _keepProcessRunning:NO]; // for what runs now; the app is not suspended before this notification was handled
}

- (void)_willNotBeSuspended {
    atomic_store(&_maySuspend, false);
    atomic_store(&_noActivityBefore, 0);
    dispatch_semaphore_signal(_activityWake);
}

/// Starts the activity unless it runs. `wait`: until the system has given the time (or said no).
- (void)_keepProcessRunning:(BOOL)wait {
    uint64_t now = HJMonotonicTime();
    atomic_store(&_lastUse, now);
    if (now < atomic_load(&_noActivityBefore) || atomic_exchange(&_activityRunning, true)) return;
    atomic_store(&_activityExpired, false);
    dispatch_semaphore_t answered = dispatch_semaphore_create(0);
    __block atomic_int state = 0; // 1: runs, 2: there was no time at all
    // it keeps the storage until it ends, soon after the last use
    [self _performExpiringActivity:^(BOOL expired) {
        int fresh = 0;
        if (!expired) {
            if (!atomic_compare_exchange_strong(&state, &fresh, 1)) return;
            dispatch_semaphore_signal(answered);
            [self _runActivity];
            return;
        }
        atomic_store(&self->_activityExpired, true);
        if (!atomic_compare_exchange_strong(&state, &fresh, 2)) {
            dispatch_semaphore_signal(self->_activityWake);
        } else {
            dispatch_semaphore_signal(answered);
            [self _endExpiredActivity];
        }
    }];
    if (wait) dispatch_semaphore_wait(answered, dispatch_time(DISPATCH_TIME_NOW, (int64_t)_activityStartTimeout));
}

- (void)_runActivity {
    for (;;) {
        dispatch_semaphore_wait(_activityWake, dispatch_time(DISPATCH_TIME_NOW, (int64_t)kActivityCheckInterval));
        if (atomic_load(&_activityExpired)) {
            [self _endExpiredActivity];
            return;
        }
        uint64_t lastUse = atomic_load(&_lastUse);
        if (atomic_load(&_maySuspend)) {
            if (HJMonotonicTime() - lastUse < _activityIdleTime || atomic_load(&_processWaits) > 0) continue;
            // wait for a use that takes longer
            pthread_mutex_lock(&_lock);
            [_checkpointer pause];
            [_checkpointer resume];
            pthread_mutex_unlock(&_lock);
            if (atomic_load(&_lastUse) != lastUse) continue;
        }
        atomic_store(&_activityRunning, false);
        // A use sets _lastUse before it looks at _activityRunning: one that came just now is either seen here, or has
        // started an activity of its own.
        if (atomic_load(&_lastUse) == lastUse || !atomic_load(&_maySuspend) || atomic_exchange(&_activityRunning, true)) return;
    }
}

/// Returns, which ends the activity, once the database is not used; it stays so for up to kExpiredPause.
- (void)_endExpiredActivity {
    atomic_store(&_noActivityBefore, atomic_load(&_maySuspend) ? HJMonotonicTime() + kNoActivityTime : 0);
    dispatch_semaphore_t paused = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ // a mutex is unlocked by its own thread
        atomic_store(&self->_pausing, true); // first: a thread that has the lock between processes gives it back at once
        pthread_mutex_lock(&self->_lock);
        [self->_checkpointer pause];
        dispatch_semaphore_signal(paused);
        uint64_t end = HJMonotonicTime() + self->_expiredPause;
        while (atomic_load(&self->_mainThreadWaits) == 0 && atomic_load(&self->_maySuspend) && HJMonotonicTime() < end) {
            dispatch_semaphore_wait(self->_activityWake, dispatch_time(DISPATCH_TIME_NOW, (int64_t)self->_pauseCheckInterval));
        }
        atomic_store(&self->_pausing, false);
        [self->_checkpointer resume];
        pthread_mutex_unlock(&self->_lock);
        atomic_store(&self->_activityRunning, false);
    });
    dispatch_semaphore_wait(paused, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)));
}

/// `block` runs with NO on some queue, and the process with it; with YES (too) when the time runs out, or when there is none.
- (void)_performExpiringActivity:(void (^)(BOOL expired))block {
    [[NSProcessInfo processInfo] performExpiringActivityWithReason:@"HJCache database" usingBlock:block];
}

/*
 Directory replaced
 ------------------
 The app may delete the directory of an open storage (clearing Caches), or put another one at its path. The connection
 then still leads to the old database file, where SQLite refuses to write, while data files are opened by path. So a
 change first checks (one stat) that the database at the path is still the open one; if not, the storage is opened
 again at its path, like at a launch: empty if nothing is there. Reads do not check: until the next change they may
 find a value that was stored in the database.
 */

/// Whether the database at the path is not the open one any more. `unknown`: the answer when it cannot be told now.
- (BOOL)_isReplacedLockedUnknown:(BOOL)unknown {
    if (_dbInode == 0) return unknown;
    struct stat st;
    if (stat(_dbPathForStat, &st) == 0) return st.st_ino != _dbInode || st.st_dev != _dbDevice;
    return errno == ENOENT || errno == ENOTDIR ? YES : unknown;
}

/// `_lock`, for a change of the storage.
- (void)_lockForChange {
    [self _lock];
    if (!_db || _processLockFailed || ![self _isReplacedLockedUnknown:NO]) return;
    _replacedCount++;
    NSLog(@"HJKVStorage: %@ was removed or replaced while open; it is opened again.", _root);
    if (_processLocked && ![_processLock isCurrent] && ![self _renewProcessLock]) return;
    [self _reopenLocked];
}

- (void)_reopenLocked {
    [_pendingAccess removeAllObjects]; // of entries that are gone
    [_checkpointer closeInvalidating:NO];
    [self _dbClose]; // SQLite notices that the file has moved, and leaves the files now at its path alone
    _valueFormatRefused = NO;
    [self _openAgainLocked];
}

/// Opens the closed storage at its path, like at a launch. When that fails, the next attempt comes kMinReopenInterval
/// later. But at once (up to kMaxQuickReopens times in a row) when the directory was removed meanwhile: removing it takes
/// many steps, and one that is still going on takes the new database along. The next access then starts from nothing.
- (BOOL)_openAgainLocked {
    struct stat st;
    BOOL made = [self _createDirectories];
    _sawDatabase = stat(_dbPathForStat, &st) == 0;
    if (made && [self _startupOpenLocked]) {
        _needsStartup = NO;
        _quickReopens = 0;
        [self _didOpenLocked];
        return YES;
    }
    _needsStartup = YES;
    // Not for a database that could not be created (no permission, disk full): that one was never there.
    BOOL removed = made && !_processLockFailed && !_valueFormatRefused && stat(_dbPathForStat, &st) != 0 && errno == ENOENT &&
                   (_sawDatabase || (stat(_root.fileSystemRepresentation, &st) != 0 && errno == ENOENT));
    if (removed && _quickReopens < kMaxQuickReopens) {
        _quickReopens++;
        _lastOpenErrorTime = 0;
    } else {
        _lastOpenErrorTime = CACurrentMediaTime();
    }
    return NO;
}

#pragma mark - Files

/// Creates what is missing of the directories. NO if one cannot be created, or something else has its name.
- (BOOL)_createDirectories {
    for (NSString *dir in @[_root, _dataPath, _trashPath, _tempPath]) {
        // the usual case on a launch: the directory exists (one system call instead of NSFileManager's checks)
        if (mkdir(dir.fileSystemRepresentation, 0755) == 0) {
            if (dir == _dataPath) [self _markDataDirectory];
            continue;
        }
        if (errno == EEXIST) {
            struct stat st;
            if (lstat(dir.fileSystemRepresentation, &st) == 0) {
                if (S_ISDIR(st.st_mode)) continue;
                return NO;
            }
        }
        NSError *error = nil;
        if (![_fileManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&error]) {
            NSLog(@"HJKVStorage: %@ cannot be created: %@", dir, error);
            return NO;
        }
        if (dir == _dataPath) [self _markDataDirectory];
    }
    return YES;
}

- (NSString *)_filePathForName:(NSString *)filename {
    return HJIsDataFilename(filename) ? [_dataPath stringByAppendingPathComponent:filename] : nil;
}

/// Moves a data file out of the data directory (call with `_lock` held). It is unlinked in the background.
- (BOOL)_trashFileNamedLocked:(NSString *)filename {
    NSString *path = [self _filePathForName:filename];
    if (!path) return NO;
    NSString *target = [_trashPath stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    if (HJRename(path, target)) {
        _needsTrashEmpty = YES;
        return YES;
    }
    // The trash directory may have been removed. Fall back to deleting in place.
    return errno != ENOENT && HJUnlink(path);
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
    [self _markDataDirectory];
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
            if (!HJIsOwnTemporaryName(name)) continue;
            [manager removeItemAtPath:[trashPath stringByAppendingPathComponent:name] error:NULL];
        }
    });
}

/// Whether `name` is one this class gives to what it puts in tmp/ and trash/. Anything else there is not its own, and stays.
static BOOL HJIsOwnTemporaryName(NSString *name) {
    return name.length == 36 && [[NSUUID alloc] initWithUUIDString:name] != nil;
}

/// Temp files of writes interrupted by a crash. Recent ones may belong to a write in progress. The age is that of the
/// last change of the inode (ctime): a file that is moved or cloned into tmp/ keeps the modification time it had, which
/// may be years ago, and storing it would then race with this. Its ctime is that of the move, from the first moment.
- (void)_removeStaleTempFilesInBackground {
    [self _removeTempFilesOlderThan:kStaleTempFileAge];
}

- (void)_removeTempFilesOlderThan:(NSTimeInterval)age {
    NSString *tempPath = _tempPath;
    dispatch_async(_trashQueue, ^{
        NSFileManager *manager = [NSFileManager new];
        time_t limit = time(NULL) - (time_t)age;
        for (NSString *name in [manager contentsOfDirectoryAtPath:tempPath error:NULL]) {
            if (!HJIsOwnTemporaryName(name)) continue;
            NSString *fullPath = [tempPath stringByAppendingPathComponent:name];
            struct stat st;
            if (lstat(fullPath.fileSystemRepresentation, &st) == 0 && st.st_ctimespec.tv_sec < limit) {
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
        _sawDatabase = YES; // SQLite has opened or created the file
        return YES;
    }
    if (_db) _api->close_v2(_db);
    _db = NULL;
    _lastSQLiteError = result;
    _lastOpenErrorTime = CACurrentMediaTime();
    if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"%s line:%d sqlite open failed (%d).", __FUNCTION__, __LINE__, result);
    return NO;
}

- (void)_dbClose {
    if (_db) [self _dbFlushAccessTimes];
    [_pendingAccess removeAllObjects];
    _pendingAccessFlushCount = 0;
    _itemCount = 0;
    _itemSize = 0;
    _totalsValid = NO;
    _namesWithoutID = nil;
    _damaged = NO; // noticed again if it still is
    atomic_store(&_formatUnconfirmed, NO); // read again with the format
    _unconfirmedMaxRow = 0;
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
    if (result != HJ_SQLITE_OK && atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) {
        NSLog(@"%s line:%d sqlite close failed (%d).", __FUNCTION__, __LINE__, result);
    }
    _db = NULL;
}

- (BOOL)_dbInitialize {
    // wal_autocheckpoint = 0: checkpoints run on the checkpointer's connection, outside of the lock
    // journal_size_limit (4MB): a WAL that grew during a burst of writes does not keep its size forever
    // busy_timeout: the checkpointer's connection can hold a WAL lock for a moment; without a busy handler a write
    // that comes then fails at once with SQLITE_BUSY and the item is lost. Waits for it instead (bounded).
    NSString *sql = [NSString stringWithFormat:@"%@ pragma journal_mode = wal; pragma synchronous = normal; "
                     "pragma wal_autocheckpoint = 0; pragma journal_size_limit = 4194304; %@ %@ %@", kBusyTimeoutSQL, kTableSQL, kIndexSQL, kMetaSQL];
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
    if (_processLock) { // see "Several processes"
        probe = NULL;
        BOOL found = _api->prepare_v2(_db, "select change_id from manifest limit 0;", -1, &probe, NULL) == HJ_SQLITE_OK;
        if (probe) _api->finalize(probe);
        if (!found && ![self _dbExecute:@"alter table manifest add column change_id integer;"]) return NO;
    }
    if (![self _dbCheckFileIdentityBase] || ![self _dbCheckValueFormat]) return NO;
    [self _markDataDirectory];
    [_checkpointer allowOpening];
    return YES;
}

/*
 Value format
 ------------
 The caches on top store either archived objects or raw data (see "Wrappers of one path" in HJDiskCache.m), and one
 that reads the other's values finds nothing but broken entries. The format is therefore kept in hj_meta, so that it
 outlives the instance. A storage without a mark (new, or of an earlier version) takes that of the first cache that
 claims it. The storage may not be open yet when it is claimed (see "Opening"): the mark is then checked when it
 opens, and a storage of the other format stays closed (reads miss, writes fail, removeAllItems removes nothing: see
 _mayWipeLocked). removeAllItems starts a new database, which gets the mark of the current claim.
 */

/// The format in the database; 0: none, -1: it could not be read.
- (int)_dbStoredValueFormat {
    sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select (select value from hj_meta where name = 'value_format'), "
                                               "(select value from hj_meta where name = 'value_format_unconfirmed');"];
    if (!stmt) return -1;
    int result = [self _dbStep:stmt];
    int format = result == HJ_SQLITE_ROW ? _api->column_int(stmt, 0) : 0;
    if (result == HJ_SQLITE_ROW) {
        _unconfirmedMaxRow = _api->column_int64(stmt, 1);
        atomic_store(&_formatUnconfirmed, _unconfirmedMaxRow != 0);
    }
    _api->reset(stmt);
    if (result == HJ_SQLITE_ROW || result == HJ_SQLITE_DONE) return format;
    _lastSQLiteError = result;
    return -1;
}

/// On an open: the claimed format against the stored one. NO when they differ (or on error).
- (BOOL)_dbCheckValueFormat {
    // read claimed or not: it also loads whether the format is confirmed, which every write follows (_dbSaveKey:)
    int stored = [self _dbStoredValueFormat];
    if (stored < 0) return NO;
    if (_valueFormat == 0) return YES; // not claimed (yet)
    if (stored == 0) [self _dbWriteValueFormat];
    if (stored == 0 || stored == _valueFormat) return YES;
    _valueFormatRefused = YES;
    NSLog(@"HJKVStorage: %@ holds values of another cache format (%d, not %d): it is not used. Use another path.", _path, stored, _valueFormat);
    return NO;
}

/// A failure (e.g. disk full) is not an error: the mark is written by a later open.
- (void)_dbWriteValueFormat {
    const HJSQLiteAPI *api = _api;
    int format = _valueFormat;
    [self _dbRun:@"insert or replace into hj_meta (name, value) values ('value_format', ?1);" bind:^int(sqlite3_stmt *s) {
        return api->bind_int64(s, 1, format);
    }];
}

/// Whether removeAllItems may delete everything: not when the storage holds, or may hold, the values of a cache of the
/// other format. An open storage has been checked. One that does not open is asked again now, then read-only (enough
/// when the disk is full, and clearing the cache is what helps then).
- (BOOL)_mayWipeLocked {
    if (_processLockFailed) return NO;
    if (_db || _valueFormat == 0) return YES;
    if (_valueFormatRefused) return NO;
    if (_needsStartup ? [self _createDirectories] && [self _startupOpenLocked] : ([self _dbOpen] && [self _dbInitialize])) return YES;
    [self _dbClose];
    _lastOpenErrorTime = CACurrentMediaTime();
    if (_valueFormatRefused) return NO;
    int stored = [self _storedValueFormatReadOnly];
    if (stored == 0 || stored == _valueFormat) return YES;
    NSLog(@"HJKVStorage: %@ is not cleared: %@.", _path, stored < 0 ? @"the format of its values cannot be read now" : @"it holds values of another cache format");
    return NO;
}

/// _dbStoredValueFormat on a connection of its own that writes nothing; 0 too when there is no database.
- (int)_storedValueFormatReadOnly {
    struct stat st;
    if (stat(_dbPath.fileSystemRepresentation, &st) != 0) return errno == ENOENT ? 0 : -1;
    NSString *uri = [NSURL fileURLWithPath:_dbPath].absoluteString;
    // `immutable` needs neither the WAL nor its index, but does not see what is only in the WAL
    for (NSString *query in @[@"", @"?immutable=1"]) {
        sqlite3 *db = NULL;
        sqlite3_stmt *stmt = NULL;
        int format = -1;
        if (_api->open_v2([uri stringByAppendingString:query].UTF8String, &db, HJ_SQLITE_OPEN_READONLY | HJ_SQLITE_OPEN_URI | HJ_SQLITE_OPEN_NOMUTEX, NULL) == HJ_SQLITE_OK &&
            _api->prepare_v2(db, "select (select value from hj_meta where name = 'value_format');", -1, &stmt, NULL) == HJ_SQLITE_OK &&
            _api->step(stmt) == HJ_SQLITE_ROW) {
            format = _api->column_int(stmt, 0); // NULL: 0
        }
        if (stmt) _api->finalize(stmt);
        if (db) _api->close_v2(db);
        if (format > 0 || (format == 0 && query.length == 0)) return format;
        if (format == 0) {
            NSString *wal = [_root stringByAppendingPathComponent:kDBWalFileName];
            return stat(wal.fileSystemRepresentation, &st) == 0 && st.st_size > 0 ? -1 : 0;
        }
    }
    return -1;
}

/// Claims the format of the values for this instance. NO when the storage holds the other one. Used by HJDiskCache.
- (BOOL)_claimValueFormat:(int)format {
    [self _lock];
    int stored = [self _dbCheck] ? [self _dbStoredValueFormat] : -1;
    BOOL ok = stored <= 0 || stored == format;
    if (ok) {
        _valueFormat = format;
        if (stored == 0) [self _dbWriteValueFormat];
    }
    [self _unlock];
    return ok;
}

/// The file ids in the index are inodes: they only mean something on the file system that wrote them. A restore from
/// a backup or a move to another device recreates every file (new inodes): then the database file has a new inode too,
/// and the stored ids are dropped (the rows are kept; their files are only checked to exist, not to be empty, until rewritten).
- (BOOL)_dbCheckFileIdentityBase {
    struct stat st;
    _dbInode = 0;
    if (_processLocked) _seenResets = atomic_load(&atomic_load(&_processLock->state)->resets);
    if (stat(_dbPath.fileSystemRepresentation, &st) != 0) return YES;
    _dbDevice = st.st_dev;
    _dbInode = st.st_ino;
    int64_t dbFileID = (int64_t)st.st_ino;
    sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select value from hj_meta where name = 'db_file_id';"];
    if (!stmt) return NO;
    int result = [self _dbStep:stmt];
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
    return [self _dbRun:@"insert or replace into hj_meta (name, value) values ('db_file_id', ?1);" bind:^int(sqlite3_stmt *s) {
        return api->bind_int64(s, 1, dbFileID);
    }];
}

/// The database's part of `durability` (call with `_lock` held, on an open connection).
- (BOOL)_dbApplyDurability {
    if (self.durability == HJKVStorageDurabilityFull) {
        return [self _dbExecute:@"pragma synchronous = full; pragma fullfsync = 1; pragma checkpoint_fullfsync = 1;"];
    }
    return [self _dbExecute:@"pragma synchronous = normal; pragma fullfsync = 0; pragma checkpoint_fullfsync = 0;"];
}

- (BOOL)errorLogsEnabled {
    return atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed);
}

- (void)setErrorLogsEnabled:(BOOL)errorLogsEnabled {
    atomic_store_explicit(&_errorLogsEnabled, errorLogsEnabled, memory_order_relaxed);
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
 A storage is wiped only when its layout is older (a version file that says so; or none, and a database without the
 hj_meta table, which 3.0.0 and later always have: 1.0.x) or when SQLite says the database file is damaged
 (SQLITE_CORRUPT / SQLITE_NOTADB) and nothing in it can be saved (see "Damaged database"). A missing version file alone
 says nothing: writing it may have failed (disk full). Files in data/ without anything that says they are of this class
 are left alone, and the storage is not used (see _holdsForeignDataLocked). Any other failure may be temporary and loses
 nothing: no permission (data protection before the first unlock, or NSFileProtectionComplete while locked), disk full,
 I/O error, a lock held by another process. Then the storage is created anyway, unopened: reads miss, writes fail, and
 each access tries again (at most every kMinReopenInterval) until it opens. Only a directory that is removed while the
 storage is opened again does not count as such a failure at first (see _openAgainLocked).
 */

/// Whether the database, if any, has the layout of 3.0.0 or later: 1 yes; 0 no (or there is none, or it is damaged);
/// -1: cannot be read now. On a connection of its own.
- (int)_dbHasCurrentLayout {
    struct stat st;
    if (stat(_dbPathForStat, &st) != 0) return errno == ENOENT ? 0 : -1;
    sqlite3 *db = NULL;
    sqlite3_stmt *stmt = NULL;
    int result = _api->open_v2(_dbPathForStat, &db, HJ_SQLITE_OPEN_READWRITE | HJ_SQLITE_OPEN_NOMUTEX, NULL);
    if (result == HJ_SQLITE_OK) result = _api->prepare_v2(db, "select 1 from sqlite_master where type = 'table' and name = 'hj_meta';", -1, &stmt, NULL);
    if (result == HJ_SQLITE_OK) result = _api->step(stmt);
    if (stmt) _api->finalize(stmt);
    if (db) _api->close_v2(db);
    if (result == HJ_SQLITE_ROW) return 1;
    return result == HJ_SQLITE_DONE || HJSQLiteIsCorruption(result) ? 0 : -1;
}

static NSInteger HJParseVersion(NSString *text);

/// Marks data/ as made or taken over by this class: whenever it is made, and on each opening (data/ of an earlier
/// release). See _holdsForeignDataLocked.
- (void)_markDataDirectory {
    (void)setxattr(_dataPath.fileSystemRepresentation, kDataMarkName, "1", 1, 0, 0);
}

/// Whether data/ has files in it and nothing says that they are of this class: no database, no manifest of 2.x, no
/// version file of this layout, no mark on data/. The directory is then of something else (a wrong path was given), and
/// nothing of it is removed. The mark tells a storage that lost its other files, e.g. when the system cleaned up Caches.
- (BOOL)_holdsForeignDataLocked {
    struct stat st;
    for (NSString *name in @[kDBFileName, kDBWalFileName, kDBRebuiltFileName, kDBWalAsideFileName, kLegacyManifestFileName]) {
        if (lstat([_root stringByAppendingPathComponent:name].fileSystemRepresentation, &st) == 0) return NO;
    }
    int error = 0;
    NSString *version = HJReadSmallTextFile([_root stringByAppendingPathComponent:kStorageVersionFileName], &error);
    if (HJParseVersion(version) == kStorageVersion.integerValue) return NO;
    const char *data = _dataPath.fileSystemRepresentation;
    if (getxattr(data, kDataMarkName, NULL, 0, 0, 0) >= 0) return NO;
    DIR *dir = opendir(data);
    if (!dir) return errno != ENOENT;
    BOOL found = NO;
    struct dirent *entry;
    while (!found && (entry = readdir(dir))) {
        found = strcmp(entry->d_name, ".") != 0 && strcmp(entry->d_name, "..") != 0 && strcmp(entry->d_name, ".DS_Store") != 0;
    }
    closedir(dir);
    return found;
}

- (void)_writeVersion {
    NSString *versionPath = [_root stringByAppendingPathComponent:kStorageVersionFileName];
    NSError *error = nil;
    if ([kStorageVersion writeToFile:versionPath atomically:YES encoding:NSUTF8StringEncoding error:&error]) return;
    if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"HJKVStorage: %@ cannot be written now, a later opening does: %@", versionPath, error);
}

/// Whether nothing of the directory may be removed: its files are not of this class, or the version file says it is of a
/// later release, or that cannot be read now (it may be of one; the launch keeps the storage then too). Checked by every
/// path that removes everything.
- (BOOL)_mustKeepDirectoryLocked {
    int error = 0;
    NSString *text = HJReadSmallTextFile([_root stringByAppendingPathComponent:kStorageVersionFileName], &error);
    if (!text && error != ENOENT) {
        NSLog(@"HJKVStorage: the version of %@ cannot be read now (errno %d): nothing of it is removed.", _root, error);
        return YES;
    }
    if ([self _holdsForeignDataLocked]) {
        NSLog(@"HJKVStorage: the files in %@ are not of this cache: nothing of it is removed.", _dataPath);
        return YES;
    }
    if (HJParseVersion(text) <= kStorageVersion.integerValue) return NO;
    NSLog(@"HJKVStorage: %@ is of a later release: nothing of it is removed.", _root);
    return YES;
}

/// The number in a version file; -1 if there is none (empty or not a number).
static NSInteger HJParseVersion(NSString *text) {
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length == 0 || trimmed.length > 9) return -1;
    NSCharacterSet *digits = [NSCharacterSet characterSetWithCharactersInString:@"0123456789"];
    if ([trimmed rangeOfCharacterFromSet:digits.invertedSet].location != NSNotFound) return -1;
    return trimmed.integerValue;
}

/// Keeps an aside WAL of uncertain ownership (see kDBWalRecoveryFileName), in place of an earlier one.
- (BOOL)_retainUnmatchedWALIn:(int)dir {
    if (renameat(dir, kDBWalAsideFileName.fileSystemRepresentation, dir, kDBWalRecoveryFileName.fileSystemRepresentation) == 0) {
        return [self _syncDirectory:dir];
    }
    return errno == ENOENT;
}

/// Puts a rebuilt database in place, if a crash or an error stopped that: it holds everything (call with `_lock`
/// held). NO if it cannot be done now; then the old database must not be opened, it lacks its WAL.
- (BOOL)_finishRebuildLocked {
    NSString *rebuilt = [_root stringByAppendingPathComponent:kDBRebuiltFileName];
    struct stat st;
    if (lstat(rebuilt.fileSystemRepresentation, &st) != 0) {
        if (errno != ENOENT) return NO;
        // No staged database, but a WAL aside: only left after the rebuilt one was put in place (the rename was done;
        // a replaced database keeps it, see _rebuildLockedAtStartup:). It is of the database replaced by the rebuilt one.
        return HJUnlink([_root stringByAppendingPathComponent:kDBWalAsideFileName]) || errno == ENOENT;
    }
    // Only over the database it was made from: one put there since (a copy, a restore) is opened instead.
    int64_t device = 0, inode = 0;
    int read = [self _rebuiltSourceAt:rebuilt device:&device inode:&inode];
    if (read < 0) return NO;
    int dir = open(_root.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dir < 0) return NO;
    struct stat db;
    BOOL found = read > 0 && fstatat(dir, kDBFileName.fileSystemRepresentation, &db, AT_SYMLINK_NOFOLLOW) == 0;
    if (read > 0 && !found && errno != ENOENT) { // cannot be told now
        close(dir);
        return NO;
    }
    BOOL same = found && (int64_t)db.st_dev == device && (int64_t)db.st_ino == inode;
    if (!same) { // not a rebuild, no database, or another one
        NSLog(@"HJKVStorage: %@: a rebuilt database is left over, not of the database there now; it is removed.", _root);
        BOOL removed = [self _retainUnmatchedWALIn:dir] &&
                       (unlinkat(dir, kDBRebuiltFileName.fileSystemRepresentation, 0) == 0 || errno == ENOENT);
        close(dir);
        return removed;
    }
    BOOL ok = same && [self _installRebuiltIn:dir replacing:&db flushed:NO];
    close(dir);
    if (ok) NSLog(@"HJKVStorage: %@: the rebuilt database was put in place.", _root);
    else if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"HJKVStorage: %@: the rebuilt database cannot be put in place now (errno %d); it is opened later.", _root, errno);
    return ok;
}

/// The database a staged rebuild was made from (marks in it). 1 read; 0 none (not a rebuild, or damaged); -1: cannot
/// be read now.
- (int)_rebuiltSourceAt:(NSString *)path device:(int64_t *)device inode:(int64_t *)inode {
    // immutable: it is never written again, and nothing is created next to it
    NSString *uri = [[NSURL fileURLWithPath:path].absoluteString stringByAppendingString:@"?immutable=1"];
    sqlite3 *db = NULL;
    sqlite3_stmt *stmt = NULL;
    int result = _api->open_v2(uri.UTF8String, &db, HJ_SQLITE_OPEN_READONLY | HJ_SQLITE_OPEN_URI | HJ_SQLITE_OPEN_NOMUTEX, NULL);
    if (result == HJ_SQLITE_OK) result = _api->prepare_v2(db, "select (select value from hj_meta where name = 'rebuilt_from_device'), "
                                                              "(select value from hj_meta where name = 'rebuilt_from_inode');", -1, &stmt, NULL);
    if (result == HJ_SQLITE_OK) result = _api->step(stmt);
    BOOL found = result == HJ_SQLITE_ROW && _api->column_int64(stmt, 1) != 0;
    if (found) {
        *device = _api->column_int64(stmt, 0);
        *inode = _api->column_int64(stmt, 1);
    }
    if (stmt) _api->finalize(stmt);
    if (db) _api->close_v2(db);
    if (found) return 1;
    return result == HJ_SQLITE_ROW || result == HJ_SQLITE_DONE || result == HJ_SQLITE_ERROR || HJSQLiteIsCorruption(result) ? 0 : -1;
}

/// Flushes the directory `dir` (its entries); stage 3 of _installHook.
- (BOOL)_syncDirectory:(int)dir {
    if (_installHook && !_installHook(3)) return NO;
    return HJSyncFile(dir, HJKVStorageDurabilityFull);
}

/// The last steps of a rebuild, in the directory `dir`: remove the old WAL, put kDBRebuiltFileName in place.
/// `replacing`: the database that must be there (else nothing is changed), NULL: any.
- (BOOL)_installRebuiltIn:(int)dir replacing:(const struct stat *)replacing flushed:(BOOL)flushed {
    const char *db = kDBFileName.fileSystemRepresentation, *rebuilt = kDBRebuiltFileName.fileSystemRepresentation;
    const char *wal = kDBWalFileName.fileSystemRepresentation, *shm = kDBShmFileName.fileSystemRepresentation;
    // The staged file and its name must be on the disk before the old WAL goes: after a crash (or on a resume, which
    // may follow one in the same boot, before anything was flushed) only one of the two may be left.
    // `flushed`: done by this process just before (the rebuild flushes both before it goes on).
    if (!flushed) {
        int staged = openat(dir, rebuilt, O_RDONLY | O_CLOEXEC | O_NOFOLLOW);
        if (staged < 0) return NO;
        BOOL ok = HJSyncFile(staged, HJKVStorageDurabilityFull);
        close(staged);
        if (!ok || ![self _syncDirectory:dir]) return NO;
    }
    // Move the WAL away before installing the rebuilt database. A concurrent replacement makes it impossible to
    // establish which database owns the moved WAL, even if the replacement has no WAL at the original path.
    const char *aside = kDBWalAsideFileName.fileSystemRepresentation;
    if (replacing && ![self _isStillDB:replacing in:dir]) {
        errno = EEXIST;
        return NO;
    }
    BOOL moved = renameatx_np(dir, wal, dir, aside, RENAME_EXCL) == 0;
    if (!moved && errno != ENOENT) return NO;
    if (_installHook && !_installHook(4)) return NO;
    if (replacing && ![self _isStillDB:replacing in:dir]) {
        // Leave the aside WAL for the next open to retain.
        errno = EEXIST;
        return NO;
    }
    if (unlinkat(dir, shm, 0) != 0 && errno != ENOENT) return NO;
    if (_installHook && !_installHook(2)) return NO;
    // A plain rename: after it nothing of the rebuild is left, so a crash at any point leaves either the staged file
    // (put in place on the next opening) or the new database. (An exchange would leave the old one under the staged
    // name.) Checked just before; what replaced the database in between, under the lock, would be lost.
    if (replacing && ![self _isStillDB:replacing in:dir]) {
        errno = EEXIST;
        return NO;
    }
    if (renameat(dir, rebuilt, dir, db) != 0) return NO;
    // In place, also when what follows fails or a later opening did this: rows may be lost, the others must be told.
    if (_processLocked) _allKeysChanged = YES;
    // Keep the aside WAL until the new name is durable. A leftover on the next open is retained.
    if (![self _syncDirectory:dir]) return NO;
    unlinkat(dir, aside, 0);
    return YES;
}

/// The checks of a launch (call with `_lock` held): version, then the database. YES when open.
- (BOOL)_startupOpenLocked {
    if (_processLockFailed) return NO;
    NSString *versionPath = [_root stringByAppendingPathComponent:kStorageVersionFileName];
    int error = 0;
    NSString *oldVersion = HJReadSmallTextFile(versionPath, &error);
    if (!oldVersion && error != ENOENT) {
        if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"HJKVStorage: %@ cannot be read now (errno %d); nothing is removed, it is opened later.", versionPath, error);
        return NO;
    }
    // An unknown text (damaged) is no version; a newer one is of a later release: nothing of it is changed.
    NSInteger version = HJParseVersion(oldVersion);
    if (version > kStorageVersion.integerValue) {
        if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"HJKVStorage: %@ is of a later release (version %ld): it is not used, and nothing is removed.", _root, (long)version);
        return NO;
    }
    [_checkpointer closeInvalidating:NO]; // a flush while the storage was not open may have opened it
    if (![self _finishRebuildLocked]) return NO;
    BOOL missing = version < 0; // or empty: a power loss may leave that
    int current = missing ? [self _dbHasCurrentLayout] : version == kStorageVersion.integerValue;
    if (current < 0) {
        if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"HJKVStorage: %@ has no version, and its database cannot be read now; nothing is removed, it is opened later.", _root);
        return NO;
    }
    if (!current) {
        if ([self _holdsForeignDataLocked]) {
            NSLog(@"HJKVStorage: %@ has files that are not of this cache: it is not used, and nothing is removed. Use a directory of its own.", _dataPath);
            return NO;
        }
        // The layout changed (2.x plist manifest, 1.0.x without version file): wipe the old cache once.
        [self _markDataDirectory]; // still known as such if this is interrupted once the index is gone
        if (![self _resetLocked]) return NO;
        HJUnlink([_root stringByAppendingPathComponent:kLegacyManifestFileName]);
        HJUnlink(versionPath); // should the new one not be written, the old one must not wipe the storage again
        [self _writeVersion];
        return YES;
    }
    _lastSQLiteError = 0;
    if ([self _dbOpen] && [self _dbInitialize]) {
        if (missing) [self _writeVersion];
        return YES;
    }
    int result = _lastSQLiteError;
    [self _dbClose];
    if (HJSQLiteIsCorruption(result)) {
        NSTimeInterval now = CACurrentMediaTime();
        if (_lastRepairTime > 0 && now - _lastRepairTime < kMinRepairInterval) return NO;
        int rebuilt = [self _rebuildLockedAtStartup:YES];
        if (rebuilt > 0 && _processLocked) _allKeysChanged = YES; // not `resets`: the entries are kept
        _lastSQLiteError = 0;
        if (rebuilt > 0 && [self _dbOpen] && [self _dbInitialize]) {
            if (missing) [self _writeVersion];
            return YES;
        }
        [self _dbClose];
        if (_valueFormatRefused) return NO;
        if (rebuilt == -1) _lastRepairTime = now;
        if (rebuilt < 0 || (rebuilt > 0 && !HJSQLiteIsCorruption(_lastSQLiteError))) return NO;
        if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"HJKVStorage: %@ is damaged (%d): starting over.", _dbPath, result);
        return [self _resetLocked];
    }
    if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"HJKVStorage: %@ cannot be opened now (%d); nothing is removed, it is opened later.", _dbPath, result);
    return NO;
}

/// Reopens a connection that failed earlier (not too often).
- (BOOL)_dbCheck {
    if (_processLockFailed) return NO;
    if (_db) return YES;
    if (_valueFormatRefused) return NO;
    if (_needsStartup) {
        if (CACurrentMediaTime() - _lastOpenErrorTime < kMinReopenInterval) return NO;
        // At once after a failure (see _openAgainLocked): the lock between processes may have been removed with the
        // directory, and another process may have the new one, and the database there. The next access takes that lock first.
        if (_lastOpenErrorTime == 0 && _processLocked && ![_processLock isCurrent]) return NO;
        return [self _openAgainLocked];
    }
    if (CACurrentMediaTime() - _lastOpenErrorTime < kMinReopenInterval) return NO;
    if ([self _dbOpen] && [self _dbInitialize]) return YES;
    [self _dbClose];
    _lastOpenErrorTime = CACurrentMediaTime();
    return NO;
}

- (BOOL)_dbExecute:(NSString *)sql {
    if (sql.length == 0 || !_db) return NO;
    char *error = NULL;
    int result = _api->exec(_db, sql.UTF8String, NULL, NULL, &error);
    if (result != HJ_SQLITE_OK) _lastSQLiteError = result;
    if (HJSQLiteIsCorruption(result)) [self _noteDamageLocked];
    if (error) {
        if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"%s line:%d sqlite exec error (%d): %s", __FUNCTION__, __LINE__, result, error);
        _api->free(error);
    }
    return result == HJ_SQLITE_OK;
}

/// sqlite3_step on a statement of this connection; notices a damaged database.
- (int)_dbStep:(sqlite3_stmt *)stmt {
    int result = _api->step(stmt);
    if (HJSQLiteIsCorruption(result)) {
        _lastSQLiteError = result;
        [self _noteDamageLocked];
    }
    return result;
}

/// A cached statement, reset and with no bindings.
- (sqlite3_stmt *)_dbPrepareStmt:(NSString *)sql {
    if (![self _dbCheck] || !_stmtCache) return NULL;
    sqlite3_stmt *stmt = (sqlite3_stmt *)CFDictionaryGetValue(_stmtCache, (__bridge const void *)sql);
    if (!stmt) {
        int result = _api->prepare_v2(_db, sql.UTF8String, -1, &stmt, NULL);
        if (result != HJ_SQLITE_OK) {
            if (HJSQLiteIsCorruption(result)) [self _noteDamageLocked];
            if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"%s line:%d sqlite stmt prepare error (%d): %s", __FUNCTION__, __LINE__, result, _api->errmsg(_db));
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
- (BOOL)_dbRun:(NSString *)sql bind:(int (^)(sqlite3_stmt *stmt))bind {
    sqlite3_stmt *stmt = [self _dbPrepareStmt:sql];
    if (!stmt) return NO;
    int result = bind ? bind(stmt) : HJ_SQLITE_OK;
    if (result == HJ_SQLITE_OK) result = [self _dbStep:stmt];
    _api->reset(stmt); // releases the statement's read/write lock right away
    _api->clear_bindings(stmt);
    if (result != HJ_SQLITE_DONE) {
        if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"%s line:%d sqlite statement error (%d): %s", __FUNCTION__, __LINE__, result, _api->errmsg(_db));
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
    if ([self _dbStep:stmt] == HJ_SQLITE_ROW) {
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
    return [self _dbReadRowForKey:key size:size filename:filename fileID:fileID] == HJ_SQLITE_ROW;
}

/// Distinguish a missing row from a failed lookup before mutating the index.
- (int)_dbReadRowForKey:(NSString *)key size:(int64_t *)size filename:(NSString **)filename fileID:(uint64_t *)fileID {
    sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select size, filename, inline_data is null, file_id from manifest where key = ?1;"];
    if (!stmt) return HJ_SQLITE_ERROR;
    int result = HJBindCacheKey(_api, stmt, 1, key);
    if (result == HJ_SQLITE_OK) result = [self _dbStep:stmt];
    if (result == HJ_SQLITE_ROW) {
        if (size) *size = _api->column_int64(stmt, 0);
        // only a row without an inline value owns a data file
        BOOL ownsFile = _api->column_int(stmt, 2) != 0;
        if (filename) *filename = ownsFile ? HJColumnString(_api, stmt, 1) : nil;
        if (fileID) *fileID = ownsFile ? (uint64_t)_api->column_int64(stmt, 3) : 0;
    }
    _api->reset(stmt);
    return result;
}

/// Inserts or replaces a row and updates the totals. `inlineValue` nil: the value is the data file `filename`.
/// Returns the data file of the replaced row (if any) in `oldFile`, and its id.
- (BOOL)_dbSaveKey:(NSString *)key
              size:(int64_t)size
       inlineValue:(NSData *)inlineValue
          filename:(NSString *)filename
            fileID:(uint64_t)fileID
      extendedData:(NSData *)extendedData
           oldFile:(NSString **)oldFile
         oldFileID:(uint64_t *)oldFileID {
    const HJSQLiteAPI *api = _api;
    int64_t timestamp = (int64_t)time(NULL);
    int64_t oldSize = 0;
    NSString *oldFilename = nil;
    int result = [self _dbReadRowForKey:key size:&oldSize filename:&oldFilename fileID:oldFileID];
    if (result != HJ_SQLITE_ROW && result != HJ_SQLITE_DONE) return NO;
    // An existing row is updated in place: "insert or replace" deletes it and rewrites every index entry of it.
    // While the format is unconfirmed (see _confirmValueFormatWithItem:) a row written now must not pass for one of
    // then: it is written anew, past the mark (an update keeps the rowid, and a new row may take a freed lower one).
    BOOL unconfirmed = _unconfirmedMaxRow > 0;
    int64_t mark = _unconfirmedMaxRow;
    int64_t change = [self _nextChangeNumber]; // 0: one process, where the table may not have the column
#define HJ_SAVE_SQL(COLUMN, VALUE, SET) (unconfirmed \
        ? @"insert into manifest (rowid, key, filename, size, inline_data, modification_time, last_access_time, extended_data, file_id" COLUMN ") " \
           "values ((select max(?9, ifnull(max(rowid), 0)) + 1 from manifest), ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8" VALUE ");" \
        : result == HJ_SQLITE_ROW \
        ? @"update manifest set filename = ?2, size = ?3, inline_data = ?4, modification_time = ?5, last_access_time = ?6, extended_data = ?7, file_id = ?8" SET " where key = ?1;" \
        : @"insert into manifest (key, filename, size, inline_data, modification_time, last_access_time, extended_data, file_id" COLUMN ") values (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8" VALUE ");")
    NSString *sql = change ? HJ_SAVE_SQL(", change_id", ", ?10", ", change_id = ?10") : HJ_SAVE_SQL("", "", "");
#undef HJ_SAVE_SQL
    // the removal and the new row in one: a failed write keeps the old one
    if (unconfirmed && ![self _dbExecute:@"savepoint hj_rewrite;"]) return NO;
    BOOL removed = !unconfirmed || result != HJ_SQLITE_ROW || [self _dbRun:@"delete from manifest where key = ?1;" bind:^int(sqlite3_stmt *stmt) {
        return HJBindCacheKey(api, stmt, 1, key);
    }];
    BOOL ok = removed && [self _dbRun:sql bind:^int(sqlite3_stmt *stmt) {
        int bound = HJBindCacheKey(api, stmt, 1, key);
        if (bound == HJ_SQLITE_OK && filename.length) bound = HJBindUTF8Text(api, stmt, 2, filename);
        if (bound == HJ_SQLITE_OK) bound = api->bind_int64(stmt, 3, size);
        if (bound == HJ_SQLITE_OK && inlineValue) bound = api->bind_blob(stmt, 4, inlineValue.bytes, (int)inlineValue.length, HJ_SQLITE_STATIC);
        if (bound == HJ_SQLITE_OK) bound = api->bind_int64(stmt, 5, timestamp);
        if (bound == HJ_SQLITE_OK) bound = api->bind_int64(stmt, 6, timestamp);
        if (bound == HJ_SQLITE_OK) bound = HJBindExtendedData(api, stmt, 7, extendedData);
        if (bound == HJ_SQLITE_OK && !inlineValue && fileID) bound = api->bind_int64(stmt, 8, (int64_t)fileID);
        if (bound == HJ_SQLITE_OK && unconfirmed) bound = api->bind_int64(stmt, 9, mark);
        if (bound == HJ_SQLITE_OK && change) bound = api->bind_int64(stmt, 10, change);
        return bound;
    }];
    if (unconfirmed) {
        if (!ok) [self _dbExecute:@"rollback to hj_rewrite;"];
        if (![self _dbExecute:@"release hj_rewrite;"]) ok = NO;
    }
    if (!ok) return NO;
    for (NSMutableSet *snapshot in _clearSnapshots) [snapshot removeObject:key];
    [self _noteKeyChanged:key];
    [_pendingAccess removeObjectForKey:key];
    [self _noteWriteLocked:(int64_t)inlineValue.length + (int64_t)extendedData.length + 128];
    if (!_totalsValid) {
        // loaded later, from the table
    } else if (result == HJ_SQLITE_ROW) {
        _itemSize += size - oldSize;
    } else {
        _itemCount++;
        _itemSize += size;
    }
    if (oldFile) *oldFile = oldFilename;
    return YES;
}

/// YES unless the index confirms the name is unused. Older manifests may contain shared file names.
- (BOOL)_dbFileNameIsReserved:(NSString *)filename {
    sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select 1 from manifest where inline_data is null and filename = ?1 collate nocase limit 1;"];
    if (!stmt) return YES;
    int result = HJBindUTF8Text(_api, stmt, 1, filename);
    if (result == HJ_SQLITE_OK) result = [self _dbStep:stmt];
    _api->reset(stmt);
    return result != HJ_SQLITE_DONE;
}

/// Loads _namesWithoutID (see there). NO on error. Reads the whole table, and data/ if there is such a row (`listed`:
/// its entries, when the caller has them), which avoids one stat per row: only names not listed as spelled need it.
- (BOOL)_loadNamesWithoutIDListed:(NSDictionary<NSString *, NSNumber *> *)listed {
    _namesWithoutID = nil;
    sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select filename from manifest where inline_data is null and ifnull(file_id, 0) = 0 "
                          "and filename glob '*[^ -~]*';"];
    if (!stmt) return NO;
    NSMutableDictionary<NSNumber *, NSMutableArray<NSString *> *> *names = [NSMutableDictionary new];
    int result;
    while ((result = [self _dbStep:stmt]) == HJ_SQLITE_ROW) {
        NSString *filename = HJColumnString(_api, stmt, 0);
        if (!filename) continue;
        if (!listed) listed = HJListDataFiles(_dataPath) ?: @{};
        NSNumber *fileID = listed[filename];
        struct stat st;
        if (!fileID && HJStatDataFile([self _filePathForName:filename], &st)) fileID = @((uint64_t)st.st_ino);
        if (!fileID) continue;
        if (names[fileID]) [names[fileID] addObject:filename];
        else names[fileID] = [NSMutableArray arrayWithObject:filename];
    }
    _api->reset(stmt);
    if (result == HJ_SQLITE_DONE) _namesWithoutID = names;
    return _namesWithoutID != nil;
}

/// Removes a data file no row names any more. `fileID`: the id of the file its row (or the listing) had, 0 if unknown.
- (BOOL)_removeUnreferencedFileLocked:(NSString *)filename fileID:(uint64_t)fileID {
    if (filename.length == 0) return NO;
    NSString *path = [self _filePathForName:filename];
    struct stat st;
    if (!HJStatDataFile(path, &st) || [self _dbFileNameIsReserved:filename]) return NO;

    // Rows of earlier versions can name one file with different spellings (the file system ignores the Unicode
    // normalization): the last one written owns it. The file with the id of the removed row is that row's own. Otherwise
    // look for the owner. This reads the whole table (file_id has no index), but only for a file that was replaced, or one without an id
    // whose name is not plain ASCII (other case variants are found by _dbFileNameIsReserved:).
    BOOL own = fileID != 0 ? fileID == (uint64_t)st.st_ino : [filename canBeConvertedToEncoding:NSASCIIStringEncoding];
    if (!own) {
        // a row without an id that spells the name differently: its file can only be told by asking the file system
        if (![filename canBeConvertedToEncoding:NSASCIIStringEncoding]) {
            if (!_namesWithoutID && ![self _loadNamesWithoutIDListed:nil]) return NO;
            for (NSString *name in _namesWithoutID[@((uint64_t)st.st_ino)]) {
                if (![name isEqualToString:filename] && [self _dbFileNameIsReserved:name]) return NO;
            }
        }
        sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select 1 from manifest where inline_data is null and file_id = ?1 limit 1;"];
        if (!stmt) return NO;
        int result = _api->bind_int64(stmt, 1, (int64_t)st.st_ino);
        if (result == HJ_SQLITE_OK) result = [self _dbStep:stmt];
        _api->reset(stmt);
        if (result != HJ_SQLITE_DONE) return NO;
    }
    return st.st_size <= kUnlinkInPlaceSize ? HJUnlink(path) : [self _trashFileNamedLocked:filename];
}

/// Deletes a row. In a batch, collect its file for cleanup after commit.
- (BOOL)_dbRemoveKeyLocked:(NSString *)key deferredFiles:(NSMutableDictionary<NSString *, NSNumber *> *)files {
    const HJSQLiteAPI *api = _api;
    int64_t size = 0;
    NSString *filename = nil;
    uint64_t fileID = 0;
    int result = [self _dbReadRowForKey:key size:&size filename:&filename fileID:&fileID];
    if (result != HJ_SQLITE_ROW) return result == HJ_SQLITE_DONE;
    BOOL ok = [self _dbRun:@"delete from manifest where key = ?1;" bind:^int(sqlite3_stmt *stmt) {
        return HJBindCacheKey(api, stmt, 1, key);
    }];
    if (!ok) return NO;
    if (!files) {
        [self _noteKeyChanged:key];
        [_pendingAccess removeObjectForKey:key];
        [self _noteWriteLocked:128];
    }
    if (_totalsValid) {
        _itemCount = MAX(0, _itemCount - 1);
        _itemSize = MAX(0, _itemSize - size);
    }
    if (filename.length) {
        if (files) files[filename] = @(fileID);
        else [self _removeUnreferencedFileLocked:filename fileID:fileID];
    }
    return YES;
}

- (BOOL)_dbRemoveKeyLocked:(NSString *)key {
    return [self _dbRemoveKeyLocked:key deferredFiles:nil];
}

/// Deletes several rows in one transaction (one WAL commit).
- (BOOL)_dbRemoveKeysLocked:(NSArray<NSString *> *)keys {
    if (keys.count == 0) return YES;
    if (keys.count == 1) return [self _dbCheck] && [self _dbRemoveKeyLocked:keys.firstObject];
    if (![self _dbCheck] || ![self _dbExecute:@"begin immediate;"]) return NO;
    NSMutableDictionary<NSString *, NSNumber *> *files = [NSMutableDictionary new]; // name -> file id
    BOOL ok = YES;
    for (NSString *key in keys) {
        if (![self _dbRemoveKeyLocked:key deferredFiles:files]) { ok = NO; break; }
    }
    if (ok) ok = [self _dbExecute:@"commit;"];
    if (ok) {
        [_pendingAccess removeObjectsForKeys:keys];
        for (NSString *key in keys) [self _noteKeyChanged:key];
        [self _noteWriteLocked:128 * (int64_t)keys.count];
        for (NSString *filename in files) [self _removeUnreferencedFileLocked:filename fileID:files[filename].unsignedLongLongValue];
    } else {
        [self _dbExecute:@"rollback;"];
        _totalsValid = NO;
    }
    return ok;
}

/// Records an access in memory. Returns the access time.
- (int64_t)_touchKeyLocked:(NSString *)key {
    int64_t timestamp = (int64_t)time(NULL);
    _pendingAccess[key] = @(timestamp);
    if (_pendingAccess.count >= MAX(kMaxPendingAccessTimes, _pendingAccessFlushCount)) {
        // a read does not wait for another process: later, then
        if (![self _tryLockProcesses] || ![self _dbFlushAccessTimes]) _pendingAccessFlushCount = _pendingAccess.count + kMaxPendingAccessTimes;
    }
    return timestamp;
}

/// Writes the pending access times in one transaction. NO when that failed: they are all kept for the next time, and
/// the table must not be used to tell what was accessed least recently.
- (BOOL)_dbFlushAccessTimes {
    if (_pendingAccess.count == 0) return YES;
    if (![self _dbCheck] || ![self _dbExecute:@"begin immediate;"]) return NO;
    const HJSQLiteAPI *api = _api;
    __block BOOL ok = YES;
    // another process may have used or written the entry later
    NSString *sql = _processLock ? @"update manifest set last_access_time = max(last_access_time, ?1) where key = ?2;"
                                 : @"update manifest set last_access_time = ?1 where key = ?2;";
    [_pendingAccess enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSNumber *time, BOOL *stop) {
        ok = [self _dbRun:sql bind:^int(sqlite3_stmt *stmt) {
            int bound = api->bind_int64(stmt, 1, time.longLongValue);
            return bound == HJ_SQLITE_OK ? HJBindCacheKey(api, stmt, 2, key) : bound;
        }];
        *stop = !ok;
    }];
    if (ok) ok = [self _dbExecute:@"commit;"];
    if (!ok) {
        [self _dbExecute:@"rollback;"];
        return NO;
    }
    [self _noteWriteLocked:(int64_t)_pendingAccess.count * 64];
    [_pendingAccess removeAllObjects];
    _pendingAccessFlushCount = 0;
    return YES;
}

/*
 Rows without a usable key
 -------------------------
 3.0.0 and earlier stored a key that cannot be converted to UTF-8 as NULL, a new row at each write; damage can leave
 bytes that are no text. No key leads to such a row, but it counts towards the limits. A trim that skipped it would
 remove entries that can be read in its place, and never get below the limit. So they are removed by rowid: those with
 a NULL key once the storage is open, any other when a trim or a clear meets it.
 */

/// Deletes these rows, and the data files no other row names, in one transaction.
- (BOOL)_dbRemoveRowIDsLocked:(NSArray<NSNumber *> *)rowIDs {
    if (rowIDs.count == 0) return YES;
    if (![self _dbCheck] || ![self _dbExecute:@"begin immediate;"]) return NO;
    const HJSQLiteAPI *api = _api;
    NSMutableDictionary<NSString *, NSNumber *> *files = [NSMutableDictionary new]; // name -> file id
    BOOL ok = YES;
    for (NSNumber *rowID in rowIDs) {
        sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select filename, file_id from manifest where rowid = ?1 and inline_data is null;"];
        int result = stmt ? api->bind_int64(stmt, 1, rowID.longLongValue) : HJ_SQLITE_ERROR;
        if (result == HJ_SQLITE_OK) result = [self _dbStep:stmt];
        if (result == HJ_SQLITE_ROW) {
            NSString *filename = HJColumnString(api, stmt, 0);
            if (filename) files[filename] = @((uint64_t)api->column_int64(stmt, 1));
        }
        if (stmt) api->reset(stmt);
        ok = (result == HJ_SQLITE_ROW || result == HJ_SQLITE_DONE) &&
             [self _dbRun:@"delete from manifest where rowid = ?1;" bind:^int(sqlite3_stmt *s) {
                 return api->bind_int64(s, 1, rowID.longLongValue);
             }];
        if (!ok) break;
    }
    if (ok) ok = [self _dbExecute:@"commit;"];
    _totalsValid = NO; // counted again when needed
    if (!ok) {
        [self _dbExecute:@"rollback;"];
        return NO;
    }
    [self _noteWriteLocked:128 * (int64_t)rowIDs.count];
    for (NSString *filename in files) [self _removeUnreferencedFileLocked:filename fileID:files[filename].unsignedLongLongValue];
    return YES;
}

/// Removes the rows with a NULL key (found through the index of the keys), in batches.
- (void)_removeRowsWithNullKey {
    for (BOOL more = YES; more;) {
        @autoreleasepool {
            [self _lock];
            more = NO;
            // not _lockForChange: nobody asked for this, so a directory that was deleted is not made again
            if (_db && ![self _isReplacedLockedUnknown:YES]) {
                NSMutableArray<NSNumber *> *rowIDs = [NSMutableArray new];
                sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select rowid from manifest where key is null limit ?1;"];
                if (stmt) {
                    _api->bind_int64(stmt, 1, (int64_t)kRemoveBatchSize);
                    while ([self _dbStep:stmt] == HJ_SQLITE_ROW) [rowIDs addObject:@(_api->column_int64(stmt, 0))];
                    _api->reset(stmt);
                }
                more = [self _dbRemoveRowIDsLocked:rowIDs] && rowIDs.count == kRemoveBatchSize;
            }
            [self _unlock];
        }
    }
}

/// Puts the rows without a usable key in `_rowsWithoutKey`, at most `limit`. A query of its own, run only once such a
/// row was met: reading the rowid along with every key made a 10k -> 5k trim 6% slower on an iPhone 17 Pro.
- (BOOL)_dbCollectRowsWithoutKey:(NSUInteger)limit {
    _rowsWithoutKey = [NSMutableArray new];
    sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select key, rowid from manifest order by last_access_time asc;"];
    if (!stmt) return NO;
    int result = HJ_SQLITE_DONE;
    while (_rowsWithoutKey.count < limit && (result = [self _dbStep:stmt]) == HJ_SQLITE_ROW) {
        @autoreleasepool {
            if (!HJColumnString(_api, stmt, 0)) [_rowsWithoutKey addObject:@(_api->column_int64(stmt, 1))];
        }
    }
    _api->reset(stmt);
    return result == HJ_SQLITE_ROW || result == HJ_SQLITE_DONE;
}

/// Keys matching a query with one integer parameter, or nil on error. When a row has no usable key, a batch of such
/// rows is put in `_rowsWithoutKey`.
- (NSMutableArray<NSString *> *)_dbKeysForSQL:(NSString *)sql int64Param:(int64_t)param {
    sqlite3_stmt *stmt = [self _dbPrepareStmt:sql];
    if (!stmt) return nil;
    _api->bind_int64(stmt, 1, param);
    NSMutableArray *keys = [NSMutableArray new];
    BOOL nameless = NO;
    int result;
    while ((result = [self _dbStep:stmt]) == HJ_SQLITE_ROW) {
        NSString *key = HJColumnString(_api, stmt, 0);
        if (key) [keys addObject:key];
        else nameless = YES;
    }
    _api->reset(stmt);
    if (result == HJ_SQLITE_DONE) return !nameless || [self _dbCollectRowsWithoutKey:kRemoveBatchSize] ? keys : nil;
    if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"%s line:%d sqlite step error (%d): %s", __FUNCTION__, __LINE__, result, _api->errmsg(_db));
    return nil;
}

/// Keys, least recently accessed first, with their sizes. Stops when `block` returns NO. NO on error.
/// A row without a usable key ends it too, with a batch of such rows in `_rowsWithoutKey`.
- (BOOL)_dbEnumerateByAccessTime:(BOOL (^)(NSString *key, int64_t size))block {
    if (![self _dbFlushAccessTimes]) return NO;
    sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select key, size from manifest order by last_access_time asc;"];
    if (!stmt) return NO;
    BOOL nameless = NO;
    int result;
    while ((result = [self _dbStep:stmt]) == HJ_SQLITE_ROW) {
        NSString *key = HJColumnString(_api, stmt, 0);
        nameless = !key;
        if (nameless || !block(key, _api->column_int64(stmt, 1))) break;
    }
    _api->reset(stmt);
    if (nameless) return [self _dbCollectRowsWithoutKey:kRemoveBatchSize];
    if (result == HJ_SQLITE_ROW || result == HJ_SQLITE_DONE) return YES;
    if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"%s line:%d sqlite step error (%d): %s", __FUNCTION__, __LINE__, result, _api->errmsg(_db));
    return NO;
}

/// Schedules a checkpoint on the checkpointer's connection (call with `_lock` held; coalesced).
- (void)_scheduleCheckpointLocked {
    [self _scheduleIdleCheckpointLocked];
    if (_deallocating) return; // closing merges the WAL; and no weak reference to self now
    _writesSinceCheckpoint = 0;
    _bytesSinceCheckpoint = 0;
    _HJKVCheckpointer *checkpointer = _checkpointer;
    if (_db) [checkpointer openIfNeeded];
    if ([self _emptyLargeWALLocked]) return;
    if (atomic_exchange(&checkpointer->scheduled, true)) return;
    __weak HJKVStorage *weakSelf = self;
    dispatch_async(_checkpointQueue, ^{
        atomic_store(&checkpointer->scheduled, false);
        [checkpointer checkpoint];
        [weakSelf _limitWALSize];
    });
}

/// The background checkpoints do not keep up (they are slow, or the queue gets no CPU time while the device is busy), and
/// no write waits for them: the WAL would grow without a bound. So the write that finds it twice as large as it should get
/// empties it (call with `_lock` held, outside a transaction). YES when it did.
/// Not on the main thread, which must not stop for the tens of milliseconds it takes: the next write on another thread does
/// it, whatever the counts say (see _noteWriteLocked:). So there is no bound while only the main thread writes.
/// A checkpoint of this process that is running is waited for: it copies what this one would have to. Nobody else is: when
/// another connection reads the WAL, or another process merges it, it stays as it is until it has grown by _maxWALSize
/// more. Until then every write would try again, and sync the files for nothing.
- (BOOL)_emptyLargeWALLocked {
    _emptyWALAtNextWrite = NO;
    struct stat st;
    if (!_db || stat(_walPathForStat, &st) != 0 || st.st_size <= 2 * _maxWALSize) {
        _notEmptiedWALSize = 0;
        return NO;
    }
    if (_notEmptiedWALSize > 0 && st.st_size < _notEmptiedWALSize + _maxWALSize) return NO;
    if ([NSThread isMainThread]) {
        _emptyWALAtNextWrite = YES;
        return NO;
    }
    [_checkpointer pause];
    BOOL emptied = [self _truncateWALLocked] == HJ_SQLITE_OK;
    [_checkpointer resume];
    _notEmptiedWALSize = emptied ? 0 : st.st_size;
    return emptied;
}

/// Runs on the checkpoint queue, after a checkpoint. SQLite starts the WAL over (and cuts it back) only when a write
/// finds all of it merged. While writes come faster than a checkpoint takes, none does, and the WAL would grow by all
/// that is written until they stop. So a large one is emptied under the lock, where no write can come in between.
- (void)_limitWALSize {
    struct stat st;
    if (stat(_walPathForStat, &st) != 0 || st.st_size <= _maxWALSize) return;
    [_checkpointer checkpoint]; // what was written during the last one: leaves less to do under the lock
    [self _lock];
    if (_db && !_deallocating) [self _truncateWALLocked]; // somebody reads the WAL: the next checkpoint tries again
    [self _unlock];
}

/// Merges what is left in the WAL and empties it (call with `_lock` held). Returns the SQLite result code.
- (int)_truncateWALLocked {
    // Without the busy timeout: a connection that reads the WAL (of another process, or a tool) would make this,
    // and so everybody who needs `_lock` or the lock between processes, wait up to a second. Tried again later.
    [self _dbExecute:@"pragma busy_timeout = 0;"];
    int result = _api->wal_checkpoint_v2(_db, NULL, HJ_SQLITE_CHECKPOINT_TRUNCATE, NULL, NULL);
    [self _dbExecute:kBusyTimeoutSQL];
    _writesSinceCheckpoint = 0;
    _bytesSinceCheckpoint = 0;
    return result;
}

/// Once writes stop for kIdleCheckpointDelay, checkpoints the WAL and truncates it (call with `_lock` held; coalesced).
/// Without it a WAL keeps the largest size it ever reached, on disk and in the recovery work of the next launch.
- (void)_scheduleIdleCheckpointLocked {
    _writeSerial++;
    _idleCheckpointRetries = 0;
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
    if (_db) [_checkpointer openIfNeeded];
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
        int result = [self _truncateWALLocked];
        if ((result & 0xFF) == 5 /* SQLITE_BUSY */ && _idleCheckpointRetries < kIdleCheckpointRetries && !_idleCheckpointScheduled) {
            _idleCheckpointRetries++;
            _idleCheckpointScheduled = YES;
            [self _dispatchIdleCheckpointLocked];
        }
    }
    [self _unlock];
}

/// Counts a committed write (call with `_lock` held).
- (void)_noteWriteLocked:(int64_t)bytes {
    [self _scheduleIdleCheckpointLocked];
    _writesSinceCheckpoint++;
    _bytesSinceCheckpoint += bytes;
    if (_writesSinceCheckpoint >= kCheckpointWriteCount || _bytesSinceCheckpoint >= kCheckpointWriteBytes ||
        (_emptyWALAtNextWrite && ![NSThread isMainThread])) {
        [self _scheduleCheckpointLocked];
    }
}

/// Wipes everything (call with `_lock` held): database and data files. Reopens the database.
/// NO with nothing removed when the database cannot be deleted: the old one is then open again, if it was.
/// Whenever it leaves the storage closed, the next access opens it like a launch (_needsStartup): only that repairs a
/// damaged database and makes missing directories, and it removes nothing that may only be out of reach for now.
- (BOOL)_resetLocked {
    if (_processLockFailed || [self _mustKeepDirectoryLocked]) return NO;
    BOOL wasOpen = _db != NULL;
    NSDictionary *pendingAccess = _pendingAccess.copy;
    [_pendingAccess removeAllObjects]; // nothing to keep
    [_checkpointer closeInvalidating:NO];
    [self _dbClose];
    // First and alone: while it is there, its WAL and the data files belong to it.
    if (!HJUnlink(_dbPath) && errno != ENOENT) {
        NSLog(@"HJKVStorage: %@ cannot be deleted (errno %d): nothing is removed.", _dbPath, errno);
        if (wasOpen) {
            if ([self _dbOpen] && [self _dbInitialize]) {
                [_pendingAccess setDictionary:pendingAccess];
            } else {
                [self _dbClose];
                _needsStartup = YES;
                _lastOpenErrorTime = CACurrentMediaTime();
            }
        }
        return NO; // the totals are counted again: _dbClose
    }
    _sawDatabase = NO; // should the new one not be created, nobody else has removed it
    for (NSString *name in @[kDBShmFileName, kDBWalFileName, kDBRebuiltFileName, kDBWalAsideFileName, kDBWalRecoveryFileName]) {
        HJUnlink([_root stringByAppendingPathComponent:name]);
    }
    [self _fileMoveAllToTrash];
    _needsTrashEmpty = YES;
    _valueFormatRefused = NO;
    _resetCount++;
    if (_processLocked) {
        _seenResets = atomic_fetch_add(&atomic_load(&_processLock->state)->resets, 1) + 1;
        _allKeysChanged = YES;
    }
    BOOL ok = [self _dbOpen] && [self _dbInitialize];
    if (ok) {
        // a new, empty database: nothing to scan for the totals
        _itemCount = 0;
        _itemSize = 0;
        _totalsValid = YES;
        _needsStartup = NO; // nothing left to check (removeAllItems while unopened)
        _quickReopens = 0;
    } else {
        [self _dbClose];
        _needsStartup = YES;
        _lastOpenErrorTime = CACurrentMediaTime();
    }
    return ok;
}

/*
 Damaged database
 ----------------
 One bad page (a failing disk, a crash of the system at the wrong moment) breaks only what reads it: the database
 still opens, most entries can be read, but everything that walks the table or an index fails. That includes the
 trims, so the storage would grow past its limits for ever. So when SQLite reports damage (SQLITE_CORRUPT or
 SQLITE_NOTADB, nothing else) while the storage is in use, a repair runs in the background:
 1. the rows that can still be read are copied to a new database in tmp/, from the table alone (the indexes are made
    anew), skipping the bad places;
 2. once it is complete and flushed, it replaces the old one. The data files stay: a row keeps its file id. Those of
    the rows that were lost are found by the next scan;
 3. the storage starts over, like on opening, only if no row can be read at all.
 A copy that fails for another reason (disk full) leaves everything as it was, and is tried again later, when damage is
 met again (kMinRepairInterval). Reads and writes wait while the copy runs: what they change would be lost with the old
 database. A crash leaves the old database, or the new one; in between, the old one without its WAL.
 */

/// Call with `_lock` held. Coalesced.
- (void)_noteDamageLocked {
    _damaged = YES;
    if (_repairScheduled || _deallocating) return;
    if (_lastRepairTime > 0 && CACurrentMediaTime() - _lastRepairTime < kMinRepairInterval) return;
    _repairScheduled = YES;
    __weak HJKVStorage *weakSelf = self;
    dispatch_async(_trashQueue, ^{ [weakSelf _repairDamage]; });
}

- (void)_repairDamage {
    [self _lock];
    _repairScheduled = NO;
    // closed or opened again since, or replaced (then the next change opens what is there now)
    if (!_db || !_damaged || _processLockFailed || [self _isReplacedLockedUnknown:YES]) {
        [self _unlock];
        return;
    }
    _lastRepairTime = CACurrentMediaTime();
    int rebuilt = [self _rebuildLockedAtStartup:NO];
    if (rebuilt == -2) {
        _needsStartup = YES; // the next access does it, or opens what is there now
        _lastOpenErrorTime = CACurrentMediaTime();
    } else if (rebuilt > 0) {
        if (_processLocked) _allKeysChanged = YES; // not `resets`: the entries are kept
        if ([self _dbOpen] && [self _dbInitialize]) {
            [self _didOpenLocked];
        } else {
            [self _dbClose];
            _needsStartup = YES;
            _lastOpenErrorTime = CACurrentMediaTime();
        }
    } else if (rebuilt == 0) {
        NSLog(@"HJKVStorage: nothing in %@ can be read any more: starting over.", _dbPath);
        [self _resetLocked];
    }
    [self _unlock];
}

/// Copies what can be read to a new database and puts that in place of the old one, closed (call with `_lock` held).
/// 1: done; 0: nothing can be read; -1: failed for a reason that may go away, nothing has changed; -2: the database
/// was closed but not replaced (see _finishRebuildLocked), or something else is in its place now.
- (int)_rebuildLockedAtStartup:(BOOL)startup {
    NSTimeInterval start = CACurrentMediaTime();
    if (![self _createDirectories]) return -1;
    // Everything is done in this directory, and only to the database that was copied: should the directory or the
    // database be replaced meanwhile, what is there now is left alone.
    int dir = open(_root.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dir < 0) return -1;
    struct stat oldDB;
    if (fstatat(dir, kDBFileName.fileSystemRepresentation, &oldDB, AT_SYMLINK_NOFOLLOW) != 0 ||
        (!startup && (oldDB.st_ino != _dbInode || oldDB.st_dev != _dbDevice))) {
        close(dir);
        return -1;
    }
    NSString *newName = [kTempDirectoryName stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
    NSString *newPath = [_root stringByAppendingPathComponent:newName];
    sqlite3 *from = NULL, *to = NULL; // two connections: an error of the one must not roll back the other
    int64_t copied = 0;
    int result = -1;
    if (_api->open_v2(newPath.fileSystemRepresentation, &to, HJ_SQLITE_OPEN_READWRITE | HJ_SQLITE_OPEN_CREATE | HJ_SQLITE_OPEN_NOMUTEX, NULL) == HJ_SQLITE_OK) {
        int opened = _api->open_v2(_dbPathForStat, &from, HJ_SQLITE_OPEN_READWRITE | HJ_SQLITE_OPEN_NOMUTEX, NULL);
        if (opened == HJ_SQLITE_OK) {
            _api->exec(from, "pragma busy_timeout = 1000;", NULL, NULL, NULL);
            result = [self _copyRowsFrom:from to:to path:newPath atStartup:startup copied:&copied];
        } else if (HJSQLiteIsCorruption(opened)) {
            result = 0;
        }
    }
    if (from) _api->close_v2(from);
    if (to && _api->close_v2(to) != HJ_SQLITE_OK) result = -1;
    if (result > 0 && !HJSyncFileAtPath(newPath, HJKVStorageDurabilityFull)) result = -1;
    // staged: from here on it is put in place, after a crash too (_finishRebuildLocked)
    if (result > 0 && (![self _isStillDB:&oldDB in:dir] || renameat(dir, newName.fileSystemRepresentation, dir, kDBRebuiltFileName.fileSystemRepresentation) != 0)) result = -1;
    if (result <= 0) {
        unlinkat(dir, newName.fileSystemRepresentation, 0);
        close(dir);
        if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"HJKVStorage: %@ is damaged and could not be rebuilt (%@).", _dbPath, result ? @"tried again later" : @"nothing can be read");
        return result;
    }
    if (![self _syncDirectory:dir]) { // the staged name may not be on the disk: the old WAL must stay
        unlinkat(dir, kDBRebuiltFileName.fileSystemRepresentation, 0);
        close(dir);
        if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"HJKVStorage: %@ is damaged and could not be rebuilt (tried again later).", _dbPath);
        return -1;
    }
    NSDictionary *pendingAccess = _pendingAccess.copy; // kept for the new database
    [_pendingAccess removeAllObjects];
    [_checkpointer closeInvalidating:NO];
    [self _dbClose];
    BOOL installed = (!_installHook || _installHook(1)) && [self _isStillDB:&oldDB in:dir] && [self _installRebuiltIn:dir replacing:&oldDB flushed:YES];
    [_pendingAccess setDictionary:pendingAccess];
    if (!installed) {
        struct stat st;
        BOOL staged = fstatat(dir, kDBRebuiltFileName.fileSystemRepresentation, &st, AT_SYMLINK_NOFOLLOW) == 0;
        // Not staged any more: the directory was replaced, or this database; the next change opens what is there.
        // Else the old one may lack its WAL: not opened again, the next opening puts the new one in place.
        // A WAL moved aside is then of the old database or of the one put there: kept first (if that fails, the staged
        // file is left too, and the next opening does it). So a WAL aside with no staged file is only ever left after
        // the rebuilt database was put in place (_finishRebuildLocked).
        if (!staged) {
            unlinkat(dir, kDBWalAsideFileName.fileSystemRepresentation, 0); // put in place: of the one it replaced
        } else if (![self _isStillDB:&oldDB in:dir] && [self _retainUnmatchedWALIn:dir]) {
            unlinkat(dir, kDBRebuiltFileName.fileSystemRepresentation, 0);
        }
        close(dir);
        if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"HJKVStorage: the rebuilt %@ is not in place yet (errno %d).", _dbPath, errno);
        return -2;
    }
    close(dir);
    NSLog(@"HJKVStorage: %@ was damaged; rebuilt with the %lld entries that could be read (%.0f ms).", _dbPath, (long long)copied, (CACurrentMediaTime() - start) * 1000);
    return 1;
}

/// Whether `dir` is still the storage's directory, and `db` its database.
- (BOOL)_isStillDB:(const struct stat *)db in:(int)dir {
    struct stat a, b, c;
    return fstat(dir, &a) == 0 && stat(_root.fileSystemRepresentation, &b) == 0 && a.st_ino == b.st_ino && a.st_dev == b.st_dev &&
           fstatat(dir, kDBFileName.fileSystemRepresentation, &c, AT_SYMLINK_NOFOLLOW) == 0 && c.st_ino == db->st_ino && c.st_dev == db->st_dev;
}

/// The rows and marks of `from` into the new, empty database `to`. Returns like _rebuildLockedAtStartup:.
- (int)_copyRowsFrom:(sqlite3 *)from to:(sqlite3 *)to path:(NSString *)newPath atStartup:(BOOL)startup copied:(int64_t *)copied {
    NSString *schema = [NSString stringWithFormat:@"pragma journal_mode = off; pragma synchronous = off; begin; %@ %@ "
                        "alter table manifest add column file_id integer;", kTableSQL, kMetaSQL];
    if (_api->exec(to, schema.UTF8String, NULL, NULL, NULL) != HJ_SQLITE_OK) return -1;

    // The marks. When the storage was open they had been read and checked; on a launch a format that cannot be read
    // cannot be told to the cache that claims it, so nothing is saved.
    int64_t values[2] = {_valueFormat, startup ? -1 : (int64_t)_dbInode};
    const char *names[2] = {"value_format", "db_file_id"};
    BOOL unreadable[2] = {NO, NO};
    struct stat oldFile, newFile;
    if (stat(_dbPathForStat, &oldFile) != 0 || stat(newPath.fileSystemRepresentation, &newFile) != 0) return -1;
    for (int i = 0; i < 2; i++) {
        NSString *sql = [NSString stringWithFormat:@"select (select value from hj_meta not indexed where name = '%s');", names[i]];
        sqlite3_stmt *stmt = NULL;
        int result = _api->prepare_v2(from, sql.UTF8String, -1, &stmt, NULL);
        if (result == HJ_SQLITE_OK) result = _api->step(stmt);
        if (result == HJ_SQLITE_ROW) values[i] = _api->column_int64(stmt, 0); // NULL: 0
        if (stmt) _api->finalize(stmt);
        if (result == HJ_SQLITE_ROW) continue;
        if (!HJSQLiteIsCorruption(result) && result != HJ_SQLITE_ERROR) return -1;
        unreadable[i] = YES;
        // Unreadable. An open storage had checked them: kept. On a launch the format is left unmarked, as in a
        // database from before the mark (the first cache to claim it writes it); the file ids are dropped.
        if (startup) values[i] = i == 0 ? 0 : -1;
    }
    if (values[0] != 0) {
        NSString *sql = [NSString stringWithFormat:@"insert into hj_meta values ('value_format', %lld);", (long long)values[0]];
        if (_api->exec(to, sql.UTF8String, NULL, NULL, NULL) != HJ_SQLITE_OK) return -1;
    }
    // (reads of the table itself: a lookup by name would use the index, which may be sound)
    BOOL formatLost = values[0] == 0 && unreadable[0];
    BOOL markUnreadable = NO;
    int64_t oldMark = formatLost ? 0 : [self _metaValueIn:from named:@"value_format_unconfirmed" unreadable:&markUnreadable];
    BOOL markAtLastRow = NO;
    if (formatLost || markUnreadable) {
        // A live storage read the mark when it was opened (or it would not be): it knows the boundary, or that there
        // was none (then the format was confirmed: lost now, every row there is of then; only the mark lost, none is
        // needed). On a cold open, unreadable metadata cannot tell a first rebuild from a repeated one: the rows are
        // kept without inferring their origin.
        if (startup) oldMark = kFormatBoundaryUnknown;
        else if (_unconfirmedMaxRow != 0) oldMark = _unconfirmedMaxRow;
        else if (formatLost) markAtLastRow = YES;
        else oldMark = 0;
    }
    NSString *source = [NSString stringWithFormat:@"insert into hj_meta values ('rebuilt_from_device', %lld); "
                        "insert into hj_meta values ('rebuilt_from_inode', %lld);", (long long)oldFile.st_dev, (long long)oldFile.st_ino];
    if (_api->exec(to, source.UTF8String, NULL, NULL, NULL) != HJ_SQLITE_OK) return -1;
    // file ids stay valid with the new file, if they were with the old one (see _dbCheckFileIdentityBase)
    int64_t fileID = values[1] == (int64_t)oldFile.st_ino ? (int64_t)newFile.st_ino : values[1];
    NSString *mark = [NSString stringWithFormat:@"insert into hj_meta values ('db_file_id', %lld);", (long long)fileID];
    if (_api->exec(to, mark.UTF8String, NULL, NULL, NULL) != HJ_SQLITE_OK) return -1;

    sqlite3_stmt *read = NULL, *write = NULL;
    NSString *columns = @"key, filename, size, inline_data, modification_time, last_access_time, extended_data";
    // "not indexed": the table alone. A database that was never opened by 3.x code with file ids has no such column.
    int result = _api->prepare_v2(from, [NSString stringWithFormat:@"select rowid, %@, file_id from manifest not indexed where rowid > ?1 order by rowid;", columns].UTF8String, -1, &read, NULL);
    if (result == HJ_SQLITE_ERROR) {
        result = _api->prepare_v2(from, [NSString stringWithFormat:@"select rowid, %@, null from manifest not indexed where rowid > ?1 order by rowid;", columns].UTF8String, -1, &read, NULL);
    }
    if (result != HJ_SQLITE_OK) return HJSQLiteIsCorruption(result) || result == HJ_SQLITE_ERROR ? 0 : -1;
    // with their rowids: the mark of an unconfirmed format (a rowid) keeps its meaning
    BOOL ok = _api->prepare_v2(to, [NSString stringWithFormat:@"insert or ignore into manifest (rowid, %@, file_id) values (?9, ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8);", columns].UTF8String, -1, &write, NULL) == HJ_SQLITE_OK;

    int64_t last = INT64_MIN; // rowid of the last row read, or position skipped to
    BOOL damaged = NO;
    while (ok) {
        result = [self _seek:read after:last];
        while (result == HJ_SQLITE_ROW) {
            int64_t row = _api->column_int64(read, 0);
            if (row <= last) { // a damaged page that leads back
                result = 11 /* SQLITE_CORRUPT */;
                break;
            }
            last = row;
            if (_api->column_bytes(read, 1) > 0) {
                for (int i = 1; i <= 8 && ok; i++) ok = _api->bind_value(write, i, _api->column_value(read, i)) == HJ_SQLITE_OK;
                if (ok) ok = _api->bind_int64(write, 9, row) == HJ_SQLITE_OK;
                if (ok) ok = _api->step(write) == HJ_SQLITE_DONE;
                _api->reset(write);
                if (!ok) break;
                (*copied)++;
            }
            result = _api->step(read);
        }
        if (!ok || result == HJ_SQLITE_DONE) break;
        if (!HJSQLiteIsCorruption(result)) {
            ok = NO;
            break;
        }
        damaged = YES;
        if (![self _skipDamage:read last:&last error:&ok]) break;
    }
    _api->finalize(read);
    if (write) _api->finalize(write);
    if (!ok) return -1;
    if (damaged && *copied == 0) return 0;
    // The format was lost: rows copied may be of the other one; see _valueFormatUnconfirmed.
    NSString *unconfirmed = @"";
    if (markAtLastRow) unconfirmed = @"insert into hj_meta select 'value_format_unconfirmed', max(1, ifnull(max(rowid), 0)) from manifest; ";
    else if (oldMark != 0) unconfirmed = [NSString stringWithFormat:@"insert into hj_meta values ('value_format_unconfirmed', %lld); ", (long long)oldMark];
    return _api->exec(to, [NSString stringWithFormat:@"%@%@commit;", unconfirmed, kIndexSQL].UTF8String, NULL, NULL, NULL) == HJ_SQLITE_OK ? 1 : -1;
}

/// The value of the row `name` of hj_meta in `db` (read from the table); 0 if there is none, or it cannot be read
/// (`unreadable`).
- (int64_t)_metaValueIn:(sqlite3 *)db named:(NSString *)name unreadable:(BOOL *)unreadable {
    sqlite3_stmt *stmt = NULL;
    NSString *sql = [NSString stringWithFormat:@"select (select value from hj_meta not indexed where name = '%@');", name];
    int64_t value = 0;
    int result = _api->prepare_v2(db, sql.UTF8String, -1, &stmt, NULL);
    if (result == HJ_SQLITE_OK) result = _api->step(stmt);
    if (result == HJ_SQLITE_ROW) value = _api->column_int64(stmt, 0);
    if (stmt) _api->finalize(stmt);
    *unreadable = result != HJ_SQLITE_ROW;
    return value;
}

/// The first row after `position`.
- (int)_seek:(sqlite3_stmt *)read after:(int64_t)position {
    _api->reset(read);
    _api->bind_int64(read, 1, position);
    return _api->step(read);
}

/// `read` fails after `*last`: moves it to the next position from which a row (or the end) can be read. NO if there is
/// none. One by one at first (a page of the table holds few rows), then in growing steps and back by halves.
- (BOOL)_skipDamage:(sqlite3_stmt *)read last:(int64_t *)last error:(BOOL *)ok {
    int64_t failed = *last, good = 0;
    BOOL found = NO;
    if (failed < 0) failed = -1; // rowids start at 1
    for (uint64_t step = 1, tries = 0; !found; tries++) {
        if (tries >= 256) step *= 2;
        if (step > (uint64_t)(INT64_MAX - 1 - failed)) return NO;
        int64_t position = failed + (int64_t)step;
        int result = [self _seek:read after:position];
        if (result == HJ_SQLITE_ROW || result == HJ_SQLITE_DONE) {
            found = YES;
            good = position;
        } else if (HJSQLiteIsCorruption(result)) {
            failed = position;
        } else {
            *ok = NO;
            return NO;
        }
    }
    while (good - failed > 1) {
        int64_t middle = failed + (good - failed) / 2;
        int result = [self _seek:read after:middle];
        if (result == HJ_SQLITE_ROW || result == HJ_SQLITE_DONE) {
            good = middle;
        } else if (HJSQLiteIsCorruption(result)) {
            failed = middle;
        } else {
            *ok = NO;
            return NO;
        }
    }
    *last = good;
    return YES;
}

#pragma mark - Items

- (BOOL)_storesFileForFilename:(NSString *)filename {
    return _type != HJKVStorageTypeSQLite && filename.length > 0;
}

/// Installs the file at an unused path. Keep the preferred name when possible, including its extension. The file system
/// may refuse a name for its characters (EILSEQ: U+FFFE, code points its Unicode version does not know), which cannot
/// be told beforehand: then a UUID with the extension, and without it if that is what was refused.
- (NSString *)_installTempFileLocked:(NSString *)tempPath preferredName:(NSString *)filename {
    NSString *extension = filename.pathExtension;
    for (NSUInteger attempt = 0; attempt < 3; attempt++) {
        NSString *name = filename;
        if (attempt > 0) {
            name = [NSUUID UUID].UUIDString;
            if (attempt == 1 && extension.length) {
                NSString *withExtension = [name stringByAppendingPathExtension:extension];
                if (HJIsDataFilename(withExtension)) name = withExtension;
            }
        }
        if (attempt == 0 && [self _dbFileNameIsReserved:name]) continue; // a new UUID is in no row
        NSString *path = [self _filePathForName:name];
        if (!path) return nil;
        // The file system also catches equivalent names on case-insensitive and normalization-insensitive volumes.
        if (renamex_np(tempPath.fileSystemRepresentation, path.fileSystemRepresentation, RENAME_EXCL) == 0) return name;
        // the data directory may have been removed behind our back
        if (errno == ENOENT && mkdir(_dataPath.fileSystemRepresentation, 0755) == 0) {
            [self _markDataDirectory]; // the rest of the storage may be removed too, before this file is in the index
            if (renamex_np(tempPath.fileSystemRepresentation, path.fileSystemRepresentation, RENAME_EXCL) == 0) return name;
        }
        if (errno != EEXIST && errno != EILSEQ) return nil;
    }
    return nil;
}

/// Uses a fresh path so the old entry remains readable until SQLite commits the new row.
/// `source`: where the file was moved from. If it is not stored it goes back there; nil: it is deleted.
- (BOOL)_commitFileWithKey:(NSString *)key tempPath:(NSString *)tempPath size:(int64_t)size fileID:(uint64_t)fileID
                  filename:(NSString *)filename extendedData:(NSData *)extendedData source:(NSString *)source {
    [self _lockForChange];
    NSString *newFile = [self _dbCheck] ? [self _installTempFileLocked:tempPath preferredName:filename] : nil;
    if (!newFile) {
        [self _unlock];
        [self _discardTempFile:tempPath source:source];
        return NO;
    }
    NSString *oldFile = nil;
    uint64_t oldFileID = 0;
    BOOL ok = [self _dbSaveKey:key size:size inlineValue:nil filename:newFile fileID:fileID extendedData:extendedData
                       oldFile:&oldFile oldFileID:&oldFileID];
    if (fileID == 0) _namesWithoutID = nil; // its id could not be read: one more row without
    if (ok) [self _removeUnreferencedFileLocked:oldFile fileID:oldFileID];
    else {
        // out of data/ again; what cannot be told to be in no row stays there, and the source gets a clone
        NSString *newPath = source ? [self _filePathForName:newFile] : nil;
        if (newPath && ([self _dbFileNameIsReserved:newFile] || !HJRename(newPath, tempPath))) {
            [_fileManager copyItemAtPath:newPath toPath:tempPath error:NULL];
        }
        [self _removeUnreferencedFileLocked:newFile fileID:fileID];
    }
    [self _unlock];
    if (!ok && source) [self _discardTempFile:tempPath source:source];
    return ok;
}

/// Puts a file that was moved into tmp/ and is not stored after all back to `source`, unless something else is there by
/// now. nil, or if that is not possible: deletes it. Without the lock: to another volume the file is copied.
- (void)_discardTempFile:(NSString *)tempPath source:(NSString *)source {
    if (source) {
        if (renamex_np(tempPath.fileSystemRepresentation, source.fileSystemRepresentation, RENAME_EXCL) == 0) return;
        if (errno == EXDEV && [_fileManager moveItemAtPath:tempPath toPath:source error:NULL]) return;
        if (atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) NSLog(@"HJKVStorage: %@ was not stored, and cannot be put back.", source);
    }
    HJUnlink(tempPath);
}

/// Reads an item: the row under the lock, a data file outside of it.
/// `checkValue`: without reading the value, still treat a missing data file as a miss (one stat call).
- (HJKVStorageItem *)_itemForKey:(NSString *)key
                       readValue:(BOOL)readValue
                      checkValue:(BOOL)checkValue
                         readExt:(BOOL)readExt
                    updateAccess:(BOOL)updateAccess {
    if (!HJIsKey(key)) return nil;
    const HJSQLiteAPI *api = _api;
    NSString *sql = readValue
        ? @"select filename, size, modification_time, last_access_time, extended_data, inline_data is null, file_id, extended_data is null, inline_data from manifest where key = ?1;"
        : @"select filename, size, modification_time, last_access_time, extended_data, inline_data is null, file_id, extended_data is null from manifest where key = ?1;";

    BOOL exclusive = NO;
    for (int attempt = 0; attempt < 3; attempt++) {
        HJKVStorageItem *item = nil;
        BOOL isFile = NO;
        uint64_t fileID = 0;
        if (exclusive) [self _lock];
        else [self _lockForReading];
        sqlite3_stmt *stmt = [self _dbPrepareStmt:sql];
        if (stmt) {
            HJBindCacheKey(api, stmt, 1, key);
            int result = [self _dbStep:stmt];
            if (result == HJ_SQLITE_ROW) {
                item = [HJKVStorageItem new];
                item.key = key;
                item.filename = HJColumnString(api, stmt, 0);
                item.size = api->column_int64(stmt, 1);
                item.modTime = api->column_int64(stmt, 2);
                item.accessTime = api->column_int64(stmt, 3);
                if (readExt && !api->column_int(stmt, 7)) {
                    const void *bytes = api->column_blob(stmt, 4);
                    int length = api->column_bytes(stmt, 4);
                    if (length == 0) item.extendedData = [NSData data];
                    else if (bytes) item.extendedData = [NSData dataWithBytes:bytes length:length];
                }
                isFile = api->column_int(stmt, 5) != 0;
                fileID = isFile ? (uint64_t)api->column_int64(stmt, 6) : 0;
                item->_isFile = isFile;
                item->_fileID = fileID;
                if (readValue && !isFile) {
                    const void *bytes = api->column_blob(stmt, 8);
                    int length = api->column_bytes(stmt, 8);
                    if (bytes && length > 0) item.value = [NSData dataWithBytes:bytes length:length];
                }
            } else if (result != HJ_SQLITE_DONE && atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) {
                NSLog(@"%s line:%d sqlite query error (%d): %s", __FUNCTION__, __LINE__, result, api->errmsg(_db));
            }
            api->reset(stmt);
        }
        if (!item) {
            [self _unlock];
            return nil;
        }
        NSString *filePath = isFile ? [self _filePathForName:item.filename] : nil;
        if ((isFile && !filePath) || (!isFile && readValue && !item.value)) {
            // no usable value (e.g. an empty row): drop it
            if (_processLock && !exclusive) { // unless another process has written the key since
                [self _unlock];
                exclusive = YES;
                attempt--;
                continue;
            }
            [self _dbRemoveKeyLocked:key];
            [self _unlock];
            return nil;
        }
        if (updateAccess) {
            item.accessTime = [self _touchKeyLocked:key];
        } else {
            NSNumber *pending = _pendingAccess[key];
            if (pending) item.accessTime = pending.longLongValue;
        }
        [self _unlock];

        if (!isFile) return item;

        // the data file, without the lock
        BOOL missing = NO;
        if (readValue) {
            uint64_t readID = 0;
            int64_t readSize = 0;
            NSData *value = HJReadFile(filePath, &readID, &readSize);
            // another file than the row's, or not all of it: see "File identity"
            missing = value == nil || !HJFileMatchesRow(fileID, item.size, readID, readSize);
            if (!missing) item.value = value;
        } else if (checkValue) {
            missing = !HJIsFileOfRow(filePath, fileID, item.size);
        }
        if (!missing) return item;

        // gone: removed or replaced meanwhile, or lost (or not the row's file). Drop the row only if it is unchanged
        // and still points to a missing file, or to a file that is not its own or not complete.
        [self _lockForChange];
        NSString *filename = nil;
        uint64_t currentID = 0;
        int64_t currentSize = 0;
        BOOL found = [self _dbRowForKey:key size:&currentSize filename:&filename fileID:&currentID];
        // (the size of the row now: a new file may have the id and the name of a removed one)
        BOOL stillMissing = found && [filename isEqualToString:item.filename] && currentID == fileID
                            && !HJIsFileOfRow(filePath, fileID, currentSize);
        // Retire the broken row and leave files still referenced by other rows.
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
        HJKVStorage *storage = weakSelf;
        [storage _removeRowsWithNullKey];
        [storage _scanDataFiles];
    });
}

/*
 Data file scan
 --------------
 A process killed between a file rename and index commit, or after commit and before cleanup, can leave an orphan
 file. Legacy entries may also reference a missing or replaced file. A read drops such a row when it meets it,
 but an orphan file is never read: it would stay forever, outside the totals and the limits. So once per launch, in the background:
 1. data/ is listed (readdir: names and inodes, no stat per file);
 2. the rows that own a file are read in rowid batches, a short lock hold each; a row whose file is not listed, or
    listed with another inode, is checked again under the lock (stat) and removed if it is still broken;
 3. listed files no row named are checked again under one lock hold against every row (its name, its file id, or
    the file its name leads to when it has no id), and removed.
 Under the lock the data directory and the index agree (renames into place, removals of files, and their rows change
 together under it), so nothing a write does concurrently is mistaken for something left by a crash.
 They do not agree once the directory was replaced (see "Directory replaced"): the index is that of the old one. So the
 scan ends, with nothing removed, as soon as the database is not the one it began with. The next change opens the
 storage again, which schedules another scan.
 */
- (void)_scanDataFiles {
    if (_type == HJKVStorageTypeSQLite) return;
    [self _lock];
    dev_t device = _dbDevice;
    ino_t inode = _dbInode;
    BOOL valid = _db && ![self _isReplacedLockedUnknown:YES];
    [self _unlock];
    if (!valid) return;
    // call with `_lock` held
    BOOL (^isSameDatabase)(void) = ^BOOL {
        return self->_db && self->_dbInode == inode && self->_dbDevice == device && ![self _isReplacedLockedUnknown:YES];
    };

    // 1. the listing, without the lock
    NSDictionary<NSString *, NSNumber *> *listed = HJListDataFiles(_dataPath);
    if (!listed) return;

    // 2. rows that own a file, in batches
    NSMutableSet<NSString *> *referenced = [NSMutableSet new];
    int64_t lastRowID = 0;
    NSUInteger brokenRows = 0;
    for (;;) {
        @autoreleasepool {
            [self _lock];
            if (!isSameDatabase()) {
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
            while ([self _dbStep:stmt] == HJ_SQLITE_ROW) {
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
                int64_t size = 0;
                if (![self _dbRowForKey:key size:&size filename:&filename fileID:&fileID] || filename.length == 0) continue;
                if (!HJIsFileOfRow([self _filePathForName:filename], fileID, size)) [broken addObject:key];
            }
            if (broken.count) {
                // the files were looked up by path: in the directory of this index only if it is still there now
                if (!isSameDatabase()) {
                    [self _unlock];
                    return;
                }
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
        if (isSameDatabase()) {
            // every row, now: one that names a candidate (written since its batch was read) keeps it
            NSMutableSet *candidates = [NSMutableSet setWithArray:orphans];
            NSMutableSet<NSNumber *> *ownedIDs = [NSMutableSet new]; // also under another spelling of the name
            sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select filename, file_id from manifest where inline_data is null and filename is not null;"];
            BOOL complete = NO;
            if (stmt) {
                int result;
                while ((result = [self _dbStep:stmt]) == HJ_SQLITE_ROW) {
                    NSString *filename = HJColumnString(_api, stmt, 0);
                    if (filename) [candidates removeObject:filename];
                    uint64_t fileID = (uint64_t)_api->column_int64(stmt, 1);
                    if (fileID) [ownedIDs addObject:@(fileID)];
                }
                complete = result == HJ_SQLITE_DONE;
                _api->reset(stmt);
            }
            // no id (an earlier version, a restored backup) and no file listed under its spelling, yet the file system
            // may find one: that file is the row's
            if (complete && candidates.count && [self _loadNamesWithoutIDListed:listed]) {
                [ownedIDs addObjectsFromArray:_namesWithoutID.allKeys];
                for (NSString *name in candidates) {
                    if ([ownedIDs containsObject:listed[name]]) continue;
                    // still the file that was listed (one of another directory has another inode)
                    struct stat st;
                    if (!HJStatDataFile([self _filePathForName:name], &st) || (uint64_t)st.st_ino != listed[name].unsignedLongLongValue) continue;
                    if (!isSameDatabase()) break;
                    if ([self _removeUnreferencedFileLocked:name fileID:listed[name].unsignedLongLongValue]) orphanFiles++;
                }
            }
        }
        [self _unlock];
    }
    if ((brokenRows || orphanFiles) && atomic_load_explicit(&_errorLogsEnabled, memory_order_relaxed)) {
        NSLog(@"HJKVStorage: %@: removed %lu rows without their data file, %lu data files without a row.",
              _path, (unsigned long)brokenRows, (unsigned long)orphanFiles);
    }
}

/*
 Closing
 -------
 The last connection to close merges the WAL, which takes locks on the database. In a shared container that needs time to
 run like any other use (see "Suspension"), and dealloc is where it is easily missing: the activity of the last use
 keeps the storage, so it is often released just as that ends. So closing asks for an activity of its own.

 With several processes closing also needs the lock between them. When another one has it, a storage released on the main
 thread is closed on another thread, by a storage made for that (_initForClosing:). For a storage opened there meanwhile
 it is what another process would be. Otherwise the database is closed when dealloc returns.
 */
- (void)dealloc {
    _deallocating = YES; // closing flushes access times, a write: it must not schedule anything (no weak reference to self now)
    if (![self _closeWaiting:![NSThread isMainThread]]) {
        HJKVStorage *closer = [[HJKVStorage alloc] _initForClosing:self];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ [closer _closeWaiting:YES]; });
    }
    free(_dbPathForStat);
    free(_walPathForStat);
    if (_lockInitialized) pthread_mutex_destroy(&_lock);
}

- (instancetype)init {
    @throw [NSException exceptionWithName:@"HJKVStorage init error"
                                   reason:@"Please use the designated initializer and pass the 'path' and 'type'."
                                 userInfo:nil];
    return [self initWithPath:@"" type:HJKVStorageTypeFile];
}

// Both initializers are designated, and none calls the other: a Swift subclass that overrides only the older one has a
// stub for the other that traps.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-designated-initializers"
/// Takes over what `_closeWaiting:` needs from `storage`, which is being deallocated: it has no database afterwards.
- (instancetype)_initForClosing:(__unsafe_unretained HJKVStorage *)storage {
    self = [super init];
    if (!self) return nil;
    _lockInitialized = (pthread_mutex_init(&_lock, NULL) == 0);
    _deallocating = YES;
    _api = storage->_api;
    _type = storage->_type;
    atomic_init(&_errorLogsEnabled, atomic_load_explicit(&storage->_errorLogsEnabled, memory_order_relaxed));
    _db = storage->_db;
    storage->_db = NULL;
    _stmtCache = storage->_stmtCache;
    storage->_stmtCache = NULL;
    _pendingAccess = storage->_pendingAccess;
    _checkpointer = storage->_checkpointer;
    _checkpointQueue = storage->_checkpointQueue;
    _processLock = storage->_processLock;
    storage->_processLock = nil;
    _keyChanges = storage->_keyChanges; // keeps the lock
    _activityWake = storage->_activityWake;
    _activityStartTimeout = storage->_activityStartTimeout;
    atomic_store(&_maySuspend, _activityWake != nil); // also in an app: it may go to the background until this is closed
    return self;
}

/// Closes the database for good. Nobody else uses the storage any more. NO when another process has the lock and `wait`
/// is NO: then nothing has changed.
- (BOOL)_closeWaiting:(BOOL)wait {
    dispatch_group_t closing = nil;
    if ((_db || _processLock) && _activityWake && atomic_load(&_maySuspend)) closing = [self _beginClosingActivity];
    BOOL locked = _processLock && (wait ? [_processLock lock] : [_processLock tryLock]); // not while another process replaces the database
    if (_processLock && !locked && !wait) {
        if (closing) dispatch_group_leave(closing);
        return NO;
    }
    [_checkpointer closeInvalidating:YES];
    if (_db) {
        UIApplication *app = _HJSharedApplication();
        UIBackgroundTaskIdentifier taskID = [app beginBackgroundTaskWithExpirationHandler:^{}];
        [self _dbClose]; // the last connection to close merges the WAL itself
        if (taskID != UIBackgroundTaskInvalid) [app endBackgroundTask:taskID];
    }
    if (locked) [_processLock unlock];
    _processLock = nil; // closed: nothing is left for dealloc
    if (closing) dispatch_group_leave(closing);
    return YES;
}

/// The activity lasts until the group is left. Not one of _keepProcessRunning:, which keeps the storage: it is being
/// deallocated. Waits for the system's answer as that does. Without time the system waits for the block to return
/// before it suspends the process, so it stays until the database is closed.
- (dispatch_group_t)_beginClosingActivity {
    dispatch_group_t closing = dispatch_group_create();
    dispatch_group_enter(closing);
    dispatch_semaphore_t answered = dispatch_semaphore_create(0);
    [[NSProcessInfo processInfo] performExpiringActivityWithReason:@"HJCache database" usingBlock:^(BOOL expired) {
        dispatch_semaphore_signal(answered);
        dispatch_group_wait(closing, expired ? dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)) : DISPATCH_TIME_FOREVER);
    }];
    dispatch_semaphore_wait(answered, dispatch_time(DISPATCH_TIME_NOW, (int64_t)_activityStartTimeout));
    return closing;
}

- (nullable instancetype)initWithPath:(NSString *)path type:(HJKVStorageType)type {
    return [self _initWithPath:path type:type multiProcess:NO];
}

- (nullable instancetype)initWithPath:(NSString *)path type:(HJKVStorageType)type multiProcess:(BOOL)multiProcess {
    return [self _initWithPath:path type:type multiProcess:multiProcess];
}

- (nullable instancetype)_initWithPath:(NSString *)path type:(HJKVStorageType)type multiProcess:(BOOL)multiProcess {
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
    _fileManager = [NSFileManager new];
    NSError *error = nil;
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) != 0 &&
        ![_fileManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:&error]) {
        NSLog(@"HJKVStorage init error:%@", error);
        return nil;
    }
    path = _root = HJResolvedPath(path);
    _dbPath = [path stringByAppendingPathComponent:kDBFileName];
    _dbPathForStat = strdup(_dbPath.fileSystemRepresentation);
    _walPathForStat = strdup([path stringByAppendingPathComponent:kDBWalFileName].fileSystemRepresentation);
    _dataPath = [path stringByAppendingPathComponent:kDataDirectoryName];
    _trashPath = [path stringByAppendingPathComponent:kTrashDirectoryName];
    _tempPath = [path stringByAppendingPathComponent:kTempDirectoryName];
    _trashQueue = dispatch_queue_create("com.hj.cache.disk.trash", DISPATCH_QUEUE_SERIAL);
    _trashState = [_HJKVTrashState new];
    _pendingAccess = [NSMutableDictionary new];
    _checkpointer = [[_HJKVCheckpointer alloc] initWithAPI:api dbPath:_dbPath];
    _checkpointQueue = dispatch_queue_create("com.hj.cache.disk.checkpoint", DISPATCH_QUEUE_SERIAL);
    _maxWALSize = kMaxWALSize;
    _ownerPatience = kOwnerPatience;
    atomic_init(&_errorLogsEnabled, true);
    // Fair lock: back-to-back removals (or writes) must not starve readers, and vice versa.
    pthread_mutexattr_t attr;
    pthread_mutexattr_init(&attr);
    pthread_mutexattr_setpolicy_np(&attr, PTHREAD_MUTEX_POLICY_FAIRSHARE_NP);
    _lockInitialized = (pthread_mutex_init(&_lock, &attr) == 0);
    pthread_mutexattr_destroy(&attr);

    if (![self _createDirectories]) return nil;
    if (multiProcess) {
        _multiProcess = YES;
        // The paths another storage or process gives for this directory may be spelled differently (/var, /private/var).
        // Two locks for one file would not exclude each other, and closing one would drop the other.
        NSString *directory = HJCanonicalPath(_root);
        _processLock = [_HJKVProcessLock lockInDirectory:directory];
        _keyChanges = [[_HJKVKeyChanges alloc] initWithLock:_processLock directory:directory]; // relinquishes the lock
        _checkpointer->opensUnderLock = YES;
    }
    [self _watchSuspension];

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
#pragma clang diagnostic pop

/// For the memory caches of the wrappers. nil with one process.
- (nullable id)_keyChanges {
    return _keyChanges;
}

/// From when it returns, changes of other processes are followed by a notification (or counted already).
- (void)_startObserving {
    if (!_keyChanges || atomic_exchange(&_keyChanges->observing, true)) return;
    [self _lock]; // sets `observed`; if the lock cannot be had now, the next one that can
    [self _unlock];
}

#pragma mark - Save Items

- (BOOL)saveItem:(HJKVStorageItem *)item {
    NSData *value = item.value;
    if (!value) return NO;
    return [self saveItemWithKey:item.key value:value
                        filename:item.filename extendedData:item.extendedData];
}

- (BOOL)saveItemWithKey:(NSString *)key value:(NSData *)value {
    return [self saveItemWithKey:key value:value filename:nil extendedData:nil];
}

- (BOOL)saveItemWithKey:(NSString *)key
                  value:(NSData *)value
               filename:(nullable NSString *)filename
           extendedData:(nullable NSData *)extendedData {
    if (!HJIsKey(key) || value.length == 0) return NO;
    if (_type == HJKVStorageTypeFile && filename.length == 0) return NO;
    if ((int64_t)extendedData.length > kMaxInlineLength) return NO;
    if ([self _storesFileForFilename:filename]) {
        if (!HJIsDataFilename(filename)) return NO;
    } else if (filename.length > 0 && [filename lengthOfBytesUsingEncoding:NSUTF8StringEncoding] == 0) {
        return NO;
    }

    if ([self _storesFileForFilename:filename]) {
        // the bytes are written without holding the lock
        uint64_t fileID = 0;
        NSString *tempPath = [self _writeTempData:value fileID:&fileID];
        if (!tempPath) return NO;
        return [self _commitFileWithKey:key tempPath:tempPath size:(int64_t)value.length fileID:fileID filename:filename extendedData:extendedData source:nil];
    }

    if ((int64_t)value.length > kMaxInlineLength) return NO;
    [self _lockForChange];
    NSString *oldFile = nil;
    uint64_t oldFileID = 0;
    BOOL ok = [self _dbSaveKey:key size:(int64_t)value.length inlineValue:value filename:filename fileID:0 extendedData:extendedData
                       oldFile:&oldFile oldFileID:&oldFileID];
    if (ok) [self _removeUnreferencedFileLocked:oldFile fileID:oldFileID]; // e.g. large -> small
    [self _unlock];
    return ok;
}

- (BOOL)saveItemWithKey:(NSString *)key
             fileAtPath:(NSString *)path
               moveFile:(BOOL)moveFile
               filename:(nullable NSString *)filename
           extendedData:(nullable NSData *)extendedData {
    if (!HJIsKey(key) || path.length == 0) return NO;
    if (_type == HJKVStorageTypeFile && filename.length == 0) return NO;
    if ((int64_t)extendedData.length > kMaxInlineLength) return NO;
    if ([self _storesFileForFilename:filename]) {
        if (!HJIsDataFilename(filename)) return NO;
    } else if (filename.length > 0 && [filename lengthOfBytesUsingEncoding:NSUTF8StringEncoding] == 0) {
        return NO;
    }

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
    struct stat st;
    if (!HJStatDataFile(path, &st) || st.st_size <= 0) return NO;
    NSString *tempPath = [self _tempFileFromPath:path move:moveFile];
    if (!tempPath) return NO;

    if (!HJStatDataFile(tempPath, &st) || st.st_size <= 0 ||
        !HJSyncFileAtPath(tempPath, self.durability)) {
        [self _discardTempFile:tempPath source:moveFile ? path : nil];
        return NO;
    }
    return [self _commitFileWithKey:key tempPath:tempPath size:(int64_t)st.st_size fileID:(uint64_t)st.st_ino filename:filename extendedData:extendedData source:moveFile ? path : nil];
}

/// Moves or copies (clones) a file into tmp/. nil on failure.
- (NSString *)_tempFileFromPath:(NSString *)path move:(BOOL)move {
    NSString *tempPath = [self _newTempPath];
    if (access(_tempPath.fileSystemRepresentation, F_OK) != 0) { // removed behind our back
        [_fileManager createDirectoryAtPath:_tempPath withIntermediateDirectories:YES attributes:nil error:NULL];
    }
    BOOL ok = move ? [_fileManager moveItemAtPath:path toPath:tempPath error:NULL]
                   : [_fileManager copyItemAtPath:path toPath:tempPath error:NULL];
    return ok ? tempPath : nil;
}

- (BOOL)updateItemExtendedData:(NSData *)extendedData forKey:(NSString *)key {
    if (!HJIsKey(key) || extendedData.length > kMaxInlineLength) return NO;
    const HJSQLiteAPI *api = _api;
    [self _lockForChange];
    // one statement under the lock: the row cannot be replaced or removed between the check and the update
    int64_t change = [self _nextChangeNumber];
    NSString *sql = change ? @"update manifest set extended_data = ?1, change_id = ?3 where key = ?2;"
                           : @"update manifest set extended_data = ?1 where key = ?2;";
    BOOL ok = [self _dbCheck] && [self _dbRowForKey:key size:NULL filename:NULL] &&
              [self _dbRun:sql bind:^int(sqlite3_stmt *stmt) {
        int bound = HJBindExtendedData(api, stmt, 1, extendedData);
        if (bound == HJ_SQLITE_OK && change) bound = api->bind_int64(stmt, 3, change);
        return bound == HJ_SQLITE_OK ? HJBindCacheKey(api, stmt, 2, key) : bound;
    }];
    if (ok) {
        for (NSMutableSet *snapshot in _clearSnapshots) [snapshot removeObject:key];
        [self _noteKeyChanged:key];
        [self _noteWriteLocked:(int64_t)extendedData.length + 128];
    }
    [self _unlock];
    return ok;
}

#pragma mark - Remove Items

/// Removes `item` (read with its value earlier) if the index still holds that very version: a value that turned out
/// to be unreadable must not take a newer one, written meanwhile, with it. NO too when the storage is marked as
/// holding raw data (see "Value format"): its values are not archives, so one that cannot be unarchived is not broken.
/// Used by HJDiskCache.
- (BOOL)_removeItemIfUnchanged:(HJKVStorageItem *)item {
    NSString *key = item.key;
    if (!HJIsKey(key)) return NO;
    [self _lockForChange];
    BOOL same = NO;
    // (the format read first: it also tells whether it is confirmed)
    int format = [self _dbCheck] ? [self _dbStoredValueFormat] : -1;
    if (format >= 0 && format != kHJValueFormatRaw && !atomic_load(&_formatUnconfirmed)) {
        sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select inline_data is null, filename, file_id, inline_data from manifest where key = ?1;"];
        if (stmt) {
            HJBindCacheKey(_api, stmt, 1, key);
            if ([self _dbStep:stmt] == HJ_SQLITE_ROW && (_api->column_int(stmt, 0) != 0) == item->_isFile) {
                if (item->_isFile) {
                    // every write of a file takes a new inode (a row without an id was written by an earlier version)
                    same = (uint64_t)_api->column_int64(stmt, 2) == item->_fileID &&
                           [HJColumnString(_api, stmt, 1) isEqualToString:item.filename];
                } else {
                    const void *bytes = _api->column_blob(stmt, 3);
                    NSUInteger length = (NSUInteger)_api->column_bytes(stmt, 3);
                    same = bytes && length == item.value.length && memcmp(bytes, item.value.bytes, length) == 0;
                }
            }
            _api->reset(stmt);
        }
    }
    BOOL ok = same && [self _dbRemoveKeyLocked:key];
    [self _unlock];
    return ok;
}

/// Hands one version of the entry of `key` to `copy` (called without the lock), then removes the entry, but only if
/// `copy` returned YES and nothing has written the key since that version was read: a newer value or extended data
/// (equal ones too) is kept, and the result is NO. `path`: a copy (clone) of the data file, deleted afterwards; nil for
/// an inline value, which is in `item`; `copy` may move it away. NO too when there is no entry. Used by HJDiskCache, for a move between storages.
- (BOOL)_takeItemForKey:(NSString *)key copy:(BOOL (^)(HJKVStorageItem *item, NSString *path))copy {
    if (!HJIsKey(key)) return NO;
    // holds the key until a write of it (see _clearSnapshots)
    NSMutableSet<NSString *> *unchanged = [NSMutableSet new];
    [self _lockForChange];
    if (!_clearSnapshots) _clearSnapshots = [NSMutableArray new];
    [_clearSnapshots addObject:unchanged];
    [self _unlock];

    HJKVStorageItem *item = nil;
    NSString *path = nil;
    NSUInteger replacedCount = 0;
    uint32_t foreignChanges = 0;
    // again when the entry was written while it was read: the value and the extended data are of one version
    for (int attempt = 0; attempt < 3 && !item; attempt++) {
        [self _lockForChange];
        [unchanged addObject:key];
        replacedCount = _replacedCount;
        foreignChanges = [self _foreignChangesOfKey:key];
        [self _unlock];
        HJKVStorageItem *read = [self _itemForKey:key readValue:NO checkValue:YES readExt:YES updateAccess:NO];
        if (!read) break;
        BOOL ok;
        if (read->_isFile) {
            path = [self _tempFileFromPath:[self _filePathForName:read.filename] move:NO];
            ok = path != nil;
        } else {
            read = [self _itemForKey:key readValue:YES checkValue:NO readExt:YES updateAccess:NO];
            ok = read.value && !read->_isFile;
        }
        [self _lock];
        if (ok && !_processLockFailed && _replacedCount == replacedCount && foreignChanges == [self _foreignChangesOfKey:key] && [unchanged containsObject:key]) item = read;
        [self _unlock];
        if (!item && path) {
            HJUnlink(path);
            path = nil;
        }
    }
    BOOL ok = item && copy(item, path);
    if (path) HJUnlink(path);

    [self _lockForChange];
    if (ok) {
        ok = _replacedCount == replacedCount && foreignChanges == [self _foreignChangesOfKey:key] && [unchanged containsObject:key] &&
             [self _dbCheck] && [self _dbRemoveKeyLocked:key];
    }
    [_clearSnapshots removeObjectIdenticalTo:unchanged];
    if (!_clearSnapshots.count) _clearSnapshots = nil;
    [self _unlock];
    return ok;
}

/// Whether the format of the values was lost (see "Damaged database"): until a value of then is read as the format
/// claimed, one that cannot be read may be of the other format, and is not removed. Used by HJDiskCache.
- (BOOL)_valueFormatUnconfirmed {
    return atomic_load(&_formatUnconfirmed);
}

/// `item` was read as the claimed format: if it is a row of then (unchanged since), the format is confirmed.
- (void)_confirmValueFormatWithItem:(HJKVStorageItem *)item {
    if (!atomic_load(&_formatUnconfirmed) || item.key.length == 0) return;
    [self _lockForChange];
    if (atomic_load(&_formatUnconfirmed) && [self _dbCheck] && _unconfirmedMaxRow > 0) {
        sqlite3_stmt *stmt = [self _dbPrepareStmt:@"select rowid, inline_data is null, file_id, length(inline_data) from manifest where key = ?1;"];
        BOOL old = NO;
        if (stmt) {
            HJBindCacheKey(_api, stmt, 1, item.key);
            // a write while unconfirmed takes a rowid past the mark (see _dbSaveKey:): a row up to it is of then
            old = [self _dbStep:stmt] == HJ_SQLITE_ROW && _api->column_int64(stmt, 0) <= _unconfirmedMaxRow &&
                  (_api->column_int(stmt, 1) != 0) == item->_isFile &&
                  (item->_isFile ? (uint64_t)_api->column_int64(stmt, 2) == item->_fileID : (NSUInteger)_api->column_int64(stmt, 3) == item.value.length);
            _api->reset(stmt);
        }
        if (old && [self _dbExecute:@"delete from hj_meta where name = 'value_format_unconfirmed';"]) {
            atomic_store(&_formatUnconfirmed, NO);
            _unconfirmedMaxRow = 0;
        }
    }
    [self _unlock];
}

- (BOOL)removeItemForKey:(NSString *)key {
    if (!HJIsKey(key)) return NO;
    [self _lockForChange];
    BOOL ok = [self _dbCheck] && [self _dbRemoveKeyLocked:key];
    [self _unlock];
    return ok;
}

/*
 Removals in batches
 -------------------
 A trim or a removal of many keys removes at most kRemoveBatchSize rows per transaction, and releases the lock
 between batches: reads and writes of the storage wait for one batch (a few ms), not for the whole removal (10k files:
 ~0.5s of renames into trash/). Within a batch the rows are deleted in one transaction, then their unreferenced files
 are removed (see kUnlinkInPlaceSize) before releasing the lock. Each batch commits on its own. The next trim can finish an interrupted
 removal, and the startup scan can clean up files left after a commit.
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
        [self _lockForChange];
        _rowsWithoutKey = nil;
        NSArray<NSString *> *keys = batch(&ok);
        NSArray<NSNumber *> *rowIDs = _rowsWithoutKey;
        _rowsWithoutKey = nil;
        // rows without a usable key first; then the batch is chosen anew: fewer entries may have to go, or none
        BOOL again = ok && rowIDs.count > 0;
        if (again) ok = [self _dbRemoveRowIDsLocked:rowIDs];
        else if (ok && keys.count) ok = [self _dbRemoveKeysLocked:keys];
        if (ok) removed += again ? rowIDs.count : keys.count;
        BOOL last = !ok || (!again && keys.count < kRemoveBatchSize);
        if (last && removed >= kCheckpointAfterTrimCount) [self _scheduleCheckpointLocked];
        // The trash is emptied once, after the last batch (as with a removal in one go): unlinking in trash/ while
        // the next batches rename into it made a 10k -> 5k File trim ~40% slower. Large files are in trash/ already, so
        // this only delays freeing their space by the length of the removal.
        trashed |= _needsTrashEmpty;
        _needsTrashEmpty = last && trashed;
        [self _unlock];
        if (last) return ok;
    }
}

- (BOOL)removeItemForKeys:(NSArray<NSString *> *)keys {
    if (keys.count == 0) return NO;
    // One that cannot be a key has no entry, and must not keep the others from being removed. NO then, like removeItemForKey:.
    NSMutableArray<NSString *> *all = [NSMutableArray arrayWithCapacity:keys.count];
    for (NSString *key in keys) if (HJIsKey(key)) [all addObject:key];
    BOOL valid = all.count == keys.count;
    if (all.count <= kRemoveBatchSize) {
        if (all.count == 0) return NO;
        [self _lockForChange];
        BOOL ok = [self _dbRemoveKeysLocked:all];
        [self _unlock];
        return ok && valid;
    }
    __block NSUInteger next = 0, replacedCount = 0, resetCount = 0;
    return [self _removeInBatches:^NSArray *(BOOL *ok) {
        if (next == all.count) return nil;
        if (![self _dbCheck]) { *ok = NO; return nil; }
        if (next == 0) {
            replacedCount = self->_replacedCount;
            resetCount = self->_resetCount;
        } else if (self->_replacedCount != replacedCount || self->_resetCount != resetCount) {
            *ok = NO;
            return nil;
        }
        NSUInteger length = MIN(kRemoveBatchSize, all.count - next);
        NSArray *slice = [all subarrayWithRange:NSMakeRange(next, length)];
        next += length;
        // a full last slice: the next round finds nothing and stops
        return slice;
    }] && valid;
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

- (BOOL)removeItemsEarlierThanTime:(int64_t)time {
    if (time <= 0) return YES;
    if (time == INT64_MAX) return [self removeAllItems];
    NSString *sql = [NSString stringWithFormat:@"select key from manifest where last_access_time < ?1 limit %lu;", (unsigned long)kRemoveBatchSize];
    return [self _removeInBatches:^NSArray *(BOOL *ok) {
        // accesses since the last batch count
        if (![self _dbFlushAccessTimes]) { *ok = NO; return nil; }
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
        *ok = [self _dbEnumerateByAccessTime:^BOOL(NSString *key, int64_t size) {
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
        *ok = [self _dbEnumerateByAccessTime:^BOOL(NSString *key, int64_t size) {
            [keys addObject:key];
            return --remove > 0;
        }];
        return keys;
    }];
}

- (BOOL)removeAllItems {
    [self _lockForChange];
    BOOL ok = [self _mayWipeLocked] && [self _resetLocked];
    [self _unlock];
    return ok;
}

- (void)removeAllItemsWithProgressBlock:(nullable void(^)(int removeCount, int totalCount))progress
                               endBlock:(nullable void(^)(BOOL error))end {
    [self _lockForChange];
    if ([self _mustKeepDirectoryLocked]) { // see removeAllItems
        [self _unlock];
        if (end) end(YES);
        return;
    }
    // every row (sizes are never negative)
    _rowsWithoutKey = nil;
    NSArray<NSString *> *keys = [self _dbKeysForSQL:@"select key from manifest where size > ?1;" int64Param:-1];
    if (_rowsWithoutKey.count == kRemoveBatchSize && ![self _dbCollectRowsWithoutKey:NSUIntegerMax]) keys = nil; // all of them
    NSArray<NSNumber *> *rowIDs = _rowsWithoutKey;
    _rowsWithoutKey = nil;
    if (keys && ![self _dbRemoveRowIDsLocked:rowIDs]) keys = nil; // reported as an error
    NSUInteger replacedCount = _replacedCount;
    NSUInteger resetCount = _resetCount;
    NSData *foreignChanges = [self _foreignChanges];
    int64_t lastChange = [self _nextChangeNumber];
    NSMutableSet *snapshot = nil;
    if (keys.count) {
        snapshot = [NSMutableSet setWithArray:keys];
        if (!_clearSnapshots) _clearSnapshots = [NSMutableArray new];
        [_clearSnapshots addObject:snapshot];
    }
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
        [self _lockForChange];
        // the keys are those of this database: another one (the directory was replaced) keeps its entries of the same names
        BOOL replaced = _replacedCount != replacedCount;
        // removeAllItems was called meanwhile: nothing of it is left, what is there now is newer
        BOOL cleared = !replaced && _resetCount != resetCount;
        NSMutableArray *unchanged = [NSMutableArray arrayWithCapacity:batch.count];
        for (NSString *key in batch) {
            if ([snapshot containsObject:key] && ![self _isKey:key writtenByOtherSince:foreignChanges number:lastChange]) [unchanged addObject:key];
        }
        BOOL ok = !replaced && (cleared || !unchanged.count || [self _dbRemoveKeysLocked:unchanged]);
        [self _unlock];
        if (cleared) break;
        if (!ok) {
            error = YES;
            break;
        }
        removed += (int)batch.count;
        if (progress) progress(removed, total);
    }
    [self _lock];
    [_clearSnapshots removeObjectIdenticalTo:snapshot];
    if (!_clearSnapshots.count) _clearSnapshots = nil;
    if (!error) [self _scheduleCheckpointLocked];
    [self _unlock];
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
    if (!HJIsKey(key)) return nil;
    NSString *filename = nil;
    uint64_t fileID = 0;
    int64_t size = 0;
    [self _lockForReading];
    BOOL found = [self _dbRowForKey:key size:&size filename:&filename fileID:&fileID];
    [self _unlock];
    // `filename` is only set for a row without an inline value, i.e. one that owns a data file
    if (!found || filename.length == 0) return nil;
    NSString *path = [self _filePathForName:filename];
    struct stat st;
    if (!HJStatDataFile(path, &st) || !HJFileIDMatches(fileID, (uint64_t)st.st_ino)) return nil;
    if (HJFileMatchesRow(fileID, size, (uint64_t)st.st_ino, (int64_t)st.st_size)) return path;
    // not all of the value: removes the row, if it is still so
    (void)[self _itemForKey:key readValue:NO checkValue:YES readExt:NO updateAccess:NO];
    return nil;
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
    BOOL ok = [self _dbFlushAccessTimes];
    if (_db && !_processLockFailed) [_checkpointer openIfNeeded];
    _writesSinceCheckpoint = 0;
    _bytesSinceCheckpoint = 0;
    [self _unlock];
    return [_checkpointer checkpoint] && ok; // not under the lock
}

/// flushManifest on another thread, for the main thread when it may have to wait for another process: it waits for `seconds`
/// at most. The app is kept running until it is done.
- (void)_flushManifestWaitingAtMost:(NSTimeInterval)seconds {
    UIApplication *app = _HJSharedApplication();
    __block UIBackgroundTaskIdentifier taskID = UIBackgroundTaskInvalid;
    dispatch_block_t end = ^{ // on the main thread
        UIBackgroundTaskIdentifier running = taskID;
        taskID = UIBackgroundTaskInvalid;
        if (running != UIBackgroundTaskInvalid) [app endBackgroundTask:running];
    };
    if (app) taskID = [app beginBackgroundTaskWithExpirationHandler:end];
    dispatch_group_t flushing = dispatch_group_create();
    dispatch_group_async(flushing, _checkpointQueue, ^{
        [self flushManifest];
        dispatch_async(dispatch_get_main_queue(), end);
    });
    if (seconds > 0) dispatch_group_wait(flushing, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)));
}

#pragma mark - Get Storage Status

- (BOOL)itemExistForKey:(NSString *)key {
    if (!HJIsKey(key)) return NO;
    [self _lockForReading];
    BOOL exists = [self _dbRowForKey:key size:NULL filename:NULL];
    [self _unlock];
    return exists;
}

/// Call after _lockForReading.
- (void)_loadTotalsForReading {
    if (_processLock && !_processLocked && !_processLockFailed) {
        HJSharedState *state = atomic_load(&_processLock->state);
        if (_db && atomic_load(&state->totalsValid)) {
            _itemCount = atomic_load(&state->count);
            _itemSize = atomic_load(&state->size);
            return;
        }
        [self _lockProcesses]; // a change is under way, or they are not known
    }
    [self _dbEnsureTotals];
}

- (int)getItemsCount {
    [self _lockForReading];
    [self _loadTotalsForReading];
    int64_t count = _itemCount;
    [self _unlock];
    return count > INT_MAX ? INT_MAX : (int)count;
}

- (int64_t)getItemsSize {
    [self _lockForReading];
    [self _loadTotalsForReading];
    int64_t size = _itemSize;
    [self _unlock];
    return size;
}

@end
