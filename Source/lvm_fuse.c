#define FUSE_USE_VERSION 26
#define _DARWIN_USE_64_BIT_INODE

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/disk.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/time.h>
#include <sys/types.h>
#include <sys/xattr.h>
#include <unistd.h>

#include "SCMHelper.h"
#include "ext4fs.h"
#include "fuse_headers/fuse.h"

#define MAX_PV_FDS 32
#define MAX_SPANS 256

typedef struct {
    int fd_index;
    uint64_t base_offset;
    uint64_t length;
    uint64_t logical_start;
} lvm_span_t;

typedef struct {
    int fds[MAX_PV_FDS];
    int fd_count;
    lvm_span_t spans[MAX_SPANS];
    int span_count;
    uint64_t total_size;
    bool read_only;
    pthread_mutex_t io_lock;
} lvm_dev_ctx_t;

typedef struct open_node {
    uint64_t ino;
    int refcount;
    struct open_node *next;
} open_node_t;

static lvm_dev_ctx_t g_dev;
static ext4fs_volume *g_vol = NULL;
static pthread_mutex_t g_state_lock = PTHREAD_MUTEX_INITIALIZER;
static open_node_t *g_open_list = NULL;
static uid_t g_host_uid = 0;
static gid_t g_host_gid = 0;
static bool g_unmounted = false;
static int32_t g_unmount_error = 0;

static void close_all_pv_fds(void) {
    for (int i = 0; i < g_dev.fd_count; i++) {
        if (g_dev.fds[i] >= 0) {
            close(g_dev.fds[i]);
            g_dev.fds[i] = -1;
        }
    }
}

static int32_t clean_unmount_vol(void) {
    pthread_mutex_lock(&g_state_lock);
    if (!g_unmounted && g_vol != NULL) {
        g_unmounted = true;
        ext4fs_volume *v = g_vol;
        g_vol = NULL;
        pthread_mutex_unlock(&g_state_lock);
        int32_t err = ext4fs_unmount(v);
        if (err != 0) {
            g_unmount_error = err;
            fprintf(stderr, "ext4fs_unmount failed: errno=%d\n", err);
        }
        close_all_pv_fds();
        return g_unmount_error;
    }
    int32_t err = g_unmount_error;
    pthread_mutex_unlock(&g_state_lock);
    return err;
}

static void on_term_signal(int sig) {
    (void)sig;
    // Allow fuse_main_real to exit cleanly and trigger destroy()
}

/* ---------- Multi-span aligned block device callbacks ---------- */

static int32_t pread_aligned(int fd, uint64_t offset, uint8_t *dst, size_t len) {
    uint64_t aligned_start = (offset / 512ULL) * 512ULL;
    size_t skip = (size_t)(offset - aligned_start);
    size_t aligned_len = ((skip + len + 511ULL) / 512ULL) * 512ULL;
    uint8_t *buf = (uint8_t *)malloc(aligned_len);
    if (!buf) return ENOMEM;

    size_t total = 0;
    while (total < aligned_len) {
        ssize_t n = pread(fd, buf + total, aligned_len - total, (off_t)(aligned_start + total));
        if (n < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            free(buf);
            return e ? e : EIO;
        }
        if (n == 0) {
            free(buf);
            return EIO;
        }
        total += (size_t)n;
    }
    memcpy(dst, buf + skip, len);
    free(buf);
    return 0;
}

static int32_t pwrite_aligned(int fd, uint64_t offset, const uint8_t *src, size_t len) {
    uint64_t aligned_start = (offset / 512ULL) * 512ULL;
    size_t skip = (size_t)(offset - aligned_start);
    size_t aligned_len = ((skip + len + 511ULL) / 512ULL) * 512ULL;

    const uint8_t *write_ptr = src;
    uint8_t *rmw_buf = NULL;

    if (skip != 0 || (len % 512ULL) != 0) {
        rmw_buf = (uint8_t *)malloc(aligned_len);
        if (!rmw_buf) return ENOMEM;
        size_t rtotal = 0;
        while (rtotal < aligned_len) {
            ssize_t n = pread(fd, rmw_buf + rtotal, aligned_len - rtotal, (off_t)(aligned_start + rtotal));
            if (n < 0) {
                if (errno == EINTR) continue;
                int e = errno;
                free(rmw_buf);
                return e ? e : EIO;
            }
            if (n == 0) {
                free(rmw_buf);
                return EIO;
            }
            rtotal += (size_t)n;
        }
        memcpy(rmw_buf + skip, src, len);
        write_ptr = rmw_buf;
    }

    size_t wtotal = 0;
    while (wtotal < aligned_len) {
        ssize_t n = pwrite(fd, write_ptr + wtotal, aligned_len - wtotal, (off_t)(aligned_start + wtotal));
        if (n < 0) {
            if (errno == EINTR) continue;
            int e = errno;
            free(rmw_buf);
            return e ? e : EIO;
        }
        if (n == 0) {
            free(rmw_buf);
            return EIO;
        }
        wtotal += (size_t)n;
    }
    free(rmw_buf);
    return 0;
}

static int32_t lvm_dev_read(void *ctx, uint64_t offset, void *buf, size_t len) {
    lvm_dev_ctx_t *d = (lvm_dev_ctx_t *)ctx;
    if (offset > d->total_size || len > d->total_size - offset) return EINVAL;
    if (len == 0) return 0;

    uint8_t *out = (uint8_t *)buf;
    size_t done = 0;
    uint64_t end = offset + len;

    pthread_mutex_lock(&d->io_lock);
    for (int i = 0; i < d->span_count && done < len; i++) {
        lvm_span_t *s = &d->spans[i];
        uint64_t s_end = s->logical_start + s->length;
        uint64_t left = offset > s->logical_start ? offset : s->logical_start;
        uint64_t right = end < s_end ? end : s_end;
        if (left < right) {
            uint64_t phys = s->base_offset + (left - s->logical_start);
            size_t chunk = (size_t)(right - left);
            int32_t err = pread_aligned(d->fds[s->fd_index], phys, out + done, chunk);
            if (err != 0) {
                pthread_mutex_unlock(&d->io_lock);
                return err;
            }
            done += chunk;
        }
    }
    pthread_mutex_unlock(&d->io_lock);
    return (done == len) ? 0 : EIO;
}

