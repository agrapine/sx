//! `x as T` and `x as? T`.
//!
//! `as` converts statically: it never panics, never reads an `any`, and never
//! calls `Into`. `as?` asks an erased value (`any`, an interface value, an
//! `@OpenSet` value) at run time and answers `?T`; `(x as? T)?!` is the same
//! query, and a miss stops the program through `castPanic`.

const std = @import("std");
const ast = @import("../../ast.zig");
const Node = ast.Node;
const types = @import("../types.zig");
const inst_mod = @import("../inst.zig");
const program_index_mod = @import("../program_index.zig");
const lower = @import("../lower.zig");
const lower_coerce = @import("coerce.zig");
const lower_open_set = @import("open_set.zig");
const Lowering = lower.Lowering;
const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const BlockId = inst_mod.BlockId;

/// What a checked cast answers: the optional itself, or its payload with a
/// miss that panics (`(x as? T)?!`).
pub const Mode = enum { query, assert };

pub fn lowerCast(self: *Lowering, c: *const ast.CastExpr, node: *const Node) Ref {
    if (c.is_checked) return lowerChecked(self, c, node, .query);
    return lowerStatic(self, c, node);
}

fn isOptional(self: *Lowering, ty: TypeId) bool {
    return !ty.isBuiltin() and self.module.types.get(ty) == .optional;
}

fn fail(self: *Lowering, span: ast.Span, comptime fmt: []const u8, args: anytype) Ref {
    if (self.diagnostics) |d| d.addFmt(.err, span, fmt, args);
    return self.typelessRecovery();
}

/// The written target, or null when it names no type, also under an optional
/// (already diagnosed).
fn target(self: *Lowering, c: *const ast.CastExpr) ?TypeId {
    const t = self.resolveTypeArg(c.type_expr);
    var leaf = t;
    while (isOptional(self, leaf)) leaf = self.module.types.get(leaf).optional.child;
    return if (leaf == .unresolved) null else t;
}

// ── as? ───────────────────────────────────────────────────────────────────

pub fn lowerChecked(self: *Lowering, c: *const ast.CastExpr, node: *const Node, mode: Mode) Ref {
    const recv_ty = self.inferExprType(c.operand);
    if (recv_ty == .unresolved) {
        // The operand's own lowering reports what it names.
        _ = self.lowerExpr(c.operand);
        return self.typelessRecovery();
    }
    if (isOptional(self, recv_ty))
        return fail(self, node.span, "'as?' asks an erased value, and this one is optional ('{s}') — unwrap it first", .{self.formatTypeName(recv_ty)});
    if (recv_ty == .any) return checkedFromAny(self, c, node, mode);
    if (self.getProtocolInfo(recv_ty) != null) return checkedFromInterface(self, c, recv_ty, node, mode);
    if (self.isOpenSet(recv_ty)) return checkedFromOpenSet(self, c, recv_ty, node, mode);
    return fail(self, node.span, "'as?' asks an erased value ('any', an interface value or an open set value), and '{s}' is not one — convert it with 'as'", .{self.formatTypeName(recv_ty)});
}

fn checkedFromAny(self: *Lowering, c: *const ast.CastExpr, node: *const Node, mode: Mode) Ref {
    if (self.refuseProtocolAssertTargetOnAny(c.type_expr, node.span)) return self.typelessRecovery();
    const t = target(self, c) orelse return self.typelessRecovery();
    if (self.isOpenSet(t) and self.refuseSetFromAny(t, node.span)) return self.typelessRecovery();
    const saved = self.target_type;
    self.target_type = .any;
    const av = self.lowerExpr(c.operand);
    self.target_type = saved;
    return anyQuery(self, av, t, mode, node);
}

