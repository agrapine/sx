const std = @import("std");
const lower_decl = @import("decl.zig");
const lower_cpu = @import("cpu.zig");
const static_branch = @import("../static_branch.zig");
const ast = @import("../../ast.zig");
const Node = ast.Node;
const types = @import("../types.zig");
const inst_mod = @import("../inst.zig");
const mod_mod = @import("../module.zig");
const program_index_mod = @import("../program_index.zig");
const errors = @import("../../errors.zig");

const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const Module = mod_mod.Module;

const lower = @import("../lower.zig");
const lower_expr = @import("expr.zig");
const lower_closure = @import("closure.zig");
const lower_returns = @import("returns.zig");
const instances = @import("../instances.zig");
const Lowering = lower.Lowering;
const Scope = lower.Scope;
const Binding = lower.Binding;
const Narrowing = lower.Narrowing;

/// What a position DEMANDS of the value under it. A block's tail flows to
/// whatever demands it and is discarded when nothing does; `;` decides nothing.
/// Build publication is deliberately absent: a `@BuildBlock` body publishes per
/// STATEMENT through `lowerStmt`'s intercept, so it consumes no tail.
pub const TailDemand = union(enum) {
    /// Nothing demands the tail: a void/noreturn body, a statement block.
    none,
    /// An ordinary expression position — a binding, an argument, a `catch` body.
    value,
    /// The implicit return of a function whose return type carries a value.
    /// Its tail is in RETURN position (the §6.2 refusals apply).
    return_value: TypeId,
    /// A PURE-failable body (`-> !` / `-> !Named`, whose whole return IS the
    /// error channel): only an ERROR tail is the return. A tail of any other
    /// type is demanded by nothing, so nothing about it is return position.
    error_only: TypeId,
};

/// What a demanded body yielded, once its scopes and defers have unwound.
pub const BodyTail = union(enum) {
    /// Control left the body (`return` / `raise` / a diverging call), carrying
    /// the type its tail spells — read while the body's own scope still stands,
    /// and `.noreturn` when control left at the tail itself.
    terminated: TypeId,
    /// The body ran to its end with nothing to hand back.
    no_value,
    /// The tail's value, for a position that demanded one.
    value: Ref,
    /// An error tail that has ALREADY taken the function's exit.
    error_channel: Ref,
    /// The tail's type never resolved; one diagnostic was reported for it.
    poisoned,
};

/// The demand a body inherits from its DECLARED return type, decided before the
/// body is lowered. `.value` belongs to expression positions, never to a body.
pub fn bodyDemand(self: *Lowering, ret_ty: TypeId) TailDemand {
    if (ret_ty == .void or ret_ty == .noreturn) return .none;
    if (!ret_ty.isBuiltin() and self.module.types.get(ret_ty) == .@"error") return .{ .error_only = ret_ty };
    return .{ .return_value = ret_ty };
}

pub fn lowerBlock(self: *Lowering, node: *const Node) void {
    _ = lowerDemandedBody(self, node, .none);
}

/// Lower an `inline if` branch — block body emits statements, expression returns value.
pub fn lowerInlineBranch(self: *Lowering, node: *const Node) Ref {
    if (node.data == .block) {
        self.lowerBlock(node);
        if (self.currentBlockHasTerminator()) return .none;
        return self.builder.constInt(0, .void);
    }
    return self.lowerExpr(node);
}

/// A block-form `if` with no `else` (and not the inline `if … then …` form) —
/// a valueless guard statement. As the implicit tail of a block/body it must
/// NOT be forced into value-mode (see `lowerBlockValue`).
fn isNoElseValuelessIf(node: *const Node) bool {
    return node.data == .if_expr and
        node.data.if_expr.else_branch == null and
        !node.data.if_expr.is_inline;
}

/// Lower a body under an explicit demand: its prefix statements first, then its
/// tail dispatched by what the position demands. THE traversal — every function
/// body and every value block goes through it, so no caller decides for itself
/// what a tail means.
pub fn lowerDemandedBody(self: *Lowering, node: *const Node, demand: TailDemand) BodyTail {
    // A demanded VALUE needs nested if-else expressions to produce values.
    // Nothing else does, and clearing the flag stops an enclosing value context
    // from leaking in (e.g. a void closure body lowered inside `f :=
    // mem.closure((..) { if c {..} })` — the outer `:=` RHS left it set) and making
    // a no-`else` guard-`if` look like a value use.
    // Value-producing sub-lowerings (var-decl / assignment RHS, etc.) re-enable
    // it locally.
    const saved_fbv = self.force_block_value;
    self.force_block_value = switch (demand) {
        .value, .return_value => true,
        .none, .error_only => false,
    };
    defer self.force_block_value = saved_fbv;

    switch (node.data) {
        .block => |blk| {
            // Create a child scope for block-level variable shadowing
            var block_scope = Scope.init(self.alloc, self.scope, &self.next_binding_id);
            const saved_scope = self.scope;
            self.scope = &block_scope;
            const saved_defer_len = self.defer_stack.items.len;
            // Flow narrowing is block-scoped: a guard inside this
            // block narrows the rest of THIS block, no further.
            var narrow_snap = self.narrowSnapshot();
            defer {
                self.emitBlockDefers(saved_defer_len);
                self.scope = saved_scope;
                block_scope.deinit();
                self.narrowRestore(&narrow_snap);
            }
            // A block whose last statement is not an expression has no tail to
            // hand anywhere, and a statement position demands none: every
            // statement is then just a statement.
            const tail_len: usize = if (demand != .none and blk.produces_value and blk.stmts.len > 0) 1 else 0;
            self.force_block_value = false;
            declareLocalTypes(self, blk.stmts);
            for (blk.stmts[0 .. blk.stmts.len - tail_len]) |stmt| {
                self.lowerStmt(stmt);
                // Statements after a terminator would land in a closed block.
                if (self.currentBlockHasTerminator()) return unreachedTail(self, blk, tail_len);
            }
            if (tail_len == 0) return .no_value;
            return lowerTail(self, blk.stmts[blk.stmts.len - 1], demand);
        },
        // Single expression as body (arrow functions)
        else => return lowerTail(self, node, demand),
    }
}

/// Control left the body before its tail. The tail's type is still what the
/// position reads, and the block's bindings die with its scope — so it is read
/// here, where that scope stands.
fn unreachedTail(self: *Lowering, blk: ast.Block, tail_len: usize) BodyTail {
    if (tail_len == 0) return .{ .terminated = .noreturn };
    return .{ .terminated = self.inferExprType(blk.stmts[blk.stmts.len - 1]) };
}

/// Whether an evaluated expression left this position live, closing the block
/// where it stands if it did not. Divergence is normalized the INSTANT the
/// value exists, so nothing downstream — a coercion, a defer, a store, a branch
/// or a `ret` — can be emitted after a `process.exit(0)` that stands in its place.
pub fn expressionDiverged(self: *Lowering, v: Ref) bool {
    if (self.currentBlockHasTerminator()) return true;
    if (self.builder.getRefType(v) != .noreturn) return false;
    self.builder.emitUnreachable();
    return true;
}

/// `node` evaluated where its value is read at once. Where it yields none,
/// what reads it is lowered where no control reaches.
pub fn lowerRead(self: *Lowering, node: *const Node) Ref {
    const v = self.lowerExpr(node);
    if (!self.expressionDiverged(v)) return v;
    return self.builder.leave();
}

/// The block's last statement, dispatched by what the position demands of it.
fn lowerTail(self: *Lowering, tail: *const Node, demand: TailDemand) BodyTail {
    switch (demand) {
        .none => {
            self.lowerStmt(tail);
            return if (self.currentBlockHasTerminator()) .{ .terminated = .noreturn } else .no_value;
        },
        .value, .return_value => {
            // A no-`else` block-`if` tail is a valueless GUARD statement, not a
            // value expression — e.g. `-> i32 { if x < 0 { return 0 } }`. Do NOT
            // force value-mode for it (that would make `lowerIfExpr` flag it as
            // "an `if` used as a value must have an `else` branch"). Lowered as a
            // statement it yields no value; a value-returning function's missing
            // tail value is caught by the missing-value diagnostic instead.
            self.force_block_value = !isNoElseValuelessIf(tail);
            const saved_marker = self.marked_error_expr;
            const saved_target = self.target_type;
            if (demand == .return_value and self.errorChannelOf(demand.return_value) != null) {
                self.marked_error_expr = .{ .node = tail, .pure_only = false };
                self.target_type = self.failableReturnTarget(demand.return_value, tail);
            }
            defer {
                self.marked_error_expr = saved_marker;
                self.target_type = saved_target;
            }
            const v = self.tryLowerAsExpr(tail) orelse return .no_value;
            if (expressionDiverged(self, v)) return .{ .terminated = .noreturn };
            return .{ .value = v };
        },
        .error_only => |ret_ty| return lowerErrorOnlyTail(self, tail, ret_ty),
    }
}

/// POSITIVE evidence that a tail is NOT an error value: `---` and `null` are
/// typeless placeholders and are syntactically never error values, and any
/// other statically resolved type speaks for itself. Absence of evidence is
/// never a discard, so no classification miss can swallow an error.
fn tailIsKnownNonError(self: *Lowering, tail: *const Node) bool {
    if (tail.data == .undef_literal or tail.data == .null_literal) return true;
    const t = self.inferExprType(tail);
    if (t == .unresolved) return false;
    if (t.isBuiltin()) return true;
    return self.module.types.get(t) != .@"error";
}

/// The tail of a PURE-failable body, per live control-flow path: an error leaf
/// takes the function's exit where it stands, anything else is evaluated for
/// its effects and discarded, and control falls through to the success exit.
fn lowerErrorOnlyTail(self: *Lowering, tail: *const Node, ret_ty: TypeId) BodyTail {
    const demand: TailDemand = .{ .error_only = ret_ty };
    switch (tail.data) {
        .block => return lowerDemandedBody(self, tail, demand),
        // Every live arm carries the same demand: the construct itself yields
        // nothing, so no merge is typed and no arm decides for another.
        .if_expr => {
            _ = self.lowerIfExpr(tail, demand);
            return if (self.currentBlockHasTerminator()) .{ .terminated = .noreturn } else .no_value;
        },
        .match_expr => {
            _ = self.lowerMatch(tail, demand);
            return if (self.currentBlockHasTerminator()) .{ .terminated = .noreturn } else .no_value;
        },
        else => {},
    }
    const saved_target = self.target_type;
    defer self.target_type = saved_target;
    const saved_marker = self.marked_error_expr;
    self.marked_error_expr = .{ .node = tail, .pure_only = true };
    defer self.marked_error_expr = saved_marker;
    if (tailIsKnownNonError(self, tail)) {
        // Nothing demands this value: it has no destination, and it is
        // evaluated purely for its effects.
        self.target_type = null;
        const disposed = self.tryLowerAsExpr(tail) orelse return if (self.currentBlockHasTerminator()) .{ .terminated = .noreturn } else .no_value;
        return if (expressionDiverged(self, disposed)) .{ .terminated = .noreturn } else .no_value;
    }
    // An error leaf, or one not yet typed: the declared set IS its destination
    // — the contextual `.X` spelling reads it from the target — so lower it
    // once and dispose by what it ACTUALLY lowered to, never by the prediction.
    self.target_type = ret_ty;
    const errs_before: usize = if (self.diagnostics) |d| d.errorCount() else 0;
    const maybe_val = self.tryLowerAsExpr(tail);
    if (self.currentBlockHasTerminator()) return .{ .terminated = .noreturn };
    const val = maybe_val orelse return .no_value;
    if (expressionDiverged(self, val)) return .{ .terminated = .noreturn };
    const val_ty = self.builder.getRefType(val);
    if (val_ty == .unresolved) {
        // Never reinterpreted as a tag. Report it unless lowering the tail
        // already said why it could not be typed.
        if (self.diagnostics) |d| {
            if (d.errorCount() == errs_before) {
                d.addFmt(.err, tail.span, "cannot resolve the type of this trailing expression — a pure-failable function returns only an error value, and this tail's type is unknown here", .{});
            }
        }
        return .poisoned;
    }
    if (!val_ty.isBuiltin() and self.module.types.get(val_ty) == .@"error") {
        emitImplicitErrorReturn(self, val, ret_ty, tail.span);
        return .{ .error_channel = val };
    }
    return .no_value;
}

/// Lower a block and return the last expression's value — an ordinary VALUE
/// position (a `catch` body, a `match` arm, a `context.jni` block), never a
/// function body.
pub fn lowerBlockValue(self: *Lowering, node: *const Node) ?Ref {
    return switch (lowerDemandedBody(self, node, .value)) {
        .value => |v| v,
        else => null,
    };
}

/// The span the implicit return is reported at: the tail statement's, or the
/// whole body's when there is no tail.
fn bodyTailSpan(body: *const Node) ast.Span {
    if (body.data == .block) {
        const stmts = body.data.block.stmts;
        if (stmts.len > 0) return stmts[stmts.len - 1].span;
    }
    return body.span;
}

/// The `}` that ends a block body: the exit of a body that falls off its end
/// carries it. Null for an arrow body and for a block with no source text.
fn closingBraceSpan(body: *const Node) ?inst_mod.Span {
    if (body.data != .block or body.span.end <= body.span.start) return null;
    return .{ .start = body.span.end - 1, .end = body.span.end };
}

/// What a value handed back answers to. A return-position callable binder has
/// no type yet, so it demands the SIGNATURE its bound spells and never a
/// `Closure` shape: the callable the body hands back keeps its own.
fn returnDemand(self: *Lowering, ret_ty: TypeId) Lowering.ParamDemand {
    if (self.pending_callable_return) |binder| {
        if (self.boundCallableSig(binder)) |sig| return .{ .callable = sig };
        return .none;
    }
    if (ret_ty == .void or ret_ty == .noreturn) return .none;
    if (self.current_fn_decl) |fd| {
        if (lower_returns.valueAnswersReturn(self, fd)) return .{ .inferred = ret_ty };
    }
    return .{ .coerce = ret_ty };
}

/// THE entry for every user-authored function body. Callers pass a body, its
/// declared return type, and whether the return routine refuses an untyped
/// inferred return once the body lowers; they decide nothing else: the demand,
/// the tail's destination, return position and the implicit exit are all owned
/// here.
pub fn lowerFunctionBody(self: *Lowering, body: *const Node, ret_ty_in: TypeId, untyped_refused: bool) void {
    var ret_ty = ret_ty_in;
    // The body types against its OWN return type: a bare `.{...}` / `.X` in the
    // tail resolves to it rather than to whatever leaked in from the caller. A
    // return-position callable binder has no type yet, so the body types against
    // the SIGNATURE the bound spells — which is what an unannotated `|x|` reads
    // its parameter from.
    var body_demand = self.enterDemand(returnDemand(self, ret_ty));
    defer body_demand.restore();

    // `currentFunc` is the CALLER while an inlined body is being lowered, so a
    // naked caller must not make the inlined callee naked.
    if (self.inline_return_target == null and self.builder.currentFunc().is_naked) {
        // `@abi(.naked)`: the body is a single asm block that emits its own `ret`.
        // There is no sx-level value return — lower the statements and cap the
        // block with `unreachable` (control never falls back into sx). This
        // bypasses the implicit-return machinery, which would otherwise reject
        // the missing return.
        self.lowerBlock(body);
        if (!self.currentBlockHasTerminator()) self.builder.emitUnreachable();
        return;
    }

    // Snapshot the ERROR count so the missing-value error below can be
    // suppressed when the body ALREADY reported a real error (e.g. an explicit
    // `return <pack>` where the pack has no runtime value). Count only `.err`
    // diagnostics — a warning/note emitted while lowering the body (e.g. an
    // ObjC selector arity warning) must NOT suppress a genuine missing-value
    // error, or we'd ship an uninitialized return at exit 0.
    const errs_before: usize = if (self.diagnostics) |d| d.errorCount() else 0;
    const demand = self.bodyDemand(ret_ty);
    const tail = lowerDemandedBody(self, body, demand);
    if (self.currentBlockHasTerminator()) return;
    const body_span = self.builder.cursor.span;
    defer self.builder.cursor.span = body_span;
    if (closingBraceSpan(body)) |brace| self.builder.cursor.span = brace;
    switch (tail) {
        // The error leaf already took this function's exit.
        .error_channel => return,
        .poisoned => {
            self.ensureTerminator(ret_ty);
            return;
        },
        .value => |val| {
            checkCallableReturn(self, val);
            const val_ty = self.builder.getRefType(val);
            if (val_ty != .void) {
                const span = bodyTailSpan(body);
                const saved_span = self.builder.cursor.span;
                self.builder.cursor.span = .{ .start = span.start, .end = span.end };
                defer self.builder.cursor.span = saved_span;
                if (self.rejectBlockReturn(val_ty, span)) {
                    self.ensureTerminator(ret_ty);
                    return;
                }
                // Value-carrying failable `-> (T..., !)`: a trailing success
                // EXPRESSION (no explicit `return`) yields just the value part —
                // the compiler must append the success error slot (0). Mirror the
                // explicit-`return EXPR;` path; a plain `coerceToType` would leave
                // the error-tag slot uninitialized (phantom catch on success).
                if (!ret_ty.isBuiltin() and self.module.types.get(ret_ty) == .failable) {
                    self.lowerFailableSuccessReturn(val, ret_ty, span);
                    return;
                }
                // A trailing value with NO modeled coercion to the
                // declared return type must not be bit-welded into the return
                // slot (a `string` body "returning" i64 would ship the pointer
                // as the int). Diagnose; on failure skip the coerce (the build
                // aborts via hasErrors before this ret could run).
                const coerced = if (self.checkReturnable(val, val_ty, ret_ty, span))
                    self.coerceToType(val, val_ty, ret_ty)
                else
                    val;
                emitBodyExit(self, coerced, ret_ty, .fallthrough);
                return;
            }
        },
        .terminated, .no_value => {},
    }
    // void / noreturn: nothing was demanded, so `ensureTerminator` closes the
    // block (ret void / unreachable).
    if (demand == .none) {
        self.ensureTerminator(ret_ty);
        return;
    }
    // A NAMED multi-return function (`-> (x: A, y: B)`) with no explicit
    // `return`: synthesize the implicit return from the named slot LOCALS (which
    // the body assigned). The must-set rule is checked here — an unset, undefaulted
    // slot is a loud error, not a silent fill. This takes precedence over the
    // "produces no value" diagnostic below (the body legitimately produces its
    // result by assigning the slots, not via a trailing expression).
    if (self.named_return_names) |names| {
        self.synthesizeNamedReturn(body, ret_ty, names);
        return;
    }
    // A PURE-failable function reaching here produced no error at all — a normal
    // success exit, not a missing value. `ensureTerminator` emits the
    // error-slot-zero success return.
    if (demand == .error_only) {
        self.ensureTerminator(ret_ty);
        return;
    }
    if (self.diagnostics) |diags| {
        // Only the body produced no value AND no error was reported while
        // lowering it — a genuine "missing trailing value", not the fallout of
        // an already-diagnosed failed return. (If a real error fired, surfacing
        // the redundant missing-value note would just be noise.) An unresolved
        // return whose untyped value the return routine refuses after the body
        // is left to that refusal.
        if (diags.errorCount() == errs_before and !(ret_ty == .unresolved and untyped_refused)) {
            if (self.pending_callable_return) |binder| {
                diags.addFmt(.err, bodyTailSpan(body), "'${s}' is the callable this body hands back, and this body hands back none", .{binder.data.type_expr.name});
            } else {
                diags.addFmt(.err, bodyTailSpan(body), "function returns '{s}' but its body produces no value — end it with a trailing expression or an explicit `return`", .{self.formatTypeName(ret_ty)});
            }
        }
    }
    self.ensureTerminator(ret_ty);
}

/// What ENDED a body at an exit — the cause, not the shape. A body's own
/// trailing position falls through; every written `return`, error leaf, `raise`
/// and total propagation is return-like. The two differ only where the language
/// treats reaching the end differently from writing the exit (`-> noreturn`).
pub const ExitForm = enum { fallthrough, return_like };

/// THE destination of a completed body exit. Its callers own evaluation,
/// validation, coercion, failable assembly and cleanup; this decides only where
/// the finished exit goes — a real `ret`, or the inlined body's slot and join.
/// `value` is null when the exit carries nothing to hand back.
pub fn emitBodyExit(self: *Lowering, value: ?Ref, ret_ty: TypeId, form: ExitForm) void {
    // An exit of a PURE failable (`-> !` / `-> !Named`, whose return type IS
    // the error set) that carries no error IS its success value: the error slot
    // must hold 0 ("no error"), whether the body fell off the end or wrote
    // `return;`. Without it the slot keeps whatever it held and the caller
    // reads a garbage tag, reporting a phantom unhandled error.
    const carried: ?Ref = value orelse
        if (!ret_ty.isBuiltin() and self.module.types.get(ret_ty) == .@"error")
            self.builder.constInt(0, ret_ty)
        else
            null;

    if (self.inline_return_target) |exit| {
        switch (exit.dest) {
            .value => |v| {
                // A `return 5;` in a `-> void` body is accepted, so a value can
                // arrive with nowhere to go — but never the reverse.
                if (carried) |ref| self.builder.store(v.slot, ref);
                self.builder.br(v.join, &.{});
            },
            .callable => |join| if (carried) |ref| self.builder.br(join, &.{ref}) else self.builder.br(join, &.{}),
            .unit, .poison => |join| self.builder.br(join, &.{}),
            // A `-> noreturn` body has no continuation to reach: the exit ends
            // where it stands, exactly as the real body's does.
            .diverges => self.builder.emitUnreachable(),
        }
        return;
    }
    if (carried) |ref| {
        // A value returned from a `-> void` function was evaluated for its
        // effects and has nowhere to go.
        if (ret_ty == .void) self.builder.retVoid() else self.builder.ret(ref, ret_ty);
        return;
    }
    if (ret_ty == .noreturn) {
        // Reaching the end of a `-> noreturn` body is genuinely unreachable
        // (the body is expected to diverge — call another noreturn, loop
        // forever). A written `return;` there keeps its accepted behaviour.
        if (form == .fallthrough) self.builder.emitUnreachable() else self.builder.retVoid();
        return;
    }
    if (ret_ty == .void) {
        self.builder.retVoid();
        return;
    }
    // A value-returning function with nothing to return: the written form is
    // already refused by `rejectValuelessReturn`, so only the terminator's
    // well-formedness is at stake. Falling off the end fills the slot.
    if (form == .return_like) {
        self.builder.retVoid();
        return;
    }
    const default_val = if (!ret_ty.isBuiltin() or self.module.types.sliceInfoOf(ret_ty) != null)
        self.builder.constUndef(ret_ty)
    else
        self.builder.constInt(0, ret_ty);
    self.builder.ret(default_val, ret_ty);
}

/// The PURE-failable return tail: the forward rules, then the exit. Defers have
/// already run.
fn retPureFailable(self: *Lowering, ref: Ref, ret_ty: TypeId, span: ast.Span) void {
    emitBodyExit(self, self.coercePureFailableReturn(ref, ret_ty, span), ret_ty, .return_like);
}

/// An implicit ERROR tail is exactly `return <error>;` — it unwinds this
/// function's defers and takes the same exit, wherever in the body it stands.
fn emitImplicitErrorReturn(self: *Lowering, ref: Ref, ret_ty: TypeId, span: ast.Span) void {
    emitDefers(self, self.func_defer_base);
    retPureFailable(self, ref, ret_ty, span);
}

/// Definite-assignment check for the named-return must-set rule: true iff every
/// non-diverging path through `node` assigns the bare identifier `name` (or
/// diverges via `return`/`raise` before reaching the implicit return). PATH-
/// SENSITIVE — a slot set in only ONE branch of an `if` (no `else`) is NOT
/// definitely assigned, so it errors instead of returning a stale/garbage value.
///   - `return`/`raise` → vacuously true (that path never reaches the implicit
///     return, so the slot need not be set on it).
///   - block → the FIRST statement that definitely assigns (or diverges) settles
///     it (sequential composition).
///   - `if` → both branches must (an `if` with no `else` cannot). An `if`
///     that `static_branch` decides → its taken branch must.
///   - `push { … }` → always runs its body.
///   - `match` → all arms must AND there is an `else` arm (exhaustiveness).
///   - `while`/`for`/`defer`/`catch` and everything else → not guaranteed.
/// Does not descend into nested function / lambda bodies (their `return`s own).
fn definitelyAssigns(self: *Lowering, node: *const Node, name: []const u8) bool {
    return switch (node.data) {
        .assignment => |a| a.target.data == .identifier and std.mem.eql(u8, a.target.data.identifier.name, name),
        .multi_assign => |ma| blk: {
            for (ma.targets) |t| {
                if (t.data == .identifier and std.mem.eql(u8, t.data.identifier.name, name)) break :blk true;
            }
            break :blk false;
        },
        // Function-level divergence — this path never reaches the implicit return.
        .return_expr, .raise_expr => true,
        .block => |blk| {
            for (blk.stmts) |s| if (definitelyAssigns(self, s, name)) return true;
            return false;
        },
        .if_expr => |ie| if (self.staticBranchOutcome(ie.condition)) |outcome|
            (if (static_branch.takenBranch(ie, outcome)) |taken| definitelyAssigns(self, taken, name) else false)
        else
            ie.else_branch != null and definitelyAssigns(self, ie.then_branch, name) and definitelyAssigns(self, ie.else_branch.?, name),
        .push_stmt => |ps| definitelyAssigns(self, ps.body, name),
        .match_expr => |me| blk: {
            var has_else = false;
            for (me.arms) |arm| {
                if (arm.pattern == null) has_else = true;
                if (!definitelyAssigns(self, arm.body, name)) break :blk false;
            }
            break :blk has_else;
        },
        else => false,
    };
}

/// Bind a NAMED multi-return signature's value slots (`-> (x: A, y: B)`) as
/// in-scope assignable locals, so the body's `x = …` writes to them. Each slot
/// is a zero-initialized alloca (deterministic value if a path misses it — see
/// `bodyAssignsTo`). Sets `self.named_return_names`; the caller restores it.
/// No-op for a positional multi-return (no names → use an explicit `return`).
pub fn bindNamedReturnSlots(self: *Lowering, fd: *const ast.FnDecl, ret_ty: TypeId, scope: *Scope) void {
    const rt = fd.return_type orelse return;
    if (rt.data != .return_type_expr) return;
    const names = rt.data.return_type_expr.field_names orelse return; // positional → no locals
    const defaults = rt.data.return_type_expr.field_defaults;
    if (ret_ty.isBuiltin()) return;
    const value_count = multiReturnValueCount(self, ret_ty) orelse return;
    var i: usize = 0;
    while (i < value_count and i < names.len) : (i += 1) {
        const nm = names[i];
        if (nm.len == 0 or std.mem.eql(u8, nm, "!")) continue;
        // A named-return slot that shadows a PARAMETER of the same name would
        // silently hide the parameter behind a fresh local — reject the collision.
        for (fd.params) |p| {
            if (std.mem.eql(u8, p.name, nm)) {
                if (self.diagnostics) |d| {
                    d.addFmt(.err, rt.span, "named return '{s}' collides with a parameter of the same name — rename one", .{nm});
                }
            }
        }
        const fty = switch (self.module.types.get(ret_ty)) {
            .failable => |f| self.module.types.failableValueSlotType(f, i),
            .@"struct" => |s| s.fields[i].ty,
            else => unreachable,
        };
        const slot = self.builder.alloca(fty);
        // Seed the slot. A slot with a DEFAULT gets it (type-checked, lowered,
        // coerced). Otherwise zero/default-init for ANY type (a deterministic
        // value if the path-insensitive must-set can't prove a path sets it —
        // never raw garbage; covers string / struct / float slots too).
        const dflt: ?*const Node = if (defaults) |ds| (if (i < ds.len) ds[i] else null) else null;
        if (dflt) |dn| {
            const saved_target = self.target_type;
            self.target_type = fty;
            const dval = self.lowerExpr(dn);
            self.target_type = saved_target;
            const dval_ty = self.builder.getRefType(dval);
            if (!self.externalErrorsExist() and dval_ty != .unresolved and !self.conversionAvailable(dval_ty, fty, .implicit)) {
                if (self.diagnostics) |d| {
                    d.addFmt(.err, dn.span, "named return '{s}' has a default of type '{s}' that does not match its declared type '{s}'", .{ nm, self.formatTypeName(dval_ty), self.formatTypeName(fty) });
                    self.assignability_error_count += 1;
                }
                self.builder.store(slot, self.buildDefaultValue(fty));
            } else {
                self.builder.store(slot, self.coerceToType(dval, dval_ty, fty));
            }
        } else {
            self.initDefaultAt(slot, fty);
        }
        scope.put(nm, .{ .ref = slot, .ty = fty, .is_alloca = true });
    }
    self.named_return_names = names;
    self.named_return_defaults = defaults;
}

