const std = @import("std");
const lower_cpu = @import("cpu.zig");
const lower_generic = @import("generic.zig");
const instances = @import("../instances.zig");
const ast = @import("../../ast.zig");
const Node = ast.Node;
const types = @import("../types.zig");
const inst_mod = @import("../inst.zig");
const generics_mod = @import("../generics.zig");
const lower_bound = @import("bound.zig");
const lower_init_plan = @import("init_plan.zig");
const lower_comptime = @import("comptime.zig");
const lower_template = @import("template.zig");

const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const FuncId = inst_mod.FuncId;
const Function = inst_mod.Function;

const lower = @import("../lower.zig");
const lower_returns = @import("returns.zig");
const Lowering = lower.Lowering;
const Scope = lower.Scope;

/// Lower each pack element to a Ref: `pack_name[i]` when `method` is null,
/// or `pack_name[i].method()` when given. Synthesizes the index/field/call
/// AST per element and lowers it (substitution turns `xs[i]` into the
/// concrete arg; UFCS dispatches the method). Caller owns the returned slice.
pub fn lowerPackElems(self: *Lowering, pack_name: []const u8, method: ?[]const u8, span: ast.Span) []Ref {
    const n: u32 = if (self.pack_param_count) |ppc| (ppc.get(pack_name) orelse 0) else 0;
    var refs = std.ArrayList(Ref).empty;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const id_node = self.alloc.create(Node) catch break;
        id_node.* = .{ .span = span, .data = .{ .identifier = .{ .name = pack_name } } };
        const idx_node = self.alloc.create(Node) catch break;
        idx_node.* = .{ .span = span, .data = .{ .int_literal = .{ .value = @intCast(i) } } };
        const index_node = self.alloc.create(Node) catch break;
        index_node.* = .{ .span = span, .data = .{ .index_expr = .{ .object = id_node, .index = idx_node } } };
        var elem_node = index_node;
        if (method) |m| {
            const fa_node = self.alloc.create(Node) catch break;
            fa_node.* = .{ .span = span, .data = .{ .field_access = .{ .object = index_node, .field = m } } };
            const call_node = self.alloc.create(Node) catch break;
            call_node.* = .{ .span = span, .data = .{ .call = .{ .callee = fa_node, .args = &.{} } } };
            elem_node = call_node;
        }
        refs.append(self.alloc, self.lowerExpr(elem_node)) catch break;
    }
    return refs.toOwnedSlice(self.alloc) catch &.{};
}

/// Value-position pack projection `xs.<method>`: call the (zero-arg)
/// protocol method on each element and collect the results into a tuple
/// `(xs[0].<method>(), …, xs[N-1].<method>())`. N=0 yields the empty tuple.
pub fn lowerPackValueProjection(self: *Lowering, pack_name: []const u8, method: []const u8, span: ast.Span) Ref {
    const refs = self.lowerPackElems(pack_name, method, span);
    defer self.alloc.free(refs);
    var tys = std.ArrayList(TypeId).empty;
    defer tys.deinit(self.alloc);
    for (refs) |r| tys.append(self.alloc, self.builder.getRefType(r)) catch {};
    const tuple_ty = self.module.types.internProduct(tys.items, null);
    const owned = self.alloc.dupe(Ref, refs) catch return self.builder.constInt(0, .void);
    return self.builder.structInit(owned, tuple_ty);
}

/// If `operand` is a pack spread — `..xs` (bare pack) or `..xs.method`
/// (per-element projection) — return the per-element Refs to splice into a
/// call's positional args. Null when it's not a pack spread (e.g. a runtime
/// slice `..arr`, handled by the slice-variadic path). Caller owns the slice.
pub fn packSpreadRefs(self: *Lowering, operand: *const Node, span: ast.Span) ?[]Ref {
    const ppc = self.pack_param_count orelse return null;
    switch (operand.data) {
        .identifier => |id| {
            if (ppc.contains(id.name)) return self.lowerPackElems(id.name, null, span);
        },
        .field_access => |fa| {
            if (fa.object.data == .identifier and ppc.contains(fa.object.data.identifier.name)) {
                return self.lowerPackElems(fa.object.data.identifier.name, fa.field, span);
            }
        },
        else => {},
    }
    return null;
}

/// Value spread (specs.md §"Tuple parallels"): `..t` where `t` is a concrete
/// TUPLE or fixed-length ARRAY value spreads its elements into a call's
/// positional args — this is how a materialized pack `.(..xs)` is later
/// re-spread (`f(..stored)`). Lowers the operand ONCE and returns one Ref per
/// element. Null when the operand is not a tuple/array value: a runtime slice
/// has no comptime-known length and stays on the slice-variadic path
/// (`packVariadicCallArgs`). Caller owns the returned slice.
pub fn valueSpreadRefs(self: *Lowering, operand: *const Node, span: ast.Span) ?[]Ref {
    _ = span;
    const ty = self.inferExprType(operand);
    if (ty.isBuiltin()) return null;
    switch (self.module.types.get(ty)) {
        .@"struct" => |s| {
            const obj = self.lowerExpr(operand);
            var refs = std.ArrayList(Ref).empty;
            for (s.fields, 0..) |f, i| {
                refs.append(self.alloc, self.builder.structGet(obj, @intCast(i), f.ty)) catch break;
            }
            return refs.toOwnedSlice(self.alloc) catch &.{};
        },
        .array => |a| {
            // GEP + load each element from the array's storage; a
            // non-addressable array value is spilled to a temp slot first
            // (never `index_get` on the loaded VALUE).
            const storage = self.getExprAlloca(operand) orelse blk: {
                const v = self.lowerExpr(operand);
                const slot = self.builder.alloca(ty);
                self.builder.store(slot, v);
                break :blk slot;
            };
            const elem_ptr_ty = self.module.types.ptrTo(a.element);
            var refs = std.ArrayList(Ref).empty;
            var i: u32 = 0;
            while (i < a.length) : (i += 1) {
                const idx = self.builder.constInt(@intCast(i), .i64);
                const gep = self.builder.emit(.{ .index_gep = .{ .lhs = storage, .rhs = idx } }, elem_ptr_ty);
                refs.append(self.alloc, self.builder.load(gep, a.element)) catch break;
            }
            return refs.toOwnedSlice(self.alloc) catch &.{};
        },
        else => return null,
    }
}

/// Materialize a pack's monomorphized element VALUES into a tuple —
/// `.(xs[0], …, xs[N-1])`. Used when a closure captures a pack: the pack is
/// comptime state of the enclosing mono (arg AST + `__pack_*` params) and
/// cannot be re-expanded inside the deferred body, whose frame is a different
/// function — so the capture stores this tuple BY VALUE in the closure env,
/// and the body spreads/indexes it as an ordinary tuple.
pub fn materializePackTuple(self: *Lowering, pack_name: []const u8, span: ast.Span) struct { ref: Ref, ty: TypeId } {
    const refs = self.lowerPackElems(pack_name, null, span);
    defer self.alloc.free(refs);
    var tys = std.ArrayList(TypeId).empty;
    defer tys.deinit(self.alloc);
    for (refs) |r| tys.append(self.alloc, self.builder.getRefType(r)) catch {};
    const tuple_ty = self.module.types.internProduct(tys.items, null);
    const owned = self.alloc.dupe(Ref, refs) catch &.{};
    return .{ .ref = self.builder.structInit(owned, tuple_ty), .ty = tuple_ty };
}

/// Detect `<pack_name>[<int_literal>]` where the literal exceeds
/// the pack arity (or is negative). Emits a diagnostic and
/// returns true; caller skips the standard indexing path and
/// returns a placeholder Ref. Returns false for non-pack bases,
/// non-literal indices, or in-range indices.
pub fn diagPackIndexOOB(self: *Lowering, ie: *const ast.IndexExpr) bool {
    const ppc = self.pack_param_count orelse return false;
    if (ie.object.data != .identifier) return false;
    const pack_name = ie.object.data.identifier.name;
    const n = ppc.get(pack_name) orelse return false;
    // Any comptime index (int literal or a comptime-constant cursor) that's
    // out of range — runtime indices are handled by the caller's
    // must-be-comptime check.
    const raw: i64 = self.comptimeIndexOf(ie.index) orelse return false;
    if (raw >= 0 and @as(u32, @intCast(raw)) < n) return false;
    if (self.diagnostics) |diags| {
        diags.addFmt(.err, ie.index.span, "pack index {} out of bounds: '{s}' has {} element{s}", .{
            raw, pack_name, n, if (n == 1) @as([]const u8, "") else @as([]const u8, "s"),
        });
    }
    return true;
}

/// Returns the call-site arg AST node when `ie` matches
/// `<pack_name>[<comptime_int_literal>]` with the pack name bound
/// in the active `pack_arg_nodes` map and the index in range.
/// Otherwise null — caller falls back to standard slice indexing.
pub fn packArgNodeAt(self: *Lowering, ie: *const ast.IndexExpr) ?*const Node {
    const pan = self.pack_arg_nodes orelse return null;
    if (ie.object.data != .identifier) return null;
    const arg_nodes = pan.get(ie.object.data.identifier.name) orelse return null;
    const raw: i64 = self.comptimeIndexOf(ie.index) orelse return null;
    if (raw < 0) return null;
    const i: usize = @intCast(raw);
    if (i >= arg_nodes.len) return null;
    return arg_nodes[i];
}

/// Resolve an index expression to a comptime-known integer: a literal, or a
/// comptime constant that projects to an `int_val`. Otherwise null.
pub fn comptimeIndexOf(self: *Lowering, index: *const Node) ?i64 {
    switch (index.data) {
        .int_literal => |lit| return lit.value,
        .char_literal => |lit| return lit.value,
        else => {
            const cv = self.evalComptimeValue(index).get() orelse return null;
            return if (cv == .int_val) cv.int_val else null;
        },
    }
}

const PackValueKind = enum { storage, call_arg, return_value, runtime_iter, generic };

/// `xs` is a pack name used where a runtime value is required. A pack is
/// comptime-only, so this is an error — with a context-tailored
/// suggestion for how to express the intent instead.
pub fn diagPackAsValue(self: *Lowering, name: []const u8, span: ast.Span, kind: PackValueKind) Ref {
    if (self.diagnostics) |d| {
        const id = d.addFmtId(.err, span, "pack '{s}' has no runtime value — a pack is comptime-only and can't be used as a value here", .{name});
        switch (kind) {
            .storage => d.addHelpFmt(id, span, null, "to store it, materialize a tuple: `(..{s})`", .{name}),
            .call_arg => d.addHelpFmt(id, span, null, "to pass runtime values, use a slice (`[]any`/`[]P`) instead of a pack", .{}),
            .return_value => d.addHelpFmt(id, span, null, "to return it, return a tuple `(..{s})` and make the return type that tuple", .{name}),
            .runtime_iter => d.addHelpFmt(id, span, null, "to iterate at comptime use `inline for x in {s}` (or `inline for i in 0..{s}.len` for the index); for a runtime loop declare it as `..{s}: []P` (an interface slice) instead of a pack", .{ name, name, name }),
            .generic => d.addHelpFmt(id, span, null, "to store runtime values, use a tuple or slice instead of a pack", .{}),
        }
    }
    return self.poison(.unresolved);
}

