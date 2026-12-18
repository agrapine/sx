const std = @import("std");
const types = @import("types.zig");
const intrinsics = @import("intrinsics.zig");
const cpu_features = @import("../cpu_features.zig");
const TypeId = types.TypeId;
const StringId = types.StringId;

// ── Handles ─────────────────────────────────────────────────────────────

/// Reference to an SSA value (instruction result).
pub const Ref = enum(u32) {
    /// Sentinel for "no value" / unused operand.
    none = std.math.maxInt(u32),
    /// What an instruction emitted where no control reaches yields: it reads
    /// as a `poison` with no type, so what consumes it checks nothing of it.
    dead = std.math.maxInt(u32) - 1,
    _,

    pub fn index(self: Ref) u32 {
        return @intFromEnum(self);
    }

    pub fn fromIndex(i: u32) Ref {
        return @enumFromInt(i);
    }

    pub fn isNone(self: Ref) bool {
        return self == .none;
    }
};

pub const BlockId = enum(u32) {
    _,

    pub fn index(self: BlockId) u32 {
        return @intFromEnum(self);
    }

    pub fn fromIndex(i: u32) BlockId {
        return @enumFromInt(i);
    }
};

pub const FuncId = enum(u32) {
    _,

    pub fn index(self: FuncId) u32 {
        return @intFromEnum(self);
    }

    pub fn fromIndex(i: u32) FuncId {
        return @enumFromInt(i);
    }
};

pub const GlobalId = enum(u32) {
    _,

    pub fn index(self: GlobalId) u32 {
        return @intFromEnum(self);
    }

    pub fn fromIndex(i: u32) GlobalId {
        return @enumFromInt(i);
    }
};

// ── Span ────────────────────────────────────────────────────────────────

pub const Span = struct {
    start: u32 = 0,
    end: u32 = 0,
};

// ── Instruction ─────────────────────────────────────────────────────────

pub const Inst = struct {
    op: Op,
    ty: TypeId,
    span: Span = .{},
};

// ── Op (payload enum) ───────────────────────────────────────────────────

