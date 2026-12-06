#import "FileBoxIOSBridge.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <atomic>
#include <vector>
#include <string>

#define _UNIX
#include "../.cache/src/unrar/dll.hpp"

extern "C" {
int fb_ios_7zz_exec(int numArgs, char *args[], const char *captureLogPath);
void fb_ios_7zz_cancel(void);
size_t WebPEncodeRGBA(const uint8_t *rgba, int width, int height, int stride, float quality_factor, uint8_t **output);
void WebPFree(void *ptr);
unsigned int glCreateShader(unsigned int type);
}

static std::atomic<bool> g_unrarCancelFlag{false};

int FBRun7zzInProcess(NSArray<NSString *> *arguments, NSString * _Nullable captureLogPath) {
    std::vector<std::string> ownedStrings;
    std::vector<char *> argv;
    ownedStrings.push_back("7zz");
    for (NSString *arg in arguments) {
        ownedStrings.push_back(std::string([arg UTF8String]));
    }
    for (auto &s : ownedStrings) {
        argv.push_back(&s[0]);
    }
    const char *logCStr = captureLogPath ? [captureLogPath fileSystemRepresentation] : nullptr;
    return fb_ios_7zz_exec((int)argv.size(), argv.data(), logCStr);
}

void FBCancel7zzInProcess(void) {
    fb_ios_7zz_cancel();
}

void FBCancelUnrarInProcess(void) {
    g_unrarCancelFlag.store(true);
}

namespace {
struct UnrarCtx {
    std::string password;
    bool passwordRequested = false;
    int64_t processedBytes = 0;
    int64_t totalBytes = 0;
    __unsafe_unretained FBUnrarProgressBlock progressBlock = nil;
};

static int CALLBACK UnrarCallbackProc(UINT msg, LPARAM userData, LPARAM P1, LPARAM P2) {
    UnrarCtx *ctx = reinterpret_cast<UnrarCtx *>(userData);
    if (!ctx) return 1;

    if (g_unrarCancelFlag.load()) {
        return -1;
    }

    if (msg == UCM_NEEDPASSWORDW) {
        ctx->passwordRequested = true;
        if (ctx->password.empty()) {
            return -1;
        }
        wchar_t *pwBuf = reinterpret_cast<wchar_t *>(P1);
        int maxChars = static_cast<int>(P2);
        NSString *nsPw = [NSString stringWithUTF8String:ctx->password.c_str()];
        if (!nsPw || maxChars <= 1) return -1;
        NSUInteger usedLen = 0;
        [nsPw getBytes:pwBuf
             maxLength:(maxChars - 1) * sizeof(wchar_t)
            usedLength:&usedLen
              encoding:NSUTF32LittleEndianStringEncoding
               options:0
                 range:NSMakeRange(0, nsPw.length)
        remainingRange:NULL];
        pwBuf[usedLen / sizeof(wchar_t)] = 0;
        return 1;
    } else if (msg == UCM_NEEDPASSWORD) {
        ctx->passwordRequested = true;
        if (ctx->password.empty()) {
            return -1;
        }
        char *pwBuf = reinterpret_cast<char *>(P1);
        int maxChars = static_cast<int>(P2);
        strncpy(pwBuf, ctx->password.c_str(), maxChars - 1);
        pwBuf[maxChars - 1] = '\0';
        return 1;
    } else if (msg == UCM_PROCESSDATA) {
        ctx->processedBytes += static_cast<int64_t>(P2);
        if (ctx->progressBlock && ctx->totalBytes > 0) {
            double pct = (double)ctx->processedBytes / (double)ctx->totalBytes;
            if (pct > 0.99) pct = 0.99;
            ctx->progressBlock(pct);
        }
        return 1;
    }
    return 1;
}
} // namespace

