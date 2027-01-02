// C side of tests/run/c_bits_pack.sm.

#include <stdint.h>

#pragma pack(push, 1)
typedef struct { uint8_t a : 3; uint32_t b : 20; uint8_t c; int32_t d : 30; } P1;
typedef struct { uint32_t a : 20; uint32_t b : 20; uint8_t c; } P2;
typedef struct { uint64_t a : 5; uint64_t b : 62; uint16_t c : 9; } P3;
#pragma pack(pop)
#pragma pack(push, 2)
typedef struct { uint8_t a; uint32_t b : 30; int32_t c : 5; } P4;
#pragma pack(pop)

int64_t c_pack_sizes(void) {
    return (int64_t)sizeof(P1) * 1000000 + (int64_t)sizeof(P2) * 10000 + (int64_t)sizeof(P3) * 100 + (int64_t)sizeof(P4);
}

P1 c_make_P1(void) {
    P1 v = {5, 0xABCDE, 200, -77};
    return v;
}

P3 c_make_P3(void) {
    P3 v = {17, 0x3FFFFFFFFFFFFFFDull, 511};
    return v;
}

int32_t c_check_P1(P1 v) { return v.a == 6 && v.b == 0x54321 && v.c == 200 && v.d == -5; }
int32_t c_check_P2(P2 v) { return v.a == 0xABCDE && v.b == 0x12345 && v.c == 9; }
int32_t c_check_P3(P3 v) { return v.a == 21 && v.b == 0x2AAABBBBCCCCDDDDull && v.c == 300; }
int32_t c_check_P4(P4 v) { return v.a == 1 && v.b == 0x2BCDEF01 && v.c == -16; }
