#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <objc/runtime.h>
#include <AudioToolbox/AudioToolbox.h>
#include <substrate.h>
#include <notify.h>
#include <dlfcn.h>
#include <math.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>
#import "AVHooks.h"
#define AIRVOICE_LOCKSTATE_NOTIFY "com.apple.springboard.lockstate"
#ifndef APP_NOTIFY_SIRI_ENDPOINT
#define APP_NOTIFY_SIRI_ENDPOINT "com.local.airvoice7.siri.endpoint"
#endif

static int gToggleToken = NOTIFY_TOKEN_INVALID;
static int gStateSyncToken = NOTIFY_TOKEN_INVALID;
static int gTweakActiveToken = NOTIFY_TOKEN_INVALID;
static int gStateWatchToken = NOTIFY_TOKEN_INVALID;
static int gLockWatchToken = NOTIFY_TOKEN_INVALID;
static int gSiriEndpointToken = NOTIFY_TOKEN_INVALID;
static BOOL gIsSpringBoard = NO;
static BOOL gIsSiriProcess = NO;

static BOOL gCanStop, gCanCancel;
static int gLevelToken = NOTIFY_TOKEN_INVALID;

static id (*originalBadge)(id, SEL);
static id AirVoiceBadge(__unsafe_unretained id icon, SEL selector) {
    if (IsTargetIcon(icon)) return AirVoicePortBadge();
    return originalBadge ? originalBadge(icon, selector) : nil;
}

// SpringBoard original IMPs
static UIImage *(*orig_SBApplicationIcon_generateIconImage)(id, SEL, int) = NULL;
static void (*orig_SBIconController_iconTapped)(id, SEL, id) = NULL;

// UIDictationController & UIKeyboardImpl original IMPs
static BOOL (*orig_UIDictationController_supportsInputMode_error)(id, SEL, id, NSError * __autoreleasing *) = NULL;

#pragma mark - Helpers & State Sync

static dispatch_queue_t gNetQueue;
dispatch_queue_t AirVoiceNetQueue(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gNetQueue = dispatch_queue_create("com.local.airvoice7.tweak.net", DISPATCH_QUEUE_SERIAL);
    });
    return gNetQueue;
}

__attribute__((noinline))
void SyncNotifyStates(uint64_t val) {
    if (gToggleToken != NOTIFY_TOKEN_INVALID) notify_set_state(gToggleToken, val);
    if (gStateSyncToken != NOTIFY_TOKEN_INVALID) notify_set_state(gStateSyncToken, val);
}

__attribute__((noinline))
BOOL IsAirVoiceEnabled(void) {
    uint64_t s = 0;
    if (gStateSyncToken != NOTIFY_TOKEN_INVALID && notify_get_state(gStateSyncToken, &s) == NOTIFY_STATUS_OK) return s != 0;
    if (gToggleToken != NOTIFY_TOKEN_INVALID && notify_get_state(gToggleToken, &s) == NOTIFY_STATUS_OK) return s != 0;
    return NO;
}

__attribute__((noinline))
static float ReadLevel(unsigned tag) {
    uint64_t levels = 0;
    notify_get_state(gLevelToken, &levels);
    float amplitude = (float)((tag == 4 ? levels >> 16 : levels) & 65535) / 32768.f;
    float db = amplitude > 0 ? 20.f * log10f(amplitude) : -96.f;
    return tag == 5 ? fmaxf(0.f, 1.f + db / 60.f) : db;
}

static void CountHook(__unsafe_unretained id obj, SEL sel);

static UIImage *hook_SBApplicationIcon_generateIconImage(__unsafe_unretained id self, SEL _cmd, int format) {
    CountHook(self, _cmd);
    UIImage *origImg = orig_SBApplicationIcon_generateIconImage(self, _cmd, format);
    if (origImg && IsTargetIcon(self) && IsAirVoiceEnabled()) {
        NSString *imgPath = (origImg.scale >= 2.0)
            ? @APP_BUNDLE_PATH "/Icon-On-76@2x.png"
            : @APP_BUNDLE_PATH "/Icon-On-76.png";
        UIImage *onImg = [UIImage imageWithContentsOfFile:imgPath];
        if (onImg) {
            CGRect rect = (CGRect){ {0.0, 0.0}, origImg.size };
            UIGraphicsBeginImageContextWithOptions(rect.size, NO, origImg.scale);
            [origImg drawInRect:rect];
            [onImg drawInRect:rect blendMode:kCGBlendModeSourceIn alpha:1.0];
            UIImage *masked = UIGraphicsGetImageFromCurrentImageContext();
            UIGraphicsEndImageContext();
            if (masked) return masked;
        }
    }
    return origImg;
}