fn checkedFromInterface(self: *Lowering, c: *const ast.CastExpr, recv_ty: TypeId, node: *const Node, mode: Mode) Ref {
    const t = target(self, c) orelse return self.typelessRecovery();
    const tt = &self.module.types;
    if (self.isOpenSet(t))
        return fail(self, node.span, "an interface value never holds an open set value — '{s}' is an open set, so ask for one of its members", .{self.formatTypeName(t)});
    if (!t.isBuiltin() and tt.get(t) == .pointer) {
        const pointee = tt.get(t).pointer.pointee;
        if (pointee == .void or pointee == .any or pointee == .unresolved or self.getProtocolInfo(pointee) != null)
            return fail(self, c.type_expr.span, "'as? *T' borrows the concrete value an interface value holds, and '{s}' is not a concrete type — the raw ctx is 'as *void'", .{self.formatTypeName(pointee)});
        return pointerQuery(self, self.lowerExpr(c.operand), t, pointee, mode, node);
    }
    if (self.getProtocolInfo(t) != null) return reeraseQuery(self, self.lowerExpr(c.operand), t, mode, node);
    switch (self.coercionResolver().classifyXX(recv_ty, t)) {
        .protocol_to_raw, .protocol_to_any, .no_op => return fail(self, node.span, "the conversion of an interface value to '{s}' cannot fail — write 'as'", .{self.formatTypeName(t)}),
        else => {},
    }
    const xx_node = self.synthNode(.{ .unary_op = .{ .op = .xx, .operand = c.operand } }, c.operand.span, c.operand.source_file);
    const saved = self.target_type;
    self.target_type = .any;
    const av = self.lowerExpr(xx_node);
    self.target_type = saved;
    return anyQuery(self, av, t, mode, node);
}

fn checkedFromOpenSet(self: *Lowering, c: *const ast.CastExpr, recv_ty: TypeId, node: *const Node, mode: Mode) Ref {
    // A bare target name is asked of THIS file: a member's name two modules
    // declare must reach the one this file selects.
    const bare_target: ?[]const u8 = switch (c.type_expr.data) {
        .identifier => |id| id.name,
        .type_expr => |te| if (te.protocol_constraints.len == 0) te.name else null,
        else => null,
    };
    var t = TypeId.unresolved;
    if (bare_target) |nm| {
        switch (self.bareTypeVerdict(nm, self.current_source_file)) {
            .ty => |ty| t = ty,
            .ambiguous => {
                if (self.diagnostics) |d| {
                    const id = d.addFmtId(.err, c.type_expr.span, "'{s}' is declared by more than one module here", .{nm});
                    d.addHelpFmt(id, c.type_expr.span, null, "name the one this asks about through the module that declares it ('pkg.{s}')", .{nm});
                }
                return self.typelessRecovery();
            },
            .not_visible => {
                if (self.diagnostics) |d| {
                    const id = d.addFmtId(.err, c.type_expr.span, "'{s}' is declared, but not where this module can see it", .{nm});
                    d.addHelpFmt(id, c.type_expr.span, null, "import the module that declares it, or name it through one ('pkg.{s}')", .{nm});
                }
                return self.typelessRecovery();
            },
            .none => {},
        }
    }
    if (t == .unresolved) t = target(self, c) orelse return self.typelessRecovery();
    if (t == .any)
        return fail(self, node.span, "an open set value converts to 'any' without a check — write 'as any'", .{});
    if (self.isOpenSet(t))
        return fail(self, node.span, "'as?' asks an open set value for one of its members, and '{s}' is an open set", .{self.formatTypeName(t)});
    const set_decl = self.openSetOf(recv_ty).?.decl;
    if (!self.openSetDeclaresMembership(t, set_decl)) {
        _ = self.refuseOpenSetNonMemberTarget(recv_ty, t, node.span);
        return self.typelessRecovery();
    }
    const value = self.lowerExpr(c.operand);
    const slot = lower_open_set.slotAddress(self, recv_ty, value, c.operand);
    const matches = lower_open_set.carriesMember(self, recv_ty, t, slot);
    const check = branch(self, matches, mode, t, .{ .set_slot = .{ .set_ty = recv_ty, .slot = slot } }, node);
    return answer(self, check, lower_open_set.readMember(self, recv_ty, t, slot));
}

/// The `Type` an `any` view carries.
fn anyTypeWord(self: *Lowering, av: Ref) Ref {
    return self.builder.emit(.{ .struct_get = .{ .base = av, .field_index = 1 } }, .type_value);
}

/// The `any` view `av` asked for `t`: the boxed tag against `t`, a typed load
/// on a match.
fn anyQuery(self: *Lowering, av: Ref, t: TypeId, mode: Mode, node: *const Node) Ref {
    const eq_args = self.alloc.dupe(Ref, &.{ anyTypeWord(self, av), self.builder.constType(t) }) catch unreachable;
    const matches = self.builder.callBuiltin(.rt_type_eq, eq_args, .bool);
    const check = branch(self, matches, mode, t, .{ .any_view = av }, node);
    return answer(self, check, self.builder.emit(.{ .unbox_any = .{ .operand = av } }, t));
}

