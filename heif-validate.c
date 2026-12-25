/* Bounded ISO-BMFF top-level box validator for HEIC/HEIF/HIF files.
 * Exact parity with sort.sh's shell box walker using pread() (zero forks).
 */
#define _POSIX_C_SOURCE 200809L
#include <ctype.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int read_all_at(int fd, void *buf, size_t n, off_t off) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    while (got < n) {
        ssize_t r = pread(fd, p + got, n - got, off + (off_t)got);
        if (r <= 0) return -1;
        got += (size_t)r;
    }
    return 0;
}

static uint32_t be32(const uint8_t *b) {
    return ((uint32_t)b[0] << 24) | ((uint32_t)b[1] << 16) |
           ((uint32_t)b[2] << 8) | (uint32_t)b[3];
}

static int is_heif_brand(const uint8_t *b) {
    static const char *const brands[] = {
        "heic", "heix", "heim", "heis",
        "hevc", "hevx", "hevm", "hevs",
        "mif1", "msf1"
    };
    for (size_t i = 0; i < sizeof(brands) / sizeof(brands[0]); i++) {
        if (memcmp(b, brands[i], 4) == 0) return 1;
    }
    return 0;
}

static void lower_str(const char *src, char *dst, size_t cap) {
    size_t i = 0;
    while (src[i] && i + 1 < cap) {
        dst[i] = (char)tolower((unsigned char)src[i]);
        i++;
    }
    dst[i] = '\0';
}

int main(int argc, char **argv) {
    if (argc != 3 || !argv[1][0] || !argv[2][0]) {
        fprintf(stderr, "usage: heif-validate <file> <ext>\n");
        return 2;
    }
    char ext[16];
    lower_str(argv[2], ext, sizeof(ext));
    if (strcmp(ext, "heic") != 0 && strcmp(ext, "heif") != 0 && strcmp(ext, "hif") != 0) {
        fprintf(stderr, "validate: unsupported heif extension (%s)\n", ext);
        return 1;
    }

    int fd = open(argv[1], O_RDONLY);
    if (fd < 0) {
        fprintf(stderr, "validate: heif open failed\n");
        return 1;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 0) {
        close(fd);
        fprintf(stderr, "validate: heif stat failed\n");
        return 1;
    }
    uint64_t file_size = (uint64_t)st.st_size;
    if (file_size <= 50000) {
        close(fd);
        fprintf(stderr, "validate: heif too small (%llu B)\n", (unsigned long long)file_size);
        return 1;
    }

    uint64_t offset = 0;
    int box_count = 0;
    int ftyp_seen = 0;
    int meta_seen = 0;

    while (offset < file_size) {
        if (box_count >= 4096) {
            close(fd);
            fprintf(stderr, "validate: heif has too many top-level boxes\n");
            return 1;
        }
        uint64_t remaining = file_size - offset;
        if (remaining < 8) {
            if (box_count > 0) break;
            close(fd);
            fprintf(stderr, "validate: heif truncated box header at byte %llu\n",
                    (unsigned long long)offset);
            return 1;
        }
        uint8_t hdr[16];
        if (read_all_at(fd, hdr, 8, (off_t)offset) != 0) {
            close(fd);
            fprintf(stderr, "validate: heif unreadable box size at byte %llu\n",
                    (unsigned long long)offset);
            return 1;
        }
        uint32_t size32 = be32(hdr);
        const uint8_t *type = hdr + 4;
        uint64_t header_size = 8;
        uint64_t box_size = 0;
        if (size32 == 0) {
            box_size = remaining;
        } else if (size32 == 1) {
            if (remaining < 16) {
                close(fd);
                fprintf(stderr, "validate: heif truncated extended box header at byte %llu\n",
                        (unsigned long long)offset);
                return 1;
            }
            if (read_all_at(fd, hdr + 8, 8, (off_t)(offset + 8)) != 0) {
                close(fd);
                fprintf(stderr, "validate: heif unreadable extended box size at byte %llu\n",
                        (unsigned long long)offset);
                return 1;
            }
            uint64_t hi = be32(hdr + 8);
            uint64_t lo = be32(hdr + 12);
            uint64_t max_hi = remaining >> 32;
            uint64_t max_lo = remaining & 0xffffffffULL;
            if (hi > max_hi || (hi == max_hi && lo > max_lo)) {
                close(fd);
                fprintf(stderr, "validate: heif box overruns EOF at byte %llu\n",
                        (unsigned long long)offset);
                return 1;
            }
            box_size = (hi << 32) | lo;
            header_size = 16;
        } else {
            box_size = size32;
        }

        if (box_size < header_size) {
            close(fd);
            fprintf(stderr, "validate: heif invalid box size %llu at byte %llu\n",
                    (unsigned long long)box_size, (unsigned long long)offset);
            return 1;
        }
        if (box_size > remaining) {
            close(fd);
            fprintf(stderr, "validate: heif box overruns EOF at byte %llu\n",
                    (unsigned long long)offset);
            return 1;
        }
        if (box_count == 0 && memcmp(type, "ftyp", 4) != 0) {
            close(fd);
            fprintf(stderr, "validate: heif first box is not ftyp\n");
            return 1;
        }

        if (memcmp(type, "ftyp", 4) == 0) {
            if (ftyp_seen != 0) {
                close(fd);
                fprintf(stderr, "validate: heif has duplicate ftyp boxes\n");
                return 1;
            }
            if (box_size < header_size + 8 || ((box_size - header_size - 8) % 4) != 0) {
                close(fd);
                fprintf(stderr, "validate: heif malformed ftyp box\n");
                return 1;
            }
            uint64_t b_off = offset + header_size;
            uint64_t b_end = offset + box_size;
            uint8_t brand[4];
            if (read_all_at(fd, brand, 4, (off_t)b_off) != 0) {
                close(fd);
                return 1;
            }
            if (is_heif_brand(brand)) ftyp_seen = 1;
            b_off += 8;
            while (b_off < b_end) {
                if (read_all_at(fd, brand, 4, (off_t)b_off) != 0) {
                    close(fd);
                    return 1;
                }
                if (is_heif_brand(brand)) ftyp_seen = 1;
                b_off += 4;
            }
            if (!ftyp_seen) {
                close(fd);
                fprintf(stderr, "validate: ftyp has no HEIF-compatible brand\n");
                return 1;
            }
        } else if (memcmp(type, "meta", 4) == 0) {
            if (box_size < header_size + 4) {
                close(fd);
                fprintf(stderr, "validate: heif malformed meta box\n");
                return 1;
            }
            meta_seen = 1;
        }

        offset += box_size;
        box_count++;
    }

    close(fd);
    if (!ftyp_seen) {
        fprintf(stderr, "validate: heif missing ftyp box\n");
        return 1;
    }
    if (!meta_seen) {
        fprintf(stderr, "validate: heif missing meta box\n");
        return 1;
    }
    return 0;
}
