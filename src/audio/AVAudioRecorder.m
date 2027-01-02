#import "AVConstants.h"
#import "AVAudioRecorder.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#include <pthread.h>
#include <notify.h>
#include "AirVoiceMeter.h"
#include <stdint.h>
#include <string.h>

NSString * const AirVoiceAudioRecorderErrorDomain = @"com.local.airvoice7.audio";

static const uint32_t kAirVoiceSampleRate = 16000U;
static const uint16_t kAirVoiceNumChannels = 1U;
static const uint16_t kAirVoiceBitsPerSample = 16U;
static const uint16_t kAirVoiceBytesPerFrame = 2U;
static const NSUInteger kAirVoiceMaxDurationSeconds = 60U;
static const NSUInteger kAirVoiceMaxPcmBytes =
    (NSUInteger)kAirVoiceSampleRate * (NSUInteger)kAirVoiceBytesPerFrame * kAirVoiceMaxDurationSeconds; // 1,920,000 bytes
static const NSUInteger kAirVoiceInitialPcmCapacity =
    (NSUInteger)kAirVoiceSampleRate * (NSUInteger)kAirVoiceBytesPerFrame * 4U; // 128,000 bytes (~4s)
static const int kAirVoiceBufferCount = 3;
static const UInt32 kAirVoiceBufferByteSize = 3200U; // 100ms @ 16kHz 16-bit mono

typedef NS_ENUM(NSInteger, AirVoiceAudioRecorderErrorCode) {
    AirVoiceAudioRecorderErrorAlreadyRecording = 1,
    AirVoiceAudioRecorderErrorNotRecording = 2,
    AirVoiceAudioRecorderErrorAudioSession = 3,
    AirVoiceAudioRecorderErrorAudioQueue = 4,
    AirVoiceAudioRecorderErrorInvalidWav = 5
};

static NSError *AirVoiceMakeError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:AirVoiceAudioRecorderErrorDomain
                               code:code
                           userInfo:@{ NSLocalizedDescriptionKey : message ?: @"Audio recorder error" }];
}

static inline void AirVoiceWriteLE16(uint8_t *dst, uint16_t val) {
    dst[0] = (uint8_t)(val & 0xFFU);
    dst[1] = (uint8_t)((val >> 8) & 0xFFU);
}

static inline void AirVoiceWriteLE32(uint8_t *dst, uint32_t val) {
    dst[0] = (uint8_t)(val & 0xFFU);
    dst[1] = (uint8_t)((val >> 8) & 0xFFU);
    dst[2] = (uint8_t)((val >> 16) & 0xFFU);
    dst[3] = (uint8_t)((val >> 24) & 0xFFU);
}

@interface AV7AudioRecorder () {
    // Lock ordering: always acquire _lifecycleLock before _dataLock (never reverse).
    // AudioQueueInputCallback only acquires _dataLock so AudioQueueStop/Dispose never deadlocks.
    pthread_mutex_t _lifecycleLock;
    pthread_mutex_t _dataLock;

    AudioQueueRef _audioQueue;
    int _levelToken;
    AudioQueueBufferRef _buffers[kAirVoiceBufferCount];

    BOOL _isRecording;
    BOOL _acceptingAudio;
    BOOL _stopping;
    BOOL _timedOut;
    BOOL _hasActiveSession;

    uint64_t _sessionGeneration;
    CFAbsoluteTime _startTime;
    CFAbsoluteTime _captureEndTime;

    NSMutableData *_pcmBuffer;
    dispatch_source_t _timeoutTimer;
    dispatch_block_t _endpointHandler;
    dispatch_queue_t _endpointQueue;
    AVVadState _vadState;
}

- (void)handleInputCallbackWithQueue:(AudioQueueRef)inAQ buffer:(AudioQueueBufferRef)inBuffer;
- (void)finalizeTimeoutForGeneration:(uint64_t)generation;

@end

