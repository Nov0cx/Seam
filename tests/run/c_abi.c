// C side of tests/run/c_abi.sm: structs of each size and class cross the C boundary.

#include <stdint.h>
#include <string.h>

typedef struct { uint8_t a; } S1;
typedef struct { int16_t a; } S2;
typedef struct { uint8_t a; uint8_t b; uint8_t c; } S3;
typedef struct { float x; } F1;
typedef struct { int32_t a; int32_t b; } I8;
typedef struct { float x; float y; } F2;
typedef struct { float x; float y; float z; } F3;
typedef struct { int32_t a; float b; } M8;
typedef struct { double d; int32_t i; } DI;
typedef struct { int64_t a; int64_t b; } I16;
typedef struct { double x; double y; } D2;
typedef struct { float a; float b; double c; } FD;
typedef struct { int64_t a; int64_t b; int64_t c; } I24;
typedef struct { double a; double b; double c; double d; } D4;
typedef union { int32_t i; float f; } U4;
typedef struct { const char *data; int64_t count; } Str;

S1 seam_make_S1(int32_t seed);
int32_t seam_check_S1(S1 v, int32_t seed);
S2 seam_make_S2(int32_t seed);
int32_t seam_check_S2(S2 v, int32_t seed);
S3 seam_make_S3(int32_t seed);
int32_t seam_check_S3(S3 v, int32_t seed);
F1 seam_make_F1(int32_t seed);
int32_t seam_check_F1(F1 v, int32_t seed);
I8 seam_make_I8(int32_t seed);
int32_t seam_check_I8(I8 v, int32_t seed);
F2 seam_make_F2(int32_t seed);
int32_t seam_check_F2(F2 v, int32_t seed);
F3 seam_make_F3(int32_t seed);
int32_t seam_check_F3(F3 v, int32_t seed);
M8 seam_make_M8(int32_t seed);
int32_t seam_check_M8(M8 v, int32_t seed);
DI seam_make_DI(int32_t seed);
int32_t seam_check_DI(DI v, int32_t seed);
I16 seam_make_I16(int32_t seed);
int32_t seam_check_I16(I16 v, int32_t seed);
D2 seam_make_D2(int32_t seed);
int32_t seam_check_D2(D2 v, int32_t seed);
FD seam_make_FD(int32_t seed);
int32_t seam_check_FD(FD v, int32_t seed);
I24 seam_make_I24(int32_t seed);
int32_t seam_check_I24(I24 v, int32_t seed);
D4 seam_make_D4(int32_t seed);
int32_t seam_check_D4(D4 v, int32_t seed);
U4 seam_make_U4(int32_t seed);
int32_t seam_check_U4(U4 v, int32_t seed);
Str seam_make_Str(int32_t seed);
int32_t seam_check_Str(Str v, int32_t seed);
int64_t seam_many(I16 a, I16 b, I16 c, I16 d, D2 e, int64_t f, double g, I16 h);

S1 c_make_S1(int32_t seed) {
    S1 v;
    v.a = (uint8_t)(seed * 16 + 1);
    return v;
}

int32_t c_check_S1(S1 v, int32_t seed) {
    S1 w = c_make_S1(seed);
    return v.a == w.a;
}

S2 c_make_S2(int32_t seed) {
    S2 v;
    v.a = (int16_t)(seed * 16 + 1);
    return v;
}

int32_t c_check_S2(S2 v, int32_t seed) {
    S2 w = c_make_S2(seed);
    return v.a == w.a;
}

S3 c_make_S3(int32_t seed) {
    S3 v;
    v.a = (uint8_t)(seed * 16 + 1);
    v.b = (uint8_t)(seed * 16 + 2);
    v.c = (uint8_t)(seed * 16 + 3);
    return v;
}

int32_t c_check_S3(S3 v, int32_t seed) {
    S3 w = c_make_S3(seed);
    return v.a == w.a && v.b == w.b && v.c == w.c;
}

