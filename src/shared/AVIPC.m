#import "AVProtocol.h"
#include <sys/select.h>
#include <notify.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <string.h>
#include <stdio.h>
#include <math.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <arpa/inet.h>
#include <netinet/in.h>
static uint64_t gIpcSeq = 0;
#pragma mark - Compact POSIX Loopback HTTP + Sandbox Plist Fallback

int ConnectLoopback(int timeoutMs, int *outErrno) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) { if (outErrno) *outErrno = errno; return -1; }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct timeval tv = { timeoutMs / 1000, (timeoutMs % 1000) * 1000 };
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    struct sockaddr_in addr = { 0 };
    addr.sin_family = AF_INET;
    addr.sin_port = htons(APP_DEFAULT_PORT);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        if (outErrno) *outErrno = errno;
        close(fd);
        return -1;
    }
    return fd;
}

__attribute__((noinline))
static BOOL ParseResponseObj(id obj, const char *path, NSString **outText, NSString **outRawText) {
    if (![obj isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *d = (NSDictionary *)obj;
    if ([d[@"status"] isEqual:@"error"]) {
        NSLog(@"[AVT] %s err=%@", path, d[@"error"] ?: @"?");
        return NO;
    }
    const char *cmd = path[0] == '/' ? path + 1 : path;
    NSString *expected = cmd[0] == 'c' ? @"cancelled"
                       : (!strcmp(cmd, "start") || !strcmp(cmd, "siri/start")) ? @"recording"
                       : !strcmp(cmd, "siri/reset") ? @"reset"
                       : @"ok";
    if (![d[@"status"] isEqual:expected]) return NO;
    if (outText && [d[@"text"] isKindOfClass:[NSString class]]) *outText = d[@"text"];
    if (outRawText && [d[@"rawText"] isKindOfClass:[NSString class]]) *outRawText = d[@"rawText"];
    return YES;
}

__attribute__((noinline))
static BOOL SendPlistFallbackCommand(const char *cmd, int timeoutMs, NSString **outText, NSString **outRawText) {
    uint64_t seq = ++gIpcSeq;
    NSDictionary *request = @{@"cmd":[NSString stringWithUTF8String:cmd], @"seq":@(seq)};
    if (![request writeToFile:@AIRVOICE_IPC_CMD_PLIST atomically:YES]) return NO;
    notify_post(AIRVOICE_NOTIFY_IPC_CMD);
    if (cmd[0] == 'c') return YES;

    for (int i = 0; i < timeoutMs / 40; i++) {
        NSDictionary *reply = [NSDictionary dictionaryWithContentsOfFile:@AIRVOICE_IPC_REPLY_PLIST];
        if (reply && [reply[@"seq"] unsignedLongLongValue] == seq) {
            return ParseResponseObj(reply, cmd, outText, outRawText);
        }
        usleep(40000);
    }
    return NO;
}

__attribute__((noinline))
BOOL SendLoopbackPostEx(const char *path, int timeoutMs, BOOL allowFallback, NSString **outText, NSString **outRawText) {
    int errCode = 0;
    int fd = ConnectLoopback(timeoutMs, &errCode);
    if (fd < 0) {
        if (allowFallback && (errCode == EACCES || errCode == EPERM)) {
            return SendPlistFallbackCommand(path + 1, timeoutMs, outText, outRawText);
        }
    } else {
        char req[192];
        int reqLen = snprintf(req, sizeof(req), "POST %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nX-AirVoice-Control: 1\r\nConnection: close\r\nContent-Length: 0\r\n\r\n", path, APP_DEFAULT_PORT);
        if (reqLen <= 0 || (size_t)reqLen >= sizeof(req)) { close(fd); return NO; }
        ssize_t sn = send(fd, req, (size_t)reqLen, 0);
        char buf[16384];
        size_t len = 0;
        ssize_t n = 0;
        if (sn == reqLen) {
            while (len < sizeof(buf) - 1 && (n = recv(fd, buf + len, sizeof(buf) - 1 - len, 0)) > 0) len += (size_t)n;
        }
        errCode = (sn != reqLen || n < 0) ? errno : 0;
        close(fd);

        char *sep = (len > 0) ? (buf[len] = '\0', strstr(buf, "\r\n\r\n")) : NULL;
        if (sep) {
            char *body = sep + 4;
            id obj = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytesNoCopy:body length:len - (size_t)(body - buf) freeWhenDone:NO]
                                                     options:0
                                                       error:nil];
            return ParseResponseObj(obj, path, outText, outRawText);
        }
    }
    NSLog(@"[AVT] %s io=%d", path, errCode);
    return NO;
}

BOOL SendLoopbackPost(const char *path, int timeoutMs, BOOL allowFallback, NSString **outText) {
    return SendLoopbackPostEx(path, timeoutMs, allowFallback, outText, nil);
}
