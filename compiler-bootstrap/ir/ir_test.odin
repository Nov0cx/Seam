package ir

import "core:strings"
import "core:testing"

import "seam:compiler-bootstrap/types"

// sum :: (n: s64) -> s64 { r: s64; for i: 0..<n  r += i; return r; }
@(test)
print_loop :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    table: types.Table
    types.init(&table)
    s64 := types.t_s64
    m: Module

    p, _  := make_proc(&m, "sum", types.proc_type(&table, {s64}, {s64}))
    n     := add_slot(p, s64, "n")
    r     := add_slot(p, s64, "r")
    i     := add_slot(p, s64, "i")
    entry := Block_Id(0)
    cond, body, done := add_block(p), add_block(p), add_block(p)

    emit(p, entry, {op = .Store, type = s64, args = {n, param(0)}})
    emit(p, entry, {op = .Store, type = s64, args = {r, Const_Int{0}}})
    emit(p, entry, {op = .Store, type = s64, args = {i, Const_Int{0}}})
    emit(p, entry, {op = .Br, then_block = cond})

    iv := emit(p, cond, {op = .Load, type = s64, args = {i}})
    nv := emit(p, cond, {op = .Load, type = s64, args = {n}})
    lt := emit(p, cond, {op = .Cmp, cmp = .Lt_S, type = s64, args = {iv, nv}})
    emit(p, cond, {op = .Br_If, args = {lt}, then_block = body, else_block = done})

    rv  := emit(p, body, {op = .Load, type = s64, args = {r}})
    iv2 := emit(p, body, {op = .Load, type = s64, args = {i}})
    sum := emit(p, body, {op = .Add, type = s64, args = {rv, iv2}})
    emit(p, body, {op = .Store, type = s64, args = {r, sum}})
    next := emit(p, body, {op = .Add, type = s64, args = {iv2, Const_Int{1}}})
    emit(p, body, {op = .Store, type = s64, args = {i, next}})
    emit(p, body, {op = .Br, then_block = cond})

    result := emit(p, done, {op = .Load, type = s64, args = {r}})
    emit(p, done, {op = .Ret, args = {result}})

    expected := `proc sum(r0: s64) -> s64
    slot s0: s64 ; n
    slot s1: s64 ; r
    slot s2: s64 ; i
b0:
    store s64 s0, r0
    store s64 s1, 0
    store s64 s2, 0
    br b1
b1:
    r1 = load s64 s2
    r2 = load s64 s0
    r3 = cmp lt_s s64 r1, r2
    br_if r3, b2, b3
b2:
    r4 = load s64 s1
    r5 = load s64 s2
    r6 = add s64 r4, r5
    store s64 s1, r6
    r7 = add s64 r5, 1
    store s64 s2, r7
    br b1
b3:
    r8 = load s64 s1
    ret r8
`
    if err, ok := verify(&m); !ok {
        testing.fail_now(t, err)
    }
    testing.expect_value(t, to_string(&m), expected)
    testing.expect_value(t, p.reg_types[lt], types.t_bool)
}

@(private = "file")
expect_verify_error :: proc(t: ^testing.T, m: ^Module, substr: string, loc := #caller_location) {
    err, ok := verify(m)
    if ok {
        testing.fail_now(t, "expected IR verification to fail, but it succeeded", loc)
    }
    if !strings.contains(err, substr) {
        testing.expectf(t, false, "expected error containing %q, got:\n%s", substr, err, loc = loc)
    }
}