pub const Op = union(enum) {
    // ── Constants ───────────────────────────────────────────────────
    const_int: i64,
    const_float: f64,
    const_bool: bool,
    const_string: StringId,
    const_null,
    const_undef, // `---` undefined initializer
    /// `@comptime.active`, the getter of the `@comptime` scope. The SAME lowered IR is run by both
    /// the comptime interpreter and the compiled backend, so this can't fold at
    /// lower time: the interp evaluates it to `true`, emit_llvm emits constant
    /// `false`. Lets stdlib (`process.exit`, `@panic`) take a comptime-only
    /// diagnostic branch that dead-codes out of compiled binaries.
    is_comptime,
    /// `trace.printInterpreterFrames()`. At comptime the interp
    /// walks its sx call-frame chain and appends it to the output; in compiled
    /// code it's a no-op (only ever reached from a dead `@comptime.active` branch,
    /// where there is no interpreter stack to walk).
    interp_print_frames,
    /// a return-trace frame value (`u64`) for the push site.
    /// Niladic + span-stamped: it carries NO operands; each backend derives the
    /// frame from its own context. `emit_llvm` resolves this instruction's span
    /// + the current function → `{file,line,col,func}`, interns a `Frame` global,
    /// and yields its address (`ptrtoint`). `interp` yields a packed
    /// `(func_id << 32 | span.start)` for the comptime resolver. The
    /// result feeds the existing `sx_trace_push(u64)` call.
    trace_frame,
    /// the read-side resolver: a raw trace-buffer `u64` →
    /// a `Frame` value. The mirror of `trace_frame`'s context split.
    /// `emit_llvm` reinterprets the operand as `*Frame` and loads it (the value
    /// `trace_frame` stamped in). `interp` unpacks `(func_id, span.start)` and
    /// resolves it via the module's functions + the source map into a `Frame`
    /// aggregate. Result type is the `Frame` `TypeId`.
    trace_resolve: UnaryOp,
    /// Comptime-only Type value. Carried as a `Value.type_tag(TypeId)`
    /// in the interpreter. NEVER emitted to LLVM — types are erased
    /// after lowering. `emit_llvm` bails loudly if it sees one,
    /// surfacing a "Type value reached runtime" diagnostic instead of
    /// silently lowering to a stale int.
    const_type: TypeId,
    /// The size or alignment of a type an OPEN SET's layout decides — the set
    /// itself, or anything holding one by value. An open set's layout follows
    /// the members declared anywhere in the program, so neither number exists
    /// until the set freezes: the op carries the type and each world resolves
    /// it against the frozen layout, so one program has ONE answer wherever it
    /// is asked (spec: Open Sets — when the layout is final).
    open_set_layout: SetLayoutOf,
    /// The tag word `member` carries inside open set `set`. It stays a PAIR in
    /// the IR: the dense numbering is assigned when the sets freeze, so no site
    /// can spell the number, and each world resolves the pair against the
    /// published numbering.
    open_set_tag_of: SetMemberOf,
    /// The `Type` of the member an open set value carries, from its tag word:
    /// one indexed load through the set's `tag → member Type` table. The SET
    /// travels with the op because a set's tag is a dense index the freeze
    /// assigns rather than the member's own type word, so neither world can
    /// read the answer off the tag itself.
    open_set_type_id: OpenSetTypeId,
    /// One indexed load out of a contract's conformance table, at a runtime
    /// type tag: the interface's vtable-or-null, or a constraint's conformance
    /// bit. A tag outside the table's rows reads as non-conforming.
    conformance_lookup: ConformanceLookup,

    // ── Arithmetic ──────────────────────────────────────────────────
    add: BinOp,
    sub: BinOp,
    mul: BinOp,
    div: BinOp,
    mod: BinOp,
    neg: UnaryOp, // unary -x

    // ── Bitwise ─────────────────────────────────────────────────────
    bit_and: BinOp,
    bit_or: BinOp,
    bit_xor: BinOp,
    bit_not: UnaryOp,
    shl: BinOp,
    shr: BinOp,

    // ── Comparison ──────────────────────────────────────────────────
    cmp_eq: BinOp,
    cmp_ne: BinOp,
    cmp_lt: BinOp,
    cmp_le: BinOp,
    cmp_gt: BinOp,
    cmp_ge: BinOp,
    str_eq: SeqCmp, // sequence content equality via memcmp
    str_ne: SeqCmp, // sequence content inequality via memcmp

    // ── Logical ─────────────────────────────────────────────────────
    bool_and: BinOp, // short-circuit &&
    bool_or: BinOp, // short-circuit ||
    bool_not: UnaryOp,

    // ── Conversions ─────────────────────────────────────────────────
    widen: Conversion, // safe widening (i32 → i64)
    narrow: Conversion, // truncation via `xx` (i64 → i32)
    bitcast: Conversion, // reinterpret bits
    int_to_float: Conversion,
    float_to_int: Conversion,

    // ── Memory ──────────────────────────────────────────────────────
    alloca: Alloca, // stack allocation, result is *T
    load: UnaryOp, // load from pointer
    store: Store, // store value to pointer

    volatile_load: UnaryOp, // load the optimizer may not elide, duplicate, or fuse
    volatile_store: Store, // store the optimizer may not elide, duplicate, or fuse

    // Each cursor operand is the address of a `@VaList`. `va_arg`'s result type
    // is the instruction's type; the other three are void.
    va_start: UnaryOp, // open a cursor over the caller's tail arguments
    va_arg: UnaryOp, // read the next tail argument, advancing the cursor
    va_copy: VaCopy, // duplicate a cursor's position into a second cursor
    va_end: UnaryOp, // release a cursor

    // The two C-boundary adapters, inverses of each other. A C `va_list`
    // parameter is one pointer-shaped word on every supported target, which is
    // the cursor's address where the target's list is composite and the list
    // itself where it is one word.
    va_place: UnaryOp, // operand: an incoming C `va_list` parameter → its cursor address
    va_pass: UnaryOp, // operand: a cursor address → the C `va_list` parameter word

    // ── Atomics ─────────────────────────────────────────────────────
    atomic_load: AtomicLoad, // atomic load from pointer with memory ordering
    atomic_store: AtomicStore, // atomic store to pointer with memory ordering
    atomic_rmw: AtomicRmw, // atomic read-modify-write; result is the OLD value
    atomic_cmpxchg: AtomicCmpxchg, // atomic compare-exchange; result is ?T (null = success)
    atomic_fence: AtomicFence, // standalone memory fence; void result

    // ── Struct ops ──────────────────────────────────────────────────
    struct_init: Aggregate, // construct struct from field values
    struct_get: FieldAccess, // read struct field by index
    struct_gep: FieldAccess, // get pointer to struct field (GEP)

    // ── Enum ops ────────────────────────────────────────────────────
    enum_init: EnumInit, // construct enum value (tag + optional payload)
    enum_tag: UnaryOp, // extract tag from enum/union
    enum_payload: FieldAccess, // extract payload from payload enum

    // ── Union ops ───────────────────────────────────────────────────
    union_get: FieldAccess, // read union field (reinterpret)
    union_gep: FieldAccess, // pointer to union field

    // ── Array/Slice ops ─────────────────────────────────────────────
    index_get: BinOp, // arr[idx] → value
    index_gep: BinOp, // &arr[idx] → pointer
    length: UnaryOp, // .len on slice/string/array
    data_ptr: UnaryOp, // .ptr on slice/string/array
    subslice: Subslice, // arr[lo..hi]
    array_to_slice: UnaryOp, // [N]T → []T

    // ── Optional ops ────────────────────────────────────────────────
    optional_wrap: UnaryOp, // T → ?T
    optional_unwrap: UnaryOp, // ?T → T (UB if null)
    optional_has_value: UnaryOp, // ?T → bool
    optional_coalesce: BinOp, // a ?? b

    // ── Pointer ops ─────────────────────────────────────────────────
    addr_of: UnaryOp, // @x → *T
    deref: UnaryOp, // p.* → T

    // ── Vector ops ──────────────────────────────────────────────────
    vec_splat: UnaryOp, // scalar → vector (broadcast)
    vec_extract: BinOp, // vec[idx] → scalar
    vec_insert: TriOp, // vec, idx, val → new_vec

    // ── Calls ───────────────────────────────────────────────────────
    call: Call,
    call_indirect: CallIndirect,
    call_closure: CallIndirect,
    call_builtin: BuiltinCall,
    /// A call of an `@intrinsic` declaration that takes an immediate (`$imm`):
    /// the LLVM intrinsic `name`, its immediates constant operands. The
    /// comptime VM refuses it.
    call_llvm_intrinsic: CallLlvmIntrinsic,
    /// `@cpu.has(…)`: true when the running CPU has every feature of the set.
    /// The comptime VM answers false.
    cpu_has: CpuHas,

    /// `@ObjcCall(ReturnT)(recv, sel, args...)` — dispatched through
    /// `objc_msgSend`. emit_llvm.zig synthesizes a per-call-site LLVM
    /// function type from the arg/result Refs and reuses a single
    /// declared `@objc_msgSend` symbol across all return-type
    /// variants. Encoded as its own opcode (instead of `.call` /
    /// `.call_indirect`) so the IR doesn't need a separate FuncId
    /// per signature shape.
    objc_msg_send: ObjcMsgSend,

    /// `@JniCall(ReturnT)(env, target, name, sig, args...)`,
    /// `@JniStaticCall(ReturnT)(env, class, name, sig, args...)` and the
    /// calls a `@JniClass` declaration types. emit_llvm.zig expands this
    /// into the JNI vtable indirection: `(*env)->GetObjectClass` or the
    /// class at a path → `GetMethodID` / `GetStaticMethodID` →
    /// `Call<Type>Method` / `CallStatic<Type>Method`. A class at a path is
    /// found with `FindClass`, or is the reference `JNI_OnLoad` holds when
    /// the program defines it.
    jni_msg_send: JniMsgSend,

    /// `asm volatile? { "tmpl", operands…, clobbers(.…) }` — inline assembly
    /// (design §II.6). The LLVM backend assembles the constraint
    /// string + rewrites the `%[name]` template, then `LLVMGetInlineAsm` +
    /// `LLVMBuildCall2`. The result rides on `Inst.ty` (void / a scalar / a tuple
    /// of the `out_value` types). Never comptime-evaluable — the VM bails.
    inline_asm: InlineAsm,

    // ── Closure creation ────────────────────────────────────────────
    closure_create: ClosureCreate,

    // ── Globals ─────────────────────────────────────────────────────
    global_get: GlobalId,
    global_addr: GlobalId, // address of a global (pointer, not load)
    global_set: GlobalSet,
    func_ref: FuncId, // reference to a function (for function pointers)

    // ── Block params (SSA phi alternative) ──────────────────────────
    block_param: BlockParam,

    // ── Any type ────────────────────────────────────────────────────
    // `any` is a type-erased BORROW `{ type_tag: i64, data: pointer }`
    // (Odin Raw_Any analog). box_any's operand is the ADDRESS of the
    // value (lowering borrows an lvalue's storage or spills an rvalue
    // to a frame temp); unbox_any is a typed LOAD through the data
    // pointer; any_data reads the data word itself (no load); make_any
    // assembles a view from a RUNTIME tag + address (the raw `any` layer).
    box_any: BoxAny, // *T → any (erase type; operand is the value's address)
    unbox_any: UnaryOp, // any → T (typed load through the view)
    any_data: UnaryOp, // any → data pointer (the view address, no load)
    make_any: MakeAny, // {tag, data} → any (assemble a view; tag is runtime)

    // ── Reflection ─────────────────────────────────────────────────
    error_member_name_get: UnaryOp, // the member spelling a live error carries (member id → the always-linked member-name table)
    error_name_get: UnaryOp, // `Owner.Member` — the spelling a live error renders as (member id → the qualified-name table)
    error_owner_get: UnaryOp, // the error that declares the live member, as a Type (member id → the owner-type table)
    error_payload_view: UnaryOp, // error_payload(e) → any (the live member's payload area, typed through the member-payload-type table)

    // ── Terminators ─────────────────────────────────────────────────
    br: Branch,
    cond_br: CondBranch,
    switch_br: SwitchBranch,
    ret: UnaryOp,
    ret_void,
    @"unreachable",

    // ── Recovery ────────────────────────────────────────────────────
    /// The value of a site that reported an error, where lowering goes on.
    poison,
    /// The value of a site whose fold awaits a fact; the fold lowers it again.
    awaiting,
};

