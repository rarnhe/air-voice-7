#import "AWWebServer.m"
#import "AVHTTPClient.h"
#include <assert.h>
@implementation AirVoiceTlsRequest
@end
@implementation AirVoiceTlsResponse
@end
static int calls;
@implementation AVHTTPClient
+ (AirVoiceTlsResponse *)executeRequest:(AirVoiceTlsRequest *)request {
    assert(request.publicReader);
    calls++;
    assert(!request.headers[@"Cookie"] && !request.headers[@"Authorization"]);
    AirVoiceTlsResponse *r = [AirVoiceTlsResponse new];
    r.status = 302;
    if ([request.url hasSuffix:@"/blocked"]) r.headers = @{@"location":@"https://127.0.0.1/"};
    else if ([request.url hasSuffix:@"/loop"]) r.headers = @{@"location":@"/loop"};
    else if ([request.url hasSuffix:@"/start"]) r.headers = @{@"location":@"/folder/home"};
    else {
        r.status = 200;
        r.ok = YES;
        r.headers = @{@"content-type":@"text/html; charset=utf-8"};
        r.bodyData = UTF8(@"<html><body><h1>Hello</h1><a href='next?q=1'>go</a>"
            "<script>bad()</script><img src='/pic.png' onerror='evil()'>"
            "<form>hidden text</form><a href='javascript:evil()'>no</a>"
            "<a href='http://192.168.1.1'>local</a><p>&lt;script&gt;</p></body></html>");
    }
    return r;
}
@end

static NSString *Exchange(NSString *request) {
    int pair[2];
    assert(socketpair(AF_UNIX,SOCK_STREAM,0,pair)==0);
    SendAll(pair[0],UTF8(request));
    shutdown(pair[0],SHUT_WR);
    NSString *command = nil;
    AWHandleClient(pair[1],@"127.0.0.1:8080",@"test-token",&command);
    if (command) SendAll(pair[1],UTF8(command));
    close(pair[1]);
    NSMutableData *out = [NSMutableData data];
    char bytes[1024];
    ssize_t n;
    while ((n=read(pair[0],bytes,sizeof(bytes)))>0) [out appendBytes:bytes length:n];
    close(pair[0]);
    return [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding];
}

int main(void) {
    @autoreleasepool {
        for (NSString *s in @[@"http://example.com/",@"https://example.com:8443/",@"https://printer.local/",
              @"https://u@example.com/",@"https://localhost/",@"https://[::1]/",@"https://192.168.0.1/",
              @"http://127.0.0.1:8080/",@"https://10.1.2.3/",@"https://printer.local/"]) {
            assert(!AWRoute([NSURL URLWithString:s]));
        }
        assert([AWRoute([NSURL URLWithString:@"https://example.com/a?q=1#s"]) isEqual:AW_ORIGIN @"/https/example.com/a?q=1#s"]);
        NSString *host = @" HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n";
        assert([Exchange(@"GET / HTTP/1.1\r\nHost: attacker.test\r\n\r\n") hasPrefix:@"HTTP/1.1 403"]);
        assert([Exchange([@"POST /api/chat" stringByAppendingString:host]) hasPrefix:@"HTTP/1.1 405"]);
        assert([Exchange([@"GET /https/127.0.0.1/" stringByAppendingString:host]) hasPrefix:@"HTTP/1.1 403"]);
        assert([Exchange(@"POST /start HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nX-AirVoice-Control: 1\r\n\r\n") isEqual:@"start"]);
        assert([Exchange([@"POST /start" stringByAppendingString:host]) hasPrefix:@"HTTP/1.1 405"]);
        NSString *lan = @" HTTP/1.1\r\nHost: 192.168.1.2:8080\r\nX-AirVoice-Control: 1\r\n\r\n";
        for (NSString *line in @[@"POST /start",@"POST /stop",@"POST /cancel",@"GET /health",@"GET /chat",@"POST /api/chat"])
            assert([Exchange([line stringByAppendingString:lan]) hasPrefix:@"HTTP/1.1 403"]);
        assert([Exchange(@"POST /start HTTP/1.1\r\nHost: 127.0.0.1:8080\r\nOrigin: https://example.com\r\nX-AirVoice-Control: 1\r\n\r\n") hasPrefix:@"HTTP/1.1 403"]);
        assert([Exchange([@"GET /https/example.com/" stringByAppendingString:lan]) hasPrefix:@"HTTP/1.1 403"]);
        assert(!calls);
        NSString *page = Exchange([@"GET /https/example.com/start" stringByAppendingString:host]);
        assert(![page containsString:@"127.0.0.1"]);
        assert([page hasPrefix:@"HTTP/1.1 200"] && calls==2);
        for (NSString *s in @[@"<h1>Hello</h1>",@"&lt;script&gt;",@"/https/example.com/folder/next?q=1",@"/https/example.com/pic.png"])
            assert([page containsString:s]);
        for (NSString *s in @[@"bad()",@"<script>",@"evil()",@"hidden text",@"192.168.1.1",@"onerror"])
            assert(![page containsString:s]);
        assert([Exchange([@"GET /https/example.com/blocked" stringByAppendingString:host]) hasPrefix:@"HTTP/1.1 502"]);
        assert(calls==3);
        assert([Exchange([@"GET /https/example.com/loop" stringByAppendingString:host]) hasPrefix:@"HTTP/1.1 502"]);
        assert(calls==8);
        NSLog(@"AirWeb7 gateway tests passed");
    }
    return 0;
}