int FBProbeRarInProcess(NSString *archivePath, NSString * _Nullable password, int64_t * _Nullable outUncompressedBytes) {
    g_unrarCancelFlag.store(false);
    UnrarCtx ctx;
    if (password && password.length > 0) {
        ctx.password = std::string([password UTF8String]);
    }

    RAROpenArchiveDataEx openData;
    memset(&openData, 0, sizeof(openData));
    std::string pathStr([archivePath fileSystemRepresentation]);
    openData.ArcName = const_cast<char *>(pathStr.c_str());
    openData.OpenMode = RAR_OM_LIST_INCSPLIT;
    openData.Callback = UnrarCallbackProc;
    openData.UserData = reinterpret_cast<LPARAM>(&ctx);

    HANDLE hArc = RAROpenArchiveEx(&openData);
    if (!hArc || openData.OpenResult != ERAR_SUCCESS) {
        if (openData.OpenResult == ERAR_MISSING_PASSWORD || openData.OpenResult == ERAR_BAD_PASSWORD ||
            openData.OpenResult == ERAR_BAD_DATA || ctx.passwordRequested) {
            return 401;
        }
        return -1;
    }

    if (!ctx.password.empty()) {
        RARSetPassword(hArc, const_cast<char *>(ctx.password.c_str()));
    }

    int64_t totalUnp = 0;
    bool hasEncryptedEntry = false;
    RARHeaderDataEx hdr;
    memset(&hdr, 0, sizeof(hdr));

    int rhCode = 0;
    while ((rhCode = RARReadHeaderEx(hArc, &hdr)) == ERAR_SUCCESS) {
        if ((hdr.Flags & RHDF_ENCRYPTED) != 0) {
            hasEncryptedEntry = true;
        }
        if ((hdr.Flags & RHDF_SPLITBEFORE) == 0 && (hdr.Flags & RHDF_DIRECTORY) == 0) {
            int64_t itemSize = (static_cast<int64_t>(hdr.UnpSizeHigh) << 32) | static_cast<uint32_t>(hdr.UnpSize);
            totalUnp += itemSize;
        }
        RARProcessFile(hArc, RAR_SKIP, NULL, NULL);
        memset(&hdr, 0, sizeof(hdr));
    }
    RARCloseArchive(hArc);

    if (rhCode == ERAR_BAD_PASSWORD || rhCode == ERAR_MISSING_PASSWORD ||
        (rhCode == ERAR_BAD_DATA && (ctx.passwordRequested || (openData.Flags & ROADF_ENCHEADERS)))) {
        return 401;
    }

    if (hasEncryptedEntry) {
        if (ctx.password.empty()) {
            return 401;
        }
        // Test first non-empty file to verify password
        RAROpenArchiveDataEx testOpen;
        memset(&testOpen, 0, sizeof(testOpen));
        testOpen.ArcName = const_cast<char *>(pathStr.c_str());
        testOpen.OpenMode = RAR_OM_EXTRACT;
        testOpen.Callback = UnrarCallbackProc;
        testOpen.UserData = reinterpret_cast<LPARAM>(&ctx);
        HANDLE hTest = RAROpenArchiveEx(&testOpen);
        if (!hTest || testOpen.OpenResult != ERAR_SUCCESS) return 401;
        RARSetPassword(hTest, const_cast<char *>(ctx.password.c_str()));

        int verifyStatus = 0;
        while (RARReadHeaderEx(hTest, &hdr) == ERAR_SUCCESS) {
            if ((hdr.Flags & RHDF_DIRECTORY) == 0) {
                int pRes = RARProcessFile(hTest, RAR_TEST, NULL, NULL);
                if (pRes != ERAR_SUCCESS) {
                    verifyStatus = 401;
                }
                break;
            }
            RARProcessFile(hTest, RAR_SKIP, NULL, NULL);
        }
        RARCloseArchive(hTest);
        if (verifyStatus != 0) return 401;
    }

    if (outUncompressedBytes) {
        *outUncompressedBytes = totalUnp;
    }
    return 0;
}