@(test)
verify_terminators :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    table: types.Table
    types.init(&table)
    void_fn := types.proc_type(&table, nil, nil)

    // Missing terminator.
    {
        m: Module
        p, _ := make_proc(&m, "no_term", void_fn)
        s    := add_slot(p, types.t_s64, "x")
        emit(p, 0, {op = .Store, type = types.t_s64, args = {s, Const_Int{1}}})
        expect_verify_error(t, &m, "does not end with a terminator")
    }

    // Empty block.
    {
        m: Module
        make_proc(&m, "empty", void_fn)
        expect_verify_error(t, &m, "empty block")
    }

    // Instruction after a terminator.
    {
        m: Module
        p, _ := make_proc(&m, "after_term", void_fn)
        emit(p, 0, {op = .Ret})
        emit(p, 0, {op = .Ret})
        expect_verify_error(t, &m, "instruction after terminator")
    }

    // Branch target out of range.
    {
        m: Module
        p, _ := make_proc(&m, "bad_target", void_fn)
        emit(p, 0, {op = .Br, then_block = 5})
        expect_verify_error(t, &m, "out of range")
    }
}

@(test)
verify_registers_and_dominance :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    table: types.Table
    types.init(&table)
    s64 := types.t_s64

    // Register written twice.
    {
        m: Module
        p, _ := make_proc(&m, "dup_reg", types.proc_type(&table, {s64}, {s64}))
        r    := emit(p, 0, {op = .Add, type = s64, args = {param(0), Const_Int{1}}})
        append(&p.blocks[0].instrs, Instr{op = .Add, dst = r, type = s64, args = {param(0), Const_Int{2}}})
        emit(p, 0, {op = .Ret, args = {r}})
        expect_verify_error(t, &m, "written more than once")
    }

    // Register used before written in the same block.
    {
        m: Module
        p, _ := make_proc(&m, "use_before_def", types.proc_type(&table, {s64}, {s64}))
        r1   := Reg(1)
        append(&p.reg_types, s64)
        append(&p.reg_types, s64)
        append(&p.blocks[0].instrs, Instr{op = .Add, dst = Reg(2), type = s64, args = {r1, Const_Int{1}}})
        append(&p.blocks[0].instrs, Instr{op = .Add, dst = r1, type = s64, args = {param(0), Const_Int{2}}})
        emit(p, 0, {op = .Ret, args = {Reg(2)}})
        expect_verify_error(t, &m, "used before it is written")
    }

    // Register defined in one branch and used in merge block (not dominated).
    {
        m: Module
        p, _ := make_proc(&m, "no_dom_merge", types.proc_type(&table, {types.t_bool, s64}, {s64}))
        then_b, else_b, done := add_block(p), add_block(p), add_block(p)
        emit(p, 0, {op = .Br_If, args = {param(0)}, then_block = then_b, else_block = else_b})
        r := emit(p, then_b, {op = .Add, type = s64, args = {param(1), Const_Int{1}}})
        emit(p, then_b, {op = .Br, then_block = done})
        emit(p, else_b, {op = .Br, then_block = done})
        emit(p, done, {op = .Ret, args = {r}})
        expect_verify_error(t, &m, "does not dominate")
    }

    // Register defined in loop body and used in loop header (not dominated).
    {
        m: Module
        p, _ := make_proc(&m, "no_dom_loop", types.proc_type(&table, {types.t_bool, s64}, {s64}))
        header, body, exit := add_block(p), add_block(p), add_block(p)
        emit(p, 0, {op = .Br, then_block = header})
        body_r := Reg(len(p.reg_types))
        append(&p.reg_types, s64)
        use_r := emit(p, header, {op = .Add, type = s64, args = {body_r, Const_Int{1}}})
        emit(p, header, {op = .Br_If, args = {param(0)}, then_block = body, else_block = exit})
        append(&p.blocks[body].instrs, Instr{op = .Add, dst = body_r, type = s64, args = {param(1), Const_Int{2}}})
        emit(p, body, {op = .Br, then_block = header})
        emit(p, exit, {op = .Ret, args = {use_r}})
        expect_verify_error(t, &m, "does not dominate")
    }

    // Unreachable block jumping to reachable merge block must not break dominance.
    {
        m: Module
        p, _ := make_proc(&m, "unreachable_pred", types.proc_type(&table, {s64}, {s64}))
        live, dead, merge := add_block(p), add_block(p), add_block(p)
        emit(p, 0, {op = .Br, then_block = live})
        r := emit(p, live, {op = .Add, type = s64, args = {param(0), Const_Int{1}}})
        emit(p, live, {op = .Br, then_block = merge})
        emit(p, dead, {op = .Br, then_block = merge})
        emit(p, merge, {op = .Ret, args = {r}})
        if err, ok := verify(&m); !ok {
            testing.fail_now(t, err)
        }
    }
}

