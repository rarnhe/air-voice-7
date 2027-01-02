#import "AVSpeechRecognizer.h"
#import "AVSpeechInternal.h"
#import "AVDictationSession.h"
#import "AVAudioRecorder.h"
#import "AVHTTPClient.h"
#include <assert.h>
#import "AVSound.h"
#import "AVConstants.h"
#include <notify.h>

static BOOL holdCue, capturing, shortAudio;
static int begins, ends, starts, stoppedCues;
static dispatch_block_t held;
void AVStopCue(void) { stoppedCues++; }
void AVPlayCue(BOOL begin, dispatch_queue_t queue, dispatch_block_t completion) {
    (void)queue;
    assert(!capturing);
    if (begin) {
        begins++;
        if (holdCue) held = [completion copy];
        else completion();
    } else {
        assert(!completion);
        ends++;
    }
}

static NSString *input;
static BOOL failAI;
static int calls;
static NSString *lastLlmUrl;
static NSString *lastLlmAuth;
static NSString *lastLlmModel;
static NSArray *lastLlmMessages;
@implementation AirVoiceTlsRequest
@end
@implementation AirVoiceTlsResponse
@end
@implementation AVHTTPClient
+ (AirVoiceTlsResponse *)executeRequest:(AirVoiceTlsRequest *)req {
    calls++;
    AirVoiceTlsResponse *r = [AirVoiceTlsResponse new];
    r.ok = YES;
    r.status = 200;
    if (req.multipartFileData) {
        assert([req.headers[@"Authorization"] isEqual:@"Bearer test"]);
        r.bodyText = input;
    } else {
        lastLlmUrl = req.url;
        lastLlmAuth = req.headers[@"Authorization"];
        NSDictionary *body = req.bodyData ? [NSJSONSerialization JSONObjectWithData:req.bodyData options:0 error:NULL] : nil;
        lastLlmModel = body[@"model"];
        lastLlmMessages = body[@"messages"];
        assert(req.bodyData.length);
        r.ok = !failAI;
        r.bodyText = @"{\"choices\":[{\"message\":{\"content\":\" Hello \"}}]}";
    }
    return r;
}
@end

static dispatch_block_t mockEndpointHandler;
static dispatch_queue_t mockEndpointQueue;

@implementation AV7AudioRecorder
+ (instancetype)sharedRecorder { return [self new]; }
- (BOOL)prepareAudioSession:(NSError **)error { return YES; }
- (void)releaseIdleAudioSession {}
- (BOOL)startRecording:(NSError **)error { assert(!capturing); starts++; capturing = YES; mockEndpointHandler = nil; mockEndpointQueue = nil; return YES; }
- (void)setEndpointHandler:(dispatch_block_t)handler queue:(dispatch_queue_t)queue { mockEndpointHandler = [handler copy]; mockEndpointQueue = queue; }
- (void)cancelRecording { capturing = NO; mockEndpointHandler = nil; mockEndpointQueue = nil; }
- (BOOL)isRecording { return NO; }
- (NSData *)stopRecordingWithDurationMs:(NSUInteger *)duration error:(NSError **)error {
    assert(capturing);
    capturing = NO;
    mockEndpointHandler = nil;
    mockEndpointQueue = nil;
    if (shortAudio) return nil;
    return [NSMutableData dataWithLength:128];
}
+ (NSData *)buildWavDataFromPcmBytes:(const void *)p length:(NSUInteger)n sampleRate:(uint32_t)rate {
    abort();
}
@end

static void Expect(AVDictationSession *s, NSString *cmd, NSString *status) {
    __block BOOL replied = NO;
    [s command:cmd reply:^(NSDictionary *r) {
        assert([r[@"status"] isEqual:status]);
        replied = YES;
    }];
    assert(replied);
}

