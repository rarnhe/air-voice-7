#import "AVHTTPClient.h"

#if defined(__has_include)
#if __has_include("AVConstants.h")
#import "AVConstants.h"
#endif
#endif

#ifndef APP_CACERT_FILE
#define APP_CACERT_FILE "/var/mobile/Library/AirVoice7/cacert.pem"
#endif

#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include "AWAddress.h"
#define AW_MAX_BODY (2 * 1024 * 1024)
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

#ifdef __APPLE__
#include <mach/mach_time.h>
#else
#include <time.h>
#endif

#include "mbedtls/ctr_drbg.h"
#include "mbedtls/entropy.h"
#include "mbedtls/error.h"
#include "mbedtls/ssl.h"
#include "mbedtls/x509_crt.h"
#include "psa/crypto.h"

#define AIRVOICE_DEFAULT_TIMEOUT_MS 15000
#define AIRVOICE_MAX_HEADER_BYTES (128 * 1024)
#define AIRVOICE_READ_CHUNK_BYTES 16384

@implementation AirVoiceTlsResponse
@end

@implementation AirVoiceTlsRequest
@end

#pragma mark - Monotonic Clock Helpers

#ifdef __APPLE__
static mach_timebase_info_data_t gMachTimebase;
static pthread_once_t gMachTimebaseOnce = PTHREAD_ONCE_INIT;

static void AirVoiceInitMachTimebase(void) {
    mach_timebase_info(&gMachTimebase);
}

static int64_t AirVoiceNowMs(void) {
    pthread_once(&gMachTimebaseOnce, AirVoiceInitMachTimebase);
    uint64_t ticks = mach_absolute_time();
    if (gMachTimebase.denom == 0) {
        return 0;
    }
    uint64_t denom = gMachTimebase.denom;
    uint64_t numer = gMachTimebase.numer;
    uint64_t ns = (ticks / denom) * numer + ((ticks % denom) * numer) / denom;
    return (int64_t)(ns / 1000000ULL);
}
#else
static int64_t AirVoiceNowMs(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000LL);
}
#endif

#pragma mark - Global PSA / Entropy / CA Store

static pthread_once_t gPsaInitOnce = PTHREAD_ONCE_INIT;
static psa_status_t gPsaInitStatus = PSA_ERROR_GENERIC_ERROR;

static void AirVoiceInitPsaOnce(void) {
    gPsaInitStatus = psa_crypto_init();
}

static pthread_mutex_t gRngMutex = PTHREAD_MUTEX_INITIALIZER;
static BOOL gRngInitialized = NO;
static mbedtls_entropy_context gEntropy;
static mbedtls_ctr_drbg_context gCtrDrbg;

static BOOL AirVoiceEnsureRngInitialized(NSString **outError) {
    pthread_once(&gPsaInitOnce, AirVoiceInitPsaOnce);
    if (gPsaInitStatus != PSA_SUCCESS) {
        if (outError) {
            *outError = [NSString stringWithFormat:@"psa_crypto_init failed (%d)", (int)gPsaInitStatus];
        }
        return NO;
    }

    pthread_mutex_lock(&gRngMutex);
    if (!gRngInitialized) {
        mbedtls_entropy_init(&gEntropy);
        mbedtls_ctr_drbg_init(&gCtrDrbg);
        const char *pers = "AirVoice7TLS";
        int ret = mbedtls_ctr_drbg_seed(&gCtrDrbg,
                                        mbedtls_entropy_func,
                                        &gEntropy,
                                        (const unsigned char *)pers,
                                        strlen(pers));
        if (ret != 0) {
            char errBuf[128];
            mbedtls_strerror(ret, errBuf, sizeof(errBuf));
            mbedtls_ctr_drbg_free(&gCtrDrbg);
            mbedtls_entropy_free(&gEntropy);
            pthread_mutex_unlock(&gRngMutex);
            if (outError) {
                *outError = [NSString stringWithFormat:@"ctr_drbg_seed failed (-0x%04x: %s)", (unsigned int)(-ret), errBuf];
            }
            return NO;
        }
        gRngInitialized = YES;
    }
    pthread_mutex_unlock(&gRngMutex);
    return YES;
}

static int AirVoiceRngCallback(void *ctx, unsigned char *output, size_t outputLen) {
    (void)ctx;
    pthread_mutex_lock(&gRngMutex);
    int ret = mbedtls_ctr_drbg_random(&gCtrDrbg, output, outputLen);
    pthread_mutex_unlock(&gRngMutex);
    return ret;
}

@interface AirVoiceCaStore : NSObject {
@public
    mbedtls_x509_crt _crt;
}
@property (nonatomic, copy) NSString *path;
@property (nonatomic, assign) time_t mtime;
@property (nonatomic, assign) off_t fileSize;
@end

@implementation AirVoiceCaStore
- (instancetype)init {
    self = [super init];
    if (self) {
        mbedtls_x509_crt_init(&_crt);
    }
    return self;
}

- (void)dealloc {
    mbedtls_x509_crt_free(&_crt);
}
@end

static pthread_mutex_t gCaMutex = PTHREAD_MUTEX_INITIALIZER;
static AirVoiceCaStore *gCachedCaStore = nil;

static NSString *AirVoiceResolveCaCertPath(NSString *requestedPath) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (requestedPath.length > 0) {
        return requestedPath;
    }
    NSString *defaultPath = @APP_CACERT_FILE;
    if ([fm fileExistsAtPath:defaultPath]) {
        return defaultPath;
    }
    NSString *bundleCa = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"daemon/cacert.pem"];
    if (bundleCa.length > 0 && [fm fileExistsAtPath:bundleCa]) {
        return bundleCa;
    }
    NSString *bundleRootCa = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"cacert.pem"];
    if (bundleRootCa.length > 0 && [fm fileExistsAtPath:bundleRootCa]) {
        return bundleRootCa;
    }
    return defaultPath;
}