@(test)
verify_types :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    table: types.Table
    types.init(&table)
    s32, s64, u32 := types.t_s32, types.t_s64, types.t_u32

    // Store type disagrees with slot type.
    {
        m: Module
        p, _ := make_proc(&m, "bad_store_slot", types.proc_type(&table, {s32}, nil))
        s    := add_slot(p, s64, "x")
        emit(p, 0, {op = .Store, type = s32, args = {s, param(0)}})
        emit(p, 0, {op = .Ret})
        expect_verify_error(t, &m, "store type s32 does not match address type s64")
    }

    // Load type disagrees with slot type.
    {
        m: Module
        p, _ := make_proc(&m, "bad_load_slot", types.proc_type(&table, nil, {s32}))
        s    := add_slot(p, s64, "x")
        r    := emit(p, 0, {op = .Load, type = s32, args = {s}})
        emit(p, 0, {op = .Ret, args = {r}})
        expect_verify_error(t, &m, "load type s32 does not match address type s64")
    }

    // Store value type disagrees with store instruction type.
    {
        m: Module
        p, _ := make_proc(&m, "bad_store_val", types.proc_type(&table, {s32}, nil))
        s    := add_slot(p, s64, "x")
        emit(p, 0, {op = .Store, type = s64, args = {s, param(0)}})
        emit(p, 0, {op = .Ret})
        expect_verify_error(t, &m, "store value type does not match s64")
    }

    // Operand type disagrees with arithmetic instruction type.
    {
        m: Module
        p, _ := make_proc(&m, "bad_add", types.proc_type(&table, {s32, s64}, {s64}))
        r    := emit(p, 0, {op = .Add, type = s64, args = {param(0), param(1)}})
        emit(p, 0, {op = .Ret, args = {r}})
        expect_verify_error(t, &m, "add operand type does not match s64")
    }

    // Signed op on unsigned type.
    {
        m: Module
        p, _ := make_proc(&m, "bad_div_s", types.proc_type(&table, {u32, u32}, {u32}))
        r    := emit(p, 0, {op = .Div_S, type = u32, args = {param(0), param(1)}})
        emit(p, 0, {op = .Ret, args = {r}})
        expect_verify_error(t, &m, "div_s does not accept type u32")
    }

    // Non-bool condition in br_if.
    {
        m: Module
        p, _ := make_proc(&m, "bad_br_if", types.proc_type(&table, {s32}, nil))
        b1   := add_block(p)
        emit(p, 0, {op = .Br_If, args = {param(0)}, then_block = b1, else_block = b1})
        emit(p, b1, {op = .Ret})
        expect_verify_error(t, &m, "br_if condition must be bool")
    }

    // Call argument type mismatch.
    {
        m: Module
        _, callee := make_proc(&m, "callee", types.proc_type(&table, {s64}, nil))
        emit(m.procs[callee], 0, {op = .Ret})
        p, _ := make_proc(&m, "caller", types.proc_type(&table, {s32}, nil))
        emit(p, 0, {op = .Call, args = {callee, param(0)}})
        emit(p, 0, {op = .Ret})
        expect_verify_error(t, &m, "call argument 0 does not match s64")
    }

    // Context argument: missing, of the wrong type, and passed to a #c_call procedure.
    {
        ctx_t := types.new_struct(&table, "Context")
        types.set_fields(ctx_t, {{name = "thread_index", type = u32}})
        ctx_ptr := types.pointer_to(&table, ctx_t)

        m: Module
        m.context_ptr = ctx_ptr
        _, callee := make_proc(&m, "callee", types.proc_type(&table, nil, nil))
        emit(m.procs[callee], 0, {op = .Ret})
        p, _ := make_proc(&m, "caller", types.proc_type(&table, nil, nil))
        emit(p, 0, {op = .Call, args = {callee}})
        emit(p, 0, {op = .Ret})
        expect_verify_error(t, &m, "call has 0 arguments, expected 1")

        m2: Module
        m2.context_ptr = ctx_ptr
        _, callee2 := make_proc(&m2, "callee", types.proc_type(&table, nil, nil))
        emit(m2.procs[callee2], 0, {op = .Ret})
        p2, _ := make_proc(&m2, "caller", types.proc_type(&table, {s64}, nil))
        emit(p2, 0, {op = .Call, args = {callee2, param(0)}})
        emit(p2, 0, {op = .Ret})
        expect_verify_error(t, &m2, "call context argument must have type *Context")

        m3: Module
        m3.context_ptr = ctx_ptr
        _, c_callee := make_proc(&m3, "c_callee", types.proc_type(&table, nil, nil, c_call = true))
        emit(m3.procs[c_callee], 0, {op = .Ret})
        p3, _ := make_proc(&m3, "caller", types.proc_type(&table, nil, nil))
        emit(p3, 0, {op = .Call, args = {c_callee, context_param(p3)}})
        emit(p3, 0, {op = .Ret})
        expect_verify_error(t, &m3, "call has 1 arguments, expected 0")
    }

    // Return value type mismatch.
    {
        m: Module
        p, _ := make_proc(&m, "bad_ret", types.proc_type(&table, {s32}, {s64}))
        emit(p, 0, {op = .Ret, args = {param(0)}})
        expect_verify_error(t, &m, "ret value 0 does not match s64")
    }
}

