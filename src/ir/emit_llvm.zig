const std = @import("std");
const Allocator = std.mem.Allocator;
const llvm = @import("../llvm_api.zig");
const c = llvm.c;
const cpu_probe = @import("../backend/llvm/cpu_probe.zig");
const cpu_features = @import("../cpu_features.zig");
const target_mod = @import("../target.zig");
const TargetConfig = target_mod.TargetConfig;
const ir_types = @import("types.zig");
const TypeId = ir_types.TypeId;
const TypeInfo = ir_types.TypeInfo;
const TypeTable = ir_types.TypeTable;
const StringId = ir_types.StringId;
const errors = @import("../errors.zig");
const scratch_dir = @import("../scratch_dir.zig");
const llvm_types = @import("../backend/llvm/types.zig");
const llvm_abi = @import("../backend/llvm/abi.zig");
const llvm_debug = @import("../backend/llvm/debug.zig");
const llvm_reflection = @import("../backend/llvm/reflection.zig");
const llvm_ffi_ctors = @import("../backend/llvm/ffi_ctors.zig");
const llvm_ops = @import("../backend/llvm/ops.zig");
const ir_inst = @import("inst.zig");
const Ref = ir_inst.Ref;
const Span = ir_inst.Span;
const BlockId = ir_inst.BlockId;
const FuncId = ir_inst.FuncId;
const GlobalId = ir_inst.GlobalId;
const Inst = ir_inst.Inst;
const Op = ir_inst.Op;
const Block = ir_inst.Block;
const Function = ir_inst.Function;
const Global = ir_inst.Global;
const ir_module = @import("module.zig");
const Module = ir_module.Module;
const compiler_hooks = @import("compiler_hooks.zig");
const Value = @import("comptime_value.zig").Value;
const comptime_vm = @import("comptime_vm.zig");
const reachability = @import("reachability.zig");

fn isIdentByte(b: u8) bool {
    return (b >= 'a' and b <= 'z') or (b >= 'A' and b <= 'Z') or (b >= '0' and b <= '9') or b == '_';
}

/// JNI vtable slot offsets — indices into the `JNINativeInterface`
/// function-pointer array reachable via `*env`. Stable per the JNI
/// spec across versions; locked to the documented order in
/// `<jni.h>`. Slot numbers here MUST match the order of fields in
/// the C `JNINativeInterface_` struct.
pub const Jni = struct {
    pub const FindClass: u32 = 6;
    pub const ExceptionClear: u32 = 17;
    pub const NewGlobalRef: u32 = 21;
    pub const DeleteGlobalRef: u32 = 22;
    pub const DeleteLocalRef: u32 = 23;
    pub const NewLocalRef: u32 = 25;
    pub const NewObject: u32 = 28;
    pub const GetObjectClass: u32 = 31;
    pub const GetMethodID: u32 = 33;
    // Call<Type>Method (instance, varargs variant). Each numeric type
    // has its own slot — distinct ABI per return type, so the JNI
    // runtime dispatches the right arg-shuffle for each.
    pub const CallObjectMethod: u32 = 34;
    pub const CallBooleanMethod: u32 = 37;
    pub const CallByteMethod: u32 = 40;
    pub const CallCharMethod: u32 = 43;
    pub const CallShortMethod: u32 = 46;
    pub const CallIntMethod: u32 = 49;
    pub const CallLongMethod: u32 = 52;
    pub const CallFloatMethod: u32 = 55;
    pub const CallDoubleMethod: u32 = 58;
    pub const CallVoidMethod: u32 = 61;
    // CallNonvirtual<T>Method (instance, super-dispatch variant). Used by
    // `super.method(args)` from inside a `main = true` Activity method body:
    // dispatch is bound to a specific class rather than going through the
    // vtable, so subclass overrides don't intercept the call. Signature:
    // `(JNIEnv*, jobject obj, jclass clazz, jmethodID, args...)`.
    pub const CallNonvirtualObjectMethod: u32 = 64;
    pub const CallNonvirtualBooleanMethod: u32 = 67;
    pub const CallNonvirtualByteMethod: u32 = 70;
    pub const CallNonvirtualCharMethod: u32 = 73;
    pub const CallNonvirtualShortMethod: u32 = 76;
    pub const CallNonvirtualIntMethod: u32 = 79;
    pub const CallNonvirtualLongMethod: u32 = 82;
    pub const CallNonvirtualFloatMethod: u32 = 85;
    pub const CallNonvirtualDoubleMethod: u32 = 88;
    pub const CallNonvirtualVoidMethod: u32 = 91;
    // Static-dispatch siblings — `target` IS already a `jclass`, so
    // no `GetObjectClass` step. `GetStaticMethodID` returns a
    // method-ID that's bound to a class+method+sig like the instance
    // variant; `CallStatic<Type>Method` dispatches without a `this`.
    pub const GetStaticMethodID: u32 = 113;
    pub const CallStaticObjectMethod: u32 = 114;
    pub const CallStaticBooleanMethod: u32 = 117;
    pub const CallStaticByteMethod: u32 = 120;
    pub const CallStaticCharMethod: u32 = 123;
    pub const CallStaticShortMethod: u32 = 126;
    pub const CallStaticIntMethod: u32 = 129;
    pub const CallStaticLongMethod: u32 = 132;
    pub const CallStaticFloatMethod: u32 = 135;
    pub const CallStaticDoubleMethod: u32 = 138;
    pub const CallStaticVoidMethod: u32 = 141;
    pub const ExceptionCheck: u32 = 228;

    /// `GetEnv` in the `JNIInvokeInterface` table a `JavaVM*` points at.
    pub const VmGetEnv: u32 = 6;
    pub const VERSION_1_6: u32 = 0x00010006;

    pub const CallKind = enum { instance, static, nonvirtual };

    /// Vtable slot for `Call<T>Method` / `CallStatic<T>Method` /
    /// `CallNonvirtual<T>Method`. `i8`/`u8` share `CallByteMethod` (JNI
    /// `jbyte`); `i16` is `CallShortMethod` (`jshort`); `u16` is
    /// `CallCharMethod` (`jchar`). Pointer returns use the Object slot.
    pub fn callMethodSlot(ret_ty: TypeId, is_pointer_ret: bool, kind: CallKind) ?u32 {
        if (is_pointer_ret) return switch (kind) {
            .instance => CallObjectMethod,
            .static => CallStaticObjectMethod,
            .nonvirtual => CallNonvirtualObjectMethod,
        };
        return switch (ret_ty) {
            .void => switch (kind) {
                .instance => CallVoidMethod,
                .static => CallStaticVoidMethod,
                .nonvirtual => CallNonvirtualVoidMethod,
            },
            .bool => switch (kind) {
                .instance => CallBooleanMethod,
                .static => CallStaticBooleanMethod,
                .nonvirtual => CallNonvirtualBooleanMethod,
            },
            .i8, .u8 => switch (kind) {
                .instance => CallByteMethod,
                .static => CallStaticByteMethod,
                .nonvirtual => CallNonvirtualByteMethod,
            },
            .i16 => switch (kind) {
                .instance => CallShortMethod,
                .static => CallStaticShortMethod,
                .nonvirtual => CallNonvirtualShortMethod,
            },
            .u16 => switch (kind) {
                .instance => CallCharMethod,
                .static => CallStaticCharMethod,
                .nonvirtual => CallNonvirtualCharMethod,
            },
            .i32 => switch (kind) {
                .instance => CallIntMethod,
                .static => CallStaticIntMethod,
                .nonvirtual => CallNonvirtualIntMethod,
            },
            .i64 => switch (kind) {
                .instance => CallLongMethod,
                .static => CallStaticLongMethod,
                .nonvirtual => CallNonvirtualLongMethod,
            },
            .f32 => switch (kind) {
                .instance => CallFloatMethod,
                .static => CallStaticFloatMethod,
                .nonvirtual => CallNonvirtualFloatMethod,
            },
            .f64 => switch (kind) {
                .instance => CallDoubleMethod,
                .static => CallStaticDoubleMethod,
                .nonvirtual => CallNonvirtualDoubleMethod,
            },
            else => null,
        };
    }
};

/// One lowered JNI dispatch — the vtable chain that resolves a method and
/// invokes it. Almost every JNI function is undefined while the thread has a
/// pending exception, and a failed lookup returns null exactly when it threw,
/// so the chain runs only while no exception is pending and every handle it
/// looks up resolves. An abandoned chain releases the local references it
/// still owns, yields zero, and leaves the exception for the JVM to see when
/// the native frame returns.
pub const JniChain = struct {
    e: *LLVMEmitter,
    ifs: c.LLVMValueRef,
    env: c.LLVMValueRef,
    skip_bb: c.LLVMBasicBlockRef,
    done_bb: c.LLVMBasicBlockRef,

    pub fn open(e: *LLVMEmitter, ifs: c.LLVMValueRef, env: c.LLVMValueRef) JniChain {
        const cur_fn = c.LLVMGetBasicBlockParent(c.LLVMGetInsertBlock(e.builder));
        const run_bb = c.LLVMAppendBasicBlockInContext(e.context, cur_fn, "jni.chain");
        const chain: JniChain = .{
            .e = e,
            .ifs = ifs,
            .env = env,
            .skip_bb = c.LLVMAppendBasicBlockInContext(e.context, cur_fn, "jni.skip"),
            .done_bb = c.LLVMAppendBasicBlockInContext(e.context, cur_fn, "jni.done"),
        };
        const check = e.loadJniFn(ifs, Jni.ExceptionCheck, "jni.ExceptionCheck");
        var check_params = [_]c.LLVMTypeRef{e.cached_ptr};
        const check_ty = c.LLVMFunctionType(e.cached_i8, &check_params, 1, 0);
        var check_args = [_]c.LLVMValueRef{env};
        const pending = c.LLVMBuildCall2(e.builder, check_ty, check, &check_args, 1, "jni.pending");
        const is_pending = c.LLVMBuildICmp(e.builder, c.LLVMIntNE, pending, c.LLVMConstInt(e.cached_i8, 0, 0), "jni.is.pending");
        _ = c.LLVMBuildCondBr(e.builder, is_pending, chain.skip_bb, run_bb);
        c.LLVMPositionBuilderAtEnd(e.builder, run_bb);
        return chain;
    }

    /// Carry on only while `handle` resolved. `release` is the local
    /// reference the chain owns at this point, deleted on the way out.
    pub fn require(self: JniChain, handle: c.LLVMValueRef, release: ?c.LLVMValueRef, label: [*:0]const u8) void {
        const cur_fn = c.LLVMGetBasicBlockParent(c.LLVMGetInsertBlock(self.e.builder));
        const next_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "jni.resolved");
        const resolved = c.LLVMBuildICmp(self.e.builder, c.LLVMIntNE, handle, c.LLVMConstNull(self.e.cached_ptr), label);
        if (release) |local| {
            const drop_bb = c.LLVMAppendBasicBlockInContext(self.e.context, cur_fn, "jni.drop.local");
            _ = c.LLVMBuildCondBr(self.e.builder, resolved, next_bb, drop_bb);
            c.LLVMPositionBuilderAtEnd(self.e.builder, drop_bb);
            self.e.emitJniDeleteLocalRef(self.ifs, self.env, local);
            _ = c.LLVMBuildBr(self.e.builder, self.skip_bb);
        } else {
            _ = c.LLVMBuildCondBr(self.e.builder, resolved, next_bb, self.skip_bb);
        }
        c.LLVMPositionBuilderAtEnd(self.e.builder, next_bb);
    }

    /// Land the invoked and the abandoned path on one block. `result` is what
    /// the call produced; `ret_ty` is null for a void dispatch, which has no
    /// value to merge.
    pub fn close(self: JniChain, result: c.LLVMValueRef, ret_ty: ?c.LLVMTypeRef) c.LLVMValueRef {
        const invoke_bb = c.LLVMGetInsertBlock(self.e.builder);
        _ = c.LLVMBuildBr(self.e.builder, self.done_bb);

        c.LLVMMoveBasicBlockAfter(self.skip_bb, invoke_bb);
        c.LLVMPositionBuilderAtEnd(self.e.builder, self.skip_bb);
        _ = c.LLVMBuildBr(self.e.builder, self.done_bb);

        c.LLVMMoveBasicBlockAfter(self.done_bb, self.skip_bb);
        c.LLVMPositionBuilderAtEnd(self.e.builder, self.done_bb);
        const ty = ret_ty orelse return result;
        const phi = c.LLVMBuildPhi(self.e.builder, ty, "jni.result");
        var vals = [_]c.LLVMValueRef{ result, c.LLVMConstNull(ty) };
        var blocks = [_]c.LLVMBasicBlockRef{ invoke_bb, self.skip_bb };
        c.LLVMAddIncoming(phi, &vals, &blocks, 2);
        return phi;
    }
};

// ── LLVMEmitter ─────────────────────────────────────────────────────────
// Emits LLVM IR from an IR Module. Replaces
// the AST-based codegen.

