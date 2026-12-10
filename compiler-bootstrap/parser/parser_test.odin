package parser

import "core:log"
import "core:os"
import "core:strings"
import "core:testing"

import "seam:compiler-bootstrap/ast"
import "seam:compiler-bootstrap/diag"
import "seam:compiler-bootstrap/source"

@(private = "file")
parse_text :: proc(text: string) -> (tree: string, diags: diag.Diagnostics) {
    file := source.make_file("test.sm", text, context.temp_allocator)
    diag.init(&diags, context.temp_allocator)
    root := parse_file(file, &diags, context.temp_allocator)
    tree = strings.trim_right(ast.to_string(root, context.temp_allocator), "\n")
    return
}

@(private = "file")
expect_tree :: proc(t: ^testing.T, text, expected: string, loc := #caller_location) {
    defer free_all(context.temp_allocator)
    tree, diags := parse_text(text)
    if diags.error_count > 0 {
        testing.fail_now(t, diag.to_string(&diags, context.temp_allocator), loc)
    }
    testing.expect_value(t, tree, expected, loc)
}

// Lines of the reported errors.
@(private = "file")
expect_error_lines :: proc(t: ^testing.T, text: string, lines: ..int, loc := #caller_location) {
    defer free_all(context.temp_allocator)
    _, diags := parse_text(text)
    if !testing.expect_value(t, len(diags.list), len(lines), loc) {
        log.error(diag.to_string(&diags, context.temp_allocator), location = loc)
        return
    }
    for d, i in diags.list {
        testing.expect_value(t, source.line_col(d.file, d.span.lo).line, lines[i], loc)
    }
}

@(test)
precedence :: proc(t: ^testing.T) {
    expect_tree(t, "x := a + b * c;", "(:= (x) _ (+ a (* b c)))")
    expect_tree(t, "x := a - b - c;", "(:= (x) _ (- (- a b) c))")
    expect_tree(t, "x := !a && b || c;", "(:= (x) _ (|| (&& (! a) b) c))")
    expect_tree(t, "x := -p.Y;", "(:= (x) _ (- (. p Y)))")
    expect_tree(t, "x := a & b == c;", "(:= (x) _ (== (& a b) c))")
    expect_tree(t, "x := cast(*u8) p + n;", "(:= (x) _ (+ (cast (* u8) p) n))")
    expect_tree(t, "for 0..<n - 1 {}", "(for (..< 0 (- n 1)) (block))")
    expect_tree(t, "for i: 1..=n {}", "(for (i) (..= 1 n) (block))")
    expect_tree(t, "c = ifx a then b + 1 else c;", "(= (c) ((ifx a (+ b 1) c)))")
}