@(test)
verify_and_print_data_globals :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    table: types.Table
    types.init(&table)
    s64  := types.t_s64
    pair := types.new_struct(&table, "Pair")
    types.set_fields(pair, {{name = "p", type = types.pointer_to(&table, s64)}, {name = "n", type = s64}})
    arr := types.array_of(&table, s64, 2)

    make_module :: proc(pair, arr: ^types.Type, data: ^Const_Data) -> ^Module {
        m := new(Module)
        append(&m.globals, Global_Info{name = "target", type = arr})
        append(&m.globals, Global_Info{name = "d", type = pair, data = data})
        return m
    }

    // The pointer goes to the second element of 'target'.
    bytes := make([]byte, 16)
    bytes[8] = 3
    ok_data := Const_Data{bytes = bytes, relocs = {{offset = 0, target = Global(0), addend = 8}}}
    m       := make_module(pair, arr, &ok_data)
    if err, ok := verify(m); !ok {
        testing.fail_now(t, err)
    }
    testing.expect(t, strings.contains(to_string(m), `global g1 d: Pair = data x"00000000000000000300000000000000" [0: g0+8]`))

    short := Const_Data{bytes = make([]byte, 8)}
    expect_verify_error(t, make_module(pair, arr, &short), "data has 8 bytes, expected 16")

    unaligned := Const_Data{bytes = bytes, relocs = {{offset = 4, target = Global(0)}}}
    expect_verify_error(t, make_module(pair, arr, &unaligned), "relocation 0 at offset 4 is not aligned")

    outside := Const_Data{bytes = bytes, relocs = {{offset = 0, target = Global(0), addend = 24}}}
    expect_verify_error(t, make_module(pair, arr, &outside), "addend 24 is outside g0")

    bad_target := Const_Data{bytes = bytes, relocs = {{offset = 0, target = Const_Int{1}}}}
    expect_verify_error(t, make_module(pair, arr, &bad_target), "target must be a global or a procedure")
}

