// C side of tests/run/run_ffi.sm: structs by value in #run code through libffi.

#include <stdint.h>

#ifdef _WIN32
#define EXPORT __declspec(dllexport)
#else
#define EXPORT
#endif

typedef struct { int32_t a; float b; double c; } Mixed;
typedef struct { int64_t a; int64_t b; int64_t c; } Big;

EXPORT Mixed ffi_make(int32_t a) {
    Mixed m = {a, a * 0.5f, a * 0.25};
    return m;
}

EXPORT double ffi_sum(Mixed m, int64_t extra) {
    return m.a + m.b + m.c + (double) extra;
}

EXPORT Big ffi_big(int64_t x) {
    Big b = {x, x * 2, x * 3};
    return b;
}

EXPORT int64_t ffi_big_sum(Big b) {
    return b.a + b.b + b.c;
}
