const std = @import("std");
const ast = @import("../../ast.zig");
const Node = ast.Node;
const types = @import("../types.zig");
const inst_mod = @import("../inst.zig");

const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const FuncId = inst_mod.FuncId;
const Function = inst_mod.Function;

const lower = @import("../lower.zig");
const lower_protocol = @import("protocol.zig");
const lower_returns = @import("returns.zig");
const lower_init_plan = @import("init_plan.zig");
const lower_build_block = @import("build_block.zig");
const source_site = @import("../../source_site.zig");
const Lowering = lower.Lowering;
const Scope = lower.Scope;

/// What a lowered lambda IS — which decides both where its environment lives
/// and where the environment's fields come from.
///   `.literal` — a written `|…|`: its env is exactly the `_{ … }` it wrote and
///                its body is SEALED against the enclosing scope. The value IS
///                that env, living wherever the binding, parameter, or
///                temporary does; `mem.closure(f, alloc)` is the only thing that
///                copies it anywhere else.
///   `.init_recipe` — the NONESCAPING recipe `@Init(T)` forms: the body is the
///                argument expression as written, so its free names are
///                collected where they are still live, and the value is an
///                erased pair whose env stays in the forming frame's alloca
///                (spec §12.1 forbids choosing heap storage for it).
pub const LambdaKind = enum { literal, init_recipe };

/// A `|…|_{ … }` literal's own type: the env struct the literal IS, together
/// with the function that reads it. The value carries no pointer, so a call
/// hands the function the ADDRESS of whatever storage holds the value.
pub const UniqueLambda = struct {
    func: union(enum) {
        lowered: FuncId,
        formation: *FormationLambda,
    },
    params: []const TypeId,
    ret: TypeId,
};

const FormationLambda = struct {
    lam: *const ast.Lambda,
    env_ty: TypeId,
    bindings: std.StringHashMap(TypeId),
    pack_bindings: ?std.StringHashMap([]const TypeId),
    pack_arg_types: ?std.StringHashMap([]const TypeId),
    scope: Scope,
    context: Lowering.LexicalContext,
    /// The comptime parameters of the inline call whose body forms it, and
    /// that call.
    comptime_param_nodes: @FieldType(Lowering, "comptime_param_nodes"),
    inline_call: ?lower_returns.InlineCall,
    instances: std.ArrayList(UniqueLambda) = .empty,
};

pub fn hasFormationParam(lam: *const ast.Lambda) bool {
    for (lam.params) |p| {
        if (lower_init_plan.boundTargetNode(p.type_expr) != null) return true;
    }
    return false;
}

/// The unique lambda `ty` IS, or null when `ty` is any other type.
pub fn uniqueLambdaOf(self: *Lowering, ty: TypeId) ?UniqueLambda {
    return self.unique_lambdas.get(ty) orelse materializeLambdaFunction(self, ty);
}

/// `uniqueLambdaOf` reaching through one level of `*T`, so `*$F` calls the
/// same function against the env the pointer names.
pub fn uniqueLambdaThrough(self: *Lowering, ty: TypeId) ?UniqueLambda {
    if (uniqueLambdaOf(self, ty)) |u| return u;
    if (ty.isBuiltin()) return null;
    const info = self.module.types.get(ty);
    if (info != .pointer) return null;
    return uniqueLambdaOf(self, info.pointer.pointee);
}

/// The signature a value is callable at.
pub const CallableSig = struct { params: []const TypeId, ret: TypeId };

/// The `impl (sig) for T` a value of type `ty` calls through, reaching through
/// one level of `*T` — a pointer to a callable nominal calls the same `call`.
pub fn callableNominalThrough(self: *Lowering, ty: TypeId) ?lower_protocol.CallableNominal {
    if (self.callable_nominals.get(ty)) |cn| return cn;
    if (ty.isBuiltin()) return null;
    const info = self.module.types.get(ty);
    if (info != .pointer) return null;
    return self.callable_nominals.get(info.pointer.pointee);
}

/// The four shapes a VALUE is callable at.
pub const ValueCallee = union(enum) {
    unique: UniqueLambda,
    nominal: lower_protocol.CallableNominal,
    closure: types.TypeInfo.ClosureInfo,
    fn_ptr: types.TypeInfo.FunctionInfo,
};

/// The one ordered classification of a callable value. A unique lambda, a
/// callable nominal and a function are reached through one level of `*T`; a
/// `Closure` is matched on `ty` itself, so `*Closure(…)` is not callable.
pub fn callableShapeOf(self: *Lowering, ty: TypeId) ?ValueCallee {
    if (uniqueLambdaThrough(self, ty)) |u| return .{ .unique = u };
    if (callableNominalThrough(self, ty)) |cn| return .{ .nominal = cn };
    if (fnTypeThrough(self, ty)) |f| return .{ .fn_ptr = self.module.types.get(f).function };
    if (ty.isBuiltin()) return null;
    return switch (self.module.types.get(ty)) {
        .closure => |c| .{ .closure = c },
        else => null,
    };
}

/// The function type a callee of type `ty` calls: `ty` itself, or the pointee
/// of a `*F`, whose call reads the function the pointer names.
pub fn fnTypeThrough(self: *Lowering, ty: TypeId) ?TypeId {
    if (ty.isBuiltin()) return null;
    const info = self.module.types.get(ty);
    if (info == .function) return ty;
    if (info != .pointer or info.pointer.pointee.isBuiltin()) return null;
    return if (self.module.types.get(info.pointer.pointee) == .function) info.pointer.pointee else null;
}

/// The signature `ty` is callable at, or null when nothing calls it.
pub fn callableSigOf(self: *Lowering, ty: TypeId) ?CallableSig {
    return switch (callableShapeOf(self, ty) orelse return null) {
        .unique => |u| .{ .params = u.params, .ret = u.ret },
        .nominal => |cn| .{ .params = cn.params, .ret = cn.ret },
        .closure => |c| .{ .params = c.params, .ret = c.ret },
        .fn_ptr => |f| .{ .params = f.params, .ret = f.ret },
    };
}

/// Does an active binding decide `$name`?
fn binderIsBound(self: *Lowering, name: []const u8) bool {
    const bindings = self.type_bindings orelse return false;
    return (bindings.get(name) orelse return false) != .unresolved;
}

/// Does an active binding decide the pack `$name`?
fn packIsBound(self: *Lowering, name: []const u8) bool {
    if (self.pack_bindings) |pb| if (pb.contains(name)) return true;
    if (self.pack_arg_types) |pat| if (pat.contains(name)) return true;
    return false;
}

/// The `$` binder an annotation writes that nothing at this lowering can
/// decide, or null when every binder it writes is bound. The answer comes from
/// the annotation AST because interning loses some of what was written (a pack
/// collapses to a 0-arity closure, a phantom instance keeps no field).
///
/// `root` is the annotation itself: `$I/@Init(X)` there is a formation
/// parameter, whose binder the argument decides, so only `X` is still open.
/// The same spelling under a wrapper is an ordinary unbound binder.
pub fn unboundSignatureBinder(self: *Lowering, node: *const Node, root: bool) ?[]const u8 {
    switch (node.data) {
        .type_expr => |te| {
            if (root) {
                if (lower_init_plan.boundTargetNode(node)) |target| return unboundSignatureBinder(self, target, false);
                if (lower_build_block.boundProtocolNode(node)) |protocol| return unboundSignatureBinder(self, protocol, false);
            }
            if (te.is_generic and !binderIsBound(self, te.name)) return te.name;
            for (te.protocol_constraints) |bound| if (unboundSignatureBinder(self, bound, false)) |n| return n;
        },
        .optional_type_expr => |o| return unboundSignatureBinder(self, o.inner_type, false),
        .pointer_type_expr => |p| return unboundSignatureBinder(self, p.pointee_type, false),
        .many_pointer_type_expr => |m| return unboundSignatureBinder(self, m.element_type, false),
        .slice_type_expr => |s| return unboundSignatureBinder(self, s.element_type, false),
        .array_type_expr => |a| return unboundSignatureBinder(self, a.element_type, false),
        .spread_expr => |s| return unboundSignatureBinder(self, s.operand, false),
        .parameterized_type_expr => |pt| {
            for (pt.args) |arg| if (unboundSignatureBinder(self, arg, false)) |n| return n;
        },
        .function_type_expr => |ft| {
            for (ft.param_types) |pt| if (unboundSignatureBinder(self, pt, false)) |n| return n;
            if (ft.return_type) |rt| return unboundSignatureBinder(self, rt, false);
        },
        .closure_type_expr => |ct| {
            if (ct.pack_name) |pn| if (!packIsBound(self, pn)) return pn;
            for (ct.param_types) |pt| if (unboundSignatureBinder(self, pt, false)) |n| return n;
            if (ct.return_type) |rt| return unboundSignatureBinder(self, rt, false);
        },
        .tuple_type_expr => |tt| {
            for (tt.field_types) |ft| if (unboundSignatureBinder(self, ft, false)) |n| return n;
        },
        .return_type_expr => |rt| {
            for (rt.field_types) |ft| if (unboundSignatureBinder(self, ft, false)) |n| return n;
        },
        .struct_decl => |sd| {
            for (sd.field_types) |written| if (written) |ft| if (unboundSignatureBinder(self, ft, false)) |n| return n;
        },
        .union_decl => |ud| {
            for (ud.field_types) |ft| if (unboundSignatureBinder(self, ft, false)) |n| return n;
        },
        .enum_decl => |ed| {
            for (ed.variant_types) |vt| if (vt) |t| {
                if (unboundSignatureBinder(self, t, false)) |n| return n;
            };
            if (ed.backing_type) |bt| return unboundSignatureBinder(self, bt, false);
        },
        else => {},
    }
    return null;
}

/// `unboundSignatureBinder` on an annotation root, silent when resolving that
/// annotation already reported against it — an unknown type or a pack index
/// outside its binding is one error, not two.
fn unreportedUnboundBinder(self: *Lowering, node: *const Node, errors_before: usize) ?[]const u8 {
    const diags = self.diagnostics orelse return null;
    if (diags.errorCount() > errors_before) return null;
    return unboundSignatureBinder(self, node, true);
}