/// The interface value `handle` asked for `*T`: its ctx typed as `*T` when the
/// value holds a `T`, so the concrete value is borrowed in place.
fn pointerQuery(self: *Lowering, handle: Ref, ptr_ty: TypeId, pointee: TypeId, mode: Mode, node: *const Node) Ref {
    const got = self.protocolTypeIdWord(handle);
    const matches = self.builder.emit(.{ .cmp_eq = .{ .lhs = got, .rhs = self.builder.constType(pointee) } }, .bool);
    const check = branch(self, matches, mode, ptr_ty, .{ .handle = handle }, node);
    const void_ptr_ty = self.module.types.ptrTo(.void);
    const ctx = self.builder.emit(.{ .struct_get = .{ .base = handle, .field_index = 0 } }, void_ptr_ty);
    return answer(self, check, self.builder.emit(.{ .bitcast = .{ .operand = ctx, .from = void_ptr_ty, .to = ptr_ty } }, ptr_ty));
}

/// The interface value `handle` asked for the interface `q`: the row of `q`'s
/// conformance table for the type the value holds. A present row is the
/// dispatch word of the new handle; ctx and typeId ride across unchanged.
fn reeraseQuery(self: *Lowering, handle: Ref, q: TypeId, mode: Mode, node: *const Node) Ref {
    const void_ptr = self.module.types.ptrTo(.void);
    const table = self.conformanceTable(q) orelse return self.typelessRecovery();
    const tid = self.protocolTypeIdWord(handle);
    const vt = self.builder.emit(.{ .conformance_lookup = .{
        .contract = q,
        .tag = tid,
        .table = table,
        .row = .vtable,
    } }, void_ptr);
    const present = self.builder.emit(.{ .cmp_ne = .{ .lhs = vt, .rhs = self.builder.constNull(void_ptr) } }, .bool);
    const check = branch(self, present, mode, q, .{ .handle = handle }, node);
    const ctx = self.builder.emit(.{ .struct_get = .{ .base = handle, .field_index = 0 } }, void_ptr);
    var fields = [3]Ref{ ctx, tid, vt };
    return answer(self, check, self.builder.structInit(&fields, q));
}

/// Where a miss reads the type the asked value holds.
const Held = union(enum) {
    any_view: Ref,
    handle: Ref,
    set_slot: struct { set_ty: TypeId, slot: Ref },
};

fn heldType(self: *Lowering, held: Held) Ref {
    return switch (held) {
        .any_view => |av| anyTypeWord(self, av),
        .handle => |h| self.protocolTypeIdWord(h),
        .set_slot => |s| lower_open_set.memberTypeId(self, s.set_ty, s.slot),
    };
}

/// A query split on whether the value holds the target; the hit block is the
/// current one.
const Check = struct { mode: Mode, t: TypeId, miss_bb: BlockId };

/// Splits on `matches`. Under `.assert` the miss block stops the program
/// through `castPanic`, so a hit is the payload itself and never passes through
/// `?T`: a null pointer or an empty slice is a hit, not an absent answer.
fn branch(self: *Lowering, matches: Ref, mode: Mode, t: TypeId, held: Held, node: *const Node) Check {
    const hit_bb = self.freshBlock("cast.hit");
    const miss_bb = self.freshBlock("cast.miss");
    self.builder.condBr(matches, hit_bb, &.{}, miss_bb, &.{});
    if (mode == .assert) {
        self.builder.switchToBlock(miss_bb);
        emitCastPanic(self, t, heldType(self, held), node);
    }
    self.builder.switchToBlock(hit_bb);
    return .{ .mode = mode, .t = t, .miss_bb = miss_bb };
}

/// What the query answers from `value`, read in the hit block: `value` under
/// `.assert`, else the `?T` that holds it on a hit and is null on a miss.
fn answer(self: *Lowering, check: Check, value: Ref) Ref {
    if (check.mode == .assert) return value;
    const result_ty = self.module.types.optionalOf(check.t);
    const merge_bb = self.freshBlockWithParams("cast.merge", &.{result_ty});
    self.builder.br(merge_bb, &.{self.builder.optionalWrap(value, result_ty)});
    self.builder.switchToBlock(check.miss_bb);
    self.builder.br(merge_bb, &.{self.builder.constNull(result_ty)});
    self.builder.switchToBlock(merge_bb);
    return self.builder.blockParam(merge_bb, 0, result_ty);
}

