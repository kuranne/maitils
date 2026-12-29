#import "include/MaitilsMenuBarShim.h"
#import <dlfcn.h>
#import <objc/message.h>

static NSString *const kMenuBarClientCorePath =
    @"/System/Library/PrivateFrameworks/MenuBarClientCore.framework/MenuBarClientCore";

@implementation MaitilsMenuBarShim

+ (BOOL)loadFramework {
    static BOOL loaded = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        loaded = dlopen(kMenuBarClientCorePath.UTF8String, RTLD_NOW) != NULL;
    });
    return loaded;
}

+ (BOOL)isAvailable {
    if (![self loadFramework]) {
        return NO;
    }
    return NSClassFromString(@"MBAssessmentModeConfiguration") != nil
        && NSClassFromString(@"MBAssessmentModeAssertion") != nil;
}

+ (nullable id)activateWithAllowedBundleIdentifiers:(NSArray<NSString *> *)bundleIdentifiers
                                  allowedSystemItems:(NSArray<NSNumber *> *)systemItems
                                          completion:(void (^)(NSError * _Nullable error))completion {
    if (![self isAvailable]) {
        return nil;
    }

    Class configClass = NSClassFromString(@"MBAssessmentModeConfiguration");
    Class assertionClass = NSClassFromString(@"MBAssessmentModeAssertion");

    SEL initSel = NSSelectorFromString(@"initWithAllowedSystemItems:allowedBundleIdentifiers:");
    if (![configClass instancesRespondToSelector:initSel]) {
        return nil;
    }

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    id builtConfig = [[configClass alloc]
        performSelector:initSel
             withObject:systemItems
             withObject:bundleIdentifiers];
#pragma clang diagnostic pop
    if (builtConfig == nil) {
        return nil;
    }

    id assertion = [[assertionClass alloc] init];
    SEL activateSel = NSSelectorFromString(@"activateWithConfiguration:completionHandler:");
    if (![assertion respondsToSelector:activateSel]) {
        return nil;
    }

    NSMethodSignature *sig = [assertion methodSignatureForSelector:activateSel];
    if (sig == nil) {
        return nil;
    }
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.target = assertion;
    inv.selector = activateSel;
    [inv setArgument:&builtConfig atIndex:2];
    id handler = [completion copy];
    [inv setArgument:&handler atIndex:3];
    [inv invoke];

    return assertion;
}

+ (void)invalidate:(nullable id)token {
    if (token == nil) {
        return;
    }
    SEL sel = NSSelectorFromString(@"invalidate");
    if ([token respondsToSelector:sel]) {
        ((void (*)(id, SEL))objc_msgSend)(token, sel);
    }
}

@end
