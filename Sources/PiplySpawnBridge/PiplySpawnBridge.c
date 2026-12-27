#include "PiplySpawnBridge.h"

#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

static void set_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD);
    if (flags >= 0) {
        (void)fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
    }
}

static void write_err_and_exit(int err_fd, int code, int exit_status) {
    int32_t err_val = (int32_t)code;
    (void)write(err_fd, &err_val, sizeof(err_val));
    close(err_fd);
    _exit(exit_status);
}

static ssize_t poll_read_exact(int fd, void *buf, size_t len, int timeout_ms) {
    uint8_t *dst = (uint8_t *)buf;
    size_t got = 0;
    while (got < len) {
        struct pollfd pfd;
        pfd.fd = fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        int rc = poll(&pfd, 1, timeout_ms);
        if (rc < 0) {
            if (errno == EINTR) { continue; }
            return -1;
        }
        if (rc == 0) {
            errno = ETIMEDOUT;
            return -1;
        }
        ssize_t n = read(fd, dst + got, len - got);
        if (n < 0) {
            if (errno == EINTR) { continue; }
            return -1;
        }
        if (n == 0) {
            return (ssize_t)got;
        }
        got += (size_t)n;
    }
    return (ssize_t)got;
}

static void reset_child_signals(void) {
    sigset_t empty_set;
    sigemptyset(&empty_set);
    (void)sigprocmask(SIG_SETMASK, &empty_set, NULL);
    struct sigaction sa;
    sa.sa_handler = SIG_DFL;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = 0;
    const int sigs[] = {
        SIGHUP, SIGINT, SIGQUIT, SIGPIPE, SIGALRM,
        SIGTERM, SIGUSR1, SIGUSR2, SIGTSTP, SIGTTIN, SIGTTOU,
        SIGCHLD, SIGCONT, SIGVTALRM, SIGPROF, SIGXCPU, SIGXFSZ, SIGSYS, SIGWINCH
    };
    size_t count = sizeof(sigs) / sizeof(sigs[0]);
    for (size_t i = 0; i < count; i++) {
        (void)sigaction(sigs[i], &sa, NULL);
    }
}

static int ensure_fd_above_stdio(int fd) {
    if (fd > STDERR_FILENO) {
        return fd;
    }
    int moved = fcntl(fd, F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
    if (moved < 0) {
        return -1;
    }
    close(fd);
    return moved;
}

static size_t allocate_child_fd_buffer(struct proc_fdinfo **out_buf, int min_limit, int *out_fallback_limit) {
    int limit = min_limit;
    size_t capacity = 4096;
    int buf_size = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, NULL, 0);
    if (buf_size > 0) {
        size_t est = ((size_t)buf_size / sizeof(struct proc_fdinfo)) * 4 + 128;
        if (est > capacity) {
            capacity = est;
        }
    }
    struct rlimit rl;
    if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur > 0) {
        rlim_t capped = rl.rlim_cur > 65536 ? 65536 : rl.rlim_cur;
        if ((int)capped > limit) {
            limit = (int)capped;
        }
    } else if (limit < 16384) {
        limit = 16384;
    }
    *out_fallback_limit = limit;
    *out_buf = (struct proc_fdinfo *)malloc(capacity * sizeof(struct proc_fdinfo));
    return *out_buf ? capacity : 0;
}

/* Strictly async-signal-safe child-side descriptor isolation using preallocated buffer (R3-P2-02). */
static void close_unlisted_fds_in_child(
    int keep1,
    int keep2,
    int keep3,
    struct proc_fdinfo *fd_buf,
    size_t fd_buf_cap,
    int fallback_limit
) {
    if (fd_buf && fd_buf_cap > 0) {
        int buf_bytes = (int)(fd_buf_cap * sizeof(struct proc_fdinfo));
        int filled = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, fd_buf, buf_bytes);
        if (filled > 0 && filled < buf_bytes) {
            int count = filled / (int)sizeof(struct proc_fdinfo);
            for (int i = 0; i < count; i++) {
                int fd = fd_buf[i].proc_fd;
                if (fd >= 3 && fd != keep1 && fd != keep2 && fd != keep3) {
                    close(fd);
                }
            }
            return;
        }
    }
    for (int fd = 3; fd < fallback_limit; fd++) {
        if (fd != keep1 && fd != keep2 && fd != keep3) {
            close(fd);
        }
    }
}