pub const LLVMEmitter = struct {
    // LLVM handles
    context: c.LLVMContextRef,
    llvm_module: c.LLVMModuleRef,
    builder: c.LLVMBuilderRef,
    target_machine: ?c.LLVMTargetMachineRef,

    // IR Module being emitted
    ir_mod: *const Module,

    // Set when a comptime `@run` raised an unhandled error, or when a
    // global initializer could not be serialized to a valid static constant.
    // The driver (core.generateCode) aborts with a non-zero exit after emit()
    // when set, so an invalid/placeholder initializer never reaches the object
    // file or the JIT — the emit-time diagnostic is the surfaced error.
    comptime_failed: bool = false,
    /// The emitter printed a warning. An object cache hit skips the emitter,
    /// so a compile with a warning is not cached.
    warned: bool = false,
    // Set when LLVM emission encounters an IR invariant violation that has
    // already produced a specific diagnostic. The driver aborts before
    // verification/optimization/object emission, so malformed placeholder IR
    // is never allowed to continue through the backend.
    emission_failed: bool = false,
    // Production diagnostics are always on. IR unit tests that deliberately
    // construct malformed instructions disable printing while still asserting
    // the same emission-failure gate, keeping `zig build test` silent on success.
    print_emission_diagnostics: bool = true,
    /// Runtime-reachable set + the parent edges that found each function.
    /// Computed once at the top of `emit`; used to report the CALL PATH when a
    /// compile-time-only function is reachable from the binary.
    reach: ?reachability.Reachability = null,

    // Allocator for temporary bookkeeping
    alloc: Allocator,

    // Maps IR Ref → LLVM Value for the current function
    ref_map: std.AutoHashMap(u32, c.LLVMValueRef),
    // The IR type of every ref of `ref_types_func`, indexed by ref.
    ref_types: std.ArrayList(?TypeId),
    ref_types_func: ?u32 = null,
    // Refs of the current function that hold `---`: storage nothing writes.
    undef_refs: std.AutoHashMap(u32, void),
    // The storage each memory-resident block parameter of the current
    // function owns, keyed by `makeBlockKey(block, param_index)`.
    param_slots: std.AutoHashMap(u64, c.LLVMValueRef),
    // `TypeLowering.isMemoryResident` per IR type.
    resident_types: std.AutoHashMap(u32, bool),

    // Maps IR FuncId → LLVM function value
    func_map: std.AutoHashMap(u32, c.LLVMValueRef),

    // Maps IR GlobalId → LLVM global value
    global_map: std.AutoHashMap(u32, c.LLVMValueRef),
    /// The exported functions that `@section` places: elements of
    /// `@llvm.used`.
    llvm_used: std.ArrayList(c.LLVMValueRef) = .empty,
    /// The exported globals that `@section` places, by global index: elements
    /// of `@llvm.used`. An index, because a comptime initializer can move the
    /// global to a new LLVM value (`initializeGlobal`).
    llvm_used_globals: std.ArrayList(u32) = .empty,

    // Maps (func_idx, block_idx) → LLVM BasicBlock
    block_map: std.AutoHashMap(u64, c.LLVMBasicBlockRef),
    // For each IR block, the LLVM block its terminator was actually emitted
    // into. Usually equals `block_map[block]`, but an instruction can expand
    // into its own sub-CFG (string `==`'s memcmp blocks, a value `match`'s
    // arm blocks) and leave the builder in a later block, so the terminator —
    // and therefore the PHI predecessor edge — lands there instead. Keyed the
    // same way as `block_map`.
    term_block_map: std.AutoHashMap(u64, c.LLVMBasicBlockRef),

    // Cached LLVM types
    cached_i1: c.LLVMTypeRef,
    cached_i8: c.LLVMTypeRef,
    cached_i16: c.LLVMTypeRef,
    cached_i32: c.LLVMTypeRef,
    cached_i64: c.LLVMTypeRef,
    cached_f32: c.LLVMTypeRef,
    cached_f64: c.LLVMTypeRef,
    cached_ptr: c.LLVMTypeRef,
    cached_void: c.LLVMTypeRef,

    // Current ref counter — tracks which Ref index we're emitting within a function
    ref_counter: u32 = 0,

    // Pending PHI nodes to fixup after all blocks in a function are emitted
    pending_phis: std.ArrayList(PendingPhi),

    // Comptime results waiting to become their global's initializer. An escaped
    // value resolves to SYMBOLS — the globals its referents relocate to, the
    // functions its fn refs name — so it is serialized once every function and
    // global has been declared, not in the middle of declaring them.
    pending_comptime_inits: std.ArrayList(PendingComptimeInit),
    // The anonymous image globals minted for escaped comptime temporaries, by
    // the image object each one materializes.
    image_globals: std.AutoHashMap(usize, c.LLVMValueRef),

    // Whether the current function being emitted is "main" (needs i32 return for JIT)
    current_func_is_main: bool = false,
    current_func_idx: u32 = 0,
    /// The IR block whose instructions `emitInst` emits.
    current_block: *const Block = undefined,

    // Cached composite types
    string_struct_type: ?c.LLVMTypeRef,
    any_struct_type: ?c.LLVMTypeRef,
    closure_struct_type: ?c.LLVMTypeRef,
    // The shared `@objc_msgSend` function value. Lazily declared on
    // first `objc_msg_send` instruction; all `@ObjcCall` sites
    // dispatch through it with their own LLVMBuildCall2 function type
    // (opaque pointers — the function value is just a `ptr`).
    objc_msg_send_value: ?c.LLVMValueRef,
    // `(name, sig)` → `{cls_slot, mid_slot}` cache for `@JniCall`
    // interning. Two call sites with the same literal
    // name + signature share one pair of static slots, populated
    // lazily on the first call.
    jni_slots: std.StringHashMap(JniSlotPair),
    // Runtime path → the global holding a `jclass` GlobalRef, one per
    // sx-defined class the emitted code looks up, in first-lookup order.
    // `JNI_OnLoad` fills them.
    jni_class_slots: std.array_hash_map.String(c.LLVMValueRef) = .empty,

    // The always-linked member-name table (member id → name); built once.
    tag_name_array: ?c.LLVMValueRef = null,
    // The member-payload-type table (member id → TypeId); built on the first
    // `error_payload_view` site.
    tag_payload_type_array: ?c.LLVMValueRef = null,
    // The qualified-name table (member id → `Owner.Member`); built on the first
    // `error_name_get` site.
    tag_qualified_name_array: ?c.LLVMValueRef = null,
    // The owner table (member id → the declaring error's TypeId); built on the
    // first `error_owner_get` site.
    tag_owner_type_array: ?c.LLVMValueRef = null,

    // Lazy global `[N x string]` indexed by TypeId.index(), holding
    // each type's display name. Built on the first dynamic
    // `type_name(t)` call site; reused thereafter.
    type_name_array: ?c.LLVMValueRef = null,
    type_name_array_len: u32 = 0,

    // Lazy global `[N x i1]` indexed by TypeId.index(): true where the
    // type is an unsigned integer. Built on the first dynamic
    // `type_is_unsigned(t)` call site (the `{}` formatter's int branch).
    type_is_unsigned_array: ?c.LLVMValueRef = null,
    type_is_unsigned_array_len: u32 = 0,
    // Runtime-reflection scalar tables (lazy, tag-indexed [N x i64] /
    // [N x i1]); built on the first dynamic call site of their builtin.
    canonical_type_array: ?c.LLVMValueRef = null,
    canonical_type_array_len: u32 = 0,
    type_size_array: ?c.LLVMValueRef = null,
    type_size_array_len: u32 = 0,
    type_align_array: ?c.LLVMValueRef = null,
    type_align_array_len: u32 = 0,
    is_flags_array: ?c.LLVMValueRef = null,
    is_flags_array_len: u32 = 0,
    member_count_array: ?c.LLVMValueRef = null,
    member_count_array_len: u32 = 0,
    variant_tag_type_array: ?c.LLVMValueRef = null,
    variant_tag_type_array_len: u32 = 0,
    slice_len_info_array: ?c.LLVMValueRef = null,
    slice_len_info_array_len: u32 = 0,
    optional_probe_array: ?c.LLVMValueRef = null,
    optional_probe_array_len: u32 = 0,
    member_stride_array: ?c.LLVMValueRef = null,
    member_stride_array_len: u32 = 0,
    // Member-view master-index tables: [N x ptr] → per-type arrays.
    member_type_ptrs: ?c.LLVMValueRef = null,
    member_type_ptrs_len: u32 = 0,
    field_offset_ptrs: ?c.LLVMValueRef = null,
    field_offset_ptrs_len: u32 = 0,
    // Runtime `@typeInfo` records — [N x ptr] master to per-type
    // TypeInfo constants (each its own global; bytes match the sx layout).
    type_info_records: ?c.LLVMValueRef = null,
    type_info_records_len: u32 = 0,

    // Target configuration (stored for ABI decisions during emission)
    target_config: TargetConfig,
    /// On x86-64, the bytes of the widest vector register that the baseline
    /// CPU has (16, 32 with AVX, 64 with AVX-512F). Null on other targets.
    baseline_vector_bytes: ?u64,

    // The module's build config, which the comptime evaluations of emission
    // read and write `@BuildOptions` through.
    build_config: *compiler_hooks.BuildConfig,

    // ── DWARF debug info ──────────────────────────────────
    // Emitted only when the build keeps error traces (opt_level
    // none/less, matching lower.zig's `tracesEnabled`) AND a source map
    // is wired in via `setDebugContext`. One `DICompileUnit` (on the
    // main file) + a `DIFile` per source file + a `DISubprogram` per
    // emitted function + a `DILocation` per instruction (resolved from
    // `Inst.span`). Lets a captured return-address PC resolve to
    // file:line:col for runtime trace formatting, and makes sx
    // binaries debuggable in lldb/gdb as a bonus.
    di_builder: c.LLVMDIBuilderRef = null,
    di_cu: c.LLVMMetadataRef = null,
    di_files: std.StringHashMap(c.LLVMMetadataRef),
    // The current function's DISubprogram — the scope for its
    // DILocations. Null between functions (and in functions we don't
    // describe, e.g. the synthetic Obj-C init constructors).
    di_scope: c.LLVMMetadataRef = null,
    // Source file of the function currently being emitted (span → line).
    current_func_file: []const u8 = "",
    // Line starts of `current_func_file`, taken at the function's first
    // location; null until then.
    current_func_lines: ?errors.LineStarts = null,
    // File path → source text (the diagnostics' `import_sources` map).
    // Null in unit tests, so no debug info is emitted there.
    import_sources: ?*const std.StringHashMap([:0]const u8) = null,
    // Line starts of the texts in `import_sources`, shared with lowering.
    // Null where `import_sources` is.
    line_index: ?*errors.LineIndex = null,
    // Main file path — the compile unit's file and the span-resolution
    // fallback for functions with no recorded source file.
    main_file: []const u8 = "",

    // ── Error-trace `Frame` ──────────────────────
    // The compiled return-trace frame type: `{ string file, i32 line,
    // i32 col, string func }`. Hand-built here (not looked up from a sx
    // `TypeId`) so traces work even when the program doesn't import the
    // module that declares `Frame`. The layout MUST stay in lockstep with
    // `Frame` in `library/modules/std/trace.sx` (sx-side reader) and `SxFrame`
    // in `sx_trace.c` (the failable-main reporter).
    frame_struct_type: ?c.LLVMTypeRef = null,
    // Interns the `{ptr,i64}` string constants the `Frame` globals embed,
    // keyed by content, so a file/func name shared by N push sites is
    // emitted once. Keys are owned.
    frame_str_cache: std.StringHashMap(c.LLVMValueRef),

    const PendingPhi = struct {
        phi: c.LLVMValueRef,
        block_id: BlockId, // the block this phi belongs to
        param_index: u32,
    };

    const PendingComptimeInit = struct {
        global_index: u32,
        value: Value,
        ty: TypeId,
        name: []const u8,
    };

    pub const JniSlotPair = struct {
        cls_slot: c.LLVMValueRef, // @SX_JNI_CLS_<key>: ptr (GlobalRef to jclass)
        mid_slot: c.LLVMValueRef, // @SX_JNI_MID_<key>: ptr (jmethodID)
    };

    pub fn init(alloc: Allocator, ir_mod: *Module, module_name: [*:0]const u8, target_config: TargetConfig) LLVMEmitter {
        // Initialize LLVM targets
        if (target_config.triple == null) {
            llvm.initNativeTarget();
        } else {
            llvm.initAllTargets();
        }

        const ctx = c.LLVMContextCreate();
        const llvm_module = c.LLVMModuleCreateWithNameInContext(module_name, ctx);
        const builder = c.LLVMCreateBuilderInContext(ctx);

        // Set target triple. Normalize first: zig-scheme, vendor-less triples
        // (e.g. "x86_64-windows-gnu") would otherwise have "windows" land in
        // LLVM's vendor slot under its positional parser, leaving OS=unknown
        // and the object format silently falling back to ELF. Normalization is
        // LLVM's own reordering — not a hand-maintained translation table.
        const raw_owned = target_config.triple == null;
        const raw_triple = target_config.triple orelse c.LLVMGetDefaultTargetTriple();
        defer if (raw_owned) c.LLVMDisposeMessage(@constCast(raw_triple));
        const triple = c.LLVMNormalizeTargetTriple(raw_triple);
        defer c.LLVMDisposeMessage(triple);

        c.LLVMSetTarget(llvm_module, triple);

        // Create target machine and set data layout
        var target: c.LLVMTargetRef = null;
        var err_msg: [*c]u8 = null;
        var tm: c.LLVMTargetMachineRef = null;
        if (c.LLVMGetTargetFromTriple(triple, &target, &err_msg) == 0) {
            tm = c.LLVMCreateTargetMachine(
                target,
                triple,
                target_config.getCpu(),
                target_config.getFeatures(),
                target_config.opt_level.toLLVM(),
                target_config.reloc_model.toLLVM(),
                target_config.code_model.toLLVM(),
            );
            const dl = c.LLVMCreateTargetDataLayout(tm);
            c.LLVMSetModuleDataLayout(llvm_module, dl);
            c.LLVMDisposeTargetData(dl);
        } else {
            if (err_msg != null) c.LLVMDisposeMessage(err_msg);
        }

        return .{
            .context = ctx,
            .llvm_module = llvm_module,
            .builder = builder,
            .target_machine = tm,
            .ir_mod = ir_mod,
            .alloc = alloc,
            .ref_map = std.AutoHashMap(u32, c.LLVMValueRef).init(alloc),
            .ref_types = std.ArrayList(?TypeId).empty,
            .undef_refs = std.AutoHashMap(u32, void).init(alloc),
            .param_slots = std.AutoHashMap(u64, c.LLVMValueRef).init(alloc),
            .resident_types = std.AutoHashMap(u32, bool).init(alloc),
            .func_map = std.AutoHashMap(u32, c.LLVMValueRef).init(alloc),
            .global_map = std.AutoHashMap(u32, c.LLVMValueRef).init(alloc),
            .block_map = std.AutoHashMap(u64, c.LLVMBasicBlockRef).init(alloc),
            .term_block_map = std.AutoHashMap(u64, c.LLVMBasicBlockRef).init(alloc),
            .pending_phis = std.ArrayList(PendingPhi).empty,
            .pending_comptime_inits = std.ArrayList(PendingComptimeInit).empty,
            .image_globals = std.AutoHashMap(usize, c.LLVMValueRef).init(alloc),
            .cached_i1 = c.LLVMInt1TypeInContext(ctx),
            .cached_i8 = c.LLVMInt8TypeInContext(ctx),
            .cached_i16 = c.LLVMInt16TypeInContext(ctx),
            .cached_i32 = c.LLVMInt32TypeInContext(ctx),
            .cached_i64 = c.LLVMInt64TypeInContext(ctx),
            .cached_f32 = c.LLVMFloatTypeInContext(ctx),
            .cached_f64 = c.LLVMDoubleTypeInContext(ctx),
            .cached_ptr = c.LLVMPointerTypeInContext(ctx, 0),
            .cached_void = c.LLVMVoidTypeInContext(ctx),
            .string_struct_type = null,
            .any_struct_type = null,
            .closure_struct_type = null,
            .objc_msg_send_value = null,
            .jni_slots = std.StringHashMap(JniSlotPair).init(alloc),
            .target_config = target_config,
            .baseline_vector_bytes = target_config.baselineVectorBytes(),
            .build_config = &ir_mod.build_config,
            .di_files = std.StringHashMap(c.LLVMMetadataRef).init(alloc),
            .frame_str_cache = std.StringHashMap(c.LLVMValueRef).init(alloc),
        };
    }

    pub fn deinit(self: *LLVMEmitter) void {
        if (self.reach) |*r| r.deinit();
        self.ref_map.deinit();
        self.ref_types.deinit(self.alloc);
        self.undef_refs.deinit();
        self.param_slots.deinit();
        self.resident_types.deinit();
        self.func_map.deinit();
        var jni_it = self.jni_slots.keyIterator();
        while (jni_it.next()) |k| self.alloc.free(k.*);
        self.jni_slots.deinit();
        self.jni_class_slots.deinit(self.alloc);
        self.global_map.deinit();
        self.llvm_used.deinit(self.alloc);
        self.llvm_used_globals.deinit(self.alloc);
        self.pending_comptime_inits.deinit(self.alloc);
        self.image_globals.deinit();
        self.block_map.deinit();
        self.term_block_map.deinit();
        self.di_files.deinit();
        var fsc_it = self.frame_str_cache.keyIterator();
        while (fsc_it.next()) |k| self.alloc.free(k.*);
        self.frame_str_cache.deinit();
        if (self.di_builder != null) c.LLVMDisposeDIBuilder(self.di_builder);
        if (self.target_machine) |tm| c.LLVMDisposeTargetMachine(tm);
        c.LLVMDisposeBuilder(self.builder);
        c.LLVMDisposeModule(self.llvm_module);
        c.LLVMContextDispose(self.context);
    }

    // ── Top-level emit ──────────────────────────────────────────────

    pub fn emit(self: *LLVMEmitter) void {
        // Which functions can the binary actually reach, and via what path? A
        // compile-time-only callee found in that set is a staging error, and the
        // path is what makes it actionable — the immediate caller alone rarely
        // says why a `@run`-only helper ended up in the runtime graph.
        if (reachability.compute(self.alloc, self.ir_mod)) |r| {
            self.reach = r;
        } else |_| {
            // OOM computing reachability: leave `reach` null. The gates below
            // still fire, they just report without a path.
            self.reach = null;
        }

        // Pass -1: Set up DWARF debug info (compile unit + module flags).
        // Must precede any DISubprogram (created per function below).
        self.debugInfo().initDebugInfo();

        // Top-level global asm: append each block verbatim
        // to the module. Multiple blocks concatenate in source order; LLVM emits
        // them as module-level `module asm`. Symbols they define are reached via
        // lib-less `@extern` declarations.
        for (self.ir_mod.global_asm.items) |asm_text| {
            c.LLVMAppendModuleInlineAsm(self.llvm_module, asm_text.ptr, asm_text.len);
        }

        // Pass 0: Declare and initialize globals
        self.emitGlobals();

        // Pass 0.5: Run comptime side-effect functions (@run expr; at top level)
        self.runComptimeSideEffects();

        // A comptime/global init failure (e.g. an unbridgeable `@run` result)
        // sets `comptime_failed` AND leaves the failed const's type as the
        // `.unresolved` sentinel. The driver converts `comptime_failed` into a
        // clean exit-1 *after* emit() returns — but the remaining passes
        // (declare/emit function bodies that reference the now-unresolved const)
        // would `@panic("unresolved type reached LLVM emission")` first. Abort
        // emission here so the failure surfaces as the printed diagnostic +
        // clean exit, never the panic.
        if (self.comptime_failed) return;

        // Pass 1: Declare all functions (so calls can reference them)
        for (self.ir_mod.functions.items, 0..) |func, i| {
            self.declareFunction(&func, @intCast(i));
        }

        // Pass 1.5: Initialize vtable globals (needs function declarations from Pass 1)
        self.initVtableGlobals();

        // Pass 1.6: Materialize the comptime results into their globals. Every
        // symbol an escaped value can name — a relocated global, a function —
        // exists by now. A failure here halts before any body is emitted, so an
        // undef initializer is never called through.
        self.initComptimeGlobals();
        if (self.comptime_failed) return;

        // Pass 2: Emit function bodies
        for (self.ir_mod.functions.items, 0..) |func, i| {
            if (func.is_extern or func.blocks.items.len == 0) continue;
            // Emit only what the runtime can reach. Anything else — a `@run`
            // wrapper, a build callback, a helper only they call, an unused
            // stdlib function — is dead code for the binary and is neither
            // declared (below) nor defined here.
            if (self.reach) |r| {
                if (!r.emits(ir_inst.FuncId.fromIndex(@intCast(i)))) continue;
            }
            // `@abi(.naked)` functions emit normally — the `naked` attribute (set
            // in the declaration pass) makes the backend emit the body (inline
            // asm + its own `ret`) with no prologue/epilogue. See Function.is_naked.
            self.emitFunction(&func, @intCast(i));
            if (self.emission_failed) return;
        }

        // Pass 2.4: Emit `JNI_OnLoad`, which takes the sx-defined classes the
        // bodies above look up.
        self.ffiCtors().emitJniClassBinding();

        // Pass 2.5: Emit Obj-C selector init constructor.
        self.ffiCtors().emitObjcSelectorInit();

        // Pass 2.5b: Emit Obj-C class-pair registration constructor for
        // sx-defined classes. Runs BEFORE the runtime
        // class-cache populator (2.5c) so a sx-defined class is already
        // registered with the Obj-C runtime by the time
        // `objc_getClass(\"SxFoo\")` runs to populate the
        // class-object cache — otherwise the cache slot would store
        // null and `SxFoo.method()` dispatches against null.
        self.ffiCtors().emitObjcDefinedClassInit();

        // Pass 2.5c: Emit Obj-C class-object init constructor.
        // Same shape as the selector init — populates the per-module
        // cached `Class*` slots via `objc_getClass` at module-init time.
        self.ffiCtors().emitObjcClassInit();

        // Pass 2.6: On a macOS build that asks for a bundle, chdir to the
        // .app's Resources dir at startup so relative asset paths work when
        // Finder/`open` launches the binary with CWD=/.
        self.emitMacosBundleChdir();

        self.addTargetFunctionAttributes();
        self.emitLlvmUsed();

        // Pass 3: Verify typeSizeBytes matches LLVM's ABI sizes, and that
        // memory-resident values never appear first-class.
        self.verifySizes();
        self.verifyMemoryResidence();

        // Pass 4: Resolve DWARF temporary metadata. Must come after all
        // DISubprograms / DILocations are created and before the module
        // is verified or emitted.
        self.debugInfo().finalizeDebugInfo();
    }

    /// Gives each function that the module defines the attributes of the
    /// target: `"no-builtins"` with `--no-builtins`, `noredzone` on an
    /// x86-64 `.none` kernel, and `"no-stack-arg-probe"` on a UEFI target,
    /// whose image has no `__chkstk` to call.
    fn addTargetFunctionAttributes(self: *LLVMEmitter) void {
        const no_builtins = self.target_config.no_builtins;
        const no_red_zone = self.target_config.hasNoRedZone();
        const no_stack_probe = self.target_config.isUefi();
        if (!no_builtins and !no_red_zone and !no_stack_probe) return;
        const func_idx_attr: c.LLVMAttributeIndex = @bitCast(@as(i32, -1));
        const no_builtins_key = "no-builtins";
        const no_stack_probe_key = "no-stack-arg-probe";
        const noredzone_id = c.LLVMGetEnumAttributeKindForName("noredzone", 9);
        var func = c.LLVMGetFirstFunction(self.llvm_module);
        while (func != null) : (func = c.LLVMGetNextFunction(func)) {
            if (c.LLVMIsDeclaration(func) != 0) continue;
            if (no_builtins) c.LLVMAddAttributeAtIndex(func, func_idx_attr, c.LLVMCreateStringAttribute(self.context, no_builtins_key.ptr, no_builtins_key.len, "", 0));
            if (no_red_zone) c.LLVMAddAttributeAtIndex(func, func_idx_attr, c.LLVMCreateEnumAttribute(self.context, noredzone_id, 0));
            if (no_stack_probe) c.LLVMAddAttributeAtIndex(func, func_idx_attr, c.LLVMCreateStringAttribute(self.context, no_stack_probe_key.ptr, no_stack_probe_key.len, "", 0));
        }
    }

    // ── DWARF debug info ──────────────────────────────────

    /// Wire the source map + main file so spans can resolve to
    /// file:line:col. Called by the driver after `init`; absent in unit
    /// tests, which keeps debug-info emission off there.
    pub fn setDebugContext(self: *LLVMEmitter, import_sources: *const std.StringHashMap([:0]const u8), line_index: *errors.LineIndex, main_file: []const u8) void {
        self.import_sources = import_sources;
        self.line_index = line_index;
        self.main_file = main_file;
    }

    /// Source text for `file` via the diagnostics' file→source map (the
    /// same map `@caller` uses). Empty when unavailable —
    /// line:col then degrades to 1:1 rather than crash.
    pub fn sourceForFile(self: *LLVMEmitter, file: []const u8) []const u8 {
        const is = self.import_sources orelse return "";
        if (is.get(file)) |s| return s;
        if (self.main_file.len > 0) {
            if (is.get(self.main_file)) |s| return s;
        }
        return "";
    }

    /// Line starts of the function being emitted. With no source map every
    /// location is 1:1.
    pub fn currentFuncLines(self: *LLVMEmitter) errors.LineStarts {
        if (self.current_func_lines) |lines| return lines;
        const lines = if (self.line_index) |index| index.of(self.sourceForFile(self.current_func_file)) else errors.LineStarts.of_no_text;
        self.current_func_lines = lines;
        return lines;
    }

    /// The module's function for the C symbol `name`, declared as `fn_ty` when
    /// absent. The symbol always takes its exact name: a function that is not
    /// external and holds it (an `@export("sx.foo")` after an internal `foo`)
    /// yields, renamed to a unique name, and every reference follows because
    /// references hold the function value.
    pub fn cFunction(self: *LLVMEmitter, name: [:0]const u8, fn_ty: c.LLVMTypeRef) c.LLVMValueRef {
        const holder = c.LLVMGetNamedFunction(self.llvm_module, name.ptr) orelse
            return c.LLVMAddFunction(self.llvm_module, name.ptr, fn_ty);
        if (c.LLVMGetLinkage(holder) == c.LLVMExternalLinkage) return holder;
        c.LLVMSetValueName2(holder, "", 0);
        const symbol = c.LLVMAddFunction(self.llvm_module, name.ptr, fn_ty);
        // Reclaiming a taken name uniquifies it as `name.N`.
        c.LLVMSetValueName2(holder, name.ptr, name.len);
        return symbol;
    }

    /// The module's global for the exported symbol `name`, added as `ty`. The
    /// symbol always takes its exact name: a global that holds it yields,
    /// renamed to a unique name, and every reference follows because
    /// references hold the global value.
    fn cGlobal(self: *LLVMEmitter, name: [:0]const u8, ty: c.LLVMTypeRef) c.LLVMValueRef {
        const holder = c.LLVMGetNamedGlobal(self.llvm_module, name.ptr) orelse
            return c.LLVMAddGlobal(self.llvm_module, ty, name.ptr);
        c.LLVMSetValueName2(holder, "", 0);
        const symbol = c.LLVMAddGlobal(self.llvm_module, ty, name.ptr);
        // Reclaiming a taken name uniquifies it as `name.N`.
        c.LLVMSetValueName2(holder, name.ptr, name.len);
        return symbol;
    }

    /// Put `value` in `section`. LLVM aborts on a Mach-O section name it
    /// cannot read, so the compiler reports such a name at `site`.
    fn setSection(self: *LLVMEmitter, value: c.LLVMValueRef, section: StringId, site: ?ir_inst.DeclSite) void {
        const name = self.ir_mod.types.getString(section);
        if (self.target_config.isMacOS() or self.target_config.isIOS()) {
            if (machOSectionDefect(name)) |defect| {
                self.emission_failed = true;
                const prefix = "an Apple target names a section 'segment,section', such as '__DATA,__boot'";
                const message = switch (defect) {
                    .no_comma => std.fmt.allocPrint(self.alloc, prefix ++ ": '{s}' has no ','", .{name}),
                    .second_comma => std.fmt.allocPrint(self.alloc, prefix ++ ": '{s}' has more than one ','", .{name}),
                    .edge_blank => |field| std.fmt.allocPrint(self.alloc, prefix ++ ": the {s} of '{s}' starts or ends with a blank", .{ @tagName(field), name }),
                    .segment_length => |n| std.fmt.allocPrint(self.alloc, prefix ++ ": the segment of '{s}' has {d} characters, and a segment has 1 to 16", .{ name, n }),
                    .section_length => |n| std.fmt.allocPrint(self.alloc, prefix ++ ": the section of '{s}' has {d} characters, and a section has 1 to 16", .{ name, n }),
                } catch unreachable;
                defer self.alloc.free(message);
                self.reportAt(site, .err, message);
                return;
            }
        }
        const name_z = self.alloc.dupeZ(u8, name) catch unreachable;
        defer self.alloc.free(name_z);
        c.LLVMSetSection(value, name_z.ptr);
    }

    const MachOSectionDefect = union(enum) {
        no_comma,
        second_comma,
        edge_blank: enum { segment, section },
        segment_length: usize,
        section_length: usize,
    };

    /// What keeps the Mach-O section name `name` from being `segment,section`
    /// with a segment and a section of 1 to 16 characters each, or null.
    /// LLVM reads each field without the blanks around it. Such a blank is
    /// refused so that a section has one spelling: the section claims of
    /// lowering compare names. A field after the section (a section
    /// type) is refused: LLVM aborts when it differs from the type of an
    /// existing section of that name, `__TEXT,__text` included.
    fn machOSectionDefect(name: []const u8) ?MachOSectionDefect {
        const blanks = " \t\n\x0b\x0c\r";
        var fields = std.mem.splitScalar(u8, name, ',');
        const segment = fields.first();
        const section = fields.next() orelse return .no_comma;
        if (fields.next() != null) return .second_comma;
        if (std.mem.trim(u8, segment, blanks).len != segment.len) return .{ .edge_blank = .segment };
        if (std.mem.trim(u8, section, blanks).len != section.len) return .{ .edge_blank = .section };
        if (segment.len < 1 or segment.len > 16) return .{ .segment_length = segment.len };
        if (section.len < 1 or section.len > 16) return .{ .section_length = section.len };
        return null;
    }

    /// Warn that dead-code elimination drops `what` `name`, which `@section`
    /// places in `section`: nothing exports it and nothing reaches it.
    fn warnDroppedSection(self: *LLVMEmitter, site: ?ir_inst.DeclSite, what: []const u8, name: []const u8, section: StringId) void {
        self.warned = true;
        const message = std.fmt.allocPrint(self.alloc, "the {s} '{s}' in section '{s}' is not exported and nothing uses it, so the binary drops it", .{
            what, name, self.ir_mod.types.getString(section),
        }) catch unreachable;
        defer self.alloc.free(message);
        self.reportAt(site, .warn, message);
    }

    fn reportAt(self: *LLVMEmitter, site: ?ir_inst.DeclSite, level: errors.Level, message: []const u8) void {
        if (!self.print_emission_diagnostics) return;
        const at = site orelse {
            std.debug.print("{s}: {s}\n", .{ if (level == .err) "error" else "warning", message });
            return;
        };
        const file = at.file orelse self.main_file;
        var diagnostics = errors.DiagnosticList.init(self.alloc, self.sourceForFile(file), file);
        defer diagnostics.deinit();
        diagnostics.add(level, message, .{ .start = at.start, .end = at.end });
        diagnostics.renderStderr();
    }

    /// `@llvm.used`: each exported global and function that `@section`
    /// places, kept by every pass that removes unused symbols.
    fn emitLlvmUsed(self: *LLVMEmitter) void {
        for (self.llvm_used_globals.items) |i| self.llvm_used.append(self.alloc, self.global_map.get(i).?) catch unreachable;
        if (self.llvm_used.items.len == 0) return;
        const ptr_ty = c.LLVMPointerTypeInContext(self.context, 0);
        const array_ty = c.LLVMArrayType2(ptr_ty, self.llvm_used.items.len);
        const used = c.LLVMAddGlobal(self.llvm_module, array_ty, "llvm.used");
        c.LLVMSetLinkage(used, c.LLVMAppendingLinkage);
        c.LLVMSetSection(used, "llvm.metadata");
        c.LLVMSetInitializer(used, c.LLVMConstArray2(ptr_ty, self.llvm_used.items.ptr, self.llvm_used.items.len));
    }

    /// The symbol of a function the program neither exports nor imports. The
    /// `sx.` prefix makes it a name no C symbol has, so neither a C function
    /// the module declares nor a runtime call LLVM emits by name (`round` for
    /// `llvm.round`, `memcpy`) binds to it.
    fn internalSymbol(self: *LLVMEmitter, name: []const u8) [:0]u8 {
        return std.fmt.allocPrintSentinel(self.alloc, "sx.{s}", .{name}, 0) catch unreachable;
    }

    /// Lazy-declare an extern C runtime function. Returns (fn-value, fn-type).
    pub fn lazyDeclareCRuntime(self: *LLVMEmitter, name: []const u8, params: []const c.LLVMTypeRef, ret_ty: c.LLVMTypeRef, is_var_arg: c_int) struct { c.LLVMValueRef, c.LLVMTypeRef } {
        const name_z = self.alloc.dupeZ(u8, name) catch unreachable;
        defer self.alloc.free(name_z);
        const fn_value = self.cFunction(name_z, c.LLVMFunctionType(ret_ty, @constCast(params.ptr), @intCast(params.len), is_var_arg));
        return .{ fn_value, c.LLVMGlobalGetValueType(fn_value) };
    }

    /// Emit a private constant C string global. Used for class names,
    /// selector names, etc. consumed by the Obj-C runtime.
    pub fn emitPrivateCString(self: *LLVMEmitter, s: []const u8, name_hint: []const u8) c.LLVMValueRef {
        const s_z = self.alloc.allocSentinel(u8, s.len, 0) catch unreachable;
        defer self.alloc.free(s_z);
        @memcpy(s_z[0..s.len], s);
        const str_const = c.LLVMConstStringInContext(self.context, s_z.ptr, @intCast(s.len), 0);
        const name_z = self.alloc.dupeZ(u8, name_hint) catch unreachable;
        defer self.alloc.free(name_z);
        const str_global = c.LLVMAddGlobal(self.llvm_module, c.LLVMTypeOf(str_const), name_z.ptr);
        c.LLVMSetInitializer(str_global, str_const);
        c.LLVMSetLinkage(str_global, c.LLVMPrivateLinkage);
        c.LLVMSetGlobalConstant(str_global, 1);
        c.LLVMSetUnnamedAddress(str_global, c.LLVMGlobalUnnamedAddr);
        return str_global;
    }

    /// Inject a call to `ctor()` at the start of `main`'s entry block
    /// (past any existing init calls). Used by class-pair init etc.
    /// that need to run BEFORE user code but AFTER dyld's framework
    /// load — global_ctors is too early because Apple frameworks
    /// (UIKit etc.) register their Obj-C classes during their own
    /// init phase that overlaps ours.
    pub fn injectCtorIntoMain(self: *LLVMEmitter, ctor: c.LLVMValueRef, ctor_ty: c.LLVMTypeRef) void {
        const main_z = "main";
        const main_fn = c.LLVMGetNamedFunction(self.llvm_module, main_z);
        if (main_fn == null) return;
        self.positionAfterInitPrelude(c.LLVMGetEntryBasicBlock(main_fn));
        var no_args: [0]c.LLVMValueRef = .{};
        _ = c.LLVMBuildCall2(self.builder, ctor_ty, ctor, &no_args, 0, "");
    }

    /// Park the builder just past the run of already-injected `__sx_*_init`
    /// calls opening `main`'s entry block, so a newly injected ctor call lands
    /// after its siblings and before every other instruction. The scan stops
    /// at the first non-ctor instruction — a user call in `main`'s entry is
    /// body code, and skipping it would run the ctor after code that reads
    /// the slots the ctor fills.
    pub fn positionAfterInitPrelude(self: *LLVMEmitter, entry_bb: c.LLVMBasicBlockRef) void {
        var insert_before = c.LLVMGetFirstInstruction(entry_bb);
        while (insert_before != null) : (insert_before = c.LLVMGetNextInstruction(insert_before)) {
            if (c.LLVMGetInstructionOpcode(insert_before) != c.LLVMCall) break;
            const callee = c.LLVMGetCalledValue(insert_before);
            if (callee == null or !isSxInitCtorName(callee)) break;
        }
        if (insert_before != null) {
            c.LLVMPositionBuilderBefore(self.builder, insert_before);
        } else {
            c.LLVMPositionBuilderAtEnd(self.builder, entry_bb);
        }
    }

    fn isSxInitCtorName(value: c.LLVMValueRef) bool {
        var len: usize = 0;
        const name_ptr = c.LLVMGetValueName2(value, &len);
        if (name_ptr == null) return false;
        const name = name_ptr[0..len];
        return std.mem.startsWith(u8, name, "__sx_") and std.mem.endsWith(u8, name, "_init");
    }

    fn appendModuleCtor(self: *LLVMEmitter, ctor: c.LLVMValueRef, ctor_ty: c.LLVMTypeRef) void {
        const i32_ty = self.cached_i32;
        const ptr_ty = self.cached_ptr;
        var ctor_field_types: [3]c.LLVMTypeRef = .{ i32_ty, ptr_ty, ptr_ty };
        const ctor_struct_ty = c.LLVMStructTypeInContext(self.context, &ctor_field_types, 3, 0);
        var ctor_fields: [3]c.LLVMValueRef = .{
            c.LLVMConstInt(i32_ty, 65535, 0),
            ctor,
            c.LLVMConstNull(ptr_ty),
        };
        const ctor_entry = c.LLVMConstNamedStruct(ctor_struct_ty, &ctor_fields, 3);

        const existing_z = "llvm.global_ctors";
        const existing = c.LLVMGetNamedGlobal(self.llvm_module, existing_z);
        if (existing != null) {
            const existing_init = c.LLVMGetInitializer(existing);
            const existing_arr_ty = c.LLVMGlobalGetValueType(existing);
            const old_count = c.LLVMGetArrayLength(existing_arr_ty);
            const new_count: c_uint = old_count + 1;
            var new_entries = std.ArrayList(c.LLVMValueRef).empty;
            defer new_entries.deinit(self.alloc);
            var i: c_uint = 0;
            while (i < old_count) : (i += 1) {
                new_entries.append(self.alloc, c.LLVMGetAggregateElement(existing_init, i)) catch unreachable;
            }
            new_entries.append(self.alloc, ctor_entry) catch unreachable;
            const new_arr_ty = c.LLVMArrayType2(ctor_struct_ty, new_count);
            const new_init = c.LLVMConstArray2(ctor_struct_ty, new_entries.items.ptr, new_count);
            const new_global = c.LLVMAddGlobal(self.llvm_module, new_arr_ty, "llvm.global_ctors.new");
            c.LLVMSetInitializer(new_global, new_init);
            c.LLVMSetLinkage(new_global, c.LLVMAppendingLinkage);
            c.LLVMSetValueName2(existing, "llvm.global_ctors.old", "llvm.global_ctors.old".len);
            c.LLVMSetValueName2(new_global, "llvm.global_ctors", "llvm.global_ctors".len);
            c.LLVMDeleteGlobal(existing);
        } else {
            const ctors_arr_ty = c.LLVMArrayType2(ctor_struct_ty, 1);
            var ctor_entries: [1]c.LLVMValueRef = .{ctor_entry};
            const ctors_init = c.LLVMConstArray2(ctor_struct_ty, &ctor_entries, 1);
            const ctors_global = c.LLVMAddGlobal(self.llvm_module, ctors_arr_ty, "llvm.global_ctors");
            c.LLVMSetInitializer(ctors_global, ctors_init);
            c.LLVMSetLinkage(ctors_global, c.LLVMAppendingLinkage);
        }

        // ORC JIT: the JIT path ignores `@llvm.global_ctors`, so the ctor
        // also gets a direct call from main's prelude.
        const main_z = "main";
        const main_fn = c.LLVMGetNamedFunction(self.llvm_module, main_z);
        if (main_fn != null) {
            self.positionAfterInitPrelude(c.LLVMGetEntryBasicBlock(main_fn));
            var no_args: [0]c.LLVMValueRef = .{};
            _ = c.LLVMBuildCall2(self.builder, ctor_ty, ctor, &no_args, 0, "");
        }
    }

    /// On macOS, emit a startup helper that chdir's to the .app bundle's
    /// `Contents/Resources` directory when the executable lives inside a
    /// `.app/Contents/MacOS/` path. Lets relative asset paths like
    /// `assets/foo.png` resolve correctly when Finder/`open` launches the
    /// binary with CWD=/.
    ///
    /// Only a build that asks for a bundle gets it: `--bundle` lands on
    /// `target_config`, `opts.bundlePath` set in `@run` on `build_config`, and either
    /// is set by the time this pass runs.
    fn emitMacosBundleChdir(self: *LLVMEmitter) void {
        if (!self.target_config.is_aot) return;
        if (!self.target_config.isMacOS()) return;
        if (self.target_config.bundle_path == null and self.build_config.getString(&self.ir_mod.types, "bundlePath").len == 0) return;

        const ptr_ty = self.cached_ptr;
        const i32_ty = self.cached_i32;
        const i8_ty = self.cached_i8;
        const void_ty = self.cached_void;

        // Declare libc externs (re-use if already declared).
        var ns_params: [2]c.LLVMTypeRef = .{ ptr_ty, ptr_ty };
        const ns_ty = c.LLVMFunctionType(i32_ty, &ns_params, 2, 0);
        const ns_fn = self.cFunction("_NSGetExecutablePath", ns_ty);

        var chdir_params: [1]c.LLVMTypeRef = .{ptr_ty};
        const chdir_ty = c.LLVMFunctionType(i32_ty, &chdir_params, 1, 0);
        const chdir_fn = self.cFunction("chdir", chdir_ty);

        var ss_params: [2]c.LLVMTypeRef = .{ ptr_ty, ptr_ty };
        const ss_ty = c.LLVMFunctionType(ptr_ty, &ss_params, 2, 0);
        const ss_fn = self.cFunction("strstr", ss_ty);

        var sc_params: [2]c.LLVMTypeRef = .{ ptr_ty, ptr_ty };
        const sc_ty = c.LLVMFunctionType(ptr_ty, &sc_params, 2, 0);
        const sc_fn = self.cFunction("strcpy", sc_ty);

        var no_params: [0]c.LLVMTypeRef = .{};
        const ctor_ty = c.LLVMFunctionType(void_ty, &no_params, 0, 0);
        const ctor = c.LLVMAddFunction(self.llvm_module, "__sx_macos_bundle_chdir_init", ctor_ty);
        c.LLVMSetLinkage(ctor, c.LLVMInternalLinkage);

        const entry_bb = c.LLVMAppendBasicBlockInContext(self.context, ctor, "entry");
        const found_bb = c.LLVMAppendBasicBlockInContext(self.context, ctor, "found");
        const done_bb = c.LLVMAppendBasicBlockInContext(self.context, ctor, "done");

        c.LLVMPositionBuilderAtEnd(self.builder, entry_bb);

        const buf_ty = c.LLVMArrayType2(i8_ty, 1024);
        const buf = c.LLVMBuildAlloca(self.builder, buf_ty, "buf");
        const bufsize = c.LLVMBuildAlloca(self.builder, i32_ty, "bufsize");
        _ = c.LLVMBuildStore(self.builder, c.LLVMConstInt(i32_ty, 1024, 0), bufsize);

        var ns_args: [2]c.LLVMValueRef = .{ buf, bufsize };
        _ = c.LLVMBuildCall2(self.builder, ns_ty, ns_fn, &ns_args, 2, "");

        const needle = self.emitCStringGlobal("/Contents/MacOS/", "__sx_macos_chdir_needle");
        const replacement = self.emitCStringGlobal("/Contents/Resources", "__sx_macos_chdir_replacement");

        var ss_args: [2]c.LLVMValueRef = .{ buf, needle };
        const p = c.LLVMBuildCall2(self.builder, ss_ty, ss_fn, &ss_args, 2, "p");

        const is_null = c.LLVMBuildIsNull(self.builder, p, "is_null");
        _ = c.LLVMBuildCondBr(self.builder, is_null, done_bb, found_bb);

        c.LLVMPositionBuilderAtEnd(self.builder, found_bb);
        var sc_args: [2]c.LLVMValueRef = .{ p, replacement };
        _ = c.LLVMBuildCall2(self.builder, sc_ty, sc_fn, &sc_args, 2, "");
        var chdir_args: [1]c.LLVMValueRef = .{buf};
        _ = c.LLVMBuildCall2(self.builder, chdir_ty, chdir_fn, &chdir_args, 1, "");
        _ = c.LLVMBuildBr(self.builder, done_bb);

        c.LLVMPositionBuilderAtEnd(self.builder, done_bb);
        _ = c.LLVMBuildRetVoid(self.builder);

        self.injectCtorIntoMain(ctor, ctor_ty);
    }

    /// Build an LLVM-friendly identifier suffix naming a JNI method-ID
    /// slot: `[static_]<class_>method__signature`, with non-identifier
    /// characters rewritten to `_`. The `_` rewrite is lossy, so this
    /// is a reading aid only — `getOrCreateJniSlots` interns on the raw
    /// key.
    pub fn mangleJniKey(self: *LLVMEmitter, is_static: bool, class_path: []const u8, name: []const u8, sig: []const u8) []u8 {
        var buf = std.ArrayList(u8).empty;
        if (is_static) buf.appendSlice(self.alloc, "static_") catch unreachable;
        for (class_path) |b| buf.append(self.alloc, if (isIdentByte(b)) b else '_') catch unreachable;
        if (class_path.len > 0) buf.append(self.alloc, '_') catch unreachable;
        for (name) |b| buf.append(self.alloc, if (isIdentByte(b)) b else '_') catch unreachable;
        buf.appendSlice(self.alloc, "__") catch unreachable;
        for (sig) |b| buf.append(self.alloc, if (isIdentByte(b)) b else '_') catch unreachable;
        return buf.toOwnedSlice(self.alloc) catch unreachable;
    }

    /// If `val` is a `{ptr, i64}` slice struct, extract field 0
    /// (the ptr); otherwise return it unchanged. Used by JNI dispatch
    /// to feed string-literal method names + signatures to
    /// `GetMethodID`, which expects raw C strings.
    pub fn extractSlicePtr(self: *LLVMEmitter, val: c.LLVMValueRef) c.LLVMValueRef {
        const val_ty = c.LLVMTypeOf(val);
        if (c.LLVMGetTypeKind(val_ty) != c.LLVMStructTypeKind) return val;
        if (c.LLVMCountStructElementTypes(val_ty) != 2) return val;
        const f0 = c.LLVMStructGetTypeAtIndex(val_ty, 0);
        if (c.LLVMGetTypeKind(f0) != c.LLVMPointerTypeKind) return val;
        return c.LLVMBuildExtractValue(self.builder, val, 0, "jni.str.ptr");
    }

    /// Load a JNI vtable function pointer at the given offset. `ifs`
    /// is the `JNINativeInterface*` loaded from `JNIEnv*`. Treats the
    /// vtable as an array of opaque `ptr`s and indexes into it.
    pub fn loadJniFn(self: *LLVMEmitter, ifs: c.LLVMValueRef, offset: u32, name: [*:0]const u8) c.LLVMValueRef {
        const offset_val = c.LLVMConstInt(self.cached_i32, offset, 0);
        var idx = [_]c.LLVMValueRef{offset_val};
        const slot = c.LLVMBuildInBoundsGEP2(self.builder, self.cached_ptr, ifs, &idx, 1, "");
        return c.LLVMBuildLoad2(self.builder, self.cached_ptr, slot, name);
    }

    /// The class at `class_path`: a local reference the caller owns, or null
    /// with the lookup's exception pending. `FindClass` searches the class
    /// loader of the Java frame on top of the stack, which is the app's only
    /// under a frame of the app, so a class the program defines comes from
    /// the reference `JNI_OnLoad` took. One that did not load then is looked
    /// up here.
    pub fn emitJniClass(self: *LLVMEmitter, ifs: c.LLVMValueRef, env: c.LLVMValueRef, class_path: []const u8, path_label: [*:0]const u8, label: [*:0]const u8) c.LLVMValueRef {
        const slot = self.ffiCtors().jniClassSlot(class_path) orelse return self.emitJniFindClass(ifs, env, class_path, path_label, label);

        const held = c.LLVMBuildLoad2(self.builder, self.cached_ptr, slot, "jni.held.cls");
        c.LLVMSetOrdering(held, c.LLVMAtomicOrderingAcquire);
        c.LLVMSetAlignment(held, self.ir_mod.types.pointer_size);
        const is_held = c.LLVMBuildICmp(self.builder, c.LLVMIntNE, held, c.LLVMConstNull(self.cached_ptr), "jni.is.held");

        const cur_fn = c.LLVMGetBasicBlockParent(c.LLVMGetInsertBlock(self.builder));
        const held_bb = c.LLVMAppendBasicBlockInContext(self.context, cur_fn, "jni.held");
        const find_bb = c.LLVMAppendBasicBlockInContext(self.context, cur_fn, "jni.find");
        const cls_bb = c.LLVMAppendBasicBlockInContext(self.context, cur_fn, "jni.cls");
        _ = c.LLVMBuildCondBr(self.builder, is_held, held_bb, find_bb);

        c.LLVMPositionBuilderAtEnd(self.builder, held_bb);
        const new_local_ref = self.loadJniFn(ifs, Jni.NewLocalRef, "jni.NewLocalRef");
        var params = [_]c.LLVMTypeRef{ self.cached_ptr, self.cached_ptr };
        const fn_ty = c.LLVMFunctionType(self.cached_ptr, &params, 2, 0);
        var args = [_]c.LLVMValueRef{ env, held };
        const local = c.LLVMBuildCall2(self.builder, fn_ty, new_local_ref, &args, 2, "jni.held.local");
        _ = c.LLVMBuildBr(self.builder, cls_bb);

        c.LLVMPositionBuilderAtEnd(self.builder, find_bb);
        const found = self.emitJniFindClass(ifs, env, class_path, path_label, "jni.found.cls");
        _ = c.LLVMBuildBr(self.builder, cls_bb);

        c.LLVMPositionBuilderAtEnd(self.builder, cls_bb);
        const phi = c.LLVMBuildPhi(self.builder, self.cached_ptr, label);
        var vals = [_]c.LLVMValueRef{ local, found };
        var blocks = [_]c.LLVMBasicBlockRef{ held_bb, find_bb };
        c.LLVMAddIncoming(phi, &vals, &blocks, 2);
        return phi;
    }

    /// `FindClass(env, class_path)`: a local reference, or null with the
    /// exception pending.
    pub fn emitJniFindClass(self: *LLVMEmitter, ifs: c.LLVMValueRef, env: c.LLVMValueRef, class_path: []const u8, path_label: [*:0]const u8, label: [*:0]const u8) c.LLVMValueRef {
        const path_global = self.emitCStringGlobal(class_path, path_label);
        const find_class = self.loadJniFn(ifs, Jni.FindClass, "jni.FindClass");
        var params = [_]c.LLVMTypeRef{ self.cached_ptr, self.cached_ptr };
        const fn_ty = c.LLVMFunctionType(self.cached_ptr, &params, 2, 0);
        var args = [_]c.LLVMValueRef{ env, path_global };
        return c.LLVMBuildCall2(self.builder, fn_ty, find_class, &args, 2, label);
    }

    pub fn emitJniDeleteLocalRef(self: *LLVMEmitter, ifs: c.LLVMValueRef, env: c.LLVMValueRef, local: c.LLVMValueRef) void {
        const delete_local_ref = self.loadJniFn(ifs, Jni.DeleteLocalRef, "jni.DeleteLocalRef");
        var params = [_]c.LLVMTypeRef{ self.cached_ptr, self.cached_ptr };
        const fn_ty = c.LLVMFunctionType(self.cached_void, &params, 2, 0);
        var args = [_]c.LLVMValueRef{ env, local };
        _ = c.LLVMBuildCall2(self.builder, fn_ty, delete_local_ref, &args, 2, "");
    }

    /// Lazily look up / declare the shared `@objc_msgSend` function.
    /// Cached on the emitter; all `objc_msg_send` instructions hand
    /// LLVMBuildCall2 their own per-call-site function type — the
    /// underlying function value is just an opaque `ptr` symbol.
    pub fn getObjcMsgSendValue(self: *LLVMEmitter) c.LLVMValueRef {
        if (self.objc_msg_send_value) |v| return v;
        // Seed with a `(ptr, ptr) -> ptr` shape; opaque pointers mean
        // each call site can override.
        var params: [2]c.LLVMTypeRef = .{ self.cached_ptr, self.cached_ptr };
        const fn_val = self.cFunction("objc_msgSend", c.LLVMFunctionType(self.cached_ptr, &params, 2, 0));
        self.objc_msg_send_value = fn_val;
        return fn_val;
    }

    /// No instruction yields, stores, returns or passes a first-class value of
    /// a memory-resident type. One that does is a compiler bug in the op that
    /// emitted it, and the function and type are what locate it.
    fn verifyMemoryResidence(self: *LLVMEmitter) void {
        var func = c.LLVMGetFirstFunction(self.llvm_module);
        while (func != null) : (func = c.LLVMGetNextFunction(func)) {
            var bb = c.LLVMGetFirstBasicBlock(func);
            while (bb != null) : (bb = c.LLVMGetNextBasicBlock(bb)) {
                var inst = c.LLVMGetFirstInstruction(bb);
                while (inst != null) : (inst = c.LLVMGetNextInstruction(inst)) {
                    var ty = c.LLVMTypeOf(inst);
                    var i: c_int = 0;
                    const operands = c.LLVMGetNumOperands(inst);
                    while (!self.typeLowering().isMemoryResident(ty) and i < operands) : (i += 1) {
                        ty = c.LLVMTypeOf(c.LLVMGetOperand(inst, @intCast(i)));
                    }
                    if (!self.typeLowering().isMemoryResident(ty)) continue;
                    var len: usize = 0;
                    const name = c.LLVMGetValueName2(func, &len);
                    const ty_text = c.LLVMPrintTypeToString(ty);
                    defer c.LLVMDisposeMessage(ty_text);
                    std.debug.panic("memory-resident '{s}' is a first-class value in '{s}'", .{ std.mem.span(ty_text), name[0..len] });
                }
            }
        }
    }

    /// Compare IR typeSizeBytes against LLVMABISizeOfType for all user-defined types.
    fn verifySizes(self: *LLVMEmitter) void {
        // Skip for wasm32: 4-byte pointers vs IR's assumed 8-byte,
        // so struct sizes will differ. LLVM handles emission correctly.
        if (self.target_config.isWasm32()) return;
        const dl = c.LLVMGetModuleDataLayout(self.llvm_module);
        if (dl == null) return;
        const type_count = self.ir_mod.types.infos.items.len;
        for (TypeId.first_user..type_count) |idx| {
            const ty = TypeId.fromIndex(@intCast(idx));
            const info = self.ir_mod.types.get(ty);
            // Only verify aggregate types where sizing is non-trivial
            switch (info) {
                .@"struct", .@"union", .failable, .@"error" => {},
                .@"enum" => |e| if (!e.hasPayload()) continue,
                else => continue,
            }
            const llvm_ty = self.toLLVMType(ty);
            const llvm_size = c.LLVMABISizeOfType(dl, llvm_ty);
            const ir_size = self.ir_mod.types.typeSizeBytes(ty);
            // A disagreement here is a compiler bug in one of the two layout
            // rules, and the type is the only useful thing to know about it.
            if (llvm_size != ir_size) std.debug.panic(
                "layout disagreement for '{s}': llvm={d} ir={d}",
                .{ self.ir_mod.types.formatTypeName(self.ir_mod.types.alloc, ty, null), llvm_size, ir_size },
            );
        }
    }

    /// The error-set channel of a (possibly failable) type: the set itself for
    /// a pure `-> !` result, or `.failable.err` for `-> (T..., !)`. null if
    /// the type carries no error channel. Mirror of lower.errorChannelOf.
    fn comptimeErrChannel(self: *LLVMEmitter, ty: TypeId) ?TypeId {
        if (ty.isBuiltin()) return null;
        switch (self.ir_mod.types.get(ty)) {
            .@"error" => return ty,
            .failable => |f| return f.err,
            else => return null,
        }
    }

    /// Inspect a failable `@run` result. On a non-zero error tag, print the
    /// comptime-error diagnostic + return trace, flag compilation failed, and
    /// return null. On success, return the value part (error channel stripped):
    /// `void_val` for a pure failable, the lone value for `(T, !)`, the
    /// value-tuple for multi-value.
    pub fn checkComptimeFailable(self: *LLVMEmitter, evaluation: *const comptime_vm.Evaluation, result: Value, fail_ty: TypeId, label: []const u8) ?Value {
        const channel = self.comptimeErrChannel(fail_ty) orelse return result;
        var tag: u32 = 0;
        var success: Value = .void_val;
        if (channel == fail_ty) {
            // pure failable — the result IS the error channel
            tag = escapedMember(result);
        } else {
            // value-carrying — the result is the `{values..., tag}` aggregate
            const fields = switch (result) {
                .aggregate => |f| f,
                else => return result,
            };
            if (fields.len == 0) return result;
            tag = escapedMember(fields[fields.len - 1]);
            success = if (fields.len == 2) fields[0] else .{ .aggregate = fields[0 .. fields.len - 1] };
        }
        if (tag == 0) {
            return success;
        }
        self.reportComptimeEscape(evaluation, label, tag);
        self.comptime_failed = true;
        return null;
    }

    /// The member word of an escaped error channel: the word itself, or the
    /// head of a payload-carrying channel's `{ member, payload }`.
    fn escapedMember(channel: Value) u32 {
        return switch (channel) {
            .int => |v| @truncate(@as(u64, @bitCast(v))),
            .aggregate => |parts| escapedMember(parts[0]),
            else => 0,
        };
    }

    /// Print the locked comptime-escape diagnostic: the raised tag name, the
    /// resolved return trace from the evaluation's ring, and a help line.
    fn reportComptimeEscape(self: *LLVMEmitter, evaluation: *const comptime_vm.Evaluation, label: []const u8, tag: u32) void {
        const tname = self.ir_mod.types.tags.getName(tag);
        std.debug.print("error: comptime `@run` ({s}) raised an unhandled error: {s}\n", .{ label, tname });
        const n = evaluation.traceLen();
        if (n > 0) {
            std.debug.print("error return trace (most recent call last):\n", .{});
            if (evaluation.traceTruncated()) {
                std.debug.print("  ... older frames omitted (buffer full)\n", .{});
            }
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                const packed_frame = evaluation.traceFrameAt(i) orelse continue;
                const fid: u32 = @intCast(packed_frame >> 32);
                const offset: u32 = @truncate(packed_frame);
                if (fid >= self.ir_mod.functions.items.len) continue;
                const func = self.ir_mod.getFunction(FuncId.fromIndex(fid));
                const fname = self.ir_mod.types.getString(func.name);
                const file_full = func.source_file orelse "";
                const file = std.fs.path.basename(file_full);
                var line: usize = 1;
                var col: usize = 1;
                if (self.import_sources) |sm| {
                    if (sm.get(file_full)) |src| {
                        const loc = errors.SourceLoc.compute(src, offset);
                        line = loc.line;
                        col = loc.col;
                    }
                }
                std.debug.print("  {s} at {s}:{d}:{d}\n", .{ fname, file, line, col });
            }
        }
        std.debug.print("help: handle it at the `@run` site — `@run <expr> catch |e| {{ ... }}`\n", .{});
    }

    /// Report a bailed evaluation: located at its fault when it has one, a
    /// bare line otherwise.
    pub fn reportComptimeFailure(self: *LLVMEmitter, evaluation: *const comptime_vm.Evaluation, comptime fmt: []const u8, args: anytype) void {
        const fault = evaluation.vm.fault_loc orelse {
            std.debug.print("error: " ++ fmt ++ "\n", args);
            return;
        };
        const file = fault.source_file orelse self.main_file;
        var diagnostics = errors.DiagnosticList.init(self.alloc, self.sourceForFile(file), file);
        defer diagnostics.deinit();
        const message = std.fmt.allocPrint(self.alloc, fmt, args) catch unreachable;
        defer self.alloc.free(message);
        diagnostics.add(.err, message, .{ .start = fault.span.start, .end = fault.span.end });
        diagnostics.renderStderr();
    }

    /// Run comptime side-effect functions (e.g., `@run main();` at top level).
    /// These are functions marked `is_comptime = true` with void return that
    /// aren't associated with any global. They produce compile-time output.
    fn runComptimeSideEffects(self: *LLVMEmitter) void {
        for (self.ir_mod.functions.items, 0..) |func, i| {
            // `@run expr;` side-effects are the `__run_N` wrappers (global
            // initializers are named after their global and run by emitGlobals;
            // inline `__ct`/`__insert` wrappers run from their call sites). A
            // failable side-effect carries the error channel on `func.ret`.
            if (func.comptime_role != .run_wrapper) continue;
            const fname = self.ir_mod.types.getString(func.name);
            if (!std.mem.startsWith(u8, fname, "__run")) continue;

            const func_id = ir_inst.FuncId.fromIndex(@intCast(i));
            // The comptime VM is the SOLE evaluator. A `@run` side-effect writes
            // its `print` output directly to fd 1 via host-FFI. A bail is a
            // build-gating error naming the reason.
            const evaluation = comptime_vm.tryEval(self.alloc, self.ir_mod, func_id, self.build_config, self.import_sources, null, .{});
            defer evaluation.destroy();
            const result = evaluation.completed() orelse {
                self.reportComptimeFailure(evaluation, "comptime `@run` ({s}) failed: {s}", .{ fname, comptime_vm.last_bail_reason orelse "<unknown>" });
                self.comptime_failed = true;
                continue;
            };
            // A bare failable `@run f();` whose error escapes → diagnostic + halt.
            if (self.comptimeErrChannel(func.ret) != null) {
                _ = self.checkComptimeFailable(evaluation, result, func.ret, "top-level statement");
            }
        }
    }

    fn emitGlobals(self: *LLVMEmitter) void {
        // Dead-global elimination: a plain-data global no instruction
        // references is not emitted — without this, every module pulled in
        // via the std namespace tail lands its data (hash's K table, ...)
        // in every binary. Comptime-backed globals are kept: their @run
        // evaluation (and its failure diagnostics) is a semantic effect,
        // not just data.
        var used = std.AutoHashMap(u32, void).init(self.alloc);
        defer used.deinit();
        for (self.ir_mod.functions.items) |*func| {
            for (func.blocks.items) |*block| {
                for (block.insts.items) |*instruction| {
                    switch (instruction.op) {
                        .global_get, .global_addr => |gid| used.put(gid.index(), {}) catch {},
                        .global_set => |gs| used.put(gs.global.index(), {}) catch {},
                        .open_set_type_id => |t| used.put(t.table.index(), {}) catch {},
                        .conformance_lookup => |t| used.put(t.table.index(), {}) catch {},
                        else => {},
                    }
                }
            }
        }
        // An emitted global's relocatable initializer is a real use of its
        // target even when no function references that target directly.
        var pending = std.ArrayList(u32).empty;
        defer pending.deinit(self.alloc);
        for (self.ir_mod.globals.items, 0..) |global, i| {
            if (global.is_export) used.put(@intCast(i), {}) catch {};
            if (global.comptime_func != null or used.contains(@intCast(i))) pending.append(self.alloc, @intCast(i)) catch {};
        }
        while (pending.pop()) |i| {
            if (self.ir_mod.globals.items[i].init_val) |iv| self.markConstGlobalRefs(iv, &used, &pending);
        }
        for (self.ir_mod.globals.items, 0..) |global, i| {
            if (global.comptime_func == null and !used.contains(@intCast(i))) {
                if (global.section) |section|
                    self.warnDroppedSection(global.site, "global", self.ir_mod.types.getString(global.name), section);
                continue;
            }
            const comptime_value: ?Value = if (global.comptime_func) |func_id| self.evalComptimeGlobal(global.name, func_id) else null;
            // A void global holds no value; its `@run` still ran above.
            if (global.ty == .void) continue;
            const name = self.ir_mod.types.getString(global.name);
            const llvm_ty = self.toLLVMType(global.ty);
            const name_z = self.alloc.dupeZ(u8, name) catch continue;
            defer self.alloc.free(name_z);

            const llvm_global = if (global.is_export)
                self.cGlobal(name_z, llvm_ty)
            else
                c.LLVMAddGlobal(self.llvm_module, llvm_ty, name_z.ptr);
            if (global.alignment) |alignment| c.LLVMSetAlignment(llvm_global, alignment);
            if (global.section) |section| {
                self.setSection(llvm_global, section, global.site);
                if (global.is_export) self.llvm_used_globals.append(self.alloc, @intCast(i)) catch unreachable;
            }

            // Extern globals (`<name> : <type> @extern();`) resolve at link time
            // to a libSystem / framework symbol — no initializer, default linkage.
            if (global.is_extern) {
                c.LLVMSetLinkage(llvm_global, c.LLVMExternalLinkage);
                self.global_map.put(@intCast(i), llvm_global) catch {};
                continue;
            }

            c.LLVMSetLinkage(llvm_global, if (global.is_export) c.LLVMExternalLinkage else c.LLVMInternalLinkage);

            if (global.is_thread_local) {
                c.LLVMSetThreadLocal(llvm_global, 1);
            }

            if (global.comptime_func != null) {
                // A failed evaluation leaves the global undef; comptime_failed
                // halts the build before it ships.
                const value = comptime_value orelse {
                    c.LLVMSetInitializer(llvm_global, c.LLVMGetUndef(llvm_ty));
                    self.global_map.put(@intCast(i), llvm_global) catch {};
                    continue;
                };
                // Serialized in Pass 1.6: an escaped value resolves to symbols
                // that are not declared yet.
                c.LLVMSetInitializer(llvm_global, c.LLVMConstNull(llvm_ty));
                self.pending_comptime_inits.append(self.alloc, .{
                    .global_index = @intCast(i),
                    .value = value,
                    .ty = global.ty,
                    .name = self.ir_mod.types.getString(global.name),
                }) catch {};
            } else if (global.init_val) |iv| {
                const init_val = switch (iv) {
                    .int => |v| c.LLVMConstInt(llvm_ty, @bitCast(v), 1),
                    .float => |v| c.LLVMConstReal(llvm_ty, v),
                    .boolean => |v| c.LLVMConstInt(llvm_ty, @intFromBool(v), 0),
                    .string => |sid| self.constStringAt(llvm_ty, self.ir_mod.types.getString(sid)),
                    .aggregate => |agg| self.emitConstAggregate(agg, llvm_ty, false),
                    .vtable => c.LLVMConstNull(llvm_ty), // placeholder — initialized in initVtableGlobals after function declarations
                    .null_val => self.nullConstOf(global.ty),
                    .zeroinit => c.LLVMConstNull(llvm_ty),
                    .undef => c.LLVMGetUndef(llvm_ty),
                    // func_map is empty in Pass 0 (functions are declared in
                    // Pass 1). Emit a placeholder and resolve in initVtableGlobals.
                    .func_ref => c.LLVMConstNull(llvm_ty),
                    .global_ref => c.LLVMConstNull(llvm_ty),
                };
                c.LLVMSetInitializer(llvm_global, init_val);
            } else {
                c.LLVMSetInitializer(llvm_global, c.LLVMConstNull(llvm_ty));
            }

            if (global.is_const) c.LLVMSetGlobalConstant(llvm_global, 1);

            self.global_map.put(@intCast(i), llvm_global) catch {};
        }
    }

    /// Evaluate a global's `@run` initializer: its value (a failable's
    /// success part), or null after a bail or an escaping error is reported
    /// and the build flagged failed.
    fn evalComptimeGlobal(self: *LLVMEmitter, global_name: StringId, func_id: FuncId) ?Value {
        // The comptime VM is the SOLE evaluator. A bail is ALWAYS a
        // build-gating error naming the reason.
        const evaluation = comptime_vm.tryEval(self.alloc, self.ir_mod, func_id, self.build_config, self.import_sources, null, .{});
        defer evaluation.destroy();
        const gname = self.ir_mod.types.getString(global_name);
        const result = evaluation.completed() orelse {
            self.reportComptimeFailure(evaluation, "comptime init of '{s}' failed: {s}", .{ gname, comptime_vm.last_bail_reason orelse "<unknown>" });
            self.comptime_failed = true;
            return null;
        };
        // A bare failable `NAME :: @run f();`: the comptime function returns
        // the failable tuple; an escaping error is reported, the success part
        // is the value.
        const cf_ret = self.ir_mod.getFunction(func_id).ret;
        if (self.comptimeErrChannel(cf_ret) == null) return result;
        return self.checkComptimeFailable(evaluation, result, cf_ret, gname);
    }

    fn markConstGlobalRefs(self: *LLVMEmitter, cv: ir_inst.ConstantValue, used: *std.AutoHashMap(u32, void), pending: *std.ArrayList(u32)) void {
        switch (cv) {
            .global_ref => |gid| {
                const entry = used.getOrPut(gid.index()) catch return;
                if (!entry.found_existing) pending.append(self.alloc, gid.index()) catch {};
            },
            .aggregate => |fields| for (fields) |field| self.markConstGlobalRefs(field, used, pending),
            else => {},
        }
    }

    /// Initialize vtable + aggregate-with-func_ref globals with function
    /// pointer constants. Must run after Pass 1 (function declarations) so
    /// func_map is populated — that's why these globals get a placeholder
    /// initializer in `emitGlobals` and we fix them up here.
    fn initVtableGlobals(self: *LLVMEmitter) void {
        for (self.ir_mod.globals.items, 0..) |global, i| {
            const iv = global.init_val orelse continue;
            const llvm_global = self.global_map.get(@intCast(i)) orelse continue;
            const llvm_ty = self.toLLVMType(global.ty);

            switch (iv) {
                .vtable => |func_ids| {
                    var field_vals = std.ArrayList(c.LLVMValueRef).empty;
                    defer field_vals.deinit(self.alloc);
                    for (func_ids) |slot| {
                        const fid = slot orelse {
                            field_vals.append(self.alloc, c.LLVMConstNull(self.cached_ptr)) catch unreachable;
                            continue;
                        };
                        const llvm_func = self.func_map.get(fid.index()) orelse {
                            std.debug.print(
                                "error: vtable global '{s}' references function '{s}' which has no declaration\n",
                                .{ self.ir_mod.types.getString(global.name), self.ir_mod.types.getString(self.ir_mod.getFunction(fid).name) },
                            );
                            // Keep the struct shape so module construction can
                            // finish; comptime_failed halts before it ships.
                            field_vals.append(self.alloc, c.LLVMConstNull(self.cached_ptr)) catch unreachable;
                            self.comptime_failed = true;
                            continue;
                        };
                        field_vals.append(self.alloc, llvm_func) catch unreachable;
                    }
                    const init_val = c.LLVMConstNamedStruct(llvm_ty, field_vals.items.ptr, @intCast(field_vals.items.len));
                    c.LLVMSetInitializer(llvm_global, init_val);
                    c.LLVMSetGlobalConstant(llvm_global, 1);
                },
                .aggregate => |agg| {
                    // Re-emit. The first pass in `emitGlobals` already ran,
                    // but func_ref leaves resolved to null then (func_map
                    // wasn't populated yet). Now they must resolve — a still-
                    // unresolved func_ref here is a loud diagnostic, never a
                    // silent null.
                    const init_val = self.emitConstAggregate(agg, llvm_ty, true);
                    c.LLVMSetInitializer(llvm_global, init_val);
                },
                .func_ref => |fid| {
                    const llvm_func = self.func_map.get(fid.index()) orelse {
                        std.debug.print(
                            "error: global '{s}' references function '{s}' which has no declaration\n",
                            .{ self.ir_mod.types.getString(global.name), self.ir_mod.types.getString(self.ir_mod.getFunction(fid).name) },
                        );
                        self.comptime_failed = true;
                        continue;
                    };
                    c.LLVMSetInitializer(llvm_global, llvm_func);
                },
                .global_ref => |gid| {
                    const target = self.global_map.get(gid.index()) orelse {
                        std.debug.print("error: global '{s}' references an unavailable global initializer target\n", .{self.ir_mod.types.getString(global.name)});
                        self.comptime_failed = true;
                        continue;
                    };
                    c.LLVMSetInitializer(llvm_global, target);
                },
                else => continue,
            }
        }
    }

    /// Fill every comptime-backed global with its evaluated result.
    fn initComptimeGlobals(self: *LLVMEmitter) void {
        for (self.pending_comptime_inits.items) |pending| {
            const llvm_global = self.global_map.get(pending.global_index) orelse continue;
            const value = self.valueToLLVMConst(pending.value, pending.ty, pending.name);
            self.global_map.put(pending.global_index, self.initializeGlobal(llvm_global, value, pending.ty)) catch {};
        }
    }

    /// The anonymous image global backing an escaped comptime temporary, minted
    /// once per object: two handles that shared the VM object get this same
    /// global, so the borrow they had at compile time survives the escape. The
    /// storage is WRITABLE — an escaped temporary is literal-class static data
    /// that belongs to no allocator, not a constant. The global is created
    /// before its initializer is serialized, so a referent that points back at
    /// itself resolves to the symbol already in hand.
    fn imageObjectGlobal(self: *LLVMEmitter, obj: *const Value.ImageObject, global_name: []const u8) c.LLVMValueRef {
        const key = @intFromPtr(obj);
        if (self.image_globals.get(key)) |g| return g;
        const llvm_ty = self.toLLVMType(obj.ty);
        var name_buf: [64]u8 = undefined;
        const name = std.fmt.bufPrintZ(&name_buf, "__sx_ct_obj.{d}", .{self.image_globals.count()}) catch "__sx_ct_obj";
        const llvm_global = c.LLVMAddGlobal(self.llvm_module, llvm_ty, name.ptr);
        c.LLVMSetLinkage(llvm_global, c.LLVMInternalLinkage);
        self.image_globals.put(key, llvm_global) catch {};
        const value = self.valueToLLVMConst(obj.value, obj.ty, global_name);
        const initialized = self.initializeGlobal(llvm_global, value, obj.ty);
        self.image_globals.put(key, initialized) catch {};
        return initialized;
    }

    /// Read `len` bytes from `addr` in the current process. Used to lift
    /// comptime-evaluated heap data into a static binary constant — the
    /// interp ran in this process, so any libc-malloc'd buffer it
    /// produced is still mapped and readable. Returns `null` on a
    /// null/zero address (callers handle empty-slice as a special case
    /// before calling this).
    fn readHostBytes(addr: usize, len: usize) ?[]const u8 {
        if (addr == 0) return null;
        const ptr: [*]const u8 = @ptrFromInt(addr);
        return ptr[0..len];
    }

    /// Record that a global initializer could not be serialized to a valid
    /// static constant: set the halt flag (the driver aborts with a non-zero
    /// exit after `emit()`) and return an `undef` placeholder so in-process
    /// LLVM module construction can finish without tripping over an invalid
    /// value before the halt is observed. The placeholder is never shipped —
    /// `comptime_failed` guarantees we stop before object emission / JIT.
    fn failGlobalInit(self: *LLVMEmitter, llvm_ty: c.LLVMTypeRef) c.LLVMValueRef {
        self.comptime_failed = true;
        return c.LLVMGetUndef(llvm_ty);
    }

    /// Serialize an interp `Value` to an LLVM constant for use as a static
    /// global initializer. `ty` is the IR-level type of the destination;
    /// the LLVM type is derived from it. `interp` gives access to the
    /// interpreter's heap so heap_ptr values can be walked. `global_name`
    /// is included in any diagnostic the path produces so the user can
    /// locate the offending `@run` site.
    ///
    /// On bail, prints the diagnostic and routes through `failGlobalInit`
    /// (sets `comptime_failed`, returns `undef`): the in-process module
    /// finishes constructing, but the driver halts with a non-zero exit
    /// before object emission / JIT, so the placeholder never ships.
    pub fn valueToLLVMConst(
        self: *LLVMEmitter,
        val: Value,
        ty: TypeId,
        global_name: []const u8,
    ) c.LLVMValueRef {
        const llvm_ty = self.toLLVMType(ty);
        return switch (val) {
            .int => |v| c.LLVMConstInt(llvm_ty, @bitCast(v), 1),
            .float => |v| c.LLVMConstReal(llvm_ty, v),
            .boolean => |v| c.LLVMConstInt(llvm_ty, @intFromBool(v), 0),
            .null_val => self.nullConstOf(ty),
            .void_val, .undef => c.LLVMGetUndef(llvm_ty),
            // A `Type` value is its TypeId in a word, the same handle runtime
            // code carries.
            .type_tag => |tid| c.LLVMConstInt(llvm_ty, @intCast(tid.index()), 0),
            // An escaped function reference IS its symbol.
            .func_ref => |fid| self.func_map.get(fid.index()) orelse blk: {
                std.debug.print(
                    "error: comptime init of '{s}' produced a reference to function '{s}', which has no declaration\n",
                    .{ global_name, self.ir_mod.types.getString(self.ir_mod.getFunction(fid).name) },
                );
                break :blk self.failGlobalInit(llvm_ty);
            },
            .image_ref => |ref| self.imageRefConst(ref, global_name, llvm_ty),
            .string => |s| self.constStringAt(llvm_ty, s),
            .aggregate => |fields| self.serializeAggregateValue(fields, ty, global_name),
            // The remaining Value variants cannot become static binary
            // constants outside of a fat-pointer aggregate. Bail loudly.
            // (`heap_ptr` / `byte_ptr` are handled inside
            // `serializeAggregateValue` when they appear in a string or
            // slice fat-pointer's data field.)
            .heap_ptr, .byte_ptr, .slot_ptr, .closure => blk: {
                std.debug.print(
                    "error: comptime init of '{s}' produced a {s} value, which cannot be serialized as a static constant\n",
                    .{ global_name, @tagName(val) },
                );
                break :blk self.failGlobalInit(llvm_ty);
            },
        };
    }

    /// An escaped referent: the declared global it relocates to, the part of
    /// one it points into, or the anonymous image global minted for a
    /// comptime temporary.
    fn imageRefConst(self: *LLVMEmitter, ref: Value.ImageRef, global_name: []const u8, llvm_ty: c.LLVMTypeRef) c.LLVMValueRef {
        return switch (ref) {
            .global => |gid| self.global_map.get(gid.index()) orelse blk: {
                std.debug.print(
                    "error: comptime init of '{s}' relocates to global '{s}', which is not emitted\n",
                    .{ global_name, self.ir_mod.types.getString(self.ir_mod.globals.items[gid.index()].name) },
                );
                break :blk self.failGlobalInit(llvm_ty);
            },
            .member => |m| self.globalMemberAddress(m, global_name, llvm_ty),
            .object => |obj| self.imageObjectGlobal(obj, global_name),
        };
    }

    /// The address of the part of a global that `member.path` reaches: the
    /// global plus the offset its members add up to in the target's layout.
    fn globalMemberAddress(self: *LLVMEmitter, member: Value.Member, global_name: []const u8, llvm_ty: c.LLVMTypeRef) c.LLVMValueRef {
        const global = self.global_map.get(member.global.index()) orelse {
            std.debug.print(
                "error: comptime init of '{s}' relocates into global '{s}', which is not emitted\n",
                .{ global_name, self.ir_mod.types.getString(self.ir_mod.globals.items[member.global.index()].name) },
            );
            return self.failGlobalInit(llvm_ty);
        };
        const offset = member.offsetIn(&self.ir_mod.types, self.ir_mod.globals.items[member.global.index()].ty);
        var indices = [_]c.LLVMValueRef{c.LLVMConstInt(self.cached_i64, offset, 0)};
        return c.LLVMConstInBoundsGEP2(self.cached_i8, global, &indices, indices.len);
    }

    /// Serializes an aggregate value against an IR TypeId for
    /// `valueToLLVMConst`. Splits on the type:
    ///
    ///   - `string` / `slice` — fat pointer `{ data, len }`. The data
    ///     field can be a heap_ptr (interp-managed memory), byte_ptr
    ///     (raw host address), int (same), or string literal. The len
    ///     field is consulted to know how many bytes to capture from
    ///     the data. Bytes are emitted as a private global byte array
    ///     and the aggregate constant points at it.
    ///   - `struct` — walk the IR field types in lockstep with the
    ///     value fields; recurse per field with its declared TypeId.
    ///   - `array` — walk elements with the array's element TypeId.
    fn serializeAggregateValue(
        self: *LLVMEmitter,
        fields: []const Value,
        ty: TypeId,
        global_name: []const u8,
    ) c.LLVMValueRef {
        const llvm_ty = self.toLLVMType(ty);

        // Fat-pointer types: extract len, then read bytes from the data
        // field's address (whatever flavour the interp produced for it).
        const is_fat_pointer = switch (self.ir_mod.types.get(ty)) {
            .slice => true,
            else => false,
        };
        if (is_fat_pointer and fields.len == 2) {
            const data = fields[0];
            const len_i = fields[1].asInt() orelse {
                std.debug.print(
                    "error: comptime init of '{s}' produced a fat-pointer aggregate whose len field is not an integer\n",
                    .{global_name},
                );
                return self.failGlobalInit(llvm_ty);
            };
            const len: usize = @intCast(len_i);
            const len_ty = self.ir_mod.types.lenTypeOf(ty);

            if (data == .image_ref) {
                var flds = [_]c.LLVMValueRef{
                    self.imageRefConst(data.image_ref, global_name, self.cached_ptr),
                    c.LLVMConstInt(self.toLLVMType(len_ty), len, 0),
                };
                return c.LLVMConstStructInContext(self.context, &flds, 2, 0);
            }

            const bytes_opt: ?[]const u8 = switch (data) {
                .byte_ptr => |addr| readHostBytes(addr, len),
                .int => |v| blk: {
                    if (v == 0 and len == 0) break :blk &.{}; // empty slice
                    if (v == 0) break :blk null;
                    break :blk readHostBytes(@as(usize, @bitCast(v)), len);
                },
                .string => |s| if (len <= s.len) s[0..len] else null,
                else => null,
            };

            const bytes = bytes_opt orelse {
                std.debug.print(
                    "error: comptime init of '{s}' produced a fat-pointer aggregate whose data field ({s}) cannot be resolved to {} bytes — needs Phase 1.4a heap-walk for this shape\n",
                    .{ global_name, @tagName(data), len },
                );
                return self.failGlobalInit(llvm_ty);
            };

            // A narrow `Len` makes the header `{ptr, Len}`, not the shared
            // `{ptr, i64}` string layout.
            if (len_ty != .i64) {
                var flds = [_]c.LLVMValueRef{
                    self.emitConstBytesGlobal(bytes),
                    c.LLVMConstInt(self.toLLVMType(len_ty), bytes.len, 0),
                };
                return c.LLVMConstStructInContext(self.context, &flds, 2, 0);
            }
            return self.emitConstStringGlobal(bytes);
        }

        // Generic struct: walk IR fields by their declared TypeIds.
        if (!ty.isBuiltin()) {
            const info = self.ir_mod.types.get(ty);
            if (info == .@"struct") {
                const ir_fields = info.@"struct".fields;
                if (ir_fields.len != fields.len) {
                    std.debug.print(
                        "error: comptime init of '{s}' produced aggregate with {} fields but struct '{s}' expects {}\n",
                        .{ global_name, fields.len, self.ir_mod.types.getString(info.@"struct".name), ir_fields.len },
                    );
                    return self.failGlobalInit(llvm_ty);
                }
                const field_vals = self.alloc.alloc(c.LLVMValueRef, fields.len) catch unreachable;
                defer self.alloc.free(field_vals);
                const offsets = self.alloc.alloc(usize, fields.len) catch unreachable;
                defer self.alloc.free(offsets);
                var exact = true;
                for (ir_fields, fields, field_vals, offsets, 0..) |ir_field, fv, *out, *offset, i| {
                    out.* = self.valueToLLVMConst(fv, ir_field.ty, global_name);
                    offset.* = self.ir_mod.types.memberOffsetBytes(ty, @intCast(i)).?;
                    if (c.LLVMTypeOf(out.*) != c.LLVMStructGetTypeAtIndex(llvm_ty, @intCast(i))) exact = false;
                }
                if (!exact) return self.packedConst(field_vals, offsets, self.ir_mod.types.typeSizeBytes(ty));
                return c.LLVMConstNamedStruct(llvm_ty, field_vals.ptr, @intCast(field_vals.len));
            }
            if (info == .array) {
                const elem_ty = info.array.element;
                const llvm_elem_ty = self.toLLVMType(elem_ty);
                const elem_vals = self.alloc.alloc(c.LLVMValueRef, fields.len) catch unreachable;
                defer self.alloc.free(elem_vals);
                const offsets = self.alloc.alloc(usize, fields.len) catch unreachable;
                defer self.alloc.free(offsets);
                var exact = true;
                for (fields, elem_vals, offsets, 0..) |fv, *out, *offset, i| {
                    out.* = self.valueToLLVMConst(fv, elem_ty, global_name);
                    offset.* = i * self.ir_mod.types.typeSizeBytes(elem_ty);
                    if (c.LLVMTypeOf(out.*) != llvm_elem_ty) exact = false;
                }
                if (!exact) return self.packedConst(elem_vals, offsets, self.ir_mod.types.typeSizeBytes(ty));
                return c.LLVMConstArray2(llvm_elem_ty, elem_vals.ptr, @intCast(elem_vals.len));
            }
            if (info == .vector) {
                const elem_ty = info.vector.element;
                const elem_vals = self.alloc.alloc(c.LLVMValueRef, fields.len) catch unreachable;
                defer self.alloc.free(elem_vals);
                for (fields, elem_vals) |fv, *out| {
                    out.* = if (elem_ty == .bool)
                        c.LLVMConstInt(self.cached_i8, @intFromBool(fv.asBool() orelse false), 0)
                    else
                        self.valueToLLVMConst(fv, elem_ty, global_name);
                }
                return c.LLVMConstVector(elem_vals.ptr, @intCast(elem_vals.len));
            }
            if (info == .@"enum" and info.@"enum".layout == null) return self.variantConst(info.@"enum", ty, fields, global_name);
            if (info == .@"error") return self.channelConst(ty, fields, global_name);
            if (info == .@"union") return self.unionConst(ty, fields, global_name);
            // Only a flag-shaped optional reaches here as an aggregate: the VM
            // bridges a pointer-word one as the child's own Value and a
            // high-bit one as its storage word. The `{ payload, i1 }`
            // `toLLVMType` builds for it is anonymous.
            if (info == .optional) {
                if (fields.len != 2) {
                    std.debug.print(
                        "error: comptime init of '{s}' produced an optional aggregate with {} fields (expected 2: payload, has_value)\n",
                        .{ global_name, fields.len },
                    );
                    return self.failGlobalInit(llvm_ty);
                }
                const payload = self.valueToLLVMConst(fields[0], info.optional.child, global_name);
                const has = self.valueToLLVMConst(fields[1], .bool, global_name);
                var ofields = [_]c.LLVMValueRef{ payload, has };
                if (c.LLVMTypeOf(payload) != self.toLLVMType(info.optional.child)) {
                    const offsets = [_]usize{ 0, self.ir_mod.types.typeSizeBytes(info.optional.child) };
                    return self.packedConst(&ofields, &offsets, self.ir_mod.types.typeSizeBytes(ty));
                }
                return c.LLVMConstStructInContext(self.context, &ofields, 2, 0);
            }
            if (info == .failable) {
                const slot_types = self.ir_mod.types.failableAbiTypes(info.failable, self.alloc);
                defer self.alloc.free(slot_types);
                const slot_vals = self.alloc.alloc(c.LLVMValueRef, fields.len) catch unreachable;
                defer self.alloc.free(slot_vals);
                for (slot_types, fields, slot_vals) |slot_ty, fv, *out| out.* = self.valueToLLVMConst(fv, slot_ty, global_name);
                return c.LLVMConstStructInContext(self.context, slot_vals.ptr, @intCast(slot_vals.len), 0);
            }
        }

        std.debug.print(
            "error: comptime init of '{s}' produced an aggregate but the destination type ({s}) is neither struct, array, string, nor slice\n",
            .{ global_name, self.ir_mod.types.typeName(ty) },
        );
        return self.failGlobalInit(llvm_ty);
    }

    /// A payload-carrying enum's `{ tag, payload }` value as a constant: the
    /// tag word, the payload of the variant it selects at the payload offset,
    /// and zero bytes to the enum's size. A variant with a payload is a
    /// packed struct of those parts, not the enum's `{ header, payload words }`.
    fn variantConst(self: *LLVMEmitter, e: TypeInfo.EnumInfo, ty: TypeId, fields: []const Value, global_name: []const u8) c.LLVMValueRef {
        const llvm_ty = self.toLLVMType(ty);
        const tag = if (fields.len == 2) fields[0].asInt() else null;
        const index = if (tag) |t| for (0..e.variants.len) |i| {
            if (self.ir_mod.types.memberValue(ty, @intCast(i)) == t) break i;
        } else null else null;
        const variant = index orelse {
            std.debug.print(
                "error: comptime init of '{s}' produced a '{s}' value whose tag names no variant\n",
                .{ global_name, self.ir_mod.types.typeName(ty) },
            );
            return self.failGlobalInit(llvm_ty);
        };
        const tag_const = c.LLVMConstInt(c.LLVMStructGetTypeAtIndex(llvm_ty, 0), @bitCast(tag.?), 1);
        const payload_ty = e.variants[variant].payload;
        if (payload_ty == .void) {
            var parts = [_]c.LLVMValueRef{ tag_const, c.LLVMConstNull(c.LLVMStructGetTypeAtIndex(llvm_ty, 1)) };
            return c.LLVMConstStructInContext(self.context, &parts, 2, 0);
        }
        const parts = [_]c.LLVMValueRef{ tag_const, self.valueToLLVMConst(fields[1], payload_ty, global_name) };
        const offsets = [_]usize{ 0, self.ir_mod.types.payloadOffset(e) };
        return self.packedConst(&parts, &offsets, self.ir_mod.types.typeSizeBytes(ty));
    }

    /// A payload-carrying channel's `{ member, payload }` value as a constant:
    /// the member word, the member's payload in the area after it, and zero
    /// bytes to the channel's size.
    fn channelConst(self: *LLVMEmitter, ty: TypeId, fields: []const Value, global_name: []const u8) c.LLVMValueRef {
        const llvm_ty = self.toLLVMType(ty);
        const member: u32 = @intCast(fields[0].int);
        const member_const = c.LLVMConstInt(self.cached_i32, member, 0);
        const payload_ty = self.ir_mod.types.memberPayload(member);
        if (payload_ty == .void) {
            var parts = [_]c.LLVMValueRef{ member_const, c.LLVMConstNull(c.LLVMStructGetTypeAtIndex(llvm_ty, 1)) };
            return c.LLVMConstStructInContext(self.context, &parts, 2, 0);
        }
        const parts = [_]c.LLVMValueRef{ member_const, self.valueToLLVMConst(fields[1], payload_ty, global_name) };
        const offsets = [_]usize{ 0, 4 };
        return self.packedConst(&parts, &offsets, self.ir_mod.types.typeSizeBytes(ty));
    }

    /// A union's value, its bytes, as a packed constant of the union's size.
    fn unionConst(self: *LLVMEmitter, ty: TypeId, fields: []const Value, global_name: []const u8) c.LLVMValueRef {
        const size = self.ir_mod.types.typeSizeBytes(ty);
        if (fields.len != size) {
            std.debug.print(
                "error: comptime init of '{s}' produced a '{s}' of {} bytes, and the target's is {} bytes\n",
                .{ global_name, self.ir_mod.types.typeName(ty), fields.len, size },
            );
            return self.failGlobalInit(self.toLLVMType(ty));
        }
        const bytes = self.alloc.alloc(c.LLVMValueRef, size) catch unreachable;
        defer self.alloc.free(bytes);
        for (fields, bytes) |field, *byte| byte.* = c.LLVMConstInt(self.cached_i8, @bitCast(field.int), 0);
        const parts = [_]c.LLVMValueRef{c.LLVMConstArray2(self.cached_i8, bytes.ptr, size)};
        return self.packedConst(&parts, &.{0}, size);
    }

    /// A packed constant of `size` bytes holding each part at its offset,
    /// zero bytes between: the constant of a value one of whose parts has a
    /// type other than the part type its own LLVM type states.
    fn packedConst(self: *LLVMEmitter, parts: []const c.LLVMValueRef, offsets: []const usize, size: usize) c.LLVMValueRef {
        const dl = c.LLVMGetModuleDataLayout(self.llvm_module);
        var elems = std.ArrayList(c.LLVMValueRef).empty;
        defer elems.deinit(self.alloc);
        var at: usize = 0;
        for (parts, offsets) |part, offset| {
            if (offset > at) elems.append(self.alloc, self.zeroBytes(offset - at)) catch unreachable;
            elems.append(self.alloc, part) catch unreachable;
            at = offset + c.LLVMABISizeOfType(dl, c.LLVMTypeOf(part));
        }
        if (size > at) elems.append(self.alloc, self.zeroBytes(size - at)) catch unreachable;
        return c.LLVMConstStructInContext(self.context, elems.items.ptr, @intCast(elems.items.len), 1);
    }

    fn zeroBytes(self: *LLVMEmitter, n: usize) c.LLVMValueRef {
        return c.LLVMConstNull(c.LLVMArrayType2(self.cached_i8, n));
    }

    /// Give `global` the initializer `value`. A value whose type is not the
    /// global's own, a packed struct of the same layout, moves the global to
    /// one of the value's type, which takes over its name, attributes and
    /// uses at the alignment of `ty`.
    fn initializeGlobal(self: *LLVMEmitter, global: c.LLVMValueRef, value: c.LLVMValueRef, ty: TypeId) c.LLVMValueRef {
        if (c.LLVMTypeOf(value) == c.LLVMGlobalGetValueType(global)) {
            c.LLVMSetInitializer(global, value);
            return global;
        }
        const moved = c.LLVMAddGlobal(self.llvm_module, c.LLVMTypeOf(value), "");
        c.LLVMSetLinkage(moved, c.LLVMGetLinkage(global));
        c.LLVMSetThreadLocal(moved, c.LLVMIsThreadLocal(global));
        c.LLVMSetGlobalConstant(moved, c.LLVMIsGlobalConstant(global));
        if (c.LLVMGetSection(global)) |section| c.LLVMSetSection(moved, section);
        const dl = c.LLVMGetModuleDataLayout(self.llvm_module);
        const alignment: c_uint = @intCast(@max(self.ir_mod.types.typeAlignBytes(ty), c.LLVMABIAlignmentOfType(dl, c.LLVMGlobalGetValueType(global))));
        c.LLVMSetAlignment(moved, @max(alignment, c.LLVMGetAlignment(global)));
        c.LLVMSetInitializer(moved, value);
        c.LLVMReplaceAllUsesWith(global, moved);
        var len: usize = 0;
        const name = self.alloc.dupe(u8, c.LLVMGetValueName2(global, &len)[0..len]) catch unreachable;
        defer self.alloc.free(name);
        c.LLVMDeleteGlobal(global);
        c.LLVMSetValueName2(moved, name.ptr, name.len);
        return moved;
    }

    // ── Function declaration ────────────────────────────────────────

    fn declareFunction(self: *LLVMEmitter, func: *const Function, func_idx: u32) void {
        const name = self.ir_mod.types.getString(func.name);

        // Not reachable from the binary: declaring it would leave a `declare`
        // with no `define`, which fails LLVM verification. Nothing the binary can
        // reach refers to it, so there is nothing to declare it for.
        if (self.reach) |r| {
            if (!r.emits(ir_inst.FuncId.fromIndex(func_idx))) {
                if (func.section) |section| if (func.linkage != .external)
                    self.warnDroppedSection(func.site, "function", name, section);
                return;
            }
        }

        // An intrinsic has no symbol: it folded to a constant, lowered to ops, or
        // is serviced by the comptime VM. Declaring one emits a `declare` nothing
        // can ever call — and since std/core.sx is in every module's graph, that
        // dead declaration would land in every module. Emit nothing, and register
        // nothing in func_map: a call that reached here would be a lowering bug,
        // and an absent entry surfaces it instead of resolving to a dead symbol.
        if (func.intrinsic != null) return;
        // An `@intrinsic` declaration has no symbol of its own: a call of it
        // calls the LLVM intrinsic.
        if (func.llvm_intrinsic != null) return;

        // Skip builtins that are declared via getOrDeclare* with correct C-compatible types.
        // The IR lowering creates extern stubs with IR types (e.g. memset → void return),
        // but the C ABI may differ (memset returns ptr). Let getOrDeclare* handle these.
        if (func.is_extern and isBuiltinLibcName(name)) {
            // Still register in func_map so call resolution works
            const builtin_fn = self.getOrDeclareBuiltinByName(name);
            if (builtin_fn) |bf| {
                self.func_map.put(func_idx, bf) catch unreachable;
                return;
            }
        }

        const is_main = std.mem.eql(u8, name, "main");

        // main always returns i32 at the LLVM level (JIT expects it)
        const raw_ret_ty = self.toLLVMType(func.ret);
        const c_abi = self.cAbiOf(func.call_conv, func.is_extern);
        // The caller allocates the result, passes its address as a hidden
        // first argument with `sret(<T>)`, and the function writes through it
        // and returns void.
        const uses_sret = !is_main and self.returnsThroughSret(func.ret, c_abi, func.is_extern);
        const ret_ty = if (is_main) self.cached_i32 else if (uses_sret) self.cached_void else if (c_abi) |abi| abi.abiCoerceParamTypeEx(func.ret, raw_ret_ty, func.is_extern) else raw_ret_ty;

        // Build parameter types.
        // C ABI (extern / @abi(.c)): full size-bucket coercion (string→ptr, ≤8→i64, …).
        // Default sx ABI: still pack ≤8-byte non-HFA structs into i64 so AArch64
        // does not expand `{i8×4}` (e.g. Color) into four i8 args that mis-spill
        // when a second such param overflows the integer registers. A
        // memory-resident param is the address of its storage in both.
        // When uses_sret, prepend the sret pointer at index 0. A `void` param
        // has no slot.
        const sret_offset: usize = if (uses_sret) 1 else 0;
        const passed = passedParamCount(func.params);
        const param_count: c_uint = @intCast(passed + sret_offset);
        const param_types = self.alloc.alloc(c.LLVMTypeRef, passed + sret_offset) catch unreachable;
        defer self.alloc.free(param_types);
        const byval_types = self.alloc.alloc(?c.LLVMTypeRef, passed) catch unreachable;
        defer self.alloc.free(byval_types);
        if (uses_sret) param_types[0] = self.cached_ptr;
        var reg_budget = self.abiLowering().initRegBudget(uses_sret);
        var slot: usize = 0;
        for (func.params) |param| {
            if (param.ty == .void) continue;
            const llvm_ty = self.toLLVMType(param.ty);
            byval_types[slot] = null;
            if (c_abi) |abi| {
                const cross = abi.classifyParam(param.ty, llvm_ty, func.is_extern, &reg_budget);
                param_types[slot + sret_offset] = cross.llvmType(self.cached_ptr);
                if (cross == .indirect) byval_types[slot] = llvm_ty;
            } else {
                param_types[slot + sret_offset] = self.abiCoerceDefaultParamType(param.ty, llvm_ty);
            }
            slot += 1;
        }

        const is_var_arg: c_int = if (func.is_c_variadic) 1 else 0;
        const fn_type = c.LLVMFunctionType(ret_ty, param_types.ptr, param_count, is_var_arg);
        const symbol = if (func.linkage == .external)
            self.alloc.dupeZ(u8, name) catch unreachable
        else
            self.internalSymbol(name);
        defer self.alloc.free(symbol);

        const llvm_func = if (func.linkage == .external)
            self.cFunction(symbol, fn_type)
        else
            c.LLVMAddFunction(self.llvm_module, symbol.ptr, fn_type);

        // sret(<RetType>) attribute on the prepended pointer param.
        // LLVMAttributeIndex 1 = first parameter (0 = return value).
        if (uses_sret) {
            const sret_kind = c.LLVMGetEnumAttributeKindForName("sret", 4);
            const sret_attr = c.LLVMCreateTypeAttribute(self.context, sret_kind, raw_ret_ty);
            const param1_idx: c.LLVMAttributeIndex = @bitCast(@as(i32, 1));
            c.LLVMAddAttributeAtIndex(llvm_func, param1_idx, sret_attr);
        }
        if (c_abi != null and c_abi.?.usesLlvmByvalAttr()) {
            for (byval_types, 0..) |maybe_raw, j| {
                const raw_ty = maybe_raw orelse continue;
                self.markByvalParam(llvm_func, @intCast(j + sret_offset + 1), raw_ty);
            }
        }

        // Set linkage. Every function that reaches here is runtime-reachable (the
        // gate above returned for the rest), so each has a body to define.
        switch (func.linkage) {
            .external => c.LLVMSetLinkage(llvm_func, c.LLVMExternalLinkage),
            .internal => c.LLVMSetLinkage(llvm_func, c.LLVMInternalLinkage),
            .private => c.LLVMSetLinkage(llvm_func, c.LLVMPrivateLinkage),
        }
        if (func.alignment) |alignment| c.LLVMSetAlignment(llvm_func, alignment);
        if (func.section) |section| {
            self.setSection(llvm_func, section, func.site);
            if (func.linkage == .external) self.llvm_used.append(self.alloc, llvm_func) catch unreachable;
        }

        if (func.call_conv.isC()) c.LLVMSetFunctionCallConv(llvm_func, llvmCallConv(func.call_conv));

        // Add frame-pointer and nounwind attributes for correct ARM64 codegen
        {
            const func_idx_attr: c.LLVMAttributeIndex = @bitCast(@as(i32, -1));
            if (func.is_naked) {
                // `@abi(.naked)`: emit via LLVM's `naked` attribute — the backend
                // emits the body verbatim (our inline asm + its own `ret`) with
                // NO prologue/epilogue/frame. Do NOT request `frame-pointer`
                // (incompatible with a frameless function). `noinline` keeps the
                // asm body out of a framed caller; `nounwind` — naked asm never
                // unwinds. See Function.is_naked.
                const naked_id = c.LLVMGetEnumAttributeKindForName("naked", 5);
                c.LLVMAddAttributeAtIndex(llvm_func, func_idx_attr, c.LLVMCreateEnumAttribute(self.context, naked_id, 0));
                const noinline_id = c.LLVMGetEnumAttributeKindForName("noinline", 8);
                c.LLVMAddAttributeAtIndex(llvm_func, func_idx_attr, c.LLVMCreateEnumAttribute(self.context, noinline_id, 0));
                const nounwind_id = c.LLVMGetEnumAttributeKindForName("nounwind", 8);
                c.LLVMAddAttributeAtIndex(llvm_func, func_idx_attr, c.LLVMCreateEnumAttribute(self.context, nounwind_id, 0));
            } else {
                const fp_kind = "frame-pointer";
                const fp_val = "all";
                const fp_attr = c.LLVMCreateStringAttribute(
                    self.context,
                    fp_kind.ptr,
                    @intCast(fp_kind.len),
                    fp_val.ptr,
                    @intCast(fp_val.len),
                );
                c.LLVMAddAttributeAtIndex(llvm_func, func_idx_attr, fp_attr);

                // Add nounwind
                const nounwind_id = c.LLVMGetEnumAttributeKindForName("nounwind", 8);
                const nounwind_attr = c.LLVMCreateEnumAttribute(self.context, nounwind_id, 0);
                c.LLVMAddAttributeAtIndex(llvm_func, func_idx_attr, nounwind_attr);
            }
            if (func.cpu_features.len > 0) {
                const value = self.enabledTargetFeatures(func.cpu_features);
                defer self.alloc.free(value);
                const key = "target-features";
                c.LLVMAddAttributeAtIndex(llvm_func, func_idx_attr, c.LLVMCreateStringAttribute(self.context, key.ptr, key.len, value.ptr, @intCast(value.len)));
            }
        }

        // On AArch64 and Win64, an indirect C-ABI aggregate passes as a plain
        // pointer in a register (no LLVM `byval`). On System V AMD64 it carries
        // `byval(<T>) align N` above so LLVM copies it on the stack.

        self.func_map.put(func_idx, llvm_func) catch unreachable;
    }

    // ── Function body emission ──────────────────────────────────────

    fn emitFunction(self: *LLVMEmitter, func: *const Function, func_idx: u32) void {
        const llvm_func = self.func_map.get(func_idx) orelse unreachable;
        const name = self.ir_mod.types.getString(func.name);
        self.current_func_is_main = std.mem.eql(u8, name, "main");
        self.current_func_idx = func_idx;
        // Source file for span resolution — needed by `.trace_frame` even when
        // DWARF is off (traces gate on opt level only, not on a source map).
        self.current_func_file = func.source_file orelse self.main_file;
        self.current_func_lines = null;

        // DWARF: describe this function and make it the scope for the
        // per-instruction locations set in emitInst (no-op if off).
        self.debugInfo().beginFunctionDebug(func, llvm_func, name);

        // Clear ref_map and pre-map parameter refs
        self.ref_map.clearRetainingCapacity();
        self.ref_counter = 0;

        // Refs 0..N-1 are function parameters (matching the IR convention).
        // An sret function's LLVM signature carries the hidden out-pointer at
        // slot 0 (declareFunction's sret_offset), so IR param i is LLVM param
        // i+1 — mapping without the shift would hand the body the sret
        // pointer as its first argument. Must mirror declareFunction's
        // classification exactly. A `void` param has no LLVM param.
        const c_abi_sig = self.cAbiOf(func.call_conv, func.is_extern);
        const fn_uses_sret = !self.current_func_is_main and self.returnsThroughSret(func.ret, c_abi_sig, func.is_extern);
        self.indexRefTypes(func);
        self.undef_refs.clearRetainingCapacity();
        self.param_slots.clearRetainingCapacity();
        var llvm_param: usize = if (fn_uses_sret) 1 else 0;
        for (func.params) |param| {
            if (param.ty == .void) {
                self.mapRef(self.undefOf(.void));
                continue;
            }
            self.mapRef(c.LLVMGetParam(llvm_func, @intCast(llvm_param)));
            llvm_param += 1;
        }

        // A block the entry cannot reach is never emitted: a folded probe's
        // dead arm names a (protocol, concrete) pair that has no tag.
        const reachable = self.reachableBlocks(func);
        defer self.alloc.free(reachable);

        // Create all basic blocks first (so branches can reference them)
        for (func.blocks.items, 0..) |block, bi| {
            if (!reachable[bi]) continue;
            const block_name = self.ir_mod.types.getString(block.name);
            const block_name_z = self.alloc.dupeZ(u8, block_name) catch unreachable;
            defer self.alloc.free(block_name_z);
            const bb = c.LLVMAppendBasicBlockInContext(self.context, llvm_func, block_name_z.ptr);
            const block_key = makeBlockKey(func_idx, @intCast(bi));
            self.block_map.put(block_key, bb) catch unreachable;
        }

        // A byval param arrives as a pointer to the callee's copy. A
        // memory-resident one IS that storage; any other is loaded at entry.
        if (c_abi_sig != null and func.blocks.items.len > 0) {
            const abi = c_abi_sig.?;
            const entry_key = makeBlockKey(func_idx, 0);
            const entry_bb = self.block_map.get(entry_key) orelse unreachable;
            c.LLVMPositionBuilderAtEnd(self.builder, entry_bb);
            var reg_budget = abi.initRegBudget(fn_uses_sret);
            for (func.params, 0..) |param, pi| {
                if (param.ty == .void) continue;
                const raw_llvm_ty = self.toLLVMType(param.ty);
                const cross = abi.classifyParam(param.ty, raw_llvm_ty, func.is_extern, &reg_budget);
                if (!self.isMemoryResident(param.ty) and cross == .indirect) {
                    const ptr_val = self.ref_map.get(@intCast(pi)).?;
                    const loaded = c.LLVMBuildLoad2(self.builder, raw_llvm_ty, ptr_val, "byval.load");
                    self.ref_map.put(@intCast(pi), loaded) catch unreachable;
                }
            }
        }

        // A param the ABI passes as another LLVM type reads back as its own
        // type at entry. A memory-resident param is the address of its storage.
        if (func.blocks.items.len > 0) {
            const entry_bb = self.block_map.get(makeBlockKey(func_idx, 0)) orelse unreachable;
            c.LLVMPositionBuilderAtEnd(self.builder, entry_bb);
            for (func.params, 0..) |param, pi| {
                if (param.ty == .void or self.isMemoryResident(param.ty)) continue;
                const passed = self.ref_map.get(@intCast(pi)).?;
                const own = self.toLLVMType(param.ty);
                if (c_abi_sig == null and self.holdsWideVector(param.ty)) {
                    self.ref_map.put(@intCast(pi), c.LLVMBuildLoad2(self.builder, own, passed, "wide")) catch unreachable;
                    continue;
                }
                if (c.LLVMTypeOf(passed) != own) self.ref_map.put(@intCast(pi), self.coerceArg(passed, own)) catch unreachable;
            }
        }

        // Clear pending phis for this function
        self.pending_phis.clearRetainingCapacity();
        self.term_block_map.clearRetainingCapacity();

        // Emit instructions for each block — use first_ref to sync ref numbering
        for (func.blocks.items, 0..) |block, bi| {
            if (!reachable[bi]) continue;
            const block_key = makeBlockKey(func_idx, @intCast(bi));
            const bb = self.block_map.get(block_key) orelse unreachable;
            c.LLVMPositionBuilderAtEnd(self.builder, bb);

            // Reset ref_counter to this block's actual starting ref
            // (blocks may not be in emission order due to nested control flow)
            self.ref_counter = block.first_ref;
            self.current_block = &func.blocks.items[bi];

            for (block.insts.items, 0..) |instruction, inst_i| {
                _ = inst_i;
                self.emitInst(&instruction, func_idx);
                if (self.emission_failed) break;
            }

            if (self.emission_failed) break;

            // The terminator may have landed in a later LLVM block than `bb`
            // if an instruction in this IR block expanded into its own sub-CFG.
            // Record where the builder actually is so PHI predecessors point at
            // the block that holds the branch, not the block we started in.
            self.term_block_map.put(block_key, c.LLVMGetInsertBlock(self.builder)) catch unreachable;
        }

        // Fixup PHI nodes: scan all blocks for branches that pass args
        if (!self.emission_failed) self.fixupPhiNodes(func, func_idx);

        // DWARF: leave no stale location for the next function.
        self.debugInfo().endFunctionDebug();
    }

    /// Build an alloca in the current function's ENTRY block, not at the
    /// builder's position. An alloca executed inside a loop body allocates
    /// fresh stack on every iteration (LLVM only reclaims at `ret`), so any
    /// alloca reachable per-instruction must be hoisted here; only entry-block
    /// allocas are static frame slots (and mem2reg-promotable). Insertion goes
    /// after existing entry allocas; the builder position is restored.
    pub fn buildEntryAlloca(self: *LLVMEmitter, ty: c.LLVMTypeRef, name: [*:0]const u8) c.LLVMValueRef {
        const cur_bb = c.LLVMGetInsertBlock(self.builder);
        const func = c.LLVMGetBasicBlockParent(cur_bb);
        const entry_bb = c.LLVMGetEntryBasicBlock(func);
        if (entry_bb == cur_bb) {
            return c.LLVMBuildAlloca(self.builder, ty, name);
        }
        // Positioning before an instruction takes that instruction's debug
        // location, so the builder's own is put back with its position.
        const loc = c.LLVMGetCurrentDebugLocation2(self.builder);
        var insert_before = c.LLVMGetFirstInstruction(entry_bb);
        while (insert_before != null) : (insert_before = c.LLVMGetNextInstruction(insert_before)) {
            if (c.LLVMGetInstructionOpcode(insert_before) != c.LLVMAlloca) break;
        }
        if (insert_before != null) {
            c.LLVMPositionBuilderBefore(self.builder, insert_before);
        } else {
            c.LLVMPositionBuilderAtEnd(self.builder, entry_bb);
        }
        const result = c.LLVMBuildAlloca(self.builder, ty, name);
        c.LLVMPositionBuilderAtEnd(self.builder, cur_bb);
        c.LLVMSetCurrentDebugLocation2(self.builder, loc);
        return result;
    }

    /// The blocks reachable from the entry in compiled code. Caller owns the
    /// slice.
    fn reachableBlocks(self: *LLVMEmitter, func: *const Function) []bool {
        return reachability.compiledBlocks(self.alloc, func) catch @panic("out of memory");
    }

    /// After emitting all blocks, fill in PHI incoming values from branch args.
    fn fixupPhiNodes(self: *LLVMEmitter, func: *const Function, func_idx: u32) void {
        if (self.pending_phis.items.len == 0 and self.param_slots.count() == 0) return;

        for (func.blocks.items, 0..) |block, bi| {
            const src_key = makeBlockKey(func_idx, @intCast(bi));
            // Predecessor is the block the terminator was emitted into, which
            // differs from `block_map[bi]` when an instruction expanded the
            // block into a sub-CFG (string `==`, value `match`, …).
            const src_bb = self.term_block_map.get(src_key) orelse continue;

            // LLVM numbers a terminator's successors: `br`'s then/else in
            // order, a switch's default first and its cases after it.
            for (block.insts.items) |instruction| {
                switch (instruction.op) {
                    .br => |branch| {
                        self.addEdge(func, func_idx, src_bb, 0, branch.target, branch.args);
                    },
                    .cond_br => |cb| {
                        if (reachability.testsComptime(&block, cb.cond)) {
                            self.addEdge(func, func_idx, src_bb, 0, cb.else_target, cb.else_args);
                            continue;
                        }
                        self.addEdge(func, func_idx, src_bb, 0, cb.then_target, cb.then_args);
                        self.addEdge(func, func_idx, src_bb, 1, cb.else_target, cb.else_args);
                    },
                    .switch_br => |sw| {
                        for (sw.cases, 1..) |case, si| {
                            self.addEdge(func, func_idx, src_bb, @intCast(si), case.target, case.args);
                        }
                        self.addEdge(func, func_idx, src_bb, 0, sw.default, sw.default_args);
                    },
                    else => {},
                }
            }
        }
    }

    /// One edge into `target`. A memory-resident parameter owns its storage, so
    /// the edge copies its argument in: on a block of its own, which the
    /// terminator's successor `succ` is redirected to, so no other edge out of
    /// `src_bb` runs the copy.
    fn addEdge(self: *LLVMEmitter, func: *const Function, func_idx: u32, src_bb: c.LLVMBasicBlockRef, succ: c_uint, target: BlockId, args: []const Ref) void {
        const params = func.blocks.items[target.index()].params;
        var resident = false;
        for (args, 0..) |_, pi| {
            if (pi < params.len and self.isMemoryResident(params[pi])) resident = true;
        }
        if (!resident) return self.addPhiIncoming(target, args, src_bb);

        const target_bb = self.getBlock(func_idx, target);
        const edge_bb = c.LLVMAppendBasicBlockInContext(self.context, c.LLVMGetBasicBlockParent(src_bb), "edge");
        c.LLVMMoveBasicBlockAfter(edge_bb, src_bb);
        c.LLVMSetSuccessor(c.LLVMGetBasicBlockTerminator(src_bb), succ, edge_bb);
        c.LLVMPositionBuilderAtEnd(self.builder, edge_bb);

        // An argument inside another of `target`'s parameter slots would be
        // overwritten by that parameter's copy, so it moves to a temporary first.
        const sources = self.alloc.alloc(c.LLVMValueRef, args.len) catch unreachable;
        defer self.alloc.free(sources);
        for (args, 0..) |arg, pi| {
            sources[pi] = null;
            if (pi >= params.len or !self.isMemoryResident(params[pi]) or self.undef_refs.contains(arg.index())) continue;
            const src = self.resolveRef(arg);
            const own = self.blockParamSlot(target, @intCast(pi), params[pi]);
            for (params, 0..) |pty, pj| {
                if (!self.isMemoryResident(pty)) continue;
                const other = self.blockParamSlot(target, @intCast(pj), pty);
                if (other == own and src == own) continue;
                if (!storageWithin(src, other)) continue;
                const tmp = self.residentSlot(params[pi]);
                self.copyResident(tmp, src, params[pi]);
                sources[pi] = tmp;
                break;
            }
            if (sources[pi] == null) sources[pi] = src;
        }
        for (sources, 0..) |src, pi| {
            const from = src orelse continue;
            const own = self.blockParamSlot(target, @intCast(pi), params[pi]);
            if (from != own) self.copyResident(own, from, params[pi]);
        }
        _ = c.LLVMBuildBr(self.builder, target_bb);
        self.addPhiIncoming(target, args, edge_bb);
    }

    /// Whether the address `val` lies inside the storage `slot`: `slot` itself,
    /// a GEP into it, or a select that may yield either.
    fn storageWithin(val: c.LLVMValueRef, slot: c.LLVMValueRef) bool {
        if (val == slot) return true;
        if (c.LLVMIsAGetElementPtrInst(val) != null) return storageWithin(c.LLVMGetOperand(val, 0), slot);
        if (c.LLVMIsASelectInst(val) != null)
            return storageWithin(c.LLVMGetOperand(val, 1), slot) or storageWithin(c.LLVMGetOperand(val, 2), slot);
        return false;
    }

    /// The storage memory-resident parameter `index` of `block` owns.
    pub fn blockParamSlot(self: *LLVMEmitter, block: BlockId, index: u32, ty: TypeId) c.LLVMValueRef {
        const key = makeBlockKey(block.index(), index);
        if (self.param_slots.get(key)) |slot| return slot;
        const slot = self.residentSlot(ty);
        self.param_slots.put(key, slot) catch unreachable;
        return slot;
    }

    fn addPhiIncoming(self: *LLVMEmitter, target: BlockId, args: []const Ref, src_bb: c.LLVMBasicBlockRef) void {
        for (args, 0..) |arg, pi| {
            const val = self.resolveRef(arg) orelse continue;
            // Find the matching pending phi
            for (self.pending_phis.items) |pp| {
                if (pp.block_id.index() == target.index() and pp.param_index == pi) {
                    var incoming_vals = [1]c.LLVMValueRef{val};
                    var incoming_bbs = [1]c.LLVMBasicBlockRef{src_bb};
                    c.LLVMAddIncoming(pp.phi, &incoming_vals, &incoming_bbs, 1);
                    break;
                }
            }
        }
    }

    // ── Instruction emission ────────────────────────────────────────

    fn emitInst(self: *LLVMEmitter, instruction: *const Inst, func_idx: u32) void {
        // DWARF: stamp every LLVM instruction this op emits with the sx
        // source location (no-op when debug info is off).
        self.debugInfo().setInstDebugLocation(instruction.span);
        switch (instruction.op) {
            // ── Constants ───────────────────────────────────────────
            .const_int => |val| self.ops().emitConstInt(instruction, val),
            .const_float => |val| self.ops().emitConstFloat(instruction, val),
            .const_bool => |val| self.ops().emitConstBool(val),
            .is_comptime => self.ops().emitIsComptime(),
            .interp_print_frames => self.ops().emitInterpPrintFrames(),
            .trace_frame => self.ops().emitTraceFrame(instruction),
            .trace_resolve => |u| self.ops().emitTraceResolve(u),
            .const_string => |str_id| self.ops().emitConstString(instruction, str_id),
            .const_null => self.ops().emitConstNull(instruction),
            .const_undef => self.ops().emitConstUndef(instruction),
            .const_type => |tid| self.ops().emitConstType(tid),
            .open_set_layout => |q| self.ops().emitOpenSetLayout(q),
            .open_set_tag_of => |t| self.ops().emitOpenSetTagOf(t),
            .open_set_type_id => |t| self.ops().emitOpenSetTypeId(instruction, t),
            .conformance_lookup => |t| self.ops().emitConformanceLookup(instruction, t),

            // ── Arithmetic ─────────────────────────────────────────
            .add => |bin| self.ops().emitAdd(instruction, bin),
            .sub => |bin| self.ops().emitSub(instruction, bin),
            .mul => |bin| self.ops().emitMul(instruction, bin),
            .div => |bin| self.ops().emitDiv(instruction, bin),
            .mod => |bin| self.ops().emitMod(instruction, bin),
            .neg => |un| self.ops().emitNeg(instruction, un),

            // ── Bitwise ────────────────────────────────────────────
            .bit_and => |bin| self.ops().emitBitAnd(bin),
            .bit_or => |bin| self.ops().emitBitOr(bin),
            .bit_xor => |bin| self.ops().emitBitXor(bin),
            .bit_not => |un| self.ops().emitBitNot(instruction, un),
            .shl => |bin| self.ops().emitShl(bin),
            .shr => |bin| self.ops().emitShr(instruction, bin),

            // ── Comparisons ───────────────────────────────────────
            .cmp_eq => |bin| self.ops().emitCmpEq(instruction, bin),
            .cmp_ne => |bin| self.ops().emitCmpNe(instruction, bin),
            .cmp_lt => |bin| self.ops().emitCmpLt(instruction, bin),
            .cmp_le => |bin| self.ops().emitCmpLe(instruction, bin),
            .cmp_gt => |bin| self.ops().emitCmpGt(instruction, bin),
            .cmp_ge => |bin| self.ops().emitCmpGe(instruction, bin),
            .str_eq => |bin| self.ops().emitStrEq(bin),
            .str_ne => |bin| self.ops().emitStrNe(bin),

            // ── Logical ───────────────────────────────────────────
            .bool_and => |bin| self.ops().emitBoolAnd(bin),
            .bool_or => |bin| self.ops().emitBoolOr(bin),
            .bool_not => |un| self.ops().emitBoolNot(un),

            // ── Memory ────────────────────────────────────────────
            .alloca => |allocation| self.ops().emitAlloca(allocation),
            .load => |un| self.ops().emitLoad(instruction, un),
            .store => |st| self.ops().emitStore(st),
            .volatile_load => |un| self.ops().emitVolatileLoad(instruction, un),
            .volatile_store => |st| self.ops().emitVolatileStore(st),
            .va_start => |un| self.ops().emitVaStart(un),
            .va_arg => |un| self.ops().emitVaArg(instruction, un),
            .va_copy => |v| self.ops().emitVaCopy(v),
            .va_end => |un| self.ops().emitVaEnd(un),
            .va_place => |un| self.ops().emitVaPlace(un),
            .va_pass => |un| self.ops().emitVaPass(un),
            .atomic_load => |a| self.ops().emitAtomicLoad(instruction, a),
            .atomic_store => |a| self.ops().emitAtomicStore(a),
            .atomic_rmw => |a| self.ops().emitAtomicRmw(instruction, a),
            .atomic_cmpxchg => |a| self.ops().emitAtomicCmpxchg(instruction, a),
            .atomic_fence => |a| self.ops().emitAtomicFence(a),
            // ── Globals ───────────────────────────────────────────
            .global_get => |gid| self.ops().emitGlobalGet(instruction, gid),
            .global_addr => |gid| self.ops().emitGlobalAddr(gid),
            .func_ref => |fid| self.ops().emitFuncRef(fid),
            .global_set => |gs| self.ops().emitGlobalSet(gs),

            // ── Conversions ───────────────────────────────────────
            .widen => |conv| self.ops().emitWiden(conv),
            .narrow => |conv| self.ops().emitNarrow(conv),
            .bitcast => |conv| self.ops().emitBitcast(conv),
            .int_to_float => |conv| self.ops().emitIntToFloat(conv),
            .float_to_int => |conv| self.ops().emitFloatToInt(conv),

            // ── Pointer ops ───────────────────────────────────────
            .addr_of => |un| self.ops().emitAddrOf(un),
            .deref => |un| self.ops().emitDeref(instruction, un),

            // ── Calls ─────────────────────────────────────────────
            .objc_msg_send => |msg| self.ops().emitObjcMsgSend(instruction, msg),
            .jni_msg_send => |msg| self.ops().emitJniMsgSend(instruction, msg),
            .inline_asm => |a| self.ops().emitInlineAsm(instruction, a),
            .call => |call_op| self.ops().emitCall(instruction, call_op),
            .call_indirect => |call_op| self.ops().emitCallIndirect(instruction, call_op),
            .call_llvm_intrinsic => |call_op| self.ops().emitCallLlvmIntrinsic(call_op),
            .cpu_has => |ch| self.mapRef(cpu_probe.emitCpuHas(self, ch.features)),

            // ── Terminators ────────────────────────────────────────
            .ret => |un| self.ops().emitRet(un),
            .ret_void => self.ops().emitRetVoid(),
            .@"unreachable" => self.ops().emitUnreachable(),
            .br => |branch| self.ops().emitBr(branch, func_idx),
            .cond_br => |cbr| if (reachability.testsComptime(self.current_block, cbr.cond))
                self.ops().emitBr(.{ .target = cbr.else_target, .args = cbr.else_args }, func_idx)
            else
                self.ops().emitCondBr(cbr, func_idx),

            // ── Struct ops ────────────────────────────────────────────
            .struct_init => |agg| self.ops().emitStructInit(instruction, agg),
            .struct_get => |fa| self.ops().emitStructGet(instruction, fa),
            .struct_gep => |fa| self.ops().emitStructGep(instruction, fa),

            // ── Enum ops ─────────────────────────────────────────────
            .enum_init => |ei| self.ops().emitEnumInit(instruction, ei),
            .enum_tag => |un| self.ops().emitEnumTag(instruction, un),
            .enum_payload => |fa| self.ops().emitEnumPayload(instruction, fa),

            // ── Union ops ────────────────────────────────────────────
            .union_get => |fa| self.ops().emitUnionGet(instruction, fa),
            .union_gep => |fa| self.ops().emitUnionGep(instruction, fa),

            // ── Array/Slice ops ───────────────────────────────────────
            .index_get => |bin| self.ops().emitIndexGet(instruction, bin),
            .index_gep => |bin| self.ops().emitIndexGep(instruction, bin),
            .length => |un| self.ops().emitLength(un),
            .data_ptr => |un| self.ops().emitDataPtr(un),
            .subslice => |ss| self.ops().emitSubslice(instruction, ss),
            .array_to_slice => |un| self.ops().emitArrayToSlice(instruction, un),

            // ── Call extensions ───────────────────────────────────────
            .call_builtin => |bi| self.ops().emitCallBuiltin(instruction, bi),
            .call_closure => |call_op| self.ops().emitCallClosure(instruction, call_op),

            // ── Optional ops ─────────────────────────────────────────
            .optional_wrap => |un| self.ops().emitOptionalWrap(instruction, un),
            .optional_unwrap => |un| self.ops().emitOptionalUnwrap(un),
            .optional_has_value => |un| self.ops().emitOptionalHasValue(un),
            .optional_coalesce => |bin| self.ops().emitOptionalCoalesce(bin),

            // ── Box/Unbox Any ────────────────────────────────────────
            .box_any => |ba| self.ops().emitBoxAny(ba),
            .unbox_any => |un| self.ops().emitUnboxAny(instruction, un),
            .any_data => |un| self.ops().emitAnyData(instruction, un),
            .make_any => |ma| self.ops().emitMakeAny(ma),

            // ── Reflection ops ──────────────────────────────────────
            .error_member_name_get => |u| self.ops().emitErrorMemberNameGet(u),
            .error_name_get => |u| self.ops().emitErrorNameGet(u),
            .error_owner_get => |u| self.ops().emitErrorOwnerGet(u),
            .error_payload_view => |u| self.ops().emitErrorPayloadView(u),

            // ── Switch branch ────────────────────────────────────────
            .switch_br => |sw| self.ops().emitSwitchBr(sw, func_idx),

            // ── Closure creation ─────────────────────────────────────
            .closure_create => |cc| self.ops().emitClosureCreate(cc),

            // ── Vector ops ───────────────────────────────────────────
            .vec_splat => |un| self.ops().emitVecSplat(instruction, un),
            .vec_extract => |bin| self.ops().emitVecExtract(instruction, bin),
            .vec_insert => |tri| self.ops().emitVecInsert(tri),

            // ── Block params ─────────────────────────────────────────
            .block_param => |bp| self.ops().emitBlockParam(instruction, bp),

            // ── Recovery ─────────────────────────────────────────────
            .poison, .awaiting => std.debug.panic("'{s}' reached LLVM emission: an errored lowering or an awaiting fold is never emitted", .{@tagName(instruction.op)}),
        }
    }

    // ── Ref tracking ────────────────────────────────────────────────

    pub fn mapRef(self: *LLVMEmitter, val: c.LLVMValueRef) void {
        self.ref_map.put(self.ref_counter, val) catch unreachable;
        self.ref_counter += 1;
    }

    pub fn advanceRefCounter(self: *LLVMEmitter) void {
        self.ref_counter += 1;
    }

    pub fn resolveRef(self: *LLVMEmitter, ref: Ref) c.LLVMValueRef {
        if (ref.isNone()) {
            return c.LLVMGetUndef(self.cached_i64);
        }
        return self.ref_map.get(ref.index()) orelse c.LLVMGetUndef(self.cached_i64);
    }

    pub fn getBlock(self: *LLVMEmitter, func_idx: u32, block_id: BlockId) c.LLVMBasicBlockRef {
        const key = makeBlockKey(func_idx, block_id.index());
        return self.block_map.get(key) orelse {
            std.debug.print("getBlock: missing block func={d} block={d}\n", .{ func_idx, block_id.index() });
            unreachable;
        };
    }

    // ── Struct/union GEP helper ────────────────────────────────────────

    /// For struct_gep/union_gep: we need the LLVM type of the aggregate being pointed to.
    /// The instruction's type is the *result* (pointer to field), so we need to look at
    /// the IR instruction that produced the base pointer to find the aggregate type.
    /// As a fallback, we scan back through the ref_map to find the alloca type.
    fn getStructTypeForGep(self: *LLVMEmitter, instruction: *const Inst) ?c.LLVMTypeRef {
        // For GEP, the base ref points to an alloca or another pointer.
        // The instruction type is a pointer type (result of GEP), but we need the
        // aggregate type. We get it from the base pointer's allocated type.
        const fa = switch (instruction.op) {
            .struct_gep => |f| f,
            .union_gep => |f| f,
            else => unreachable,
        };
        const base_val = self.resolveRef(fa.base);
        // LLVMGetAllocatedType only works on alloca instructions
        if (c.LLVMIsAAllocaInst(base_val) != null) {
            const alloc_ty = c.LLVMGetAllocatedType(base_val);
            if (alloc_ty != null and isGepAggregateLLVMType(alloc_ty)) return alloc_ty;
        }
        // Fallback: trace LLVM value chain — if base came from a load,
        // check the load's source pointer for an alloca
        if (c.LLVMIsALoadInst(base_val) != null) {
            const load_ptr = c.LLVMGetOperand(base_val, 0);
            if (load_ptr != null and c.LLVMIsAAllocaInst(load_ptr) != null) {
                const inner_alloc = c.LLVMGetAllocatedType(load_ptr);
                if (inner_alloc != null and isGepAggregateLLVMType(inner_alloc)) return inner_alloc;
            }
        }
        // Fallback: look up the IR type of the base ref to find the pointee type
        const base_ir_ty = self.getRefIRType(fa.base);
        if (base_ir_ty) |ir_ty| {
            if (!ir_ty.isBuiltin()) {
                const info = self.ir_mod.types.get(ir_ty);
                switch (info) {
                    .pointer => |p| {
                        const llvm_ty = self.toLLVMType(p.pointee);
                        if (isGepAggregateLLVMType(llvm_ty)) return llvm_ty;
                    },
                    else => {
                        const llvm_ty = self.toLLVMType(ir_ty);
                        if (isGepAggregateLLVMType(llvm_ty)) return llvm_ty;
                    },
                }
            }
        }
        return null;
    }

    /// Only real aggregate representations are valid source element types for
    /// struct_gep/union_gep. A scalar type must never double as a failed-lookup
    /// sentinel.
    pub fn isGepAggregateLLVMType(llvm_ty: c.LLVMTypeRef) bool {
        if (llvm_ty == null) return false;
        return switch (c.LLVMGetTypeKind(llvm_ty)) {
            c.LLVMStructTypeKind,
            c.LLVMArrayTypeKind,
            c.LLVMVectorTypeKind,
            c.LLVMScalableVectorTypeKind,
            => true,
            else => false,
        };
    }

    /// Surface an unrecoverable GEP aggregate type as a backend diagnostic and
    /// gate the driver before LLVM verification/optimization/object emission.
    pub fn failGepTypeResolution(self: *LLVMEmitter, op_name: []const u8, base_ref: Ref) void {
        const func = &self.ir_mod.functions.items[self.current_func_idx];
        if (self.print_emission_diagnostics) {
            std.debug.print(
                "error: LLVM emission failed for {s} in '{s}': cannot resolve aggregate type for base ref %{d}; IR must provide base_type or recoverable aggregate pointer metadata\n",
                .{ op_name, self.ir_mod.types.getString(func.name), base_ref.index() },
            );
        }
        self.emission_failed = true;
    }

    /// Resolve the struct LLVM type for GEP operations.
    /// Uses LLVM alloca type when available, falls back to IR type system.
    pub fn resolveGepStructType(self: *LLVMEmitter, base_ref: Ref, instruction: *const Inst) ?c.LLVMTypeRef {
        const base_val = self.resolveRef(base_ref);

        // Strategy 1: base is an alloca — get allocated type directly
        if (c.LLVMIsAAllocaInst(base_val) != null) {
            const alloc_ty = c.LLVMGetAllocatedType(base_val);
            if (alloc_ty != null) {
                if (isGepAggregateLLVMType(alloc_ty)) return alloc_ty;
            }
        }

        // Strategy 2: Use IR type system — most accurate for chained GEPs (e.g. union_gep + struct_gep)
        const base_ir_ty = self.getRefIRType(base_ref);
        if (base_ir_ty) |ir_ty| {
            // Resolve through pointer types to find the pointee struct
            var resolved = ir_ty;
            if (!resolved.isBuiltin()) {
                const info = self.ir_mod.types.get(resolved);
                if (info == .pointer) {
                    resolved = info.pointer.pointee;
                }
            }
            if (!resolved.isBuiltin()) {
                const llvm_ty = self.toLLVMType(resolved);
                if (isGepAggregateLLVMType(llvm_ty)) return llvm_ty;
            }
        }

        // Strategy 3: base is a GEP result — get the source element type
        if (c.LLVMIsAGetElementPtrInst(base_val) != null) {
            const src_ty = c.LLVMGetGEPSourceElementType(base_val);
            if (src_ty != null) {
                if (isGepAggregateLLVMType(src_ty)) return src_ty;
            }
        }

        // Strategy 4: trace the producer/load chain. Failure remains null and
        // is diagnosed by the operation-specific caller.
        return self.getStructTypeForGep(instruction);
    }

    /// Resolve through pointer types to get the underlying aggregate type.
    pub fn resolveAggregate(self: *LLVMEmitter, ty: TypeId) TypeId {
        if (!ty.isBuiltin()) {
            const info = self.ir_mod.types.get(ty);
            if (info == .pointer) return info.pointer.pointee;
        }
        return ty;
    }

    // ── Memory-resident values ─────────────────────────────────────────
    // `TypeLowering.isMemoryResident` states the rule. A memory-resident
    // value maps to the address of storage holding it: a producer writes a
    // fresh entry-block slot that only it writes, a constant is a private
    // constant global, and every copy into memory is an `llvm.memcpy`.

    pub fn isMemoryResident(self: *LLVMEmitter, ty: TypeId) bool {
        if (ty.isBuiltin()) return false;
        switch (self.ir_mod.types.get(self.ir_mod.types.canonicalType(ty))) {
            .@"struct", .@"union", .array, .@"enum", .optional, .failable, .@"error" => {},
            else => return false,
        }
        if (self.resident_types.get(ty.index())) |known| return known;
        const resident = self.typeLowering().isMemoryResident(self.toLLVMType(ty));
        self.resident_types.put(ty.index(), resident) catch unreachable;
        return resident;
    }

    pub fn isMemoryResidentRef(self: *LLVMEmitter, ref: Ref) bool {
        return self.isMemoryResident(self.getRefIRType(ref) orelse return false);
    }

    fn indexRefTypes(self: *LLVMEmitter, func: *const Function) void {
        var count: usize = func.params.len;
        for (func.blocks.items) |block| count = @max(count, block.first_ref + block.insts.items.len);
        self.ref_types.clearRetainingCapacity();
        self.ref_types.appendNTimes(self.alloc, null, count) catch unreachable;
        for (func.params, 0..) |param, i| self.ref_types.items[i] = param.ty;
        for (func.blocks.items) |block| {
            for (block.insts.items, 0..) |instruction, i| self.ref_types.items[block.first_ref + i] = instruction.ty;
        }
        self.ref_types_func = self.current_func_idx;
    }

    /// Fresh entry-block storage for one `ty` value.
    pub fn residentSlot(self: *LLVMEmitter, ty: TypeId) c.LLVMValueRef {
        const slot = self.buildEntryAlloca(self.toLLVMType(ty), "mem");
        const alignment: c_uint = @intCast(self.ir_mod.types.typeAlignBytes(ty));
        if (alignment > c.LLVMGetAlignment(slot)) c.LLVMSetAlignment(slot, alignment);
        return slot;
    }

    /// Copy a `ty` value from the storage at `src` into `dst`.
    pub fn copyResident(self: *LLVMEmitter, dst: c.LLVMValueRef, src: c.LLVMValueRef, ty: TypeId) void {
        self.copyBytes(dst, src, self.toLLVMType(ty), false);
    }

    /// Copy one `llvm_ty` object between storage. A volatile copy is one the
    /// optimizer may not elide, duplicate, or fuse.
    pub fn copyBytes(self: *LLVMEmitter, dst: c.LLVMValueRef, src: c.LLVMValueRef, llvm_ty: c.LLVMTypeRef, is_volatile: bool) void {
        const dl = c.LLVMGetModuleDataLayout(self.llvm_module);
        const size = c.LLVMConstInt(self.cached_i64, c.LLVMABISizeOfType(dl, llvm_ty), 0);
        const alignment = c.LLVMABIAlignmentOfType(dl, llvm_ty);
        if (!is_volatile) {
            _ = c.LLVMBuildMemCpy(self.builder, dst, alignment, src, alignment, size);
            return;
        }
        const name = "llvm.memcpy";
        var overloads = [_]c.LLVMTypeRef{ self.cached_ptr, self.cached_ptr, self.cached_i64 };
        const id = c.LLVMLookupIntrinsicID(name, name.len);
        const decl = c.LLVMGetIntrinsicDeclaration(self.llvm_module, id, &overloads, overloads.len);
        var args = [_]c.LLVMValueRef{ dst, src, size, c.LLVMConstInt(self.cached_i1, 1, 0) };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMIntrinsicGetType(self.context, id, &overloads, overloads.len), decl, &args, args.len, "");
    }

    /// Write the memory-resident value `ref` holds into `dst`. A `---` value
    /// writes nothing.
    pub fn writeResident(self: *LLVMEmitter, dst: c.LLVMValueRef, ref: Ref, ty: TypeId) void {
        if (self.undef_refs.contains(ref.index())) return;
        self.copyResident(dst, self.resolveRef(ref), ty);
    }

    /// The storage of a memory-resident constant.
    pub fn residentConstant(self: *LLVMEmitter, ty: TypeId, value: c.LLVMValueRef) c.LLVMValueRef {
        const g = c.LLVMAddGlobal(self.llvm_module, c.LLVMTypeOf(value), "mem.const");
        c.LLVMSetInitializer(g, value);
        c.LLVMSetGlobalConstant(g, 1);
        c.LLVMSetLinkage(g, c.LLVMPrivateLinkage);
        c.LLVMSetUnnamedAddress(g, c.LLVMGlobalUnnamedAddr);
        const alignment: c_uint = @intCast(self.ir_mod.types.typeAlignBytes(ty));
        if (alignment > c.LLVMGetAlignment(g)) c.LLVMSetAlignment(g, alignment);
        return g;
    }

    /// The null of `ty` as a constant: the null of an optional, the zeroed
    /// storage of any other type.
    pub fn nullConstOf(self: *LLVMEmitter, ty: TypeId) c.LLVMValueRef {
        const llvm_ty = self.toLLVMType(ty);
        if (ty.isBuiltin()) return c.LLVMConstNull(llvm_ty);
        const info = self.ir_mod.types.get(ty);
        if (info != .optional) return c.LLVMConstNull(llvm_ty);
        const child = info.optional.child;
        return switch (self.ir_mod.types.optionalShape(child)) {
            .high_bit => c.LLVMConstInt(llvm_ty, self.ir_mod.types.optionalNullWord(child), 0),
            .slice => blk: {
                var fields = [_]c.LLVMValueRef{
                    c.LLVMConstNull(c.LLVMStructGetTypeAtIndex(llvm_ty, 0)),
                    c.LLVMConstInt(c.LLVMStructGetTypeAtIndex(llvm_ty, 1), self.ir_mod.types.optionalNullLen(child), 0),
                };
                break :blk c.LLVMConstNamedStruct(llvm_ty, &fields, fields.len);
            },
            .flag, .pointer_word => c.LLVMConstNull(llvm_ty),
        };
    }

    /// `value`, a constant of type `ty`, as the value an IR ref of `ty` maps to.
    pub fn constantOf(self: *LLVMEmitter, ty: TypeId, value: c.LLVMValueRef) c.LLVMValueRef {
        if (self.isMemoryResident(ty)) return self.residentConstant(ty, value);
        // A packed constant of `ty`'s layout is read back at `ty`.
        const value_ty = c.LLVMTypeOf(value);
        if (value_ty != self.toLLVMType(ty) and c.LLVMGetTypeKind(value_ty) == c.LLVMStructTypeKind and c.LLVMIsPackedStruct(value_ty) != 0)
            return self.ops().buildLoad(ty, self.residentConstant(ty, value), "const", false);
        return value;
    }

    /// An undefined `ty` value: fresh storage when `ty` is memory-resident.
    pub fn undefOf(self: *LLVMEmitter, ty: TypeId) c.LLVMValueRef {
        if (self.isMemoryResident(ty)) return self.residentSlot(ty);
        return c.LLVMGetUndef(self.toLLVMType(if (ty == .void) .i64 else ty));
    }

    /// The address of part `index` of the `agg_llvm` aggregate at `base`.
    pub fn residentPartAddr(self: *LLVMEmitter, base: c.LLVMValueRef, agg_llvm: c.LLVMTypeRef, index: c.LLVMValueRef) c.LLVMValueRef {
        if (c.LLVMGetTypeKind(agg_llvm) == c.LLVMStructTypeKind)
            return c.LLVMBuildStructGEP2(self.builder, agg_llvm, base, @intCast(c.LLVMConstIntGetZExtValue(index)), "part");
        var indices = [_]c.LLVMValueRef{ c.LLVMConstInt(self.cached_i64, 0, 0), index };
        return c.LLVMBuildGEP2(self.builder, agg_llvm, base, &indices, 2, "part");
    }

    /// A `ty` part read at `addr` inside memory-resident storage: the part's
    /// address when it is memory-resident itself, else the part loaded.
    pub fn residentPart(self: *LLVMEmitter, addr: c.LLVMValueRef, ty: TypeId) c.LLVMValueRef {
        if (ty == .void) return c.LLVMGetUndef(self.cached_i64);
        if (self.isMemoryResident(ty)) return addr;
        return self.ops().buildLoad(ty, addr, "part", false);
    }

    /// Whether a `ret`-typed result returns through a hidden `sret` pointer at
    /// parameter 0: a memory-resident result in either convention, a result
    /// that holds a wide vector in the default convention, and every result
    /// the C convention `c_abi` returns indirectly.
    pub fn returnsThroughSret(self: *LLVMEmitter, ret: TypeId, c_abi: ?llvm_abi.AbiLowering, is_extern: bool) bool {
        if (c_abi) |abi| return abi.needsByval(ret, self.toLLVMType(ret), is_extern);
        return self.isMemoryResident(ret) or self.holdsWideVector(ret);
    }

    /// On x86-64, a type that holds a vector wider than `baseline_vector_bytes`.
    /// The default SX ABI passes it by address and returns it through `sret`:
    /// the registers that hold it by value depend on the CPU features of each
    /// function, and a `@cpu.enable` function has more than its caller.
    pub fn holdsWideVector(self: *LLVMEmitter, ty: TypeId) bool {
        if (ty == .void or ty == .noreturn) return false;
        return self.llvmHoldsWideVector(self.toLLVMType(ty));
    }

    /// `holdsWideVector` of an LLVM type.
    pub fn llvmHoldsWideVector(self: *LLVMEmitter, ty: c.LLVMTypeRef) bool {
        const limit = self.baseline_vector_bytes orelse return false;
        return holdsVectorWiderThan(c.LLVMGetModuleDataLayout(self.llvm_module), ty, limit);
    }

    fn holdsVectorWiderThan(dl: c.LLVMTargetDataRef, ty: c.LLVMTypeRef, limit: u64) bool {
        switch (c.LLVMGetTypeKind(ty)) {
            c.LLVMVectorTypeKind => return c.LLVMABISizeOfType(dl, ty) > limit,
            c.LLVMArrayTypeKind => return holdsVectorWiderThan(dl, c.LLVMGetElementType(ty), limit),
            c.LLVMStructTypeKind => {
                var i: c_uint = 0;
                while (i < c.LLVMCountStructElementTypes(ty)) : (i += 1) {
                    if (holdsVectorWiderThan(dl, c.LLVMStructGetTypeAtIndex(ty, i), limit)) return true;
                }
                return false;
            },
            else => return false,
        }
    }

    /// An argument `val` of IR type `ir_ty` for a default-ABI parameter of
    /// LLVM type `param_ty`. A value that holds a wide vector goes to a stack
    /// slot, and the callee gets the slot's address.
    pub fn defaultArg(self: *LLVMEmitter, val: c.LLVMValueRef, ir_ty: TypeId, param_ty: c.LLVMTypeRef) c.LLVMValueRef {
        if (self.holdsWideVector(ir_ty) and !self.isMemoryResident(ir_ty)) {
            const slot = self.residentSlot(ir_ty);
            _ = c.LLVMBuildStore(self.builder, val, slot);
            return slot;
        }
        return self.coerceArg(val, param_ty);
    }

    /// Mark the sret parameter of `call` with `sret(<ret_llvm>)`.
    pub fn markSretArg(self: *LLVMEmitter, call: c.LLVMValueRef, ret_llvm: c.LLVMTypeRef) void {
        const sret_kind = c.LLVMGetEnumAttributeKindForName("sret", 4);
        const param1_idx: c.LLVMAttributeIndex = @bitCast(@as(i32, 1));
        c.LLVMAddCallSiteAttribute(call, param1_idx, c.LLVMCreateTypeAttribute(self.context, sret_kind, ret_llvm));
    }

    /// Mark parameter `param_idx_1based` of `llvm_func` with `byval(<raw_llvm>) align N`.
    pub fn markByvalParam(self: *LLVMEmitter, llvm_func: c.LLVMValueRef, param_idx_1based: u32, raw_llvm: c.LLVMTypeRef) void {
        const idx: c.LLVMAttributeIndex = @bitCast(param_idx_1based);
        const byval_kind = c.LLVMGetEnumAttributeKindForName("byval", 5);
        const align_kind = c.LLVMGetEnumAttributeKindForName("align", 5);
        const dl = c.LLVMGetModuleDataLayout(self.llvm_module);
        const abi_align: u64 = @max(@as(u64, 8), c.LLVMABIAlignmentOfType(dl, raw_llvm));
        c.LLVMAddAttributeAtIndex(llvm_func, idx, c.LLVMCreateTypeAttribute(self.context, byval_kind, raw_llvm));
        c.LLVMAddAttributeAtIndex(llvm_func, idx, c.LLVMCreateEnumAttribute(self.context, align_kind, abi_align));
    }

    /// Mark argument `arg_idx_1based` of `call` with `byval(<raw_llvm>) align N`.
    pub fn markByvalCallArg(self: *LLVMEmitter, call: c.LLVMValueRef, arg_idx_1based: u32, raw_llvm: c.LLVMTypeRef) void {
        const idx: c.LLVMAttributeIndex = @bitCast(arg_idx_1based);
        const byval_kind = c.LLVMGetEnumAttributeKindForName("byval", 5);
        const align_kind = c.LLVMGetEnumAttributeKindForName("align", 5);
        const dl = c.LLVMGetModuleDataLayout(self.llvm_module);
        const abi_align: u64 = @max(@as(u64, 8), c.LLVMABIAlignmentOfType(dl, raw_llvm));
        c.LLVMAddCallSiteAttribute(call, idx, c.LLVMCreateTypeAttribute(self.context, byval_kind, raw_llvm));
        c.LLVMAddCallSiteAttribute(call, idx, c.LLVMCreateEnumAttribute(self.context, align_kind, abi_align));
    }

    // ── Comparison helpers ────────────────────────────────────────────

    /// The discriminant of a payload-carrying error channel; any other value
    /// is its own discriminant.
    pub fn channelTag(self: *LLVMEmitter, val: c.LLVMValueRef, ty: ?TypeId) c.LLVMValueRef {
        const chan = ty orelse return val;
        if (!self.ir_mod.types.isPayloadCarryingChannel(chan)) return val;
        if (self.isMemoryResident(chan)) return self.residentTag(val, chan);
        return c.LLVMBuildExtractValue(self.builder, val, 0, "channel.tag");
    }

    /// The tag word heading the memory-resident `ty` value at `val`.
    fn residentTag(self: *LLVMEmitter, val: c.LLVMValueRef, ty: TypeId) c.LLVMValueRef {
        const llvm_ty = self.toLLVMType(ty);
        const tag_ty = c.LLVMStructGetTypeAtIndex(llvm_ty, 0);
        return c.LLVMBuildLoad2(self.builder, tag_ty, c.LLVMBuildStructGEP2(self.builder, llvm_ty, val, 0, "tag.p"), "tag");
    }

    /// A `channel_llvm`-typed channel carrying `tag` over a zeroed payload area.
    pub fn channelFromTag(self: *LLVMEmitter, channel_llvm: c.LLVMTypeRef, tag: c.LLVMValueRef) c.LLVMValueRef {
        const word = self.coerceArg(tag, self.cached_i32);
        return c.LLVMBuildInsertValue(self.builder, c.LLVMConstNull(channel_llvm), word, 0, "channel.from.tag");
    }

    /// A `val`-shaped stack copy, so a payload area can be addressed.
    fn spill(self: *LLVMEmitter, val: c.LLVMValueRef, name: [*:0]const u8) c.LLVMValueRef {
        const slot = self.buildEntryAlloca(c.LLVMTypeOf(val), name);
        _ = c.LLVMBuildStore(self.builder, val, slot);
        return slot;
    }

    /// The alignment a channel's payload area is addressed at. The tag word
    /// heads the channel, so the area inherits the channel's own alignment.
    fn channelAlign(self: *LLVMEmitter, channel: TypeId) c_uint {
        return @intCast(self.ir_mod.types.typeAlignBytes(channel));
    }

    /// A `channel`-typed value carrying `tag` over `bytes` copied from
    /// `payload_ptr`.
    fn channelOverPayload(self: *LLVMEmitter, channel: TypeId, tag: c.LLVMValueRef, payload_ptr: c.LLVMValueRef, payload_align: c_uint, bytes: u64) c.LLVMValueRef {
        const channel_llvm = self.toLLVMType(channel);
        const resident = self.isMemoryResident(channel);
        const slot = if (resident) self.residentSlot(channel) else self.buildEntryAlloca(channel_llvm, "channel.slot");
        if (resident) {
            const dl = c.LLVMGetModuleDataLayout(self.llvm_module);
            _ = c.LLVMBuildMemSet(self.builder, slot, c.LLVMConstInt(self.cached_i8, 0, 0), c.LLVMConstInt(self.cached_i64, c.LLVMABISizeOfType(dl, channel_llvm), 0), self.channelAlign(channel));
        } else {
            _ = c.LLVMBuildStore(self.builder, c.LLVMConstNull(channel_llvm), slot);
        }
        if (bytes > 0) {
            const area = c.LLVMBuildStructGEP2(self.builder, channel_llvm, slot, 1, "channel.area");
            _ = c.LLVMBuildMemCpy(self.builder, area, self.channelAlign(channel), payload_ptr, payload_align, c.LLVMConstInt(self.cached_i64, bytes, 0));
        }
        const tag_ptr = c.LLVMBuildStructGEP2(self.builder, channel_llvm, slot, 0, "channel.tagp");
        _ = c.LLVMBuildStore(self.builder, self.coerceArg(tag, self.cached_i32), tag_ptr);
        if (resident) return slot;
        return c.LLVMBuildLoad2(self.builder, channel_llvm, slot, "channel.val");
    }

    /// A `channel` value carrying `tag` over a copy of `payload`'s value.
    pub fn channelWithPayload(self: *LLVMEmitter, channel: TypeId, tag: c.LLVMValueRef, payload: Ref) c.LLVMValueRef {
        const dl = c.LLVMGetModuleDataLayout(self.llvm_module);
        const val = self.resolveRef(payload);
        const payload_ty = self.getRefIRType(payload) orelse .void;
        const payload_llvm = self.toLLVMType(payload_ty);
        const addr = if (self.isMemoryResident(payload_ty)) val else self.spill(val, "channel.pay");
        return self.channelOverPayload(channel, tag, addr, c.LLVMABIAlignmentOfType(dl, payload_llvm), c.LLVMABISizeOfType(dl, payload_llvm));
    }

    /// The address of `channel_val`'s payload area: inside its storage when
    /// it is memory-resident, else over a spilled copy.
    pub fn channelPayloadAddr(self: *LLVMEmitter, channel: TypeId, channel_val: c.LLVMValueRef) c.LLVMValueRef {
        const storage = if (self.isMemoryResident(channel)) channel_val else self.spill(channel_val, "channel.view");
        return c.LLVMBuildStructGEP2(self.builder, self.toLLVMType(channel), storage, 1, "channel.area");
    }

    /// `channel_val`'s payload area read as `payload_llvm`.
    pub fn channelPayload(self: *LLVMEmitter, channel: TypeId, channel_val: c.LLVMValueRef, payload_llvm: c.LLVMTypeRef) c.LLVMValueRef {
        const dl = c.LLVMGetModuleDataLayout(self.llvm_module);
        const area = c.LLVMBuildStructGEP2(self.builder, self.toLLVMType(channel), self.spill(channel_val, "channel.read"), 1, "channel.area");
        const out = self.buildEntryAlloca(payload_llvm, "channel.pay");
        const size = c.LLVMConstInt(self.cached_i64, c.LLVMABISizeOfType(dl, payload_llvm), 0);
        _ = c.LLVMBuildMemCpy(self.builder, out, c.LLVMABIAlignmentOfType(dl, payload_llvm), area, self.channelAlign(channel), size);
        return c.LLVMBuildLoad2(self.builder, payload_llvm, out, "channel.pay.val");
    }

    /// `val` retyped from channel `from` to channel `to`, carrying the tag word
    /// and whatever payload area both channels reserve.
    pub fn channelRetype(self: *LLVMEmitter, val: c.LLVMValueRef, from: TypeId, to: TypeId) c.LLVMValueRef {
        const table = &self.ir_mod.types;
        const tag = self.channelTag(val, from);
        if (!table.isPayloadCarryingChannel(from)) {
            if (self.isMemoryResident(to)) return self.channelOverPayload(to, tag, null, 1, 0);
            return self.channelFromTag(self.toLLVMType(to), tag);
        }
        const source = if (self.isMemoryResident(from)) val else self.spill(val, "channel.src");
        const area = c.LLVMBuildStructGEP2(self.builder, self.toLLVMType(from), source, 1, "channel.area");
        const bytes = @min(table.channelPayloadBytes(from), table.channelPayloadBytes(to));
        return self.channelOverPayload(to, tag, area, self.channelAlign(from), bytes);
    }

    /// The scalar an aggregate compares as when the other operand is one: a
    /// 1-tuple's lone element, or a payload-carrying channel's tag word.
    /// Null when the aggregate has no such reading.
    fn scalarForCmp(self: *LLVMEmitter, val: c.LLVMValueRef, llvm_ty: c.LLVMTypeRef, ty: ?TypeId) ?c.LLVMValueRef {
        if (c.LLVMCountStructElementTypes(llvm_ty) == 1) return c.LLVMBuildExtractValue(self.builder, val, 0, "tup.unwrap");
        const chan = ty orelse return null;
        if (!self.ir_mod.types.isPayloadCarryingChannel(chan)) return null;
        return self.channelTag(val, chan);
    }

    /// A float, or a vector of floats: compared with `fcmp`.
    fn isFloatLanes(ty: c.LLVMTypeRef) bool {
        const lane = if (c.LLVMGetTypeKind(ty) == c.LLVMVectorTypeKind) c.LLVMGetElementType(ty) else ty;
        const kind = c.LLVMGetTypeKind(lane);
        return kind == c.LLVMFloatTypeKind or kind == c.LLVMDoubleTypeKind;
    }

    /// A comparison of vectors gives an `<N x i1>`; its `@Vector(N, bool)`
    /// holds a byte for each lane.
    fn mapCompare(self: *LLVMEmitter, result: c.LLVMValueRef, ty: TypeId) void {
        if (c.LLVMGetTypeKind(c.LLVMTypeOf(result)) != c.LLVMVectorTypeKind) return self.mapRef(result);
        self.mapRef(c.LLVMBuildZExt(self.builder, result, self.toLLVMType(ty), "lanes"));
    }

    pub fn emitCmp(self: *LLVMEmitter, bin: ir_inst.BinOp, ty: TypeId, int_pred: c_uint, float_pred: c_uint) void {
        var lhs = self.resolveRef(bin.lhs);
        var rhs = self.resolveRef(bin.rhs);
        // A memory-resident operand compares by the tag word heading it.
        if (self.isMemoryResidentRef(bin.lhs)) lhs = self.residentTag(lhs, self.getRefIRType(bin.lhs).?);
        if (self.isMemoryResidentRef(bin.rhs)) rhs = self.residentTag(rhs, self.getRefIRType(bin.rhs).?);
        if (self.getRefIRType(bin.lhs) == .type_value and self.getRefIRType(bin.rhs) == .type_value) {
            lhs = self.ops().scalarTableRead(.canonical_type, lhs);
            rhs = self.ops().scalarTableRead(.canonical_type, rhs);
        }
        // Determine if float by inspecting operand LLVM type
        var lhs_ty = c.LLVMTypeOf(lhs);
        var kind = c.LLVMGetTypeKind(lhs_ty);
        var rhs_ty = c.LLVMTypeOf(rhs);
        var rhs_kind = c.LLVMGetTypeKind(rhs_ty);

        // Read an aggregate as its comparable scalar when the other side is one.
        if (kind == c.LLVMStructTypeKind and rhs_kind != c.LLVMStructTypeKind) {
            if (self.scalarForCmp(lhs, lhs_ty, self.getRefIRType(bin.lhs))) |scalar| {
                lhs = scalar;
                lhs_ty = c.LLVMTypeOf(lhs);
                kind = c.LLVMGetTypeKind(lhs_ty);
            }
        } else if (rhs_kind == c.LLVMStructTypeKind and kind != c.LLVMStructTypeKind) {
            if (self.scalarForCmp(rhs, rhs_ty, self.getRefIRType(bin.rhs))) |scalar| {
                rhs = scalar;
                rhs_ty = c.LLVMTypeOf(rhs);
                rhs_kind = c.LLVMGetTypeKind(rhs_ty);
            }
        }

        // Struct types (protocol handles, payload enums): compare fields individually
        if (kind == c.LLVMStructTypeKind and rhs_kind == c.LLVMStructTypeKind) {
            const n_fields = c.LLVMCountStructElementTypes(lhs_ty);
            if (n_fields >= 2) {
                const is_eq = (int_pred == c.LLVMIntEQ);
                const f0_l = c.LLVMBuildExtractValue(self.builder, lhs, 0, "sc.l0");
                const f0_r = c.LLVMBuildExtractValue(self.builder, rhs, 0, "sc.r0");
                const cmp0 = c.LLVMBuildICmp(self.builder, @intCast(int_pred), f0_l, f0_r, "sc.c0");

                // Check if field 1 is an array (payload enum payload) — skip comparison
                // For payload enums {tag, payload words}, the tag comparison alone is sufficient
                const f1_ty = c.LLVMStructGetTypeAtIndex(lhs_ty, 1);
                const f1_kind = c.LLVMGetTypeKind(f1_ty);
                if (f1_kind == c.LLVMArrayTypeKind) {
                    // Payload enum: compare tag only
                    self.mapRef(cmp0);
                    return;
                }

                const f1_l = c.LLVMBuildExtractValue(self.builder, lhs, 1, "sc.l1");
                const f1_r = c.LLVMBuildExtractValue(self.builder, rhs, 1, "sc.r1");
                const cmp1 = c.LLVMBuildICmp(self.builder, @intCast(int_pred), f1_l, f1_r, "sc.c1");
                const result = if (is_eq)
                    c.LLVMBuildAnd(self.builder, cmp0, cmp1, "sc.and")
                else
                    c.LLVMBuildOr(self.builder, cmp0, cmp1, "sc.or");
                self.mapRef(result);
                return;
            }
        }

        // Coerce operands to same type if needed
        if (kind == c.LLVMIntegerTypeKind and rhs_kind == c.LLVMIntegerTypeKind) {
            const lw = c.LLVMGetIntTypeWidth(lhs_ty);
            const rw = c.LLVMGetIntTypeWidth(rhs_ty);
            if (lw < rw) lhs = self.emitConversion(lhs, self.getRefIRType(bin.lhs).?, self.getRefIRType(bin.rhs).?, rhs_ty) else if (rw < lw) rhs = self.emitConversion(rhs, self.getRefIRType(bin.rhs).?, self.getRefIRType(bin.lhs).?, lhs_ty);
        }
        // Pointer vs integer: coerce int to null pointer
        if (kind == c.LLVMPointerTypeKind and rhs_kind == c.LLVMIntegerTypeKind) {
            rhs = c.LLVMConstNull(lhs_ty);
        } else if (kind == c.LLVMIntegerTypeKind and rhs_kind == c.LLVMPointerTypeKind) {
            lhs = c.LLVMConstNull(rhs_ty);
        }
        const result = if (isFloatLanes(c.LLVMTypeOf(lhs)))
            c.LLVMBuildFCmp(self.builder, @intCast(float_pred), lhs, rhs, "fcmp")
        else
            c.LLVMBuildICmp(self.builder, @intCast(int_pred), lhs, rhs, "icmp");
        self.mapCompare(result, ty);
    }

    pub fn emitCmpOrdered(self: *LLVMEmitter, bin: ir_inst.BinOp, ty: TypeId, signed_pred: c_uint, unsigned_pred: c_uint, float_pred: c_uint) void {
        var lhs = self.resolveRef(bin.lhs);
        var rhs = self.resolveRef(bin.rhs);
        const lhs_ty = c.LLVMTypeOf(lhs);
        const kind = c.LLVMGetTypeKind(lhs_ty);
        const lhs_layout = self.ir_mod.types.integerLaneLayout(self.getRefIRType(bin.lhs).?);
        const rhs_layout = self.ir_mod.types.integerLaneLayout(self.getRefIRType(bin.rhs).?);
        const is_unsigned = (lhs_layout != null and !lhs_layout.?.signed) or (rhs_layout != null and !rhs_layout.?.signed);
        // Coerce operands to same type if needed
        if (kind == c.LLVMIntegerTypeKind) {
            const rhs_ty = c.LLVMTypeOf(rhs);
            const rhs_kind = c.LLVMGetTypeKind(rhs_ty);
            if (rhs_kind == c.LLVMIntegerTypeKind) {
                const lw = c.LLVMGetIntTypeWidth(lhs_ty);
                const rw = c.LLVMGetIntTypeWidth(rhs_ty);
                if (lw < rw) lhs = self.emitConversion(lhs, self.getRefIRType(bin.lhs).?, self.getRefIRType(bin.rhs).?, rhs_ty) else if (rw < lw) rhs = self.emitConversion(rhs, self.getRefIRType(bin.rhs).?, self.getRefIRType(bin.lhs).?, lhs_ty);
            }
        }
        const result = if (isFloatLanes(lhs_ty))
            c.LLVMBuildFCmp(self.builder, @intCast(float_pred), lhs, rhs, "fcmp")
        else if (is_unsigned)
            c.LLVMBuildICmp(self.builder, @intCast(unsigned_pred), lhs, rhs, "icmp")
        else
            c.LLVMBuildICmp(self.builder, @intCast(signed_pred), lhs, rhs, "icmp");
        self.mapCompare(result, ty);
    }

    /// Sequence comparison via memcmp: the lengths, then `len * elem_size`
    /// bytes of content.
    pub fn emitStrCmp(self: *LLVMEmitter, cmp: ir_inst.SeqCmp, is_eq: bool) void {
        const lhs = self.resolveRef(cmp.lhs);
        const rhs = self.resolveRef(cmp.rhs);
        const b = self.builder;
        const i32_ty = c.LLVMInt32TypeInContext(self.context);
        const i1_ty = c.LLVMInt1TypeInContext(self.context);

        // Extract ptr and len from both fat pointers
        const lhs_ptr = c.LLVMBuildExtractValue(b, lhs, 0, "str.lp");
        const lhs_len = c.LLVMBuildExtractValue(b, lhs, 1, "str.ll");
        const rhs_ptr = c.LLVMBuildExtractValue(b, rhs, 0, "str.rp");
        const rhs_len = c.LLVMBuildExtractValue(b, rhs, 1, "str.rl");

        // Two headers can spell their length word at different widths; both
        // meet the memcmp size type first.
        const size_ty = self.sizeType();
        const lhs_n = self.coerceArg(lhs_len, size_ty);
        const rhs_n = self.coerceArg(rhs_len, size_ty);
        const len_eq = c.LLVMBuildICmp(b, c.LLVMIntEQ, lhs_n, rhs_n, "str.len_eq");

        // Set up basic blocks
        const cur_fn = c.LLVMGetBasicBlockParent(c.LLVMGetInsertBlock(b));
        const nonempty_bb = c.LLVMAppendBasicBlockInContext(self.context, cur_fn, "str.nonempty");
        const memcmp_bb = c.LLVMAppendBasicBlockInContext(self.context, cur_fn, "str.memcmp");
        const merge_bb = c.LLVMAppendBasicBlockInContext(self.context, cur_fn, "str.merge");

        const cur_bb = c.LLVMGetInsertBlock(b);
        _ = c.LLVMBuildCondBr(b, len_eq, nonempty_bb, merge_bb);

        // Two empty sequences are equal, and their pointers can be null, which
        // memcmp must not receive.
        c.LLVMPositionBuilderAtEnd(b, nonempty_bb);
        const is_empty = c.LLVMBuildICmp(b, c.LLVMIntEQ, lhs_n, c.LLVMConstInt(size_ty, 0, 0), "str.empty");
        _ = c.LLVMBuildCondBr(b, is_empty, merge_bb, memcmp_bb);

        // memcmp block
        c.LLVMPositionBuilderAtEnd(b, memcmp_bb);
        const memcmp_fn = self.getOrDeclareMemcmp();
        const cmp_len = if (cmp.elem_size == 1)
            lhs_n
        else
            c.LLVMBuildMul(b, lhs_n, c.LLVMConstInt(size_ty, cmp.elem_size, 0), "str.bytes");
        var args = [_]c.LLVMValueRef{ lhs_ptr, rhs_ptr, cmp_len };
        const fn_ty = c.LLVMGlobalGetValueType(memcmp_fn);
        const cmp_result = c.LLVMBuildCall2(b, fn_ty, memcmp_fn, &args, 3, "memcmp");
        const content_eq = c.LLVMBuildICmp(b, c.LLVMIntEQ, cmp_result, c.LLVMConstInt(i32_ty, 0, 0), "str.ceq");
        _ = c.LLVMBuildBr(b, merge_bb);

        // Merge block: phi(len_mismatch=false, memcmp_result)
        c.LLVMPositionBuilderAtEnd(b, merge_bb);
        const phi = c.LLVMBuildPhi(b, i1_ty, "str.eq");
        const false_val = c.LLVMConstInt(i1_ty, 0, 0);
        const true_val = c.LLVMConstInt(i1_ty, 1, 0);
        var phi_vals = [_]c.LLVMValueRef{ false_val, true_val, content_eq };
        var phi_bbs = [_]c.LLVMBasicBlockRef{ cur_bb, nonempty_bb, memcmp_bb };
        c.LLVMAddIncoming(phi, &phi_vals, &phi_bbs, 3);

        const result = if (is_eq)
            phi
        else
            c.LLVMBuildNot(b, phi, "str.ne");
        self.mapRef(result);
    }

    // ── Conversion helpers ──────────────────────────────────────────

    pub fn emitConversion(self: *LLVMEmitter, operand: c.LLVMValueRef, from: TypeId, to: TypeId, to_ty: c.LLVMTypeRef) c.LLVMValueRef {
        const from_float = isFloatOrVecFloat(from, &self.ir_mod.types);
        const to_float = isFloatOrVecFloat(to, &self.ir_mod.types);
        const from_integer = self.ir_mod.types.integerLaneLayout(from);
        const to_integer = self.ir_mod.types.integerLaneLayout(to);

        if (from_float and to_float) {
            // float→float: FPExt or FPTrunc
            const from_bits = floatBits(from);
            const to_bits = floatBits(to);
            return if (to_bits > from_bits)
                c.LLVMBuildFPExt(self.builder, operand, to_ty, "fpext")
            else
                c.LLVMBuildFPTrunc(self.builder, operand, to_ty, "fptrunc");
        }

        if (from_float and !to_float) {
            return if (to_integer != null and to_integer.?.signed)
                c.LLVMBuildFPToSI(self.builder, operand, to_ty, "fptosi")
            else
                c.LLVMBuildFPToUI(self.builder, operand, to_ty, "fptoui");
        }

        if (!from_float and to_float) {
            return if (from_integer != null and from_integer.?.signed)
                c.LLVMBuildSIToFP(self.builder, operand, to_ty, "sitofp")
            else
                c.LLVMBuildUIToFP(self.builder, operand, to_ty, "uitofp");
        }

        const from_bits = if (from_integer) |integer| integer.width else self.conversionStorageBits(from, c.LLVMTypeOf(operand));
        const to_bits = if (to_integer) |integer| integer.width else self.conversionStorageBits(to, to_ty);
        if (to_bits > from_bits) {
            return if (from_integer != null and from_integer.?.signed)
                c.LLVMBuildSExt(self.builder, operand, to_ty, "sext")
            else
                c.LLVMBuildZExt(self.builder, operand, to_ty, "zext");
        } else if (to_bits < from_bits) {
            return c.LLVMBuildTrunc(self.builder, operand, to_ty, "trunc");
        }
        // Same width — no-op (bitcast or just return)
        return operand;
    }

    fn conversionStorageBits(self: *LLVMEmitter, ty: TypeId, llvm_ty: c.LLVMTypeRef) u32 {
        if (ty == .bool) return 1;
        return switch (c.LLVMGetTypeKind(llvm_ty)) {
            c.LLVMPointerTypeKind => @as(u32, self.ir_mod.types.pointer_size) * 8,
            c.LLVMIntegerTypeKind => c.LLVMGetIntTypeWidth(llvm_ty),
            else => unreachable,
        };
    }

    // ── Malloc/Free declarations ────────────────────────────────────

    fn getOrDeclareMalloc(self: *LLVMEmitter) c.LLVMValueRef {
        return self.cFunction("malloc", self.getMallocType());
    }

    fn getOrDeclareFree(self: *LLVMEmitter) c.LLVMValueRef {
        return self.cFunction("free", self.getFreeType());
    }

    /// Returns the LLVM type for C `size_t`: i32 on wasm32, i64 on 64-bit targets (including wasm64).
    pub fn sizeType(self: *LLVMEmitter) c.LLVMTypeRef {
        return if (self.target_config.isWasm32()) self.cached_i32 else self.cached_i64;
    }

    fn getMallocType(self: *LLVMEmitter) c.LLVMTypeRef {
        // malloc(size_t) → ptr
        var param_types = [_]c.LLVMTypeRef{self.sizeType()};
        return c.LLVMFunctionType(self.cached_ptr, &param_types, 1, 0);
    }

    fn getFreeType(self: *LLVMEmitter) c.LLVMTypeRef {
        // free(ptr) → void
        var param_types = [_]c.LLVMTypeRef{self.cached_ptr};
        return c.LLVMFunctionType(self.cached_void, &param_types, 1, 0);
    }

    fn getOrDeclareMemcpy(self: *LLVMEmitter) c.LLVMValueRef {
        return self.cFunction("memcpy", self.getMemcpyType());
    }

    fn getMemcpyType(self: *LLVMEmitter) c.LLVMTypeRef {
        // memcpy(ptr, ptr, size_t) → ptr
        var param_types = [_]c.LLVMTypeRef{ self.cached_ptr, self.cached_ptr, self.sizeType() };
        return c.LLVMFunctionType(self.cached_ptr, &param_types, 3, 0);
    }

    fn getOrDeclareMemset(self: *LLVMEmitter) c.LLVMValueRef {
        return self.cFunction("memset", self.getMemsetType());
    }

    fn getMemsetType(self: *LLVMEmitter) c.LLVMTypeRef {
        // memset(ptr, i32, size_t) → ptr
        var param_types = [_]c.LLVMTypeRef{ self.cached_ptr, self.cached_i32, self.sizeType() };
        return c.LLVMFunctionType(self.cached_ptr, &param_types, 3, 0);
    }

    pub fn getOrDeclareLibmUnary(self: *LLVMEmitter, id: ir_inst.BuiltinId, is_f32: bool) c.LLVMValueRef {
        const name: [:0]const u8 = if (is_f32) switch (id) {
            .math_tan => "tanf",
            .math_asin => "asinf",
            .math_acos => "acosf",
            .math_atan => "atanf",
            else => unreachable,
        } else switch (id) {
            .math_tan => "tan",
            .math_asin => "asin",
            .math_acos => "acos",
            .math_atan => "atan",
            else => unreachable,
        };
        return self.cFunction(name, self.getLibmUnaryType(is_f32));
    }

    pub fn getLibmUnaryType(self: *LLVMEmitter, is_f32: bool) c.LLVMTypeRef {
        const ft = if (is_f32) self.cached_f32 else self.cached_f64;
        var param_types = [_]c.LLVMTypeRef{ft};
        return c.LLVMFunctionType(ft, &param_types, 1, 0);
    }

    pub fn getOrDeclareLibmBinary(self: *LLVMEmitter, id: ir_inst.BuiltinId, is_f32: bool) c.LLVMValueRef {
        const name: [:0]const u8 = switch (id) {
            .math_atan2 => if (is_f32) "atan2f" else "atan2",
            else => unreachable,
        };
        return self.cFunction(name, self.getLibmBinaryType(is_f32));
    }

    pub fn getLibmBinaryType(self: *LLVMEmitter, is_f32: bool) c.LLVMTypeRef {
        const ft = if (is_f32) self.cached_f32 else self.cached_f64;
        var param_types = [_]c.LLVMTypeRef{ ft, ft };
        return c.LLVMFunctionType(ft, &param_types, 2, 0);
    }

    pub fn getOrDeclareMemcmp(self: *LLVMEmitter) c.LLVMValueRef {
        // memcmp(ptr, ptr, size_t) → i32
        var param_types = [_]c.LLVMTypeRef{ self.cached_ptr, self.cached_ptr, self.sizeType() };
        return self.cFunction("memcmp", c.LLVMFunctionType(self.cached_i32, &param_types, 3, 0));
    }

    pub fn getOrDeclareWrite(self: *LLVMEmitter) c.LLVMValueRef {
        return self.cFunction("write", self.getWriteType());
    }

    pub fn getWriteType(self: *LLVMEmitter) c.LLVMTypeRef {
        // write(fd: i32, buf: ptr, count: size_t) → ssize_t
        const st = self.sizeType();
        var param_types = [_]c.LLVMTypeRef{ self.cached_i32, self.cached_ptr, st };
        return c.LLVMFunctionType(st, &param_types, 3, 0);
    }

    pub fn getOrDeclareRead(self: *LLVMEmitter) c.LLVMValueRef {
        return self.cFunction("read", self.getReadType());
    }

    pub fn getReadType(self: *LLVMEmitter) c.LLVMTypeRef {
        // read(fd: i32, buf: ptr, count: size_t) → ssize_t
        const st = self.sizeType();
        var param_types = [_]c.LLVMTypeRef{ self.cached_i32, self.cached_ptr, st };
        return c.LLVMFunctionType(st, &param_types, 3, 0);
    }

    fn getOrDeclareSnprintf(self: *LLVMEmitter) c.LLVMValueRef {
        return self.cFunction("snprintf", self.getSnprintfType());
    }

    fn getSnprintfType(self: *LLVMEmitter) c.LLVMTypeRef {
        // snprintf(buf: ptr, size: i32, fmt: ptr, ...) → i32  (variadic)
        var param_types = [_]c.LLVMTypeRef{ self.cached_ptr, self.cached_i32, self.cached_ptr };
        return c.LLVMFunctionType(self.cached_i32, &param_types, 3, 1); // 1 = variadic
    }

    /// Check if a function name is a known libc builtin that has a dedicated
    /// getOrDeclare* helper with correct C-compatible types.
    fn isBuiltinLibcName(name: []const u8) bool {
        const builtins = [_][]const u8{ "malloc", "free", "memcpy", "memset", "memcmp", "read", "write", "snprintf" };
        for (builtins) |b| {
            if (std.mem.eql(u8, name, b)) return true;
        }
        return false;
    }

    /// Get or declare a builtin libc function by name, using the correct C-compatible type.
    fn getOrDeclareBuiltinByName(self: *LLVMEmitter, name: []const u8) ?c.LLVMValueRef {
        if (std.mem.eql(u8, name, "malloc")) return self.getOrDeclareMalloc();
        if (std.mem.eql(u8, name, "free")) return self.getOrDeclareFree();
        if (std.mem.eql(u8, name, "memcpy")) return self.getOrDeclareMemcpy();
        if (std.mem.eql(u8, name, "memset")) return self.getOrDeclareMemset();
        if (std.mem.eql(u8, name, "memcmp")) return self.getOrDeclareMemcmp();
        if (std.mem.eql(u8, name, "read")) return self.getOrDeclareRead();
        if (std.mem.eql(u8, name, "write")) return self.getOrDeclareWrite();
        if (std.mem.eql(u8, name, "snprintf")) return self.getOrDeclareSnprintf();
        return null;
    }

    /// Build a string fat pointer {ptr, len} from raw pointer and length.
    fn buildStringValue(self: *LLVMEmitter, ptr: c.LLVMValueRef, len: c.LLVMValueRef) c.LLVMValueRef {
        const str_ty = self.getStringStructType();
        const undef = c.LLVMGetUndef(str_ty);
        const with_ptr = c.LLVMBuildInsertValue(self.builder, undef, ptr, 0, "s.ptr");
        return c.LLVMBuildInsertValue(self.builder, with_ptr, len, 1, "s.len");
    }

    // ── Value coercion helpers ──────────────────────────────────────

    pub fn coerceArg(self: *LLVMEmitter, val: c.LLVMValueRef, param_ty: c.LLVMTypeRef) c.LLVMValueRef {
        const val_ty = c.LLVMTypeOf(val);
        if (val_ty == param_ty) return val;
        const val_kind = c.LLVMGetTypeKind(val_ty);
        const param_kind = c.LLVMGetTypeKind(param_ty);

        // Int → Int (width mismatch)
        if (val_kind == c.LLVMIntegerTypeKind and param_kind == c.LLVMIntegerTypeKind) {
            const val_w = c.LLVMGetIntTypeWidth(val_ty);
            const param_w = c.LLVMGetIntTypeWidth(param_ty);
            if (val_w > param_w) {
                return c.LLVMBuildTrunc(self.builder, val, param_ty, "ca.tr");
            } else {
                // Use ZExt by default — preserves bit pattern for unsigned types.
                // Signed widening is handled by explicit widen instructions from the IR.
                return c.LLVMBuildZExt(self.builder, val, param_ty, "ca.ext");
            }
        }
        // Float → Float (width mismatch)
        if ((val_kind == c.LLVMFloatTypeKind or val_kind == c.LLVMDoubleTypeKind) and
            (param_kind == c.LLVMFloatTypeKind or param_kind == c.LLVMDoubleTypeKind))
        {
            if (val_kind == c.LLVMFloatTypeKind and param_kind == c.LLVMDoubleTypeKind) {
                return c.LLVMBuildFPExt(self.builder, val, param_ty, "ca.fpext");
            } else {
                return c.LLVMBuildFPTrunc(self.builder, val, param_ty, "ca.fptrunc");
            }
        }
        // Int → Float (use SIToFP for i1/bool, UIToFP otherwise for safe default)
        if (val_kind == c.LLVMIntegerTypeKind and (param_kind == c.LLVMFloatTypeKind or param_kind == c.LLVMDoubleTypeKind)) {
            const val_w = c.LLVMGetIntTypeWidth(val_ty);
            if (val_w == 1) {
                return c.LLVMBuildUIToFP(self.builder, val, param_ty, "ca.uitofp");
            }
            // Default to SIToFP since most sx integers are signed (i64).
            // Explicit unsigned conversions go through the IR widen/narrow path.
            return c.LLVMBuildSIToFP(self.builder, val, param_ty, "ca.sitofp");
        }
        // Float → Int
        if ((val_kind == c.LLVMFloatTypeKind or val_kind == c.LLVMDoubleTypeKind) and param_kind == c.LLVMIntegerTypeKind) {
            return c.LLVMBuildFPToSI(self.builder, val, param_ty, "ca.fptosi");
        }
        // Ptr → Struct (closure auto-promotion: fnPtr → {fnPtr, null_env})
        if (val_kind == c.LLVMPointerTypeKind and param_kind == c.LLVMStructTypeKind) {
            const num_fields = c.LLVMCountStructElementTypes(param_ty);
            if (num_fields == 2) {
                const f0 = c.LLVMStructGetTypeAtIndex(param_ty, 0);
                const f1 = c.LLVMStructGetTypeAtIndex(param_ty, 1);
                if (c.LLVMGetTypeKind(f0) == c.LLVMPointerTypeKind and c.LLVMGetTypeKind(f1) == c.LLVMPointerTypeKind) {
                    var result = c.LLVMGetUndef(param_ty);
                    result = c.LLVMBuildInsertValue(self.builder, result, val, 0, "ca.cls.fn");
                    result = c.LLVMBuildInsertValue(self.builder, result, c.LLVMConstNull(f1), 1, "ca.cls.env");
                    return result;
                }
            }
        }
        // Struct ↔ Vector (C ABI coercion: e.g. { float, float } ↔ <2 x float>).
        // Checked before scalar → vector splat.
        if ((val_kind == c.LLVMStructTypeKind and param_kind == c.LLVMVectorTypeKind) or
            (val_kind == c.LLVMVectorTypeKind and param_kind == c.LLVMStructTypeKind))
        {
            return self.bitPunViaStack(val, param_ty, "abi.vec");
        }
        // Struct ↔ Float/Double (C ABI coercion: e.g. { float } ↔ float, { double } ↔ double).
        if ((val_kind == c.LLVMStructTypeKind and (param_kind == c.LLVMFloatTypeKind or param_kind == c.LLVMDoubleTypeKind)) or
            ((val_kind == c.LLVMFloatTypeKind or val_kind == c.LLVMDoubleTypeKind) and param_kind == c.LLVMStructTypeKind))
        {
            return self.bitPunViaStack(val, param_ty, "abi.fp");
        }
        // Scalar → Vector (splat: broadcast scalar to all lanes)
        if (param_kind == c.LLVMVectorTypeKind or param_kind == c.LLVMScalableVectorTypeKind) {
            const vec_elem_ty = c.LLVMGetElementType(param_ty);
            const vec_len = c.LLVMGetVectorSize(param_ty);
            // First coerce scalar to the vector element type
            const scalar = self.coerceArg(val, vec_elem_ty);
            // Then splat into a vector
            var result = c.LLVMGetUndef(param_ty);
            var lane: c_uint = 0;
            while (lane < vec_len) : (lane += 1) {
                const idx = c.LLVMConstInt(self.cached_i32, lane, 0);
                result = c.LLVMBuildInsertElement(self.builder, result, scalar, idx, "splat");
            }
            return result;
        }
        // Struct → Ptr (string/slice decay: extract field 0 = raw pointer)
        // Only for 2-field structs {ptr, i64} (fat pointers) — avoids breaking other struct→ptr cases
        if (val_kind == c.LLVMStructTypeKind and param_kind == c.LLVMPointerTypeKind) {
            const num_fields = c.LLVMCountStructElementTypes(val_ty);
            if (num_fields == 2) {
                const field0_ty = c.LLVMStructGetTypeAtIndex(val_ty, 0);
                if (c.LLVMGetTypeKind(field0_ty) == c.LLVMPointerTypeKind) {
                    return c.LLVMBuildExtractValue(self.builder, val, 0, "ca.decay");
                }
            }
        }
        // Struct → Integer (C ABI coercion: store struct to memory, load as integer)
        if (val_kind == c.LLVMStructTypeKind and param_kind == c.LLVMIntegerTypeKind) {
            const tmp = self.buildEntryAlloca(param_ty, "abi.tmp");
            _ = c.LLVMBuildStore(self.builder, c.LLVMConstNull(param_ty), tmp);
            _ = c.LLVMBuildStore(self.builder, val, tmp);
            return c.LLVMBuildLoad2(self.builder, param_ty, tmp, "abi.coerce");
        }
        // Integer → Struct (C ABI return coercion: store integer to memory, load as struct)
        if (val_kind == c.LLVMIntegerTypeKind and param_kind == c.LLVMStructTypeKind) {
            const tmp = self.buildEntryAlloca(val_ty, "abi.ret.tmp");
            _ = c.LLVMBuildStore(self.builder, val, tmp);
            return c.LLVMBuildLoad2(self.builder, param_ty, tmp, "abi.ret.coerce");
        }
        // Struct → Array (C ABI coercion for 9..16-byte structs — paired with
        // abiCoerceParamType's `[2 x i64]` slot for that size class). Same
        // memory-bitcast pattern as the integer case; the array type carries
        // 16 bytes of storage so we alloca with param_ty to guarantee size.
        if (val_kind == c.LLVMStructTypeKind and param_kind == c.LLVMArrayTypeKind) {
            const tmp = self.buildEntryAlloca(param_ty, "abi.struct2arr");
            _ = c.LLVMBuildStore(self.builder, val, tmp);
            return c.LLVMBuildLoad2(self.builder, param_ty, tmp, "abi.coerce.arr");
        }
        // Array → Struct (return-side counterpart for 9..16-byte structs)
        if (val_kind == c.LLVMArrayTypeKind and param_kind == c.LLVMStructTypeKind) {
            const tmp = self.buildEntryAlloca(val_ty, "abi.arr2struct");
            _ = c.LLVMBuildStore(self.builder, val, tmp);
            return c.LLVMBuildLoad2(self.builder, param_ty, tmp, "abi.ret.coerce.arr");
        }
        // Struct → Struct (C ABI coerced layouts, e.g. wasm32 single-member
        // union or SysV AMD64 `{ <2 x float>, <2 x float> }` / `{ i64, i32 }`).
        if (val_kind == c.LLVMStructTypeKind and param_kind == c.LLVMStructTypeKind) {
            const dl = c.LLVMGetModuleDataLayout(self.llvm_module);
            const val_size = c.LLVMABISizeOfType(dl, val_ty);
            const param_size = c.LLVMABISizeOfType(dl, param_ty);
            if (val_size == param_size) {
                const tmp = self.buildEntryAlloca(val_ty, "abi.pun");
                _ = c.LLVMBuildStore(self.builder, val, tmp);
                return c.LLVMBuildLoad2(self.builder, param_ty, tmp, "abi.pun.ld");
            }
            return self.bitPunViaStack(val, param_ty, "abi.pun.ld");
        }
        // Array → Ptr (array decay: alloca + GEP to first element)
        if (val_kind == c.LLVMArrayTypeKind and param_kind == c.LLVMPointerTypeKind) {
            const tmp = self.buildEntryAlloca(val_ty, "ca.arr");
            _ = c.LLVMBuildStore(self.builder, val, tmp);
            const zero = c.LLVMConstInt(self.cached_i64, 0, 0);
            var indices = [_]c.LLVMValueRef{ zero, zero };
            return c.LLVMBuildGEP2(self.builder, val_ty, tmp, &indices, 2, "ca.decay");
        }
        // Int → Ptr (null literal: inttoptr)
        if (val_kind == c.LLVMIntegerTypeKind and param_kind == c.LLVMPointerTypeKind) {
            return c.LLVMBuildIntToPtr(self.builder, val, param_ty, "ca.itp");
        }
        return val;
    }

    fn bitPunViaStack(self: *LLVMEmitter, val: c.LLVMValueRef, dst_ty: c.LLVMTypeRef, name: [*:0]const u8) c.LLVMValueRef {
        const src_ty = c.LLVMTypeOf(val);
        const dl = c.LLVMGetModuleDataLayout(self.llvm_module);
        const src_size = c.LLVMABISizeOfType(dl, src_ty);
        const dst_size = c.LLVMABISizeOfType(dl, dst_ty);
        const src_align = c.LLVMABIAlignmentOfType(dl, src_ty);
        const dst_align = c.LLVMABIAlignmentOfType(dl, dst_ty);
        const alloc_ty = if (dst_size >= src_size) dst_ty else src_ty;
        const tmp = self.buildEntryAlloca(alloc_ty, "abi.pun");
        c.LLVMSetAlignment(tmp, @max(src_align, dst_align));
        if (dst_size > src_size) {
            _ = c.LLVMBuildStore(self.builder, c.LLVMConstNull(alloc_ty), tmp);
        }
        _ = c.LLVMBuildStore(self.builder, val, tmp);
        return c.LLVMBuildLoad2(self.builder, dst_ty, tmp, name);
    }

    /// Look up the IR type of a Ref in the current function (for store coercion).
    pub fn getRefIRType(self: *LLVMEmitter, ref: Ref) ?TypeId {
        if (ref.isNone()) return null;
        const idx = ref.index();
        if (self.ref_types_func == self.current_func_idx) {
            return if (idx < self.ref_types.items.len) self.ref_types.items[idx] else null;
        }
        const func = &self.ir_mod.functions.items[self.current_func_idx];
        // Check if it's a function param (refs 0..N-1)
        if (idx < func.params.len) return func.params[idx].ty;
        for (func.blocks.items) |blk| {
            if (idx >= blk.first_ref and idx < blk.first_ref + blk.insts.items.len) {
                return blk.insts.items[idx - blk.first_ref].ty;
            }
        }
        return null;
    }

    /// Resolve the IR type of a extern-call argument ref. Every FFI arg ref is
    /// a real function param or block instruction result, so a `null` here is a
    /// codegen invariant violation, not a recoverable case: return the dedicated
    /// `.unresolved` sentinel — never `.void`/`.i64` — so the failure cannot be
    /// mistaken for a real type and trips `toLLVMType`'s hard tripwire at the call
    /// site instead of silently emitting a void-typed extern argument.
    pub fn argIRTypeOrFail(self: *LLVMEmitter, arg_ref: Ref) TypeId {
        return self.getRefIRType(arg_ref) orelse .unresolved;
    }

    /// How a reflection builtin (`type_name` / `rt_type_eq`) must read its `Type`
    /// argument: boxed inside an `Any` aggregate (extract the value field) vs a
    /// bare i64 `TypeId` index. The IR-type lookup is must-succeed, so it routes
    /// through `argIRTypeOrFail`; a failed lookup surfaces as `.unresolved` —
    /// never a silent `.i64` that would mis-classify a boxed arg as bare and read
    /// the wrong value. The caller turns `.unresolved` into a hard tripwire.
    pub const ReflectArgRepr = enum { boxed, bare, unresolved };

    pub fn reflectArgRepr(self: *LLVMEmitter, arg_ref: Ref) ReflectArgRepr {
        return switch (self.argIRTypeOrFail(arg_ref)) {
            .unresolved => .unresolved,
            .any => .boxed,
            else => .bare,
        };
    }

    // ── Type conversion ─────────────────────────────────────────────

    fn typeLowering(self: *LLVMEmitter) llvm_types.TypeLowering {
        return .{ .e = self };
    }

    /// The crossing of the C convention of the target.
    pub fn abiLowering(self: *LLVMEmitter) llvm_abi.AbiLowering {
        return .{ .e = self, .win64 = self.target_config.isWin64() };
    }

    /// The crossing of a function of convention `cc`.
    pub fn abiLoweringFor(self: *LLVMEmitter, cc: TypeInfo.CallConv) llvm_abi.AbiLowering {
        return .{ .e = self, .win64 = cc == .win64 or self.target_config.isWin64() };
    }

    /// The crossing of a function of convention `cc`, or null for a function
    /// of the sx convention that is not `@extern`.
    pub fn cAbiOf(self: *LLVMEmitter, cc: TypeInfo.CallConv, is_extern: bool) ?llvm_abi.AbiLowering {
        if (!is_extern and !cc.isC()) return null;
        return self.abiLoweringFor(cc);
    }

    /// The LLVM calling convention of `cc`.
    pub fn llvmCallConv(cc: TypeInfo.CallConv) c_uint {
        return @intCast(if (cc == .win64) c.LLVMWin64CallConv else c.LLVMCCallConv);
    }

    fn debugInfo(self: *LLVMEmitter) llvm_debug.DebugInfo {
        return .{ .e = self };
    }

    pub fn reflection(self: *LLVMEmitter) llvm_reflection.Reflection {
        return .{ .e = self };
    }

    pub fn ffiCtors(self: *LLVMEmitter) llvm_ffi_ctors.FfiCtors {
        return .{ .e = self };
    }

    /// The `"target-features"` of a `@cpu.enable` function: the target's
    /// features, then `+<feature>` for each of `features`. The target machine
    /// carries the CPU.
    pub fn enabledTargetFeatures(self: *LLVMEmitter, features: []const u16) []const u8 {
        var out: std.ArrayList(u8) = .empty;
        out.appendSlice(self.alloc, std.mem.span(self.target_config.getFeatures())) catch unreachable;
        for (features) |index| {
            if (out.items.len > 0) out.append(self.alloc, ',') catch unreachable;
            out.append(self.alloc, '+') catch unreachable;
            out.appendSlice(self.alloc, cpu_features.features[index].llvm_name) catch unreachable;
        }
        return out.toOwnedSlice(self.alloc) catch unreachable;
    }

    fn ops(self: *LLVMEmitter) llvm_ops.Ops {
        return .{ .e = self };
    }

    /// IR-type → LLVM-type lowering lives in `backend/llvm/types.zig`
    /// (`TypeLowering`). This stays the facade entry point (~97 callers).
    pub fn toLLVMType(self: *LLVMEmitter, ty: TypeId) c.LLVMTypeRef {
        return self.typeLowering().toLLVMType(ty);
    }

    pub fn fieldLLVMType(self: *LLVMEmitter, ty: TypeId) c.LLVMTypeRef {
        return self.typeLowering().fieldLLVMType(ty);
    }

    // ── C ABI coercion for extern functions ──────────────────────────
    // The coercion logic lives in `backend/llvm/abi.zig` (`AbiLowering`);
    // these stay the facade entry points (callers in signature/call emission +
    // the block-trampoline path use abiCoerceParamTypeEx directly).

    pub fn abiCoerceParamType(self: *LLVMEmitter, ir_ty: TypeId, llvm_ty: c.LLVMTypeRef) c.LLVMTypeRef {
        return self.abiLowering().abiCoerceParamType(ir_ty, llvm_ty);
    }

    pub fn abiCoerceParamTypeEx(self: *LLVMEmitter, ir_ty: TypeId, llvm_ty: c.LLVMTypeRef, is_extern_c_api: bool) c.LLVMTypeRef {
        return self.abiLowering().abiCoerceParamTypeEx(ir_ty, llvm_ty, is_extern_c_api);
    }

    pub fn abiCoerceDefaultParamType(self: *LLVMEmitter, ir_ty: TypeId, llvm_ty: c.LLVMTypeRef) c.LLVMTypeRef {
        return self.abiLowering().abiCoerceDefaultParamType(ir_ty, llvm_ty);
    }

    pub fn needsByval(self: *LLVMEmitter, ir_ty: TypeId, raw_llvm_ty: c.LLVMTypeRef, is_extern_c_api: bool) bool {
        return self.abiLowering().needsByval(ir_ty, raw_llvm_ty, is_extern_c_api);
    }

    pub fn materializeByvalArg(self: *LLVMEmitter, val: c.LLVMValueRef, ir_ty: TypeId) c.LLVMValueRef {
        return self.abiLowering().materializeByvalArg(val, ir_ty);
    }

    // ── Cached composite types ──────────────────────────────────────

    pub fn getStringStructType(self: *LLVMEmitter) c.LLVMTypeRef {
        if (self.string_struct_type) |t| return t;
        var field_types = [_]c.LLVMTypeRef{
            self.cached_ptr, // ptr
            self.cached_i64, // len
        };
        self.string_struct_type = c.LLVMStructTypeInContext(self.context, &field_types, 2, 0);
        return self.string_struct_type.?;
    }

    /// The compiled error-trace `Frame` type: `{ string, i32, i32, string }`.
    /// Layout must match `Frame` in `trace.sx` and `SxFrame` in `sx_trace.c`.
    pub fn getFrameStructType(self: *LLVMEmitter) c.LLVMTypeRef {
        if (self.frame_struct_type) |t| return t;
        const str_ty = self.getStringStructType();
        var field_types = [_]c.LLVMTypeRef{
            str_ty, // file
            self.cached_i32, // line
            self.cached_i32, // col
            str_ty, // func
            str_ty, // lineText (the source line, for the snippet)
        };
        self.frame_struct_type = c.LLVMStructTypeInContext(self.context, &field_types, 5, 0);
        return self.frame_struct_type.?;
    }

    pub fn getAnyStructType(self: *LLVMEmitter) c.LLVMTypeRef {
        if (self.any_struct_type) |t| return t;
        var field_types = [_]c.LLVMTypeRef{
            self.cached_i64, // type tag
            self.cached_i64, // value
        };
        self.any_struct_type = c.LLVMStructTypeInContext(self.context, &field_types, 2, 0);
        return self.any_struct_type.?;
    }

    pub fn getClosureStructType(self: *LLVMEmitter) c.LLVMTypeRef {
        if (self.closure_struct_type) |t| return t;
        var field_types = [_]c.LLVMTypeRef{
            self.cached_ptr, // fnPtr
            self.cached_ptr, // env
        };
        self.closure_struct_type = c.LLVMStructTypeInContext(self.context, &field_types, 2, 0);
        return self.closure_struct_type.?;
    }

    // ── String constant emission ────────────────────────────────────

    /// The private NUL-terminated byte array a fat-pointer constant points at.
    fn emitConstBytesGlobal(self: *LLVMEmitter, str: []const u8) c.LLVMValueRef {
        const str_const = self.emitTerminatedBytes(str);
        const arr_ty = c.LLVMArrayType2(self.cached_i8, @intCast(str.len + 1));
        const str_global_val = c.LLVMAddGlobal(self.llvm_module, arr_ty, "str.data");
        c.LLVMSetInitializer(str_global_val, str_const);
        c.LLVMSetGlobalConstant(str_global_val, 1);
        c.LLVMSetLinkage(str_global_val, c.LLVMPrivateLinkage);
        c.LLVMSetUnnamedAddress(str_global_val, c.LLVMGlobalUnnamedAddr);
        return str_global_val;
    }

    /// The `[N+1 x i8]` constant a `[N:0]u8` literal IS — N bytes then the
    /// terminator.
    pub fn emitTerminatedBytes(self: *LLVMEmitter, str: []const u8) c.LLVMValueRef {
        const str_z = self.alloc.dupeZ(u8, str) catch unreachable;
        defer self.alloc.free(str_z);
        return c.LLVMConstStringInContext(self.context, str_z.ptr, @intCast(str.len), 0);
    }

    /// The address of an array VALUE's storage. A constant array lives in a
    /// private constant global, so the pointer outlives every frame; anything
    /// else is spilled to a frame slot.
    pub fn arrayStorageAddress(self: *LLVMEmitter, val: c.LLVMValueRef, arr_ty: c.LLVMTypeRef) c.LLVMValueRef {
        if (c.LLVMIsConstant(val) != 0) {
            const g = c.LLVMAddGlobal(self.llvm_module, arr_ty, "arr.data");
            c.LLVMSetInitializer(g, val);
            c.LLVMSetGlobalConstant(g, 1);
            c.LLVMSetLinkage(g, c.LLVMPrivateLinkage);
            c.LLVMSetUnnamedAddress(g, c.LLVMGlobalUnnamedAddr);
            return g;
        }
        const tmp = self.buildEntryAlloca(arr_ty, "arr.slot");
        _ = c.LLVMBuildStore(self.builder, val, tmp);
        return tmp;
    }

    /// A string constant at the shape its slot names: the `[N:0]u8` bytes, the
    /// `[*:0]u8` address of those bytes, or the `{ptr, len}` view.
    fn constStringAt(self: *LLVMEmitter, llvm_ty: c.LLVMTypeRef, str: []const u8) c.LLVMValueRef {
        return switch (c.LLVMGetTypeKind(llvm_ty)) {
            c.LLVMArrayTypeKind => self.emitTerminatedBytes(str),
            c.LLVMPointerTypeKind => self.emitConstBytesGlobal(str),
            else => self.emitConstStringGlobal(str),
        };
    }

    /// Build a constant string { ptr, i64 } value without using the builder
    /// (safe to call during global initialization, before any function body is emitted).
    fn emitConstStringGlobal(self: *LLVMEmitter, str: []const u8) c.LLVMValueRef {
        var fields = [_]c.LLVMValueRef{ self.emitConstBytesGlobal(str), c.LLVMConstInt(self.cached_i64, str.len, 0) };
        return c.LLVMConstStructInContext(self.context, &fields, 2, 0);
    }

    /// Serialize a constant aggregate to an LLVM constant. `require_resolved`
    /// governs the func_ref leaves: in Pass 0 (`emitGlobals`) func_map is empty,
    /// so func_refs are left as a transient null placeholder (`false`) and the
    /// whole aggregate is re-emitted by `initVtableGlobals` after Pass 1 with
    /// `true`, where any still-unresolved func_ref is a loud diagnostic — never
    /// a silently-null function pointer.
    fn emitConstAggregate(self: *LLVMEmitter, agg: []const ir_inst.ConstantValue, llvm_ty: c.LLVMTypeRef, require_resolved: bool) c.LLVMValueRef {
        const kind = c.LLVMGetTypeKind(llvm_ty);
        const is_struct = kind == c.LLVMStructTypeKind;
        const n: c_uint = @intCast(agg.len);
        const vals = self.alloc.alloc(c.LLVMValueRef, agg.len) catch return c.LLVMConstNull(llvm_ty);
        defer self.alloc.free(vals);
        for (agg, 0..) |cv, i| {
            const elem_ty = if (is_struct)
                c.LLVMStructGetTypeAtIndex(llvm_ty, @intCast(i))
            else
                c.LLVMGetElementType(llvm_ty);
            vals[i] = switch (cv) {
                .int => |v| c.LLVMConstInt(elem_ty, @bitCast(v), 1),
                .float => |v| c.LLVMConstReal(elem_ty, v),
                .boolean => |v| c.LLVMConstInt(elem_ty, @intFromBool(v), 0),
                .string => |sid| self.constStringAt(elem_ty, self.ir_mod.types.getString(sid)),
                .aggregate => |inner| self.emitConstAggregate(inner, elem_ty, require_resolved),
                .func_ref => |fid| self.func_map.get(fid.index()) orelse blk: {
                    if (require_resolved) {
                        std.debug.print(
                            "error: static initializer references function '{s}' which has no declaration\n",
                            .{self.ir_mod.types.getString(self.ir_mod.getFunction(fid).name)},
                        );
                        break :blk self.failGlobalInit(elem_ty);
                    }
                    // Pass 0 placeholder: func_map is empty until Pass 1, so the
                    // whole aggregate is re-emitted with require_resolved=true.
                    break :blk c.LLVMConstNull(elem_ty);
                },
                .global_ref => |gid| blk: {
                    const target = self.global_map.get(gid.index()) orelse break :blk c.LLVMConstNull(elem_ty);
                    break :blk if (c.LLVMGetTypeKind(elem_ty) == c.LLVMIntegerTypeKind) c.LLVMConstPtrToInt(target, elem_ty) else target;
                },
                // A null pointer field and a zero-initialized field both emit as
                // the all-zero constant of the leaf type.
                .null_val, .zeroinit => c.LLVMConstNull(elem_ty),
                .undef => c.LLVMGetUndef(elem_ty),
                // Vtable constants are only ever produced for top-level protocol
                // vtable globals (lower.zig), never as a nested aggregate leaf.
                .vtable => @panic("nested vtable constant in aggregate is unsupported — vtables are top-level globals only"),
            };
        }
        if (is_struct) {
            return c.LLVMConstNamedStruct(llvm_ty, vals.ptr, n);
        }
        const elem_ty = c.LLVMGetElementType(llvm_ty);
        return c.LLVMConstArray(elem_ty, vals.ptr, n);
    }

    /// The fat pointer `{ ptr, len }` of a private global that holds every
    /// byte of `str`, a NUL before its end included, and a terminator.
    pub fn emitStringConstant(self: *LLVMEmitter, str: []const u8) c.LLVMValueRef {
        const str_const = self.emitTerminatedBytes(str);
        const str_global = c.LLVMAddGlobal(self.llvm_module, c.LLVMTypeOf(str_const), "str");
        c.LLVMSetInitializer(str_global, str_const);
        c.LLVMSetLinkage(str_global, c.LLVMPrivateLinkage);
        c.LLVMSetGlobalConstant(str_global, 1);
        c.LLVMSetUnnamedAddress(str_global, c.LLVMGlobalUnnamedAddr);
        c.LLVMSetAlignment(str_global, 1);
        const len_val = c.LLVMConstInt(self.cached_i64, str.len, 0);
        const str_ty = self.getStringStructType();
        const undef = c.LLVMGetUndef(str_ty);
        const with_ptr = c.LLVMBuildInsertValue(self.builder, undef, str_global, 0, "str.ptr");
        return c.LLVMBuildInsertValue(self.builder, with_ptr, len_val, 1, "str.len");
    }

    /// Emit a NUL-terminated C string as a private LLVM global and return
    /// the pointer to its first byte. Used for FindClass(env, "<path>") etc.
    /// where the runtime expects raw `const char *`, not the sx slice shape.
    pub fn emitCStringGlobal(self: *LLVMEmitter, str: []const u8, name: [*:0]const u8) c.LLVMValueRef {
        const z = self.alloc.dupeZ(u8, str) catch unreachable;
        defer self.alloc.free(z);
        return c.LLVMBuildGlobalStringPtr(self.builder, z.ptr, name);
    }

    /// Expand a JNI constructor dispatch (`Foo.new(args)` in sx). Chain:
    /// the class at `class_path` → `GetMethodID(env, clazz, "<init>", sig)`
    /// → `NewObject(env, clazz, mid, args...)`. Returns the new jobject. The
    /// lookups run per call.
    pub fn emitJniConstructor(self: *LLVMEmitter, msg: ir_inst.JniMsgSend, class_path: []const u8, ret_ty_id: TypeId) void {
        const env = self.resolveRef(msg.env);
        const sig_ptr = self.extractSlicePtr(self.resolveRef(msg.sig));
        const name_ptr = self.extractSlicePtr(self.resolveRef(msg.name));

        const ifs = c.LLVMBuildLoad2(self.builder, self.cached_ptr, env, "jni.ifs");
        const chain = JniChain.open(self, ifs, env);

        const cls = self.emitJniClass(ifs, env, class_path, "jni.ctor.path", "jni.ctor.cls");
        chain.require(cls, null, "jni.ctor.cls.ok");

        const get_mid = self.loadJniFn(ifs, Jni.GetMethodID, "jni.GetMethodID");
        var gmid_params = [_]c.LLVMTypeRef{ self.cached_ptr, self.cached_ptr, self.cached_ptr, self.cached_ptr };
        const gmid_ty = c.LLVMFunctionType(self.cached_ptr, &gmid_params, 4, 0);
        var gmid_args = [_]c.LLVMValueRef{ env, cls, name_ptr, sig_ptr };
        const mid = c.LLVMBuildCall2(self.builder, gmid_ty, get_mid, &gmid_args, 4, "jni.ctor.mid");
        chain.require(mid, cls, "jni.ctor.mid.ok");

        const new_object = self.loadJniFn(ifs, Jni.NewObject, "jni.NewObject");
        const raw_ret = self.toLLVMType(ret_ty_id);
        const result = self.emitJniInvoke(new_object, raw_ret, &.{ env, cls, mid }, msg.args, "jni.new.obj");
        self.emitJniDeleteLocalRef(ifs, env, cls);
        self.mapRef(chain.close(result, raw_ret));
    }

    /// Call a `Call<Type>Method`-family entry or `NewObject`: C-variadic over
    /// its `fixed` pointer prefix, `args` in the tail as lowering promoted them.
    pub fn emitJniInvoke(self: *LLVMEmitter, call_fn: c.LLVMValueRef, ret_ty: c.LLVMTypeRef, fixed: []const c.LLVMValueRef, args: []const Ref, label: [*:0]const u8) c.LLVMValueRef {
        var fixed_types = [_]c.LLVMTypeRef{ self.cached_ptr, self.cached_ptr, self.cached_ptr, self.cached_ptr };
        const fn_ty = c.LLVMFunctionType(ret_ty, fixed_types[0..fixed.len].ptr, @intCast(fixed.len), 1);
        const call_args = self.alloc.alloc(c.LLVMValueRef, fixed.len + args.len) catch unreachable;
        defer self.alloc.free(call_args);
        @memcpy(call_args[0..fixed.len], fixed);
        for (call_args[fixed.len..], args) |*slot, arg_ref| slot.* = self.resolveRef(arg_ref);
        return c.LLVMBuildCall2(self.builder, fn_ty, call_fn, call_args.ptr, @intCast(call_args.len), label);
    }

    /// Failable main entry-point wrapper. At the LLVM level main
    /// returns i32. `tag_val` is the `tag_ty` error channel (0 = "no error");
    /// `value` is the integer value slot for a value-carrying `-> (int, !)`
    /// main, or null for a pure `-> !` main. Emit the branch: tag == 0 → `ret i32 <value-or-0>`
    /// (success — exit code truncated to u8 downstream); else resolve the
    /// member's `Owner.Member` spelling, hand it + the tag to
    /// `sx_trace_report_unhandled` (prints the header + return trace to stderr),
    /// and `ret i32 1`. A freestanding target (`.none`, `.sox`, `.uefi`) has
    /// no trace runtime: its error branch is `ret i32 1` alone.
    pub fn emitFailableMainRet(self: *LLVMEmitter, value: ?c.LLVMValueRef, tag_val: c.LLVMValueRef, tag_ty: TypeId) void {
        const llvm_func = c.LLVMGetBasicBlockParent(c.LLVMGetInsertBlock(self.builder));
        const tag_i32 = self.coerceArg(self.channelTag(tag_val, tag_ty), self.cached_i32);

        const is_err = c.LLVMBuildICmp(self.builder, c.LLVMIntNE, tag_i32, c.LLVMConstInt(self.cached_i32, 0, 0), "main.iserr");
        const ok_bb = c.LLVMAppendBasicBlockInContext(self.context, llvm_func, "main.ok");
        const err_bb = c.LLVMAppendBasicBlockInContext(self.context, llvm_func, "main.err");
        _ = c.LLVMBuildCondBr(self.builder, is_err, err_bb, ok_bb);

        // Success: exit the value (truncated to u8 by the JIT/OS) or 0.
        c.LLVMPositionBuilderAtEnd(self.builder, ok_bb);
        const ok_ret = if (value) |v| self.coerceArg(v, self.cached_i32) else c.LLVMConstInt(self.cached_i32, 0, 0);
        _ = c.LLVMBuildRet(self.builder, ok_ret);

        // Error: resolve the member spelling, report to stderr, exit 1.
        c.LLVMPositionBuilderAtEnd(self.builder, err_bb);
        if (self.target_config.isFreestanding()) {
            _ = c.LLVMBuildRet(self.builder, c.LLVMConstInt(self.cached_i32, 1, 0));
            return;
        }
        const global = self.reflection().getOrBuildTagQualifiedNameArray();
        const idx = c.LLVMBuildZExt(self.builder, tag_i32, self.cached_i64, "main.tagidx");
        const string_ty = self.getStringStructType();
        const n: u32 = @intCast(self.ir_mod.types.tags.names.items.len);
        const array_ty = c.LLVMArrayType(string_ty, n);
        const zero = c.LLVMConstInt(self.cached_i64, 0, 0);
        var indices = [2]c.LLVMValueRef{ zero, idx };
        const gep = c.LLVMBuildInBoundsGEP2(self.builder, array_ty, global, &indices, 2, "main.tag.gep");
        const name_struct = c.LLVMBuildLoad2(self.builder, string_ty, gep, "main.tag.name");
        const name_ptr = c.LLVMBuildExtractValue(self.builder, name_struct, 0, "main.tag.ptr");
        const name_len = c.LLVMBuildExtractValue(self.builder, name_struct, 1, "main.tag.len");

        const reporter, const reporter_ty = self.lazyDeclareCRuntime(
            "sx_trace_report_unhandled",
            &[_]c.LLVMTypeRef{ self.cached_i32, self.cached_ptr, self.cached_i64 },
            self.cached_void,
            0,
        );
        var args = [3]c.LLVMValueRef{ tag_i32, name_ptr, name_len };
        _ = c.LLVMBuildCall2(self.builder, reporter_ty, reporter, &args, 3, "");
        _ = c.LLVMBuildRet(self.builder, c.LLVMConstInt(self.cached_i32, 1, 0));
    }

    fn makeBlockKey(func_idx: u32, block_idx: u32) u64 {
        return (@as(u64, func_idx) << 32) | @as(u64, block_idx);
    }

    /// Dump the LLVM module to a string (for testing).
    pub fn dumpToString(self: *LLVMEmitter) []const u8 {
        const raw = c.LLVMPrintModuleToString(self.llvm_module);
        return std.mem.span(raw);
    }

    /// Verify the LLVM module. Returns true if valid.
    pub fn verify(self: *LLVMEmitter) bool {
        return c.LLVMVerifyModule(self.llvm_module, c.LLVMReturnStatusAction, null) == 0;
    }

    /// Verify the LLVM module, returning an error message on failure.
    pub fn verifyWithMessage(self: *LLVMEmitter) !void {
        var err_msg: [*c]u8 = null;
        if (c.LLVMVerifyModule(self.llvm_module, c.LLVMReturnStatusAction, &err_msg) != 0) {
            if (err_msg != null) {
                const msg = std.mem.span(err_msg);
                std.debug.print("LLVM verification failed: {s}\n", .{msg});
                c.LLVMDisposeMessage(err_msg);
                const dump = try std.fmt.allocPrintSentinel(self.alloc, "{s}/sx-debug-{d}.ll", .{ scratch_dir.path(), std.c.getpid() }, 0);
                defer self.alloc.free(dump);
                if (c.LLVMPrintModuleToFile(self.llvm_module, dump.ptr, null) == 0)
                    std.debug.print("module written to {s}\n", .{dump});
            }
            return error.VerificationFailed;
        }
    }

    /// Run LLVM's standard middle-end pipeline for the requested optimization
    /// level. O0 deliberately skips PassBuilder so debug builds retain the IR
    /// shape emitted by sx; target-machine codegen still receives its matching
    /// LLVMCodeGenOptLevel in `init` for every level.
    pub fn optimize(self: *LLVMEmitter) !void {
        const pipeline = self.target_config.opt_level.toLLVMPassPipeline() orelse return;
        const tm = self.target_machine orelse return error.NoTargetMachine;
        const options = c.LLVMCreatePassBuilderOptions();
        defer c.LLVMDisposePassBuilderOptions(options);

        const err = c.LLVMRunPasses(self.llvm_module, pipeline.ptr, tm, options);
        if (err != null) {
            const msg = c.LLVMGetErrorMessage(err);
            defer c.LLVMDisposeErrorMessage(msg);
            std.debug.print("LLVM optimization failed for {s}: {s}\n", .{ pipeline, std.mem.span(msg) });
            return error.OptimizationFailed;
        }
    }

    /// Print the LLVM IR to stderr.
    pub fn printIR(self: *LLVMEmitter) void {
        const ir_str = c.LLVMPrintModuleToString(self.llvm_module);
        defer c.LLVMDisposeMessage(ir_str);
        const len = std.mem.len(ir_str);
        // Write to fd 1 (stdout), not std.debug.print (stderr): `sx ir` is a
        // data-emitting command meant to be piped/redirected, so the IR text
        // belongs on stdout. Mirrors core.flushInterpOutput's raw-write route.
        _ = std.c.write(1, ir_str, len);
        _ = std.c.write(1, "\n", 1);
    }

    /// Emit the module as an object file to disk.
    pub fn emitObject(self: *LLVMEmitter, output_path: [*:0]const u8) !void {
        return self.emitToFile(output_path, c.LLVMObjectFile);
    }

    /// Emit the module as an assembly file to disk.
    pub fn emitAssembly(self: *LLVMEmitter, output_path: [*:0]const u8) !void {
        return self.emitToFile(output_path, c.LLVMAssemblyFile);
    }

    /// Emit the module as LLVM bitcode to disk (for emcc to recompile with a newer LLVM).
    pub fn emitBitcode(self: *LLVMEmitter, output_path: [*:0]const u8) !void {
        if (c.LLVMWriteBitcodeToFile(self.llvm_module, output_path) != 0) {
            return error.EmitFailed;
        }
    }

    /// Dump the LLVM IR to a file for debugging.
    pub fn dumpIRToFile(self: *LLVMEmitter, path: [*:0]const u8) void {
        _ = c.LLVMPrintModuleToFile(self.llvm_module, path, null);
    }

    /// Emit the module as an object file to a memory buffer (for JIT).
    pub fn emitObjectToMemory(self: *LLVMEmitter) !c.LLVMMemoryBufferRef {
        const tm = self.target_machine orelse return error.NoTargetMachine;
        var err_msg: [*c]u8 = null;
        var buf: c.LLVMMemoryBufferRef = null;
        if (c.LLVMTargetMachineEmitToMemoryBuffer(tm, self.llvm_module, c.LLVMObjectFile, &err_msg, &buf) != 0) {
            if (err_msg != null) {
                std.debug.print("failed to emit object to memory: {s}\n", .{std.mem.span(err_msg)});
                c.LLVMDisposeMessage(err_msg);
            }
            return error.EmitFailed;
        }
        return buf;
    }

    fn emitToFile(self: *LLVMEmitter, output_path: [*:0]const u8, file_type: c.LLVMCodeGenFileType) !void {
        const tm = self.target_machine orelse return error.NoTargetMachine;
        var err_msg: [*c]u8 = null;
        if (c.LLVMTargetMachineEmitToFile(tm, self.llvm_module, output_path, file_type, &err_msg) != 0) {
            if (err_msg != null) {
                std.debug.print("failed to emit file: {s}\n", .{std.mem.span(err_msg)});
                c.LLVMDisposeMessage(err_msg);
            }
            return error.EmitFailed;
        }
    }
};

// ── Type classification helpers ─────────────────────────────────────

/// The LLVM params `params` take: a `void` param has none.
fn passedParamCount(params: []const Function.Param) usize {
    var n: usize = 0;
    for (params) |p| {
        if (p.ty != .void) n += 1;
    }
    return n;
}

fn isFloatType(ty: TypeId) bool {
    return ty == .f32 or ty == .f64;
}

/// Check if a TypeId is a float type, including float vectors.
pub fn isFloatOrVecFloat(ty: TypeId, types: *const TypeTable) bool {
    if (ty == .f32 or ty == .f64) return true;
    if (!ty.isBuiltin()) {
        const info = types.get(ty);
        if (info == .vector) return info.vector.element == .f32 or info.vector.element == .f64;
    }
    return false;
}

fn floatBits(ty: TypeId) u32 {
    return switch (ty) {
        .f32 => 32,
        .f64 => 64,
        else => 0,
    };
}