int FBExtractRarInProcess(NSString *archivePath,
                          NSString *destDir,
                          NSString * _Nullable password,
                          int64_t totalExpectedBytes,
                          FBUnrarProgressBlock _Nullable progressBlock) {
    g_unrarCancelFlag.store(false);
    UnrarCtx ctx;
    ctx.totalBytes = totalExpectedBytes;
    ctx.progressBlock = progressBlock;
    if (password && password.length > 0) {
        ctx.password = std::string([password UTF8String]);
    }

    RAROpenArchiveDataEx openData;
    memset(&openData, 0, sizeof(openData));
    std::string pathStr([archivePath fileSystemRepresentation]);
    std::string dstStr([destDir fileSystemRepresentation]);
    openData.ArcName = const_cast<char *>(pathStr.c_str());
    openData.OpenMode = RAR_OM_EXTRACT;
    openData.Callback = UnrarCallbackProc;
    openData.UserData = reinterpret_cast<LPARAM>(&ctx);

    HANDLE hArc = RAROpenArchiveEx(&openData);
    if (!hArc || openData.OpenResult != ERAR_SUCCESS) {
        if (openData.OpenResult == ERAR_BAD_PASSWORD || openData.OpenResult == ERAR_MISSING_PASSWORD || ctx.passwordRequested) {
            return 401;
        }
        return -1;
    }

    if (!ctx.password.empty()) {
        RARSetPassword(hArc, const_cast<char *>(ctx.password.c_str()));
    }

    RARHeaderDataEx hdr;
    memset(&hdr, 0, sizeof(hdr));
    int rhCode = 0;
    int finalStatus = 0;

    while ((rhCode = RARReadHeaderEx(hArc, &hdr)) == ERAR_SUCCESS) {
        if (g_unrarCancelFlag.load()) {
            finalStatus = -999;
            break;
        }
        int pCode = RARProcessFile(hArc, RAR_EXTRACT, const_cast<char *>(dstStr.c_str()), NULL);
        if (pCode != ERAR_SUCCESS) {
            if (g_unrarCancelFlag.load()) {
                finalStatus = -999;
            } else if (pCode == ERAR_BAD_PASSWORD || pCode == ERAR_MISSING_PASSWORD || pCode == ERAR_BAD_DATA) {
                finalStatus = 401;
            } else {
                finalStatus = pCode;
            }
            break;
        }
        memset(&hdr, 0, sizeof(hdr));
    }
    RARCloseArchive(hArc);

    if (finalStatus == 0 && rhCode != ERAR_END_ARCHIVE) {
        if (rhCode == ERAR_BAD_PASSWORD || rhCode == ERAR_MISSING_PASSWORD) return 401;
        return rhCode;
    }
    return finalStatus;
}

NSData * _Nullable FBEncodeImageDataToWebP(NSData *sourceImageData, float quality) {
    if (!sourceImageData || sourceImageData.length < 32768) return nil;
    const uint8_t *hdr = (const uint8_t *)sourceImageData.bytes;
    if (sourceImageData.length >= 12 && memcmp(hdr, "RIFF", 4) == 0 && memcmp(hdr + 8, "WEBP", 4) == 0) {
        return nil;
    }

    CGImageSourceRef imgSrc = CGImageSourceCreateWithData((__bridge CFDataRef)sourceImageData, NULL);
    if (!imgSrc) return nil;
    CGImageRef cgImg = CGImageSourceCreateImageAtIndex(imgSrc, 0, NULL);
    CFRelease(imgSrc);
    if (!cgImg) return nil;

    size_t w = CGImageGetWidth(cgImg);
    size_t h = CGImageGetHeight(cgImg);
    if (w == 0 || h == 0 || w > 16383 || h > 16383) {
        CGImageRelease(cgImg);
        return nil;
    }

    size_t stride = w * 4;
    std::vector<uint8_t> rgba(stride * h, 0);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba.data(), w, h, 8, stride, cs, kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(cs);
    if (!ctx) {
        CGImageRelease(cgImg);
        return nil;
    }
    // Unpremultiply or draw directly cleanly
    CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), cgImg);
    CGContextRelease(ctx);
    CGImageRelease(cgImg);

    uint8_t *webpPtr = nullptr;
    size_t webpSize = WebPEncodeRGBA(rgba.data(), (int)w, (int)h, (int)stride, quality, &webpPtr);
    if (webpSize == 0 || !webpPtr) {
        return nil;
    }

    NSData *result = nil;
    if (webpSize < (size_t)(sourceImageData.length * 0.88)) {
        result = [NSData dataWithBytes:webpPtr length:webpSize];
    }
    WebPFree(webpPtr);
    return result;
}