static int32_t lvm_dev_write(void *ctx, uint64_t offset, const void *buf, size_t len) {
    lvm_dev_ctx_t *d = (lvm_dev_ctx_t *)ctx;
    if (d->read_only) return EROFS;
    if (offset > d->total_size || len > d->total_size - offset) return EINVAL;
    if (len == 0) return 0;

    const uint8_t *in = (const uint8_t *)buf;
    size_t done = 0;
    uint64_t end = offset + len;

    pthread_mutex_lock(&d->io_lock);
    for (int i = 0; i < d->span_count && done < len; i++) {
        lvm_span_t *s = &d->spans[i];
        uint64_t s_end = s->logical_start + s->length;
        uint64_t left = offset > s->logical_start ? offset : s->logical_start;
        uint64_t right = end < s_end ? end : s_end;
        if (left < right) {
            uint64_t phys = s->base_offset + (left - s->logical_start);
            size_t chunk = (size_t)(right - left);
            int32_t err = pwrite_aligned(d->fds[s->fd_index], phys, in + done, chunk);
            if (err != 0) {
                pthread_mutex_unlock(&d->io_lock);
                return err;
            }
            done += chunk;
        }
    }
    pthread_mutex_unlock(&d->io_lock);
    return (done == len) ? 0 : EIO;
}

static int32_t flush_one_pv(int fd) {
    struct stat st;
    if (fstat(fd, &st) != 0) return errno ? errno : EIO;
    if (S_ISBLK(st.st_mode) || S_ISCHR(st.st_mode)) {
        // Raw disks reject fsync/F_FULLFSYNC (ENOTTY). Ask the driver to flush
        // its write cache instead, matching ext4-core's own device layer.
        dk_synchronize_t request;
        memset(&request, 0, sizeof(request));
        if (ioctl(fd, DKIOCSYNCHRONIZE, &request) == 0) return 0;
        if (ioctl(fd, DKIOCSYNCHRONIZECACHE) == 0) return 0;
        int e = errno;
        // Some virtual devices (disk images) implement neither; their writes
        // have already reached the backing store.
        if (e == ENOTTY) return 0;
        return e ? e : EIO;
    }
    if (fcntl(fd, F_FULLFSYNC) == 0) return 0;
    if (fsync(fd) == 0) return 0;
    return errno ? errno : EIO;
}

static int32_t lvm_dev_flush(void *ctx) {
    lvm_dev_ctx_t *d = (lvm_dev_ctx_t *)ctx;
    if (d->read_only) return 0;
    pthread_mutex_lock(&d->io_lock);
    int32_t first_err = 0;
    for (int i = 0; i < d->fd_count; i++) {
        if (d->fds[i] < 0) continue;
        int32_t e = flush_one_pv(d->fds[i]);
        if (e != 0 && first_err == 0) first_err = e;
    }
    pthread_mutex_unlock(&d->io_lock);
    return first_err;
}

/* ---------- Span map parser ("fd_index base_offset length" per line) ---------- */

static int load_spans_file(const char *path, int expected_fds) {
    FILE *f = fopen(path, "r");
    if (!f) return -1;

    g_dev.span_count = 0;
    g_dev.total_size = 0;

    char line[256];
    while (fgets(line, sizeof(line), f)) {
        if (line[0] == '#' || line[0] == '\n' || line[0] == '\r') continue;
        int idx = -1;
        unsigned long long base = 0, len = 0;
        if (sscanf(line, "%d %llu %llu", &idx, &base, &len) != 3) {
            fclose(f);
            return -1;
        }
        if (idx < 0 || idx >= expected_fds || len == 0 || g_dev.span_count >= MAX_SPANS) {
            fclose(f);
            return -1;
        }
        lvm_span_t *s = &g_dev.spans[g_dev.span_count++];
        s->fd_index = idx;
        s->base_offset = (uint64_t)base;
        s->length = (uint64_t)len;
        s->logical_start = g_dev.total_size;
        g_dev.total_size += s->length;
    }
    fclose(f);
    return (g_dev.span_count > 0 && g_dev.total_size >= 4096) ? 0 : -1;
}

/* ---------- Inode tracking & path resolution helpers ---------- */

static void ref_ino(uint64_t ino) {
    pthread_mutex_lock(&g_state_lock);
    for (open_node_t *n = g_open_list; n; n = n->next) {
        if (n->ino == ino) {
            n->refcount++;
            pthread_mutex_unlock(&g_state_lock);
            return;
        }
    }
    open_node_t *n = (open_node_t *)calloc(1, sizeof(open_node_t));
    if (n) {
        n->ino = ino;
        n->refcount = 1;
        n->next = g_open_list;
        g_open_list = n;
    }
    pthread_mutex_unlock(&g_state_lock);
}

static void unref_ino(uint64_t ino) {
    bool should_reclaim = false;
    pthread_mutex_lock(&g_state_lock);
    open_node_t **pp = &g_open_list;
    while (*pp) {
        if ((*pp)->ino == ino) {
            (*pp)->refcount--;
            if ((*pp)->refcount <= 0) {
                open_node_t *del = *pp;
                *pp = del->next;
                free(del);
                should_reclaim = true;
            }
            break;
        }
        pp = &(*pp)->next;
    }
    ext4fs_volume *v = g_vol;
    pthread_mutex_unlock(&g_state_lock);

    if (should_reclaim && v != NULL) {
        ext4fs_attr a;
        if (ext4fs_getattr(v, ino, &a) == 0 && a.nlink == 0) {
            ext4fs_reclaim(v, ino);
        }
    }
}

static int32_t resolve_path(const char *path, ext4fs_attr *out) {
    if (!g_vol) return EIO;
    if (!path || path[0] == '\0' || (path[0] == '/' && path[1] == '\0')) {
        return ext4fs_getattr(g_vol, EXT4FS_ROOT_INO, out);
    }
    const char *p = path;
    while (*p == '/') p++;
    uint64_t cur = EXT4FS_ROOT_INO;
    if (*p == '\0') {
        return ext4fs_getattr(g_vol, cur, out);
    }

    ext4fs_attr attr;
    while (*p != '\0') {
        const char *slash = strchr(p, '/');
        size_t len = slash ? (size_t)(slash - p) : strlen(p);
        if (len > 0) {
            int32_t err = ext4fs_lookup(g_vol, cur, (const uint8_t *)p, len, &attr);
            if (err != 0) return err;
            cur = attr.ino;
        }
        if (!slash) break;
        p = slash + 1;
        while (*p == '/') p++;
    }
    *out = attr;
    return 0;
}

static int32_t split_parent_and_name(const char *path, ext4fs_attr *parent_out, const uint8_t **name_out, size_t *name_len_out) {
    if (!path || path[0] != '/') return EINVAL;
    size_t plen = strlen(path);
    while (plen > 1 && path[plen - 1] == '/') plen--;
    if (plen <= 1) return EINVAL;

    const char *last_slash = NULL;
    for (size_t i = 0; i < plen; i++) {
        if (path[i] == '/') last_slash = path + i;
    }
    if (!last_slash) return EINVAL;

    size_t dir_len = (size_t)(last_slash - path);
    char dir_path[PATH_MAX];
    if (dir_len == 0) {
        dir_path[0] = '/';
        dir_path[1] = '\0';
    } else {
        if (dir_len >= sizeof(dir_path)) return ENAMETOOLONG;
        memcpy(dir_path, path, dir_len);
        dir_path[dir_len] = '\0';
    }

    const char *name = last_slash + 1;
    size_t nlen = (size_t)((path + plen) - name);
    if (nlen == 0 || nlen > 255) return ENAMETOOLONG;

    int32_t err = resolve_path(dir_path, parent_out);
    if (err != 0) return err;
    *name_out = (const uint8_t *)name;
    *name_len_out = nlen;
    return 0;
}