static void hook_SBIconController_iconTapped(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id iconView) {
    CountHook(self, _cmd);
    BOOL editing = [self respondsToSelector:@selector(isEditing)] ? [self isEditing] : NO;
    id icon = [iconView respondsToSelector:@selector(icon)] ? [iconView icon] : nil;
    if (!editing && IsTargetIcon(icon)) {
        if ([iconView respondsToSelector:@selector(setHighlighted:)]) [iconView setHighlighted:NO];
        ToggleInPlace();
        return;
    }
    orig_SBIconController_iconTapped(self, _cmd, iconView);
}

#pragma mark - Unified Table-Driven Safe Hook Installation (Strict Exact-Arity)

typedef struct {
    char selName[56];
    IMP hook;
    IMP *orig;
    uint8_t tag;
} AirVoiceHookSpec;

typedef struct {
    SEL sel;
    Class target;
    unsigned calls;
    IMP orig;
    uint8_t tag;
} AirVoiceDynSlot;

static AirVoiceDynSlot gDynSlots[64];
static size_t gDynSlotCount = 0;

__attribute__((noinline))
static AirVoiceDynSlot *FindDynSlotForTarget(Class cls, SEL sel, uint8_t minTag, uint8_t maxTag) {
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        for (size_t i = 0; i < gDynSlotCount; i++) {
            if (gDynSlots[i].sel == sel && gDynSlots[i].target == c &&
                gDynSlots[i].tag >= minTag && gDynSlots[i].tag <= maxTag) {
                return &gDynSlots[i];
            }
        }
    }
    return NULL;
}

__attribute__((noinline))
static AirVoiceDynSlot *FindDynSlot(__unsafe_unretained id self, SEL sel, uint8_t minTag, uint8_t maxTag) {
    return FindDynSlotForTarget(object_getClass(self), sel, minTag, maxTag);
}

__attribute__((noinline))
static void CountHook(__unsafe_unretained id obj, SEL sel) {
    for (Class c = object_getClass(obj); c; c = class_getSuperclass(c)) {
        for (size_t i = 0; i < gDynSlotCount; ++i) {
            AirVoiceDynSlot *slot = &gDynSlots[i];
            if (slot->sel != sel || slot->target != c) continue;
            unsigned n = __sync_add_and_fetch(&slot->calls, 1);
            // Rate limit high-frequency UIKit probes, retain exact counters.
            if (slot->tag >= 6 || !(n & (n - 1)))
                NSLog(@"[AVT] hit %s %s #%u", object_getClassName(obj), sel_getName(sel), n);
            return;
        }
    }
}

static BOOL hook_Bool0(__unsafe_unretained id self, SEL _cmd) {
    CountHook(self, _cmd);
    uint8_t clsTag = class_isMetaClass(object_getClass(self)) ? 1 : 0;
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, clsTag, clsTag ? 1 : 2);
    if (IsAirVoiceEnabled()) return (slot && slot->tag == 2) ? NO : YES;
    return (slot && slot->orig) ? ((BOOL (*)(id, SEL))slot->orig)(self, _cmd) : NO;
}

static BOOL hook_Bool1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id arg) {
    CountHook(self, _cmd);
    if (IsAirVoiceEnabled()) return YES;
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 1, 1);
    return (slot && slot->orig) ? ((BOOL (*)(id, SEL, id))slot->orig)(self, _cmd, arg) : NO;
}

