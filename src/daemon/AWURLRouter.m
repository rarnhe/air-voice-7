#import "AWGateway.h"

// Keep the authority grammar identical at the navigation and network boundaries.
// No wildcards, IP literals, userinfo, alternate ports or encoded hostnames.
static NSString *Tail(NSURL *url) {
    NSString *s = url.absoluteURL.absoluteString;
    if (!s.length || s.length > 4096 || ![s.lowercaseString hasPrefix:@"https://"] ||
        [s rangeOfCharacterFromSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].location != NSNotFound ||
        [s rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound ||
        [s rangeOfString:@"\\"].location != NSNotFound) return nil;
    NSString *tail = [s substringFromIndex:8];
    NSRange sep = [tail rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/?#"]];
    NSUInteger n = sep.location == NSNotFound ? tail.length : sep.location;
    NSString *host = [[tail substringToIndex:n] lowercaseString];
    if (![host isEqual:url.host.lowercaseString] || host.length > 253) return nil;
    NSArray *labels = [host componentsSeparatedByString:@"."];
    if (labels.count < 2 || [host hasSuffix:@".home.arpa"] ||
        [@[@"local",@"localhost",@"lan",@"home",@"internal",@"invalid",@"test",@"onion"] containsObject:labels.lastObject]) return nil;
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789-"] invertedSet];
    for (NSString *label in labels) {
        if (!label.length || label.length > 63 || [label hasPrefix:@"-"] || [label hasSuffix:@"-"] ||
            [label rangeOfCharacterFromSet:invalid].location != NSNotFound) return nil;
    }
    if (![[NSCharacterSet lowercaseLetterCharacterSet] characterIsMember:[labels.lastObject characterAtIndex:0]]) return nil;
    NSString *suffix = [tail substringFromIndex:n];
    return [NSString stringWithFormat:@"%@%@%@", host, [suffix hasPrefix:@"/"] ? @"" : @"/", suffix];
}

NSString *AWRoute(NSURL *url) {
    NSString *tail = Tail(url);
    return tail ? [AW_ORIGIN @"/https/" stringByAppendingString:tail] : nil;
}

NSURL *AWTarget(NSString *path) {
    if (![path hasPrefix:@"/https/"]) return nil;
    NSURL *url = [NSURL URLWithString:[@"https://" stringByAppendingString:[path substringFromIndex:7]]];
    NSString *tail = Tail(url);
    return tail ? [NSURL URLWithString:[@"https://" stringByAppendingString:tail]] : nil;
}

BOOL AWLinkedSite(NSURL *url) {
    return [@[@"example.com", @"www.iana.org", @"www.rfc-editor.org", @"www.w3.org",
              @"deepseek.com", @"www.deepseek.com"] containsObject:url.host.lowercaseString];
}