/// True when `name` is a pack parameter bound in the current mono body.
pub fn isPackName(self: *Lowering, name: []const u8) bool {
    const ppc = self.pack_param_count orelse return false;
    return ppc.contains(name);
}

/// `xx <pack>` with a slice target: materialize the comptime pack into a
/// runtime `[]elem` by lowering each element node and boxing (`[]Any`) or
/// `xx`-erasing (`[]P`) it into a stack `[N]elem`, then return the slice.
/// This is the explicit pack→slice bridge.
pub fn lowerPackToSlice(self: *Lowering, pack_name: []const u8, slice_ty: TypeId) Ref {
    const arg_nodes = (self.pack_arg_nodes orelse return self.typelessRecovery()).get(pack_name) orelse
        return self.typelessRecovery();
    const elem_ty = self.module.types.sliceInfoOf(slice_ty).?.element;
    const is_any = elem_ty == .any;
    const elem_is_protocol = blk: {
        if (elem_ty.isBuiltin()) break :blk false;
        const ei = self.module.types.get(elem_ty);
        break :blk ei == .@"struct" and ei.@"struct".is_protocol;
    };
    const slice_slot = self.builder.alloca(slice_ty);
    const ptr_gep = self.builder.structGepTyped(slice_slot, 0, self.module.types.ptrTo(self.module.types.ptrTo(elem_ty)), slice_ty);
    const len_gep = self.builder.structGepTyped(slice_slot, 1, self.module.types.ptrTo(.i64), slice_ty);
    if (arg_nodes.len == 0) {
        self.builder.store(ptr_gep, self.builder.constNull(self.module.types.ptrTo(elem_ty)));
        self.builder.store(len_gep, self.builder.constInt(0, .i64));
        return self.builder.load(slice_slot, slice_ty);
    }
    const array_ty = self.module.types.arrayOf(elem_ty, @intCast(arg_nodes.len));
    const array_slot = self.builder.alloca(array_ty);
    for (arg_nodes, 0..) |arg, i| {
        var val = self.lowerExpr(arg);
        var source_ty = self.inferExprType(arg);
        if (source_ty == .unresolved) source_ty = self.builder.getRefType(val);
        if (is_any) {
            if (source_ty != .any) val = self.boxAnyOf(val, source_ty, arg);
        } else if (elem_is_protocol) {
            if (source_ty != elem_ty) val = self.buildProtocolErasure(val, arg, source_ty, elem_ty);
        } else if (source_ty != elem_ty) {
            val = self.coerceExplicit(val, source_ty, elem_ty);
        }
        const ep = self.builder.emit(.{ .index_gep = .{ .lhs = array_slot, .rhs = self.builder.constInt(@intCast(i), .i64) } }, self.module.types.ptrTo(elem_ty));
        self.builder.store(ep, val);
    }
    const data_ptr = self.builder.emit(.{ .index_gep = .{ .lhs = array_slot, .rhs = self.builder.constInt(0, .i64) } }, self.module.types.ptrTo(elem_ty));
    self.builder.store(ptr_gep, data_ptr);
    self.builder.store(len_gep, self.builder.constInt(@intCast(arg_nodes.len), .i64));
    return self.builder.load(slice_slot, slice_ty);
}

/// Pack variadic arguments into a []Any slice. Each arg is boxed as Any {tag, value},
/// stored into a stack-allocated array, and the slice {ptr, len} is bound to param_name.
pub fn lowerVariadicArgs(self: *Lowering, param_name: []const u8, call_args: []const *const Node, start_idx: usize) void {
    const any_slice_ty = self.module.types.sliceOf(.any);
    const n = if (call_args.len > start_idx) call_args.len - start_idx else 0;

    if (n == 0) {
        // Empty slice: {null, 0}
        const null_ptr = self.builder.constNull(self.module.types.ptrTo(.any));
        const zero_len = self.builder.constInt(0, .i64);
        const slice_slot = self.builder.alloca(any_slice_ty);
        // Store ptr (field 0) and len (field 1) into the slice alloca
        const ptr_gep = self.builder.structGepTyped(slice_slot, 0, self.module.types.ptrTo(self.module.types.ptrTo(.any)), any_slice_ty);
        self.builder.store(ptr_gep, null_ptr);
        const len_gep = self.builder.structGepTyped(slice_slot, 1, self.module.types.ptrTo(.i64), any_slice_ty);
        self.builder.store(len_gep, zero_len);
        if (self.scope) |scope| {
            scope.put(param_name, .{ .ref = slice_slot, .ty = any_slice_ty, .is_alloca = true });
        }
        return;
    }

    // Allocate stack array [N x Any]
    const array_ty = self.module.types.arrayOf(.any, @intCast(n));
    const array_slot = self.builder.alloca(array_ty);

    // Box each arg and store into array
    for (call_args[start_idx..], 0..) |arg, i| {
        var val = self.lowerExpr(arg);
        var source_ty = self.inferExprType(arg);
        // If AST-based inference falls back to .i64 but the lowered ref is a string/struct, use that
        if (source_ty == .unresolved) {
            const ref_ty = self.builder.getRefType(val);
            switch (self.module.types.get(ref_ty)) {
                .f32, .f64, .bool, .@"struct", .slice, .optional, .closure => source_ty = ref_ty,
                else => {},
            }
        }
        // Auto-unwrap optionals: box inner value if present, else box string "null"
        if (!source_ty.isBuiltin()) {
            const opt_info = self.module.types.get(source_ty);
            if (opt_info == .optional) {
                const child_ty = opt_info.optional.child;
                const has_val = self.builder.emit(.{ .optional_has_value = .{ .operand = val } }, .bool);
                const some_bb = self.freshBlock("opt.some");
                const none_bb = self.freshBlock("opt.none");
                const merge_bb = self.freshBlockWithParams("opt.merge", &.{TypeId.any});
                self.builder.condBr(has_val, some_bb, &.{}, none_bb, &.{});
                self.builder.switchToBlock(some_bb);
                const unwrapped = self.builder.emit(.{ .optional_unwrap = .{ .operand = val } }, child_ty);
                const boxed_inner = self.boxAnyOf(unwrapped, child_ty, null);
                self.builder.br(merge_bb, &.{boxed_inner});
                self.builder.switchToBlock(none_bb);
                const null_str_id = self.module.types.internString("null");
                const null_str = self.builder.constString(null_str_id);
                const boxed_null = self.boxAnyOf(null_str, .string, null);
                self.builder.br(merge_bb, &.{boxed_null});
                self.builder.switchToBlock(merge_bb);
                val = self.builder.blockParam(merge_bb, 0, TypeId.any);
                source_ty = .any;
            }
        }
        const boxed = if (source_ty == .any) val else self.boxAnyOf(val, source_ty, arg);
        // GEP to array[i] and store
        const idx_ref = self.builder.constInt(@intCast(i), .i64);
        const elem_ptr = self.builder.emit(.{ .index_gep = .{ .lhs = array_slot, .rhs = idx_ref } }, self.module.types.ptrTo(.any));
        self.builder.store(elem_ptr, boxed);
    }

    // Build slice {ptr_to_first_element, len}
    const slice_slot = self.builder.alloca(any_slice_ty);
    // Get pointer to first element (array_slot is *[N x Any], GEP to element 0 gives *Any)
    const zero = self.builder.constInt(0, .i64);
    const data_ptr = self.builder.emit(.{ .index_gep = .{ .lhs = array_slot, .rhs = zero } }, self.module.types.ptrTo(.any));
    const len_ref = self.builder.constInt(@intCast(n), .i64);
    // Store into slice fields
    const ptr_gep = self.builder.structGepTyped(slice_slot, 0, self.module.types.ptrTo(self.module.types.ptrTo(.any)), any_slice_ty);
    self.builder.store(ptr_gep, data_ptr);
    const len_gep = self.builder.structGepTyped(slice_slot, 1, self.module.types.ptrTo(.i64), any_slice_ty);
    self.builder.store(len_gep, len_ref);

    if (self.scope) |scope| {
        scope.put(param_name, .{ .ref = slice_slot, .ty = any_slice_ty, .is_alloca = true });
    }
}