/// The function a lambda body lowers to, against the env struct the value IS:
/// its params from the annotations, the target's shape, or `sig_target`, its
/// return from the annotation, the target, or the body. Captures reach the body
/// through the env parameter by name and type alone, so the same body lowers
/// from a literal in place or from its env type on demand.
const LambdaFn = struct {
    func_id: FuncId,
    user_params: []const TypeId,
    ret_ty: TypeId,
    wants_ctx: bool,
};

const LambdaSignature = struct {
    params: []const Function.Param,
    ret: TypeId,
    wants_ctx: bool,
    /// The value an inferred return could not be typed from.
    untyped: ?ast.Span = null,

    fn userParams(self: LambdaSignature, alloc: std.mem.Allocator) []const TypeId {
        const base: usize = if (self.wants_ctx) 2 else 1;
        const result = alloc.alloc(TypeId, self.params.len - base) catch unreachable;
        for (self.params[base..], result) |p, *ty| ty.* = p.ty;
        return result;
    }
};

fn lambdaSignature(self: *Lowering, lam: *const ast.Lambda, env_ty: TypeId, sig_target: ?CallableSig) LambdaSignature {
    var signature = lambdaParams(self, lam, sig_target);
    const answer = lambdaReturn(self, lam, signature, env_ty, sig_target);
    signature.ret = answer.ret;
    signature.untyped = answer.untyped;
    return signature;
}

/// A lambda's parameter list: the ctx and env slots, then each user parameter
/// from its annotation, the target's shape, or `sig_target`. The return is
/// left for `lambdaReturn`.
fn lambdaParams(self: *Lowering, lam: *const ast.Lambda, sig_target: ?CallableSig) LambdaSignature {
    // Build param list. Convention when implicit_ctx is enabled:
    //   slot 0 = __sx_ctx: *void
    //   slot 1 = env: *void
    //   slot 2+ = user params
    // Without implicit_ctx, env is slot 0 and user params follow.
    var params = std.ArrayList(Function.Param).empty;
    const env_ptr_ty = self.module.types.ptrTo(.void);
    const lambda_wants_ctx = self.implicit_ctx_enabled;
    if (lambda_wants_ctx) {
        params.append(self.alloc, .{
            .name = self.module.types.internString("__sx_ctx"),
            .ty = env_ptr_ty,
        }) catch unreachable;
    }
    params.append(self.alloc, .{
        .name = self.module.types.internString("env"),
        .ty = env_ptr_ty,
    }) catch unreachable;
    // Get target closure param types for inference (from Closure(T1, T2) -> R annotations)
    const target_closure_params: ?[]const TypeId = blk: {
        if (self.target_type) |tt| {
            if (!tt.isBuiltin()) {
                const tti = self.module.types.get(tt);
                if (tti == .closure) break :blk tti.closure.params;
                // Unwrap ?Closure(...) → Closure(...)
                if (tti == .optional) {
                    const inner = tti.optional.child;
                    if (!inner.isBuiltin()) {
                        const inner_info = self.module.types.get(inner);
                        if (inner_info == .closure) break :blk inner_info.closure.params;
                    }
                }
            }
        }
        if (sig_target) |s| break :blk s.params;
        break :blk null;
    };
    for (lam.params, 0..) |p, pi| {
        const pty: TypeId = blk: {
            // Unannotated lambda params take their type positionally from
            // the target `Closure(T0, …)` signature. Resolve them here so
            // `resolveParamType` (which would diagnose a missing annotation)
            // is only called for params that carry one. A slot nothing has
            // decided is no answer — stamping it onto the IR function reaches
            // codegen — so it falls to the diagnostic, as the ret arm does.
            if (p.type_expr.data == .inferred_type) {
                if (target_closure_params != null and pi < target_closure_params.?.len and
                    target_closure_params.?[pi] != .unresolved)
                {
                    break :blk target_closure_params.?[pi];
                }
                if (self.diagnostics) |d| {
                    d.addFmt(.err, p.type_expr.span, "cannot infer type of lambda parameter '{s}'; annotate it or use the lambda where a closure type is expected", .{p.name});
                }
                break :blk .unresolved;
            }
            const errors_before = if (self.diagnostics) |d| d.errorCount() else 0;
            const declared = self.resolveParamType(&p);
            if (unreportedUnboundBinder(self, p.type_expr, errors_before)) |binder| {
                if (self.diagnostics) |d| {
                    d.addFmt(.err, p.type_expr.span, "lambda parameter '{s}' cannot be generic; a lambda is a value, so give '${s}' a concrete type", .{ p.name, binder });
                }
            }
            break :blk declared;
        };
        params.append(self.alloc, .{
            .name = self.module.types.internString(p.name),
            .ty = pty,
        }) catch unreachable;
    }
    return .{ .params = params.items, .ret = .unresolved, .wants_ctx = lambda_wants_ctx };
}

/// A lambda's return: its annotation, the target's or `sig_target`'s resolved
/// return, or the body's returns typed under its parameters and env fields.
fn lambdaReturn(self: *Lowering, lam: *const ast.Lambda, signature: LambdaSignature, env_ty: TypeId, sig_target: ?CallableSig) struct { ret: TypeId, untyped: ?ast.Span } {
    const user_param_base: usize = if (signature.wants_ctx) 2 else 1;
    var untyped: ?ast.Span = null;
    const ret_ty = blk: {
        if (lam.return_type) |rt| {
            const errors_before = if (self.diagnostics) |d| d.errorCount() else 0;
            const declared = self.resolveTypeWithBindings(rt);
            if (unreportedUnboundBinder(self, rt, errors_before)) |binder| {
                if (self.diagnostics) |d| {
                    d.addFmt(.err, rt.span, "lambda return type cannot be generic; a lambda is a value, so give '${s}' a concrete type", .{binder});
                }
            }
            break :blk declared;
        }
        // Use target closure return type if available — but only when it's
        // a resolved type. An `.unresolved` ret comes from an unbound
        // generic (`Closure(..) -> $R`); fall through to infer it from the
        // body so the concrete return drives `$R` inference at the call site.
        if (self.target_type) |tt| {
            if (!tt.isBuiltin()) {
                const tti = self.module.types.get(tt);
                if (tti == .closure and tti.closure.ret != .unresolved) break :blk tti.closure.ret;
                // Unwrap ?Closure(...) → Closure(...)
                if (tti == .optional) {
                    const inner = tti.optional.child;
                    if (!inner.isBuiltin()) {
                        const inner_info = self.module.types.get(inner);
                        if (inner_info == .closure and inner_info.closure.ret != .unresolved) break :blk inner_info.closure.ret;
                    }
                }
            }
        }
        if (sig_target) |s| if (s.ret != .unresolved) break :blk s.ret;
        // Without an annotation the body's returns, typed under its parameters
        // and env fields, give the return.
        var param_types = std.ArrayList(TypeId).empty;
        defer param_types.deinit(self.alloc);
        for (signature.params[user_param_base..]) |p| param_types.append(self.alloc, p.ty) catch unreachable;
        const answer = lower_returns.ofLambda(self, lam, param_types.items, env_ty, handsBackTail(lam, sig_target)) orelse break :blk .unresolved;
        const inferred: TypeId = switch (answer) {
            .type => |ty| ty,
            .untyped => |span| value: {
                untyped = span;
                break :value .unresolved;
            },
        };
        break :blk inferred;
    };
    return .{ .ret = ret_ty, .untyped = untyped };
}

/// Whether a lambda's tail is its value: an expression body, or a block formed
/// against a callable demand whose return binder it leaves unbound.
pub fn handsBackTail(lam: *const ast.Lambda, sig_target: ?CallableSig) bool {
    if (lam.body.data != .block) return true;
    const sig = sig_target orelse return false;
    return sig.ret == .unresolved;
}

/// The body a literal formed here belongs to.
pub fn lambdaOwner(self: *Lowering) lower.LambdaOwner {
    if (self.forming_instance) |n| return .{ .instance = n };
    const func = self.builder.cursor.func orelse return .{ .function = null };
    return self.init_recipe_owners.get(func) orelse .{ .function = func };
}

/// The name of what `lam` forms, `__lambda` for its function and `__env` for
/// its env struct, after the line and column its body starts at in `source`,
/// so the code std lowers for one host and not another cannot move it.
/// Outside the main file the literal's module path qualifies it, so a library
/// literal never takes a name of the program's. A name asked again takes the
/// count of the times it was asked before.
fn literalName(self: *Lowering, comptime kind: []const u8, lam: *const ast.Lambda, source: ?[]const u8) []const u8 {
    const file = lam.body.source_file orelse source;
    var name = std.ArrayList(u8).empty;
    if (file) |f| if (moduleQualifier(self, f)) |module| {
        name.print(self.alloc, "{s}.", .{module}) catch @panic("out of memory");
    };
    name.appendSlice(self.alloc, kind) catch @panic("out of memory");
    if (self.diagnostics orelse self.muted_diagnostics) |d| {
        const at = d.locate(file, lam.body.span.start);
        name.print(self.alloc, "_{d}_{d}", .{ at.line, at.col }) catch @panic("out of memory");
    }
    const entry = self.literal_names.getOrPut(self.alloc, name.items) catch @panic("out of memory");
    if (!entry.found_existing) {
        entry.value_ptr.* = 0;
        return name.items;
    }
    entry.value_ptr.* += 1;
    return std.fmt.allocPrint(self.alloc, "{s}__{d}", .{ name.items, entry.value_ptr.* }) catch @panic("out of memory");
}

/// The module path that qualifies a name formed in `file`; null in the main file.
fn moduleQualifier(self: *Lowering, file: []const u8) ?[]const u8 {
    const main = self.main_file orelse return null;
    if (std.mem.eql(u8, file, main)) return null;
    const path = source_site.normalizeModulePath(self.alloc, file, self.stdlib_paths, self.mainDir()) catch @panic("out of memory");
    return source_site.modulePrefix(self.alloc, path) catch @panic("out of memory");
}

