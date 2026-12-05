// The LLVM target of the host: target initialization and target machines.
package llvm

import "core:fmt"
import "core:strings"
import "core:sync"

import "seam:compiler/llvmc"

@(private = "file")
targets_once: sync.Once

@(private = "file")
init_targets :: proc() {
    sync.once_do(&targets_once, proc() {
        llvmc.InitializeX86TargetInfo()
        llvmc.InitializeX86Target()
        llvmc.InitializeX86TargetMC()
        llvmc.InitializeX86AsmPrinter()
    })
}

// A target machine for the host. release selects the code generation level. pic makes position
// independent code (Linux executables are PIE). The caller disposes the machine.
create_target_machine :: proc(release, pic: bool, allocator := context.allocator) -> (tm: llvmc.TargetMachineRef, err_msg: string) {
    init_targets()
    triple := llvmc.GetDefaultTargetTriple()
    defer llvmc.DisposeMessage(triple)
    target: llvmc.TargetRef
    msg: cstring
    if llvmc.GetTargetFromTriple(triple, &target, &msg) {
        err_msg = fmt.aprintf("no LLVM target for '%s': %s", triple, msg, allocator = allocator)
        llvmc.DisposeMessage(msg)
        return nil, err_msg
    }
    level := release ? llvmc.CodeGenOptLevel.Default : .None
    reloc := pic ? llvmc.RelocMode.PIC : .Default
    tm = llvmc.CreateTargetMachine(target, triple, "x86-64", "", level, reloc, .Default)
    if tm == nil {
        return nil, strings.clone("cannot create the LLVM target machine", allocator)
    }
    return tm, ""
}

// True when executables of the host are position independent.
host_pie :: proc() -> bool {
    return ODIN_OS != .Windows
}
