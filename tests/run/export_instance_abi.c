// C side of tests/run/export_instance_abi.sm.

#include <stdint.h>

typedef struct { int64_t a; int64_t b; int64_t c; } Box;
typedef struct { int64_t a; int64_t b; } Pair;

Box boxes_make(int64_t seed);
Box boxes_grow(Box b, int64_t by);
int64_t boxes_dot(Box a, int32_t k, Box b);
Pair boxes_swap(Pair p);
Box boxes_viaNew(Box b);

void c_run(int64_t *out) {
    Box a = boxes_make(5);
    Box g = boxes_grow(a, 10);
    out[0] = a.a;
    out[1] = a.b;
    out[2] = a.c;
    out[3] = g.a;
    out[4] = g.b;
    out[5] = g.c;
    // The value of the caller does not change.
    Box again = boxes_grow(a, 0);
    out[6] = again.a;
    out[7] = again.b;
    out[8] = again.c;
    out[9] = boxes_dot(a, 2, g);
    Pair p = boxes_swap((Pair){8, 9});
    out[10] = p.a;
    out[11] = p.b;
    Box n = boxes_viaNew(a);
    out[12] = n.a;
    out[13] = n.b;
    out[14] = n.c;
}