/// What names the function `lowerLambdaFunction` begins, when no fold attempt
/// returned a slot for it.
const LambdaName = union(enum) {
    /// A literal written in this file: `literalName` names it.
    written: ?[]const u8,
    given: []const u8,
};

fn lowerLambdaFunction(self: *Lowering, lam: *const ast.Lambda, name: LambdaName, env_struct_ty: TypeId, sig_target: ?CallableSig, kind: LambdaKind) LambdaFn {
    const saved_cursor = self.builder.cursor;
    const owner = lambdaOwner(self);
    const saved_scope = self.scope;

    // The function exists before its return is inferred, so outside a function
    // instance the body's literals form under it alike when typed and lowered.
    var signature = lambdaParams(self, lam, sig_target);
    const lambda_wants_ctx = signature.wants_ctx;
    const user_param_base: usize = if (lambda_wants_ctx) 2 else 1;
    const key = lower.LambdaKey{ .lam = lam, .owner = owner };
    const name_id = if (self.returned_lambdas.fetchRemove(key)) |returned| self.module.getFunction(returned.value).name else self.module.types.internString(switch (name) {
        .written => |source| literalName(self, "__lambda", lam, source),
        .given => |given| given,
    });
    const func_id = self.builder.beginFunction(name_id, signature.params, .unresolved);
    self.builder.currentFunc().source_file = lam.body.source_file orelse switch (name) {
        .written => |source| source,
        .given => null,
    };
    self.builder.currentFunc().decl_span = .{ .start = lam.body.span.start, .end = lam.body.span.end };
    if (kind == .init_recipe) self.init_recipe_owners.put(func_id, owner) catch unreachable;
    const answer = lambdaReturn(self, lam, signature, env_struct_ty, sig_target);
    signature.ret = answer.ret;
    signature.untyped = answer.untyped;
    const ret_ty = signature.ret;
    self.builder.currentFunc().ret = ret_ty;
    self.builder.currentFunc().has_implicit_ctx = lambda_wants_ctx;

    // Param-slot layout: ctx at 0 (if present), env at ctx_slots,
    // user args at ctx_slots+1.
    const lambda_ctx_slots: u32 = if (lambda_wants_ctx) 1 else 0;
    const env_param_idx: u32 = lambda_ctx_slots;
    const user_param_base_lam: u32 = lambda_ctx_slots + 1;

    // Save + rebind current_ctx_ref so the body's sx-to-sx calls
    // forward the trampoline's own ctx (slot 0).
    const saved_ctx_ref_lam = self.current_ctx_ref;
    defer self.current_ctx_ref = saved_ctx_ref_lam;
    if (lambda_wants_ctx) self.current_ctx_ref = Ref.fromIndex(0);

    // A lambda is its own function: its `return` must drain only ITS OWN
    // `defer`s, not the enclosing function's. Open a fresh defer window
    // (like `lowerFunction`/`monomorphizeFunction`) and restore on exit —
    // otherwise lowering a closure literal inside a `defer` body re-enters
    // the enclosing function's defer drain (infinite recursion).
    const saved_func_defer_base = self.func_defer_base;
    const saved_defer_len = self.defer_stack.items.len;
    defer {
        self.func_defer_base = saved_func_defer_base;
        self.defer_stack.shrinkRetainingCapacity(saved_defer_len);
    }
    self.func_defer_base = saved_defer_len;

    // Create entry block
    const entry_name = self.module.types.internString("entry");
    const entry = self.builder.appendBlock(entry_name, &.{});
    self.builder.switchToBlock(entry);

    // The body's scope. It carries the enclosing chain so the boundary lookups
    // can NAME an enclosing local the body reached for; `.lambda` is what makes
    // every plain lookup stop here, so the body binds its params and its env
    // fields and nothing else.
    var lambda_scope = Scope.init(self.alloc, saved_scope, &self.next_binding_id);
    lambda_scope.boundary = .lambda;
    self.scope = &lambda_scope;

    // The enclosing pack-fn mono's pack state must NOT leak into the lambda
    // body: its `args[i]` substitution nodes name the mono's `__pack_*`
    // params, which don't exist in this function (a deferred re-expansion
    // would read a dead frame). The body is a separate function; a
    // captured pack was materialized into a TUPLE by `collectCaptures` and is
    // bound from the env like any capture, so `..args` / `args[i]` lower
    // through the ordinary tuple paths here. Mirrors the clears in
    // `lazyLowerFunction` / `monomorphizeFunction`.
    const saved_lam_pan = self.pack_arg_nodes;
    const saved_lam_ppc = self.pack_param_count;
    const saved_lam_pat = self.pack_arg_types;
    const saved_lam_pcon = self.pack_constraint;
    self.pack_arg_nodes = null;
    self.pack_param_count = null;
    self.pack_arg_types = null;
    self.pack_constraint = null;

    // A unique value IS its env, so the body binds each field straight through
    // the caller's storage: a write reaches the value the caller holds, and
    // nothing is snapshotted per call.
    if (env_struct_ty != .void) {
        const env_param_ref = Ref.fromIndex(env_param_idx);
        const fields = self.module.types.get(env_struct_ty).@"struct".fields;
        for (fields, 0..) |field, i| {
            const field_ptr = self.builder.structGepTyped(env_param_ref, @intCast(i), self.module.types.ptrTo(field.ty), env_struct_ty);
            lambda_scope.put(self.module.types.getString(field.name), .{ .ref = field_ptr, .ty = field.ty, .is_alloca = true });
        }
    }

    // Also need parent scope for function lookups (but not variable lookups)
    // Set up fn_names from parent scope chain
    {
        var s: ?*Scope = saved_scope;
        while (s) |scope| {
            var it = scope.fn_names.iterator();
            while (it.next()) |e| {
                if (!lambda_scope.fn_names.contains(e.key_ptr.*)) {
                    lambda_scope.fn_names.put(e.key_ptr.*, e.value_ptr.*) catch {};
                }
            }
            s = scope.parent;
        }
    }

    // Bind params (user args start at user_param_base_lam, shifted past ctx + env).
    // Use the signature types computed above (`params`), which already
    // applied contextual typing from the target closure to untyped params —
    // `resolveParamType` alone would drop it and default each to i64.
    for (lam.params, 0..) |p, i| {
        const pty = signature.params[user_param_base + i].ty;
        const param_ref = Ref.fromIndex(user_param_base_lam + @as(u32, @intCast(i)));
        if (pty == .void) {
            self.bindVoidParam(p.name, p.type_expr, param_ref);
            continue;
        }
        const slot = self.builder.alloca(pty);
        self.builder.store(slot, param_ref);
        lambda_scope.put(p.name, .{ .ref = slot, .ty = pty, .is_alloca = true });
    }

    // Lower body — capture last expression as return value. The
    // `in_lambda_body` flag scopes the lambda-specific `raise`-not-failable
    // hint; save/restore so a lambda nested inside a regular function (or a
    // lambda inside a lambda) restores the enclosing context.
    const saved_in_lambda = self.in_lambda_body;
    self.in_lambda_body = true;
    // A lambda is its own function boundary: an enclosing `-> (x: A, y: B)`
    // function's named-return slots are not this body's to synthesize.
    const saved_nrn_lam = self.named_return_names;
    const saved_nrd_lam = self.named_return_defaults;
    self.named_return_names = null;
    self.named_return_defaults = null;
    defer {
        self.named_return_names = saved_nrn_lam;
        self.named_return_defaults = saved_nrd_lam;
    }
    // The body reads its OWN declared return type through the shared owner,
    // exactly as a named fn's body does: enum literals in an arrow body resolve
    // against `-> E`, and the enclosing expression's target — the closure type
    // itself when the literal sits in a call argument — does not leak in as the
    // body's destination.
    self.lowerFunctionBody(lam.body, ret_ty, signature.untyped != null);
    if (signature.untyped) |span| if (!self.expansion.awaiting()) lower_returns.refuseUntypedValue(self, span, null);
    self.in_lambda_body = saved_in_lambda;
    self.ensureTerminator(ret_ty);
    self.builder.finalize();
    self.lambdaEnded(func_id, key);

    // Restore builder state
    self.scope = saved_scope;
    self.pack_arg_nodes = saved_lam_pan;
    self.pack_param_count = saved_lam_ppc;
    self.pack_arg_types = saved_lam_pat;
    self.pack_constraint = saved_lam_pcon;
    lambda_scope.deinit();
    self.builder.restoreCursor(saved_cursor);
    self.current_ctx_ref = saved_ctx_ref_lam;

    return .{ .func_id = func_id, .user_params = signature.userParams(self.alloc), .ret_ty = ret_ty, .wants_ctx = lambda_wants_ctx };
}

fn formationLambda(self: *Lowering, lam: *const ast.Lambda, env_ty: TypeId, sig_target: ?CallableSig) UniqueLambda {
    if (self.unique_lambdas.get(env_ty)) |u| return u;
    const signature = lambdaSignature(self, lam, env_ty, sig_target);
    const params = signature.userParams(self.alloc);
    const formation = self.alloc.create(FormationLambda) catch unreachable;
    formation.* = .{
        .lam = lam,
        .env_ty = env_ty,
        .bindings = if (self.type_bindings) |b| b.clone() catch unreachable else std.StringHashMap(TypeId).init(self.alloc),
        .pack_bindings = if (self.pack_bindings) |b| b.clone() catch unreachable else null,
        .pack_arg_types = if (self.pack_arg_types) |b| b.clone() catch unreachable else null,
        .scope = Scope.init(self.alloc, null, &self.next_binding_id),
        .context = self.lexicalContext(),
        .comptime_param_nodes = if (self.comptime_param_nodes) |nodes| nodes.clone() catch unreachable else null,
        .inline_call = if (self.inline_call) |call| call.clone(self.alloc) else null,
    };
    formation.context.view = .{ .floor = null, .captured = self.captureLocalTypes() };
    var scope = self.scope;
    while (scope) |s| : (scope = s.parent) {
        var names = s.fn_names.iterator();
        while (names.next()) |e| {
            if (!formation.scope.fn_names.contains(e.key_ptr.*))
                formation.scope.fn_names.put(e.key_ptr.*, e.value_ptr.*) catch unreachable;
        }
        var bindings = s.map.iterator();
        while (bindings.next()) |e| {
            if (!formation.scope.map.contains(e.key_ptr.*))
                formation.scope.map.put(e.key_ptr.*, e.value_ptr.*) catch unreachable;
        }
    }
    const u = UniqueLambda{ .func = .{ .formation = formation }, .params = params, .ret = signature.ret };
    self.unique_lambdas.put(env_ty, u) catch unreachable;
    return u;
}