static float hook_AudioLevel0(__unsafe_unretained id self, SEL _cmd) {
    CountHook(self, _cmd);
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 3, 14);
    BOOL isSiri = (slot && slot->tag >= 13);
    if (isSiri ? IsSiriRecordingActive() : IsRecordingActive()) {
        return ReadLevel(isSiri ? (unsigned)(slot->tag - 10) : (slot ? slot->tag : 5));
    }
    return (slot && slot->orig) ? ((float (*)(id, SEL))slot->orig)(self, _cmd) : 0.0f;
}

static float hook_AudioLevel1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id view) {
    CountHook(self, _cmd);
    if (IsRecordingActive()) return ReadLevel(5);
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 5, 5);
    return (slot && slot->orig) ? ((float (*)(id, SEL, id))slot->orig)(self, _cmd, view) : 0.0f;
}

static void hook_AFVoid0(__unsafe_unretained id self, SEL _cmd) {
    CountHook(self, _cmd);
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 6, 8);
    if (!(slot && AVHandleControl(self, slot->tag)) && slot && slot->orig)
        ((void (*)(id, SEL))slot->orig)(self, _cmd);
}

static void hook_AFVoid1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id arg) {
    CountHook(self, _cmd);
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 6, 7);
    if (!(slot && AVHandleControl(self, slot->tag)) && slot && slot->orig)
        ((void (*)(id, SEL, id))slot->orig)(self, _cmd, arg);
}

static void hook_AFStart2(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id a, __unsafe_unretained id b) {
    CountHook(self, _cmd);
    if (!HandleAFStartSpeech(self, gCanStop && gCanCancel)) {
        AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 9, 9);
        if (slot && slot->orig) ((void (*)(id, SEL, id, id))slot->orig)(self, _cmd, a, b);
        return;
    }
}

static void hook_AFStart3(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id a, __unsafe_unretained id b, __unsafe_unretained id c) {
    CountHook(self, _cmd);
    if (!HandleAFStartSpeech(self, gCanStop && gCanCancel)) {
        AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 9, 9);
        if (slot && slot->orig) ((void (*)(id, SEL, id, id, id))slot->orig)(self, _cmd, a, b, c);
        return;
    }
}

static void hook_AFSiriStart1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id arg) {
    CountHook(self, _cmd);
    if (!IsAirVoiceEnabled()) {
        AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 15, 15);
        if (slot && slot->orig) ((void (*)(id, SEL, id))slot->orig)(self, _cmd, arg);
        return;
    }
    HandleAFSiriStartSpeech(self);
}

static void hook_AFSiriVoid0(__unsafe_unretained id self, SEL _cmd) {
    CountHook(self, _cmd);
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 16, 19);
    uint8_t tag = slot ? slot->tag : 0;
    if (tag == 19) {
        HandleAFSiriCancelOrReset(self);
        if (slot && slot->orig) ((void (*)(id, SEL))slot->orig)(self, _cmd);
        return;
    }
    if (IsAirVoiceEnabled() || IsSiriSessionActive()) {
        if (tag == 17) HandleAFSiriStopSpeech(self);
        else if (tag == 18) HandleAFSiriCancelOrReset(self);
        return;
    }
    if (slot && slot->orig) ((void (*)(id, SEL))slot->orig)(self, _cmd);
}

static void hook_AFSiriVoid1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id arg) {
    CountHook(self, _cmd);
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 17, 17);
    if (IsAirVoiceEnabled() || IsSiriSessionActive()) {
        HandleAFSiriStopSpeech(self);
        return;
    }
    if (slot && slot->orig) ((void (*)(id, SEL, id))slot->orig)(self, _cmd, arg);
}

static void InstallAssistantServicesHooks(void);

static void hook_DictEntryVoid(__unsafe_unretained id self, SEL _cmd) {
    CountHook(self, _cmd);
    InstallAssistantServicesHooks();
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 10, 10);
    if (slot && slot->orig) ((void (*)(id, SEL))slot->orig)(self, _cmd);
}

static void hook_DictEntry1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id arg) {
    CountHook(self, _cmd);
    InstallAssistantServicesHooks();
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 10, 10);
    if (slot && slot->orig) ((void (*)(id, SEL, id))slot->orig)(self, _cmd, arg);
}

static void hook_SiriEntryVoid0(__unsafe_unretained id self, SEL _cmd) {
    CountHook(self, _cmd);
    InstallAssistantServicesHooks();
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 12, 12);
    if (slot && slot->orig) ((void (*)(id, SEL))slot->orig)(self, _cmd);
}