/// Emit the implicit return of a NAMED multi-return body: enforce the must-set
/// rule on each value slot, then synthesize and lower `return n0 = n0, n1 = n1`
/// over the slot locals — reusing the ordinary return path (tuple build +
/// value-carrying-failable assembly), so failable named multi-returns work too.
pub fn synthesizeNamedReturn(self: *Lowering, body: *const Node, ret_ty: TypeId, names: []const []const u8) void {
    const value_count = multiReturnValueCount(self, ret_ty) orelse {
        self.ensureTerminator(ret_ty);
        return;
    };

    var elems = std.ArrayList(ast.TupleElement).empty;
    defer elems.deinit(self.alloc);
    var i: usize = 0;
    while (i < value_count and i < names.len) : (i += 1) {
        const nm = names[i];
        if (nm.len == 0 or std.mem.eql(u8, nm, "!")) continue;
        // Must-set: a slot not DEFINITELY assigned (on every non-diverging path)
        // and with no default is an error. A defaulted slot is exempt — its
        // default seeds the local in `bindNamedReturnSlots`.
        const has_default = if (self.named_return_defaults) |ds| (i < ds.len and ds[i] != null) else false;
        if (!has_default and !definitelyAssigns(self, body, nm)) {
            if (self.diagnostics) |d| {
                d.addFmt(.err, body.span, "named return '{s}' may be unset (not assigned on every path) and has no default — assign it on every path, give it a default, or end with an explicit `return`", .{nm});
            }
        }
        const id_node = self.alloc.create(Node) catch return;
        id_node.* = .{ .span = body.span, .data = .{ .identifier = .{ .name = nm } } };
        elems.append(self.alloc, .{ .name = nm, .value = id_node }) catch return;
    }
    const tl = self.alloc.create(Node) catch return;
    tl.* = .{ .span = body.span, .data = .{ .tuple_literal = .{ .elements = elems.toOwnedSlice(self.alloc) catch return } } };
    const rs = ast.ReturnExpr{ .value = tl };
    self.lowerReturn(&rs, body.span);
}

/// The jump `node` is: its terminator, where the jump has a destination.
pub fn lowerJump(self: *Lowering, node: *const Node) void {
    switch (node.data) {
        .return_expr => |rs| self.lowerReturn(&rs, node.span),
        .raise_expr => |rs| self.lowerRaise(&rs, node.span),
        .break_expr => self.lowerBreak(node.span),
        .continue_expr => self.lowerContinue(node.span),
        else => unreachable,
    }
}

/// Try to lower a node as an expression, returning its value.
/// Statement nodes are lowered as statements (returning null).
pub fn tryLowerAsExpr(self: *Lowering, node: *const Node) ?Ref {
    return switch (node.data) {
        .var_decl, .const_decl, .fn_decl, .return_expr, .raise_expr, .assignment, .defer_stmt, .push_stmt, .multi_assign, .destructure_decl => {
            self.lowerStmt(node);
            return null;
        },
        else => self.lowerExpr(node),
    };
}

pub fn lowerStmt(self: *Lowering, node: *const Node) void {
    // Stamp this statement's span onto its instructions; see
    // `lowerExpr`.
    const saved_span = self.builder.cursor.span;
    defer self.builder.cursor.span = saved_span;
    if (node.span.start != 0 or node.span.end != 0) self.builder.cursor.span = .{ .start = node.span.start, .end = node.span.end };
    // Settle this statement's juxtapositions first: every local type declared
    // above it is registered by now, and the arms below read the settled shape.
    self.settleStatementJuxtapositions(node);
    switch (node.data) {
        .var_decl => |vd| self.lowerVarDecl(&vd),
        .const_decl => |cd| self.lowerConstDecl(&cd),
        // Pointer capture, not by-value: `lowerLocalFnDecl` registers the
        // decl pointer in `fn_ast_map`, so it must point into the AST node,
        // not at a stack temporary that the next statement reuses.
        .fn_decl => |*fd| self.lowerLocalFnDecl(fd),
        .return_expr, .raise_expr, .break_expr, .continue_expr => self.lowerJump(node),
        .assignment => |asgn| self.lowerAssignment(&asgn, self.init_formation_writes.get(node)),
        .defer_stmt => |ds| self.lowerDefer(&ds),
        .push_stmt => |ps| self.lowerPush(&ps),
        .multi_assign => |ma| self.lowerMultiAssign(&ma),
        .destructure_decl => |dd| self.lowerDestructureDecl(&dd),
        .insert_expr => |ins| self.lowerInsertExpr(ins.expr),
        .block => self.lowerBlock(node),
        // Nothing demands a statement `if` or `match`, so no merge is typed and
        // each arm is a statement in its own right.
        .if_expr, .match_expr => {
            var demand = self.enterDemand(.none);
            defer demand.restore();
            _ = if (node.data == .if_expr) self.lowerIfExpr(node, .none) else self.lowerMatch(node, .none);
        },
        .jni_env_block => |eb| {
            // A compile-time stack push resolves the env lexically: a
            // `@JniCall` in the same fn reads `jni_env_stack` directly, no TL
            // read. Callees in OTHER fns invoked from inside the body reach the
            // slot via `sx_jni_env_tl_get`, so the env is also saved/set/
            // restored in thread-local storage. That storage lives in a
            // separately-linked C helper (library/vendors/sx_jni_runtime/
            // sx_jni_env_tl.c) so the JIT doesn't need orc_rt for TLS.
            const env_ref = self.lowerExpr(eb.env);
            const fids = self.getJniEnvTlFids();
            const ptr_ty = self.module.types.ptrTo(.void);
            const saved_tl = self.builder.emit(.{ .call = .{ .callee = fids.get, .args = &.{} } }, ptr_ty);
            const set_args = self.alloc.dupe(Ref, &.{env_ref}) catch unreachable;
            _ = self.builder.emit(.{ .call = .{ .callee = fids.set, .args = set_args } }, .void);
            self.jni_env_stack.append(self.alloc, env_ref) catch unreachable;
            self.lowerBlock(eb.body);
            _ = self.jni_env_stack.pop();
            const restore_args = self.alloc.dupe(Ref, &.{saved_tl}) catch unreachable;
            _ = self.builder.emit(.{ .call = .{ .callee = fids.set, .args = restore_args } }, .void);
        },
        // Block-local type declarations
        .struct_decl, .enum_decl, .union_decl, .error_set_decl => declareBodyLocalType(self, node.data.declName().?, node),
        .ufcs_alias => |ua| {
            self.program_index.put(.ufcs_alias, self.program_index.internDecl(node, self.environmentForSource(node.source_file)), ua.name, .{ .target = ua.target });
        },
        // Expression statement
        else => {
            // Inside a `@BuildBlock(P)` replay, a standalone expression whose
            // type conforms to `P` is the block's payload: it is offered to the
            // sink as an `@Init(V)` instead of being evaluated here (spec §7.2).
            // Every other statement form reached one of the arms above, which is
            // exactly why a declaration, an assignment (`_ = e` included), and a
            // `return` are never intercepted — their value belongs to them.
            if (self.interceptBuildExpression(node)) return;
            // The value goes nowhere, so the enclosing body's demand is not its.
            var demand = self.enterDemand(.none);
            defer demand.restore();
            // A statement-position expression that DIVERGES — a call to a
            // `-> noreturn` fn such as `process.exit` — ends the basic block. A
            // bare `.call` op is NOT a terminator (see currentBlockHasTerminator),
            // so without closing the block here it stays "open": the statements
            // after it lower into a closed-in-spirit block, and a diverging
            // statement as the live branch of an `inline if` leaves the
            // enclosing function looking value-less, tripping the "produces no
            // value" check.
            _ = expressionDiverged(self, self.lowerExpr(node));
        },
    }
}

pub fn lowerVarDecl(self: *Lowering, vd: *const ast.VarDecl) void {
    if (vd.value) |val| {
        if (val.data == .identifier and self.isPackName(val.data.identifier.name)) {
            const ph = self.diagPackAsValue(val.data.identifier.name, val.span, .storage);
            // Bind the name to the placeholder so later uses don't cascade
            // into a second "unresolved" error after this one.
            if (self.scope) |scope| {
                scope.put(vd.name, .{ .ref = ph, .ty = .unresolved, .is_alloca = false });
            }
            return;
        }
    }
    if (vd.storage.section != null or vd.is_export or vd.is_extern) {
        if (self.diagnostics) |d| d.addFmt(.err, if (vd.storage.section != null) vd.storage.section_span else vd.linkage_span, "the local '{s}' lives on the stack: '@section', '@export' and '@extern' place a module-scope binding", .{vd.name});
    }
    if (vd.type_annotation) |ta| {
        // Explicit type annotation — resolve type first, then lower value
        _ = self.rejectMultiReturnValueType(ta, "variable");
        const ty = self.resolveDeclTypeAnnotation(ta, vd.value);
        if (ty == .unresolved and ta.data == .array_type_expr and ta.data.array_type_expr.length == null) {
            if (self.scope) |scope| scope.put(vd.name, .{ .ref = self.poison(.unresolved), .ty = .unresolved, .is_alloca = false });
            return;
        }
        if (vd.value) |val| if (ty == .void and bindVoidAnnotated(self, ta, vd.name, val, .void_local)) return;
        if (rejectVoidAnnotation(self, ta, vd.name, ty, "a variable holds a value")) return;
        _ = self.refuseCursorSignature(ty, ta.span);
        const slot = if (lower_decl.storageAlignment(self, vd.storage, ty)) |alignment|
            self.builder.allocaAligned(ty, alignment)
        else
            self.builder.alloca(ty);
        // The annotation already names the valueless type; lowering the
        // initializer would only restate the refusal at the erasure.
        if (self.refuseValuelessProtocol(ty, ta.span, "make a value of")) {
            if (self.scope) |scope| scope.put(vd.name, .{ .ref = slot, .ty = ty, .is_alloca = true });
            return;
        }
        if (vd.value) |val| {
            if (val.data == .undef_literal and !ty.isBuiltin()) {
                const ti = self.module.types.get(ty);
                // `---` on an array: explicitly uninitialized — no store.
                // A whole-array undef store is a store of nothing that
                // LLVM's legalizer scalarizes into one DAG node per
                // element (SelectionDAG segfault at ~64K).
                if (ti == .array) {
                    if (self.scope) |scope| {
                        scope.put(vd.name, .{ .ref = slot, .ty = ty, .is_alloca = true });
                    }
                    return;
                }
            }
            // A compile-time float initializer narrowing into an integer
            // local follows the unified rule (integral folds, non-integral
            // errors); a runtime float / `xx` cast falls through to the
            // normal lower+coerce below.
            if (self.foldComptimeFloatInit(val, ty)) |folded| {
                self.builder.store(slot, folded);
                if (self.scope) |scope| {
                    scope.put(vd.name, .{ .ref = slot, .ty = ty, .is_alloca = true });
                }
                return;
            }
            const saved_target = self.target_type;
            const saved_fbv = self.force_block_value;
            self.target_type = ty;
            self.force_block_value = true;
            if (Lowering.initializesInPlace(val)) self.target_slot = .{ .ptr = slot, .ty = ty };
            const errs_before: usize = if (self.diagnostics) |d| d.errorCount() else 0;
            var ref = self.lowerMarkedExpr(val, true);
            self.target_slot = null;
            self.target_type = saved_target;
            self.force_block_value = saved_fbv;
            if (bindRecovery(self, vd.name, ref, ty)) return;
            if (self.rejectBlockBinding(val, vd.name, self.builder.getRefType(ref))) return;
            if (rejectVoidInitializer(self, val, vd.name, self.builder.getRefType(ref), errs_before)) return;
            if (!ty.isBuiltin()) {
                const ty_info = self.module.types.get(ty);
                // The general coercion below decides whether an optional
                // source wraps as a payload or converts its own payload.
                const ref_ty0 = self.builder.getRefType(ref);
                const src_is_optional = !ref_ty0.isBuiltin() and self.module.types.get(ref_ty0) == .optional;
                if (ty_info == .optional and val.data != .null_literal and ref_ty0 != ty and !src_is_optional) {
                    // Coerce to the optional's CHILD first (e.g. an array value
                    // into a `?[]T` promotes array→slice), THEN wrap — wrapping
                    // the raw value would store e.g. array bits into the slice
                    // payload and corrupt `.len`/`.ptr`.
                    const child = ty_info.optional.child;
                    const rt = self.builder.getRefType(ref);
                    const payload_errors_before: usize = if (self.diagnostics) |d| d.errorCount() else 0;
                    if (rt != child and rt != .void and child != .void) {
                        // A protocol child erases NODE-AWARE (borrow-mode for
                        // an lvalue initializer, exactly like the plain
                        // `p : P = s` decl branch below) instead of through
                        // the node-less `coerceToType` value arm, which
                        // heap-boxes the receiver via context.allocator with
                        // no owner to ever free it.
                        if (self.getProtocolInfo(child) != null) {
                            ref = self.buildProtocolErasure(ref, val, rt, child);
                            // No progress (e.g. a builtin source with no
                            // node-inferable concrete type) → generic ladder,
                            // whose value arm erases via a self-contained copy.
                            const erased_ty = self.builder.getRefType(ref);
                            if (erased_ty != child) ref = self.coerceToType(ref, erased_ty, child);
                        } else {
                            ref = self.coerceToType(ref, rt, child);
                        }
                    }
                    // After coercion the value MUST be the optional's payload
                    // type. If it isn't (the coercion classified `.none` and
                    // passed the value through unchanged — e.g. a `?i64` value
                    // flowing into `?(?i64)`, whose payload is the 1-tuple
                    // `(?i64)`), wrapping anyway inserts a `{i64,i1}` into a
                    // `{{i64,i1}}` slot and builds malformed IR that aborts the
                    // LLVM verifier. Diagnose loudly instead, unless the
                    // payload coercion already reported its refusal.
                    const post_rt = self.builder.getRefType(ref);
                    if (post_rt != child and post_rt != .void and child != .void) {
                        if (self.diagnostics) |d| {
                            if (d.errorCount() == payload_errors_before) {
                                const cs = self.builder.currentSpan();
                                // Only mention the `(T)`-is-a-1-tuple gotcha when the
                                // payload actually IS a tuple (the `?(?T)` typo).
                                d.addFmt(.err, ast.Span{ .start = cs.start, .end = cs.end }, "cannot assign a value of type '{s}' to optional '{s}': its payload type is '{s}'", .{ self.formatTypeName(post_rt), self.formatTypeName(ty), self.formatTypeName(child) });
                            }
                        }
                        // Already diagnosed — store the value as-is and bail. The
                        // trailing coerce below would re-diagnose the same mismatch
                        // (via the `.optional_wrap` guard in coerce.zig); `hasErrors()`
                        // aborts the build regardless of the bytes we store.
                        self.builder.store(slot, ref);
                        if (self.scope) |scope| {
                            scope.put(vd.name, .{ .ref = slot, .ty = ty, .is_alloca = true });
                        }
                        return;
                    }
                    ref = self.builder.optionalWrap(ref, ty);
                } else if (self.module.types.sliceInfoOf(ty) != null) {
                    // Array → slice promotion when the initializer is an array
                    // value bound into a slice-typed local (`s : []T = arr`).
                    // For an ADDRESSABLE array (a named local/global/field)
                    // build a zero-copy VIEW over its storage (consistent with
                    // the aliasing `arr[0..]` subslice), so a write through `s`
                    // reaches `arr`.
                    //
                    // For a NON-addressable rvalue array — an array LITERAL
                    // (`s : []string = .["a","b"]`) or a call result — KEEP the
                    // copying `array_to_slice` op. Its backing is a
                    // FUNCTION-ENTRY alloca (`buildEntryAlloca`) that lives as
                    // long as the binding `s` itself, so the view is NOT
                    // dangling — unlike a STORED SUBSLICE of a temporary
                    // (the rejected `makeArr()[0..]`, whose temp dies at the
                    // statement's end). The literal-into-a-slice-local form is
                    // ubiquitous and sound; nothing else aliases the copy, so
                    // there is no aliasing surprise to preserve. Do NOT reject.
                    const ref_ty = self.builder.getRefType(ref);
                    if (!ref_ty.isBuiltin()) {
                        const ref_info = self.module.types.get(ref_ty);
                        if (ref_info == .array and self.coercionResolver().classify(ref_ty, ty) == .array_to_slice) {
                            ref = self.arrayToSliceView(ref, ref_ty, ty) orelse
                                self.builder.emit(.{ .array_to_slice = .{ .operand = ref } }, ty);
                        }
                    }
                } else if (self.getProtocolInfo(ty) != null) {
                    // Auto type erasure: concrete → protocol
                    const ref_ty = self.builder.getRefType(ref);
                    if (ref_ty != ty) {
                        ref = self.buildProtocolErasure(ref, val, ref_ty, ty);
                    }
                } else if (ty_info == .pointer and self.getProtocolInfo(ty_info.pointer.pointee) != null) {
                    // `pv : *P = <concrete>` — the borrowed-VIEW coercion
                    // (erasure model). An lvalue initializer borrows its real
                    // storage (ctx = its address); a pointer-to-concrete makes
                    // the view of the pointee directly. An RVALUE has no
                    // durable storage to borrow — diagnose, rather than store
                    // the struct's bytes into the pointer slot.
                    const ref_ty = self.builder.getRefType(ref);
                    if (ref_ty != ty and !ref_ty.isBuiltin() and self.getProtocolInfo(ref_ty) == null) {
                        const ri = self.module.types.get(ref_ty);
                        if (ri == .pointer) {
                            if (self.viewOfConcreteAddr(ref, ri.pointer.pointee, ty)) |v| ref = v;
                        } else if (ri == .@"struct") {
                            if (self.isLvalueExpr(val)) {
                                const place = self.refStorageAddress(ref) orelse self.lowerExprAsPtr(val);
                                const place_ty = self.builder.getRefType(place);
                                const addr = if (place_ty == ref_ty)
                                    self.builder.emit(.{ .addr_of = .{ .operand = place } }, self.module.types.ptrTo(ref_ty))
                                else
                                    place;
                                if (self.viewOfConcreteAddr(addr, ref_ty, ty)) |v| ref = v;
                            } else {
                                if (self.diagnostics) |d| {
                                    d.addFmt(.err, val.span, "cannot initialize '{s}' of type '{s}' from a '{s}' rvalue — an rvalue has no durable storage to borrow; bind it to a local first, or erase to an owned '{s}' value", .{ vd.name, self.formatTypeName(ty), self.formatTypeName(ref_ty), self.formatTypeName(ty_info.pointer.pointee) });
                                }
                                self.builder.store(slot, self.buildDefaultValue(ty));
                                if (self.scope) |scope| {
                                    scope.put(vd.name, .{ .ref = slot, .ty = ty, .is_alloca = true });
                                }
                                return;
                            }
                        }
                    }
                }
            }
            if (ty == .any) {
                // `av : any = v` — node-aware boxing: an lvalue initializer
                // borrows its storage (Odin parity), an rvalue spills to a
                // frame temp. The node-less coerceToType arm below would
                // always spill. (`.any` is a builtin id — this hook sits
                // OUTSIDE the user-type block above.)
                const ref_ty = self.builder.getRefType(ref);
                if (ref_ty != .any and ref_ty != .void and ref_ty != .unresolved) {
                    ref = self.boxAnyOf(ref, ref_ty, val);
                }
            }
            // Coerce value to match target type (e.g. u8 → i64 widening)
            {
                const ref_ty = self.builder.getRefType(ref);
                if (ref_ty != ty and ref_ty != .void and ty != .void) {
                    // An initializer with NO coercion to the annotated slot type
                    // (`x : i32 = "hi"`) would otherwise pass through unchanged and
                    // bit-mangle the slot. Diagnose and store a safe
                    // default so the build aborts cleanly instead of segfaulting.
                    if (!self.checkAssignable(ref_ty, ty, val.span, "initialize", vd.name)) {
                        self.builder.store(slot, self.buildDefaultValue(ty));
                        if (self.scope) |scope| {
                            scope.put(vd.name, .{ .ref = slot, .ty = ty, .is_alloca = true });
                        }
                        return;
                    }
                    ref = self.coerceToType(ref, ref_ty, ty);
                }
            }
            if (bindRecovery(self, vd.name, ref, ty)) return;
            // A value that did not convert beside errors reported elsewhere
            // leaves the slot unwritten.
            if (self.module.types.sameType(self.builder.getRefType(ref), ty)) self.builder.store(slot, ref);
        } else {
            self.initDefaultAt(slot, ty);
        }
        if (self.scope) |scope| {
            scope.put(vd.name, .{ .ref = slot, .ty = ty, .is_alloca = true });
        }
    } else if (vd.value) |val| {
        // No type annotation — lower expr first, then get type from result.
        // This is critical for generic calls where the return type is only
        // known after monomorphization.
        const saved_fbv = self.force_block_value;
        const saved_target = self.target_type;
        self.force_block_value = true;
        // An unannotated decl provides no target type: clear the ambient one
        // (the enclosing fn's implicit-return target) so literal initializers
        // take their spec defaults (i64/f64) instead of adopting it.
        self.target_type = null;
        const errs_before: usize = if (self.diagnostics) |d| d.errorCount() else 0;
        const init = if (val.data == .force_unwrap and self.diagProvenUnwrap(val, .warn)) val.data.force_unwrap.operand else val;
        const narrowed = init.data == .identifier and self.provenPresent(init.data.identifier.name);
        self.literal_storage = null;
        var ref = self.lowerMarkedExpr(init, true);
        self.force_block_value = saved_fbv;
        self.target_type = saved_target;
        if (bindDivergingInitializer(self, vd.name, ref)) return;
        if (bindRecovery(self, vd.name, ref, self.builder.getRefType(ref))) return;
        if (narrowed) ref = self.unwrapNarrowedRef(ref, self.builder.getRefType(ref)).ref;
        const ty = self.builder.getRefType(ref);
        // Asked on the LOWERED type, so every shape a block can arrive through
        // is covered — a bare name, an `if` that yields one, anything.
        if (self.rejectBlockBinding(val, vd.name, ty)) return;
        if (bindVoidOfTypeParam(self, vd.name, val, ref, ty, .void_local)) return;
        if (rejectVoidInitializer(self, val, vd.name, ty, errs_before)) return;
        const slot = self.takeLiteralStorage(ref) orelse self.builder.alloca(ty);
        // An initializer that reported an error and yielded no value leaves its
        // slot unwritten.
        if (!ref.isNone()) self.builder.store(slot, ref);
        if (self.scope) |scope| {
            const literal_init: ?*const Node = if (self.untypedString(val) != null) val else null;
            scope.put(vd.name, .{ .ref = slot, .ty = ty, .is_alloca = true, .literal_init = literal_init });
        }
    } else {
        const ty = TypeId.i64;
        const slot = self.builder.alloca(ty);
        self.builder.store(slot, self.zeroValue(ty));
        if (self.scope) |scope| {
            scope.put(vd.name, .{ .ref = slot, .ty = ty, .is_alloca = true });
        }
    }
}

/// A declaration whose initializer is a recovery or wait value binds that
/// value at `ty`, with no slot: every read of the name is that value.
fn bindRecovery(self: *Lowering, name: []const u8, ref: Ref, ty: TypeId) bool {
    if (!self.isRecovery(ref)) return false;
    const value = self.recoveryAt(ref, ty);
    if (self.scope) |scope| scope.put(name, .{ .ref = value, .ty = ty, .is_alloca = false });
    return true;
}

/// A declaration whose initializer DIVERGES (`x := { spin() }` on a
/// `-> noreturn` callee) binds nothing: control never reaches the storage.
/// Divergence is normalized before the initializer's type is asked for, so the
/// sizeless `noreturn` never reaches an `alloca`.
fn bindDivergingInitializer(self: *Lowering, name: []const u8, ref: Ref) bool {
    if (!expressionDiverged(self, ref)) return false;
    if (self.scope) |scope| {
        scope.put(name, .{ .ref = ref, .ty = .unresolved, .is_alloca = false });
    }
    return true;
}

/// A `void` initializer whose written type is a type parameter bound to `void`
/// is a value of it, and the name holds it with no slot. TRUE when bound.
fn bindVoidOfTypeParam(self: *Lowering, name: []const u8, val: *const Node, ref: Ref, ty: TypeId, origin: Binding.Origin) bool {
    if (ty != .void or !voidOfTypeParam(self, val)) return false;
    if (self.scope) |scope| scope.put(name, .{ .ref = ref, .ty = .void, .is_alloca = false, .origin = origin });
    return true;
}

/// A parameter of type `void`. Written as a type parameter bound to `void`, or
/// with no written type (`written` null or inferred), it holds the `void`
/// value `value` with no slot. Written `void` it is refused.
pub fn bindVoidParam(self: *Lowering, name: []const u8, written: ?*const Node, value: Ref) void {
    if (written) |w| if (refuseVoidParam(self, name, w)) {
        bindVoidPlaceholder(self, name);
        return;
    };
    if (self.scope) |scope| scope.put(name, .{ .ref = value, .ty = .void, .is_alloca = false, .origin = .void_local });
}

/// Refuses a parameter of type `void` that is written `void` rather than as a
/// type parameter bound to `void`. TRUE when refused.
pub fn refuseVoidParam(self: *Lowering, name: []const u8, written: *const Node) bool {
    if (written.data == .inferred_type or voidTypeParam(self, written)) return false;
    if (self.diagnostics) |d| d.addFmt(.err, written.span, "'{s}' cannot be declared 'void' — a parameter holds a value", .{name});
    return true;
}

/// `name: T = value` or `name: T : value`, where `T` is a type parameter the
/// instance binds to `void`: the name holds the `void` value. TRUE when bound.
fn bindVoidAnnotated(self: *Lowering, ta: *const Node, name: []const u8, value: *const Node, origin: Binding.Origin) bool {
    if (!voidTypeParam(self, ta)) return false;
    const saved_target = self.target_type;
    const saved_fbv = self.force_block_value;
    self.target_type = .void;
    self.force_block_value = true;
    const ref = self.lowerMarkedExpr(value, true);
    self.target_type = saved_target;
    self.force_block_value = saved_fbv;
    if (bindDivergingInitializer(self, name, ref)) return true;
    if (bindRecovery(self, name, ref, .void)) return true;
    const ref_ty = self.builder.getRefType(ref);
    if (ref_ty != .void) {
        _ = self.checkAssignable(ref_ty, .void, value.span, "initialize", name);
        bindVoidPlaceholder(self, name);
        return true;
    }
    if (self.scope) |scope| scope.put(name, .{ .ref = ref, .ty = .void, .is_alloca = false, .origin = origin });
    return true;
}

