#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static int write_all(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t off = 0;
    while (off < len) {
        ssize_t n = write(fd, p + off, len - off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        off += (size_t)n;
    }
    return 0;
}

static void put_be32(uint8_t *out, uint32_t v) {
    out[0] = (uint8_t)((v >> 24) & 0xFF);
    out[1] = (uint8_t)((v >> 16) & 0xFF);
    out[2] = (uint8_t)((v >> 8) & 0xFF);
    out[3] = (uint8_t)(v & 0xFF);
}

int main(int argc, char **argv) {
    if (argc < 5) {
        fprintf(stderr, "usage: exiftool-client <sock_path> <timeout_sec> <flags> <arg1> [arg2 ...]\n");
        return 2;
    }
    const char *sock_path = argv[1];
    char *endp = NULL;
    unsigned long timeout_ul = strtoul(argv[2], &endp, 10);
    if (!endp || *endp != '\0' || timeout_ul < 1 || timeout_ul > 300) {
        return 2;
    }
    unsigned long flags_ul = strtoul(argv[3], &endp, 10);
    if (!endp || *endp != '\0' || flags_ul > 255) {
        return 2;
    }

    size_t payload_len = 0;
    for (int i = 4; i < argc; i++) {
        const char *a = argv[i];
        size_t alen = strlen(a);
        for (size_t j = 0; j < alen; j++) {
            if (a[j] == '\n' || a[j] == '\r') {
                return 2;
            }
        }
        if (alen > 65536 || payload_len + alen + 1 > 65536) {
            return 2;
        }
        payload_len += alen + 1;
    }

    uint8_t *payload = (uint8_t *)malloc(payload_len);
    if (!payload) return 125;
    size_t off = 0;
    for (int i = 4; i < argc; i++) {
        size_t alen = strlen(argv[i]);
        memcpy(payload + off, argv[i], alen);
        off += alen;
        payload[off++] = '\0';
    }

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    if (strlen(sock_path) >= sizeof(addr.sun_path)) {
        free(payload);
        return 125;
    }
    addr.sun_family = AF_UNIX;
    strcpy(addr.sun_path, sock_path);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        free(payload);
        return 125;
    }
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        free(payload);
        return 125;
    }

    uint8_t hdr[12];
    put_be32(hdr, (uint32_t)timeout_ul);
    put_be32(hdr + 4, (uint32_t)flags_ul);
    put_be32(hdr + 8, (uint32_t)payload_len);

    if (write_all(fd, hdr, sizeof(hdr)) < 0 ||
        write_all(fd, payload, payload_len) < 0) {
        close(fd);
        free(payload);
        return 125;
    }
    free(payload);
    shutdown(fd, SHUT_WR);

    uint8_t rc_byte = 125;
    ssize_t n;
    do {
        n = read(fd, &rc_byte, 1);
    } while (n < 0 && errno == EINTR);
    if (n != 1) {
        close(fd);
        return 125;
    }

    uint8_t buf[65536];
    for (;;) {
        n = read(fd, buf, sizeof(buf));
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return 1;
        }
        if (n == 0) break;
        if (write_all(STDOUT_FILENO, buf, (size_t)n) < 0) {
            close(fd);
            return 1;
        }
    }

    close(fd);
    return (int)rc_byte;
}