static void fill_stat(const ext4fs_attr *a, struct stat *st) {
    memset(st, 0, sizeof(*st));
    st->st_ino = a->ino;
    st->st_mode = (mode_t)a->mode;
    st->st_nlink = (nlink_t)a->nlink;
    // Map ownership to current host user so Finder/Terminal can read & edit seamlessly
    st->st_uid = g_host_uid;
    st->st_gid = g_host_gid;
    st->st_rdev = (dev_t)a->rdev;
    st->st_size = (off_t)a->size;
    st->st_blksize = 4096;
    st->st_blocks = (blkcnt_t)((a->alloc_size + 511ULL) / 512ULL);
    st->st_atimespec.tv_sec = (time_t)a->atime.sec;
    st->st_atimespec.tv_nsec = (long)a->atime.nsec;
    st->st_mtimespec.tv_sec = (time_t)a->mtime.sec;
    st->st_mtimespec.tv_nsec = (long)a->mtime.nsec;
    st->st_ctimespec.tv_sec = (time_t)a->ctime.sec;
    st->st_ctimespec.tv_nsec = (long)a->ctime.nsec;
    if (a->has_btime) {
        st->st_birthtimespec.tv_sec = (time_t)a->btime.sec;
        st->st_birthtimespec.tv_nsec = (long)a->btime.nsec;
    }
    st->st_flags = a->flags;
    st->st_gen = a->generation;
}

/* ---------- FUSE operations ---------- */

static int lvm_debug_on(void) {
    static int v = -1;
    if (v < 0) v = getenv("LVM_FUSE_DEBUG") != NULL;
    return v;
}
#define DBG(...) do { if (lvm_debug_on()) fprintf(stderr, __VA_ARGS__); } while (0)

static int lvm_getattr(const char *path, struct stat *st) {
    ext4fs_attr a;
    int32_t err = resolve_path(path, &a);
    if (err != 0) return -err;
    fill_stat(&a, st);
    return 0;
}

static int lvm_fgetattr(const char *path, struct stat *st, struct fuse_file_info *fi) {
    if (fi && fi->fh != 0) {
        ext4fs_attr a;
        int32_t err = ext4fs_getattr(g_vol, fi->fh, &a);
        if (err != 0) return -err;
        fill_stat(&a, st);
        return 0;
    }
    return lvm_getattr(path, st);
}

static int lvm_access(const char *path, int mask) {
    ext4fs_attr a;
    int32_t err = resolve_path(path, &a);
    if (err != 0) return -err;
    if ((mask & W_OK) && g_dev.read_only) return -EROFS;
    return 0;
}

static int lvm_readlink(const char *path, char *buf, size_t size) {
    if (size == 0) return -EINVAL;
    ext4fs_attr a;
    int32_t err = resolve_path(path, &a);
    if (err != 0) return -err;
    size_t out_len = 0;
    err = ext4fs_readlink(g_vol, a.ino, (uint8_t *)buf, size - 1, &out_len);
    if (err == ERANGE) {
        buf[size - 1] = '\0';
        return 0;
    }
    if (err != 0) return -err;
    buf[out_len] = '\0';
    return 0;
}

typedef struct {
    void *buf;
    fuse_fill_dir_t filler;
} readdir_ctx_t;

static bool readdir_cb(void *ctx, const uint8_t *name, size_t name_len, uint64_t ino,
                       uint8_t file_type, uint64_t next_cookie, const ext4fs_attr *attr) {
    (void)ino;
    (void)file_type;
    (void)next_cookie;
    readdir_ctx_t *rc = (readdir_ctx_t *)ctx;
    char cname[256];
    size_t copy = name_len < 255 ? name_len : 255;
    memcpy(cname, name, copy);
    cname[copy] = '\0';
    if (attr) {
        struct stat st;
        fill_stat(attr, &st);
        return rc->filler(rc->buf, cname, &st, 0) == 0;
    }
    return rc->filler(rc->buf, cname, NULL, 0) == 0;
}

static int lvm_readdir(const char *path, void *buf, fuse_fill_dir_t filler, off_t offset, struct fuse_file_info *fi) {
    (void)offset;
    (void)fi;
    ext4fs_attr a;
    int32_t err = resolve_path(path, &a);
    if (err != 0) return -err;
    readdir_ctx_t rc = { .buf = buf, .filler = filler };
    uint64_t verifier = 0;
    err = ext4fs_readdir(g_vol, a.ino, 0, true, readdir_cb, &rc, &verifier);
    if (err != 0) return -err;
    return 0;
}

static int lvm_open(const char *path, struct fuse_file_info *fi) {
    if ((fi->flags & O_ACCMODE) != O_RDONLY && g_dev.read_only) return -EROFS;
    ext4fs_attr a;
    int32_t err = resolve_path(path, &a);
    if (err != 0) return -err;
    fi->fh = a.ino;
    ref_ino(a.ino);
    return 0;
}

static int lvm_create(const char *path, mode_t mode, struct fuse_file_info *fi) {
    DBG("lvm_create path=%s mode=%o\n", path, (unsigned)mode);
    if (g_dev.read_only) return -EROFS;
    ext4fs_attr parent;
    const uint8_t *name = NULL;
    size_t nlen = 0;
    int32_t err = split_parent_and_name(path, &parent, &name, &nlen);
    if (err != 0) return -err;

    ext4fs_attr created;
    uint32_t fmode = S_IFREG | (mode & 07777);
    // Inherit parent directory's on-disk Linux uid/gid so ownership stays clean on Linux
    err = ext4fs_create(g_vol, parent.ino, name, nlen, fmode, parent.uid, parent.gid, 0, &created);
    DBG("lvm_create ext4fs_create -> %d\n", err);
    if (err != 0) return -err;
    fi->fh = created.ino;
    ref_ino(created.ino);
    return 0;
}

static int lvm_read(const char *path, char *buf, size_t size, off_t offset, struct fuse_file_info *fi) {
    uint64_t ino = (fi && fi->fh != 0) ? fi->fh : 0;
    if (ino == 0) {
        ext4fs_attr a;
        int32_t err = resolve_path(path, &a);
        if (err != 0) return -err;
        ino = a.ino;
    }
    if (offset < 0) return -EINVAL;
    size_t got = 0;
    int32_t err = ext4fs_read(g_vol, ino, (uint64_t)offset, buf, size, &got);
    if (err != 0) return -err;
    return (int)got;
}

