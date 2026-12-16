const std = @import("std");
const lower_cpu = @import("cpu.zig");
const ast = @import("../../ast.zig");
const Node = ast.Node;
const types = @import("../types.zig");
const inst_mod = @import("../inst.zig");
const errors = @import("../../errors.zig");
const contracts = @import("../../contracts.zig");
const print = @import("../../print.zig");
const type_bridge = @import("../type_bridge.zig");

const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const BlockId = inst_mod.BlockId;

const lower = @import("../lower.zig");
const lower_stmt = @import("stmt.zig");
const lower_expr = @import("expr.zig");
const lower_error = @import("error.zig");
const lower_comptime = @import("comptime.zig");
const lower_juxtaposition = @import("juxtaposition.zig");
const Lowering = lower.Lowering;
const Scope = lower.Scope;
const BindingId = lower.BindingId;
const CallArgument = lower.CallArgument;
const Narrowing = lower.Narrowing;
const isTypeCategoryMatch = Lowering.isTypeCategoryMatch;

// ── Flow-sensitive narrowing ───────────────────────────────────
//
// `?T` only converts to a concrete `T` when the value is PROVEN present —
// otherwise the implicit unwrap yields the zero payload of a null optional.
// These helpers recognize the `!= null` / `== null`
// guard shapes and record which local bindings a branch / guard proves present;
// `lowerIdentifier` tags the loaded `Ref` of a narrowed name into
// `narrowed_refs`, and `coerceMode`'s `.optional_unwrap` arm only unwraps a
// tagged (proven-present) value.

/// The identity of the binding `node` names if it is a bare identifier
/// currently bound to an OPTIONAL local/param in scope (the only thing
/// flow-narrowing applies to). Null for field paths, indexes, non-optionals,
/// etc. — those keep the explicit `!`/`??`/binding requirement.
pub fn narrowableLocal(self: *Lowering, node: *const Node) ?BindingId {
    if (node.data != .identifier) return null;
    const scope = self.scope orelse return null;
    const b = scope.lookup(node.data.identifier.name) orelse return null;
    const ty = self.narrowedType(node, b.ty);
    if (ty.isBuiltin()) return null;
    if (self.module.types.get(ty) != .optional) return null;
    return b.id;
}

/// If `bop` compares an optional local against the `null` literal (either
/// operand order), that local's binding; else null.
pub fn nullCmpBinding(self: *Lowering, bop: ast.BinaryOp) ?BindingId {
    const lhs_null = bop.lhs.data == .null_literal;
    const rhs_null = bop.rhs.data == .null_literal;
    if (lhs_null == rhs_null) return null; // need exactly one `null` side
    return self.narrowableLocal(if (lhs_null) bop.rhs else bop.lhs);
}

/// Bindings proven present when `cond` is TRUE: `x != null`, and the `and` of
/// such tests (`a != null and b != null`). A proof of the left operand stands
/// only if lowering the right operand did not end it.
pub fn collectPresentIfTrue(self: *Lowering, cond: *const Node, out: *std.ArrayList(BindingId)) void {
    if (cond.data != .binary_op) return;
    const bop = cond.data.binary_op;
    switch (bop.op) {
        .neq => if (self.nullCmpBinding(bop)) |b| out.append(self.alloc, b) catch {},
        .and_op => {
            const start = out.items.len;
            self.collectPresentIfTrue(bop.lhs, out);
            dropEnded(self, cond, out, start);
            self.collectPresentIfTrue(bop.rhs, out);
        },
        else => {},
    }
}

/// Bindings proven present when `cond` is FALSE: `x == null` (false ⇒
/// present), and the `or` of such tests (`a == null or b == null` — false ⇒
/// both present). This is the guard-narrowing case (`if a == null or b == null
/// { return }` proves both present afterwards).
pub fn collectPresentIfFalse(self: *Lowering, cond: *const Node, out: *std.ArrayList(BindingId)) void {
    if (cond.data != .binary_op) return;
    const bop = cond.data.binary_op;
    switch (bop.op) {
        .eq => if (self.nullCmpBinding(bop)) |b| out.append(self.alloc, b) catch {},
        .or_op => {
            const start = out.items.len;
            self.collectPresentIfFalse(bop.lhs, out);
            dropEnded(self, cond, out, start);
            self.collectPresentIfFalse(bop.rhs, out);
        },
        else => {},
    }
}

/// Drop from `proofs[start..]` every proof that lowering the right operand of
/// `op` ended.
fn dropEnded(self: *Lowering, op: *const Node, proofs: *std.ArrayList(BindingId), start: usize) void {
    const ended = self.rhs_ended.get(op) orelse return;
    var i = start;
    while (i < proofs.items.len) {
        if (std.mem.indexOfScalar(BindingId, ended, proofs.items[i]) != null) _ = proofs.swapRemove(i) else i += 1;
    }
}

/// What running a subtree may do to the bindings in scope before it.
const Writes = struct {
    /// Bindings it assigns.
    assigned: std.ArrayList(BindingId) = .empty,
    /// Bindings whose address it takes.
    addressed: std.ArrayList(lower.Binding) = .empty,
    /// It splices code that is not in the tree (`@insert`).
    unknown: bool = false,
    /// The names it declares that are in scope where the walk stands.
    declared: std.ArrayList([]const u8) = .empty,
    /// The walk stands in a closure body. No proof of the forming frame narrows
    /// a name there, so a call passing a binding by name may receive its address.
    in_body: bool = false,

    fn deinit(self: *Writes, alloc: std.mem.Allocator) void {
        self.assigned.deinit(alloc);
        self.addressed.deinit(alloc);
        self.declared.deinit(alloc);
    }

    fn declares(self: *const Writes, name: []const u8) bool {
        for (self.declared.items) |d| if (std.mem.eql(u8, d, name)) return true;
        return false;
    }

    /// The binding `name` names where the walk stands: none for a name the
    /// subtree declares.
    fn binding(self: *const Writes, l: *Lowering, name: []const u8) ?lower.Binding {
        if (self.declares(name)) return null;
        const scope = l.scope orelse return null;
        return scope.lookup(name);
    }

    fn declare(self: *Writes, alloc: std.mem.Allocator, name: []const u8) void {
        self.declared.append(alloc, name) catch unreachable;
    }

    fn address(self: *Writes, l: *Lowering, node: *const Node) void {
        const b = self.binding(l, addressedName(l, node) orelse return) orelse return;
        self.addressed.append(l.alloc, b) catch unreachable;
    }
};

fn collectWriteTarget(self: *Lowering, target: *const Node, out: *Writes) void {
    if (target.data != .identifier) return collectWrites(self, target, out);
    const b = out.binding(self, target.data.identifier.name) orelse return;
    if (b.id) |id| out.assigned.append(self.alloc, id) catch unreachable;
}

/// Walk `body` with `name`, when there is one, declared in it.
fn collectScopedWrites(self: *Lowering, name: ?[]const u8, body: *const Node, out: *Writes) void {
    const mark = out.declared.items.len;
    defer out.declared.shrinkRetainingCapacity(mark);
    if (name) |n| out.declare(self.alloc, n);
    collectWrites(self, body, out);
}

/// Walk a closure body with its parameters and env fields declared.
fn collectBodyWrites(self: *Lowering, params: []const ast.Param, env: []const ast.EnvField, body: *const Node, out: *Writes) void {
    const mark = out.declared.items.len;
    const in_body = out.in_body;
    defer {
        out.declared.shrinkRetainingCapacity(mark);
        out.in_body = in_body;
    }
    out.in_body = true;
    for (params) |p| out.declare(self.alloc, p.name);
    for (env) |f| out.declare(self.alloc, f.name);
    collectWrites(self, body, out);
}

/// Gather each optional binding, its address not yet taken, that `c` passes by
/// name to a parameter pointing at the binding's type. A callee the walk cannot
/// resolve, because the subtree declares the name its path starts at or it
/// resolves to no signature, may take the address of each one.
fn collectArgumentAddresses(self: *Lowering, c: *const ast.Call, out: *Writes) void {
    var resolved = false;
    var params: ?[]const ?TypeId = null;
    for (c.args, 0..) |a, k| {
        const arg = if (a.data == .named_arg) a.data.named_arg.value else a;
        if (arg.data != .identifier) continue;
        const b = out.binding(self, arg.data.identifier.name) orelse continue;
        const id = b.id orelse continue;
        if (!b.is_alloca or b.ty.isBuiltin() or self.module.types.get(b.ty) != .optional or self.exposed.contains(id)) continue;
        if (!resolved) {
            resolved = true;
            const root = calleeRoot(c.callee);
            if (root == null or !out.declares(root.?)) params = self.writtenParamTypes(c);
        }
        const pt = (params orelse {
            out.addressed.append(self.alloc, b) catch unreachable;
            continue;
        })[k] orelse continue;
        if (pt.isBuiltin()) continue;
        const info = self.module.types.get(pt);
        if (info == .pointer and self.module.types.sameType(b.ty, info.pointer.pointee)) out.addressed.append(self.alloc, b) catch unreachable;
    }
}

/// The name a callee path starts at.
fn calleeRoot(callee: *const Node) ?[]const u8 {
    var node = callee;
    while (true) node = switch (node.data) {
        .identifier => |id| return id.name,
        .field_access => |fa| fa.object,
        .index_expr => |ie| ie.object,
        .deref_expr => |de| de.operand,
        else => return null,
    };
}

fn collectArmWrites(self: *Lowering, arm: ast.MatchArm, out: *Writes) void {
    if (arm.pattern) |p| collectWrites(self, p, out);
    collectScopedWrites(self, arm.capture, arm.body, out);
}

/// Gather into `out` what running `node` may do to the bindings in scope. A
/// closure body is walked too: as a build block it runs on the forming frame's
/// locals, and as a closure it names none of them. A nested function body
/// names none of them.
fn collectWrites(self: *Lowering, node: *const Node, out: *Writes) void {
    const walk = collectWrites;
    switch (node.data) {
        .assignment => |a| {
            collectWriteTarget(self, a.target, out);
            walk(self, a.value, out);
        },
        .multi_assign => |ma| {
            for (ma.targets) |t| collectWriteTarget(self, t, out);
            for (ma.values) |v| walk(self, v, out);
        },
        .unary_op => |u| {
            if (u.op == .address_of) out.address(self, u.operand);
            walk(self, u.operand, out);
        },
        .call => |*c| {
            if (out.in_body) {
                if (c.callee.data == .field_access) out.address(self, c.callee.data.field_access.object);
                for (c.args) |a| out.address(self, if (a.data == .named_arg) a.data.named_arg.value else a);
            } else collectArgumentAddresses(self, c, out);
            walk(self, c.callee, out);
            for (c.args) |a| walk(self, a, out);
        },
        .ffi_intrinsic_call => |fi| for (fi.args) |a| walk(self, a, out),
        .asm_expr => |ae| for (ae.operands) |op| if (op.role != .out_value) walk(self, op.payload, out),
        // Unsettled: read as `settle` will, a construction's `name = value`
        // items as field inits and a call's block as a closure body.
        .juxtaposition => |jx| {
            walk(self, jx.expr, out);
            for (jx.env) |f| walk(self, f.value, out);
            if (lower_juxtaposition.constructs(self, jx.expr)) {
                for (jx.block.data.block.stmts) |s| switch (s.data) {
                    .assignment => |a| if (a.op == .assign and a.target.data == .identifier) walk(self, a.value, out) else walk(self, s, out),
                    else => walk(self, s, out),
                };
                if (jx.init_block) |ib| collectScopedWrites(self, jx.init_block_self orelse "self", ib, out);
            } else collectBodyWrites(self, jx.params, jx.env, jx.block, out);
        },
        .lambda => |l| {
            for (l.env) |f| walk(self, f.value, out);
            collectBodyWrites(self, l.params, l.env, l.body, out);
        },
        .trailing_block => |tb| walk(self, tb.lambda, out),
        .insert_expr => out.unknown = true,
        .block => |blk| {
            const mark = out.declared.items.len;
            defer out.declared.shrinkRetainingCapacity(mark);
            for (blk.stmts) |s| walk(self, s, out);
        },
        .if_expr => |ie| {
            walk(self, ie.condition, out);
            collectScopedWrites(self, ie.binding_name, ie.then_branch, out);
            if (ie.else_branch) |e| walk(self, e, out);
        },
        .match_expr => |me| {
            walk(self, me.subject, out);
            for (me.arms) |arm| collectArmWrites(self, arm, out);
        },
        .match_arm => |arm| collectArmWrites(self, arm, out),
        .while_expr => |we| {
            walk(self, we.condition, out);
            collectScopedWrites(self, we.binding_name, we.body, out);
        },
        .for_expr => |fe| {
            for (fe.iterables) |it| {
                walk(self, it.expr, out);
                if (it.range_end) |e| walk(self, e, out);
            }
            const mark = out.declared.items.len;
            defer out.declared.shrinkRetainingCapacity(mark);
            for (fe.captures) |c| out.declare(self.alloc, c.name);
            walk(self, fe.body, out);
        },
        .var_decl => |vd| {
            if (vd.value) |v| walk(self, v, out);
            out.declare(self.alloc, vd.name);
        },
        .const_decl => |cd| {
            walk(self, cd.value, out);
            out.declare(self.alloc, cd.name);
        },
        .destructure_decl => |dd| {
            walk(self, dd.value, out);
            for (dd.names) |n| out.declare(self.alloc, n);
        },
        .binary_op => |o| {
            walk(self, o.lhs, out);
            walk(self, o.rhs, out);
        },
        .chained_comparison => |cc| for (cc.operands) |o| walk(self, o, out),
        .field_access => |fa| walk(self, fa.object, out),
        .index_expr => |ie| {
            walk(self, ie.object, out);
            walk(self, ie.index, out);
        },
        .slice_expr => |se| {
            walk(self, se.object, out);
            if (se.start) |s| walk(self, s, out);
            if (se.end) |e| walk(self, e, out);
        },
        .struct_literal => |sl| {
            for (sl.field_inits) |fi| walk(self, fi.value, out);
            if (sl.init_block) |ib| collectScopedWrites(self, sl.init_block_self orelse "self", ib, out);
        },
        .tuple_literal => |t| for (t.elements) |e| walk(self, e.value, out),
        .array_literal => |al| for (al.elements) |e| walk(self, e, out),
        .self_block => |sb| {
            walk(self, sb.operand, out);
            collectScopedWrites(self, sb.binder, sb.block, out);
        },
        .defer_stmt => |ds| walk(self, ds.expr, out),
        .push_stmt => |ps| {
            walk(self, ps.context_expr, out);
            walk(self, ps.body, out);
        },
        .jni_env_block => |j| {
            walk(self, j.env, out);
            walk(self, j.body, out);
        },
        .comptime_expr => |ce| walk(self, ce.expr, out),
        .return_expr => |rs| if (rs.value) |v| walk(self, v, out),
        .raise_expr => |rs| walk(self, rs.tag, out),
        .try_expr => |te| walk(self, te.operand, out),
        .catch_expr => |ce| {
            walk(self, ce.operand, out);
            collectScopedWrites(self, ce.binding, ce.body, out);
        },
        .force_unwrap => |fu| walk(self, fu.operand, out),
        .null_coalesce => |nc| {
            walk(self, nc.lhs, out);
            walk(self, nc.rhs, out);
        },
        .deref_expr => |de| walk(self, de.operand, out),
        .cast_expr => |pc| walk(self, pc.operand, out),
        .spread_expr => |se| walk(self, se.operand, out),
        .named_arg => |na| walk(self, na.value, out),

        .fn_decl,
        .root,
        .namespace_decl,
        .struct_decl,
        .enum_decl,
        .union_decl,
        .error_set_decl,
        .impl_block,
        .protocol_decl,
        .open_set_decl,
        .runtime_class_decl,
        .context_extend_decl,
        .scope_decl,
        .spread_decl,
        .import_decl,
        .c_import_decl,
        .library_decl,
        .framework_decl,
        .ufcs_alias,
        .asm_global,
        .error_directive,
        .test_decl,
        .param,
        .type_expr,
        .array_type_expr,
        .slice_type_expr,
        .parameterized_type_expr,
        .pointer_type_expr,
        .many_pointer_type_expr,
        .optional_type_expr,
        .error_type_expr,
        .function_type_expr,
        .bound_alternatives,
        .closure_type_expr,
        .tuple_type_expr,
        .return_type_expr,
        .pack_index_type_expr,
        .comptime_pack_ref,
        .int_literal,
        .float_literal,
        .bool_literal,
        .string_literal,
        .char_literal,
        .identifier,
        .enum_literal,
        .null_literal,
        .undef_literal,
        .default_value,
        .caller_site,
        .break_expr,
        .continue_expr,
        .inferred_type,
        .intrinsic_expr,
        .cpu_has,
        => {},
    }
}

/// End what `writes` reaches: the proof of a binding it assigns, or every proof
/// when it splices unseen code. A binding whose address it takes is exposed.
fn endWrites(self: *Lowering, writes: *const Writes) void {
    if (writes.unknown) {
        self.narrowed.clearRetainingCapacity();
        return;
    }
    for (writes.assigned.items) |b| _ = self.narrowed.remove(b);
    for (writes.addressed.items) |b| self.exposeAddress(b);
}

/// The name of the binding whose storage `*node` hands out: `node` itself, or
/// `x` for `x?!` when the payload is the pointer word that marks `x` null, so
/// a write through the payload's address can clear `x`.
fn addressedName(self: *Lowering, node: *const Node) ?[]const u8 {
    const name_node = switch (node.data) {
        .identifier => |id| return id.name,
        .force_unwrap => |fu| fu.operand,
        else => return null,
    };
    if (name_node.data != .identifier) return null;
    const ty = self.inferExprType(name_node);
    if (ty.isBuiltin() or self.module.types.get(ty) != .optional) return null;
    if (self.module.types.optionalShape(self.module.types.get(ty).optional.child) != .pointer_word) return null;
    return name_node.data.identifier.name;
}

