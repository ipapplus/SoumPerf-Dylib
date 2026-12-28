//
//  SoumPerf.m
//  Silent, zero-UI iOS arm64 performance optimization dylib for Soum 3.4.129.
//
//  Focus:
//  - Cap SDImageCache RAM/disk usage & purge memory on warnings/background
//  - Cap SDWebImageDownloader concurrency & timeout
//  - Safe thumbnail downsampling in SDWebImageManager (960px normal / 720px hot)
//  - Thermal state guard (NSProcessInfoThermalStateDidChangeNotification)
//  - Pause offscreen Lottie views when detached from window
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <stdatomic.h>

// SDWebImage 5.x constants verified against Soum 3.4.129 binary
static const NSUInteger kSDWebImageScaleDownLargeImages = (1UL << 11); // 2048
static NSString * const kSDWebImageContextThumbnailPixelSize = @"imageThumbnailPixelSize";
static NSString * const kSDWebImageContextPreserveAspectRatio = @"imagePreserveAspectRatio";

// Cache & concurrency limits
static const NSUInteger kMemoryCostNormal    = 64UL * 1024UL * 1024UL;  // 64 MB
static const NSUInteger kMemoryCostThermal   = 32UL * 1024UL * 1024UL;  // 32 MB
static const NSUInteger kDiskSizeMax         = 250UL * 1024UL * 1024UL; // 250 MB
static const NSInteger  kMaxDownloadsNormal  = 5;
static const NSInteger  kMaxDownloadsThermal = 3;
static const NSTimeInterval kDownloadTimeout = 15.0;
static const NSUInteger kURLCacheMemoryCap   = 8UL * 1024UL * 1024UL;   // 8 MB

static _Atomic BOOL gIsThermalThrottled = NO;

#pragma mark - Typed ObjC Message Helpers

