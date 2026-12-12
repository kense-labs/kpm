#include <stdint.h>
#include <stddef.h>
#include "allocation.h"

size_t nondet_size(void);
int64_t nondet_length(void);

void harness(void) {
    // Bound: none, full range. LP64 with two pointers' worth of size fields.
    _Static_assert(sizeof(size_t) == 8 && sizeof(struct log_write) == 24, "LP64");
    size_t q = nondet_size();
    int64_t p = nondet_length(), n = nondet_length();
    size_t result = log_allocation(q, p, n);
    size_t expected = 0;
    if (p >= 1 && p <= PATH_MAX - 1 && n >= 1 && n <= 65536) {
        size_t total = 25 + (size_t)(p + n);
        if (q <= 4194304 - total) expected = total;
    }
    __CPROVER_assert(0, "cover: body");
    __CPROVER_assert(p > 0, "cover: short path");
    __CPROVER_assert(p < PATH_MAX, "cover: long path");
    __CPROVER_assert(!(p == 1 && n <= 0), "cover: short payload");
    __CPROVER_assert(!(p == 1 && n > 65536), "cover: long payload");
    __CPROVER_assert(!(q > 4194304 && p == 1 && n == 1), "cover: above budget");
    __CPROVER_assert(!(q == 4194304 - 26 && p == 1 && n == 1), "cover: one byte short");
    __CPROVER_assert(!(expected && q == 4194304 - expected), "cover: exact fit");
    __CPROVER_assert(!(expected && n == 65536 && p == PATH_MAX - 1 && !q), "cover: maximum lengths");
    __CPROVER_assert(result == expected, "R1: exact allocation");
}