/// Pack variadic args into a slice for regular function calls.
/// Detects variadic params in the function decl, packs remaining args into a typed slice,
/// and replaces the args list with [fixed_args..., slice_ref].
pub fn packVariadicCallArgs(self: *Lowering, fd: *const ast.FnDecl, c: *const ast.Call, args: *std.ArrayList(Ref)) void {
    // A lib-less C-import variadic via the `@extern` attribute (or `@import c`
    // `@extern` attribute — uses the C calling convention's `...` tail: extras are
    // passed through directly with default argument promotion (handled at the
    // call site), not packed into an sx slice. Mirrors the `is_variadic` drop
    // in `declareFunction`.
    if ((fd.extern_export == .extern_) and
        fd.params.len > 0 and fd.params[fd.params.len - 1].is_variadic)
    {
        // `..name: []U` asserts that every tail argument is a `U`, so each one
        // takes the ordinary implicit typed-parameter conversion to `U` before
        // the default argument promotions apply. A refused argument is replaced
        // by the declared element, so what the promotions then judge is the tail
        // the signature states rather than the slot a diagnostic just named.
        const fixed = ast.fixedParamCount(fd.params);
        const declared = self.resolveTypeWithBindings(fd.params[fd.params.len - 1].type_expr);
        if (self.module.types.sliceInfoOf(declared)) |declared_slice| {
            const elem = declared_slice.element;
            for (args.items[@min(fixed, args.items.len)..]) |*arg| {
                const src_ty = self.builder.getRefType(arg.*);
                const checked = self.coerceChecked(arg.*, src_ty, elem);
                arg.* = if (checked.refused) self.builder.constUndef(elem) else checked.ref;
            }
        }
        return;
    }
    // Find variadic param index. The two surface forms differ in
    // what `p.type_expr` resolves to: `name: ..T` declares T
    // (element type), `..name: []T` declares []T (already a
    // slice). Unwrap the latter so the per-element packing below
    // sees T in both cases.
    var variadic_idx: ?usize = null;
    var elem_ty: TypeId = .any;
    var len_ty: TypeId = .i64;
    for (fd.params, 0..) |p, i| {
        if (p.is_variadic) {
            variadic_idx = i;
            const declared = self.resolveTypeWithBindings(p.type_expr);
            elem_ty = declared;
            if (self.module.types.sliceInfoOf(declared)) |declared_slice| {
                elem_ty = declared_slice.element;
                len_ty = declared_slice.len_type;
            }
            break;
        }
    }
    const vi = variadic_idx orelse return; // no variadic param

    // Number of non-variadic args
    const fixed_count = vi;
    const variadic_count = if (args.items.len > fixed_count) args.items.len - fixed_count else 0;
    const slice_ty = self.module.types.sliceOfLen(elem_ty, len_ty);

    // Check for spread operator: sum(..arr) — single spread arg becomes the slice directly.
    // Only a SLICE/ARRAY operand passes through whole: a tuple operand was
    // already expanded element-wise at the call's arg loop (value spread) and
    // repacks via the generic path below — passing a tuple through as-is was
    // a call-signature mismatch that fails LLVM verification.
    if (variadic_count == 1 and fixed_count < c.args.len) {
        const arg_node = c.args[fixed_count];
        if (arg_node.data == .spread_expr) {
            const spread = arg_node.data.spread_expr;
            const arr_ty = self.inferExprType(spread.operand);
            const arr_info: ?types.TypeInfo = if (arr_ty.isBuiltin()) null else self.module.types.get(arr_ty);
            if (self.module.types.sliceInfoOf(arr_ty) != null or (arr_info != null and arr_info.? == .array)) {
                const arr_val = self.lowerExpr(spread.operand);
                // Convert array to slice. For an ADDRESSABLE array build a
                // zero-copy VIEW over its storage (consistent
                // with the direct-arg array→slice coercion and the aliasing
                // subslice), so `sum(..arr)` sees the same backing as `arr`. A
                // NON-addressable rvalue array (`sum(..makeArr())`) keeps the
                // copying `array_to_slice` op: this is a call ARGUMENT, so the
                // temp lives for the call's duration — a copy is SOUND.
                const slice_val = if (arr_info != null and arr_info.? == .array)
                    self.arrayToSliceView(arr_val, arr_ty, slice_ty) orelse
                        self.builder.emit(.{ .array_to_slice = .{ .operand = arr_val } }, slice_ty)
                else
                    arr_val;
                args.shrinkRetainingCapacity(fixed_count);
                args.append(self.alloc, slice_val) catch unreachable;
                return;
            }
            if (arr_info == null or arr_info.? != .@"struct") {
                // Not spreadable at all (scalar / struct / …): the arg loop
                // left a `Ref.none` placeholder that must never reach the
                // backend — diagnose, drop it, and pack zero variadic args
                // (diagnostics abort before codegen; the shape just has to
                // stay type-correct).
                if (self.diagnostics) |d| {
                    d.addFmt(.err, arg_node.span, "cannot spread a value of type '{s}' — '..' expects a comptime pack, a tuple, an array, or a slice", .{self.formatTypeName(arr_ty)});
                }
                const null_ptr = self.builder.constNull(self.module.types.ptrTo(elem_ty));
                const zero_len = self.builder.constInt(0, len_ty);
                const slice_slot = self.builder.alloca(slice_ty);
                const ptr_gep = self.builder.structGepTyped(slice_slot, 0, self.module.types.ptrTo(self.module.types.ptrTo(elem_ty)), slice_ty);
                self.builder.store(ptr_gep, null_ptr);
                const len_gep = self.builder.structGepTyped(slice_slot, 1, self.module.types.ptrTo(len_ty), slice_ty);
                self.builder.store(len_gep, zero_len);
                args.shrinkRetainingCapacity(fixed_count);
                args.append(self.alloc, self.builder.load(slice_slot, slice_ty)) catch unreachable;
                return;
            }
            // A tuple operand: elements were spliced into `args` by the call's
            // arg loop — fall through to the generic per-element packing.
        }
    }

    if (variadic_count == 0) {
        // Empty slice
        const null_ptr = self.builder.constNull(self.module.types.ptrTo(elem_ty));
        const zero_len = self.builder.constInt(0, len_ty);
        const slice_slot = self.builder.alloca(slice_ty);
        const ptr_gep = self.builder.structGepTyped(slice_slot, 0, self.module.types.ptrTo(self.module.types.ptrTo(elem_ty)), slice_ty);
        self.builder.store(ptr_gep, null_ptr);
        const len_gep = self.builder.structGepTyped(slice_slot, 1, self.module.types.ptrTo(len_ty), slice_ty);
        self.builder.store(len_gep, zero_len);
        const slice_val = self.builder.load(slice_slot, slice_ty);
        // Replace args: keep fixed args, append slice
        args.shrinkRetainingCapacity(fixed_count);
        args.append(self.alloc, slice_val) catch unreachable;
        return;
    }

    // Determine if we need to box as Any (for ..Any params) or use raw type
    const is_any = (elem_ty == .any);
    // `..xs: []P` (slice of a protocol): each concrete arg must be erased to
    // a protocol value {ctx, vtable}, not stored raw (which would be a
    // size/type mismatch — a heap of garbage vtables → crash on dispatch).
    const elem_is_protocol = blk: {
        if (elem_ty.isBuiltin()) break :blk false;
        const ei = self.module.types.get(elem_ty);
        break :blk ei == .@"struct" and ei.@"struct".is_protocol;
    };

    // Allocate stack array [N x ElemType]
    const array_elem = if (is_any) TypeId.any else elem_ty;
    const array_ty = self.module.types.arrayOf(array_elem, @intCast(variadic_count));
    const array_slot = self.builder.alloca(array_ty);

    // Store each variadic arg into array
    for (0..variadic_count) |i| {
        var val = args.items[fixed_count + i];
        // A value-spread arg (`..t` on a tuple) was expanded ELEMENT-WISE at
        // the call's arg loop, so `c.args` (holding the single spread node)
        // can be SHORTER than the lowered variadic args. Index it defensively;
        // an expanded element has no 1:1 AST node — its type comes from the
        // lowered ref (the existing `.unresolved` fallback below).
        const src_node: ?*const Node = if (fixed_count + i < c.args.len and c.args[fixed_count + i].data != .spread_expr)
            c.args[fixed_count + i]
        else
            null;
        if (is_any) {
            var source_ty: TypeId = if (src_node) |n| self.inferExprType(n) else .unresolved;
            // If AST-based inference falls back to .i64 but the lowered ref has a richer type, use that
            if (source_ty == .unresolved) {
                const ref_ty = self.builder.getRefType(val);
                if (ref_ty != .unresolved and ref_ty != .void) source_ty = ref_ty;
            }
            // Auto-unwrap optionals: box inner value if present, else box string "null"
            if (!source_ty.isBuiltin()) {
                const opt_info = self.module.types.get(source_ty);
                if (opt_info == .optional) {
                    const child_ty = opt_info.optional.child;
                    // Branch: has_value? → box inner : box "null"
                    const has_val = self.builder.emit(.{ .optional_has_value = .{ .operand = val } }, .bool);
                    const some_bb = self.freshBlock("opt.some");
                    const none_bb = self.freshBlock("opt.none");
                    const merge_bb = self.freshBlockWithParams("opt.merge", &.{TypeId.any});
                    self.builder.condBr(has_val, some_bb, &.{}, none_bb, &.{});
                    // Some: unwrap and box inner value
                    self.builder.switchToBlock(some_bb);
                    const unwrapped = self.builder.emit(.{ .optional_unwrap = .{ .operand = val } }, child_ty);
                    const boxed_inner = self.boxAnyOf(unwrapped, child_ty, null);
                    self.builder.br(merge_bb, &.{boxed_inner});
                    // None: box the string "null"
                    self.builder.switchToBlock(none_bb);
                    const null_str_id = self.module.types.internString("null");
                    const null_str = self.builder.constString(null_str_id);
                    const boxed_null = self.boxAnyOf(null_str, .string, null);
                    self.builder.br(merge_bb, &.{boxed_null});
                    // Merge
                    self.builder.switchToBlock(merge_bb);
                    val = self.builder.blockParam(merge_bb, 0, TypeId.any);
                    source_ty = .any; // already boxed
                }
            }
            if (source_ty != .any) {
                val = self.boxAnyOf(val, source_ty, src_node);
            }
        } else if (elem_is_protocol) {
            // Erase each concrete arg to the protocol value via the same
            // impl-driven `xx` machinery, so the runtime `[]P` holds real
            // {ctx, vtable} values and `xs[i].method()` dispatches. A
            // spread-expanded element has no per-element AST node — use the
            // spread node itself (diagnostic span / lvalue detection only).
            const arg_node = src_node orelse c.args[c.args.len - 1];
            var source_ty: TypeId = if (src_node) |n| self.inferExprType(n) else .unresolved;
            if (source_ty == .unresolved) source_ty = self.builder.getRefType(val);
            if (source_ty != elem_ty) {
                val = self.buildProtocolErasure(val, arg_node, source_ty, elem_ty);
            }
        } else {
            // Each argument takes the implicit conversion to the element
            // type; a refused one is replaced by the element so the array
            // stays well-typed.
            const src_ty = self.builder.getRefType(val);
            if (src_ty != elem_ty) {
                const saved_span = self.builder.current_span;
                defer self.builder.current_span = saved_span;
                if (src_node) |n| self.builder.current_span = .{ .start = n.span.start, .end = n.span.end };
                const checked = self.coerceChecked(val, src_ty, elem_ty);
                val = if (checked.refused) self.builder.constUndef(elem_ty) else checked.ref;
            }
        }
        const idx_ref = self.builder.constInt(@intCast(i), .i64);
        const elem_ptr = self.builder.emit(.{ .index_gep = .{ .lhs = array_slot, .rhs = idx_ref } }, self.module.types.ptrTo(array_elem));
        self.builder.store(elem_ptr, val);
    }

    // Build slice {ptr, len}
    const slice_slot = self.builder.alloca(slice_ty);
    const zero = self.builder.constInt(0, .i64);
    const data_ptr = self.builder.emit(.{ .index_gep = .{ .lhs = array_slot, .rhs = zero } }, self.module.types.ptrTo(array_elem));
    const len_ref = self.builder.constInt(@intCast(variadic_count), len_ty);
    const ptr_gep = self.builder.structGepTyped(slice_slot, 0, self.module.types.ptrTo(self.module.types.ptrTo(array_elem)), slice_ty);
    self.builder.store(ptr_gep, data_ptr);
    const len_gep = self.builder.structGepTyped(slice_slot, 1, self.module.types.ptrTo(len_ty), slice_ty);
    self.builder.store(len_gep, len_ref);
    const slice_val = self.builder.load(slice_slot, slice_ty);

    // Replace args: keep fixed args, append slice
    args.shrinkRetainingCapacity(fixed_count);
    args.append(self.alloc, slice_val) catch unreachable;
}

// ── Pack-fn calls & monomorphization ──────────────────────────