static AirVoiceCaStore *AirVoiceLoadCaStore(NSString *requestedPath, NSString **outError) {
    NSString *resolvedPath = AirVoiceResolveCaCertPath(requestedPath);
    const char *cPath = [resolvedPath UTF8String];
    if (!cPath) {
        if (outError) *outError = @"Invalid CA certificate path";
        return nil;
    }

    struct stat st;
    if (stat(cPath, &st) != 0) {
        if (outError) {
            *outError = [NSString stringWithFormat:@"CA bundle not found at %@ (%s)", resolvedPath, strerror(errno)];
        }
        return nil;
    }

    pthread_mutex_lock(&gCaMutex);
    if (gCachedCaStore != nil &&
        [gCachedCaStore.path isEqualToString:resolvedPath] &&
        gCachedCaStore.mtime == st.st_mtime &&
        gCachedCaStore.fileSize == st.st_size) {
        AirVoiceCaStore *hit = gCachedCaStore;
        pthread_mutex_unlock(&gCaMutex);
        return hit;
    }
    pthread_mutex_unlock(&gCaMutex);

    AirVoiceCaStore *fresh = [[AirVoiceCaStore alloc] init];
    fresh.path = resolvedPath;
    fresh.mtime = st.st_mtime;
    fresh.fileSize = st.st_size;

    int ret = mbedtls_x509_crt_parse_file(&fresh->_crt, cPath);
    if (ret < 0 || fresh->_crt.raw.len == 0) {
        char errBuf[128];
        mbedtls_strerror(ret, errBuf, sizeof(errBuf));
        if (outError) {
            *outError = [NSString stringWithFormat:@"Failed to parse CA bundle %@ (-0x%04x: %s)",
                                  resolvedPath,
                                  ret < 0 ? (unsigned int)(-ret) : 0U,
                                  errBuf];
        }
        return nil;
    }

    pthread_mutex_lock(&gCaMutex);
    gCachedCaStore = fresh;
    pthread_mutex_unlock(&gCaMutex);
    return fresh;
}

#pragma mark - URL Parsing

typedef struct {
    BOOL isHttps;
    NSString *host;
    uint16_t port;
    BOOL isDefaultPort;
    NSString *pathAndQuery;
} AirVoiceParsedUrl;

static BOOL AirVoiceParseUrl(NSString *urlString, AirVoiceParsedUrl *outUrl, NSString **outError) {
    if (urlString.length == 0) {
        if (outError) *outError = @"URL is empty";
        return NO;
    }

    NSString *trimmed = [urlString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *lower = [trimmed lowercaseString];

    BOOL isHttps = NO;
    NSUInteger schemeLen = 0;
    uint16_t defaultPort = 0;

    if ([lower hasPrefix:@"https://"]) {
        isHttps = YES;
        schemeLen = 8;
        defaultPort = 443;
    } else if ([lower hasPrefix:@"http://"]) {
        isHttps = NO;
        schemeLen = 7;
        defaultPort = 80;
    } else {
        if (outError) *outError = @"Unsupported URL scheme (expected https:// or http://)";
        return NO;
    }

    NSString *rest = [trimmed substringFromIndex:schemeLen];
    NSRange fragRange = [rest rangeOfString:@"#"];
    if (fragRange.location != NSNotFound) {
        rest = [rest substringToIndex:fragRange.location];
    }

    NSCharacterSet *delimSet = [NSCharacterSet characterSetWithCharactersInString:@"/?"];
    NSRange splitRange = [rest rangeOfCharacterFromSet:delimSet];

    NSString *authority = nil;
    NSString *pathAndQuery = nil;
    if (splitRange.location == NSNotFound) {
        authority = rest;
        pathAndQuery = @"/";
    } else {
        authority = [rest substringToIndex:splitRange.location];
        pathAndQuery = [rest substringFromIndex:splitRange.location];
        if ([pathAndQuery hasPrefix:@"?"]) {
            pathAndQuery = [@"/" stringByAppendingString:pathAndQuery];
        } else if (pathAndQuery.length == 0) {
            pathAndQuery = @"/";
        }
    }

    NSRange atRange = [authority rangeOfString:@"@" options:NSBackwardsSearch];
    if (atRange.location != NSNotFound) {
        authority = [authority substringFromIndex:atRange.location + 1];
    }

    if (authority.length == 0) {
        if (outError) *outError = @"URL host is empty";
        return NO;
    }

    NSString *host = nil;
    uint16_t port = defaultPort;
    BOOL isDefaultPort = YES;

    if ([authority hasPrefix:@"["]) {
        NSRange closeBracket = [authority rangeOfString:@"]"];
        if (closeBracket.location == NSNotFound) {
            if (outError) *outError = @"Malformed IPv6 host in URL";
            return NO;
        }
        host = [authority substringWithRange:NSMakeRange(1, closeBracket.location - 1)];
        NSString *after = [authority substringFromIndex:closeBracket.location + 1];
        if (after.length > 0) {
            if (![after hasPrefix:@":"]) {
                if (outError) *outError = @"Malformed port after IPv6 host";
                return NO;
            }
            NSString *portStr = [after substringFromIndex:1];
            NSInteger parsedPort = [portStr integerValue];
            if (portStr.length == 0 || parsedPort <= 0 || parsedPort > 65535) {
                if (outError) *outError = @"Invalid port number in URL";
                return NO;
            }
            port = (uint16_t)parsedPort;
            isDefaultPort = (port == defaultPort);
        }
    } else {
        NSRange colonRange = [authority rangeOfString:@":" options:NSBackwardsSearch];
        if (colonRange.location != NSNotFound) {
            host = [authority substringToIndex:colonRange.location];
            NSString *portStr = [authority substringFromIndex:colonRange.location + 1];
            char *endPtr = NULL;
            long parsedPort = strtol([portStr UTF8String] ?: "", &endPtr, 10);
            if (portStr.length == 0 || endPtr == NULL || *endPtr != '\0' || parsedPort <= 0 || parsedPort > 65535) {
                if (outError) *outError = @"Invalid port number in URL";
                return NO;
            }
            port = (uint16_t)parsedPort;
            isDefaultPort = (port == defaultPort);
        } else {
            host = authority;
        }
    }

    if (host.length == 0) {
        if (outError) *outError = @"URL host is empty";
        return NO;
    }

    outUrl->isHttps = isHttps;
    outUrl->host = host;
    outUrl->port = port;
    outUrl->isDefaultPort = isDefaultPort;
    outUrl->pathAndQuery = pathAndQuery;
    return YES;
}

#pragma mark - Socket & BIO Timeout Transport

typedef struct {
    int fd;
    int64_t deadlineMs;
    BOOL timedOut;
    int lastErrno;
} AirVoiceSocketCtx;

static int AirVoiceWaitSocket(AirVoiceSocketCtx *ctx, short events) {
    for (;;) {
        int64_t remaining = ctx->deadlineMs - AirVoiceNowMs();
        if (remaining <= 0) {
            ctx->timedOut = YES;
            ctx->lastErrno = ETIMEDOUT;
            return -1;
        }
        int pollMs = remaining > 60000 ? 60000 : (int)remaining;
        struct pollfd pfd;
        pfd.fd = ctx->fd;
        pfd.events = events;
        pfd.revents = 0;

        int pr = poll(&pfd, 1, pollMs);
        if (pr < 0) {
            if (errno == EINTR) {
                continue;
            }
            ctx->lastErrno = errno;
            return -1;
        }
        if (pr == 0) {
            if (AirVoiceNowMs() >= ctx->deadlineMs) {
                ctx->timedOut = YES;
                ctx->lastErrno = ETIMEDOUT;
                return -1;
            }
            continue;
        }
        return 0;
    }
}

static int AirVoiceConnectWithTimeout(BOOL reader, const char *host, uint16_t port, int64_t deadlineMs, NSString **outError) {
    char portBuf[16];
    snprintf(portBuf, sizeof(portBuf), "%u", (unsigned int)port);

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = reader ? AF_INET : AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    struct addrinfo *res = NULL;
    int gaiErr = getaddrinfo(host, portBuf, &hints, &res);
    if (gaiErr != 0 || res == NULL) {
        if (outError) {
            *outError = [NSString stringWithFormat:@"DNS resolution failed for %s: %s",
                                  host,
                                  gai_strerror(gaiErr)];
        }
        if (res) freeaddrinfo(res);
        return -1;
    }

    int lastErr = 0;
    BOOL didTimeout = NO;
    int connectedFd = -1;

    for (struct addrinfo *rp = res; rp != NULL; rp = rp->ai_next) {
        if (AirVoiceNowMs() >= deadlineMs) {
            didTimeout = YES;
            lastErr = ETIMEDOUT;
            break;
        }

        if (reader && !AWPublicAddress(rp->ai_addr)) continue;
        int fd = socket(rp->ai_family, rp->ai_socktype, rp->ai_protocol);
        if (fd < 0) {
            lastErr = errno;
            continue;
        }

#ifdef SO_NOSIGPIPE
        int one = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
#endif

        int flags = fcntl(fd, F_GETFL, 0);
        if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
            lastErr = errno;
            close(fd);
            continue;
        }

        int cr = connect(fd, rp->ai_addr, rp->ai_addrlen);
        if (cr == 0) {
            connectedFd = fd;
            break;
        }

        if (errno != EINPROGRESS) {
            lastErr = errno;
            close(fd);
            continue;
        }

        AirVoiceSocketCtx ctx = { fd, deadlineMs, NO, 0 };
        if (AirVoiceWaitSocket(&ctx, POLLOUT) != 0) {
            lastErr = ctx.lastErrno;
            if (ctx.timedOut) {
                didTimeout = YES;
            }
            close(fd);
            if (didTimeout) {
                break;
            }
            continue;
        }

        int soErr = 0;
        socklen_t soLen = sizeof(soErr);
        if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 || soErr != 0) {
            lastErr = (soErr != 0) ? soErr : errno;
            close(fd);
            continue;
        }

        connectedFd = fd;
        break;
    }

    freeaddrinfo(res);

    if (connectedFd < 0) {
        if (outError) {
            if (didTimeout) {
                *outError = [NSString stringWithFormat:@"TCP connect to %s:%u timed out", host, (unsigned int)port];
            } else {
                *outError = [NSString stringWithFormat:@"TCP connect to %s:%u failed (%s)",
                                      host,
                                      (unsigned int)port,
                                      strerror(lastErr ? lastErr : ECONNREFUSED)];
            }
        }
    }
    return connectedFd;
}

