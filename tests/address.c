#include "AWAddress.h"
#include "AVListener.h"
#include <unistd.h>
#include <arpa/inet.h>
#include <assert.h>
static int allowed(const char *ip) {
    struct sockaddr_in s = {0};
    s.sin_family = AF_INET;
    assert(inet_pton(AF_INET,ip,&s.sin_addr)==1);
    return AWPublicAddress((struct sockaddr *)&s);
}
int main(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    assert(fd >= 0 && AVBindLoopback(fd, 0) == 0);
    struct sockaddr_in bound = {0};
    socklen_t size = sizeof(bound);
    assert(getsockname(fd, (struct sockaddr *)&bound, &size) == 0);
    assert(bound.sin_addr.s_addr == htonl(INADDR_LOOPBACK));
    close(fd);
    const char *blocked[] = {"127.0.0.1","127.2.3.4","0.0.0.0","192.168.0.1","192.168.255.255",
        "10.0.0.1","172.16.0.1","172.31.255.255","169.254.1.2","100.64.0.1","224.0.0.1",
        "192.0.2.10","198.18.0.1","203.0.113.1","255.255.255.255"};
    for (unsigned i=0; i<sizeof(blocked)/sizeof(*blocked); i++) assert(!allowed(blocked[i]));
    assert(allowed("172.32.0.1") && allowed("1.1.1.1") && allowed("8.8.8.8"));
    struct sockaddr_in6 v6 = {0};
    v6.sin6_family = AF_INET6;
    assert(!AWPublicAddress((struct sockaddr *)&v6));
    return 0;
}