@(test)
procedures :: proc(t: ^testing.T) {
    // Proc literal against parenthesized expression.
    expect_tree(t, "f :: (a: s32, b := 2) -> s32 { return a; }", "(:: (f) _ (proc ((a s32) (b _ = 2)) -> ((_ s32)) (block\n    (return a))))")
    expect_tree(t, "x := (a + b) * c;", "(:= (x) _ (* (paren (+ a b)) c))")
    expect_tree(t, "x := (cast(*T) p).Y;", "(:= (x) _ (. (paren (cast (* T) p)) Y))")
    // Signature without a body, as in an .smi file.
    expect_tree(t, "f :: (a: *Device) @destroys(a);", "(:: (f) _ (proc-type ((a (* Device))) -> () @destroys (a)))")
    // Several results at the top; one result inside a parameter list.
    expect_tree(t, "f :: () -> *T, ok: bool;", "(:: (f) _ (proc-type () -> ((_ (* T)) (ok bool))))")
    expect_tree(t, "G :: (cb: (x: int) -> int, y: int);", "(:: (G) _ (proc-type ((cb (proc-type ((x int)) -> ((_ int)))) (y int)) -> ()))")
    expect_tree(t, "lerp :: (a: $T) -> T #modify { return true; } { return a; }", "(:: (lerp) _ (proc ((a $T)) -> ((_ T)) (#modify (block\n    (return true))) (block\n    (return a))))")
    expect_tree(t, "f :: (x: s32) -> s32 #force_inline { return x; }", "(:: (f) _ (proc ((x s32)) -> ((_ s32)) (#force_inline) (block\n    (return x))))")
    expect_tree(t, "f :: (msg: string) #cold { return; }", "(:: (f) _ (proc ((msg string)) -> () (#cold) (block\n    (return))))")
    expect_tree(t, "G :: (cb: (s64, s64) -> s64, x: s64);", "(:: (G) _ (proc-type ((cb (proc-type ((_ s64) (_ s64)) -> ((_ s64)))) (x s64)) -> ()))")
    expect_tree(t, "pick :: (flag: bool) -> (x: s64) -> s64 { return inc; }", "(:: (pick) _ (proc ((flag bool)) -> ((_ (proc-type ((x s64)) -> ((_ s64))))) (block\n    (return inc))))")
    expect_tree(t, "y := #force_inline f(x) + 1;", "(:= (y) _ (+ (#force_inline (call f x)) 1))")
    expect_tree(t, "#force_inline a.f();", "(#force_inline (call (. a f)))")
    expect_tree(t, "f :: (x: u64) -> *void #foreign libc \"malloc\";", "(:: (f) _ (proc-type ((x u64)) -> ((_ (* void))) (#foreign libc \"malloc\")))")
    // Unnamed procedure types in type positions and with procedure directive trailers.
    expect_tree(t, "f :: () -> s64 #compile_time #compiler;", "(:: (f) _ (proc-type () -> ((_ s64)) (#compile_time) (#compiler)))")
    expect_tree(t, "f: (s32) #c_call = p;", "(:= (f) (proc-type ((_ s32)) -> () (#c_call)) p)")
    expect_tree(t, "f: (s32) = p;", "(:= (f) (proc-type ((_ s32)) -> ()) p)")
    expect_tree(t, "f: (s32, *u8) #c_call;", "(: (f) (proc-type ((_ s32) (_ (* u8))) -> () (#c_call)))")
    expect_tree(t, "F :: (s32) #c_call;", "(:: (F) _ (proc-type ((_ s32)) -> () (#c_call)))")
    expect_tree(t, "x := cast((s32) #c_call) p;", "(:= (x) _ (cast (proc-type ((_ s32)) -> () (#c_call)) p))")
    expect_tree(t, "a: [(1 + 2)] (s32) #c_call;", "(: (a) ([(paren (+ 1 2))] (proc-type ((_ s32)) -> () (#c_call))))")
    expect_tree(t, "x: #run (1 + 2);", "(: (x) (#run (paren (+ 1 2))))")
    expect_tree(t, "x: s32 = (1 + 2);", "(:= (x) s32 (paren (+ 1 2)))")
}

@(test)
trailing_blocks :: proc(t: ^testing.T) {
    expect_tree(t, "withTempMark { a(); }", "(call withTempMark (block\n    (call a)))")
    expect_tree(t, "withAllocator(temp) { a(); }", "(call withAllocator temp (block\n    (call a)))")
    // In a header, "x {" is the body.
    expect_tree(t, "if x { a(); }", "(if x (block\n    (call a)))")
    expect_tree(t, "for running { a(); }", "(for running (block\n    (call a)))")
    expect_tree(t, "for items { a(); }", "(for items (block\n    (call a)))")
    expect_tree(t, "f :: () -> Buffer { return b; }", "(:: (f) _ (proc () -> ((_ Buffer)) (block\n    (return b))))")
}