static int AirVoiceBioSend(void *ctxPtr, const unsigned char *buf, size_t len) {
    AirVoiceSocketCtx *ctx = (AirVoiceSocketCtx *)ctxPtr;
    if (!ctx || ctx->fd < 0) {
        return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
    }

    for (;;) {
        int sendFlags = 0;
#ifdef MSG_NOSIGNAL
        sendFlags = MSG_NOSIGNAL;
#endif
        ssize_t n = send(ctx->fd, buf, len, sendFlags);
        if (n >= 0) {
            return (int)n;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (AirVoiceWaitSocket(ctx, POLLOUT) != 0) {
                return ctx->timedOut ? MBEDTLS_ERR_SSL_TIMEOUT : MBEDTLS_ERR_SSL_INTERNAL_ERROR;
            }
            continue;
        }
        ctx->lastErrno = errno;
        return MBEDTLS_ERR_SSL_CONN_EOF;
    }
}

static int AirVoiceBioRecv(void *ctxPtr, unsigned char *buf, size_t len) {
    AirVoiceSocketCtx *ctx = (AirVoiceSocketCtx *)ctxPtr;
    if (!ctx || ctx->fd < 0) {
        return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
    }

    for (;;) {
        ssize_t n = recv(ctx->fd, buf, len, 0);
        if (n >= 0) {
            return (int)n;
        }
        if (errno == EINTR) {
            continue;
        }
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (AirVoiceWaitSocket(ctx, POLLIN) != 0) {
                return ctx->timedOut ? MBEDTLS_ERR_SSL_TIMEOUT : MBEDTLS_ERR_SSL_INTERNAL_ERROR;
            }
            continue;
        }
        ctx->lastErrno = errno;
        if (errno == ECONNRESET) {
            return MBEDTLS_ERR_SSL_CONN_EOF;
        }
        return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
    }
}

#pragma mark - Transport Write & Read Abstraction

