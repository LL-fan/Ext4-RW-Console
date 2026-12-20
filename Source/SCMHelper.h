#ifndef SCM_HELPER_H
#define SCM_HELPER_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Creates a Unix domain listening socket at `sock_path` with mode 0600.
/// Returns the listening fd >= 0 on success, or -1 on error.
int scm_listen_unix(const char *sock_path);

/// Connects to `sock_path` and sends `count` file descriptors via SCM_RIGHTS.
/// Returns 0 on success, or -1 on error.
int scm_send_fds(const char *sock_path, const int *fds, int count);

/// Waits up to `timeout_ms` for a client on `listen_fd`, accepts it, and
/// receives up to `max_count` file descriptors via SCM_RIGHTS into `out_fds`.
/// Returns the number of received file descriptors (>= 0), or -1 on error/timeout.
int scm_recv_fds(int listen_fd, int *out_fds, int max_count, int timeout_ms);

/// Verifies `fd` is an open read-only block device matching `dev_path`'s st_rdev.
/// Returns 1 if valid, 0 otherwise.
int scm_verify_readonly_blk(int fd, const char *dev_path);

/// Verifies `fd` is an open read-write block device matching `dev_path`'s st_rdev.
/// Returns 1 if valid, 0 otherwise.
int scm_verify_rw_blk(int fd, const char *dev_path);

/// Returns the executable path of `pid` into `buf` (size `buf_size`).
/// Returns length > 0 on success, 0 on failure.
int scm_proc_pidpath(int pid, char *buf, int buf_size);

/// Computes LVM2 CRC-32 (initial 0xf597a6cf, polynomial 0xedb88320).
/// Matches Python `zlib.crc32(b, 0xf597a6cf ^ 0xffffffff) ^ 0xffffffff`.
uint32_t scm_lvm_crc32(const uint8_t *data, size_t len);

#ifdef __cplusplus
}
#endif

#endif