@(test)
statements :: proc(t: ^testing.T) {
    expect_tree(t, "if x == { case .A; f(); case; }", "(if (switch x\n    (case (.A)\n        (call f))\n    (case ())))")
    expect_tree(t, "if #complete x == { case .A; f(); }", "(if (switch #complete x\n    (case (.A)\n        (call f))))")
    expect_tree(t, "y := ifx #complete x == { case .A; 1; };", "(:= (y) _ (ifx (switch #complete x\n    (case (.A)\n        1)) _ _))")
    expect_tree(t, "if c  a = 1; else b = 2;", "(if c (= (a) (1)) else (= (b) (2)))")
    expect_tree(t, "if #likely c { a = 1; }", "(if #likely c (block\n    (= (a) (1))))")
    expect_tree(t, "if #unlikely !ok  return;", "(if #unlikely (! ok) (return))")
    expect_tree(t, "if x == { case #likely .A; f(); case #unlikely .B, .C; g(); case #unlikely; h(); }", "(if (switch x\n    (case #likely (.A)\n        (call f))\n    (case #unlikely (.B .C)\n        (call g))\n    (case #unlikely ()\n        (call h))))")
    expect_tree(t, "y := ifx #likely ok then 1 else 0;", "(:= (y) _ (ifx #likely ok 1 0))")
    expect_tree(t, "a.x, b = 1, 2;", "(= ((. a x) b) (1 2))")
    expect_tree(t, "for * < xs {}", "(for * < xs (block))")
    expect_tree(t, "for i, n: xs {}", "(for (i n) xs (block))")
    expect_tree(t, "`defer f();", "(` (defer (call f)))")
    expect_tree(t, "`a, `b := f();", "(:= (`a `b) _ (call f))")
    expect_tree(t, "p.* = .{};", "(= ((.* p)) ((.{} _)))")
    expect_tree(t, "x := [4] u8.{};", "(:= (x) _ (.{} ([4] u8)))")
}

@(test)
types_and_directives :: proc(t: ^testing.T) {
    expect_tree(t, "B :: struct { Size: u64 @save; #if L  Label: string; }", "(:: (B) _ (struct\n    (: (Size) u64 @save)\n    (#if L (: (Label) string))))")
    expect_tree(t, "D :: struct #opaque;", "(:: (D) _ (struct (#opaque)))")
    expect_tree(t, "K :: enum u16 { A; B :: 2; }", "(:: (K) _ (enum u16\n    A\n    (:: (B) _ 2)))")
    expect_tree(t, "#interface Gfx(P: Platform);", "(#interface Gfx ((P Platform)))")
    expect_tree(t, "#implements Gfx, \"trace\"(inner: Gfx);", "(#implements Gfx \"trace\" ((inner Gfx)))")
    expect_tree(t, "G :: #import \"Gfx\"(impl = #dynamic .[\"a\"]);", "(:: (G) _ (#import \"Gfx\" ((= impl (#dynamic (.[] _ \"a\"))))))")
    expect_tree(t, "#module_parameters(N: s64 = 4, FLAG := true);", "(#module_parameters ((N s64 = 4) (FLAG _ = true)))")
    expect_tree(t, "#insert(break = break) body;", "(#insert body ((= break break)))")
    expect_tree(t, "x := #code f(#unquote(..a));", "(:= (x) _ (#code (call f (#unquote ((.. a))))))")
    expect_tree(t, "T :: #run -> u32 { return 1; }", "(:: (T) _ (#run -> u32 (block\n    (return 1))))")
    expect_tree(t, "I :: #type,distinct u32;", "(:: (I) _ (#type u32 #distinct))")
    expect_tree(t, "errdefer cleanup();", "(errdefer (call cleanup))")
    expect_tree(t, "x := f() or_return + 1;", "(:= (x) _ (+ (or_return (call f)) 1))")
    expect_tree(t, "x := a() or_else b() or_else 1 + 2;", "(:= (x) _ (or_else (call a) (or_else (call b) (+ 1 2))))")
    expect_tree(t, "x := a() or_else b() or_return;", "(:= (x) _ (or_else (call a) (or_return (call b))))")
    expect_tree(t, "x := next() or_break;", "(:= (x) _ (or_break (call next)))")
    expect_tree(t, "f :: (c: #caller_scope) #expand { f1(c); }", "(:: (f) _ (proc ((c (#caller_scope))) -> () (#expand) (block\n    (call f1 c))))")
    expect_tree(t, "f1 :: (c1: #caller_scope, c2: #caller_scope) #expand { c1.value += c2.x; }", "(:: (f1) _ (proc ((c1 (#caller_scope)) (c2 (#caller_scope))) -> () (#expand) (block\n    (+= ((. c1 value)) ((. c2 x))))))")
}