/// Taking `*node`: exposes the binding whose storage it hands out.
pub fn exposeAddressOf(self: *Lowering, node: *const Node) void {
    const scope = self.scope orelse return;
    const binding = scope.lookup(addressedName(self, node) orelse return) orelse return;
    if (binding.is_alloca) self.exposeAddress(binding);
}

/// Taking an optional binding's address: from here on, a call or a store to
/// anything but a bare name may clear it.
pub fn exposeAddress(self: *Lowering, binding: lower.Binding) void {
    const id = binding.id orelse return;
    if (binding.ty.isBuiltin() or self.module.types.get(binding.ty) != .optional) return;
    self.exposed.put(self.alloc, id, {}) catch unreachable;
}

/// A call or a store to anything but a bare name ran: no binding whose address
/// is taken is proven present any longer.
pub fn endExposedProofs(self: *Lowering) void {
    if (self.exposed.count() == 0 or self.narrowed.count() == 0) return;
    var ended = std.ArrayList(BindingId).empty;
    defer ended.deinit(self.alloc);
    var it = self.narrowed.keyIterator();
    while (it.next()) |b| if (self.exposed.contains(b.*)) ended.append(self.alloc, b.*) catch unreachable;
    for (ended.items) |b| _ = self.narrowed.remove(b);
}

/// Entering a loop whose `parts` run on every iteration: a proof the loop may
/// end is ended at the header, so neither a back edge nor a `break` carries it.
/// That is the proof of a binding the loop assigns, and of every binding whose
/// address is taken.
pub fn endLoopProofs(self: *Lowering, parts: []const *const Node) void {
    var writes = Writes{};
    defer writes.deinit(self.alloc);
    for (parts) |p| collectWrites(self, p, &writes);
    endWrites(self, &writes);
    self.endExposedProofs();
}

/// Running a deferred cleanup body: end every proof it may invalidate.
pub fn endCleanupProofs(self: *Lowering, body: *const Node) void {
    var writes = Writes{};
    defer writes.deinit(self.alloc);
    collectWrites(self, body, &writes);
    endWrites(self, &writes);
    self.endExposedProofs();
}

/// Forming the build block `l`: its body runs on the forming frame's locals
/// within the call that receives it.
pub fn endBuildBlockProofs(self: *Lowering, l: *const ast.Lambda) void {
    var writes = Writes{};
    defer writes.deinit(self.alloc);
    collectBodyWrites(self, l.params, l.env, l.body, &writes);
    endWrites(self, &writes);
}

/// Lower the right operand of `and` / `or` as a condition, under what reaching
/// it proves: the left operand held for `and`, failed for `or`. Records in
/// `rhs_ended` which of those proofs the right operand ends.
pub fn lowerShortCircuitRhs(self: *Lowering, node: *const Node) Ref {
    const bop = node.data.binary_op;
    var present = std.ArrayList(BindingId).empty;
    defer present.deinit(self.alloc);
    if (bop.op == .and_op) self.collectPresentIfTrue(bop.lhs, &present) else self.collectPresentIfFalse(bop.lhs, &present);
    if (present.items.len == 0) return self.lowerBoolCondition(bop.rhs);
    var saved = self.narrowSnapshot();
    self.applyNarrowing(present.items);
    var after_apply = self.narrowSnapshot();
    defer after_apply.deinit(self.alloc);
    const rhs = self.lowerBoolCondition(bop.rhs);
    var ended = std.ArrayList(BindingId).empty;
    for (present.items) |b| {
        const want = if (proofOf(after_apply.items, b)) |p| p.len else 0;
        const got = if (self.narrowed.get(b)) |p| p.len else 0;
        if (got < want) ended.append(self.alloc, b) catch unreachable;
    }
    self.rhs_ended.put(self.alloc, node, ended.toOwnedSlice(self.alloc) catch unreachable) catch unreachable;
    self.narrowRestore(&saved);
    return rhs;
}

/// Snapshot the currently-narrowed bindings so a region (block / branch) can
/// restore them on exit. Returns a list the caller must `deinit`.
pub fn narrowSnapshot(self: *Lowering) std.ArrayList(Narrowing) {
    var list = std.ArrayList(Narrowing).empty;
    var it = self.narrowed.iterator();
    while (it.next()) |e| list.append(self.alloc, .{ .binding = e.key_ptr.*, .proofs = e.value_ptr.* }) catch {};
    return list;
}

/// Replace the narrowed set with exactly `facts`.
pub fn narrowSet(self: *Lowering, facts: []const Narrowing) void {
    self.narrowed.clearRetainingCapacity();
    for (facts) |f| self.narrowed.put(f.binding, f.proofs) catch {};
}

fn proofOf(facts: []const Narrowing, binding: BindingId) ?[]const []const CallArgument {
    for (facts) |f| if (f.binding == binding) return f.proofs;
    return null;
}

/// Leave a lexical region: the narrowing it proved goes out of scope, while a
/// reassignment inside it stays killed — the set becomes `saved` minus
/// everything no longer narrowed, each with the proof standing now. Consumes
/// `saved`.
pub fn narrowRestore(self: *Lowering, saved: *std.ArrayList(Narrowing)) void {
    var i: usize = 0;
    while (i < saved.items.len) {
        if (self.narrowed.get(saved.items[i].binding)) |current| {
            const keep = @min(saved.items[i].proofs.len, current.len);
            if (keep == 0) {
                _ = saved.swapRemove(i);
                continue;
            }
            saved.items[i].proofs = current[0..keep];
            i += 1;
        } else _ = saved.swapRemove(i);
    }
    self.narrowSet(saved.items);
    saved.deinit(self.alloc);
}

/// Merge a side branch (`catch` handler, `??` fallback) with the narrowing
/// facts `entry` that held before it: a diverging branch leaves `entry`
/// standing; a branch reaching the merge intersects with `entry`. Consumes
/// `entry`.
pub fn narrowMergeSideBranch(self: *Lowering, entry: *std.ArrayList(Narrowing), diverged: bool) void {
    if (diverged) {
        self.narrowSet(entry.items);
        entry.deinit(self.alloc);
        return;
    }
    var merged: ?std.ArrayList(Narrowing) = entry.*;
    entry.* = .empty;
    joinNarrowEdge(self, &merged, self.narrowSnapshot());
    if (merged) |*m| {
        self.narrowSet(m.items);
        m.deinit(self.alloc);
    }
}

/// Fold one edge arriving at a merge into the facts that hold there: the first
/// edge seeds them, every later edge intersects, and a fact reaches only where
/// every edge's proof of it reaches. Consumes `edge`.
fn joinNarrowEdge(self: *Lowering, merged: *?std.ArrayList(Narrowing), edge: std.ArrayList(Narrowing)) void {
    var incoming = edge;
    if (merged.*) |*m| {
        var i: usize = 0;
        while (i < m.items.len) {
            const fact = &m.items[i];
            const other = proofOf(incoming.items, fact.binding) orelse {
                _ = m.swapRemove(i);
                continue;
            };
            const keep = @min(fact.proofs.len, other.len);
            if (keep == 0) {
                _ = m.swapRemove(i);
                continue;
            }
            const joined = self.alloc.alloc([]const CallArgument, keep) catch unreachable;
            for (0..keep) |k| {
                joined[k] = if (other[k].ptr != fact.proofs[k].ptr)
                    std.mem.concat(self.alloc, CallArgument, &.{ fact.proofs[k], other[k] }) catch unreachable
                else
                    fact.proofs[k];
            }
            fact.proofs = joined;
            i += 1;
        }
        incoming.deinit(self.alloc);
    } else {
        merged.* = incoming;
    }
}

/// Mark every binding in `bindings` as narrowed one optional layer deeper in
/// the current set.
pub fn applyNarrowing(self: *Lowering, bindings: []const BindingId) void {
    if (bindings.len == 0) return;
    const within = self.alloc.dupe(CallArgument, self.argument_path.items) catch unreachable;
    for (bindings) |b| {
        const entry = self.narrowed.getOrPut(b) catch unreachable;
        if (entry.found_existing) {
            var reachable: usize = 0;
            while (reachable < entry.value_ptr.*.len and self.proofReaches(entry.value_ptr.*[reachable])) : (reachable += 1) {}
            const next = self.alloc.alloc([]const CallArgument, reachable + 1) catch unreachable;
            @memcpy(next[0..reachable], entry.value_ptr.*[0..reachable]);
            next[reachable] = within;
            entry.value_ptr.* = next;
        } else {
            const next = self.alloc.alloc([]const CallArgument, 1) catch unreachable;
            next[0] = within;
            entry.value_ptr.* = next;
        }
    }
}

/// Whether a proof made within the arguments `within` holds where lowering
/// stands: never in another argument of one of those calls.
pub fn proofReaches(self: *Lowering, within: []const CallArgument) bool {
    for (within) |proof| for (self.argument_path.items) |here| {
        if (here.call == proof.call and here.index != proof.index) return false;
    };
    return true;
}

/// Open a call for the lowering of its arguments; the caller pops it when the
/// call is lowered.
pub fn openCall(self: *Lowering, call: *const ast.Call) void {
    self.open_calls.append(self.alloc, .{ .id = self.next_call, .call = call }) catch unreachable;
    self.next_call += 1;
}

pub const ArgumentEntry = struct { depth: usize, proofs: std.ArrayList(Narrowing) };

/// Stand in `node` as an argument of each open call that passes it, until
/// `leaveArgument`.
pub fn enterArgument(self: *Lowering, node: *const Node) ArgumentEntry {
    const depth = self.argument_path.items.len;
    for (self.open_calls.items) |open| {
        if (argumentIndex(open, node)) |index|
            self.argument_path.append(self.alloc, .{ .call = open.id, .index = index }) catch unreachable;
    }
    var proofs = std.ArrayList(Narrowing).empty;
    if (self.argument_path.items.len > depth) {
        var it = self.narrowed.iterator();
        while (it.next()) |e| {
            var reachable: usize = 0;
            while (reachable < e.value_ptr.*.len and self.proofReaches(e.value_ptr.*[reachable])) : (reachable += 1) {}
            if (reachable > 0)
                proofs.append(self.alloc, .{ .binding = e.key_ptr.*, .proofs = e.value_ptr.*[0..reachable] }) catch unreachable;
        }
    }
    return .{ .depth = depth, .proofs = proofs };
}

/// A binding proven both where an argument begins and where it ends keeps the
/// proof made before it.
pub fn leaveArgument(self: *Lowering, entry: ArgumentEntry) void {
    var proofs = entry.proofs;
    for (proofs.items) |proof| {
        if (self.narrowed.getPtr(proof.binding)) |cur| {
            if (cur.*.len > proof.proofs.len) {
                const kept = self.alloc.alloc([]const CallArgument, cur.*.len) catch unreachable;
                @memcpy(kept[0..proof.proofs.len], proof.proofs);
                @memcpy(kept[proof.proofs.len..], cur.*[proof.proofs.len..]);
                cur.* = kept;
            } else {
                cur.* = proof.proofs[0..cur.*.len];
            }
        }
    }
    proofs.deinit(self.alloc);
    self.argument_path.shrinkRetainingCapacity(entry.depth);
}

/// Where `node` stands among the call's arguments; the receiver follows the
/// written ones.
fn argumentIndex(open: lower.OpenCall, node: *const Node) ?u32 {
    for (open.call.args, 0..) |arg, i| {
        if (arg == node or (arg.data == .named_arg and arg.data.named_arg.value == node)) return @intCast(i);
    }
    const receiver = open.receiver orelse return null;
    if (node == receiver or (receiver.data == .deref_expr and node == receiver.data.deref_expr.operand)) return @intCast(open.call.args.len);
    return null;
}

/// Peel trivial single-block wrappers: a `match`-arm body is a block whose sole
/// statement is the braced `{ ... }` block, so divergence/void analysis must
/// look one level in. A no-op for the single-level blocks of an `if`/`else` arm.
fn unwrapArmBlock(node: *const Node) *const Node {
    var cur = node;
    while (cur.data == .block and cur.data.block.stmts.len == 1 and cur.data.block.stmts[0].data == .block) {
        cur = cur.data.block.stmts[0];
    }
    return cur;
}

/// Does this `if`/`match` arm statically DIVERGE — transfer control out of the
/// arm rather than yield a value? True when the arm is a block whose last
/// statement is a `return`/`raise`/`break`/`continue`, or when the arm
/// expression itself types `noreturn` (a diverging call like `process.exit()`).
/// A diverging arm never reaches the merge, so it must NOT decide a value-`if`'s
/// result type — the LIVE arm's type does. Letting a diverging arm
/// drag `result_type` down to void/noreturn demotes a live value-`if` into a
/// statement that returns 0, or one that `alloca void`s.
pub fn armStaticallyDiverges(self: *Lowering, node: *const Node) bool {
    const body = unwrapArmBlock(node);
    if (body.data == .block) {
        const stmts = body.data.block.stmts;
        if (stmts.len > 0) {
            switch (stmts[stmts.len - 1].data) {
                .return_expr, .raise_expr, .break_expr, .continue_expr => return true,
                else => {},
            }
        }
    }
    return self.inferExprType(body) == .noreturn;
}

/// An `if`/`match` arm body that yields NO value: a block with no expression
/// tail (`produces_value == false`), an empty block, or a tail that is a
/// no-`else` `if` / statically types `void`. A DIVERGING arm (returns / breaks /
/// raises) is NOT "valueless" — it legitimately never reaches the merge — so
/// callers exclude it via `armStaticallyDiverges` first. Used to reject a
/// value-position `match` with a mix of value and void arms.
pub fn armYieldsVoid(self: *Lowering, node: *const Node) bool {
    const body = unwrapArmBlock(node);
    const tail = if (body.data == .block) blk: {
        // An empty block yields nothing.
        if (body.data.block.stmts.len == 0) return true;
        break :blk body.data.block.stmts[body.data.block.stmts.len - 1];
    } else body;
    // `null` contributes optionality (`?T`) — a real value in a value-`match`,
    // never void.
    if (tail.data == .null_literal) return false;
    // A no-`else` `if` tail yields no value.
    if (tail.data == .if_expr and tail.data.if_expr.else_branch == null and !tail.data.if_expr.is_inline) return true;
    return self.inferExprType(tail) == .void;
}

/// Does this value-`if`/ternary arm CONTRIBUTE a `null` — i.e. its yielded
/// value is the bare `null` literal (`{ null }` / `then null`), so the whole
/// `if` must produce an OPTIONAL (`?T`) with this arm lowered to `none` and the
/// other lowered to `some T`. A `null` tail types `.void` and so
/// never wins `result_type` on its own — this structural check is what forces
/// the optional. Recurses into a nested value-`if` tail so a chained
/// `if a { 1 } else if b { 2 } else { null }` is detected at the outer level.
/// A DIVERGING arm is excluded by the caller (it never reaches the merge).
pub fn armContributesNull(self: *Lowering, node: *const Node) bool {
    const body = unwrapArmBlock(node);
    const tail = if (body.data == .block) blk: {
        if (body.data.block.stmts.len == 0) return false;
        break :blk body.data.block.stmts[body.data.block.stmts.len - 1];
    } else body;
    if (tail.data == .null_literal) return true;
    // Nested value-`if` (chained `else if … else null`): a `null` deeper in the
    // chain still makes the outer expression optional.
    if (tail.data == .if_expr) {
        const nie = tail.data.if_expr;
        if (nie.else_branch) |eb| {
            if (self.armContributesNull(nie.then_branch)) return true;
            if (self.armContributesNull(eb)) return true;
        }
    }
    return false;
}

/// Does any NON-diverging arm of this `match` yield a bare `null` literal —
/// the match analog of `armContributesNull`. When TRUE and no
/// concrete arm decided the payload, the value-`match` must still lift to the
/// contextual optional `?T` (each `null` arm → `none`) rather than collapse to
/// a void statement-match that fabricates a PRESENT `{0,true}` at the `?T`
/// destination. A diverging arm (`return`/`raise`/…) never reaches the merge,
/// so it is excluded (mirrors `inferMatchResultType`).
pub fn matchContributesNull(self: *Lowering, me: *const ast.MatchExpr) bool {
    for (me.arms) |arm| {
        if (self.armStaticallyDiverges(arm.body)) continue;
        if (self.armContributesNull(arm.body)) return true;
    }
    return false;
}

/// Patch an already-created merge block's phi parameter type. Used when a live
/// value-`if`/`match` arm's type could not be inferred statically (a block whose
/// tail reads a block-local) — the arm's ACTUAL lowered value type resolves the
/// merge, so both the block's declared param (printed IR) and the phi
/// instruction must adopt it. The params slice is arena-owned (dup'd on create),
/// so patching in place is safe.
pub fn setMergeParamType(self: *Lowering, block: BlockId, ty: TypeId) void {
    const func = self.builder.module.getFunctionMut(self.builder.cursor.func.?);
    const params = func.blocks.items[block.index()].params;
    if (params.len > 0) {
        const mut: []TypeId = @constCast(params);
        mut[0] = ty;
    }
}

/// An `if`/`match` arm body under the enclosing demand. Only a PURE-failable
/// body's demand travels into the arms — every other position lowers them as
/// statements.
fn lowerArmBody(self: *Lowering, node: *const Node, demand: lower_stmt.TailDemand) void {
    _ = self.lowerDemandedBody(node, if (demand == .error_only) demand else .none);
}

/// The arm a static match selects, lowered as the match: a value position
/// takes the value of its tail.
fn lowerSelectedArm(self: *Lowering, node: *const Node, demand: lower_stmt.TailDemand) Ref {
    if (demand != .value or node.data != .block) return lowerSelectedBranch(self, node, demand);
    return switch (lower_stmt.lowerDemandedBody(self, node, .value)) {
        .value => |v| v,
        .terminated => .none,
        else => if (self.currentBlockHasTerminator()) .none else self.builder.constInt(0, .void),
    };
}

