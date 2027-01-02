#import "AVDictationSession.h"
#import "AVSpeechRecognizer.h"
#import "AVSpeechInternal.h"
#import "AVAudioRecorder.h"
#import "AVConstants.h"
#import "AVSound.h"
#include <notify.h>

static NSDictionary *Failure(NSString *message) {
    return @{@"status":@"error", @"error":message ?: @"Audio error"};
}

@implementation AVDictationSession {
    dispatch_queue_t _control;
    NSOperationQueue *_network;
    BOOL _enabled;
    BOOL _starting;
    BOOL _recording;
    AVSpeechRecognizer *_active;
    AVReply _pending;
    NSMutableArray *_siriHistory;
    NSMutableArray *_pendingNetJobs;
}

- (instancetype)initWithQueue:(dispatch_queue_t)queue {
    if ((self = [super init])) {
        _control = queue;
        _network = [NSOperationQueue new];
        _network.maxConcurrentOperationCount = 4;
        _siriHistory = [NSMutableArray array];
        _pendingNetJobs = [NSMutableArray array];
    }
    return self;
}

- (void)finish:(NSDictionary *)result {
    AVReply callback = _pending;
    _pending = nil;
    _active = nil;
    if (callback) callback(result);
}

- (void)cancel {
    if (_starting || !_enabled) AVStopCue();
    _starting = NO;
    _active.cancelled = YES;
    for (AVSpeechRecognizer *j in _pendingNetJobs) j.cancelled = YES;
    [_pendingNetJobs removeAllObjects];
    [_network cancelAllOperations];
    if (_recording) [[AV7AudioRecorder sharedRecorder] cancelRecording];
    _recording = NO;
    [self finish:Failure(@"Cancelled")];
}

- (void)setEnabled:(BOOL)enabled {
    _enabled = enabled;
    if (!enabled) [self cancel];
}

- (void)command:(NSString *)command reply:(AVReply)reply {
    AV7AudioRecorder *audio = [AV7AudioRecorder sharedRecorder];
    if ([command isEqual:@"health"]) {
        reply(@{@"status":@"ok", @"enabled":@(_enabled),
                @"mode":_starting ? @"starting" : _recording ? @"recording" : (_active ? @"processing" : @"idle")});
        return;
    }
    if ([command isEqual:@"cancel"]) {
        [self cancel];
        reply(@{@"status":@"cancelled"});
        return;
    }
    if ([command isEqual:@"siri/reset"]) {
        [_siriHistory removeAllObjects];
        [self cancel];
        reply(@{@"status":@"reset"});
        return;
    }
    if (!_enabled) return reply(Failure(@"AirVoice7 is OFF"));
    NSError *error = nil;
    BOOL isSiriStart = [command isEqual:@"siri/start"];
    if ([command isEqual:@"start"] || isSiriStart) {
        if (_active || _pendingNetJobs.count >= 2) return reply(Failure(@"Busy"));
        AVSpeechRecognizer *token = [AVSpeechRecognizer new];
        _active = token;
        _starting = YES;
        _pending = [reply copy];
        AVPlayCue(YES, _control, ^{
            if (self->_active != token || !self->_starting) return;
            self->_starting = NO;
            NSError *startError = nil;
            self->_recording = [audio startRecording:&startError];
            if (!self->_recording) return [self finish:Failure(startError.localizedDescription)];
            if (isSiriStart) {
                __weak typeof(self) weakSelf = self;
                [audio setEndpointHandler:^{
                    __strong typeof(weakSelf) strongSelf = weakSelf;
                    if (strongSelf && strongSelf->_active == token && strongSelf->_recording) {
                        notify_post(APP_NOTIFY_SIRI_ENDPOINT);
                    }
                } queue:self->_control];
            } else {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC), self->_control, ^{
                    if (self->_active == token && self->_recording) [self cancel];
                });
            }
            self->_pending = nil;
            reply(@{@"status":@"recording"});
        });
        return;
    }
    BOOL isSiriStop = [command isEqual:@"siri/stop"];
    BOOL isStop = [command isEqual:@"stop"] || isSiriStop;
    if (!isStop || !_recording) return reply(Failure(@"Not recording"));
    _recording = NO;
    NSUInteger duration = 0;
    NSData *wav = [audio stopRecordingWithDurationMs:&duration error:&error];
    // AudioQueue has stopped. Keep the session for output. Do not wait
    // for the network or suppress the end cue for a short/silent recording.
    AVPlayCue(NO, _control, nil);
    AVSpeechRecognizer *job = _active;
    _pending = [reply copy];
    if (wav.length <= 44) return [self finish:Failure(error.localizedDescription)];

    NSArray *historySnapshot = isSiriStop ? [_siriHistory copy] : nil;
    [_pendingNetJobs addObject:job];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 32 * NSEC_PER_SEC), _control, ^{
        [self->_pendingNetJobs removeObject:job];
        if (self->_active == job) {
            job.cancelled = YES;
            [self finish:Failure(@"Recognition timed out")];
        }
    });
    [_network addOperationWithBlock:^{
        if (job.cancelled) return;
        NSData *data = [NSData dataWithContentsOfFile:@APP_CONFIG_FILE];
        id cfg = AVParseConfigJsonData(data);
        NSDictionary *result = [cfg isKindOfClass:NSDictionary.class] ?
            [job recognize:wav config:cfg siri:isSiriStop history:historySnapshot] : Failure(@"Invalid config.json");
        dispatch_async(self->_control, ^{
            [self->_pendingNetJobs removeObject:job];
            if (self->_active == job) {
                if (isSiriStop && [result[@"status"] isEqual:@"ok"]) {
                    NSString *userText = [result[@"rawText"] isKindOfClass:NSString.class] ? result[@"rawText"] : @"";
                    NSString *replyText = [result[@"text"] isKindOfClass:NSString.class] ? result[@"text"] : @"";
                    if (userText.length && replyText.length) {
                        [self->_siriHistory addObject:@{@"role":@"user", @"content":userText}];
                        [self->_siriHistory addObject:@{@"role":@"assistant", @"content":replyText}];
                        while (self->_siriHistory.count > 20) {
                            [self->_siriHistory removeObjectAtIndex:0];
                        }
                    }
                }
                [self finish:result];
            }
        });
    }];
}
@end
