package check

import "core:slice"
import "core:strings"
import "core:testing"

import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/parser"
import "seam:compiler-bootstrap/source"

@(private = "file")
independent_names :: proc(t: ^testing.T, text: string, params: ..string) -> []string {
    file := source.make_file("X.smi", text, context.temp_allocator)
    diags: diag.Diagnostics
    diag.init(&diags, context.temp_allocator)
    root := parser.parse_file(file, &diags, context.temp_allocator)
    testing.expect_value(t, diags.error_count, 0)
    ps := make([]Module_Param, len(params), context.temp_allocator)
    for p, i in params {
        ps[i] = {name = p}
    }
    universe := new(Scope, context.temp_allocator)
    universe.entities = make(map[string]^Entity, context.temp_allocator)
    for name in ([]string{"s64", "u8", "u32"}) {
        universe.entities[name] = nil
    }
    found := find_independent_decls(root, ps, universe)
    defer {
        for _, sd in found {
            delete(sd.unknown)
        }
        delete(found)
    }
    names := make([dynamic]string, context.temp_allocator)
    for name, sd in found {
        if len(sd.unknown) == 0 {
            append(&names, name)
        } else {
            append(&names, strings.concatenate({name, "?", strings.join(sd.unknown, ",", context.temp_allocator)}, context.temp_allocator))
        }
    }
    slice.sort(names[:])
    return names[:]
}

@(test)
shared_types_dependency :: proc(t: ^testing.T) {
    defer free_all(context.temp_allocator)

    // Through other declarations, in any order; a field name is not a reference.
    got := independent_names(t, `#interface X(N := 2);
Outer :: struct { I: Inner; }
Inner :: struct { Cells: [N] s64; }
Plain :: struct { N: s64; C: Color; }
Color :: struct { R: u8; }
`, "N")
    testing.expect(t, slice.equal(got, []string{"Color", "Plain"}))

    // Opaque types, required constants and procedures depend on the instance; shared constants do not.
    got = independent_names(t, `#interface X;
H     :: struct #opaque;
SIZE  :: u32;
MAX   :: 4 * 2;
f     :: () -> s64;
A     :: struct { P: *H; }
B     :: struct { S: SIZE; }
C     :: struct { Cells: [MAX] s64; }
D     :: struct { F: #type () -> s64 = f; }
`)
    testing.expect(t, slice.equal(got, []string{"C", "MAX"}))

    // A declaration in '#if' depends on the instance. After '#load' or a bare '#import', the instance
    // decides the names that the file does not declare: 'Name?unknown names'.
    got = independent_names(t, `#interface X(FLAG := false);
#if FLAG { Extra :: struct { A: s64; } }
UsesExtra :: struct { E: Extra; }
Local     :: struct { A: s64; }
`, "FLAG")
    testing.expect(t, slice.equal(got, []string{"Local"}))
    got = independent_names(t, `#interface X;
#load "more.sm";
Outer :: struct { M: More; }
Inner :: struct { A: s64; }
`)
    testing.expect(t, slice.equal(got, []string{"Inner", "Outer?More"}))
    got = independent_names(t, `#interface X(N := 1);
#import "Other"(COUNT = N);
Uses  :: struct { O: OtherThing; M: Mine; }
Later :: struct { M: [N] Mine; }
Wrap  :: struct { U: Uses; L: Later; }
Over  :: struct { U: Uses; }
Own   :: struct { A: s64; }
`, "N")
    testing.expect(t, slice.equal(got, []string{"Over?Mine,OtherThing", "Own", "Uses?Mine,OtherThing"}))
    // After '#insert', the instance decides unknown names, as for '#load'.
    got = independent_names(t, `#interface X;
#insert #run gen();
Packet :: struct { Id: CallID; }
Plain  :: struct { A: s64; }
`)
    testing.expect(t, slice.equal(got, []string{"Packet?CallID", "Plain"}))
}