int main(void) {
    @autoreleasepool {
        // Test BOM + trailing comma config.json parsing
        NSMutableData *bomJson = [NSMutableData dataWithBytes:"\xEF\xBB\xBF" length:3];
        [bomJson appendData:[@"{\"asrUrl\":\"https://api.siliconflow.cn/v1/audio/transcriptions\",\"llmUrl\":\"https://api.deepseek.com\",\"llmModel\":\"deepseek-flash\",}"
                             dataUsingEncoding:NSUTF8StringEncoding]];
        NSDictionary *parsedCfg = AVParseConfigJsonData(bomJson);
        assert([parsedCfg isKindOfClass:NSDictionary.class]);
        assert([parsedCfg[@"llmModel"] isEqual:@"deepseek-flash"]);

        AVSpeechRecognizer *speech = [AVSpeechRecognizer new];
        NSDictionary *cfg = @{@"asr_api_key":@" Bearer test "};
        NSData *wav = [NSData data];

        // Keyboard dictation (siri:NO): pure ASR, no LLM even with former wake prefixes
        input = @"{\"text\":\"<|zh|>  正常  听写\"}";
        NSDictionary *r1 = [speech recognize:wav config:cfg];
        assert([r1[@"mode"] isEqual:@"dictation"]);
        assert([r1[@"text"] isEqual:@"正常 听写"]);
        assert(calls == 1);

        input = @"{\"text\":\"翻译成英文，你好\"}";
        NSDictionary *r2 = [speech recognize:wav config:cfg];
        assert([r2[@"mode"] isEqual:@"dictation"]);
        assert([r2[@"text"] isEqual:@"翻译成英文，你好"]);
        assert(calls == 2); // Only 1 ASR call, 0 LLM calls

        // Siri mode with empty cross-domain llmApiKey: must NOT send unauthenticated LLM request
        NSDictionary *rNoKey = [speech recognize:wav config:cfg siri:YES history:nil];
        assert([rNoKey[@"status"] isEqual:@"ok"]);
        assert([rNoKey[@"mode"] isEqual:@"siri"]);
        assert([rNoKey[@"rawText"] isEqual:@"翻译成英文，你好"]);
        assert([rNoKey[@"text"] isEqual:@"翻译成英文，你好"]);
        assert([rNoKey[@"continueListening"] isEqual:@YES]);
        assert(calls == 3);

        // Siri mode with DeepSeek base URL + default deepseek-flash + multi-turn history
        NSDictionary *siriCfg = @{
            @"asr_api_key":@" Bearer test ",
            @"llmUrl":@"https://api.deepseek.com",
            @"llmApiKey":@" Bearer ds-key "
        };
        NSArray *history = @[
            @{@"role":@"user", @"content":@"上一句"},
            @{@"role":@"assistant", @"content":@"上一答"}
        ];
        NSDictionary *rSiri = [speech recognize:wav config:siriCfg siri:YES history:history];
        assert([rSiri[@"status"] isEqual:@"ok"]);
        assert([rSiri[@"mode"] isEqual:@"siri"]);
        assert([rSiri[@"rawText"] isEqual:@"翻译成英文，你好"]);
        assert([rSiri[@"text"] isEqual:@"Hello"]);
        assert([rSiri[@"continueListening"] isEqual:@YES]);
        assert([lastLlmUrl isEqual:@"https://api.deepseek.com/chat/completions"]);
        assert([lastLlmModel isEqual:@"deepseek-flash"]);
        assert([lastLlmAuth isEqual:@"Bearer ds-key"]);
        assert(lastLlmMessages.count == 4);
        assert([lastLlmMessages[1][@"content"] isEqual:@"上一句"]);
        assert([lastLlmMessages[2][@"content"] isEqual:@"上一答"]);
        assert([lastLlmMessages[3][@"content"] isEqual:@"翻译成英文，你好"]);
        assert(calls == 5);

        // Same-domain asrApiKey reuse & /v1/ -> /v1/chat/completions normalization
        NSDictionary *sfCfg = @{
            @"asrUrl":@"https://api.siliconflow.cn/v1/audio/transcriptions",
            @"asrApiKey":@" Bearer test ",
            @"llmUrl":@"https://api.siliconflow.cn/v1/"
        };
        NSDictionary *rSf = [speech recognize:wav config:sfCfg siri:YES history:nil];
        assert([rSf[@"text"] isEqual:@"Hello"]);
        assert([lastLlmUrl isEqual:@"https://api.siliconflow.cn/v1/chat/completions"]);
        assert([lastLlmAuth isEqual:@"Bearer test"]);
        assert(calls == 7);

        // Already ending with /chat/completions must not double-append
        NSDictionary *oaCfg = @{
            @"asrApiKey":@" Bearer test ",
            @"llmUrl":@"https://api.openai.com/v1/chat/completions/",
            @"llmApiKey":@"sk-oa"
        };
        [speech recognize:wav config:oaCfg siri:YES history:nil];
        assert([lastLlmUrl isEqual:@"https://api.openai.com/v1/chat/completions"]);
        assert(calls == 9);

        // Siri LLM failure graceful fallback
        failAI = YES;
        NSDictionary *rFail = [speech recognize:wav config:siriCfg siri:YES history:nil];
        assert([rFail[@"status"] isEqual:@"ok"]);
        assert([rFail[@"mode"] isEqual:@"siri"]);
        assert([rFail[@"rawText"] isEqual:@"翻译成英文，你好"]);
        assert([rFail[@"text"] isEqual:@"翻译成英文，你好"]);
        assert([rFail[@"continueListening"] isEqual:@YES]);
        failAI = NO;
        assert(calls == 11);

        input = @"{\"text\":null}";
        assert([[speech recognize:wav config:cfg][@"status"] isEqual:@"error"]);
        speech.cancelled = YES;
        [speech recognize:wav config:cfg];
        assert(calls == 12);

        dispatch_queue_t q = dispatch_queue_create("test", DISPATCH_QUEUE_SERIAL);
        AVDictationSession *s = [[AVDictationSession alloc] initWithQueue:q];
        dispatch_sync(q, ^{
            Expect(s, @"start", @"error");
            [s setEnabled:YES];
            Expect(s, @"stop", @"error");
            Expect(s, @"siri/stop", @"error");
            assert(!begins && !ends);
            holdCue = YES;
            __block int cancelled = 0;
            [s command:@"start" reply:^(NSDictionary *r) {
                assert([r[@"error"] isEqual:@"Cancelled"]);
                cancelled++;
            }];
            assert(begins == 1 && !starts);
            [s command:@"health" reply:^(NSDictionary *r) { assert([r[@"mode"] isEqual:@"starting"]); }];
            Expect(s, @"start", @"error");
            Expect(s, @"cancel", @"cancelled");
            assert(cancelled == 1 && stoppedCues == 1 && !ends);
            dispatch_block_t stale = held;
            [s command:@"start" reply:^(NSDictionary *r) { assert([r[@"status"] isEqual:@"recording"]); }];
            stale();
            assert(!starts && begins == 2);
            held();
            held();
            assert(starts == 1 && capturing);
            held = nil;
            holdCue = NO;
            shortAudio = YES;
            Expect(s, @"stop", @"error");
            assert(ends == 1 && !capturing);
            shortAudio = NO;
            Expect(s, @"start", @"recording");
            Expect(s, @"start", @"error");
            __block int replies = 0;
            [s command:@"stop" reply:^(NSDictionary *r) {
                assert([r[@"error"] isEqual:@"Cancelled"]);
                replies++;
            }];
            Expect(s, @"cancel", @"cancelled");
            assert(replies == 1 && ends == 2 && !capturing);

            // Siri session siri/stop + siri/reset cancellation & state reset
            Expect(s, @"start", @"recording");
            __block int siriReplies = 0;
            [s command:@"siri/stop" reply:^(NSDictionary *r) {
                assert([r[@"error"] isEqual:@"Cancelled"]);
                siriReplies++;
            }];
            Expect(s, @"siri/reset", @"reset");
            assert(siriReplies == 1 && ends == 3 && !capturing);

            Expect(s, @"start", @"recording");
            [s setEnabled:NO];
            assert(!capturing && ends == 3 && starts == 4);
            Expect(s, @"start", @"error");
            Expect(s, @"siri/reset", @"reset");
        });

        // Async siri/stop completion check (handles missing/invalid config.json cleanly without deadlock)
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        dispatch_async(q, ^{
            [s setEnabled:YES];
            Expect(s, @"start", @"recording");
            [s command:@"siri/stop" reply:^(NSDictionary *r) {
                assert([r[@"status"] isEqual:@"error"] || [r[@"status"] isEqual:@"ok"]);
                dispatch_semaphore_signal(sem);
            }];
        });
        assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);

        // siri/start VAD endpoint notification test + stale handler suppression after siri/reset
        __block int endpointNotified = 0;
        dispatch_semaphore_t epSem = dispatch_semaphore_create(0);
        int epToken = NOTIFY_TOKEN_INVALID;
        notify_register_dispatch(APP_NOTIFY_SIRI_ENDPOINT, &epToken,
                                 dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^(int t) {
            (void)t;
            endpointNotified++;
            dispatch_semaphore_signal(epSem);
        });
        dispatch_sync(q, ^{
            Expect(s, @"siri/start", @"recording");
            assert(mockEndpointHandler != nil);
            assert(mockEndpointQueue == q);
            dispatch_async(mockEndpointQueue, mockEndpointHandler);
        });
        assert(dispatch_semaphore_wait(epSem, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0);
        assert(endpointNotified == 1);

        dispatch_sync(q, ^{
            Expect(s, @"siri/reset", @"reset");
            assert(mockEndpointHandler == nil);
            Expect(s, @"siri/start", @"recording");
            dispatch_block_t staleEp = [mockEndpointHandler copy];
            Expect(s, @"siri/reset", @"reset");
            staleEp();
        });
        assert(endpointNotified == 1);
        if (epToken != NOTIFY_TOKEN_INVALID) notify_cancel(epToken);
    }
    return 0;
}
