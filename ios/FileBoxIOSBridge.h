#ifndef FileBoxIOSBridge_h
#define FileBoxIOSBridge_h

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

typedef void (^FBUnrarProgressBlock)(double progress);

/// Runs full 7-Zip 24.09 in-process (supports .7z, .7z.001, .zip, .z01, AES-256, -mcp=936/932/950, magic bytes).
int FBRun7zzInProcess(NSArray<NSString *> *arguments, NSString * _Nullable captureLogPath);
void FBCancel7zzInProcess(void);

/// Probes a RAR4/RAR5 archive (single or .part1.rar / .r00 split) in-process.
/// Returns: 0 = OK, 401 = Needs/Wrong Password, -1 = Other Error.
int FBProbeRarInProcess(NSString *archivePath, NSString * _Nullable password, int64_t * _Nullable outUncompressedBytes);

/// Extracts a RAR4/RAR5 archive (single or split) in-process with live byte progress callback.
/// Returns: 0 = OK, 401 = Wrong Password, -999 = Cancelled, other = Error.
int FBExtractRarInProcess(NSString *archivePath,
                          NSString *destDir,
                          NSString * _Nullable password,
                          int64_t totalExpectedBytes,
                          FBUnrarProgressBlock _Nullable progressBlock);
void FBCancelUnrarInProcess(void);

/// Hardware ImageIO + native libwebp visual-lossless image encoder (returns nil if WebP isn't smaller).
NSData * _Nullable FBEncodeImageDataToWebP(NSData *sourceImageData, float quality);

/// Configures iOS AVAudioSession to respect Silent Switch (Ambient) or Force Playback.
void FBConfigureIOSAudioSession(BOOL respectSilentSwitch);

/// Dynamically loads ONLY the chosen isolated engine framework (RenPy7Engine or RenPy8Engine)
/// and starts the SDL / Ren'Py loop inside the current iOS UIApplication!
int FBLaunchIsolatedRenPyEngine(int engineMajorVersion,
                                NSString *engineResourcesRoot,
                                NSString *bootstrapPyPath,
                                NSString *gameBaseDir);

/// Posted on the main thread when the embedded Ren'Py engine saves a live snapshot and suspends back to the Bookshelf.
extern NSString * const FBNotificationEngineDidSuspendToShelf;

/// Hides SDL's game UIWindow, restores the SwiftUI Bookshelf UIWindow, and unlocks portrait/landscape rotation.
void FBSwitchIOSWindowToBookshelf(void);

/// Spins NSRunLoop.mainRunLoop on the main thread at 0% GPU/CPU until FBWakeSuspendedIOSGame is called.
/// Returns: 1 = instant resume same game, 2 = utter_restart / hot-switch game, 3 = clean quit.
int FBWaitIOSSuspendedLoop(void);

/// Restores SDL's game UIWindow (for action 1 or 2) and wakes FBWaitIOSSuspendedLoop immediately.
void FBWakeSuspendedIOSGame(int action);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END

#endif
