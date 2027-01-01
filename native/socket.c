#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <string.h>
#include <sys/file.h>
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

// Shutdown only removes the socket that this listener bound.
void rh_unlink(const char *path, uint64_t device, uint64_t inode) {
    struct stat st;
    if (lstat(path, &st) == 0 && S_ISSOCK(st.st_mode) &&
        st.st_dev == device && st.st_ino == inode)
        unlink(path);
}

static int private_socket(const struct stat *st) {
    return S_ISSOCK(st->st_mode) && st->st_uid == geteuid() &&
        (st->st_mode & 0777) == 0600 && st->st_nlink == 1;
}

// Called under the startup lock. A full backlog, permission failure or
// pending connection is not evidence that the listener has gone away.
static int prepare_path(int dir, const char *name, struct sockaddr_un *addr) {
    struct stat before, after;
    if (fstatat(dir, name, &before, AT_SYMLINK_NOFOLLOW) < 0)
        return errno == ENOENT;
    if (!private_socket(&before)) return 0;
    int probe = nonblocking(socket(AF_UNIX, SOCK_STREAM, 0));
    if (probe < 0) return 0;
    int refused = connect(probe, (struct sockaddr *)addr, sizeof(*addr)) < 0 &&
        errno == ECONNREFUSED;
    close(probe);
    return refused && fstatat(dir, name, &after, AT_SYMLINK_NOFOLLOW) == 0 &&
        private_socket(&after) &&
        before.st_dev == after.st_dev && before.st_ino == after.st_ino &&
        unlinkat(dir, name, 0) == 0;
}

int rh_listen(const char *path, uint64_t *device, uint64_t *inode) {
    struct sockaddr_un addr = {.sun_family = AF_UNIX};
    size_t len = strlen(path);
    if (path[0] != '/' || len >= sizeof(addr.sun_path)) return -1;
    memcpy(addr.sun_path, path, len + 1);
    char *sep = strrchr(addr.sun_path, '/');
    *sep = '\0';
    int dir = open(addr.sun_path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dir < 0) return -1;
    *sep = '/';
#ifdef __APPLE__
    addr.sun_len = sizeof(addr);
#endif
    // A freshly bound socket can refuse connections until listen succeeds.
    // Serialize this interval without leaving a lock file after a crash.
    struct stat st;
    int fd = -1;
    if (fstat(dir, &st) < 0 || st.st_uid != geteuid() || (st.st_mode & 077) ||
        flock(dir, LOCK_EX) < 0) goto done;
    fd = nonblocking(socket(AF_UNIX, SOCK_STREAM, 0));
    if (fd < 0) goto done;
    if (!prepare_path(dir, sep + 1, &addr) ||
        bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0 ||
        lstat(path, &st) < 0 || !S_ISSOCK(st.st_mode)) goto fail;
    *device = st.st_dev;
    *inode = st.st_ino;
    if (chmod(path, 0600) < 0 || listen(fd, 16) < 0) {
        rh_unlink(path, *device, *inode);
        goto fail;
    }
    goto done;
fail:
    close(fd);
    fd = -1;
done:
    close(dir);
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
