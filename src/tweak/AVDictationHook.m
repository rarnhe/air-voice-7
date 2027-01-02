#import <objc/runtime.h>
#import "AVHooks.h"
#import "AVResult.h"
#import <AudioToolbox/AudioToolbox.h>
#include <dlfcn.h>
#include "AirVoiceSession.h"
typedef NS_ENUM(NSInteger, AirVoiceTweakState) {
    AirVoiceTweakStateIdle = 0,
    AirVoiceTweakStateRecording = 1,
    AirVoiceTweakStateProcessing,
    AirVoiceTweakStateFinishing,
    AirVoiceTweakStateCleaning
};

static AirVoiceTweakState gDictationState = AirVoiceTweakStateIdle;
static id gOwner;
static BOOL gStarting, gStopPending;
static BOOL IsFinishing(void) {
    return gDictationState == AirVoiceTweakStateFinishing ||
           gDictationState == AirVoiceTweakStateCleaning;
}
static id Input(id keyboard) {
    return [keyboard respondsToSelector:@selector(inputDelegate)] ? [keyboard inputDelegate] : ([keyboard respondsToSelector:@selector(delegate)] ? [keyboard delegate] : nil);
}
static __weak id gKeyboard;
static uint64_t gDictationEpoch = 0;

static BOOL gSiriActive = NO;
static BOOL gSiriStarting = NO;
static BOOL gSiriStopPending = NO;
static AirVoiceTweakState gSiriState = AirVoiceTweakStateIdle;
static uint64_t gSiriEpoch = 0;
static id gActiveSiriConn = nil;

__attribute__((noinline))
BOOL IsRecordingActive(void) {
    return IsAirVoiceEnabled() && gDictationState == AirVoiceTweakStateRecording;
}

__attribute__((noinline))
BOOL IsSiriRecordingActive(void) {
    return IsAirVoiceEnabled() && gSiriState == AirVoiceTweakStateRecording;
}

__attribute__((noinline))
BOOL IsSiriSessionActive(void) {
    return gSiriActive || gSiriStarting || gSiriState != AirVoiceTweakStateIdle;
}

#pragma mark - AFDictationConnection Proxy State Machine (Native UIDictationController UI)

__attribute__((noinline))
static void NotifyDelegate1(id conn, SEL sel) {
    id delegate = [conn respondsToSelector:@selector(delegate)] ? [conn delegate] : nil;
    if ([delegate respondsToSelector:sel])
        ((void (*)(id,SEL,id))[delegate methodForSelector:sel])(delegate,sel,conn);
}

static BOOL SameTarget(id keyboard) {
    return keyboard && keyboard == [NSClassFromString(@"UIKeyboardImpl") activeInstance]
        && AVSameInput(Input(keyboard));
}

static void ReturnToKeyboard(void) {
    Class dvCls = NSClassFromString(@"UIDictationView");

    id dictView = [dvCls respondsToSelector:@selector(activeInstance)] ? [dvCls activeInstance] : nil;
    if (!dictView && [dvCls respondsToSelector:@selector(sharedInstance)]) dictView = [dvCls sharedInstance];
    if ([dictView respondsToSelector:@selector(returnToKeyboard)]) {
        [dictView returnToKeyboard];
    } else if ([dictView respondsToSelector:@selector(finishReturnToKeyboard)]) {
        [dictView finishReturnToKeyboard];
    }
}