// ── Operand structs ─────────────────────────────────────────────────────

/// One member inside one open set — a pair the freeze's numbering answers.
pub const SetMemberOf = struct {
    set: TypeId,
    member: TypeId,
};

/// The member an open set value carries, named by the tag word read from its
/// slot and resolved through the set's own numbering.
pub const OpenSetTypeId = struct {
    set: TypeId,
    tag: Ref,
    table: GlobalId,
};

/// One row of a contract's conformance table, selected by a runtime type tag.
/// An interface row is its vtable address or null; a constraint row is a
/// conformance bit. The rows are written once every impl is registered, so the
/// table answers over program-unique pairs (specs §6.4).
pub const ConformanceLookup = struct {
    contract: TypeId,
    tag: Ref,
    table: GlobalId,
    /// The width of one row, which is also what the result means.
    row: Row,

    pub const Row = enum { vtable, bit };
};

/// Which measurement of `measured` the frozen layout answers.
pub const SetLayoutOf = struct {
    measured: TypeId,
    query: Query,

    pub const Query = enum { size, alignment };
};

pub const UnaryOp = struct {
    operand: Ref,
};

pub const BinOp = struct {
    lhs: Ref,
    rhs: Ref,
};

/// Two `{ptr, len}` sequences compared over `len * elem_size` bytes, taken
/// only where an element's bytes are its value.
pub const SeqCmp = struct {
    lhs: Ref,
    rhs: Ref,
    elem_size: u32,
};

pub const TriOp = struct {
    a: Ref,
    b: Ref,
    c: Ref,
};

