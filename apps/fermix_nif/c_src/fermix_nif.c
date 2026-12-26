// C NIF for fermix_nif. First native code in this app.
//
// Narrow POSIX helpers for process groups, terminal echo and directory
// reads. Directory enumeration runs on dirty I/O schedulers.
//
//   * kill(2) on a process group, used by the subprocess-lifecycle sweep. The
//     sweep must not allocate an OS process (spawning `kill` fails precisely
//     under the fd/process-table exhaustion the sweep exists to contain), so
//     the signal is delivered by a direct syscall.
//   * the same for a group and every group its processes started. A coding CLI
//     runs each command in a group of its own and ends it only if it gets to,
//     so ending the CLI's group alone can leave its command at work. The
//     process table is read directly: `ps` is slowest exactly when it matters.
//   * the terminal driver's ECHO flag on stdin, used by the CLI's hidden
//     secret entry. The ERTS a shipped binary runs is built without termcap,
//     so OTP's own no-echo mode (`shell:start_interactive({noshell, raw})`)
//     answers enotsup on every terminal, and a port child cannot do it either:
//     it has no controlling terminal and sits in its own process group. The
//     VM itself is in the terminal's foreground group, so it flips the flag.
//   * whether another process has a file locked (macOS), asked without taking
//     the lock: trying it for a moment would refuse whoever wants it then.

// kill(2) and the termios calls are POSIX, not ISO C: request the POSIX.1-2008
// declarations so the headers declare them under -std=c99. The release build's
// zig cross-compile for aarch64-linux hard-errors on an implicit declaration
// (native macOS headers are lenient), which broke the v0.6.0 release build.
// Must precede every #include so the feature macro is set before the system
// headers load.
#define _POSIX_C_SOURCE 200809L
#ifdef __APPLE__
/* Darwin exposes O_NOFOLLOW with its additional open(2) flags. */
#define _DARWIN_C_SOURCE 1
#endif

#include <erl_nif.h>
#include <dirent.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <termios.h>
#include <unistd.h>
#ifdef __APPLE__
#include <sys/sysctl.h>
#endif

static ERL_NIF_TERM mk_atom(ErlNifEnv *env, const char *name)
{
    return enif_make_atom(env, name);
}

static ERL_NIF_TERM mk_error(ErlNifEnv *env, ERL_NIF_TERM reason)
{
    return enif_make_tuple2(env, mk_atom(env, "error"), reason);
}

// What kill(2) answered, as an Elixir term.
static ERL_NIF_TERM signal_result(ErlNifEnv *env, int answered)
{
    if (answered == 0) return mk_atom(env, "ok");

    switch (errno) {
    case ESRCH:
        return mk_error(env, mk_atom(env, "esrch"));
    case EPERM:
        return mk_error(env, mk_atom(env, "eperm"));
    case EINVAL:
        return mk_error(env, mk_atom(env, "einval"));
    default:
        return mk_error(env, enif_make_tuple2(env, mk_atom(env, "errno"),
                                              enif_make_int(env, errno)));
    }
}

// kill_pgid_nif(pgid, signal) -> :ok | {:error, reason}
//
// Callers reach this only through FermixNif.kill_pgid/2, whose guards have
// already asserted pgid is a positive integer and signal is :sigterm/:sigkill or the zero-signal probe.
// The validation here is defense-in-depth: a bad argument fails loud with
// badarg rather than signalling the wrong target.
static ERL_NIF_TERM kill_pgid_nif(ErlNifEnv *env, int argc,
                                  const ERL_NIF_TERM argv[])
{
    long pgid;
    char sig_atom[16];
    int sig;

    if (argc != 2) {
        return enif_make_badarg(env);
    }

    if (!enif_get_long(env, argv[0], &pgid) || pgid <= 0) {
        return enif_make_badarg(env);
    }

    if (!enif_get_atom(env, argv[1], sig_atom, sizeof(sig_atom),
                       ERL_NIF_LATIN1)) {
        return enif_make_badarg(env);
    }

    if (strcmp(sig_atom, "sigterm") == 0) {
        sig = SIGTERM;
    } else if (strcmp(sig_atom, "sigkill") == 0) {
        sig = SIGKILL;
    } else if (strcmp(sig_atom, "check") == 0) {
        sig = 0;
    } else {
        return enif_make_badarg(env);
    }

    return signal_result(env, kill(-(pid_t)pgid, sig));
}

// One row of the process table. `still` says it is stopped, or has ended and
// waits for its parent to read that.
struct proc {
    pid_t pid;
    pid_t parent;
    pid_t group;
    int still;
};

#define PROC_READS 5
#define TREE_READS 10

