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

/// The written target, or null when it names no type (already diagnosed).
fn target(self: *Lowering, c: *const ast.CastExpr) ?TypeId {
    const t = self.resolveTypeArg(c.type_expr);
    return if (t == .unresolved) null else t;
}

// ── as? ───────────────────────────────────────────────────────────────────

pub fn lowerChecked(self: *Lowering, c: *const ast.CastExpr, node: *const Node, mode: Mode) Ref {
    const recv_ty = self.inferExprType(c.operand);
    if (recv_ty == .unresolved) return self.typelessRecovery();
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
    const answer = anyQuery(self, av, t);
    if (mode == .query) return answer;
    return assertAnswer(self, answer, t, anyTypeWord(self, av), node);
}

fn checkedFromInterface(self: *Lowering, c: *const ast.CastExpr, recv_ty: TypeId, node: *const Node, mode: Mode) Ref {
    const t = target(self, c) orelse return self.typelessRecovery();
    const tt = &self.module.types;
    if (!t.isBuiltin() and tt.get(t) == .pointer) {
        const pointee = tt.get(t).pointer.pointee;
        if (pointee == .void or pointee == .any or pointee == .unresolved or self.getProtocolInfo(pointee) != null)
            return fail(self, c.type_expr.span, "'as? *T' borrows the concrete value an interface value holds, and '{s}' is not a concrete type — the raw ctx is 'as *void'", .{self.formatTypeName(pointee)});
        const operand = self.lowerExpr(c.operand);
        const answer = pointerQuery(self, operand, t, pointee);
        if (mode == .query) return answer;
        return assertAnswer(self, answer, t, self.protocolTypeIdWord(operand), node);
    }
    if (self.getProtocolInfo(t) != null) {
        const operand = self.lowerExpr(c.operand);
        if (mode == .assert) return lower_coerce.reeraseHandle(self, operand, recv_ty, t, .panic);
        return self.builder.optionalWrap(lower_coerce.reeraseHandle(self, operand, recv_ty, t, .absent), tt.optionalOf(t));
    }
    switch (self.coercionResolver().classifyXX(recv_ty, t)) {
        .protocol_to_raw, .protocol_to_any, .no_op => return fail(self, node.span, "the conversion of an interface value to '{s}' cannot fail — write 'as'", .{self.formatTypeName(t)}),
        else => {},
    }
    const xx_node = self.synthNode(.{ .unary_op = .{ .op = .xx, .operand = c.operand } }, c.operand.span, c.operand.source_file);
    const saved = self.target_type;
    self.target_type = .any;
    const av = self.lowerExpr(xx_node);
    self.target_type = saved;
    const answer = anyQuery(self, av, t);
    if (mode == .query) return answer;
    return assertAnswer(self, answer, t, anyTypeWord(self, av), node);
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
    const answer = self.lowerOpenSetDowncast(recv_ty, t, value, c.operand);
    if (mode == .query) return answer;
    const slot = lower_open_set.slotAddress(self, recv_ty, value, c.operand);
    return assertAnswer(self, answer, t, lower_open_set.memberTypeId(self, recv_ty, slot), node);
}

/// The `Type` an `any` view carries.
fn anyTypeWord(self: *Lowering, av: Ref) Ref {
    return self.builder.emit(.{ .struct_get = .{ .base = av, .field_index = 1 } }, .type_value);
}

/// `?T` over the `any` view `av`: the boxed tag against `t`, a typed load on a
/// match.
fn anyQuery(self: *Lowering, av: Ref, t: TypeId) Ref {
    const result_ty = self.module.types.optionalOf(t);
    const eq_args = self.alloc.dupe(Ref, &.{ anyTypeWord(self, av), self.builder.constType(t) }) catch unreachable;
    const matches = self.builder.callBuiltin(.rt_type_eq, eq_args, .bool);
    const ok_bb = self.freshBlock("cast.ok");
    const miss_bb = self.freshBlock("cast.miss");
    const merge_bb = self.freshBlockWithParams("cast.merge", &.{result_ty});
    self.builder.condBr(matches, ok_bb, &.{}, miss_bb, &.{});
    self.builder.switchToBlock(ok_bb);
    const value = self.builder.emit(.{ .unbox_any = .{ .operand = av } }, t);
    self.builder.br(merge_bb, &.{self.builder.optionalWrap(value, result_ty)});
    self.builder.switchToBlock(miss_bb);
    self.builder.br(merge_bb, &.{self.builder.constNull(result_ty)});
    self.builder.switchToBlock(merge_bb);
    return self.builder.blockParam(merge_bb, 0, result_ty);
}