/// Whether `node`'s type, as it is written, is a type parameter bound to
/// `void`: a name bound by this rule, a call whose callee writes its result
/// value as a type parameter (also under `try` and `catch`), or a field whose
/// written type is a type parameter of its struct.
fn voidOfTypeParam(self: *Lowering, node: *const Node) bool {
    return switch (node.data) {
        .try_expr => |t| voidOfTypeParam(self, t.operand),
        .catch_expr => |c| voidOfTypeParam(self, c.operand),
        .identifier => |id| {
            const b = (self.scope orelse return false).lookup(id.name) orelse return false;
            return b.ty == .void and (b.origin == .void_local or b.origin == .local_const);
        },
        .call => |*c| voidCallResult(self, c),
        .field_access => |*fa| {
            const field = writtenField(self, fa) orelse return false;
            return namesTypeParam(field.written, field.type_params);
        },
        else => false,
    };
}

/// Whether the callee of `c` writes its result value as a type parameter: one
/// of the instance (a callable parameter), of the generic struct that holds
/// the callee (a callable field or a method), or of the callee itself (a
/// generic function).
fn voidCallResult(self: *Lowering, c: *const ast.Call) bool {
    switch (c.callee.data) {
        .identifier => |id| if (instanceParam(self, id.name)) |p| {
            const result = writtenResult(p.type_expr) orelse return false;
            return voidTypeParam(self, writtenValue(result) orelse return false);
        },
        .field_access => |*fa| if (writtenField(self, fa)) |field| {
            const result = writtenResult(field.written) orelse return false;
            return namesTypeParam(writtenValue(result) orelse return false, field.type_params);
        },
        else => {},
    }
    const callee = self.writtenCallee(c) orelse return false;
    const value = writtenValue(callee.fd.return_type orelse return false) orelse return false;
    if (namesTypeParam(value, callee.fd.type_params)) return true;
    const instance = callee.instance orelse return false;
    return value.data == .type_expr and instance.get(value.data.type_expr.name) == TypeId.void;
}

/// A field of a generic struct instance: the type it is written with, and the
/// struct's type parameters that type can name.
const WrittenField = struct {
    written: *const Node,
    type_params: []const ast.StructTypeParam,
};

fn writtenField(self: *Lowering, fa: *const ast.FieldAccess) ?WrittenField {
    var obj_ty = self.inferExprType(fa.object);
    if (!obj_ty.isBuiltin() and self.module.types.get(obj_ty) == .pointer) obj_ty = self.module.types.get(obj_ty).pointer.pointee;
    if (obj_ty.isBuiltin() or self.module.types.get(obj_ty) != .@"struct") return null;
    const sd = self.struct_instance_author.get(self.module.types.getString(self.module.types.get(obj_ty).@"struct".name)) orelse return null;
    for (sd.field_names, sd.field_types) |field, written| {
        if (!std.mem.eql(u8, field, fa.field)) continue;
        return .{ .written = written orelse return null, .type_params = sd.type_params };
    }
    return null;
}

/// Whether `ty` is written as one of `params`.
fn namesTypeParam(ty: *const Node, params: []const ast.StructTypeParam) bool {
    if (ty.data != .type_expr) return false;
    for (params) |tp| if (std.mem.eql(u8, tp.name, ty.data.type_expr.name)) return true;
    return false;
}

/// The parameter of the instance's declaration that `name` reads, or null
/// when a local shadows it or the body is not an instance's.
fn instanceParam(self: *Lowering, name: []const u8) ?*const ast.Param {
    const fd = self.current_fn_decl orelse return null;
    var scope = self.scope;
    while (scope) |s| : (scope = s.parent) {
        if (!s.map.contains(name)) continue;
        if (s.parent != null) return null;
        for (fd.params) |*p| if (std.mem.eql(u8, p.name, name)) return p;
        return null;
    }
    return null;
}

/// The result a callable parameter type is written with.
fn writtenResult(ty: *const Node) ?*const Node {
    return switch (ty.data) {
        .closure_type_expr => |ct| ct.return_type,
        .function_type_expr => |ft| ft.return_type,
        .type_expr => (Lowering.callableBound(ty) orelse return null).data.function_type_expr.return_type,
        else => null,
    };
}

/// The one value a written result carries: the result itself, or the value
/// beside its channel (`(R, !E)`). Null for any other list.
fn writtenValue(result: *const Node) ?*const Node {
    const fields: []const *Node = switch (result.data) {
        .tuple_type_expr => |tt| tt.field_types,
        .return_type_expr => |rt| rt.field_types,
        else => return result,
    };
    if (fields.len == 2 and fields[1].data == .error_type_expr) return fields[0];
    return null;
}

/// Whether `ty` is written as a type parameter the instance binds to `void`.
fn voidTypeParam(self: *Lowering, ty: *const Node) bool {
    if (ty.data != .type_expr) return false;
    const bindings = self.type_bindings orelse return false;
    return (bindings.get(ty.data.type_expr.name) orelse return false) == .void;
}

fn rejectVoidInitializer(
    self: *Lowering,
    val: *const ast.Node,
    name: []const u8,
    ty: TypeId,
    errs_before: usize,
) bool {
    if (ty != .void) return false;
    if (self.diagnostics) |d| {
        if (d.errorCount() != errs_before) return false;
        if (val.data == .catch_expr) {
            const id = d.addFmtId(.err, val.span, "'{s}' has nothing to bind — `catch` on a pure failable ('!E') produces no value", .{name});
            d.addHelpFmt(id, val.span, null, "handle it as a statement (`f() catch |e| {{ ... }};`), or give the callee a value channel (`-> (T, !E)`)", .{});
        } else {
            const id = d.addFmtId(.err, val.span, "'{s}' cannot bind 'void' — this expression produces no value", .{name});
            d.addHelpFmt(id, val.span, null, "call it as a statement instead of binding its result", .{});
        }
    }
    bindVoidPlaceholder(self, name);
    return true;
}

fn rejectVoidAnnotation(
    self: *Lowering,
    ta: *const ast.Node,
    name: []const u8,
    ty: TypeId,
    declaration_reason: []const u8,
) bool {
    if (ty != .void) return false;
    if (self.diagnostics) |d| {
        d.addFmt(.err, ta.span, "'{s}' cannot be declared 'void' — {s}", .{ name, declaration_reason });
    }
    bindVoidPlaceholder(self, name);
    return true;
}

fn bindVoidPlaceholder(self: *Lowering, name: []const u8) void {
    const scope = self.scope orelse return;
    scope.put(name, .{ .ref = self.poison(.unresolved), .ty = .unresolved, .is_alloca = false });
}

/// Reserves the slot of every local type a block declares and records the first
/// declaration of each name among the block's types, which each type declaration
/// of the block sees.
pub fn declareLocalTypes(self: *Lowering, stmts: []const *const Node) void {
    const source = self.current_source_file orelse self.main_file;
    for (stmts) |stmt| {
        const name, const written = switch (stmt.data) {
            .const_decl => |cd| .{ cd.name, cd.value },
            else => .{ stmt.data.declName() orelse continue, stmt },
        };
        const decl = localTypeNode(self, written) orelse continue;
        self.reserveLocalTypeSlot(decl);
        const src = source orelse continue;
        const gop = self.scope.?.block_types.getOrPut(name) catch @panic("out of memory");
        if (!gop.found_existing) gop.value_ptr.* = .{ .source = src, .decl = localTypeDeclaration(decl).? };
    }
}

/// The declaration a local type written at `written` declares its type from in
/// the body forming it; null when `written` declares no type. Each body
/// declaring it, one per instance of a generic body, declares a type of its
/// own, alike when its return is inferred and when it lowers.
fn localTypeNode(self: *Lowering, written: *const Node) ?*const Node {
    if (localTypeDeclaration(written) == null) return null;
    const owner = lower_closure.lambdaOwner(self);
    if (owner == .function and owner.function == null) return written;
    const first = self.local_type_owners.getOrPut(written) catch @panic("out of memory");
    if (!first.found_existing) first.value_ptr.* = owner;
    if (std.meta.eql(first.value_ptr.*, owner)) return written;
    const copy = self.local_type_copies.getOrPut(.{ .decl = written, .owner = owner }) catch @panic("out of memory");
    if (!copy.found_existing) copy.value_ptr.* = copyLocalType(self, written);
    return copy.value_ptr.*;
}

/// Declare the local type written at `written` as `name` for the statements
/// after it.
pub fn declareBodyLocalType(self: *Lowering, name: []const u8, written: *const Node) void {
    const decl = localTypeNode(self, written).?;
    const saved_view = declareLocalType(self, name, decl);
    defer self.type_view = saved_view;
    switch (decl.data) {
        .struct_decl => |*sd| {
            recordBodyLocalStruct(self, sd);
            self.registerStructDecl(sd, decl.source_file orelse self.current_source_file);
            self.refuseTypeMembers(sd);
        },
        .enum_decl => |*ed| self.registerEnumDecl(ed),
        .union_decl => |*ud| self.registerUnionDecl(ud),
        else => self.registerErrorSetDecl(decl),
    }
}

/// A struct's methods are copied with it, so each is lowered in the view of
/// the instance declaring the copy.
fn copyLocalType(self: *Lowering, written: *const Node) *const Node {
    const node = copyNode(self, written);
    if (node.data == .struct_decl) {
        const sd = &node.data.struct_decl;
        const methods = self.alloc.alloc(*Node, sd.methods.len) catch @panic("out of memory");
        for (sd.methods, methods) |method, *copy| copy.* = copyNode(self, method);
        sd.methods = methods;
    }
    return node;
}

fn copyNode(self: *Lowering, node: *const Node) *Node {
    const copy = self.alloc.create(Node) catch @panic("out of memory");
    copy.* = node.*;
    return copy;
}

pub fn localTypeDeclaration(decl: *const Node) ?*const anyopaque {
    return switch (decl.data) {
        .struct_decl => |*sd| sd,
        .enum_decl => |*ed| ed,
        .union_decl => |*ud| ud,
        .error_set_decl => |*ed| ed,
        else => null,
    };
}

/// Brings a local type into view of the statements after it and enters the view
/// its declaration resolves under; answers the view to restore.
fn declareLocalType(self: *Lowering, name: []const u8, decl: *const Node) lower.TypeView {
    self.recordLocalTypeName(name, localTypeDeclaration(decl).?);
    self.reserveLocalTypeSlot(decl);
    const saved = self.type_view;
    self.enterTypeView(self.declarationTypes());
    return saved;
}

/// The bindings are cloned: a comptime call's maps are freed before its
/// struct's members are read.
fn recordBodyLocalStruct(self: *Lowering, sd: *const ast.StructDecl) void {
    self.body_local_structs.put(sd, .{
        .types = if (self.type_bindings) |b| b.cloneWithAllocator(self.alloc) catch @panic("out of memory") else null,
        .values = if (self.comptime_value_bindings) |b| b.cloneWithAllocator(self.alloc) catch @panic("out of memory") else null,
    }) catch @panic("out of memory");
    const view = self.captureLocalTypes();
    self.writer_types.put(sd, view) catch @panic("out of memory");
    for (sd.methods) |method| {
        if (method.data == .fn_decl) recordBodyLocalFn(self, &method.data.fn_decl, view);
    }
}

/// `@insert`-parsed statements reach lowering unstamped, so the signature is
/// recorded here too.
fn recordBodyLocalFn(self: *Lowering, fd: *const ast.FnDecl, view: ?*const lower.LocalTypes) void {
    self.body_local_fns.put(fd, {}) catch @panic("out of memory");
    self.writer_types.put(fd, view) catch @panic("out of memory");
    ast.recordFnSignature(fd, &self.program_index.declarations().signature_writers) catch @panic("out of memory");
}

/// The bindings are cloned: a comptime call's maps are freed before the
/// function is called.
fn recordLocalFnBindings(self: *Lowering, mangled: []const u8) void {
    self.local_fn_bindings.put(mangled, .{
        .types = if (self.type_bindings) |b| b.cloneWithAllocator(self.alloc) catch @panic("out of memory") else null,
        .values = if (self.comptime_value_bindings) |b| b.cloneWithAllocator(self.alloc) catch @panic("out of memory") else null,
    }) catch @panic("out of memory");
}

/// Handle a bare fn_decl node as a local function declaration.
/// The parser produces `fn_decl` (not `const_decl`) for `name :: (params) -> T { body }`.
pub fn lowerLocalFnDecl(self: *Lowering, fd: *const ast.FnDecl) void {
    self.lazyLowerFunction(declareBodyLocalFn(self, fd.name, fd));
}

/// Declare the body-local function `fd` as `name` for the statements after it,
/// under a name of its own for block-scoped shadowing; answers that name. Each
/// body declaring it declares one function under each set of type bindings in
/// force, alike when its return is inferred and when it lowers. The function
/// lowers in the local types in view at its latest declaration.
pub fn declareBodyLocalFn(self: *Lowering, name: []const u8, fd: *const ast.FnDecl) []const u8 {
    lower_cpu.validateCpuEnable(self, fd, name);
    self.refuseWin64Function(fd);
    recordBodyLocalFn(self, fd, self.captureLocalTypes());
    const scope = self.scope orelse {
        self.program_index.registerFunction(name, fd, self.functionEnvironment(fd));
        return name;
    };
    var bindings = std.ArrayList(instances.Argument).empty;
    defer bindings.deinit(self.alloc);
    if (self.type_bindings) |*in_force| {
        instances.appendBindings(self.alloc, &bindings, in_force);
        // A body can return this function. Its inferred result is not part
        // of the identity of the declaration that determines that result.
        if (self.return_binder_decl) |owner| {
            var n: usize = 0;
            for (bindings.items) |arg| {
                if (lower_decl.bodyBindsReturnBinder(self, owner, arg.binding.name)) continue;
                bindings.items[n] = arg;
                n += 1;
            }
            bindings.items.len = n;
        }
    }
    const declared = self.local_fn_names.getOrPut(.{ .decl = fd, .owner = lower_closure.lambdaOwner(self), .bindings = bindings.items }) catch @panic("out of memory");
    if (!declared.found_existing) {
        declared.key_ptr.bindings = instances.ownArguments(self.alloc, bindings.items);
        const mangled = std.fmt.allocPrint(self.alloc, "{s}__{d}", .{ name, self.local_fn_counter }) catch @panic("out of memory");
        self.local_fn_counter += 1;
        recordLocalFnBindings(self, mangled);
        self.program_index.registerFunction(mangled, fd, self.functionEnvironment(fd));
        declared.value_ptr.* = mangled;
    }
    scope.fn_names.put(name, declared.value_ptr.*) catch @panic("out of memory");
    return declared.value_ptr.*;
}

pub fn lowerConstDecl(self: *Lowering, cd: *const ast.ConstDecl) void {
    if (lower_decl.constHasStorage(cd)) {
        if (self.diagnostics) |d| d.addFmt(.err, cd.name_span, "the local constant '{s}' has no storage: '@align', '@section' and '@export' place a module-scope binding or a local variable", .{cd.name});
    }
    // Handle local function declarations: fx :: (s: i64) -> i64 { ... }
    if (cd.value.data == .fn_decl) {
        self.lazyLowerFunction(declareBodyLocalFn(self, cd.name, &cd.value.data.fn_decl));
        return;
    }

    // Handle local type declarations: MyType :: struct/union/enum { ... }
    if (localTypeNode(self, cd.value)) |decl| {
        const saved_view = declareLocalType(self, cd.name, decl);
        defer self.type_view = saved_view;
        switch (decl.data) {
            .struct_decl => |*sd| {
                recordBodyLocalStruct(self, sd);
                self.registerStructDecl(sd, self.current_source_file);
                self.refuseTypeMembers(sd);
                return;
            },
            .enum_decl => |*ed| return self.registerEnumDecl(ed),
            .union_decl => |*ud| return self.registerUnionDecl(ud),
            else => {},
        }
    }

    // For a body-local `@run` const (`L :: @run f()`), record the const NAME so
    // the `__ct` wrapper carries it as a display name — a comptime-init failure
    // then reports `comptime init of 'L' failed` instead of `__ct_N`.
    const saved_ct_name = self.comptime_const_name;
    if (cd.value.data == .comptime_expr) self.comptime_const_name = cd.name;
    defer self.comptime_const_name = saved_ct_name;

    const errs_before: usize = if (self.diagnostics) |d| d.errorCount() else 0;
    const annotated: ?TypeId = if (cd.type_annotation) |ta| self.resolveDeclTypeAnnotation(ta, cd.value) else null;
    if (cd.type_annotation) |ta| {
        if (annotated == .unresolved and ta.data == .array_type_expr and ta.data.array_type_expr.length == null) {
            if (self.scope) |scope| scope.put(cd.name, .{ .ref = self.poison(.unresolved), .ty = .unresolved, .is_alloca = false, .origin = .local_const });
            return;
        }
    }
    if (annotated == .void and bindVoidAnnotated(self, cd.type_annotation.?, cd.name, cd.value, .local_const)) return;
    if (annotated == null) {
        if (untypedIntegerValue(self, cd.value)) |v| {
            if (self.scope) |scope| {
                scope.put(cd.name, .{ .ref = self.builder.constInt(@truncate(v), .i64), .ty = .i64, .is_alloca = false, .origin = .local_const, .untyped = .integer, .untyped_integer = v });
            }
            return;
        }
    }
    const saved_target = self.target_type;
    self.target_type = annotated;
    var ref = self.lowerMarkedExpr(cd.value, true);
    self.target_type = saved_target;
    const ref_ty = self.builder.getRefType(ref);
    const ty = annotated orelse ref_ty;

    if (cd.type_annotation) |ta| {
        if (rejectVoidAnnotation(self, ta, cd.name, ty, "a constant binds a value")) return;
    }
    if (annotated == null and bindVoidOfTypeParam(self, cd.name, cd.value, ref, ref_ty, .local_const)) return;
    if (rejectVoidInitializer(self, cd.value, cd.name, ref_ty, errs_before)) return;

    if (cd.type_annotation != null) {
        if (!self.checkAssignable(ref_ty, ty, cd.value.span, "initialize", cd.name)) {
            ref = self.buildDefaultValue(ty);
        } else if (ref_ty != ty and ref_ty != .void and ty != .void) {
            const checked = self.coerceChecked(ref, ref_ty, ty);
            ref = if (checked.refused) self.buildDefaultValue(ty) else checked.ref;
        }
    }

    const untyped = if (annotated == null) localConstUntyped(self, cd.value, ref) else null;
    if (self.scope) |scope| {
        const temporary = !lower_expr.namesStorage(self, cd.value);
        scope.put(cd.name, .{ .ref = ref, .ty = ty, .is_alloca = false, .origin = .local_const, .untyped = untyped, .temporary = temporary });
    }
}

fn untypedIntegerValue(self: *Lowering, value: *const Node) ?i128 {
    if (program_index_mod.untypedInteger(value, self) == null) return null;
    return program_index_mod.evalConstIntExpr(value, self);
}

/// A local constant stays untyped while its value is known here; a runtime
/// value takes its type at the binding.
fn localConstUntyped(self: *Lowering, value: *const Node, ref: Ref) ?program_index_mod.Untyped {
    const kind = program_index_mod.untypedConst(value, self) orelse return null;
    const known = switch (kind) {
        .integer => self.foldedInt(ref) != null,
        .float => self.builder.constFloatInfo(ref) != null,
        .string => true,
    };
    return if (known) kind else null;
}

/// Validate an explicit `return` value against a multi-VALUE return type (≥2
/// value slots). Emits diagnostics; does not rewrite. Covers: a bare value where
/// multiple are required (`return 5` for `-> (i64, i64)`), wrong arity (too few /
/// too many), and named elements that disagree with the slot at their position
/// (named return elements must be IN SLOT ORDER; a mismatch is an error, never
/// a silent wrong result).
/// A single-value or single-failable return is left to the existing path.
fn multiReturnValueCount(self: *Lowering, ret_ty: TypeId) ?usize {
    if (ret_ty.isBuiltin()) return null;
    return switch (self.module.types.get(ret_ty)) {
        .failable => |f| self.module.types.failableValueSlotCount(f),
        .@"struct" => |s| if (self.module.types.isAnonStruct(ret_ty)) s.fields.len else null,
        else => null,
    };
}

fn productSlotNames(self: *Lowering, ret_ty: TypeId) ?[]const types.StringId {
    if (ret_ty.isBuiltin()) return null;
    return switch (self.module.types.get(ret_ty)) {
        .failable => |f| blk: {
            if (f.value.isBuiltin()) break :blk null;
            const vi = self.module.types.get(f.value);
            if (vi != .@"struct") break :blk null;
            const names = self.alloc.alloc(types.StringId, vi.@"struct".fields.len) catch break :blk null;
            for (vi.@"struct".fields, 0..) |fld, i| names[i] = fld.name;
            break :blk names;
        },
        .@"struct" => |s| blk: {
            const names = self.alloc.alloc(types.StringId, s.fields.len) catch break :blk null;
            for (s.fields, 0..) |fld, i| names[i] = fld.name;
            break :blk names;
        },
        else => null,
    };
}

/// Check a returned value's arity against `ret_ty`'s slots. A return no type
/// was found for has no slots to check against.
pub fn validateMultiReturn(self: *Lowering, value_node: *const Node, ret_ty: TypeId) void {
    const diags = self.diagnostics orelse return;
    if (ret_ty == .unresolved) return;
    const value_count = multiReturnValueCount(self, ret_ty) orelse {
        // A comma list / multi-element literal returned from a SINGLE-value
        // function would silently drop the extra values — reject it.
        if (value_node.data == .tuple_literal) {
            const els = value_node.data.tuple_literal.elements;
            if (els.len > 1) {
                for (els) |e| if (e.value.data == .spread_expr) return; // can't count a spread
                diags.addFmt(.err, value_node.span, "this function returns a single value, but a list of {d} was given", .{els.len});
            }
        }
        return;
    };
    if (value_count < 2) return; // single value / single failable — not multi-return
    const abi_len = if (self.errorChannelOf(ret_ty) != null) value_count + 1 else value_count;
    if (value_node.data == .tuple_literal) {
        const els = value_node.data.tuple_literal.elements;
        // A spread (`..xs`) can expand to any arity — can't check statically.
        for (els) |e| if (e.value.data == .spread_expr) return;
        // The value-only list (n == value_count) is the bare-comma form; the full
        // failable aggregate (n == abi_len, including the error slot) is also allowed.
        if (els.len != value_count and els.len != abi_len) {
            diags.addFmt(.err, value_node.span, "this function returns {d} values, but {d} {s} given", .{ value_count, els.len, if (els.len == 1) @as([]const u8, "is") else @as([]const u8, "are") });
            return;
        }
        // Named elements need not be in slot order — `reorderNamedReturn`
        // (called from `lowerReturn` before lowering) permutes them to match the
        // slots and diagnoses unknown / duplicate / missing names. Arity is
        // checked above; nothing more to validate here.
    } else {
        // A bare value (not a comma list) where ≥2 are required is valid only if
        // it already PRODUCES the whole multi-value tuple — forwarding another
        // multi-return's result, or a multi-output `asm { … }`. Any TUPLE-typed
        // value qualifies (names may differ from the slots); a non-tuple scalar
        // does not — that is the `return 5` for `-> (i64, i64)` garbage case.
        const vty = self.inferExprType(value_node);
        const v_is_product = vty != .unresolved and !vty.isBuiltin() and self.module.types.productLen(vty) != null;
        const v_is_failable = vty != .unresolved and !vty.isBuiltin() and self.module.types.get(vty) == .failable;
        if (vty != .unresolved and !v_is_product and !v_is_failable) {
            diags.addFmt(.err, value_node.span, "this function returns {d} values — return them as `return a, b`, not a single value", .{value_count});
        }
    }
}

/// Permute a FULLY-NAMED multi-return tuple literal (`return b = …, a = …`) so
/// its elements line up with the function's return slots BY NAME, returning a
/// fresh reordered `tuple_literal`. Positional / mixed lists, non-tuple returns,
/// and arity mismatches (diagnosed in `validateMultiReturn`) pass through
/// unchanged. Diagnoses a name that matches no slot, a duplicate, or a missing
/// value slot — returning the original node after diagnosing (the build aborts
/// via `hasErrors`, so the unpermuted node never reaches run time).
fn reorderNamedReturn(self: *Lowering, value_node: *const Node, ret_ty: TypeId) *const Node {
    if (value_node.data != .tuple_literal) return value_node;
    if (ret_ty.isBuiltin()) return value_node;
    const slot_names = productSlotNames(self, ret_ty) orelse return value_node;
    const els = value_node.data.tuple_literal.elements;
    if (els.len == 0) return value_node;
    // Reorder only a FULLY-named list; positional/mixed keeps positional order.
    for (els) |e| if (e.name == null) return value_node;
    const is_failable = self.errorChannelOf(ret_ty) != null;
    const fields_len = if (is_failable)
        (multiReturnValueCount(self, ret_ty) orelse return value_node) + 1
    else
        (multiReturnValueCount(self, ret_ty) orelse return value_node);
    const value_count = if (is_failable) fields_len - 1 else fields_len;
    // Two accepted shapes (anything else is an arity error diagnosed by
    // `validateMultiReturn` — pass through): the VALUE-ONLY list (one element per
    // value slot, the ergonomic `return a = …, b = …` form) and the FULL-TUPLE
    // list (a trailing element for the error slot too, `els.len == fields_len`).
    // BOTH must be reordered/validated — otherwise a fully-named full-tuple
    // failable return silently lands values positionally. `match_count` slots
    // participate; the error slot (when present) joins by its own slot name.
    const match_count = els.len;
    if (match_count != value_count and match_count != fields_len) return value_node;
    if (match_count > slot_names.len) return value_node;

    // Validate element names FIRST (clearer diagnostics than a downstream
    // "missing slot"): every name must match a participating slot, no duplicates.
    for (els, 0..) |e, ei| {
        const en = e.name.?;
        var matches_slot = false;
        var s: usize = 0;
        while (s < match_count) : (s += 1) {
            const sn = self.module.types.getString(slot_names[s]);
            if (sn.len != 0 and std.mem.eql(u8, en, sn)) {
                matches_slot = true;
                break;
            }
        }
        if (!matches_slot) {
            if (self.diagnostics) |d| d.addFmt(.err, value_node.span, "named return element '{s}' does not name any return slot", .{en});
            return value_node;
        }
        for (els[ei + 1 ..]) |e2| {
            if (std.mem.eql(u8, en, e2.name.?)) {
                if (self.diagnostics) |d| d.addFmt(.err, value_node.span, "named return element '{s}' is given more than once", .{en});
                return value_node;
            }
        }
    }
    // All names are distinct participating-slot names and arity matches, so the
    // mapping is a bijection: every slot has exactly one matching element.
    const reordered = self.alloc.alloc(ast.TupleElement, match_count) catch return value_node;
    var slot: usize = 0;
    while (slot < match_count) : (slot += 1) {
        const sn = self.module.types.getString(slot_names[slot]);
        var filled = false;
        for (els) |e| {
            if (std.mem.eql(u8, e.name.?, sn)) {
                reordered[slot] = e;
                filled = true;
                break;
            }
        }
        // Validation above guarantees a bijection, so every slot is filled. If a
        // slot is somehow unmatched (e.g. an empty/unnamed slot in a full-tuple
        // form), bail rather than lower an uninitialized element.
        if (!filled) return value_node;
    }

    const node = self.alloc.create(Node) catch return value_node;
    node.* = .{ .span = value_node.span, .data = .{ .tuple_literal = .{ .elements = reordered } } };
    return node;
}

/// Diagnose a value-less `return` (`return;`, or a bare `return` a line break
/// ended) in a function whose return type demands a value. Two shapes legitimately
/// return nothing: a `-> void` body, and a PURE failable (`-> !` / `-> !Named`,
/// whose whole return IS the error channel) where `return;` is the success exit.
/// Everything else — a plain `-> T`, a value-carrying `-> (T…, !)`, a named
/// multi-return — has slots to fill, and without this the `ret void` reaches the
/// LLVM verifier as "Function return type does not match operand type".
fn rejectValuelessReturn(self: *Lowering, span: ast.Span) void {
    const ret_ty: TypeId = self.effectiveReturnType() orelse return;
    if (ret_ty == .void or ret_ty == .noreturn or ret_ty == .unresolved) return;
    if (!ret_ty.isBuiltin() and self.module.types.get(ret_ty) == .@"error") return;
    if (self.diagnostics) |d| {
        d.addFmt(.err, span, "function returns '{s}' but this `return` carries no value — return a value of that type", .{self.formatTypeName(ret_ty)});
    }
}