/// Build an `[]Any` slice value from the mono's pack params and
/// bind it to the pack name in scope. Each pack-param slot is
/// loaded, boxed via `boxAny`, and stored into a stack [N x Any]
/// array; the slice {data_ptr, len} is then bound. Used by
/// `monomorphizePackFn` so bodies that reference `args` bare or
/// index it with a runtime int resolve through the slice (with
/// element type `Any`). Literal-indexed accesses keep the
/// concrete per-position types via `packArgNodeAt`.
/// Build a `[]Type` slice VALUE for a bare `$<pack>` reference.
/// Differs from `materialisePackSlice` (which boxes each pack
/// element as Any so the body's `args[i]` reads an Any) — this
/// helper stores raw `.type_tag` Values via `const_type`, so the
/// slice is a list-of-Types that builder fns walk at interp time.
/// Slice IR type is `[]Any` (since `Type → .any`); the interp
/// stores whichever Value the elements actually carry.
pub fn buildPackSliceValue(self: *Lowering, arg_types: []const TypeId) Ref {
    // A bare `$<pack>` is a `[]Type` value whose element is the dedicated
    // `Type` builtin (`.type_value`, 8 bytes). Building it as `[]Any` would
    // store 8-byte `const_type` words into 16-byte slots, so a `[]Type` reader
    // (8-byte stride) reads `[t0, pad, t1, …]` instead of `[t0, t1, …]`.
    const ty_slice_ty = self.module.types.sliceOf(.type_value);
    const ty_ptr_ty = self.module.types.ptrTo(.type_value);

    if (arg_types.len == 0) {
        const null_ptr = self.builder.constNull(ty_ptr_ty);
        const zero_len = self.builder.constInt(0, .i64);
        const slice_slot = self.builder.alloca(ty_slice_ty);
        const ptr_gep = self.builder.structGepTyped(slice_slot, 0, self.module.types.ptrTo(ty_ptr_ty), ty_slice_ty);
        self.builder.store(ptr_gep, null_ptr);
        const len_gep = self.builder.structGepTyped(slice_slot, 1, self.module.types.ptrTo(.i64), ty_slice_ty);
        self.builder.store(len_gep, zero_len);
        return self.builder.load(slice_slot, ty_slice_ty);
    }

    const array_ty = self.module.types.arrayOf(.type_value, @intCast(arg_types.len));
    const array_slot = self.builder.alloca(array_ty);

    for (arg_types, 0..) |ty, i| {
        const type_val = self.builder.constType(ty); // an 8-byte `.type_value` word
        const idx_ref = self.builder.constInt(@intCast(i), .i64);
        const elem_ptr = self.builder.emit(.{ .index_gep = .{ .lhs = array_slot, .rhs = idx_ref } }, ty_ptr_ty);
        self.builder.store(elem_ptr, type_val);
    }

    const slice_slot = self.builder.alloca(ty_slice_ty);
    const zero = self.builder.constInt(0, .i64);
    const data_ptr = self.builder.emit(.{ .index_gep = .{ .lhs = array_slot, .rhs = zero } }, ty_ptr_ty);
    const len_ref = self.builder.constInt(@intCast(arg_types.len), .i64);
    const ptr_gep = self.builder.structGepTyped(slice_slot, 0, self.module.types.ptrTo(ty_ptr_ty), ty_slice_ty);
    self.builder.store(ptr_gep, data_ptr);
    const len_gep = self.builder.structGepTyped(slice_slot, 1, self.module.types.ptrTo(.i64), ty_slice_ty);
    self.builder.store(len_gep, len_ref);
    return self.builder.load(slice_slot, ty_slice_ty);
}

/// A `void` element has no slot: its entry in `slot_refs` is its value.
pub fn materialisePackSlice(
    self: *Lowering,
    scope: *Scope,
    pack_name: []const u8,
    slot_refs: []const Ref,
    arg_types: []const TypeId,
) void {
    const any_slice_ty = self.module.types.sliceOf(.any);
    const any_ptr_ty = self.module.types.ptrTo(.any);

    if (arg_types.len == 0) {
        const null_ptr = self.builder.constNull(any_ptr_ty);
        const zero_len = self.builder.constInt(0, .i64);
        const slice_slot = self.builder.alloca(any_slice_ty);
        const ptr_gep = self.builder.structGepTyped(slice_slot, 0, self.module.types.ptrTo(any_ptr_ty), any_slice_ty);
        self.builder.store(ptr_gep, null_ptr);
        const len_gep = self.builder.structGepTyped(slice_slot, 1, self.module.types.ptrTo(.i64), any_slice_ty);
        self.builder.store(len_gep, zero_len);
        scope.put(pack_name, .{ .ref = slice_slot, .ty = any_slice_ty, .is_alloca = true });
        return;
    }

    const array_ty = self.module.types.arrayOf(.any, @intCast(arg_types.len));
    const array_slot = self.builder.alloca(array_ty);

    for (slot_refs, arg_types, 0..) |slot, ty, i| {
        const val = if (ty == .void) slot else self.builder.load(slot, ty);
        const boxed = if (ty == .any) val else self.boxAnyOf(val, ty, null);
        const idx_ref = self.builder.constInt(@intCast(i), .i64);
        const elem_ptr = self.builder.emit(.{ .index_gep = .{ .lhs = array_slot, .rhs = idx_ref } }, any_ptr_ty);
        self.builder.store(elem_ptr, boxed);
    }

    const slice_slot = self.builder.alloca(any_slice_ty);
    const zero = self.builder.constInt(0, .i64);
    const data_ptr = self.builder.emit(.{ .index_gep = .{ .lhs = array_slot, .rhs = zero } }, any_ptr_ty);
    const len_ref = self.builder.constInt(@intCast(arg_types.len), .i64);
    const ptr_gep = self.builder.structGepTyped(slice_slot, 0, self.module.types.ptrTo(any_ptr_ty), any_slice_ty);
    self.builder.store(ptr_gep, data_ptr);
    const len_gep = self.builder.structGepTyped(slice_slot, 1, self.module.types.ptrTo(.i64), any_slice_ty);
    self.builder.store(len_gep, len_ref);
    scope.put(pack_name, .{ .ref = slice_slot, .ty = any_slice_ty, .is_alloca = true });
}

/// AST-level spread expansion for a pack-fn call's arg list: each `..x`
/// spread arg is replaced by per-element ACCESS NODES, so the pack machinery
/// (per-arg typing, `pack_arg_nodes` substitution, the mangle) sees N
/// ordinary args:
///   - a comptime pack `..xs` / `..xs.m`  → `xs[0]` / `xs[0].m()`, …   (pack forwarding)
///   - a tuple-typed value `..t`          → `@field(t, 0)`, …, `@field(t, N-1)`
///   - a fixed-array value `..t`          → `t[0]`, …, `t[N-1]`
/// Only NAME-shaped value operands (identifier / field access) expand — an
/// element node re-lowers the operand per element, which must not repeat side
/// effects. Returns the expanded arg list, or null when nothing was expanded
/// (no spread, or an unsupported operand — the latter keeps its spread node
/// and surfaces the existing spread_expr diagnostic downstream).
pub fn expandSpreadArgNodes(self: *Lowering, call_args: []const *Node) ?[]const *Node {
    var any_expanded = false;
    var out = std.ArrayList(*Node).empty;
    for (call_args) |arg| {
        if (arg.data != .spread_expr) {
            out.append(self.alloc, arg) catch return null;
            continue;
        }
        if (spreadElemNodes(self, arg.data.spread_expr.operand, arg.span)) |elems| {
            defer self.alloc.free(elems);
            for (elems) |e| out.append(self.alloc, e) catch return null;
            any_expanded = true;
            continue;
        }
        out.append(self.alloc, arg) catch return null;
    }
    if (!any_expanded) {
        out.deinit(self.alloc);
        return null;
    }
    return out.toOwnedSlice(self.alloc) catch null;
}

/// Per-element access nodes for one spread operand (see
/// `expandSpreadArgNodes`). Null when the operand is not expandable.
fn spreadElemNodes(self: *Lowering, operand: *const Node, span: ast.Span) ?[]*Node {
    // Comptime pack (`..xs` / `..xs.m`): synthesize `xs[i]` / `xs[i].m()`
    // exactly as `lowerPackElems` does for ref-level expansion.
    var pack_name: ?[]const u8 = null;
    var pack_method: ?[]const u8 = null;
    switch (operand.data) {
        .identifier => |id| {
            if (self.isPackName(id.name)) pack_name = id.name;
        },
        .field_access => |fa| {
            if (fa.object.data == .identifier and self.isPackName(fa.object.data.identifier.name)) {
                pack_name = fa.object.data.identifier.name;
                pack_method = fa.field;
            }
        },
        else => {},
    }
    if (pack_name) |pn| {
        const n: u32 = if (self.pack_param_count) |ppc| (ppc.get(pn) orelse 0) else 0;
        var nodes = std.ArrayList(*Node).empty;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const id_node = self.alloc.create(Node) catch return null;
            id_node.* = .{ .span = span, .data = .{ .identifier = .{ .name = pn } } };
            const idx_node = self.alloc.create(Node) catch return null;
            idx_node.* = .{ .span = span, .data = .{ .int_literal = .{ .value = @intCast(i) } } };
            const index_node = self.alloc.create(Node) catch return null;
            index_node.* = .{ .span = span, .data = .{ .index_expr = .{ .object = id_node, .index = idx_node } } };
            var elem_node: *Node = index_node;
            if (pack_method) |m| {
                const fa_node = self.alloc.create(Node) catch return null;
                fa_node.* = .{ .span = span, .data = .{ .field_access = .{ .object = index_node, .field = m } } };
                const call_n = self.alloc.create(Node) catch return null;
                call_n.* = .{ .span = span, .data = .{ .call = .{ .callee = fa_node, .args = &.{} } } };
                elem_node = call_n;
            }
            nodes.append(self.alloc, elem_node) catch return null;
        }
        return nodes.toOwnedSlice(self.alloc) catch null;
    }
    // Concrete value spread (specs.md §"Tuple parallels"): only name-shaped
    // operands — re-lowering must not repeat side effects.
    switch (operand.data) {
        .identifier, .field_access => {},
        else => return null,
    }
    const ty = self.inferExprType(operand);
    if (ty.isBuiltin()) return null;
    // Spread projections do not mention private field names.
    switch (self.module.types.get(ty)) {
        .@"struct" => |st| return spreadIndexNodes(self, operand, span, st.fields.len, true),
        .array => |a| return spreadIndexNodes(self, operand, span, a.length, false),
        else => return null,
    }
}

fn spreadIndexNodes(self: *Lowering, operand: *const Node, span: ast.Span, count: usize, fields: bool) ?[]*Node {
    var nodes = std.ArrayList(*Node).empty;
    for (0..count) |i| {
        const idx_node = self.alloc.create(Node) catch return null;
        idx_node.* = .{ .span = span, .data = .{ .int_literal = .{ .value = @intCast(i) } } };
        const index_node = self.alloc.create(Node) catch return null;
        if (fields) {
            const callee = self.alloc.create(Node) catch return null;
            callee.* = .{ .span = span, .data = .{ .identifier = .{ .name = "@field" } } };
            const args = self.alloc.dupe(*Node, &.{ @constCast(operand), idx_node }) catch return null;
            index_node.* = .{ .span = span, .data = .{ .call = .{ .callee = callee, .args = args } } };
        } else {
            index_node.* = .{ .span = span, .data = .{ .index_expr = .{ .object = @constCast(operand), .index = idx_node } } };
        }
        nodes.append(self.alloc, index_node) catch return null;
    }
    return nodes.toOwnedSlice(self.alloc) catch null;
}