/// Formation binders belong to the argument's implementor, including its source site.
pub fn specializeFormationLambda(self: *Lowering, u: UniqueLambda, arg_types: []const TypeId) UniqueLambda {
    const formation = switch (u.func) {
        .lowered => return u,
        .formation => |f| f,
    };
    const params = self.alloc.dupe(TypeId, u.params) catch unreachable;
    defer self.alloc.free(params);
    var bindings = formation.bindings.clone() catch unreachable;
    defer bindings.deinit();
    for (formation.lam.params, params, arg_types) |p, *ty, arg_ty| {
        if (lower_init_plan.boundTargetNode(p.type_expr) == null) continue;
        ty.* = arg_ty;
        bindings.put(p.type_expr.data.type_expr.name, ty.*) catch unreachable;
    }
    for (formation.instances.items) |instance| {
        if (std.mem.eql(TypeId, instance.params, params)) return instance;
    }

    var guard = Lowering.NestedBodyGuard.enterCached(self);
    defer guard.restore();
    // A specialization is reached only by lowering it, so the literals its body
    // forms belong to its own function whether typed or lowered. Its body reads
    // the comptime parameters of the inline call that formed it, wherever it is
    // called.
    self.forming_instance = null;
    self.comptime_param_nodes = formation.comptime_param_nodes;
    self.inline_call = formation.inline_call;
    const saved_scope = self.scope;
    const saved_source = self.lexicalContext();
    const saved_bindings = self.type_bindings;
    const saved_packs = self.pack_bindings;
    const saved_pack_types = self.pack_arg_types;
    const saved_target = self.target_type;
    self.scope = &formation.scope;
    self.restoreLexicalContext(formation.context);
    self.type_bindings = bindings;
    self.pack_bindings = formation.pack_bindings;
    self.pack_arg_types = formation.pack_arg_types;
    self.target_type = null;
    defer {
        self.scope = saved_scope;
        self.restoreLexicalContext(saved_source);
        self.type_bindings = saved_bindings;
        self.pack_bindings = saved_packs;
        self.pack_arg_types = saved_pack_types;
        self.target_type = saved_target;
    }
    const fnp = lowerLambdaFunction(self, formation.lam, .{ .written = self.current_source_file }, formation.env_ty, .{ .params = u.params, .ret = .unresolved }, .literal);
    const instance = UniqueLambda{ .func = .{ .lowered = fnp.func_id }, .params = fnp.user_params, .ret = fnp.ret_ty };
    formation.instances.append(self.alloc, instance) catch unreachable;
    return instance;
}

pub fn formationCallResult(self: *Lowering, u: UniqueLambda, args: []const *const Node) TypeId {
    if (u.func == .lowered or args.len != u.params.len) return u.ret;
    const arg_types = self.alloc.dupe(TypeId, u.params) catch unreachable;
    defer self.alloc.free(arg_types);
    for (u.params, args, arg_types) |param, arg, *ty| {
        if (self.initTargetOf(param)) |target| ty.* = lower_init_plan.argumentType(self, arg, target, self.inferExprType(arg));
    }
    return specializeFormationLambda(self, u, arg_types).ret;
}

/// The function of a written literal whose env type is known but whose literal
/// has not lowered yet: a member holding it may compile first.
pub fn materializeLambdaFunction(self: *Lowering, env_ty: TypeId) ?UniqueLambda {
    const written = self.env_lambdas.get(env_ty) orelse return null;
    const lam = written.lam;
    if (hasFormationParam(lam)) return formationLambda(self, lam, env_ty, null);
    if (self.materializing_lambdas.contains(env_ty)) return null;
    self.materializing_lambdas.put(env_ty, {}) catch {};
    defer _ = self.materializing_lambdas.remove(env_ty);
    const saved_target = self.target_type;
    self.target_type = null;
    defer self.target_type = saved_target;
    var nested_guard = Lowering.NestedBodyGuard.enterKept(self);
    defer nested_guard.restore();
    const fnp = lowerLambdaFunction(self, lam, .{ .written = written.source_file }, env_ty, self.env_lambda_sigs.get(env_ty), .literal);
    const u = UniqueLambda{ .func = .{ .lowered = fnp.func_id }, .params = fnp.user_params, .ret = fnp.ret_ty };
    self.unique_lambdas.put(env_ty, u) catch {};
    return u;
}

/// The env struct a written literal IS: one field per `_{ … }` entry, typed as
/// the entry's expression, interned once so the typer and the lowering agree.
/// Null when an entry's type is not known before lowering; the literal then
/// names its env struct as it lowers.
pub fn lambdaEnvType(self: *Lowering, lam: *const ast.Lambda) ?TypeId {
    const key = lower.LambdaKey{ .lam = lam, .owner = lambdaOwner(self) };
    if (self.lambda_env_types.get(key)) |ty| return ty;
    const fields = self.alloc.alloc(types.TypeInfo.StructInfo.Field, lam.env.len) catch unreachable;
    const saved_target = self.target_type;
    self.target_type = null;
    defer self.target_type = saved_target;
    for (lam.env, 0..) |f, i| {
        const ty = self.inferExprType(f.value);
        if (ty == .unresolved) return null;
        fields[i] = .{ .name = self.module.types.internString(f.name), .ty = ty };
    }
    const ty = self.module.types.intern(.{ .@"struct" = .{
        .name = self.module.types.internString(literalName(self, "__env", lam, self.current_source_file)),
        .fields = fields,
    } });
    self.lambda_env_types.put(key, ty) catch {};
    self.env_lambdas.put(ty, .{ .lam = lam, .source_file = self.current_source_file }) catch {};
    if (self.lambda_sig_target) |sig| self.env_lambda_sigs.put(ty, sig) catch @panic("out of memory");
    return ty;
}

pub fn lowerLambda(self: *Lowering, lam: *const ast.Lambda) Ref {
    return lowerLambdaTyped(self, lam, .literal, null);
}

