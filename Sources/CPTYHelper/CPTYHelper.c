#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include "CPTYHelper.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stddef.h>
#include <sys/ioctl.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>
#ifdef __linux__
#include <pty.h>
#include <spawn.h>
#include <sys/stat.h>
#else
#include <util.h>
#endif

static void cpty_close_if_valid(int fd) {
    if (fd >= 0) {
        close(fd);
    }
}

static void cpty_child_fail(int err_fd, int fallback_err) __attribute__((noreturn));
static void cpty_child_fail(int err_fd, int fallback_err) {
    int err = errno ? errno : fallback_err;
    ssize_t ignored = write(err_fd, &err, sizeof(err));
    (void)ignored;
    _exit(127);
}

CPTYSpawnResult cpty_spawn(const char *executable, char * const argv[], int private_environment) {
    if (executable == NULL || argv == NULL || argv[0] == NULL) {
        return (CPTYSpawnResult){ -1, -1, EINVAL };
    }

    int master_fd = -1;
    int slave_fd = -1;
    struct winsize ws = {
        .ws_row = 24,
        .ws_col = 80,
        .ws_xpixel = 0,
        .ws_ypixel = 0
    };

    if (openpty(&master_fd, &slave_fd, NULL, NULL, &ws) == -1) {
        return (CPTYSpawnResult){ -1, -1, errno };
    }

    fcntl(master_fd, F_SETFD, FD_CLOEXEC);
    fcntl(slave_fd, F_SETFD, FD_CLOEXEC);

    int errpipe[2] = { -1, -1 };
    if (pipe(errpipe) == -1) {
        int saved = errno;
        cpty_close_if_valid(master_fd);
        cpty_close_if_valid(slave_fd);
        return (CPTYSpawnResult){ -1, -1, saved };
    }
    fcntl(errpipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(errpipe[1], F_SETFD, FD_CLOEXEC);

    pid_t pid = fork();
    if (pid == -1) {
        int saved = errno;
        cpty_close_if_valid(errpipe[0]);
        cpty_close_if_valid(errpipe[1]);
        cpty_close_if_valid(master_fd);
        cpty_close_if_valid(slave_fd);
        return (CPTYSpawnResult){ -1, -1, saved };
    }

    if (pid == 0) {
        /* Child: strictly async-signal-safe POSIX calls only before execvp. */
        cpty_close_if_valid(errpipe[0]);

        if (errpipe[1] <= STDERR_FILENO) {
            int moved = fcntl(errpipe[1], F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
            if (moved == -1) {
                cpty_child_fail(errpipe[1], EMFILE);
            }
            close(errpipe[1]);
            errpipe[1] = moved;
        }

        sigset_t empty_mask;
        sigemptyset(&empty_mask);
        sigprocmask(SIG_SETMASK, &empty_mask, NULL);

        struct sigaction sa;
        sa.sa_handler = SIG_DFL;
        sa.sa_flags = 0;
        sigemptyset(&sa.sa_mask);
        sigaction(SIGPIPE, &sa, NULL);

        if (setsid() == -1) {
            cpty_child_fail(errpipe[1], EIO);
        }

        if (ioctl(slave_fd, TIOCSCTTY, 0) == -1) {
            cpty_child_fail(errpipe[1], EIO);
        }

        if (dup2(slave_fd, STDIN_FILENO) == -1 ||
            dup2(slave_fd, STDOUT_FILENO) == -1 ||
            dup2(slave_fd, STDERR_FILENO) == -1) {
            cpty_child_fail(errpipe[1], EIO);
        }

        fcntl(STDIN_FILENO, F_SETFD, 0);
        fcntl(STDOUT_FILENO, F_SETFD, 0);
        fcntl(STDERR_FILENO, F_SETFD, 0);

        if (master_fd > STDERR_FILENO) {
            close(master_fd);
        }
        if (slave_fd > STDERR_FILENO) {
            close(slave_fd);
        }

        #ifdef __linux__
        // Close the remaining inherited descriptors when the syscall is available.
        unsigned int error_fd = (unsigned int)errpipe[1];
        if (error_fd > STDERR_FILENO + 1) {
            (void)close_range(STDERR_FILENO + 1, error_fd - 1, 0);
        }
        (void)close_range(error_fd + 1, UINT_MAX, 0);
        #endif

        if (private_environment) {
            char *env[] = { "LC_ALL=C", "SSH_ASKPASS_REQUIRE=never", NULL };
            execve(executable, argv, env);
        } else {
            execvp(executable, argv);
        }
        cpty_child_fail(errpipe[1], ENOENT);
    }

    /* Parent */
    cpty_close_if_valid(slave_fd);
    cpty_close_if_valid(errpipe[1]);

    int child_err = 0;
    ssize_t total = 0;
    while (total < (ssize_t)sizeof(child_err)) {
        ssize_t n = read(
            errpipe[0],
            ((char *)&child_err) + total,
            sizeof(child_err) - (size_t)total
        );
        if (n > 0) {
            total += n;
        } else if (n == 0) {
            break;
        } else if (errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
    cpty_close_if_valid(errpipe[0]);

    if (total == (ssize_t)sizeof(child_err) && child_err != 0) {
        int status = 0;
        while (waitpid(pid, &status, 0) == -1 && errno == EINTR) {
        }
        cpty_close_if_valid(master_fd);
        return (CPTYSpawnResult){ -1, -1, child_err };
    }

    return (CPTYSpawnResult){ pid, master_fd, 0 };
}

int cpty_wait_no_reap(pid_t pid) {
    siginfo_t info;
    while (waitid(P_PID, (id_t)pid, &info, WEXITED | WNOWAIT) == -1) {
        if (errno == EINTR) {
            continue;
        }
        return -1;
    }
    return 0;
}

static int cpty_reap_status(pid_t pid, int *out_exit_code, int signal_offset) {
    int status = 0;
    while (waitpid(pid, &status, 0) == -1) {
        if (errno == EINTR) {
            continue;
        }
        if (out_exit_code != NULL) {
            *out_exit_code = -1;
        }
        return -1;
    }

    if (out_exit_code != NULL) {
        if (WIFEXITED(status)) {
            *out_exit_code = WEXITSTATUS(status);
        } else if (WIFSIGNALED(status)) {
            *out_exit_code = signal_offset + WTERMSIG(status);
        } else {
            *out_exit_code = -1;
        }
    }
    return 0;
}

int cpty_reap_exit_status(pid_t pid, int *out_exit_code) {
    return cpty_reap_status(pid, out_exit_code, 128);
}

#ifdef __linux__
static int cpty_launch_command(pid_t *pid, const char *executable, char * const argv[],
                               const posix_spawn_file_actions_t *actions) {
    posix_spawnattr_t attributes;
    int error = posix_spawnattr_init(&attributes);
    if (error != 0) {
        return error;
    }

    // Dispatch workers can block signals that commands and their descendants need to receive.
    sigset_t empty_mask, defaults;
    sigemptyset(&empty_mask);
    sigfillset(&defaults);
    error = posix_spawnattr_setsigmask(&attributes, &empty_mask);
    if (error == 0) {
        error = posix_spawnattr_setsigdefault(&attributes, &defaults);
    }
    if (error == 0) {
        error = posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);
    }
    if (error == 0) {
        error = posix_spawn(pid, executable, actions, &attributes, argv, environ);
    }
    posix_spawnattr_destroy(&attributes);
    return error;
}

int cpty_spawn_command(const char *executable, char * const argv[], int stdin_fd,
                       int stdout_fd, int stderr_fd, pid_t *out_pid) {
    // Some Linux translation environments report missing executables as a child exit of 127.
    struct stat executable_stat;
    if (stat(executable, &executable_stat) == -1) {
        return errno;
    }

    posix_spawn_file_actions_t actions;
    int error = posix_spawn_file_actions_init(&actions);
    if (error != 0) {
        return error;
    }

    const int descriptors[] = { stdin_fd, stdout_fd, stderr_fd };
    int duplicates[] = { -1, -1, -1 };
    for (int target = STDIN_FILENO; target <= STDERR_FILENO && error == 0; target++) {
        int source = descriptors[target];
        if (source == -1 && target == STDIN_FILENO) {
            error = posix_spawn_file_actions_addopen(&actions, target, "/dev/null", O_RDONLY, 0);
            continue;
        }
        if (source >= STDIN_FILENO && source <= STDERR_FILENO) {
            // Preserve the source even if an earlier file action will replace that descriptor.
            source = fcntl(source, F_DUPFD_CLOEXEC, STDERR_FILENO + 1);
            if (source == -1) {
                error = errno;
                break;
            }
            duplicates[target] = source;
        }
        error = posix_spawn_file_actions_adddup2(&actions, source, target);
    }
    if (error == 0) {
        error = posix_spawn_file_actions_addclosefrom_np(&actions, STDERR_FILENO + 1);
    }
    if (error == 0) {
        error = cpty_launch_command(out_pid, executable, argv, &actions);
    }
    posix_spawn_file_actions_destroy(&actions);
    for (int fd = STDIN_FILENO; fd <= STDERR_FILENO; fd++) {
        cpty_close_if_valid(duplicates[fd]);
    }
    return error;
}

int cpty_reap_command_status(pid_t pid, int *out_exit_code) {
    return cpty_reap_status(pid, out_exit_code, 0);
}
#endif
