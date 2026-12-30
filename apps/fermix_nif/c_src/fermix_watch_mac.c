/*
 * macOS session directory notifications, the counterpart of fermix_watch.c.
 * One private port per profile, with the same lines: "!ready" once changes
 * are reported, a file's path when it changed, "!overflow" when some change
 * could not be named and only a full scan finds it.
 * No transcript is opened. A path is only a hint and the engine checks it
 * again. Parent pipe EOF ends a quiet listener, even without another event.
 *
 * FSEvents and CoreFoundation are loaded at run time with dlopen, so the
 * binary links no framework: the release cross-builds macOS on Linux with
 * zig, which has no Apple frameworks. The declarations below are the ones of
 * their public headers, FSEvents/FSEvents.h and CoreFoundation/CFBase.h.
 */
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

enum { MAX_ROOTS = 2 };

typedef const void *fx_cf_ref;
typedef const struct fx_stream *fx_const_stream;
typedef struct fx_stream *fx_stream;
typedef void (*fx_callback)(fx_const_stream stream, void *info, size_t count, void *paths,
                            const uint32_t *flags, const uint64_t *ids);

#define FX_SINCE_NOW UINT64_C(0xFFFFFFFFFFFFFFFF) /* kFSEventStreamEventIdSinceNow */
#define FX_WATCH_ROOT 0x00000004u                 /* kFSEventStreamCreateFlagWatchRoot */
#define FX_FILE_EVENTS 0x00000010u                /* kFSEventStreamCreateFlagFileEvents */
#define FX_LATENCY_SECONDS 0.25
/* MustScanSubDirs, UserDropped, KernelDropped, RootChanged: the last says that
 * a watched directory, or one above it, was removed, moved or made again. */
#define FX_MISSED (0x00000001u | 0x00000002u | 0x00000004u | 0x00000020u)
#define FX_RENAMED 0x00000800u /* kFSEventStreamEventFlagItemRenamed */
#define FX_IS_DIR 0x00020000u  /* kFSEventStreamEventFlagItemIsDir */

struct apple {
    const void *array_callbacks; /* kCFTypeArrayCallBacks */
    fx_cf_ref (*string)(fx_cf_ref allocator, const char *path);
    fx_cf_ref (*array)(fx_cf_ref allocator, const void **values, long count, const void *callbacks);
    fx_stream (*create)(fx_cf_ref allocator, fx_callback callback, void *context, fx_cf_ref paths,
                        uint64_t since, double latency, uint32_t flags);
    void (*set_queue)(fx_stream stream, dispatch_queue_t queue);
    unsigned char (*start)(fx_stream stream);
};

/* dlsym answers a void pointer; it is copied into the typed function pointer
 * rather than cast, which ISO C leaves undefined. The copy needs both to be
 * the same size, which this typedef fails to compile without. */
typedef char fx_pointer_sizes_match[sizeof(void *) == sizeof(void (*)(void)) ? 1 : -1];

static int resolve(void *lib, const char *name, void *field) {
    void *symbol = dlsym(lib, name);
    if (!symbol) return -1;
    memcpy(field, &symbol, sizeof(symbol));
    return 0;
}

/* Both stay loaded for the life of the process. */
static int load(struct apple *a) {
    void *cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation",
                      RTLD_LAZY | RTLD_LOCAL);
    void *cs = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices",
                      RTLD_LAZY | RTLD_LOCAL);
    if (!cf || !cs) return -1;
    if (resolve(cf, "kCFTypeArrayCallBacks", &a->array_callbacks) != 0) return -1;
    if (resolve(cf, "CFStringCreateWithFileSystemRepresentation", &a->string) != 0) return -1;
    if (resolve(cf, "CFArrayCreate", &a->array) != 0) return -1;
    if (resolve(cs, "FSEventStreamCreate", &a->create) != 0) return -1;
    if (resolve(cs, "FSEventStreamSetDispatchQueue", &a->set_queue) != 0) return -1;
    return resolve(cs, "FSEventStreamStart", &a->start);
}

/* A session's file, or the one Claude Code keeps for a live process. */
static int named(const char *path) {
    const char *base = strrchr(path, '/');
    const char *name = base ? base + 1 : path;
    const char *end = strrchr(name, '.');
    return end && end != name && (!strcmp(end, ".jsonl") || !strcmp(end, ".json"));
}

/* A directory moved in or out names none of the files in it, and a path that
 * is no single line cannot be reported. */
static int unnamed(const char *path, uint32_t flags) {
    if (flags & FX_MISSED) return 1;
    if (flags & FX_IS_DIR) return (flags & FX_RENAMED) != 0;
    return named(path) && strpbrk(path, "\n\r\t") != NULL;
}

/* The queue runs one batch at a time. A line that cannot be written means the
 * engine is gone. */
static void changed(fx_const_stream stream, void *info, size_t count, void *paths,
                    const uint32_t *flags, const uint64_t *ids) {
    (void)stream;
    (void)info;
    (void)ids;
    char **path = paths;
    int missed = 0;
    for (size_t i = 0; i < count; i++) {
        if (unnamed(path[i], flags[i]))
            missed = 1;
        else if (!(flags[i] & FX_IS_DIR) && named(path[i]) && puts(path[i]) == EOF)
            _exit(1);
    }
    if (missed && puts("!overflow") == EOF) _exit(1);
    if (fflush(stdout)) _exit(1);
}

static int observe(const struct apple *a, int count, char **roots) {
    fx_cf_ref strings[MAX_ROOTS];
    for (int i = 0; i < count; i++) {
        if (*roots[i] != '/' || strpbrk(roots[i], "\n\r\t")) return -1;
        strings[i] = a->string(NULL, roots[i]);
        if (!strings[i]) return -1;
    }
    fx_cf_ref paths = a->array(NULL, strings, count, a->array_callbacks);
    if (!paths) return -1;
    fx_stream stream = a->create(NULL, changed, NULL, paths, FX_SINCE_NOW, FX_LATENCY_SECONDS,
                                 FX_WATCH_ROOT | FX_FILE_EVENTS);
    if (!stream) return -1;
    dispatch_queue_t queue = dispatch_queue_create("fermix.watch", NULL);
    if (!queue) return -1;
    /* Held until the start is announced: no change comes before it. */
    dispatch_suspend(queue);
    a->set_queue(stream, queue);
    if (!a->start(stream) || puts("!ready") == EOF || fflush(stdout)) return -1;
    dispatch_resume(queue);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 2 || argc > MAX_ROOTS + 1) return 64;
    struct apple a;
    if (load(&a) != 0 || observe(&a, argc - 1, argv + 1) != 0) return 1;
    char byte;
    while (read(STDIN_FILENO, &byte, 1) < 0 && errno == EINTR) continue;
    /* The listening queue may hold the output's lock: end without its buffers. */
    _exit(0);
}