fn emitCastPanic(self: *Lowering, t: TypeId, actual: Ref, node: *const Node) void {
    if (self.runtimeBinding("castPanic")) |fid| {
        if (self.sourceSiteType() != null) {
            const wants_ctx = self.module.functions.items[fid.index()].has_implicit_ctx;
            if (!wants_ctx or self.current_ctx_ref != Ref.none) {
                const site = self.lowerCallerSite(node);
                var args = std.ArrayList(Ref).empty;
                if (wants_ctx) args.append(self.alloc, self.current_ctx_ref) catch unreachable;
                args.appendSlice(self.alloc, &.{ self.builder.constType(t), actual, site }) catch unreachable;
                _ = self.builder.emit(.{ .call = .{ .callee = fid, .args = args.items } }, self.module.getFunction(fid).ret);
                _ = self.builder.emit(.{ .@"unreachable" = {} }, .void);
                return;
            }
        }
    }
    const callee = self.synthNode(.{ .identifier = .{ .name = "@panic" } }, node.span, node.source_file);
    const msg = self.synthNode(.{ .string_literal = .{ .raw = "type assertion failed" } }, node.span, node.source_file);
    const args = self.alloc.dupe(*Node, &.{msg}) catch unreachable;
    _ = self.lowerCall(&.{ .callee = callee, .args = args });
    _ = self.builder.emit(.{ .@"unreachable" = {} }, .void);
}

// ── as ────────────────────────────────────────────────────────────────────

fn lowerStatic(self: *Lowering, c: *const ast.CastExpr, node: *const Node) Ref {
    const recv_ty = self.inferExprType(c.operand);
    const dst = target(self, c) orelse return self.typelessRecovery();
    if (isOptional(self, recv_ty)) {
        if (isOptional(self, dst)) {
            if (self.coercionResolver().classify(recv_ty, dst) == .optional_wrap)
                return self.coerceExplicit(self.lowerExpr(c.operand), recv_ty, dst);
            return optionalToOptional(self, c, recv_ty, dst, node);
        }
        if (dst != .any)
            return fail(self, node.span, "this value is optional ('{s}') — convert it to an optional ('as ?{s}') or unwrap it first", .{ self.formatTypeName(recv_ty), self.formatTypeName(dst) });
    }
    if (refuseErased(self, recv_ty, dst, node, .plain)) return self.typelessRecovery();
    if (isErased(self, recv_ty) and isOptional(self, dst)) {
        const to = payloadTarget(self, recv_ty, dst);
        const value = if (self.module.types.sameType(to, recv_ty)) self.lowerExpr(c.operand) else convert(self, c, recv_ty, to, node);
        return wrapTo(self, value, to, dst);
    }
    warnRedundant(self, c, recv_ty, dst, node);
    return convert(self, c, recv_ty, dst, node);
}

/// `x as dst` once the refusals passed: the operand lowered and converted.
fn convert(self: *Lowering, c: *const ast.CastExpr, recv_ty: TypeId, dst: TypeId, node: *const Node) Ref {
    if (recv_ty == .any) {
        const av = self.lowerExpr(c.operand);
        return if (dst == .any) av else anyView(self, av, dst);
    }
    // An interface target over a concrete (or pointer) receiver builds the
    // handle that borrows that receiver's storage.
    if (self.getProtocolInfo(recv_ty) == null and self.getProtocolInfo(dst) != null)
        return self.lowerInterfaceErasure(c, dst, node.span);
    // An open set target accepts what formation accepts.
    if (self.isOpenSet(dst)) {
        if (self.refuseOpenSetNonMember(recv_ty, dst, node.span))
            return self.builder.constUndef(dst);
    }
    const saved_target = self.target_type;
    self.target_type = dst;
    defer self.target_type = saved_target;
    const operand = self.lowerCastOperand(c.operand);
    const saved_postfix = self.xx_is_postfix;
    self.xx_is_postfix = true;
    defer self.xx_is_postfix = saved_postfix;
    return self.lowerXX(operand, c.operand);
}

fn isErased(self: *Lowering, ty: TypeId) bool {
    return ty == .any or self.getProtocolInfo(ty) != null or self.isOpenSet(ty);
}

/// What `recv_ty` converts to when it converts to `dst`. An erased value
/// converts to an optional as it converts to the payload under every layer,
/// down to its own type.
fn payloadTarget(self: *Lowering, recv_ty: TypeId, dst: TypeId) TypeId {
    if (!isErased(self, recv_ty)) return dst;
    const tt = &self.module.types;
    var to = dst;
    while (isOptional(self, to) and !tt.sameType(to, recv_ty)) to = tt.get(to).optional.child;
    return to;
}

