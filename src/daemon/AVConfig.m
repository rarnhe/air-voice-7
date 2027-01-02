#import "AVSpeechInternal.h"

NSString *Option(NSDictionary *config, NSArray *keys, NSString *fallback) {
    for (NSString *key in keys) {
        NSString *value = Trim(config[key]);
        if (value.length) return value;
    }
    return fallback;
}

id AVParseConfigJsonData(NSData *data) {
    if (!data.length) return nil;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    if (data.length >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
        data = [data subdataWithRange:NSMakeRange(3, data.length - 3)];
    }
    if (!data.length) return nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (parsed) return parsed;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text.length) return nil;
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@",\\s*([}\\]])" options:0 error:NULL];
    NSString *cleaned = re ? [re stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:@"$1"] : text;
    NSData *cleanData = [cleaned dataUsingEncoding:NSUTF8StringEncoding];
    return cleanData.length ? [NSJSONSerialization JSONObjectWithData:cleanData options:0 error:NULL] : nil;
}