static bool reap_pid_bounded(pid_t pid, bool kill_immediately) {
    if (pid <= 0) {
        return false;
    }
    if (kill_immediately) {
        (void)kill(pid, SIGKILL);
    }
    int status = 0;
    for (int i = 0; i < 100; i++) {
        pid_t r = waitpid(pid, &status, WNOHANG);
        if (r == pid) {
            return true;
        }
        if (r < 0) {
            if (errno == EINTR) { continue; }
            return false;
        }
        if (!kill_immediately && i == 20) {
            (void)kill(pid, SIGKILL);
        }
        usleep(10000);
    }
    return false;
}

int piply_gated_spawn_begin(
    const piply_spawn_spec_t *spec,
    pid_t *out_pid,
    int *out_go_write_fd,
    int *out_err_read_fd
) {
    if (!spec || !spec->executable || !spec->argv || !spec->envp || !out_pid || !out_go_write_fd || !out_err_read_fd) {
        return EINVAL;
    }

    int ready_pipe[2] = {-1, -1};
    int go_pipe[2] = {-1, -1};
    int err_pipe[2] = {-1, -1};

    if (pipe(ready_pipe) != 0) {
        return errno;
    }
    if (pipe(go_pipe) != 0) {
        int e = errno;
        close(ready_pipe[0]);
        close(ready_pipe[1]);
        return e;
    }
    if (pipe(err_pipe) != 0) {
        int e = errno;
        close(ready_pipe[0]);
        close(ready_pipe[1]);
        close(go_pipe[0]);
        close(go_pipe[1]);
        return e;
    }

    set_cloexec(ready_pipe[0]);
    set_cloexec(ready_pipe[1]);
    set_cloexec(go_pipe[0]);
    set_cloexec(go_pipe[1]);
    set_cloexec(err_pipe[0]);
    set_cloexec(err_pipe[1]);
    (void)fcntl(go_pipe[1], F_SETNOSIGPIPE, 1);

    int max_pipe_fd = ready_pipe[1];
    if (go_pipe[0] > max_pipe_fd) { max_pipe_fd = go_pipe[0]; }
    if (err_pipe[1] > max_pipe_fd) { max_pipe_fd = err_pipe[1]; }
    if (ready_pipe[0] > max_pipe_fd) { max_pipe_fd = ready_pipe[0]; }
    if (go_pipe[1] > max_pipe_fd) { max_pipe_fd = go_pipe[1]; }
    if (err_pipe[0] > max_pipe_fd) { max_pipe_fd = err_pipe[0]; }
    struct proc_fdinfo *child_fd_buf = NULL;
    int fallback_fd_limit = 0;
    size_t child_fd_cap = allocate_child_fd_buffer(&child_fd_buf, max_pipe_fd + 16, &fallback_fd_limit);

    pid_t pid = fork();
    if (pid < 0) {
        int e = errno;
        free(child_fd_buf);
        close(ready_pipe[0]);
        close(ready_pipe[1]);
        close(go_pipe[0]);
        close(go_pipe[1]);
        close(err_pipe[0]);
        close(err_pipe[1]);
        return e;
    }

    if (pid == 0) {
        /* Child: strictly async-signal-safe syscalls only (no malloc). */
        int child_ready = ensure_fd_above_stdio(ready_pipe[1]);
        int child_go = ensure_fd_above_stdio(go_pipe[0]);
        int child_err = ensure_fd_above_stdio(err_pipe[1]);
        if (child_ready < 0 || child_go < 0 || child_err < 0) {
            _exit(125);
        }
        if (child_ready + 1 > fallback_fd_limit) { fallback_fd_limit = child_ready + 1; }
        if (child_go + 1 > fallback_fd_limit) { fallback_fd_limit = child_go + 1; }
        if (child_err + 1 > fallback_fd_limit) { fallback_fd_limit = child_err + 1; }
        close_unlisted_fds_in_child(
            child_ready, child_go, child_err, child_fd_buf, child_fd_cap, fallback_fd_limit
        );

        if (setsid() == (pid_t)-1) {
            int e = errno;
            uint8_t fail = 0;
            (void)write(child_ready, &fail, 1);
            close(child_ready);
            close(child_go);
            write_err_and_exit(child_err, e, 125);
        }

        uint8_t ok = 1;
        if (write(child_ready, &ok, 1) != 1) {
            close(child_ready);
            close(child_go);
            close(child_err);
            _exit(125);
        }
        close(child_ready);

        uint8_t go_byte = 0;
        ssize_t nread = 0;
        do {
            nread = read(child_go, &go_byte, 1);
        } while (nread < 0 && errno == EINTR);
        close(child_go);

        if (nread != 1 || go_byte != (uint8_t)'G') {
            close(child_err);
            _exit(126);
        }

        reset_child_signals();

        int devnull_r = open("/dev/null", O_RDONLY);
        if (devnull_r < 0) {
            write_err_and_exit(child_err, errno, 127);
        }
        if (dup2(devnull_r, STDIN_FILENO) < 0) {
            int e = errno;
            close(devnull_r);
            write_err_and_exit(child_err, e, 127);
        }
        if (devnull_r > STDERR_FILENO) {
            close(devnull_r);
        }

        int out_fd = -1;
        if (spec->discard_stdio || !spec->log_path || spec->log_path[0] == '\0') {
            out_fd = open("/dev/null", O_WRONLY);
        } else {
            out_fd = open(spec->log_path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0600);
            if (out_fd >= 0) {
                (void)fchmod(out_fd, 0600);
            }
        }
        if (out_fd < 0) {
            write_err_and_exit(child_err, errno, 127);
        }
        if (dup2(out_fd, STDOUT_FILENO) < 0 || dup2(out_fd, STDERR_FILENO) < 0) {
            int e = errno;
            close(out_fd);
            write_err_and_exit(child_err, e, 127);
        }
        if (out_fd > STDERR_FILENO) {
            close(out_fd);
        }

        if (spec->cwd && spec->cwd[0] != '\0') {
            if (chdir(spec->cwd) != 0) {
                write_err_and_exit(child_err, errno, 127);
            }
        }

        execve(spec->executable, spec->argv, spec->envp);
        write_err_and_exit(child_err, errno, 127);
    }

    /* Parent */
    free(child_fd_buf);
    close(ready_pipe[1]);
    close(go_pipe[0]);
    close(err_pipe[1]);

    uint8_t ready_byte = 0;
    ssize_t got = poll_read_exact(ready_pipe[0], &ready_byte, 1, 5000);
    int ready_err = errno;
    close(ready_pipe[0]);

    if (got != 1 || ready_byte != 1) {
        int32_t child_err = (got < 0 && ready_err == ETIMEDOUT) ? ETIMEDOUT : ECHILD;
        if (child_err != ETIMEDOUT) {
            (void)poll_read_exact(err_pipe[0], &child_err, sizeof(child_err), 500);
        }
        close(go_pipe[1]);
        close(err_pipe[0]);
        (void)reap_pid_bounded(pid, child_err == ETIMEDOUT);
        return child_err != 0 ? child_err : EIO;
    }

    *out_pid = pid;
    *out_go_write_fd = go_pipe[1];
    *out_err_read_fd = err_pipe[0];
    return 0;
}