/// `lowerLambda` with the two knobs a compiler-formed recipe needs: which
/// `LambdaKind` it is, and which type the resulting `{fnPtr, env}` value
/// carries. `result_ty` must have the same closure shape the lambda lowers to —
/// it renames the value (`@Init(V)` instead of `Closure(*V)`), never reshapes it.
pub fn lowerLambdaTyped(self: *Lowering, lam: *const ast.Lambda, kind: LambdaKind, result_ty: ?TypeId) Ref {
    const memo_key = lower.LambdaKey{ .lam = lam, .owner = lambdaOwner(self) };
    // A written `_{ … }` makes the literal's value its own env struct. Every
    // field is evaluated HERE, in the forming frame, before the guard below
    // retires the enclosing flow state.
    var written_env = std.ArrayList(CaptureInfo).empty;
    defer written_env.deinit(self.alloc);
    {
        const saved_env_target = self.target_type;
        self.target_type = null;
        defer self.target_type = saved_env_target;
        for (lam.env) |f| {
            const ref = self.lowerExpr(f.value);
            const ty = self.builder.getRefType(ref);
            // A build block's environment points at the frame that formed it,
            // and a literal may outlive that frame. Refused, but still bound:
            // the diagnostic halts before codegen, and binding it keeps the
            // body from cascading.
            self.rejectBlockCapture(ty, f.name, f.value.span);
            written_env.append(self.alloc, .{
                .name = f.name,
                .ty = ty,
                .ref = ref,
                .is_alloca = false,
            }) catch {};
        }
    }
    // Flow narrowing does NOT cross into the lambda body: the
    // body is a separate function whose `Ref` space overlaps the enclosing
    // function's, so the outer `narrowed_refs` would falsely match body `Ref`s
    // (unsound unwrap of a captured-but-not-proven-present optional). The body
    // builds its own narrowing from scratch; the outer state is restored on
    // return (re-arming narrowing for the rest of the enclosing expression).
    const sig_target = self.lambda_sig_target;
    // A written literal's function is kept in `unique_lambdas` for every later
    // lowering of it.
    var nested_guard = if (kind == .literal and lam.has_env) Lowering.NestedBodyGuard.enterKept(self) else Lowering.NestedBodyGuard.enter(self);
    defer nested_guard.restore();

    // A recipe's body is an expression the compiler moved, so its free names
    // are collected from the frame that still holds them. A written literal is
    // sealed: `written_env` IS the whole environment.
    var captures = std.ArrayList(CaptureInfo).empty;
    defer captures.deinit(self.alloc);
    captures.appendSlice(self.alloc, written_env.items) catch {};
    if (kind == .init_recipe) {
        var param_names = std.StringHashMap(void).init(self.alloc);
        defer param_names.deinit();
        for (lam.params) |p| param_names.put(p.name, {}) catch {};
        for (lam.env) |f| param_names.put(f.name, {}) catch {};
        self.collectCaptures(lam.body, &param_names, &captures);
    }

    // Deduplicate captures
    var seen = std.StringHashMap(void).init(self.alloc);
    defer seen.deinit();
    var deduped = std.ArrayList(CaptureInfo).empty;
    defer deduped.deinit(self.alloc);
    for (captures.items) |cap| {
        if (!seen.contains(cap.name)) {
            seen.put(cap.name, {}) catch {};
            deduped.append(self.alloc, cap) catch {};
        }
    }
    const capture_list = deduped.items;

    // The env struct. A unique literal always has one — an empty env is a
    // zero-field struct, which is the whole value.
    const is_unique = lam.has_env or capture_list.len > 0 or (kind == .literal and hasFormationParam(lam));
    var env_struct_ty: TypeId = .void;
    // A written literal the planner already named keeps that env type, its
    // captured values taking the fields' shapes; otherwise the env is the
    // captures as lowered, and the name is recorded for anyone asking later.
    if (is_unique and kind == .literal and (lam.has_env or hasFormationParam(lam)) and self.lambda_env_types.get(memo_key) != null) {
        env_struct_ty = self.lambda_env_types.get(memo_key).?;
        const env_fields = self.module.types.get(env_struct_ty).@"struct".fields;
        for (capture_list, 0..) |*cap, i| {
            if (i >= env_fields.len or cap.ty == env_fields[i].ty) continue;
            const val = if (cap.is_alloca) self.builder.load(cap.ref, cap.ty) else cap.ref;
            cap.ref = self.coerceToType(val, cap.ty, env_fields[i].ty);
            cap.is_alloca = false;
            cap.ty = env_fields[i].ty;
        }
    } else if (is_unique) {
        const env_field_data = self.alloc.alloc(types.TypeInfo.StructInfo.Field, capture_list.len) catch unreachable;
        for (capture_list, 0..) |cap, i| {
            env_field_data[i] = .{
                .name = self.module.types.internString(cap.name),
                .ty = cap.ty,
            };
        }
        const env_name_id = self.module.types.internString(literalName(self, "__env", lam, self.current_source_file));
        env_struct_ty = self.module.types.intern(.{ .@"struct" = .{
            .name = env_name_id,
            .fields = env_field_data,
        } });
        if (kind == .literal and (lam.has_env or hasFormationParam(lam))) {
            self.lambda_env_types.put(memo_key, env_struct_ty) catch {};
            self.env_lambdas.put(env_struct_ty, .{ .lam = lam, .source_file = self.current_source_file }) catch {};
            if (sig_target) |sig| self.env_lambda_sigs.put(env_struct_ty, sig) catch @panic("out of memory");
        }
    }

    if (kind == .literal and hasFormationParam(lam)) {
        _ = formationLambda(self, lam, env_struct_ty, sig_target);
        return lambdaEnvValue(self, env_struct_ty, capture_list);
    }

    // A literal whose function already lowered on demand keeps it.
    const fnp: LambdaFn = if (is_unique and kind == .literal and lam.has_env and self.unique_lambdas.get(env_struct_ty) != null) blk: {
        const u = self.unique_lambdas.get(env_struct_ty).?;
        break :blk .{ .func_id = u.func.lowered, .user_params = u.params, .ret_ty = u.ret, .wants_ctx = self.implicit_ctx_enabled };
    } else lowerLambdaFunction(self, lam, .{ .written = self.current_source_file }, env_struct_ty, sig_target, kind);
    const func_id = fnp.func_id;
    const ret_ty = fnp.ret_ty;

    // Closure flowing into a BARE function-pointer slot (`(T) -> U`, no env):
    // the slot is called without the closure env arg, so the closure fn can't
    // be passed directly. For a capture-free closure whose return type matches
    // the slot, emit an adapter with the bare ABI. Reject the cases the bare
    // ABI can't represent: a capturing closure (env has nowhere to live), and
    // a failable closure into a non-failable slot (extern code can't observe
    // the error channel).
    if (self.target_type) |tt| {
        if (!tt.isBuiltin() and self.module.types.get(tt) == .function) {
            const slot_ret = self.module.types.get(tt).function.ret;
            const widen_ok = self.errorChannelOf(slot_ret) != null and self.errorChannelOf(ret_ty) == null and self.failableSuccessType(slot_ret) == ret_ty;
            if (capture_list.len > 0) {
                if (self.diagnostics) |d| d.addFmt(.err, lam.body.span, "a capturing closure cannot be passed as a bare function pointer; declare the parameter type as `Closure(...)` so its environment is carried", .{});
            } else if (ret_ty == slot_ret or widen_ok) {
                // Matching ABI, or a non-failable closure widening into a
                // failable slot (∅ ⊆ slot set) — the adapter wraps {value, 0}.
                const adapter = self.createClosureToBareFnAdapter(func_id, self.module.types.get(tt).function, ret_ty, lam.body.span);
                return self.builder.emit(.{ .func_ref = adapter }, tt);
            } else if (self.errorChannelOf(ret_ty) != null and self.errorChannelOf(slot_ret) == null) {
                if (self.diagnostics) |d| d.addFmt(.err, lam.body.span, "failable closure cannot be assigned to a non-failable function-type slot; extern code can't observe the error channel — handle the error in a wrapper closure that absorbs it", .{});
            } else if (self.diagnostics) |d| {
                d.addFmt(.err, lam.body.span, "closure return type does not match the function-type slot", .{});
            }
        }
    }

    const closure_ty = result_ty orelse self.module.types.closureType(fnp.user_params, ret_ty);

    // A nonescaping `@Init(T)` recipe is the erased pair its site names, and
    // §12.1 forbids the compiler from choosing heap storage for it: the env
    // stays in the alloca of the frame that formed it.
    if (kind == .init_recipe) {
        if (capture_list.len == 0) return self.builder.closureCreate(func_id, Ref.none, closure_ty);
        const env_local = self.builder.alloca(env_struct_ty);
        for (capture_list, 0..) |cap, i| {
            const gep = self.builder.structGepTyped(env_local, @intCast(i), self.module.types.ptrTo(cap.ty), env_struct_ty);
            const val = if (cap.is_alloca) self.builder.load(cap.ref, cap.ty) else cap.ref;
            self.builder.store(gep, val);
        }
        return self.builder.closureCreate(func_id, env_local, closure_ty);
    }

    // The unique value: the env struct itself, filled where it was written.
    if (is_unique) {
        self.unique_lambdas.put(env_struct_ty, .{
            .func = .{ .lowered = func_id },
            .params = fnp.user_params,
            .ret = ret_ty,
        }) catch {};
        return lambdaEnvValue(self, env_struct_ty, capture_list);
    }

    return self.builder.closureCreate(func_id, Ref.none, closure_ty);
}

const lifted_callee = "__lifted";

/// `value`, a callable with no channel, as the callable a `!$E` bound calls: a
/// unique lambda that holds `value` as its env and returns its result as the
/// success of `(R, !error {})`. `sig` is the signature `value` is callable at.
pub fn liftChannelless(self: *Lowering, value: Ref, sig: CallableSig, span: ast.Span) Ref {
    const callee_ty = self.builder.getRefType(value);
    const env_ty = self.lifted_callables.get(callee_ty) orelse liftedEnv(self, callee_ty, sig, span);
    if (!self.unique_lambdas.contains(env_ty)) lowerLiftedFunction(self, env_ty);
    return lambdaEnvValue(self, env_ty, &.{.{ .name = lifted_callee, .ty = callee_ty, .ref = value, .is_alloca = false }});
}

/// The env type of the lifted callable over `callee_ty`, and the literal
/// `|a0, …| { return __lifted(a0, …); }` its function lowers from.
fn liftedEnv(self: *Lowering, callee_ty: TypeId, sig: CallableSig, span: ast.Span) TypeId {
    const src = self.current_source_file;
    const params = self.alloc.alloc(ast.Param, sig.params.len) catch @panic("out of memory");
    const args = self.alloc.alloc(*Node, sig.params.len) catch @panic("out of memory");
    for (params, args, 0..) |*p, *a, i| {
        const name = std.fmt.allocPrint(self.alloc, "__a{d}", .{i}) catch @panic("out of memory");
        p.* = .{ .name = name, .name_span = span, .type_expr = self.synthNode(.{ .inferred_type = {} }, span, src) };
        a.* = self.synthNode(.{ .identifier = .{ .name = name } }, span, src);
    }
    const callee = self.synthNode(.{ .identifier = .{ .name = lifted_callee } }, span, src);
    const call = self.synthNode(.{ .call = .{ .callee = callee, .args = args } }, span, src);
    const ret = self.synthNode(.{ .return_expr = .{ .value = call } }, span, src);
    const stmts = self.alloc.dupe(*Node, &.{ret}) catch @panic("out of memory");
    const body = self.synthNode(.{ .block = .{ .stmts = stmts } }, span, src);
    const lam = self.alloc.create(ast.Lambda) catch @panic("out of memory");
    lam.* = .{ .params = params, .return_type = null, .body = body };

    const fields = self.alloc.dupe(types.TypeInfo.StructInfo.Field, &.{.{
        .name = self.module.types.internString(lifted_callee),
        .ty = callee_ty,
    }}) catch @panic("out of memory");
    const env_ty = self.module.types.intern(.{ .@"struct" = .{
        .name = self.module.types.internString(liftedName(self, callee_ty)),
        .fields = fields,
    } });
    const ret_ty = self.module.types.internFailable(sig.ret, self.module.types.emptyErrorSet());
    self.env_lambdas.put(env_ty, .{ .lam = lam, .source_file = src }) catch @panic("out of memory");
    self.env_lambda_sigs.put(env_ty, .{ .params = sig.params, .ret = ret_ty }) catch @panic("out of memory");
    self.lifted_callables.put(callee_ty, env_ty) catch @panic("out of memory");
    return env_ty;
}

/// The name of the lifted callable over `callee_ty`, its env struct's and its
/// function's alike: one lifted callable serves every site, so its callee type
/// is all that names it.
fn liftedName(self: *Lowering, callee_ty: TypeId) []const u8 {
    return std.fmt.allocPrint(self.alloc, "__lift_{s}", .{self.mangleTypeName(callee_ty)}) catch @panic("out of memory");
}

/// The function of a lifted callable. It reads no binding of the site that
/// lifts it, so one function serves every site.
fn lowerLiftedFunction(self: *Lowering, env_ty: TypeId) void {
    var guard = Lowering.NestedBodyGuard.enterCached(self);
    defer guard.restore();
    const saved_target = self.target_type;
    self.target_type = null;
    defer self.target_type = saved_target;
    const fnp = lowerLambdaFunction(self, self.env_lambdas.get(env_ty).?.lam, .{ .given = self.module.types.getString(self.module.types.get(env_ty).@"struct".name) }, env_ty, self.env_lambda_sigs.get(env_ty).?, .literal);
    self.unique_lambdas.put(env_ty, .{ .func = .{ .lowered = fnp.func_id }, .params = fnp.user_params, .ret = fnp.ret_ty }) catch @panic("out of memory");
}

