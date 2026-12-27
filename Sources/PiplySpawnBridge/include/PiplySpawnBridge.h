#ifndef PIPLY_SPAWN_BRIDGE_H
#define PIPLY_SPAWN_BRIDGE_H

#include <stdbool.h>
#include <sys/types.h>

typedef struct {
    const char *executable;
    char *const *argv;
    char *const *envp;
    const char *cwd;
    const char *log_path;
    bool discard_stdio;
} piply_spawn_spec_t;

int piply_gated_spawn_begin(
    const piply_spawn_spec_t *spec,
    pid_t *out_pid,
    int *out_go_write_fd,
    int *out_err_read_fd
);

int piply_gated_spawn_commit(
    int go_write_fd,
    int err_read_fd,
    int *out_exec_errno
);

bool piply_gated_spawn_abort(
    pid_t pid,
    int go_write_fd,
    int err_read_fd
);

/* Test-only override for child fd enumeration buffer capacity (0 = dynamic sizing). */
void piply_test_set_fd_buf_cap_override(size_t cap);

#endif
