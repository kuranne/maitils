#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Minimal Objective-C bridge around macOS 27's private `MenuBarClientCore` framework.
///
/// Fails gracefully (`isAvailable == NO`) if the private framework or classes are unavailable.
@interface MaitilsMenuBarShim : NSObject

+ (BOOL)isAvailable;
+ (nullable id)activateWithAllowedBundleIdentifiers:(NSArray<NSString *> *)bundleIdentifiers
                                  allowedSystemItems:(NSArray<NSNumber *> *)systemItems
                                          completion:(void (^)(NSError * _Nullable error))completion;
+ (void)invalidate:(nullable id)token;

@end

NS_ASSUME_NONNULL_END
