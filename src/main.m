#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#include <spawn.h>
#include <signal.h>
#include <unistd.h>
#include <errno.h>
#import "AVConstants.h"
#import "AVIPC.h"
#import "AppRuntime.h"

extern char **environ;

static BOOL IsDaemonAlive(void) {
    NSString *raw = [NSString stringWithContentsOfFile:@APP_PID_FILE
                                              encoding:NSUTF8StringEncoding
                                                 error:nil];
    int pid = raw ? [raw intValue] : 0;
    return (pid > 1) && (kill((pid_t)pid, 0) == 0 || errno == EPERM);
}

static void EnsureDaemonRunning(void) {
    if (AppProbeLoopbackPort(APP_DEFAULT_PORT, 60) || IsDaemonAlive()) {
        return;
    }
    const char *candidates[2] = { APP_DAEMON_BIN_PATH, APP_FALLBACK_DAEMON_BIN_PATH };
    for (int i = 0; i < 2; i++) {
        if (access(candidates[i], X_OK) != 0) continue;
        pid_t pid = 0;
        char *argv[] = { (char *)candidates[i], NULL };
        if (posix_spawn(&pid, candidates[i], NULL, NULL, argv, environ) == 0) {
            return;
        }
    }
}

@interface AirVoiceHeadlessDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation AirVoiceHeadlessDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)launchOptions;
    // Headless zero-UI fallback trigger: NEVER create or display a UIWindow, NEVER open Safari URL.
    // When SpringBoard tweak intercepts icon tap, this process is not even launched; if launched directly
    // (e.g. standalone IPA or tweak disabled), flip persisted state, post Darwin notifications to switch
    // dual-state icon and start/stop airvoice7d, then immediately suspend & exit silently.
    BOOL currentOn = AppReadPersistedToggleState(@APP_STATE_FILE, APP_NOTIFY_STATE, APP_NOTIFY_TOGGLE);
    uint64_t nextState = currentOn ? 0 : 1;

    AppWritePersistedToggleState(@APP_RUNTIME_DIR, @APP_STATE_FILE, nextState);
    AppNotifyWriteAndPost(APP_NOTIFY_STATE, nextState);
    AppNotifyWriteAndPost(APP_NOTIFY_TOGGLE, nextState);
    notify_post(nextState != 0 ? APP_NOTIFY_START : APP_NOTIFY_STOP);

    application.applicationIconBadgeNumber = nextState ? APP_DEFAULT_PORT : 0;
    AudioServicesPlaySystemSound(nextState != 0 ? 1104 : 1105);
    AppAppendLog(@APP_LOG_FILE, @"App", nextState ? @"Headless IPA toggled ON" : @"Headless IPA toggled OFF");

    if (nextState != 0) {
        EnsureDaemonRunning();
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        AppInvokeVoid0(application, @"suspend");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            exit(0);
        });
    });

    return YES;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AirVoiceHeadlessDelegate class]));
    }
}
