// Seam runtime for stage A (zlib license, see LICENSE-ZLIB).

#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint64_t    value;
    const char *name;
    int64_t     name_len;
} Seam_Enum_Member;

void __seam_print_str(const char *data, int64_t count) {
    if (count > 0 && data != NULL) {
        fwrite(data, 1, (size_t)count, stdout);
    }
}

void __seam_print_bool(uint8_t value) {
    fputs(value ? "true" : "false", stdout);
}

void __seam_print_s64(int64_t value) {
    printf("%" PRId64, value);
}

void __seam_print_u64(uint64_t value) {
    printf("%" PRIu64, value);
}

void __seam_print_f32(float value) {
    printf("%g", (double)value);
}

void __seam_print_f64(double value) {
    printf("%g", value);
}

void __seam_print_ptr(const void *value) {
    if (value == NULL) {
        fputs("null", stdout);
    } else {
        printf("0x%" PRIxPTR, (uintptr_t)value);
    }
}

void __seam_print_enum_s64(int64_t value, const Seam_Enum_Member *members, int64_t count) {
    uint64_t bits = (uint64_t)value;
    for (int64_t i = 0; i < count; i++) {
        if (members[i].value == bits) {
            __seam_print_str(members[i].name, members[i].name_len);
            return;
        }
    }
    __seam_print_s64(value);
}

void __seam_print_enum_u64(uint64_t value, const Seam_Enum_Member *members, int64_t count) {
    for (int64_t i = 0; i < count; i++) {
        if (members[i].value == value) {
            __seam_print_str(members[i].name, members[i].name_len);
            return;
        }
    }
    __seam_print_u64(value);
}

void __seam_print_enum_flags_u64(uint64_t value, const Seam_Enum_Member *members, int64_t count) {
    if (value == 0) {
        for (int64_t i = 0; i < count; i++) {
            if (members[i].value == 0) {
                __seam_print_str(members[i].name, members[i].name_len);
                return;
            }
        }
        putchar('0');
        return;
    }
    uint64_t rem = value;
    int printed = 0;
    for (int64_t i = 0; i < count; i++) {
        uint64_t mv = members[i].value;
        if (mv != 0 && (mv & (mv - 1)) == 0 && (rem & mv) == mv) {
            if (printed) fputs(" | ", stdout);
            __seam_print_str(members[i].name, members[i].name_len);
            rem &= ~mv;
            printed = 1;
        }
    }
    if (rem != 0) {
        for (int64_t i = 0; i < count; i++) {
            uint64_t mv = members[i].value;
            if (mv != 0 && (mv & (mv - 1)) != 0 && (rem & mv) == mv) {
                if (printed) fputs(" | ", stdout);
                __seam_print_str(members[i].name, members[i].name_len);
                rem &= ~mv;
                printed = 1;
            }
        }
    }
    if (rem != 0) {
        if (printed) fputs(" | ", stdout);
        __seam_print_u64(rem);
    }
}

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

typedef struct {
    void   *data;
    int64_t count;
    int64_t allocated;
} Seam_Dyn_Array;

void __seam_array_reserve(Seam_Dyn_Array *arr, int64_t new_cap, int64_t elem_size) {
    if (new_cap < 0) {
        fprintf(stderr, "runtime error: negative array capacity %" PRId64 "\n", new_cap);
        fflush(stderr);
        exit(1);
    }
    if (new_cap <= arr->allocated) {
        return;
    }
    if (elem_size > 0) {
        size_t bytes = (size_t)new_cap * (size_t)elem_size;
        void *p = realloc(arr->data, bytes);
        if (!p) {
            fprintf(stderr, "runtime error: out of memory\n");
            fflush(stderr);
            exit(1);
        }
        arr->data = p;
    }
    arr->allocated = new_cap;
}

void __seam_array_free(Seam_Dyn_Array *arr) {
    free(arr->data);
    arr->data = NULL;
    arr->count = 0;
    arr->allocated = 0;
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
