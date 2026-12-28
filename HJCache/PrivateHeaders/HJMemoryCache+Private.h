//
//  HJMemoryCache+Private.h
//  HJCache
//
//  Not part of the public interface: outside HJCache/Core (SwiftPM makes every header there public, and allows no
//  folder next to the umbrella header HJCache.h), a private header in the podspec. Imported by file name: the
//  HJCache target of Package.swift adds this folder to its header search paths, CocoaPods puts it among the pod's
//  private headers.
//  Imported by HJMemoryCache.m, so the compiler checks these declarations against their implementations, and by
//  the other sources of HJCache/Core that call them (HJCommonCache.m). HJCache/Default is a module of its own:
//  HJImageCache.m and HJResourceCache.m declare what they call again.
//

#import "HJMemoryCache.h"

NS_ASSUME_NONNULL_BEGIN

/// Tests only: called on the thread that has just given an object to another queue to release, before it goes on.
extern _Atomic(void (* _Nullable)(void)) _HJMemoryCacheDidDispatchRelease;

@interface HJMemoryCache ()

/// `setObject:forKey:withCost:` that marks the entry with `token` (nil: no mark). Any later set of the key replaces
/// the mark; a removal or an eviction drops it with the entry.
/// If given, `release` receives work to run after the caller drops its own lock: exactly once. It owns what was replaced
/// or evicted, which leaks when it is not run.
- (void)_setObject:(nullable id)object
             forKey:(id)key
               cost:(NSUInteger)cost
         writeToken:(nullable NSObject *)token
      releaseAfter:(dispatch_block_t _Nullable __strong * _Nullable)release;

/// The same, keeping `extendedData` with the entry (the method above keeps none). `version`: that of the key from before
/// the value was read from the disk (see "Several processes"); NULL for a new value.
- (void)_setObject:(nullable id)object
             forKey:(id)key
       extendedData:(nullable NSData *)extendedData
               cost:(NSUInteger)cost
            version:(nullable const uint32_t *)version
         writeToken:(nullable NSObject *)token
      releaseAfter:(dispatch_block_t _Nullable __strong * _Nullable)release;

/// `objectForKey:` with the extended data of that very entry (nil on a miss).
- (nullable id)_objectForKey:(id)key extendedData:(NSData * _Nullable * _Nonnull)extendedData;

/// Gives the entry of `key` the cost `cost` only if it is still the one marked with `token` (no reinsertion, no
/// replacement of the value, no change of the LRU order), and clears the mark.
- (void)_finalizeCost:(NSUInteger)cost forKey:(id)key writeToken:(NSObject *)token;

/// Identifies the set that put the entry of `key` in memory (0: no entry). Every set has another number.
- (uint64_t)_serialForKey:(id)key;
/// Removes the entry of `key` only if it is still the one of that set.
- (void)_removeObjectForKey:(id)key serial:(uint64_t)serial;

/// Detaches the entries immediately. Invoke the returned block once outside the caller's locks.
- (nullable dispatch_block_t)_detachAllForRelease;

/// removeAllObjects that leaves the entries of `keys` in place, in one step: a reader never misses them.
- (void)_removeAllObjectsExceptForKeys:(NSArray *)keys;
/// If given, `release` receives work to run after the caller drops its own lock: exactly once, as above.
- (void)_removeAllObjectsExceptForKeys:(NSArray *)keys
                          releaseAfter:(dispatch_block_t _Nullable __strong * _Nullable)release;

#pragma mark Several processes (see HJMemoryCache.m)

/// The directory of the disk cache may be changed by other processes. `changes`: `_keyChanges` of the disk cache, nil
/// when that is not open yet (call again then). Before the first use.
- (void)_followChanges:(nullable id)changes;
/// Changes when another process changes the key. 0 with one process.
- (uint32_t)_versionOfKey:(NSString *)key;
/// Around a write of the key that changes the disk too, the first one before memory is changed.
- (void)_beginWriteOfKey:(NSString *)key;
- (void)_endWriteOfKey:(NSString *)key;

@end

NS_ASSUME_NONNULL_END
