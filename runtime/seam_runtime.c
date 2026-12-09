// Seam runtime for stage A (zlib license, see LICENSE-ZLIB).

#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void __seam_trap_div_zero(const char *file, int64_t line, int64_t col) {
    fprintf(stderr, "%s:%" PRId64 ":%" PRId64 ": runtime error: division by zero\n", file ? file : "<unknown>", line, col);
    fflush(stderr);
    exit(1);
}

void __seam_trap_bounds(const char *file, int64_t line, int64_t col, int64_t index, int64_t count) {
    fprintf(stderr, "%s:%" PRId64 ":%" PRId64 ": runtime error: index %" PRId64 " out of bounds 0..<%" PRId64 "\n",
            file ? file : "<unknown>", line, col, index, count);
    fflush(stderr);
    exit(1);
}

void __seam_trap_shift_s64(const char *file, int64_t line, int64_t col, int64_t count, int64_t bits) {
    fprintf(stderr, "%s:%" PRId64 ":%" PRId64 ": runtime error: shift count %" PRId64 " out of range 0..<%" PRId64 "\n",
            file ? file : "<unknown>", line, col, count, bits);
    fflush(stderr);
    exit(1);
}

void __seam_trap_shift_u64(const char *file, int64_t line, int64_t col, uint64_t count, int64_t bits) {
    fprintf(stderr, "%s:%" PRId64 ":%" PRId64 ": runtime error: shift count %" PRIu64 " out of range 0..<%" PRId64 "\n",
            file ? file : "<unknown>", line, col, count, bits);
    fflush(stderr);
    exit(1);
}

void __seam_trap_slice_bounds(const char *file, int64_t line, int64_t col, int64_t lo, int64_t hi, int64_t count, int64_t inclusive) {
    const char *op = inclusive ? "..=" : "..<";
    if (count >= 0) {
        fprintf(stderr, "%s:%" PRId64 ":%" PRId64 ": runtime error: slice bounds %" PRId64 "%s%" PRId64 " out of range 0..<%" PRId64 "\n",
                file ? file : "<unknown>", line, col, lo, op, hi, count);
    } else {
        fprintf(stderr, "%s:%" PRId64 ":%" PRId64 ": runtime error: slice bounds %" PRId64 "%s%" PRId64 " are invalid\n",
                file ? file : "<unknown>", line, col, lo, op, hi);
    }
    fflush(stderr);
    exit(1);
}

void __seam_trap_assert(const char *file, int64_t line, int64_t col, const char *msg, int64_t msg_len) {
    if (msg != NULL && msg_len > 0) {
        fprintf(stderr, "%s:%" PRId64 ":%" PRId64 ": runtime error: assertion failed: %.*s\n",
                file ? file : "<unknown>", line, col, (int)msg_len, msg);
    } else {
        fprintf(stderr, "%s:%" PRId64 ":%" PRId64 ": runtime error: assertion failed\n",
                file ? file : "<unknown>", line, col);
    }
    fflush(stderr);
    exit(1);
}

uint8_t __seam_str_eq(const char *a_data, int64_t a_count, const char *b_data, int64_t b_count) {
    if (a_count != b_count) return 0;
    if (a_count == 0) return 1;
    if (a_data == b_data) return 1;
    return memcmp(a_data, b_data, (size_t)a_count) == 0 ? 1 : 0;
}

int32_t __seam_str_cmp(const char *a_data, int64_t a_count, const char *b_data, int64_t b_count) {
    int64_t n = a_count < b_count ? a_count : b_count;
    if (n > 0) {
        int r = memcmp(a_data, b_data, (size_t)n);
        if (r != 0) return r < 0 ? -1 : 1;
    }
    if (a_count < b_count) return -1;
    if (a_count > b_count) return 1;
    return 0;
}