static int lvm_write(const char *path, const char *buf, size_t size, off_t offset, struct fuse_file_info *fi) {
    if (g_dev.read_only) return -EROFS;
    uint64_t ino = (fi && fi->fh != 0) ? fi->fh : 0;
    if (ino == 0) {
        ext4fs_attr a;
        int32_t err = resolve_path(path, &a);
        if (err != 0) return -err;
        ino = a.ino;
    }
    if (offset < 0) return -EINVAL;
    size_t wrote = 0;
    int32_t err = ext4fs_write(g_vol, ino, (uint64_t)offset, buf, size, &wrote);
    if (err != 0) return -err;
    return (int)wrote;
}

static int lvm_flush(const char *path, struct fuse_file_info *fi) {
    (void)path;
    (void)fi;
    if (g_dev.read_only || !g_vol) return 0;
    int32_t err = ext4fs_sync(g_vol);
    return err == 0 ? 0 : -err;
}

static int lvm_fsync(const char *path, int datasync, struct fuse_file_info *fi) {
    (void)path;
    (void)datasync;
    (void)fi;
    if (g_dev.read_only || !g_vol) return 0;
    int32_t err = ext4fs_sync(g_vol);
    return err == 0 ? 0 : -err;
}

static int lvm_fsyncdir(const char *path, int datasync, struct fuse_file_info *fi) {
    (void)path;
    (void)datasync;
    (void)fi;
    if (g_dev.read_only || !g_vol) return 0;
    int32_t err = ext4fs_sync(g_vol);
    return err == 0 ? 0 : -err;
}

static int lvm_release(const char *path, struct fuse_file_info *fi) {
    (void)path;
    if (fi && fi->fh != 0) {
        unref_ino(fi->fh);
        fi->fh = 0;
    }
    return 0;
}

static int lvm_truncate(const char *path, off_t size) {
    if (g_dev.read_only) return -EROFS;
    if (size < 0) return -EINVAL;
    ext4fs_attr a;
    int32_t err = resolve_path(path, &a);
    if (err != 0) return -err;
    ext4fs_setattr sa;
    memset(&sa, 0, sizeof(sa));
    sa.valid = EXT4FS_SET_SIZE;
    sa.size = (uint64_t)size;
    ext4fs_attr out;
    err = ext4fs_setattr_apply(g_vol, a.ino, &sa, &out);
    return err == 0 ? 0 : -err;
}

static int lvm_ftruncate(const char *path, off_t size, struct fuse_file_info *fi) {
    if (g_dev.read_only) return -EROFS;
    if (size < 0) return -EINVAL;
    if (fi && fi->fh != 0) {
        ext4fs_setattr sa;
        memset(&sa, 0, sizeof(sa));
        sa.valid = EXT4FS_SET_SIZE;
        sa.size = (uint64_t)size;
        ext4fs_attr out;
        int32_t err = ext4fs_setattr_apply(g_vol, fi->fh, &sa, &out);
        return err == 0 ? 0 : -err;
    }
    return lvm_truncate(path, size);
}

static int lvm_chmod(const char *path, mode_t mode) {
    if (g_dev.read_only) return -EROFS;
    ext4fs_attr a;
    int32_t err = resolve_path(path, &a);
    if (err != 0) return -err;
    ext4fs_setattr sa;
    memset(&sa, 0, sizeof(sa));
    sa.valid = EXT4FS_SET_MODE;
    sa.mode = (uint32_t)(mode & 07777);
    ext4fs_attr out;
    err = ext4fs_setattr_apply(g_vol, a.ino, &sa, &out);
    return err == 0 ? 0 : -err;
}

static int lvm_chown(const char *path, uid_t uid, gid_t gid) {
    (void)path;
    (void)uid;
    (void)gid;
    if (g_dev.read_only) return -EROFS;
    // Preserve Linux on-disk ownership rather than rewriting to macOS UID 501
    return 0;
}

static int lvm_utimens(const char *path, const struct timespec tv[2]) {
    if (g_dev.read_only) return -EROFS;
    ext4fs_attr a;
    int32_t err = resolve_path(path, &a);
    if (err != 0) return -err;
    ext4fs_setattr sa;
    memset(&sa, 0, sizeof(sa));
    if (tv) {
        if (tv[0].tv_nsec != UTIME_OMIT) {
            sa.valid |= EXT4FS_SET_ATIME;
            if (tv[0].tv_nsec == UTIME_NOW) {
                struct timeval now;
                gettimeofday(&now, NULL);
                sa.atime.sec = now.tv_sec;
                sa.atime.nsec = (uint32_t)(now.tv_usec * 1000);
            } else {
                sa.atime.sec = tv[0].tv_sec;
                sa.atime.nsec = (uint32_t)tv[0].tv_nsec;
            }
        }
        if (tv[1].tv_nsec != UTIME_OMIT) {
            sa.valid |= EXT4FS_SET_MTIME;
            if (tv[1].tv_nsec == UTIME_NOW) {
                struct timeval now;
                gettimeofday(&now, NULL);
                sa.mtime.sec = now.tv_sec;
                sa.mtime.nsec = (uint32_t)(now.tv_usec * 1000);
            } else {
                sa.mtime.sec = tv[1].tv_sec;
                sa.mtime.nsec = (uint32_t)tv[1].tv_nsec;
            }
        }
    }
    if (sa.valid == 0) return 0;
    ext4fs_attr out;
    err = ext4fs_setattr_apply(g_vol, a.ino, &sa, &out);
    return err == 0 ? 0 : -err;
}

static int lvm_mkdir(const char *path, mode_t mode) {
    DBG("lvm_mkdir path=%s mode=%o\n", path, (unsigned)mode);
    if (g_dev.read_only) return -EROFS;
    ext4fs_attr parent;
    const uint8_t *name = NULL;
    size_t nlen = 0;
    int32_t err = split_parent_and_name(path, &parent, &name, &nlen);
    if (err != 0) return -err;
    ext4fs_attr out;
    err = ext4fs_create(g_vol, parent.ino, name, nlen, S_IFDIR | (mode & 07777), parent.uid, parent.gid, 0, &out);
    DBG("lvm_mkdir ext4fs_create -> %d\n", err);
    return err == 0 ? 0 : -err;
}

static int lvm_unlink(const char *path) {
    if (g_dev.read_only) return -EROFS;
    ext4fs_attr parent, target;
    const uint8_t *name = NULL;
    size_t nlen = 0;
    int32_t err = split_parent_and_name(path, &parent, &name, &nlen);
    if (err != 0) return -err;
    if (ext4fs_lookup(g_vol, parent.ino, name, nlen, &target) != 0) return -ENOENT;
    err = ext4fs_remove(g_vol, parent.ino, name, nlen);
    if (err != 0) return -err;
    // Check if inode is currently open; if not, reclaim immediately
    bool is_open = false;
    pthread_mutex_lock(&g_state_lock);
    for (open_node_t *n = g_open_list; n; n = n->next) {
        if (n->ino == target.ino && n->refcount > 0) {
            is_open = true;
            break;
        }
    }
    pthread_mutex_unlock(&g_state_lock);
    // drop_link() orphans the inode once its link count reaches zero. For
    // directories the pre-remove link count is never <= 1, so always ask the
    // core to reclaim: it is a no-op unless ino is a zero-link orphan.
    if (!is_open) {
        ext4fs_reclaim(g_vol, target.ino);
    }
    return 0;
}