// Keep ownership through all UIKit calls. Stop, cancel and placeholder
// callbacks can re-enter synchronously on the main thread.
static void FinishVoice(NSString *text, BOOL cancelled) {
    if (!gOwner || IsFinishing()) return;
    id conn = gOwner;
    id keyboard = gKeyboard;
    unsigned long long epoch = gDictationEpoch;
    BOOL recordingError = gDictationState != AirVoiceTweakStateProcessing;
    gDictationState = AirVoiceTweakStateFinishing;
    NSLog(@"[AVT] FINISH_BEGIN session=%llu cancelled=%d chars=%lu", epoch, cancelled, (unsigned long)text.length);
    @try {
        BOOL same = SameTarget(keyboard);
        BOOL insert = same && !cancelled && text.length && [keyboard respondsToSelector:@selector(insertText:)];
        id delegate = [conn respondsToSelector:@selector(delegate)] ? [conn delegate] : nil;
        if (cancelled || !same || text.length) {
            @try {
                AVEndNativeWait(delegate, conn, epoch);
            } @catch (NSException *exception) {
                NSLog(@"[AVT] NATIVE_WAIT_EXCEPTION session=%llu name=%@", epoch, exception.name);
            }
        } else {
            AVReportFailure(delegate, conn, recordingError);
        }
        NSLog(@"[AVT] PLACEHOLDER_REMOVE_BEGIN session=%llu", epoch);
        AVClearPlaceholder();
        NSLog(@"[AVT] PLACEHOLDER_REMOVE_END session=%llu", epoch);
        if (insert && SameTarget(keyboard)) {
            NSLog(@"[AVT] TEXT_INSERT_BEGIN session=%llu", epoch);
            [keyboard insertText:text];
            NSLog(@"[AVT] TEXT_INSERT_END session=%llu", epoch);
        }
        if (same && SameTarget(keyboard)) ReturnToKeyboard();
    } @catch (NSException *exception) {
        // Never retry an insertion after an exception: it may have committed.
        NSLog(@"[AVT] FINISH_EXCEPTION session=%llu name=%@", epoch, exception.name);
    } @finally {
        gDictationState = AirVoiceTweakStateCleaning;
        AVReleaseInput();
        gKeyboard = nil;
        gStarting = gStopPending = NO;
        ++gDictationEpoch;
        gOwner = nil;
        gDictationState = AirVoiceTweakStateIdle;
        NSLog(@"[AVT] SESSION_RELEASE session=%llu", epoch);
    }
}

void CancelBackgroundRecordingOnly(void) {
    if (!gOwner || IsFinishing()) return;
    dispatch_async(AirVoiceNetQueue(), ^{
        SendLoopbackPost("/cancel", 2000, YES, nil);
    });
    FinishVoice(nil, YES);
}

static void HandleAFStopSpeech(id conn);

// Reserve the connection while /start is pending. A quick Done is deferred until ACK.
static void DispatchAFVoiceOp(id conn, BOOL stop) {
    uint64_t epoch = gDictationEpoch;
    dispatch_async(AirVoiceNetQueue(), ^{
        NSString *text = nil;
        BOOL ok = SendLoopbackPost(stop ? "/stop" : "/start", stop ? 35000 : 3000, YES, &text);
        NSLog(@"[AVT] %s ok=%d chars=%lu", stop ? "stop" : "start", ok, (unsigned long)text.length);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (epoch != gDictationEpoch || conn != gOwner) return;
            if (!ok || stop) {
                if (stop && ok && text.length)
                    NSLog(@"[AVT] ASR_SUCCESS session=%llu chars=%lu", (unsigned long long)epoch, (unsigned long)text.length);
                FinishVoice(ok ? text : nil, NO);
                return;
            }
            gStarting = NO;
            gDictationState = AirVoiceTweakStateRecording;
            NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingDidBegin:));
            if (gStopPending && conn == gOwner) HandleAFStopSpeech(conn);
        });
    });
}

BOOL HandleAFStartSpeech(id conn, BOOL controlsReady) {
    if (![NSThread isMainThread]) return NO;
    if (IsFinishing()) return YES;
    if (gOwner) return gOwner == conn;
    if (!controlsReady || !IsAirVoiceEnabled()) return NO;
    gOwner = conn;
    gKeyboard = [NSClassFromString(@"UIKeyboardImpl") activeInstance];
    AVTrackInput(Input(gKeyboard));
    gStarting = YES;
    gStopPending = NO;
    gDictationEpoch++;
    NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingWillBegin:));
    if (gOwner == conn) DispatchAFVoiceOp(conn, NO);
    return YES;
}

static void HandleAFStopSpeech(id conn) {
    if (gDictationState != AirVoiceTweakStateRecording) return;
    gDictationState = AirVoiceTweakStateProcessing;
    NotifyDelegate1(conn, @selector(dictationConnectionSpeechRecordingDidEnd:));
    if (gOwner == conn) DispatchAFVoiceOp(conn, YES);
}