/// Node-aware lowering for a pack function's fixed runtime prefix. Pack calls
/// lower their own AST (the pack element types must be known before contextual
/// prefix types such as `Closure(..xs.T)` can resolve), so they cannot use the
/// ordinary call loop. Keep the same important parameter semantics here:
/// initializer formation, contextual typing, implicit address-of, protocol
/// erasure/borrowing, and value-position lowering. Each successful branch
/// lowers `arg` exactly once.
fn lowerPackPrefixArg(self: *Lowering, arg: *const Node, param_ty: TypeId, is_receiver: bool) Ref {
    // A `$I/@Init(T)` parameter forms the argument into a recipe instead of
    // evaluating it.
    if (self.initTargetOf(param_ty)) |target| return self.formInitPlan(arg, target);
    if (self.foldComptimeFloatInit(arg, param_ty)) |folded| return folded;

    // Concrete lvalue T -> *T: borrow the caller's storage. Leaving this to
    // node-less `coerceCallArgs` would alloca+store the already-loaded value,
    // so mutations in the callee would affect only that temporary copy.
    if (!param_ty.isBuiltin()) {
        const param_info = self.module.types.get(param_ty);
        if (param_info == .pointer) {
            const pointee = param_info.pointer.pointee;
            if (arg.data == .identifier) {
                const name = arg.data.identifier.name;
                const local = if (self.scope) |scope| scope.lookup(name) else null;
                if (local) |binding| {
                    if (self.localArgAddress(arg, binding, param_ty)) |address| return address;
                } else if (self.resolveGlobalRef(name, null)) |global| {
                    if (self.module.types.sameType(global.ty, pointee) and !self.rootIsConstant(name)) {
                        const place = self.lowerExprAsPtr(arg);
                        const place_ty = self.builder.getRefType(place);
                        return if (self.module.types.sameType(place_ty, param_ty))
                            place
                        else
                            self.builder.emit(.{ .addr_of = .{ .operand = place } }, param_ty);
                    }
                }
            }

            if ((arg.data == .field_access or arg.data == .index_expr or arg.data == .deref_expr or (self.fieldCall(arg) != null and self.exprHasAddressableStorage(arg))) and
                self.inferExprType(arg) == pointee)
            {
                const place = self.lowerExprAsPtr(arg);
                const place_ty = self.builder.getRefType(place);
                if (self.module.types.sameType(place_ty, param_ty)) return place;
                if (place_ty == pointee)
                    return self.builder.emit(.{ .addr_of = .{ .operand = place } }, param_ty);
            }
        }
    }

    // Concrete -> handle: preserve the AST so the parameter borrows the
    // lvalue it is given rather than a copy of it.
    if (self.getProtocolInfo(param_ty) != null) {
        const concrete_ty = self.inferExprType(arg);
        if (concrete_ty != .unresolved and concrete_ty != param_ty and concrete_ty != .any and
            !concrete_ty.isBuiltin() and self.getProtocolInfo(concrete_ty) == null)
        {
            const concrete_info = self.module.types.get(concrete_ty);
            if (concrete_info == .@"struct" or concrete_info == .pointer) {
                const value = self.lowerExpr(arg);
                return self.buildProtocolErasure(value, arg, concrete_ty, param_ty);
            }
        }
    }

    // Concrete lvalue -> *Protocol: construct a borrowed view around the real
    // concrete address, then pass the spilled protocol value by pointer.
    if (!param_ty.isBuiltin() and
        (arg.data == .identifier or arg.data == .field_access or arg.data == .index_expr or arg.data == .deref_expr or (self.fieldCall(arg) != null and self.exprHasAddressableStorage(arg))))
    {
        const param_info = self.module.types.get(param_ty);
        if (param_info == .pointer and self.getProtocolInfo(param_info.pointer.pointee) != null) {
            const concrete_ty = self.inferExprType(arg);
            if (concrete_ty != .unresolved and !concrete_ty.isBuiltin() and concrete_ty != param_info.pointer.pointee and
                self.getProtocolInfo(concrete_ty) == null and self.module.types.get(concrete_ty) == .@"struct")
            {
                const place = self.lowerExprAsPtr(arg);
                const place_ty = self.builder.getRefType(place);
                const address = if (place_ty == concrete_ty)
                    self.builder.emit(.{ .addr_of = .{ .operand = place } }, self.module.types.ptrTo(concrete_ty))
                else
                    place;
                if (self.viewOfConcreteAddr(address, concrete_ty, param_ty)) |view| return view;
            }
        }
    }

    const saved_force_block_value = self.force_block_value;
    self.force_block_value = true;
    const value = self.lowerExpr(arg);
    self.force_block_value = saved_force_block_value;

    // Method receivers keep the ordinary method adaptation: calling a
    // value-receiver method through `*T` passes the pointee. Explicit fixed
    // params retain the normal pointer-to-value diagnostic below.
    const value_ty = self.builder.getRefType(value);
    if (is_receiver and !value_ty.isBuiltin()) {
        const value_info = self.module.types.get(value_ty);
        if (value_info == .pointer and self.module.types.sameType(value_info.pointer.pointee, param_ty))
            return self.builder.load(value, param_ty);
    }

    if (!is_receiver and !value_ty.isBuiltin()) {
        const value_info = self.module.types.get(value_ty);
        if (value_info == .pointer and self.module.types.sameType(value_info.pointer.pointee, param_ty)) {
            if (self.diagnostics) |diagnostics| {
                const type_name = self.formatTypeName(param_ty);
                if (arg.data == .identifier) {
                    const name = arg.data.identifier.name;
                    const lead: []const u8 = if (self.refCapturePointee(arg) != null) "by-reference loop capture" else "argument";
                    const fix = std.fmt.allocPrint(self.alloc, "{s}.*", .{name}) catch name;
                    const id = diagnostics.addFmtId(.err, arg.span, "{s} '{s}' has type '*{s}', but '{s}' is expected here", .{ lead, name, type_name, type_name });
                    diagnostics.addHelpFmt(id, arg.span, fix, "dereference it to pass the value: `{s}`", .{fix});
                } else {
                    const id = diagnostics.addFmtId(.err, arg.span, "this argument has type '*{s}', but '{s}' is expected here", .{ type_name, type_name });
                    diagnostics.addHelpFmt(id, arg.span, null, "dereference it with `.*` to pass the value", .{});
                }
            }
        }
    }
    return value;
}

/// Per-call-shape monomorphisation entry for pack-fns
/// (`isPackFn(fd) == true`). Computes a mangled name from the
/// call-site arg types, builds the mono if it's not cached, and
/// emits a direct call. Pack params expand into N positional IR
/// params with concrete types; the body's `args[<lit>]` and
/// `args.len` resolve to those params via the pack bindings.
pub fn lowerPackFnCall(self: *Lowering, fd: *const ast.FnDecl, call_node: *const ast.Call, order: ?[]const usize) Ref {
    return self.lowerPackFnCallNamed(fd, fd.name, call_node, null, order);
}

