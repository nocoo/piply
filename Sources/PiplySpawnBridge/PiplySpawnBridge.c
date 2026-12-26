#include "PiplySpawnBridge.h"

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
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

    pid_t pid = fork();
    if (pid < 0) {
        int e = errno;
        close(ready_pipe[0]);
        close(ready_pipe[1]);
        close(go_pipe[0]);
        close(go_pipe[1]);
        close(err_pipe[0]);
        close(err_pipe[1]);
        return e;
    }

    if (pid == 0) {
        /* Child: strictly async-signal-safe syscalls only. */
        close(ready_pipe[0]);
        close(go_pipe[1]);
        close(err_pipe[0]);

        if (setsid() == (pid_t)-1) {
            int e = errno;
            uint8_t fail = 0;
            (void)write(ready_pipe[1], &fail, 1);
            close(ready_pipe[1]);
            close(go_pipe[0]);
            write_err_and_exit(err_pipe[1], e, 125);
        }

        uint8_t ok = 1;
        if (write(ready_pipe[1], &ok, 1) != 1) {
            close(ready_pipe[1]);
            close(go_pipe[0]);
            close(err_pipe[1]);
            _exit(125);
        }
        close(ready_pipe[1]);

        uint8_t go_byte = 0;
        ssize_t nread = 0;
        do {
            nread = read(go_pipe[0], &go_byte, 1);
        } while (nread < 0 && errno == EINTR);
        close(go_pipe[0]);

        if (nread != 1 || go_byte != (uint8_t)'G') {
            close(err_pipe[1]);
            _exit(126);
        }

        sigset_t empty_set;
        sigemptyset(&empty_set);
        (void)sigprocmask(SIG_SETMASK, &empty_set, NULL);

        int devnull_r = open("/dev/null", O_RDONLY);
        if (devnull_r >= 0) {
            (void)dup2(devnull_r, STDIN_FILENO);
            if (devnull_r > STDERR_FILENO) {
                close(devnull_r);
            }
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
            write_err_and_exit(err_pipe[1], errno, 127);
        }
        (void)dup2(out_fd, STDOUT_FILENO);
        (void)dup2(out_fd, STDERR_FILENO);
        if (out_fd > STDERR_FILENO) {
            close(out_fd);
        }

        if (spec->cwd && spec->cwd[0] != '\0') {
            if (chdir(spec->cwd) != 0) {
                write_err_and_exit(err_pipe[1], errno, 127);
            }
        }

        execve(spec->executable, spec->argv, spec->envp);
        write_err_and_exit(err_pipe[1], errno, 127);
    }

    /* Parent */
    close(ready_pipe[1]);
    close(go_pipe[0]);
    close(err_pipe[1]);

    uint8_t ready_byte = 0;
    ssize_t got = 0;
    do {
        got = read(ready_pipe[0], &ready_byte, 1);
    } while (got < 0 && errno == EINTR);
    close(ready_pipe[0]);

    if (got != 1 || ready_byte != 1) {
        int32_t child_err = ECHILD;
        (void)read(err_pipe[0], &child_err, sizeof(child_err));
        close(go_pipe[1]);
        close(err_pipe[0]);
        int status = 0;
        while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {}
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
    ssize_t nread = 0;
    do {
        nread = read(err_read_fd, &exec_err, sizeof(exec_err));
    } while (nread < 0 && errno == EINTR);
    close(err_read_fd);

    if (nread == 0) {
        if (out_exec_errno) {
            *out_exec_errno = 0;
        }
        return 0;
    }
    int code = (nread == (ssize_t)sizeof(exec_err) && exec_err != 0) ? exec_err : EIO;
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
    if (pid <= 0) {
        return false;
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno == EINTR) {
            continue;
        }
        return false;
    }
    return true;
}