/// One `inline if` / const-folded branch, selected at compile time: the whole
/// construct collapses to it, so it inherits the demand the construct carried.
fn lowerSelectedBranch(self: *Lowering, node: *const Node, demand: lower_stmt.TailDemand) Ref {
    if (!yieldsNothing(demand)) return self.lowerInlineBranch(node);
    lowerArmBody(self, node, demand);
    if (self.currentBlockHasTerminator()) return .none;
    return self.builder.constInt(0, .void);
}

/// Whether an `if`/`match` under `demand` yields nothing: a statement, whose
/// arms are statements, and a PURE-failable body's tail, whose arms each take
/// the demand themselves. No merge is typed for either.
fn yieldsNothing(demand: lower_stmt.TailDemand) bool {
    return demand == .none or demand == .error_only;
}

const LoweredCondition = struct {
    value: Ref,
    test_bit: Ref,
    ty: TypeId,
};

fn lowerCondition(self: *Lowering, node: *const Node, has_binding: bool) LoweredCondition {
    // Branch headers have no enclosing value target.
    const saved_target = self.target_type;
    self.target_type = null;
    defer self.target_type = saved_target;

    const raw_value = self.lowerRead(node);
    const narrowed = self.unwrapNarrowedOptionalRef(raw_value, self.builder.getRefType(raw_value));
    const value = narrowed.ref;
    const ty = narrowed.ty;
    const is_optional = !ty.isBuiltin() and self.module.types.get(ty) == .optional;
    const test_bit = if (is_optional)
        self.builder.emit(.{ .optional_has_value = .{ .operand = value } }, .bool)
    else if (has_binding) blk: {
        if (ty != .unresolved) if (self.diagnostics) |d|
            d.addFmt(.err, node.span, "operand of an optional binding must be an optional, but has type '{s}'", .{self.formatTypeName(ty)});
        break :blk self.builder.constBool(false);
    } else if (self.checkConditionType(ty, node.span))
        value
    else
        self.builder.constBool(false);
    return .{ .value = value, .test_bit = test_bit, .ty = ty };
}

/// What an `if v := cond` / `while v := cond` binding holds for a condition of
/// type `cond_ty`.
fn conditionPayloadType(self: *Lowering, cond_ty: TypeId) TypeId {
    if (cond_ty.isBuiltin()) return cond_ty;
    const info = self.module.types.get(cond_ty);
    return if (info == .optional) info.optional.child else cond_ty;
}

/// The then-branch's type, with the `if` binding (if any) in scope, bound by
/// type only.
pub fn thenBranchType(self: *Lowering, ie: *const ast.IfExpr, cond_ty: TypeId) TypeId {
    const name = ie.binding_name orelse return self.inferExprType(ie.then_branch);
    var scope = Scope.init(self.alloc, self.scope, &self.next_binding_id);
    defer scope.deinit();
    scope.put(name, .{ .ref = Ref.none, .ty = conditionPayloadType(self, cond_ty), .is_alloca = false });
    const saved_scope = self.scope;
    defer self.scope = saved_scope;
    self.scope = &scope;
    return self.inferExprType(ie.then_branch);
}

/// Bind `cond`'s payload as `name` in `scope`, the scope of the branch or loop
/// body the binding guards.
fn bindConditionPayload(self: *Lowering, scope: *Scope, cond: LoweredCondition, name: []const u8) void {
    const inner_ty = conditionPayloadType(self, cond.ty);
    const unwrapped = self.builder.emit(.{ .optional_unwrap = .{ .operand = cond.value } }, inner_ty);
    const slot = self.builder.alloca(inner_ty);
    self.builder.store(slot, unwrapped);
    scope.put(name, .{ .ref = slot, .ty = inner_ty, .is_alloca = true });
}

/// The type the merge `node`, inferred as `inferred`, takes in its context.
/// A merge a cast's destination reaches keeps its inferred type, which the cast
/// converts; any other merge takes its target.
fn contextualArmType(self: *Lowering, node: *const Node, inferred: TypeId) TypeId {
    if (self.cast_reached == node) return inferred;
    const target = self.target_type orelse return inferred;
    // A `null` arm lifted the join to `?T`; the context decides `T`.
    if (!inferred.isBuiltin() and self.module.types.get(inferred) == .optional) {
        const child = self.module.types.get(inferred).optional.child;
        const decided = contextualArmType(self, node, child);
        return if (decided == child) inferred else self.module.types.optionalOf(decided);
    }
    if (self.isIntEx(inferred)) if (self.integerContext(target)) |ty| return ty;
    if (Lowering.isFloat(inferred)) if (self.floatContext(target)) |ty| return ty;
    if (inferred == .string and self.literalShape(target) != .string) return target;
    if (self.module.types.isAnonStruct(inferred) and self.module.types.isAnonStruct(target) and
        self.module.types.get(inferred).@"struct".fields.len == self.module.types.get(target).@"struct".fields.len) return target;
    return inferred;
}

pub fn lowerIfExpr(self: *Lowering, node: *const Node, demand: lower_stmt.TailDemand) Ref {
    const ie = &node.data.if_expr;
    const valueless = yieldsNothing(demand);
    // An `if` used in VALUE position (a value context — `:=`/`=` RHS,
    // call arg, `return`, operand, struct-literal field, array element, index)
    // MUST have an `else` branch. Without one the expression has no value, so
    // reject it here with a located diagnostic BEFORE lowering — downstream
    // would silently pass `0` (const-folded condition path) or `alloca void`
    // in the backend. Value position is signalled by
    // `force_block_value`; a no-`else` `if` used purely as a STATEMENT (incl. an
    // inline `if c then continue;` guard) is lowered with `force_block_value`
    // clear, so this guard never fires for it. A no-`else` `if` that is the
    // implicit valueless tail of a void/failable body is likewise exempt —
    // `lowerBlockValue` does not force value-mode for it (see `isNoElseValuelessIf`).
    if (self.force_block_value and ie.else_branch == null) {
        if (self.diagnostics) |d| {
            d.addFmt(.err, ie.condition.span, "an `if` used as a value must have an `else` branch", .{});
        }
        // Placeholder so the caller has a Ref; the build aborts via hasErrors
        // before this value is ever consumed.
        return self.builder.constInt(0, .void);
    }

    // inline if: evaluate condition at compile time, only lower taken branch
    if (ie.is_comptime and containsCpuHas(ie.condition)) {
        if (self.diagnostics) |d| d.addFmt(.err, ie.condition.span, "'@cpu.has' tests the running CPU: write 'if', not 'inline if' ('@host.cpu' reads the target CPU at compile time)", .{});
        return self.poison(.unresolved);
    }
    if (ie.is_comptime) {
        if (self.evalComptimeCondition(ie.condition)) |is_true| {
            const taken = if (is_true) ie.then_branch else ie.else_branch orelse return self.builder.constInt(0, .void);
            if (self.force_block_value) return self.lowerReachedOperand(node, taken);
            return lowerSelectedBranch(self, taken, demand);
        }
        // Condition couldn't be evaluated — fall through to runtime
    }

    // Check for constant-bool conditions (e.g., @isFlags(T) → false) to avoid dead-code LLVM errors
    if (self.tryConstBoolCondition(ie.condition)) |is_true| {
        if (is_true) {
            // Condition always true: only lower then-branch
            if (!valueless and (ie.is_inline or self.force_block_value) and ie.else_branch != null) {
                return self.lowerReachedOperand(node, ie.then_branch);
            }
            lowerArmBody(self, ie.then_branch, demand);
            if (self.currentBlockHasTerminator()) return .none;
            return self.builder.constInt(0, .void);
        } else {
            // Condition always false: only lower else-branch (if any)
            if (ie.else_branch) |eb| {
                if (!valueless and (ie.is_inline or self.force_block_value)) {
                    return self.lowerReachedOperand(node, eb);
                }
                lowerArmBody(self, eb, demand);
                if (self.currentBlockHasTerminator()) return .none;
            }
            return self.builder.constInt(0, .void);
        }
    }

    const cond_lowered = lowerCondition(self, ie.condition, ie.binding_name != null);
    const cond = cond_lowered.test_bit;
    const has_else = ie.else_branch != null;
    // If-else produces a value when inline OR when in value position
    // (force_block_value) — and never under a demand that yields nothing, which
    // the ternary form's value-mode shape does not override.
    var is_value = (ie.is_inline or self.force_block_value) and has_else and !valueless;

    // Which arms statically DIVERGE (never reach the merge). A diverging arm
    // contributes no value, so it must not decide `result_type` — the LIVE arm's
    // type does. When BOTH diverge the `if` yields nothing (merge unreachable).
    const then_div = is_value and self.armStaticallyDiverges(ie.then_branch);
    const else_div = is_value and has_else and self.armStaticallyDiverges(ie.else_branch.?);

    // Infer the result type from a LIVE (non-diverging) arm — NEVER fall back to
    // a diverging arm (that pulls the type to void/noreturn and collapses the
    // whole value-`if`). A live arm whose type isn't statically
    // inferable (e.g. a block whose tail reads a block-local — `if c { a := 1;
    // a + 6 }`) leaves `result_type == .unresolved` here; it is resolved from the
    // arm's ACTUAL lowered value below and the merge phi patched to match.
    var result_type: TypeId = if (is_value) blk: {
        var t: TypeId = .unresolved;
        if (!then_div) t = thenBranchType(self, ie, cond_lowered.ty);
        if ((t == .void or t == .unresolved or t == .noreturn) and has_else and !else_div) {
            const et = self.inferExprType(ie.else_branch.?);
            if (et != .void and et != .noreturn) t = et;
        } else if (has_else and !else_div and t != .void and t != .unresolved and t != .noreturn) {
            const et = self.inferExprType(ie.else_branch.?);
            if (et != .void and et != .unresolved and et != .noreturn) {
                if (self.meetValueArms(ie.then_branch, t, ie.else_branch.?, et)) |joined| t = joined;
            }
        }
        // Live arm not statically inferable AND not a plain `.unresolved`
        // literal we can pin from context (`null`/bare enum): use the
        // contextually expected type. Genuine `.unresolved` (block-local tail)
        // stays unresolved and is resolved post-lowering. A cast's destination
        // is no context for it.
        if (t == .unresolved and self.cast_reached != node) {
            if (self.target_type) |tt| t = tt;
        }
        t = contextualArmType(self, node, t);

        // Optional lift: a value `if` must produce an OPTIONAL
        // when the arms demand it — otherwise a `null` arm is coerced in a
        // concrete `T` context (a bogus present optional / 0) instead of a
        // proper `none`. Two triggers:
        //   (a) the context expects `?U` and the live arm typed the inner `U`
        //       (or `.unresolved`) — adopt `?U` so `U`→`some U`, `null`→`none`.
        //   (b) one arm structurally yields `null` and the other a concrete
        //       `T` — synthesize `?T`. No annotation needed; the arm→merge
        //       coercion below lifts each side (`void→?T`=none, `T→?T`=some).
        const then_null = !then_div and self.armContributesNull(ie.then_branch);
        const else_null = has_else and !else_div and self.armContributesNull(ie.else_branch.?);
        const t_is_optional = !t.isBuiltin() and t != .unresolved and self.module.types.get(t) == .optional;
        if (self.target_type) |tt| {
            if (!tt.isBuiltin() and self.module.types.get(tt) == .optional) {
                const inner = self.module.types.get(tt).optional.child;
                // Adopt the contextual `?U` when the live arm typed the inner
                // `U`, is unresolved, already IS `?U`, or is `void` because the
                // ONLY value-bearing arm was `null` (both arms `null` under a
                // `?U` target — both become `none`).
                if (t == inner or t == .unresolved or t == tt or
                    (t == .void and (then_null or else_null))) t = tt;
            }
        }
        // Re-check optionality after the contextual lift may have set `t = ?U`.
        const lifted_optional = t_is_optional or (!t.isBuiltin() and t != .unresolved and self.module.types.get(t) == .optional);
        if ((then_null or else_null) and !lifted_optional and
            t != .unresolved and t != .void and t != .noreturn)
        {
            // The non-`null` arm typed a concrete `T`; wrap to `?T`.
            t = self.module.types.optionalOf(t);
        } else if ((then_null and else_null) and !lifted_optional and (t == .void or t == .unresolved)) {
            // BOTH arms are `null` and no optional context pins the payload —
            // the result type is genuinely undeterminable. Reject loudly
            // rather than demote to a void statement-`if` that silently drops
            // the binding (mirrors the no-value diagnostic).
            if (self.diagnostics) |d| {
                d.addFmt(.err, ie.condition.span, "cannot infer the type of this `if` — both arms are `null`; annotate the destination with an optional type (e.g. `: ?T`)", .{});
            }
        }
        break :blk t;
    } else .void;

    // Demote to a statement-`if` only when the arms genuinely yield no value:
    // BOTH arms diverge (merge unreachable), or the live arm(s) are void blocks
    // (`result_type == .void`). An `.unresolved` result is NOT valueless — it is
    // a live arm we simply couldn't type statically (resolved after lowering);
    // demoting it would `alloca void` a real value.
    if (is_value and ((then_div and else_div) or result_type == .void or result_type == .noreturn)) {
        is_value = false;
        result_type = .void;
    }

    const then_bb = self.freshBlock("if.then");
    const else_bb: ?BlockId = if (has_else) self.freshBlock("if.else") else null;
    const merge_params: []const TypeId = if (is_value) &.{result_type} else &.{};
    const merge_bb = self.freshBlockWithParams("if.merge", merge_params);
    const false_foreign = lower_cpu.narrowsToForeignArch(self, ie.condition, false);
    const dead_false: ?BlockId = if (!has_else and false_foreign) self.freshBlock("if.foreign") else null;

    // Conditional branch
    self.builder.condBrCpu(
        cond,
        then_bb,
        &.{},
        else_bb orelse dead_false orelse merge_bb,
        &.{},
        lower_cpu.cpuEdges(ie.condition),
    );
    if (dead_false) |bb| {
        self.builder.switchToBlock(bb);
        self.builder.emitUnreachable();
    }

    // Then branch
    self.builder.switchToBlock(then_bb);
    var then_scope = Scope.init(self.alloc, self.scope, &self.next_binding_id);
    defer then_scope.deinit();
    const outer_scope = self.scope;
    if (ie.binding_name) |bind_name| {
        bindConditionPayload(self, &then_scope, cond_lowered, bind_name);
        self.scope = &then_scope;
    }
    // Flow narrowing: which local bindings this condition proves
    // present in each arm. A binding `if v := opt` already unwraps `v`, so it
    // contributes nothing here.
    var present_true = std.ArrayList(BindingId).empty;
    defer present_true.deinit(self.alloc);
    var present_false = std.ArrayList(BindingId).empty;
    defer present_false.deinit(self.alloc);
    if (ie.binding_name == null) {
        self.collectPresentIfTrue(ie.condition, &present_true);
        self.collectPresentIfFalse(ie.condition, &present_false);
    }

    // Set target_type so null/undef in branches get the right type. A merge type
    // not yet resolved (`.unresolved` — block-local live-arm tail) provides no
    // hint; leave the ambient target so we don't stamp `.unresolved` onto arm
    // literals (it is filled from the live arm's actual type below).
    const saved_target = self.target_type;
    if (is_value and result_type != .void and result_type != .unresolved) self.target_type = result_type;
    var then_diverged = false;
    var else_diverged = false;
    // The facts holding at `merge_bb` are those every edge REACHING it carries:
    // each live arm's exit set, plus the condition-false edge when there is no
    // `else`. A diverging arm reaches no merge and contributes nothing — which
    // is what lets `if x == null { return; }` prove `x` present afterwards.
    var entry_snap = self.narrowSnapshot();
    defer entry_snap.deinit(self.alloc);
    var merged: ?std.ArrayList(Narrowing) = null;
    self.applyNarrowing(present_true.items);
    if (lower_cpu.narrowsToForeignArch(self, ie.condition, true)) {
        self.builder.emitUnreachable();
        then_diverged = true;
    } else if (is_value) {
        var v = if (result_type == .unresolved) self.lowerReachedOperand(node, ie.then_branch) else self.lowerExpr(ie.then_branch);
        // A value-position arm that DIVERGES (its value is `noreturn`, e.g. a
        // trailing `process.exit(...)`) must terminate its block, NOT branch a
        // coerced-noreturn `<badref>` into the merge phi (LLVM verify failure).
        if (!self.currentBlockHasTerminator() and self.builder.getRefType(v) == .noreturn) {
            self.builder.emitUnreachable();
        }
        then_diverged = self.currentBlockHasTerminator();
        if (!then_diverged) {
            const v_ty = self.builder.getRefType(v);
            // A live arm whose type we could NOT infer statically RESOLVES the
            // merge type: adopt its actual value type and patch the phi.
            // Otherwise coerce the value into the already-known merge type.
            if (result_type == .unresolved and v_ty != .void and v_ty != .unresolved) {
                result_type = v_ty;
                self.setMergeParamType(merge_bb, result_type);
                self.target_type = result_type; // hint the (later) else arm
            } else if (v_ty != result_type and v_ty != .void and result_type != .void and result_type != .unresolved) {
                v = self.coerceToType(v, v_ty, result_type);
            }
            self.builder.br(merge_bb, &.{v});
        }
    } else {
        lowerArmBody(self, ie.then_branch, demand);
        then_diverged = self.currentBlockHasTerminator();
        if (!self.currentBlockHasTerminator()) {
            self.builder.br(merge_bb, &.{});
        }
    }
    self.scope = outer_scope;
    if (!then_diverged) joinNarrowEdge(self, &merged, self.narrowSnapshot());
    self.narrowSet(entry_snap.items);

    // Else branch
    if (has_else) {
        self.builder.switchToBlock(else_bb.?);
        self.applyNarrowing(present_false.items);
        if (false_foreign) {
            self.builder.emitUnreachable();
            else_diverged = true;
        } else if (is_value) {
            var v = if (result_type == .unresolved) self.lowerReachedOperand(node, ie.else_branch.?) else self.lowerExpr(ie.else_branch.?);
            // Diverging value-position arm terminates rather than feeding a
            // `<badref>` to the merge phi (see the then-arm note above).
            if (!self.currentBlockHasTerminator() and self.builder.getRefType(v) == .noreturn) {
                self.builder.emitUnreachable();
            }
            else_diverged = self.currentBlockHasTerminator();
            if (!else_diverged) {
                const v_ty = self.builder.getRefType(v);
                // Symmetric to the then-arm: an unresolved merge (then-arm
                // diverged, this live else-arm has a block-local tail) is
                // resolved from this arm's actual value type.
                if (result_type == .unresolved and v_ty != .void and v_ty != .unresolved) {
                    result_type = v_ty;
                    self.setMergeParamType(merge_bb, result_type);
                } else if (v_ty != result_type and v_ty != .void and result_type != .void and result_type != .unresolved) {
                    v = self.coerceToType(v, v_ty, result_type);
                }
                self.builder.br(merge_bb, &.{v});
            }
        } else {
            lowerArmBody(self, ie.else_branch.?, demand);
            else_diverged = self.currentBlockHasTerminator();
            if (!self.currentBlockHasTerminator()) {
                self.builder.br(merge_bb, &.{});
            }
        }
        if (!else_diverged) joinNarrowEdge(self, &merged, self.narrowSnapshot());
    } else if (!false_foreign) {
        self.applyNarrowing(present_false.items);
        joinNarrowEdge(self, &merged, self.narrowSnapshot());
    }
    self.target_type = saved_target;

    if (merged) |*m| {
        self.narrowSet(m.items);
        m.deinit(self.alloc);
    } else {
        self.narrowSet(entry_snap.items);
    }

    if (!enterMerge(self, merge_bb)) return .dead;
    if (is_value) {
        return self.builder.blockParam(merge_bb, 0, result_type);
    }
    return self.builder.constInt(0, .void);
}