fn lambdaEnvValue(self: *Lowering, env_ty: TypeId, captures: []const CaptureInfo) Ref {
    const env = self.builder.alloca(env_ty);
    for (captures, 0..) |cap, i| {
        const field = self.builder.structGepTyped(env, @intCast(i), self.module.types.ptrTo(cap.ty), env_ty);
        const value = if (cap.is_alloca) self.builder.load(cap.ref, cap.ty) else cap.ref;
        self.builder.store(field, value);
    }
    return self.builder.load(env, env_ty);
}

/// The environment a value of callable type `ty` IS — what `closure` copies
/// into the storage the erased value points at. A unique lambda is its env
/// struct, a callable nominal is its own state, a bare function is its pointer
/// word. Null for anything else, an erased `Closure` included: a `Closure`
/// carries an env instead of being one, and a `*$F` names storage someone else
/// owns.
pub fn envTypeOf(self: *Lowering, ty: TypeId) ?TypeId {
    if (uniqueLambdaOf(self, ty) != null) return ty;
    if (self.callable_nominals.get(ty) != null) return ty;
    if (ty.isBuiltin()) return null;
    return switch (self.module.types.get(ty)) {
        .function => ty,
        else => null,
    };
}

/// The trampoline `([ctx?], env: *void, params…) -> R` an erased value of
/// callable type `ty` dispatches through. A unique lambda's own function
/// already carries that shape; a callable nominal and a bare function get one
/// synthesized around the env `envTypeOf` names.
pub fn callTrampolineOf(self: *Lowering, ty: TypeId) ?FuncId {
    if (uniqueLambdaOf(self, ty)) |u| return switch (u.func) {
        .lowered => |fid| fid,
        .formation => null,
    };
    if (self.persist_trampolines.get(ty)) |fid| {
        // A hit outside a wait lowers again the `call` a fold returned to its stub.
        if (!self.expansion.awaiting()) {
            if (self.callable_nominals.get(ty)) |cn| _ = ensureNominalCall(self, cn);
        }
        return fid;
    }
    const fid = blk: {
        if (self.callable_nominals.get(ty)) |cn| break :blk nominalTrampoline(self, cn) orelse return null;
        if (ty.isBuiltin()) return null;
        const info = self.module.types.get(ty);
        if (info != .function) return null;
        break :blk fnPtrTrampoline(self, ty, info.function);
    };
    self.persist_trampolines.put(ty, fid) catch {};
    return fid;
}

/// Open a synthesized `([ctx?], env: *void, params…) -> ret` body and switch
/// the builder into it. Returns the new function together with the ref index
/// the first user parameter occupies.
fn beginTrampoline(
    self: *Lowering,
    name: []const u8,
    params: []const TypeId,
    ret: TypeId,
) struct { id: FuncId, first_arg: u32 } {
    var list = std.ArrayList(inst_mod.Function.Param).empty;
    defer list.deinit(self.alloc);
    const void_ptr_ty = self.module.types.ptrTo(.void);
    const wants_ctx = self.implicit_ctx_enabled;
    if (wants_ctx) list.append(self.alloc, .{ .name = self.module.types.internString("__sx_ctx"), .ty = void_ptr_ty }) catch unreachable;
    list.append(self.alloc, .{ .name = self.module.types.internString("env"), .ty = void_ptr_ty }) catch unreachable;
    for (params, 0..) |pty, i| {
        var buf: [32]u8 = undefined;
        const pname = std.fmt.bufPrint(&buf, "a{d}", .{i}) catch "arg";
        list.append(self.alloc, .{ .name = self.module.types.internString(pname), .ty = pty }) catch unreachable;
    }
    const owned = self.alloc.dupe(inst_mod.Function.Param, list.items) catch unreachable;
    var func = inst_mod.Function.init(self.module.types.internString(name), owned, ret);
    func.has_implicit_ctx = wants_ctx;
    const func_id = self.module.addFunction(func);
    _ = self.builder.enterFunction(func_id);
    self.builder.switchToBlock(self.builder.appendBlock(self.module.types.internString("entry"), &.{}));
    return .{ .id = func_id, .first_arg = @intCast(owned.len - params.len) };
}

/// The `env` parameter a synthesized trampoline received.
fn trampolineEnv(self: *Lowering) Ref {
    return Ref.fromIndex(if (self.implicit_ctx_enabled) 1 else 0);
}

fn endTrampoline(self: *Lowering, result: Ref, ret: TypeId) void {
    returnForwarded(self, result, ret);
    self.builder.finalize();
}

/// Returns the result of the call a synthesized function forwards to. A
/// `noreturn` call left the function, so its block ends unreachable.
fn returnForwarded(self: *Lowering, result: Ref, ret: TypeId) void {
    switch (ret) {
        .noreturn => self.builder.emitUnreachable(),
        .void => self.builder.retVoid(),
        else => self.builder.ret(result, ret),
    }
}

/// Ends a trampoline by calling the function pointer `callee` of type `ty`
/// with the trampoline's parameters from `first_arg` on.
fn endCallThrough(self: *Lowering, first_arg: u32, callee: Ref, ty: TypeId, info: types.TypeInfo.FunctionInfo) void {
    var args = std.ArrayList(Ref).empty;
    defer args.deinit(self.alloc);
    if (self.fnPtrTypeWantsCtx(ty)) args.append(self.alloc, Ref.fromIndex(0)) catch unreachable;
    for (info.params, 0..) |_, i| args.append(self.alloc, Ref.fromIndex(first_arg + @as(u32, @intCast(i)))) catch unreachable;
    const owned = self.alloc.dupe(Ref, args.items) catch unreachable;
    const result = self.builder.emit(.{ .call_indirect = .{ .callee = callee, .args = owned } }, info.ret);
    endTrampoline(self, result, info.ret);
}

/// `@callPtr` for a bare function type: the env holds the pointer, and the
/// trampoline loads it and calls through.
fn fnPtrTrampoline(self: *Lowering, ty: TypeId, info: types.TypeInfo.FunctionInfo) FuncId {
    const saved = self.builder.cursor;
    const t = beginTrampoline(self, "__persist_fnptr", info.params, info.ret);
    endCallThrough(self, t.first_arg, self.builder.load(trampolineEnv(self), ty), ty, info);
    self.builder.restoreCursor(saved);
    return t.id;
}

/// The thunk a function pointer of type `ty` erases to `Closure` through. The
/// env word IS the pointer, so the thunk calls the env. One per signature.
pub fn fnPointerThunk(self: *Lowering, ty: TypeId) FuncId {
    if (self.fn_pointer_thunks.get(ty)) |fid| return fid;
    const info = self.module.types.get(ty).function;
    const name = std.fmt.allocPrint(self.alloc, "__fnptr_thunk_{s}", .{self.mangleTypeName(ty)}) catch @panic("out of memory");
    defer self.alloc.free(name);
    const saved = self.builder.cursor;
    const t = beginTrampoline(self, name, info.params, info.ret);
    const callee = self.builder.emit(.{ .bitcast = .{ .operand = trampolineEnv(self), .from = self.module.types.ptrTo(.void), .to = ty } }, ty);
    endCallThrough(self, t.first_arg, callee, ty, info);
    self.builder.restoreCursor(saved);
    self.fn_pointer_thunks.put(ty, t.id) catch @panic("out of memory");
    return t.id;
}

/// The `call` of a callable nominal, lowered.
fn ensureNominalCall(self: *Lowering, cn: lower_protocol.CallableNominal) ?FuncId {
    const target = self.declFuncId(cn.fd) orelse return null;
    if (!self.lowered_fids.contains(target)) {
        self.lowered_fids.put(target, {}) catch @panic("out of memory");
        self.lowerFunctionBodyInto(cn.fd, target, cn.qualified);
    }
    return target;
}

/// `@callPtr` for an `impl (sig) for T`: the env IS the receiver, so the
/// trampoline hands it to `call` as `self`.
fn nominalTrampoline(self: *Lowering, cn: lower_protocol.CallableNominal) ?FuncId {
    const target = ensureNominalCall(self, cn) orelse return null;
    const ret_ty = self.module.functions.items[@intFromEnum(target)].ret;
    const target_wants_ctx = self.module.functions.items[@intFromEnum(target)].has_implicit_ctx;
    const saved = self.builder.cursor;
    const t = beginTrampoline(self, "__persist_call", cn.params, ret_ty);
    var args = std.ArrayList(Ref).empty;
    defer args.deinit(self.alloc);
    if (target_wants_ctx) args.append(self.alloc, Ref.fromIndex(0)) catch unreachable;
    args.append(self.alloc, trampolineEnv(self)) catch unreachable;
    for (cn.params, 0..) |_, i| args.append(self.alloc, Ref.fromIndex(t.first_arg + @as(u32, @intCast(i)))) catch unreachable;
    const owned = self.alloc.dupe(Ref, args.items) catch unreachable;
    const result = self.builder.call(target, owned, ret_ty);
    endTrampoline(self, result, ret_ty);
    self.builder.restoreCursor(saved);
    return t.id;
}

/// Whether the function `fid` promotes to the `Closure` type `closure_ty`: the
/// signatures agree as they do for a function pointer.
pub fn fnPromotesTo(self: *Lowering, fid: FuncId, closure_ty: TypeId) bool {
    const sig = self.functionSignatureType(fid) orelse return false;
    return self.coercionResolver().classify(sig, closure_ty) == .function_to_closure;
}

