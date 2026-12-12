#include "../src/infrastructure/posix/native.c"
#include <assert.h>

int main(void) {
    /* Keep the consumer idle so we can inspect the real producer's allocations. */
    log_worker_started = 1;
    uint8_t path[PATH_MAX], payload[65536];
    memset(path, 'p', sizeof path);
    memset(payload, 0xab, sizeof payload);
    payload[0] = 0;
    sl_u8 name = {path, 64}, data = {payload, 128};
    assert(kpm_log_enqueue(name, data));
    size_t compact = sizeof(struct log_write) + 128 + 65;
    assert(log_queued == compact && log_head == log_tail);
    printf("128-byte payload, 64-byte path: %zu -> %zu bytes\n",
           sizeof(struct log_write) + 128 + PATH_MAX, compact);
    assert(log_allocation(4194304 - compact, 64, 128) == compact);
    assert(!log_allocation(4194305 - compact, 64, 128));
    assert(!log_allocation(SIZE_MAX, 64, 128));
    name.len = PATH_MAX - 1;
    data.len = sizeof payload;
    assert(kpm_log_enqueue(name, data));
    assert(log_head->next == log_tail && !log_tail->next);
    name.len++;
    assert(!kpm_log_enqueue(name, data));
    name.len--;
    path[1] = 0;
    assert(!kpm_log_enqueue(name, data));
    assert(log_submitted == 2 && log_rejected_bytes == 131072);
    memset(path, 'x', sizeof path);
    memset(payload, 1, sizeof payload);
    for (struct log_write *job = log_head; job;) {
        size_t n = job == log_tail ? PATH_MAX - 1 : 64;
        assert(job->length == (job == log_tail ? 65536 : 128));
        assert(job->data[0] == 0 && job->data[job->length - 1] == 0xab);
        assert(strlen(log_path(job)) == n && log_path(job)[n - 1] == 'p');
        struct log_write *next = job->next;
        free(job);
        job = next;
    }
}
