// C side of tests/run/c_abi_vectors.sm: vectors cross the C boundary. The vectors have no element
// type in their names: V<bytes>.

#include <stdint.h>

typedef uint8_t V4 __attribute__((vector_size(4)));
typedef int32_t V8 __attribute__((vector_size(8)));
typedef float V16 __attribute__((vector_size(16)));
typedef float V32 __attribute__((vector_size(32)));
typedef struct { V16 v; } S16;
typedef struct { V8 v; int64_t n; } S8N;
typedef struct { V32 v; } S32;
typedef union { V16 v; int32_t i[4]; } U16;

#define VECTOR(name, type, elem, lanes)                                      \
    type c_make_##name(int32_t seed) {                                       \
        type v;                                                              \
        for (int i = 0; i < lanes; i++) ((elem *)&v)[i] = (elem)(seed + i);  \
        return v;                                                            \
    }                                                                        \
    int32_t c_check_##name(int32_t before, type v, int32_t seed) {           \
        for (int i = 0; i < lanes; i++)                                      \
            if (((elem *)&v)[i] != (elem)(seed + i)) return 0;               \
        return before == 77;                                                 \
    }                                                                        \
    type seamMake##name(int32_t seed);                                       \
    int32_t seamCheck##name(int32_t before, type v, int32_t seed);

VECTOR(V4, V4, uint8_t, 4)
VECTOR(V8, V8, int32_t, 2)
VECTOR(V16, V16, float, 4)
VECTOR(S16, S16, float, 4)
VECTOR(S8N, S8N, int64_t, 2)
VECTOR(S32, S32, float, 8)
VECTOR(U16, U16, int32_t, 4)

// More vectors than registers, with integers between them.
double c_many(int64_t a, V16 b, int64_t c, S16 d, V16 e, V16 f, V16 g, V16 h, V16 i, V16 j, V16 k, S16 l, int64_t m, V8 n) {
    return (double)(a + c + m) + b[0] + d.v[1] + e[2] + f[3] + g[0] + h[1] + i[2] + j[3] + k[0] + l.v[1] + n[0] + n[1];
}

double seamMany(int64_t a, V16 b, int64_t c, S16 d, V16 e, V16 f, V16 g, V16 h, V16 i, V16 j, V16 k, S16 l, int64_t m, V8 n);

// C calls the #export procedures. Returns the number of passed checks.
int32_t c_run_exports(void) {
    int32_t ok = 0;
#define EXPORTS(name) \
    ok += c_check_##name(77, seamMake##name(5), 5); \
    ok += seamCheck##name(77, c_make_##name(6), 6);
    EXPORTS(V4)
    EXPORTS(V8)
    EXPORTS(V16)
    EXPORTS(S16)
    EXPORTS(S8N)
    EXPORTS(S32)
    EXPORTS(U16)
    V16 v = c_make_V16(1);
    S16 s = c_make_S16(2);
    ok += seamMany(1, v, 2, s, v, v, v, v, v, v, v, s, 3, c_make_V8(9)) == c_many(1, v, 2, s, v, v, v, v, v, v, v, s, 3, c_make_V8(9));
    return ok;
}
