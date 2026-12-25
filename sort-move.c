#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#ifndef RENAME_NOREPLACE
#define RENAME_NOREPLACE (1 << 0)
#endif

static int sys_renameat2(int olddirfd, const char *oldpath,
                         int newdirfd, const char *newpath,
                         unsigned int flags) {
#ifdef SYS_renameat2
    return (int)syscall(SYS_renameat2, olddirfd, oldpath, newdirfd, newpath, flags);
#else
    errno = ENOSYS;
    return -1;
#endif
}

static int parse_dev_ino(const char *s, dev_t *out_dev, ino_t *out_ino) {
    const char *colon = strchr(s, ':');
    if (!colon || colon == s || colon[1] == '\0') return -1;
    char *endp = NULL;
    errno = 0;
    unsigned long long d = strtoull(s, &endp, 10);
    if (errno || endp != colon) return -1;
    errno = 0;
    unsigned long long ino = strtoull(colon + 1, &endp, 10);
    if (errno || !endp || *endp != '\0') return -1;
    *out_dev = (dev_t)d;
    *out_ino = (ino_t)ino;
    return 0;
}

static int valid_segment(const char *seg) {
    if (!seg || seg[0] == '\0') return 0;
    if (strcmp(seg, ".") == 0 || strcmp(seg, "..") == 0) return 0;
    if (strchr(seg, '/') != NULL) return 0;
    return 1;
}