/// Pack-call lowering with an identity-bearing compiler-internal base name.
/// Ordinary free functions pass `fd.name`; nominally selected struct methods
/// pass their author-specific dispatch key so two same-named methods with the
/// same call shape cannot share a monomorphized body. `receiver_node` marks a
/// receiver AST prepended by instance-method dispatch; it occupies fixed-prefix
/// index zero. Free/static pack calls pass null. `order` is the written order
/// of a named call's argument positions.
pub fn lowerPackFnCallNamed(
    self: *Lowering,
    fd: *const ast.FnDecl,
    dispatch_name: []const u8,
    call_node: *const ast.Call,
    receiver_node: ?*const Node,
    order: ?[]const usize,
) Ref {
    // Spread args expand at AST level FIRST (element access nodes) so each
    // element is an independent pack arg: pack forwarding `g(..xs)`, tuple
    // spread `print(fmt, ..t)`, array spread. An unsupported operand keeps
    // its spread node and diagnoses downstream. Single recursion: the
    // expanded list contains no expandable spreads.
    if (self.expandSpreadArgNodes(call_node.args)) |expanded| {
        const syn_call = ast.Call{ .callee = call_node.callee, .args = expanded };
        return self.lowerPackFnCallNamed(fd, dispatch_name, &syn_call, receiver_node, order);
    }
    // A spread that could not be expanded at AST level has already lost the
    // static element shape required by a pack call (notably `..make_tuple()`).
    // Diagnose that one operand and stop before monomorphizing a one-element
    // pack whose body then emits a misleading secondary index-OOB error.
    for (call_node.args) |arg| {
        if (arg.data != .spread_expr) continue;
        if (spreadElemNodes(self, arg.data.spread_expr.operand, arg.span) != null) continue;
        _ = self.lowerExpr(arg);
        return self.builder.constInt(0, .void);
    }
    // Split call args along the fd.params boundary:
    // - non-comptime non-pack params → consume one call arg as a
    //   runtime IR param.
    // - comptime non-pack params → consume one call arg, fold its
    //   value into the mangle (NOT a runtime IR param).
    // - pack param (always last) → consume the remaining call args
    //   as the pack expansion.
    var pack_arg_types = std.ArrayList(TypeId).empty;
    defer pack_arg_types.deinit(self.alloc);
    var pack_start: usize = call_node.args.len;
    // Constraint protocol of the pack param (`..$xs/P`), if any. The
    // comptime type-pack `..$args` has no constraint to check.
    var pack_protocol: ?[]const u8 = null;
    var pack_is_comptime = false;
    var pack_name: []const u8 = "";
    {
        var fi: usize = 0;
        for (fd.params) |p| {
            if (isPackParam(p)) {
                pack_start = fi;
                pack_is_comptime = p.is_comptime;
                pack_name = p.name;
                if (p.is_pack and p.type_expr.data == .type_expr) {
                    pack_protocol = p.type_expr.data.type_expr.name;
                }
                break;
            }
            if (fi >= call_node.args.len) break;
            fi += 1;
        }
    }

    // Lower the PACK args first, taking each type from the lowered value
    // (`getRefType`) — never a pre-lowering `inferExprType` guess. Knowing
    // the pack element types up front lets the prefix args (e.g.
    // `mapper: Closure(..sources.T) -> $R`) resolve against them, so a
    // lambda arg types its params from the projected closure signature.
    // (A comptime `..$args` pack keeps `inferExprType` — its args may be
    // type-position.)
    // A pack arg is independently typed — it takes its natural type and
    // (for a comptime `..$args` pack) auto-boxes to `Any` at the call
    // boundary. It is NEVER coerced to a leftover outer `target_type`, so
    // clear it: otherwise an `xx <expr>` pack arg (whose result type IS
    // `target_type`) would cast to the stale target — e.g. `format("…", xx i)`
    // inside a `-> string` fn types the arg as `string`, monomorphizing
    // `__pack_string` and ABI-coercing the 4-byte int as a 16-byte fat
    // pointer → memory corruption.
    const saved_pack_tt = self.target_type;
    self.target_type = null;
    // A pack arg is a VALUE position: a block-form `if C { A } else { B }`
    // / `match` passed directly (e.g. `print("{}", if b { x } else { y })`)
    // must yield its branch value, not lower as a statement-if that returns a
    // bare void 0 (or overruns for a wider branch type → segfault).
    const saved_pack_fbv = self.force_block_value;
    self.force_block_value = true;
    var pack_refs = std.ArrayList(Ref).empty;
    defer pack_refs.deinit(self.alloc);
    for (call_node.args[pack_start..]) |a| {
        var r = self.lowerExpr(a);
        var ty = if (pack_is_comptime) self.inferExprType(a) else .unresolved;
        if (ty == .unresolved) ty = self.builder.getRefType(r);
        // The pack's elements are boxed as `any` in the body.
        if (lower_template.refuseConversion(self, ty, .any, a.span)) {
            r = self.nullAny();
            ty = .any;
        }
        pack_refs.append(self.alloc, r) catch return self.builder.constInt(0, .void);
        pack_arg_types.append(self.alloc, ty) catch return self.builder.constInt(0, .void);
    }
    self.target_type = saved_pack_tt;
    self.force_block_value = saved_pack_fbv;

    // Install the pack's element types + constraint so prefix-arg param
    // types like `Closure(..sources.T)` resolve while lowering the prefix.
    var pat_map = std.StringHashMap([]const TypeId).init(self.alloc);
    defer pat_map.deinit();
    pat_map.put(pack_name, pack_arg_types.items) catch {};
    var pcon_map = std.StringHashMap([]const u8).init(self.alloc);
    defer pcon_map.deinit();
    if (pack_protocol) |proto| pcon_map.put(pack_name, proto) catch {};
    const saved_pat = self.pack_arg_types;
    const saved_pcon = self.pack_constraint;
    self.pack_arg_types = pat_map;
    if (pack_protocol != null) self.pack_constraint = pcon_map;

    var args = std.ArrayList(Ref).empty;
    defer args.deinit(self.alloc);
    {
        // The fixed prefix's runtime arguments, by parameter position.
        const prefix = self.alloc.alloc(?Ref, pack_start) catch return self.builder.constInt(0, .void);
        @memset(prefix, null);
        for (0..call_node.args.len) |n| {
            const param_idx = if (order) |o| o[n] else n;
            if (param_idx >= pack_start) continue;
            const p = fd.params[param_idx];
            if (p.is_comptime) continue;
            // Contextually type the arg from the param (so a lambda arg
            // `|x| …` takes its param types from a `Closure(...)` param).
            // The param type is resolved under the pack fn's OWN source
            // a fixed-prefix type bare-visible only in the defining
            // module must resolve there, not the caller's. The arg itself
            // is lowered AFTER, in the caller's context.
            const demand = lower_bound.paramDemand(self, fd, param_idx);
            var dem = self.enterDemand(demand);
            const arg_node = call_node.args[param_idx];
            const pty = prefixParamType(self, fd, param_idx, arg_node, demand);
            // Prefix arg is a value position (see the pack-arg
            // loop above): force block-form if/match to yield its value.
            const saved_prefix_fbv = self.force_block_value;
            self.force_block_value = true;
            prefix[param_idx] = lowerPackPrefixArg(self, arg_node, pty, receiver_node != null and param_idx == 0);
            self.force_block_value = saved_prefix_fbv;
            dem.restore();
        }
        for (prefix) |r| if (r) |ref| args.append(self.alloc, ref) catch return self.builder.constInt(0, .void);
    }
    self.pack_arg_types = saved_pat;
    self.pack_constraint = saved_pcon;

    // Infer type-param bindings (e.g. `$R` in `mapper: Closure(..) -> $R`)
    // from the lowered prefix args. `args.items` holds the non-comptime
    // prefix refs in declaration order; match each prefix param's declared
    // type against its arg's concrete type to bind the function's
    // type-params. These flow into the mangle and the mono's
    // `self.type_bindings` so `-> VL($R)` / `Combined($R, ..)` resolve.
    var tparam_bindings = std.StringHashMap(TypeId).init(self.alloc);
    defer tparam_bindings.deinit();
    if (fd.type_params.len > 0) {
        var pref_ref_idx: usize = 0;
        for (fd.params) |p| {
            if (isPackParam(p)) break;
            if (p.is_comptime) continue;
            if (pref_ref_idx >= args.items.len) break;
            const arg_ty = self.builder.getRefType(args.items[pref_ref_idx]);
            for (fd.type_params) |tp| {
                if (tparam_bindings.contains(tp.name)) continue;
                if (self.extractTypeParam(p.type_expr, arg_ty, tp.name)) |ety| {
                    if (ety != .unresolved) tparam_bindings.put(tp.name, ety) catch {};
                }
            }
            pref_ref_idx += 1;
        }
    }

    // Append the (already-lowered) pack args after the prefix args.
    for (pack_refs.items) |r| args.append(self.alloc, r) catch return self.builder.constInt(0, .void);

    // Per-position conformance: each pack arg must impl the constraint
    // protocol. Only enforced for a known protocol constraint — an unknown
    // name (e.g. a plain type used as a pack constraint) is left alone.
    if (pack_protocol) |proto| {
        if (self.program_index.contains(.protocol_ast, proto)) {
            for (call_node.args[pack_start..], pack_arg_types.items) |arg_node, arg_ty| {
                if (!self.protocolResolver().packArgConformsTo(proto, arg_ty)) {
                    if (self.diagnostics) |diags| {
                        diags.addFmt(.err, arg_node.span, "pack argument of type '{s}' does not conform to '{s}'", .{ self.formatTypeName(arg_ty), proto });
                    }
                }
            }
        }
    }

    // Mangle: `<fn_name>__pack__<arg_types>` with comptime values
    // (if any) folded into a `__ct_<value>` segment per non-pack
    // comptime param. Distinct call shapes — including different
    // comptime VALUES — get distinct symbols.
    var name_buf = std.ArrayList(u8).empty;
    defer name_buf.deinit(self.alloc);
    name_buf.appendSlice(self.alloc, self.declIdentityName(dispatch_name, fd)) catch @panic("out of memory while mangling pack function");
    // Comptime values first (deterministic by fd.params order).
    var ct_fi: usize = 0;
    for (fd.params) |p| {
        if (isPackParam(p)) break;
        if (ct_fi >= call_node.args.len) break;
        if (p.is_comptime) {
            name_buf.appendSlice(self.alloc, "__ct_") catch @panic("out of memory while mangling pack function");
            const ct_arg = call_node.args[ct_fi];
            if (!self.genericResolver().appendComptimeValueMangle(&name_buf, ct_arg)) {
                if (self.diagnostics) |diags| {
                    diags.addFmt(.err, ct_arg.span, "this argument is not a literal, so comptime parameter '{s}' has no value here", .{p.name});
                }
                return self.builder.constInt(0, .void);
            }
        }
        ct_fi += 1;
    }
    // Inferred type-param bindings (deterministic by fd.type_params order).
    for (fd.type_params) |tp| {
        if (tparam_bindings.get(tp.name)) |ty| {
            name_buf.appendSlice(self.alloc, "__tp_") catch @panic("out of memory while mangling pack function");
            name_buf.appendSlice(self.alloc, self.mangleTypeName(ty)) catch @panic("out of memory while mangling pack function");
        }
    }
    name_buf.appendSlice(self.alloc, "__pack") catch @panic("out of memory while mangling pack function");
    for (pack_arg_types.items) |t| {
        name_buf.append(self.alloc, '_') catch @panic("out of memory while mangling pack function");
        name_buf.appendSlice(self.alloc, self.mangleTypeName(t)) catch @panic("out of memory while mangling pack function");
    }
    const mangled = name_buf.items;

    const fid = self.monomorphizePackFn(fd, mangled, pack_arg_types.items, call_node, &tparam_bindings) orelse return self.poison(.unresolved);
    const func = &self.module.functions.items[@intFromEnum(fid)];
    const ret_ty = func.ret;
    const params = func.params;
    const final_args = self.prependCtxIfNeeded(func, args.items);
    self.coerceCallArgs(final_args, params);
    return self.builder.call(fid, final_args, ret_ty);
}

/// Where the pack parameter sits among the pack function `fd`'s parameters.
pub fn packParamIndex(fd: *const ast.FnDecl) usize {
    for (fd.params, 0..) |p, i| {
        if (isPackParam(p)) return i;
    }
    unreachable;
}

/// The instance of the pack function `fd` a call with `args` (in declaration
/// order) selects: the declaration under `bindings`, each comptime prefix
/// argument's literal up to the first that is none, and the pack's element
/// types. The key's arguments are appended to `arguments`.
fn instanceKey(
    self: *Lowering,
    fd: *const ast.FnDecl,
    args: []const *const Node,
    bindings: *const std.StringHashMap(TypeId),
    element_types: []const TypeId,
    arguments: *std.ArrayList(instances.Argument),
) instances.Key {
    instances.appendBindings(self.alloc, arguments, bindings);
    for (fd.params, 0..) |p, i| {
        if (isPackParam(p)) break;
        if (i >= args.len) break;
        if (p.is_comptime) {
            const argument = instances.Argument.literal(args[i]) orelse break;
            arguments.append(self.alloc, argument) catch @panic("out of memory");
        }
    }
    arguments.append(self.alloc, .{ .pack = element_types }) catch @panic("out of memory");
    return .{
        .declaration = self.declId(.{ .fn_decl = fd }, fd.body.source_file),
        .arguments = arguments.items,
    };
}

