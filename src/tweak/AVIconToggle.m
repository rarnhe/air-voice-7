#import <objc/runtime.h>
#import "AVHooks.h"
#include <stdio.h>
#include <string.h>
#include <AudioToolbox/AudioToolbox.h>
#include <notify.h>
#include <spawn.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>
extern char **environ;
static CFAbsoluteTime gLastToggleAt = 0;
BOOL ReadDiskState(void) {
    int fd = open(APP_STATE_FILE, O_RDONLY);
    if (fd < 0) return NO;
    char ch = 0;
    ssize_t n = read(fd, &ch, 1);
    close(fd);
    return (n == 1 && ch == '1');
}

#pragma mark - SpringBoard Headless Dual-State Icon & Lockscreen

BOOL IsTargetIcon(__unsafe_unretained id icon) {
    NSString *bid = nil;
    if ([icon respondsToSelector:@selector(applicationBundleID)]) bid = [icon applicationBundleID];
    else if ([icon respondsToSelector:@selector(leafIdentifier)]) bid = [icon leafIdentifier];
    return [bid isEqualToString:@APP_BUNDLE_ID];
}

NSString *AirVoicePortBadge(void) {
    return IsAirVoiceEnabled() ? [NSString stringWithFormat:@"%d", APP_DEFAULT_PORT] : nil;
}

static void SyncApplicationBadge(id icon) {
    SEL application = NSSelectorFromString(@"application");
    Method getter = class_getInstanceMethod([icon class], application);
    char type[64] = {0};
    if (!getter || method_getNumberOfArguments(getter) != 2) return;
    method_getReturnType(getter, type, sizeof(type));
    if (type[0] != '@') return;
    id app = ((id (*)(id, SEL))[icon methodForSelector:application])(icon, application);
    if (!app) return;

    SEL setBadge = NSSelectorFromString(@"setBadge:");
    Method setter = class_getInstanceMethod([app class], setBadge);
    if (!setter || method_getNumberOfArguments(setter) != 3) return;
    method_getReturnType(setter, type, sizeof(type));
    if (type[0] != 'v') return;
    method_getArgumentType(setter, 2, type, sizeof(type));
    if (type[0] != '@') return;
    NSString *value = AirVoicePortBadge();
    ((void (*)(id, SEL, id))[app methodForSelector:setBadge])(app, setBadge, value);
}

void RefreshSpringBoardIcon(void) {
    id ctrl = [NSClassFromString(@"SBIconController") sharedInstance];
    id model = [ctrl respondsToSelector:@selector(model)] ? [ctrl model] : nil;
    id icon = [model respondsToSelector:@selector(expectedIconForDisplayIdentifier:)]
        ? [model expectedIconForDisplayIdentifier:@APP_BUNDLE_ID]
        : nil;
    if (!IsTargetIcon(icon)) return;
    SyncApplicationBadge(icon);
    SEL changed = NSSelectorFromString(@"noteBadgeDidChange");
    if ([icon respondsToSelector:changed])
        ((void (*)(id, SEL))[icon methodForSelector:changed])(icon, changed);
    if ([icon respondsToSelector:@selector(reloadIconImagePurgingImageCache:)]) {
        [icon reloadIconImagePurgingImageCache:YES];
    }
}

void ToggleInPlace(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gLastToggleAt < 0.25) return;
    gLastToggleAt = now;

    uint64_t nextState = IsAirVoiceEnabled() ? 0 : 1;
    mkdir(APP_RUNTIME_DIR, 0755);
    int sfd = open(APP_STATE_FILE, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (sfd >= 0) {
        char ch = nextState ? '1' : '0';
        (void)write(sfd, &ch, 1);
        close(sfd);
    }

    SyncNotifyStates(nextState);
    notify_post(APP_NOTIFY_STATE);
    notify_post(nextState ? APP_NOTIFY_START : APP_NOTIFY_STOP);
    notify_post(APP_NOTIFY_TOGGLE);

    AudioServicesPlaySystemSound(nextState ? 1104 : 1105);
    RefreshSpringBoardIcon();

    // Headless: NEVER launch AirVoice7 UI or open Safari!
    dispatch_async(AirVoiceNetQueue(), ^{
        if (!nextState) {
            SendLoopbackPost("/cancel", 600, NO, nil);
            return;
        }
        int fd = ConnectLoopback(60, NULL);
        if (fd >= 0) { close(fd); return; }
        const char *bin = (access(APP_DAEMON_BIN_PATH, X_OK) == 0) ? APP_DAEMON_BIN_PATH : APP_FALLBACK_DAEMON_BIN_PATH;
        if (access(bin, X_OK) == 0) {
            pid_t pid = 0;
            char *argv[] = { (char *)bin, NULL };
            posix_spawn(&pid, bin, NULL, NULL, argv, environ);
        }
    });
}