static BOOL AirVoiceTransportWriteAll(BOOL isHttps,
                                      mbedtls_ssl_context *ssl,
                                      AirVoiceSocketCtx *sockCtx,
                                      const uint8_t *bytes,
                                      size_t totalLen,
                                      NSString **outError) {
    size_t sent = 0;
    while (sent < totalLen) {
        if (AirVoiceNowMs() >= sockCtx->deadlineMs) {
            if (outError) *outError = @"Request write timed out";
            return NO;
        }
        if (isHttps) {
            int ret = mbedtls_ssl_write(ssl, bytes + sent, totalLen - sent);
            if (ret > 0) {
                sent += (size_t)ret;
                continue;
            }
            if (ret == MBEDTLS_ERR_SSL_WANT_READ || ret == MBEDTLS_ERR_SSL_WANT_WRITE) {
                continue;
            }
            if (ret == MBEDTLS_ERR_SSL_TIMEOUT || sockCtx->timedOut) {
                if (outError) *outError = @"TLS write timed out";
                return NO;
            }
            char errBuf[128];
            mbedtls_strerror(ret, errBuf, sizeof(errBuf));
            if (outError) {
                *outError = [NSString stringWithFormat:@"TLS write failed (-0x%04x: %s)", (unsigned int)(-ret), errBuf];
            }
            return NO;
        } else {
            int ret = AirVoiceBioSend(sockCtx, bytes + sent, totalLen - sent);
            if (ret > 0) {
                sent += (size_t)ret;
                continue;
            }
            if (sockCtx->timedOut || ret == MBEDTLS_ERR_SSL_TIMEOUT) {
                if (outError) *outError = @"Socket write timed out";
                return NO;
            }
            if (outError) {
                *outError = [NSString stringWithFormat:@"Socket write failed (%s)",
                                      strerror(sockCtx->lastErrno ? sockCtx->lastErrno : EPIPE)];
            }
            return NO;
        }
    }
    return YES;
}

/* Returns >0 bytes read, 0 on clean EOF, -1 on error */
static ssize_t AirVoiceTransportReadSome(BOOL isHttps,
                                         mbedtls_ssl_context *ssl,
                                         AirVoiceSocketCtx *sockCtx,
                                         uint8_t *buf,
                                         size_t cap,
                                         BOOL *outPeerClosed,
                                         NSString **outError) {
    if (isHttps) {
        for (;;) {
            if (AirVoiceNowMs() >= sockCtx->deadlineMs) {
                if (outError) *outError = @"TLS read timed out";
                return -1;
            }
            int ret = mbedtls_ssl_read(ssl, buf, cap);
            if (ret > 0) {
                return (ssize_t)ret;
            }
            if (ret == 0 || ret == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY) {
                if (outPeerClosed) *outPeerClosed = YES;
                return 0;
            }
            if (ret == MBEDTLS_ERR_SSL_WANT_READ ||
                ret == MBEDTLS_ERR_SSL_WANT_WRITE ||
                ret == MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET) {
                continue;
            }
            if (ret == MBEDTLS_ERR_SSL_TIMEOUT || sockCtx->timedOut) {
                if (outError) *outError = @"TLS read timed out";
                return -1;
            }
            if (ret == MBEDTLS_ERR_SSL_CONN_EOF) {
                if (outPeerClosed) *outPeerClosed = YES;
                return 0;
            }
            char errBuf[128];
            mbedtls_strerror(ret, errBuf, sizeof(errBuf));
            if (outError) {
                *outError = [NSString stringWithFormat:@"TLS read failed (-0x%04x: %s)", (unsigned int)(-ret), errBuf];
            }
            return -1;
        }
    } else {
        if (AirVoiceNowMs() >= sockCtx->deadlineMs) {
            if (outError) *outError = @"Socket read timed out";
            return -1;
        }
        int ret = AirVoiceBioRecv(sockCtx, buf, cap);
        if (ret > 0) {
            return (ssize_t)ret;
        }
        if (ret == 0 || ret == MBEDTLS_ERR_SSL_CONN_EOF) {
            if (outPeerClosed) *outPeerClosed = YES;
            return 0;
        }
        if (sockCtx->timedOut || ret == MBEDTLS_ERR_SSL_TIMEOUT) {
            if (outError) *outError = @"Socket read timed out";
            return -1;
        }
        if (outError) {
            *outError = [NSString stringWithFormat:@"Socket read failed (%s)",
                                  strerror(sockCtx->lastErrno ? sockCtx->lastErrno : EIO)];
        }
        return -1;
    }
}

#pragma mark - HTTP Request Building