/// A pack instance's elements as its body reads them: each under the name
/// `__pack_<name>_<i>`, which the instance binds, and the maps that send
/// `<name>[i]`, `<name>.len`, the element types and the pack's constraint
/// there. The element types join the packs the bindings in force at `init`
/// carry (`$F/(..$A)`).
pub const PackFrame = struct {
    l: *Lowering,
    /// The name each element is bound under, in order.
    names: []const []const u8,
    /// An identifier node naming each of `names`.
    idents: []const *const Node,
    /// The type of each element.
    elements: []const TypeId,
    /// The pack's name to `idents`, which `<name>[i]` reads.
    nodes: std.StringHashMap([]const *const Node),
    /// The pack's name to its element count, which `<name>.len` reads.
    counts: std.StringHashMap(u32),
    /// Each pack's element types, this one's among them.
    element_types: std.StringHashMap([]const TypeId),
    /// The pack's constraint protocol, for a `..$xs/P` pack.
    constraints: ?std.StringHashMap([]const u8),

    pub fn init(l: *Lowering, fd: *const ast.FnDecl, element_types: []const TypeId) PackFrame {
        const pack_param = fd.params[packParamIndex(fd)];
        const names = l.alloc.alloc([]const u8, element_types.len) catch @panic("out of memory");
        const idents = l.alloc.alloc(*const Node, element_types.len) catch @panic("out of memory");
        for (names, idents, 0..) |*name, *ident, i| {
            name.* = std.fmt.allocPrint(l.alloc, "__pack_{s}_{d}", .{ pack_param.name, i }) catch @panic("out of memory");
            const node = l.alloc.create(Node) catch @panic("out of memory");
            node.* = .{ .span = fd.body.span, .data = .{ .identifier = .{ .name = name.* } } };
            ident.* = node;
        }
        var frame = PackFrame{
            .l = l,
            .names = names,
            .idents = idents,
            .elements = element_types,
            .nodes = std.StringHashMap([]const *const Node).init(l.alloc),
            .counts = std.StringHashMap(u32).init(l.alloc),
            .element_types = std.StringHashMap([]const TypeId).init(l.alloc),
            .constraints = null,
        };
        frame.nodes.put(pack_param.name, idents) catch @panic("out of memory");
        frame.counts.put(pack_param.name, @intCast(element_types.len)) catch @panic("out of memory");
        if (l.pack_arg_types) |installed| {
            var it = installed.iterator();
            while (it.next()) |e| frame.element_types.put(e.key_ptr.*, e.value_ptr.*) catch @panic("out of memory");
        }
        frame.element_types.put(pack_param.name, element_types) catch @panic("out of memory");
        if (pack_param.is_pack and pack_param.type_expr.data == .type_expr) {
            var constraints = std.StringHashMap([]const u8).init(l.alloc);
            constraints.put(pack_param.name, pack_param.type_expr.data.type_expr.name) catch @panic("out of memory");
            frame.constraints = constraints;
        }
        return frame;
    }

    /// Make the frame's maps the ones in force.
    pub fn install(f: *const PackFrame) void {
        f.l.pack_arg_nodes = f.nodes;
        f.l.pack_param_count = f.counts;
        f.l.pack_arg_types = f.element_types;
        f.l.pack_constraint = f.constraints;
    }

    pub fn deinit(f: *PackFrame) void {
        for (f.names) |name| f.l.alloc.free(name);
        f.l.alloc.free(f.names);
        for (f.idents) |ident| f.l.alloc.destroy(ident);
        f.l.alloc.free(f.idents);
        f.nodes.deinit();
        f.counts.deinit();
        f.element_types.deinit();
        if (f.constraints) |*c| c.deinit();
    }
};

/// The return of a pack instance, and the routine's answer when it types none.
const InstanceReturn = struct { ty: TypeId, refused: ?lower_returns.Answer = null };

/// The return the pack instance `key` of `fd` lowers with, under the
/// instance's bindings, `frame` and `fd`'s own context: a return the routine
/// does not answer resolves under them; otherwise the routine answers from the
/// body, whose tail is the value for an arrow body or a return binder.
fn instanceReturn(self: *Lowering, fd: *const ast.FnDecl, key: instances.Key, frame: *const PackFrame) InstanceReturn {
    if (!lower_returns.answersReturn(self, fd)) return .{ .ty = self.resolveReturnType(fd) };
    const raw = lower_returns.ofPackInstance(self, fd, key, packParamIndex(fd), frame.names, frame.elements, fd.return_type != null or fd.is_arrow) orelse return .{ .ty = .unresolved };
    const answer = lower_returns.shapeAnswer(self, fd, raw);
    return switch (answer) {
        .type => |ty| .{ .ty = ty },
        .recovered => |r| .{ .ty = r.type, .refused = answer },
        .untyped, .unbound => .{ .ty = .unresolved, .refused = answer },
    };
}

/// The return a call to the pack function `fd` types as before its instance
/// lowers, when that instance's body answers it: the routine's answer for the
/// instance the call's arguments select, as `monomorphizePackFn` keys and
/// infers it — the elements typed by `inferExprType`, the prefix binders bound
/// from their arguments, the comptime prefix arguments' literals. Null when the
/// routine does not answer the instance's return, or an element has no type
/// before it lowers.
pub fn packCallReturn(self: *Lowering, fd: *const ast.FnDecl, call: *const ast.Call) ?TypeId {
    const args = self.expandSpreadArgNodes(call.args) orelse call.args;
    defer if (args.ptr != call.args.ptr) self.alloc.free(args);
    const pack_index = packParamIndex(fd);
    const pack_start = @min(pack_index, args.len);

    var element_types = std.ArrayList(TypeId).empty;
    defer element_types.deinit(self.alloc);
    {
        const saved_target = self.target_type;
        defer self.target_type = saved_target;
        self.target_type = null;
        for (args[pack_start..]) |a| {
            const ty = if (a.data == .spread_expr) .unresolved else self.inferExprType(a);
            element_types.append(self.alloc, ty) catch @panic("out of memory");
        }
    }

    var bindings = prefixBindings(self, fd, args[0..pack_start], element_types.items);
    defer bindings.deinit();
    var instance_bindings = generics_mod.installTypeBindings(self, bindings);
    defer instance_bindings.exit();
    if (!lower_returns.answersReturn(self, fd)) return null;
    for (element_types.items) |ty| if (ty == .unresolved) return null;

    var arguments = std.ArrayList(instances.Argument).empty;
    defer arguments.deinit(self.alloc);
    const key = instanceKey(self, fd, args, &bindings, element_types.items, &arguments);
    if (self.inferred_returns.get(key)) |answer| return switch (lower_returns.shapeAnswer(self, fd, answer)) {
        .type => |ty| ty,
        .recovered => |r| r.type,
        .untyped, .unbound => .unresolved,
    };

    const saved_forming = self.forming_instance;
    defer self.forming_instance = saved_forming;
    self.forming_instance = lower_returns.instanceOwner(self, key);
    const saved_pan = self.pack_arg_nodes;
    const saved_ppc = self.pack_param_count;
    const saved_pat = self.pack_arg_types;
    const saved_pcon = self.pack_constraint;
    defer {
        self.pack_arg_nodes = saved_pan;
        self.pack_param_count = saved_ppc;
        self.pack_arg_types = saved_pat;
        self.pack_constraint = saved_pcon;
    }
    var frame = PackFrame.init(self, fd, element_types.items);
    defer frame.deinit();
    frame.install();
    const saved_context = self.lexicalContext();
    defer self.restoreLexicalContext(saved_context);
    self.setFunctionContext(fd);
    return instanceReturn(self, fd, key, &frame).ty;
}

/// The bindings the prefix arguments `args` of a call to the pack function `fd`
/// give its binders, as `lowerPackFnCallNamed` extracts them from the lowered
/// arguments: each runtime prefix argument typed under its parameter's demand,
/// with the pack's `element_types` in force.
fn prefixBindings(self: *Lowering, fd: *const ast.FnDecl, args: []const *const Node, element_types: []const TypeId) std.StringHashMap(TypeId) {
    var bindings = std.StringHashMap(TypeId).init(self.alloc);
    if (fd.type_params.len == 0) return bindings;
    const pack_param = fd.params[packParamIndex(fd)];
    var pat_map = std.StringHashMap([]const TypeId).init(self.alloc);
    defer pat_map.deinit();
    pat_map.put(pack_param.name, element_types) catch @panic("out of memory");
    var pcon_map = std.StringHashMap([]const u8).init(self.alloc);
    defer pcon_map.deinit();
    if (pack_param.is_pack and pack_param.type_expr.data == .type_expr) pcon_map.put(pack_param.name, pack_param.type_expr.data.type_expr.name) catch @panic("out of memory");
    const saved_pat = self.pack_arg_types;
    const saved_pcon = self.pack_constraint;
    defer {
        self.pack_arg_types = saved_pat;
        self.pack_constraint = saved_pcon;
    }
    self.pack_arg_types = pat_map;
    if (pcon_map.count() > 0) self.pack_constraint = pcon_map;
    for (args, 0..) |arg, i| {
        const p = fd.params[i];
        if (p.is_comptime) continue;
        const arg_ty = prefixArgumentType(self, fd, i, arg);
        for (fd.type_params) |tp| {
            if (bindings.contains(tp.name)) continue;
            if (self.extractTypeParam(p.type_expr, arg_ty, tp.name)) |ety| {
                if (ety != .unresolved) bindings.put(tp.name, ety) catch @panic("out of memory");
            }
        }
    }
    return bindings;
}

/// The type the prefix argument `arg` of parameter `param_idx` lowers to: the
/// initializer an open `@Init` target forms it into, else its own type under
/// the parameter's demand.
fn prefixArgumentType(self: *Lowering, fd: *const ast.FnDecl, param_idx: usize, arg: *const Node) TypeId {
    const demand = lower_bound.paramDemand(self, fd, param_idx);
    var dem = self.enterDemand(demand);
    defer dem.restore();
    const param_ty = prefixParamType(self, fd, param_idx, arg, demand);
    if (self.initTargetOf(param_ty) != null) return param_ty;
    return self.inferExprType(arg);
}

/// The type the prefix parameter `param_idx` takes `arg` at under `demand`:
/// an open `@Init` target (`$I/@Init($T)`) is the argument's own initializer.
fn prefixParamType(self: *Lowering, fd: *const ast.FnDecl, param_idx: usize, arg: *const Node, demand: Lowering.ParamDemand) TypeId {
    const p = fd.params[param_idx];
    const declared = demand.coerceType() orelse .unresolved;
    if (declared == .unresolved and lower_init_plan.boundTargetNode(p.type_expr) != null)
        return self.initBinderType(p.type_expr, p.type_expr.data.type_expr.name, arg, self.inferExprType(arg)) orelse declared;
    return declared;
}

