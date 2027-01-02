// Exercise the production finish path with a simulated keyboard on macOS.
#import "AVDictationHook.m"
#include <assert.h>

void MSHookMessageEx(Class cls, SEL sel, IMP imp, IMP *old) {
    *old = method_setImplementation(class_getInstanceMethod(cls, sel), imp);
}
BOOL IsAirVoiceEnabled(void) { return YES; }
dispatch_queue_t AirVoiceNetQueue(void) { return dispatch_get_main_queue(); }
static int starts, stops;
static BOOL waiting;
BOOL SendLoopbackPostEx(const char *path, int ms, BOOL fallback, NSString **out, NSString **outRaw) {
    (void)ms;
    (void)fallback;
    if (!strcmp(path, "/start") || !strcmp(path, "/siri/start")) ++starts;
    else if (!strcmp(path, "/stop")) {
        ++stops;
        if (out) *out = @"你好";
    } else if (!strcmp(path, "/siri/stop")) {
        ++stops;
        if (out) *out = @"你好，我是DeepSeek";
        if (outRaw) *outRaw = @"你好";
    } else if (!strcmp(path, "/siri/reset")) {
        // Siri reset allowed
    } else abort(); // UIKit cleanup must not send /cancel.
    return YES;
}
BOOL SendLoopbackPost(const char *path, int ms, BOOL fallback, NSString **out) {
    return SendLoopbackPostEx(path, ms, fallback, out, nil);
}

@interface Editor : NSObject
@property(strong) id pending;
@property int removals;
@property BOOL inserting;
@property(copy) void (^onRemove)(void);
@end
@implementation Editor
- (id)insertDictationResultPlaceholder { return self.pending = [NSObject new]; }
- (void)removeDictationResultPlaceholder:(id)token willInsertResult:(BOOL)insert {
    assert(token && token == self.pending);
    self.pending = nil;
    self.removals++;
    self.inserting = insert;
    if (self.onRemove) self.onRemove();
}
@end

@interface UIKeyboardImpl : NSObject
@property(strong) Editor *inputDelegate;
@property int writes;
@property BOOL raiseAfterWrite;
@end
static UIKeyboardImpl *keyboard;
@implementation UIKeyboardImpl
+ (instancetype)activeInstance { return keyboard; }
- (void)insertText:(NSString *)text {
    assert(gOwner && IsFinishing() && !waiting && !self.inputDelegate.pending);
    assert([text isEqual:@"你好"]);
    self.writes++;
    FinishVoice(@"duplicate", NO);
    if (self.raiseAfterWrite) [NSException raise:@"AfterWrite" format:@"test"];
}
@end

@interface UIDictationController : NSObject
@property(weak) id connection;
@property BOOL ignoreNotification, useToken;
@property int dismissals, notifications;
@end
static UIDictationController *controller;
@implementation UIDictationController
+ (instancetype)activeInstance { return controller; }
+ (BOOL)isRunning { return waiting; }
- (void)dictationConnectionSpeechRecordingDidEnd:(id)conn {
    assert(!waiting && self.connection == conn);
    waiting = YES;
    if (self.useToken) [keyboard.inputDelegate insertDictationResultPlaceholder];
}
- (void)dictationConnectionSpeechRecordingDidCancel:(id)conn {
    assert(waiting && IsFinishing());
    self.notifications++;
    if (!self.ignoreNotification) waiting = NO;
}
- (void)cancelDictation {
    assert(waiting && IsFinishing());
    assert(AVHandleControl(self.connection, 8));
    self.dismissals++;
    waiting = NO;
}
@end

@interface Connection : NSObject
@property int cancels, failures;
@end
@implementation Connection
- (id)delegate { return controller ? (id)controller : self; }
- (void)dictationConnectionSpeechRecordingDidCancel:(id)conn { self.cancels++; }
- (void)dictationConnection:(id)conn speechRecognitionDidFail:(NSError *)error { self.failures++; }
@end