static void AirVoiceAudioQueueInputCallback(void *inUserData,
                                            AudioQueueRef inAQ,
                                            AudioQueueBufferRef inBuffer,
                                            const AudioTimeStamp *inStartTime,
                                            UInt32 inNumberPacketDescriptions,
                                            const AudioStreamPacketDescription *inPacketDescs) {
    (void)inStartTime;
    (void)inNumberPacketDescriptions;
    (void)inPacketDescs;
    if (!inUserData || !inAQ || !inBuffer) return;

    @autoreleasepool {
        AV7AudioRecorder *recorder = (__bridge AV7AudioRecorder *)inUserData;
        [recorder handleInputCallbackWithQueue:inAQ buffer:inBuffer];
    }
}

static AV7AudioRecorder *gSharedRecorder = nil;

@implementation AV7AudioRecorder

+ (instancetype)sharedRecorder {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gSharedRecorder = [[AV7AudioRecorder alloc] init];
    });
    return gSharedRecorder;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _levelToken = NOTIFY_TOKEN_INVALID;
        notify_register_check(APP_NOTIFY_LEVEL, &_levelToken);
        pthread_mutex_init(&_lifecycleLock, NULL);
        pthread_mutex_init(&_dataLock, NULL);
        _audioQueue = NULL;
        for (int i = 0; i < kAirVoiceBufferCount; i++) {
            _buffers[i] = NULL;
        }
        _isRecording = NO;
        _acceptingAudio = NO;
        _stopping = NO;
        _timedOut = NO;
        _hasActiveSession = NO;
        _sessionGeneration = 0;
        _startTime = 0;
        _captureEndTime = 0;
        _pcmBuffer = nil;
        _timeoutTimer = nil;
        _endpointHandler = nil;
        _endpointQueue = nil;
        memset(&_vadState, 0, sizeof(_vadState));
    }
    return self;
}

- (void)dealloc {
    [self cancelRecording];
    if (_levelToken != NOTIFY_TOKEN_INVALID) notify_cancel(_levelToken);
    pthread_mutex_destroy(&_dataLock);
    pthread_mutex_destroy(&_lifecycleLock);
}

- (BOOL)isRecording {
    pthread_mutex_lock(&_dataLock);
    BOOL recording = _isRecording;
    pthread_mutex_unlock(&_dataLock);
    return recording;
}

- (BOOL)configureAndActivateAudioSession:(NSError **)outError {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *sessionErr = nil;

    BOOL categoryOK = [session setCategory:AVAudioSessionCategoryPlayAndRecord
                               withOptions:(AVAudioSessionCategoryOptionMixWithOthers |
                                            AVAudioSessionCategoryOptionAllowBluetooth |
                                            AVAudioSessionCategoryOptionDefaultToSpeaker)
                                     error:&sessionErr];
    if (!categoryOK) {
        sessionErr = nil;
        categoryOK = [session setCategory:AVAudioSessionCategoryPlayAndRecord
                                   withOptions:AVAudioSessionCategoryOptionMixWithOthers
                                         error:&sessionErr];
    }
    if (!categoryOK) {
        sessionErr = nil;
        categoryOK = [session setCategory:AVAudioSessionCategoryPlayAndRecord error:&sessionErr];
    }
    if (!categoryOK) {
        sessionErr = nil;
        categoryOK = [session setCategory:AVAudioSessionCategoryRecord
                                   withOptions:AVAudioSessionCategoryOptionAllowBluetooth
                                         error:&sessionErr];
    }
    if (!categoryOK) {
        sessionErr = nil;
        categoryOK = [session setCategory:AVAudioSessionCategoryRecord error:&sessionErr];
    }
    if (!categoryOK) {
        if (outError) {
            *outError = AirVoiceMakeError(
                AirVoiceAudioRecorderErrorAudioSession,
                [NSString stringWithFormat:@"AVAudioSession setCategory failed: %@",
                                           sessionErr.localizedDescription ?: @"unknown"]);
        }
        return NO;
    }

    sessionErr = nil;
    if (![session setActive:YES error:&sessionErr]) {
        if (outError) {
            *outError = AirVoiceMakeError(
                AirVoiceAudioRecorderErrorAudioSession,
                [NSString stringWithFormat:@"AVAudioSession setActive failed: %@",
                                           sessionErr.localizedDescription ?: @"unknown"]);
        }
        return NO;
    }

    return YES;
}