/// Measure a value a return-position callable binder's body hands back against
/// the routine's answer for it: a body returns ONE type, so an exit of another
/// is reported. The binder stays pending so each exit types its value from the
/// bound's signature.
fn checkCallableReturn(self: *Lowering, ret_val: Ref) void {
    const binder = self.pending_callable_return orelse return;
    const fixed = self.fixed_callable_ret orelse return;
    const ty = self.builder.getRefType(ret_val);
    if (ty == .unresolved or ty == .void) return;
    if (ty != fixed) reportSecondCallableReturn(self, binder, fixed, ty);
}

fn reportSecondCallableReturn(self: *Lowering, binder: *const Node, fixed: TypeId, got: TypeId) void {
    const d = self.diagnostics orelse return;
    const name = binder.data.type_expr.name;
    const id = d.addFmtId(.err, binder.span, "'${s}' is the callable this body hands back, and this body hands back two: '{s}' and '{s}'", .{
        name, self.formatTypeName(fixed), self.formatTypeName(got),
    });
    d.addHelpFmt(id, binder.span, null, "one literal on two paths is one type; two literals are two types — erase both with 'mem.closure(...)' to hand back one", .{});
}

pub fn lowerReturn(self: *Lowering, rs: *const ast.ReturnExpr, span: ast.Span) void {
    if (rs.value == null) rejectValuelessReturn(self, span);
    if (rs.value) |val| {
        if (val.data == .identifier and self.isPackName(val.data.identifier.name)) {
            _ = self.diagPackAsValue(val.data.identifier.name, val.span, .return_value);
            return;
        }
        // Validate a multi-value return against the slots THIS body returns
        // through: arity, a bare value where multiple are required, and
        // named-element/slot agreement. Catches silent garbage (`return 5` for
        // `-> (i64, i64)`) and silently-wrong named returns (`return b = …,
        // a = …` ignoring names).
        if (self.effectiveReturnType()) |slots_ty| self.validateMultiReturn(val, slots_ty);
    }
    // Set target_type to function return type so null_literal etc. get the right type.
    // When inlining a comptime body, the *inlined* fn's declared return type wins
    // over the caller's — otherwise `return 42` inside a `-> i64` body lowered into
    // a `-> i32` caller would coerce 42 to i32 before storing into the i64 slot.
    const old_target = self.target_type;
    const ret_ty_for_target: TypeId = self.effectiveReturnType() orelse TypeId.i64;
    // A value-carrying failable (`-> (T..., !)`) returns its VALUE part and
    // the success error slot (0) is appended by lowerFailableSuccessReturn.
    // Resolve a BARE returned value against that value type, NOT the failable
    // tuple: a bare enum literal `.variant` resolves its tag against
    // `target_type`, and against the tuple it matches no variant (tag 0) and
    // is stamped with the tuple type — which the success-return path then
    // mistakes for a forwarded full tuple, dropping the appended `0` slot.
    // An explicit full failable tuple return (`return v..., e`) keeps the
    // full-tuple target so its trailing error element resolves against the
    // error set; it is then forwarded as-is. Applies to the inlined
    // comptime-body return path too (iri.ret_ty is the failable tuple there).
    const target_for_value = self.failableReturnTarget(ret_ty_for_target, rs.value);
    if (target_for_value != .void) self.target_type = target_for_value;
    // An inferred return preserves the value's shape; a callable binder supplies only its signature.
    const ret_demand: ?Lowering.DemandScope = if (self.pending_callable_return != null or
        (self.current_fn_decl != null and lower_returns.valueAnswersReturn(self, self.current_fn_decl.?)))
        self.enterDemand(returnDemand(self, target_for_value))
    else
        null;
    // A `return <expr>` for a value-returning function is a VALUE position, just
    // like a `:=`/`=` RHS or a call argument: an `if`/`match`/block operand must
    // produce a value (a phi'd merge), not be demoted to a statement whose result
    // is dropped. Force value-mode so `return if c { 7 } else { return -1; }`
    // lowers the live `{7}` arm into the merge phi instead of collapsing to a
    // void statement-`if` that returns 0. The ambient flag is
    // unreliable here — a trailing arm's `produces_value` leaks up through the
    // parser (`last_stmt_produces_value`), so a diverging vs live arm alone would
    // flip it. A void return carries no value, so leave the flag clear for it (a
    // no-`else` guard-`if` in a `-> void`/`-> !` body must stay a statement).
    const saved_fbv_ret = self.force_block_value;
    const ret_is_void = ret_ty_for_target == .void;
    if (rs.value != null and !ret_is_void) self.force_block_value = true;
    // Evaluate return value first (before defers). A fully-named multi-return
    // list is permuted to slot order by name (`return b = …, a = …`) before
    // lowering — `reorderNamedReturn` is a no-op for positional / non-tuple
    // returns and for the inline-comptime case (ret_ty_for_target carries the
    // right tuple either way).
    const ret_val = if (rs.value) |val| blk: {
        const ordered = reorderNamedReturn(self, val, ret_ty_for_target);
        break :blk if (self.errorChannelOf(ret_ty_for_target) != null)
            self.lowerMarkedExpr(ordered, false)
        else
            self.lowerExpr(ordered);
    } else null;
    if (ret_demand) |d| d.restore();
    if (ret_val) |rv| {
        // `return process.exit(0);` never returns: the operand took control where
        // it stands, so no defer, coercion or exit follows it.
        if (expressionDiverged(self, rv)) {
            self.force_block_value = saved_fbv_ret;
            self.target_type = old_target;
            return;
        }
        if (self.rejectBlockReturn(self.builder.getRefType(rv), rs.value.?.span)) return;
    }
    self.force_block_value = saved_fbv_ret;
    self.target_type = old_target;
    if (ret_val) |rv| checkCallableReturn(self, rv);

    // Emit ALL pending defers for THIS function in LIFO order before the exit.
    // An inlined body drains only to its own base, so a caller defer that
    // happens to precede the inline call does not fire here.
    emitDefers(self, self.func_defer_base);

    // The exit is typed by the body being lowered — the INLINED fn's declared
    // return type while inlining, the real function's otherwise. Neither
    // present means there is no function to return from, so the shape of the
    // written return decides: `i64` with a value, `void` without.
    const exit_ty: TypeId = self.effectiveReturnType() orelse
        (if (ret_val != null) TypeId.i64 else TypeId.void);

    if (ret_val) |ref| {
        if (exit_ty == .void) {
            // The value expression was evaluated for its side effects.
            emitBodyExit(self, null, exit_ty, .return_like);
        } else if (!exit_ty.isBuiltin() and self.module.types.get(exit_ty) == .failable) {
            // Value-carrying failable `-> (T..., !)`: the user returns the
            // value part; the compiler appends the success error slot (0).
            self.lowerFailableSuccessReturn(ref, exit_ty, rs.value.?.span);
        } else if (!exit_ty.isBuiltin() and self.module.types.get(exit_ty) == .@"error") {
            // PURE failable (`-> !` / `-> !Named`, ret type IS the error set)
            // returning a value: a `void` value (`return try g();`) is the
            // success, as a bare `return;` is. Any other value takes the
            // pure→pure forward path. Set compat is checked; a value-carrying
            // failable result is rejected, as its value slots have nowhere to go.
            if (self.builder.getRefType(ref) == .void)
                emitBodyExit(self, null, exit_ty, .return_like)
            else
                retPureFailable(self, ref, exit_ty, rs.value.?.span);
        } else {
            // Coerce return value to match the return type (e.g., ?i32 → i32).
            // Reject an un-coercible value instead of bit-welding
            // it into the return slot; on failure skip the coerce (the build
            // aborts via hasErrors before this ret could run).
            const val_ty = self.builder.getRefType(ref);
            const coerced = if (self.checkReturnable(ref, val_ty, exit_ty, rs.value.?.span))
                self.coerceToType(ref, val_ty, exit_ty)
            else
                ref;
            emitBodyExit(self, coerced, exit_ty, .return_like);
        }
    } else {
        // A bare `return;` carries nothing; what that MEANS for the exit — a
        // void return, or a pure failable's success tag — the emitter owns.
        emitBodyExit(self, null, exit_ty, .return_like);
    }
}

/// The ROOT identifier of an assignment-target chain (`K[0].x` → "K",
/// `WHITE.r` → "WHITE"). A deref along the chain (`p.*`, `p.*[i]`) breaks
/// it — writing through a pointer VALUE is not a write to the named root.
fn assignmentRootIdent(self: *Lowering, target: *const Node) ?[]const u8 {
    var n = target;
    while (true) {
        switch (n.data) {
            .identifier => |id| return id.name,
            .index_expr => |ie| n = ie.object,
            .field_access => |fa| n = fa.object,
            .call => n = (self.fieldCall(n) orelse return null).args[0],
            else => return null,
        }
    }
}

/// True when `root` names a module CONSTANT from the current source —
/// a const-flagged global (array/struct consts, @run consts) or a
/// module value const. Locals shadow (caller checks scope first).
pub fn rootIsConstant(self: *Lowering, root: []const u8) bool {
    switch (self.selectGlobalAuthor(root)) {
        .resolved => |g| if (self.module.globals.items[g.id.index()].is_const) return true,
        else => {},
    }
    return switch (self.selectModuleConst(root)) {
        .resolved, .own_opaque => true,
        .not_a_const, .ambiguous, .none => false,
    };
}

/// Enclosing-local write guard, shared by
/// lowerAssignment and lowerMultiAssign: peel the target chain (`arr[0]`,
/// `p.v`, `px.*`, and nestings — deref INCLUDED, unlike assignmentRootIdent:
/// writing through an enclosing pointer VALUE still requires reading that
/// enclosing local) to its base identifier; a base reachable only across a
/// nested-fn boundary is the ENCLOSING function's storage, which a static
/// nested `::` fn has no env to reach. Diagnose and return true (caller skips
/// the store). Belt-and-braces over the boundary-guarded lvalue helpers
/// (getExprAlloca / lowerExprAsPtr) — this catches the shape at the statement
/// level with the whole target as the span, and covers the multi-assign ident
/// arm (a direct `scope.lookup` store that silently no-op'd into the dead
/// alloca).
pub fn diagEnclosingRootWrite(self: *Lowering, target: *const Node) bool {
    var root = target;
    peel: while (true) {
        switch (root.data) {
            .index_expr => |ie| root = ie.object,
            .field_access => |fa| root = fa.object,
            .call => root = (self.fieldCall(root) orelse break :peel).args[0],
            .deref_expr => |de| root = de.operand,
            else => break :peel,
        }
    }
    if (root.data != .identifier) return false;
    const scope = self.scope orelse return false;
    const sb = scope.lookupBoundary(root.data.identifier.name);
    if (sb.crossed == .none or self.constantAcross(sb)) return false;
    _ = self.crossedBinding(root.data.identifier.name, target.span, sb, .unresolved);
    return true;
}

/// Root-const write guard, shared by lowerAssignment and
/// lowerMultiAssign (the multi-assign member/index arms bypassed
/// it and wrote through `::` struct consts): when `target`'s chain roots at a
/// module CONSTANT not shadowed by a local, diagnose and return true (the
/// caller skips the store). A deref along the chain breaks the walk
/// (`assignmentRootIdent`) — writing through a pointer VALUE is not a write
/// to the named root, so `CONST_PTR.* = v` stays accepted in both forms.
pub fn diagConstRootWrite(self: *Lowering, target: *const Node) bool {
    var projection = target;
    while (true) {
        switch (projection.data) {
            .call => {
                const c = self.fieldCall(projection) orelse break;
                if (diagnoseQualifiedStoreVerdict(self, selectQualifiedGlobalStoreTarget(self, c.args[0]))) return true;
                projection = c.args[0];
            },
            .field_access => |fa| projection = fa.object,
            .index_expr => |ie| projection = ie.object,
            else => break,
        }
    }
    const root = constantRoot(self, target) orelse return false;
    if (self.diagnostics) |d|
        d.addFmt(.err, target.span, "cannot assign through constant '{s}' — constants are immutable (use a '=' global or a local copy for mutable data)", .{root});
    return true;
}

/// The module constant `target`'s chain roots at, unless a local shadows it
/// or a deref breaks the chain (`assignmentRootIdent`).
pub fn constantRoot(self: *Lowering, target: *const Node) ?[]const u8 {
    const root = assignmentRootIdent(self, target) orelse return null;
    if (self.scope) |s| {
        if (s.lookup(root) != null) return null;
    }
    return if (rootIsConstant(self, root)) root else null;
}

/// Context-root write guard, shared by lowerAssignment and lowerMultiAssign:
/// an assignment whose target chain roots at the ambient `context` WITHOUT
/// crossing a pointer hop writes the Context storage itself — but the context
/// is immutable within its scope; only `push` installs new field values.
/// Diagnose and return true (the caller skips the store). A chain that
/// dereferences into pointee memory stays allowed: a pointer
/// field along the chain (`context.s.n = 5`), an explicit deref, or indexing
/// a slice/string field's backing data.
pub fn diagContextRootWrite(self: *Lowering, target: *const Node) bool {
    if (!self.implicit_ctx_enabled or self.current_ctx_ref == Ref.none) return false;
    var node = target;
    while (true) {
        const obj = switch (node.data) {
            .field_access => |fa| fa.object,
            .index_expr => |ie| ie.object,
            .call => (self.fieldCall(node) orelse return false).args[0],
            else => return false,
        };
        if (obj.data == .deref_expr) return false;
        if (obj.data == .identifier) {
            if (!std.mem.eql(u8, obj.data.identifier.name, "context")) return false;
            // A local named `context` shadows the builtin — ordinary paths own it.
            if (self.scope) |s| {
                if (s.lookup("context") != null) return false;
            }
            if (self.diagnostics) |d| {
                if (node.data == .field_access) {
                    const f = node.data.field_access.field;
                    d.addFmt(.err, target.span, "cannot assign to context field '{s}' — the context is immutable within its scope; override it for a block with `push .{{ {s} = ... }}` (writing through a pointer field's pointee is allowed)", .{ f, f });
                } else {
                    d.addFmt(.err, target.span, "cannot assign into the context — it is immutable within its scope; override it for a block with `push .{{ ... }}`", .{});
                }
            }
            return true;
        }
        // A hop that dereferences into pointee memory ends the context-rooted
        // walk: a pointer object auto-derefs, and indexing a slice or string
        // targets its backing data, not the context storage.
        const ty = self.inferExprType(obj);
        switch (self.module.types.get(ty)) {
            .pointer => return false,
            .slice => if (node.data == .index_expr) return false,
            else => {},
        }
        node = obj;
    }
}

/// Storage-less root of a member/element chain, as `storageRootName` names it.
const NonstoreRoot = struct {
    name: []const u8,
    binding: Binding,
};

fn nonstoreRootOf(self: *Lowering, target: *const Node) ?NonstoreRoot {
    const scope = self.scope orelse return null;
    const name = storageRootName(self, target) orelse return null;
    const scoped = scope.lookupBoundary(name);
    if (scoped.crossed != .none and !self.constantAcross(scoped)) return null;
    const b = scoped.binding orelse return null;
    if (b.is_alloca or b.is_ref_capture) return null;
    return .{ .name = name, .binding = b };
}

/// The root identifier of a member, element or force-unwrap chain that
/// addresses the root's own storage. Null when a hop addresses pointee memory
/// instead: an explicit deref, a pointer-typed identifier or force-unwrap (its
/// value is the address), or indexing a pointer/slice/string. A pointer-typed
/// field of the root (`h.p` in `h.p.n`) is still the root — GEP needs the
/// root's address. An untyped string constant's bytes are the constant itself,
/// so indexing one keeps the root.
fn storageRootName(self: *Lowering, target: *const Node) ?[]const u8 {
    var node = target;
    while (true) {
        const obj = switch (node.data) {
            .field_access => |fa| fa.object,
            .index_expr => |ie| ie.object,
            .call => (self.fieldCall(node) orelse return null).args[0],
            .force_unwrap => |fu| fu.operand,
            else => return null,
        };
        if (obj.data == .deref_expr) return null;
        const ty = self.inferExprType(obj);
        switch (self.module.types.get(ty)) {
            .pointer => if (obj.data == .identifier or obj.data == .force_unwrap or node.data == .index_expr) return null,
            .slice => if (node.data == .index_expr and self.untypedString(obj) == null) return null,
            else => {},
        }
        if (obj.data == .identifier) return obj.data.identifier.name;
        node = obj;
    }
}

/// Whether a write through an element of array `node` reaches storage `node`
/// names, rather than the context or the copy a binding with no storage of
/// its own holds.
pub fn elementWriteReachesStorage(self: *Lowering, node: *const Node) bool {
    const name = if (node.data == .identifier) node.data.identifier.name else storageRootName(self, node) orelse return true;
    if (self.scope) |scope| {
        if (scope.lookup(name)) |b| return b.is_alloca;
    }
    return !(self.implicit_ctx_enabled and std.mem.eql(u8, name, "context"));
}

/// Records the local whose storage `target` writes or hands out by address:
/// the identifier itself, or the root of a chain `storageRootName` names.
pub fn noteStorageWrite(self: *Lowering, target: *const Node) void {
    const name = if (target.data == .identifier) target.data.identifier.name else storageRootName(self, target) orelse return;
    const scope = self.scope orelse return;
    const id = scope.bindingId(name) orelse return;
    self.written_bindings.put(self.alloc, id, {}) catch @panic("out of memory");
}

/// Nonstore-root write guard, shared by lowerAssignment, lowerMultiAssign and
/// the pre-decrement path: a member/element target whose chain roots at a
/// scope binding with NO storage — a by-value `for` capture, a match payload,
/// a catch binding, a pack-element alias, a local `::` const — writes into a
/// read-only copy. The ident arms reject the bare `x = v` spelling; this
/// rejects `x.f = v` / `x[i] = v` / `h.p.n = v`, which GEPs a value base with
/// no aggregate to address. A chain that addresses pointee memory writes
/// shared storage rather than the copy and stays allowed: an explicit deref,
/// a pointer-typed root, or indexing a pointer/slice/string. A binding
/// reached ACROSS a nested-fn/lambda boundary belongs to
/// diagEnclosingRootWrite. A binding of a recovery value is no such root: a
/// write through it lowers as an ordinary write, so its index and member are
/// checked, and its place and store are recovery values.
pub fn diagNonstoreRootWrite(self: *Lowering, target: *const Node) bool {
    const root = nonstoreRootOf(self, target) orelse return false;
    if (self.isRecovery(root.binding.ref)) return false;
    diagNonstoreBindingAssign(self, target.span, root.name, root.binding, .member);
    return true;
}

/// The binding a member or element chain roots at, when it binds a recovery
/// value.
pub fn recoveryRoot(self: *Lowering, target: *const Node) ?Binding {
    const root = nonstoreRootOf(self, target) orelse return null;
    return if (self.isRecovery(root.binding.ref)) root.binding else null;
}

/// `--x` on a target that names no slot: a literal, an accessor property, a
/// runtime-index field view — everything `resolveMutablePlace` answers null for.
/// A target whose resolution reported an error after `errors_before` was
/// counted is not reported again.
pub fn diagDecrementTarget(self: *Lowering, ty: TypeId, span: ast.Span, errors_before: usize) Ref {
    if (self.diagnostics) |d| {
        if (d.errorCount() == errors_before) d.add(.err, "pre-decrement needs an addressable storage place", span);
    }
    return self.poison(ty);
}

pub fn diagDecrementNonInteger(self: *Lowering, ty: TypeId, span: ast.Span) Ref {
    if (self.diagnostics) |d|
        d.addFmt(.err, span, "pre-decrement needs an integer target; got '{s}'", .{self.formatTypeName(ty)});
    return self.poison(ty);
}

/// Which spelling of a write reached a non-storable binding: the binding
/// itself (`x = v`), a member/element of it (`x.f = v`, `x[i] = v`), or
/// taking the address of a member (`*x.f`). Only the write-back hints
/// differ — a by-ref capture writes its member directly, so the `.*`
/// spelling belongs to `.whole` alone.
const WriteForm = enum { whole, member, address };

/// Shape-aware diagnostic for an assignment whose target is a NON-ALLOCA
/// scope binding — a name that resolves but has no storable slot. Shared by
/// lowerAssignment's ident arm, lowerMultiAssign's ident arm, the
/// root-write guard for member/element targets, and lowerExprAsPtr for
/// address-of of a member. A store that
/// lands here reaches neither a container nor the binding's own copy, so it
/// must not be dropped silently. The binding's `origin` picks the message:
/// - by-ref capture       → write through it (`x.* = ...`)
/// - local `::` const     → constant-family message (a const is not a capture)
/// - comptime parameter   → copy-into-a-`:=`-local (the call fixes its value)
/// - for-loop element     → `*x` write-back hint (container storage exists)
/// - range index / match payload / catch binding / pack alias
///                        → copy-into-a-`:=`-local only (per specs.md
///                          §loops/captures these have no container storage
///                          to write back into — a `*x` hint would be a lie)
/// - `.other`             → generic non-storable-binding message
/// A binding of a recovery or wait value, or one typed `.unresolved`, follows
/// an earlier diagnostic (e.g. `y := xs` where `xs` is a pack); it stays
/// silent rather than cascade a second error off one root cause.
fn diagNonstoreBindingAssign(self: *Lowering, span: ast.Span, name: []const u8, b: Binding, form: WriteForm) void {
    const d = self.diagnostics orelse return;
    if (b.ty == .unresolved or self.isRecovery(b.ref)) return;
    if (b.is_ref_capture) {
        d.addFmt(.err, span, "cannot assign to by-ref capture '{s}' directly — write through it with '{s}.* = ...'", .{ name, name });
        return;
    }
    const verb = switch (form) {
        .whole => "assign to",
        .member => "assign through",
        .address => "take the address through",
    };
    switch (b.origin) {
        .local_const => d.addFmt(.err, span, "cannot {s} constant '{s}' — a '::' declaration is immutable; use ':=' to declare a mutable local", .{ verb, name }),
        .comptime_param => d.addFmt(.err, span, "cannot {s} comptime parameter '{s}' — the call fixes its value; copy it into a `:=` local to mutate", .{ verb, name }),
        .for_element => switch (form) {
            .whole => d.addFmt(.err, span, "cannot assign to immutable capture '{s}' — it is a by-value copy of the element; capture by reference with '*{s}' and write '{s}.* = ...' to modify the container, or copy it into a `:=` local to mutate", .{ name, name, name }),
            .member, .address => d.addFmt(.err, span, "cannot {s} immutable capture '{s}' — it is a by-value copy of the element; capture by reference with '*{s}' to write into the container, or copy it into a `:=` local to mutate", .{ verb, name, name }),
        },
        .range_index => d.addFmt(.err, span, "cannot {s} immutable capture '{s}' — a range/index position has no storage to write back into; copy it into a `:=` local to mutate", .{ verb, name }),
        .match_payload => d.addFmt(.err, span, "cannot {s} immutable capture '{s}' — a match payload binding is a read-only copy of the variant's payload; copy it into a `:=` local to mutate", .{ verb, name }),
        .catch_err => d.addFmt(.err, span, "cannot {s} immutable capture '{s}' — a catch error binding is read-only; copy it into a `:=` local to mutate", .{ verb, name }),
        .pack_elem_alias => d.addFmt(.err, span, "cannot {s} immutable capture '{s}' — a pack-element alias is read-only; copy it into a `:=` local to mutate", .{ verb, name }),
        .reflected_member_alias => d.addFmt(.err, span, "cannot {s} immutable capture '{s}' — a reflected member is read-only; copy it into a `:=` local to mutate", .{ verb, name }),
        .other => d.addFmt(.err, span, "cannot {s} '{s}' — it names a binding with no storable location; copy it into a `:=` local to mutate", .{ verb, name }),
        .void_local => d.addFmt(.err, span, "cannot {s} '{s}' — it holds a 'void' value, which has no storage; only `=` of a 'void' value writes it", .{ verb, name }),
    }
}

/// Outcome of attempting a store through a qualified module-alias member
/// target (`lib.g = v`, `lib.g += v`). `not_applicable` means the base is
/// NOT a namespace alias — the caller falls through to its ordinary
/// field-store path. `handled` means the store was emitted OR a clean
/// diagnostic was produced (const/fn/unresolved target); the caller stops.
const QualifiedStore = enum { not_applicable, handled };

/// Exact mutable-global slot selected from a complete qualified lvalue before
/// its RHS is lowered. `field` is present for `a.b.GLOBAL.member`; otherwise the
/// slot is the global itself. Carrying this descriptor through the store keeps
/// target typing and final emission on the same author/field identity.
const QualifiedGlobalStoreTarget = struct {
    const Field = struct { name: []const u8, index: u32, ty: TypeId };

    global: program_index_mod.GlobalInfo,
    member: []const u8,
    field: ?Field = null,

    fn valueType(self: QualifiedGlobalStoreTarget) TypeId {
        return if (self.field) |f| f.ty else self.global.ty;
    }
};

/// Complete pre-RHS verdict for a namespace-qualified assignment target.
/// Once a namespace path is proved, every failure is terminal and may not
/// fall through to ordinary field lowering after the RHS has run.
const QualifiedGlobalStoreVerdict = union(enum) {
    not_applicable,
    target: QualifiedGlobalStoreTarget,
    missing: struct { namespace: []const u8, member: []const u8, span: ast.Span },
    ambiguous: struct { alias: Lowering.AmbiguousQualified, span: ast.Span },
    immutable: struct { name: []const u8, span: ast.Span },
    non_lvalue: struct { name: []const u8, span: ast.Span, is_function: bool },
    private_field: struct { name: []const u8, span: ast.Span },
};

fn qualifiedStorePathSpan(node: *const Node, path: []const u8, part: []const u8) ast.Span {
    const off = @intFromPtr(part.ptr) - @intFromPtr(path.ptr);
    const logical_end = @min(path.len, off + part.len);
    const source_width: usize = node.span.end -| node.span.start;
    return .{
        .start = node.span.start,
        .end = node.span.start + @as(u32, @intCast(@min(source_width, logical_end))),
    };
}

fn qualifiedStoreTerminalSpan(node: *const Node, member: []const u8) ast.Span {
    const width: u32 = @intCast(@min(member.len, node.span.end -| node.span.start));
    return .{ .start = node.span.end - width, .end = node.span.end };
}

fn selectedQualifiedGlobal(self: *Lowering, selected: Lowering.QualifiedMember) ?program_index_mod.GlobalInfo {
    return self.authorGlobal(selected.author);
}