static id Begin(Connection *conn, Editor *input) {
    assert(!gOwner && gDictationState == AirVoiceTweakStateIdle);
    gOwner = conn;
    gKeyboard = keyboard;
    keyboard.inputDelegate = input;
    gDictationState = AirVoiceTweakStateProcessing;
    ++gDictationEpoch;
    AVTrackInput(input);
    return [input insertDictationResultPlaceholder];
}

// Start through the production hooks and pump the real main queue through
// both ACKs. A controller still waiting for recognition rejects the next tap.
static void TapAndFinish(Connection *conn) {
    assert(!waiting && !gOwner);
    assert(HandleAFStartSpeech(conn, YES));
    assert(AVHandleControl(conn, 7)); // Done before start ACK
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:2];
    while (gOwner && limit.timeIntervalSinceNow > 0)
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert(!waiting && !gOwner && !keyboard.inputDelegate.pending);
    assert(gDictationState == AirVoiceTweakStateIdle);
}

int main(void) {
    @autoreleasepool {
        keyboard = [UIKeyboardImpl new];
        Connection *conn = [Connection new];
        Editor *input = [Editor new];
        input.onRemove = ^{
            assert(IsFinishing() && gOwner);
            assert(AVHandleControl(gOwner, 7) && AVHandleControl(gOwner, 8));
            FinishVoice(@"duplicate", NO);
        };
        for (int i = 1; i <= 30; ++i) {
            id token = Begin(conn, input);
            FinishVoice(@"你好", NO);
            FinishVoice(@"duplicate", NO);
            [input removeDictationResultPlaceholder:token willInsertResult:YES];
            assert(!input.inserting && input.removals == i && keyboard.writes == i);
            assert(!gOwner && !gKeyboard && !AVSameInput(input));
        }
        input.onRemove = nil;
        id token = Begin(conn, input);
        [input removeDictationResultPlaceholder:token willInsertResult:YES];
        FinishVoice(@"你好", NO);
        assert(input.removals == 31 && keyboard.writes == 31);
        assert(conn.cancels == 31);
        Begin(conn, input);
        FinishVoice(nil, YES);
        assert(!input.inserting && conn.cancels == 32 && !input.pending);
        Begin(conn, input);
        FinishVoice(nil, NO);
        assert(!input.inserting && conn.failures == 1 && !input.pending);
        Editor *other = [Editor new];
        Begin(conn, input);
        keyboard.inputDelegate = other;
        [other insertDictationResultPlaceholder];
        FinishVoice(@"你好", NO);
        assert(conn.cancels == 33 && !input.pending && other.pending);
        Begin(conn, input);
        input.onRemove = ^{ keyboard.inputDelegate = other; };
        FinishVoice(@"你好", NO);
        assert(keyboard.writes == 31 && !input.pending && other.pending);
        input.onRemove = nil;
        Begin(conn, input);
        keyboard.raiseAfterWrite = YES;
        FinishVoice(@"你好", NO);
        assert(keyboard.writes == 32 && !gOwner && !gKeyboard);
        Begin(conn, input);
        keyboard.raiseAfterWrite = NO;
        FinishVoice(@"你好", NO);
        assert(keyboard.writes == 33 && gDictationState == AirVoiceTweakStateIdle);

        controller = [UIDictationController new];
        controller.connection = conn;
        TapAndFinish(conn); // UIKit owns the spinner, no editor token
        assert(controller.notifications == 1 && !controller.dismissals);
        controller.ignoreNotification = YES;
        controller.useToken = YES;
        TapAndFinish(conn); // controller needs explicit cancellation
        assert(controller.dismissals == 1 && !input.inserting);
        TapAndFinish(conn);
        assert(starts == 3 && stops == 3 && keyboard.writes == 36);
        assert(controller.notifications == 3 && controller.dismissals == 2);

        Connection *replacement = [Connection new];
        controller.connection = replacement;
        waiting = YES;
        Begin(conn, input);
        FinishVoice(nil, YES);
        assert(waiting && controller.notifications == 3 && controller.dismissals == 2);
    }
    return 0;
}