static int lvm_rmdir(const char *path) {
    return lvm_unlink(path);
}

static int lvm_symlink(const char *target, const char *linkpath) {
    DBG("lvm_symlink target=%s link=%s\n", target, linkpath);
    if (g_dev.read_only) return -EROFS;
    ext4fs_attr parent;
    const uint8_t *name = NULL;
    size_t nlen = 0;
    int32_t err = split_parent_and_name(linkpath, &parent, &name, &nlen);
    if (err != 0) return -err;
    ext4fs_attr out;
    err = ext4fs_symlink(g_vol, parent.ino, name, nlen, (const uint8_t *)target, strlen(target), parent.uid, parent.gid, &out);
    return err == 0 ? 0 : -err;
}

static int lvm_link(const char *oldpath, const char *newpath) {
    if (g_dev.read_only) return -EROFS;
    ext4fs_attr src, parent;
    const uint8_t *name = NULL;
    size_t nlen = 0;
    int32_t err = resolve_path(oldpath, &src);
    if (err != 0) return -err;
    err = split_parent_and_name(newpath, &parent, &name, &nlen);
    if (err != 0) return -err;
    ext4fs_attr out;
    err = ext4fs_link(g_vol, src.ino, parent.ino, name, nlen, &out);
    return err == 0 ? 0 : -err;
}

static int lvm_rename(const char *oldpath, const char *newpath) {
    if (g_dev.read_only) return -EROFS;
    ext4fs_attr src_parent, dst_parent;
    const uint8_t *src_name = NULL, *dst_name = NULL;
    size_t src_len = 0, dst_len = 0;
    int32_t err = split_parent_and_name(oldpath, &src_parent, &src_name, &src_len);
    if (err != 0) return -err;
    err = split_parent_and_name(newpath, &dst_parent, &dst_name, &dst_len);
    if (err != 0) return -err;
    ext4fs_attr src_attr, dst_attr;
    bool have_src = (ext4fs_lookup(g_vol, src_parent.ino, src_name, src_len, &src_attr) == 0);
    bool have_dst = (ext4fs_lookup(g_vol, dst_parent.ino, dst_name, dst_len, &dst_attr) == 0);
    err = ext4fs_rename(g_vol, src_parent.ino, src_name, src_len, dst_parent.ino, dst_name, dst_len, 0);
    if (err != 0) return -err;
    // Rename over an existing entry orphans that entry inside ext4-core.
    // Reclaim it now if no open handle references it (no-op for other cases).
    if (have_dst && (!have_src || dst_attr.ino != src_attr.ino)) {
        bool is_open = false;
        pthread_mutex_lock(&g_state_lock);
        for (open_node_t *n = g_open_list; n; n = n->next) {
            if (n->ino == dst_attr.ino && n->refcount > 0) { is_open = true; break; }
        }
        pthread_mutex_unlock(&g_state_lock);
        if (!is_open) ext4fs_reclaim(g_vol, dst_attr.ino);
    }
    return 0;
}

static int lvm_statfs(const char *path, struct statvfs *st) {
    (void)path;
    ext4fs_statfs fs;
    int32_t err = ext4fs_statfs_get(g_vol, &fs);
    if (err != 0) return -err;
    memset(st, 0, sizeof(*st));
    st->f_bsize = fs.block_size;
    st->f_frsize = fs.block_size;
    st->f_blocks = (fsblkcnt_t)fs.total_blocks;
    st->f_bfree = (fsblkcnt_t)fs.free_blocks;
    st->f_bavail = (fsblkcnt_t)fs.avail_blocks;
    st->f_files = (fsfilcnt_t)fs.total_inodes;
    st->f_ffree = (fsfilcnt_t)fs.free_inodes;
    st->f_favail = (fsfilcnt_t)fs.free_inodes;
    st->f_namemax = fs.name_max;
    st->f_flag = fs.read_only ? ST_RDONLY : 0;
    return 0;
}

static int lvm_listxattr(const char *path, char *list, size_t size) {
    ext4fs_attr a;
    int32_t err = resolve_path(path, &a);
    if (err != 0) return -err;
    size_t out_len = 0;
    err = ext4fs_listxattr(g_vol, a.ino, (uint8_t *)list, size, &out_len);
    if (err == ERANGE && size == 0) return (int)out_len;
    if (err != 0) return -err;
    return (int)out_len;
}

static int lvm_getxattr(const char *path, const char *name, char *value, size_t size, uint32_t position) {
    if (position != 0) return -EINVAL;
    ext4fs_attr a;
    int32_t err = resolve_path(path, &a);
    if (err != 0) return -err;
    size_t out_len = 0;
    err = ext4fs_getxattr(g_vol, a.ino, (const uint8_t *)name, strlen(name), (uint8_t *)value, size, &out_len);
    if (err == ERANGE && size == 0) return (int)out_len;
    if (err != 0) return -err;
    return (int)out_len;
}

static int lvm_setxattr(const char *path, const char *name, const char *value, size_t size, int flags, uint32_t position) {
    if (g_dev.read_only) return -EROFS;
    if (position != 0) return -EINVAL;
    ext4fs_attr a;
    int32_t err = resolve_path(path, &a);
    if (err != 0) return -err;
    uint32_t eflags = 0;
    if (flags & XATTR_CREATE) eflags |= EXT4FS_XATTR_CREATE;
    if (flags & XATTR_REPLACE) eflags |= EXT4FS_XATTR_REPLACE;
    err = ext4fs_setxattr(g_vol, a.ino, (const uint8_t *)name, strlen(name), (const uint8_t *)value, size, eflags);
    return err == 0 ? 0 : -err;
}

static int lvm_removexattr(const char *path, const char *name) {
    if (g_dev.read_only) return -EROFS;
    ext4fs_attr a;
    int32_t err = resolve_path(path, &a);
    if (err != 0) return -err;
    err = ext4fs_removexattr(g_vol, a.ino, (const uint8_t *)name, strlen(name));
    return err == 0 ? 0 : -err;
}

static void lvm_destroy(void *private_data) {
    (void)private_data;
    clean_unmount_vol();
}


