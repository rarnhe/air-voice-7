#import <Foundation/Foundation.h>

extern NSString * const AirVoiceAudioRecorderErrorDomain;

@interface AV7AudioRecorder : NSObject
+ (instancetype)sharedRecorder;
@property (nonatomic, readonly, getter=isRecording) BOOL recording;
// Shared by both cues and the capture queue. Release after the end cue.
- (BOOL)prepareAudioSession:(NSError **)error;
- (void)releaseIdleAudioSession;
- (BOOL)startRecording:(NSError **)outError;
- (void)setEndpointHandler:(dispatch_block_t)handler queue:(dispatch_queue_t)queue;
- (NSData *)stopRecordingWithDurationMs:(NSUInteger *)outDurationMs error:(NSError **)outError;
- (void)cancelRecording;
// 纯内存 RIFF/WAV 封装辅助函数（便于单元测试校验 44 字节 WAV 头）
+ (NSData *)buildWavDataFromPcmBytes:(const void *)pcmBytes length:(NSUInteger)pcmLength sampleRate:(uint32_t)sampleRate;
@end