pub const Alloca = struct {
    ty: TypeId,
    alignment: usize,
};

pub const Store = struct {
    ptr: Ref,
    val: Ref,
    /// Declared type of the value being stored. Threaded through so the
    /// interp's raw-pointer store knows the destination byte width — a
    /// `.int` Value alone is ambiguous (i8/i16/i32/i64/u*/usize/pointer
    /// all flatten to `.int`). For `volatile_store` it is the intrinsic's
    /// `T` and fixes the access width in the LLVM emitter too; a plain
    /// `store` leaves the emitter to take the width from the SSA value.
    val_ty: TypeId = .void,
};

pub const VaCopy = struct {
    dst: Ref,
    src: Ref,
};

/// Memory ordering for atomic ops. The sx-surface `Ordering` enum
/// (`relaxed`/`acquire`/`release`/`acqRel`/`seqCst`) is read statically at
/// lower-time (the arg MUST be a constant enum literal) and baked here, so the
/// op carries no runtime ordering operand. The LLVM mapping is EXPLICIT (LLVM's
/// `LLVMAtomicOrdering` is non-contiguous: Monotonic=2/Acquire=4/…/SeqCst=7) —
/// never an identity cast.
pub const AtomicOrdering = enum { relaxed, acquire, release, acqRel, seqCst };

pub const AtomicLoad = struct {
    ptr: Ref,
    ordering: AtomicOrdering,
};

pub const AtomicStore = struct {
    ptr: Ref,
    val: Ref,
    /// Declared type of the stored value (same role as `Store.val_ty`).
    val_ty: TypeId = .void,
    ordering: AtomicOrdering,
};

/// Atomic read-modify-write operation kind. `min`/`max` pick the signed vs
/// unsigned LLVM op (`Min`/`Max` vs `UMin`/`UMax`) from the value type's
/// signedness at emit time. No `nand` (deliberately omitted).
pub const RmwKind = enum { add, sub, @"and", @"or", xor, min, max, xchg };

pub const AtomicRmw = struct {
    ptr: Ref,
    operand: Ref,
    /// Declared type of the operand / result (drives byte width + signedness).
    val_ty: TypeId = .void,
    ordering: AtomicOrdering,
    kind: RmwKind,
};

/// Atomic compare-exchange. The result is `?T` (an Optional of `val_ty`):
/// `null` means SUCCESS (the stored value equalled `cmp`, replaced by `new`);
/// a present value is the ACTUAL current value on failure (for a retry loop).
/// `weak` permits spurious failure (LLVM `cmpxchg weak`) — at comptime it
/// behaves as a strong exchange (single-thread, no spurious failure).
pub const AtomicCmpxchg = struct {
    ptr: Ref,
    cmp: Ref,
    new: Ref,
    /// Declared element type `T` (drives byte width; the result type is `?T`).
    val_ty: TypeId = .void,
    success_ordering: AtomicOrdering,
    failure_ordering: AtomicOrdering,
    weak: bool,
};

/// Standalone memory fence (`fence(.seqCst)`) — no address, void result. The
/// ordering may NOT be `relaxed` (LLVM has no monotonic/unordered fence).
pub const AtomicFence = struct {
    ordering: AtomicOrdering,
};

pub const Conversion = struct {
    operand: Ref,
    from: TypeId,
    to: TypeId,
};

pub const FieldAccess = struct {
    base: Ref,
    field_index: u32,
    /// The IR type of the aggregate being accessed (struct, union, etc.).
    /// Used by the LLVM emitter to resolve the correct type for GEP operations
    /// without guessing from LLVM value chains.
    base_type: ?TypeId = null,
};

pub const Aggregate = struct {
    fields: []const Ref,
};

pub const EnumInit = struct {
    tag: i64,
    payload: Ref, // Ref.none if no payload
};

pub const Subslice = struct {
    base: Ref,
    lo: Ref,
    hi: Ref,
    /// The base operand's IR type (array vs slice vs string). The runtime
    /// backend reads array/slice-ness off `LLVMTypeOf`, but the comptime
    /// interp can't tell a 2-element array from a `{ptr,len}` fat pointer by
    /// Value shape alone, so it consults this. `.void` for old call sites.
    base_ty: TypeId = .void,
};

pub const Call = struct {
    callee: FuncId,
    args: []const Ref,
};

pub const CallLlvmIntrinsic = struct {
    /// The `@intrinsic` declaration: its `llvm_intrinsic`, `llvm_imm_mask` and
    /// `cpu_features` are the intrinsic, its immediates and the features that
    /// a call needs.
    callee: FuncId,
    args: []const Ref,
};

pub const CpuHas = struct {
    /// Indices into `cpu_features.features`, of one architecture.
    features: []const u16,
};

pub const CallIndirect = struct {
    callee: Ref,
    args: []const Ref,
};

/// `@ObjcCall` dispatch through `objc_msgSend`. emit_llvm reads
/// `recv`/`sel`/each arg's IR type to build the per-call-site LLVM
/// function type; the instruction's own `ty` field (`Inst.ty`) is the
/// Obj-C return type. One declared `@objc_msgSend` symbol is shared
/// across every distinct signature shape.
pub const ObjcMsgSend = struct {
    recv: Ref,
    sel: Ref,
    args: []const Ref, // additional args after recv + sel
};

