#import <Foundation/Foundation.h>

@interface AirVoiceTlsResponse : NSObject
@property (nonatomic, assign) BOOL ok;
@property (nonatomic, assign) NSInteger status;
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *headers;
@property (nonatomic, strong) NSData *bodyData;
@property (nonatomic, copy) NSString *bodyText;
@property (nonatomic, copy) NSString *errorMessage;
@end

@interface AirVoiceTlsRequest : NSObject
@property(nonatomic,assign) BOOL publicReader;
@property (nonatomic, copy) NSString *method;          // "GET", "POST", etc.
@property (nonatomic, copy) NSString *url;             // Full https:// or http:// URL
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *headers;
@property (nonatomic, strong) NSData *bodyData;        // Raw body or JSON UTF-8 bytes
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *multipartFields;
@property (nonatomic, copy) NSString *multipartFieldName; // e.g. "file"
@property (nonatomic, copy) NSString *multipartFileName;  // e.g. "speech.wav"
@property (nonatomic, copy) NSString *multipartMimeType;  // e.g. "audio/wav"
@property (nonatomic, strong) NSData *multipartFileData;  // In-memory WAV NSData (zero disk write!)
@property (nonatomic, copy) NSString *caCertPath;         // Defaults to /var/mobile/Library/AirVoice7/cacert.pem
@property (nonatomic, assign) NSInteger timeoutMs;        // Default 15000ms
@end

@interface AVHTTPClient : NSObject
+ (AirVoiceTlsResponse *)executeRequest:(AirVoiceTlsRequest *)request;
@end
