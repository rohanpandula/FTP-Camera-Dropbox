FROM alpine:3.24.1 AS builder
RUN apk add --no-cache gcc musl-dev libraw-dev linux-headers
COPY raw-validate.c /tmp/raw-validate.c
COPY heif-validate.c /tmp/heif-validate.c
COPY exiftool-client.c /tmp/exiftool-client.c
COPY sort-move.c /tmp/sort-move.c
RUN gcc -O2 -Wall -Wextra /tmp/raw-validate.c -lraw_r -o /usr/local/bin/raw-validate \
    && gcc -O2 -Wall -Wextra /tmp/heif-validate.c -o /usr/local/bin/heif-validate \
    && gcc -O2 -Wall -Wextra /tmp/exiftool-client.c -o /usr/local/bin/exiftool-client \
    && gcc -O2 -Wall -Wextra -D_GNU_SOURCE /tmp/sort-move.c -o /usr/local/bin/sort-move

FROM alpine:3.24.1
RUN apk add --no-cache bash inotify-tools exiftool coreutils findutils curl jq util-linux libraw-tools \
    && install -d -m 0700 -o 99 -g 100 /var/lib/camera-sorter
COPY --from=builder /usr/local/bin/raw-validate /usr/local/bin/raw-validate
COPY --from=builder /usr/local/bin/heif-validate /usr/local/bin/heif-validate
COPY --from=builder /usr/local/bin/exiftool-client /usr/local/bin/exiftool-client
COPY --from=builder /usr/local/bin/sort-move /usr/local/bin/sort-move
COPY exiftool-pool /usr/local/bin/exiftool-pool
COPY sort.sh /sort.sh
RUN chmod +x /sort.sh /usr/local/bin/raw-validate /usr/local/bin/heif-validate /usr/local/bin/exiftool-client /usr/local/bin/sort-move /usr/local/bin/exiftool-pool
USER 99:100
CMD ["/sort.sh"]