/// `?*T` over the interface value `operand`: its ctx typed as `*T` when the
/// value holds a `T`, so the concrete value is borrowed in place.
fn pointerQuery(self: *Lowering, operand: Ref, ptr_ty: TypeId, pointee: TypeId) Ref {
    const result_ty = self.module.types.optionalOf(ptr_ty);
    const got = self.protocolTypeIdWord(operand);
    const matches = self.builder.emit(.{ .cmp_eq = .{ .lhs = got, .rhs = self.builder.constType(pointee) } }, .bool);
    const ok_bb = self.freshBlock("cast.ok");
    const miss_bb = self.freshBlock("cast.miss");
    const merge_bb = self.freshBlockWithParams("cast.merge", &.{result_ty});
    self.builder.condBr(matches, ok_bb, &.{}, miss_bb, &.{});
    self.builder.switchToBlock(ok_bb);
    const void_ptr_ty = self.module.types.ptrTo(.void);
    const ctx = self.builder.emit(.{ .struct_get = .{ .base = operand, .field_index = 0 } }, void_ptr_ty);
    const typed = self.builder.emit(.{ .bitcast = .{ .operand = ctx, .from = void_ptr_ty, .to = ptr_ty } }, ptr_ty);
    self.builder.br(merge_bb, &.{self.builder.optionalWrap(typed, result_ty)});
    self.builder.switchToBlock(miss_bb);
    self.builder.br(merge_bb, &.{self.builder.constNull(result_ty)});
    self.builder.switchToBlock(merge_bb);
    return self.builder.blockParam(merge_bb, 0, result_ty);
}

/// The payload of the `?T` answer, or a stop through `castPanic` naming the
/// written target and the type `actual` the value holds.
fn assertAnswer(self: *Lowering, answer: Ref, t: TypeId, actual: Ref, node: *const Node) Ref {
    const has = self.builder.emit(.{ .optional_has_value = .{ .operand = answer } }, .bool);
    const ok_bb = self.freshBlock("cast.hit");
    const fail_bb = self.freshBlock("cast.fail");
    self.builder.condBr(has, ok_bb, &.{}, fail_bb, &.{});
    self.builder.switchToBlock(fail_bb);
    emitCastPanic(self, t, actual, node);
    self.builder.switchToBlock(ok_bb);
    return self.builder.emit(.{ .optional_unwrap = .{ .operand = answer } }, t);
}

