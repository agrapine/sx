const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const inst = @import("inst.zig");
const ast = @import("../ast.zig");
const verify = @import("verify.zig");
const compiler_hooks = @import("compiler_hooks.zig");
const cpu_features = @import("../cpu_features.zig");

/// A set of CPU features: bit `i` is `cpu_features.features[i]`.
pub const CpuSet = std.StaticBitSet(cpu_features.features.len);

pub fn cpuSetOf(indices: []const u16) CpuSet {
    var set = CpuSet.initEmpty();
    for (indices) |i| set.set(i);
    return set;
}

const TypeId = types.TypeId;
const TypeInfo = types.TypeInfo;
const TypeTable = types.TypeTable;
const StringId = types.StringId;
const Ref = inst.Ref;
const BlockId = inst.BlockId;
const FuncId = inst.FuncId;
const GlobalId = inst.GlobalId;
const Inst = inst.Inst;
const Op = inst.Op;
const Block = inst.Block;
const Function = inst.Function;
const Global = inst.Global;
const Span = inst.Span;

// ── Module ──────────────────────────────────────────────────────────────

pub const Module = struct {
    types: TypeTable,
    functions: std.ArrayList(Function),
    /// Symbol name → the first function registered under it. A name no
    /// declaration owns — a monomorph instance, a thunk, a C symbol — is
    /// reached through here.
    first_func_by_name: std.AutoHashMap(StringId, FuncId),
    /// Name → its extern stubs, in `FuncId` order. Only `Module` sets or
    /// clears a function's `is_extern`, and it keeps this index as it does.
    extern_stubs: std.AutoHashMap(StringId, std.ArrayList(FuncId)),
    globals: std.ArrayList(Global),
    /// Maps (protocol_ty, concrete_ty) → list of method FuncIds.
    impl_table: ImplTable,
    /// Interned Obj-C selectors. Kept as an insertion-ordered list of
    /// (selector_string, slot_GlobalId) so emit_llvm.zig produces the
    /// init constructor in a stable order across builds (the
    /// selector-sharing IR snapshot would otherwise flicker on
    /// hashtable rehash). `@ObjcCall` lowering uses
    /// `lookupObjcSelector` / `appendObjcSelector` to read/write it.
    objc_selector_cache: std.ArrayList(ObjcSelectorEntry),
    /// Interned Obj-C class objects. Parallel structure to
    /// `objc_selector_cache` — kept as an insertion-ordered list of
    /// (class_name, slot_GlobalId) so the constructor that calls
    /// `objc_getClass` per slot at module load is deterministic.
    /// Used by static method dispatch — every
    /// `Cls.static_method(...)` against an `@ObjcClass` alias resolves
    /// the class object through this cache once per module.
    objc_class_cache: std.ArrayList(ObjcClassEntry),
    /// sx-defined Obj-C classes — every `Cls :: @ObjcClass("Cls") { ... }`
    /// declaration WITHOUT `extern`. Insertion-ordered so the
    /// class-registration constructors emit in source order
    /// — parent classes register before children, which matters because
    /// `objc_allocateClassPair(super, ...)` resolves `super` by lookup.
    /// Each entry holds a pointer back into the AST so later passes
    /// (trampoline emission, +alloc/-dealloc synthesis) can re-walk
    /// `members` for fields / methods / `extends =` / `implements =`.
    objc_defined_class_cache: std.ArrayList(ObjcDefinedClassEntry),
    /// Runtime paths of the Java classes the program defines: every
    /// `@JniClass("...") { ... }` without `extern`. They live in the app's
    /// dex, where only the app's class loader finds them.
    jni_defined_classes: std.StringHashMap(void),
    /// The dense member tags of every declared open set, assigned when the
    /// program's sets freeze. A set's own numbering space, so a member's tag is
    /// an index into ITS set and nothing else.
    open_set_tags: std.AutoHashMap(OpenSetMember, i64),
    /// True once the sets have frozen and the numbering above is published.
    /// From there the type table holds every set's final layout, so a size is
    /// measured straight off it.
    open_sets_final: bool = false,
    /// Measurements published BEFORE the freeze, for types whose sets nothing can
    /// still grow. A published measurement is the program's final answer for that
    /// type — which is what lets a compile-time evaluation read a set's size
    /// without waiting for the freeze it cannot reach.
    open_set_layouts: std.AutoHashMap(TypeId, SetLayout),
    /// The default of each type the compiler instantiates itself, folded as a
    /// static initializer folds it: `@BuildOptions` and the list a build
    /// query returns.
    instance_defaults: std.AutoHashMapUnmanaged(TypeId, inst.ConstantValue) = .empty,
    /// The build state every compile-time evaluation reads and writes
    /// `@BuildOptions` through: those lowering runs, those emission runs, and
    /// the build callback.
    build_config: compiler_hooks.BuildConfig = .{},
    /// The blocks a function under construction closed as ones no edge
    /// reaches, each until its function is finalized.
    sealed: std.ArrayList(Sealed) = .empty,
    /// Top-level `asm { … }` blocks, in source order.
    /// Each is verbatim assembly appended to the LLVM module via
    /// `LLVMAppendModuleInlineAsm` at emit time; multiple blocks concatenate.
    global_asm: std.ArrayList([]const u8),
    alloc: Allocator,
    /// Owns the per-instruction operand slices the Builder dupes (aggregate
    /// fields, call args, branch args, switch cases, block params). These live
    /// for the module's lifetime and are never freed individually — an arena
    /// reclaims them all in `deinit`, matching the compiler's arena-style
    /// memory model and keeping the leak-checking test allocator clean.
    slice_arena: std.heap.ArenaAllocator,
    /// True when this module's program imports `std.sx` (and therefore
    /// has the `Context` type). Set by lowering's Pass 0 pre-scan. Read
    /// by emit_llvm to decide whether closure/fn-pointer call sites
    /// need `__sx_ctx` prepended to their LLVM args/types.
    has_implicit_ctx: bool = false,
    /// A compile-time evaluation reached the host, so reusing this product
    /// would skip that work.
    comptime_host_effects: bool = false,
    /// Generated code calls the Objective-C runtime, so the build links it.
    calls_objc_runtime: bool = false,
    /// Active `@test(...)` cases compiled in test mode, in discovery order.
    compiled_tests: std.ArrayList(CompiledTest),

    pub const CompiledTest = struct {
        name: []const u8,
        scope: []const u8,
        file: []const u8,
        line: i32,
        stage: ast.TestStage,
        check_leaks: bool,
        serial: bool,
        skip: ?[]const u8,
        thunk_fid: FuncId,
    };

    pub const Sealed = struct { func: FuncId, block: BlockId };

    /// One member of one open set — the key of the set's own tag space.
    pub const OpenSetMember = struct { set: TypeId, member: TypeId };

    /// A settled measurement of a type an open set's layout decides.
    pub const SetLayout = struct { size: i64, alignment: i64 };

    pub const ObjcSelectorEntry = struct { sel: []const u8, slot: GlobalId };
    pub const ObjcClassEntry = struct { name: []const u8, slot: GlobalId };
    /// Pointer back to the AST node lets later passes re-walk `members`
    /// for fields / methods / `extends =` / `implements =` without
    /// duplicating that data here. `methods` holds emit-time registration
    /// info derived in lower.zig (selector mangling + type encoding +
    /// IMP symbol name) so emit_llvm can call `class_addMethod` per
    /// instance method without re-resolving types from the AST.
    pub const ObjcDefinedClassEntry = struct {
        name: []const u8,
        decl: *const ast.RuntimeClassDecl,
        methods: []const ObjcDefinedMethodEntry = &.{},
        /// Obj-C runtime name of the parent class, with an `extends =` alias
        /// resolved to the class it names — `objc_getClass` /
        /// `objc_allocateClassPair` take the runtime spelling, not the sx
        /// alias. "NSObject" when no `extends =` member is present.
        parent_objc_name: []const u8 = "NSObject",
    };

    pub const ObjcDefinedMethodEntry = struct {
        sel: []const u8, // mangled Obj-C selector (`add:and:`)
        encoding: []const u8, // Apple-runtime type encoding (`v@:ii`)
        imp_name: []const u8, // C-ABI trampoline symbol (`__Cls_method_imp`)
        is_class: bool = false, // true ⇒ register on the metaclass (class methods)
    };

    pub fn init(alloc: Allocator) Module {
        return .{
            .types = TypeTable.init(alloc),
            .functions = std.ArrayList(Function).empty,
            .first_func_by_name = std.AutoHashMap(StringId, FuncId).init(alloc),
            .extern_stubs = std.AutoHashMap(StringId, std.ArrayList(FuncId)).init(alloc),
            .globals = std.ArrayList(Global).empty,
            .impl_table = ImplTable.init(alloc),
            .objc_selector_cache = std.ArrayList(ObjcSelectorEntry).empty,
            .objc_class_cache = std.ArrayList(ObjcClassEntry).empty,
            .objc_defined_class_cache = std.ArrayList(ObjcDefinedClassEntry).empty,
            .jni_defined_classes = std.StringHashMap(void).init(alloc),
            .open_set_tags = std.AutoHashMap(OpenSetMember, i64).init(alloc),
            .open_set_layouts = std.AutoHashMap(TypeId, SetLayout).init(alloc),
            .global_asm = std.ArrayList([]const u8).empty,
            .compiled_tests = std.ArrayList(CompiledTest).empty,
            .alloc = alloc,
            .slice_arena = std.heap.ArenaAllocator.init(alloc),
        };
    }

    pub fn deinit(self: *Module) void {
        for (self.functions.items) |*func| {
            func.deinit(self.alloc);
        }
        self.functions.deinit(self.alloc);
        self.first_func_by_name.deinit();
        var stubs = self.extern_stubs.valueIterator();
        while (stubs.next()) |list| list.deinit(self.alloc);
        self.extern_stubs.deinit();
        self.globals.deinit(self.alloc);
        self.impl_table.deinit();
        self.sealed.deinit(self.alloc);
        self.objc_selector_cache.deinit(self.alloc);
        self.objc_class_cache.deinit(self.alloc);
        self.objc_defined_class_cache.deinit(self.alloc);
        self.jni_defined_classes.deinit();
        self.open_set_tags.deinit();
        self.open_set_layouts.deinit();
        self.instance_defaults.deinit(self.alloc);
        self.global_asm.deinit(self.alloc);
        self.compiled_tests.deinit(self.alloc);
        self.types.deinit();
        self.slice_arena.deinit();
    }

    /// Linear scan — N is the count of UNIQUE selectors per program,
    /// not the count of call sites. Real programs hit dozens, not
    /// millions; a hashmap would be premature here.
    pub fn lookupObjcSelector(self: *const Module, sel: []const u8) ?GlobalId {
        for (self.objc_selector_cache.items) |entry| {
            if (std.mem.eql(u8, entry.sel, sel)) return entry.slot;
        }
        return null;
    }

    pub fn appendObjcSelector(self: *Module, sel: []const u8, slot: GlobalId) void {
        self.objc_selector_cache.append(self.alloc, .{ .sel = sel, .slot = slot }) catch unreachable;
        self.calls_objc_runtime = true;
    }

    /// Linear scan — same rationale as `lookupObjcSelector`.
    pub fn lookupObjcClass(self: *const Module, name: []const u8) ?GlobalId {
        for (self.objc_class_cache.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.slot;
        }
        return null;
    }

    pub fn appendObjcClass(self: *Module, name: []const u8, slot: GlobalId) void {
        self.objc_class_cache.append(self.alloc, .{ .name = name, .slot = slot }) catch unreachable;
        self.calls_objc_runtime = true;
    }

    /// Linear scan over sx-defined Obj-C classes.
    pub fn lookupObjcDefinedClass(self: *const Module, name: []const u8) ?*const ast.RuntimeClassDecl {
        return (self.lookupObjcDefinedClassEntry(name) orelse return null).decl;
    }

    /// The `objc_defined_class_cache` entry for `name`, or null when `name`
    /// is not an sx-defined Obj-C class.
    pub fn lookupObjcDefinedClassEntry(self: *const Module, name: []const u8) ?ObjcDefinedClassEntry {
        for (self.objc_defined_class_cache.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        return null;
    }

    /// sx-defined classes along `extends =` from `start` (inclusive if
    /// `start` is in the cache), nearest first, written into `out`; returns
    /// how many. Stops at a name absent from the cache (extern parent or
    /// NSObject) or at a name already written. Cache names are unique, so the
    /// sequence is at most `objc_defined_class_cache.items.len` long — the
    /// class-pair constructor passes a buffer of that length.
    pub fn objcDefinedAncestors(
        self: *const Module,
        start: []const u8,
        out: []ObjcDefinedClassEntry,
    ) usize {
        var n: usize = 0;
        var walk = start;
        while (n < out.len) {
            const entry = self.lookupObjcDefinedClassEntry(walk) orelse break;
            for (out[0..n]) |prev| {
                if (std.mem.eql(u8, prev.name, entry.name)) return n;
            }
            out[n] = entry;
            n += 1;
            walk = entry.parent_objc_name;
        }
        return n;
    }

    pub fn appendObjcDefinedClass(self: *Module, name: []const u8, decl: *const ast.RuntimeClassDecl) void {
        self.objc_defined_class_cache.append(self.alloc, .{ .name = name, .decl = decl }) catch unreachable;
        self.calls_objc_runtime = true;
    }

    /// Attach derived method-registration data to an existing
    /// `objc_defined_class_cache` entry. emit_llvm reads this slice to
    /// emit `class_addMethod` calls per instance method.
    pub fn setObjcDefinedClassMethods(self: *Module, name: []const u8, methods: []const ObjcDefinedMethodEntry) void {
        for (self.objc_defined_class_cache.items) |*entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                entry.methods = methods;
                return;
            }
        }
    }

    /// Set the resolved Obj-C runtime parent name on a cache entry.
    pub fn setObjcDefinedClassParent(self: *Module, name: []const u8, parent_objc_name: []const u8) void {
        for (self.objc_defined_class_cache.items) |*entry| {
            if (std.mem.eql(u8, entry.name, name)) {
                entry.parent_objc_name = parent_objc_name;
                return;
            }
        }
    }

    pub fn addFunction(self: *Module, func: Function) FuncId {
        const id = FuncId.fromIndex(@intCast(self.functions.items.len));
        const name = func.name;
        self.functions.append(self.alloc, func) catch unreachable;
        const gop = self.first_func_by_name.getOrPut(name) catch @panic("out of memory");
        if (!gop.found_existing) gop.value_ptr.* = id;
        if (func.is_extern) self.indexStub(id);
        return id;
    }

    /// The lowest-index extern stub named `name`.
    pub fn firstStub(self: *const Module, name: StringId) ?FuncId {
        const stubs = self.extern_stubs.get(name) orelse return null;
        return if (stubs.items.len > 0) stubs.items[0] else null;
    }

    /// Makes extern stub `fid` a function that takes a body.
    pub fn promoteStub(self: *Module, fid: FuncId) void {
        const func = self.getFunctionMut(fid);
        std.debug.assert(func.is_extern);
        const stubs = self.extern_stubs.getPtr(func.name).?;
        const at = stubPlace(stubs.items, fid);
        std.debug.assert(at < stubs.items.len and stubs.items[at] == fid);
        _ = stubs.orderedRemove(at);
        func.is_extern = false;
    }

    fn indexStub(self: *Module, fid: FuncId) void {
        const gop = self.extern_stubs.getOrPut(self.getFunction(fid).name) catch unreachable;
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        const at = stubPlace(gop.value_ptr.items, fid);
        std.debug.assert(at == gop.value_ptr.items.len or gop.value_ptr.items[at] != fid);
        gop.value_ptr.insert(self.alloc, at, fid) catch unreachable;
    }

    fn stubPlace(stubs: []const FuncId, fid: FuncId) usize {
        return std.sort.lowerBound(FuncId, stubs, fid, struct {
            fn order(target: FuncId, item: FuncId) std.math.Order {
                return std.math.order(target.index(), item.index());
            }
        }.order);
    }

    /// The function registered under `name`, or null when nothing carries it.
    pub fn funcIdByName(self: *const Module, name: StringId) ?FuncId {
        return self.first_func_by_name.get(name);
    }

    pub fn getFunction(self: *const Module, id: FuncId) *const Function {
        return &self.functions.items[id.index()];
    }

    pub fn getFunctionMut(self: *Module, id: FuncId) *Function {
        return &self.functions.items[id.index()];
    }

    /// Frees `fid`'s body and leaves it an extern stub with its signature.
    pub fn discardToStub(self: *Module, fid: FuncId) void {
        const func = self.getFunctionMut(fid);
        func.deinit(self.alloc);
        func.blocks = .empty;
        func.refs = .empty;
        func.summary = .{};
        func.is_extern = true;
        func.linkage = .external;
        self.indexStub(fid);
    }

    /// Frees `fid`'s body and puts back `stub`, a copy of the function taken
    /// while it was an extern stub. The copy owns no blocks, no table and no
    /// summary.
    pub fn restoreStub(self: *Module, fid: FuncId, stub: Function) void {
        std.debug.assert(stub.is_extern and stub.blocks.capacity == 0 and stub.refs.capacity == 0 and stub.summary.isEmpty());
        const func = self.getFunctionMut(fid);
        func.deinit(self.alloc);
        func.* = stub;
        self.indexStub(fid);
    }

    pub fn addGlobal(self: *Module, global: Global) GlobalId {
        const id = GlobalId.fromIndex(@intCast(self.globals.items.len));
        self.globals.append(self.alloc, global) catch unreachable;
        return id;
    }
};