@(test)
verify_atomics :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    table: types.Table
    types.init(&table)
    void_fn := types.proc_type(&table, nil, nil)
    pair    := types.tuple(&table, {types.t_u32, types.t_bool})

    // Valid instructions print with their operation and orders.
    {
        m: Module
        p, _ := make_proc(&m, "ok", void_fn)
        s    := add_slot(p, types.t_u32, "x")
        emit(p, 0, {op = .Atomic_RMW, type = types.t_u32, order = .Relaxed, index = int(Atomic_Op.Max), args = {s, Const_Int{2}}})
        emit(p, 0, {op = .Atomic_Cmpxchg, type = pair, order = .Acq_Rel, index = int(Memory_Order.Acquire) | CMPXCHG_WEAK, args = {s, Const_Int{1}, Const_Int{3}}})
        emit(p, 0, {op = .Fence, order = .Seq_Cst, index = 1})
        emit(p, 0, {op = .Ret})
        if err, ok := verify(&m); !ok {
            testing.fail_now(t, err)
        }
        text := to_string(&m)
        testing.expect(t, strings.contains(text, "r0 = atomic_rmw max relaxed u32 s0, 2"), text)
        testing.expect(t, strings.contains(text, "r1 = atomic_cmpxchg weak acq_rel acquire (u32, bool) s0, 1, 3"), text)
        testing.expect(t, strings.contains(text, "fence single_thread seq_cst"), text)
    }

    // A load cannot release.
    {
        m: Module
        p, _ := make_proc(&m, "load_release", void_fn)
        s    := add_slot(p, types.t_u32, "x")
        emit(p, 0, {op = .Atomic_Load, type = types.t_u32, order = .Release, args = {s}})
        emit(p, 0, {op = .Ret})
        expect_verify_error(t, &m, "cannot have order release")
    }

    // Bitwise operations need integers.
    {
        m: Module
        p, _ := make_proc(&m, "and_float", void_fn)
        s    := add_slot(p, types.t_f32, "f")
        emit(p, 0, {op = .Atomic_RMW, type = types.t_f32, index = int(Atomic_Op.And), args = {s, Const_Float{1}}})
        emit(p, 0, {op = .Ret})
        expect_verify_error(t, &m, "and does not accept type f32")
    }

    // The type must match the address.
    {
        m: Module
        p, _ := make_proc(&m, "mismatch", void_fn)
        s    := add_slot(p, types.t_u64, "x")
        emit(p, 0, {op = .Atomic_Cmpxchg, type = pair, args = {s, Const_Int{1}, Const_Int{3}}})
        emit(p, 0, {op = .Ret})
        expect_verify_error(t, &m, "does not match address type u64")
    }
}

@(test)
verify_debug_info :: proc(t: ^testing.T) {
    context.allocator = context.temp_allocator
    defer free_all(context.temp_allocator)

    table: types.Table
    types.init(&table)
    void_fn := types.proc_type(&table, nil, nil)
    one_arg := types.proc_type(&table, {types.t_s64}, nil)

    // Slot arg index in an inline scope is checked against the inline callee's parameter count.
    {
        m: Module
        p, _ := make_proc(&m, "caller", void_fn)
        inl  := add_inline_scope(p, 0, {}, Inline_Info{name = "callee", type = one_arg})
        s    := add_slot(p, types.t_s64, "x")
        p.slots[s].is_var = true
        p.slots[s].scope = inl
        p.slots[s].arg = 1
        emit(p, 0, {op = .Ret})
        if err, ok := verify(&m); !ok {
            testing.fail_now(t, err)
        }
        p.slots[s].arg = 2
        expect_verify_error(t, &m, "invalid scope or parameter number")
    }

    // Invalid Debug_Var base.
    {
        m: Module
        p, _ := make_proc(&m, "bad_dv", void_fn)
        append(&p.debug_vars, Debug_Var{info = {type = types.t_s64, name = "x", is_var = true}, base = Const_Int{0}})
        emit(p, 0, {op = .Ret})
        expect_verify_error(t, &m, "has invalid base")
    }

    // Out-of-range inline callee reference.
    {
        m: Module
        p, _ := make_proc(&m, "bad_inl", void_fn)
        add_inline_scope(p, 0, {}, Inline_Info{callee = Proc_Ref(9), has_callee = true, type = void_fn})
        emit(p, 0, {op = .Ret})
        expect_verify_error(t, &m, "invalid callee 9")
    }
}
