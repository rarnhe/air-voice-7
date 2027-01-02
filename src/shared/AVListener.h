#pragma once
#include <arpa/inet.h>
#include <sys/socket.h>

static inline int AVBindLoopback(int server, uint16_t port) {
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    return bind(server, (struct sockaddr *)&addr, sizeof(addr));
}
