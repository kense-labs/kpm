/* POSIX operations used by the supervisor and its integration tests. */
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

typedef struct {
    uint8_t *data;
    int64_t len;
} sl_u8;

typedef struct {
    int64_t *data;
    int64_t len;
} sl_i64;

/* Caller provides at least from.len + 1 bytes for valid paths. */
static int copy_path(sl_u8 from, char *out) {
    if (from.len <= 0 || from.len >= PATH_MAX ||
        memchr(from.data, 0, (size_t)from.len)) return 0;
    memcpy(out, from.data, (size_t)from.len);
    out[from.len] = 0;
    return 1;
}

/* -2 means another kpm holds the lock. Never unlink a lock file. */
int32_t kpm_lock_root(sl_u8 path) {
    char name[PATH_MAX];
    if (!copy_path(path, name)) return -1;
    int fd = open(name, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0600);
    if (fd < 0) return -1;
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid()) {
        close(fd);
        return -1;
    }
    int rc;
    do { rc = flock(fd, LOCK_EX | LOCK_NB); } while (rc < 0 && errno == EINTR);
    if (rc == 0) return fd;
    int busy = errno == EWOULDBLOCK || errno == EAGAIN;
    close(fd);
    return busy ? -2 : -1;
}

void kpm_close_fd(int32_t fd) { if (fd >= 0) close(fd); }