/* Walk an absolute directory path from "/" using O_NOFOLLOW at every hop. */
static int open_abs_dir_nofollow(const char *path, int create_last) {
    (void)create_last;
    if (!path || path[0] != '/') return -1;
    int fd = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return -1;

    char *copy = strdup(path);
    if (!copy) {
        close(fd);
        return -1;
    }
    char *p = copy;
    while (*p == '/') p++;
    while (*p != '\0') {
        char *slash = strchr(p, '/');
        if (slash) *slash = '\0';
        if (strcmp(p, ".") == 0 || strcmp(p, "..") == 0) {
            free(copy);
            close(fd);
            errno = EINVAL;
            return -1;
        }
        int next_fd = openat(fd, p, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        close(fd);
        if (next_fd < 0) {
            free(copy);
            return -1;
        }
        fd = next_fd;
        if (!slash) break;
        p = slash + 1;
        while (*p == '/') p++;
    }
    free(copy);
    return fd;
}

static int open_rel_dir_mkdir_nofollow(int root_fd, const char *rel) {
    if (!rel || rel[0] == '\0' || rel[0] == '/') {
        errno = EINVAL;
        return -1;
    }
    int fd = dup(root_fd);
    if (fd < 0) return -1;

    char *copy = strdup(rel);
    if (!copy) {
        close(fd);
        return -1;
    }
    char *p = copy;
    while (*p != '\0') {
        char *slash = strchr(p, '/');
        if (slash) *slash = '\0';
        if (!valid_segment(p)) {
            free(copy);
            close(fd);
            errno = EINVAL;
            return -1;
        }
        if (mkdirat(fd, p, 0775) < 0 && errno != EEXIST) {
            free(copy);
            close(fd);
            return -1;
        }
        int next_fd = openat(fd, p, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
        close(fd);
        if (next_fd < 0) {
            free(copy);
            return -1;
        }
        fd = next_fd;
        if (!slash) break;
        p = slash + 1;
        if (*p == '\0') {
            /* reject trailing slash */
            break;
        }
    }
    free(copy);
    return fd;
}

static int verify_dir_canonical(const char *abs_path, int expected_fd) {
    struct stat expected_st;
    if (fstat(expected_fd, &expected_st) < 0) return 0;
    int check_fd = open_abs_dir_nofollow(abs_path, 0);
    if (check_fd < 0) return 0;
    struct stat cur_st;
    int ok = (fstat(check_fd, &cur_st) == 0 &&
              cur_st.st_dev == expected_st.st_dev &&
              cur_st.st_ino == expected_st.st_ino);
    close(check_fd);
    return ok;
}

int main(int argc, char **argv) {
    if (argc != 8) {
        fprintf(stderr, "usage: sort-move <src> <root> <rel> <base> <name> <ext> <dev:ino>\n");
        return 2;
    }
    const char *src_path = argv[1];
    const char *root_dir = argv[2];
    const char *rel_dir  = argv[3];
    const char *base     = argv[4];
    const char *name     = argv[5];
    const char *ext      = argv[6];
    const char *exp_id   = argv[7];

    if (src_path[0] != '/' || root_dir[0] != '/' || !valid_segment(base)) {
        fprintf(stderr, "sort-move: invalid path arguments\n");
        return 2;
    }
    dev_t exp_dev = 0;
    ino_t exp_ino = 0;
    if (parse_dev_ino(exp_id, &exp_dev, &exp_ino) < 0) {
        fprintf(stderr, "sort-move: invalid dev:ino\n");
        return 2;
    }

    char *src_parent = strdup(src_path);
    if (!src_parent) return 1;
    char *last_slash = strrchr(src_parent, '/');
    if (!last_slash) {
        free(src_parent);
        return 2;
    }
    const char *src_leaf = last_slash + 1;
    if (!valid_segment(src_leaf)) {
        free(src_parent);
        fprintf(stderr, "sort-move: invalid source leaf\n");
        return 2;
    }
    if (last_slash == src_parent) {
        last_slash[1] = '\0';
    } else {
        *last_slash = '\0';
    }

    int src_fd = open_abs_dir_nofollow(src_parent, 0);
    if (src_fd < 0) {
        fprintf(stderr, "sort-move: unsafe source parent (%s)\n", strerror(errno));
        free(src_parent);
        return 1;
    }

    struct stat src_st;
    if (fstatat(src_fd, src_leaf, &src_st, AT_SYMLINK_NOFOLLOW) < 0) {
        fprintf(stderr, "sort-move: cannot stat source (%s)\n", strerror(errno));
        close(src_fd);
        free(src_parent);
        return 1;
    }
    if (!S_ISREG(src_st.st_mode)) {
        fprintf(stderr, "sort-move: source is not a regular file\n");
        close(src_fd);
        free(src_parent);
        return 1;
    }
    if (src_st.st_dev != exp_dev || src_st.st_ino != exp_ino) {
        fprintf(stderr, "sort-move: source changed after validation\n");
        close(src_fd);
        free(src_parent);
        return 1;
    }

    int root_fd = open_abs_dir_nofollow(root_dir, 0);
    if (root_fd < 0) {
        fprintf(stderr, "sort-move: unsafe output root (%s)\n", strerror(errno));
        close(src_fd);
        free(src_parent);
        return 1;
    }
    int dst_fd = open_rel_dir_mkdir_nofollow(root_fd, rel_dir);
    close(root_fd);
    if (dst_fd < 0) {
        fprintf(stderr, "sort-move: unsafe output directory (%s)\n", strerror(errno));
        close(src_fd);
        free(src_parent);
        return 1;
    }

    struct stat dst_dir_st;
    if (fstat(dst_fd, &dst_dir_st) < 0) {
        fprintf(stderr, "sort-move: cannot fstat output subdir\n");
        close(dst_fd);
        close(src_fd);
        free(src_parent);
        return 1;
    }
    if (dst_dir_st.st_dev != src_st.st_dev) {
        close(dst_fd);
        close(src_fd);
        free(src_parent);
        return 18; /* EXDEV */
    }

    size_t root_len = strlen(root_dir);
    while (root_len > 1 && root_dir[root_len - 1] == '/') root_len--;
    size_t rel_len = strlen(rel_dir);
    while (rel_len > 0 && rel_dir[rel_len - 1] == '/') rel_len--;

    char dst_abs[PATH_MAX];
    int dn = snprintf(dst_abs, sizeof(dst_abs), "%.*s/%.*s",
                      (int)root_len, root_dir, (int)rel_len, rel_dir);
    if (dn < 0 || (size_t)dn >= sizeof(dst_abs)) {
        fprintf(stderr, "sort-move: output path too long\n");
        close(dst_fd);
        close(src_fd);
        free(src_parent);
        return 1;
    }

    char leaf[NAME_MAX + 1];
    if (snprintf(leaf, sizeof(leaf), "%s", base) >= (int)sizeof(leaf)) {
        fprintf(stderr, "sort-move: filename too long\n");
        close(dst_fd);
        close(src_fd);
        free(src_parent);
        return 1;
    }

    int rc = 1;
    for (int n = 1; n <= 999; n++) {
        if (n > 1) {
            int ln;
            if (ext[0] != '\0') {
                ln = snprintf(leaf, sizeof(leaf), "%s_%d.%s", name, n, ext);
            } else {
                ln = snprintf(leaf, sizeof(leaf), "%s_%d", name, n);
            }
            if (ln < 0 || ln >= (int)sizeof(leaf) || !valid_segment(leaf)) {
                fprintf(stderr, "sort-move: candidate filename invalid\n");
                break;
            }
        }

        if (sys_renameat2(src_fd, src_leaf, dst_fd, leaf, RENAME_NOREPLACE) == 0) {
            struct stat moved_st;
            int moved_ok = (fstatat(dst_fd, leaf, &moved_st, AT_SYMLINK_NOFOLLOW) == 0 &&
                            S_ISREG(moved_st.st_mode) &&
                            moved_st.st_dev == exp_dev &&
                            moved_st.st_ino == exp_ino);
            int src_canon = verify_dir_canonical(src_parent, src_fd);
            int dst_canon = verify_dir_canonical(dst_abs, dst_fd);
            if (!moved_ok || !src_canon || !dst_canon) {
                /* Attempt atomic exact-inode return through pinned FDs. */
                if (sys_renameat2(dst_fd, leaf, src_fd, src_leaf, RENAME_NOREPLACE) == 0) {
                    fprintf(stderr, "sort-move: path or source changed during move; recovered\n");
                } else {
                    fprintf(stderr, "sort-move: path or source changed and recovery failed (%s)\n",
                            strerror(errno));
                }
                break;
            }
            printf("%s/%s\n", dst_abs, leaf);
            rc = 0;
            break;
        }

        if (errno == EEXIST) {
            struct stat existing_st;
            if (fstatat(dst_fd, leaf, &existing_st, AT_SYMLINK_NOFOLLOW) == 0) {
                if (S_ISLNK(existing_st.st_mode)) {
                    fprintf(stderr, "sort-move: unsafe destination symlink\n");
                    break;
                }
                if (!S_ISREG(existing_st.st_mode)) {
                    fprintf(stderr, "sort-move: unsafe non-file destination\n");
                    break;
                }
            }
            continue;
        }

        if (errno == ENOSYS) {
            rc = 125; /* caller falls back to Bash move_with_suffix */
            break;
        }
        if (errno == EXDEV) {
            rc = 18;
            break;
        }
        fprintf(stderr, "sort-move: renameat2 failed (%s)\n", strerror(errno));
        break;
    }

    close(dst_fd);
    close(src_fd);
    free(src_parent);
    return rc;
}