// ── ImplTable ───────────────────────────────────────────────────────────

pub const ImplKey = struct {
    protocol: TypeId,
    concrete: TypeId,
};

pub const ImplTable = struct {
    map: std.HashMap(ImplKey, []const FuncId, ImplKeyContext, 80),
    alloc: Allocator,

    pub fn init(alloc: Allocator) ImplTable {
        return .{
            .map = std.HashMap(ImplKey, []const FuncId, ImplKeyContext, 80).init(alloc),
            .alloc = alloc,
        };
    }

    pub fn deinit(self: *ImplTable) void {
        self.map.deinit();
    }

    pub fn put(self: *ImplTable, key: ImplKey, methods: []const FuncId) void {
        self.map.put(key, methods) catch unreachable;
    }

    pub fn get(self: *const ImplTable, key: ImplKey) ?[]const FuncId {
        return self.map.get(key);
    }

    const ImplKeyContext = struct {
        pub fn hash(_: ImplKeyContext, key: ImplKey) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(std.mem.asBytes(&key.protocol));
            h.update(std.mem.asBytes(&key.concrete));
            return h.final();
        }

        pub fn eql(_: ImplKeyContext, a: ImplKey, b: ImplKey) bool {
            return a.protocol == b.protocol and a.concrete == b.concrete;
        }
    };
};