F1 c_make_F1(int32_t seed) {
    F1 v;
    v.x = (float)(seed + 0 * 0.5 + 0.25);
    return v;
}

int32_t c_check_F1(F1 v, int32_t seed) {
    F1 w = c_make_F1(seed);
    return v.x == w.x;
}

I8 c_make_I8(int32_t seed) {
    I8 v;
    v.a = (int32_t)(seed * 16 + 1);
    v.b = (int32_t)(seed * 16 + 2);
    return v;
}

int32_t c_check_I8(I8 v, int32_t seed) {
    I8 w = c_make_I8(seed);
    return v.a == w.a && v.b == w.b;
}

F2 c_make_F2(int32_t seed) {
    F2 v;
    v.x = (float)(seed + 0 * 0.5 + 0.25);
    v.y = (float)(seed + 1 * 0.5 + 0.25);
    return v;
}

int32_t c_check_F2(F2 v, int32_t seed) {
    F2 w = c_make_F2(seed);
    return v.x == w.x && v.y == w.y;
}

F3 c_make_F3(int32_t seed) {
    F3 v;
    v.x = (float)(seed + 0 * 0.5 + 0.25);
    v.y = (float)(seed + 1 * 0.5 + 0.25);
    v.z = (float)(seed + 2 * 0.5 + 0.25);
    return v;
}

int32_t c_check_F3(F3 v, int32_t seed) {
    F3 w = c_make_F3(seed);
    return v.x == w.x && v.y == w.y && v.z == w.z;
}

M8 c_make_M8(int32_t seed) {
    M8 v;
    v.a = (int32_t)(seed * 16 + 1);
    v.b = (float)(seed + 1 * 0.5 + 0.25);
    return v;
}

int32_t c_check_M8(M8 v, int32_t seed) {
    M8 w = c_make_M8(seed);
    return v.a == w.a && v.b == w.b;
}

DI c_make_DI(int32_t seed) {
    DI v;
    v.d = (double)(seed + 0 * 0.5 + 0.25);
    v.i = (int32_t)(seed * 16 + 2);
    return v;
}

int32_t c_check_DI(DI v, int32_t seed) {
    DI w = c_make_DI(seed);
    return v.d == w.d && v.i == w.i;
}

I16 c_make_I16(int32_t seed) {
    I16 v;
    v.a = (int64_t)(seed * 16 + 1);
    v.b = (int64_t)(seed * 16 + 2);
    return v;
}

int32_t c_check_I16(I16 v, int32_t seed) {
    I16 w = c_make_I16(seed);
    return v.a == w.a && v.b == w.b;
}

D2 c_make_D2(int32_t seed) {
    D2 v;
    v.x = (double)(seed + 0 * 0.5 + 0.25);
    v.y = (double)(seed + 1 * 0.5 + 0.25);
    return v;
}

int32_t c_check_D2(D2 v, int32_t seed) {
    D2 w = c_make_D2(seed);
    return v.x == w.x && v.y == w.y;
}

FD c_make_FD(int32_t seed) {
    FD v;
    v.a = (float)(seed + 0 * 0.5 + 0.25);
    v.b = (float)(seed + 1 * 0.5 + 0.25);
    v.c = (double)(seed + 2 * 0.5 + 0.25);
    return v;
}

int32_t c_check_FD(FD v, int32_t seed) {
    FD w = c_make_FD(seed);
    return v.a == w.a && v.b == w.b && v.c == w.c;
}

I24 c_make_I24(int32_t seed) {
    I24 v;
    v.a = (int64_t)(seed * 16 + 1);
    v.b = (int64_t)(seed * 16 + 2);
    v.c = (int64_t)(seed * 16 + 3);
    return v;
}

int32_t c_check_I24(I24 v, int32_t seed) {
    I24 w = c_make_I24(seed);
    return v.a == w.a && v.b == w.b && v.c == w.c;
}