fn emitCastPanic(self: *Lowering, t: TypeId, actual: Ref, node: *const Node) void {
    if (self.runtimeBinding("castPanic")) |fid| {
        if (self.sourceSiteType() != null) {
            const site = self.lowerCallerSite(node);
            var args = std.ArrayList(Ref).empty;
            if (self.module.functions.items[fid.index()].has_implicit_ctx)
                args.append(self.alloc, self.current_ctx_ref) catch unreachable;
            args.appendSlice(self.alloc, &.{ self.builder.constType(t), actual, site }) catch unreachable;
            _ = self.builder.emit(.{ .call = .{ .callee = fid, .args = args.items } }, self.module.getFunction(fid).ret);
            _ = self.builder.emit(.{ .@"unreachable" = {} }, .void);
            return;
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
    if (recv_ty == .any) return staticFromAny(self, c, node);
    const dst = target(self, c) orelse return self.typelessRecovery();
    const tt = &self.module.types;
    if (isOptional(self, recv_ty)) {
        if (isOptional(self, dst)) return optionalToOptional(self, c, recv_ty, dst, node);
        if (dst != .any)
            return fail(self, node.span, "this value is optional ('{s}') — convert it to an optional ('as ?{s}') or unwrap it first", .{ self.formatTypeName(recv_ty), self.formatTypeName(dst) });
    }
    if (self.getProtocolInfo(recv_ty) != null) {
        switch (self.coercionResolver().classifyXX(recv_ty, dst)) {
            .protocol_to_raw, .protocol_to_any, .no_op => {},
            .protocol_to_pointer => {
                const pointee = tt.get(dst).pointer.pointee;
                if (pointee != .void)
                    return fail(self, node.span, "'as' cannot check which concrete type an interface value holds — write 'as? {s}'", .{self.formatTypeName(dst)});
            },
            .reerase_protocol, .reerase_protocol_wrap => return fail(self, node.span, "an interface value re-erases through a run-time lookup — write 'as? {s}'", .{self.formatTypeName(dst)}),
            else => return fail(self, node.span, "'as' cannot check which concrete type an interface value holds — write 'as? {s}'", .{self.formatTypeName(dst)}),
        }
    }
    if (self.isOpenSet(recv_ty) and dst != recv_ty and dst != .any and !self.isOpenSet(dst)) {
        if (self.openSetDeclaresMembership(dst, self.openSetOf(recv_ty).?.decl))
            return fail(self, node.span, "'as' cannot check which member an open set value carries — write 'as? {s}'", .{self.formatTypeName(dst)});
        _ = self.refuseOpenSetNonMemberTarget(recv_ty, dst, node.span);
        return self.typelessRecovery();
    }
    warnRedundant(self, c, recv_ty, dst, node);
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

/// `any` converts statically only to its own raw view (`@Any`) and to `any`.
fn staticFromAny(self: *Lowering, c: *const ast.CastExpr, node: *const Node) Ref {
    const dst = target(self, c) orelse return self.typelessRecovery();
    if (dst == .any) {
        warnRedundant(self, c, .any, .any, node);
        return self.lowerExpr(c.operand);
    }
    if (self.coercionResolver().isAnyViewDst(dst)) {
        const av = self.lowerExpr(c.operand);
        const void_ptr_ty = self.module.types.ptrTo(.void);
        const data_ref = self.builder.emit(.{ .struct_get = .{ .base = av, .field_index = 0 } }, void_ptr_ty);
        var fields = [2]Ref{ data_ref, anyTypeWord(self, av) };
        return self.builder.structInit(&fields, dst);
    }
    return fail(self, node.span, "'as' does not read an 'any' — ask it with 'as? {s}'", .{self.formatTypeName(dst)});
}

/// `?A as ?B`: null stays null, a present `A` converts to `B`.
fn optionalToOptional(self: *Lowering, c: *const ast.CastExpr, recv_ty: TypeId, dst: TypeId, node: *const Node) Ref {
    warnRedundant(self, c, recv_ty, dst, node);
    const tt = &self.module.types;
    const child = tt.get(recv_ty).optional.child;
    const dst_child = tt.get(dst).optional.child;
    const opt_val = self.lowerExpr(c.operand);
    const has_val = self.builder.emit(.{ .optional_has_value = .{ .operand = opt_val } }, .bool);
    const some_bb = self.freshBlock("cast.some");
    const none_bb = self.freshBlock("cast.none");
    const merge_bb = self.freshBlockWithParams("cast.merge", &.{dst});
    self.builder.condBr(has_val, some_bb, &.{}, none_bb, &.{});
    self.builder.switchToBlock(some_bb);
    const unwrapped = self.builder.emit(.{ .optional_unwrap = .{ .operand = opt_val } }, child);
    const saved_target = self.target_type;
    const saved_postfix = self.xx_is_postfix;
    self.target_type = dst_child;
    self.xx_is_postfix = true;
    const converted = self.lowerXX(unwrapped, c.operand);
    self.target_type = saved_target;
    self.xx_is_postfix = saved_postfix;
    self.builder.br(merge_bb, &.{self.builder.optionalWrap(converted, dst)});
    self.builder.switchToBlock(none_bb);
    self.builder.br(merge_bb, &.{self.builder.constNull(dst)});
    self.builder.switchToBlock(merge_bb);
    return self.builder.blockParam(merge_bb, 0, dst);
}