static void hook_SiriEntryObj1(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id arg) {
    CountHook(self, _cmd);
    InstallAssistantServicesHooks();
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 12, 12);
    if (slot && slot->orig) ((void (*)(id, SEL, id))slot->orig)(self, _cmd, arg);
}

static void hook_SiriButtonUp1(__unsafe_unretained id self, SEL _cmd, NSInteger source) {
    CountHook(self, _cmd);
    InstallAssistantServicesHooks();
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 12, 12);
    if (slot && slot->orig) ((void (*)(id, SEL, NSInteger))slot->orig)(self, _cmd, source);
}

static BOOL hook_SiriButtonDown2(__unsafe_unretained id self, SEL _cmd, NSInteger source, NSInteger event) {
    CountHook(self, _cmd);
    InstallAssistantServicesHooks();
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 12, 12);
    return (slot && slot->orig) ? ((BOOL (*)(id, SEL, NSInteger, NSInteger))slot->orig)(self, _cmd, source, event) : NO;
}

static void hook_SBLaunch1(__unsafe_unretained id self, SEL _cmd, int loc) {
    CountHook(self, _cmd);
    if (IsTargetIcon(self)) { ToggleInPlace(); return; }
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 11, 11);
    if (slot && slot->orig) ((void (*)(id, SEL, int))slot->orig)(self, _cmd, loc);
}

static void hook_SBLaunch2(__unsafe_unretained id self, SEL _cmd, int loc, __unsafe_unretained id ctx) {
    CountHook(self, _cmd);
    if (IsTargetIcon(self)) { ToggleInPlace(); return; }
    AirVoiceDynSlot *slot = FindDynSlot(self, _cmd, 11, 11);
    if (slot && slot->orig) ((void (*)(id, SEL, int, id))slot->orig)(self, _cmd, loc, ctx);
}

__attribute__((noinline))
static void ApplyHooks(Class cls, const AirVoiceHookSpec *specs, size_t count) {
    if (!cls) return;
    for (size_t i = 0; i < count; i++) {
        const AirVoiceHookSpec *spec = &specs[i];
        SEL sel = sel_registerName(spec->selName);
        Class target = spec->tag == 1 ? object_getClass(cls) : cls;
        Method method = target ? class_getInstanceMethod(target, sel) : NULL;
        const char *types = method ? method_getTypeEncoding(method) : NULL;
        if (method && method_getImplementation(method) == spec->hook) continue;
        if (FindDynSlotForTarget(target, sel, spec->tag, spec->tag)) continue;
        BOOL valid = method && types;
        if (valid && spec->hook == (IMP)AirVoiceBadge)
            valid = types[0] == '@' && method_getNumberOfArguments(method) == 2;
        if (valid && ((spec->tag >= 6 && spec->tag <= 10) || (spec->tag >= 15 && spec->tag <= 19))) {
            valid = types[0] == 'v';
            for (unsigned k = 2; k < method_getNumberOfArguments(method); ++k) {
                char type[8] = {0};
                method_getArgumentType(method, k, type, sizeof(type));
                if (type[0] != '@') valid = NO;
            }
        }
        if (valid && ((spec->tag >= 3 && spec->tag <= 5) || spec->tag == 13 || spec->tag == 14))
            valid = types[0] == 'f';
        if (!valid) {
            NSLog(@"[AVT] skip %s %s %s", class_getName(cls), spec->selName, types ?: "missing");
            continue;
        }
        if (gDynSlotCount >= sizeof(gDynSlots) / sizeof(*gDynSlots)) {
            NSLog(@"[AVT] ovf:%s", spec->selName);
            continue;
        }
        AirVoiceDynSlot *slot = &gDynSlots[gDynSlotCount];
        slot->target = target;
        slot->sel = sel;
        slot->tag = spec->tag;
        IMP *orig = spec->orig ?: &slot->orig;
        MSHookMessageEx(target, sel, spec->hook, orig);
        BOOL ok = *orig && class_getMethodImplementation(target, sel) == spec->hook;
        if (ok) {
            gDynSlotCount++;
            if (spec->tag == 7) gCanStop = YES;
            if (spec->tag == 8) gCanCancel = YES;
        }
        NSLog(@"[AVT] hook %s %s %s ok=%d", class_getName(cls), spec->selName, types, ok);
    }
}

