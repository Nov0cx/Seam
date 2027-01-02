// C side of tests/run/pack_abi.sm.

#include <stdint.h>

#pragma pack(push, 1)
typedef struct { int32_t a; int64_t b; } IntPair;
typedef struct { uint8_t a; double b; float c; } Floats;
typedef struct { float x, y; } Inner;
typedef struct { uint16_t a; Inner b; uint8_t c; } Nested;
typedef struct { uint8_t a; int32_t b[3]; } Elements;
#pragma pack(pop)

IntPair c_make_pair(int32_t a, int64_t b) { IntPair v = {a, b}; return v; }
Floats  c_make_floats(uint8_t a, double b, float c) { Floats v = {a, b, c}; return v; }
int64_t c_sum_pair(int64_t before, IntPair v, int64_t after) { return before * 1000 + v.a * 100 + v.b + after; }
double  c_sum_floats(double before, Floats v, double after) { return before * 1000 + v.a * 100 + v.b + v.c + after; }
double  c_sum_nested(Nested v, double after) { return v.a * 1000 + v.b.x * 100 + v.b.y * 10 + v.c + after; }
int64_t c_sum_elements(Elements v, int64_t after) { return v.a * 10000 + v.b[0] * 1000 + v.b[1] * 100 + v.b[2] * 10 + after; }
