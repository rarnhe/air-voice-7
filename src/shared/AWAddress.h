#pragma once
#include <netinet/in.h>
#include <stdint.h>
// Upstream sockets are IPv4 only. Filter the very sockaddr passed to connect.
static inline int AWPublicAddress(const struct sockaddr *addr) {
    if (!addr || addr->sa_family != AF_INET) return 0;
    uint32_t ip = ntohl(((const struct sockaddr_in *)addr)->sin_addr.s_addr);
    unsigned a = ip >> 24, b = (ip >> 16) & 255, c = (ip >> 8) & 255;
    return a && a < 224 && a != 10 && a != 127 &&
        !(a == 100 && b >= 64 && b <= 127) && !(a == 169 && b == 254) &&
        !(a == 172 && b >= 16 && b <= 31) &&
        !(a == 192 && (b == 168 || (b == 0 && c <= 2) || (b == 88 && c == 99))) &&
        !(a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100))) &&
        !(a == 203 && b == 0 && c == 113);
}