// ── Builder ─────────────────────────────────────────────────────────────
// Fluent API for constructing one function at a time.

/// A `const_float` instruction read back from its Ref: the compile-time value
/// and the span it was emitted with.
pub const ConstFloatInfo = struct {
    value: f64,
    span: Span,
};

pub const Builder = struct {
    module: *Module,
    cursor: Cursor = .{},
    /// Source span stamped onto every instruction emitted via `emit`/`emitVoid`
    /// Lowering sets it (save/restore) at each AST node so the IR
    /// carries per-instruction locations for DWARF `.debug_line` + comptime
    /// frame resolution. Defaults empty for instructions emitted outside a
    /// node context (synthetic prologue/epilogue, etc.).
    current_span: Span = .{},
    /// Answers what an instruction typed `.unresolved` is appended as, and
    /// which recovery values a function may hold; null when no lowering
    /// drives this builder.
    recovery: ?Recovery = null,
    /// The CPU features that the target enables in every function.
    cpu_baseline: CpuSet = CpuSet.initEmpty(),
    /// Each call or reference whose callee's CPU features are not in
    /// `cpu_baseline` or the cursor's `cpu_proven`.
    cpu_unproven: std.ArrayList(CpuUnproven) = .empty,

    pub const RecoveryOp = enum { poison, awaiting };

    pub const Recovery = struct {
        ctx: *anyopaque,
        /// The op an instruction typed `.unresolved` that is not already a
        /// recovery value becomes.
        op: *const fn (ctx: *anyopaque) RecoveryOp,
        /// The recovery values the lowering's state lets a function hold
        /// where its body ends.
        allowed: *const fn (ctx: *anyopaque, func: FuncId) verify.Allowed,
    };

    /// Where emission goes: a function, its current block, and the ref its
    /// next instruction takes.
    pub const Cursor = struct {
        func: ?FuncId = null,
        block: ?BlockId = null,
        counter: u32 = 0,
        /// The function holds a `poison` or an `awaiting`.
        recovery: bool = false,
        /// Control left before the cursor: nothing emitted is kept until the
        /// cursor moves to a block an edge reaches.
        dead: bool = false,
        /// The CPU features proven where the cursor is: the function's
        /// `@cpu.enable` and each `@cpu.has` condition that holds on every
        /// path here.
        cpu_proven: CpuSet = CpuSet.initEmpty(),
    };

    /// A call or a reference of a function, emitted where the function's CPU
    /// features are not proven, or a reference of an `@intrinsic`, which has
    /// no address.
    pub const CpuUnproven = struct {
        func: FuncId,
        callee: FuncId,
        span: Span,
        intrinsic_ref: bool = false,
    };

    pub fn init(module: *Module) Builder {
        return .{ .module = module };
    }

    // ── Function setup ──────────────────────────────────────────────

    pub fn beginFunction(self: *Builder, name: StringId, params: []const Function.Param, ret_ty: TypeId) FuncId {
        // An extern stub with this name is upgraded in place.
        if (self.module.firstStub(name)) |id| {
            self.module.promoteStub(id);
            const existing = self.module.getFunctionMut(id);
            existing.linkage = .internal;
            existing.params = self.module.slice_arena.allocator().dupe(Function.Param, params) catch params;
            existing.ret = ret_ty;
            _ = self.enterFunction(id);
            return id;
        }
        const id = self.module.addFunction(Function.init(name, params, ret_ty));
        _ = self.enterFunction(id);
        return id;
    }

    /// Starts `func`'s body: the cursor names `func`, with refs 0..N-1
    /// reserved for its parameters and no block. Returns the cursor it
    /// replaced.
    pub fn enterFunction(self: *Builder, func: FuncId) Cursor {
        const f = self.module.getFunctionMut(func);
        std.debug.assert(f.blocks.items.len == 0 and f.refs.items.len == 0 and f.summary.isEmpty());
        f.under_construction = true;
        const outer = self.cursor;
        self.cursor = .{ .func = func, .counter = @intCast(f.params.len), .cpu_proven = cpuSetOf(f.cpu_features) };
        return outer;
    }

    pub fn restoreCursor(self: *Builder, cursor: Cursor) void {
        self.cursor = cursor;
    }

    /// Declare an extern function (no body, external linkage).
    pub fn declareExtern(self: *Builder, name: StringId, params: []const Function.Param, ret_ty: TypeId) FuncId {
        var func = Function.init(name, params, ret_ty);
        func.is_extern = true;
        func.linkage = .external;
        const id = self.module.addFunction(func);
        return id;
    }

    /// Ends the current function's body, verifies it, and records its
    /// summary: a violation is an internal compiler error.
    pub fn finalize(self: *Builder) void {
        const func = self.cursor.func.?;
        if (self.module.sealed.items.len != 0) self.requireSealed(func);
        self.cursor = .{};
        self.module.getFunctionMut(func).under_construction = false;
        const allowed: verify.Allowed = if (self.recovery) |recovery| recovery.allowed(recovery.ctx, func) else .{};
        var found = verify.verifyFunction(self.module, func, allowed);
        defer found.deinit();
        verify.require(self.module, found);
        self.module.getFunctionMut(func).summary = verify.summarize(self.module, func);
    }

    /// A block of `func` closed as one no edge reaches has gained no edge
    /// since: what was emitted into it was not kept.
    fn requireSealed(self: *Builder, func: FuncId) void {
        var kept: usize = 0;
        for (self.module.sealed.items) |entry| {
            if (entry.func != func) {
                self.module.sealed.items[kept] = entry;
                kept += 1;
            } else if (self.hasEdgeTo(entry.block)) {
                std.debug.panic("internal compiler error: SX-IR function '{s}' reaches block {d}, lowered as one no edge reaches", .{ self.module.types.getString(self.module.getFunction(func).name), entry.block.index() });
            }
        }
        self.module.sealed.shrinkRetainingCapacity(kept);
    }

    // ── Blocks ──────────────────────────────────────────────────────

    pub fn appendBlock(self: *Builder, name: StringId, params: []const TypeId) BlockId {
        const f = self.currentFunc();
        const id = BlockId.fromIndex(@intCast(f.blocks.items.len));
        // Dupe params so the block owns the memory (callers may pass stack slices).
        const owned_params = if (params.len > 0)
            (self.module.slice_arena.allocator().dupe(TypeId, params) catch unreachable)
        else
            params;
        f.blocks.append(self.module.alloc, Block.init(name, owned_params)) catch unreachable;
        return id;
    }

    pub fn switchToBlock(self: *Builder, block: BlockId) void {
        self.cursor.block = block;
        // Record the starting ref index for this block
        const func = self.currentFunc();
        const blk = &func.blocks.items[block.index()];
        blk.first_ref = self.cursor.counter;
        if (self.cursor.dead) self.enterFromDead(block);
    }

    /// Control left at the terminator the cursor stands behind; what reads
    /// the value there reads `Ref.dead`.
    pub fn leave(self: *Builder) Ref {
        self.cursor.dead = true;
        return .dead;
    }

    /// The cursor reached `block` from dead code. An empty block no edge
    /// reaches is dead as well: it holds `unreachable` and nothing else.
    fn enterFromDead(self: *Builder, block: BlockId) void {
        const insts = self.currentFunc().blocks.items[block.index()].insts.items;
        if (insts.len != 0) {
            self.cursor.dead = isTerminator(insts[insts.len - 1].op);
            return;
        }
        self.cursor.dead = false;
        if (block.index() == 0 or self.hasEdgeTo(block)) return;
        self.emitUnreachable();
        self.module.sealed.append(self.module.alloc, .{ .func = self.cursor.func.?, .block = block }) catch unreachable;
        self.cursor.dead = true;
    }

    /// Whether a terminator of `func` names `block`. The edges into a block
    /// come from the blocks made just before it, so the search runs backwards.
    fn hasEdgeTo(self: *Builder, block: BlockId) bool {
        const blocks = self.currentFunc().blocks.items;
        var i = blocks.len;
        while (i > 0) {
            i -= 1;
            const insts = blocks[i].insts.items;
            if (insts.len != 0 and names(insts[insts.len - 1].op, block)) return true;
        }
        return false;
    }

    fn names(terminator: Op, block: BlockId) bool {
        switch (terminator) {
            .br => |b| return b.target == block,
            .cond_br => |c| return c.then_target == block or c.else_target == block,
            .switch_br => |sw| {
                if (sw.default == block) return true;
                for (sw.cases) |case| if (case.target == block) return true;
                for (sw.category_cases) |case| if (case.target == block) return true;
                return false;
            },
            else => return false,
        }
    }

    /// What `Ref.dead` reads as.
    const dead_inst: Inst = .{ .op = .poison, .ty = .unresolved };

    /// The instruction that defined `ref` in the current function, or null
    /// when there is no current function or `ref` names a parameter or no
    /// instruction.
    fn refInst(self: *Builder, ref: Ref) ?*const Inst {
        return self.instIn(self.cursor.func orelse return null, ref);
    }

    fn instIn(self: *Builder, func_id: FuncId, ref: Ref) ?*const Inst {
        const func = self.module.getFunction(func_id);
        const ref_idx = @intFromEnum(ref);
        if (ref_idx < func.params.len) return null;
        const i = ref_idx - func.params.len;
        if (i >= func.refs.items.len) return if (ref == .dead) &dead_inst else null;
        const site = func.refs.items[i];
        return &func.blocks.items[site.block.index()].insts.items[site.index];
    }

    /// Get the type of a previously emitted instruction Ref. A ref that can't
    /// be located (no active function, or an out-of-range ref) has no knowable
    /// type — return the `.unresolved` sentinel rather than a fabricated `.i64`.
    pub fn getRefType(self: *Builder, ref: Ref) TypeId {
        const func_id = self.cursor.func orelse return .unresolved;
        const params = self.module.getFunction(func_id).params;
        const ref_idx = @intFromEnum(ref);
        if (ref_idx < params.len) return params[ref_idx].ty;
        const i = self.refInst(ref) orelse return .unresolved;
        return i.ty;
    }

    /// The Op of the instruction that defined `ref`, or null when the ref is
    /// not an instruction result in the current function (a function/block
    /// parameter, or an out-of-range ref). Returns the Op by value — callers
    /// inspect the defining shape (e.g. "was this value loaded from storage,
    /// and from which address?"), they don't mutate it.
    pub fn getRefOp(self: *Builder, ref: Ref) ?Op {
        const i = self.refInst(ref) orelse return null;
        return i.op;
    }

    /// `getRefOp` of a ref of the function `func_id`.
    pub fn refOpIn(self: *Builder, func_id: FuncId, ref: Ref) ?Op {
        const i = self.instIn(func_id, ref) orelse return null;
        return i.op;
    }

    /// The type of an instruction result of the function `func_id`.
    pub fn refTypeIn(self: *Builder, func_id: FuncId, ref: Ref) ?TypeId {
        const i = self.instIn(func_id, ref) orelse return null;
        return i.ty;
    }

    /// Whether the function `func_id` holds a `poison` or an `awaiting`.
    pub fn holdsRecovery(self: *Builder, func_id: FuncId) bool {
        for (self.module.getFunction(func_id).blocks.items) |block| for (block.insts.items) |i| {
            if (isRecovery(i.op)) return true;
        };
        return false;
    }

    /// If `ref` points at a compile-time `const_float` instruction, return its
    /// value and the span it was emitted with; else null. The implicit
    /// float→int coercion rule reads this to fold an integral literal to its
    /// int (and to locate a non-integral one for its diagnostic).
    pub fn constFloatInfo(self: *Builder, ref: Ref) ?ConstFloatInfo {
        const i = self.refInst(ref) orelse return null;
        return switch (i.op) {
            .const_float => |v| .{ .value = v, .span = i.span },
            else => null,
        };
    }

    // ── Emit helpers ────────────────────────────────────────────────

    pub fn emit(self: *Builder, op: Op, ty: TypeId) Ref {
        return self.emitSpan(op, ty, self.current_span);
    }

    fn emitSpan(self: *Builder, op: Op, ty: TypeId, span: Span) Ref {
        if (self.cursor.dead) return .dead;
        const ref = Ref.fromIndex(self.cursor.counter);
        self.append(.{ .op = op, .ty = ty, .span = span });
        return ref;
    }

    /// Emit an instruction with no meaningful result (terminators, stores).
    pub fn emitVoid(self: *Builder, op: Op, ty: TypeId) void {
        if (self.cursor.dead) return;
        self.append(.{ .op = op, .ty = ty, .span = self.current_span });
    }

    /// An operation over a recovery value is a recovery value of its own
    /// type: `awaiting` when an operand awaits, else `poison`. An instruction
    /// typed `.unresolved` that is neither becomes one, or a `ret` of it
    /// `unreachable`, as the lowering's `recovery` answers.
    fn append(self: *Builder, given: Inst) void {
        var instruction = given;
        if (self.cursor.recovery and !isTerminator(given.op)) {
            if (self.recoveryOperand(given.op)) |op| instruction = .{ .op = recoveryInst(op), .ty = given.ty, .span = given.span };
        }
        if (instruction.ty == .unresolved and !isRecovery(instruction.op)) {
            const recovery = self.recovery.?;
            const op = recovery.op(recovery.ctx);
            instruction = switch (given.op) {
                .ret => .{ .op = .@"unreachable", .ty = .void, .span = given.span },
                else => .{ .op = recoveryInst(op), .ty = .unresolved, .span = given.span },
            };
        }
        if (isRecovery(instruction.op)) self.cursor.recovery = true;
        const func = self.currentFunc();
        const block_id = self.cursor.block.?;
        const block = &func.blocks.items[block_id.index()];
        std.debug.assert(func.params.len + func.refs.items.len == self.cursor.counter);
        func.refs.append(self.module.alloc, .{ .block = block_id, .index = @intCast(block.insts.items.len) }) catch unreachable;
        block.insts.append(self.module.alloc, instruction) catch unreachable;
        self.cursor.counter += 1;
        switch (instruction.op) {
            .call => |c| self.checkCpuProof(c.callee, instruction.span),
            .func_ref => |callee| {
                if (self.module.getFunction(callee).llvm_intrinsic != null) {
                    self.cpu_unproven.append(self.module.alloc, .{ .func = self.cursor.func.?, .callee = callee, .span = instruction.span, .intrinsic_ref = true }) catch unreachable;
                } else self.checkCpuProof(callee, instruction.span);
            },
            else => {},
        }
    }

    /// Records a call or a reference of `callee` whose CPU features the
    /// cursor does not prove.
    fn checkCpuProof(self: *Builder, callee: FuncId, span: Span) void {
        if (!self.cpuProven(self.module.getFunction(callee).cpu_features)) {
            self.cpu_unproven.append(self.module.alloc, .{ .func = self.cursor.func.?, .callee = callee, .span = span }) catch unreachable;
        }
    }

    /// True when every one of `features` is in the baseline or proven at the
    /// cursor.
    pub fn cpuProven(self: *const Builder, features: []const u16) bool {
        for (features) |i| {
            if (!self.cpu_baseline.isSet(i) and !self.cursor.cpu_proven.isSet(i)) return false;
        }
        return true;
    }

    fn isRecovery(op: Op) bool {
        return op == .poison or op == .awaiting;
    }

    fn recoveryInst(op: RecoveryOp) Op {
        return switch (op) {
            .poison => .poison,
            .awaiting => .awaiting,
        };
    }

    fn isTerminator(op: Op) bool {
        return switch (op) {
            .br, .cond_br, .switch_br, .ret, .ret_void, .@"unreachable" => true,
            else => false,
        };
    }

    /// The kind of recovery value among `op`'s operands: `awaiting` when one
    /// awaits, else `poison` when one is a poison.
    fn recoveryOperand(self: *Builder, op: Op) ?RecoveryOp {
        var found: ?RecoveryOp = null;
        switch (op) {
            inline else => |payload| self.scanRecovery(payload, &found),
        }
        return found;
    }

    fn scanRecovery(self: *Builder, value: anytype, found: *?RecoveryOp) void {
        const T = @TypeOf(value);
        if (T == Ref) {
            if (value.isNone()) return;
            const defining = self.refInst(value) orelse return;
            switch (defining.op) {
                .awaiting => found.* = .awaiting,
                .poison => if (found.* == null) {
                    found.* = .poison;
                },
                else => {},
            }
            return;
        }
        switch (@typeInfo(T)) {
            .@"struct" => |s| inline for (s.fields) |f| self.scanRecovery(@field(value, f.name), found),
            .optional => if (value) |v| self.scanRecovery(v, found),
            .pointer => |p| if (p.size == .slice and (p.child == Ref or @typeInfo(p.child) == .@"struct")) {
                for (value) |v| self.scanRecovery(v, found);
            },
            else => {},
        }
    }

    // ── Constants ───────────────────────────────────────────────────

    pub fn constInt(self: *Builder, val: i64, ty: TypeId) Ref {
        return self.emit(.{ .const_int = val }, ty);
    }

    pub fn constFloat(self: *Builder, val: f64, ty: TypeId) Ref {
        return self.emit(.{ .const_float = val }, ty);
    }

    pub fn constBool(self: *Builder, val: bool) Ref {
        return self.emit(.{ .const_bool = val }, .bool);
    }

    pub fn constString(self: *Builder, val: StringId) Ref {
        return self.emit(.{ .const_string = val }, .string);
    }

    pub fn constNull(self: *Builder, ty: TypeId) Ref {
        return self.emit(.const_null, ty);
    }

    pub fn constUndef(self: *Builder, ty: TypeId) Ref {
        return self.emit(.const_undef, ty);
    }

    pub fn poison(self: *Builder, ty: TypeId) Ref {
        return self.emit(.poison, ty);
    }

    pub fn awaiting(self: *Builder, ty: TypeId) Ref {
        return self.emit(.awaiting, ty);
    }

    /// Comptime-only Type value. Produces a `Value.type_tag(tid)` in
    /// the interp; bails loudly in LLVM emit (Type is comptime-only).
    /// The result-Ref's IR type is `.any` to flag the value as
    /// "untyped at runtime" — emitters that try to coerce it will
    /// fail loudly rather than silently materialise the TypeId as an
    /// int.
    pub fn constType(self: *Builder, tid: TypeId) Ref {
        // A Type value is its own 8-byte builtin handle (`.type_value`), a bare
        // i64 carrying `tid.index()` — distinct from the 16-byte boxed `.any`.
        // Flowing it into an `Any` slot boxes it (`{ tag = .any.index(), value =
        // tid }`) via the standard box-any coercion. The interp keeps the
        // high-fidelity `.type_tag` Value for comptime ops.
        return self.emit(.{ .const_type = tid }, .type_value);
    }

    // ── Arithmetic ──────────────────────────────────────────────────

    pub fn add(self: *Builder, lhs: Ref, rhs: Ref, ty: TypeId) Ref {
        return self.emit(.{ .add = .{ .lhs = lhs, .rhs = rhs } }, ty);
    }

    pub fn sub(self: *Builder, lhs: Ref, rhs: Ref, ty: TypeId) Ref {
        return self.emit(.{ .sub = .{ .lhs = lhs, .rhs = rhs } }, ty);
    }

    pub fn mul(self: *Builder, lhs: Ref, rhs: Ref, ty: TypeId) Ref {
        return self.emit(.{ .mul = .{ .lhs = lhs, .rhs = rhs } }, ty);
    }

    pub fn div(self: *Builder, lhs: Ref, rhs: Ref, ty: TypeId) Ref {
        return self.emit(.{ .div = .{ .lhs = lhs, .rhs = rhs } }, ty);
    }

    // ── Comparison ──────────────────────────────────────────────────

    pub fn cmpEq(self: *Builder, lhs: Ref, rhs: Ref) Ref {
        return self.emit(.{ .cmp_eq = .{ .lhs = lhs, .rhs = rhs } }, .bool);
    }

    pub fn cmpLt(self: *Builder, lhs: Ref, rhs: Ref) Ref {
        return self.emit(.{ .cmp_lt = .{ .lhs = lhs, .rhs = rhs } }, .bool);
    }

    pub fn cmpGt(self: *Builder, lhs: Ref, rhs: Ref) Ref {
        return self.emit(.{ .cmp_gt = .{ .lhs = lhs, .rhs = rhs } }, .bool);
    }

    // ── Memory ──────────────────────────────────────────────────────

    pub fn alloca(self: *Builder, ty: TypeId) Ref {
        return self.allocaAligned(ty, self.module.types.typeAlignBytes(ty));
    }

    pub fn allocaAligned(self: *Builder, ty: TypeId, alignment: usize) Ref {
        const ptr_ty = self.module.types.ptrTo(ty);
        return self.emit(.{ .alloca = .{ .ty = ty, .alignment = alignment } }, ptr_ty);
    }

    pub fn load(self: *Builder, ptr: Ref, ty: TypeId) Ref {
        return self.emit(.{ .load = .{ .operand = ptr } }, ty);
    }

    pub fn store(self: *Builder, ptr: Ref, val: Ref) void {
        const val_ty = self.getRefType(val);
        self.emitVoid(.{ .store = .{ .ptr = ptr, .val = val, .val_ty = val_ty } }, .void);
    }

    // ── Struct ops ──────────────────────────────────────────────────

    pub fn structInit(self: *Builder, fields: []const Ref, ty: TypeId) Ref {
        const owned = self.module.slice_arena.allocator().dupe(Ref, fields) catch unreachable;
        return self.emit(.{ .struct_init = .{ .fields = owned } }, ty);
    }

    pub fn structGet(self: *Builder, base: Ref, field_index: u32, ty: TypeId) Ref {
        return self.emit(.{ .struct_get = .{ .base = base, .field_index = field_index } }, ty);
    }

    pub fn structGep(self: *Builder, base: Ref, field_index: u32, ty: TypeId) Ref {
        return self.emit(.{ .struct_gep = .{ .base = base, .field_index = field_index } }, ty);
    }

    pub fn structGepTyped(self: *Builder, base: Ref, field_index: u32, ty: TypeId, base_type: TypeId) Ref {
        return self.emit(.{ .struct_gep = .{ .base = base, .field_index = field_index, .base_type = base_type } }, ty);
    }

    // ── Enum ops ────────────────────────────────────────────────────

    pub fn enumInit(self: *Builder, tag: i64, payload: Ref, ty: TypeId) Ref {
        return self.emit(.{ .enum_init = .{ .tag = tag, .payload = payload } }, ty);
    }

    pub fn enumTag(self: *Builder, val: Ref, tag_ty: TypeId) Ref {
        return self.emit(.{ .enum_tag = .{ .operand = val } }, tag_ty);
    }

    // ── Optional ops ────────────────────────────────────────────────

    pub fn optionalWrap(self: *Builder, val: Ref, ty: TypeId) Ref {
        return self.emit(.{ .optional_wrap = .{ .operand = val } }, ty);
    }

    pub fn optionalUnwrap(self: *Builder, val: Ref, ty: TypeId) Ref {
        return self.emit(.{ .optional_unwrap = .{ .operand = val } }, ty);
    }

    pub fn optionalHasValue(self: *Builder, val: Ref) Ref {
        return self.emit(.{ .optional_has_value = .{ .operand = val } }, .bool);
    }

    // ── Calls ───────────────────────────────────────────────────────

    pub fn call(self: *Builder, callee: FuncId, args: []const Ref, ret_ty: TypeId) Ref {
        const owned = self.module.slice_arena.allocator().dupe(Ref, args) catch unreachable;
        return self.emit(.{ .call = .{ .callee = callee, .args = owned } }, ret_ty);
    }

    pub fn callClosure(self: *Builder, callee: Ref, args: []const Ref, ret_ty: TypeId) Ref {
        const owned = self.module.slice_arena.allocator().dupe(Ref, args) catch unreachable;
        return self.emit(.{ .call_closure = .{ .callee = callee, .args = owned } }, ret_ty);
    }

    pub fn callBuiltin(self: *Builder, builtin: inst.BuiltinId, args: []const Ref, ret_ty: TypeId) Ref {
        const owned = self.module.slice_arena.allocator().dupe(Ref, args) catch unreachable;
        return self.emit(.{ .call_builtin = .{ .builtin = builtin, .args = owned } }, ret_ty);
    }

    // ── Closure ─────────────────────────────────────────────────────

    pub fn closureCreate(self: *Builder, func_id: FuncId, env: Ref, ty: TypeId) Ref {
        return self.emit(.{ .closure_create = .{ .func = func_id, .env = env } }, ty);
    }

    // ── Conversions ─────────────────────────────────────────────────

    pub fn widen(self: *Builder, operand: Ref, from: TypeId, to: TypeId) Ref {
        return self.emit(.{ .widen = .{ .operand = operand, .from = from, .to = to } }, to);
    }

    pub fn narrow(self: *Builder, operand: Ref, from: TypeId, to: TypeId) Ref {
        return self.emit(.{ .narrow = .{ .operand = operand, .from = from, .to = to } }, to);
    }

    // ── Any ─────────────────────────────────────────────────────────

    /// The operand addresses storage of source_type; value refs use boxAnyOf.
    pub fn boxAnyAt(self: *Builder, operand_addr: Ref, source_type: TypeId) Ref {
        return self.emit(.{ .box_any = .{ .operand = operand_addr, .source_type = source_type } }, .any);
    }

    pub fn anyData(self: *Builder, operand: Ref, ptr_ty: TypeId) Ref {
        return self.emit(.{ .any_data = .{ .operand = operand } }, ptr_ty);
    }

    pub fn makeAny(self: *Builder, tag: Ref, data: Ref) Ref {
        return self.emit(.{ .make_any = .{ .tag = tag, .data = data } }, .any);
    }

    // ── Terminators ─────────────────────────────────────────────────

    pub fn br(self: *Builder, target: BlockId, args: []const Ref) void {
        const owned = self.module.slice_arena.allocator().dupe(Ref, args) catch unreachable;
        self.emitVoid(.{ .br = .{ .target = target, .args = owned } }, .void);
    }

    pub fn condBr(self: *Builder, cond: Ref, then_target: BlockId, then_args: []const Ref, else_target: BlockId, else_args: []const Ref) void {
        const t_args = self.module.slice_arena.allocator().dupe(Ref, then_args) catch unreachable;
        const e_args = self.module.slice_arena.allocator().dupe(Ref, else_args) catch unreachable;
        self.emitVoid(.{ .cond_br = .{
            .cond = cond,
            .then_target = then_target,
            .then_args = t_args,
            .else_target = else_target,
            .else_args = e_args,
        } }, .void);
    }

    pub fn ret(self: *Builder, val: Ref, ty: TypeId) void {
        self.emitVoid(.{ .ret = .{ .operand = val } }, ty);
    }

    pub fn retVoid(self: *Builder) void {
        self.emitVoid(.ret_void, .void);
    }

    pub fn switchBr(self: *Builder, operand: Ref, cases: []const inst.SwitchBranch.Case, default: BlockId, default_args: []const Ref) void {
        const owned_cases = self.module.slice_arena.allocator().dupe(inst.SwitchBranch.Case, cases) catch unreachable;
        const owned_default_args = self.module.slice_arena.allocator().dupe(Ref, default_args) catch unreachable;
        self.emitVoid(.{ .switch_br = .{
            .operand = operand,
            .cases = owned_cases,
            .default = default,
            .default_args = owned_default_args,
        } }, .void);
    }

    pub fn categorySwitchBr(self: *Builder, operand: Ref, cases: []const inst.SwitchBranch.Case, category_cases: []const inst.SwitchBranch.CategoryCase, default: BlockId) void {
        const arena = self.module.slice_arena.allocator();
        self.emitVoid(.{ .switch_br = .{
            .operand = operand,
            .cases = arena.dupe(inst.SwitchBranch.Case, cases) catch unreachable,
            .category_cases = arena.dupe(inst.SwitchBranch.CategoryCase, category_cases) catch unreachable,
            .default = default,
            .default_args = &.{},
        } }, .void);
    }

    pub fn emitUnreachable(self: *Builder) void {
        self.emitVoid(.@"unreachable", .void);
    }

    // ── Block params ───────────────────────────────────────────────

    pub fn blockParam(self: *Builder, block: BlockId, param_index: u32, ty: TypeId) Ref {
        return self.emit(.{ .block_param = .{ .block = block, .param_index = param_index } }, ty);
    }

    // ── Internal helpers ────────────────────────────────────────────

    pub fn currentFunc(self: *Builder) *Function {
        return self.module.getFunctionMut(self.cursor.func.?);
    }
};