static int32_t lvm_apply_setattr_x(uint64_t ino, struct setattr_x *attr) {
    ext4fs_setattr sa;
    memset(&sa, 0, sizeof(sa));
    if (SETATTR_WANTS_MODE(attr)) {
        sa.valid |= EXT4FS_SET_MODE;
        sa.mode = (uint32_t)(attr->mode & 07777);
    }
    if (SETATTR_WANTS_SIZE(attr)) {
        if (attr->size < 0) return EINVAL;
        sa.valid |= EXT4FS_SET_SIZE;
        sa.size = (uint64_t)attr->size;
    }
    if (SETATTR_WANTS_ACCTIME(attr)) {
        sa.valid |= EXT4FS_SET_ATIME;
        sa.atime.sec = attr->acctime.tv_sec;
        sa.atime.nsec = (uint32_t)attr->acctime.tv_nsec;
    }
    if (SETATTR_WANTS_MODTIME(attr)) {
        sa.valid |= EXT4FS_SET_MTIME;
        sa.mtime.sec = attr->modtime.tv_sec;
        sa.mtime.nsec = (uint32_t)attr->modtime.tv_nsec;
    }
    if (SETATTR_WANTS_CRTIME(attr)) {
        sa.valid |= EXT4FS_SET_BTIME;
        sa.btime.sec = attr->crtime.tv_sec;
        sa.btime.nsec = (uint32_t)attr->crtime.tv_nsec;
    }
    if (SETATTR_WANTS_CHGTIME(attr)) {
        sa.valid |= EXT4FS_SET_CTIME;
        sa.ctime.sec = attr->chgtime.tv_sec;
        sa.ctime.nsec = (uint32_t)attr->chgtime.tv_nsec;
    }
    if (SETATTR_WANTS_FLAGS(attr)) {
        sa.valid |= EXT4FS_SET_FLAGS;
        sa.flags = attr->flags;
    }
    // uid/gid are mapped to the host user and bkuptime has no ext4 equivalent.
    if (sa.valid == 0) return 0;
    ext4fs_attr out;
    int32_t err = ext4fs_setattr_apply(g_vol, ino, &sa, &out);
    return err == 0 ? 0 : err;
}

static int lvm_setattr_x(const char *path, struct setattr_x *attr) {
    if (g_dev.read_only) return -EROFS;
    ext4fs_attr a;
    int32_t err = resolve_path(path, &a);
    if (err != 0) return -err;
    int32_t e = lvm_apply_setattr_x(a.ino, attr);
    return e == 0 ? 0 : -e;
}

static int lvm_fsetattr_x(const char *path, struct setattr_x *attr, struct fuse_file_info *fi) {
    if (g_dev.read_only) return -EROFS;
    uint64_t ino = 0;
    if (fi && fi->fh != 0) ino = fi->fh;
    else {
        ext4fs_attr a;
        int32_t err = resolve_path(path, &a);
        if (err != 0) return -err;
        ino = a.ino;
    }
    int32_t e = lvm_apply_setattr_x(ino, attr);
    return e == 0 ? 0 : -e;
}

static struct fuse_operations g_ops = {
    .getattr     = lvm_getattr,
    .fgetattr    = lvm_fgetattr,
    .access      = lvm_access,
    .readlink    = lvm_readlink,
    .readdir     = lvm_readdir,
    .open        = lvm_open,
    .create      = lvm_create,
    .read        = lvm_read,
    .write       = lvm_write,
    .flush       = lvm_flush,
    .fsync       = lvm_fsync,
    .fsyncdir    = lvm_fsyncdir,
    .release     = lvm_release,
    .truncate    = lvm_truncate,
    .ftruncate   = lvm_ftruncate,
    .chmod       = lvm_chmod,
    .chown       = lvm_chown,
    .utimens     = lvm_utimens,
    .mkdir       = lvm_mkdir,
    .unlink      = lvm_unlink,
    .rmdir       = lvm_rmdir,
    .symlink     = lvm_symlink,
    .link        = lvm_link,
    .rename      = lvm_rename,
    .statfs      = lvm_statfs,
    .listxattr   = lvm_listxattr,
    .getxattr    = lvm_getxattr,
    .setxattr    = lvm_setxattr,
    .removexattr = lvm_removexattr,
    .setattr_x   = lvm_setattr_x,
    .fsetattr_x  = lvm_fsetattr_x,
    .destroy     = lvm_destroy,
    .flag_utime_omit_ok = 1,
};

/* ---------- Built-in multi-span RW self-test (--selftest-rw) ---------- */

