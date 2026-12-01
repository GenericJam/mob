// beam_stdout.log size cap on iOS (GenericJam/mob#215).
//
//     make -C test/native run
//
// Compiles ios/mob_log_cap.h itself, the code mob_beam.m runs on stdout and
// stderr, timer included, against two spare fds standing in for them and a
// temp directory standing in for Documents. It does not cover mob_beam.m's
// one call to mob_log_cap_start or iOS suspending the timer; those need a
// device.
#include "../../ios/mob_log_cap.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int failures = 0;

#define CHECK(cond, ...)                                                                           \
    do {                                                                                           \
        if (!(cond)) {                                                                             \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__);                                   \
            fprintf(stderr, __VA_ARGS__);                                                          \
            fprintf(stderr, "\n");                                                                 \
            failures++;                                                                            \
        }                                                                                          \
    } while (0)

static off_t size_of(const char *path) {
    struct stat st;
    return stat(path, &st) == 0 ? st.st_size : -1;
}

static int writes_to(int fd, const char *path) {
    struct stat a, b;
    return fstat(fd, &a) == 0 && stat(path, &b) == 0 && a.st_dev == b.st_dev &&
           a.st_ino == b.st_ino;
}

// One write() up to 8 KB, so the timer can't split a put across two files.
static void put(int fd, char c, size_t n) {
    char buf[8192];
    memset(buf, c, sizeof(buf));
    while (n > 0) {
        size_t chunk = n < sizeof(buf) ? n : sizeof(buf);
        if (write(fd, buf, chunk) != (ssize_t)chunk) {
            fprintf(stderr, "write failed\n");
            exit(1);
        }
        n -= chunk;
    }
}

static char first_byte(const char *path) {
    char c = 0;
    FILE *f = fopen(path, "r");
    if (f) {
        if (fread(&c, 1, 1, f) != 1)
            c = 0;
        fclose(f);
    }
    return c;
}

int main(void) {
    char dir[] = "/tmp/mob_log_cap_test.XXXXXX";
    if (!mkdtemp(dir)) {
        perror("mkdtemp");
        return 1;
    }
    char log[256], old[256];
    snprintf(log, sizeof(log), "%s/beam_stdout.log", dir);
    snprintf(old, sizeof(old), "%s/beam_stdout.log.1", dir);

    // Stand-ins for stdout and stderr.
    int out = dup(STDERR_FILENO);
    int err = dup(STDERR_FILENO);

    FILE *f = fopen(log, "w");
    fputs("previous run\n", f);
    fclose(f);
    f = fopen(old, "w");
    fputs("previous run's rotated log\n", f);
    fclose(f);

    CHECK(mob_log_start(log, out, err) == 0, "start opens the log");
    CHECK(size_of(log) == 0, "a run starts with an empty log, got %lld", (long long)size_of(log));
    CHECK(size_of(old) == -1, "and without the previous run's rotated log");

    put(out, 'a', 600);
    put(err, 'b', 600);
    CHECK(size_of(log) == 1200, "both streams land in the log, appended: %lld",
          (long long)size_of(log));

    CHECK(mob_log_rotate_if_over(log, 2000, out, err) == 0, "under the cap: left alone");
    CHECK(mob_log_rotate_if_over(log, 1200, out, err) == 0, "at the cap: left alone");
    CHECK(size_of(old) == -1, "no rotated log before the cap");

    put(err, 'c', 1000);
    CHECK(mob_log_rotate_if_over(log, 2000, out, err) == 1, "over the cap: rotated");
    CHECK(size_of(old) == 2200, "the full log moved to .1, got %lld", (long long)size_of(old));
    CHECK(first_byte(old) == 'a', "with its content");
    CHECK(size_of(log) == 0, "a fresh log took over");

    put(out, 'd', 10);
    put(err, 'e', 10);
    CHECK(size_of(log) == 20, "stdout and stderr both write to the fresh log: %lld",
          (long long)size_of(log));
    CHECK(size_of(old) == 2200, "and no longer to .1");

    put(out, 'f', 3000);
    CHECK(mob_log_rotate_if_over(log, 2000, out, err) == 1, "rotates again past the cap");
    CHECK(size_of(old) == 3020 && first_byte(old) == 'd', "one generation: .1 is replaced");

    // Deleted from outside (Files app, devicectl): the fds still write to the
    // unlinked file, which would grow out of sight.
    put(out, 'g', 10);
    unlink(log);
    CHECK(mob_log_rotate_if_over(log, 2000, out, err) == 1, "a deleted log is replaced");
    put(err, 'h', 5);
    CHECK(size_of(log) == 5 && first_byte(log) == 'h', "writes reach the new file: %lld",
          (long long)size_of(log));
    CHECK(size_of(old) == 3020, ".1 is left as it was");

    // No fresh file possible (here: the directory and the log are read-only,
    // so neither the rename nor the open works; on a device, EMFILE): the log
    // is emptied in place and refilled from the start.
    chmod(dir, 0555);
    chmod(log, 0444);
    put(out, 'x', 3000);
    CHECK(mob_log_rotate_if_over(log, 2000, out, err) == -1, "no fresh file: reported");
    CHECK(size_of(log) == 0, "and the log is emptied in place: %lld", (long long)size_of(log));
    put(err, 'y', 4);
    CHECK(size_of(log) == 4 && first_byte(log) == 'y', "writes restart at 0, no hole: %lld",
          (long long)size_of(log));
    CHECK(size_of(old) == 3020, ".1 is left as it was");
    chmod(log, 0644);
    chmod(dir, 0755);

    char bad[300];
    snprintf(bad, sizeof(bad), "%s/missing/beam_stdout.log", dir);
    CHECK(mob_log_start(bad, out, err) == -1, "a log that can't be opened is reported");
    put(err, 'i', 5);
    CHECK(size_of(log) == 9, "and the fds keep their file");
    CHECK(mob_log_cap_start(bad, out, err, 1000, 20 * NSEC_PER_MSEC) == NULL,
          "no timer for a log that can't be opened");

    // What mob_beam.m starts: the log, and a timer that rotates it.
    dispatch_source_t timer = mob_log_cap_start(log, out, err, 1000, 20 * NSEC_PER_MSEC);
    CHECK(timer != NULL, "the timer starts");
    CHECK(size_of(log) == 0 && size_of(old) == -1, "on a fresh log, previous .1 dropped");
    put(out, 'j', 5000);
    // Done once stderr, redirected last, writes to the new file at log.
    for (int i = 0; i < 250 && !(size_of(old) == 5000 && writes_to(err, log)); i++)
        usleep(20000);
    CHECK(size_of(old) == 5000, "the timer rotated the log past the cap: .1 is %lld",
          (long long)size_of(old));
    put(err, 'k', 7);
    CHECK(size_of(log) == 7, "writes reach the fresh log: %lld", (long long)size_of(log));
    if (timer) {
        dispatch_source_cancel(timer);
        dispatch_release(timer);
    }

    close(out);
    close(err);
    unlink(log);
    unlink(old);
    rmdir(dir);

    if (failures) {
        fprintf(stderr, "%d failure(s)\n", failures);
        return 1;
    }
    printf("log_cap_test: ok\n");
    return 0;
}
