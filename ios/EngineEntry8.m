#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <stdlib.h>
#include <stdbool.h>
#include <string.h>

extern int renpython_main(int argc, char **argv);
extern void SDL_SetMainReady(void);
extern void SDL_SetiOSEventPump(bool enabled);

__attribute__((visibility("default")))
int filebox_renpy_engine_run(const char *engineRoot, const char *bootstrapPath, const char *gameBaseDir) {
    NSString *progPath = @"/python";
    if (engineRoot) {
        NSString *rootStr = [NSString stringWithUTF8String:engineRoot];
        NSString *baseStr = [rootStr stringByAppendingPathComponent:@"base"];
        progPath = [rootStr stringByAppendingPathComponent:@"python"];
        setenv("PYTHONHOME", [baseStr fileSystemRepresentation], 1);
        setenv("RENPY_IOS", "1", 1);
    }

    static id g_retainedSDLDelegate = nil;
    Class sdlDelegateCls = NSClassFromString(@"SDLUIKitDelegate");
    if (sdlDelegateCls) {
        g_retainedSDLDelegate = [[sdlDelegateCls alloc] init];
        [UIApplication sharedApplication].delegate = g_retainedSDLDelegate;
    }

    SDL_SetMainReady();
    SDL_SetiOSEventPump(true);

    char *progCStr = strdup([progPath fileSystemRepresentation]);
    char *argv[5];
    argv[0] = progCStr;
    argv[1] = (char *)"-O";
    argv[2] = (char *)bootstrapPath;
    argv[3] = (char *)gameBaseDir;
    argv[4] = NULL;

    int rc = renpython_main(4, argv);
    SDL_SetiOSEventPump(false);
    free(progCStr);
    return rc;
}