BOOL AVHandleControl(id conn, unsigned tag) {
    if (IsFinishing() && conn == gOwner && tag != 6) return YES;
    switch (AVRouteControl(tag, conn == gOwner, gStarting,
                           gDictationState == AirVoiceTweakStateRecording)) {
        case AVForward: return NO;
        case AVDefer: gStopPending = YES; break;
        case AVStop: HandleAFStopSpeech(conn); break;
        case AVCancel: AudioServicesPlaySystemSound(1112); CancelBackgroundRecordingOnly(); break;
        case AVIgnore: break;
    }
    return YES;
}

#pragma mark - Siri (AFConnection + SAUIAddViews + Translucent Overlay) Continuous Multi-Turn State Machine

#if TARGET_OS_IPHONE
static UIView *gSiriOverlay = nil;
static UILabel *gSiriOverlayLabel = nil;

static void ClearSiriOverlay(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ ClearSiriOverlay(); });
        return;
    }
    if (gSiriOverlay) {
        [gSiriOverlay removeFromSuperview];
        gSiriOverlay = nil;
        gSiriOverlayLabel = nil;
    }
}

static UIWindow *FindSiriKeyWindow(void) {
    UIApplication *app = [UIApplication sharedApplication];
    UIWindow *win = app.keyWindow;
    if (!win || win.hidden) {
        for (UIWindow *w in app.windows) {
            if (!w.hidden && w.bounds.size.height > 200.0) {
                win = w;
                break;
            }
        }
    }
    return win;
}

static void ShowSiriOverlay(NSString *rawText, NSString *replyText) {
    if (!rawText.length && !replyText.length) return;
    UIWindow *win = FindSiriKeyWindow();
    if (!win) return;

    CGRect wb = win.bounds;
    CGFloat pad = 16.0;
    CGFloat topY = 34.0;
    CGFloat maxH = wb.size.height - topY - 148.0;
    if (maxH < 80.0) maxH = 80.0;

    if (!gSiriOverlay) {
        UIView *box = [[UIView alloc] initWithFrame:CGRectMake(pad, topY, wb.size.width - pad * 2.0, maxH)];
        box.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.78];
        id layer = [box valueForKey:@"layer"];
        [layer setValue:@(14.0) forKey:@"cornerRadius"];
        [layer setValue:@YES forKey:@"masksToBounds"];
        box.userInteractionEnabled = NO;
        box.autoresizingMask = UIViewAutoresizingFlexibleWidth;

        UILabel *lbl = [[UILabel alloc] initWithFrame:CGRectMake(14.0, 12.0, box.bounds.size.width - 28.0, box.bounds.size.height - 24.0)];
        lbl.backgroundColor = [UIColor clearColor];
        lbl.textColor = [UIColor whiteColor];
        lbl.font = [UIFont systemFontOfSize:16.0];
        lbl.numberOfLines = 0;
        lbl.lineBreakMode = NSLineBreakByWordWrapping;
        lbl.userInteractionEnabled = NO;
        lbl.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        [box addSubview:lbl];

        gSiriOverlay = box;
        gSiriOverlayLabel = lbl;
    }
    if (gSiriOverlay.superview != win) {
        [gSiriOverlay removeFromSuperview];
        [win addSubview:gSiriOverlay];
    }
    [win bringSubviewToFront:gSiriOverlay];

    NSString *combined = [NSString stringWithFormat:@"%@%@%@%@%@",
        rawText.length ? @"你：" : @"", rawText ?: @"",
        (rawText.length && replyText.length) ? @"\n\n" : @"",
        replyText.length ? @"DeepSeek：" : @"", replyText ?: @""];
    gSiriOverlayLabel.text = combined;

    CGSize fit = [gSiriOverlayLabel sizeThatFits:CGSizeMake(wb.size.width - pad * 2.0 - 28.0, maxH - 24.0)];
    CGFloat boxH = MIN(maxH, MAX(54.0, fit.height + 24.0));
    gSiriOverlay.frame = CGRectMake(pad, topY, wb.size.width - pad * 2.0, boxH);
    gSiriOverlayLabel.frame = CGRectMake(14.0, 12.0, gSiriOverlay.bounds.size.width - 28.0, boxH - 24.0);
}
#else
static inline void ClearSiriOverlay(void) {}
static inline void ShowSiriOverlay(NSString *rawText, NSString *replyText) { (void)rawText; (void)replyText; }
#endif