/// Diagnostic-free preselection for a namespace-qualified mutable global. It
/// proves every namespace edge, selects the exact authored slot, and retains
/// invalid/ambiguous/immutable outcomes for diagnosis before RHS evaluation.
fn selectQualifiedGlobalStoreTarget(self: *Lowering, node: *const Node) QualifiedGlobalStoreVerdict {
    if (node.data != .field_access) return .not_applicable;
    const fa = node.data.field_access;
    const full_path = self.qualifiedTypeName(node) orelse return .not_applicable;

    const root_end = std.mem.indexOfScalar(u8, full_path, '.') orelse {
        self.alloc.free(full_path);
        return .not_applicable;
    };
    if (self.identifierBindsVisibleValue(full_path[0..root_end])) {
        self.alloc.free(full_path);
        return .not_applicable;
    }

    var selected: Lowering.QualifiedMember = undefined;
    var nested_field: ?[]const u8 = null;
    switch (self.qualifiedMemberVerdict(full_path)) {
        .selected => |sel| selected = sel,
        .missing => |m| return .{ .missing = .{
            .namespace = m.namespace,
            .member = m.member,
            .span = qualifiedStorePathSpan(node, full_path, m.member),
        } },
        .ambiguous => |alias| return .{ .ambiguous = .{
            .alias = alias,
            .span = qualifiedStorePathSpan(node, full_path, alias.name),
        } },
        .not_qualified => {
            const object_path = self.qualifiedTypeName(fa.object) orelse return .not_applicable;
            nested_field = fa.field;
            switch (self.qualifiedMemberVerdict(object_path)) {
                .selected => |sel| {
                    selected = sel;
                    self.alloc.free(object_path);
                },
                .not_qualified => {
                    self.alloc.free(object_path);
                    return .not_applicable;
                },
                .missing => |m| return .{ .missing = .{
                    .namespace = m.namespace,
                    .member = m.member,
                    .span = qualifiedStorePathSpan(fa.object, object_path, m.member),
                } },
                .ambiguous => |alias| return .{ .ambiguous = .{
                    .alias = alias,
                    .span = qualifiedStorePathSpan(fa.object, object_path, alias.name),
                } },
            }
        },
    }

    const diagnostic_name = full_path;
    const terminal = nested_field orelse selected.member;
    if (selected.author.raw == .const_decl) return .{ .immutable = .{
        .name = diagnostic_name,
        .span = qualifiedStoreTerminalSpan(node, terminal),
    } };
    if (selected.author.raw != .var_decl) return .{ .non_lvalue = .{
        .name = diagnostic_name,
        .span = qualifiedStoreTerminalSpan(node, terminal),
        .is_function = selected.author.raw == .fn_decl,
    } };

    var gi = selectedQualifiedGlobal(self, selected) orelse return .{ .non_lvalue = .{
        .name = diagnostic_name,
        .span = qualifiedStoreTerminalSpan(node, terminal),
        .is_function = false,
    } };
    gi.ty = self.selectedGlobalType(selected.author, gi);
    if (gi.id.index() < self.module.globals.items.len and self.module.globals.items[gi.id.index()].is_const) {
        return .{ .immutable = .{
            .name = diagnostic_name,
            .span = qualifiedStoreTerminalSpan(node, terminal),
        } };
    }

    var field: ?QualifiedGlobalStoreTarget.Field = null;
    if (nested_field) |field_name| {
        switch (self.lookupField(gi.ty, field_name)) {
            .private => return .{ .private_field = .{
                .name = field_name,
                .span = qualifiedStoreTerminalSpan(node, field_name),
            } },
            .hit => |h| field = .{ .name = field_name, .index = h.index, .ty = h.ty },
            .missing => return .{ .non_lvalue = .{
                .name = diagnostic_name,
                .span = qualifiedStoreTerminalSpan(node, field_name),
                .is_function = false,
            } },
        }
    }

    const stable_member = if (nested_field != null)
        switch (fa.object.data) {
            .field_access => |object_fa| object_fa.field,
            else => return .not_applicable,
        }
    else
        fa.field;
    self.alloc.free(full_path);
    return .{ .target = .{
        .global = gi,
        .member = stable_member,
        .field = field,
    } };
}

pub fn qualifiedGlobalHasStorage(self: *Lowering, node: *const Node) bool {
    return selectQualifiedGlobalStoreTarget(self, node) == .target;
}

fn diagnoseQualifiedStoreVerdict(self: *Lowering, verdict: QualifiedGlobalStoreVerdict) bool {
    switch (verdict) {
        .not_applicable, .target => return false,
        .missing => |m| if (self.diagnostics) |d|
            d.addFmt(.err, m.span, "namespace '{s}' has no member '{s}'", .{ m.namespace, m.member }),
        .ambiguous => |amb| if (self.diagnostics) |d|
            amb.alias.diagnose(d, amb.span),
        .immutable => |bad| if (self.diagnostics) |d|
            d.addFmt(.err, bad.span, "cannot assign to '{s}' — it is a constant, not a mutable global", .{bad.name}),
        .non_lvalue => |bad| if (self.diagnostics) |d| {
            if (bad.is_function)
                d.addFmt(.err, bad.span, "cannot assign to '{s}' — it is a function, not a mutable global", .{bad.name})
            else
                d.addFmt(.err, bad.span, "cannot assign to '{s}' — it is not a mutable global lvalue", .{bad.name});
        },
        .private_field => |bad| if (self.diagnostics) |d|
            d.addFmt(.err, bad.span, "field '{s}' is private to its declaring file", .{bad.name}),
    }
    return true;
}

/// Address of `field` on a namespace-qualified global `gi`. Pointer-typed
/// globals load the stored pointer (`global_get`) and GEP into the pointee;
/// value globals take `global_addr` and GEP into the global slot directly.
fn qualifiedGlobalFieldPtr(
    self: *Lowering,
    gi: program_index_mod.GlobalInfo,
    field_index: u32,
    field_ty: TypeId,
) Ref {
    const is_ptr = !gi.ty.isBuiltin() and self.module.types.get(gi.ty) == .pointer;
    const base = if (is_ptr)
        self.builder.emit(.{ .global_get = gi.id }, gi.ty)
    else
        self.builder.emit(.{ .global_addr = gi.id }, self.module.types.ptrTo(gi.ty));
    const struct_ty = if (is_ptr) self.module.types.get(gi.ty).pointer.pointee else gi.ty;
    return self.builder.structGepTyped(base, field_index, self.module.types.ptrTo(field_ty), struct_ty);
}

/// Emit a store through a preselected qualified-global slot. No name lookup is
/// performed here; target typing and the final write necessarily share the same
/// `GlobalId`/field descriptor.
fn lowerSelectedQualifiedGlobalStore(
    self: *Lowering,
    target: QualifiedGlobalStoreTarget,
    op: ast.Assignment.Op,
    val: Ref,
    val_span: ast.Span,
) void {
    if (target.field) |field| {
        const val_ty = self.builder.getRefType(val);
        if (op == .assign and !self.checkAssignable(val_ty, field.ty, val_span, "assign", field.name)) return;
        const ptr = qualifiedGlobalFieldPtr(self, target.global, field.index, field.ty);
        self.storeOrCompound(ptr, val, op, field.ty);
        return;
    }

    if (op == .assign) {
        const val_ty = self.builder.getRefType(val);
        if (val_ty != target.global.ty and val_ty != .void and target.global.ty != .void) {
            if (!self.checkAssignable(val_ty, target.global.ty, val_span, "assign", target.member)) return;
        }
        const store_val = if (val_ty != target.global.ty and val_ty != .void and target.global.ty != .void)
            self.coerceToType(val, val_ty, target.global.ty)
        else
            val;
        self.builder.emitVoid(.{ .global_set = .{ .global = target.global.id, .value = store_val } }, .void);
    } else {
        _ = self.lowerPlaceRmw(.{ .global = target.global }, op, val);
    }
}

/// Store through `alias.member = val` / `facade.inner.member = val` (or the
/// compound-assignment equivalents) where the complete prefix resolves to a
/// namespace target and `member` is one of that exact target's MUTABLE globals.
/// This is the write counterpart of the full-path module-member READ path in
/// `lowerFieldAccess` (expr.zig). Every nested namespace edge is proved under
/// the own-or-one-direct-flat carry rule before the terminal member is selected;
/// no dotted segment is stripped into a global bare-name lookup (issue 0325).
///
/// An ordinary target-owned intermediate deliberately remains a non-namespace
/// boundary: `alias.global.field = val` first selects the exact qualified
/// `alias.global`, then writes `field` through that global. A qualified CONST or
/// FUNCTION member is rejected cleanly (never silently dropped). `op == .assign`
/// for a plain store; a compound op loads-op-stores through the global's type.
///
/// `val` is the already-lowered RHS; `val_span` locates it for coercion
/// diagnostics. Returns `.not_applicable` (fall through) when the root is not a
/// namespace alias or is shadowed by an ordinary value/global binding.
fn tryLowerQualifiedGlobalStore(
    self: *Lowering,
    fa: ast.FieldAccess,
    op: ast.Assignment.Op,
    val: Ref,
    span: ast.Span,
    val_span: ast.Span,
) QualifiedStore {
    const full_node = Node{ .span = span, .data = .{ .field_access = fa } };
    const full_path = self.qualifiedTypeName(&full_node) orelse return .not_applicable;
    defer self.alloc.free(full_path);
    const root_end = std.mem.indexOfScalar(u8, full_path, '.') orelse return .not_applicable;
    const root = full_path[0..root_end];

    // A value binding or a same-named global SHADOWS a namespace alias — those
    // take the ordinary field-store path (mirrors the read-path guards).
    if (self.identifierBindsVisibleValue(root)) return .not_applicable;

    // Prefer the complete path: `facade.inner.GLOBAL`. When an ordinary member
    // stops namespace descent (`facade.inner.GLOBAL.field`), prove the complete
    // object prefix instead and retain only the final field as the lvalue tail.
    var object_path: ?[]const u8 = null;
    defer if (object_path) |path| self.alloc.free(path);
    var nested_field: ?[]const u8 = null;
    const selected: Lowering.QualifiedMember = switch (self.qualifiedMemberVerdict(full_path)) {
        .selected => |sel| sel,
        .missing => |m| {
            if (self.namespaceMissWaits(m)) return .handled;
            if (self.diagnostics) |d|
                d.addFmt(.err, span, "namespace '{s}' has no member '{s}'", .{ m.namespace, m.member });
            return .handled;
        },
        .ambiguous => |alias| {
            if (self.diagnostics) |d|
                alias.diagnose(d, span);
            return .handled;
        },
        .not_qualified => blk: {
            const path = self.qualifiedTypeName(fa.object) orelse return .not_applicable;
            object_path = path;
            const sel = switch (self.qualifiedMemberVerdict(path)) {
                .selected => |s| s,
                .missing => |m| {
                    if (self.namespaceMissWaits(m)) return .handled;
                    if (self.diagnostics) |d|
                        d.addFmt(.err, span, "namespace '{s}' has no member '{s}'", .{ m.namespace, m.member });
                    return .handled;
                },
                .ambiguous => |alias| {
                    if (self.diagnostics) |d|
                        alias.diagnose(d, span);
                    return .handled;
                },
                .not_qualified => return .not_applicable,
            };
            nested_field = fa.field;
            break :blk sel;
        },
    };
    const member = selected.member;
    const qualified_name = object_path orelse full_path;

    // Classify + resolve the member in the TARGET module's context — the alias
    // edge authorizes the reach, so visibility is judged as the target's own
    // name. Diagnostics that point at the ASSIGNMENT SITE (this file) must be
    // emitted with `current_source_file` RESTORED — DiagnosticList.addFmt
    // stamps the source file at EMIT time, so a message emitted while
    // switched renders the caller-file span against the TARGET module's text:
    // wrong file, and a garbage caret when the offset is past its EOF. That
    // rules out `resolveGlobalRef` here (it self-diagnoses the ambiguous /
    // not-visible outcomes INSIDE the switch): classify with
    // `selectGlobalAuthor` — which emits nothing — then restore, then
    // diagnose/store with correct attribution.
    const saved_src = self.lexicalContext();
    self.setAuthorContext(selected.author.id);
    const is_fn = self.selectedFunction(selected) != null;
    const is_const = !is_fn and rootIsConstant(self, member);
    var resolved: ?program_index_mod.GlobalInfo = null;
    var member_ambiguous = false;
    var member_not_visible = false;
    if (!is_fn and !is_const) {
        // Mirror resolveGlobalRef's outcome mapping, minus its diagnostics.
        if (self.lookupGlobal(member)) |gi| {
            switch (self.selectGlobalAuthor(member)) {
                .resolved => |g| resolved = g,
                .not_a_global => {},
                .ambiguous => member_ambiguous = true,
                .not_visible => member_not_visible = true,
                .untracked => resolved = gi,
            }
        }
    }
    self.restoreLexicalContext(saved_src);

    // A qualified FUNCTION member (`lib.some_fn = 3`) is not an lvalue.
    if (is_fn) {
        if (self.diagnostics) |d|
            d.addFmt(.err, span, "cannot assign to '{s}' — it is a function, not a mutable global", .{qualified_name});
        return .handled;
    }
    // A qualified CONST member (`lib.SOME_CONST = 3`) is immutable.
    if (is_const) {
        if (self.diagnostics) |d|
            d.addFmt(.err, span, "cannot assign to '{s}' — it is a constant, not a mutable global", .{qualified_name});
        return .handled;
    }

    // Mutable global of the target module → `global_set` (plain) or
    // load-op-store (compound).
    if (resolved) |gi| {
        if (nested_field) |field_name| {
            if (gi.id.index() < self.module.globals.items.len and self.module.globals.items[gi.id.index()].is_const) {
                if (self.diagnostics) |d| d.addFmt(.err, span, "cannot assign through constant global '{s}'", .{qualified_name});
                return .handled;
            }
            switch (self.mentionField(gi.ty, field_name, span)) {
                .private => return .handled,
                .hit => |h| {
                    const val_ty = self.builder.getRefType(val);
                    if (op == .assign and !self.checkAssignable(val_ty, h.ty, val_span, "assign", field_name)) return .handled;
                    const ptr = qualifiedGlobalFieldPtr(self, gi, h.index, h.ty);
                    self.storeOrCompound(ptr, val, op, h.ty);
                    return .handled;
                },
                .missing => {
                    if (self.diagnostics) |d| d.addFmt(.err, span, "field '{s}' not found on global '{s}'", .{ field_name, qualified_name });
                    return .handled;
                },
            }
        }
        if (op == .assign) {
            const val_ty = self.builder.getRefType(val);
            if (val_ty != gi.ty and val_ty != .void and gi.ty != .void) {
                // No coercion to the global's type — bit-mangle guard.
                if (!self.checkAssignable(val_ty, gi.ty, val_span, "assign", member)) return .handled;
            }
            const store_val = if (val_ty != gi.ty and val_ty != .void and gi.ty != .void)
                self.coerceToType(val, val_ty, gi.ty)
            else
                val;
            self.builder.emitVoid(.{ .global_set = .{ .global = gi.id, .value = store_val } }, .void);
        } else {
            _ = self.lowerPlaceRmw(.{ .global = gi }, op, val);
        }
        return .handled;
    }
    // The ambiguous / not-visible outcomes re-emit resolveGlobalRef's message
    // text here, AFTER the source-file restore, so the span renders against
    // the caller's file at the store site (not the target module's text).
    if (member_ambiguous) {
        if (self.diagnostics) |d|
            d.addFmt(.err, span, "'{s}' is ambiguous: it is declared in multiple flat-imported modules; qualify the reference or remove the duplicate import", .{member});
        return .handled;
    }
    if (member_not_visible) {
        if (self.diagnostics) |d|
            d.addFmt(.err, span, "'{s}' is not visible; @import the module that declares it", .{member});
        return .handled;
    }
    // The alias resolved but the member names nothing storable in the target
    // module — never a silent drop.
    if (self.diagnostics) |d|
        d.addFmt(.err, span, "unresolved '{s}' in assignment — no mutable global with this name in the imported module", .{qualified_name});
    return .handled;
}

/// Map a compound-assignment op to the binary op it folds with.
fn compoundAssignToBinaryOp(op: ast.Assignment.Op) ast.BinaryOp.Op {
    return switch (op) {
        .add_assign => .add,
        .sub_assign => .sub,
        .mul_assign => .mul,
        .div_assign => .div,
        .mod_assign => .mod,
        .and_assign => .bit_and,
        .or_assign => .bit_or,
        .xor_assign => .bit_xor,
        .shl_assign => .shl,
        .shr_assign => .shr,
        .assign => unreachable, // plain assign never reaches the rewrite
    };
}

/// Bind an already-lowered `Ref` (`val` of type `ty`) to a fresh, unspellable
/// (`$`-prefixed) local and return an identifier node that resolves to it. Lets
/// a synthesized accessor call reference a pre-computed receiver/value WITHOUT
/// re-lowering it — the basis for single-eval property writes. Null when there
/// is no scope to bind into.
fn bindSyntheticLocal(self: *Lowering, prefix: []const u8, val: Ref, ty: TypeId, span: ast.Span) ?*Node {
    const s = self.scope orelse return null;
    var namebuf: [48]u8 = undefined;
    const tmp = std.fmt.bufPrint(&namebuf, "${s}_{d}", .{ prefix, self.block_counter }) catch prefix;
    self.block_counter += 1;
    const owned = self.alloc.dupe(u8, tmp) catch return null;
    s.put(owned, .{ .ref = val, .ty = ty, .is_alloca = false });
    const id = self.alloc.create(Node) catch return null;
    id.* = .{ .span = span, .data = .{ .identifier = .{ .name = owned } } };
    return id;
}

/// Synthesize and lower `recv_obj.<setter-effective-name>(value_node)` — the
/// shared tail of every `@set` dispatch.
fn emitSetterCall(self: *Lowering, recv_obj: *Node, setter: *const ast.FnDecl, value_node: *Node, span: ast.Span) void {
    const callee = self.alloc.create(Node) catch return;
    callee.* = .{ .span = span, .data = .{ .field_access = .{ .object = recv_obj, .field = self.accessorEffName(setter) } } };
    const args = self.alloc.alloc(*Node, 1) catch return;
    args[0] = value_node;
    const syn_call = ast.Call{ .callee = callee, .args = args };
    _ = self.lowerCall(&syn_call);
}

/// `<fa> = <already-lowered val>` where `prop` is a `@set` property and the RHS
/// `Ref` was computed by the caller (the multi-assign path evaluates ALL RHS
/// values up front, so re-lowering would double-evaluate and break ordering).
/// Binds `val` to a synthetic local and dispatches the setter through it.
/// Returns true when it consumed the store (setter write, or a read-only
/// diagnostic for a `@get`-only property); false for an ordinary field.
fn tryLowerPropertyStore(self: *Lowering, fa: ast.FieldAccess, val: Ref, span: ast.Span) bool {
    var recv_ty = self.inferExprType(fa.object);
    if (!recv_ty.isBuiltin()) {
        const di = self.module.types.get(recv_ty);
        if (di == .pointer) recv_ty = di.pointer.pointee;
    }
    if (recv_ty.isBuiltin()) return false;
    const setter = self.getSetterFor(recv_ty, fa.field) orelse {
        if (self.getAccessorFor(recv_ty, fa.field) != null) {
            if (self.diagnostics) |d|
                d.addFmt(.err, span, "property '{s}' is read-only (no '@set')", .{fa.field});
            return true;
        }
        return false;
    };
    var recv_obj: *Node = fa.object;
    if (fa.object.data == .deref_expr) recv_obj = fa.object.data.deref_expr.operand;
    const val_id = bindSyntheticLocal(self, "prop_val", val, self.builder.getRefType(val), span) orelse return false;
    emitSetterCall(self, recv_obj, setter, val_id, span);
    return true;
}

/// `obj.prop = rhs` (or `obj.prop OP= rhs`) where `prop` is a `@set` property
/// accessor. Dispatches to the setter as `obj.prop$set(rhs)` — the write
/// counterpart of the `@get` read dispatch in `lowerFieldAccess`. Returns true
/// when it consumed the assignment (a real setter write, or a clean
/// read-only/write-only diagnostic); false to let normal field-store lowering
/// proceed (an ordinary field, or no property at all).
///
/// Must run BEFORE `lowerAssignment` lowers the RHS: a plain-assign setter call
/// lowers `rhs` itself (once, with the setter's value-param type as target), so
/// pre-lowering it here would double-evaluate.
fn tryLowerPropertyAssignment(self: *Lowering, asgn: *const ast.Assignment) bool {
    const fa = asgn.target.data.field_access;
    // Dereference the receiver type down to the struct that owns the accessor.
    var recv_ty = self.inferExprType(fa.object);
    if (!recv_ty.isBuiltin()) {
        const di = self.module.types.get(recv_ty);
        if (di == .pointer) recv_ty = di.pointer.pointee;
    }
    if (recv_ty.isBuiltin()) return false;

    const setter = self.getSetterFor(recv_ty, fa.field);
    const getter = self.getAccessorFor(recv_ty, fa.field);

    if (setter == null) {
        // No setter. A same-name `@get` (with no real field — getAccessorFor
        // guarantees a real field wins) means the property is read-only: reject
        // the write with a clear message rather than "field not found".
        if (getter != null) {
            if (self.diagnostics) |d|
                d.addFmt(.err, asgn.target.span, "property '{s}' is read-only (no '@set')", .{fa.field});
            return true;
        }
        return false; // ordinary field, or not a property → normal store path
    }

    // The receiver node the synthesized get/set dispatch on. An explicit-deref
    // receiver `(*p).prop` dispatches on the inner pointer `p` (auto-deref takes
    // the working path).
    var recv_obj: *Node = fa.object;
    if (fa.object.data == .deref_expr) recv_obj = fa.object.data.deref_expr.operand;

    // For a compound `OP=`, the receiver is read (via `@get`) AND written (via
    // `@set`), so it must be evaluated EXACTLY ONCE — otherwise a side-effecting
    // receiver (`next().prop += 1`) reads one object and writes another. Bind
    // the receiver's `*T` to a synthetic, unspellable local and dispatch both
    // the read and the write on it. (A plain assign's single setter call already
    // evaluates the receiver once, so it keeps using the original node.)
    if (asgn.op != .assign) {
        if (getter == null) {
            if (self.diagnostics) |d|
                d.addFmt(.err, asgn.target.span, "property '{s}' is write-only (no '@get'); compound assignment needs to read the current value", .{fa.field});
            return true;
        }
        // Evaluate the receiver once into a synthetic `*T` binding. `*T` receiver
        // → the pointer value itself; a `T` lvalue → its address (so the setter
        // mutates the original, not a copy). Guarded on a scope being present;
        // without one (e.g. a top-level init) fall back to the original node —
        // the receiver re-lowers, but functionality is preserved.
        if (self.scope != null) {
            var ptr_ty = self.inferExprType(recv_obj);
            const is_ptr = !ptr_ty.isBuiltin() and self.module.types.get(ptr_ty) == .pointer;
            const recv_ptr = if (is_ptr) self.lowerExpr(recv_obj) else self.lowerExprAsPtr(recv_obj);
            if (!is_ptr) ptr_ty = self.module.types.ptrTo(ptr_ty);
            if (bindSyntheticLocal(self, "prop_recv", recv_ptr, ptr_ty, asgn.target.span)) |id| recv_obj = id;
        }
    }

    // The value the setter receives. For a compound `OP=`: `(recv.prop) OP rhs`
    // — the read dispatches to the `@get` on the (now single-eval) receiver.
    var value_node: *Node = asgn.value;
    if (asgn.op != .assign) {
        const read_node = self.alloc.create(Node) catch return false;
        read_node.* = .{ .span = asgn.target.span, .data = .{ .field_access = .{ .object = recv_obj, .field = fa.field } } };
        const bin_node = self.alloc.create(Node) catch return false;
        bin_node.* = .{ .span = asgn.value.span, .data = .{ .binary_op = .{
            .op = compoundAssignToBinaryOp(asgn.op),
            .lhs = read_node,
            .rhs = asgn.value,
        } } };
        value_node = bin_node;
    }

    emitSetterCall(self, recv_obj, setter.?, value_node, asgn.target.span);
    return true;
}

/// Whether an assignment RHS needs `target_type` seeded from the LHS before
/// lowering. Shared by the field-access and deref target-type arms of
/// `lowerAssignment` so the two can't drift on which RHS shapes take the
/// target's type.
///
/// `null` / `---` (undef) carry NO type of their own — they take the store
/// slot's type from `target_type`. Without setting it to the target's type,
/// a leaked enclosing `target_type` (e.g. the function's return type while
/// lowering its body, decl.zig) reaches `constNull`/`constUndef` and builds
/// a WHOLE-STRUCT-typed null, emitting an oversized store that overruns the
/// slot and corrupts neighboring stack. Enum/struct/tuple
/// literals, branch arms, and `xx` casts resolve against it too. Skipped for
/// forms that would forward the type unchanged into method-call arg slots
/// (`resolveCallParamTypes` can't override target_type per-arg).
fn rhsNeedsTargetType(self: *Lowering, value: *const ast.Node) bool {
    if (program_index_mod.untypedConst(value, self)) |kind| if (kind != .string) return true;
    return switch (value.data) {
        .enum_literal, .struct_literal, .tuple_literal, .array_literal, .if_expr, .match_expr, .block, .unary_op, .binary_op, .null_literal, .undef_literal, .default_value => true,
        .call => |vc| vc.callee.data == .enum_literal,
        else => false,
    };
}

