//
//  HJMemoryCache+Private.h
//  HJCache
//
//  Not part of the public interface: outside HJCache/Core (SwiftPM makes every header there public, and allows no
//  folder next to the umbrella header HJCache.h), a private header in the podspec. Imported by file name: the
//  HJCache target of Package.swift adds this folder to its header search paths, CocoaPods puts it among the pod's
//  private headers.
//  Imported by HJMemoryCache.m, so the compiler checks these declarations against their implementations, and by
//  the other sources of HJCache that call them (HJCommonCache.m).
//

#import "HJMemoryCache.h"

NS_ASSUME_NONNULL_BEGIN

@interface HJMemoryCache ()

/// `setObject:forKey:withCost:` that marks the entry with `token` (nil: no mark). Any later set of the key replaces
/// the mark; a removal or an eviction drops it with the entry.
- (void)_setObject:(nullable id)object forKey:(id)key cost:(NSUInteger)cost writeToken:(nullable NSObject *)token;

/// Gives the entry of `key` the cost `cost` only if it is still the one marked with `token` (no reinsertion, no
/// replacement of the value, no change of the LRU order), and clears the mark.
- (void)_finalizeCost:(NSUInteger)cost forKey:(id)key writeToken:(NSObject *)token;

@end

NS_ASSUME_NONNULL_END