/// Inline assembly payload (design §II.6). All strings interned; operands in
/// SOURCE ORDER (= the `%N` index space and the LLVM constraint order). The
/// result type rides on `Inst.ty`: void (no value outputs), a scalar (one), or
/// a tuple (N). emit_llvm.zig owns the constraint-string assembly + `%[name]`
/// template rewrite.
pub const InlineAsm = struct {
    /// Interned template, RAW — the `%[name]`→`${N}` rewrite happens at emit.
    template: StringId,
    /// Declaration order preserved (keys `%N` and the LLVM operand order).
    operands: []const AsmOperand,
    /// Interned dot-names from `clobbers(.…)`: "rcx", "cc", "memory", …
    clobbers: []const StringId,
    /// `volatile` — passed as LLVM `HasSideEffects`.
    has_side_effects: bool,

    pub const AsmOperand = struct {
        role: Role,
        /// Effective operand name (explicit `[name]` or auto-derived register);
        /// `.empty` when anonymous.
        name: StringId,
        /// Verbatim constraint, e.g. "={rax}", "=r", "+r", "{rdi}", "r".
        constraint: StringId,
        /// `input` → the value `Ref`; `out_value` → `.none` (the asm yields it);
        /// `out_place` → the place ADDRESS `Ref` (a pointer; the asm result is
        /// `store`d through it).
        operand: Ref,
        /// The value type carried by an OUTPUT slot — `out_value`: its result
        /// type; `out_place`: the pointee type stored through `operand`. `.void`
        /// for inputs (their type comes from the input `Ref`). Lets emit build
        /// the combined LLVM return struct without re-deriving from `Inst.ty`.
        out_ty: TypeId = .void,

        pub const Role = enum { out_value, out_place, input };
    };
};

/// JNI dispatch payload. `env` is `JNIEnv*` (typed as ptr). `name` and
/// `sig` are pointers to NUL-terminated bytes (typically `[*]u8` from a
/// string-literal `.ptr`). The dispatch sequence is expanded in
/// emit_llvm.zig — see `Inst.jni_msg_send`.
pub const JniMsgSend = struct {
    env: Ref,
    dispatch: Dispatch,
    name: Ref,
    sig: Ref,
    args: []const Ref,

    /// A site whose method is known by literal carries a `CacheKey`, and
    /// emit_llvm.zig interns one shared `jclass GlobalRef` + `jmethodID`
    /// slot pair per `(static-ness, class_path, name, sig)`; a site
    /// without one looks its method up on every call.
    pub const Dispatch = union(enum) {
        /// `Call<T>Method` on a `jobject` receiver.
        instance: struct { receiver: Ref, cache_key: ?CacheKey },
        /// `CallStatic<T>Method` on the `jclass` an operand holds
        /// (`@JniStaticCall`).
        static: struct { class: Ref, cache_key: ?CacheKey },
        /// `CallStatic<T>Method` on the class the key's `class_path` names
        /// (`Alias.method(args)`), looked up when the slot pair is first
        /// filled.
        class_static: CacheKey,
        /// `super.method(args)`: `CallNonvirtual<T>Method` on the receiver,
        /// bound to the class at `class_path` (e.g. `android/app/Activity`),
        /// looked up on every call.
        nonvirtual: struct { receiver: Ref, class_path: []const u8 },
        /// `Alias.new(args)`: the class at the path + `GetMethodID("<init>",
        /// sig) + NewObject(env, clazz, mid, args...)` on every call,
        /// yielding a fresh jobject.
        constructor: []const u8,

        pub fn cacheKey(d: Dispatch) ?CacheKey {
            return switch (d) {
                .instance => |i| i.cache_key,
                .static => |s| s.cache_key,
                .class_static => |key| key,
                .nonvirtual, .constructor => null,
            };
        }
    };
};

pub const CacheKey = struct {
    /// Runtime path of the class the method is declared on, e.g.
    /// `com/example/A`. Null for a site that names the method by
    /// literal alone (`@JniCall`), which shares its slot with no
    /// declared class.
    class_path: ?[]const u8,
    name_str: []const u8,
    sig_str: []const u8,
};

pub const BuiltinCall = struct {
    builtin: BuiltinId,
    args: []const Ref,
};