/// `formation_target` is the `@Init(T)` this statement's write fills, set only for
/// the one synthesized `dest.* = <source>` a formation mints. The RHS is lowered
/// before it is consulted, so nothing evaluated inside the source expression sees
/// it.
pub fn lowerAssignment(self: *Lowering, asgn: *const ast.Assignment, formation_target: ?TypeId) void {
    // Reassignment kills flow narrowing (specs.md §Flow-Sensitive
    // Narrowing): a fresh value may be null, so the name is not proven
    // present. Drop it from the narrowed set before lowering the store.
    if (asgn.target.data == .identifier) {
        self.killNarrowing(asgn.target.data.identifier.name);
    }
    defer if (asgn.target.data != .identifier) self.endExposedProofs();
    noteStorageWrite(self, asgn.target);

    // Writes through a constant are rejected at compile time:
    // the target chain's root naming a const global (array/struct consts,
    // @run consts) or a module value const cannot be stored to — an
    // unguarded store to a struct const bus-errors at runtime, and to a
    // scalar it silently misfires.
    if (diagConstRootWrite(self, asgn.target)) return;
    // Context-root write guard: the context is immutable within
    // its scope — only pointer-hop chains (pointee writes) may proceed.
    if (diagContextRootWrite(self, asgn.target)) return;
    // Nonstore-root write guard: a member/element write rooted at a storage-
    // less binding (by-value capture, match payload, pack-element alias,
    // local `::` const) lands in a read-only copy.
    if (diagNonstoreRootWrite(self, asgn.target)) return;
    // `@set` property accessor: `obj.prop = rhs` (or `OP=`) dispatches to the
    // setter as `obj.prop$set(rhs)`. Must run before the RHS is lowered below
    // (the synthesized call lowers it itself). Falls through for ordinary fields.
    if (asgn.target.data == .field_access) {
        if (tryLowerPropertyAssignment(self, asgn)) return;
    }

    // Resolve a namespace-qualified global lvalue before touching the RHS.
    // Target-directed literals must see this exact author's slot type, and
    // the eventual store must reuse the same GlobalId instead of resolving
    // the dotted spelling a second time after RHS lowering changed context.
    const qualified_store_verdict = selectQualifiedGlobalStoreTarget(self, asgn.target);
    if (diagnoseQualifiedStoreVerdict(self, qualified_store_verdict)) return;
    const qualified_store_target: ?QualifiedGlobalStoreTarget = switch (qualified_store_verdict) {
        .target => |target| target,
        .not_applicable => null,
        .missing, .ambiguous, .immutable, .non_lvalue, .private_field => unreachable,
    };

    // Set target_type from LHS for RHS lowering (enum literals, struct literals, etc.)
    const old_target = self.target_type;
    if (asgn.target.data == .identifier) {
        var found_local = false;
        if (self.scope) |scope| {
            if (scope.lookup(asgn.target.data.identifier.name)) |binding| {
                self.target_type = binding.ty;
                found_local = true;
            }
        }
        if (!found_local) {
            // Quiet author-aware lookup (type inference only; the store
            // site diagnoses ambiguity / visibility).
            if (self.lookupGlobal(asgn.target.data.identifier.name)) |gi| {
                switch (self.selectGlobalAuthor(asgn.target.data.identifier.name)) {
                    .resolved => |g| self.target_type = g.ty,
                    .untracked => self.target_type = gi.ty,
                    else => {},
                }
            }
        }
    } else if (asgn.target.data == .index_expr) {
        // For array[i] = val, set target_type to the element type. An
        // `.unresolved` element (non-indexable base — diagnosed by the store
        // arm below) must not become the RHS target type: it would mistype
        // RHS literals before the diagnostic fires.
        const tgt_obj_ty = self.narrowedContainerChild(asgn.target.data.index_expr.object) orelse
            self.inferExprType(asgn.target.data.index_expr.object);
        const elem_ty = self.ptrToArrayElem(tgt_obj_ty) orelse self.ptrToSliceElem(tgt_obj_ty) orelse self.getElementType(tgt_obj_ty);
        if (elem_ty != .void and elem_ty != .unresolved) self.target_type = elem_ty;
    } else if (asgn.target.data == .field_access) {
        // For obj.field = val, set target_type to the field's type so RHS
        // sub-expressions (enum/struct literals, branch arms, xx casts) can
        // resolve against it. Skipped for forms that would forward the type
        // unchanged into method-call arg slots (`resolveCallParamTypes` can't
        // override target_type per-arg).
        if (rhsNeedsTargetType(self, asgn.value)) {
            if (qualified_store_target) |target| {
                self.target_type = target.valueType();
            } else {
                const fa = asgn.target.data.field_access;
                const obj_ty_raw = self.inferExprType(fa.object);
                // A field of an sx-defined Obj-C class lives in the state
                // struct behind the class's ivar, which the lvalue resolver
                // below does not see.
                if (self.lookupObjcDefinedStateFieldOnPointer(obj_ty_raw, fa.field)) |info| {
                    self.target_type = info.field_ty;
                }
                const obj_ty = if (!obj_ty_raw.isBuiltin()) blk: {
                    const pinfo = self.module.types.get(obj_ty_raw);
                    break :blk if (pinfo == .pointer) pinfo.pointer.pointee else obj_ty_raw;
                } else obj_ty_raw;
                // Resolve the LHS member's type via the SAME resolver the lvalue-
                // pointer path uses (fieldLvalueResolve), so the RHS target type
                // and the store slot can't diverge. Covers union/payload enum
                // direct + promoted members, tuple/vector lanes, and structs —
                // not just structs (a plain getStructFields loop returned nothing
                // for a union member, leaving a struct-literal RHS untyped →
                // struct_init.ty == .unresolved → LLVM-emission panic).
                if (self.fieldLvalueResolve(obj_ty, fa.field)) |res| {
                    self.target_type = res.valueType();
                }
            }
        }
    } else if (self.fieldCall(asgn.target)) |c| {
        if (self.fieldProjection(c)) |field| self.target_type = field.ty;
    } else if (asgn.target.data == .deref_expr) {
        // For `p.* = val`, set target_type to the POINTEE of the LHS pointer
        // so RHS sub-expressions (enum/struct literals, branch arms, null/---)
        // resolve against the assignment target. Without this the RHS fell
        // back to the ambient target_type — the ENCLOSING FUNCTION'S RETURN
        // TYPE while lowering its body (decl.zig) — so `p.* = .{...}` typed
        // the literal from whatever the fn returned: .unresolved
        // → LLVM-emission panic for a void fn, bogus "cannot assign"/"field
        // not found" for scalar/struct returns, invalid insertvalue for `?T`.
        if (rhsNeedsTargetType(self, asgn.value)) {
            const ptr_ty = self.inferExprType(asgn.target.data.deref_expr.operand);
            if (!ptr_ty.isBuiltin()) {
                const pinfo = self.module.types.get(ptr_ty);
                // Not a pointer → leave target_type alone; the store arm
                // below diagnoses the bad deref target.
                if (pinfo == .pointer) self.target_type = pinfo.pointer.pointee;
            }
        }
    } else if (asgn.target.data == .force_unwrap) {
        if (rhsNeedsTargetType(self, asgn.value)) {
            const payload_ty = self.inferExprType(asgn.target);
            if (payload_ty != .unresolved) self.target_type = payload_ty;
        }
    }
    // An untyped operand takes the type it takes beside the place in the
    // spelled-out operation: a vector place gives it the lane type.
    if (asgn.op != .assign) {
        if (self.target_type) |place_ty| {
            if (self.untypedOperandTypeAt(compoundAssignToBinaryOp(asgn.op), asgn.value, place_ty)) |ty| self.target_type = ty;
        }
    }
    // The RHS is a VALUE position: a block-form `if C { A } else { B }` /
    // `match` on the RHS of an assignment must yield its branch value, not
    // lower as a statement-if that returns a bare void 0. Mirrors
    // `lowerVarDecl` (the `:=` path); a plain `z = if false { 100 } else { 200 }`
    // — and the compound / index / field target forms — otherwise stored 0.
    const saved_fbv = self.force_block_value;
    self.force_block_value = true;
    const errors_before_rhs = if (self.diagnostics) |d| d.errorCount() else 0;
    const val = self.lowerExpr(asgn.value);
    const rhs_diagnosed = if (self.diagnostics) |d| d.errorCount() > errors_before_rhs else false;
    self.force_block_value = saved_fbv;
    self.target_type = old_target;

    // A static nested `::` fn writing through an ENCLOSING local/param has no
    // frame to reach: a bare store silently no-ops, and an indexed / member
    // store Bus-errors through the enclosing frame's dead alloca.
    if (diagEnclosingRootWrite(self, asgn.target)) return;
    if (qualified_store_target) |target| {
        lowerSelectedQualifiedGlobalStore(self, target, asgn.op, val, asgn.value.span);
        return;
    }
    switch (asgn.target.data) {
        .identifier => |id| {
            var handled = false;
            // A scope binding that is NOT an alloca (loop/match/error capture,
            // pack-element alias, synthetic receiver) has no storable slot in
            // this arm — remember it so the fall-through can tell "declared
            // but not storable here" apart from "resolves nowhere".
            var nonstore_binding: ?Binding = null;
            if (self.scope) |scope| {
                if (scope.lookup(id.name)) |binding| {
                    if (binding.origin == .void_local and asgn.op == .assign) {
                        const val_ty = self.builder.getRefType(val);
                        if (val_ty != .void) _ = self.checkAssignable(val_ty, .void, asgn.value.span, "reassign", id.name);
                        return;
                    }
                    if (!binding.is_alloca) nonstore_binding = binding;
                    if (binding.is_alloca) {
                        handled = true;
                        if (asgn.op == .assign) {
                            // Coerce value to match binding type (e.g., f32 → ?f32, concrete → protocol)
                            var store_val = val;
                            const val_ty = self.builder.getRefType(val);
                            if (val_ty != binding.ty and val_ty != .void and binding.ty != .void) {
                                // A reassignment with no coercion to the slot type
                                // (`x = "hi"` for `x: i32`) would pass through and
                                // bit-mangle the slot — diagnose instead.
                                if (!self.checkAssignable(val_ty, binding.ty, asgn.value.span, "reassign", id.name)) return;
                                store_val = self.coerceToType(val, val_ty, binding.ty);
                            }
                            self.builder.store(binding.ref, store_val);
                        } else {
                            _ = self.lowerPlaceRmw(.{ .slot = .{ .ptr = binding.ref, .ty = binding.ty } }, asgn.op, val);
                        }
                    }
                }
            }
            // Fallback: global variable assignment — source-aware: write
            // the AUTHOR's global, never an unrelated module's
            // same-named one.
            if (!handled) {
                if (nonstore_binding) |b| {
                    // A scope binding SHADOWS any same-named global — without
                    // this arm, `for *g in xs { g = 77; }` with a module global
                    // `g` fell through to resolveGlobalRef and silently wrote
                    // the GLOBAL instead of addressing the capture. Reads
                    // resolve the capture; writes must never
                    // resolve past it to different storage. A non-alloca
                    // binding has nowhere to store, so
                    // diagNonstoreBindingAssign picks the shape-correct
                    // rejection (by-ref write-through hint / immutable
                    // capture / local `::` const).
                    diagNonstoreBindingAssign(self, asgn.target.span, id.name, b, .whole);
                } else if (self.resolveGlobalRef(id.name, asgn.target.span)) |gi| {
                    if (asgn.op == .assign) {
                        const val_ty = self.builder.getRefType(val);
                        if (val_ty != gi.ty and val_ty != .void and gi.ty != .void) {
                            // No coercion to the global's type — bit-mangle guard.
                            if (!self.checkAssignable(val_ty, gi.ty, asgn.value.span, "reassign", id.name)) return;
                        }
                        const store_val = if (val_ty != gi.ty and val_ty != .void and gi.ty != .void)
                            self.coerceToType(val, val_ty, gi.ty)
                        else
                            val;
                        self.builder.emitVoid(.{ .global_set = .{ .global = gi.id, .value = store_val } }, .void);
                    } else {
                        _ = self.lowerPlaceRmw(.{ .global = gi }, asgn.op, val);
                    }
                } else if (std.mem.eql(u8, id.name, "_")) {
                    // `_ = expr;` is the discard idiom — plain assign only.
                    // A compound `_ OP= expr` has no current value to read.
                    if (asgn.op != .assign) {
                        if (self.diagnostics) |d|
                            d.addFmt(.err, asgn.target.span, "cannot use compound assignment on '_' — the discard has no value to read; only '_ = expr' is allowed", .{});
                    }
                } else {
                    // The LHS name resolves to no assignable storage anywhere:
                    // no local slot, no visible global. Without a diagnostic
                    // the store is DISCARDED silently and a typo'd assignment
                    // (`totl = 42;`) compiles and runs.
                    // `resolveGlobalRef` already diagnosed the ambiguous /
                    // not-visible outcomes itself; don't stack a second error.
                    const already_diagnosed = self.lookupGlobal(id.name) != null and
                        switch (self.selectGlobalAuthor(id.name)) {
                            .ambiguous, .not_visible => true,
                            else => false,
                        };
                    if (!already_diagnosed) {
                        if (self.diagnostics) |d|
                            d.addFmt(.err, asgn.target.span, "unresolved '{s}' in assignment — no variable or global with this name; use '{s} := ...' to declare a new variable", .{ id.name, id.name });
                    }
                }
            }
        },
        .field_access => |fa| {
            // `alias.member = val` where `alias` is a module namespace edge:
            // store into the imported module's mutable global.
            // Runs BEFORE the value-lvalue path below — a module alias is not
            // a value, so `lowerExprAsPtr(fa.object)` would fail "unresolved".
            switch (tryLowerQualifiedGlobalStore(self, fa, asgn.op, val, asgn.target.span, asgn.value.span)) {
                .handled => return,
                .not_applicable => {},
            }
            // `obj.field = val` for an Obj-C `@ObjcProperty` field
            // dispatches via objc_msgSend `setField:`. Skip struct-
            // pointer / GEP entirely; receivers are opaque Obj-C ids.
            // Only `=` lowers here: a compound op would need
            // load-via-getter + op + store-via-setter.
            const object_ty = self.inferExprType(fa.object);
            if (asgn.op == .assign) {
                if (self.lookupObjcPropertyOnPointer(object_ty, fa.field)) |prop| {
                    self.lowerObjcPropertySetter(fa.object, prop, val);
                    return;
                }
            }
            // `self.field [op]= val` on a sx-defined Obj-C
            // class instance field (NOT a @ObjcProperty): write through
            // the __sx_state ivar. Handles plain assignment AND
            // compound ops (+=, -=, etc.) via storeOrCompound.
            if (self.lookupObjcDefinedStateFieldOnPointer(object_ty, fa.field)) |info| {
                const obj_ref = self.lowerExpr(fa.object);
                const state_ptr = self.lowerObjcDefinedStateForObj(obj_ref, info.fcd) orelse return;
                const field_addr = self.builder.emit(.{ .struct_gep = .{
                    .base = state_ptr,
                    .field_index = info.field_idx,
                    .base_type = info.state_ty,
                } }, self.module.types.ptrTo(info.field_ty));
                self.storeOrCompound(field_addr, val, asgn.op, info.field_ty);
                return;
            }

            const obj = fieldObject(self, fa.object);
            const obj_ptr = obj.ptr;
            const obj_ty = obj.ty;

            // Reject a direct write to a payload enum variant: it
            // sets the payload but not the tag. Construct via `x = .variant(...)`.
            if (self.diagPayloadVariantWrite(obj_ty, fa.field, asgn.target.span)) return;

            // A RHS that already diagnosed says it once.
            if (!rhs_diagnosed) checkLengthWordValue(self, obj_ty, fa.field, val, asgn.value.span);

            if (self.storeSwizzle(obj_ptr, obj_ty, fa.field, val, asgn.op, asgn.target.span, asgn.value.span)) {
                // Multi-letter shuffle store (and diagnosed swizzle errors).
            } else switch (self.fieldLvalueMention(obj_ty, fa.field, asgn.target.span)) {
                .diagnosed => {},
                // Resolve the target field (struct / union direct / promoted
                // struct member / tuple element / vector lane) via the shared
                // lvalue resolver — the same one the address-of and
                // multi-target store paths use — so the three never resolve a
                // field to a different slot or default field 0.
                .resolved => |res| {
                    const place = fieldPlace(self, obj_ptr, obj_ty, res) orelse {
                        _ = self.emitFieldError(obj_ty, fa.field, asgn.target.span);
                        return;
                    };
                    const src_ty = self.builder.getRefType(val);
                    // Guard a width-mismatched `.none` store into the field slot
                    // (`w.s = "hi"` for a struct field `s`) — it would overrun the
                    // slot and corrupt neighbors. Plain `=` only;
                    // compound ops load-op-store through the field type.
                    if (asgn.op == .assign and !self.checkAssignable(src_ty, placeType(place), asgn.value.span, "assign", fa.field)) return;
                    assignPlace(self, place, val, asgn.op);
                },
                // No struct / union / tuple / vector field matches the
                // assignment target. Emit the same field-not-found
                // diagnostic the read path uses (emitFieldError) and bail;
                // building a pointer with field_ty = .unresolved would
                // otherwise store through a pointer-to-.unresolved that
                // panics at LLVM emission.
                .missing => _ = self.emitFieldError(obj_ty, fa.field, asgn.target.span),
            }
        },
        .index_expr => |ie| {
            const narrowed_child = self.narrowedContainerChild(ie.object);
            const obj_ty = narrowed_child orelse self.inferExprType(ie.object);
            const idx = self.lowerIndexOperand(ie.index);
            const elem_ty = self.ptrToArrayElem(obj_ty) orelse self.ptrToSliceElem(obj_ty) orelse self.getElementType(obj_ty);
            // Non-indexable assignment base (`pc[i] = v` on a `*T`, a struct,
            // ...): an `index_gep` typed `ptrTo(.unresolved)` panics at LLVM
            // emission — diagnose (same message as the read
            // path) and bail instead.
            if (elem_ty == .unresolved) {
                self.diagNonIndexable(obj_ty, ie.object.span);
                return; // hasErrors() aborts before codegen
            }
            // Guard a width-mismatched `.none` store into an element slot
            // (`arr[0] = "hi"` for an i32 array) — it would overrun the element
            // and corrupt neighbors. Plain `=` only.
            if (asgn.op == .assign and !self.checkAssignable(self.builder.getRefType(val), elem_ty, asgn.value.span, "assign", "element")) return;
            assignPlace(self, indexPlace(self, ie.object, obj_ty, narrowed_child, idx, elem_ty), val, asgn.op);
        },
        .deref_expr => |de| {
            const ptr = self.lowerExpr(de.operand);
            const pointee_ty = self.derefPointee(&de, ptr) orelse return;
            if (asgn.op == .assign) {
                const val_ty = self.builder.getRefType(val);
                if (formation_target) |target| {
                    const formed = self.formationWriteValue(val, val_ty, target, asgn.value) orelse return;
                    self.builder.store(ptr, formed);
                    return;
                }
                // Guard a width-mismatched `.none` store through the pointer
                // (`p.* = "hi"` for a `*i32`) — overruns the pointee.
                if (!self.checkAssignable(val_ty, pointee_ty, asgn.value.span, "assign", "target")) return;
                const store_val = if (val_ty != pointee_ty and val_ty != .void and pointee_ty != .void)
                    self.coerceToType(val, val_ty, pointee_ty)
                else
                    val;
                self.builder.store(ptr, store_val);
            } else {
                self.storeOrCompound(ptr, val, asgn.op, pointee_ty);
            }
        },
        .call => {
            if (self.fieldCall(asgn.target) == null) {
                _ = self.emitError("assignment_target", asgn.target.span);
                return;
            }
            const field = self.lowerFieldPlace(asgn.target) orelse return;
            const src_ty = self.builder.getRefType(val);
            if (asgn.op == .assign and !self.checkAssignable(src_ty, field.ty, asgn.value.span, "assign", "field")) return;
            self.storeOrCompound(field.ptr, val, asgn.op, field.ty);
        },
        .force_unwrap => {
            const place = resolveMutablePlace(self, asgn.target) orelse {
                _ = self.emitError("assignment_target", asgn.target.span);
                return;
            };
            if (asgn.op == .assign and !self.checkAssignable(self.builder.getRefType(val), placeType(place), asgn.value.span, "assign", "target")) return;
            assignPlace(self, place, val, asgn.op);
        },
        else => {
            _ = self.emitError("assignment_target", asgn.target.span);
        },
    }
}

/// Author-aware global lookup that stays silent on every failing outcome, so a
/// caller that resolves a place can report its own message.
fn quietGlobalRef(self: *Lowering, name: []const u8) ?program_index_mod.GlobalInfo {
    const gi = self.lookupGlobal(name) orelse return null;
    return switch (self.selectGlobalAuthor(name)) {
        .resolved => |g| g,
        .untracked => gi,
        .not_a_global, .ambiguous, .not_visible => null,
    };
}

/// The one addressable storage slot an assignable target names, with every
/// subexpression evaluated exactly once.
///
/// The arms mirror `lowerAssignment`'s target switch and reuse its helpers.
/// `lowerAssignment` deliberately does NOT route through here: it freezes the
/// qualified-global identity before the RHS and resolves field/index addresses
/// after it, and hoisting resolution across the RHS would reorder side effects.
pub fn resolveMutablePlace(self: *Lowering, target: *const Node) ?Place {
    switch (target.data) {
        .identifier => |id| {
            if (self.scope) |scope| {
                if (scope.lookup(id.name)) |binding| {
                    if (!binding.is_alloca) return null;
                    return .{ .slot = .{ .ptr = binding.ref, .ty = binding.ty } };
                }
            }
            return .{ .global = quietGlobalRef(self, id.name) orelse return null };
        },
        .call => {
            const c = self.fieldCall(target) orelse return null;
            const projection = self.fieldProjection(c) orelse return null;
            const field = self.resolveFieldPlace(projection) orelse return null;
            return .{ .slot = .{ .ptr = field.ptr, .ty = field.ty } };
        },
        .field_access => |fa| {
            switch (selectQualifiedGlobalStoreTarget(self, target)) {
                .not_applicable => {},
                .target => |qt| {
                    const field = qt.field orelse return .{ .global = qt.global };
                    const ptr = qualifiedGlobalFieldPtr(self, qt.global, field.index, field.ty);
                    return .{ .slot = .{ .ptr = ptr, .ty = field.ty } };
                },
                .missing, .ambiguous, .immutable, .non_lvalue, .private_field => return null,
            }

            const object_ty = self.inferExprType(fa.object);
            var accessor_recv_ty = object_ty;
            if (!accessor_recv_ty.isBuiltin()) {
                const di = self.module.types.get(accessor_recv_ty);
                if (di == .pointer) accessor_recv_ty = di.pointer.pointee;
            }
            if (!accessor_recv_ty.isBuiltin() and
                (self.getSetterFor(accessor_recv_ty, fa.field) != null or
                    self.getAccessorFor(accessor_recv_ty, fa.field) != null)) return null;

            if (self.lookupObjcPropertyOnPointer(object_ty, fa.field) != null) return null;
            if (self.lookupObjcDefinedStateFieldOnPointer(object_ty, fa.field) != null) return null;

            const obj = fieldObject(self, fa.object);
            if (isPayloadVariantField(self, obj.ty, fa.field)) return null;

            return fieldPlace(self, obj.ptr, obj.ty, self.fieldLvalueResolve(obj.ty, fa.field) orelse return null);
        },
        .index_expr => |ie| {
            const narrowed_child = self.narrowedContainerChild(ie.object);
            const obj_ty = narrowed_child orelse self.inferExprType(ie.object);

            const idx = self.lowerIndexOperand(ie.index);
            const elem_ty = self.ptrToArrayElem(obj_ty) orelse self.ptrToSliceElem(obj_ty) orelse self.getElementType(obj_ty);
            if (elem_ty == .unresolved) return null;
            return indexPlace(self, ie.object, obj_ty, narrowed_child, idx, elem_ty);
        },
        .deref_expr => |de| {
            const ptr = self.lowerExpr(de.operand);
            return .{ .slot = .{ .ptr = ptr, .ty = self.derefPointee(&de, ptr) orelse return null } };
        },
        .force_unwrap => {
            if (!self.exprHasAddressableStorage(target)) return null;
            return .{ .slot = .{ .ptr = self.forceUnwrapPlace(target), .ty = self.inferExprType(target) } };
        },
        else => return null,
    }
}

fn swizzleLanePlace(self: *Lowering, obj_ptr: Ref, obj_ty: TypeId, recv: lower_expr.SwizzleRecv, lane: u8, elem_ty: TypeId) Place {
    if (recv == .vector)
        return .{ .lane = .{ .vec_ptr = obj_ptr, .vec_ty = obj_ty, .idx = self.builder.constInt(lane, .i64), .ty = elem_ty } };
    return .{ .slot = .{ .ptr = swizzleLanePtr(self, obj_ptr, obj_ty, recv, lane, elem_ty), .ty = elem_ty } };
}

fn swizzleLanePtr(self: *Lowering, obj_ptr: Ref, obj_ty: TypeId, recv: lower_expr.SwizzleRecv, lane: u8, elem_ty: TypeId) Ref {
    return switch (recv) {
        .vector, .array => self.builder.structGepTyped(obj_ptr, lane, self.module.types.ptrTo(elem_ty), obj_ty),
        .slice => blk: {
            const slice = self.builder.load(obj_ptr, obj_ty);
            const idx = self.builder.constInt(lane, .i64);
            break :blk self.builder.emit(.{ .index_gep = .{ .lhs = slice, .rhs = idx } }, self.module.types.ptrTo(elem_ty));
        },
    };
}

/// Store through a multi-letter swizzle (`v.xy = u`). Returns true when the
/// field is a swizzle on a vector/array/slice — including when the store is
/// diagnosed and rejected — so the caller does not emit field-not-found.
pub fn storeSwizzle(
    self: *Lowering,
    obj_ptr: Ref,
    obj_ty: TypeId,
    field: []const u8,
    val: Ref,
    op: ast.Assignment.Op,
    target_span: ast.Span,
    value_span: ast.Span,
) bool {
    const recv = self.swizzleRecvOf(obj_ty) orelse return false;
    switch (lower_expr.parseSwizzle(field)) {
        .none => return false,
        .ok => |sw| {
            if (sw.len == 1) return false;
            if (self.swizzleStaticLen(obj_ty)) |width| {
                if (sw.maxLane() >= width) {
                    self.diagnoseSwizzleOob(field, sw, obj_ty, width, target_span);
                    return true;
                }
            }
            if (sw.hasDuplicate()) {
                if (self.diagnostics) |d|
                    d.addFmt(.err, target_span, "cannot store to swizzle '{s}': a letter is repeated", .{field});
                return true;
            }
            const elem_ty = self.getElementType(obj_ty);
            const result_ty = self.swizzleResultType(recv, elem_ty, sw);
            const src_ty = self.builder.getRefType(val);
            if (op == .assign and !self.checkAssignable(src_ty, result_ty, value_span, "assign", field))
                return true;
            const coerced = self.coerceToType(val, src_ty, result_ty);
            for (sw.lanes[0..sw.len], 0..) |lane, i| {
                const piece = self.builder.structGet(coerced, @intCast(i), elem_ty);
                assignPlace(self, swizzleLanePlace(self, obj_ptr, obj_ty, recv, lane, elem_ty), piece, op);
            }
            return true;
        },
        else => |p| {
            self.diagnoseSwizzleParse(field, p, target_span);
            return true;
        },
    }
}

/// A constant count stored to a slice's `len` must fit the length word,
/// whatever built it: a literal, a folded arithmetic RHS, or the operand of a
/// compound `+=` / `-=`.
fn checkLengthWordValue(self: *Lowering, obj_ty: TypeId, field: []const u8, val: Ref, span: ast.Span) void {
    switch (self.module.types.get(obj_ty)) {
        .slice => {},
        else => return,
    }
    if (!std.mem.eql(u8, field, "len")) return;
    const n = self.foldedInt(val) orelse return;
    const len_ty = self.module.types.lenTypeOf(obj_ty);
    if (n < 0) {
        if (self.diagnostics) |d|
            d.addFmt(.err, span, "negative length {} does not fit the {s} length word of '{s}'", .{
                n, self.formatTypeName(len_ty), self.formatTypeName(obj_ty),
            });
    } else {
        self.checkIntLiteralMagnitudeFits(n, len_ty, span);
    }
}

const FieldLvalue = struct { ptr: Ref, ty: TypeId };

/// The aggregate `obj.field` addresses: `obj`'s storage and type, with a
/// pointer object dereferenced. A pointer held in a field, an element, a deref
/// or the payload of an optional place arrives as its slot's address and is
/// loaded out of it; any other pointer object's value already is the address.
/// A guard-narrowed `?*T` local unwraps to its pointee, and any other narrowed
/// optional local to its payload in the optional's own slot, so a write
/// reaches the local.
fn fieldObject(self: *Lowering, obj: *const Node) FieldLvalue {
    const ptr = self.lowerExprAsPtr(obj);
    const ty = self.inferExprType(obj);
    if (ty.isBuiltin()) return .{ .ptr = ptr, .ty = ty };
    const info = self.module.types.get(ty);
    if (info == .optional and obj.data == .identifier and self.provenPresent(obj.data.identifier.name)) {
        const peeled = self.narrowedPayloadAddress(ptr, ty, self.provenDepth(obj.data.identifier.name));
        if (!peeled.ty.isBuiltin() and self.module.types.get(peeled.ty) == .pointer) {
            const loaded = self.builder.load(peeled.ptr, peeled.ty);
            return .{ .ptr = loaded, .ty = self.module.types.get(peeled.ty).pointer.pointee };
        }
        return .{ .ptr = peeled.ptr, .ty = peeled.ty };
    }
    if (info != .pointer) return .{ .ptr = ptr, .ty = ty };
    // `lowerExprAsPtr` already loaded a pointer-typed namespace-qualified global
    // with `global_get`, so it is already the pointee address, not a slot
    // holding the pointer.
    const is_qualified_global = blk: {
        if (obj.data != .field_access) break :blk false;
        const path = self.qualifiedTypeName(obj) orelse break :blk false;
        defer self.alloc.free(path);
        const root_end = std.mem.indexOfScalar(u8, path, '.') orelse path.len;
        if (self.identifierBindsVisibleValue(path[0..root_end])) break :blk false;
        break :blk switch (self.qualifiedMemberVerdict(path)) {
            .selected => |selected| selected.author.raw == .var_decl and selectedQualifiedGlobal(self, selected) != null,
            else => false,
        };
    };
    const in_slot = (obj.data == .field_access and !is_qualified_global) or obj.data == .index_expr or
        obj.data == .deref_expr or self.fieldCall(obj) != null or
        (obj.data == .force_unwrap and self.exprHasAddressableStorage(obj));
    return .{ .ptr = if (in_slot) self.builder.load(ptr, ty) else ptr, .ty = info.pointer.pointee };
}