- (BOOL)prepareAudioSession:(NSError **)error {
    pthread_mutex_lock(&_lifecycleLock);
    if (!_hasActiveSession) _hasActiveSession = [self configureAndActivateAudioSession:error];
    BOOL ready = _hasActiveSession;
    pthread_mutex_unlock(&_lifecycleLock);
    return ready;
}

- (void)releaseIdleAudioSession {
    pthread_mutex_lock(&_lifecycleLock);
    if (_hasActiveSession && !_audioQueue) [self deactivateAudioSessionSafely];
    pthread_mutex_unlock(&_lifecycleLock);
}

- (void)deactivateAudioSessionSafely {
    _hasActiveSession = NO;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setActive:NO
           withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                 error:nil];
}

- (void)cancelTimeoutTimerLocked {
    if (_timeoutTimer) {
        dispatch_source_cancel(_timeoutTimer);
        _timeoutTimer = nil;
    }
}

- (void)disposeAudioQueueSafely:(AudioQueueRef)queue {
    if (queue != NULL) {
        AudioQueueStop(queue, true);
        AudioQueueDispose(queue, true);
    }
}

- (void)setEndpointHandler:(dispatch_block_t)handler queue:(dispatch_queue_t)queue {
    pthread_mutex_lock(&_dataLock);
    _endpointHandler = [handler copy];
    _endpointQueue = handler ? (queue ?: dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0)) : nil;
    memset(&_vadState, 0, sizeof(_vadState));
    pthread_mutex_unlock(&_dataLock);
}

- (void)handleInputCallbackWithQueue:(AudioQueueRef)inAQ buffer:(AudioQueueBufferRef)inBuffer {
    BOOL shouldTriggerMaxDurationStop = NO;
    uint64_t timeoutGeneration = 0;
    dispatch_block_t endpointToFire = nil;
    dispatch_queue_t endpointQueue = nil;

    pthread_mutex_lock(&_dataLock);

    if (!_acceptingAudio || inAQ != _audioQueue || _audioQueue == NULL) {
        pthread_mutex_unlock(&_dataLock);
        return;
    }

    if (inBuffer->mAudioDataByteSize > 0 && inBuffer->mAudioData != NULL && _pcmBuffer != nil) {
        BOOL waitingForVadSpeech = (_endpointHandler != nil && !_vadState.speechDetected);
        NSUInteger toCopy = (NSUInteger)inBuffer->mAudioDataByteSize;
        if (!waitingForVadSpeech) {
            NSUInteger currentLen = _pcmBuffer.length;
            if (currentLen >= kAirVoiceMaxPcmBytes) {
                toCopy = 0;
            } else if (toCopy > kAirVoiceMaxPcmBytes - currentLen) {
                toCopy = kAirVoiceMaxPcmBytes - currentLen;
            }
        }
        if (toCopy > 0) {
            AVMeter m = AVMeasure(inBuffer->mAudioData, toCopy);
            if (_levelToken != NOTIFY_TOKEN_INVALID)
                notify_set_state(_levelToken, ((uint64_t)m.peak << 16) | m.rms);
            [_pcmBuffer appendBytes:inBuffer->mAudioData length:toCopy];
            if (_endpointHandler != nil) {
                if (AVVadFeed(&_vadState, m)) {
                    endpointToFire = _endpointHandler;
                    endpointQueue = _endpointQueue;
                    _endpointHandler = nil;
                    _endpointQueue = nil;
                } else if (!_vadState.speechDetected && _pcmBuffer.length > 320000U) {
                    NSUInteger keep = 32000U;
                    NSUInteger drop = _pcmBuffer.length - keep;
                    [_pcmBuffer replaceBytesInRange:NSMakeRange(0, drop) withBytes:NULL length:0];
                }
            }
        }

        if (_pcmBuffer.length >= kAirVoiceMaxPcmBytes && !_stopping &&
            (_endpointHandler == nil || _vadState.speechDetected)) {
            _stopping = YES;
            _isRecording = NO;
            _timedOut = YES;
            _captureEndTime = CFAbsoluteTimeGetCurrent();
            shouldTriggerMaxDurationStop = YES;
            timeoutGeneration = _sessionGeneration;
        }
    }

    if (!_stopping && _isRecording && inAQ == _audioQueue) {
        (void)AudioQueueEnqueueBuffer(inAQ, inBuffer, 0, NULL);
    }

    pthread_mutex_unlock(&_dataLock);

    if (endpointToFire && endpointQueue) {
        dispatch_async(endpointQueue, endpointToFire);
    }

    if (shouldTriggerMaxDurationStop) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf finalizeTimeoutForGeneration:timeoutGeneration];
        });
    }
}