/// `value`, a `ty`, wrapped in each optional layer of `dst` above `ty`.
fn wrapTo(self: *Lowering, value: Ref, ty: TypeId, dst: TypeId) Ref {
    if (self.module.types.sameType(ty, dst)) return value;
    return self.builder.optionalWrap(wrapTo(self, value, ty, self.module.types.get(dst).optional.child), dst);
}

/// Whether the erased receiver sits in an optional, which `as?` asks only once
/// it is unwrapped.
const Receiver = enum { plain, optional };

/// Refuses what only a run-time check answers about an erased value: an `any`
/// read as a concrete type, an interface value as a concrete type, a concrete
/// pointer or another interface, an open set value as one of its members. The
/// error names the `as?` query of the payload `dst` converts to.
fn refuseErased(self: *Lowering, recv_ty: TypeId, dst: TypeId, node: *const Node, receiver: Receiver) bool {
    const ask = switch (receiver) {
        .plain => "",
        .optional => "unwrap it and ",
    };
    const to = payloadTarget(self, recv_ty, dst);
    if (recv_ty == .any) {
        if (to == .any or self.coercionResolver().isAnyViewDst(to)) return false;
        _ = fail(self, node.span, "'as' does not read an 'any' — {s}ask it with 'as? {s}'", .{ ask, self.formatTypeName(to) });
        return true;
    }
    if (self.getProtocolInfo(recv_ty) != null) {
        switch (self.coercionResolver().classifyXX(recv_ty, to)) {
            .protocol_to_raw, .protocol_to_any, .no_op => return false,
            .protocol_to_pointer => if (self.module.types.get(to).pointer.pointee == .void) return false,
            .reerase_protocol => {
                _ = fail(self, node.span, "an interface value re-erases through a run-time lookup — {s}ask it with 'as? {s}'", .{ ask, self.formatTypeName(to) });
                return true;
            },
            else => {},
        }
        _ = fail(self, node.span, "'as' cannot check which concrete type an interface value holds — {s}ask it with 'as? {s}'", .{ ask, self.formatTypeName(to) });
        return true;
    }
    if (self.isOpenSet(recv_ty) and to != recv_ty and to != .any and !self.isOpenSet(to)) {
        if (self.openSetDeclaresMembership(to, self.openSetOf(recv_ty).?.decl)) {
            _ = fail(self, node.span, "'as' cannot check which member an open set value carries — {s}ask it with 'as? {s}'", .{ ask, self.formatTypeName(to) });
            return true;
        }
        _ = self.refuseOpenSetNonMemberTarget(recv_ty, to, node.span);
        return true;
    }
    return false;
}

/// `x as T` where `x` already is `T`, in code that is not generic: the cast
/// does nothing. An untyped literal adopts `T` through it, and an `xx` inside
/// the operand takes `T` as its target, so both are exempt.
fn warnRedundant(self: *Lowering, c: *const ast.CastExpr, recv_ty: TypeId, dst: TypeId, node: *const Node) void {
    if (self.type_bindings != null) return;
    if (recv_ty == .unresolved or !self.module.types.sameType(recv_ty, dst)) return;
    if (program_index_mod.untypedConst(c.operand, self) != null) return;
    if (takesTarget(c.operand)) return;
    if (self.diagnostics) |d| d.addFmt(.warn, node.span, "redundant 'as': the value already is '{s}'", .{self.formatTypeName(dst)});
}

/// Whether an `xx` in `n` reads its target from the expression around it.
fn takesTarget(n: *const Node) bool {
    return switch (n.data) {
        .unary_op => |u| u.op == .xx or takesTarget(u.operand),
        .binary_op => |b| takesTarget(b.lhs) or takesTarget(b.rhs),
        else => false,
    };
}

/// The raw view (`@Any`) of the `any` value `av`.
fn anyView(self: *Lowering, av: Ref, dst: TypeId) Ref {
    const void_ptr_ty = self.module.types.ptrTo(.void);
    const data_ref = self.builder.emit(.{ .struct_get = .{ .base = av, .field_index = 0 } }, void_ptr_ty);
    var fields = [2]Ref{ data_ref, anyTypeWord(self, av) };
    return self.builder.structInit(&fields, dst);
}

