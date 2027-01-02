#pragma once
#import <Foundation/Foundation.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif
#import "AVProtocol.h"
@interface NSObject (AirVoicePrivateUIKitAndSB)
+ (instancetype)sharedInstance;
+ (instancetype)activeInstance;
- (id)model;
- (BOOL)isEditing;
- (id)icon;
- (void)setHighlighted:(BOOL)highlighted;
- (id)expectedIconForDisplayIdentifier:(NSString *)identifier;
- (NSString *)applicationBundleID;
- (NSString *)leafIdentifier;
- (void)reloadIconImagePurgingImageCache:(BOOL)purge;
- (void)insertText:(NSString *)text;
- (void)returnToKeyboard;
- (void)finishReturnToKeyboard;
- (id)delegate;
- (id)speechDelegate;
- (id)inputDelegate;
- (void)dictationConnectionSpeechRecordingWillBegin:(id)connection;
- (void)dictationConnectionSpeechRecordingDidBegin:(id)connection;
- (void)dictationConnectionSpeechRecordingDidEnd:(id)connection;
- (void)dictationConnectionSpeechRecordingDidCancel:(id)connection;
- (void)assistantConnectionSpeechRecordingWillBegin:(id)connection;
- (void)assistantConnectionSpeechRecordingDidBegin:(id)connection;
- (void)assistantConnectionSpeechRecordingDidEnd:(id)connection;
- (void)assistantConnectionSpeechRecordingDidCancel:(id)connection;
- (void)assistantConnection:(id)connection receivedCommand:(id)command;
- (void)assistantConnectionRequestFinished:(id)connection;
- (void)setText:(NSString *)text;
- (void)setSpeakableText:(NSString *)text;
- (void)setAceId:(NSString *)aceId;
- (void)setDialogPhase:(NSString *)dialogPhase;
- (void)setViews:(NSArray *)views;
@end

dispatch_queue_t AirVoiceNetQueue(void);
void SyncNotifyStates(uint64_t val);
BOOL IsAirVoiceEnabled(void);
NSString *AirVoicePortBadge(void);
BOOL ReadDiskState(void);
BOOL IsTargetIcon(__unsafe_unretained id icon);
void RefreshSpringBoardIcon(void);
void ToggleInPlace(void);
BOOL IsRecordingActive(void);
BOOL IsSiriRecordingActive(void);
BOOL IsSiriSessionActive(void);
BOOL HandleAFStartSpeech(id conn, BOOL controlsReady);
void CancelBackgroundRecordingOnly(void);
BOOL AVHandleControl(id conn, unsigned tag);
void HandleAFSiriStartSpeech(__unsafe_unretained id conn);
void HandleAFSiriStopSpeech(__unsafe_unretained id conn);
void HandleAFSiriAutoEndpoint(void);
void HandleAFSiriCancelOrReset(__unsafe_unretained id conn);
void CancelSiriSessionIfActive(void);
