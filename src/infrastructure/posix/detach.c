/* Start a command in a new session and return immediately.
   argv: kpm-detach LOGFILE -- COMMAND ARG...
   The parent exits 0 after fork so the caller can wait without
   staying attached to the supervisor. */
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    int logfd;
    int devnull;
    pid_t pid;
    if (argc < 4) return 127;
    if (argv[2][0] != '-' || argv[2][1] != '-' || argv[2][2] != 0) return 127;
    logfd = open(argv[1], O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (logfd < 0) return 127;
    devnull = open("/dev/null", O_RDONLY);
    if (devnull < 0) {
        close(logfd);
        return 127;
    }
    pid = fork();
    if (pid < 0) {
        close(logfd);
        close(devnull);
        return 127;
    }
    if (pid > 0) {
        close(logfd);
        close(devnull);
        return 0;
    }
    if (setsid() < 0) _exit(127);
    if (dup2(devnull, 0) < 0) _exit(127);
    if (dup2(logfd, 1) < 0 || dup2(logfd, 2) < 0) _exit(127);
    if (devnull > 2) close(devnull);
    if (logfd > 2) close(logfd);
    execvp(argv[3], argv + 3);
    _exit(127);
}