/// `?A as ?B`: null stays null, and a present `A` converts to `B`, through each
/// optional layer the two share. A payload that a handle borrows is borrowed
/// where the optional stores it.
fn optionalToOptional(self: *Lowering, c: *const ast.CastExpr, recv_ty: TypeId, dst: TypeId, node: *const Node) Ref {
    const tt = &self.module.types;
    var from = recv_ty;
    var to = dst;
    while (isOptional(self, from) and isOptional(self, to)) {
        from = tt.get(from).optional.child;
        to = tt.get(to).optional.child;
    }
    if (refuseErased(self, from, to, node, .optional)) return self.typelessRecovery();
    warnRedundant(self, c, recv_ty, dst, node);
    const borrows = !from.isBuiltin() and tt.get(from) == .@"struct" and !isErased(self, from) and erasedInterface(self, to) != null;
    if (!borrows) return mapPresent(self, .{ .value = self.lowerExpr(c.operand) }, recv_ty, dst, c.operand);
    if (!self.isLvalueExpr(c.operand)) {
        self.refuseRvalueInterfaceErasure(erasedInterface(self, to).?, c.operand.span);
        return self.poison(dst);
    }
    return mapPresent(self, .{ .stored = self.lowerExprAsPtr(c.operand) }, recv_ty, dst, c.operand);
}

/// An optional or a payload to convert: its value, or the address that stores
/// it.
const Source = union(enum) { value: Ref, stored: Ref };

/// The optional `src` (a `from`) converted to the optional `to`: null stays
/// null, a present payload converts.
fn mapPresent(self: *Lowering, src: Source, from: TypeId, to: TypeId, node: *const Node) Ref {
    const tt = &self.module.types;
    const from_child = tt.get(from).optional.child;
    const opt_val = switch (src) {
        .value => |v| v,
        .stored => |s| self.builder.load(s, from),
    };
    const has_val = self.builder.emit(.{ .optional_has_value = .{ .operand = opt_val } }, .bool);
    const some_bb = self.freshBlock("cast.some");
    const none_bb = self.freshBlock("cast.none");
    const merge_bb = self.freshBlockWithParams("cast.merge", &.{to});
    self.builder.condBr(has_val, some_bb, &.{}, none_bb, &.{});
    self.builder.switchToBlock(some_bb);
    const inner: Source = switch (src) {
        .value => |v| .{ .value = self.builder.emit(.{ .optional_unwrap = .{ .operand = v } }, from_child) },
        .stored => |s| .{ .stored = self.optionalPayloadAddress(s, from) },
    };
    const converted = payload(self, inner, from_child, tt.get(to).optional.child, node);
    self.builder.br(merge_bb, &.{self.builder.optionalWrap(converted, to)});
    self.builder.switchToBlock(none_bb);
    self.builder.br(merge_bb, &.{self.builder.constNull(to)});
    self.builder.switchToBlock(merge_bb);
    return self.builder.blockParam(merge_bb, 0, to);
}

/// The interface `ty` is, or the one `ty` holds as an optional.
fn erasedInterface(self: *Lowering, ty: TypeId) ?TypeId {
    if (self.getProtocolInfo(ty) != null) return ty;
    if (isOptional(self, ty)) {
        const child = self.module.types.get(ty).optional.child;
        if (self.getProtocolInfo(child) != null) return child;
    }
    return null;
}

/// The payload `src` (a `from`) of the optional `node` converted to `to`. A
/// stored payload is the concrete value a handle borrows. A payload value has
/// no storage of its own, so what boxes it boxes a copy.
fn payload(self: *Lowering, src: Source, from: TypeId, to: TypeId, node: *const Node) Ref {
    const tt = &self.module.types;
    if (isOptional(self, from) and isOptional(self, to)) return mapPresent(self, src, from, to, node);
    const value = switch (src) {
        .stored => |s| {
            const iface = erasedInterface(self, to).?;
            return wrapTo(self, self.buildProtocolErasure(s, node, tt.ptrTo(from), iface), iface, to);
        },
        .value => |v| v,
    };
    if (tt.sameType(from, to)) return value;
    if (isErased(self, from) and isOptional(self, to)) {
        const inner = payloadTarget(self, from, to);
        return wrapTo(self, payload(self, src, from, inner, node), inner, to);
    }
    if (from == .any) return if (to == .any) value else anyView(self, value, to);
    if (to == .any) return lower_coerce.boxAnyOf(self, value, from, null);
    const saved_target = self.target_type;
    const saved_postfix = self.xx_is_postfix;
    self.target_type = to;
    self.xx_is_postfix = true;
    defer {
        self.target_type = saved_target;
        self.xx_is_postfix = saved_postfix;
    }
    return self.lowerXX(value, node);
}