static void SetAceId(__unsafe_unretained id obj) {
    if ([obj respondsToSelector:@selector(setAceId:)]) {
        [obj setAceId:[[NSUUID UUID] UUIDString]];
    }
}

static void NotifySiriDelegate1(__unsafe_unretained id conn, SEL sel) {
    if (!conn) return;
    id sdel = [conn respondsToSelector:@selector(speechDelegate)] ? [conn speechDelegate] : nil;
    id del = [conn respondsToSelector:@selector(delegate)] ? [conn delegate] : nil;
    id target = (sdel && [sdel respondsToSelector:sel]) ? sdel : ((del && [del respondsToSelector:sel]) ? del : nil);
    if (target) ((void (*)(id, SEL, id))[target methodForSelector:sel])(target, sel, conn);
}

static void PresentSiriConversation(__unsafe_unretained id conn, NSString *rawText, NSString *replyText) {
    ShowSiriOverlay(rawText, replyText);
    id del = [conn respondsToSelector:@selector(delegate)] ? [conn delegate] : nil;
    if (!del) return;
    @try {
        if ((rawText.length > 0 || replyText.length > 0) &&
            [del respondsToSelector:@selector(assistantConnection:receivedCommand:)]) {
            if (!NSClassFromString(@"SAUIAddViews")) {
                dlopen("/System/Library/PrivateFrameworks/SAObjects.framework/SAObjects", RTLD_LAZY);
            }
            Class addViewsCls = NSClassFromString(@"SAUIAddViews");
            Class userViewCls = NSClassFromString(@"SAUIUserUtteranceView");
            Class asstViewCls = NSClassFromString(@"SAUIAssistantUtteranceView");
            if (addViewsCls && (userViewCls || asstViewCls)) {
                NSMutableArray *views = [NSMutableArray array];
                if (rawText.length > 0 && userViewCls) {
                    id uv = [[userViewCls alloc] init];
                    if ([uv respondsToSelector:@selector(setText:)]) [uv setText:rawText];
                    SetAceId(uv);
                    [views addObject:uv];
                }
                if (replyText.length > 0 && asstViewCls) {
                    id av = [[asstViewCls alloc] init];
                    if ([av respondsToSelector:@selector(setText:)]) [av setText:replyText];
                    if ([av respondsToSelector:@selector(setSpeakableText:)]) [av setSpeakableText:replyText];
                    SetAceId(av);
                    [views addObject:av];
                }
                if (views.count > 0) {
                    id cmd = [[addViewsCls alloc] init];
                    SetAceId(cmd);
                    if ([cmd respondsToSelector:@selector(setDialogPhase:)]) [cmd setDialogPhase:@"Completion"];
                    if ([cmd respondsToSelector:@selector(setViews:)]) [cmd setViews:views];
                    [del assistantConnection:conn receivedCommand:cmd];
                }
            }
        }
    } @catch (NSException *e) {
        NSLog(@"[AVT] siri ui exc=%@", e.name);
    }
    if ([del respondsToSelector:@selector(assistantConnectionRequestFinished:)]) {
        [del assistantConnectionRequestFinished:conn];
    }
}

void HandleAFSiriCancelOrReset(__unsafe_unretained id conn) {
    BOOL wasRecordingOrStarting = (gSiriState == AirVoiceTweakStateRecording || gSiriStarting);
    BOOL wasProcessing = (gSiriState == AirVoiceTweakStateProcessing);
    ClearSiriOverlay();
    if (!gSiriActive && !gSiriStarting && gSiriState == AirVoiceTweakStateIdle) return;

    gSiriActive = NO;
    gSiriStarting = NO;
    gSiriStopPending = NO;
    gSiriState = AirVoiceTweakStateIdle;
    gSiriEpoch++;
    id targetConn = conn ?: gActiveSiriConn;
    gActiveSiriConn = nil;

    if (wasRecordingOrStarting) AudioServicesPlaySystemSound(1112);
    if (targetConn) NotifySiriDelegate1(targetConn, @selector(assistantConnectionSpeechRecordingDidCancel:));
    if (wasProcessing) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            SendLoopbackPostEx("/cancel", 600, YES, nil, nil);
        });
    }
    dispatch_async(AirVoiceNetQueue(), ^{
        SendLoopbackPostEx("/siri/reset", 2000, YES, nil, nil);
    });
}

