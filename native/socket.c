#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

static int nonblocking(int fd) {
    if (fd < 0) return -1;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0 ||
        fcntl(fd, F_SETFL, O_NONBLOCK) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

// Never remove a pre-existing path, or a file that replaced our socket.
void rh_unlink(const char *path, uint64_t device, uint64_t inode) {
    struct stat st;
    if (lstat(path, &st) == 0 && S_ISSOCK(st.st_mode) &&
        st.st_dev == device && st.st_ino == inode)
        unlink(path);
}

int rh_listen(const char *path, uint64_t *device, uint64_t *inode) {
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    size_t len = strlen(path);
    if (path[0] != '/' || len >= sizeof(addr.sun_path)) return -1;
    memcpy(addr.sun_path, path, len + 1);
    char *sep = strrchr(addr.sun_path, '/');
    *sep = '\0';
    struct stat st;
    if (stat(addr.sun_path, &st) < 0 || !S_ISDIR(st.st_mode) ||
        st.st_uid != geteuid() || (st.st_mode & 077)) return -1;
    *sep = '/';
#ifdef __APPLE__
    addr.sun_len = sizeof(addr);
#endif
    int fd = nonblocking(socket(AF_UNIX, SOCK_STREAM, 0));
    if (fd < 0) return -1;
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0 ||
        lstat(path, &st) < 0 || !S_ISSOCK(st.st_mode)) {
        close(fd);
        return -1;
    }
    *device = st.st_dev;
    *inode = st.st_ino;
    if (chmod(path, 0600) < 0 || listen(fd, 16) < 0) {
        rh_unlink(path, *device, *inode);
        close(fd);
        return -1;
    }
    return fd;
}

int rh_accept(int listener) {
    int fd;
    do {
        fd = accept(listener, NULL, NULL);
    } while (fd < 0 && errno == EINTR);
    if (fd < 0) return -1;
    uid_t uid;
#ifdef __APPLE__
    gid_t gid;
    int result = getpeereid(fd, &uid, &gid);
#else
    struct ucred peer = {0};
    socklen_t len = sizeof(peer);
    int result = getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &peer, &len);
    uid = peer.uid;
#endif
    if (result < 0 || uid != geteuid()) {
        close(fd);
        return -2;
    }
    return nonblocking(fd);
}

// A zero result means wait for readiness, a negative result closes the stream.
ssize_t rh_io(int fd, void *data, size_t len, int writing) {
    ssize_t n;
    do {
        n = writing ? send(fd, data, len, 0) : recv(fd, data, len, 0);
    } while (n < 0 && errno == EINTR);
    if (n < 0 && (errno == EWOULDBLOCK || errno == EAGAIN)) return 0;
    return n > 0 ? n : -1;
}