/// True when `node` holds a `@cpu.has` through `!`, `and`, `or` and
/// comparisons.
fn containsCpuHas(node: *const Node) bool {
    return switch (node.data) {
        .cpu_has => true,
        .unary_op => |u| containsCpuHas(u.operand),
        .binary_op => |b| containsCpuHas(b.lhs) or containsCpuHas(b.rhs),
        else => false,
    };
}

/// Enter the merge of an `if` or a `match`, whose every path ends at its own
/// terminator. False when no path reaches the merge: the construct is
/// `noreturn`, the merge holds `unreachable`, and the cursor is dead.
fn enterMerge(self: *Lowering, merge_bb: BlockId) bool {
    _ = self.builder.leave();
    self.builder.switchToBlock(merge_bb);
    return !self.currentBlockHasTerminator();
}

/// Try to evaluate an AST condition as a compile-time constant bool.
/// Returns true/false if the condition is known at compile time, null otherwise.
/// `and` and `or` fold by their left operand alone where it decides them.
pub fn tryConstBoolCondition(self: *Lowering, node: *const Node) ?bool {
    if (lower_cpu.staticBranchOutcome(self, node)) |outcome| return outcome;
    switch (node.data) {
        .bool_literal => |bl| return bl.value,
        .unary_op => |u| {
            if (u.op != .not) return null;
            return !(tryConstBoolCondition(self, u.operand) orelse return null);
        },
        .binary_op => |b| {
            if (b.op == .and_op or b.op == .or_op) {
                const lhs = tryConstBoolCondition(self, b.lhs) orelse return null;
                if (lhs == (b.op == .or_op)) return lhs;
                return tryConstBoolCondition(self, b.rhs);
            }
            if (b.op == .is_op) return self.staticIsCondition(b.lhs, b.rhs);
            // Two static type references under `==` / `!=` compare as TypeIds,
            // so `inline if V == T` prunes the dead branch whole.
            if (b.op != .eq and b.op != .neq) return null;
            if (!isStaticTypeRef(self, b.lhs) or !isStaticTypeRef(self, b.rhs)) return null;
            // `isStaticTypeRef` clears a LOCAL shadow but not a runtime GLOBAL
            // of the same spelling as a type, so this resolve is speculative:
            // diagnostics stay quiet, and `.unresolved` on either side means
            // a runtime value, not a type — fall through to normal `if`
            // lowering instead of erroring or folding on two unresolved IDs.
            const mute = Lowering.Mute.enter(self);
            const lhs_ty = self.resolveTypeArg(b.lhs);
            const rhs_ty = self.resolveTypeArg(b.rhs);
            mute.restore();
            if (lhs_ty == .unresolved or rhs_ty == .unresolved) return null;
            const matched = self.module.types.sameType(lhs_ty, rhs_ty);
            return if (b.op == .eq) matched else !matched;
        },
        .call => |c| {
            if (c.callee.data == .identifier) {
                const cname = c.callee.data.identifier.name;
                // A RUNTIME Type argument (`t := @typeOf(av); if @isFlags(t)`)
                // cannot const-fold — bail to the normal runtime lowering
                // (the rt table read). Folding through resolveTypeArg here
                // both emitted a spurious "unresolved type" diagnostic and
                // silently decided the branch.
                if (std.mem.eql(u8, cname, "@isFlags")) {
                    if (c.args.len > 0) {
                        if (!self.isStaticTypeArg(c.args[0])) return null;
                        const ty = self.resolveTypeArg(c.args[0]);
                        if (!ty.isBuiltin()) {
                            const info = self.module.types.get(ty);
                            if (info == .@"enum") return info.@"enum".is_flags;
                        }
                    }
                    return false;
                }
                if (std.mem.eql(u8, cname, "@typeEq") and c.args.len >= 2) {
                    if (!self.isStaticTypeArg(c.args[0]) or !self.isStaticTypeArg(c.args[1])) return null;
                    const a = self.resolveTypeArg(c.args[0]);
                    const b = self.resolveTypeArg(c.args[1]);
                    return self.module.types.sameType(a, b);
                }
            }
        },
        else => {},
    }
    return null;
}

/// The static `is` fold: a compile-time-known subject type against the written
/// target. Null keeps the runtime lowering (a value subject, or a conformance
/// answer still waiting on an undecided impl driver).
pub fn staticIsCondition(self: *Lowering, lhs: *const Node, rhs: *const Node) ?bool {
    if (!isStaticTypeRef(self, lhs)) return null;
    const subject = self.resolveTypeArg(lhs);
    if (subject == .unresolved) {
        // A constructor call that does not form a type is not a value subject.
        if (lhs.data == .call) return false;
        return null;
    }
    return self.staticIsAnswer(subject, rhs);
}

/// Does this node name a type STATICALLY — a spelling, a compiler-formed
/// constructor, or a bound generic parameter, as opposed to a runtime `Type`
/// value? A general call is a runtime value, so only a constructor head admits
/// the call grammar (`@int(4, .unsigned) is unsigned`).
fn isStaticTypeRef(self: *Lowering, node: *const Node) bool {
    switch (node.data) {
        .identifier, .type_expr, .field_access, .parameterized_type_expr, .pointer_type_expr, .many_pointer_type_expr, .slice_type_expr, .optional_type_expr, .array_type_expr => {},
        .call => |cl| return cl.callee.data == .identifier and
            contracts.isTypeConstructor(cl.callee.data.identifier.name),
        else => return false,
    }
    return self.isStaticTypeArg(node);
}

pub fn lowerWhile(self: *Lowering, we: *const ast.WhileExpr) Ref {
    const header_bb = self.freshBlock("while.hdr");

    self.endLoopProofs(&.{ we.condition, we.body });
    // Branch to header
    self.builder.br(header_bb, &.{});

    // Header: evaluate condition
    self.builder.switchToBlock(header_bb);
    const cond = lowerCondition(self, we.condition, we.binding_name != null);
    // The body reads the condition's value, and blocks are emitted in creation
    // order: the body comes after every block the condition creates.
    const body_bb = self.freshBlock("while.body");
    const exit_bb = self.freshBlock("while.exit");
    const exit_foreign = lower_cpu.narrowsToForeignArch(self, we.condition, false);
    const dead_exit: ?BlockId = if (exit_foreign) self.freshBlock("while.foreign") else null;
    self.builder.condBrCpu(cond.test_bit, body_bb, &.{}, dead_exit orelse exit_bb, &.{}, lower_cpu.cpuEdges(we.condition));
    if (dead_exit) |bb| {
        self.builder.switchToBlock(bb);
        self.builder.emitUnreachable();
    }

    // Body
    self.builder.switchToBlock(body_bb);

    // The header value dominates the loop body.
    var body_scope = Scope.init(self.alloc, self.scope, &self.next_binding_id);
    defer body_scope.deinit();
    const outer_scope = self.scope;
    defer self.scope = outer_scope;
    if (we.binding_name) |bind_name| {
        bindConditionPayload(self, &body_scope, cond, bind_name);
        self.scope = &body_scope;
    }

    // Save and set loop targets
    const old_break = self.break_target;
    const old_continue = self.continue_target;
    const old_defer_base = self.loop_defer_base;
    self.break_target = exit_bb;
    self.continue_target = header_bb;
    self.loop_defer_base = self.defer_stack.items.len;
    defer {
        self.break_target = old_break;
        self.continue_target = old_continue;
        self.loop_defer_base = old_defer_base;
    }

    if (lower_cpu.narrowsToForeignArch(self, we.condition, true)) {
        self.builder.emitUnreachable();
    } else self.lowerBlock(we.body);
    if (!self.currentBlockHasTerminator()) {
        self.builder.br(header_bb, &.{});
    }

    // Continue at exit, which only a `break` reaches when the condition's
    // false edge proves a feature of another architecture.
    if (exit_foreign) _ = self.builder.leave();
    self.builder.switchToBlock(exit_bb);
    return self.builder.constInt(0, .void);
}

/// View a `List(T)`-like struct as its backing `items` pointer + element type
/// + live length, so `for x in list` iterates the elements. Two shapes:
///   - `{ items: []T, cap }` — `items` is a `[]T` slice whose own `.ptr`/`.len`
///     ARE the backing pointer and live count.
///   - `{ items: [*]T, len, … }` — a many-pointer `items` paired with a sibling
///     `len` field.
/// Null for anything that isn't such a struct.
pub fn listView(self: *Lowering, value: Ref, ty: TypeId) ?struct { data: Ref, data_ty: TypeId, len: Ref } {
    if (ty.isBuiltin()) return null;
    const info = self.module.types.get(ty);
    if (info != .@"struct") return null;
    const items_id = self.module.types.internString("items");

    // Slice shape: an `items: []T` slice — view via its `.ptr`/`.len`.
    for (info.@"struct".fields, 0..) |f, i| {
        if (f.name == items_id and self.module.types.sliceInfoOf(f.ty) != null) {
            const slice_val = self.builder.emit(.{ .struct_get = .{ .base = value, .field_index = @intCast(i) } }, f.ty);
            const elem = self.module.types.sliceInfoOf(f.ty).?.element;
            const mp_ty = self.module.types.manyPtrTo(elem);
            return .{
                .data = self.builder.emit(.{ .data_ptr = .{ .operand = slice_val } }, mp_ty),
                .data_ty = mp_ty,
                .len = self.emitLengthI64(slice_val, f.ty),
            };
        }
    }

    // Many-pointer shape: `items: [*]T` + a sibling `len` field.
    const len_id = self.module.types.internString("len");
    var items_idx: ?u32 = null;
    var items_ty: TypeId = .unresolved;
    var len_idx: ?u32 = null;
    for (info.@"struct".fields, 0..) |f, i| {
        if (f.name == items_id and !f.ty.isBuiltin() and self.module.types.get(f.ty) == .many_pointer) {
            items_idx = @intCast(i);
            items_ty = f.ty;
        } else if (f.name == len_id) {
            len_idx = @intCast(i);
        }
    }
    if (items_idx == null or len_idx == null) return null;
    return .{
        .data = self.builder.emit(.{ .struct_get = .{ .base = value, .field_index = items_idx.? } }, items_ty),
        .data_ty = items_ty,
        .len = self.builder.emit(.{ .struct_get = .{ .base = value, .field_index = len_idx.? } }, .i64),
    };
}

/// Lowered prep for one position of a multi-iterable `for` header. Every
/// position gets its own i64 cursor slot (ranges start at their `start`,
/// collections at 0); all cursors advance by 1 per iteration, and ONLY the
/// first position's bound terminates the loop (first-iterable-wins).
const IterPrep = struct {
    is_range: bool,
    slot: Ref,
    // Collection-only fields:
    data: Ref = Ref.none,
    data_ty: TypeId = .unresolved,
    elem_ty: TypeId = .unresolved,
    is_array: bool = false,
    storage: ?Ref = null, // address of the array's own storage; null for an array value read from none
    temporary: bool = false,
};

/// Whether `addr` lies in a constant global's own storage.
fn addressesConstant(self: *Lowering, addr: Ref) bool {
    const op = self.builder.getRefOp(addr) orelse return false;
    return switch (op) {
        .global_addr => |gid| self.module.globals.items[gid.index()].is_const,
        .struct_gep => |fa| addressesConstant(self, fa.base),
        .index_gep => |b| addressesConstant(self, b.lhs),
        else => false,
    };
}

/// The address of the storage array `node` names, `value` being its read:
/// where `node[i] = v` writes. Null for a constant, the context, a binding
/// that holds a copy, and a value read from no storage.
fn arrayStorage(self: *Lowering, node: *const Node, value: Ref) ?Ref {
    if (!lower_stmt.elementWriteReachesStorage(self, node)) return null;
    const addr = self.refStorageAddress(value) orelse return null;
    return if (addressesConstant(self, addr)) null else addr;
}

/// A written capture annotation names the ELEMENT type, whatever the capture
/// binds: `*c: View` binds `*View`. It restates the type exactly — an
/// annotation is not a conversion site.
fn checkElementCaptureType(self: *Lowering, cap: ast.ForCapture, elem_ty: TypeId) bool {
    const ta = cap.type_annotation orelse return true;
    const want = self.resolveType(ta);
    if (self.module.types.sameType(want, elem_ty)) return true;
    if (self.externalErrorsExist() or want == .unresolved) return false;
    if (self.diagnostics) |d| {
        d.addFmt(.err, ta.span, "capture '{s}' is annotated '{s}' but the element type is '{s}'", .{
            cap.name, self.formatTypeName(want), self.formatTypeName(elem_ty),
        });
    }
    return false;
}

/// The `<iterable>[<index>]` node one unrolled iteration binds as its element.
fn elementNode(self: *Lowering, iterable: *Node, span: ast.Span, index: i64) ?*Node {
    const idx_node = self.alloc.create(Node) catch return null;
    idx_node.* = .{ .span = span, .data = .{ .int_literal = .{ .value = index } } };
    const elem_node = self.alloc.create(Node) catch return null;
    elem_node.* = .{ .span = span, .data = .{ .index_expr = .{ .object = iterable, .index = idx_node } } };
    return elem_node;
}

/// The `xs[<index>]` node one unrolled pack iteration binds as its element.
fn packElementNode(self: *Lowering, pack_name: []const u8, span: ast.Span, index: i64) ?*Node {
    const id_node = self.alloc.create(Node) catch return null;
    id_node.* = .{ .span = span, .data = .{ .identifier = .{ .name = pack_name } } };
    return elementNode(self, id_node, span, index);
}

/// A range position binds the i64 cursor whatever its bounds are spelled as.
fn checkRangeCaptureType(self: *Lowering, cap: ast.ForCapture) void {
    const ta = cap.type_annotation orelse return;
    const want = self.resolveType(ta);
    if (want == .i64) return;
    if (self.externalErrorsExist() or want == .unresolved) return;
    if (self.diagnostics) |d| {
        d.addFmt(.err, ta.span, "a range cursor is 'i64' — capture '{s}' is annotated '{s}'", .{
            cap.name, self.formatTypeName(want),
        });
    }
}