static const AirVoiceHookSpec kAFPrefHooks[] = {
    { "dictationIsEnabled", (IMP)hook_Bool0, NULL, 0 },
    { "assistantIsEnabled", (IMP)hook_Bool0, NULL, 0 }
};

static const AirVoiceHookSpec kAFConnHooks[] = {
    { "startDictationWithLanguageCode:options:", (IMP)hook_AFStart2, NULL, 9 },
    { "startDictationWithLanguageCode:options:speechOptions:", (IMP)hook_AFStart3, NULL, 9 },
    { "startDictationWithSpeechFileAtURL:options:forLanguage:", (IMP)hook_AFStart3, NULL, 9 },
    { "stopSpeech", (IMP)hook_AFVoid0, NULL, 7 },
    { "stopSpeechWithOptions:", (IMP)hook_AFVoid1, NULL, 7 },
    { "cancelSpeech", (IMP)hook_AFVoid0, NULL, 8 },
    { "dictationIsEnabled", (IMP)hook_Bool0, NULL, 1 },
    { "dictationIsSupportedForLanguageCode:", (IMP)hook_Bool1, NULL, 1 },
    { "averagePower", (IMP)hook_AudioLevel0, NULL, 3 },
    { "peakPower", (IMP)hook_AudioLevel0, NULL, 4 },
    { "preheat", (IMP)hook_AFVoid0, NULL, 6 },
    { "preheatWithRecordDeviceIdentifier:", (IMP)hook_AFVoid1, NULL, 6 }
};

static const AirVoiceHookSpec kAFSiriConnHooks[] = {
    { "startSpeechRequestWithOptions:", (IMP)hook_AFSiriStart1, NULL, 15 },
    { "startSpeechRequestWithSpeechFileAtURL:", (IMP)hook_AFSiriStart1, NULL, 15 },
    { "stopSpeech", (IMP)hook_AFSiriVoid0, NULL, 17 },
    { "stopSpeechWithOptions:", (IMP)hook_AFSiriVoid1, NULL, 17 },
    { "cancelRequest", (IMP)hook_AFSiriVoid0, NULL, 18 },
    { "endSession", (IMP)hook_AFSiriVoid0, NULL, 19 },
    { "clearContext", (IMP)hook_AFSiriVoid0, NULL, 19 },
    { "assistantIsSupported", (IMP)hook_Bool0, NULL, 1 },
    { "isAvailable", (IMP)hook_Bool0, NULL, 1 },
    { "isReadyForLanguageCode:", (IMP)hook_Bool1, NULL, 1 },
    { "averagePower", (IMP)hook_AudioLevel0, NULL, 13 },
    { "peakPower", (IMP)hook_AudioLevel0, NULL, 14 },
    { "preheat", (IMP)hook_AFSiriVoid0, NULL, 16 }
};

static const AirVoiceHookSpec kSBAssistantHooks[] = {
    { "activate", (IMP)hook_SiriEntryVoid0, NULL, 12 },
    { "activateIgnoringTouches", (IMP)hook_SiriEntryVoid0, NULL, 12 },
    { "handleSiriButtonDownEventFromSource:activationEvent:", (IMP)hook_SiriButtonDown2, NULL, 12 },
    { "handleSiriButtonUpEventFromSource:", (IMP)hook_SiriButtonUp1, NULL, 12 },
    { "_loadPlugin", (IMP)hook_SiriEntryVoid0, NULL, 12 }
};

static const AirVoiceHookSpec kAFUISiriSessionHooks[] = {
    { "startRequestWithOptions:", (IMP)hook_SiriEntryObj1, NULL, 12 },
    { "cancelSpeechRequest", (IMP)hook_SiriEntryVoid0, NULL, 12 },
    { "end", (IMP)hook_SiriEntryVoid0, NULL, 12 }
};