void FBConfigureIOSAudioSession(BOOL respectSilentSwitch) {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    AVAudioSessionCategory cat = respectSilentSwitch ? AVAudioSessionCategoryAmbient : AVAudioSessionCategoryPlayback;
    [session setCategory:cat error:nil];
    [session setActive:YES error:nil];
}

typedef int (*FBRenPyEngineEntryFn)(const char *engineRoot, const char *bootstrapPath, const char *gameBaseDir);

static const char kFBRetainedAppDelegateKey = 0;
static void (*g_origSetDelegateIMP)(id, SEL, id) = nullptr;
static std::atomic<int> g_iosSuspendAction{0};
static std::atomic<bool> g_iosSuspendedOnShelf{false};
static __weak UIWindow *g_capturedBookshelfWindow = nil;

NSString * const FBNotificationEngineDidSuspendToShelf = @"FBNotificationEngineDidSuspendToShelf";

static BOOL FBIsOverlayWindow(UIWindow *win) {
    if (!win) return NO;
    if (win.windowLevel != UIWindowLevelNormal) return YES;
    NSString *clsName = NSStringFromClass([win class]);
    return ([clsName rangeOfString:@"PassthroughTouchWindow" options:NSCaseInsensitiveSearch].location != NSNotFound);
}

static BOOL FBIsSDLWindow(UIWindow *win) {
    if (!win || FBIsOverlayWindow(win)) return NO;
    if (g_capturedBookshelfWindow != nil && win == g_capturedBookshelfWindow) {
        return NO;
    }
    NSString *clsName = NSStringFromClass([win class]);
    if ([clsName rangeOfString:@"SDL" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        return YES;
    }
    if (win.rootViewController != nil) {
        NSString *vcCls = NSStringFromClass([win.rootViewController class]);
        if ([vcCls rangeOfString:@"SDL" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
        if (win.rootViewController.view != nil) {
            NSString *rvCls = NSStringFromClass([win.rootViewController.view class]);
            if ([rvCls rangeOfString:@"SDL" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                return YES;
            }
            for (UIView *sub in win.rootViewController.view.subviews) {
                NSString *sCls = NSStringFromClass([sub class]);
                if ([sCls rangeOfString:@"SDL" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                    return YES;
                }
            }
        }
    }
    for (UIView *sub in win.subviews) {
        NSString *subCls = NSStringFromClass([sub class]);
        if ([subCls rangeOfString:@"SDL" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            return YES;
        }
    }
    // Fallback: if we already captured the SwiftUI Bookshelf window, any other normal-level UIWindow is SDL's window!
    if (g_capturedBookshelfWindow != nil && win != g_capturedBookshelfWindow) {
        return YES;
    }
    return NO;
}

static UIWindowScene * _Nullable FBActiveWindowScene(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (ws.activationState == UISceneActivationStateForegroundActive ||
                ws.activationState == UISceneActivationStateForegroundInactive) {
                return ws;
            }
        }
    }
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            return (UIWindowScene *)scene;
        }
    }
    return nil;
}

static void FBCaptureBookshelfWindowIfNeeded(void) {
    if (g_capturedBookshelfWindow != nil) return;
    UIWindowScene *scene = FBActiveWindowScene();
    if (!scene) return;
    for (UIWindow *win in scene.windows) {
        if (!FBIsOverlayWindow(win)) {
            NSString *vcCls = win.rootViewController ? NSStringFromClass([win.rootViewController class]) : @"";
            if ([vcCls rangeOfString:@"SDL" options:NSCaseInsensitiveSearch].location == NSNotFound) {
                g_capturedBookshelfWindow = win;
                break;
            }
        }
    }
}

static void fb_swizzled_setDelegate(id self, SEL _cmd, id newDelegate) {
    if (newDelegate) {
        objc_setAssociatedObject(self, &kFBRetainedAppDelegateKey, newDelegate, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (g_origSetDelegateIMP) {
        g_origSetDelegateIMP(self, _cmd, newDelegate);
    }
}

static void FBInstallSDLSceneAndDelegateGuards(void) {
    FBCaptureBookshelfWindowIfNeeded();
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 1. UIApplication.delegate is assign/unowned; retain SDLUIKitDelegate strongly when assigned!
        Method m = class_getInstanceMethod([UIApplication class], @selector(setDelegate:));
        if (m) {
            g_origSetDelegateIMP = (void (*)(id, SEL, id))method_setImplementation(m, (IMP)fb_swizzled_setDelegate);
        }

        // 2. Ensure SDL2/SDL3 windows always bind to the active UIWindowScene on SwiftUI apps,
        //    and hide the underlying SwiftUI bookshelf window while actively in game mode!
        auto attachSceneBlock = ^(NSNotification *note) {
            UIWindow *win = [note.object isKindOfClass:[UIWindow class]] ? (UIWindow *)note.object : nil;
            if (!win) return;

            if (win.windowScene == nil) {
                UIWindowScene *ws = FBActiveWindowScene();
                if (ws) {
                    win.windowScene = ws;
                }
            }

            if (FBIsSDLWindow(win) && win.windowScene != nil && !g_iosSuspendedOnShelf.load()) {
                win.alpha = 1.0;
                win.hidden = NO;
                win.userInteractionEnabled = YES;
                for (UIWindow *other in win.windowScene.windows) {
                    if (other != win && !FBIsSDLWindow(other) && !FBIsOverlayWindow(other)) {
                        other.userInteractionEnabled = NO;
                        other.hidden = YES;
                    }
                }
            }
        };
        [[NSNotificationCenter defaultCenter] addObserverForName:UIWindowDidBecomeVisibleNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:attachSceneBlock];
        [[NSNotificationCenter defaultCenter] addObserverForName:UIWindowDidBecomeKeyNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:attachSceneBlock];
    });
}

extern "C" __attribute__((visibility("default")))
void FBSwitchIOSWindowToBookshelf(void) {
    g_iosSuspendAction.store(0);
    g_iosSuspendedOnShelf.store(true);

    dispatch_block_t work = ^{
        UIWindowScene *scene = FBActiveWindowScene();
        if (scene) {
            UIWindow *shelfWin = g_capturedBookshelfWindow;
            for (UIWindow *win in scene.windows) {
                if (FBIsSDLWindow(win)) {
                    win.userInteractionEnabled = NO;
                    win.alpha = 0.0;
                    win.hidden = YES;
                } else if (!FBIsOverlayWindow(win) && shelfWin == nil) {
                    shelfWin = win;
                }
            }
            if (shelfWin) {
                shelfWin.alpha = 1.0;
                shelfWin.hidden = NO;
                shelfWin.userInteractionEnabled = YES;
                shelfWin.frame = scene.coordinateSpace.bounds;
                [shelfWin makeKeyAndVisible];
                [shelfWin setNeedsLayout];
                [shelfWin layoutIfNeeded];
                if (@available(iOS 16.0, *)) {
                    [shelfWin.rootViewController setNeedsUpdateOfSupportedInterfaceOrientations];
                }
            }
            if (@available(iOS 16.0, *)) {
                UIInterfaceOrientationMask mask = ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad)
                    ? UIInterfaceOrientationMaskAll
                    : UIInterfaceOrientationMaskAllButUpsideDown;
                UIWindowSceneGeometryPreferencesIOS *prefs = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:mask];
                [scene requestGeometryUpdateWithPreferences:prefs errorHandler:^(NSError * _Nonnull error) {}];
            }
            if (shelfWin) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.22 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (g_iosSuspendedOnShelf.load()) {
                        shelfWin.frame = scene.coordinateSpace.bounds;
                        [shelfWin setNeedsLayout];
                        [shelfWin layoutIfNeeded];
                    }
                });
            }
        }
        [[NSNotificationCenter defaultCenter] postNotificationName:FBNotificationEngineDidSuspendToShelf object:nil];
    };

    if ([NSThread isMainThread]) {
        work();
    } else {
        dispatch_sync(dispatch_get_main_queue(), work);
    }
}

