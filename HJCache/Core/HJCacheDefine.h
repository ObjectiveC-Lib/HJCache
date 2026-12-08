//
//  HJCacheDefine.h
//  HJCache
//
//  Created by navy on 2021/1/8.
//

#ifndef HJCacheDefine_h
#define HJCacheDefine_h

#import <Foundation/Foundation.h>

typedef NS_OPTIONS(NSUInteger, HJCachesType) {
    HJCachesTypeMemory  = 1 << 1,
    HJCachesTypeDisk    = 1 << 2,
    HJCachesTypeAll     = HJCachesTypeMemory | HJCachesTypeDisk,
};

/// How a video asset (PHAsset) is put in a cache.
typedef NS_ENUM(NSInteger, HJVideoAssetStorage) {
    /// Re-encoded to a medium quality MP4 (AVAssetExportPresetMediumQuality): small files, slow, lossy. Default.
    HJVideoAssetStorageMediumQuality = 0,
    /// The asset's own file, copied as is (an APFS clone when possible): fast and lossless, larger. When the asset
    /// has no local file (e.g. a slow motion composition), exported without re-encoding (Passthrough).
    HJVideoAssetStorageOriginal = 1,
    /// Exported without re-encoding (AVAssetExportPresetPassthrough) into MP4 when the tracks allow it, else MOV.
    HJVideoAssetStoragePassthrough = 2,
};

#endif /* HJCacheDefine_h */