__attribute__((noinline))
static void InstallAssistantServicesHooks(void) {
    static BOOL busy;
    if (busy || ![NSThread isMainThread]) return;
    busy = YES;
    Class cls = NSClassFromString(@"AFDictationConnection");
    Class siriCls = NSClassFromString(@"AFConnection");
    if (!cls || !siriCls) {
        static void *framework;
        if (!framework) framework = dlopen("/System/Library/PrivateFrameworks/AssistantServices.framework/AssistantServices", RTLD_LAZY);
        if (!framework) NSLog(@"[AVT] dlopen %s", dlerror());
        cls = NSClassFromString(@"AFDictationConnection");
        siriCls = NSClassFromString(@"AFConnection");
    }
    ApplyHooks(NSClassFromString(@"AFPreferences"), kAFPrefHooks, sizeof(kAFPrefHooks) / sizeof(*kAFPrefHooks));
    ApplyHooks(cls, kAFConnHooks, sizeof(kAFConnHooks) / sizeof(*kAFConnHooks));
    if (gIsSiriProcess) {
        ApplyHooks(siriCls, kAFSiriConnHooks, sizeof(kAFSiriConnHooks) / sizeof(*kAFSiriConnHooks));
        Class siriSessionCls = NSClassFromString(@"AFUISiriSession");
        if (siriSessionCls) {
            ApplyHooks(siriSessionCls, kAFUISiriSessionHooks, sizeof(kAFUISiriSessionHooks) / sizeof(*kAFUISiriSessionHooks));
        }
    }
    busy = NO;
}

#pragma mark - UIDictationController & UIKeyboardImpl Hooks (Pass-through UI)

static BOOL hook_UIDictationController_supportsInputMode_error(__unsafe_unretained id self, SEL _cmd, __unsafe_unretained id mode, NSError * __autoreleasing *err) {
    CountHook(self, _cmd);
    if (IsAirVoiceEnabled()) { if (err) *err = nil; return YES; }
    return orig_UIDictationController_supportsInputMode_error ? orig_UIDictationController_supportsInputMode_error(self, _cmd, mode, err) : NO;
}
static const AirVoiceHookSpec kDictHooks[] = {
    { "isEnabled", (IMP)hook_Bool0, NULL, 1 },
    { "dictationIsFunctional", (IMP)hook_Bool0, NULL, 1 },
    { "fetchCurrentInputModeSupportsDictation", (IMP)hook_Bool0, NULL, 1 },
    { "dictationEnabled", (IMP)hook_Bool0, NULL, 0 },
    { "disabledDueToTelephonyActivity", (IMP)hook_Bool0, NULL, 2 },
    { "audioLevelForFlamesView", (IMP)hook_AudioLevel0, NULL, 5 },
    { "audioLevelForFlamesView:", (IMP)hook_AudioLevel1, NULL, 5 },
    { "startDictation", (IMP)hook_DictEntryVoid, NULL, 10 },
    { "switchToDictationInputMode", (IMP)hook_DictEntryVoid, NULL, 10 },
    { "switchToDictationInputModeWithTouch:", (IMP)hook_DictEntry1, NULL, 10 },
    { "supportsInputMode:error:", (IMP)hook_UIDictationController_supportsInputMode_error, (IMP *)&orig_UIDictationController_supportsInputMode_error, 0 },
};

static const AirVoiceHookSpec kKbdHooks[] = {
    { "shouldShowDictationKey", (IMP)hook_Bool0, NULL, 0 },
};

static const AirVoiceHookSpec kAppIconHooks[] = {
    { "badgeNumberOrString", (IMP)AirVoiceBadge, (IMP *)&originalBadge, 0 },
    { "launchFromLocation:", (IMP)hook_SBLaunch1, NULL, 11 },
    { "launchFromLocation:context:", (IMP)hook_SBLaunch2, NULL, 11 },
    { "generateIconImage:", (IMP)hook_SBApplicationIcon_generateIconImage, (IMP *)&orig_SBApplicationIcon_generateIconImage, 0 }
};

static const AirVoiceHookSpec kIconCtrlHooks[] = {
    { "iconTapped:", (IMP)hook_SBIconController_iconTapped, (IMP *)&orig_SBIconController_iconTapped, 0 }
};