void CancelSiriSessionIfActive(void) {
    if (IsSiriSessionActive()) {
        HandleAFSiriCancelOrReset(gActiveSiriConn);
    } else {
        ClearSiriOverlay();
    }
}

void HandleAFSiriAutoEndpoint(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ HandleAFSiriAutoEndpoint(); });
        return;
    }
    if (gSiriActive && (gSiriState == AirVoiceTweakStateRecording || gSiriStarting) && gActiveSiriConn) {
        HandleAFSiriStopSpeech(gActiveSiriConn);
    }
}

void HandleAFSiriStartSpeech(__unsafe_unretained id conn) {
    if (![NSThread isMainThread] || !conn || !IsAirVoiceEnabled()) return;
    if (gSiriStarting || gSiriState != AirVoiceTweakStateIdle) return;

    gSiriActive = YES;
    gSiriStarting = YES;
    gSiriStopPending = NO;
    uint64_t myEpoch = ++gSiriEpoch;
    gActiveSiriConn = conn;

    id strongConn = conn;
    NotifySiriDelegate1(strongConn, @selector(assistantConnectionSpeechRecordingWillBegin:));
    if (myEpoch != gSiriEpoch || !gSiriActive || gActiveSiriConn != strongConn) return;

    dispatch_async(AirVoiceNetQueue(), ^{
        BOOL ok = SendLoopbackPostEx("/siri/start", 3000, YES, nil, nil);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (myEpoch != gSiriEpoch || !gSiriActive || gActiveSiriConn != strongConn) return;
            if (!ok) {
                NSLog(@"[AVT] siri /siri/start failed");
                gSiriActive = NO;
                gSiriStarting = NO;
                gSiriStopPending = NO;
                gSiriState = AirVoiceTweakStateIdle;
                gSiriEpoch++;
                gActiveSiriConn = nil;
                AudioServicesPlaySystemSound(1112);
                NotifySiriDelegate1(strongConn, @selector(assistantConnectionSpeechRecordingDidCancel:));
                return;
            }
            gSiriStarting = NO;
            gSiriState = AirVoiceTweakStateRecording;
            NotifySiriDelegate1(strongConn, @selector(assistantConnectionSpeechRecordingDidBegin:));
            if (gSiriStopPending && gActiveSiriConn == strongConn) {
                HandleAFSiriStopSpeech(strongConn);
            }
        });
    });
}

void HandleAFSiriStopSpeech(__unsafe_unretained id conn) {
    if (![NSThread isMainThread] || !gSiriActive) return;
    if (gSiriStarting) {
        gSiriStopPending = YES;
        return;
    }
    if (gSiriState != AirVoiceTweakStateRecording) return;

    gSiriState = AirVoiceTweakStateProcessing;
    gSiriStopPending = NO;
    uint64_t myEpoch = ++gSiriEpoch;
    NotifySiriDelegate1(conn, @selector(assistantConnectionSpeechRecordingDidEnd:));

    id strongConn = conn;
    dispatch_async(AirVoiceNetQueue(), ^{
        NSString *replyText = nil;
        NSString *rawText = nil;
        BOOL ok = SendLoopbackPostEx("/siri/stop", 35000, YES, &replyText, &rawText);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (myEpoch != gSiriEpoch || !gSiriActive || !IsAirVoiceEnabled()) return;
            gSiriState = AirVoiceTweakStateIdle;
            PresentSiriConversation(strongConn, rawText, replyText);
            if (ok && gSiriActive && IsAirVoiceEnabled()) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    if (myEpoch != gSiriEpoch || !gSiriActive || gSiriStarting || gSiriState != AirVoiceTweakStateIdle || !IsAirVoiceEnabled()) return;
                    HandleAFSiriStartSpeech(strongConn);
                });
            }
        });
    });
}