extern "C" __attribute__((visibility("default")))
int FBWaitIOSSuspendedLoop(void) {
    while (g_iosSuspendAction.load() == 0) {
        @autoreleasepool {
            [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
                                  beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
        }
    }
    int action = g_iosSuspendAction.exchange(0);
    return action;
}

extern "C" __attribute__((visibility("default")))
void FBWakeSuspendedIOSGame(int action) {
    if (action == 1 || action == 2) {
        g_iosSuspendedOnShelf.store(false);
        UIWindowScene *scene = FBActiveWindowScene();
        if (scene) {
            if (@available(iOS 16.0, *)) {
                UIWindowSceneGeometryPreferencesIOS *prefs = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscape];
                [scene requestGeometryUpdateWithPreferences:prefs errorHandler:^(NSError * _Nonnull error) {}];
            }
            UIWindow *sdlWin = nil;
            for (UIWindow *win in scene.windows) {
                if (FBIsSDLWindow(win)) {
                    sdlWin = win;
                }
            }
            if (sdlWin) {
                sdlWin.alpha = 1.0;
                sdlWin.hidden = NO;
                sdlWin.userInteractionEnabled = YES;
                [sdlWin makeKeyAndVisible];
                if (@available(iOS 16.0, *)) {
                    [sdlWin.rootViewController setNeedsUpdateOfSupportedInterfaceOrientations];
                }
                for (UIWindow *other in scene.windows) {
                    if (other != sdlWin && !FBIsSDLWindow(other) && !FBIsOverlayWindow(other)) {
                        other.userInteractionEnabled = NO;
                        other.hidden = YES;
                    }
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.22 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (!g_iosSuspendedOnShelf.load() && sdlWin != nil) {
                        sdlWin.frame = scene.coordinateSpace.bounds;
                        [sdlWin setNeedsLayout];
                        [sdlWin layoutIfNeeded];
                    }
                });
            }
        }
    }
    g_iosSuspendAction.store(action);
    CFRunLoopWakeUp(CFRunLoopGetMain());
}

