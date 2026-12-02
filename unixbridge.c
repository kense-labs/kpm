/* Listen on a Unix socket and forward one newline-JSON request to the
   daemon's TCP port. One connection, one line, one reply. */
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

static int read_line(int fd, char *buf, size_t cap) {
    size_t n = 0;
    while (n + 1 < cap) {
        char c;
        ssize_t r = read(fd, &c, 1);
        if (r == 0) break;
        if (r < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        buf[n++] = c;
        if (c == '\n') break;
    }
    return (int)n;
}

static int write_all(int fd, const char *buf, size_t n) {
    size_t off = 0;
    while (off < n) {
        ssize_t w = write(fd, buf + off, n - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (w == 0) return -1;
        off += (size_t)w;
    }
    return 0;
}

static void serve_one(int client, int port) {
    char buf[1048576];
    int n = read_line(client, buf, sizeof buf);
    int tcp;
    struct sockaddr_in in;
    char reply[1048576];
    int got;
    if (n <= 0) return;
    tcp = socket(AF_INET, SOCK_STREAM, 0);
    if (tcp < 0) return;
    memset(&in, 0, sizeof in);
    in.sin_family = AF_INET;
    in.sin_port = htons((unsigned short)port);
    if (inet_pton(AF_INET, "127.0.0.1", &in.sin_addr) != 1 ||
        connect(tcp, (struct sockaddr *)&in, sizeof in) != 0) {
        close(tcp);
        return;
    }
    if (write_all(tcp, buf, (size_t)n) != 0) {
        close(tcp);
        return;
    }
    got = read_line(tcp, reply, sizeof reply);
    close(tcp);
    if (got > 0) write_all(client, reply, (size_t)got);
}

int main(int argc, char **argv) {
    struct sockaddr_un addr;
    int lfd;
    size_t n;
    int port;
    if (argc != 3) return 2;
    port = atoi(argv[2]);
    if (port <= 0 || port > 65535) return 2;
    n = strlen(argv[1]);
    if (n == 0 || n >= sizeof addr.sun_path) return 2;
    unlink(argv[1]);
    lfd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (lfd < 0) return 3;
    memset(&addr, 0, sizeof addr);
    addr.sun_family = AF_UNIX;
    memcpy(addr.sun_path, argv[1], n + 1);
    if (bind(lfd, (struct sockaddr *)&addr, sizeof addr) != 0) return 3;
    if (listen(lfd, 16) != 0) return 3;
    signal(SIGPIPE, SIG_IGN);
    for (;;) {
        int c = accept(lfd, 0, 0);
        if (c < 0) {
            if (errno == EINTR) continue;
            return 4;
        }
        serve_one(c, port);
        close(c);
    }
}