#ifdef __APPLE__
// Every process, in one read of the kernel's table. The table can grow between
// asking its size and reading it, so it is read into a little more room, a few
// times at most.
static int process_table(struct proc **table, size_t *count)
{
    int name[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    for (int left = PROC_READS; left > 0; --left) {
        size_t size = 0;
        if (sysctl(name, 4, NULL, &size, NULL, 0)) return errno;
        size += size / 4;
        struct kinfo_proc *rows = enif_alloc(size);
        if (!rows) return ENOMEM;
        if (sysctl(name, 4, rows, &size, NULL, 0)) {
            int reason = errno;
            enif_free(rows);
            if (reason == ENOMEM) continue;
            return reason;
        }
        size_t n = size / sizeof(*rows);
        struct proc *procs = enif_alloc((n + 1) * sizeof(*procs));
        if (procs) {
            for (size_t i = 0; i < n; ++i) {
                procs[i].pid = rows[i].kp_proc.p_pid;
                procs[i].parent = rows[i].kp_eproc.e_ppid;
                procs[i].group = rows[i].kp_eproc.e_pgid;
                procs[i].still = rows[i].kp_proc.p_stat == SSTOP ||
                                 rows[i].kp_proc.p_stat == SZOMB;
            }
        }
        enif_free(rows);
        if (!procs) return ENOMEM;
        *table = procs;
        *count = n;
        return 0;
    }
    return ENOMEM;
}
#else
// The state, parent and group of one process, from what follows its name, which
// may itself hold spaces and parentheses. One that ended meanwhile is no row.
static int process_row(const char *pid, struct proc *row)
{
    char path[64], text[512];
    int written = snprintf(path, sizeof(path), "/proc/%.20s/stat", pid);
    if (written < 0 || (size_t)written >= sizeof(path)) return 0;
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return 0;
    ssize_t size = read(fd, text, sizeof(text) - 1);
    close(fd);
    if (size <= 0) return 0;
    text[size] = 0;
    const char *rest = strrchr(text, ')');
    char state;
    int parent, group;
    if (!rest || sscanf(rest + 1, " %c %d %d", &state, &parent, &group) != 3) return 0;
    row->pid = (pid_t)strtol(pid, NULL, 10);
    row->parent = (pid_t)parent;
    row->group = (pid_t)group;
    row->still = strchr("TtZX", state) != NULL;
    return 1;
}

static int process_table(struct proc **table, size_t *count)
{
    size_t room = 1024, n = 0;
    struct proc *procs = enif_alloc(room * sizeof(*procs));
    if (!procs) return ENOMEM;
    DIR *dir = opendir("/proc");
    if (!dir) {
        int reason = errno;
        enif_free(procs);
        return reason;
    }
    int reason = 0;
    for (;;) {
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) {
            reason = errno;
            break;
        }
        if (entry->d_name[0] < '1' || entry->d_name[0] > '9') continue;
        if (n == room) {
            struct proc *more = enif_realloc(procs, 2 * room * sizeof(*procs));
            if (!more) {
                reason = ENOMEM;
                break;
            }
            procs = more;
            room *= 2;
        }
        n += (size_t)process_row(entry->d_name, &procs[n]);
    }
    closedir(dir);
    if (reason) {
        enif_free(procs);
        return reason;
    }
    *table = procs;
    *count = n;
    return 0;
}
#endif

static int by_pid(const void *a, const void *b)
{
    pid_t left = ((const struct proc *)a)->pid;
    pid_t right = ((const struct proc *)b)->pid;
    return (left > right) - (left < right);
}

// Whether a member of `group` started this process, directly or through
// others: its parents are followed up, at most once through the table, which
// is ordered by process ID.
static int started_by(pid_t group, const struct proc *row, const struct proc *procs, size_t n)
{
    for (size_t left = n; row && row->pid > 1 && left > 0; --left) {
        struct proc parent = {.pid = row->parent};
        if (row->group == group) return 1;
        row = bsearch(&parent, procs, n, sizeof(*procs), by_pid);
    }
    return 0;
}

// The groups a tree kill has stopped, its own first.
struct groups {
    pid_t *ids;
    size_t count;
};

static int holds(const struct groups *groups, pid_t group)
{
    for (size_t i = 0; i < groups->count; ++i)
        if (groups->ids[i] == group) return 1;
    return 0;
}