/// Create a trampoline function that wraps a bare function for closure auto-promotion.
/// The trampoline has signature `(env: *void, args...) -> ret` and simply calls the
/// bare function with `(args...)`, ignoring the env parameter.
pub fn createBareFnTrampoline(self: *Lowering, bare_func_id: FuncId, closure_info: types.TypeInfo.ClosureInfo) FuncId {
    // Build trampoline params: [__sx_ctx]? + env + closure params.
    // When the program uses Context, every sx-side trampoline carries
    // the implicit ctx at slot 0 and forwards it to the wrapped
    // function (which is also sx-side and expects it at slot 0).
    var params = std.ArrayList(inst_mod.Function.Param).empty;
    defer params.deinit(self.alloc);
    const void_ptr_ty = self.module.types.ptrTo(.void);
    const wants_ctx = self.implicit_ctx_enabled;
    if (wants_ctx) {
        params.append(self.alloc, .{ .name = self.module.types.internString("__sx_ctx"), .ty = void_ptr_ty }) catch unreachable;
    }
    const env_name = self.module.types.internString("env");
    params.append(self.alloc, .{ .name = env_name, .ty = void_ptr_ty }) catch unreachable;
    for (closure_info.params, 0..) |pty, i| {
        var buf: [32]u8 = undefined;
        const pname = std.fmt.bufPrint(&buf, "a{d}", .{i}) catch "arg";
        params.append(self.alloc, .{ .name = self.module.types.internString(pname), .ty = pty }) catch unreachable;
    }

    // Generate unique trampoline name
    const bare_func = self.module.functions.items[bare_func_id.index()];
    const bare_name = self.module.types.getString(bare_func.name);
    const tramp_name = std.fmt.allocPrint(self.alloc, "__tramp_{s}", .{bare_name}) catch @panic("out of memory");
    defer self.alloc.free(tramp_name);
    const tramp_name_id = self.module.types.internString(tramp_name);

    // Create function
    const owned_params = self.alloc.dupe(inst_mod.Function.Param, params.items) catch unreachable;
    var func = inst_mod.Function.init(tramp_name_id, owned_params, closure_info.ret);
    func.has_implicit_ctx = wants_ctx;
    func.cpu_features = bare_func.cpu_features;
    const func_id = self.module.addFunction(func);
    const saved_cursor = self.builder.enterFunction(func_id);
    const entry_name = self.module.types.internString("entry");
    const entry_block = self.builder.appendBlock(entry_name, &.{});
    self.builder.switchToBlock(entry_block);

    // Build call args: forward [__sx_ctx]? + user_params (skip env).
    // Trampoline slots: 0=ctx (if present), {0|1}=env, then user args.
    const ctx_slots: usize = if (wants_ctx) 1 else 0;
    const user_arg_start: u32 = @intCast(ctx_slots + 1); // skip ctx + env
    var call_args = std.ArrayList(Ref).empty;
    defer call_args.deinit(self.alloc);
    if (wants_ctx and bare_func.has_implicit_ctx) {
        call_args.append(self.alloc, Ref.fromIndex(0)) catch unreachable; // forward our ctx
    }
    for (closure_info.params, 0..) |_, i| {
        call_args.append(self.alloc, Ref.fromIndex(user_arg_start + @as(u32, @intCast(i)))) catch unreachable;
    }
    const owned_args = self.alloc.dupe(Ref, call_args.items) catch unreachable;
    const result = self.builder.emit(.{ .call = .{ .callee = bare_func_id, .args = owned_args } }, closure_info.ret);
    endTrampoline(self, result, closure_info.ret);

    // Restore builder state
    self.builder.restoreCursor(saved_cursor);

    return func_id;
}

/// Adapter for coercing a closure into a BARE function-pointer slot
/// (`(T) -> U`, no env). The closure's underlying function has signature
/// `[ctx?] + env + user-params`, but a bare fn-ptr slot is *called* without
/// the env arg — so the closure fn can't be used directly (the env slot
/// would swallow the first user arg). This adapter carries the bare ABI
/// (`[ctx?] + user-params`) and forwards to the closure fn with a null env.
/// Only sound for capture-free closures (a null env is correct iff the body
/// reads no captures); the caller rejects capturing closures.
///
/// When `closure_ret` differs from `fn_info.ret`, this is the ∅-widening
/// case (a non-failable closure into a failable slot): the closure returns
/// the success value and the adapter wraps it into the slot's `{value, 0}`
/// failable tuple.
pub fn createClosureToBareFnAdapter(self: *Lowering, closure_func_id: FuncId, fn_info: types.TypeInfo.FunctionInfo, closure_ret: TypeId, span: ast.Span) FuncId {
    var params = std.ArrayList(inst_mod.Function.Param).empty;
    defer params.deinit(self.alloc);
    const void_ptr_ty = self.module.types.ptrTo(.void);
    const wants_ctx = self.implicit_ctx_enabled;
    if (wants_ctx) {
        params.append(self.alloc, .{ .name = self.module.types.internString("__sx_ctx"), .ty = void_ptr_ty }) catch unreachable;
    }
    for (fn_info.params, 0..) |pty, i| {
        var buf: [32]u8 = undefined;
        const pname = std.fmt.bufPrint(&buf, "a{d}", .{i}) catch "arg";
        params.append(self.alloc, .{ .name = self.module.types.internString(pname), .ty = pty }) catch unreachable;
    }

    const closure_func = self.module.functions.items[closure_func_id.index()];
    const closure_name = self.module.types.getString(closure_func.name);
    const adapter_name = std.fmt.allocPrint(self.alloc, "__cl2fn_{s}", .{closure_name}) catch @panic("out of memory");
    defer self.alloc.free(adapter_name);
    const adapter_name_id = self.module.types.internString(adapter_name);

    const owned_params = self.alloc.dupe(inst_mod.Function.Param, params.items) catch unreachable;
    var func = inst_mod.Function.init(adapter_name_id, owned_params, fn_info.ret);
    func.has_implicit_ctx = wants_ctx;
    const func_id = self.module.addFunction(func);
    const saved_cursor = self.builder.enterFunction(func_id);
    const entry_name = self.module.types.internString("entry");
    const entry_block = self.builder.appendBlock(entry_name, &.{});
    self.builder.switchToBlock(entry_block);

    // Forward [ctx?] + null env + user params to the closure fn.
    const ctx_slots: usize = if (wants_ctx) 1 else 0;
    var call_args = std.ArrayList(Ref).empty;
    defer call_args.deinit(self.alloc);
    if (wants_ctx) call_args.append(self.alloc, Ref.fromIndex(0)) catch unreachable;
    call_args.append(self.alloc, self.builder.constNull(void_ptr_ty)) catch unreachable;
    for (fn_info.params, 0..) |_, i| {
        call_args.append(self.alloc, Ref.fromIndex(@intCast(ctx_slots + i))) catch unreachable;
    }
    const owned_args = self.alloc.dupe(Ref, call_args.items) catch unreachable;
    const result = self.builder.emit(.{ .call = .{ .callee = closure_func_id, .args = owned_args } }, closure_ret);
    if (closure_ret == fn_info.ret) {
        returnForwarded(self, result, fn_info.ret);
    } else {
        // ∅-widening: closure returns the success value; wrap `{value, 0}`
        // into the slot's failable tuple.
        self.lowerFailableSuccessReturn(result, fn_info.ret, span);
    }
    self.builder.finalize();

    self.builder.restoreCursor(saved_cursor);
    return func_id;
}

/// A nested region walks with a copy of the enclosing bound names: what it
/// declares stays inside it, and `extra` — the binders it introduces — is
/// visible only within it.
fn collectCapturesNested(
    self: *Lowering,
    node: *const Node,
    outer: *std.StringHashMap(void),
    captures: *std.ArrayList(CaptureInfo),
    extra: []const []const u8,
) void {
    var inner = outer.clone() catch unreachable;
    defer inner.deinit();
    for (extra) |name| inner.put(name, {}) catch {};
    switch (node.data) {
        .block => |blk| for (blk.stmts) |stmt| self.collectCaptures(stmt, &inner, captures),
        else => self.collectCaptures(node, &inner, captures),
    }
}

/// A brace body written at a call. Its `_{ … }` fields evaluate where the body
/// is written, so they are collected here. A `|…|` header makes the body a user
/// lambda — sealed, reading its params and its env and nothing from here.
/// Without a header the body may still be a nested `@BuildBlock`, replayed in
/// the frame that receives it, so its free names reach this environment.
fn collectBraceBody(
    self: *Lowering,
    body: *const Node,
    env: []const ast.EnvField,
    has_header: bool,
    param_names: *std.StringHashMap(void),
    captures: *std.ArrayList(CaptureInfo),
) void {
    for (env) |f| self.collectCaptures(f.value, param_names, captures);
    if (!has_header) collectCapturesNested(self, body, param_names, captures, &.{});
}