pub const BuiltinId = enum(u16) {
    math_sqrt,
    math_abs,
    math_floor,
    math_ceil,
    math_trunc,
    math_round,
    math_copysign,
    math_fma,
    math_sin,
    math_cos,
    math_tan,
    math_asin,
    math_acos,
    math_atan,
    math_atan2,
    math_exp,
    math_exp2,
    math_log,
    math_log2,
    math_log10,
    math_pow,
    math_add_overflow,
    math_sub_overflow,
    math_mul_overflow,
    math_saturating_add,
    math_saturating_sub,
    bit_leading_zeros,
    bit_trailing_zeros,
    bit_count_ones,
    bit_byte_swap,
    bit_reverse,
    bit_rotate_left,
    bit_rotate_right,
    simd_mask,
    simd_select,
    simd_min,
    simd_max,
    simd_reduce_add,
    simd_reduce_min,
    simd_reduce_max,
    // `@trap`: a trap instruction. The lowering ends its block with
    // `unreachable`.
    trap,
    // `@memcpy` / `@memmove` / `@memset` / `@memcmp`: `(dst, src, len)`,
    // `(dst, val, len)` and `(a, b, len)`. `len` keeps its source integer type.
    mem_copy,
    mem_move,
    mem_set,
    mem_cmp,
    @"@sizeOf",
    @"@alignOf",
    // Comptime-only reflection builtins. `tryLowerReflectionCall`
    // folds these at lower time when the type argument is statically
    // resolvable — emits a `const_string` / `const_bool` directly.
    // These BuiltinId entries are the FALLBACK path: when the arg is
    // a runtime/interp-time value (e.g. `args[i]` inside a builder
    // body, carrying a `.type_tag(TypeId)` only at interp execution),
    // lowering emits a `builtin_call` to one of these. The interp
    // implements them; emit_llvm bails (Type is comptime-only).
    type_name,
    is_unsigned,
    // Requires an integer-tagged any; loads its exact type and sign/zero-extends
    // to a 64-bit word.
    read_integer,
    // Runtime-Type scalar reflection: tag-indexed table reads
    // (sizes/aligns/flag-bits and canonical type identities).
    @"rt_@sizeOf",
    @"rt_@alignOf",
    rt_is_flags,
    // The parts the type table counts for a tag: struct/union fields,
    // enum/payload enum variants, array elements, vector lanes. 0 for a kind
    // whose count lives in the value (a fat pointer's header).
    rt_member_count,
    // The tag type a runtime variant read views the tag word as. Internal —
    // serves the boxed `@tag` view.
    rt_variant_tag_type,
    // The packed length-word row (bit width / signedness / header offset) a
    // runtime fat-pointer read needs. Internal — serves the boxed `@len` /
    // `@field` read.
    rt_slice_len_info,
    // An optional's `optionalProbe` row. Serves `@inner`'s presence probe.
    rt_optional_probe,
    rt_type_eq,
    // Member-view runtime paths: master-index [N x ptr] tables → per-type
    // arrays of member type tags and byte offsets.
    rt_member_type,
    rt_field_offset,
    // Reflect a type INTO the prelude's `TypeInfo` value: read its shape out
    // of the type table and construct the same value `define` decodes, so the
    // two round-trip. A runtime `Type` loads the matching const record.
    @"@typeInfo",
};

pub const ClosureCreate = struct {
    func: FuncId, // trampoline function
    env: Ref, // allocated env pointer (or Ref.none for no captures)
};

pub const GlobalSet = struct {
    global: GlobalId,
    value: Ref,
};

pub const BlockParam = struct {
    block: BlockId,
    param_index: u32,
};

pub const BoxAny = struct {
    operand: Ref, // ADDRESS of the boxed value (borrowed storage or a spilled temp)
    source_type: TypeId,
};

pub const MakeAny = struct {
    tag: Ref, // runtime Type value (i64 tag word)
    data: Ref, // address of the viewed value
};

pub const Branch = struct {
    target: BlockId,
    args: []const Ref, // block param values
};

pub const CondBranch = struct {
    cond: Ref,
    then_target: BlockId,
    then_args: []const Ref,
    else_target: BlockId,
    else_args: []const Ref,
    /// The CPU features that each edge proves: the `@cpu.has` tests that
    /// hold when `cond` is true, and when it is false.
    cpu: ?*const CpuEdges = null,
};

/// A set of CPU features: bit `i` is `cpu_features.features[i]`.
pub const CpuSet = std.StaticBitSet(cpu_features.features.len);

pub fn cpuSetOf(indices: []const u16) CpuSet {
    var set = CpuSet.initEmpty();
    for (indices) |i| set.set(i);
    return set;
}

pub const CpuEdges = struct {
    then: CpuSet,
    @"else": CpuSet,
};

pub const SwitchBranch = struct {
    operand: Ref,
    cases: []const Case,
    default: BlockId,
    default_args: []const Ref,
    // Predicates interpret the operand as a TypeId, after concrete cases,
    // in first-wins order, over the table the program ends with. Their
    // destinations have no block parameters.
    category_cases: []const CategoryCase = &.{},

    pub const CategoryCase = struct {
        category: types.TypeCategory,
        target: BlockId,
    };

    pub const Case = struct {
        value: i64,
        target: BlockId,
        args: []const Ref,
    };
};

// ── Block ───────────────────────────────────────────────────────────────

pub const Block = struct {
    name: StringId,
    params: []const TypeId, // block parameter types (SSA phi alternative)
    insts: std.ArrayList(Inst),
    first_ref: u32 = 0, // ref index of the first instruction in this block

    pub fn init(name: StringId, params: []const TypeId) Block {
        return .{
            .name = name,
            .params = params,
            .insts = std.ArrayList(Inst).empty,
        };
    }

    pub fn deinit(self: *Block, alloc: std.mem.Allocator) void {
        self.insts.deinit(alloc);
    }
};

// ── Function ────────────────────────────────────────────────────────────

/// Why a function exists only at compile time. Each arm is a distinct fact that
/// lowering knows for a distinct reason; they share only the consequence that the
/// function is never emitted into the binary.
pub const ComptimeRole = enum {
    /// Not compiler-only: an ordinary function, emitted when runtime-reachable.
    none,
    /// A wrapper lowering synthesized for a `@run`, a `::` initializer, or an
    /// `@insert` — evaluated by the comptime VM, never called at runtime.
    run_wrapper,
    /// A `-> Type` constructor, evaluated at lowering time to mint a type. Types
    /// are erased after lowering, so it has nothing to return at runtime.
    type_builder,
    /// A registered build / post-link callback: it has an sx body the VM runs
    /// after linking, but the binary it produces never calls it.
    build_callback,
};