- (void)finalizeTimeoutForGeneration:(uint64_t)generation {
    pthread_mutex_lock(&_lifecycleLock);

    pthread_mutex_lock(&_dataLock);
    if (generation == _sessionGeneration && _isRecording && _endpointHandler != nil && !_vadState.speechDetected) {
        if (_timeoutTimer) {
            dispatch_source_set_timer(
                _timeoutTimer,
                dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAirVoiceMaxDurationSeconds * NSEC_PER_SEC)),
                DISPATCH_TIME_FOREVER,
                (uint64_t)(100ULL * NSEC_PER_MSEC));
        }
        pthread_mutex_unlock(&_dataLock);
        pthread_mutex_unlock(&_lifecycleLock);
        return;
    }

    if (generation != _sessionGeneration || (_audioQueue == NULL && !_isRecording)) {
        if (generation == _sessionGeneration) {
            [self cancelTimeoutTimerLocked];
            _isRecording = NO;
            _stopping = YES;
            _acceptingAudio = NO;
            _timedOut = YES;
            if (_captureEndTime <= 0) {
                _captureEndTime = CFAbsoluteTimeGetCurrent();
            }
        }
        pthread_mutex_unlock(&_dataLock);
        pthread_mutex_unlock(&_lifecycleLock);
        return;
    }

    [self cancelTimeoutTimerLocked];
    _isRecording = NO;
    _stopping = YES;
    _timedOut = YES;
    if (_captureEndTime <= 0) {
        _captureEndTime = CFAbsoluteTimeGetCurrent();
    }

    AudioQueueRef queueToDispose = _audioQueue;
    BOOL shouldDeactivateSession = _hasActiveSession;
    _hasActiveSession = NO;
    pthread_mutex_unlock(&_dataLock);

    // Stop outside _dataLock while _audioQueue remains set so any trailing frames flush into _pcmBuffer.
    if (queueToDispose != NULL) {
        AudioQueueStop(queueToDispose, true);
    }

    pthread_mutex_lock(&_dataLock);
    if (generation == _sessionGeneration) {
        _audioQueue = NULL;
        for (int i = 0; i < kAirVoiceBufferCount; i++) {
            _buffers[i] = NULL;
        }
        _acceptingAudio = NO;
    }
    pthread_mutex_unlock(&_dataLock);

    if (queueToDispose != NULL) {
        AudioQueueDispose(queueToDispose, true);
    }

    if (shouldDeactivateSession) {
        [self deactivateAudioSessionSafely];
    }

    pthread_mutex_unlock(&_lifecycleLock);
}

