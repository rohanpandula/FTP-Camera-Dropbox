/* Unpack-only LibRaw RAW validator: verifies header + full RAW payload decode
 * with explicit non-zero exit codes, without demosaicing or writing 300-600 MB PPMs.
 */
#include <libraw/libraw.h>
#include <stdio.h>

int main(int argc, char **argv) {
    if (argc != 2 || !argv[1] || !argv[1][0]) {
        fprintf(stderr, "usage: raw-validate <file>\n");
        return 2;
    }
    libraw_data_t *iprc = libraw_init(0);
    if (!iprc) {
        fprintf(stderr, "libraw_init failed\n");
        return 1;
    }
    int rc = libraw_open_file(iprc, argv[1]);
    if (rc != LIBRAW_SUCCESS) {
        fprintf(stderr, "open_file failed: %s\n", libraw_strerror(rc));
        libraw_close(iprc);
        return 1;
    }
    if (iprc->idata.raw_count == 0) {
        fprintf(stderr, "no raw image payload\n");
        libraw_close(iprc);
        return 1;
    }
    rc = libraw_unpack(iprc);
    if (rc != LIBRAW_SUCCESS) {
        fprintf(stderr, "unpack failed: %s\n", libraw_strerror(rc));
        libraw_close(iprc);
        return 1;
    }
    if (iprc->progress_flags == 0) {
        fprintf(stderr, "unpack incomplete\n");
        libraw_close(iprc);
        return 1;
    }
    libraw_close(iprc);
    return 0;
}