static int run_selftest_rw(const char *spans_file, char **pv_paths, int pv_count) {
    if (pv_count <= 0 || pv_count > MAX_PV_FDS) {
        fprintf(stderr, "invalid pv count: %d\n", pv_count);
        return 1;
    }
    memset(&g_dev, 0, sizeof(g_dev));
    pthread_mutex_init(&g_dev.io_lock, NULL);
    g_dev.fd_count = pv_count;
    g_dev.read_only = false;
    for (int i = 0; i < pv_count; i++) {
        g_dev.fds[i] = open(pv_paths[i], O_RDWR | O_CLOEXEC);
        if (g_dev.fds[i] < 0) {
            perror(pv_paths[i]);
            close_all_pv_fds();
            return 1;
        }
    }
    if (load_spans_file(spans_file, pv_count) != 0) {
        fprintf(stderr, "failed to load spans file: %s\n", spans_file);
        close_all_pv_fds();
        return 1;
    }

    ext4fs_device edev = {
        .ctx = &g_dev,
        .read = lvm_dev_read,
        .write = lvm_dev_write,
        .flush = lvm_dev_flush,
        .size = g_dev.total_size,
        .alignment = 512,
        .read_only = false,
    };

    bool ro_out = false;
    char msg[512] = {0};
    int32_t err = ext4fs_mount(&edev, 0, &g_vol, &ro_out, msg, sizeof(msg));
    if (err != 0 || ro_out || !g_vol) {
        fprintf(stderr, "ext4fs_mount RW failed (err=%d, ro=%d): %s\n", err, ro_out, msg);
        close_all_pv_fds();
        return 1;
    }
    printf("[PASS] ext4fs_mount RW succeeded (size=%llu, journal replayed if dirty)\n",
           (unsigned long long)g_dev.total_size);

    // 1. Read existing file
    ext4fs_attr a;
    const char *readme = "读我.txt";
    err = ext4fs_lookup(g_vol, EXT4FS_ROOT_INO, (const uint8_t *)readme, strlen(readme), &a);
    if (err != 0) { fprintf(stderr, "lookup 读我.txt failed: %d\n", err); clean_unmount_vol(); return 1; }
    char rbuf[128] = {0};
    size_t rgot = 0;
    err = ext4fs_read(g_vol, a.ino, 0, rbuf, sizeof(rbuf) - 1, &rgot);
    if (err != 0 || strcmp(rbuf, "ext4 / Intel Mac / 读写验证\n") != 0) {
        fprintf(stderr, "readme mismatch: err=%d content=%s\n", err, rbuf);
        clean_unmount_vol();
        return 1;
    }
    printf("[PASS] read existing UTF-8 file\n");

    // 2. Write 8 MiB file + fsync + rename
    const size_t big_len = 8 * 1024 * 1024;
    uint8_t *big = (uint8_t *)malloc(big_len);
    uint8_t *verify = (uint8_t *)malloc(big_len);
    if (!big || !verify) { free(big); free(verify); clean_unmount_vol(); return 1; }
    for (size_t i = 0; i < big_len; i++) big[i] = (uint8_t)((i * 37 + 13) & 0xFF);

    const char *tmp_name = "lvm_tmp.bin";
    const char *final_name = "lvm_rw_8m.bin";
    ext4fs_attr created;
    err = ext4fs_create(g_vol, EXT4FS_ROOT_INO, (const uint8_t *)tmp_name, strlen(tmp_name), S_IFREG | 0644, 1000, 1000, 0, &created);
    if (err != 0) { fprintf(stderr, "create failed: %d\n", err); free(big); free(verify); clean_unmount_vol(); return 1; }
    size_t wrote = 0;
    err = ext4fs_write(g_vol, created.ino, 0, big, big_len, &wrote);
    if (err != 0 || wrote != big_len) { fprintf(stderr, "write failed: %d wrote=%zu\n", err, wrote); free(big); free(verify); clean_unmount_vol(); return 1; }
    err = ext4fs_sync(g_vol);
    if (err != 0) { fprintf(stderr, "sync failed: %d\n", err); free(big); free(verify); clean_unmount_vol(); return 1; }
    err = ext4fs_rename(g_vol, EXT4FS_ROOT_INO, (const uint8_t *)tmp_name, strlen(tmp_name), EXT4FS_ROOT_INO, (const uint8_t *)final_name, strlen(final_name), 0);
    if (err != 0) { fprintf(stderr, "rename failed: %d\n", err); free(big); free(verify); clean_unmount_vol(); return 1; }
    printf("[PASS] wrote 8 MiB file + sync + rename\n");

    // 3. Symlink
    const char *link_name = "lvm_link";
    ext4fs_attr sym;
    err = ext4fs_symlink(g_vol, EXT4FS_ROOT_INO, (const uint8_t *)link_name, strlen(link_name),
                         (const uint8_t *)final_name, strlen(final_name), 1000, 1000, &sym);
    if (err != 0) { fprintf(stderr, "symlink failed: %d\n", err); free(big); free(verify); clean_unmount_vol(); return 1; }
    uint8_t lbuf[64] = {0};
    size_t llen = 0;
    err = ext4fs_readlink(g_vol, sym.ino, lbuf, sizeof(lbuf) - 1, &llen);
    if (err != 0 || strcmp((char *)lbuf, final_name) != 0) {
        fprintf(stderr, "readlink mismatch: %d\n", err);
        free(big); free(verify); clean_unmount_vol(); return 1;
    }
    printf("[PASS] symlink + readlink verified\n");

    // 4. xattr set / get / list / remove
    const char *xname = "testkey";
    const char *xval = "lvm-rw-ok";
    err = ext4fs_setxattr(g_vol, created.ino, (const uint8_t *)xname, strlen(xname), (const uint8_t *)xval, strlen(xval), 0);
    if (err != 0) { fprintf(stderr, "setxattr failed: %d\n", err); free(big); free(verify); clean_unmount_vol(); return 1; }
    uint8_t xbuf[64] = {0};
    size_t xlen = 0;
    err = ext4fs_getxattr(g_vol, created.ino, (const uint8_t *)xname, strlen(xname), xbuf, sizeof(xbuf), &xlen);
    if (err != 0 || xlen != strlen(xval) || memcmp(xbuf, xval, xlen) != 0) {
        fprintf(stderr, "getxattr mismatch: %d len=%zu\n", err, xlen);
        free(big); free(verify); clean_unmount_vol(); return 1;
    }
    err = ext4fs_removexattr(g_vol, created.ino, (const uint8_t *)xname, strlen(xname));
    if (err != 0) { fprintf(stderr, "removexattr failed: %d\n", err); free(big); free(verify); clean_unmount_vol(); return 1; }
    printf("[PASS] xattr set/get/remove verified\n");

    // 5. Mkdir + temp file + unlink + rmdir
    const char *dir_name = "lvm_tmp_dir";
    ext4fs_attr dir_attr, tf_attr;
    err = ext4fs_create(g_vol, EXT4FS_ROOT_INO, (const uint8_t *)dir_name, strlen(dir_name), S_IFDIR | 0755, 1000, 1000, 0, &dir_attr);
    if (err != 0) { fprintf(stderr, "mkdir failed: %d\n", err); free(big); free(verify); clean_unmount_vol(); return 1; }
    err = ext4fs_create(g_vol, dir_attr.ino, (const uint8_t *)"t", 1, S_IFREG | 0644, 1000, 1000, 0, &tf_attr);
    if (err != 0) { fprintf(stderr, "create tmp file failed: %d\n", err); free(big); free(verify); clean_unmount_vol(); return 1; }
    err = ext4fs_remove(g_vol, dir_attr.ino, (const uint8_t *)"t", 1);
    if (err != 0) { fprintf(stderr, "unlink tmp file failed: %d\n", err); free(big); free(verify); clean_unmount_vol(); return 1; }
    ext4fs_reclaim(g_vol, tf_attr.ino);
    err = ext4fs_remove(g_vol, EXT4FS_ROOT_INO, (const uint8_t *)dir_name, strlen(dir_name));
    if (err != 0) { fprintf(stderr, "rmdir failed: %d\n", err); free(big); free(verify); clean_unmount_vol(); return 1; }
    ext4fs_reclaim(g_vol, dir_attr.ino);
    printf("[PASS] mkdir + unlink + rmdir + reclaim verified\n");

    // 6. Verify readback of 8 MiB file
    ext4fs_attr fa;
    err = ext4fs_lookup(g_vol, EXT4FS_ROOT_INO, (const uint8_t *)final_name, strlen(final_name), &fa);
    if (err != 0 || fa.size != big_len) {
        fprintf(stderr, "lookup final file failed: err=%d size=%llu\n", err, (unsigned long long)fa.size);
        free(big); free(verify); clean_unmount_vol(); return 1;
    }
    size_t vgot = 0;
    err = ext4fs_read(g_vol, fa.ino, 0, verify, big_len, &vgot);
    if (err != 0 || vgot != big_len || memcmp(big, verify, big_len) != 0) {
        fprintf(stderr, "8 MiB readback mismatch: err=%d got=%zu\n", err, vgot);
        free(big); free(verify); clean_unmount_vol(); return 1;
    }
    free(big);
    free(verify);
    printf("[PASS] 8 MiB readback byte-for-byte verified\n");

    // 7. Clean unmount (commits journal & marks superblock clean)
    int32_t uerr = clean_unmount_vol();
    if (uerr != 0) {
        fprintf(stderr, "ext4fs_unmount failed: errno=%d\n", uerr);
        return 1;
    }
    printf("[PASS] clean ext4fs_unmount completed\n");
    return 0;
}