D4 c_make_D4(int32_t seed) {
    D4 v;
    v.a = (double)(seed + 0 * 0.5 + 0.25);
    v.b = (double)(seed + 1 * 0.5 + 0.25);
    v.c = (double)(seed + 2 * 0.5 + 0.25);
    v.d = (double)(seed + 3 * 0.5 + 0.25);
    return v;
}

int32_t c_check_D4(D4 v, int32_t seed) {
    D4 w = c_make_D4(seed);
    return v.a == w.a && v.b == w.b && v.c == w.c && v.d == w.d;
}

U4 c_make_U4(int32_t seed) {
    U4 v;
    v.i = seed * 16 + 1;
    return v;
}

int32_t c_check_U4(U4 v, int32_t seed) {
    return v.i == seed * 16 + 1;
}

Str c_make_Str(int32_t seed) {
    Str v = {"hello", 5};
    (void)seed;
    return v;
}

int32_t c_check_Str(Str v, int32_t seed) {
    (void)seed;
    return v.count == 5 && memcmp(v.data, "hello", 5) == 0;
}

// More struct arguments than registers: on System V, d and h go to memory.
int64_t c_many(I16 a, I16 b, I16 c, I16 d, D2 e, int64_t f, double g, I16 h) {
    return a.a + a.b + b.a + b.b + c.a + c.b + d.a + d.b + (int64_t)(e.x + e.y + g) + f + h.a + h.b;
}

// Calls a Seam #c_call procedure through a pointer.
int32_t c_apply(I24 (*make)(int32_t), int32_t seed) {
    return c_check_I24(make(seed), seed);
}

// C calls the #export procedures. Returns the number of passed checks.
int32_t c_run_exports(void) {
    int32_t ok = 0;
    ok += seam_check_S1(c_make_S1(5), 5);
    ok += c_check_S1(seam_make_S1(6), 6);
    ok += seam_check_S2(c_make_S2(5), 5);
    ok += c_check_S2(seam_make_S2(6), 6);
    ok += seam_check_S3(c_make_S3(5), 5);
    ok += c_check_S3(seam_make_S3(6), 6);
    ok += seam_check_F1(c_make_F1(5), 5);
    ok += c_check_F1(seam_make_F1(6), 6);
    ok += seam_check_I8(c_make_I8(5), 5);
    ok += c_check_I8(seam_make_I8(6), 6);
    ok += seam_check_F2(c_make_F2(5), 5);
    ok += c_check_F2(seam_make_F2(6), 6);
    ok += seam_check_F3(c_make_F3(5), 5);
    ok += c_check_F3(seam_make_F3(6), 6);
    ok += seam_check_M8(c_make_M8(5), 5);
    ok += c_check_M8(seam_make_M8(6), 6);
    ok += seam_check_DI(c_make_DI(5), 5);
    ok += c_check_DI(seam_make_DI(6), 6);
    ok += seam_check_I16(c_make_I16(5), 5);
    ok += c_check_I16(seam_make_I16(6), 6);
    ok += seam_check_D2(c_make_D2(5), 5);
    ok += c_check_D2(seam_make_D2(6), 6);
    ok += seam_check_FD(c_make_FD(5), 5);
    ok += c_check_FD(seam_make_FD(6), 6);
    ok += seam_check_I24(c_make_I24(5), 5);
    ok += c_check_I24(seam_make_I24(6), 6);
    ok += seam_check_D4(c_make_D4(5), 5);
    ok += c_check_D4(seam_make_D4(6), 6);
    ok += seam_check_U4(c_make_U4(5), 5);
    ok += c_check_U4(seam_make_U4(6), 6);
    ok += seam_check_Str(c_make_Str(5), 5);
    ok += c_check_Str(seam_make_Str(6), 6);
    I16 x = c_make_I16(1);
    D2 y = c_make_D2(2);
    ok += seam_many(x, x, x, x, y, 7, 0.5, x) == c_many(x, x, x, x, y, 7, 0.5, x);
    return ok;
}