// Reads the process table once and stops the group of every process that the
// first of `groups` started, or that is in it, and that still runs, adding the
// groups not among them yet. `running` says whether there was one. Answers why
// the table could not be read, or 0.
static int stop_running(struct groups *groups, int *running)
{
    struct proc *procs = NULL;
    size_t n = 0;
    *running = 0;
    int reason = process_table(&procs, &n);
    if (reason) return reason;

    pid_t *ids = enif_realloc(groups->ids, (groups->count + n + 1) * sizeof(*ids));
    if (!ids) {
        enif_free(procs);
        return ENOMEM;
    }
    groups->ids = ids;
    qsort(procs, n, sizeof(*procs), by_pid);
    for (size_t i = 0; i < n; ++i) {
        pid_t group = procs[i].group;
        if (group <= 1 || group == getpgrp() || !started_by(ids[0], &procs[i], procs, n))
            continue;
        if (!holds(groups, group)) ids[groups->count++] = group;
        if (procs[i].still) continue;
        (void)kill(-group, SIGSTOP);
        *running = 1;
    }
    enif_free(procs);
    return 0;
}

// kill_tree_nif(pgid) -> :ok | {:error, reason}
//
// Kills the group `pgid` and every other group a process of it started,
// directly or through another. Each group is stopped as it is found and the
// process table read again until all of them stand still, at most TREE_READS
// times: one that still ran may have started another. Nothing is killed before
// that, as nothing says who started whom once the parents end. What was found
// is killed whether or not every read worked. The answer is the kill's own for
// `pgid`, as kill_pgid_nif gives it, or else why a table could not be read.
static ERL_NIF_TERM kill_tree_nif(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    int pgid, unread = 0, running = 1;

    if (argc != 1 || !enif_get_int(env, argv[0], &pgid) || pgid <= 1 || pgid == getpgrp())
        return enif_make_badarg(env);

    if (kill(-(pid_t)pgid, SIGSTOP) && errno == ESRCH)
        return mk_error(env, mk_atom(env, "esrch"));

    struct groups groups = {.ids = enif_alloc(sizeof(pid_t)), .count = 1};
    if (groups.ids) groups.ids[0] = (pid_t)pgid;
    else unread = ENOMEM;

    for (int left = TREE_READS; running && !unread && left > 0; --left)
        unread = stop_running(&groups, &running);

    ERL_NIF_TERM result = signal_result(env, kill(-(pid_t)pgid, SIGKILL));
    for (size_t i = 1; groups.ids && i < groups.count; ++i) (void)kill(-groups.ids[i], SIGKILL);
    if (groups.ids) enif_free(groups.ids);

    if (unread && enif_is_atom(env, result))
        return mk_error(env, enif_make_tuple2(env, mk_atom(env, "process_table"),
                                              enif_make_int(env, unread)));
    return result;
}

static ERL_NIF_TERM errno_error(ErlNifEnv *env, int err)
{
    switch (err) {
    case ENOTTY:
        return mk_error(env, mk_atom(env, "enotty"));
    case EBADF:
        return mk_error(env, mk_atom(env, "ebadf"));
    case EIO:
        return mk_error(env, mk_atom(env, "eio"));
    case EINTR:
        return mk_error(env, mk_atom(env, "eintr"));
    default:
        return mk_error(env, enif_make_tuple2(env, mk_atom(env, "errno"),
                                              enif_make_int(env, err)));
    }
}

// set_stdin_echo_nif(echo) -> {:ok, previous_echo} | {:error, reason}
//
// Turns the terminal driver's ECHO flag on stdin on or off and answers whether
// it was on before, so the caller restores exactly what it found. Only ECHO
// moves: canonical line editing stays on, so the kernel still assembles the
// line and Enter still ends it. Callers reach this only through
// FermixNif.set_stdin_echo/1, whose guard has already asserted a boolean.
static ERL_NIF_TERM set_stdin_echo_nif(ErlNifEnv *env, int argc,
                                       const ERL_NIF_TERM argv[])
{
    struct termios mode;
    char echo_atom[8];
    int echo;
    int previous;

    if (argc != 1 || !enif_get_atom(env, argv[0], echo_atom, sizeof(echo_atom),
                                    ERL_NIF_LATIN1)) {
        return enif_make_badarg(env);
    }

    if (strcmp(echo_atom, "true") == 0) {
        echo = 1;
    } else if (strcmp(echo_atom, "false") == 0) {
        echo = 0;
    } else {
        return enif_make_badarg(env);
    }

    if (tcgetattr(STDIN_FILENO, &mode) != 0) {
        return errno_error(env, errno);
    }

    previous = (mode.c_lflag & ECHO) != 0;

    if (echo) {
        mode.c_lflag |= ECHO;
    } else {
        mode.c_lflag &= ~(tcflag_t)ECHO;
    }

    if (tcsetattr(STDIN_FILENO, TCSANOW, &mode) != 0) {
        return errno_error(env, errno);
    }

    return enif_make_tuple2(env, mk_atom(env, "ok"),
                            mk_atom(env, previous ? "true" : "false"));
}