int FBLaunchIsolatedRenPyEngine(int engineMajorVersion,
                                NSString *engineResourcesRoot,
                                NSString *bootstrapPyPath,
                                NSString *gameBaseDir) {
    // Keep hard reference to MetalANGLE and exported suspend symbols!
    volatile void *keepMetalAngleSymbol = (void *)&glCreateShader;
    volatile void *keepSuspendSym1 = (void *)&FBSwitchIOSWindowToBookshelf;
    volatile void *keepSuspendSym2 = (void *)&FBWaitIOSSuspendedLoop;
    (void)keepMetalAngleSymbol;
    (void)keepSuspendSym1;
    (void)keepSuspendSym2;

    g_iosSuspendedOnShelf.store(false);
    g_iosSuspendAction.store(0);

    FBInstallSDLSceneAndDelegateGuards();

    NSString *frameworksDir = [[NSBundle mainBundle] privateFrameworksPath];
    NSString *anglePath = [frameworksDir stringByAppendingPathComponent:@"MetalANGLE.framework/MetalANGLE"];
    dlopen([anglePath fileSystemRepresentation], RTLD_NOW | RTLD_GLOBAL);

    NSString *fwName = (engineMajorVersion <= 7) ? @"RenPy7Engine" : @"RenPy8Engine";
    NSString *fwExecPath = [frameworksDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.framework/%@", fwName, fwName]];

    // IMPORTANT: Must use RTLD_GLOBAL so SDL_GL_GetProcAddress -> dlsym(RTLD_DEFAULT, "gl*") resolves MetalANGLE!
    void *handle = dlopen([fwExecPath fileSystemRepresentation], RTLD_NOW | RTLD_GLOBAL);
    if (!handle) {
        NSLog(@"[FileBox] dlopen failed for %@: %s", fwExecPath, dlerror());
        return -10;
    }

    FBRenPyEngineEntryFn entryFn = (FBRenPyEngineEntryFn)dlsym(handle, "filebox_renpy_engine_run");
    if (!entryFn) {
        NSLog(@"[FileBox] dlsym(filebox_renpy_engine_run) failed: %s", dlerror());
        return -11;
    }

    return entryFn([engineResourcesRoot fileSystemRepresentation],
                   [bootstrapPyPath fileSystemRepresentation],
                   [gameBaseDir fileSystemRepresentation]);
}