pub const Function = struct {
    name: StringId,
    params: []const Param,
    ret: TypeId,
    blocks: std.ArrayList(Block),
    /// The block and index of every instruction, by ref: entry `i` is ref
    /// `params.len + i`.
    refs: std.ArrayList(RefSite) = .empty,
    /// The builder has entered the body and not yet finalized it.
    under_construction: bool = false,
    /// What `Builder.finalize` recorded of the body; empty for a body never
    /// finalized.
    summary: Summary = .{},
    is_extern: bool = false,
    /// WHY this function is compiler-only, when it is. Three unrelated facts used
    /// to share one `is_comptime` bool, which is why `runComptimeSideEffects` had
    /// to string-match on a `__run` name prefix: the flag could not tell a `@run`
    /// wrapper from a type builder.
    ///
    /// Every role means "never present in the shipped binary" — that shared
    /// consequence is `isComptimeOnly()`, and it is the only thing the emit gates
    /// should ask. Anything that needs to know WHICH kind asks the role.
    comptime_role: ComptimeRole = .none,
    linkage: Linkage = .internal,
    call_conv: CallingConvention = .default,
    source_file: ?[]const u8 = null,
    /// The span in `source_file` that the function's debug scope starts at and
    /// that an instruction emitted outside any source node carries: the
    /// declaration of a declared function, the body of a lambda, else the span
    /// the lowering stood at when the builder entered the function. Null until
    /// then.
    decl_span: ?Span = null,
    /// The C calling convention's `...` tail at the IR signature level: a `...`
    /// on an effective-C signature, or an `@extern` decl's `..name: []T`.
    /// An sx-side `..T` param is slice-packed before lowering and reaches IR as
    /// an ordinary parameter, so it never sets this. emit_llvm passes
    /// `is_var_arg=1` to `LLVMFunctionType`; call sites apply the C default
    /// argument promotions to extras past the fixed param count (every integer
    /// narrower than 32 bits → `i32`, `f32` → `f64`, `isize`/`usize` at the
    /// target's address width).
    is_c_variadic: bool = false,
    /// `@align(N)`: the alignment of the function's code.
    alignment: ?u32 = null,
    /// `@section("…")`: the object-file section of the function's code.
    section: ?StringId = null,
    /// The `@section` attribute, for the warning when the binary drops the
    /// function.
    site: ?DeclSite = null,
    /// True if `params[0]` is the synthetic `__sx_ctx: *Context`
    /// parameter that every default-conv sx function receives. Callers
    /// read this flag to decide whether to prepend their current
    /// `__sx_ctx` value to the args of a call. Extern decls and
    /// `@abi(.c)` functions have it false.
    has_implicit_ctx: bool = false,

    /// The registry entry of a declaration whose body the compiler provides
    /// (`.intrinsic_expr`); null for every other function. Dispatch keys on
    /// the id, so no name lookup happens at evaluation time.
    ///
    /// An intrinsic has NO symbol of any kind: `@sizeOf` folds to a constant,
    /// the atomics lower to ops, the evaluate-mode ones are serviced by the VM.
    /// So the backend must not emit a declaration for one — a `declare i32
    /// @intern(ptr)` is dead weight in every module that transitively sees the
    /// declaring file, which for std/core.sx means all of them.
    intrinsic: ?intrinsics.Id = null,

    /// `@intrinsic("llvm.…")`: the LLVM intrinsic that this bodyless
    /// declaration binds. A call of it calls the intrinsic.
    llvm_intrinsic: ?StringId = null,
    /// Bit `i` set: parameter `i` of the `llvm_intrinsic` is an immediate
    /// (`ImmArg`), whose argument is a constant.
    llvm_imm_mask: u64 = 0,

    /// The features that a call or a reference of the function needs: its
    /// `@cpu.require` or `@cpu.enable`, as indices into
    /// `cpu_features.features`. The body of a `@cpu.enable` function may use
    /// them.
    cpu_features: []const u16 = &.{},

    /// For a body-local `@run` wrapper (`L :: @run f()` → an `is_comptime`
    /// `__ct_N` function): the user-facing const NAME the `@run` initializes, so
    /// a comptime-init failure can report `comptime init of 'L' failed` rather
    /// than the internal `__ct_N` wrapper name. Null when the `@run`
    /// is not bound to a named const (a bare inline `@run`).
    comptime_display_name: ?StringId = null,

    /// For a global's run wrapper: that global. Running the wrapper runs the
    /// global's initializer.
    initializes: ?GlobalId = null,

    /// The run wrapper builds its global's value in the global's own storage.
    /// The image initializes the global with the bytes it builds there.
    builds_in_place: bool = false,

    /// True for an `@abi(.naked)` function — no calling-convention
    /// prologue/epilogue/frame, no implicit `__sx_ctx`. Its body is a single
    /// inline-asm block that reads args from ABI registers and emits its own
    /// `ret` (the context-switch primitive; design §4.6). emit_llvm lowers this
    /// via LLVM's `naked` function attribute and generates no frame setup. A
    /// `.c` epilogue would restore SP from the wrong stack across a context
    /// switch (SP-in ≠ SP-out by design), which is why `.naked` is distinct
    /// from `.c`.
    is_naked: bool = false,

    /// `@get` property accessor (ast.FnDecl.is_get). Registered as an ordinary
    /// method, but ALSO reachable via no-paren field syntax (`obj.name`) when no
    /// real field matches — field-access lowering/inference calls it with the
    /// receiver as `self`.
    is_get: bool = false,

    /// `@set` property accessor (ast.FnDecl.is_set). The write counterpart of
    /// `is_get`: `obj.name = rhs` dispatches to it as `obj.name(rhs)` when no
    /// real field matches.
    is_set: bool = false,

    pub const Param = struct {
        name: StringId,
        ty: TypeId,
    };

    pub const RefSite = struct {
        block: BlockId,
        index: u32,
    };

    /// The facts of a finalized body that the check before a comptime
    /// evaluation reads.
    pub const Summary = struct {
        /// The functions and globals the body's instructions name, each once,
        /// in the order the body first names them.
        names: []const Name = &.{},
        /// The body's `poison` and `awaiting` instructions, in body order.
        recovery: []const RefSite = &.{},

        pub const Name = union(enum) {
            func: FuncId,
            global: GlobalId,
        };

        pub fn isEmpty(self: Summary) bool {
            return self.names.len == 0 and self.recovery.len == 0;
        }

        pub fn deinit(self: Summary, alloc: std.mem.Allocator) void {
            alloc.free(self.names);
            alloc.free(self.recovery);
        }
    };

    pub const Linkage = enum {
        internal,
        external,
        private,
    };

    pub const CallingConvention = types.TypeInfo.CallConv;

    /// True when the function exists only at compile time, whatever the reason.
    /// The emit gates want exactly this — never the specific role.
    pub fn isComptimeOnly(self: *const Function) bool {
        return self.comptime_role != .none;
    }
    pub fn init(name: StringId, params: []const Param, ret: TypeId) Function {
        return .{
            .name = name,
            .params = params,
            .ret = ret,
            .blocks = std.ArrayList(Block).empty,
        };
    }

    pub fn deinit(self: *Function, alloc: std.mem.Allocator) void {
        for (self.blocks.items) |*block| {
            block.deinit(alloc);
        }
        self.blocks.deinit(alloc);
        self.refs.deinit(alloc);
        self.summary.deinit(alloc);
    }
};

