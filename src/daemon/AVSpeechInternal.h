#pragma once
#import "AVHTTPClient.h"
NSString *Trim(id value);
NSString *Option(NSDictionary *config, NSArray *keys, NSString *fallback);
NSString *Replace(NSString *text, NSString *pattern, NSString *replacement);
NSString *Prompt(NSString *text, NSDictionary *config);
NSDictionary *Post(AirVoiceTlsRequest *request, NSString *key, NSInteger timeout);
id AVParseConfigJsonData(NSData *data);
NSDictionary *AVAssist(NSDictionary *config, NSString *prompt, NSArray *history, NSString *key, NSURL *source, NSInteger timeout, NSDictionary *plain);
