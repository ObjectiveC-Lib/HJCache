//
//  HJCacheObservation.h
//  HJCache
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Made by HJDiskCache's observeKeys:changeHandler:. Keep it for as long as you want to hear of changes: it ends when it
/// is released. It keeps the disk cache open.
@interface HJCacheObservation : NSObject

- (instancetype)init UNAVAILABLE_ATTRIBUTE;
+ (instancetype)new UNAVAILABLE_ATTRIBUTE;

@property (readonly, copy) NSArray<NSString *> *keys;

/// Ends it. After a call on the main thread the handler is not called any more. Can be called on any thread, and again.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