/* ---------- Main ---------- */

int main(int argc, char **argv) {
    signal(SIGPIPE, SIG_IGN);
    signal(SIGTERM, on_term_signal);
    signal(SIGINT, on_term_signal);

    if (argc >= 4 && strcmp(argv[1], "--selftest-rw") == 0) {
        return run_selftest_rw(argv[2], argv + 3, argc - 3);
    }
    if (argc == 2 && (strcmp(argv[1], "--help") == 0 || strcmp(argv[1], "-h") == 0)) {
        fprintf(stderr, "usage: ext4-lvm-fuse --ipc <sock> --spans <file> --mount <dir> --pv-count <n> [--volname <name>] [--ro]\n");
        fprintf(stderr, "       ext4-lvm-fuse --selftest-rw <spans-file> <pv0> [<pv1> ...]\n");
        return 0;
    }

    const char *sock_path = NULL;
    const char *spans_file = NULL;
    const char *mount_point = NULL;
    const char *vol_name = "LVM-Ext4";
    int expected_fds = 0;
    bool read_only = false;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--ipc") == 0 && i + 1 < argc) {
            sock_path = argv[++i];
        } else if (strcmp(argv[i], "--spans") == 0 && i + 1 < argc) {
            spans_file = argv[++i];
        } else if (strcmp(argv[i], "--mount") == 0 && i + 1 < argc) {
            mount_point = argv[++i];
        } else if (strcmp(argv[i], "--volname") == 0 && i + 1 < argc) {
            vol_name = argv[++i];
        } else if (strcmp(argv[i], "--pv-count") == 0 && i + 1 < argc) {
            expected_fds = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--ro") == 0) {
            read_only = true;
        }
    }

    if (!sock_path || !spans_file || !mount_point || expected_fds <= 0 || expected_fds > MAX_PV_FDS) {
        fprintf(stderr, "usage: ext4-lvm-fuse --ipc <sock> --spans <file> --mount <dir> --pv-count <n> [--volname <name>] [--ro]\n");
        fprintf(stderr, "       ext4-lvm-fuse --selftest-rw <spans-file> <pv0> [<pv1> ...]\n");
        return 2;
    }

    g_host_uid = getuid();
    g_host_gid = getgid();

    memset(&g_dev, 0, sizeof(g_dev));
    pthread_mutex_init(&g_dev.io_lock, NULL);
    for (int i = 0; i < MAX_PV_FDS; i++) g_dev.fds[i] = -1;
    g_dev.read_only = read_only;

    // Receive PV FDs over Unix domain socket (SCM_RIGHTS)
    int listen_fd = scm_listen_unix(sock_path);
    if (listen_fd < 0) {
        fprintf(stderr, "无法创建 LVM IPC 套接字。\n");
        return 1;
    }
    int recv_n = scm_recv_fds(listen_fd, g_dev.fds, expected_fds, 30000);
    close(listen_fd);
    unlink(sock_path);

    if (recv_n != expected_fds) {
        fprintf(stderr, "未能接收全部 LVM 物理卷句柄（收到 %d/%d）。\n", recv_n, expected_fds);
        g_dev.fd_count = recv_n > 0 ? recv_n : 0;
        close_all_pv_fds();
        return 1;
    }
    g_dev.fd_count = recv_n;

    if (load_spans_file(spans_file, g_dev.fd_count) != 0) {
        fprintf(stderr, "LVM 分片映射文件无效。\n");
        close_all_pv_fds();
        return 1;
    }

    // Dynamically load macFUSE 5 libfuse.2.dylib
    void *handle = dlopen("/usr/local/lib/libfuse.2.dylib", RTLD_LAZY | RTLD_LOCAL);
    if (!handle) {
        fprintf(stderr, "无法加载 macFUSE（/usr/local/lib/libfuse.2.dylib）：%s\n", dlerror());
        close_all_pv_fds();
        return 1;
    }
    typedef int (*fuse_main_real_fn)(int argc, char *argv[], const struct fuse_operations *op, size_t op_size, void *user_data);
    fuse_main_real_fn fn_fuse_main_real = (fuse_main_real_fn)dlsym(handle, "fuse_main_real");
    if (!fn_fuse_main_real) {
        fprintf(stderr, "macFUSE 缺少 fuse_main_real 接口。\n");
        close_all_pv_fds();
        return 1;
    }

    // Mount ext4 via ext4-core (automatically replays journal on RW mount)
    ext4fs_device edev = {
        .ctx = &g_dev,
        .read = lvm_dev_read,
        .write = lvm_dev_write,
        .flush = lvm_dev_flush,
        .size = g_dev.total_size,
        .alignment = 512,
        .read_only = read_only,
    };

    bool ro_out = false;
    char msg[512] = {0};
    uint32_t mflags = read_only ? EXT4FS_MOUNT_READ_ONLY : 0;
    int32_t err = ext4fs_mount(&edev, mflags, &g_vol, &ro_out, msg, sizeof(msg));
    if (err != 0 || !g_vol) {
        fprintf(stderr, "ext4 引擎挂载失败（errno=%d）：%s\n", err, msg);
        close_all_pv_fds();
        return 1;
    }
    if (!read_only && ro_out) {
        fprintf(stderr, "该卷只能以只读方式挂载：%s\n", msg);
        clean_unmount_vol();
        return 1;
    }

    // Build macFUSE 5 FSKit backend mount options (zero 127.0.0.1, zero kext!)
    char opts[1024];
    snprintf(opts, sizeof(opts),
             "backend=fskit,local,noappledouble,default_permissions,fsname=ext4-lvm,volname=%s%s",
             vol_name,
             read_only ? ",ro" : "");

    char *fuse_argv[8];
    int fuse_argc = 0;
    fuse_argv[fuse_argc++] = argv[0];
    fuse_argv[fuse_argc++] = "-f";
    if (lvm_debug_on()) fuse_argv[fuse_argc++] = "-d";
    fuse_argv[fuse_argc++] = "-o";
    fuse_argv[fuse_argc++] = opts;
    fuse_argv[fuse_argc++] = (char *)mount_point;
    fuse_argv[fuse_argc] = NULL;

    int rc = fn_fuse_main_real(fuse_argc, fuse_argv, &g_ops, sizeof(g_ops), NULL);
    int32_t uerr = clean_unmount_vol();
    if (uerr != 0) {
        fprintf(stderr, "ext4fs_unmount failed: errno=%d\n", uerr);
        if (rc == 0) rc = 1;
    }
    return rc;
}
