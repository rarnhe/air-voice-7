#import "AVSpeechRecognizer.h"
#import "AVConstants.h"
#import "AVSpeechInternal.h"

NSDictionary *Post(AirVoiceTlsRequest *request, NSString *key, NSInteger timeout) {
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    key = Replace(key, @"(?i)^Bearer\\s+", @"");
    if ([key rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound) return nil;
    if (key.length) headers[@"Authorization"] = [@"Bearer " stringByAppendingString:key];
    if (request.bodyData) headers[@"Content-Type"] = @"application/json; charset=utf-8";
    request.method = @"POST";
    request.headers = headers;
    request.timeoutMs = timeout;
    request.caCertPath = [NSFileManager.defaultManager isReadableFileAtPath:@APP_CACERT_FILE]
        ? @APP_CACERT_FILE : @APP_BUNDLE_PATH "/daemon/cacert.pem";
    AirVoiceTlsResponse *response = [AVHTTPClient executeRequest:request];
    if (!response.ok || response.status < 200 || response.status >= 300) {
        return @{@"failure":[NSString stringWithFormat:@"ASR HTTP %ld", (long)response.status]};
    }
    NSData *data = [response.bodyText dataUsingEncoding:NSUTF8StringEncoding];
    id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    if ([json isKindOfClass:NSDictionary.class]) return json;
    return json ? nil : @{@"text":response.bodyText ?: @""};
}

@implementation AVSpeechRecognizer
- (NSDictionary *)recognize:(NSData *)wav config:(NSDictionary *)config {
    return [self recognize:wav config:config siri:NO history:nil];
}

- (NSDictionary *)recognize:(NSData *)wav config:(NSDictionary *)config siri:(BOOL)siri history:(NSArray *)history {
    id limit = config[@"timeoutMs"] ?: config[@"timeout_ms"];
    NSInteger timeout = [limit isKindOfClass:NSNumber.class] ? [limit integerValue] : 0;
    timeout = timeout > 0 ? MIN(timeout, 15000) : 15000;
    AirVoiceTlsRequest *asr = [AirVoiceTlsRequest new];
    asr.url = Option(config, @[@"asrUrl",@"asr_url"], @"https://api.siliconflow.cn/v1/audio/transcriptions");
    NSString *key = Option(config, @[@"asrApiKey",@"asr_api_key",@"apiKey",@"api_key"], @"");
    if (!key.length && [[NSURL URLWithString:asr.url].host.lowercaseString hasPrefix:@"api.siliconflow."])
        return @{@"status":@"error", @"error":@"Missing asrApiKey"};
    asr.multipartFields = @{@"model":Option(config, @[@"asrModel",@"asr_model"], @"FunAudioLLM/SenseVoiceSmall")};
    asr.multipartFileData = wav;
    asr.multipartFieldName = @"file";
    asr.multipartFileName = @"speech.wav";
    asr.multipartMimeType = @"audio/wav";
    NSDictionary *result = self.cancelled ? nil : Post(asr, key, timeout);
    NSString *text = Trim(Replace(Replace(Trim(result[@"text"]), @"<\\|[^|>]+\\|>", @""), @"\\s+", @" "));
    if (!text.length) return @{@"status":@"error", @"error":Trim(result[@"failure"]).length ?
        Trim(result[@"failure"]) : @"No usable speech"};
    if (!siri || self.cancelled) {
        return @{@"status":@"ok", @"mode":@"dictation", @"text":text};
    }

    NSDictionary *siriFallback = @{@"status":@"ok", @"mode":@"siri", @"rawText":text, @"text":text, @"continueListening":@YES};
    return AVAssist(config, text, history, key, [NSURL URLWithString:asr.url], timeout, siriFallback);
}
@end