static void OnAppResignActiveCF(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *obj, CFDictionaryRef info) {
    (void)center; (void)observer; (void)name; (void)obj; (void)info;
    CancelBackgroundRecordingOnly();
}

__attribute__((constructor))
static void AirVoiceTweakInit(void) {
    @autoreleasepool {
        NSString *bundleId = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
        gIsSpringBoard = [bundleId isEqualToString:@"com.apple.springboard"];
        gIsSiriProcess = gIsSpringBoard ||
            [bundleId isEqualToString:@"com.apple.SiriViewService"] ||
            [[bundleId lowercaseString] hasPrefix:@"com.apple.siri"];

        notify_register_check(APP_NOTIFY_LEVEL, &gLevelToken);
        notify_register_check(APP_NOTIFY_TOGGLE, &gToggleToken);
        notify_register_check(APP_NOTIFY_STATE, &gStateSyncToken);

        if (gIsSpringBoard) {
            if (notify_register_check(APP_NOTIFY_TWEAK, &gTweakActiveToken) == NOTIFY_STATUS_OK) {
                notify_set_state(gTweakActiveToken, 1);
                notify_post(APP_NOTIFY_TWEAK);
            }
            uint64_t initial = ReadDiskState() ? 1 : 0;
            SyncNotifyStates(initial);

            ApplyHooks(NSClassFromString(@"SBApplicationIcon"), kAppIconHooks, sizeof(kAppIconHooks) / sizeof(kAppIconHooks[0]));
            ApplyHooks(NSClassFromString(@"SBIconController"), kIconCtrlHooks, 1);
            ApplyHooks(NSClassFromString(@"SBAssistantController"), kSBAssistantHooks, sizeof(kSBAssistantHooks) / sizeof(kSBAssistantHooks[0]));
        } else if (![bundleId isEqualToString:@APP_BUNDLE_ID]) {
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetLocalCenter(), NULL, OnAppResignActiveCF,
                (__bridge CFStringRef)UIApplicationWillResignActiveNotification, NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately);
        }

        if (![bundleId isEqualToString:@APP_BUNDLE_ID]) {
            notify_register_dispatch(APP_NOTIFY_STATE, &gStateWatchToken, dispatch_get_main_queue(), ^(int token) {
                (void)token;
                if (gIsSpringBoard) RefreshSpringBoardIcon();
                if (!IsAirVoiceEnabled()) {
                    if (!gIsSpringBoard) CancelBackgroundRecordingOnly();
                    if (gIsSiriProcess) CancelSiriSessionIfActive();
                }
            });
            ApplyHooks(NSClassFromString(@"UIDictationController"), kDictHooks, sizeof(kDictHooks) / sizeof(kDictHooks[0]));
            ApplyHooks(NSClassFromString(@"UIKeyboardImpl"), kKbdHooks, sizeof(kKbdHooks) / sizeof(kKbdHooks[0]));
        }

        if (gIsSiriProcess) {
            notify_register_dispatch(APP_NOTIFY_SIRI_ENDPOINT, &gSiriEndpointToken, dispatch_get_main_queue(), ^(int token) {
                (void)token;
                HandleAFSiriAutoEndpoint();
            });
            notify_register_dispatch(AIRVOICE_LOCKSTATE_NOTIFY, &gLockWatchToken, dispatch_get_main_queue(), ^(int token) {
                uint64_t locked = 0;
                if (notify_get_state(token, &locked) == NOTIFY_STATUS_OK && locked != 0) {
                    if (IsSiriSessionActive()) {
                        CancelSiriSessionIfActive();
                    } else if (gIsSpringBoard) {
                        dispatch_async(AirVoiceNetQueue(), ^{
                            SendLoopbackPost("/cancel", 600, NO, nil);
                        });
                    }
                }
            });
            Class siriSessionCls = NSClassFromString(@"AFUISiriSession");
            if (siriSessionCls) {
                ApplyHooks(siriSessionCls, kAFUISiriSessionHooks, sizeof(kAFUISiriSessionHooks) / sizeof(kAFUISiriSessionHooks[0]));
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                InstallAssistantServicesHooks();
                if (gIsSpringBoard) RefreshSpringBoardIcon();
            });
        }
    }
}
