// C side of tests/run/c_bits_abi.sm: bitfield structs whose layout differs between MSVC and System V.

#include <stdint.h>

typedef struct { uint8_t a : 3; uint32_t b : 20; uint8_t c; } A;
typedef struct { uint8_t a; uint64_t b : 40; uint16_t c : 9; } D;
typedef struct { int32_t a : 5; int16_t b : 9; uint8_t c : 1; } E;

typedef struct {
    float    transform[12];
    uint32_t custom_index : 24;
    uint32_t mask : 8;
    uint32_t sbt_offset : 24;
    uint32_t flags : 8;
    uint64_t acceleration_structure;
} Geometry_Instance;

int64_t c_sizes(void) {
    return (int64_t)sizeof(A) * 1000000 + (int64_t)sizeof(D) * 10000 + (int64_t)sizeof(E) * 100 + (int64_t)sizeof(Geometry_Instance);
}

A c_make_A(void) {
    A v = {5, 0xABCDE, 200};
    return v;
}

D c_make_D(void) {
    D v = {7, 0xFEDCBA9876ull, 300};
    return v;
}

E c_make_E(void) {
    E v = {-11, -200, 1};
    return v;
}

int32_t c_check_A(A v) {
    return v.a == 6 && v.b == 0x12345 && v.c == 9;
}

int32_t c_check_D(D v) {
    return v.a == 1 && v.b == 0x123456789Aull && v.c == 511;
}

int32_t c_check_E(E v) {
    return v.a == 15 && v.b == -256 && v.c == 0;
}

void c_fill_instance(Geometry_Instance *g) {
    for (int i = 0; i < 12; i += 1) {
        g->transform[i] = (float)i;
    }
    g->custom_index = 0x123456;
    g->mask = 0xF0;
    g->sbt_offset = 77;
    g->flags = 3;
    g->acceleration_structure = 0xDEADBEEF;
}

int32_t c_check_instance(Geometry_Instance g) {
    return g.transform[11] == 11.0f && g.custom_index == 0xFFFFFF && g.mask == 1 && g.sbt_offset == 0x800000 && g.flags == 0x80 && g.acceleration_structure == 5;
}
