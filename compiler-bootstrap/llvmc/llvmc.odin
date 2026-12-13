// Binding of the parts of the LLVM 23 C API that the LLVM backend uses.
// Windows links the import library of LLVM-C.dll (vendor/llvm), Linux and macOS the installed shared library.
package llvmc

when ODIN_OS == .Windows {
    foreign import lib "../../vendor/llvm/windows-amd64/LLVM-C.lib"
} else when ODIN_OS == .Darwin {
    foreign import lib "system:LLVM"
} else {
    foreign import lib "system:LLVM-23"
}

Bool :: b32

ContextRef            :: distinct rawptr
ModuleRef             :: distinct rawptr
TypeRef               :: distinct rawptr
ValueRef              :: distinct rawptr
BasicBlockRef         :: distinct rawptr
BuilderRef            :: distinct rawptr
MetadataRef           :: distinct rawptr
DIBuilderRef          :: distinct rawptr
AttributeRef          :: distinct rawptr
TargetRef             :: distinct rawptr
TargetMachineRef      :: distinct rawptr
TargetDataRef         :: distinct rawptr
PassBuilderOptionsRef :: distinct rawptr
ErrorRef              :: distinct rawptr

Opcode :: enum u32 {
    FNeg     = 66,
    Add      = 8,
    FAdd     = 9,
    Sub      = 10,
    FSub     = 11,
    Mul      = 12,
    FMul     = 13,
    UDiv     = 14,
    SDiv     = 15,
    FDiv     = 16,
    URem     = 17,
    SRem     = 18,
    Shl      = 20,
    LShr     = 21,
    AShr     = 22,
    And      = 23,
    Or       = 24,
    Xor      = 25,
    Trunc    = 30,
    ZExt     = 31,
    SExt     = 32,
    FPToUI   = 33,
    FPToSI   = 34,
    UIToFP   = 35,
    SIToFP   = 36,
    FPTrunc  = 37,
    FPExt    = 38,
    PtrToInt = 39,
    IntToPtr = 40,
    BitCast  = 41,
}

IntPredicate :: enum u32 {
    EQ = 32,
    NE,
    UGT,
    UGE,
    ULT,
    ULE,
    SGT,
    SGE,
    SLT,
    SLE,
}

RealPredicate :: enum u32 {
    False,
    OEQ,
    OGT,
    OGE,
    OLT,
    OLE,
    ONE,
    ORD,
    UNO,
    UEQ,
    UGT,
    UGE,
    ULT,
    ULE,
    UNE,
    True,
}

AtomicOrdering :: enum u32 {
    Not_Atomic              = 0,
    Unordered               = 1,
    Monotonic               = 2,
    Acquire                 = 4,
    Release                 = 5,
    Acquire_Release         = 6,
    Sequentially_Consistent = 7,
}

AtomicRMWBinOp :: enum u32 {
    Xchg,
    Add,
    Sub,
    And,
    Nand,
    Or,
    Xor,
    Max,
    Min,
    UMax,
    UMin,
    FAdd,
    FSub,
    FMax,
    FMin,
    UInc_Wrap,
    UDec_Wrap,
}

Linkage :: enum u32 {
    External = 0,
    Internal = 8,
    Private  = 9,
}

UnnamedAddr :: enum u32 {
    None,
    Local,
    Global,
}

DLLStorageClass :: enum u32 {
    Default = 0,
    Import  = 1,
    Export  = 2,
}

TailCallKind :: enum u32 {
    None      = 0,
    Tail      = 1,
    Must_Tail = 2,
    No_Tail   = 3,
}

ModuleFlagBehavior :: enum u32 {
    Error,
    Warning,
    Require,
    Override,
    Append,
    Append_Unique,
}

DWARFSourceLanguage :: enum u32 {
    C11 = 28,
}

DWARFEmissionKind :: enum u32 {
    None,
    Full,
    Line_Tables_Only,
}

DIFlags :: distinct u32

