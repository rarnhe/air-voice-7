#import "AWGateway.h"
#import "AVHTTPClient.h"
#include <zlib.h>

static NSData *Decoded(AirVoiceTlsResponse *r) {
    NSString *encoding = [r.headers[@"content-encoding"] lowercaseString];
    if (!encoding.length || [encoding isEqual:@"identity"]) return r.bodyData;
    if (![encoding isEqual:@"gzip"] || !r.bodyData.length) return nil;
    z_stream z = {0};
    z.next_in = (Bytef *)r.bodyData.bytes;
    z.avail_in = (uInt)r.bodyData.length;
    if (inflateInit2(&z, 16 + MAX_WBITS) != Z_OK) return nil;
    NSMutableData *data = [NSMutableData dataWithLength:2*1024*1024];
    z.next_out = data.mutableBytes;
    z.avail_out = (uInt)data.length;
    int rc = inflate(&z,Z_FINISH);
    inflateEnd(&z);
    if (rc != Z_STREAM_END) return nil;
    data.length = z.total_out;
    return data;
}

NSData *AWLoad(NSURL *url, NSString **mime) {
    for (int hop = 0; hop <= 4 && AWRoute(url); hop++) {
        AirVoiceTlsRequest *req = [AirVoiceTlsRequest new];
        req.publicReader = YES;
        req.url = url.absoluteString;
        req.timeoutMs = 10000;
        req.headers = @{@"Accept-Encoding":@"gzip", @"Accept":@"text/html,text/plain,image/png,image/jpeg,image/gif"};
        AirVoiceTlsResponse *r = [AVHTTPClient executeRequest:req];
        if ([@[@301,@302,@303,@307,@308] containsObject:@(r.status)]) {
            NSString *location = r.headers[@"location"];
            if (!location.length) return nil;
            url = [NSURL URLWithString:location relativeToURL:url].absoluteURL;
            continue;
        }
        if (!r.ok) return nil;
        NSData *data = Decoded(r);
        if (!data.length) return nil;
        NSString *type = [[r.headers[@"content-type"] componentsSeparatedByString:@";"].firstObject lowercaseString];
        if ([type isEqual:@"text/html"]) {
            *mime = @"text/html; charset=utf-8";
            return [AWReader(data,url) dataUsingEncoding:NSUTF8StringEncoding];
        }
        if ([type isEqual:@"text/plain"]) {
            *mime = @"text/plain; charset=utf-8";
            return data;
        }
        const unsigned char *b = data.bytes;
        if (data.length >= 8 && (([type isEqual:@"image/png"] && !memcmp(b,"\x89PNG\r\n\x1a\n",8)) ||
            ([type isEqual:@"image/jpeg"] && b[0]==255 && b[1]==216 && b[2]==255) ||
            ([type isEqual:@"image/gif"] && (!memcmp(b,"GIF89a",6) || !memcmp(b,"GIF87a",6))))) {
            *mime = type;
            return data;
        }
        return nil;
    }
    return nil;
}

NSData *AWChat(NSData *input) {
    NSData *cfg = [NSData dataWithContentsOfFile:@"/var/mobile/Library/AirWeb7/config.json"];
    id config = cfg ? [NSJSONSerialization JSONObjectWithData:cfg options:0 error:NULL] : nil;
    if (![config isKindOfClass:[NSDictionary class]]) return nil;
    NSString *key = config[@"apiKey"], *model = config[@"model"];
    if (![key isKindOfClass:[NSString class]] || !key.length ||
        ![model isKindOfClass:[NSString class]] || !model.length) return nil;
    id messages = [NSJSONSerialization JSONObjectWithData:input options:0 error:NULL];
    if (![messages isKindOfClass:[NSArray class]] || ![messages count] || [messages count]>15) return nil;
    for (id item in messages) {
        if (![item isKindOfClass:[NSDictionary class]] || [item count]!=2 ||
            ![@[@"user",@"assistant"] containsObject:item[@"role"]] ||
            ![item[@"content"] isKindOfClass:[NSString class]]) return nil;
    }
    AirVoiceTlsRequest *req = [AirVoiceTlsRequest new];
    req.publicReader = YES;
    req.method = @"POST";
    req.url = @"https://api.deepseek.com/chat/completions";
    req.timeoutMs = 45000;
    req.headers = @{@"Authorization":[@"Bearer " stringByAppendingString:key],@"Content-Type":@"application/json"};
    req.bodyData = [NSJSONSerialization dataWithJSONObject:@{@"model":model,@"messages":messages,@"stream":@NO} options:0 error:NULL];
    AirVoiceTlsResponse *r = [AVHTTPClient executeRequest:req];
    if (!r.ok || !r.bodyData.length) return nil;
    id json = [NSJSONSerialization JSONObjectWithData:r.bodyData options:0 error:NULL];
    id choices = [json isKindOfClass:[NSDictionary class]] ? json[@"choices"] : nil;
    id first = [choices isKindOfClass:[NSArray class]] ? [choices firstObject] : nil;
    id msg = [first isKindOfClass:[NSDictionary class]] ? first[@"message"] : nil;
    id text = [msg isKindOfClass:[NSDictionary class]] ? msg[@"content"] : nil;
    return [text isKindOfClass:[NSString class]] ? [text dataUsingEncoding:NSUTF8StringEncoding] : nil;
}