int piply_gated_spawn_commit(
    int go_write_fd,
    int err_read_fd,
    int *out_exec_errno
) {
    uint8_t go = (uint8_t)'G';
    ssize_t wrote = 0;
    do {
        wrote = write(go_write_fd, &go, 1);
    } while (wrote < 0 && errno == EINTR);
    int write_err = (wrote == 1) ? 0 : errno;
    close(go_write_fd);

    if (write_err != 0) {
        close(err_read_fd);
        if (out_exec_errno) {
            *out_exec_errno = write_err;
        }
        return write_err;
    }

    int32_t exec_err = 0;
    ssize_t nread = poll_read_exact(err_read_fd, &exec_err, sizeof(exec_err), 5000);
    int read_err = errno;
    close(err_read_fd);

    if (nread == 0) {
        if (out_exec_errno) {
            *out_exec_errno = 0;
        }
        return 0;
    }
    int code = (nread < 0)
        ? read_err
        : ((nread == (ssize_t)sizeof(exec_err) && exec_err != 0) ? exec_err : EIO);
    if (out_exec_errno) {
        *out_exec_errno = code;
    }
    return code;
}

bool piply_gated_spawn_abort(
    pid_t pid,
    int go_write_fd,
    int err_read_fd
) {
    if (go_write_fd >= 0) {
        close(go_write_fd);
    }
    if (err_read_fd >= 0) {
        close(err_read_fd);
    }
    return reap_pid_bounded(pid, false);
}