@(test)
operators :: proc(t: ^testing.T) {
    expect_tree(t, "operator + :: (a: V, b: V) -> V { return a; }", "(:: (operator+) _ (proc ((a V) (b V)) -> ((_ V)) (block\n    (return a))))")
    expect_tree(t, "operator * :: (v: V, s: float) -> V #symmetric { return v; }", "(:: (operator*) _ (proc ((v V) (s float)) -> ((_ V)) (#symmetric) (block\n    (return v))))")
    expect_tree(t, "operator <<= :: (a: *V, n: int) {}", "(:: (operator<<=) _ (proc ((a (* V)) (n int)) -> () (block)))")
    expect_tree(t, "operator [] :: (a: A, i: int) -> int { return 0; }", "(:: (operator[]) _ (proc ((a A) (i int)) -> ((_ int)) (block\n    (return 0))))")
    expect_tree(t, "operator []= :: (a: *A, i: int, v: int) {}", "(:: (operator[]=) _ (proc ((a (* A)) (i int) (v int)) -> () (block)))")
    expect_tree(t, "operator *[] :: (a: *A, i: int) -> *int { return null; }", "(:: (operator*[]) _ (proc ((a (* A)) (i int)) -> ((_ (* int))) (block\n    (return null))))")
    expect_tree(t, "f :: () { operator - :: (a: V) -> V { return a; } }", "(:: (f) _ (proc () -> () (block\n    (:: (operator-) _ (proc ((a V)) -> ((_ V)) (block\n        (return a)))))))")
    expect_tree(t, "g := #procedure_of_call f(1, x);", "(:= (g) _ (#procedure_of_call (call f 1 x)))")
}

@(test)
errors :: proc(t: ^testing.T) {
    // One error per statement; parsing goes on with the next statement.
    expect_error_lines(t, "main :: () {\n    x := 1 +;\n    y := (2;\n    z := 3\n}\nOK :: 1;\nBAD :: ;", 2, 3, 5, 7)
    expect_error_lines(t, "x := #nope 1;", 1)
    expect_error_lines(t, "case 1;", 1)
    expect_error_lines(t, "for i: 0..n {}", 1)
    expect_error_lines(t, "x := #force_inline y;", 1)
    expect_error_lines(t, "f :: () {", 1)
    expect_error_lines(t, "if #complete x {}", 1)
    expect_error_lines(t, "y := ifx #complete a else b;", 1)
    expect_error_lines(t, "if #likely x == { case 1; }", 1)
    expect_error_lines(t, "x := #unlikely true;", 1)
    expect_error_lines(t, "x := #cold 1;", 1)
    expect_error_lines(t, "operator != :: (a: V, b: V) -> bool { return true; }", 1)
    expect_error_lines(t, "operator && :: (a: V, b: V) -> bool { return true; }", 1)
    expect_error_lines(t, "operator = :: (a: *V, b: V) {}", 1)
    expect_error_lines(t, "operator + := (a: V, b: V) {}", 1)
    expect_error_lines(t, "x := #procedure_of_call f;", 1)
}

// Every file in seam-sketch parses without errors.
@(test)
sketch_corpus :: proc(t: ^testing.T) {
    root := #directory + "/../../seam-sketch"
    w    := os.walker_create(root)
    defer os.walker_destroy(&w)
    count := 0
    for info in os.walker_walk(&w) {
        if !strings.has_suffix(info.fullpath, ".sm") && !strings.has_suffix(info.fullpath, ".smi") {
            continue
        }
        count += 1
        text, err := os.read_entire_file(info.fullpath, context.temp_allocator)
        if !testing.expect_value(t, err, nil) {
            continue
        }
        file := source.make_file(info.fullpath, string(text), context.temp_allocator)
        diags: diag.Diagnostics
        diag.init(&diags, context.temp_allocator)
        parse_file(file, &diags, context.temp_allocator)
        if diags.error_count > 0 {
            testing.fail_now(t, diag.to_string(&diags, context.temp_allocator))
        }
        free_all(context.temp_allocator)
    }
    testing.expect(t, count > 20, "seam-sketch files not found")
}
