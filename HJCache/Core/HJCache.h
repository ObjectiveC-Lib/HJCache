//
//  HJCache.h
//  HJCache
//
//  Created by navy on 2021/1/8.
//

#ifndef HJCache_h
#define HJCache_h

#import <Foundation/Foundation.h>

#if __has_include(<HJCache/HJCache.h>)
#import <HJCache/HJDiskCache.h>
#import <HJCache/HJCacheObservation.h>
#import <HJCache/HJKVStorage.h>
#import <HJCache/HJMemoryCache.h>
#import <HJCache/HJCommonCache.h>
#import <HJCache/HJCacheDefine.h>
#elif __has_include("HJCache.h")
#import "HJDiskCache.h"
#import "HJCacheObservation.h"
#import "HJKVStorage.h"
#import "HJMemoryCache.h"
#import "HJCommonCache.h"
#import "HJCacheDefine.h"
#endif

// Only the framework-style path: under SwiftPM the quoted form would find the other targets' headers
// and pull them into the HJCache module (module cycle HJCache -> HJCacheDefault -> HJCache).
#if __has_include(<HJCache/HJCacheDefault.h>)
#import <HJCache/HJCacheDefault.h>
#endif

#if __has_include(<HJCache/HJCacheSDBridge.h>)
#import <HJCache/HJCacheSDBridge.h>
#endif

#endif /* HJCache_h */