static inline id sp_callId(id target, SEL sel) {
    if (!target || ![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

static inline void sp_callVoid(id target, SEL sel) {
    if (!target || ![target respondsToSelector:sel]) return;
    ((void (*)(id, SEL))objc_msgSend)(target, sel);
}

static inline void sp_callNSUInt(id target, SEL sel, NSUInteger val) {
    if (!target || ![target respondsToSelector:sel]) return;
    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(target, sel, val);
}

static inline void sp_callNSInt(id target, SEL sel, NSInteger val) {
    if (!target || ![target respondsToSelector:sel]) return;
    ((void (*)(id, SEL, NSInteger))objc_msgSend)(target, sel, val);
}

static inline void sp_callDouble(id target, SEL sel, double val) {
    if (!target || ![target respondsToSelector:sel]) return;
    ((void (*)(id, SEL, double))objc_msgSend)(target, sel, val);
}

#pragma mark - Cache & Downloader Configuration

static id sp_sharedImageCache(void) {
    Class cls = NSClassFromString(@"SDImageCache");
    if (!cls) return nil;
    return sp_callId((id)cls, NSSelectorFromString(@"sharedImageCache"));
}

static id sp_sharedDownloader(void) {
    Class cls = NSClassFromString(@"SDWebImageDownloader");
    if (!cls) return nil;
    return sp_callId((id)cls, NSSelectorFromString(@"sharedDownloader"));
}

static void sp_applyImageLimits(BOOL thermalHigh) {
    @try {
        id imageCache = sp_sharedImageCache();
        if (imageCache) {
            id cfg = sp_callId(imageCache, NSSelectorFromString(@"config"));
            if (cfg) {
                sp_callNSUInt(cfg, NSSelectorFromString(@"setMaxMemoryCost:"),
                              thermalHigh ? kMemoryCostThermal : kMemoryCostNormal);
                sp_callNSUInt(cfg, NSSelectorFromString(@"setMaxDiskSize:"), kDiskSizeMax);
            }
        }

        id downloader = sp_sharedDownloader();
        if (downloader) {
            id cfg = sp_callId(downloader, NSSelectorFromString(@"config"));
            if (cfg) {
                sp_callNSInt(cfg, NSSelectorFromString(@"setMaxConcurrentDownloads:"),
                             thermalHigh ? kMaxDownloadsThermal : kMaxDownloadsNormal);
                sp_callDouble(cfg, NSSelectorFromString(@"setDownloadTimeout:"), kDownloadTimeout);
            }
        }
    } @catch (__unused NSException *ex) {
        // Defensive guard: never crash host app
    }
}

static void sp_purgeMemoryCaches(void) {
    @try {
        id imageCache = sp_sharedImageCache();
        if (imageCache) {
            sp_callVoid(imageCache, NSSelectorFromString(@"clearMemory"));
        }

        // Purge only the in-memory NSURLCache without touching cookies, auth, or disk cache
        NSURLCache *urlCache = [NSURLCache sharedURLCache];
        if (urlCache) {
            NSUInteger targetCap = urlCache.memoryCapacity;
            if (targetCap == 0 || targetCap > kURLCacheMemoryCap) {
                targetCap = kURLCacheMemoryCap;
            }
            urlCache.memoryCapacity = 0;
            urlCache.memoryCapacity = targetCap;
        }
    } @catch (__unused NSException *ex) {
        // Defensive guard
    }
}

static void sp_updateThermalState(BOOL allowPurge) {
    NSProcessInfoThermalState state = [[NSProcessInfo processInfo] thermalState];
    BOOL high = (state == NSProcessInfoThermalStateSerious ||
                 state == NSProcessInfoThermalStateCritical);
    atomic_store_explicit(&gIsThermalThrottled, high, memory_order_relaxed);
    sp_applyImageLimits(high);
    if (high && allowPurge) {
        sp_purgeMemoryCaches();
    }
}

#pragma mark - Safe SDWebImageManager Downsampling Swizzle

typedef id (*SDLoadImageIMP)(id, SEL, NSURL *, NSUInteger, NSDictionary *, id, id);
static SDLoadImageIMP gOrigSDLoadImage = NULL;

static id sp_loadImageWithURL(id self,
                              SEL _cmd,
                              NSURL *url,
                              NSUInteger options,
                              NSDictionary *context,
                              id progress,
                              id completed) {
    if (!gOrigSDLoadImage) {
        return nil;
    }

    // Never modify calls without a valid URL
    if (!url || ![url isKindOfClass:[NSURL class]]) {
        return gOrigSDLoadImage(self, _cmd, url, options, context, progress, completed);
    }

    NSString *scheme = url.scheme.lowercaseString;
    if (!scheme || (![scheme isEqualToString:@"http"] &&
                    ![scheme isEqualToString:@"https"] &&
                    ![scheme isEqualToString:@"file"])) {
        return gOrigSDLoadImage(self, _cmd, url, options, context, progress, completed);
    }

    // Leave SVG vector URLs untouched
    NSString *ext = url.pathExtension.lowercaseString;
    if (ext && [ext isEqualToString:@"svg"]) {
        return gOrigSDLoadImage(self, _cmd, url, options, context, progress, completed);
    }

    NSUInteger newOptions = options | kSDWebImageScaleDownLargeImages;
    NSDictionary *newContext = context;

    @try {
        if (!context || ![context objectForKey:kSDWebImageContextThumbnailPixelSize]) {
            NSMutableDictionary *mutableCtx = context
                ? [context mutableCopy]
                : [NSMutableDictionary dictionaryWithCapacity:2];

            BOOL thermalHigh = atomic_load_explicit(&gIsThermalThrottled, memory_order_relaxed);
            CGFloat maxDim = thermalHigh ? 720.0 : 960.0;
            mutableCtx[kSDWebImageContextThumbnailPixelSize] =
                [NSValue valueWithCGSize:CGSizeMake(maxDim, maxDim)];

            if (![mutableCtx objectForKey:kSDWebImageContextPreserveAspectRatio]) {
                mutableCtx[kSDWebImageContextPreserveAspectRatio] = @YES;
            }
            newContext = [mutableCtx copy];
        }
    } @catch (__unused NSException *ex) {
        newContext = context;
    }

    return gOrigSDLoadImage(self, _cmd, url, newOptions, newContext, progress, completed);
}

static void sp_installSDWebImageHook(void) {
    Class mgrCls = NSClassFromString(@"SDWebImageManager");
    if (!mgrCls) return;

    SEL sel = NSSelectorFromString(@"loadImageWithURL:options:context:progress:completed:");
    Method m = class_getInstanceMethod(mgrCls, sel);
    if (!m) return;

    const char *types = method_getTypeEncoding(m);
    if (!types) return;

    gOrigSDLoadImage = (SDLoadImageIMP)method_getImplementation(m);
    if (!gOrigSDLoadImage) return;

    if (!class_addMethod(mgrCls, sel, (IMP)sp_loadImageWithURL, types)) {
        method_setImplementation(m, (IMP)sp_loadImageWithURL);
    }
}

#pragma mark - Offscreen Lottie Animation Pause

typedef void (*DidMoveToWindowIMP)(id, SEL);

static DidMoveToWindowIMP gOrigLottieDidMove1 = NULL;
static DidMoveToWindowIMP gOrigLottieDidMove2 = NULL;

static void sp_pauseIfOffscreen(id self) {
    @try {
        if (![self isKindOfClass:[UIView class]]) return;
        UIView *view = (UIView *)self;
        if (view.window == nil) {
            SEL pauseSel = NSSelectorFromString(@"pause");
            if ([view respondsToSelector:pauseSel]) {
                sp_callVoid(view, pauseSel);
            }
        }
    } @catch (__unused NSException *ex) {
        // Defensive guard
    }
}

static void sp_lottieDidMoveToWindow1(id self, SEL _cmd) {
    if (gOrigLottieDidMove1) {
        gOrigLottieDidMove1(self, _cmd);
    }
    sp_pauseIfOffscreen(self);
}

static void sp_lottieDidMoveToWindow2(id self, SEL _cmd) {
    if (gOrigLottieDidMove2) {
        gOrigLottieDidMove2(self, _cmd);
    }
    sp_pauseIfOffscreen(self);
}

static void sp_hookLottieClass(NSString *className, DidMoveToWindowIMP *origOut, IMP replacement) {
    Class cls = NSClassFromString(className);
    if (!cls || ![cls isSubclassOfClass:[UIView class]]) return;

    // Only hook if instances actually expose an ObjC pause selector
    SEL pauseSel = NSSelectorFromString(@"pause");
    if (![cls instancesRespondToSelector:pauseSel]) return;

    SEL sel = @selector(didMoveToWindow);
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;

    const char *types = method_getTypeEncoding(m);
    if (!types) return;

    *origOut = (DidMoveToWindowIMP)method_getImplementation(m);
    if (!*origOut) return;

    if (!class_addMethod(cls, sel, replacement, types)) {
        method_setImplementation(m, replacement);
    }
}

static void sp_installLottieHooks(void) {
    sp_hookLottieClass(@"_TtC6Lottie23CompatibleAnimationView", &gOrigLottieDidMove1, (IMP)sp_lottieDidMoveToWindow1);
    sp_hookLottieClass(@"_TtC6Lottie19LottieAnimationView", &gOrigLottieDidMove2, (IMP)sp_lottieDidMoveToWindow2);
}

#pragma mark - Bootstrap

static void sp_setupRuntime(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sp_installSDWebImageHook();
        sp_installLottieHooks();

        // Read initial thermal state safely (Foundation only; defer SDImageCache access until launch)
        NSProcessInfoThermalState initState = [[NSProcessInfo processInfo] thermalState];
        BOOL initHigh = (initState == NSProcessInfoThermalStateSerious ||
                         initState == NSProcessInfoThermalStateCritical);
        atomic_store_explicit(&gIsThermalThrottled, initHigh, memory_order_relaxed);

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

        [nc addObserverForName:UIApplicationDidFinishLaunchingNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
            sp_updateThermalState(NO);

            // Re-apply after React Native / Expo initializes image caches
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                sp_updateThermalState(NO);
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                sp_updateThermalState(NO);
            });
        }];

        [nc addObserverForName:UIApplicationDidReceiveMemoryWarningNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
            sp_purgeMemoryCaches();
        }];

        [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
            sp_purgeMemoryCaches();
        }];

        [nc addObserverForName:NSProcessInfoThermalStateDidChangeNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
            sp_updateThermalState(YES);
        }];
    });
}

__attribute__((constructor))
static void SoumPerfInit(void) {
    @autoreleasepool {
        sp_setupRuntime();
    }
}