/// `for c1, c2, ... in it1, it2, ... { }` — parallel iteration. The first
/// iterable's length/bound drives the loop; the others follow by position.
/// Consequences of first-iterable-wins: a non-first range's end is never
/// lowered (its side effects do not run), and a shorter non-first collection
/// is read past its length on mismatch — the first iterable is the
/// authoritative one.
pub fn lowerFor(self: *Lowering, fe: *const ast.ForExpr) Ref {
    if (fe.is_inline) return self.lowerInlineRangeFor(fe);

    // A pack has no runtime value to iterate — point the user
    // at `inline for`.
    for (fe.iterables) |it| {
        if (!it.is_range and it.expr.data == .identifier and self.isPackName(it.expr.data.identifier.name)) {
            return self.diagPackAsValue(it.expr.data.identifier.name, it.expr.span, .runtime_iter);
        }
    }

    var preps = std.ArrayList(IterPrep).empty;
    defer preps.deinit(self.alloc);
    var limit: Ref = Ref.none; // exclusive bound of position 0

    for (fe.iterables, 0..) |it, i| {
        if (it.is_range) {
            // Runtime range bounds use the i64 cursor type.
            const saved_target = self.target_type;
            self.target_type = .i64;
            defer self.target_type = saved_target;

            var start_ref = self.positionI64(self.lowerExpr(it.expr));
            if (it.start_exclusive) start_ref = self.builder.add(start_ref, self.builder.constInt(1, .i64), .i64);
            const slot = self.builder.alloca(.i64);
            self.builder.store(slot, start_ref);
            if (i == 0) {
                // Parser guarantees the first iterable is bounded.
                var end_ref = self.positionI64(self.lowerExpr(it.range_end.?));
                if (it.end_inclusive) end_ref = self.builder.add(end_ref, self.builder.constInt(1, .i64), .i64);
                limit = end_ref;
            }
            preps.append(self.alloc, .{ .is_range = true, .slot = slot }) catch unreachable;
        } else {
            // A guard-narrowed binding iterates its payload.
            const raw_ty = self.inferExprType(it.expr);
            const peeled_ty = self.narrowedType(it.expr, raw_ty);
            const narrowed_child: ?TypeId = if (peeled_ty != raw_ty) peeled_ty else null;
            var data = if (narrowed_child != null) self.lowerNarrowedContainer(it.expr) else self.lowerExpr(it.expr);
            const typeless = self.isTypelessRecovery(data);
            var data_ty = narrowed_child orelse self.inferExprType(it.expr);

            // `*List` / `*[]T` etc. — deref to the collection value. A deref'd
            // array's storage is the pointee, whatever holds the pointer.
            var was_deref = false;
            const ptr_info = if (data_ty.isBuiltin()) null else self.module.types.get(data_ty);
            if (ptr_info != null and ptr_info.? == .pointer) {
                data = self.builder.load(data, ptr_info.?.pointer.pointee);
                data_ty = ptr_info.?.pointer.pointee;
                was_deref = true;
            }

            // A `List(T)`-like struct iterates its `items[0..len]`;
            // arrays/slices use their intrinsic length.
            var len: Ref = Ref.none;
            if (self.listView(data, data_ty)) |lv| {
                data = lv.data;
                data_ty = lv.data_ty;
                len = lv.len;
            } else if (i == 0) {
                len = self.emitLengthI64(data, data_ty);
            }

            const elem_ty = self.getElementType(data_ty);
            if (elem_ty == .unresolved) {
                if (self.diagnostics) |d| if (!typeless) {
                    if (data_ty == .unresolved) {
                        d.addFmt(.err, it.expr.span, "cannot iterate this expression", .{});
                    } else {
                        d.addFmt(.err, it.expr.span, "cannot iterate a value of type '{s}'", .{self.formatTypeName(data_ty)});
                    }
                };
                return self.builder.constInt(0, .void);
            }
            const is_array = !data_ty.isBuiltin() and self.module.types.get(data_ty) == .array;
            const storage = if (!is_array)
                null
            else if (was_deref)
                self.refStorageAddress(data)
            else if (narrowed_child != null)
                self.narrowedContainerPtr(it.expr)
            else
                arrayStorage(self, it.expr, data);
            const slot = self.builder.alloca(.i64);
            self.builder.store(slot, self.builder.constInt(0, .i64));
            if (i == 0) limit = len;
            preps.append(self.alloc, .{
                .is_range = false,
                .slot = slot,
                .data = data,
                .data_ty = data_ty,
                .elem_ty = elem_ty,
                .is_array = is_array,
                .storage = storage,
                .temporary = !lower_expr.elementNamesStorage(self, it.expr),
            }) catch unreachable;
        }
    }

    const header_bb = self.freshBlock("for.hdr");
    const body_bb = self.freshBlock("for.body");
    const inc_bb = self.freshBlock("for.inc");
    const exit_bb = self.freshBlock("for.exit");

    self.endLoopProofs(&.{fe.body});
    self.builder.br(header_bb, &.{});

    // Header: first cursor against the first bound.
    self.builder.switchToBlock(header_bb);
    const cur0 = self.builder.load(preps.items[0].slot, .i64);
    const cmp = self.builder.cmpLt(cur0, limit);
    self.builder.condBr(cmp, body_bb, &.{}, exit_bb, &.{});

    // Body: bind one capture per position (when captures are present).
    self.builder.switchToBlock(body_bb);

    var body_scope = Scope.init(self.alloc, self.scope, &self.next_binding_id);
    const old_scope = self.scope;
    self.scope = &body_scope;

    for (fe.captures, 0..) |cap, i| {
        const prep = preps.items[i];
        const cur = if (i == 0) cur0 else self.builder.load(prep.slot, .i64);
        if (prep.is_range) {
            checkRangeCaptureType(self, cap);
            body_scope.put(cap.name, .{ .ref = cur, .ty = .i64, .is_alloca = false, .origin = .range_index });
            continue;
        }
        _ = checkElementCaptureType(self, cap, prep.elem_ty);
        const bind_ty = if (cap.by_ref) self.module.types.ptrTo(prep.elem_ty) else prep.elem_ty;
        const elem = if (cap.by_ref) blk: {
            // A slice value carries its backing pointer, so GEP on it writes
            // through. An array is a value — GEP needs its storage (alloca)
            // or mutations would hit a copy.
            const base = if (prep.is_array) (prep.storage orelse prep.data) else prep.data;
            break :blk self.builder.emit(.{ .index_gep = .{ .lhs = base, .rhs = cur } }, bind_ty);
        } else blk: {
            // By-value over an array with addressable storage: GEP + load ONE
            // element. `index_get` on the array VALUE spills the whole array
            // to a temp on every iteration — O(N²) bytes copied per loop.
            if (prep.storage) |storage| {
                const elem_ptr = self.builder.emit(.{ .index_gep = .{ .lhs = storage, .rhs = cur } }, self.module.types.ptrTo(prep.elem_ty));
                break :blk self.builder.load(elem_ptr, prep.elem_ty);
            }
            break :blk self.builder.emit(.{ .index_get = .{ .lhs = prep.data, .rhs = cur } }, bind_ty);
        };
        body_scope.put(cap.name, .{ .ref = elem, .ty = bind_ty, .is_alloca = false, .is_ref_capture = cap.by_ref, .origin = .for_element, .temporary = prep.temporary });
    }

    // Save and set loop targets
    const old_break = self.break_target;
    const old_continue = self.continue_target;
    const old_defer_base = self.loop_defer_base;
    self.break_target = exit_bb;
    self.continue_target = inc_bb; // continue → increment, not header
    self.loop_defer_base = self.defer_stack.items.len;

    self.lowerBlock(fe.body);

    self.break_target = old_break;
    self.continue_target = old_continue;
    self.loop_defer_base = old_defer_base;
    self.scope = old_scope;
    body_scope.deinit();

    // Fall through to increment block
    if (!self.currentBlockHasTerminator()) {
        self.builder.br(inc_bb, &.{});
    }

    // Increment block: advance every cursor and jump back to header.
    self.builder.switchToBlock(inc_bb);
    {
        const one = self.builder.constInt(1, .i64);
        for (preps.items) |prep| {
            const cur = self.builder.load(prep.slot, .i64);
            const next = self.builder.add(cur, one, .i64);
            self.builder.store(prep.slot, next);
        }
        self.builder.br(header_bb, &.{});
    }

    // Continue at exit
    self.builder.switchToBlock(exit_bb);
    return self.builder.constInt(0, .void);
}

/// Comptime-unrolled `inline for`. Iterables are comptime ranges, PACKS,
/// comptime `[N]Type` lists, and reflected member lists
/// (`@typeInfo(T).<kind>.fields`), mirroring the runtime multi-iterable
/// contract: position 0 drives the iteration count (a pack's arity, a list's
/// length, a type's member count, or a bounded range's span) and trailing range
/// bounds are ignored. Per iteration the body is lowered once; a range capture
/// binds as an `int_val` comptime constant (so `xs[i]` substitutes the concrete
/// per-position argument), a pack or member capture binds as an AST alias for
/// the synthesized `<iterable>[<i>]` (`Binding.alias_node`), inheriting the
/// element's full semantics — substitution, typing, and the interface-only
/// constraint check — and a type-list capture binds as a type param, legal in
/// type position.
///
///   inline for i in 0..xs.len { xs[i].show(); }      // index form
///   inline for x in xs { x.show(); }                 // element form
///   inline for x, i in xs, 0.. { ... }               // element + index
///   inline for T in TYPES { v : T = ---; }           // type-list form
///   inline for f in @typeInfo(T).struct.fields { }   // member form
pub fn lowerInlineRangeFor(self: *Lowering, fe: *const ast.ForExpr) Ref {
    const IterClass = union(enum) {
        range: i64, // comptime start value
        pack: []const u8, // pack name
        type_list: []const TypeId,
        members: *Node, // the `@typeInfo(T).<kind>.fields` node
    };
    var classes = std.ArrayList(IterClass).empty;
    defer classes.deinit(self.alloc);
    var count: i64 = 0;

    for (fe.iterables, 0..) |it, idx| {
        if (it.is_range) {
            var start = self.evalComptimeInt(it.expr) orelse {
                if (self.diagnostics) |d| d.addFmt(.err, it.expr.span, "inline for: range start is not a compile-time integer", .{});
                return self.builder.constInt(0, .void);
            };
            if (it.start_exclusive) start += 1;
            if (idx == 0) {
                const end_node = it.range_end orelse {
                    if (self.diagnostics) |d| d.addFmt(.err, it.expr.span, "inline for: the first range must be bounded — `inline for i in 0..N {{ }}`", .{});
                    return self.builder.constInt(0, .void);
                };
                var end = self.evalComptimeInt(end_node) orelse {
                    if (self.diagnostics) |d| d.addFmt(.err, end_node.span, "inline for: range end is not a compile-time integer", .{});
                    return self.builder.constInt(0, .void);
                };
                if (it.end_inclusive) end += 1;
                count = end - start;
            }
            classes.append(self.alloc, .{ .range = start }) catch unreachable;
        } else if (it.expr.data == .identifier and self.isPackName(it.expr.data.identifier.name)) {
            const name = it.expr.data.identifier.name;
            const len: i64 = if (self.pack_param_count) |ppc| @intCast(ppc.get(name) orelse 0) else 0;
            if (idx == 0) {
                count = len;
            } else if (len < count) {
                if (self.diagnostics) |d| d.addFmt(.err, it.expr.span, "inline for: pack '{s}' has {} element{s} but the unroll is {} iterations", .{
                    name, len, if (len == 1) @as([]const u8, "") else @as([]const u8, "s"), count,
                });
                return self.builder.constInt(0, .void);
            }
            classes.append(self.alloc, .{ .pack = name }) catch unreachable;
        } else if (self.evalComptimeTypeList(it.expr)) |list| {
            const len: i64 = @intCast(list.len);
            if (idx == 0) {
                count = len;
            } else if (len < count) {
                if (self.diagnostics) |d| d.addFmt(.err, it.expr.span, "inline for: type list has {} element{s} but the unroll is {} iterations", .{
                    len, if (len == 1) @as([]const u8, "") else @as([]const u8, "s"), count,
                });
                return self.builder.constInt(0, .void);
            }
            classes.append(self.alloc, .{ .type_list = list }) catch unreachable;
        } else if (type_bridge.typeInfoFields(it.expr)) |spelled| {
            const list = self.resolveTypeInfoFields(spelled, it.expr.span) orelse return self.builder.constInt(0, .void);
            const len = self.module.types.memberCount(list.owner) orelse 0;
            if (idx == 0) {
                count = len;
            } else if (len < count) {
                if (self.diagnostics) |d| d.addFmt(.err, it.expr.span, "inline for: '{s}' has {} reflected member{s} but the unroll is {} iterations", .{
                    self.formatTypeName(list.owner), len, if (len == 1) @as([]const u8, "") else @as([]const u8, "s"), count,
                });
                return self.builder.constInt(0, .void);
            }
            classes.append(self.alloc, .{ .members = it.expr }) catch unreachable;
        } else {
            if (self.diagnostics) |d| d.addFmt(.err, it.expr.span, "inline for: each iterable must be a comptime range, a pack, a type list, or a reflected member list — `inline for i in 0..N {{ }}` / `inline for x in xs {{ }}` / `inline for T in TYPES {{ }}` / `inline for f in @typeInfo(T).struct.fields {{ }}`", .{});
            return self.builder.constInt(0, .void);
        }
    }

    // Only a range cursor has storage to borrow; every other class is an
    // AST-substituted comptime element.
    for (fe.captures, 0..) |cap, ci| {
        if (!cap.by_ref or ci >= classes.items.len) continue;
        const borrowed: []const u8 = switch (classes.items[ci]) {
            .range => continue,
            .pack => "a pack element",
            .type_list => "a type",
            .members => "a reflected member",
        };
        const sp = cap.span orelse fe.iterables[ci].expr.span;
        if (self.diagnostics) |d| d.addFmt(.err, sp, "{s} cannot be captured by reference", .{borrowed});
        return self.builder.constInt(0, .void);
    }

    for (fe.captures, 0..) |cap, ci| {
        const ta = cap.type_annotation orelse continue;
        switch (classes.items[ci]) {
            .range => checkRangeCaptureType(self, cap),
            .pack => |pack_name| {
                // A pack is heterogeneous: one annotation has to name every
                // unrolled element's type. The first that disagrees answers.
                var e: i64 = 0;
                while (e < count) : (e += 1) {
                    const elem = packElementNode(self, pack_name, fe.iterables[ci].expr.span, e) orelse break;
                    if (!checkElementCaptureType(self, cap, self.inferExprType(elem))) break;
                }
            },
            .type_list => {
                if (self.diagnostics) |d| d.addFmt(.err, ta.span, "a type-list cursor binds a type, not a value — it takes no type annotation", .{});
                return self.builder.constInt(0, .void);
            },
            .members => |list| {
                const elem = elementNode(self, list, fe.iterables[ci].expr.span, 0) orelse continue;
                _ = checkElementCaptureType(self, cap, self.inferExprType(elem));
            },
        }
    }

    // A type-list cursor binds as an ordinary type param for the iteration, so
    // it resolves everywhere a `$T: Type` binding does.
    const saved_type_bindings = self.type_bindings;
    defer self.type_bindings = saved_type_bindings;
    var type_scope: ?std.StringHashMap(TypeId) = null;
    defer if (type_scope) |*m| m.deinit();
    for (classes.items) |c| {
        if (c != .type_list) continue;
        type_scope = if (saved_type_bindings) |tb|
            tb.clone() catch return self.builder.constInt(0, .void)
        else
            std.StringHashMap(TypeId).init(self.alloc);
        break;
    }

    const cursors = self.alloc.alloc(lower.RangeCursor, fe.captures.len) catch return self.builder.constInt(0, .void);
    defer self.alloc.free(cursors);
    const outer_cursor = self.range_cursor;
    defer self.range_cursor = outer_cursor;

    var i: i64 = 0;
    while (i < count) : (i += 1) {
        var body_scope = Scope.init(self.alloc, self.scope, &self.next_binding_id);
        const old_scope = self.scope;
        self.scope = &body_scope;

        for (fe.captures, 0..) |cap, ci| {
            if (cap.name.len == 0) continue;
            switch (classes.items[ci]) {
                .range => |start| {
                    // Bind the cursor both as a runtime value (constInt, for
                    // uses like `print(i)`) and as a range cursor (for
                    // `xs[i]` substitution).
                    const v = start + i;
                    body_scope.put(cap.name, .{ .ref = self.builder.constInt(v, .i64), .ty = .i64, .is_alloca = false, .origin = .range_index });
                    cursors[ci] = .{ .name = cap.name, .value = v, .parent = self.range_cursor };
                    self.range_cursor = &cursors[ci];
                },
                .pack => |pack_name| {
                    const elem_node = packElementNode(self, pack_name, fe.iterables[ci].expr.span, i) orelse break;
                    const elem_ty = self.inferExprType(elem_node);
                    body_scope.put(cap.name, .{ .ref = Ref.none, .ty = elem_ty, .is_alloca = false, .alias_node = elem_node, .origin = .pack_elem_alias });
                },
                .type_list => |list| {
                    type_scope.?.put(cap.name, list[@intCast(i)]) catch {};
                    self.type_bindings = type_scope.?;
                },
                .members => |list| {
                    const elem_node = elementNode(self, list, fe.iterables[ci].expr.span, i) orelse break;
                    const elem_ty = self.inferExprType(elem_node);
                    body_scope.put(cap.name, .{ .ref = Ref.none, .ty = elem_ty, .is_alloca = false, .alias_node = elem_node, .origin = .reflected_member_alias });
                },
            }
        }

        self.lowerBlock(fe.body);
        self.range_cursor = outer_cursor;

        self.scope = old_scope;
        body_scope.deinit();

        if (self.currentBlockHasTerminator()) break;
    }

    return self.builder.constInt(0, .void);
}

/// The value a type-switch category arm binds: the widened reading every tag
/// in the set shares — `signed` an i64, `unsigned` a u64, `float` an f64,
/// `pointer` a `*void`. A category whose members have no common scalar reading
/// binds the subject's own view, so the arm reads it through the reflection
/// builtins.
fn categoryCapture(self: *Lowering, pat: *const Node, subject: Ref, tags: []const u64) struct { ref: Ref, ty: TypeId } {
    const name: []const u8 = switch (pat.data) {
        .identifier => |id| id.name,
        .type_expr => |te| te.name,
        else => "",
    };
    if (std.mem.eql(u8, name, "signed") or std.mem.eql(u8, name, "unsigned")) {
        const word: TypeId = if (std.mem.eql(u8, name, "signed")) .i64 else .u64;
        const args = self.alloc.dupe(Ref, &.{subject}) catch unreachable;
        return .{ .ref = self.builder.callBuiltin(.read_integer, args, word), .ty = word };
    }
    if (std.mem.eql(u8, name, "float")) {
        return .{ .ref = self.widenAnyToF64(subject, tags), .ty = .f64 };
    }
    if (std.mem.eql(u8, name, "pointer")) {
        const void_ptr_ty = self.module.types.ptrTo(.void);
        return .{ .ref = self.builder.emit(.{ .unbox_any = .{ .operand = subject } }, void_ptr_ty), .ty = void_ptr_ty };
    }
    return .{ .ref = subject, .ty = .any };
}