static int write_all(int fd, sl_u8 body) {
    size_t offset = 0;
    while (offset < (size_t)body.len) {
        ssize_t n = write(fd, body.data + offset, (size_t)body.len - offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return 0;
        offset += (size_t)n;
    }
    return 1;
}

/* A positive result means rename committed but directory sync failed. */
int32_t kpm_write_config(sl_u8 path, sl_u8 body) {
    char name[PATH_MAX], tmp[PATH_MAX], dir[PATH_MAX];
    if (!copy_path(path, name) || body.len < 0) return -1;
    int size = snprintf(tmp, sizeof(tmp), "%s.XXXXXXXX", name);
    if (size < 0 || (size_t)size >= sizeof(tmp)) return -1;
    const char *slash = strrchr(name, '/');
    if (!slash) {
        strcpy(dir, ".");
    } else {
        size_t len = slash == name ? 1 : (size_t)(slash - name);
        memcpy(dir, name, len);
        dir[len] = 0;
    }
    int dirfd = open(dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dirfd < 0) return -1;
    int fd = mkstemp(tmp);
    if (fd < 0) {
        close(dirfd);
        return -1;
    }
    int ok = write_all(fd, body) && fsync(fd) == 0;
    if (close(fd) != 0) ok = 0;
    if (!ok || rename(tmp, name) != 0) {
        unlink(tmp);
        close(dirfd);
        return -1;
    }
    int result = fsync(dirfd) == 0 ? 0 : 1;
    close(dirfd);
    return result;
}

int64_t kpm_file_size(int32_t fd) {
    struct stat st;
    return fstat(fd, &st) == 0 && S_ISREG(st.st_mode) ? st.st_size : -1;
}

int64_t kpm_read_at(int32_t fd, int64_t offset, sl_u8 out) {
    ssize_t n;
    do { n = pread(fd, out.data, (size_t)out.len, (off_t)offset); }
    while (n < 0 && errno == EINTR);
    return n;
}

void kpm_copy_bytes(sl_u8 out, sl_u8 bytes) {
    if (out.len == bytes.len && bytes.len > 0) {
        memcpy(out.data, bytes.data, (size_t)bytes.len);
    }
}

uint8_t kpm_mkdtemp(sl_u8 path) {
    return path.len > 0 && path.data[path.len - 1] == 0 &&
           mkdtemp((char *)path.data) != NULL;
}

uint8_t kpm_reserve_temp(sl_u8 path) {
    if (path.len <= 0 || path.data[path.len - 1] != 0) return 0;
    int fd = mkstemp((char *)path.data);
    if (fd < 0) return 0;
    if (close(fd) == 0) return 1;
    unlink((char *)path.data);
    return 0;
}

/* Network buffers are independently reclaimable and owned by the event loop. */
struct buffer {
    uint8_t *data;
    size_t head;
    size_t len;
    size_t cap;
};

static size_t buffer_capacity;
static const size_t max_buffer_capacity = 64 * 1024 * 1024;

uint64_t kpm_buffer_new(void) {
    return (uint64_t)(uintptr_t)calloc(1, sizeof(struct buffer));
}

void kpm_buffer_free(uint64_t handle) {
    struct buffer *b = (struct buffer *)(uintptr_t)handle;
    if (!b) return;
    buffer_capacity -= b->cap;
    free(b->data);
    free(b);
}

int64_t kpm_buffer_size(uint64_t handle) {
    const struct buffer *b = (const struct buffer *)(uintptr_t)handle;
    return b ? (int64_t)b->len : 0;
}

uint8_t kpm_buffer_append(uint64_t handle, sl_u8 bytes, int64_t limit) {
    struct buffer *b = (struct buffer *)(uintptr_t)handle;
    if (!b || bytes.len < 0 || limit < 0 || b->len > (size_t)limit ||
        (size_t)bytes.len > (size_t)limit - b->len) return 0;
    if (!bytes.len) return 1;
    size_t need = b->len + (size_t)bytes.len;
    if (b->head + need > b->cap && b->head) {
        memmove(b->data, b->data + b->head, b->len);
        b->head = 0;
    }
    if (need > b->cap) {
        size_t cap = b->cap ? b->cap : 4096;
        while (cap < need) cap *= 2;
        if (cap > (size_t)limit) cap = (size_t)limit;
        if (cap - b->cap > max_buffer_capacity - buffer_capacity) return 0;
        uint8_t *data = realloc(b->data, cap);
        if (!data) return 0;
        buffer_capacity += cap - b->cap;
        b->data = data;
        b->cap = cap;
    }
    memcpy(b->data + b->head + b->len, bytes.data, (size_t)bytes.len);
    b->len = need;
    return 1;
}

int64_t kpm_buffer_copy(uint64_t handle, int64_t offset, sl_u8 out) {
    const struct buffer *b = (const struct buffer *)(uintptr_t)handle;
    if (!b || offset < 0 || out.len <= 0 || (size_t)offset >= b->len) return 0;
    size_t n = b->len - (size_t)offset;
    if (n > (size_t)out.len) n = (size_t)out.len;
    memcpy(out.data, b->data + b->head + (size_t)offset, n);
    return (int64_t)n;
}

void kpm_buffer_consume(uint64_t handle, int64_t count) {
    struct buffer *b = (struct buffer *)(uintptr_t)handle;
    if (!b || count <= 0) return;
    if ((size_t)count >= b->len) {
        b->len = 0;
        b->head = 0;
    } else {
        b->head += (size_t)count;
        b->len -= (size_t)count;
    }
}

/* The child inherits only the writer. Its wrapper closes that end on exec. */
int64_t kpm_exec_pipe(void) {
    int fd[2];
    if (pipe(fd) != 0) return -1;
    int r = fcntl(fd[0], F_DUPFD_CLOEXEC, 3);
    int w = fcntl(fd[1], F_DUPFD, 3);
    close(fd[0]);
    close(fd[1]);
    if (r < 0 || w < 0 || fcntl(r, F_SETFL, O_NONBLOCK) != 0) {
        kpm_close_fd(r);
        kpm_close_fd(w);
        return -1;
    }
    return ((int64_t)r << 32) | (uint32_t)w;
}

int64_t kpm_exec_event(int32_t fd) {
    uint64_t event;
    ssize_t n;
    do { n = read(fd, &event, sizeof(event)); } while (n < 0 && errno == EINTR);
    if (n == sizeof(event)) return (int64_t)event;
    if (n > 0) return -2;
    if (n == 0) return 0;
    return errno == EAGAIN || errno == EWOULDBLOCK ? -1 : -2;
}

void kpm_kill_group(int64_t pid, int32_t signal) {
    if (pid > 1 && pid <= INT_MAX) kill(-(pid_t)pid, signal);
}

int32_t kpm_launch_env(sl_u8 path, sl_u8 body) {
    char tmp[PATH_MAX];
    if (!copy_path(path, tmp) || body.len < 0 || body.len > 1048576) return -1;
    int fd = mkstemp(tmp);
    if (fd < 0) return -1;
    if (unlink(tmp) != 0 || !write_all(fd, body) || lseek(fd, 0, SEEK_SET) < 0) {
        close(fd);
        return -1;
    }
    if (fd < 3) {
        int replacement = fcntl(fd, F_DUPFD, 3);
        close(fd);
        return replacement;
    }
    return fd;
}

uint8_t kpm_set_nonblock(int64_t handle) {
    if (handle <= 0 || handle - 1 > INT_MAX) return 0;
    int fd = (int)(handle - 1);
    int flags = fcntl(fd, F_GETFL);
    return flags >= 0 && fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0;
}

int64_t kpm_listen_unix(sl_u8 path) {
    struct sockaddr_un addr = {0};
    if (path.len <= 0 || path.len >= (int64_t)sizeof(addr.sun_path) ||
        memchr(path.data, 0, (size_t)path.len)) return -1;
    memcpy(addr.sun_path, path.data, (size_t)path.len);
    addr.sun_family = AF_UNIX;
    struct stat st;
    if (lstat(addr.sun_path, &st) == 0) {
        if (!S_ISSOCK(st.st_mode) || st.st_uid != geteuid() || unlink(addr.sun_path) != 0)
            return -1;
    } else if (errno != ENOENT) {
        return -1;
    }
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) != 0 || !kpm_set_nonblock((int64_t)fd + 1) ||
        bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    if (chmod(addr.sun_path, 0600) != 0 || listen(fd, 64) != 0) {
        close(fd);
        unlink(addr.sun_path);
        return -1;
    }
    /* K's POSIX net handles reserve zero and encode a descriptor as fd + 1. */
    return (int64_t)fd + 1;
}

