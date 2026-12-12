# Approved rule R1 at 4585ab1

For log_allocation in src/infrastructure/posix/native.c lines 364–369,
queued spans all unsigned 64-bit values and both lengths span all signed
64-bit values. Return zero unless path length is in [1, PATH_MAX - 1],
payload length is in [1, 65536], and the remaining 4 MiB budget fits
the header, payload, path and one terminator. Otherwise return exactly
their combined size. Check both PATH_MAX values 1024 and 4096 on LP64.
The function handles lengths only. Embedded NUL rejection, allocation
failure and the /dev/null shortcut are outside this rule.