- (BOOL)startRecording:(NSError **)outError {
    pthread_mutex_lock(&_lifecycleLock);

    pthread_mutex_lock(&_dataLock);
    if (_isRecording) {
        pthread_mutex_unlock(&_dataLock);
        pthread_mutex_unlock(&_lifecycleLock);
        if (outError) {
            *outError = AirVoiceMakeError(AirVoiceAudioRecorderErrorAlreadyRecording, @"Recording is already in progress");
        }
        return NO;
    }

    // Discard any unclaimed timed-out PCM buffer from an older session before starting anew.
    [self cancelTimeoutTimerLocked];
    _pcmBuffer = nil;
    _timedOut = NO;
    _acceptingAudio = NO;
    _stopping = NO;
    _endpointHandler = nil;
    _endpointQueue = nil;
    memset(&_vadState, 0, sizeof(_vadState));
    _sessionGeneration++;
    uint64_t currentGen = _sessionGeneration;
    pthread_mutex_unlock(&_dataLock);

    if (!_hasActiveSession && ![self configureAndActivateAudioSession:outError]) {
        pthread_mutex_unlock(&_lifecycleLock);
        return NO;
    }

    AudioStreamBasicDescription format;
    memset(&format, 0, sizeof(format));
    format.mSampleRate = (Float64)kAirVoiceSampleRate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    format.mFramesPerPacket = 1;
    format.mChannelsPerFrame = kAirVoiceNumChannels;
    format.mBitsPerChannel = kAirVoiceBitsPerSample;
    format.mBytesPerPacket = kAirVoiceBytesPerFrame;
    format.mBytesPerFrame = kAirVoiceBytesPerFrame;

    AudioQueueRef queue = NULL;
    OSStatus status = AudioQueueNewInput(&format,
                                         AirVoiceAudioQueueInputCallback,
                                         (__bridge void *)self,
                                         NULL,
                                         NULL,
                                         0,
                                         &queue);
    if (status != noErr || queue == NULL) {
        [self deactivateAudioSessionSafely];
        pthread_mutex_unlock(&_lifecycleLock);
        if (outError) {
            *outError = AirVoiceMakeError(
                AirVoiceAudioRecorderErrorAudioQueue,
                [NSString stringWithFormat:@"AudioQueueNewInput failed (OSStatus=%d)", (int)status]);
        }
        return NO;
    }

    AudioQueueBufferRef allocatedBuffers[kAirVoiceBufferCount];
    for (int i = 0; i < kAirVoiceBufferCount; i++) {
        allocatedBuffers[i] = NULL;
    }

    for (int i = 0; i < kAirVoiceBufferCount; i++) {
        status = AudioQueueAllocateBuffer(queue, kAirVoiceBufferByteSize, &allocatedBuffers[i]);
        if (status != noErr || allocatedBuffers[i] == NULL) {
            [self disposeAudioQueueSafely:queue];
            [self deactivateAudioSessionSafely];
            pthread_mutex_unlock(&_lifecycleLock);
            if (outError) {
                *outError = AirVoiceMakeError(
                    AirVoiceAudioRecorderErrorAudioQueue,
                    [NSString stringWithFormat:@"AudioQueueAllocateBuffer failed (OSStatus=%d)", (int)status]);
            }
            return NO;
        }

        status = AudioQueueEnqueueBuffer(queue, allocatedBuffers[i], 0, NULL);
        if (status != noErr) {
            [self disposeAudioQueueSafely:queue];
            [self deactivateAudioSessionSafely];
            pthread_mutex_unlock(&_lifecycleLock);
            if (outError) {
                *outError = AirVoiceMakeError(
                    AirVoiceAudioRecorderErrorAudioQueue,
                    [NSString stringWithFormat:@"AudioQueueEnqueueBuffer failed (OSStatus=%d)", (int)status]);
            }
            return NO;
        }
    }

    dispatch_source_t timer = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_TIMER,
        0,
        0,
        dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0));
    if (timer) {
        dispatch_source_set_timer(
            timer,
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kAirVoiceMaxDurationSeconds * NSEC_PER_SEC)),
            DISPATCH_TIME_FOREVER,
            (uint64_t)(100ULL * NSEC_PER_MSEC));
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(timer, ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            [strongSelf finalizeTimeoutForGeneration:currentGen];
        });
    }

    pthread_mutex_lock(&_dataLock);
    _pcmBuffer = [[NSMutableData alloc] initWithCapacity:kAirVoiceInitialPcmCapacity];
    _audioQueue = queue;
    for (int i = 0; i < kAirVoiceBufferCount; i++) {
        _buffers[i] = allocatedBuffers[i];
    }
    _isRecording = YES;
    _acceptingAudio = YES;
    _stopping = NO;
    _timedOut = NO;
    _hasActiveSession = YES;
    _startTime = CFAbsoluteTimeGetCurrent();
    _captureEndTime = 0;
    _timeoutTimer = timer;
    pthread_mutex_unlock(&_dataLock);

    if (timer) {
        dispatch_resume(timer);
    }

    if (_levelToken != NOTIFY_TOKEN_INVALID) notify_set_state(_levelToken, 0);
    status = AudioQueueStart(queue, NULL);
    if (status != noErr) {
        pthread_mutex_lock(&_dataLock);
        [self cancelTimeoutTimerLocked];
        _isRecording = NO;
        _acceptingAudio = NO;
        _stopping = YES;
        _timedOut = NO;
        _hasActiveSession = NO;
        _pcmBuffer = nil;
        _sessionGeneration++;
        AudioQueueRef failedQueue = _audioQueue;
        _audioQueue = NULL;
        for (int i = 0; i < kAirVoiceBufferCount; i++) {
            _buffers[i] = NULL;
        }
        pthread_mutex_unlock(&_dataLock);

        [self disposeAudioQueueSafely:failedQueue];
        [self deactivateAudioSessionSafely];
        pthread_mutex_unlock(&_lifecycleLock);

        if (outError) {
            *outError = AirVoiceMakeError(
                AirVoiceAudioRecorderErrorAudioQueue,
                [NSString stringWithFormat:@"AudioQueueStart failed (OSStatus=%d)", (int)status]);
        }
        return NO;
    }

    pthread_mutex_unlock(&_lifecycleLock);
    return YES;
}