// ── Global ──────────────────────────────────────────────────────────────

pub const Global = struct {
    name: StringId,
    ty: TypeId,
    init_val: ?ConstantValue = null,
    is_extern: bool = false,
    is_const: bool = false,
    /// Thread-local storage. `global_get` / `global_set` emit normal LLVM
    /// load/store instructions; LLVM handles the per-thread access through
    /// the `thread_local` attribute on the global.
    is_thread_local: bool = false,
    /// For comptime globals: the function to interpret to get the init value.
    comptime_func: ?FuncId = null,
    /// `@align(N)`: the alignment of the storage, at least its type's.
    alignment: ?u32 = null,
    /// `@section("…")`: the object-file section of the storage.
    section: ?StringId = null,
    /// `@export(…)`: external linkage under exactly `name`, and a root of
    /// dead-global elimination.
    is_export: bool = false,
    /// The declaration, for the warning when dead-global elimination drops a
    /// `@section` global.
    site: ?DeclSite = null,
};

/// A declaration's source position, for a diagnostic the backend reports.
pub const DeclSite = struct {
    file: ?[]const u8,
    start: u32,
    end: u32,
};

// ── ConstantValue ───────────────────────────────────────────────────────

pub const ConstantValue = union(enum) {
    int: i64,
    float: f64,
    boolean: bool,
    string: StringId,
    null_val,
    undef,
    zeroinit,
    aggregate: []const ConstantValue,
    /// Vtable constant: struct of function pointers, used for protocol vtable
    /// globals. A null slot is one that no call dispatches.
    vtable: []const ?FuncId,
    /// Function pointer leaf, for static initializers that include
    /// function addresses inside nested aggregates (e.g. an `inline`
    /// protocol value `{ ctx, typeId, fn…}` in the process-wide
    /// default Context).
    func_ref: FuncId,
    /// Relocatable address of another IR global (e.g. `p : *T = @g`).
    global_ref: GlobalId,

    /// Structural equality. Floats compare by bits.
    pub fn eql(a: ConstantValue, b: ConstantValue) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .int => |v| v == b.int,
            .float => |v| @as(u64, @bitCast(v)) == @as(u64, @bitCast(b.float)),
            .boolean => |v| v == b.boolean,
            .string => |v| v == b.string,
            .null_val, .undef, .zeroinit => true,
            .aggregate => |elems| elems.len == b.aggregate.len and for (elems, b.aggregate) |x, y| {
                if (!x.eql(y)) break false;
            } else true,
            .vtable => |ids| std.mem.eql(?FuncId, ids, b.vtable),
            .func_ref => |v| v == b.func_ref,
            .global_ref => |v| v == b.global_ref,
        };
    }

    pub fn hash(self: ConstantValue, hasher: *std.hash.Wyhash) void {
        std.hash.autoHash(hasher, std.meta.activeTag(self));
        switch (self) {
            .int => |v| std.hash.autoHash(hasher, v),
            .float => |v| std.hash.autoHash(hasher, @as(u64, @bitCast(v))),
            .boolean => |v| std.hash.autoHash(hasher, v),
            .string => |v| std.hash.autoHash(hasher, v),
            .null_val, .undef, .zeroinit => {},
            .aggregate => |elems| {
                std.hash.autoHash(hasher, elems.len);
                for (elems) |e| e.hash(hasher);
            },
            .vtable => |ids| std.hash.autoHashStrat(hasher, ids, .Deep),
            .func_ref => |v| std.hash.autoHash(hasher, v),
            .global_ref => |v| std.hash.autoHash(hasher, v),
        }
    }
};