static size_t poll_handles(struct pollfd *fds, size_t count, sl_i64 handles, short events) {
    for (int64_t i = 0; i < handles.len; ++i) {
        int64_t handle = handles.data[i];
        if (handle <= 0 || handle - 1 > INT_MAX) continue;
        fds[count++] = (struct pollfd){ .fd = (int)(handle - 1), .events = events };
    }
    return count;
}

/* Strong symbols in an event-capable K runtime replace these defaults. */
__attribute__((weak, noinline)) int32_t k_os_proc_events_fd(void) { return -1; }
__attribute__((weak, noinline)) int32_t k_os_proc_events(sl_i64 out) {
    (void)out;
    return -1;
}
__attribute__((weak, noinline)) void k_os_proc_events_close(void) {}

int32_t kpm_proc_events_fd(void) {
    return k_os_proc_events_fd();
}

int32_t kpm_proc_events(sl_i64 out) {
    return k_os_proc_events(out);
}

void kpm_proc_events_close(void) {
    k_os_proc_events_close();
}

/* The return value is readiness of the process event queue, or -1 on error. */
int32_t kpm_wait_control(sl_i64 readable, sl_i64 writable, sl_i64 launch_fds,
                         sl_i64 launch_ready, int32_t process_fd, int32_t timeout_ms) {
    enum { control_capacity = 2 + 2 * (64 + 128), launch_capacity = 4096 };
    struct pollfd fds[control_capacity + launch_capacity + 1];
    int64_t capacity = control_capacity;
    if (readable.len < 0 || readable.len > capacity ||
        writable.len < 0 || writable.len > capacity - readable.len ||
        launch_fds.len < 0 || launch_fds.len > launch_capacity ||
        launch_ready.len != launch_fds.len ||
        timeout_ms < 0) return -1;
    size_t count = poll_handles(fds, 0, readable, POLLIN);
    count = poll_handles(fds, count, writable, POLLOUT);
    size_t launch_at = count;
    for (int64_t i = 0; i < launch_fds.len; ++i) {
        int64_t fd = launch_fds.data[i];
        fds[count++] = (struct pollfd){ .fd = (fd >= 0 && fd <= INT_MAX) ? (int)fd : -1,
                                      .events = POLLIN };
        launch_ready.data[i] = 0;
    }
    size_t process_at = count;
    if (process_fd >= 0) {
        fds[count++] = (struct pollfd){ .fd = process_fd, .events = POLLIN };
    }
    int result = poll(fds, (nfds_t)count, timeout_ms);
    if (result > 0) {
        for (int64_t i = 0; i < launch_fds.len; ++i) {
            launch_ready.data[i] = fds[launch_at + (size_t)i].revents != 0;
        }
    }
    /* Let the caller check for cancellation when interrupted. */
    if (result < 0) return errno == EINTR ? 0 : -1;
    return result > 0 && process_fd >= 0 && fds[process_at].revents != 0;
}

struct log_write {
    struct log_write *next;
    size_t length;
    size_t cost;
    /* Payload followed by the NUL-terminated path in one allocation. */
    uint8_t data[];
};

static size_t log_allocation(size_t queued, int64_t path_len, int64_t length) {
    const size_t limit = 4 * 1024 * 1024;
    if (path_len <= 0 || path_len >= PATH_MAX || length <= 0 || length > 65536) return 0;
    size_t cost = sizeof(struct log_write) + (size_t)length + (size_t)path_len + 1;
    return queued <= limit && cost <= limit - queued ? cost : 0;
}

static char *log_path(struct log_write *job) {
    return (char *)(job->data + job->length);
}

static pthread_mutex_t log_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t log_rotation = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t log_ready = PTHREAD_COND_INITIALIZER;
static struct log_write *log_head, *log_tail;
static size_t log_queued, log_high_water;
static int64_t log_submitted, log_processed, log_failures, log_rejected_bytes;
static int log_worker_started;