/// Build a single mono fn for the given pack-fn + concrete arg types.
/// The mono carries N positional pack-params (synthesised names
/// `__pack_<name>_<i>`) plus any fixed-prefix non-pack params from
/// the original declaration. The body lowers normally — real
/// `return X;` emits real `ret X`; `args[<lit>]` substitutes via
/// `pack_arg_nodes`; `args.len` resolves via `pack_param_count`.
pub fn monomorphizePackFn(
    self: *Lowering,
    fd: *const ast.FnDecl,
    mangled_name: []const u8,
    arg_types: []const TypeId,
    call_node: *const ast.Call,
    type_bindings: *const std.StringHashMap(TypeId),
) ?FuncId {
    var arguments = std.ArrayList(instances.Argument).empty;
    defer arguments.deinit(self.alloc);
    const key = instanceKey(self, fd, call_node.args, type_bindings, arg_types, &arguments);
    if (self.pack_instances.get(key)) |fid| return fid;
    if (!lower_generic.Specialization.enter(self, fd, key.declaration, type_bindings)) return null;
    defer _ = self.specializations.pop();
    const owned_name = self.instanceName(mangled_name);

    // Flow narrowing is per-function: this monomorphized pack body
    // has its own `Ref` space (overlapping the caller's), so isolate it from the
    // caller's `narrowed`/`narrowed_refs` to avoid a false-positive unwrap gate.
    var nested_guard = Lowering.NestedBodyGuard.enterCached(self);
    defer nested_guard.restore();
    self.forming_instance = lower_returns.instanceOwner(self, key);

    const pack_param_idx = packParamIndex(fd);
    const pack_param = fd.params[pack_param_idx];
    const pack_name = pack_param.name;

    // Save state — mirrors monomorphizeFunction. The mono body's exit is
    // isolated by the guard above, which owns the inline-return target.
    const saved_cursor = self.builder.cursor;
    const saved_scope = self.scope;
    const saved_defer_base = self.func_defer_base;
    const saved_target = self.target_type;
    const saved_pan = self.pack_arg_nodes;
    const saved_ppc = self.pack_param_count;
    const saved_pat = self.pack_arg_types;
    const saved_pcon = self.pack_constraint;
    const saved_ctx_ref = self.current_ctx_ref;
    self.func_defer_base = self.defer_stack.items.len;
    defer {
        self.scope = saved_scope;
        self.func_defer_base = saved_defer_base;
        self.target_type = saved_target;
        self.pack_arg_nodes = saved_pan;
        self.pack_param_count = saved_ppc;
        self.pack_arg_types = saved_pat;
        self.pack_constraint = saved_pcon;
        self.current_ctx_ref = saved_ctx_ref;
        self.builder.restoreCursor(saved_cursor);
    }

    // Generic type-params inferred at the call site (e.g. `$R` from the
    // mapper's closure return). Installed for the whole mono so
    // return-type resolution and body lowering substitute them.
    var binding_scope = generics_mod.installTypeBindings(self, type_bindings.*);
    defer binding_scope.exit();

    const wants_ctx = self.funcWantsImplicitCtx(fd);

    // The pack's element names and maps, built before the return resolves so
    // an inferred return reads the elements; they stay installed for the body.
    var frame = PackFrame.init(self, fd, arg_types);
    defer frame.deinit();
    frame.install();

    // Resolve the declared return + fixed-prefix param types in the pack fn's
    // OWN module, so a 2-flat-hop library type named in the signature is
    // bare-visible — mirrors the body pin further down and the
    // `monomorphizeFunction` pin. The comptime call-site args below are
    // lowered AFTER this restore, in the caller's context.
    const saved_sig_src = self.lexicalContext();
    self.setFunctionContext(fd);

    const returned = instanceReturn(self, fd, key, &frame);
    const ret_ty = returned.ty;
    const refused = returned.refused;
    lower_returns.checkReturnBinderBounds(self, fd, ret_ty);
    self.target_type = ret_ty;

    // Param list: ctx (if needed) + fixed prefix + N pack params.
    // Comptime non-pack params are NOT in the runtime signature —
    // their values are folded into the mangle and substituted via
    // `comptime_param_nodes` / bound as constants in scope.
    // NOT deinit'd — `params.items` is stored by reference in
    // `Function.init` and read back later via `func.params`.
    var params = std.ArrayList(Function.Param).empty;
    if (wants_ctx) {
        params.append(self.alloc, .{
            .name = self.module.types.internString("__sx_ctx"),
            .ty = self.module.types.ptrTo(.void),
        }) catch return null;
    }
    for (fd.params, 0..) |p, i| {
        if (i == pack_param_idx) continue;
        if (p.is_comptime) continue; // folded into mangle, not in IR
        const pty = self.resolveDeclParamType(fd, i);
        params.append(self.alloc, .{
            .name = self.module.types.internString(p.name),
            .ty = pty,
        }) catch return null;
    }
    for (arg_types, 0..) |ty, i| {
        params.append(self.alloc, .{
            .name = self.module.types.internString(frame.names[i]),
            .ty = ty,
        }) catch return null;
    }
    self.restoreLexicalContext(saved_sig_src);

    const name_id = self.module.types.internString(owned_name);
    const fid = self.builder.beginFunction(name_id, params.items, ret_ty);
    lower_cpu.applyFnDeclAttrs(self, fd, fid);
    self.pack_instances.put(instances.ownKey(self.alloc, key), fid) catch @panic("out of memory");
    self.builder.currentFunc().has_implicit_ctx = wants_ctx;
    self.builder.currentFunc().is_naked = (fd.abi == .naked);
    self.builder.currentFunc().is_get = fd.is_get;
    self.builder.currentFunc().is_set = fd.is_set;
    self.builder.currentFunc().call_conv = types.TypeInfo.CallConv.ofDecl(fd);

    const entry_name = self.module.types.internString("entry");
    const entry = self.builder.appendBlock(entry_name, &.{});
    self.builder.switchToBlock(entry);
    if (wants_ctx) self.current_ctx_ref = Ref.fromIndex(0);

    var scope = Scope.init(self.alloc, null, &self.next_binding_id);
    defer scope.deinit();
    self.scope = &scope;

    // Bind non-pack params. Walk fd.params + call_node.args
    // together; comptime non-pack params bind both as constants of
    // their declared types (so bare-name body access works) AND as
    // comptime_param_nodes entries (so `@insert` substitution
    // works). Non-comptime non-pack params consume IR param
    // slots in order.
    var cpn = std.StringHashMap(lower_comptime.ComptimeArgument).init(self.alloc);
    defer cpn.deinit();
    var param_idx: u32 = if (wants_ctx) 1 else 0;
    var ct_arg_idx: usize = 0;
    for (fd.params, 0..) |p, i| {
        if (i == pack_param_idx) break;
        if (p.is_comptime) {
            if (ct_arg_idx < call_node.args.len) {
                const call_arg = call_node.args[ct_arg_idx];
                self.stampCallerSource(call_arg);
                cpn.put(p.name, .{ .node = call_arg }) catch return null;
                scope.put(p.name, lower_comptime.comptimeConstant(self, p.name, call_arg, self.resolveDeclParamType(fd, i)));
            }
            ct_arg_idx += 1;
            continue;
        }
        const pty = self.resolveDeclParamType(fd, i);
        if (pty == .void) {
            self.bindVoidParam(p.name, p.type_expr, Ref.fromIndex(param_idx));
            param_idx += 1;
            ct_arg_idx += 1;
            continue;
        }
        const slot = self.builder.alloca(pty);
        self.builder.store(slot, Ref.fromIndex(param_idx));
        scope.put(p.name, .{ .ref = slot, .ty = pty, .is_alloca = true });
        param_idx += 1;
        ct_arg_idx += 1;
    }
    // Install comptime_param_nodes for the body lowering.
    const saved_cpn = self.comptime_param_nodes;
    self.comptime_param_nodes = cpn;
    defer self.comptime_param_nodes = saved_cpn;
    var pack_param_slots = std.ArrayList(Ref).empty;
    defer pack_param_slots.deinit(self.alloc);
    for (arg_types, 0..) |ty, i| {
        const synth_name = frame.names[i];
        if (ty == .void) {
            self.bindVoidParam(synth_name, null, Ref.fromIndex(param_idx));
            pack_param_slots.append(self.alloc, Ref.fromIndex(param_idx)) catch return null;
            param_idx += 1;
            continue;
        }
        const slot = self.builder.alloca(ty);
        self.builder.store(slot, Ref.fromIndex(param_idx));
        scope.put(synth_name, .{ .ref = slot, .ty = ty, .is_alloca = true });
        pack_param_slots.append(self.alloc, slot) catch return null;
        param_idx += 1;
    }

    // Pack bindings remain installed from the pre-resolution
    // (generic-`$R`) inference step above. No need to reinstall.

    // Materialise an `[]Any` slice value for the pack name so
    // bare `args` (forwarding) and `args[<runtime_int>]` (loops)
    // resolve at runtime. Per-position type info is lost via
    // Any boxing — that's the inherent cost of treating a
    // heterogeneous pack as a uniform value. Literal-indexed
    // access still goes through `packArgNodeAt` and keeps the
    // concrete per-position types.
    self.materialisePackSlice(&scope, pack_name, pack_param_slots.items, arg_types);

    // Pin to the metaprogram's OWN module for the BODY lowering only, so its
    // bare names (and anything it `@insert`s — e.g. `buildFormat` /
    // `anyToString` inside `std.print`) resolve in the defining module's
    // visibility context, not the call site's. The comptime-param call-site
    // args above were deliberately lowered FIRST, in the caller's context.
    // Mirrors `lowerFunctionBodyInto`, which switches to `func.source_file`;
    // the defining path is stamped on the body node by `resolveImports`. A
    // synthesized/sourceless body keeps the caller's context.
    const saved_source = self.lexicalContext();
    defer self.restoreLexicalContext(saved_source);
    self.setFunctionContext(fd);
    self.builder.currentFunc().source_file = self.current_source_file;

    // Delegate to the shared body owner (mirrors the decl + generic paths) so
    // this pack-fn instance can't drift from them.
    if (lower_cpu.enablesForeignArch(self, fd)) self.builder.emitUnreachable() else self.lowerFunctionBody(fd.body, ret_ty, refused != null);
    if (refused) |answer| if (!self.expansion.awaiting()) lower_returns.refuseAnswer(self, fd, fd.name, answer);
    self.builder.finalize();
    self.instanceEnded(&self.pack_instances, key, fid);
    return fid;
}

/// Pack-fn: has a trailing heterogeneous pack param (`is_variadic
/// AND is_comptime`). Mixed shapes — non-pack comptime params
/// before the pack — are also accepted; the mono folds those
/// comptime VALUES into the mangled name and binds them as both
/// comptime substitutions (for @insert) and runtime locals (for
/// bare-name body references).
pub fn isPackFn(fd: *const ast.FnDecl) bool {
    for (fd.params) |p| {
        if (isPackParam(p)) return true;
    }
    return false;
}

/// A trailing pack parameter: the comptime type-pack `..$args`
/// (`is_comptime`) or the protocol-constrained pack `..$xs/P` (`is_pack`).
/// Both monomorphize per call shape via `lowerPackFnCall`; the slice
/// variadic (`..xs: []T`) is neither and stays a runtime slice.
pub fn isPackParam(p: ast.Param) bool {
    return p.is_variadic and (p.is_comptime or p.is_pack);
}

/// Resolve `..pack.<name>` against `protocol_name` by position.
/// No cross-namespace fallback: a value-position name that exists only as a
/// type-arg (or vice versa) is `.not_found`, letting the caller emit a
/// position-specific diagnostic.
pub fn resolvePackProjection(
    self: *Lowering,
    protocol_name: []const u8,
    name: []const u8,
    pos: ProjectionPosition,
) PackProjection {
    return switch (pos) {
        .type_position => if (self.lookupProtocolArg(protocol_name, name)) |i|
            .{ .type_arg = i }
        else
            .not_found,
        .value_position => if (self.lookupProtocolField(protocol_name, name)) |i|
            .{ .method = i }
        else
            .not_found,
    };
}

pub const ProjectionPosition = enum { type_position, value_position };
pub const PackProjection = union(enum) {
    type_arg: u32, // index into the protocol's `type_params`
    method: u32, // index into the protocol's `methods`
    not_found, // `name` absent from the position-selected namespace
};
