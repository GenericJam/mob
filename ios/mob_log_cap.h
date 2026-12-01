// mob_log_cap.h — keeps Documents/beam_stdout.log bounded (GenericJam/mob#215).
//
// mob_beam.m points stdout and stderr at beam_stdout.log. Nothing bounded it,
// and a dev build's EPMD logging every retry of a failing accept() grew it at
// ~15 MB/s until the phone was full. mob_beam.m checks the size on a timer
// instead of per write, so writers pay nothing: past the cap the file is
// renamed to beam_stdout.log.1 (replacing an older one) and a fresh file takes
// over stdout and stderr. On disk that is at most two files, each the cap plus
// what is written between two checks.
//
// Header-only and free of Foundation/UIKit so the native harness
// (test/native/log_cap_test.c) compiles and runs this exact code on the host.
// Included by mob_beam.m only.
#ifndef MOB_LOG_CAP_H
#define MOB_LOG_CAP_H

#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

#define MOB_LOG_CAP_BYTES (8 * 1024 * 1024)
#define MOB_LOG_CAP_CHECK_SECONDS 2

// Opens path as a new, empty file and makes fd_out and fd_err write to it.
// O_APPEND keeps the two streams' writes from overwriting each other.
// 0, or -1 when the file can't be opened (the fds are left as they were).
static inline int mob_log_redirect(const char *path, int fd_out, int fd_err) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0644);
    if (fd < 0)
        return -1;
    dup2(fd, fd_out);
    dup2(fd, fd_err);
    if (fd != fd_out && fd != fd_err)
        close(fd);
    return 0;
}

static inline void mob_log_old_path(const char *path, char *buf, size_t size) {
    snprintf(buf, size, "%s.1", path);
}

// Starts a run's log: drops the previous run's path.1, then redirects.
static inline int mob_log_start(const char *path, int fd_out, int fd_err) {
    char old[1024];
    mob_log_old_path(path, old, sizeof(old));
    unlink(old);
    return mob_log_redirect(path, fd_out, fd_err);
}

// Rotates when the file fd_err writes to is over cap bytes, or has been
// deleted (it would keep growing out of sight). 1 when rotated, 0 when not
// needed, -1 when the fresh file can't be opened.
static inline int mob_log_rotate_if_over(const char *path, off_t cap, int fd_out, int fd_err) {
    struct stat st;
    if (fstat(fd_err, &st) != 0)
        return -1;
    if (st.st_size <= cap && st.st_nlink > 0)
        return 0;
    char old[1024];
    mob_log_old_path(path, old, sizeof(old));
    // A failed rename (the file was deleted) still gets a fresh file below;
    // the old one goes away with its last fd.
    rename(path, old);
    return mob_log_redirect(path, fd_out, fd_err) == 0 ? 1 : -1;
}

#endif