- (NSData *)stopRecordingWithDurationMs:(NSUInteger *)outDurationMs error:(NSError **)outError {
    pthread_mutex_lock(&_lifecycleLock);

    pthread_mutex_lock(&_dataLock);
    BOOL hasActiveOrTimedOutData = (_isRecording || (_timedOut && _pcmBuffer != nil));
    if (!hasActiveOrTimedOutData) {
        pthread_mutex_unlock(&_dataLock);
        pthread_mutex_unlock(&_lifecycleLock);
        if (outError) {
            *outError = AirVoiceMakeError(AirVoiceAudioRecorderErrorNotRecording, @"No active recording");
        }
        return nil;
    }

    [self cancelTimeoutTimerLocked];
    _stopping = YES;
    _isRecording = NO;
    if (_captureEndTime <= 0) {
        _captureEndTime = CFAbsoluteTimeGetCurrent();
    }

    AudioQueueRef queueToDispose = _audioQueue;
    // Keep the playback route active until AVSound finishes the end cue.
    _sessionGeneration++;
    pthread_mutex_unlock(&_dataLock);

    // Keep _audioQueue non-NULL while AudioQueueStop(inImmediate=true) synchronously flushes
    // any trailing partial buffer into handleInputCallbackWithQueue: (_stopping=YES prevents re-enqueue).
    if (queueToDispose != NULL) {
        AudioQueueStop(queueToDispose, true);
    }

    pthread_mutex_lock(&_dataLock);
    _audioQueue = NULL;
    for (int i = 0; i < kAirVoiceBufferCount; i++) {
        _buffers[i] = NULL;
    }
    _acceptingAudio = NO;
    _timedOut = NO;
    _endpointHandler = nil;
    _endpointQueue = nil;
    memset(&_vadState, 0, sizeof(_vadState));
    NSMutableData *capturedPcm = _pcmBuffer;
    _pcmBuffer = nil;
    CFAbsoluteTime startTime = _startTime;
    CFAbsoluteTime endTime = _captureEndTime;
    pthread_mutex_unlock(&_dataLock);

    if (queueToDispose != NULL) {
        AudioQueueDispose(queueToDispose, true);
    }


    pthread_mutex_unlock(&_lifecycleLock);

    NSUInteger pcmLength = capturedPcm.length;
    if (outDurationMs) {
        if (pcmLength > 0) {
            *outDurationMs = (NSUInteger)(((uint64_t)pcmLength * 1000ULL) /
                                          ((uint64_t)kAirVoiceSampleRate * (uint64_t)kAirVoiceBytesPerFrame));
        } else if (endTime > startTime && startTime > 0) {
            NSUInteger elapsedMs = (NSUInteger)((endTime - startTime) * 1000.0);
            NSUInteger maxMs = kAirVoiceMaxDurationSeconds * 1000U;
            *outDurationMs = (elapsedMs > maxMs) ? maxMs : elapsedMs;
        } else {
            *outDurationMs = 0;
        }
    }

    AVMeter meter = AVMeasure(capturedPcm.bytes, pcmLength);
    const char *failure = AVCheckPCM(pcmLength, meter);
    NSLog(@"[AVT] pcm=%lu ms=%lu peak=%u rms=%u result=%s", (unsigned long)pcmLength,
          (unsigned long)(pcmLength / 32), meter.peak, meter.rms, failure ?: "ok");
    if (failure) {
        if (outError) *outError = AirVoiceMakeError(AirVoiceAudioRecorderErrorInvalidWav,
                                                    [NSString stringWithUTF8String:failure]);
        return nil;
    }
    NSData *wavData = [[self class] buildWavDataFromPcmBytes:capturedPcm.bytes
                                                      length:pcmLength
                                                  sampleRate:kAirVoiceSampleRate];
    if (!AVValidWav(wavData.bytes, wavData.length, pcmLength)) {
        if (outError) {
            *outError = AirVoiceMakeError(AirVoiceAudioRecorderErrorInvalidWav, @"Failed to encode WAV buffer");
        }
        return nil;
    }
    return wavData;
}