DI_FLAG_FWD_DECL :: DIFlags(1 << 2)

DwarfTypeEncoding :: enum u32 {
    Boolean  = 2,
    Float    = 4,
    Signed   = 5,
    Unsigned = 7,
}

DW_TAG_STRUCTURE_TYPE :: 0x13
DW_TAG_UNION_TYPE     :: 0x17
DW_OP_DEREF           :: 0x06
DW_OP_PLUS_UCONST     :: 0x23

CodeGenOptLevel :: enum u32 {
    None,
    Less,
    Default,
    Aggressive,
}

RelocMode :: enum u32 {
    Default,
    Static,
    PIC,
    Dynamic_No_PIC,
}

CodeModel :: enum u32 {
    Default,
    JIT_Default,
    Tiny,
    Small,
    Kernel,
    Medium,
    Large,
}

CodeGenFileType :: enum u32 {
    Assembly,
    Object,
}

VerifierFailureAction :: enum u32 {
    Abort_Process,
    Print_Message,
    Return_Status,
}

CallConv :: enum u32 {
    C    = 0,
    Cold = 9,
}

// The attribute index of the return value and of the function. Parameter i has index i + 1.
ATTRIBUTE_RETURN_INDEX   :: 0
ATTRIBUTE_FUNCTION_INDEX :: ~u32(0)