/// Pure description of which slot `obj.field` resolves to — the GEP path plus
/// the field's value type — computed WITHOUT emitting any IR. The single
/// field-matching resolver for the LVALUE/WRITE paths: `fieldLvaluePtr` builds
/// GEPs from it, and the assignment target-type path reads `.valueType()` from
/// it, so the lvalue-pointer path and the RHS target-type path can never
/// disagree on which field (or what type) a name resolves to — the two-resolver
/// defect class this codebase keeps burning on. To handle a new aggregate
/// shape, add an arm here and a matching GEP arm in `fieldLvaluePtr`; both fail
/// to compile until the union is exhaustive, forcing the two to stay in lockstep.
///
/// The READ path (`lowerFieldAccess`, expr.zig) and the TYPE-INFER path
/// (`ExprTyper.inferType`, expr_typer.zig) still carry their OWN parallel field
/// matchers (emitting `union_get`/`enum_payload`/`struct_get` value reads, and
/// returning a bare `TypeId`, respectively). They do not route through here,
/// so a new aggregate shape must be taught to all three.
const FieldResolution = union(enum) {
    /// Direct union/payload enum member: union_gep(index) into the aggregate.
    union_direct: struct { index: u32, ty: TypeId },
    /// Promoted member of an anonymous-struct union variant: union_gep into
    /// the variant struct `variant_ty`, then struct_gep into the member.
    union_promoted: struct { variant_index: u32, variant_ty: TypeId, member_index: u32, ty: TypeId },
    /// Tuple element / vector lane / plain struct field / slice header word:
    /// a single struct_gep(index) into the aggregate.
    indexed: struct { index: u32, ty: TypeId },
    /// Letter-swizzle on a vector, array, or slice. `result_ty` is the
    /// scalar element when `len == 1`, otherwise `@Vector(N, T)` or `[N]T`.
    swizzle: struct {
        lanes: [16]u8,
        len: u8,
        elem_ty: TypeId,
        result_ty: TypeId,
        recv: lower_expr.SwizzleRecv,
    },

    /// The field's value type — what the caller coerces the rhs to / sets as
    /// the RHS target type. Identical regardless of the GEP path taken.
    pub fn valueType(self: FieldResolution) TypeId {
        return switch (self) {
            .union_direct => |u| u.ty,
            .union_promoted => |u| u.ty,
            .indexed => |s| s.ty,
            .swizzle => |s| s.result_ty,
        };
    }
};

/// Match `obj.field` against the aggregate `obj_ty` and return the resolution
/// descriptor, or null when no field matches (the caller emits the
/// field-not-found diagnostic). Emits NO IR — see `FieldResolution`.
///
/// Handles a slice's `ptr`/`len` header words, union direct fields, promoted
/// anonymous-struct union members, tuple elements (numeric or named), vector
/// lanes (`.x`/`.y`/`.z`/`.w` and the colour aliases), and plain struct fields.
pub fn fieldLvalueResolve(self: *Lowering, obj_ty: TypeId, field: []const u8) ?FieldResolution {
    switch (self.module.types.get(obj_ty)) {
        .slice => {
            if (std.mem.eql(u8, field, "ptr"))
                return .{ .indexed = .{ .index = 0, .ty = self.module.types.manyPtrTo(self.getElementType(obj_ty)) } };
            if (std.mem.eql(u8, field, "len"))
                return .{ .indexed = .{ .index = 1, .ty = self.module.types.lenTypeOf(obj_ty) } };
        },
        else => {},
    }
    if (obj_ty.isBuiltin()) return null;
    const field_name_id = self.module.types.internString(field);
    const type_info = self.module.types.get(obj_ty);

    // Union / payload enum: variants overlay at one offset. A direct field is a
    // union_gep; a promoted anonymous-struct member is a union_gep into the
    // variant followed by a struct_gep into the member.
    if (type_info == .@"union" or (type_info == .@"enum" and type_info.@"enum".hasPayload())) {
        var i: usize = 0;
        while (self.module.types.memberName(obj_ty, @intCast(i))) |mname| : (i += 1) {
            const mty = self.module.types.memberType(obj_ty, @intCast(i)) orelse break;
            if (mname == field_name_id) {
                return .{ .union_direct = .{ .index = @intCast(i), .ty = mty } };
            }
            if (!self.payloadPromotes(mty)) continue;
            switch (self.lookupField(mty, field)) {
                .hit, .private => |h| return .{ .union_promoted = .{ .variant_index = @intCast(i), .variant_ty = mty, .member_index = h.index, .ty = h.ty } },
                .missing => {},
            }
        }
        return null;
    }

    // Letter-swizzle on a vector, array, or slice. Out-of-range letters
    // still resolve (the store/read path diagnoses the bound) so the
    // RHS target type matches the shuffle shape.
    if (self.swizzleRecvOf(obj_ty)) |recv| {
        switch (lower_expr.parseSwizzle(field)) {
            .ok => |sw| {
                const elem_ty = self.getElementType(obj_ty);
                return .{ .swizzle = .{
                    .lanes = sw.lanes,
                    .len = sw.len,
                    .elem_ty = elem_ty,
                    .result_ty = self.swizzleResultType(recv, elem_ty, sw),
                    .recv = recv,
                } };
            },
            else => {},
        }
    }

    // Plain struct field.
    switch (self.lookupField(obj_ty, field)) {
        .hit, .private => |h| return .{ .indexed = .{ .index = h.index, .ty = h.ty } },
        .missing => {},
    }
    return null;
}

/// Resolve `obj.field` — where `obj_ptr` already points at the aggregate —
/// to a typed pointer into the field's storage plus the field's value type.
/// Delegates the field MATCH to `fieldLvalueResolve` (shared with the RHS
/// target-type path) and only builds the GEP(s) here. Returns null when no
/// field matches; the caller emits the field-not-found diagnostic.
///
/// `ptr`'s IR type is `*field_ty` (a pointer to the field), NOT the field
/// value type: `emitStore` reads the store-target pointer's IR type and
/// unwraps one `.pointer` level to find the stored value's type. Labelling
/// the GEP with the bare field type instead would make a field whose own
/// type is a pointer-to-aggregate (`*Pair`) coerce the stored pointer into
/// the aggregate (closure auto-promotion in `coerceArg`), storing an
/// oversized struct that clobbers the neighbouring field. `.ty` carries the
/// field's value type for the caller's coercion.
///
/// Single source of lvalue field GEP-building shared by all three store/
/// address-of sites — lowerAssignment (single-target store), lowerExprAsPtr
/// (address-of), and lowerMultiAssign (multi-target store); the field MATCH
/// itself is delegated to `fieldLvalueResolve` (above), so they never resolve
/// a field to a different slot or default field 0.
pub fn fieldLvaluePtr(self: *Lowering, obj_ptr: Ref, obj_ty: TypeId, field: []const u8) ?FieldLvalue {
    const res = self.fieldLvalueResolve(obj_ty, field) orelse return null;
    return fieldLvaluePtrFrom(self, obj_ptr, obj_ty, res);
}

/// An lvalue for a name a human wrote. The mention lands on the type that OWNS
/// the name — the aggregate itself for a plain struct field, the variant
/// payload for a promoted member — so a private field is refused on the write
/// path exactly where it is refused on the read path.
pub fn fieldLvalueMention(self: *Lowering, obj_ty: TypeId, field: []const u8, span: ast.Span) FieldLvalueMention {
    switch (self.module.types.get(obj_ty)) {
        .array, .vector => if (std.mem.eql(u8, field, "len") or std.mem.eql(u8, field, "ptr")) {
            if (self.diagnostics) |d|
                d.addFmt(.err, span, "'{s}' of '{s}' is not a storage place — its length and address are fixed", .{ field, self.formatTypeName(obj_ty) });
            return .diagnosed;
        },
        else => {},
    }
    const res = self.fieldLvalueResolve(obj_ty, field) orelse return .missing;
    const owner: ?TypeId = switch (res) {
        .indexed => obj_ty,
        .union_promoted => |u| u.variant_ty,
        .union_direct, .swizzle => null,
    };
    if (owner) |o| {
        if (self.mentionField(o, field, span) == .private) return .diagnosed;
    }
    return .{ .resolved = res };
}

/// `.diagnosed` is already reported — the caller stops without adding a
/// field-not-found on top of it.
pub const FieldLvalueMention = union(enum) {
    missing,
    diagnosed,
    resolved: FieldResolution,
};

/// The place a write to `obj.field` lands in; null for a multi-letter swizzle.
fn fieldPlace(self: *Lowering, obj_ptr: Ref, obj_ty: TypeId, res: FieldResolution) ?Place {
    switch (res) {
        .swizzle => |s| if (s.len == 1) return swizzleLanePlace(self, obj_ptr, obj_ty, s.recv, s.lanes[0], s.elem_ty),
        else => {},
    }
    const fl = fieldLvaluePtrFrom(self, obj_ptr, obj_ty, res) orelse return null;
    return .{ .slot = .{ .ptr = fl.ptr, .ty = fl.ty } };
}

fn fieldLvaluePtrFrom(self: *Lowering, obj_ptr: Ref, obj_ty: TypeId, res: FieldResolution) ?FieldLvalue {
    switch (res) {
        .union_direct => |u| {
            const ptr = self.builder.emit(.{ .union_gep = .{ .base = obj_ptr, .field_index = u.index, .base_type = obj_ty } }, self.module.types.ptrTo(u.ty));
            return .{ .ptr = ptr, .ty = u.ty };
        },
        .union_promoted => |u| {
            const ug = self.builder.emit(.{ .union_gep = .{ .base = obj_ptr, .field_index = u.variant_index, .base_type = obj_ty } }, self.module.types.ptrTo(u.variant_ty));
            const ptr = self.builder.structGepTyped(ug, u.member_index, self.module.types.ptrTo(u.ty), u.variant_ty);
            return .{ .ptr = ptr, .ty = u.ty };
        },
        .indexed => |s| {
            const ptr = self.builder.structGepTyped(obj_ptr, s.index, self.module.types.ptrTo(s.ty), obj_ty);
            return .{ .ptr = ptr, .ty = s.ty };
        },
        .swizzle => |s| {
            // A multi-letter shuffle has no single address. A one-letter
            // shuffle is a scalar lane/element pointer.
            if (s.len != 1) return null;
            return .{ .ptr = swizzleLanePtr(self, obj_ptr, obj_ty, s.recv, s.lanes[0], s.elem_ty), .ty = s.elem_ty };
        },
    }
}

/// Lower a plain `union` struct-literal `.{ member = value, ... }`.
/// The generic struct-literal path can't build a union — `getStructFields`
/// returns empty for a union, so a union literal would fall through to a
/// malformed `structInit` whose overlapping zero-fill clobbers the named
/// member. Instead, mirror the spec's `--- `+per-field form: write each
/// named member into an (otherwise-undefined) union-sized slot via the SAME
/// lvalue resolver the assignment path uses, then load the union value back.
///
/// Validity: union members overlay one storage slot, so the named members must
/// all belong to ONE arm — either a single direct member (`.{ f = 3.14 }`) or
/// several promoted members of the SAME anonymous-struct variant
/// (`.{ x = 1.0, y = 2.0 }`). Naming two direct members, or members from
/// different arms, would silently let a later store clobber an earlier one —
/// reject it loudly (no silent last-wins). Payload enums never reach here
/// (handled earlier in `lowerStructLiteral`).
pub fn lowerUnionLiteral(self: *Lowering, sl: *const ast.StructLiteral, ty: TypeId, dest: ?Lowering.TargetSlot, span: ast.Span) Ref {
    // Empty `.{}` is an undefined union value — the spec's `--- ` form.
    if (sl.field_inits.len == 0) return self.builder.constUndef(ty);
    if (!checkUnionLiteral(self, sl, ty, span)) return self.zeroValue(ty);

    // Construct: write each member at its lvalue into the undefined union
    // slot the literal initializes, or storage of its own. A member value
    // built in place is built in the member.
    const into = self.slotFor(dest, ty);
    const slot = into orelse self.builder.alloca(ty);
    for (sl.field_inits) |fi| {
        const fname = fi.name.?; // validated above
        const fl = self.fieldLvaluePtr(slot, ty, fname) orelse unreachable;
        const saved_tt = self.target_type;
        self.target_type = fl.ty;
        if (Lowering.initializesInPlace(fi.value)) self.target_slot = .{ .ptr = fl.ptr, .ty = fl.ty };
        const val = self.lowerExpr(fi.value);
        self.target_slot = null;
        self.target_type = saved_tt;
        if (self.refuseVoidElement(self.builder.getRefType(val), fl.ty, self.module.types.internString(fname), 0, fi.value.span)) {
            self.builder.store(fl.ptr, self.zeroValue(fl.ty));
        } else {
            self.builder.store(fl.ptr, self.coerceToType(val, self.builder.getRefType(val), fl.ty));
        }
    }
    const result = self.builder.load(slot, ty);
    if (into == null)
        self.literal_storage = .{ .func = self.builder.cursor.func, .value = result, .ptr = slot };
    return result;
}

/// Whether union literal `sl` of `ty` names each member it sets, all of one
/// arm. Reported at `span` when not.
pub fn checkUnionLiteral(self: *Lowering, sl: *const ast.StructLiteral, ty: TypeId, span: ast.Span) bool {
    const Arm = struct { promoted: bool, index: u32 };
    var arm: ?Arm = null;
    for (sl.field_inits) |fi| {
        const fname = fi.name orelse {
            if (self.diagnostics) |d|
                d.addFmt(.err, span, "a union literal must name its member(s): `.{{ member = value }}` (positional union init is ambiguous)", .{});
            return false;
        };
        const res = self.fieldLvalueResolve(ty, fname) orelse {
            self.reportFieldNotFound(ty, fname, span);
            return false;
        };
        const cur: Arm = switch (res) {
            .union_direct => |u| .{ .promoted = false, .index = u.index },
            .union_promoted => |u| .{ .promoted = true, .index = u.variant_index },
            // A union name never resolves to `.indexed`, but be safe rather
            // than silently mis-store.
            .indexed, .swizzle => {
                self.reportFieldNotFound(ty, fname, span);
                return false;
            },
        };
        if (arm) |a| {
            // Allowed only when BOTH are promoted members of the SAME variant.
            if (!a.promoted or !cur.promoted or a.index != cur.index) {
                if (self.diagnostics) |d|
                    d.addFmt(.err, span, "a union literal may set only one member, or several members of the same anonymous-struct arm — '{s}'s members overlay the same storage", .{self.formatTypeName(ty)});
                return false;
            }
        } else {
            arm = cur;
        }
    }
    return true;
}

/// True when `obj.field` names a DIRECT variant of a payload enum — a store
/// target that would set the payload but NOT the tag: a payload enum is laid
/// out `{ tag, payload }`, the write path emits a `union_gep` into the payload
/// only, so the discriminant goes stale and a later `match`/`==` takes the
/// wrong arm. The variant is set via construction (`x = .variant(...)`, which
/// writes both), so a direct member write is rejected.
///
/// Returns false (keeps working) for: plain `union` (no tag); promoted / nested
/// sub-field writes (`s.rect.w = ...`, where the immediate object is the payload
/// struct, resolving to `.indexed`/`.union_promoted`, not `.union_direct`); and
/// non-aggregates. Derefs one pointer level so a `*PayloadEnum` receiver is
/// caught too. Uses the shared `fieldLvalueResolve` matcher, so the guard can't
/// drift from the store path's notion of which member a name resolves to.
fn isPayloadVariantField(self: *Lowering, obj_ty: TypeId, field: []const u8) bool {
    var ty = obj_ty;
    if (!ty.isBuiltin()) {
        const info = self.module.types.get(ty);
        if (info == .pointer) ty = info.pointer.pointee;
    }
    if (ty.isBuiltin() or self.module.types.get(ty) != .@"enum" or !self.module.types.get(ty).@"enum".hasPayload()) return false;
    const res = self.fieldLvalueResolve(ty, field) orelse return false;
    return res == .union_direct;
}

/// Emit that rejection; true when the caller must skip the store.
pub fn diagPayloadVariantWrite(self: *Lowering, obj_ty: TypeId, field: []const u8, span: ast.Span) bool {
    if (!isPayloadVariantField(self, obj_ty, field)) return false;
    if (self.diagnostics) |d|
        d.addFmt(.err, span, "cannot assign to enum variant '{s}' directly — a member write sets the payload but leaves the tag stale; construct the variant instead (e.g. `x = .{s}(...)`)", .{ field, field });
    return true;
}

/// Diagnoses taking the address of a member or element chain rooted at a
/// binding with no storage of its own; a poison stands in for the
/// address. Null when the chain may be addressed. A chain that itself types
/// `.unresolved` already carries the diagnostic for why; naming its root
/// would bury that one. A binding of a recovery value is no such root: the
/// chain lowers, so its index and member are checked, and its address is a
/// recovery value.
pub fn nonstoreAddress(self: *Lowering, node: *const Node) ?Ref {
    if ((node.data == .field_access or node.data == .index_expr or self.fieldCall(node) != null) and
        self.inferExprType(node) != .unresolved)
    {
        if (nonstoreRootOf(self, node)) |root| {
            if (self.isRecovery(root.binding.ref)) return null;
            diagNonstoreBindingAssign(self, node.span, root.name, root.binding, .address);
            return self.poison(.unresolved);
        }
    }
    return null;
}

/// Get the pointer (alloca ref) for an lvalue expression, without loading.
pub fn lowerExprAsPtr(self: *Lowering, node: *const Node) Ref {
    const argument = self.enterArgument(node);
    defer self.leaveArgument(argument);
    if (nonstoreAddress(self, node)) |refused| return refused;
    switch (node.data) {
        .identifier => |id| {
            // An lvalue reached only ACROSS a nested-fn boundary is the
            // enclosing function's storage — dead here (the field-write path
            // would Bus-error through it). Diagnose; the
            // poison it yields is never emitted (hasErrors() aborts). A local
            // constant reached across a compile-time evaluation's boundary is
            // judged as in scope.
            if (self.scope) |scope| {
                const sb = scope.lookupBoundary(id.name);
                if (sb.crossed != .none and !self.constantAcross(sb)) {
                    return self.crossedBinding(id.name, node.span, sb, self.module.types.ptrTo(sb.binding.?.ty));
                }
            }
            const local = if (self.scope) |scope| scope.lookup(id.name) else null;
            if (local) |binding| {
                if (binding.is_alloca) {
                    // If the variable IS a pointer (e.g., p: *Vec2), load it
                    // to get the actual pointer value for GEP/store operations
                    if (!binding.ty.isBuiltin()) {
                        const info = self.module.types.get(binding.ty);
                        if (info == .pointer) {
                            return self.builder.load(binding.ref, binding.ty);
                        }
                    }
                    return binding.ref;
                }
            } else if (std.mem.eql(u8, id.name, "context") and
                self.implicit_ctx_enabled and self.current_ctx_ref != Ref.none)
            {
                // `context` roots an lvalue chain through the hidden `*Context`
                // itself, so a member chain GEPs the live ambient context like
                // any named pointer local — the fallback below would lower the
                // VALUE load, whose struct_gep has no pointer base and dies at
                // LLVM emission. Stores that would land in the
                // context storage itself are rejected by diagContextRootWrite;
                // only chains crossing a pointer field reach a store.
                return self.current_ctx_ref;
            } else if (self.resolveGlobalRef(id.name, null)) |gi| {
                // Module-global lvalue: address into the global's live storage
                // so a downstream GEP/store targets the global itself, not a
                // loaded copy. A pointer-typed global is loaded first to get
                // the pointer value to GEP through (mirrors the local pointer
                // case above); any other global yields its storage address.
                if (!gi.ty.isBuiltin() and self.module.types.get(gi.ty) == .pointer) {
                    return self.builder.emit(.{ .global_get = gi.id }, gi.ty);
                }
                return self.builder.emit(.{ .global_addr = gi.id }, self.module.types.ptrTo(gi.ty));
            }
        },
        .call => if (self.fieldCall(node) != null) {
            const field = self.lowerFieldPlace(node) orelse return self.poison(.unresolved);
            return field.ptr;
        },
        .field_access => |fa| {
            // A complete namespace-qualified mutable global is one lvalue,
            // not a recursive field chain rooted at the alias token. Preserve
            // the exact `VarDecl -> GlobalId` selected by the namespace walk;
            // recursively lowering `a.one.engine.STATE` would eventually try
            // to take the address of identifier `a` and diagnose it as an
            // unresolved runtime value.
            if (self.qualifiedTypeName(node)) |path| {
                defer self.alloc.free(path);
                const root_end = std.mem.indexOfScalar(u8, path, '.') orelse path.len;
                if (!self.identifierBindsVisibleValue(path[0..root_end])) {
                    switch (self.qualifiedMemberVerdict(path)) {
                        .selected => |selected| if (selected.author.raw == .var_decl) {
                            if (selectedQualifiedGlobal(self, selected)) |global| {
                                const gty = self.selectedGlobalType(selected.author, global);
                                if (!gty.isBuiltin() and self.module.types.get(gty) == .pointer) {
                                    return self.builder.emit(.{ .global_get = global.id }, gty);
                                }
                                return self.builder.emit(.{ .global_addr = global.id }, self.module.types.ptrTo(gty));
                            }
                        },
                        .not_qualified, .missing, .ambiguous => {},
                    }
                }
            }
            const obj = fieldObject(self, fa.object);
            const obj_ptr = obj.ptr;
            const obj_ty = obj.ty;
            // Resolve the field lvalue (struct / union direct / promoted
            // anonymous-struct member / tuple element) via the shared
            // resolver so address-of and the multi-target store path never
            // disagree on the slot. No match → emit the read path's
            // field-not-found diagnostic (lowerFieldAccessOnType →
            // emitFieldError) instead of silently GEPing field 0 as .i64;
            // that bogus pointer reaches LLVM emission as ptrTo(.unresolved)
            // and panics.
            if (self.swizzleRecvOf(obj_ty)) |_| {
                switch (lower_expr.parseSwizzle(fa.field)) {
                    .ok => |sw| {
                        if (sw.len > 1) {
                            if (self.diagnostics) |d|
                                d.addFmt(.err, node.span, "cannot take the address of swizzle '{s}'", .{fa.field});
                            return self.poison(.unresolved);
                        }
                    },
                    .none => {},
                    else => |p| {
                        self.diagnoseSwizzleParse(fa.field, p, node.span);
                        return self.poison(.unresolved);
                    },
                }
            }
            switch (self.fieldLvalueMention(obj_ty, fa.field, node.span)) {
                .diagnosed => return self.poison(.unresolved),
                .resolved => |res| if (fieldLvaluePtrFrom(self, obj_ptr, obj_ty, res)) |fl| return fl.ptr,
                .missing => {},
            }
            return self.emitFieldError(obj_ty, fa.field, node.span);
        },
        .index_expr => |ie| {
            const narrowed_child = self.narrowedContainerChild(ie.object);
            const obj_ty = narrowed_child orelse self.inferExprType(ie.object);
            const idx = self.lowerIndexOperand(ie.index);
            const elem_ty = self.ptrToArrayElem(obj_ty) orelse self.ptrToSliceElem(obj_ty) orelse self.getElementType(obj_ty);
            // Non-indexable L-value base (`ps[i].field = v` / `@ps[i].field`
            // where `ps: *S`): an `index_gep` typed `ptrTo(.unresolved)`
            // panics at LLVM emission — diagnose and bail.
            if (elem_ty == .unresolved) {
                self.diagNonIndexable(obj_ty, ie.object.span);
                return self.builder.constInt(0, .i64); // placeholder — hasErrors() aborts before codegen
            }
            const ptr_ty = self.module.types.ptrTo(elem_ty);
            const base = self.indexBase(ie.object, obj_ty, narrowed_child);
            return self.builder.emit(.{ .index_gep = .{ .lhs = base, .rhs = idx } }, ptr_ty);
        },
        .deref_expr => |de| {
            const ptr = self.lowerExpr(de.operand);
            _ = self.derefPointee(&de, ptr) orelse
                return if (self.isTypelessRecovery(ptr)) ptr else self.poison(.unresolved);
            return ptr;
        },
        .force_unwrap => if (self.exprHasAddressableStorage(node)) return self.forceUnwrapPlace(node),
        else => {},
    }
    // Fallback: lower as expression (may produce a value, not pointer)
    return self.lowerExpr(node);
}

/// An addressable storage place, already resolved to the exact slot it names.
/// A global is its own arm: it reads and writes through `global_get` /
/// `global_set`, never through a load/store on an address.
pub const Place = union(enum) {
    slot: struct { ptr: Ref, ty: TypeId },
    global: program_index_mod.GlobalInfo,
    /// A vector lane has no address: lanes narrower than a byte pack. It is
    /// read and written through the whole vector at `vec_ptr`.
    lane: struct { vec_ptr: Ref, vec_ty: TypeId, idx: Ref, ty: TypeId },
};

pub fn placeType(p: Place) TypeId {
    return switch (p) {
        .slot => |s| s.ty,
        .global => |g| g.ty,
        .lane => |l| l.ty,
    };
}

pub fn loadPlace(self: *Lowering, p: Place) Ref {
    return switch (p) {
        .slot => |s| self.builder.load(s.ptr, s.ty),
        .global => |g| self.builder.emit(.{ .global_get = g.id }, g.ty),
        .lane => |l| self.builder.emit(.{ .vec_extract = .{ .lhs = self.builder.load(l.vec_ptr, l.vec_ty), .rhs = l.idx } }, l.ty),
    };
}

pub fn storePlace(self: *Lowering, p: Place, val: Ref) void {
    switch (p) {
        .slot => |s| self.builder.store(s.ptr, val),
        .global => |g| self.builder.emitVoid(.{ .global_set = .{ .global = g.id, .value = val } }, .void),
        .lane => |l| {
            const vec = self.builder.load(l.vec_ptr, l.vec_ty);
            self.builder.store(l.vec_ptr, self.builder.emit(.{ .vec_insert = .{ .a = vec, .b = l.idx, .c = val } }, l.vec_ty));
        },
    }
}

/// The place `obj[idx]` names, `obj_ty` already peeled to `narrowed_child`
/// where one applies.
pub fn indexPlace(self: *Lowering, obj: *const Node, obj_ty: TypeId, narrowed_child: ?TypeId, idx: Ref, elem_ty: TypeId) Place {
    if (self.isVectorType(obj_ty))
        return .{ .lane = .{ .vec_ptr = self.containerStorage(obj, narrowed_child), .vec_ty = obj_ty, .idx = idx, .ty = elem_ty } };
    const base = self.indexBase(obj, obj_ty, narrowed_child);
    return .{ .slot = .{ .ptr = self.builder.emit(.{ .index_gep = .{ .lhs = base, .rhs = idx } }, self.module.types.ptrTo(elem_ty)), .ty = elem_ty } };
}

/// Store `val` to `p`, converted to the place's type, or apply the compound `op`.
pub fn assignPlace(self: *Lowering, p: Place, val: Ref, op: ast.Assignment.Op) void {
    if (op != .assign) {
        _ = self.lowerPlaceRmw(p, op, val);
        return;
    }
    const ty = placeType(p);
    const val_ty = self.builder.getRefType(val);
    self.storePlace(p, if (val_ty != ty and val_ty != .void and ty != .void) self.coerceToType(val, val_ty, ty) else val);
}

/// Load, apply `op` with `rhs`, store back; yields the STORED value, and reads
/// the place exactly once. No coercion: the operator's result already carries
/// the place's type.
pub fn lowerPlaceRmw(self: *Lowering, p: Place, op: ast.Assignment.Op, rhs: Ref) Ref {
    const loaded = self.loadPlace(p);
    const result = self.emitCompoundOp(loaded, rhs, op, placeType(p));
    self.storePlace(p, result);
    return result;
}

/// Store a value to a GEP, handling both plain and compound assignment.
pub fn storeOrCompound(self: *Lowering, gep: Ref, val: Ref, op: ast.Assignment.Op, ty: TypeId) void {
    assignPlace(self, .{ .slot = .{ .ptr = gep, .ty = ty } }, val, op);
}