- (void)cancelRecording {
    pthread_mutex_lock(&_lifecycleLock);

    pthread_mutex_lock(&_dataLock);
    [self cancelTimeoutTimerLocked];
    _stopping = YES;
    _acceptingAudio = NO;
    _isRecording = NO;
    _timedOut = NO;
    _pcmBuffer = nil;
    _endpointHandler = nil;
    _endpointQueue = nil;
    memset(&_vadState, 0, sizeof(_vadState));
    _sessionGeneration++;

    AudioQueueRef queueToDispose = _audioQueue;
    _audioQueue = NULL;
    for (int i = 0; i < kAirVoiceBufferCount; i++) {
        _buffers[i] = NULL;
    }
    BOOL shouldDeactivateSession = _hasActiveSession;
    _hasActiveSession = NO;
    pthread_mutex_unlock(&_dataLock);

    [self disposeAudioQueueSafely:queueToDispose];

    if (shouldDeactivateSession) {
        [self deactivateAudioSessionSafely];
    }

    pthread_mutex_unlock(&_lifecycleLock);
}

+ (NSData *)buildWavDataFromPcmBytes:(const void *)pcmBytes length:(NSUInteger)pcmLength sampleRate:(uint32_t)sampleRate {
    if (pcmLength > 0 && pcmBytes == NULL) {
        return nil;
    }
    if (pcmLength > (NSUInteger)(UINT32_MAX - 36U)) {
        return nil;
    }

    uint32_t effectiveRate = (sampleRate > 0U) ? sampleRate : kAirVoiceSampleRate;
    uint32_t dataSize = (uint32_t)pcmLength;
    uint32_t riffChunkSize = 36U + dataSize;
    uint32_t byteRate = effectiveRate * (uint32_t)kAirVoiceBytesPerFrame;

    NSMutableData *wavData = [NSMutableData dataWithLength:44U + pcmLength];
    if (!wavData) {
        return nil;
    }

    uint8_t *buf = (uint8_t *)wavData.mutableBytes;
    // RIFF header
    memcpy(buf + 0, "RIFF", 4);
    AirVoiceWriteLE32(buf + 4, riffChunkSize);
    memcpy(buf + 8, "WAVE", 4);

    // fmt subchunk
    memcpy(buf + 12, "fmt ", 4);
    AirVoiceWriteLE32(buf + 16, 16U); // Subchunk1Size for PCM
    AirVoiceWriteLE16(buf + 20, 1U);  // AudioFormat = 1 (Linear PCM)
    AirVoiceWriteLE16(buf + 22, kAirVoiceNumChannels);
    AirVoiceWriteLE32(buf + 24, effectiveRate);
    AirVoiceWriteLE32(buf + 28, byteRate);
    AirVoiceWriteLE16(buf + 32, kAirVoiceBytesPerFrame);
    AirVoiceWriteLE16(buf + 34, kAirVoiceBitsPerSample);

    // data subchunk
    memcpy(buf + 36, "data", 4);
    AirVoiceWriteLE32(buf + 40, dataSize);

    if (pcmLength > 0) {
        memcpy(buf + 44, pcmBytes, pcmLength);
    }

    return [wavData copy];
}

@end
