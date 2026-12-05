// Calls C procedures through a built libffi: a normal call, a variadic call and struct results.
#include <ffi.h>
#include <stdarg.h>
#include <stdio.h>

typedef struct { double x, y; } Pair;
typedef struct { long long a, b, c; } Triple;

static double add(int a, double b) { return a + b; }

static int sum(int n, ...) {
    va_list args;
    va_start(args, n);
    int total = 0;
    for (int i = 0; i < n; i++) total += va_arg(args, int);
    va_end(args);
    return total;
}

static Pair swap(Pair p) { Pair r = {p.y, p.x}; return r; }

static Triple triple(long long a) { Triple r = {a, a + 1, a + 2}; return r; }

#define CHECK(c) do { if (!(c)) { printf("failed: %s\n", #c); return 1; } } while (0)

int main(void) {
    ffi_cif cif;

    ffi_type *add_types[] = {&ffi_type_sint32, &ffi_type_double};
    int a = 2;
    double b = 0.5, d = 0;
    void *add_args[] = {&a, &b};
    CHECK(ffi_prep_cif(&cif, FFI_DEFAULT_ABI, 2, &ffi_type_double, add_types) == FFI_OK);
    ffi_call(&cif, FFI_FN(add), &d, add_args);
    CHECK(d == 2.5);

    ffi_type *sum_types[] = {&ffi_type_sint32, &ffi_type_sint32, &ffi_type_sint32};
    int n = 2, x = 40, y = 2;
    ffi_arg total = 0;
    void *sum_args[] = {&n, &x, &y};
    CHECK(ffi_prep_cif_var(&cif, FFI_DEFAULT_ABI, 1, 3, &ffi_type_sint32, sum_types) == FFI_OK);
    ffi_call(&cif, FFI_FN(sum), &total, sum_args);
    CHECK((int)total == 42);

    ffi_type *pair_fields[] = {&ffi_type_double, &ffi_type_double, NULL};
    ffi_type pair_type = {0, 0, FFI_TYPE_STRUCT, pair_fields};
    ffi_type *swap_types[] = {&pair_type};
    Pair p = {1, 2}, q = {0, 0};
    void *swap_args[] = {&p};
    CHECK(ffi_prep_cif(&cif, FFI_DEFAULT_ABI, 1, &pair_type, swap_types) == FFI_OK);
    ffi_call(&cif, FFI_FN(swap), &q, swap_args);
    CHECK(q.x == 2 && q.y == 1);

    ffi_type *triple_fields[] = {&ffi_type_sint64, &ffi_type_sint64, &ffi_type_sint64, NULL};
    ffi_type triple_type = {0, 0, FFI_TYPE_STRUCT, triple_fields};
    ffi_type *triple_types[] = {&ffi_type_sint64};
    long long v = 7;
    Triple t = {0, 0, 0};
    void *triple_args[] = {&v};
    CHECK(ffi_prep_cif(&cif, FFI_DEFAULT_ABI, 1, &triple_type, triple_types) == FFI_OK);
    ffi_call(&cif, FFI_FN(triple), &t, triple_args);
    CHECK(t.a == 7 && t.b == 8 && t.c == 9);

    printf("ok (cif %zu bytes, abi %d)\n", sizeof(ffi_cif), (int)FFI_DEFAULT_ABI);
    return 0;
}
