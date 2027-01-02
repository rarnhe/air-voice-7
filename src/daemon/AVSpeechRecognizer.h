#import <Foundation/Foundation.h>

@interface AVSpeechRecognizer : NSObject
@property (atomic) BOOL cancelled;
- (NSDictionary *)recognize:(NSData *)wav config:(NSDictionary *)config;
- (NSDictionary *)recognize:(NSData *)wav config:(NSDictionary *)config siri:(BOOL)siri history:(NSArray *)history;
@end