@(default_calling_convention = "c", link_prefix = "LLVM")
foreign lib {
    // Context and module.
    ContextCreate                 :: proc() -> ContextRef ---
    ContextDispose                :: proc(C: ContextRef) ---
    ContextSetDiscardValueNames   :: proc(C: ContextRef, Discard: Bool) ---
    ModuleCreateWithNameInContext :: proc(ModuleID: cstring, C: ContextRef) -> ModuleRef ---
    DisposeModule                 :: proc(M: ModuleRef) ---
    SetSourceFileName             :: proc(M: ModuleRef, Name: [^]u8, Len: uint) ---
    PrintModuleToString           :: proc(M: ModuleRef) -> cstring ---
    PrintModuleToFile             :: proc(M: ModuleRef, Filename: cstring, ErrorMessage: ^cstring) -> Bool ---
    DisposeMessage                :: proc(Message: cstring) ---
    VerifyModule                  :: proc(M: ModuleRef, Action: VerifierFailureAction, OutMessage: ^cstring) -> Bool ---
    AddModuleFlag                 :: proc(M: ModuleRef, Behavior: ModuleFlagBehavior, Key: [^]u8, KeyLen: uint, Val: MetadataRef) ---
    SetTarget                     :: proc(M: ModuleRef, Triple: cstring) ---
    SetModuleDataLayout           :: proc(M: ModuleRef, DL: TargetDataRef) ---

    // Attributes and metadata kinds.
    GetMDKindIDInContext        :: proc(C: ContextRef, Name: [^]u8, SLen: u32) -> u32 ---
    GetEnumAttributeKindForName :: proc(Name: [^]u8, SLen: uint) -> u32 ---
    CreateEnumAttribute         :: proc(C: ContextRef, KindID: u32, Val: u64) -> AttributeRef ---
    CreateTypeAttribute         :: proc(C: ContextRef, KindID: u32, type_ref: TypeRef) -> AttributeRef ---
    AddAttributeAtIndex         :: proc(F: ValueRef, Idx: u32, A: AttributeRef) ---
    AddCallSiteAttribute        :: proc(C: ValueRef, Idx: u32, A: AttributeRef) ---

    // Types.
    IntTypeInContext     :: proc(C: ContextRef, NumBits: u32) -> TypeRef ---
    FloatTypeInContext   :: proc(C: ContextRef) -> TypeRef ---
    DoubleTypeInContext  :: proc(C: ContextRef) -> TypeRef ---
    VoidTypeInContext    :: proc(C: ContextRef) -> TypeRef ---
    PointerTypeInContext :: proc(C: ContextRef, AddressSpace: u32) -> TypeRef ---
    ArrayType2           :: proc(ElementType: TypeRef, ElementCount: u64) -> TypeRef ---
    VectorType           :: proc(ElementType: TypeRef, ElementCount: u32) -> TypeRef ---
    StructTypeInContext  :: proc(C: ContextRef, ElementTypes: [^]TypeRef, ElementCount: u32, Packed: Bool) -> TypeRef ---
    StructCreateNamed    :: proc(C: ContextRef, Name: cstring) -> TypeRef ---
    StructSetBody        :: proc(StructTy: TypeRef, ElementTypes: [^]TypeRef, ElementCount: u32, Packed: Bool) ---
    FunctionType         :: proc(ReturnType: TypeRef, ParamTypes: [^]TypeRef, ParamCount: u32, IsVarArg: Bool) -> TypeRef ---
    TypeOf               :: proc(Val: ValueRef) -> TypeRef ---

    // Constants.
    ConstInt              :: proc(IntTy: TypeRef, N: u64, SignExtend: Bool) -> ValueRef ---
    ConstReal             :: proc(RealTy: TypeRef, N: f64) -> ValueRef ---
    ConstNull             :: proc(Ty: TypeRef) -> ValueRef ---
    GetPoison             :: proc(Ty: TypeRef) -> ValueRef ---
    ConstStringInContext2 :: proc(C: ContextRef, Str: [^]u8, Length: uint, DontNullTerminate: Bool) -> ValueRef ---
    ConstStructInContext  :: proc(C: ContextRef, ConstantVals: [^]ValueRef, Count: u32, Packed: Bool) -> ValueRef ---
    ConstNamedStruct      :: proc(StructTy: TypeRef, ConstantVals: [^]ValueRef, Count: u32) -> ValueRef ---
    ConstArray2           :: proc(ElementTy: TypeRef, ConstantVals: [^]ValueRef, Length: u64) -> ValueRef ---
    ConstGEP2             :: proc(Ty: TypeRef, ConstantVal: ValueRef, ConstantIndices: [^]ValueRef, NumIndices: u32) -> ValueRef ---
    ConstInBoundsGEP2     :: proc(Ty: TypeRef, ConstantVal: ValueRef, ConstantIndices: [^]ValueRef, NumIndices: u32) -> ValueRef ---
    ConstIntToPtr         :: proc(ConstantVal: ValueRef, ToType: TypeRef) -> ValueRef ---

    // Globals and functions.
    AddGlobal                 :: proc(M: ModuleRef, Ty: TypeRef, Name: cstring) -> ValueRef ---
    SetInitializer            :: proc(GlobalVar: ValueRef, ConstantVal: ValueRef) ---
    SetLinkage                :: proc(Global: ValueRef, Linkage: Linkage) ---
    SetGlobalConstant         :: proc(GlobalVar: ValueRef, IsConstant: Bool) ---
    SetUnnamedAddress         :: proc(Global: ValueRef, UnnamedAddr: UnnamedAddr) ---
    SetAlignment              :: proc(V: ValueRef, Bytes: u32) ---
    SetThreadLocal            :: proc(GlobalVar: ValueRef, IsThreadLocal: Bool) ---
    SetDLLStorageClass        :: proc(Global: ValueRef, Class: DLLStorageClass) ---
    AddFunction               :: proc(M: ModuleRef, Name: cstring, FunctionTy: TypeRef) -> ValueRef ---
    SetFunctionCallConv       :: proc(Fn: ValueRef, CC: CallConv) ---
    GetParam                  :: proc(Fn: ValueRef, Index: u32) -> ValueRef ---
    AppendBasicBlockInContext :: proc(C: ContextRef, Fn: ValueRef, Name: cstring) -> BasicBlockRef ---
    MoveBasicBlockAfter       :: proc(BB: BasicBlockRef, MovePos: BasicBlockRef) ---
    SetSubprogram             :: proc(Func: ValueRef, SP: MetadataRef) ---
    SetValueName2             :: proc(Val: ValueRef, Name: [^]u8, NameLen: uint) ---

    // Instruction builder.
    CreateBuilderInContext   :: proc(C: ContextRef) -> BuilderRef ---
    DisposeBuilder           :: proc(Builder: BuilderRef) ---
    PositionBuilderAtEnd     :: proc(Builder: BuilderRef, Block: BasicBlockRef) ---
    PositionBuilderBefore    :: proc(Builder: BuilderRef, Instr: ValueRef) ---
    GetInsertBlock           :: proc(Builder: BuilderRef) -> BasicBlockRef ---
    SetCurrentDebugLocation2 :: proc(Builder: BuilderRef, Loc: MetadataRef) ---
    BuildRetVoid             :: proc(B: BuilderRef) -> ValueRef ---
    BuildRet                 :: proc(B: BuilderRef, V: ValueRef) -> ValueRef ---
    BuildBr                  :: proc(B: BuilderRef, Dest: BasicBlockRef) -> ValueRef ---
    BuildCondBr              :: proc(B: BuilderRef, If: ValueRef, Then: BasicBlockRef, Else: BasicBlockRef) -> ValueRef ---
    BuildUnreachable         :: proc(B: BuilderRef) -> ValueRef ---
    BuildBinOp               :: proc(B: BuilderRef, Op: Opcode, LHS: ValueRef, RHS: ValueRef, Name: cstring) -> ValueRef ---
    BuildFNeg                :: proc(B: BuilderRef, V: ValueRef, Name: cstring) -> ValueRef ---
    BuildCast                :: proc(B: BuilderRef, Op: Opcode, Val: ValueRef, DestTy: TypeRef, Name: cstring) -> ValueRef ---
    BuildICmp                :: proc(B: BuilderRef, Op: IntPredicate, LHS: ValueRef, RHS: ValueRef, Name: cstring) -> ValueRef ---
    BuildFCmp                :: proc(B: BuilderRef, Op: RealPredicate, LHS: ValueRef, RHS: ValueRef, Name: cstring) -> ValueRef ---
    BuildSelect              :: proc(B: BuilderRef, If: ValueRef, Then: ValueRef, Else: ValueRef, Name: cstring) -> ValueRef ---
    BuildAlloca              :: proc(B: BuilderRef, Ty: TypeRef, Name: cstring) -> ValueRef ---
    BuildLoad2               :: proc(B: BuilderRef, Ty: TypeRef, PointerVal: ValueRef, Name: cstring) -> ValueRef ---
    BuildStore               :: proc(B: BuilderRef, Val: ValueRef, Ptr: ValueRef) -> ValueRef ---
    BuildGEP2                :: proc(B: BuilderRef, Ty: TypeRef, Pointer: ValueRef, Indices: [^]ValueRef, NumIndices: u32, Name: cstring) -> ValueRef ---
    BuildStructGEP2          :: proc(B: BuilderRef, Ty: TypeRef, Pointer: ValueRef, Idx: u32, Name: cstring) -> ValueRef ---
    BuildExtractValue        :: proc(B: BuilderRef, AggVal: ValueRef, Index: u32, Name: cstring) -> ValueRef ---
    BuildInsertValue         :: proc(B: BuilderRef, AggVal: ValueRef, EltVal: ValueRef, Index: u32, Name: cstring) -> ValueRef ---
    BuildCall2               :: proc(B: BuilderRef, Ty: TypeRef, Fn: ValueRef, Args: [^]ValueRef, NumArgs: u32, Name: cstring) -> ValueRef ---
    GetInlineAsm             :: proc(Ty: TypeRef, AsmString: [^]u8, AsmStringSize: uint, Constraints: [^]u8, ConstraintsSize: uint, HasSideEffects: Bool, IsAlignStack: Bool, Dialect: u32, CanThrow: Bool) -> ValueRef ---
    BuildMemCpy              :: proc(B: BuilderRef, Dst: ValueRef, DstAlign: u32, Src: ValueRef, SrcAlign: u32, Size: ValueRef) -> ValueRef ---
    BuildMemSet              :: proc(B: BuilderRef, Ptr: ValueRef, Val: ValueRef, Len: ValueRef, Align: u32) -> ValueRef ---
    BuildAtomicRMW           :: proc(B: BuilderRef, op: AtomicRMWBinOp, PTR: ValueRef, Val: ValueRef, ordering: AtomicOrdering, singleThread: Bool) -> ValueRef ---
    BuildAtomicCmpXchg       :: proc(B: BuilderRef, Ptr: ValueRef, Cmp: ValueRef, New: ValueRef, SuccessOrdering: AtomicOrdering, FailureOrdering: AtomicOrdering, SingleThread: Bool) -> ValueRef ---
    BuildFence               :: proc(B: BuilderRef, ordering: AtomicOrdering, singleThread: Bool, Name: cstring) -> ValueRef ---
    SetOrdering              :: proc(MemoryAccessInst: ValueRef, Ordering: AtomicOrdering) ---
    SetWeak                  :: proc(CmpXchgInst: ValueRef, IsWeak: Bool) ---
    SetInstructionCallConv   :: proc(Instr: ValueRef, CC: CallConv) ---
    SetTailCallKind          :: proc(CallInst: ValueRef, kind: TailCallKind) ---
    SetMetadata              :: proc(Val: ValueRef, KindID: u32, Node: ValueRef) ---

    // Metadata.
    MDStringInContext2 :: proc(C: ContextRef, Str: [^]u8, SLen: uint) -> MetadataRef ---
    MDNodeInContext2   :: proc(C: ContextRef, MDs: [^]MetadataRef, Count: uint) -> MetadataRef ---
    ValueAsMetadata    :: proc(Val: ValueRef) -> MetadataRef ---
    MetadataAsValue    :: proc(C: ContextRef, MD: MetadataRef) -> ValueRef ---

    // Debug information.
    CreateDIBuilder               :: proc(M: ModuleRef) -> DIBuilderRef ---
    DisposeDIBuilder              :: proc(Builder: DIBuilderRef) ---
    DIBuilderFinalize             :: proc(Builder: DIBuilderRef) ---
    DIBuilderCreateFile           :: proc(Builder: DIBuilderRef, Filename: [^]u8, FilenameLen: uint, Directory: [^]u8, DirectoryLen: uint) -> MetadataRef ---
    DIBuilderCreateCompileUnit    :: proc(Builder: DIBuilderRef, Lang: DWARFSourceLanguage, FileRef: MetadataRef, Producer: [^]u8, ProducerLen: uint, isOptimized: Bool, Flags: [^]u8, FlagsLen: uint, RuntimeVer: u32, SplitName: [^]u8, SplitNameLen: uint, Kind: DWARFEmissionKind, DWOId: u32, SplitDebugInlining: Bool, DebugInfoForProfiling: Bool, SysRoot: [^]u8, SysRootLen: uint, SDK: [^]u8, SDKLen: uint) -> MetadataRef ---
    DIBuilderCreateSubroutineType :: proc(Builder: DIBuilderRef, File: MetadataRef, ParameterTypes: [^]MetadataRef, NumParameterTypes: u32, Flags: DIFlags) -> MetadataRef ---
    DIBuilderCreateFunction       :: proc(Builder: DIBuilderRef, Scope: MetadataRef, Name: [^]u8, NameLen: uint, LinkageName: [^]u8, LinkageNameLen: uint, File: MetadataRef, LineNo: u32, Ty: MetadataRef, IsLocalToUnit: Bool, IsDefinition: Bool, ScopeLine: u32, Flags: DIFlags, IsOptimized: Bool) -> MetadataRef ---
    DIBuilderCreateDebugLocation  :: proc(Ctx: ContextRef, Line: u32, Column: u32, Scope: MetadataRef, InlinedAt: MetadataRef) -> MetadataRef ---

    DIBuilderCreateBasicType                :: proc(Builder: DIBuilderRef, Name: [^]u8, NameLen: uint, SizeInBits: u64, Encoding: DwarfTypeEncoding, Flags: DIFlags) -> MetadataRef ---
    DIBuilderCreatePointerType              :: proc(Builder: DIBuilderRef, PointeeTy: MetadataRef, SizeInBits: u64, AlignInBits: u32, AddressSpace: u32, Name: [^]u8, NameLen: uint) -> MetadataRef ---
    DIBuilderCreateStructType               :: proc(Builder: DIBuilderRef, Scope: MetadataRef, Name: [^]u8, NameLen: uint, File: MetadataRef, LineNumber: u32, SizeInBits: u64, AlignInBits: u32, Flags: DIFlags, DerivedFrom: MetadataRef, Elements: [^]MetadataRef, NumElements: u32, RunTimeLang: u32, VTableHolder: MetadataRef, UniqueId: [^]u8, UniqueIdLen: uint) -> MetadataRef ---
    DIBuilderCreateUnionType                :: proc(Builder: DIBuilderRef, Scope: MetadataRef, Name: [^]u8, NameLen: uint, File: MetadataRef, LineNumber: u32, SizeInBits: u64, AlignInBits: u32, Flags: DIFlags, Elements: [^]MetadataRef, NumElements: u32, RunTimeLang: u32, UniqueId: [^]u8, UniqueIdLen: uint) -> MetadataRef ---
    DIBuilderCreateMemberType               :: proc(Builder: DIBuilderRef, Scope: MetadataRef, Name: [^]u8, NameLen: uint, File: MetadataRef, LineNo: u32, SizeInBits: u64, AlignInBits: u32, OffsetInBits: u64, Flags: DIFlags, Ty: MetadataRef) -> MetadataRef ---
    DIBuilderCreateBitFieldMemberType       :: proc(Builder: DIBuilderRef, Scope: MetadataRef, Name: [^]u8, NameLen: uint, File: MetadataRef, LineNumber: u32, SizeInBits: u64, OffsetInBits: u64, StorageOffsetInBits: u64, Flags: DIFlags, Type: MetadataRef) -> MetadataRef ---
    DIBuilderCreateEnumerationType          :: proc(Builder: DIBuilderRef, Scope: MetadataRef, Name: [^]u8, NameLen: uint, File: MetadataRef, LineNumber: u32, SizeInBits: u64, AlignInBits: u32, Elements: [^]MetadataRef, NumElements: u32, ClassTy: MetadataRef) -> MetadataRef ---
    DIBuilderCreateEnumerator               :: proc(Builder: DIBuilderRef, Name: [^]u8, NameLen: uint, Value: i64, IsUnsigned: Bool) -> MetadataRef ---
    DIBuilderCreateArrayType                :: proc(Builder: DIBuilderRef, Size: u64, AlignInBits: u32, Ty: MetadataRef, Subscripts: [^]MetadataRef, NumSubscripts: u32) -> MetadataRef ---
    DIBuilderGetOrCreateSubrange            :: proc(Builder: DIBuilderRef, LowerBound: i64, Count: i64) -> MetadataRef ---
    DIBuilderCreateTypedef                  :: proc(Builder: DIBuilderRef, Type: MetadataRef, Name: [^]u8, NameLen: uint, File: MetadataRef, LineNo: u32, Scope: MetadataRef, AlignInBits: u32) -> MetadataRef ---
    DIBuilderCreateReplaceableCompositeType :: proc(Builder: DIBuilderRef, Tag: u32, Name: [^]u8, NameLen: uint, Scope: MetadataRef, File: MetadataRef, Line: u32, RuntimeLang: u32, SizeInBits: u64, AlignInBits: u32, Flags: DIFlags, UniqueIdentifier: [^]u8, UniqueIdentifierLen: uint) -> MetadataRef ---
    MetadataReplaceAllUsesWith              :: proc(TempTargetMetadata: MetadataRef, Replacement: MetadataRef) ---
    DIBuilderCreateLexicalBlock             :: proc(Builder: DIBuilderRef, Scope: MetadataRef, File: MetadataRef, Line: u32, Column: u32) -> MetadataRef ---
    DIBuilderCreateAutoVariable             :: proc(Builder: DIBuilderRef, Scope: MetadataRef, Name: [^]u8, NameLen: uint, File: MetadataRef, LineNo: u32, Ty: MetadataRef, AlwaysPreserve: Bool, Flags: DIFlags, AlignInBits: u32) -> MetadataRef ---
    DIBuilderCreateParameterVariable        :: proc(Builder: DIBuilderRef, Scope: MetadataRef, Name: [^]u8, NameLen: uint, ArgNo: u32, File: MetadataRef, LineNo: u32, Ty: MetadataRef, AlwaysPreserve: Bool, Flags: DIFlags) -> MetadataRef ---
    DIBuilderCreateExpression               :: proc(Builder: DIBuilderRef, Addr: [^]u64, Length: uint) -> MetadataRef ---
    DIBuilderInsertDeclareRecordBefore      :: proc(Builder: DIBuilderRef, Storage: ValueRef, VarInfo: MetadataRef, Expr: MetadataRef, DebugLoc: MetadataRef, Instr: ValueRef) -> rawptr ---
    DIBuilderCreateGlobalVariableExpression :: proc(Builder: DIBuilderRef, Scope: MetadataRef, Name: [^]u8, NameLen: uint, Linkage: [^]u8, LinkLen: uint, File: MetadataRef, LineNo: u32, Ty: MetadataRef, LocalToUnit: Bool, Expr: MetadataRef, Decl: MetadataRef, AlignInBits: u32) -> MetadataRef ---
    GlobalSetMetadata                       :: proc(Global: ValueRef, Kind: u32, MD: MetadataRef) ---

    // Targets.
    InitializeX86TargetInfo :: proc() ---
    InitializeX86Target     :: proc() ---
    InitializeX86TargetMC   :: proc() ---
    InitializeX86AsmPrinter :: proc() ---
    InitializeX86AsmParser  :: proc() ---
    GetDefaultTargetTriple  :: proc() -> cstring ---
    GetTargetFromTriple     :: proc(Triple: cstring, T: ^TargetRef, ErrorMessage: ^cstring) -> Bool ---
    CreateTargetMachine     :: proc(T: TargetRef, Triple: cstring, CPU: cstring, Features: cstring, Level: CodeGenOptLevel, Reloc: RelocMode, CodeModel: CodeModel) -> TargetMachineRef ---
    DisposeTargetMachine    :: proc(T: TargetMachineRef) ---
    GetTargetMachineTriple  :: proc(T: TargetMachineRef) -> cstring ---
    CreateTargetDataLayout  :: proc(T: TargetMachineRef) -> TargetDataRef ---
    DisposeTargetData       :: proc(TD: TargetDataRef) ---
    TargetMachineEmitToFile :: proc(T: TargetMachineRef, M: ModuleRef, Filename: cstring, codegen: CodeGenFileType, ErrorMessage: ^cstring) -> Bool ---

    // Optimization passes.
    CreatePassBuilderOptions  :: proc() -> PassBuilderOptionsRef ---
    DisposePassBuilderOptions :: proc(Options: PassBuilderOptionsRef) ---
    RunPasses                 :: proc(M: ModuleRef, Passes: cstring, TM: TargetMachineRef, Options: PassBuilderOptionsRef) -> ErrorRef ---
    GetErrorMessage           :: proc(Err: ErrorRef) -> cstring ---
    DisposeErrorMessage       :: proc(ErrMsg: cstring) ---
}