/// Walk an AST node and collect free variable references (identifiers that are
/// in the current scope but not in `param_names`).
///
/// This serves the two COMPILER-FORMED bodies — `@Init(T)`'s recipe and a
/// `@BuildBlock(P)`'s replayed block — whose source is an expression the
/// compiler moved out of the frame that still holds those names. A written
/// `|…|` literal is sealed and never asks: its environment is the `_{ … }` it
/// wrote, so the walk stops at every nested one.
pub fn collectCaptures(self: *Lowering, node: *const Node, param_names: *std.StringHashMap(void), captures: *std.ArrayList(CaptureInfo)) void {
    switch (node.data) {
        .identifier => |id| {
            // Skip lambda params
            if (param_names.contains(id.name)) return;
            // A comptime PACK captured into a closure: the pack
            // is comptime state of the enclosing mono — its `args[i]`
            // substitution nodes name the mono's `__pack_*` params, which do
            // not exist in the lambda's function (re-expanding them there read
            // a dead frame → segfault). Materialize the monomorphized element
            // VALUES into a tuple HERE (the parent, where they are live) and
            // capture that tuple by value; the body — lowered with pack state
            // cleared — then spreads/indexes `args` as an ordinary tuple.
            // Checked BEFORE the scope lookup: `materialisePackSlice` also
            // binds the pack name as a `[]Any` slice over parent-stack
            // storage, which must not win (boxed elements + dangling backing).
            if (self.isPackName(id.name)) {
                for (captures.items) |cap| {
                    if (std.mem.eql(u8, cap.name, id.name)) return;
                }
                const mat = self.materializePackTuple(id.name, node.span);
                captures.append(self.alloc, .{
                    .name = id.name,
                    .ty = mat.ty,
                    .ref = mat.ref,
                    .is_alloca = false,
                }) catch {};
                return;
            }
            // Lexical scope wins over program-wide fn/type tables, here as in
            // call dispatch: a local or param that
            // shadows a global fn/type name is a real value binding and MUST
            // be captured; skipping it would leave the closure body
            // reading/writing garbage. `lookupNearest` consults BOTH per-level
            // namespaces (value bindings + nested local fns) at the nearest
            // declaring depth, so a shadowing local wins over an outer fn name
            // and TDZ is honoured (a binding declared AFTER the closure isn't
            // in scope yet, so the fn name wins — as it should).
            if (self.scope) |scope| {
                if (scope.lookupNearest(id.name)) |nearest| switch (nearest) {
                    .binding => |binding| {
                        // A build block's environment points at the frame that
                        // formed it; a closure may outlive that frame. Refused,
                        // but still captured: the diagnostic halts before
                        // codegen, and binding it keeps the body from cascading.
                        self.rejectBlockCapture(binding.ty, id.name, node.span);
                        _ = self.refuseCursorCapture(binding.ty, node.span);
                        captures.append(self.alloc, .{
                            .name = id.name,
                            .ty = binding.ty,
                            .ref = binding.ref,
                            .is_alloca = binding.is_alloca,
                        }) catch {};
                        return;
                    },
                    // A nested local fn (`name :: (…) {…}`) is a callable, not
                    // a capturable value — dispatch resolves it through the
                    // fn tables (mirrored into `lambda_scope.fn_names`), so
                    // there is nothing to place in the env. Fall through to the
                    // fn/type-name skips below (identical outcome: no capture).
                    .local_fn => return,
                };
            }
            // Not a scope binding — skip program-wide function / type names so
            // a closure that merely CALLS a top-level fn (or names a type)
            // doesn't try to capture it.
            if (self.program_index.contains(.function, id.name)) return;
            if (self.program_index.contains(.struct_template, id.name)) return;
        },
        .binary_op => |bo| {
            self.collectCaptures(bo.lhs, param_names, captures);
            self.collectCaptures(bo.rhs, param_names, captures);
        },
        .unary_op => |uo| {
            self.collectCaptures(uo.operand, param_names, captures);
        },
        .call => |cl| {
            self.collectCaptures(cl.callee, param_names, captures);
            for (cl.args) |arg| {
                self.collectCaptures(arg, param_names, captures);
            }
        },
        .block => {
            collectCapturesNested(self, node, param_names, captures, &.{});
        },
        .if_expr => |ie| {
            self.collectCaptures(ie.condition, param_names, captures);
            const bound: []const []const u8 = if (ie.binding_name) |n| &.{n} else &.{};
            collectCapturesNested(self, ie.then_branch, param_names, captures, bound);
            if (ie.else_branch) |eb| self.collectCaptures(eb, param_names, captures);
        },
        .while_expr => |we| {
            self.collectCaptures(we.condition, param_names, captures);
            const bound: []const []const u8 = if (we.binding_name) |n| &.{n} else &.{};
            collectCapturesNested(self, we.body, param_names, captures, bound);
        },
        .return_expr => |rs| {
            if (rs.value) |v| self.collectCaptures(v, param_names, captures);
        },
        .var_decl => |vd| {
            if (vd.value) |v| self.collectCaptures(v, param_names, captures);
            // Register the local var name so it's not captured
            param_names.put(vd.name, {}) catch {};
        },
        .const_decl => |cd| {
            self.collectCaptures(cd.value, param_names, captures);
            param_names.put(cd.name, {}) catch {};
        },
        .assignment => |a| {
            self.collectCaptures(a.target, param_names, captures);
            self.collectCaptures(a.value, param_names, captures);
        },
        .destructure_decl => |dd| {
            self.collectCaptures(dd.value, param_names, captures);
            for (dd.names) |name| {
                param_names.put(name, {}) catch {};
            }
        },
        .field_access => |fa| {
            self.collectCaptures(fa.object, param_names, captures);
        },
        .index_expr => |ie| {
            self.collectCaptures(ie.object, param_names, captures);
            self.collectCaptures(ie.index, param_names, captures);
        },
        .struct_literal => |sl| {
            for (sl.field_inits) |fi| {
                self.collectCaptures(fi.value, param_names, captures);
            }
            if (sl.init_block) |ib| {
                const bound: []const []const u8 = if (sl.init_block_self) |s| &.{s} else &.{};
                collectCapturesNested(self, ib, param_names, captures, bound);
            }
        },
        .array_literal => |al| {
            for (al.elements) |elem| {
                self.collectCaptures(elem, param_names, captures);
            }
        },
        .lambda => |inner_lam| {
            // A nested literal is sealed, so its body names nothing from here.
            // Its `_{ … }` field expressions do: they evaluate where the
            // literal is written, which is inside this walk.
            for (inner_lam.env) |f| self.collectCaptures(f.value, param_names, captures);
        },
        .match_expr => |me| {
            self.collectCaptures(me.subject, param_names, captures);
            for (me.arms) |arm| {
                const bound: []const []const u8 = if (arm.capture) |c| &.{c} else &.{};
                collectCapturesNested(self, arm.body, param_names, captures, bound);
            }
        },
        .null_coalesce => |nc| {
            self.collectCaptures(nc.lhs, param_names, captures);
            self.collectCaptures(nc.rhs, param_names, captures);
        },
        .deref_expr => |de| {
            self.collectCaptures(de.operand, param_names, captures);
        },
        .for_expr => |fe| {
            for (fe.iterables) |it| {
                self.collectCaptures(it.expr, param_names, captures);
                if (it.range_end) |re| self.collectCaptures(re, param_names, captures);
            }
            const bound = self.alloc.alloc([]const u8, fe.captures.len) catch unreachable;
            for (fe.captures, bound) |cap, *name| name.* = cap.name;
            collectCapturesNested(self, fe.body, param_names, captures, bound);
        },
        .slice_expr => |se| {
            self.collectCaptures(se.object, param_names, captures);
            if (se.start) |s| self.collectCaptures(s, param_names, captures);
            if (se.end) |e| self.collectCaptures(e, param_names, captures);
        },
        .tuple_literal => |tl| {
            for (tl.elements) |elem| {
                self.collectCaptures(elem.value, param_names, captures);
            }
        },
        .force_unwrap => |fu| {
            self.collectCaptures(fu.operand, param_names, captures);
        },
        .chained_comparison => |cc| {
            for (cc.operands) |op| {
                self.collectCaptures(op, param_names, captures);
            }
        },
        .defer_stmt => |ds| {
            self.collectCaptures(ds.expr, param_names, captures);
        },
        .ffi_intrinsic_call => |fic| {
            self.collectCaptures(fic.return_type, param_names, captures);
            for (fic.args) |arg| {
                self.collectCaptures(arg, param_names, captures);
            }
        },
        // Error-handling expressions/statements carry sub-expressions that may
        // reference captured variables (e.g. a captured failable closure called
        // as `worker() catch { … }` inside a nested lambda body). Without these
        // arms the operand never gets captured, so inside the lambda the call
        // resolves against an empty scope and types as `.unresolved`.
        .try_expr => |te| {
            self.collectCaptures(te.operand, param_names, captures);
        },
        .catch_expr => |ce| {
            self.collectCaptures(ce.operand, param_names, captures);
            const bound: []const []const u8 = if (ce.binding) |b| &.{b} else &.{};
            collectCapturesNested(self, ce.body, param_names, captures, bound);
        },
        .raise_expr => |rs| {
            self.collectCaptures(rs.tag, param_names, captures);
        },
        .multi_assign => |ma| {
            for (ma.targets) |t| self.collectCaptures(t, param_names, captures);
            for (ma.values) |v| self.collectCaptures(v, param_names, captures);
        },
        // A `push Context{ … }` block inside a lambda body is a nested scope
        // whose statements can reference captures (the install-the-scheduler
        // pattern `push Context{ io = … }) { worker() }`). Descend into both
        // the context expression and the body.
        .push_stmt => |ps| {
            self.collectCaptures(ps.context_expr, param_names, captures);
            self.collectCaptures(ps.body, param_names, captures);
        },
        .comptime_expr => |ce| {
            self.collectCaptures(ce.expr, param_names, captures);
        },
        .insert_expr => |ie| {
            self.collectCaptures(ie.expr, param_names, captures);
        },
        .spread_expr => |se| {
            self.collectCaptures(se.operand, param_names, captures);
        },
        // Inline-asm operand payloads carry input/place expressions that can
        // reference captured variables (`asm { … [v] "+m" -> @(p.*) }` where `p`
        // is an outer var). `out_value` payloads are Type nodes — descending is
        // harmless (the identifier arm filters type/fn names from capture).
        // A cast's OPERAND is an ordinary expression and may name a
        // capture (`place(Row{ w = width } as View)` inside a build closure).
        // The type expression is a type, never a value. Without this arm the
        // operand's names never enter the env and the body reports them
        // unresolved, while the same literal without the cast works.
        .cast_expr => |pc| {
            self.collectCaptures(pc.operand, param_names, captures);
        },
        // `f(x = captured)` — the argument value hangs off the named-arg node,
        // so `.call`'s walk over `args` stops at the wrapper.
        .named_arg => |na| {
            self.collectCaptures(na.value, param_names, captures);
        },
        .trailing_block => |tb| {
            const lam = tb.lambda.data.lambda;
            collectBraceBody(self, lam.body, lam.env, tb.has_header, param_names, captures);
        },
        .juxtaposition => |jx| {
            self.collectCaptures(jx.expr, param_names, captures);
            collectBraceBody(self, jx.block, jx.env, jx.has_header, param_names, captures);
            if (jx.init_block) |ib| {
                const bound: []const []const u8 = if (jx.init_block_self) |s| &.{s} else &.{};
                collectCapturesNested(self, ib, param_names, captures, bound);
            }
        },
        .self_block => |sb| {
            self.collectCaptures(sb.operand, param_names, captures);
            collectCapturesNested(self, sb.block, param_names, captures, &.{sb.binder});
        },
        .asm_expr => |ae| {
            self.collectCaptures(ae.template, param_names, captures);
            for (ae.operands) |op| {
                self.collectCaptures(op.payload, param_names, captures);
            }
        },
        else => {},
    }
}

pub const CaptureInfo = struct {
    name: []const u8,
    ty: TypeId,
    ref: Ref, // alloca or value ref in the parent scope
    is_alloca: bool,
};