/// The value a refused compound assignment yields: a recovery value of the
/// place's type, after the refusal is reported.
fn refusedOperation(self: *Lowering, ty: TypeId) Ref {
    return self.poison(ty);
}

pub fn emitCompoundOp(self: *Lowering, lhs: Ref, rhs: Ref, op: ast.Assignment.Op, ty: TypeId) Ref {
    const rhs_ty = self.builder.getRefType(rhs);
    const cs = self.builder.currentSpan();
    const span = ast.Span{ .start = cs.start, .end = cs.end };
    if (op != .assign and self.diagOperandTypes(compoundAssignToBinaryOp(op), ty, self.operandType(rhs_ty), span))
        return refusedOperation(self, ty);
    const rhs_c = if (self.isVectorType(ty) and !self.isVectorType(rhs_ty))
        (self.meetArithOperands(compoundAssignToBinaryOp(op), lhs, ty, rhs, self.operandType(rhs_ty), span) orelse return refusedOperation(self, ty)).rhs
    else if (rhs_ty != ty and rhs_ty != .void and ty != .void)
        self.coerceToType(rhs, rhs_ty, ty)
    else
        rhs;
    return switch (op) {
        .add_assign => self.builder.add(lhs, rhs_c, ty),
        .sub_assign => self.builder.sub(lhs, rhs_c, ty),
        .mul_assign => self.builder.mul(lhs, rhs_c, ty),
        .div_assign => self.builder.div(lhs, rhs_c, ty),
        .mod_assign => self.builder.emit(.{ .mod = .{ .lhs = lhs, .rhs = rhs_c } }, ty),
        .and_assign => self.builder.emit(.{ .bit_and = .{ .lhs = lhs, .rhs = rhs_c } }, ty),
        .or_assign => self.builder.emit(.{ .bit_or = .{ .lhs = lhs, .rhs = rhs_c } }, ty),
        .xor_assign => self.builder.emit(.{ .bit_xor = .{ .lhs = lhs, .rhs = rhs_c } }, ty),
        .shl_assign => self.builder.emit(.{ .shl = .{ .lhs = lhs, .rhs = rhs_c } }, ty),
        .shr_assign => self.builder.emit(.{ .shr = .{ .lhs = lhs, .rhs = rhs_c } }, ty),
        else => self.emitError("compound_assign", null),
    };
}

// ── Defer / cleanup ─────────────────────────────────────────────

pub fn lowerDefer(self: *Lowering, ds: *const ast.DeferStmt) void {
    var snap = self.narrowSnapshot();
    var i: usize = 0;
    while (i < snap.items.len) {
        var reachable: usize = 0;
        while (reachable < snap.items[i].proofs.len and self.proofReaches(snap.items[i].proofs[reachable])) : (reachable += 1) {}
        if (reachable == 0) {
            _ = snap.swapRemove(i);
        } else {
            snap.items[i].proofs = snap.items[i].proofs[0..reachable];
            i += 1;
        }
    }
    const narrowed = snap.toOwnedSlice(self.alloc) catch &.{};
    self.defer_stack.append(self.alloc, .{ .expr = ds.expr, .narrowed = narrowed }) catch {};
}

/// Emit cleanups from `base`..current in reverse (LIFO) order. Does NOT
/// truncate: a return or error exit terminates only its own CFG edge, and the
/// sibling/success edges lowered afterward still own every cleanup registered
/// before the branch.
pub fn emitDefers(self: *Lowering, base: usize) void {
    var i = self.defer_stack.items.len;
    while (i > base) {
        i -= 1;
        const entry = self.defer_stack.items[i];
        var saved = self.narrowSnapshot();
        defer saved.deinit(self.alloc);
        var at_defer = std.ArrayList(Narrowing).empty;
        at_defer.appendSlice(self.alloc, entry.narrowed) catch {};
        self.narrowRestore(&at_defer);
        self.lowerCleanupBody(entry.expr);
        self.narrowSet(saved.items);
        self.endCleanupProofs(entry.expr);
    }
}

/// Emit cleanups from saved_len..current in reverse (LIFO) order on a block
/// exit, then truncate the stack to saved_len.
pub fn emitBlockDefers(self: *Lowering, saved_len: usize) void {
    // A return that already emitted every defer leaves the stack shorter.
    if (saved_len > self.defer_stack.items.len) return;
    if (!self.currentBlockHasTerminator()) self.emitDefers(saved_len);
    self.defer_stack.shrinkRetainingCapacity(saved_len);
}

/// Emit pending `defer` cleanups for a `break`/`continue` exit: everything
/// registered since the innermost loop's body began, in LIFO order. The stack
/// is NOT truncated — the same entries still belong to the fall-through
/// lowering path after the branch that contains the break; the enclosing block
/// scopes truncate as usual.
pub fn emitLoopExitDefers(self: *Lowering) void {
    self.emitDefers(self.loop_defer_base);
}

/// Run a `defer` cleanup body for its side effects (void context).
/// A braced body lowers as statements (NOT as a value): nothing demands a
/// cleanup body's tail, so its value is discarded. The exit path being lowered
/// may itself stand in value position, so the ambient demand is cleared.
pub fn lowerCleanupBody(self: *Lowering, body: *const Node) void {
    const saved_fbv = self.force_block_value;
    self.force_block_value = false;
    defer self.force_block_value = saved_fbv;
    var demand = self.enterDemand(.none);
    defer demand.restore();
    if (body.data == .block) self.lowerBlock(body) else _ = self.lowerExpr(body);
}

pub fn lowerPush(self: *Lowering, ps: *const ast.PushStmt) void {
    // push Context{...} { body } / push .{...} { body } — allocates a fresh
    // Context on the stack frame, rebinds the lowering's `current_ctx_ref`
    // to it for the body's lexical scope, then restores. No global, no walk.
    if (!self.implicit_ctx_enabled) {
        _ = self.diagnoseMissingContext("`push .{...}` / `push Context{...}`");
        self.lowerBlock(ps.body);
        return;
    }
    const ctx_ty = self.module.types.findByName(self.module.types.internString("Context")) orelse {
        _ = self.diagnoseMissingContext("`push .{...}` / `push Context{...}`");
        self.lowerBlock(ps.body);
        return;
    };
    const saved_ctx_ref = self.current_ctx_ref;
    defer self.current_ctx_ref = saved_ctx_ref;

    const slot = self.builder.alloca(ctx_ty);

    // Inherit-omitted semantics: a `push Context{ ... }` / `push .{ ... }` is a
    // CAPABILITY bag — fields the literal does NOT name are inherited from the
    // ambient context, not zero-inited. Zero-init would install a NULL `io`/
    // `allocator` vtable (a latent crash if the field is later used inside
    // the pushed scope). So seed the new slot from the ambient context,
    // then overwrite only the fields the literal explicitly names.
    //
    // This applies only to a Context / contextual struct-literal context-expr;
    // any other form (e.g. `push some_ctx_value`) keeps the whole-value
    // store (no field-level merge to do).
    const lit: ?*const ast.StructLiteral = switch (ps.context_expr.data) {
        .struct_literal => |*sl| sl,
        else => null,
    };

    if (lit != null and self.current_ctx_ref != Ref.none) {
        // 1. Copy the ambient context into the fresh slot (load + store the
        //    whole struct), so every omitted field carries its current value.
        const ambient = self.builder.load(self.current_ctx_ref, ctx_ty);
        self.builder.store(slot, ambient);

        // 2. Overwrite only the named fields. `push .{...}` / `push Context{...}`
        //    always uses named field-inits; a positional init has no field name
        //    to target, so it is rejected loudly rather than silently writing
        //    the wrong field.
        self.current_ctx_ref = slot; // body + field values see the new slot
        var pushed_jni = false;
        for (lit.?.field_inits) |fi| {
            const fname = fi.name orelse {
                if (self.diagnostics) |d|
                    d.addFmt(.err, ps.context_expr.span, "`push .{{...}}` / `push Context{{...}}` requires named fields (positional init not supported)", .{});
                continue;
            };
            const fl = self.fieldLvaluePtr(slot, ctx_ty, fname) orelse {
                _ = self.emitFieldError(ctx_ty, fname, ps.context_expr.span);
                continue;
            };
            const saved_target_f = self.target_type;
            self.target_type = fl.ty;
            const fval = self.lowerExpr(fi.value);
            self.target_type = saved_target_f;
            const fval_ty = self.builder.getRefType(fval);
            // An interface Context field (`allocator`, `io`) erases NODE-AWARE
            // so an lvalue BORROWS (`push .{ allocator = gpa }` aliases `gpa`);
            // the node-less path cannot tell the lvalue from an rvalue.
            const store_val = if (fval_ty != fl.ty and fval_ty != .void and fl.ty != .void)
                (if (self.getProtocolInfo(fl.ty) != null)
                    self.coerceOrErase(fval, fval_ty, fl.ty, fi.value)
                else
                    self.coerceToType(fval, fval_ty, fl.ty))
            else
                fval;
            self.builder.store(fl.ptr, store_val);
            if (std.mem.eql(u8, fname, "jni")) {
                self.jni_env_stack.append(self.alloc, store_val) catch {};
                pushed_jni = true;
            }
        }
        if (pushed_jni) {
            defer _ = self.jni_env_stack.pop();
            self.lowerBlock(ps.body);
            return;
        }
    } else {
        // Non-literal context-expr, or no ambient context to inherit from:
        // lower the whole value and store it (the original behaviour).
        const saved_target = self.target_type;
        self.target_type = ctx_ty;
        const ctx_val = self.lowerExpr(ps.context_expr);
        self.target_type = saved_target;
        self.builder.store(slot, ctx_val);
        self.current_ctx_ref = slot;
    }

    self.lowerBlock(ps.body);
}

/// Mirror of lowerAssignment's target-typing preamble for ONE multi-assign
/// (target, value) pair: point `self.target_type` at the TARGET's resolved
/// type so the RHS value lowers against it. Without this every RHS lowered
/// against the AMBIENT target_type — the enclosing function's RETURN TYPE
/// while lowering its body — so `go, a = null, 2;` with `go: ?i64` typed the
/// `null` as a zero of i32 and coerceToType then wrapped a PRESENT optional
/// (Some(0)) into the target; enum/struct literals
/// diagnosed against the wrong destination the same way. Pure typing — emits
/// no ops, so it cannot reorder the left-to-right evaluate-all-then-store-all
/// semantics. Caller saves/restores the ambient target_type around the loop.
fn setMultiAssignTargetType(self: *Lowering, target: *const Node, value: *const Node) void {
    switch (target.data) {
        .identifier => |id| {
            var found_local = false;
            if (self.scope) |scope| {
                if (scope.lookup(id.name)) |binding| {
                    self.target_type = binding.ty;
                    found_local = true;
                }
            }
            if (!found_local) {
                // Quiet author-aware lookup (type inference only; the store
                // site diagnoses ambiguity / visibility).
                if (self.lookupGlobal(id.name)) |gi| {
                    switch (self.selectGlobalAuthor(id.name)) {
                        .resolved => |g| self.target_type = g.ty,
                        .untracked => self.target_type = gi.ty,
                        else => {},
                    }
                }
            }
        },
        .call => if (self.fieldCall(target)) |c| {
            if (self.fieldProjection(c)) |field| self.target_type = field.ty;
        },
        .index_expr => |ie| {
            // For `arr[i] = val`, type the RHS against the element type.
            const tgt_obj_ty = self.narrowedContainerChild(ie.object) orelse self.inferExprType(ie.object);
            const elem_ty = self.ptrToArrayElem(tgt_obj_ty) orelse self.ptrToSliceElem(tgt_obj_ty) orelse self.getElementType(tgt_obj_ty);
            if (elem_ty != .void) self.target_type = elem_ty;
        },
        .field_access => |fa| {
            // For `obj.field = val`, type the RHS against the field's type —
            // via the SAME resolver the lvalue-pointer store path uses, so
            // the RHS target type and the store slot can't diverge.
            // Gated like single-assign: only for RHS forms that
            // consume a target type.
            if (rhsNeedsTargetType(self, value)) {
                const obj_ty_raw = self.inferExprType(fa.object);
                const obj_ty = if (!obj_ty_raw.isBuiltin()) blk: {
                    const pinfo = self.module.types.get(obj_ty_raw);
                    break :blk if (pinfo == .pointer) pinfo.pointer.pointee else obj_ty_raw;
                } else obj_ty_raw;
                if (self.fieldLvalueResolve(obj_ty, fa.field)) |res| {
                    self.target_type = res.valueType();
                }
            }
        },
        .deref_expr => |de| {
            // For `p.* = val`, type the RHS against the POINTEE.
            if (rhsNeedsTargetType(self, value)) {
                const ptr_ty = self.inferExprType(de.operand);
                if (!ptr_ty.isBuiltin()) {
                    const pinfo = self.module.types.get(ptr_ty);
                    // Not a pointer → leave target_type alone; the store arm
                    // diagnoses the bad deref target.
                    if (pinfo == .pointer) self.target_type = pinfo.pointer.pointee;
                }
            }
        },
        else => {},
    }
}

pub fn lowerMultiAssign(self: *Lowering, ma: *const ast.MultiAssign) void {
    // Reassignment kills flow narrowing: a fresh value may be null, so an
    // assigned name is not
    // proven present. Mirror lowerAssignment exactly — IDENT targets only
    // (narrowing keys are bare local bindings, never field/index/deref paths),
    // removed BEFORE any RHS lowers, so `o, a = o + 1, 2;` inside an
    // `if o != null` diagnoses the RHS use just like `o = o + 1;` does.
    for (ma.targets) |t| {
        if (t.data == .identifier) self.killNarrowing(t.data.identifier.name);
        noteStorageWrite(self, t);
    }
    const stores_elsewhere = for (ma.targets) |t| {
        if (t.data != .identifier) break true;
    } else false;
    defer if (stores_elsewhere) self.endExposedProofs();

    // Select every namespace-qualified destination before evaluating any RHS.
    // Multi-assignment evaluates all values first, so a later re-resolution
    // cannot be allowed to choose the type/author for an earlier target.
    const qualified_store_verdicts = self.alloc.alloc(QualifiedGlobalStoreVerdict, ma.targets.len) catch @panic("out of memory while selecting multi-assignment targets");
    defer self.alloc.free(qualified_store_verdicts);
    var invalid_qualified_target = false;
    for (ma.targets, 0..) |target, i| {
        qualified_store_verdicts[i] = selectQualifiedGlobalStoreTarget(self, target);
        if (diagnoseQualifiedStoreVerdict(self, qualified_store_verdicts[i]))
            invalid_qualified_target = true;
    }
    // Multi-assignment evaluates every RHS before storing any destination. If
    // one namespace destination is invalid, stop before *all* RHS side effects
    // while still reporting every invalid target in this statement.
    if (invalid_qualified_target) return;

    // Evaluate all RHS values first (left-to-right, each typed against ITS
    // target — see setMultiAssignTargetType), then assign to LHS targets.
    var vals = std.ArrayList(Ref).empty;
    defer vals.deinit(self.alloc);
    var vals_diagnosed = std.ArrayList(bool).empty;
    defer vals_diagnosed.deinit(self.alloc);
    const old_target = self.target_type;
    for (ma.values, 0..) |v, vi| {
        self.target_type = old_target;
        if (vi < ma.targets.len) {
            if (qualified_store_verdicts[vi] == .target) {
                const target = qualified_store_verdicts[vi].target;
                if (rhsNeedsTargetType(self, v)) self.target_type = target.valueType();
            } else {
                setMultiAssignTargetType(self, ma.targets[vi], v);
            }
        }
        const errors_before = if (self.diagnostics) |d| d.errorCount() else 0;
        vals.append(self.alloc, self.lowerExpr(v)) catch unreachable;
        vals_diagnosed.append(self.alloc, if (self.diagnostics) |d| d.errorCount() > errors_before else false) catch unreachable;
    }
    self.target_type = old_target;

    for (ma.targets, 0..) |target, i| {
        if (i >= vals.items.len) break;
        const val = vals.items[i];
        // Root-const write guard — same helper single-
        // assign runs, applied PER TARGET before its store: a member/index
        // target rooted at a `::` const (`CP.x, a = 9, 9;`) would otherwise
        // write through the constant, since the arm below guards IDENT targets
        // only. Diagnose this target and keep going so every bad target in
        // the statement is reported (batched, like consecutive single-assigns).
        if (diagConstRootWrite(self, target)) continue;
        // Context-root write guard — same helper single-assign
        // runs, per target: only pointer-hop chains (pointee writes) proceed.
        if (diagContextRootWrite(self, target)) continue;
        // Nonstore-root write guard — same helper single-assign runs, per
        // target: a member/element write into a storage-less binding's copy
        // (including auto-deref of a pointer field of the copy).
        if (diagNonstoreRootWrite(self, target)) continue;
        // Enclosing-local write guard — same helper single-
        // assign runs, per target: a nested static fn's multi-assign to an
        // enclosing local would store into the dead alloca (silent no-op).
        if (diagEnclosingRootWrite(self, target)) continue;
        if (qualified_store_verdicts[i] == .target) {
            const selected = qualified_store_verdicts[i].target;
            lowerSelectedQualifiedGlobalStore(self, selected, .assign, val, ma.values[i].span);
            continue;
        }
        switch (target.data) {
            .identifier => |id| {
                // Mirror of lowerAssignment's ident arm: local alloca slot
                // → non-alloca
                // scope binding (captures shadow globals) → global fallback →
                // `_` discard → unresolved diagnostic. Without the non-alloca
                // arms an undeclared or module-global target is silently
                // dropped.
                var handled = false;
                // A scope binding that is NOT an alloca (loop/match/error
                // capture, pack-element alias, synthetic receiver) has no
                // storable slot in this arm — remember it so the fall-through
                // can tell "declared but not storable here" apart from
                // "resolves nowhere".
                var nonstore_binding: ?Binding = null;
                if (self.scope) |scope| {
                    if (scope.lookup(id.name)) |binding| {
                        if (!binding.is_alloca) nonstore_binding = binding;
                        if (binding.is_alloca) {
                            handled = true;
                            const val_ty = self.builder.getRefType(val);
                            // Width-mismatched `.none` store guard.
                            if (!self.checkAssignable(val_ty, binding.ty, ma.values[i].span, "assign", id.name)) continue;
                            const store_val = if (val_ty != binding.ty and val_ty != .void and binding.ty != .void)
                                self.coerceToType(val, val_ty, binding.ty)
                            else
                                val;
                            self.builder.store(binding.ref, store_val);
                        }
                    }
                }
                if (!handled) {
                    if (nonstore_binding) |b| {
                        // A scope binding SHADOWS any same-named global —
                        // reads resolve the capture; writes must never resolve
                        // past it to different storage.
                        // The multi-assign spelling (`x, a = v, w`) rejects it
                        // exactly as single-assign does:
                        // diagNonstoreBindingAssign picks the shape-correct
                        // message.
                        diagNonstoreBindingAssign(self, target.span, id.name, b, .whole);
                    } else if (std.mem.eql(u8, id.name, "_")) {
                        // `_` discards this position's value — the multi-assign
                        // spelling of the discard idiom (`a, _ = x, y`).
                        // Multi-assign is always plain '=' (no compound form),
                        // so no `_ OP=` case exists here.
                        // (A `::`-const ident target never reaches this chain:
                        // the per-target diagConstRootWrite guard above already
                        // diagnosed it.)
                    } else if (self.resolveGlobalRef(id.name, target.span)) |gi| {
                        // Module-global target — source-aware:
                        // write the AUTHOR's global, never an unrelated
                        // module's same-named one.
                        const val_ty = self.builder.getRefType(val);
                        if (val_ty != gi.ty and val_ty != .void and gi.ty != .void) {
                            // No coercion to the global's type — bit-mangle guard.
                            if (!self.checkAssignable(val_ty, gi.ty, ma.values[i].span, "assign", id.name)) continue;
                        }
                        const store_val = if (val_ty != gi.ty and val_ty != .void and gi.ty != .void)
                            self.coerceToType(val, val_ty, gi.ty)
                        else
                            val;
                        self.builder.emitVoid(.{ .global_set = .{ .global = gi.id, .value = store_val } }, .void);
                    } else {
                        // The target name resolves to no assignable storage
                        // anywhere: no local slot, no visible global. Without a
                        // diagnostic the store is DISCARDED silently and a
                        // typo'd target in `a, totl = x, y;` compiles and runs.
                        // `resolveGlobalRef` already diagnosed
                        // the ambiguous / not-visible outcomes itself; don't
                        // stack a second error.
                        const already_diagnosed = self.lookupGlobal(id.name) != null and
                            switch (self.selectGlobalAuthor(id.name)) {
                                .ambiguous, .not_visible => true,
                                else => false,
                            };
                        if (!already_diagnosed) {
                            if (self.diagnostics) |d|
                                d.addFmt(.err, target.span, "unresolved '{s}' in assignment — no variable or global with this name; use '{s} := ...' to declare a new variable", .{ id.name, id.name });
                        }
                    }
                }
            },
            .call => {
                if (self.fieldCall(target) == null) {
                    _ = self.emitError("multi_assign_target", target.span);
                    continue;
                }
                const field = self.lowerFieldPlace(target) orelse continue;
                const val_ty = self.builder.getRefType(val);
                if (!self.checkAssignable(val_ty, field.ty, ma.values[i].span, "assign", "field")) continue;
                self.builder.store(field.ptr, self.coerceToType(val, val_ty, field.ty));
            },
            .index_expr => |ie| {
                const narrowed_child = self.narrowedContainerChild(ie.object);
                const obj_ty = narrowed_child orelse self.inferExprType(ie.object);
                const idx = self.lowerIndexOperand(ie.index);
                const elem_ty = self.ptrToArrayElem(obj_ty) orelse self.ptrToSliceElem(obj_ty) orelse self.getElementType(obj_ty);
                // Non-indexable multi-assign base (`ps[i], a = v, w` where
                // `ps: *S`, a struct, etc.): an `index_gep` typed
                // `ptrTo(.unresolved)` panics at LLVM emission — diagnose (same
                // message as single-assign / the read path) and bail instead of
                // building it.
                if (elem_ty == .unresolved) {
                    self.diagNonIndexable(obj_ty, ie.object.span);
                    continue; // hasErrors() aborts before codegen
                }
                if (!self.checkAssignable(self.builder.getRefType(val), elem_ty, ma.values[i].span, "assign", "element")) continue;
                assignPlace(self, indexPlace(self, ie.object, obj_ty, narrowed_child, idx, elem_ty), val, .assign);
            },
            .field_access => |fa| {
                // `alias.member, a = v, w` — store into an imported module's
                // mutable global (the multi-assign sibling). Runs
                // BEFORE lowerExprAsPtr, which cannot address a module alias.
                // Multi-assign is always plain `=`.
                switch (tryLowerQualifiedGlobalStore(self, fa, .assign, val, target.span, ma.values[i].span)) {
                    .handled => continue,
                    .not_applicable => {},
                }
                // `@set` property target: dispatch to the setter with the
                // already-lowered RHS value (multi-assign evaluated all RHS up
                // front). Falls through for an ordinary field.
                if (tryLowerPropertyStore(self, fa, val, target.span)) continue;
                const obj = fieldObject(self, fa.object);
                const obj_ptr = obj.ptr;
                const obj_ty = obj.ty;
                // Reject a direct write to a payload enum variant.
                if (self.diagPayloadVariantWrite(obj_ty, fa.field, target.span)) continue;
                if (!vals_diagnosed.items[i]) checkLengthWordValue(self, obj_ty, fa.field, val, ma.values[i].span);
                // Resolve the target field via the shared lvalue resolver —
                // the same one address-of uses — so a missing field emits a
                // diagnostic instead of defaulting to field 0 / field_ty
                // .unresolved, which silently corrupts a neighbouring field
                // (or panics at LLVM emission).
                switch (self.fieldLvalueMention(obj_ty, fa.field, target.span)) {
                    .diagnosed => {},
                    .resolved => |res| {
                        const place = fieldPlace(self, obj_ptr, obj_ty, res) orelse {
                            _ = self.emitFieldError(obj_ty, fa.field, target.span);
                            continue;
                        };
                        if (!self.checkAssignable(self.builder.getRefType(val), placeType(place), ma.values[i].span, "assign", fa.field)) continue;
                        assignPlace(self, place, val, .assign);
                    },
                    .missing => _ = self.emitFieldError(obj_ty, fa.field, target.span),
                }
            },
            .deref_expr => |de| {
                const ptr = self.lowerExpr(de.operand);
                const pointee_ty = self.derefPointee(&de, ptr) orelse continue;
                const val_ty = self.builder.getRefType(val);
                if (!self.checkAssignable(val_ty, pointee_ty, ma.values[i].span, "assign", "target")) continue;
                const store_val = if (val_ty != pointee_ty and val_ty != .void and pointee_ty != .void)
                    self.coerceToType(val, val_ty, pointee_ty)
                else
                    val;
                self.builder.store(ptr, store_val);
            },
            else => {
                _ = self.emitError("multi_assign_target", target.span);
            },
        }
    }
}

pub fn lowerDestructureDecl(self: *Lowering, dd: *const ast.DestructureDecl) void {
    // Lower the RHS expression (must produce a tuple)
    const saved_fbv = self.force_block_value;
    const saved_target = self.target_type;
    self.force_block_value = true;
    // Same as the unannotated var-decl path: the destructure declares new
    // bindings, so the ambient target type must not type the RHS literals.
    self.target_type = null;
    const ref = self.lowerMarkedExpr(dd.value, false);
    self.force_block_value = saved_fbv;
    self.target_type = saved_target;
    const ty = self.builder.getRefType(ref);

    // Get tuple field info
    if (ty.isBuiltin()) return;
    const ti = self.module.types.get(ty);
    // A STRUCT RHS destructures field-wise like a tuple — `a, b := .{10, 20}`
    // is the spelling (an untyped `.{ }` self-types as an
    // anonymous positional struct), and any struct value destructures in
    // declaration order (tuple parity).
    if (ti == .@"struct") {
        const st = ti.@"struct";
        if (dd.names.len > st.fields.len) return;
        for (dd.names, 0..) |name, i| {
            if (std.mem.eql(u8, name, "_")) continue; // discard
            const field_ty = st.fields[i].ty;
            const field_val = self.builder.structGet(ref, @intCast(i), field_ty);
            const slot = self.builder.alloca(field_ty);
            self.builder.store(slot, field_val);
            if (self.scope) |scope| {
                scope.put(name, .{ .ref = slot, .ty = field_ty, .is_alloca = true });
            }
        }
        return;
    }
    if (ti == .failable) {
        const f = ti.failable;
        const n_vals = self.module.types.failableValueSlotCount(f);
        const abi_len = n_vals + 1;
        if (dd.names.len > abi_len) return;
        const err_dropped = dd.names.len < abi_len or
            std.mem.eql(u8, dd.names[dd.names.len - 1], "_");
        if (err_dropped) {
            if (self.diagnostics) |diags| {
                diags.addFmt(.err, dd.value.span, "the error slot of a failable cannot be dropped — bind it (`v, err := …`) and handle it, or use `try` / `catch`", .{});
            }
        }
        for (dd.names, 0..) |name, i| {
            if (std.mem.eql(u8, name, "_")) continue;
            const field_ty = if (i < n_vals) self.module.types.failableValueSlotType(f, i) else f.err;
            const field_val = self.builder.emit(.{ .struct_get = .{
                .base = ref,
                .field_index = @intCast(i),
                .base_type = ty,
            } }, field_ty);
            const slot = self.builder.alloca(field_ty);
            self.builder.store(slot, field_val);
            if (self.scope) |scope| {
                scope.put(name, .{ .ref = slot, .ty = field_ty, .is_alloca = true });
            }
        }
        self.emitTraceClear();
        return;
    }
}
