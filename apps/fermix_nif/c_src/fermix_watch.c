/*
 * Linux session directory notifications. One private port per profile.
 * No transcript is opened. A path is only a hint and the engine checks it
 * again. Parent pipe EOF ends a quiet listener, even without another event.
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <unistd.h>

enum { MAX_DEPTH = 4, MAX_DIRS = 8192, MAX_ENTRIES = 500000 };
enum { STOP = 0, WAIT = 1, REBUILD = 2, FAILED = 3 };
struct observer {
    int fd;
    unsigned entries;
    int limited;
    char *paths[MAX_DIRS + 1]; /* Linux watch descriptors start at 1. */
};

static int join(char *path, const char *base, const char *entry) {
    if (strpbrk(entry, "\n\r\t")) return -1;
    int n = snprintf(path, PATH_MAX, "%s/%s", base, entry);
    return n > 0 && n < PATH_MAX ? 0 : -1;
}

/* Install by directory descriptor so exchanging a directory for a symlink
 * between enumeration and registration cannot select another tree. */
static int subscribe(struct observer *s, int dir, const char *path) {
    char file[64];
    int n = snprintf(file, sizeof(file), "/proc/self/fd/%d", dir);
    if (n <= 0 || (size_t)n >= sizeof(file)) return -1;
    unsigned mask = IN_ONLYDIR | IN_CLOSE_WRITE | IN_CREATE | IN_MODIFY |
                    IN_DELETE | IN_MOVE | IN_MOVE_SELF | IN_DELETE_SELF;
    int wd = inotify_add_watch(s->fd, file, mask);
    if (wd < 0 && errno != ENOSPC) return -1;
    if (wd < 0 || wd > MAX_DIRS || s->paths[wd]) {
        s->limited = 1;
        return 1;
    }
    s->paths[wd] = strdup(path);
    return s->paths[wd] ? 0 : -1;
}

static int tree(struct observer *s, int parent, const char *name, const char *path, int depth);

static int children(struct observer *s, DIR *dir, const char *base, int depth) {
    struct dirent *entry;
    char path[PATH_MAX];
    for (;;) {
        errno = 0;
        entry = readdir(dir);
        if (!entry) return errno ? -1 : 0;
        if (++s->entries > MAX_ENTRIES) {
            s->limited = 1;
            return 1;
        }
        const char *name = entry->d_name;
        if (!strcmp(name, ".") || !strcmp(name, "..")) continue;
        if (entry->d_type != DT_DIR && entry->d_type != DT_UNKNOWN) continue;
        if (join(path, base, name) < 0) {
            s->limited = 1;
            continue;
        }
        int result = tree(s, dirfd(dir), name, path, depth - 1);
        if (result != 0) return result;
    }
}

static int tree(struct observer *s, int parent, const char *name, const char *path, int depth) {
    int fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        if (parent != AT_FDCWD && (errno == ENOTDIR || errno == ELOOP || errno == ENOENT)) return 0;
        return -1;
    }
    DIR *dir = fdopendir(fd);
    if (!dir) {
        close(fd);
        return -1;
    }
    int status = subscribe(s, fd, path);
    if (status == 0 && depth > 0) status = children(s, dir, path, depth);
    return closedir(dir) == 0 ? status : -1;
}

/* A session's file, or the one Claude Code keeps for a live process. */
static int named(const char *name) {
    const char *end = strrchr(name, '.');
    return end && end != name && (!strcmp(end, ".jsonl") || !strcmp(end, ".json"));
}

static int notify(struct observer *s, const struct inotify_event *e) {
    if (e->mask & (IN_Q_OVERFLOW | IN_IGNORED | IN_MOVE_SELF | IN_DELETE_SELF | IN_ISDIR))
        return REBUILD;
    if (e->wd < 0 || e->wd > MAX_DIRS || !s->paths[e->wd]) return REBUILD;
    if (!e->len) return WAIT;
    if (!named(e->name)) return WAIT;
    char path[PATH_MAX];
    if (join(path, s->paths[e->wd], e->name) < 0) return REBUILD;
    return puts(path) == EOF ? FAILED : WAIT;
}

static int events(struct observer *s) {
    char buffer[16384] __attribute__((aligned(__alignof__(struct inotify_event))));
    ssize_t bytes = read(s->fd, buffer, sizeof(buffer));
    if (bytes <= 0) return FAILED;
    size_t offset = 0;
    while (offset + sizeof(struct inotify_event) <= (size_t)bytes) {
        const struct inotify_event *event = (const struct inotify_event *)(buffer + offset);
        offset += sizeof(*event) + event->len;
        if (offset > (size_t)bytes) return FAILED;
        int result = notify(s, event);
        if (result != WAIT) return result;
    }
    return offset == (size_t)bytes && !fflush(stdout) ? WAIT : FAILED;
}

static void release(struct observer *s) {
    if (s->fd >= 0) close(s->fd);
    for (int i = 0; i <= MAX_DIRS; i++) {
        free(s->paths[i]);
        s->paths[i] = NULL;
    }
}

static int observe(struct observer *s, int argc, char **argv, const char *signal) {
    s->fd = inotify_init1(IN_CLOEXEC);
    s->entries = 0;
    s->limited = 0;
    if (s->fd < 0) return FAILED;
    for (int i = 1; i < argc; ++i) {
        if (*argv[i] != '/' || strpbrk(argv[i], "\n\r\t")) return FAILED;
        int result = tree(s, AT_FDCWD, argv[i], argv[i], MAX_DEPTH);
        if (result < 0) return FAILED;
        if (result > 0) break;
    }
    if (puts(s->limited ? "!limited" : signal) == EOF || fflush(stdout)) return FAILED;
    struct pollfd fds[2] = {{STDIN_FILENO, POLLIN, 0}, {s->fd, POLLIN, 0}};
    int status = WAIT;
    while (status == WAIT) {
        if (poll(fds, 2, -1) <= 0) return FAILED;
        if (fds[0].revents) return STOP;
        if (!(fds[1].revents & POLLIN)) return FAILED;
        status = events(s);
    }
    return status;
}

int main(int argc, char **argv) {
    if (argc < 2 || argc > 3) return 64;
    struct observer state = {.fd = -1};
    const char *signal = "!ready";
    int status;
    /* Each pass waits for an event. A rename, new directory or overflow
     * discards stale kernel handles and requires a catalog reconciliation. */
    do {
        status = observe(&state, argc, argv, signal);
        release(&state);
        signal = "!overflow";
    } while (status == REBUILD);
    return status == STOP ? 0 : 1;
}