/// Route an arm's category to `target` for the types its lowering-time tag set
/// misses: those registered after this match lowers.
fn appendCategoryCase(self: *Lowering, category_cases: *std.ArrayList(inst_mod.SwitchBranch.CategoryCase), name: []const u8, target: BlockId) void {
    const category = std.meta.stringToEnum(types.TypeCategory, name) orelse return;
    category_cases.append(self.alloc, .{ .category = category, .target = target }) catch unreachable;
}

/// Append the switch case dispatching `value` to `target`, unless an earlier
/// arm already claims that value — the second arm can never run, and one
/// integer carrying two cases is invalid IR.
fn claimCase(
    self: *Lowering,
    claimed: *std.AutoHashMap(u64, ast.Span),
    cases: *std.ArrayList(inst_mod.SwitchBranch.Case),
    value: u64,
    target: BlockId,
    span: ast.Span,
) void {
    if (claimed.get(value)) |first| {
        if (self.diagnostics) |d| {
            const id = d.addFmtId(.err, span, "duplicate match arm: an earlier arm already matches this value", .{});
            d.addNote(id, first, "first matched here");
        }
        return;
    }
    claimed.put(value, span) catch unreachable;
    cases.append(self.alloc, .{
        .value = @bitCast(value),
        .target = target,
        .args = &.{},
    }) catch unreachable;
}

