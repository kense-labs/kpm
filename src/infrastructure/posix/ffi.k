namespace kpm;

extern fn kpm_lock_root(path: const u8[:]) -> i32;
extern fn kpm_close_fd(fd: i32);
extern fn kpm_write_config(path: const u8[:], body: const u8[:]) -> i32;
extern fn kpm_log_snapshot(path: const u8[:]) -> i64;
extern fn kpm_file_size(fd: i32) -> i64;
extern fn kpm_read_at(fd: i32, offset: i64, out: u8[:]) -> i64;
extern fn kpm_copy_bytes(out: u8[:], bytes: const u8[:]);
extern fn kpm_mkdtemp(path: u8[:]) -> bool;
extern fn kpm_reserve_temp(path: u8[:]) -> bool;
extern fn kpm_buffer_new() -> u64;
extern fn kpm_buffer_free(buffer: u64);
extern fn kpm_buffer_size(buffer: u64) -> i64;
extern fn kpm_buffer_append(buffer: u64, bytes: const u8[:], limit: i64) -> bool;
extern fn kpm_buffer_copy(buffer: u64, offset: i64, out: u8[:]) -> i64;
extern fn kpm_buffer_consume(buffer: u64, count: i64);
extern fn kpm_exec_pipe() -> i64;
extern fn kpm_exec_event(fd: i32) -> i64;
extern fn kpm_kill_group(pid: i64, signal: i32);
extern fn kpm_launch_env(path: const u8[:], body: const u8[:]) -> i32;
extern fn kpm_listen_unix(path: const u8[:]) -> i64;
extern fn kpm_set_nonblock(handle: i64) -> bool;
extern fn kpm_wait_control(readable: const i64[:], writable: const i64[:],
                           launch_fds: const i64[:], launch_ready: i64[:],
                           process_fd: i32, timeout_ms: i32) -> i32;
extern fn kpm_proc_events_fd() -> i32;
extern fn kpm_proc_events(out: i64[:]) -> i32;
extern fn kpm_proc_events_close();
extern fn kpm_log_enqueue(path: const u8[:], bytes: const u8[:]) -> bool;
extern fn kpm_log_submitted() -> i64;
extern fn kpm_log_processed() -> i64;
extern fn kpm_log_stats(out: i64[:]);
