/* Launch a foreground program and report setup errors before exec. */
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <limits.h>
#include <pwd.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static long number(const char *text, long min, long max) {
    char *end;
    errno = 0;
    long value = strtol(text, &end, 10);
    return errno || end == text || *end || value < min || value > max ? LONG_MIN : value;
}

static void report(int fd, uint8_t value) {
    pid_t pid = getpid();
    uint64_t event = ((getpgrp() == pid ? (uint64_t)pid : 0) << 8) | value;
    ssize_t n;
    do { n = write(fd, &event, sizeof(event)); } while (n < 0 && errno == EINTR);
}

static int switch_user(const struct passwd *account) {
    if (geteuid() != 0)
        return geteuid() == account->pw_uid && getegid() == account->pw_gid;
    return initgroups(account->pw_name, account->pw_gid) == 0 &&
           setgid(account->pw_gid) == 0 && setuid(account->pw_uid) == 0;
}

static int apply_environment(int fd, const struct passwd *account) {
    if (setenv("HOME", account->pw_dir, 1) != 0 ||
        setenv("USER", account->pw_name, 1) != 0 ||
        setenv("LOGNAME", account->pw_name, 1) != 0 ||
        setenv("SHELL", account->pw_shell, 1) != 0 ||
        setenv("PATH", "/usr/bin:/bin", 1) != 0) return 0;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 0 || st.st_size > 1048576) return 0;
    size_t size = (size_t)st.st_size;
    char *data = malloc(size + 1);
    if (!data) return 0;
    size_t filled = 0;
    while (filled < size) {
        ssize_t n = read(fd, data + filled, size - filled);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { free(data); return 0; }
        filled += (size_t)n;
    }
    data[size] = 0;
    int ok = 1;
    for (size_t i = 0; i < size && ok;) {
        char *entry = data + i;
        size_t len = strlen(entry);
        char *equal = strchr(entry, '=');
        if (!equal || equal == entry || i + len >= size) ok = 0;
        else {
            *equal = 0;
            ok = setenv(entry, equal + 1, 1) == 0;
        }
        i += len + 1;
    }
    free(data);
    return ok;
}

static int launch(int argc, char **argv) {
    if (argc < 8 || strcmp(argv[6], "--") != 0) return 127;
    long report_fd = number(argv[2], 3, INT_MAX);
    long env_fd = number(argv[3], -1, INT_MAX);
    if (report_fd < 3 || env_fd < -1) return 127;
    int ack = (int)report_fd;
    int env = (int)env_fd;
    if (fcntl(ack, F_SETFD, FD_CLOEXEC) != 0) return 127;
    report(ack, 'R');
    if (argv[4][0]) {
        const struct passwd *account = getpwnam(argv[4]);
        if (!account || !switch_user(account)) { report(ack, 'U'); return 126; }
        if (env < 0 || !apply_environment(env, account)) { report(ack, 'E'); return 126; }
    }
    if (env >= 0) close(env);
    if (argv[5][0] && chdir(argv[5]) != 0) { report(ack, 'D'); return 127; }
    execvp(argv[7], argv + 7);
    report(ack, 'X');
    return 127;
}

int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "--launch") == 0) return launch(argc, argv);
    if (argc < 5 || strcmp(argv[3], "--") != 0) return 127;
    long uid = number(argv[1], 0, INT_MAX);
    long gid = number(argv[2], 0, INT_MAX);
    if (uid < 0 || gid < 0) return 126;
    const struct passwd *account = getpwuid((uid_t)uid);
    if (!account || account->pw_gid != (gid_t)gid || !switch_user(account)) return 126;
    execvp(argv[4], argv + 4);
    return 127;
}
