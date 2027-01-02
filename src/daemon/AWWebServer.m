#import "AWGateway.h"
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <notify.h>
#include <sys/socket.h>
#include <unistd.h>

static NSData *UTF8(NSString *s) { return [s dataUsingEncoding:NSUTF8StringEncoding]; }

static void SendAll(int fd, NSData *data) {
    const char *p = data.bytes;
    NSUInteger left = data.length;
    while (left) {
        ssize_t n = send(fd,p,left,0);
        if (n <= 0) return;
        left -= n;
        p += n;
    }
}

static void Reply(int fd, int status, NSString *type, NSData *data, BOOL chat) {
    if (!data) {
        status = 502;
        type = @"text/plain; charset=utf-8";
        data = UTF8(@"读取失败。请检查网络、证书、允许的网站和内容格式，聊天还需要配置 API。");
    }
    NSString *policy = chat ? @"script-src 'unsafe-inline'; connect-src 'self'" : @"script-src 'none'; img-src 'self'";
    NSString *head = [NSString stringWithFormat:
        @"HTTP/1.1 %d %@\r\nContent-Type: %@\r\nContent-Length: %lu\r\nConnection: close\r\n"
        "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\n"
        "Referrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; "
        "base-uri 'none'; form-action 'none'; frame-ancestors 'none'; %@\r\n\r\n",
        status,status==200 ? @"OK" : @"Error",type,(unsigned long)data.length,policy];
    SendAll(fd,UTF8(head));
    SendAll(fd,data);
}

void AWHandleClient(int fd, NSString *host, NSString *session, NSString **command) {
    NSMutableData *raw = [NSMutableData data];
    char buf[4096];
    NSRange end;
    NSData *marker = UTF8(@"\r\n\r\n");
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:6];
    do {
        if (raw.length >= 16384 || deadline.timeIntervalSinceNow <= 0) return;
        ssize_t n = recv(fd,buf,sizeof(buf),0);
        if (n <= 0) return;
        [raw appendBytes:buf length:n];
        end = [raw rangeOfData:marker options:0 range:NSMakeRange(0,raw.length)];
    } while (end.location == NSNotFound);
    NSString *head = [[NSString alloc] initWithBytes:raw.bytes length:end.location encoding:NSISOLatin1StringEncoding];
    NSArray *lines = [head componentsSeparatedByString:@"\r\n"];
    NSArray *parts = [lines.firstObject componentsSeparatedByString:@" "];
    if (parts.count!=3 || ![parts[2] isEqual:@"HTTP/1.1"]) return;
    NSString *path = parts[1];
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    for (NSUInteger i=1; i<lines.count; ++i) {
        NSString *line = lines[i];
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location==NSNotFound || !colon.location) return;
        NSString *key = [[line substringToIndex:colon.location] lowercaseString];
        if (headers[key]) return;
        headers[key] = [[line substringFromIndex:NSMaxRange(colon)] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    }
    NSString *plain = @"text/plain; charset=utf-8";
    NSString *html = @"text/html; charset=utf-8";
    BOOL control = !headers[@"origin"] && [headers[@"x-airvoice-control"] isEqual:@"1"];
    // USB forwarding may use a different host-side loopback port.
    BOOL forwarded = control && [headers[@"host"] hasPrefix:@"127.0.0.1:"];
    if ((!forwarded && ![headers[@"host"] isEqual:host]) || headers[@"transfer-encoding"] ||
        (headers[@"origin"] && ![headers[@"origin"] isEqual:AW_ORIGIN])) {
        Reply(fd,403,plain,UTF8(@"Forbidden"),NO);
        return;
    }
    if (control && (!headers[@"content-length"] || [headers[@"content-length"] isEqual:@"0"])) {
        if ([parts[0] isEqual:@"GET"] && ([path isEqual:@"/health"] || [path isEqual:@"/api/health"]))
            *command = @"health";
        if ([parts[0] isEqual:@"POST"] && [@[@"/start",@"/stop",@"/cancel",@"/siri/start",@"/siri/stop",@"/siri/reset"] containsObject:path])
            *command = [path substringFromIndex:1];
        if (*command) return;
    }
    if ([parts[0] isEqual:@"POST"] && [path isEqual:@"/api/chat"] &&
        [headers[@"origin"] isEqual:AW_ORIGIN] && [headers[@"x-airweb-session"] isEqual:session] &&
        [headers[@"content-type"] isEqual:@"application/json"]) {
        NSInteger len = [headers[@"content-length"] integerValue];
        if (len<=0 || len>65536 || ![headers[@"content-length"] isEqual:@(len).stringValue]) return;
        [raw replaceBytesInRange:NSMakeRange(0,NSMaxRange(end)) withBytes:NULL length:0];
        while (raw.length < (NSUInteger)len) {
            if (deadline.timeIntervalSinceNow <= 0) return;
            ssize_t n = recv(fd,buf,sizeof(buf),0);
            if (n<=0) return;
            [raw appendBytes:buf length:n];
        }
        if (raw.length == (NSUInteger)len) Reply(fd,200,plain,AWChat(raw),NO);
        return;
    }
    if (![parts[0] isEqual:@"GET"]) { Reply(fd,405,plain,UTF8(@"Read only"),NO); return; }
    if ([path isEqual:@"/"]) {
        Reply(fd,200,html,UTF8(@"<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'><title>AirWeb7</title>"
          "<style>body{font:18px/1.5 Helvetica;color:#143653;max-width:36em;margin:auto;padding:24px}a{color:#1463bd;display:block;padding:12px 0;border-bottom:1px solid #ddd}</style>"
          "<h1>AirWeb7</h1>公开网页 · 只读模式<a href='/chat'>DeepSeek 本地聊天</a><a href='/https/example.com/'>Example Domain</a>"
          "<a href='/https/www.iana.org/'>IANA</a><a href='/https/www.rfc-editor.org/rfc/rfc9110.html'>HTTP 规范</a>"
          "<a href='/https/www.w3.org/'>W3C</a><a href='/https/www.deepseek.com/'>DeepSeek 官网静态内容</a>"),NO);
    } else if ([path isEqual:@"/chat"]) {
        NSString *page = [NSString stringWithContentsOfFile:@"/Applications/AirWeb7.app/chat.html" encoding:NSUTF8StringEncoding error:NULL];
        Reply(fd,200,html,UTF8([page stringByReplacingOccurrencesOfString:@"__SESSION__" withString:session]),YES);
    } else {
        NSURL *url = AWTarget(path);
        if (!url) { Reply(fd,403,plain,UTF8(@"Site not enabled"),NO); return; }
        NSString *mime = nil;
        static dispatch_semaphore_t slots;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ slots = dispatch_semaphore_create(4); });
        if (dispatch_semaphore_wait(slots,DISPATCH_TIME_NOW)) {
            Reply(fd,503,plain,UTF8(@"Reader busy"),NO);
            return;
        }
        NSData *data;
        @try { data = AWLoad(url,&mime); }
        @finally { dispatch_semaphore_signal(slots); }
        Reply(fd,200,mime,data,NO);
    }
}