pub fn lowerMatch(self: *Lowering, node: *const Node, demand: lower_stmt.TailDemand) Ref {
    const me = &node.data.match_expr;
    const valueless = yieldsNothing(demand);
    // inline if match: evaluate at compile time, only lower the matching arm
    if (self.isStaticMatch(me)) {
        // The siblings of the selected arm are dropped whole: each kind arm
        // only type-checks for its own kind.
        if (self.selectInlineMatch(me)) |sel| {
            // A value needs an arm for each alternative the subject's bound
            // lists, also where this specialization selects a covered one.
            const refused = !valueless and sel != .refused and refuseUncoveredAlternatives(self, me);
            switch (sel) {
                .body => |arm_body| return lowerSelectedArm(self, arm_body, demand),
                .bound => |arm| {
                    const bindings = arm.enter(self);
                    defer bindings.leave();
                    return lowerSelectedArm(self, arm.body, demand);
                },
                // No arm matched, no `else:`: a statement lowers nothing, as
                // the runtime form skips to its merge, and a value has none.
                .none_matched => {
                    if (valueless) return self.builder.constInt(0, .void);
                    if (!refused) refuseUnmatchedSubject(self, me);
                    return self.poison(.unresolved);
                },
                .refused => return if (valueless) self.builder.constInt(0, .void) else self.poison(.unresolved),
            }
        }
        // Couldn't evaluate — fall through to runtime
    }

    var is_type_match = isTypeCategoryMatch(me);
    const raw_subject = self.lowerRead(me.subject);
    if (raw_subject == .dead) return .dead;
    const narrowed_subject = self.unwrapNarrowedRef(raw_subject, self.inferExprType(me.subject));
    var subject = narrowed_subject.ref;
    var subject_ty = narrowed_subject.ty;
    // A pointer subject (e.g. a `for *x in xs` element capture) matches
    // through the deref (specs §for, by-reference capture): deref to the
    // pointed-to enum so tag/payload extraction works, and to
    // an integer/bool pointee so the value drives the switch directly.
    if (!subject_ty.isBuiltin()) {
        const sinfo = self.module.types.get(subject_ty);
        if (sinfo == .pointer) {
            const pointee = sinfo.pointer.pointee;
            const deref_ok = blk: {
                if (pointee.isBuiltin()) break :blk switch (pointee) {
                    .bool, .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64, .isize, .usize => true,
                    else => false,
                };
                break :blk switch (self.module.types.get(pointee)) {
                    .signed, .unsigned, .@"enum" => true,
                    else => false,
                };
            };
            if (deref_ok) {
                subject = self.builder.load(subject, pointee);
                subject_ty = pointee;
            }
        }
    }
    // TYPE SWITCH: an `any` subject dispatches on its runtime type TAG —
    // `match av { case i64: |v| {…} case Point: |p| {…} case struct: {…}
    // else: {…} }`. Concrete arms (named, builtin, and composite types) may
    // bind the typed value; category arms are tag SETS and bind nothing; arms
    // overlap first-wins with a loud unreachable-arm diagnostic.
    // A PROTOCOL subject type-switches through its {ctx, typeId} prefix
    // view — the scrutinee/captures are exactly the any switch's, over the
    // concrete value the protocol erases.
    if (self.getProtocolInfo(subject_ty) != null) {
        const void_ptr_ty = self.module.types.ptrTo(.void);
        const ctx_ref = self.builder.structGet(subject, 0, void_ptr_ty);
        const tid_ref = self.protocolTypeIdWord(subject);
        subject = self.builder.makeAny(tid_ref, ctx_ref);
        subject_ty = .any;
    }
    // An OPEN SET subject switches on the member its tag names, through the same
    // view `v as any` gives: the member's address inside the slot and the member's
    // own type. From there the arms, the captures, and the first-wins rule are the
    // any switch's. Non-null for a set subject — a set is OPEN, so what its arms
    // may name and what the switch must cover are both decided by membership.
    var set_subject_ty: ?TypeId = null;
    if (self.isOpenSet(subject_ty)) {
        set_subject_ty = subject_ty;
        subject = self.openSetAnyView(subject_ty, subject, me.subject);
        subject_ty = .any;
    }
    // The subject decides the kind: an integer or bool dispatches on its value,
    // a `Type` on the type each arm names.
    if (subject_ty == .bool or self.module.types.isIntegerType(subject_ty)) is_type_match = false;
    if (subject_ty == .type_value) is_type_match = true;
    const is_any_switch = subject_ty == .any;
    if (is_any_switch) is_type_match = true;
    const is_optional_match = blk: {
        if (!subject_ty.isBuiltin()) {
            const info = self.module.types.get(subject_ty);
            break :blk info == .optional;
        }
        break :blk false;
    };
    // An error-set subject (`match e { case .X: ... }`): the value IS its u32
    // member id, and `case .X` matches the subject channel's member `X`.
    const is_error_set_match = blk: {
        if (!subject_ty.isBuiltin()) {
            break :blk self.module.types.get(subject_ty) == .@"error";
        }
        break :blk false;
    };

    // Subject-type gate: a case-style match dispatches on
    // a discriminant — an enum tag, an error tag, an optional's
    // has_value bit, an integer/bool value, or a type id. Any other subject has
    // no valid switch scrutinee, and letting it through hands the backend
    // invalid IR (a raw union scrutinee, `switch ptr`, or
    // `switch double` against integer case constants). Reject up front with a
    // located diagnostic and bail — the arms are never lowered.
    //
    // Type-category matches get NO exemption here: a genuine type match's
    // subject is a Type VALUE — a `@typeOf(...)` result or a
    // `$T` binding — which types `.type_value` and passes the allowlist below
    // on its own. Exempting on `is_type_match` (a property of the PATTERNS,
    // not the subject) let a single `case U:` / `case string:` pattern token
    // over a runtime union/string VALUE re-open the exact invalid-IR hole
    // this gate closes; and a direct `Any` subject dispatched on its unboxed
    // VALUE instead of its type tag — the silently-wrong arm, exit 0. Both
    // diagnose: match on the `@typeOf(...)` result, not the value.
    if (!is_optional_match and !is_error_set_match) {
        const dispatchable = blk: {
            if (subject_ty.isBuiltin()) break :blk switch (subject_ty) {
                .bool, .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64, .isize, .usize, .type_value => true,
                // `any` is the TYPE SWITCH: it dispatches on the value's
                // runtime type tag (word 0 of the view), never on the
                // unboxed payload.
                .any => true,
                else => false,
            };
            break :blk switch (self.module.types.get(subject_ty)) {
                .signed, .unsigned, .@"enum" => true,
                else => false,
            };
        };
        if (!dispatchable) {
            // A union (directly, or through a pointer — the deref
            // above never fires for unions) gets its own wording:
            // the type EXISTS but carries no discriminant to match on. Same
            // family as the arm-level payload-binding rejection,
            // which this subject-level gate subsumes for union subjects.
            const union_ty: ?TypeId = blk: {
                if (subject_ty.isBuiltin()) break :blk null;
                const ti = self.module.types.get(subject_ty);
                if (ti == .@"union") break :blk subject_ty;
                if (ti == .pointer and !ti.pointer.pointee.isBuiltin()) {
                    if (self.module.types.get(ti.pointer.pointee) == .@"union") break :blk ti.pointer.pointee;
                }
                break :blk null;
            };
            if (self.diagnostics) |diags| {
                if (union_ty) |uty| {
                    diags.addFmt(.err, me.subject.span, "cannot match on union '{s}' — it has no discriminant; use an enum with payloads instead", .{self.formatTypeName(uty)});
                } else if (subject_ty == .unresolved) {
                    // The subject's own lowering usually diagnosed already
                    // (undefined identifier, failed lookup, …) — don't stack a
                    // second error on it. If nothing fired, still refuse loudly:
                    // bailing silently here would swallow the failure.
                    if (diags.errorCount() == 0) {
                        diags.addFmt(.err, me.subject.span, "cannot determine the type of this match subject", .{});
                    }
                } else {
                    diags.addFmt(.err, me.subject.span, "cannot match on '{s}' — match subjects must be enums, error sets, optionals, integers, bools, or Type values", .{self.formatTypeName(subject_ty)});
                }
            }
            // Bail with an inert placeholder — compilation aborts on the
            // diagnostic(s) above before any code is emitted.
            return self.builder.constUndef(.i64);
        }
    }

    // Determine if the match produces a value (has non-void arms)
    // For type-category matches (inside anyToString), only produce value when force_block_value
    // For regular enum/optional matches, always produce value if arms are non-void
    // With no merge typed, the ordinary arm-type unification never runs: the
    // arms are not candidates for one result type, they are separate exits.
    var inferred_result: TypeId = if (valueless) .void else self.inferMatchResultType(me);
    // Arms not statically inferable (bare enum literals etc.): only a
    // value-position match (`force_block_value`) needs a concrete result —
    // use the contextually expected type. A statement match with non-value
    // arms is a side-effect (void); don't let a leaked `target_type` turn
    // it into a value match. A cast's destination is no context for it.
    if (inferred_result == .unresolved) {
        const context = if (self.cast_reached != node) self.target_type else null;
        inferred_result = if (self.force_block_value) (context orelse .unresolved) else .void;
    }
    // Optional lift (match analog): a value-position `match` whose
    // only value-bearing arms are `null` — all arms `null`, or `null` + arms
    // that don't decide (diverging / unresolved) — must still produce an
    // OPTIONAL. `inferMatchResultType` only lifts to `?T` when a CONCRETE arm
    // decided the payload (its `has_null → optionalOf(r)` tail); when NO arm
    // decided, it returns `.void`/`.noreturn`/`.unresolved`, so `has_value_merge`
    // is false, the match lowers as a void statement, and the `y : ?T = <void>`
    // assignment fabricates a PRESENT `{0,true}` instead of `none`. Mirror the
    // both-null / null+diverging `if` rule: adopt the contextual optional target
    // so each `null` arm lowers to `none`; with no target to pin the payload,
    // reject loudly rather than silently lower to void.
    if (self.force_block_value and !is_type_match and
        (inferred_result == .void or inferred_result == .noreturn or inferred_result == .unresolved) and
        self.matchContributesNull(me))
    {
        if (self.target_type) |tt| {
            if (!tt.isBuiltin() and self.module.types.get(tt) == .optional) inferred_result = tt;
        }
        if (inferred_result == .void or inferred_result == .noreturn or inferred_result == .unresolved) {
            if (self.diagnostics) |d| {
                d.addFmt(.err, me.subject.span, "cannot infer the type of this `match` — its value arms are all `null`; annotate the destination with an optional type (e.g. `: ?T`)", .{});
            }
        }
    }
    // A value-position `match` (`force_block_value`) whose arms are MIXED —
    // some yield a real value, some yield void (a bare-statement tail or a
    // no-`else` `if`) — cannot build a well-typed merge phi: an unrejected void
    // arm reaches the backend as `alloca void` / `i64 undef`. Reject the offending
    // arm(s) with a located error, mirroring the value-`if`-without-`else`
    // diagnostic. All-void arms = a statement `match` (fine); all-value arms =
    // fine; only the MIX is an error. A diverging arm (`return`/`break`/…) is
    // exempt — it legitimately never reaches the merge. Type-category matches are
    // exempt too (their void arms are intentional skip-to-merge branches).
    if (self.force_block_value and !is_type_match) {
        var any_value = false;
        var any_void = false;
        for (me.arms) |arm| {
            if (self.armStaticallyDiverges(arm.body)) continue;
            if (self.armYieldsVoid(arm.body)) any_void = true else any_value = true;
        }
        if (any_value and any_void) {
            if (self.diagnostics) |diags| {
                for (me.arms) |arm| {
                    if (self.armStaticallyDiverges(arm.body)) continue;
                    if (self.armYieldsVoid(arm.body)) {
                        diags.addFmt(.err, arm.body.span, "this `match` arm is used as a value but yields no value — every arm of a value `match` must produce a value", .{});
                    }
                }
            }
        }
    }
    const is_value = if (valueless) false else if (is_type_match) self.force_block_value else (self.force_block_value or (inferred_result != .void and inferred_result != .unresolved));
    var result_type: TypeId = if (is_value) contextualArmType(self, node, inferred_result) else .void;
    // A fully-diverging match (`result_type == .noreturn` — every arm
    // `return`s / `raise`s / etc.) produces no value, so it builds no
    // merge phi; its arms terminate and the merge block is unreachable.
    const has_value_merge = is_value and result_type != .void and result_type != .noreturn;
    const merge_params: []const TypeId = if (has_value_merge) &.{result_type} else &.{};
    const merge_bb = self.freshBlockWithParams("match.merge", merge_params);

    // Build arm blocks
    var default_bb: ?BlockId = null;
    var arm_blocks = std.ArrayList(BlockId).empty;
    defer arm_blocks.deinit(self.alloc);
    for (me.arms) |_| {
        arm_blocks.append(self.alloc, self.freshBlock("match.arm")) catch unreachable;
    }

    var category_cases = std.ArrayList(inst_mod.SwitchBranch.CategoryCase).empty;
    defer category_cases.deinit(self.alloc);
    if (is_any_switch or is_type_match) {
        for (me.arms) |arm| {
            if (arm.pattern) |pat| {
                if (pat.data == .call) _ = self.resolveTypeArg(pat);
            }
        }
    }

    // Build case list and pre-collect type tags per arm
    var cases = std.ArrayList(inst_mod.SwitchBranch.Case).empty;
    defer cases.deinit(self.alloc);
    var arm_tag_values = std.ArrayList([]const u64).empty;
    defer arm_tag_values.deinit(self.alloc);
    // Type switch: the CONCRETE type an arm names (null for category arms /
    // the default) — the capture phase binds `|v|` as this type.
    var arm_concrete = std.ArrayList(?TypeId).empty;
    defer arm_concrete.deinit(self.alloc);
    for (me.arms) |_| arm_concrete.append(self.alloc, null) catch unreachable;
    // First-wins claim set: a case value belongs to the first arm that names
    // it, keyed to that arm's span. A type-match arm left with no tags is a
    // LOUD unreachable-arm error (the overlap `case int:` / `case i64:` would
    // otherwise resolve silently by order).
    var claimed = std.AutoHashMap(u64, ast.Span).init(self.alloc);
    defer claimed.deinit();
    // An error or qualified arm's verdict; null on every other spelling.
    var arm_verdicts = std.ArrayList(?lower_error.ArmVerdict).empty;
    defer arm_verdicts.deinit(self.alloc);
    for (me.arms) |_| arm_verdicts.append(self.alloc, null) catch unreachable;

    // An arm whose pattern is refused names no value, so the coverage of the
    // arms is not known.
    const pattern_errors_before = if (self.diagnostics) |d| d.errorCount() else 0;
    // The arm naming the enum's `else` member: it is the default arm, and its
    // capture binds the subject word in the backing integer.
    var else_arm: ?usize = null;
    for (me.arms, 0..) |arm, i| {
        if (arm.pattern == null) {
            if (else_arm != null) {
                if (self.diagnostics) |d| d.addFmt(.err, arm.body.span, "two arms catch the rest of '{s}'", .{self.formatTypeName(subject_ty)});
            }
            default_bb = arm_blocks.items[i];
            arm_tag_values.append(self.alloc, &.{}) catch unreachable;
            continue;
        }
        const pat = arm.pattern.?;
        if (elseArmLeaf(self, subject_ty, pat)) |_| {
            if (default_bb != null) {
                if (self.diagnostics) |d| d.addFmt(.err, pat.span, "two arms catch the rest of '{s}'", .{self.formatTypeName(subject_ty)});
            }
            default_bb = arm_blocks.items[i];
            else_arm = i;
            arm_tag_values.append(self.alloc, &.{}) catch unreachable;
            continue;
        }

        if (is_any_switch) {
            // TYPE SWITCH arm: a category keyword names a tag SET; anything
            // else is a type expression — named, builtin, or composite
            // (`case []u8:` / `case *Point:` / `case ?i64:`) — resolved by
            // the same resolver every type position uses, to ONE tag.
            const cat_name: []const u8 = switch (pat.data) {
                .identifier => |id| if (id.is_raw) "" else id.name,
                .type_expr => |te| if (te.is_raw) "" else te.name,
                else => "",
            };
            // Boxing peels to the referent, so the tag of an `any` or of an
            // interface handle names a concrete type and never an interface:
            // the arm could only ever be dead.
            if (std.mem.eql(u8, cat_name, "interface")) {
                if (self.diagnostics) |d|
                    d.addFmt(.err, pat.span, "'case interface:' needs a 'Type' subject — this subject's tag names the referent's concrete type, so the arm can never run", .{});
                arm_tag_values.append(self.alloc, &.{}) catch unreachable;
                continue;
            }
            const raw_tags: []const u64 = blk_rt: {
                if (cat_name.len > 0 and Lowering.isRuntimeCategoryName(cat_name)) {
                    appendCategoryCase(self, &category_cases, cat_name, arm_blocks.items[i]);
                    break :blk_rt self.resolveTypeCategoryTags(cat_name);
                }
                switch (pat.data) {
                    .identifier, .type_expr, .pointer_type_expr, .many_pointer_type_expr, .slice_type_expr, .optional_type_expr, .array_type_expr, .parameterized_type_expr, .call => {},
                    else => {
                        if (self.diagnostics) |d|
                            d.addFmt(.err, pat.span, "a type switch arm names a type or a category — value patterns don't apply to an `any` subject", .{});
                        break :blk_rt &.{};
                    },
                }
                const ty = self.resolveTypeArg(pat);
                if (ty == .unresolved) break :blk_rt &.{}; // resolveTypeArg diagnosed
                if (set_subject_ty) |sst| {
                    // Membership decides what a set value can be, so an arm
                    // naming anything else names nothing this subject reaches.
                    if (self.isOpenSet(ty)) {
                        if (self.refuseOpenSetArm(sst, ty, pat.span)) break :blk_rt &.{};
                    }
                    if (!self.openSetDeclaresMembership(ty, self.openSetOf(sst).?.decl)) {
                        if (self.refuseOpenSetNonMemberTarget(sst, ty, pat.span)) break :blk_rt &.{};
                    }
                } else if (self.isOpenSet(ty)) {
                    // A box holds the member a set carries, so no `any` ever
                    // reaches an arm naming the set itself.
                    if (self.refuseSetFromAny(ty, pat.span)) break :blk_rt &.{};
                }
                arm_concrete.items[i] = ty;
                const one = self.alloc.alloc(u64, 1) catch break :blk_rt &.{};
                one[0] = ty.index();
                break :blk_rt one;
            };
            // First-wins: an earlier arm's claim removes the tag here; an
            // arm whose every tag is already claimed can never run.
            var eff = std.ArrayList(u64).empty;
            for (raw_tags) |raw| {
                const t = self.module.types.canonicalType(TypeId.fromIndex(@intCast(raw))).index();
                if (claimed.contains(t)) continue;
                claimed.put(t, pat.span) catch unreachable;
                eff.append(self.alloc, t) catch unreachable;
            }
            if (raw_tags.len > 0 and eff.items.len == 0) {
                if (self.diagnostics) |d|
                    d.addFmt(.err, pat.span, "this arm is unreachable — earlier arms already claim every type it names (the narrower arm must come BEFORE the category that contains it)", .{});
            }
            arm_tag_values.append(self.alloc, eff.items) catch unreachable;
            for (eff.items) |tag| {
                cases.append(self.alloc, .{
                    .value = @intCast(tag),
                    .target = arm_blocks.items[i],
                    .args = &.{},
                }) catch unreachable;
            }
            continue;
        }

        if (is_type_match) {
            // Type-category match: resolve category name to tag values
            const name: []const u8, const name_is_raw = switch (pat.data) {
                .identifier => |id| .{ id.name, id.is_raw },
                .type_expr => |te| .{ te.name, te.is_raw },
                else => .{ "", false },
            };
            // Single-hop visibility + ambiguity gate: a SPECIFIC 2-flat-hop
            // type name in a type-match arm (`case COnly:`) is not bare-visible
            // (consistent with annotations / 0763); ≥2 direct flat same-name
            // authors are ambiguous (loud diagnostic, 0755/0767). A category
            // keyword (`int`, `struct`, …) is not a type author anywhere → the
            // gate is a no-op (`.proceed`) and `resolveTypeCategoryTags` expands
            // it. A source-keyed specific TYPE author — including the querying
            // source's OWN author over a same-name flat import (own-wins, 0754) —
            // matches on ITS TypeId, NOT whichever same-name author a global
            // `findByName` (inside `resolveTypeCategoryTags`) would pick.
            const raw_tv: []const u64 = blk_tv: {
                // A pattern that cannot name a type is a value pattern —
                // refuse pointedly (mirrors the any switch), never a
                // silently dead arm.
                switch (pat.data) {
                    .identifier, .type_expr, .field_access, .pointer_type_expr, .many_pointer_type_expr, .slice_type_expr, .optional_type_expr, .array_type_expr, .parameterized_type_expr, .call => {},
                    else => {
                        if (self.diagnostics) |d|
                            d.addFmt(.err, pat.span, "a type-category match arm names a type or a category — value patterns don't apply to a 'Type' subject", .{});
                        arm_tag_values.append(self.alloc, &.{}) catch unreachable;
                        continue;
                    },
                }
                if (name.len > 0) {
                    switch (self.headTypeGate(name, name_is_raw, pat.span)) {
                        .ambiguous, .not_visible, .not_a_type => {
                            arm_tag_values.append(self.alloc, &.{}) catch unreachable;
                            continue;
                        },
                        .resolved => |tid| {
                            const tv = self.alloc.alloc(u64, 1) catch unreachable;
                            tv[0] = tid.index();
                            break :blk_tv tv;
                        },
                        // Category keywords are not type authors anywhere,
                        // so the gate proceeds for them; a category may
                        // legitimately resolve to an EMPTY set (no such
                        // types registered), which must not fall through
                        // to the type resolver's unknown-name error.
                        .proceed => {
                            if (!name_is_raw and Lowering.isRuntimeCategoryName(name)) {
                                appendCategoryCase(self, &category_cases, name, arm_blocks.items[i]);
                                break :blk_tv self.resolveTypeCategoryTags(name);
                            }
                        },
                    }
                }
                // A specific type — builtin (`case i64:`), user-named, or
                // a composite type expression — through the full resolver,
                // which diagnoses unknown names. findByName's user-type map
                // alone yields zero tags for a builtin, and so a dead arm.
                const ty = self.resolveTypeArg(pat);
                if (ty == .unresolved) break :blk_tv &.{}; // resolveTypeArg diagnosed
                const tv = self.alloc.alloc(u64, 1) catch unreachable;
                tv[0] = ty.index();
                break :blk_tv tv;
            };
            // First-wins, mirroring the any-subject type switch: a tag
            // belongs to the first arm that names it. Categories overlap
            // (`int` contains `i64`),
            // and a duplicate switch case is invalid IR — before the
            // claim set, an overlap was an LLVM verifier crash.
            var eff_tv = std.ArrayList(u64).empty;
            for (raw_tv) |raw| {
                const t = self.module.types.canonicalType(TypeId.fromIndex(@intCast(raw))).index();
                if (claimed.contains(t)) continue;
                claimed.put(t, pat.span) catch unreachable;
                eff_tv.append(self.alloc, t) catch unreachable;
            }
            if (raw_tv.len > 0 and eff_tv.items.len == 0) {
                if (self.diagnostics) |d|
                    d.addFmt(.err, pat.span, "this arm is unreachable — earlier arms already claim every type it names (the narrower arm must come BEFORE the category that contains it)", .{});
            }
            arm_tag_values.append(self.alloc, eff_tv.items) catch unreachable;
            for (eff_tv.items) |tag| {
                cases.append(self.alloc, .{
                    .value = @intCast(tag),
                    .target = arm_blocks.items[i],
                    .args = &.{},
                }) catch unreachable;
            }
        } else if (pat.data == .field_access) {
            // The one qualified-arm verdict, ahead of the optional split so
            // every value subject reaches it: a dotted arm resolves or refuses
            // here, never by its leaf or by its arm index.
            arm_tag_values.append(self.alloc, &.{}) catch unreachable;
            const verdict = lower_error.qualifyMatchArm(self, subject_ty, pat);
            arm_verdicts.items[i] = verdict;
            switch (verdict) {
                .ok => |ok| claimCase(self, &claimed, &cases, ok.case_value, arm_blocks.items[i], pat.span),
                else => lower_error.refuseQualifiedArm(self, verdict, subject_ty, pat),
            }
        } else if (is_error_set_match) {
            // A shorthand arm names a member of the channel in hand, which
            // composes sets: two of them spelled alike leave the arm no member
            // to dispatch on.
            arm_tag_values.append(self.alloc, &.{}) catch unreachable;
            const leaf = lower_error.shorthandArmName(pat) orelse "";
            const member: u32 = switch (self.module.types.errorSetMember(subject_ty, leaf)) {
                .one => |m| m,
                // An open channel has no static member set, so a shorthand arm
                // there takes the anonymous owner's member — what the raise
                // side interns for that spelling.
                .none => blk: {
                    if (!self.channelIsOpen(subject_ty)) {
                        lower_error.emitMemberNotInChannel(self, subject_ty, "", leaf, pat.span);
                        continue;
                    }
                    break :blk self.anonymousErrorMember(leaf);
                },
                .ambiguous => {
                    arm_verdicts.items[i] = .{ .ambiguous = subject_ty };
                    lower_error.emitAmbiguousMember(self, subject_ty, leaf, pat.span);
                    continue;
                },
            };
            claimCase(self, &claimed, &cases, member, arm_blocks.items[i], pat.span);
        } else if (is_optional_match) {
            // Optional match: .some → 1 (has_value=true), .none → 0
            arm_tag_values.append(self.alloc, &.{}) catch unreachable;
            const pat_name = switch (pat.data) {
                .enum_literal => |el| el.name,
                .identifier => |id| id.name,
                else => {
                    if (self.diagnostics) |diags| {
                        diags.addFmt(.err, pat.span, "this match arm does not name a value of type '{s}'", .{self.formatTypeName(subject_ty)});
                    }
                    continue;
                },
            };
            const case_val: u64 = if (std.mem.eql(u8, pat_name, "some")) 1 else if (std.mem.eql(u8, pat_name, "none")) 0 else {
                if (self.diagnostics) |diags| {
                    diags.addFmt(.err, pat.span, "no variant '{s}' on type '{s}'", .{ pat_name, self.formatTypeName(subject_ty) });
                }
                continue;
            };
            claimCase(self, &claimed, &cases, case_val, arm_blocks.items[i], pat.span);
        } else {
            // Enum/value match: resolve variant name to actual tag value
            arm_tag_values.append(self.alloc, &.{}) catch unreachable;
            // A pattern that names no value of the subject registers no case.
            const resolved: union(enum) { value: u64, no_variant, unnamed } = blk: {
                const pat_name = switch (pat.data) {
                    .enum_literal => |el| el.name,
                    .identifier => |id| id.name,
                    .int_literal => |il| break :blk .{ .value = @as(u64, @intCast(il.value)) },
                    .char_literal => |cl| break :blk .{ .value = @as(u64, @intCast(cl.value)) },
                    .bool_literal => |bl| break :blk .{ .value = @as(u64, if (bl.value) 1 else 0) },
                    else => break :blk .unnamed,
                };
                // Look up variant value in the subject's type
                if (!subject_ty.isBuiltin()) {
                    const ty_info = self.module.types.get(subject_ty);
                    if (ty_info == .@"enum") {
                        for (ty_info.@"enum".variants, 0..) |f, vi| {
                            const vname = self.module.types.strings.get(f.name);
                            if (std.mem.eql(u8, vname, pat_name)) {
                                if (ty_info.@"enum".values) |vals| {
                                    if (vi < vals.len) break :blk .{ .value = @as(u64, @bitCast(vals[vi])) };
                                }
                                break :blk .{ .value = @as(u64, @intCast(vi)) };
                            }
                        }
                        if (self.diagnostics) |diags| {
                            const ty_name = self.formatTypeName(subject_ty);
                            diags.addFmt(.err, pat.span, "no variant '{s}' on type '{s}'", .{ pat_name, ty_name });
                        }
                        break :blk .no_variant;
                    }
                }
                break :blk .unnamed;
            };
            switch (resolved) {
                .value => |cv| claimCase(self, &claimed, &cases, cv, arm_blocks.items[i], pat.span),
                .no_variant => {},
                .unnamed => {
                    if (self.diagnostics) |diags| {
                        diags.addFmt(.err, pat.span, "this match arm does not name a value of type '{s}'", .{self.formatTypeName(subject_ty)});
                    }
                },
            }
        }
    }

    const patterns_refused = if (self.diagnostics) |d| d.errorCount() > pattern_errors_before else false;

    // A set is OPEN: a member declared anywhere in the program — or in a module
    // this one has not seen — carries a tag no arm here names, so the arms are
    // never the whole of it and the switch must say what it does with the rest.
    if (set_subject_ty) |sst| {
        if (default_bb == null) {
            if (self.diagnostics) |d| {
                const id = d.addFmtId(.err, me.subject.span, "a switch over '{s}' needs an 'else:' arm: the set is open, so a member beyond these arms may reach it", .{self.formatTypeName(sst)});
                d.addHelpFmt(id, me.subject.span, null, "name the members this code handles and let 'else:' answer for the rest — a set's members are declared anywhere in the program", .{});
                self.noteOpenSetInstantiation(d, id);
            }
        }
    }

    // Every value of the backing integer is a value of an else-member enum, so
    // the arms are never the whole of it without the else arm or `else:`.
    if (default_bb == null and !subject_ty.isBuiltin()) {
        const info = self.module.types.get(subject_ty);
        if (info == .@"enum") if (info.@"enum".else_member) |m| {
            if (self.diagnostics) |d| d.addFmt(.err, me.subject.span, "a match over '{s}' needs a '.{s}' arm or an 'else:' arm: every {s} is a value of it", .{ self.formatTypeName(subject_ty), self.module.types.getString(m), self.formatTypeName(info.@"enum".tag_type) });
        };
    }

    // If no default arm, create an unreachable default
    if (default_bb == null) {
        default_bb = self.freshBlock("match.unr");
    }

    // Switch on the subject. For a type match the subject IS the type-id word
    // (`.type_value` / an integer handle — the subject gate above rejects
    // anything else, incl. `.any`: a boxed Any's unboxed VALUE is not its type
    // tag, so dispatching on it selects the silently-wrong arm; `@typeOf(a)`
    // is the correct spelling and yields `.type_value` directly).
    const tag = if (is_any_switch)
        // The type switch dispatches on the view's typeId word (field 1,
        // the {data, typeId} layout) — exactly what `@typeOf(av)` reads —
        // never on the payload.
        self.builder.structGet(subject, 1, .type_value)
    else if (is_type_match) subject else if (is_optional_match) self.builder.emit(.{ .optional_has_value = .{ .operand = subject } }, .bool) else if (is_error_set_match) subject else blk: {
        // Determine actual tag type from union info (e.g. u32 for SDL_Event)
        const tag_ty: TypeId = tt: {
            if (!subject_ty.isBuiltin()) {
                const ty_info = self.module.types.get(subject_ty);
                if (ty_info == .@"enum" and ty_info.@"enum".hasPayload()) break :tt ty_info.@"enum".tag_type;
            }
            break :tt .i32;
        };
        break :blk self.builder.enumTag(subject, tag_ty);
    };
    self.builder.categorySwitchBr(tag, cases.items, category_cases.items, default_bb.?);

    // Arms are alternatives, not a sequence: each starts from the facts holding
    // at the `match`, and only the arms that reach `merge_bb` say what holds
    // there.
    var entry_snap = self.narrowSnapshot();
    defer entry_snap.deinit(self.alloc);
    var merged: ?std.ArrayList(Narrowing) = null;
    for (me.arms, 0..) |arm, i| {
        self.builder.switchToBlock(arm_blocks.items[i]);
        self.narrowSet(entry_snap.items);

        // A patterned arm no switch case targets is unreachable. Lowering it
        // emits invalid IR — a runtime cast with no matching type, a payload
        // read in a block with no predecessor.
        if (arm.pattern != null) {
            const bb = arm_blocks.items[i];
            var targeted = default_bb.? == bb;
            if (!targeted) {
                for (cases.items) |c| {
                    if (c.target == bb) {
                        targeted = true;
                        break;
                    }
                }
            }
            if (!targeted) {
                self.builder.emitUnreachable();
                continue;
            }
        }

        var arm_scope = Scope.init(self.alloc, self.scope, &self.next_binding_id);
        const old_scope = self.scope;
        self.scope = &arm_scope;

        if (arm.capture) |capture_name| {
            if (else_arm == i) {
                const backing = self.enumBackingType(subject_ty).?;
                const word = self.builder.emit(.{ .bitcast = .{ .operand = subject, .from = subject_ty, .to = backing } }, backing);
                arm_scope.put(capture_name, .{ .ref = word, .ty = backing, .is_alloca = false, .origin = .match_payload });
            } else if (arm_verdicts.items[i]) |verdict| {
                // The skip above drops every refusal, so a stored verdict here
                // is `ok`.
                const ok = verdict.ok;
                const leaf = arm.pattern.?.data.field_access.field;
                if (ok.payload == .void) {
                    if (self.diagnostics) |diags| {
                        diags.addFmt(.err, arm.pattern.?.span, "'{s}' carries no payload to bind", .{leaf});
                    }
                    arm_scope.put(capture_name, .{ .ref = self.builder.constUndef(.i64), .ty = .i64, .is_alloca = false, .origin = .match_payload });
                } else {
                    const payload = self.builder.emit(.{ .enum_payload = .{
                        .base = subject,
                        .field_index = ok.field_index,
                    } }, ok.payload);
                    arm_scope.put(capture_name, .{ .ref = payload, .ty = ok.payload, .is_alloca = false, .origin = .match_payload });
                }
            } else if (is_any_switch) {
                // A concrete arm binds the typed value — exactly what
                // `v := (av as? T)?!` produces, with the tag pre-proven by the
                // switch (no panic path). A category arm binds the reading
                // its whole tag set shares.
                if (arm_concrete.items[i]) |cty| {
                    const bound = self.builder.emit(.{ .unbox_any = .{ .operand = subject } }, cty);
                    arm_scope.put(capture_name, .{ .ref = bound, .ty = cty, .is_alloca = false, .origin = .match_payload });
                } else if (arm.pattern) |cat_pat| {
                    const bound = categoryCapture(self, cat_pat, subject, arm_tag_values.items[i]);
                    arm_scope.put(capture_name, .{ .ref = bound.ref, .ty = bound.ty, .is_alloca = false, .origin = .match_payload });
                } else {
                    if (self.diagnostics) |diags| {
                        diags.addFmt(.err, me.subject.span, "an `else:` arm cannot bind — the subject keeps its `any` type there", .{});
                    }
                    const undef = self.builder.constUndef(.i64);
                    arm_scope.put(capture_name, .{ .ref = undef, .ty = .i64, .is_alloca = false, .origin = .match_payload });
                }
            } else if (is_optional_match) {
                // For optional match, unwrap the optional value
                const opt_info = self.module.types.get(subject_ty);
                const child_ty = if (opt_info == .optional) opt_info.optional.child else .i64;
                const unwrapped = self.builder.emit(.{ .optional_unwrap = .{ .operand = subject } }, child_ty);
                arm_scope.put(capture_name, .{ .ref = unwrapped, .ty = child_ty, .is_alloca = false, .origin = .match_payload });
            } else if (is_error_set_match) {
                // An arm binds the payload the member it names declares, read
                // out of the channel value.
                const pat_name = lower_error.shorthandArmName(arm.pattern) orelse "";
                const bind_span = if (arm.pattern) |arm_pat| arm_pat.span else me.subject.span;
                const member = lower_error.errorArmMember(self, subject_ty, arm.pattern);
                const payload_ty = if (member) |m| self.module.types.memberPayload(m) else TypeId.void;
                if (member == null) {
                    if (self.diagnostics) |diags| {
                        diags.addFmt(.err, bind_span, "error set '{s}' has no member '{s}'", .{ self.formatTypeName(subject_ty), pat_name });
                    }
                    arm_scope.put(capture_name, .{ .ref = self.builder.constUndef(.i64), .ty = .i64, .is_alloca = false, .origin = .match_payload });
                } else if (payload_ty == .void) {
                    if (self.diagnostics) |diags| {
                        diags.addFmt(.err, bind_span, "'{s}' carries no payload to bind", .{pat_name});
                    }
                    arm_scope.put(capture_name, .{ .ref = self.builder.constUndef(.i64), .ty = .i64, .is_alloca = false, .origin = .match_payload });
                } else {
                    const payload = self.builder.emit(.{ .enum_payload = .{
                        .base = subject,
                        .field_index = member.?,
                    } }, payload_ty);
                    arm_scope.put(capture_name, .{ .ref = payload, .ty = payload_ty, .is_alloca = false, .origin = .match_payload });
                }
            } else {
                // Resolve actual variant index and payload type from the subject's type
                var variant_idx: u32 = @intCast(i);
                var payload_ty: TypeId = .unresolved;
                const pat_name: []const u8 = if (arm.pattern) |arm_pat| switch (arm_pat.data) {
                    .enum_literal => |el| el.name,
                    .identifier => |id| id.name,
                    else => "",
                } else "";
                if (!subject_ty.isBuiltin()) {
                    const ty_info = self.module.types.get(subject_ty);
                    if (ty_info == .@"enum") {
                        for (ty_info.@"enum".variants, 0..) |f, vi| {
                            const vname = self.module.types.strings.get(f.name);
                            if (std.mem.eql(u8, vname, pat_name)) {
                                variant_idx = @intCast(vi);
                                payload_ty = f.payload;
                                break;
                            }
                        }
                    }
                }
                if (payload_ty == .void) {
                    if (self.diagnostics) |diags| {
                        const bind_span = if (arm.pattern) |arm_pat| arm_pat.span else me.subject.span;
                        diags.addFmt(.err, bind_span, "'{s}' carries no payload to bind", .{pat_name});
                    }
                    payload_ty = .unresolved;
                }
                if (payload_ty == .unresolved) {
                    // Non-bindable subject: only a variant with a payload can
                    // supply a case payload binding `|v|`. Reject everything
                    // else — an unknown variant, integer/bool subjects — with
                    // a diagnostic instead of letting the binding's type leak
                    // out as .unresolved and panic at LLVM emission.
                    // Union subjects (with or without a binding) never reach
                    // the arms: the subject-type gate above rejects the whole
                    // match up front.
                    const bind_span = if (arm.pattern) |arm_pat| arm_pat.span else me.subject.span;
                    const is_enum_subject = !subject_ty.isBuiltin() and self.module.types.get(subject_ty) == .@"enum";
                    if (self.diagnostics) |diags| {
                        if (is_enum_subject) {
                            // A void or unknown variant on an enum is already
                            // diagnosed above or by the case-value pass;
                            // don't stack a second diagnostic.
                        } else {
                            const ty_name = self.formatTypeName(subject_ty);
                            diags.addFmt(.err, bind_span, "this case pattern cannot bind a payload from subject type '{s}' — only a variant with a payload is bindable", .{ty_name});
                        }
                    }
                    // Bind the capture to an inert undef so the arm body
                    // lowers without cascading "undefined identifier" errors —
                    // compilation aborts on the diagnostic(s) above before any
                    // code is emitted.
                    const undef = self.builder.constUndef(.i64);
                    arm_scope.put(capture_name, .{ .ref = undef, .ty = .i64, .is_alloca = false, .origin = .match_payload });
                } else {
                    const payload = self.builder.emit(.{ .enum_payload = .{
                        .base = subject,
                        .field_index = variant_idx,
                    } }, payload_ty);
                    arm_scope.put(capture_name, .{ .ref = payload, .ty = payload_ty, .is_alloca = false, .origin = .match_payload });
                }
            }
        }

        // Set match arm context for runtime type dispatch
        const saved_match_tags = self.current_match_tags;
        if (is_type_match) {
            self.current_match_tags = arm_tag_values.items[i];
        }

        if (has_value_merge) {
            // Lower the arm body against the merge's result type so literals
            // (and negated literals) in the arm pick the right width — the
            // phi operands must all match `result_type`.
            const saved_arm_target = self.target_type;
            self.target_type = if (result_type == .unresolved) null else result_type;
            const maybe_v = self.lowerBlockValue(arm.body);
            self.target_type = saved_arm_target;
            self.current_match_tags = saved_match_tags;
            self.scope = old_scope;
            arm_scope.deinit();
            // Only materialize a value + branch to the merge when the arm
            // body did NOT diverge. A diverging arm (e.g. `return x`) has
            // already terminated its block; emitting the fallback const
            // here would land AFTER the terminator .
            if (!self.currentBlockHasTerminator()) {
                // An arm whose tail is a void call yields no value, as an arm
                // without a tail does.
                const arm_v: ?Ref = if (maybe_v) |mv| (if (self.builder.getRefType(mv) == .void) null else mv) else null;
                var v = arm_v orelse if (!result_type.isBuiltin() or self.module.types.sliceInfoOf(result_type) != null)
                    self.builder.constUndef(result_type)
                else
                    self.builder.constInt(0, result_type);
                const v_ty = self.builder.getRefType(v);
                // An arm whose type could not be inferred statically (a tail
                // reading a block-local) resolves the merge with its value.
                if (result_type == .unresolved and v_ty != .void and v_ty != .unresolved and v_ty != .noreturn) {
                    result_type = v_ty;
                    self.setMergeParamType(merge_bb, result_type);
                }
                v = self.coerceToType(v, v_ty, result_type);
                const coerced_ty = self.builder.getRefType(v);
                if (coerced_ty != result_type and !self.conversionAvailable(coerced_ty, result_type, .implicit)) {
                    if (self.diagnostics) |diags| {
                        if (diags.errorCount() == 0) {
                            diags.addFmt(.err, arm.body.span, "match arms have incompatible types: '{s}' vs '{s}'", .{
                                self.formatTypeName(result_type),
                                self.formatTypeName(coerced_ty),
                            });
                        }
                    }
                    v = self.builder.constUndef(result_type);
                }
                self.builder.br(merge_bb, &.{v});
                joinNarrowEdge(self, &merged, self.narrowSnapshot());
            }
        } else {
            lowerArmBody(self, arm.body, demand);
            self.current_match_tags = saved_match_tags;
            self.scope = old_scope;
            arm_scope.deinit();
            if (!self.currentBlockHasTerminator()) {
                self.builder.br(merge_bb, &.{});
                joinNarrowEdge(self, &merged, self.narrowSnapshot());
            }
        }
    }

    // Emit default block if no explicit else arm
    if (default_bb != null) {
        var found_default = else_arm != null;
        for (me.arms) |arm| {
            if (arm.pattern == null) {
                found_default = true;
                break;
            }
        }
        if (!found_default) {
            self.builder.switchToBlock(default_bb.?);
            // Only a bool or an optional whose two values the arms name, an
            // enum whose variants they cover, or a closed error channel whose
            // members they cover, leaves the default unreachable; any other
            // subject can hold a value no arm names, which reaches the merge
            // carrying the facts that hold at the `match`.
            const is_exhaustive = blk: {
                if (is_type_match) break :blk false;
                if (subject_ty == .bool or is_optional_match) break :blk claimed.contains(0) and claimed.contains(1);
                if (subject_ty.isBuiltin()) break :blk false;
                const ty_info = self.module.types.get(subject_ty);
                if (ty_info == .@"enum") break :blk cases.items.len >= ty_info.@"enum".variants.len;
                if (is_error_set_match) break :blk lower_error.armsCoverChannel(self, subject_ty, &claimed);
                break :blk false;
            };
            if (is_exhaustive) {
                self.builder.emitUnreachable();
            } else if (is_value and result_type != .void and !patterns_refused and !restDiagnosed(self, subject_ty, set_subject_ty)) {
                rejectValuelessRest(self, me, subject_ty, &claimed, is_type_match, is_optional_match, is_error_set_match);
                self.builder.emitUnreachable();
            } else {
                if (has_value_merge) {
                    self.builder.br(merge_bb, &.{self.builder.constUndef(result_type)});
                } else {
                    self.builder.br(merge_bb, &.{});
                }
                self.narrowSet(entry_snap.items);
                joinNarrowEdge(self, &merged, self.narrowSnapshot());
            }
        }
    }

    if (merged) |*m| {
        self.narrowSet(m.items);
        m.deinit(self.alloc);
    } else {
        self.narrowSet(entry_snap.items);
    }

    if (!enterMerge(self, merge_bb)) return .dead;
    if (has_value_merge) {
        return self.builder.blockParam(merge_bb, 0, result_type);
    }
    return self.builder.constInt(0, .void);
}

