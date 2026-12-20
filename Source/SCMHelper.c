#include "SCMHelper.h"

#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <poll.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

int scm_listen_unix(const char *sock_path) {
    if (!sock_path || strlen(sock_path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) {
        return -1;
    }
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);

    unlink(sock_path);
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    chmod(sock_path, 0600);
    if (listen(fd, 1) != 0) {
        close(fd);
        unlink(sock_path);
        return -1;
    }
    return fd;
}

int scm_send_fds(const char *sock_path, const int *fds, int count) {
    if (!sock_path || !fds || count <= 0 || count > 32) return -1;
    if (strlen(sock_path) >= sizeof(((struct sockaddr_un *)0)->sun_path)) return -1;

    int sock = socket(AF_UNIX, SOCK_STREAM, 0);
    if (sock < 0) return -1;

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);

    if (connect(sock, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(sock);
        return -1;
    }

    uint8_t payload[1] = { (uint8_t)count };
    struct iovec iov;
    iov.iov_base = payload;
    iov.iov_len = sizeof(payload);

    size_t fd_bytes = (size_t)count * sizeof(int);
    size_t ctrl_len = CMSG_SPACE(fd_bytes);
    uint8_t *ctrl = (uint8_t *)calloc(1, ctrl_len);
    if (!ctrl) {
        close(sock);
        return -1;
    }

    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = ctrl;
    msg.msg_controllen = (socklen_t)ctrl_len;

    struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
    cmsg->cmsg_level = SOL_SOCKET;
    cmsg->cmsg_type = SCM_RIGHTS;
    cmsg->cmsg_len = (socklen_t)CMSG_LEN(fd_bytes);
    memcpy(CMSG_DATA(cmsg), fds, fd_bytes);

    ssize_t sent = sendmsg(sock, &msg, 0);
    free(ctrl);
    close(sock);
    return (sent == 1) ? 0 : -1;
}

int scm_recv_fds(int listen_fd, int *out_fds, int max_count, int timeout_ms) {
    if (listen_fd < 0 || !out_fds || max_count <= 0 || max_count > 32) return -1;

    struct pollfd pfd;
    pfd.fd = listen_fd;
    pfd.events = POLLIN;
    pfd.revents = 0;

    int pr;
    do {
        pr = poll(&pfd, 1, timeout_ms);
    } while (pr < 0 && errno == EINTR);
    if (pr <= 0 || !(pfd.revents & POLLIN)) {
        return -1;
    }

    int client = accept(listen_fd, NULL, NULL);
    if (client < 0) return -1;

    uint8_t payload[4];
    struct iovec iov;
    iov.iov_base = payload;
    iov.iov_len = sizeof(payload);

    size_t max_fd_bytes = (size_t)max_count * sizeof(int);
    size_t ctrl_len = CMSG_SPACE(max_fd_bytes);
    uint8_t *ctrl = (uint8_t *)calloc(1, ctrl_len);
    if (!ctrl) {
        close(client);
        return -1;
    }

    struct msghdr msg;
    memset(&msg, 0, sizeof(msg));
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = ctrl;
    msg.msg_controllen = (socklen_t)ctrl_len;

    ssize_t n;
    do {
        n = recvmsg(client, &msg, 0);
    } while (n < 0 && errno == EINTR);

    int received = 0;
    if (n > 0) {
        struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
        while (cmsg != NULL) {
            if (cmsg->cmsg_level == SOL_SOCKET && cmsg->cmsg_type == SCM_RIGHTS) {
                size_t data_len = (size_t)cmsg->cmsg_len - (size_t)(CMSG_DATA(cmsg) - (unsigned char *)cmsg);
                int fd_count = (int)(data_len / sizeof(int));
                int *arr = (int *)CMSG_DATA(cmsg);
                for (int i = 0; i < fd_count; i++) {
                    if (received < max_count) {
                        out_fds[received++] = arr[i];
                    } else {
                        close(arr[i]);
                    }
                }
            }
            cmsg = CMSG_NXTHDR(&msg, cmsg);
        }
    }

    free(ctrl);
    close(client);
    for (int i = 0; i < received; i++) {
        int fl = fcntl(out_fds[i], F_GETFD);
        if (fl >= 0) fcntl(out_fds[i], F_SETFD, fl | FD_CLOEXEC);
    }
    return received;
}

int scm_verify_readonly_blk(int fd, const char *dev_path) {
    if (fd < 0 || !dev_path) return 0;
    struct stat fst, dst;
    if (fstat(fd, &fst) != 0) return 0;
    if (stat(dev_path, &dst) != 0) return 0;
    if (!S_ISBLK(fst.st_mode)) return 0;
    if (fst.st_rdev != dst.st_rdev) return 0;
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0) return 0;
    if ((flags & O_ACCMODE) != O_RDONLY) return 0;
    return 1;
}

int scm_verify_rw_blk(int fd, const char *dev_path) {
    if (fd < 0 || !dev_path) return 0;
    struct stat fst, dst;
    if (fstat(fd, &fst) != 0) return 0;
    if (stat(dev_path, &dst) != 0) return 0;
    if (!S_ISBLK(fst.st_mode)) return 0;
    if (fst.st_rdev != dst.st_rdev) return 0;
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0) return 0;
    if ((flags & O_ACCMODE) != O_RDWR) return 0;
    return 1;
}

int scm_proc_pidpath(int pid, char *buf, int buf_size) {
    if (pid <= 0 || !buf || buf_size <= 0) return 0;
    return proc_pidpath(pid, buf, (uint32_t)buf_size);
}

uint32_t scm_lvm_crc32(const uint8_t *data, size_t len) {
    static const uint32_t crctab[16] = {
        0x00000000, 0x1db71064, 0x3b6e20c8, 0x26d930ac,
        0x76dc4190, 0x6b6b51f4, 0x4db26158, 0x5005713c,
        0xedb88320, 0xf00f9344, 0xd6d6a3e8, 0xcb61b38c,
        0x9b64c2b0, 0x86d3d2d4, 0xa00ae278, 0xbdbdf21c
    };
    uint32_t crc = 0xf597a6cfU;
    for (size_t i = 0; i < len; i++) {
        crc ^= data[i];
        crc = (crc >> 4) ^ crctab[crc & 0x0f];
        crc = (crc >> 4) ^ crctab[crc & 0x0f];
    }
    return crc;
}