static NSString *AirVoiceEscapeMultipartParam(NSString *value) {
    if (!value) return @"";
    NSString *s = [value stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    s = [s stringByReplacingOccurrencesOfString:@"\"" withString:@"\\\""];
    s = [s stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    s = [s stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    return s;
}

static NSData *AirVoiceBuildMultipartBody(AirVoiceTlsRequest *request, NSString **outContentType) {
    uint64_t r1 = ((uint64_t)arc4random() << 32) | (uint64_t)arc4random();
    uint64_t r2 = ((uint64_t)arc4random() << 32) | (uint64_t)arc4random();
    NSString *boundary = [NSString stringWithFormat:@"----AirVoice7Boundary%016llx%016llx",
                                                    (unsigned long long)r1,
                                                    (unsigned long long)r2];
    *outContentType = [NSString stringWithFormat:@"multipart/form-data; boundary=%@", boundary];

    NSMutableData *body = [NSMutableData data];
    if (request.multipartFields.count > 0) {
        NSArray<NSString *> *keys = [[request.multipartFields allKeys] sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *key in keys) {
            NSString *val = request.multipartFields[key];
            if (![key isKindOfClass:[NSString class]] || ![val isKindOfClass:[NSString class]]) {
                continue;
            }
            NSString *partHead = [NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"%@\"\r\n\r\n",
                                                            boundary,
                                                            AirVoiceEscapeMultipartParam(key)];
            [body appendData:[partHead dataUsingEncoding:NSUTF8StringEncoding]];
            [body appendData:[val dataUsingEncoding:NSUTF8StringEncoding]];
            [body appendBytes:"\r\n" length:2];
        }
    }

    if (request.multipartFileData != nil) {
        NSString *fieldName = request.multipartFieldName.length > 0 ? request.multipartFieldName : @"file";
        NSString *fileName = request.multipartFileName.length > 0 ? request.multipartFileName : @"speech.wav";
        NSString *mimeType = request.multipartMimeType.length > 0 ? request.multipartMimeType : @"application/octet-stream";

        NSString *fileHead = [NSString stringWithFormat:
            @"--%@\r\nContent-Disposition: form-data; name=\"%@\"; filename=\"%@\"\r\nContent-Type: %@\r\n\r\n",
            boundary,
            AirVoiceEscapeMultipartParam(fieldName),
            AirVoiceEscapeMultipartParam(fileName),
            AirVoiceEscapeMultipartParam(mimeType)];
        [body appendData:[fileHead dataUsingEncoding:NSUTF8StringEncoding]];
        [body appendData:request.multipartFileData];
        [body appendBytes:"\r\n" length:2];
    }

    NSString *closing = [NSString stringWithFormat:@"--%@--\r\n", boundary];
    [body appendData:[closing dataUsingEncoding:NSUTF8StringEncoding]];
    return body;
}

static NSData *AirVoiceBuildHttpRequestBytes(AirVoiceTlsRequest *request,
                                            const AirVoiceParsedUrl *url,
                                            NSData *bodyData,
                                            NSString *forcedContentType) {
    NSString *method = request.method.length > 0 ? [request.method uppercaseString] : @"GET";
    NSMutableString *head = [NSMutableString stringWithFormat:@"%@ %@ HTTP/1.1\r\n", method, url->pathAndQuery];

    BOOL hasHost = NO;
    BOOL hasUserAgent = NO;
    BOOL hasAccept = NO;
    BOOL hasContentType = NO;

    NSMutableArray<NSString *> *filteredHeaders = [NSMutableArray array];
    if (request.headers.count > 0) {
        NSArray<NSString *> *keys = [[request.headers allKeys] sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *rawKey in keys) {
            id rawVal = request.headers[rawKey];
            if (![rawKey isKindOfClass:[NSString class]] || ![rawVal isKindOfClass:[NSString class]]) {
                continue;
            }
            NSString *cleanKey = [rawKey stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            NSString *cleanVal = [[(NSString *)rawVal stringByReplacingOccurrencesOfString:@"\r" withString:@" "]
                                  stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
            NSString *lk = [cleanKey lowercaseString];
            if ([lk isEqualToString:@"content-length"] ||
                [lk isEqualToString:@"connection"] ||
                [lk isEqualToString:@"transfer-encoding"]) {
                continue;
            }
            if (forcedContentType.length > 0 && [lk isEqualToString:@"content-type"]) {
                continue;
            }
            if ([lk isEqualToString:@"host"]) hasHost = YES;
            if ([lk isEqualToString:@"user-agent"]) hasUserAgent = YES;
            if ([lk isEqualToString:@"accept"]) hasAccept = YES;
            if ([lk isEqualToString:@"content-type"]) hasContentType = YES;
            [filteredHeaders addObject:[NSString stringWithFormat:@"%@: %@\r\n", cleanKey, cleanVal]];
        }
    }

    if (!hasHost) {
        if (url->isDefaultPort) {
            [head appendFormat:@"Host: %@\r\n", url->host];
        } else {
            [head appendFormat:@"Host: %@:%u\r\n", url->host, (unsigned int)url->port];
        }
    }
    if (!hasUserAgent) {
        [head appendString:@"User-Agent: AirVoice7/1.0\r\n"];
    }
    if (!hasAccept) {
        [head appendString:@"Accept: */*\r\n"];
    }
    for (NSString *line in filteredHeaders) {
        [head appendString:line];
    }
    if (forcedContentType.length > 0) {
        [head appendFormat:@"Content-Type: %@\r\n", forcedContentType];
    } else if (!hasContentType && bodyData.length > 0) {
        [head appendString:@"Content-Type: application/octet-stream\r\n"];
    }
    if (bodyData.length > 0 ||
        [method isEqualToString:@"POST"] ||
        [method isEqualToString:@"PUT"] ||
        [method isEqualToString:@"PATCH"]) {
        [head appendFormat:@"Content-Length: %lu\r\n", (unsigned long)bodyData.length];
    }
    [head appendString:@"Connection: close\r\n\r\n"];

    NSMutableData *packet = [NSMutableData dataWithCapacity:head.length + bodyData.length];
    [packet appendData:[head dataUsingEncoding:NSUTF8StringEncoding]];
    if (bodyData.length > 0) {
        [packet appendData:bodyData];
    }
    return packet;
}

#pragma mark - HTTP Response & Chunked Parser

static NSInteger AirVoiceFindHeaderEnd(const uint8_t *bytes, NSUInteger len, NSUInteger *outDelimLen) {
    for (NSUInteger i = 0; i + 1 < len; i++) {
        if (i + 3 < len &&
            bytes[i] == '\r' && bytes[i + 1] == '\n' &&
            bytes[i + 2] == '\r' && bytes[i + 3] == '\n') {
            *outDelimLen = 4;
            return (NSInteger)i;
        }
        if (bytes[i] == '\n' && bytes[i + 1] == '\n') {
            *outDelimLen = 2;
            return (NSInteger)i;
        }
    }
    return -1;
}

static BOOL AirVoiceParseHeaderBlock(NSData *headerBytes,
                                     NSInteger *outStatus,
                                     NSMutableDictionary<NSString *, NSString *> **outHeaders,
                                     NSString **outError) {
    NSString *headerText = [[NSString alloc] initWithData:headerBytes encoding:NSISOLatin1StringEncoding];
    if (!headerText) {
        if (outError) *outError = @"Unable to decode HTTP response headers";
        return NO;
    }

    NSString *normalized = [headerText stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    NSArray<NSString *> *lines = [normalized componentsSeparatedByString:@"\n"];
    if (lines.count == 0) {
        if (outError) *outError = @"Empty HTTP response";
        return NO;
    }

    NSString *statusLine = [lines[0] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (![[statusLine uppercaseString] hasPrefix:@"HTTP/"]) {
        if (outError) *outError = [NSString stringWithFormat:@"Malformed HTTP status line: %@", statusLine];
        return NO;
    }

    NSRange space1 = [statusLine rangeOfString:@" "];
    if (space1.location == NSNotFound) {
        if (outError) *outError = [NSString stringWithFormat:@"Missing status code in HTTP line: %@", statusLine];
        return NO;
    }
    NSString *afterVer = [[statusLine substringFromIndex:space1.location + 1]
                          stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    char *endPtr = NULL;
    long statusCode = strtol([afterVer UTF8String] ?: "", &endPtr, 10);
    if (statusCode < 100 || statusCode > 999 || (endPtr && *endPtr != '\0' && *endPtr != ' ' && *endPtr != '\t')) {
        if (outError) *outError = [NSString stringWithFormat:@"Invalid HTTP status code in line: %@", statusLine];
        return NO;
    }

    NSMutableDictionary<NSString *, NSString *> *headers = [NSMutableDictionary dictionary];
    for (NSUInteger idx = 1; idx < lines.count; idx++) {
        NSString *line = lines[idx];
        if (line.length == 0) continue;
        NSRange colon = [line rangeOfString:@":"];
        if (colon.location == NSNotFound) continue;
        NSString *name = [[[line substringToIndex:colon.location]
                           stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]] lowercaseString];
        NSString *val = [[line substringFromIndex:colon.location + 1]
                         stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (name.length == 0) continue;
        NSString *existing = headers[name];
        if (existing != nil) {
            headers[name] = [NSString stringWithFormat:@"%@, %@", existing, val];
        } else {
            headers[name] = val;
        }
    }

    *outStatus = (NSInteger)statusCode;
    *outHeaders = headers;
    return YES;
}

typedef enum {
    ChunkStateSizeLine = 0,
    ChunkStateData = 1,
    ChunkStateDataCrlf = 2,
    ChunkStateTrailers = 3,
    ChunkStateDone = 4,
    ChunkStateError = 5
} AirVoiceChunkState;

typedef struct {
    AirVoiceChunkState state;
    size_t currentChunkRemaining;
} AirVoiceChunkDecoder;

static void AirVoiceDecodeChunkedIncremental(AirVoiceChunkDecoder *dec,
                                            NSMutableData *rawIn,
                                            NSMutableData *decodedOut,
                                            NSString **outError) {
    NSUInteger cursor = 0;
    const uint8_t *bytes = (const uint8_t *)rawIn.bytes;
    NSUInteger len = rawIn.length;

    while (dec->state != ChunkStateDone && dec->state != ChunkStateError) {
        if (dec->state == ChunkStateSizeLine) {
            NSUInteger lfIdx = NSNotFound;
            for (NSUInteger i = cursor; i < len; i++) {
                if (bytes[i] == '\n') {
                    lfIdx = i;
                    break;
                }
            }
            if (lfIdx == NSNotFound) {
                break;
            }
            NSUInteger lineLen = lfIdx - cursor;
            if (lineLen > 0 && bytes[cursor + lineLen - 1] == '\r') {
                lineLen--;
            }
            char lineBuf[128];
            if (lineLen >= sizeof(lineBuf)) {
                dec->state = ChunkStateError;
                if (outError) *outError = @"HTTP chunk size line too long";
                break;
            }
            memcpy(lineBuf, bytes + cursor, lineLen);
            lineBuf[lineLen] = '\0';

            char *semi = strchr(lineBuf, ';');
            if (semi) *semi = '\0';

            char *p = lineBuf;
            while (*p == ' ' || *p == '\t') p++;
            char *endPtr = NULL;
            unsigned long chunkSize = strtoul(p, &endPtr, 16);
            if (p == endPtr) {
                dec->state = ChunkStateError;
                if (outError) *outError = @"Malformed HTTP chunk size";
                break;
            }
            while (*endPtr == ' ' || *endPtr == '\t') endPtr++;
            if (*endPtr != '\0') {
                dec->state = ChunkStateError;
                if (outError) *outError = @"Malformed trailing characters in HTTP chunk size";
                break;
            }

            cursor = lfIdx + 1;
            if (chunkSize == 0) {
                dec->state = ChunkStateTrailers;
            } else {
                dec->currentChunkRemaining = (size_t)chunkSize;
                dec->state = ChunkStateData;
            }
        } else if (dec->state == ChunkStateData) {
            NSUInteger avail = len - cursor;
            if (avail == 0) {
                break;
            }
            NSUInteger take = avail < dec->currentChunkRemaining ? avail : dec->currentChunkRemaining;
            [decodedOut appendBytes:bytes + cursor length:take];
            cursor += take;
            dec->currentChunkRemaining -= take;
            if (dec->currentChunkRemaining == 0) {
                dec->state = ChunkStateDataCrlf;
            }
        } else if (dec->state == ChunkStateDataCrlf) {
            if (len - cursor < 1) {
                break;
            }
            if (bytes[cursor] == '\r') {
                if (len - cursor < 2) {
                    break;
                }
                if (bytes[cursor + 1] != '\n') {
                    dec->state = ChunkStateError;
                    if (outError) *outError = @"Malformed CRLF after HTTP chunk";
                    break;
                }
                cursor += 2;
                dec->state = ChunkStateSizeLine;
            } else if (bytes[cursor] == '\n') {
                cursor += 1;
                dec->state = ChunkStateSizeLine;
            } else {
                dec->state = ChunkStateError;
                if (outError) *outError = @"Expected CRLF after HTTP chunk";
                break;
            }
        } else if (dec->state == ChunkStateTrailers) {
            NSUInteger lfIdx = NSNotFound;
            for (NSUInteger i = cursor; i < len; i++) {
                if (bytes[i] == '\n') {
                    lfIdx = i;
                    break;
                }
            }
            if (lfIdx == NSNotFound) {
                break;
            }
            NSUInteger lineLen = lfIdx - cursor;
            if (lineLen > 0 && bytes[cursor + lineLen - 1] == '\r') {
                lineLen--;
            }
            cursor = lfIdx + 1;
            if (lineLen == 0) {
                dec->state = ChunkStateDone;
            }
        }
    }

    if (cursor > 0) {
        [rawIn replaceBytesInRange:NSMakeRange(0, cursor) withBytes:NULL length:0];
    }
}

#pragma mark - Main Execute Entry Point

@implementation AVHTTPClient

+ (AirVoiceTlsResponse *)executeRequest:(AirVoiceTlsRequest *)request {
    AirVoiceTlsResponse *resp = [[AirVoiceTlsResponse alloc] init];
    resp.ok = NO;
    resp.status = 0;
    resp.headers = @{};
    resp.bodyData = [NSData data];
    resp.bodyText = @"";

    if (!request) {
        resp.errorMessage = @"Request is nil";
        return resp;
    }

    NSString *errMsg = nil;
    AirVoiceParsedUrl parsedUrl;
    if (!AirVoiceParseUrl(request.url, &parsedUrl, &errMsg)) {
        resp.errorMessage = errMsg ?: @"Invalid URL";
        return resp;
    }

    NSInteger timeoutMs = request.timeoutMs > 0 ? request.timeoutMs : AIRVOICE_DEFAULT_TIMEOUT_MS;
    int64_t deadlineMs = AirVoiceNowMs() + (int64_t)timeoutMs;

    AirVoiceCaStore *caStore = nil;
    if (parsedUrl.isHttps) {
        if (!AirVoiceEnsureRngInitialized(&errMsg)) {
            resp.errorMessage = errMsg ?: @"TLS RNG initialization failed";
            return resp;
        }
        caStore = AirVoiceLoadCaStore(request.caCertPath, &errMsg);
        if (!caStore) {
            resp.errorMessage = errMsg ?: @"Failed to load CA bundle";
            return resp;
        }
    }

    NSString *forcedContentType = nil;
    NSData *bodyToSend = nil;
    BOOL hasMultipart = (request.multipartFileData != nil || request.multipartFields.count > 0);
    if (hasMultipart) {
        bodyToSend = AirVoiceBuildMultipartBody(request, &forcedContentType);
    } else {
        bodyToSend = request.bodyData;
    }

    NSData *httpRequestBytes = AirVoiceBuildHttpRequestBytes(request, &parsedUrl, bodyToSend, forcedContentType);

    const char *hostCStr = [parsedUrl.host UTF8String];
    if (!hostCStr) {
        resp.errorMessage = @"Invalid UTF-8 host";
        return resp;
    }

    int fd = AirVoiceConnectWithTimeout(request.publicReader, hostCStr, parsedUrl.port, deadlineMs, &errMsg);
    if (fd < 0) {
        resp.errorMessage = errMsg ?: @"TCP connection failed";
        return resp;
    }

    AirVoiceSocketCtx sockCtx = { fd, deadlineMs, NO, 0 };
    mbedtls_ssl_context ssl;
    mbedtls_ssl_config conf;
    BOOL sslInit = NO;

    if (parsedUrl.isHttps) {
        mbedtls_ssl_init(&ssl);
        mbedtls_ssl_config_init(&conf);
        sslInit = YES;

        int ret = mbedtls_ssl_config_defaults(&conf,
                                              MBEDTLS_SSL_IS_CLIENT,
                                              MBEDTLS_SSL_TRANSPORT_STREAM,
                                              MBEDTLS_SSL_PRESET_DEFAULT);
        if (ret != 0) {
            char errBuf[128];
            mbedtls_strerror(ret, errBuf, sizeof(errBuf));
            resp.errorMessage = [NSString stringWithFormat:@"ssl_config_defaults failed (-0x%04x: %s)",
                                                  (unsigned int)(-ret), errBuf];
            goto cleanup;
        }

        mbedtls_ssl_conf_authmode(&conf, MBEDTLS_SSL_VERIFY_REQUIRED);
        mbedtls_ssl_conf_ca_chain(&conf, &caStore->_crt, NULL);
        mbedtls_ssl_conf_rng(&conf, AirVoiceRngCallback, NULL);

        static const char *alpnProtocols[] = { "http/1.1", NULL };
        mbedtls_ssl_conf_alpn_protocols(&conf, alpnProtocols);

        ret = mbedtls_ssl_setup(&ssl, &conf);
        if (ret != 0) {
            char errBuf[128];
            mbedtls_strerror(ret, errBuf, sizeof(errBuf));
            resp.errorMessage = [NSString stringWithFormat:@"ssl_setup failed (-0x%04x: %s)",
                                                  (unsigned int)(-ret), errBuf];
            goto cleanup;
        }

        ret = mbedtls_ssl_set_hostname(&ssl, hostCStr);
        if (ret != 0) {
            char errBuf[128];
            mbedtls_strerror(ret, errBuf, sizeof(errBuf));
            resp.errorMessage = [NSString stringWithFormat:@"ssl_set_hostname failed (-0x%04x: %s)",
                                                  (unsigned int)(-ret), errBuf];
            goto cleanup;
        }

        mbedtls_ssl_set_bio(&ssl, &sockCtx, AirVoiceBioSend, AirVoiceBioRecv, NULL);

        while ((ret = mbedtls_ssl_handshake(&ssl)) != 0) {
            if (ret != MBEDTLS_ERR_SSL_WANT_READ &&
                ret != MBEDTLS_ERR_SSL_WANT_WRITE &&
                ret != MBEDTLS_ERR_SSL_CRYPTO_IN_PROGRESS) {
                char errBuf[128];
                mbedtls_strerror(ret, errBuf, sizeof(errBuf));
                uint32_t verifyFlags = mbedtls_ssl_get_verify_result(&ssl);
                if (verifyFlags != 0) {
                    char vrfyBuf[256];
                    mbedtls_x509_crt_verify_info(vrfyBuf, sizeof(vrfyBuf), "", verifyFlags);
                    resp.errorMessage = [NSString stringWithFormat:@"TLS certificate verify failed (-0x%04x: %s): %s",
                                                          (unsigned int)(-ret), errBuf, vrfyBuf];
                } else if (ret == MBEDTLS_ERR_SSL_TIMEOUT || sockCtx.timedOut) {
                    resp.errorMessage = @"TLS handshake timed out";
                } else {
                    resp.errorMessage = [NSString stringWithFormat:@"TLS handshake failed (-0x%04x: %s)",
                                                          (unsigned int)(-ret), errBuf];
                }
                goto cleanup;
            }
        }
    }

    if (!AirVoiceTransportWriteAll(parsedUrl.isHttps,
                                   &ssl,
                                   &sockCtx,
                                   (const uint8_t *)httpRequestBytes.bytes,
                                   httpRequestBytes.length,
                                   &errMsg)) {
        resp.errorMessage = errMsg ?: @"HTTP request write failed";
        goto cleanup;
    }

    {
        NSMutableData *recvBuf = [NSMutableData dataWithCapacity:8192];
        uint8_t tmp[AIRVOICE_READ_CHUNK_BYTES];
        BOOL peerClosed = NO;

        NSInteger status = 0;
        NSMutableDictionary<NSString *, NSString *> *headers = nil;

        /* Loop to consume optional 1xx interim responses before the final response headers */
        for (;;) {
            NSUInteger delimLen = 0;
            NSInteger headerEnd = AirVoiceFindHeaderEnd((const uint8_t *)recvBuf.bytes, recvBuf.length, &delimLen);
            while (headerEnd < 0) {
                if (recvBuf.length > AIRVOICE_MAX_HEADER_BYTES) {
                    resp.errorMessage = @"HTTP response headers exceed limit";
                    goto cleanup;
                }
                ssize_t n = AirVoiceTransportReadSome(parsedUrl.isHttps, &ssl, &sockCtx, tmp, sizeof(tmp), &peerClosed, &errMsg);
                if (n < 0) {
                    resp.errorMessage = errMsg ?: @"Failed reading HTTP response headers";
                    goto cleanup;
                }
                if (n == 0) {
                    resp.errorMessage = @"Peer closed connection before completing HTTP headers";
                    goto cleanup;
                }
                [recvBuf appendBytes:tmp length:(NSUInteger)n];
                headerEnd = AirVoiceFindHeaderEnd((const uint8_t *)recvBuf.bytes, recvBuf.length, &delimLen);
            }

            NSData *headerSlice = [recvBuf subdataWithRange:NSMakeRange(0, (NSUInteger)headerEnd)];
            [recvBuf replaceBytesInRange:NSMakeRange(0, (NSUInteger)headerEnd + delimLen) withBytes:NULL length:0];

            if (!AirVoiceParseHeaderBlock(headerSlice, &status, &headers, &errMsg)) {
                resp.errorMessage = errMsg ?: @"Invalid HTTP response headers";
                goto cleanup;
            }

            if (status >= 100 && status < 200) {
                continue;
            }
            break;
        }

        resp.status = status;
        resp.headers = headers ?: @{};

        NSString *methodUpper = request.method.length > 0 ? [request.method uppercaseString] : @"GET";
        BOOL noBodyExpected = ([methodUpper isEqualToString:@"HEAD"] || status == 204 || status == 304);

        NSMutableData *bodyOut = [NSMutableData data];
        if (!noBodyExpected) {
            NSString *te = [headers[@"transfer-encoding"] lowercaseString];
            BOOL isChunked = (te != nil && [te rangeOfString:@"chunked"].location != NSNotFound);

            if (isChunked) {
                AirVoiceChunkDecoder dec;
                dec.state = ChunkStateSizeLine;
                dec.currentChunkRemaining = 0;

                AirVoiceDecodeChunkedIncremental(&dec, recvBuf, bodyOut, &errMsg);
                while (dec.state != ChunkStateDone && dec.state != ChunkStateError) {
                    if (request.publicReader && bodyOut.length + recvBuf.length > AW_MAX_BODY) { resp.errorMessage = @"Response too large"; goto cleanup; }
                    if (peerClosed) {
                        resp.errorMessage = @"Truncated chunked HTTP response body";
                        goto cleanup;
                    }
                    ssize_t n = AirVoiceTransportReadSome(parsedUrl.isHttps, &ssl, &sockCtx, tmp, sizeof(tmp), &peerClosed, &errMsg);
                    if (n < 0) {
                        resp.errorMessage = errMsg ?: @"Failed reading chunked HTTP body";
                        goto cleanup;
                    }
                    if (n > 0) {
                        [recvBuf appendBytes:tmp length:(NSUInteger)n];
                        AirVoiceDecodeChunkedIncremental(&dec, recvBuf, bodyOut, &errMsg);
                    }
                }
                if (dec.state == ChunkStateError) {
                    resp.errorMessage = errMsg ?: @"Malformed chunked HTTP response";
                    goto cleanup;
                }
            } else if (headers[@"content-length"] != nil) {
                NSString *clStr = headers[@"content-length"];
                char *endPtr = NULL;
                long long expectedLen = strtoll([clStr UTF8String] ?: "", &endPtr, 10);
                if ((request.publicReader && expectedLen > AW_MAX_BODY) || expectedLen < 0 || endPtr == [clStr UTF8String]) {
                    resp.errorMessage = [NSString stringWithFormat:@"Invalid Content-Length header: %@", clStr];
                    goto cleanup;
                }
                if (recvBuf.length > 0) {
                    NSUInteger take = recvBuf.length < (NSUInteger)expectedLen ? recvBuf.length : (NSUInteger)expectedLen;
                    [bodyOut appendBytes:recvBuf.bytes length:take];
                }
                while ((long long)bodyOut.length < expectedLen) {
                    if (peerClosed) {
                        resp.errorMessage = @"Truncated HTTP response body";
                        goto cleanup;
                    }
                    ssize_t n = AirVoiceTransportReadSome(parsedUrl.isHttps, &ssl, &sockCtx, tmp, sizeof(tmp), &peerClosed, &errMsg);
                    if (n < 0) {
                        resp.errorMessage = errMsg ?: @"Failed reading HTTP response body";
                        goto cleanup;
                    }
                    if (n > 0) {
                        long long rem = expectedLen - (long long)bodyOut.length;
                        NSUInteger take = (long long)n < rem ? (NSUInteger)n : (NSUInteger)rem;
                        [bodyOut appendBytes:tmp length:take];
                    }
                }
            } else {
                if (recvBuf.length > 0) {
                    [bodyOut appendData:recvBuf];
                }
                while (!peerClosed) {
                    if (request.publicReader && bodyOut.length > AW_MAX_BODY) { resp.errorMessage = @"Response too large"; goto cleanup; }
                    ssize_t n = AirVoiceTransportReadSome(parsedUrl.isHttps, &ssl, &sockCtx, tmp, sizeof(tmp), &peerClosed, &errMsg);
                    if (n < 0) {
                        resp.errorMessage = errMsg ?: @"Failed reading HTTP response body";
                        goto cleanup;
                    }
                    if (n > 0) {
                        [bodyOut appendBytes:tmp length:(NSUInteger)n];
                    }
                }
            }
        }

        if (request.publicReader && bodyOut.length > AW_MAX_BODY) { resp.errorMessage = @"Response too large"; goto cleanup; }
        resp.bodyData = bodyOut;
        if (bodyOut.length == 0) {
            resp.bodyText = @"";
        } else {
            NSString *utf8 = [[NSString alloc] initWithData:bodyOut encoding:NSUTF8StringEncoding];
            if (!utf8) {
                utf8 = [[NSString alloc] initWithData:bodyOut encoding:NSISOLatin1StringEncoding];
            }
            resp.bodyText = utf8 ?: @"";
        }
        resp.ok = (status >= 200 && status < 300);
    }

cleanup:
    if (sslInit) {
        sockCtx.deadlineMs = AirVoiceNowMs() + 200;
        (void)mbedtls_ssl_close_notify(&ssl);
        mbedtls_ssl_free(&ssl);
        mbedtls_ssl_config_free(&conf);
    }
    if (fd >= 0) {
        close(fd);
    }
    return resp;
}

@end
