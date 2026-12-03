//
//  HJKVStorage.h
//  HJCache
//
//  Created by navy on 2019/3/1.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSUInteger, HJKVStorageType) {
    HJKVStorageTypeFile = 0,    // 数据存储在文件中，有文件名
    HJKVStorageTypeInline = 1,  // 数据直接存储在文件中，没有文件名
    HJKVStorageTypeMixed = 2,   // 混合模式，根据数据大小决定存储方式
};

@interface HJKVStorageItem : NSObject
@property (nonatomic, strong) NSString *key;
@property (nonatomic, strong) NSData *value;
@property (nonatomic, strong, nullable) NSString *filename;
@property (nonatomic) int size; // value's size in bytes
@property (nonatomic) int modTime;
@property (nonatomic) int accessTime;
@property (nonatomic, strong, nullable) NSData *extendedData;
@end


/// All methods are thread safe. File content is read and written without holding the internal lock,
/// so reads of other keys are not blocked by a slow write.
@interface HJKVStorage : NSObject

#pragma mark - Attribute

@property (nonatomic, readonly) NSString *path;
@property (nonatomic, readonly) HJKVStorageType type;
@property (nonatomic) BOOL errorLogsEnabled;

/// Called when the in-memory manifest goes from clean to dirty. The owner is expected to call
/// `flushManifest` (under its own lock) a short time later, so many operations share one disk write.
@property (nonatomic, copy, nullable) void (^manifestDirtyBlock)(void);

#pragma mark - Initializer

- (instancetype)init UNAVAILABLE_ATTRIBUTE;
+ (instancetype)new UNAVAILABLE_ATTRIBUTE;

- (nullable instancetype)initWithPath:(NSString *)path type:(HJKVStorageType)type NS_DESIGNATED_INITIALIZER;

#pragma mark - Save Items

- (BOOL)saveItem:(HJKVStorageItem *)item;
- (BOOL)saveItemWithKey:(NSString *)key value:(NSData *)value;
- (BOOL)saveItemWithKey:(NSString *)key value:(NSData *)value
               filename:(nullable NSString *)filename extendedData:(nullable NSData *)extendedData;

/// Stores the file at `path` as the value of `key` without reading it into memory.
/// The file is moved (`moveFile` YES) or cloned/copied (NO) into the storage. A moved file is not put back on failure.
- (BOOL)saveItemWithKey:(NSString *)key
             fileAtPath:(NSString *)path
               moveFile:(BOOL)moveFile
               filename:(nullable NSString *)filename
           extendedData:(nullable NSData *)extendedData;

#pragma mark - Remove Items

- (BOOL)removeItemForKey:(NSString *)key;
- (BOOL)removeItemForKeys:(NSArray<NSString *> *)keys;
- (BOOL)removeItemsLargerThanSize:(int)size;
- (BOOL)removeitemsEarlierThanTime:(int)time;
- (BOOL)removeItemsToFitSize:(int)maxSize;
- (BOOL)removeItemsToFitCount:(int)maxCount;
- (BOOL)removeAllItems;
- (void)removeAllItemsWithProgressBlock:(nullable void(^)(int removeCount, int totalCount))progress
                               endBlock:(nullable void(^)(BOOL error))end;

#pragma mark - Get Items

- (nullable HJKVStorageItem *)getItemForKey:(NSString *)key;
- (nullable HJKVStorageItem *)getItemInfoForKey:(NSString *)key;
- (nullable NSData *)getItemValueForKey:(NSString *)key;
/// Extended data of an item, without reading its value (the data file is only checked to exist).
/// Counts as an access, like `getItemForKey:`.
- (nullable NSData *)getItemExtendedDataForKey:(NSString *)key;
- (nullable NSArray<HJKVStorageItem *> *)getItemsForKeys:(NSArray<NSString *> *)keys;
- (nullable NSArray<HJKVStorageItem *> *)getItemInfoForKeys:(NSArray<NSString *> *)keys;
- (nullable NSDictionary<NSString *, NSData *> *)getItemValueForKeys:(NSArray<NSString *> *)keys;

#pragma mark - Manifest

/// Writes the manifest to disk if it has unsaved changes. Returns NO if the write failed.
- (BOOL)flushManifest;

#pragma mark - Get Storage Status

- (BOOL)itemExistForKey:(NSString *)key;
- (int)getItemsCount;
- (int)getItemsSize;

@end

NS_ASSUME_NONNULL_END