int64_t kpm_log_snapshot(sl_u8 path) {
    char name[PATH_MAX], rotated[PATH_MAX];
    if (!copy_path(path, name)) return -1;
    int n = snprintf(rotated, sizeof(rotated), "%s.1", name);
    if (n < 0 || (size_t)n >= sizeof(rotated)) return -1;
    if (pthread_mutex_trylock(&log_rotation) != 0) return -1;
    int flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW;
    int current = open(name, flags);
    int older = open(rotated, flags);
    pthread_mutex_unlock(&log_rotation);
    return (((int64_t)current + 1) << 32) | ((uint32_t)older + 1);
}

static int write_process_log(struct log_write *job) {
    const char *path = log_path(job);
    int flags = O_WRONLY | O_APPEND | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW;
    int fd = open(path, flags | O_CREAT, 0600);
    if (fd < 0) return 0;
    int64_t size = kpm_file_size(fd);
    if (size < 0) { close(fd); return 0; }
    if (size >= 1048576) {
        close(fd);
        char rotated[PATH_MAX];
        int n = snprintf(rotated, sizeof(rotated), "%s.1", path);
        if (n < 0 || (size_t)n >= sizeof(rotated)) return 0;
        pthread_mutex_lock(&log_rotation);
        fd = rename(path, rotated) == 0 ? open(path, flags | O_CREAT, 0600) : -1;
        pthread_mutex_unlock(&log_rotation);
        if (fd < 0) return 0;
        if (kpm_file_size(fd) < 0) { close(fd); return 0; }
    }
    sl_u8 body = {job->data, (int64_t)job->length};
    int ok = write_all(fd, body);
    if (close(fd) != 0) ok = 0;
    return ok;
}

static void *log_worker(void *unused) {
    (void)unused;
    for (;;) {
        pthread_mutex_lock(&log_mutex);
        while (!log_head) pthread_cond_wait(&log_ready, &log_mutex);
        struct log_write *job = log_head;
        log_head = job->next;
        if (!log_head) log_tail = NULL;
        pthread_mutex_unlock(&log_mutex);

        int ok = write_process_log(job);
        pthread_mutex_lock(&log_mutex);
        log_processed++;
        if (!ok) log_failures++;
        log_queued -= job->cost;
        pthread_mutex_unlock(&log_mutex);
        free(job);
    }
    return NULL;
}

uint8_t kpm_log_enqueue(sl_u8 path, sl_u8 bytes) {
    if (bytes.len <= 0 || bytes.len > 65536) return 0;
    if (path.len == 9 && memcmp(path.data, "/dev/null", 9) == 0) return 1;
    pthread_mutex_lock(&log_mutex);
    size_t cost = log_allocation(log_queued, path.len, bytes.len);
    if (!cost) goto reject;
    struct log_write *job = malloc(cost);
    if (!job) goto reject;
    job->length = (size_t)bytes.len;
    if (!copy_path(path, log_path(job))) {
        free(job);
        goto reject;
    }
    if (!log_worker_started) {
        pthread_t thread;
        if (pthread_create(&thread, NULL, log_worker, NULL) != 0) {
            free(job);
            goto reject;
        }
        pthread_detach(thread);
        log_worker_started = 1;
    }
    job->next = NULL;
    job->cost = cost;
    memcpy(job->data, bytes.data, job->length);
    if (log_tail) log_tail->next = job;
    else log_head = job;
    log_tail = job;
    log_queued += cost;
    if (log_high_water < log_queued) log_high_water = log_queued;
    log_submitted++;
    pthread_cond_signal(&log_ready);
    pthread_mutex_unlock(&log_mutex);
    return 1;

reject:
    log_rejected_bytes += bytes.len;
    pthread_mutex_unlock(&log_mutex);
    return 0;
}

int64_t kpm_log_submitted(void) {
    pthread_mutex_lock(&log_mutex);
    int64_t count = log_submitted;
    pthread_mutex_unlock(&log_mutex);
    return count;
}

int64_t kpm_log_processed(void) {
    pthread_mutex_lock(&log_mutex);
    int64_t count = log_processed;
    pthread_mutex_unlock(&log_mutex);
    return count;
}

void kpm_log_stats(sl_i64 out) {
    if (out.len != 3) return;
    pthread_mutex_lock(&log_mutex);
    out.data[0] = log_failures;
    out.data[1] = (int64_t)log_high_water;
    out.data[2] = log_rejected_bytes;
    pthread_mutex_unlock(&log_mutex);
}