pub fn lowerBreak(self: *Lowering, span: ast.Span) void {
    if (self.break_target) |target| {
        // Leaving the loop body's scope: run the defers registered since the
        // loop began (LIFO) before the jump — same as the fall-through exit.
        self.emitLoopExitDefers();
        self.builder.br(target, &.{});
    } else if (self.diagnostics) |d| {
        d.addFmt(.err, span, "`break` outside a loop", .{});
    }
}

pub fn lowerContinue(self: *Lowering, span: ast.Span) void {
    if (self.continue_target) |target| {
        self.emitLoopExitDefers();
        self.builder.br(target, &.{});
    } else if (self.diagnostics) |d| {
        d.addFmt(.err, span, "`continue` outside a loop", .{});
    }
}

// ── Block plumbing ──────────────────────────────────────────────

pub fn freshBlock(self: *Lowering, prefix: []const u8) BlockId {
    return self.freshBlockWithParams(prefix, &.{});
}

pub fn freshBlockWithParams(self: *Lowering, prefix: []const u8, params: []const TypeId) BlockId {
    var buf: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "{s}.{d}", .{ prefix, self.block_counter }) catch prefix;
    self.block_counter += 1;
    const name_id = self.module.types.internString(name);
    return self.builder.appendBlock(name_id, params);
}

pub fn currentBlockHasTerminator(self: *Lowering) bool {
    const func = self.builder.module.getFunctionMut(self.builder.cursor.func.?);
    const block_idx = self.builder.cursor.block orelse return true;
    const block = &func.blocks.items[block_idx.index()];
    if (block.insts.items.len > 0) {
        const last_op = block.insts.items[block.insts.items.len - 1].op;
        return switch (last_op) {
            .ret, .ret_void, .br, .cond_br, .switch_br, .@"unreachable" => true,
            else => false,
        };
    }
    return false;
}

/// The FALLTHROUGH half of the body exit: control reached the end of a body
/// with no exit of its own, so this one closes the block. Every call site is a
/// function-body end.
pub fn ensureTerminator(self: *Lowering, ret_ty: TypeId) void {
    if (self.currentBlockHasTerminator()) return;
    self.emitBodyExit(null, ret_ty, .fallthrough);
}

/// Whether a match with no `else:` arm was already refused for its subject: an
/// open set, or an enum with an else member.
fn restDiagnosed(self: *Lowering, subject_ty: TypeId, set_subject_ty: ?TypeId) bool {
    if (set_subject_ty != null) return true;
    if (subject_ty.isBuiltin()) return false;
    const info = self.module.types.get(subject_ty);
    return info == .@"enum" and info.@"enum".else_member != null;
}

/// Refuse a value `match` whose subject can hold a value that no arm names:
/// that path reaches the merge with no value. The values no arm names are
/// listed when the subject's values are a closed set.
fn rejectValuelessRest(
    self: *Lowering,
    me: *const ast.MatchExpr,
    subject_ty: TypeId,
    claimed: *const std.AutoHashMap(u64, ast.Span),
    is_type_match: bool,
    is_optional_match: bool,
    is_error_set_match: bool,
) void {
    const d = self.diagnostics orelse return;
    var missing = std.ArrayList(u8).empty;
    defer missing.deinit(self.alloc);
    if (!is_type_match) {
        if (subject_ty == .bool or is_optional_match) {
            const names: [2][]const u8 = if (is_optional_match) .{ ".none", ".some" } else .{ "false", "true" };
            for (names, 0..) |name, value| {
                if (claimed.contains(value)) continue;
                if (missing.items.len > 0) missing.appendSlice(self.alloc, ", ") catch unreachable;
                missing.appendSlice(self.alloc, name) catch unreachable;
            }
        } else if (is_error_set_match) {
            if (lower_error.uncoveredChannelMembers(self, subject_ty, claimed)) |list| {
                defer self.alloc.free(list);
                missing.appendSlice(self.alloc, list) catch unreachable;
            }
        } else if (!subject_ty.isBuiltin() and self.module.types.get(subject_ty) == .@"enum") {
            const e = self.module.types.get(subject_ty).@"enum";
            for (e.variants, 0..) |v, vi| {
                const value: u64 = if (e.values) |vals| (if (vi < vals.len) @bitCast(vals[vi]) else vi) else vi;
                if (claimed.contains(value)) continue;
                if (missing.items.len > 0) missing.appendSlice(self.alloc, ", ") catch unreachable;
                missing.append(self.alloc, '.') catch unreachable;
                missing.appendSlice(self.alloc, self.module.types.strings.get(v.name)) catch unreachable;
            }
        }
    }
    const ty_name = self.formatTypeName(subject_ty);
    if (missing.items.len > 0) {
        const id = d.addFmtId(.err, me.subject.span, "this `match` must give a value, but no arm covers {s} of '{s}'", .{ missing.items, ty_name });
        d.addHelpFmt(id, null, null, "add an arm for each value that is not covered, or add an 'else:' arm", .{});
    } else {
        const id = d.addFmtId(.err, me.subject.span, "this `match` must give a value, but its arms do not cover each value of '{s}'", .{ty_name});
        d.addHelpFmt(id, null, null, "add an 'else:' arm", .{});
    }
}

/// Refuse a static `match` that must give a value when an alternative that the
/// bound on its subject lists has no arm. True when it refused.
fn refuseUncoveredAlternatives(self: *Lowering, me: *const ast.MatchExpr) bool {
    const missing = lower_comptime.uncoveredReturnAlternatives(self, me) orelse return false;
    defer self.alloc.free(missing);
    if (missing.len == 0) return false;
    const d = self.diagnostics orelse return true;
    const id = d.addFmtId(.err, me.subject.span, "non-exhaustive match on '{s}'", .{lower_comptime.subjectName(me).?});
    for (missing) |alt| {
        var spelling = std.Io.Writer.Allocating.init(self.alloc);
        defer spelling.deinit();
        print.printNode(alt, &spelling.writer) catch @panic("out of memory");
        d.addNoteFmt(id, alt.span, "missing alternative: {s}", .{spelling.written()});
    }
    d.addHelpFmt(id, null, null, "add an arm for each missing alternative, or add an 'else:' arm", .{});
    return true;
}

/// Refuse a static `match` that must give a value when no arm selects for the
/// type its subject is bound to.
fn refuseUnmatchedSubject(self: *Lowering, me: *const ast.MatchExpr) void {
    const d = self.diagnostics orelse return;
    const name = lower_comptime.subjectName(me).?;
    const id = d.addFmtId(.err, me.subject.span, "non-exhaustive match on '{s}'", .{name});
    d.addNoteFmt(id, null, "missing alternative: {s}", .{self.formatTypeName(self.type_bindings.?.get(name).?)});
    d.addHelpFmt(id, null, null, "add an arm for each missing alternative, or add an 'else:' arm", .{});
}

/// The else member an arm names — `.rest` or `E.rest` over an else-member
/// enum subject — or null.
fn elseArmLeaf(self: *Lowering, subject_ty: TypeId, pat: *const Node) ?[]const u8 {
    const leaf: []const u8 = switch (pat.data) {
        .enum_literal => |el| el.name,
        .field_access => |fa| if (lower_error.armPrefixType(self, fa.object) == subject_ty) fa.field else return null,
        else => return null,
    };
    return if (self.isElseMember(subject_ty, leaf)) leaf else null;
}