static ERL_NIF_TERM names(ErlNifEnv *env, DIR *dir, unsigned limit)
{
    ERL_NIF_TERM list = enif_make_list(env, 0);
    size_t remaining = 2 * 1024 * 1024;
    unsigned count = 0;
    for (unsigned n = 0; n < limit + 3; ++n) {
        errno = 0;
        struct dirent *entry = readdir(dir);
        if (!entry) {
            if (errno) return errno_error(env, errno);
            return enif_make_tuple2(env, mk_atom(env, "ok"), list);
        }
        const char *name = entry->d_name;
        if (!strcmp(name, ".") || !strcmp(name, "..")) continue;
        size_t size = strlen(name);
        if (size > remaining || ++count > limit) break;
        remaining -= size;
        ERL_NIF_TERM term;
        unsigned char *dst = enif_make_new_binary(env, size, &term);
        if (!dst) return mk_error(env, mk_atom(env, "enomem"));
        memcpy(dst, name, size);
        list = enif_make_list_cell(env, term, list);
    }
    return mk_error(env, mk_atom(env, "directory_too_large"));
}

static ERL_NIF_TERM directory_names_nif(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    char path[PATH_MAX];
    ErlNifBinary raw;
    unsigned limit;
    if (argc != 2 || !enif_inspect_binary(env, argv[0], &raw) ||
        !enif_get_uint(env, argv[1], &limit) || !limit || limit > 32768)
        return enif_make_badarg(env);
    if (!raw.size || raw.size >= sizeof(path) || raw.data[0] != '/' ||
        memchr(raw.data, 0, raw.size))
        return mk_error(env, mk_atom(env, "invalid_directory"));
    memcpy(path, raw.data, raw.size);
    path[raw.size] = 0;
    int fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) {
        if (errno == ENOENT) return mk_error(env, mk_atom(env, "enoent"));
        return errno_error(env, errno);
    }
    DIR *dir = fdopendir(fd);
    if (!dir) {
        int reason = errno;
        close(fd);
        return errno_error(env, reason);
    }
    ERL_NIF_TERM result = names(env, dir, limit);
    if (closedir(dir)) return errno_error(env, errno);
    return result;
}

// Whether another process holds a lock on the whole file, flock(2)'s included:
// Darwin keeps those and fcntl(2)'s in one list, which F_GETLK reads. Linux
// keeps them apart and lists them in /proc/locks, so it has no answer here.
static ERL_NIF_TERM lock_held_nif(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    char path[PATH_MAX];
    ErlNifBinary bin;

    if (argc != 1 || !enif_inspect_binary(env, argv[0], &bin) || bin.size == 0 ||
        bin.size >= sizeof path || memchr(bin.data, 0, bin.size) != NULL)
        return enif_make_badarg(env);

    memcpy(path, bin.data, bin.size);
    path[bin.size] = '\0';

#ifdef __APPLE__
    struct flock ask;
    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    int answered, failure;

    if (fd < 0)
        return errno == ENOENT ? mk_error(env, mk_atom(env, "enoent"))
                               : mk_error(env, enif_make_tuple2(env, mk_atom(env, "errno"),
                                                                enif_make_int(env, errno)));

    memset(&ask, 0, sizeof ask);
    ask.l_type = F_WRLCK;
    ask.l_whence = SEEK_SET;
    answered = fcntl(fd, F_GETLK, &ask);
    failure = errno;
    close(fd);

    if (answered < 0)
        return mk_error(env, enif_make_tuple2(env, mk_atom(env, "errno"),
                                              enif_make_int(env, failure)));

    return enif_make_tuple2(env, mk_atom(env, "ok"),
                            mk_atom(env, ask.l_type == F_UNLCK ? "false" : "true"));
#else
    return mk_error(env, mk_atom(env, "enotsup"));
#endif
}

static ErlNifFunc nif_funcs[] = {
    {"directory_names_nif", 2, directory_names_nif, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"kill_pgid_nif", 2, kill_pgid_nif, 0},
    {"kill_tree_nif", 1, kill_tree_nif, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"lock_held_nif", 1, lock_held_nif, ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"set_stdin_echo_nif", 1, set_stdin_echo_nif, 0},
};

// Hot-code-upgrade acceptance. A dev recompile under a live daemon hot-swaps
// this module, and a NIF library without an upgrade callback makes the VM
// refuse the swap — the module then loses its native binding and every
// process-group sweep crashes until the daemon restarts. This NIF keeps no
// private state, so carrying it across a swap needs nothing beyond saying yes.
static int upgrade(ErlNifEnv *env, void **priv_data, void **old_priv_data,
                   ERL_NIF_TERM load_info)
{
    (void)env;
    (void)priv_data;
    (void)old_priv_data;
    (void)load_info;
    return 0;
}

ERL_NIF_INIT(Elixir.FermixNif, nif_funcs, NULL, NULL, upgrade, NULL)
