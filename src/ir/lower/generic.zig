const std = @import("std");
const lower_template = @import("template.zig");
const lower_comptime = @import("comptime.zig");
const lower_cpu = @import("cpu.zig");
const Allocator = std.mem.Allocator;
const ast = @import("../../ast.zig");
const contracts = @import("../../contracts.zig");
const Node = ast.Node;
const types = @import("../types.zig");
const inst_mod = @import("../inst.zig");
const type_bridge = @import("../type_bridge.zig");
const program_index_mod = @import("../program_index.zig");
const resolver_mod = @import("../resolver.zig");
const StructTemplate = program_index_mod.StructTemplate;
const instances = @import("../instances.zig");
const imports = @import("../../imports.zig");
const generics_mod = @import("../generics.zig");
const GenericResolver = generics_mod.GenericResolver;
const init_plan = @import("init_plan.zig");
const build_block = @import("build_block.zig");
const lower_decl = @import("decl.zig");
const lower_error = @import("error.zig");
const lower_returns = @import("returns.zig");

const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const FuncId = inst_mod.FuncId;
const Function = inst_mod.Function;

const lower = @import("../lower.zig");
const Lowering = lower.Lowering;
const Scope = lower.Scope;
const inferExprType = Lowering.inferExprType;
const isNamedTypeKind = Lowering.isNamedTypeKind;
const resolveBuiltin = Lowering.resolveBuiltin;
const structMethodFn = Lowering.structMethodFn;

pub fn instanceName(self: *Lowering, preferred: []const u8) []const u8 {
    var name = preferred;
    var ordinal: usize = self.instance_names.count();
    while (self.instance_names.contains(name) or
        self.module.types.findByName(self.module.types.internString(name)) != null or
        self.program_index.contains(.function, name)) : (ordinal += 1)
    {
        name = std.fmt.allocPrint(self.alloc, "{s}__i{d}", .{ preferred, ordinal }) catch @panic("out of memory");
    }
    const owned = self.alloc.dupe(u8, name) catch @panic("out of memory");
    self.instance_names.put(owned, {}) catch @panic("out of memory");
    return owned;
}

fn appendIntegerBindings(alloc: Allocator, arguments: *std.ArrayList(instances.Argument), values: *const std.StringHashMap(lower.BoundInteger)) void {
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(alloc);
    var it = values.keyIterator();
    while (it.next()) |name| names.append(alloc, name.*) catch @panic("out of memory");
    std.mem.sort([]const u8, names.items, {}, instances.lessThan);
    for (names.items) |name| arguments.append(alloc, .{ .integer_binding = .{ .name = name, .value = values.get(name).?.value } }) catch @panic("out of memory");
}

/// Only cache misses enter this path. A recursive call can reuse an
/// existing instance at any depth.
pub const Specialization = struct {
    declaration: imports.DeclId,
    bindings: *const std.StringHashMap(TypeId),
    recursive_depth: usize,

    const limit = 1024;

    pub fn enter(self: *Lowering, fd: *const ast.FnDecl, declaration: imports.DeclId, bindings: *const std.StringHashMap(TypeId)) bool {
        var depth: usize = 0;
        var i = self.specializations.items.len;
        while (i > 0) {
            i -= 1;
            const active = self.specializations.items[i];
            if (active.declaration != declaration) continue;
            if (active.recursive_depth == limit) {
                diagnose(self, fd, declaration);
                return false;
            }
            depth = active.recursive_depth + 1;
            break;
        }
        self.specializations.append(self.alloc, .{ .declaration = declaration, .bindings = bindings, .recursive_depth = depth }) catch @panic("out of memory");
        return true;
    }

    fn diagnose(self: *Lowering, fd: *const ast.FnDecl, declaration: imports.DeclId) void {
        const d = self.diagnostics orelse return;
        const span = self.builder.currentSpan();
        const id = d.addFmtId(.err, .{ .start = span.start, .end = span.end }, "call to '{s}' exceeds the limit of {d} nested recursive specializations", .{ fd.name, limit });
        for (fd.type_params) |tp| {
            var sample: [3]TypeId = undefined;
            var count: usize = 0;
            for (self.specializations.items) |active| {
                if (active.declaration != declaration) continue;
                sample[count] = active.bindings.get(tp.name) orelse break;
                count += 1;
                if (count == sample.len) break;
            }
            if (count < sample.len or (sample[0] == sample[1] and sample[1] == sample[2])) continue;
            d.addNoteFmt(id, null, "the first three specializations bind '{s}' to '{s}', '{s}', then '{s}'", .{ tp.name, self.formatTypeName(sample[0]), self.formatTypeName(sample[1]), self.formatTypeName(sample[2]) });
            return;
        }
        if (self.body_local_fns.contains(fd))
            d.addNoteFmt(id, null, "each enclosing specialization creates a distinct local function '{s}'", .{fd.name});
    }
};

/// Lower `fd` under `bindings`. A method of a generic struct instance also
/// reads the instance's integer parameters, `values`.
pub fn monomorphizeFunction(self: *Lowering, fd: *const ast.FnDecl, mangled_name: []const u8, bindings: *const std.StringHashMap(TypeId), values: ?*const std.StringHashMap(lower.BoundInteger)) ?FuncId {
    return monomorphize(self, fd, mangled_name, bindings, values, null);
}

pub fn monomorphize(self: *Lowering, fd: *const ast.FnDecl, mangled_name: []const u8, bindings: *const std.StringHashMap(TypeId), values: ?*const std.StringHashMap(lower.BoundInteger), local: ?*lower_template.Local) ?FuncId {
    var arguments = std.ArrayList(instances.Argument).empty;
    defer arguments.deinit(self.alloc);
    instances.appendBindings(self.alloc, &arguments, bindings);
    if (values) |v| appendIntegerBindings(self.alloc, &arguments, v);
    // A body-local function is written inside its declaring body, so its
    // instances read the comptime parameters of the inline call that body is
    // lowered for, and each such call makes its own.
    const body_local = self.body_local_fns.contains(fd);
    if (local) |env| {
        arguments.append(self.alloc, .{ .type_id = env.ty }) catch @panic("out of memory");
    } else if (body_local) if (self.inline_call) |call| arguments.appendSlice(self.alloc, call.arguments) catch @panic("out of memory");
    const key: instances.Key = .{
        .declaration = self.declId(.{ .fn_decl = fd }, fd.body.source_file),
        .arguments = arguments.items,
    };
    if (self.function_instances.get(key)) |fid| return fid;
    if (!Specialization.enter(self, fd, key.declaration, bindings)) return null;
    defer _ = self.specializations.pop();
    const owned_name = self.instanceName(mangled_name);

    // Flow narrowing is per-function: this monomorphized body has
    // its own `Ref` space (overlapping the caller's), so isolate it from the
    // caller's `narrowed`/`narrowed_refs` to avoid a false-positive unwrap gate.
    var nested_guard = Lowering.NestedBodyGuard.enterCached(self);
    defer nested_guard.restore();
    if (local) |env| {
        self.comptime_param_nodes = env.nodes;
        self.inline_call = env.call;
        self.comptime_value_bindings = env.instance.values;
    } else if (body_local) {
        self.comptime_param_nodes = nested_guard.comptime_param_nodes;
        self.inline_call = nested_guard.inline_call;
    }
    if (values) |v| self.comptime_value_bindings = v.*;

    // Save builder state
    const saved_cursor = self.builder.cursor;
    const saved_scope = self.scope;
    const saved_defer_base = self.func_defer_base;
    const saved_target = self.target_type;
    // Pack-fn mono state is lexical to the pack-fn body. A generic
    // function called from inside a pack-fn mono (e.g.
    // `build(args: []Type, $ret: Type)` invoked from
    // `probe(..$args) { build($args, void) }`) must not inherit the
    // caller's pack maps — `lowerFieldAccess`'s `<pack_name>.len`
    // intercept would otherwise constant-fold the callee's
    // same-named param to whichever shape triggered the first mono
    // and bake the wrong arity into the cached IR. `lazyLowerFunction`
    // isolates the same maps for the same reason.
    const saved_pan = self.pack_arg_nodes;
    const saved_ppc = self.pack_param_count;
    const saved_pat = self.pack_arg_types;
    self.pack_arg_nodes = null;
    self.pack_param_count = null;
    self.pack_arg_types = null;
    defer {
        self.pack_arg_nodes = saved_pan;
        self.pack_param_count = saved_ppc;
        self.pack_arg_types = saved_pat;
    }
    self.func_defer_base = self.defer_stack.items.len;

    // Install this instance's substitution — AFTER the isolation above, whose
    // nulls are the caller's pack state and not this instance's.
    var binding_scope = generics_mod.installTypeBindings(self, bindings.*);
    defer binding_scope.exit();

    // Pin to the template's defining module for the whole monomorphization
    // (return type, param types, body), so a library-internal bare TYPE ref
    // — e.g. `List(T).append`'s `alloc: Allocator` default-param type, or a
    // body reference to a type visible only in the template's module —
    // resolves where it is visible, not at the (possibly cross-module) call
    // site. This is the namespaced-fn-body plain-fn pin extended to generic
    // instantiation; without it the non-transitive bare-TYPE gate would
    // reject a 2-flat-hop library type the call site cannot see directly.
    // A synthesized / sourceless body keeps the caller's context.
    const saved_source_mono = self.lexicalContext();
    defer self.restoreLexicalContext(saved_source_mono);
    self.setFunctionContext(fd);
    if (local) |env| {
        self.scope = &env.scope;
        self.enterTypeView(env.types);
    }

    // The bounds this instance's bindings have to satisfy. Asked here rather
    // than at the call site because this is where the concrete binding for each
    // type parameter exists; the template itself constrains nothing.
    self.checkBoundBindings(fd.type_params, bindings, self.current_source_file);

    // Resolve return type with type bindings active. The body's tail
    // expression inherits it as its target_type — installed by the shared body
    // owner, so bare `.{...}` literals resolve to the monomorphised return type
    // instead of whatever leaked in from the caller (e.g. caller's xx target).
    const ret_ty = self.resolveReturnType(fd);

    const wants_ctx = self.funcWantsImplicitCtx(fd);
    const saved_ctx_ref_mono = self.current_ctx_ref;
    defer self.current_ctx_ref = saved_ctx_ref_mono;

    // Build param list (substituting type params, skipping type param declarations).
    // Prepend `__sx_ctx: *void` at slot 0 if the function gets the implicit param.
    var params = std.ArrayList(Function.Param).empty;
    if (wants_ctx) {
        params.append(self.alloc, .{
            .name = self.module.types.internString("__sx_ctx"),
            .ty = self.module.types.ptrTo(.void),
        }) catch unreachable;
    }
    for (fd.params, 0..) |p, param_decl_idx| {
        if (isTypeParamDecl(&p, fd.type_params)) continue;
        const pty = self.resolveDeclParamType(fd, param_decl_idx);
        params.append(self.alloc, .{
            .name = self.module.types.internString(p.name),
            .ty = pty,
        }) catch unreachable;
    }

    // Create the monomorphized function
    const name_id = self.module.types.internString(owned_name);
    const func_id = self.builder.beginFunction(name_id, params.items, ret_ty);
    lower_cpu.applyFnDeclAttrs(self, fd, func_id);
    self.function_instances.put(instances.ownKey(self.alloc, key), func_id) catch @panic("out of memory");
    self.builder.currentFunc().source_file = self.current_source_file;
    self.builder.currentFunc().has_implicit_ctx = wants_ctx;
    self.builder.currentFunc().is_naked = (fd.abi == .naked);
    self.builder.currentFunc().is_get = fd.is_get;
    self.builder.currentFunc().is_set = fd.is_set;
    // A monomorph keeps the declaration's C shape: the convention, the `...`
    // tail, and the declaration itself, which `@vaStart` reads its tail
    // requirement from.
    self.builder.currentFunc().call_conv = types.TypeInfo.CallConv.ofDecl(fd);
    self.builder.currentFunc().is_c_variadic = fd.is_c_variadic;
    const saved_fn_decl_mono = self.current_fn_decl;
    defer self.current_fn_decl = saved_fn_decl_mono;
    self.current_fn_decl = fd;

    // Create entry block
    const entry_name = self.module.types.internString("entry");
    const entry = self.builder.appendBlock(entry_name, &.{});
    self.builder.switchToBlock(entry);
    if (wants_ctx) self.current_ctx_ref = Ref.fromIndex(0);

    // Create scope and bind params
    var scope = Scope.init(self.alloc, if (local) |env| &env.scope else null, &self.next_binding_id);
    if (local != null) scope.boundary = .nested_fn;
    defer scope.deinit();
    self.scope = &scope;
    if (local) |env| if (env.call) |call|
        lower_comptime.bindComptimeConstants(self, call.fd, env.nodes, &scope);

    // `@abi(.naked)` (naked): no frame — params arrive in registers, read by the
    // asm body, never spilled to allocas (the LLVM verifier rejects a naked
    // function that uses its arguments). Mirrors the decl-path guard.
    if (fd.abi != .naked) {
        var param_idx: u32 = if (wants_ctx) 1 else 0;
        for (fd.params, 0..) |p, param_decl_idx| {
            if (isTypeParamDecl(&p, fd.type_params)) continue;
            const pty = self.resolveDeclParamType(fd, param_decl_idx);
            const param_ref = Ref.fromIndex(param_idx);
            if (self.module.types.isCVariadicCursor(pty)) {
                scope.put(p.name, .{ .ref = self.bindBoundaryCursorParam(param_ref, pty), .ty = pty, .is_alloca = true, .borrowed_cursor = true });
                param_idx += 1;
                continue;
            }
            if (pty == .void) {
                self.bindVoidParam(p.name, p.type_expr, param_ref);
                param_idx += 1;
                continue;
            }
            const slot = self.builder.alloca(pty);
            self.builder.store(slot, param_ref);
            scope.put(p.name, .{ .ref = slot, .ty = pty, .is_alloca = true });
            param_idx += 1;
        }
    }

    // Named multi-return (`-> (x: A, y: B)`): bind the slots as in-scope locals
    // for the body to assign; `lowerFunctionBody` then synthesizes the implicit
    // return from them. The decl path (`lowerFunctionBodyInto`) does this too —
    // without it a GENERIC named multi-return never sets `named_return_names`, so
    // the implicit return isn't synthesized and the body wrongly reports
    // "produces no value". Save/restore the state so a monomorph
    // doesn't leak its named-return slots to the enclosing lowering.
    const saved_nrn_mono = self.named_return_names;
    const saved_nrd_mono = self.named_return_defaults;
    self.named_return_names = null;
    self.named_return_defaults = null;
    defer {
        self.named_return_names = saved_nrn_mono;
        self.named_return_defaults = saved_nrd_mono;
    }
    if (fd.abi != .naked) self.bindNamedReturnSlots(fd, ret_ty, &scope);

    // Handle builtin function bodies (e.g. intrinsic sqrt monomorphized to sqrt__f32)
    if (fd.body.data == .intrinsic_expr) {
        // Emit builtin call with param 0, then return
        if (resolveBuiltin(fd.name)) |bid| {
            const param0 = Ref.fromIndex(0);
            const result = self.builder.callBuiltin(bid, &.{param0}, ret_ty);
            self.builder.ret(result, ret_ty);
        } else {
            // Unknown bodiless intrinsic: the name is not claimed by any
            // recognizer (atomics/reflection are handled earlier in call.zig).
            // Emitting `ensureTerminator(ret_ty)` here would synthesize a
            // silent `constInt(0, ret_ty)` for a non-void return — a silent
            // fallback default. Surface the failure loudly.
            const span = if (fd.name_span.end != 0) fd.name_span else fd.body.span;
            if (self.diagnostics) |d|
                d.addFmt(.err, span, "unknown intrinsic '{s}'", .{fd.name});
            // Lowering has already failed; close the block with a terminator
            // so the IR stays well-formed for the rest of the pass.
            self.ensureTerminator(ret_ty);
        }
        self.builder.finalize();
    } else {
        // A `-> $H/(…) -> R` return binder is answered by the value the body
        // hands back, on this path as on the decl path — a function that also
        // carries a parameter binder only ever reaches lowering through here.
        const saved_pcr = self.pending_callable_return;
        const saved_fcr = self.fixed_callable_ret;
        defer {
            self.pending_callable_return = saved_pcr;
            self.fixed_callable_ret = saved_fcr;
        }
        const saved_forming = self.forming_instance;
        defer self.forming_instance = saved_forming;
        self.forming_instance = lower_returns.formingInstance(self, fd);
        var return_binders = lower_decl.installReturnBinder(self, fd, ret_ty);
        defer return_binders.exit();
        // Delegate to the shared body owner so the generic-instantiation path
        // can't drift from the decl path: it decides the demand from `ret_ty`
        // and owns every implicit exit.
        if (lower_cpu.enablesForeignArch(self, fd)) self.builder.emitUnreachable() else self.lowerFunctionBody(fd.body, ret_ty, lower_returns.valueAnswersReturn(self, fd));
        if (!self.expansion.awaiting()) self.refuseUntypedReturn(fd, fd.name, ret_ty);
        self.builder.finalize();
    }
    self.instanceEnded(&self.function_instances, key, func_id);

    // Restore builder state
    self.scope = saved_scope;
    self.func_defer_base = saved_defer_base;
    self.target_type = saved_target;
    self.builder.restoreCursor(saved_cursor);
    return func_id;
}

// ── Type-arg resolution & matching ─────────────────────────────

/// Resolve a type argument from a call expression. Handles:
/// - Type param bindings ($T → concrete type via type_bindings)
/// - Direct type names (Vec4 → lookup in TypeTable)
/// - type_expr AST nodes
/// True iff `node` matches an AST shape that `resolveTypeArg`
/// can resolve to a concrete TypeId without falling through to
/// the silent `.i64` default. Used by `tryLowerReflectionCall`
/// to split static-fold from dynamic-builtin-call paths.
///
/// Static-arg shapes mirror the explicit arms of `resolveTypeArg`:
///   - type_expr / identifier (type name or bound generic)
///   - pack_index_type_expr (`$pack[<lit>]`)
///   - compound type literals (pointer, array, slice, optional,
///     many_pointer, function_type_expr)
///   - parameterised type-constructor `call` (`@Vector`, List, etc.)
///   - tuple_literal as a tuple TYPE
///
/// Dynamic shapes (index_expr, field_access, runtime locals,
/// etc.) fall to the alternative path that emits a builtin_call.
/// A generic body lowers in its caller's visibility, where a same-named
/// value may be in view, so a bound generic parameter answers first.
/// A const whose author also registered the name as a type alias
/// (`Both :: A | B`) is the type it names.
fn staticTypeName(self: *Lowering, name: []const u8) bool {
    if (self.type_bindings) |tb| {
        if (tb.contains(name)) return true;
    }
    if (self.scope) |scope| {
        if (scope.lookup(name) != null) return false;
    }
    switch (self.selectGlobalAuthor(name)) {
        .resolved, .ambiguous => return false,
        else => {},
    }
    return switch (self.selectModuleConst(name)) {
        .resolved => |r| aliasAuthoredIn(self, r.source, name),
        .ambiguous => false,
        else => true,
    };
}

/// Whether `source` (the main file when null) registered `name` as a type alias.
fn aliasAuthoredIn(self: *Lowering, source: ?[]const u8, name: []const u8) bool {
    const src = source orelse self.main_file orelse return self.program_index.contains(.type_alias, name);
    return self.program_index.containsInEnvironment(.type_alias, self.environmentForSource(src), name);
}

pub fn isStaticTypeArg(self: *Lowering, node: *const Node) bool {
    switch (node.data) {
        .type_expr => |te| {
            if (self.aliasedFieldAccess(node)) |aliased| return self.isStaticTypeArg(aliased);
            switch (self.qualifiedMemberVerdict(te.name)) {
                .selected => |sel| if (self.authorNamesNoType(sel.author)) return false,
                .not_qualified, .missing, .ambiguous => {},
            }
            return staticTypeName(self, te.name);
        },
        .identifier => |id| return staticTypeName(self, id.name),
        .field_access => {
            if (self.aliasedFieldAccess(node)) |aliased| return self.isStaticTypeArg(aliased);
            if (type_bridge.typeInfoProjection(node)) |p| return self.isStaticTypeArg(p.type_arg);
            const path = self.qualifiedTypeName(node) orelse return false;
            defer self.alloc.free(path);
            const root_end = std.mem.indexOfScalar(u8, path, '.') orelse return false;
            if (self.scope) |scope| {
                if (scope.lookup(path[0..root_end]) != null) return false;
            }
            const sel = switch (self.qualifiedMemberVerdict(path)) {
                .selected => |s| s,
                .not_qualified, .missing, .ambiguous => return false,
            };
            return isNamedTypeKind(sel.author.raw) or
                (sel.author.raw == .const_decl and self.constAuthorType(sel.author) != null);
        },
        .pack_index_type_expr,
        .pointer_type_expr,
        .many_pointer_type_expr,
        .array_type_expr,
        .slice_type_expr,
        .optional_type_expr,
        .function_type_expr,
        .tuple_literal,
        .tuple_type_expr,
        .struct_decl,
        .enum_decl,
        .union_decl,
        .error_set_decl,
        => return true,
        // Prefix `*` parses as address_of in the value grammar; over a
        // static type operand it IS the pointer type (`@sizeOf(*T)`).
        .unary_op => |uop| {
            if (uop.op != .address_of) return false;
            return self.isStaticTypeArg(uop.operand);
        },
        .call => |cl| {
            // Type-returning REFLECTION calls are static only when their own
            // type argument is: `@typeOf(x)` with an `any`-typed operand
            // answers the runtime tag of the `any`, not the payload type,
            // and `@pointeeType(tp)` with a runtime `tp` produces a runtime Type.
            // Everything else (`@Vector(N,T)`-style type constructors) is static.
            if (cl.callee.data == .identifier) {
                const cn = cl.callee.data.identifier.name;
                if (std.mem.eql(u8, cn, "@typeOf") and cl.args.len == 1) {
                    const aty = self.inferExprType(cl.args[0]);
                    // An `any` or PROTOCOL operand answers the runtime
                    // typeId word — freezing it statically would say
                    // "any"/"Drawable" where the value knows "Point".
                    if (aty == .any or self.getProtocolInfo(aty) != null) return false;
                }
                if (std.mem.eql(u8, cn, "@pointeeType") and cl.args.len >= 1) {
                    return self.isStaticTypeArg(cl.args[0]);
                }
            }
            // A type-function or generic-struct call is static only when the
            // types it binds are.
            if (typeReturningCallDecl(self, node)) |fd| {
                const resolver = self.genericResolver();
                for (fd.params, 0..) |*p, i| {
                    if (i >= cl.args.len) break;
                    for (fd.type_params) |tp| {
                        if (!std.mem.eql(u8, p.name, tp.name)) continue;
                        if (resolver.bindsTypeArgument(tp, fd.body.source_file) and isRuntimeTypeLeaf(self, cl.args[i])) return false;
                    }
                }
            } else if (headNameOfCallee(cl.callee)) |head| if (self.program_index.lookup(.struct_template, head.name)) |tmpl| {
                for (cl.args, 0..) |a, i| {
                    const tp = tmpl.type_params[@min(i, tmpl.type_params.len - 1)];
                    if (i >= tmpl.type_params.len and !tp.is_variadic) break;
                    if ((tp.is_type_param or tp.is_variadic) and isRuntimeTypeLeaf(self, a)) return false;
                }
            };
            return true;
        },
        else => return false,
    }
}

/// A runtime `Type` reaches a type slot as a value name, a call over one, or a
/// pointer prefix over either.
fn isRuntimeTypeLeaf(self: *Lowering, node: *const Node) bool {
    return switch (node.data) {
        .identifier, .call => !self.isStaticTypeArg(node),
        .unary_op => |u| u.op == .address_of and isRuntimeTypeLeaf(self, u.operand),
        else => false,
    };
}

/// True iff `node` is a Type-shaped expression that resolves to a
/// concrete TypeId at lower time WITHOUT being a runtime variable
/// reference. Differs from `isStaticTypeArg` in that we exclude
/// identifiers that are in scope as runtime locals/globals — those
/// are runtime Type values (e.g. `t: Type = f64`) and the
/// comparison fold can't statically resolve them.
pub fn isStaticTypeRef(self: *Lowering, node: *const Node) bool {
    switch (node.data) {
        .type_expr => |te| {
            // Compound type names (`i64`, `Point`, `Vec4`) resolve
            // statically. If the name is also a runtime var in
            // scope, it's a value reference, not a type ref.
            if (self.scope) |scope| {
                if (scope.lookup(te.name) != null) return false;
            }
            return self.isKnownTypeName(te.name) or
                self.module.types.findByName(self.module.types.internString(te.name)) != null or
                self.program_index.lookup(.type_alias, te.name) != null;
        },
        .identifier => |id| {
            if (self.scope) |scope| {
                if (scope.lookup(id.name) != null) return false;
            }
            if (self.selectHeadType(id.name, id.is_raw) == .not_a_type) return false;
            return self.isKnownTypeName(id.name) or
                self.module.types.findByName(self.module.types.internString(id.name)) != null or
                self.program_index.lookup(.type_alias, id.name) != null;
        },
        .pointer_type_expr,
        .many_pointer_type_expr,
        .array_type_expr,
        .slice_type_expr,
        .optional_type_expr,
        .function_type_expr,
        .pack_index_type_expr,
        => return true,
        .call => |cl| {
            // `@typeOf(x)` resolves statically when `x`'s type is
            // known — except an `any`/PROTOCOL operand, whose `@typeOf` is
            // the runtime typeId word.
            if (cl.callee.data == .identifier and
                std.mem.eql(u8, cl.callee.data.identifier.name, "@typeOf") and
                cl.args.len == 1)
            {
                const aty = self.inferExprType(cl.args[0]);
                return aty != .any and self.getProtocolInfo(aty) == null;
            }
            return false;
        },
        else => return false,
    }
}

/// Resolve a parenthesized type list used in a type-demanding site. Every
/// element must itself denote a type; a non-type element — e.g. the `1` in
/// `(i32, 1)` — is a user error. Emit a diagnostic pointing at the offending
/// element and return `.unresolved`.
pub fn resolveTupleLiteralTypeArg(self: *Lowering, node: *const Node) TypeId {
    for (node.data.tuple_literal.elements) |el| {
        if (!type_bridge.isTypeShapedAstNode(el.value, &self.module.types)) {
            if (self.diagnostics) |diags| {
                diags.addFmt(.err, el.value.span, "parenthesized type-list element is not a type (found `{s}`)", .{@tagName(el.value.data)});
            }
            return .unresolved;
        }
        // Single-hop visibility gate: each element leaf is resolved through
        // the source-aware resolver, so a 2-flat-hop inner leaf (`(COnly, i64)`)
        // emits "not visible" + poisons rather than leaking through
        // `type_bridge`'s ungated global lookup. A valid element resolves to the
        // same TypeId the delegated build produces below (no diagnostic, no
        // drift); only the poison short-circuits.
        if (self.resolveTypeWithBindings(el.value) == .unresolved) return .unresolved;
    }
    return type_bridge.resolveAstType(node, &self.module.types, &self.program_index);
}

/// True iff `node` is a call to a user-defined generic `($X..) -> Type` function
/// (e.g. `RaceResult(T)`). Such a call is type-shaped: `resolveTypeArg` resolves
/// it via `resolveTypeCallWithBindings` -> `instantiateTypeFunction`. The static
/// `isTypeShapedAstNode` only recognizes the type-returning BUILTINS
/// (`field_type`/`pointee`/`@typeOf`) — it has no program index — so a user
/// type-fn call in a `$E: Type` argument slot would otherwise never be seen as a
/// type and the param would fail to bind ("cannot infer generic type parameter").
/// This lets a synthesized result type flow as a type argument, e.g.
/// `makeVariant(RaceResult(T), i, winner.value)` in the `race` runtime.
pub fn isTypeReturningCallNode(self: *Lowering, node: *const Node) bool {
    return typeReturningCallDecl(self, node) != null;
}

/// The generic `-> Type` function `node` calls, or null when it calls none.
fn typeReturningCallDecl(self: *Lowering, node: *const Node) ?*const ast.FnDecl {
    if (node.data != .call) return null;
    const cl = node.data.call;
    // Only a GENERIC `-> Type` fn resolves through `instantiateTypeFunction`; a
    // non-generic one would fall to a named-type lookup that this call shape
    // can't satisfy, so gate on both (matches `resolveTypeCallWithBindings`).
    const fd = switch (cl.callee.data) {
        .identifier => |id| self.visibleTypeFnHead(id.name) orelse return null,
        .field_access => |fa| member: {
            const resolved_name = if (self.scope) |scope| (scope.lookupFn(fa.field) orelse fa.field) else fa.field;
            const fd = self.program_index.lookup(.function, resolved_name) orelse return null;
            break :member if (fd.type_params.len > 0) fd else return null;
        },
        else => return null,
    };
    return if (lower_decl.fnReturnsTypeValue(fd)) fd else null;
}

/// True iff `node` is a generic type-CONSTRUCTOR head applied to arguments —
/// `List(i64)`, `ModBox(V)`, `Series(f32)`. A type position parses that
/// spelling as a `.parameterized_type_expr`; the value grammar of an argument
/// slot parses it as a `.call`, which `resolveTypeArg` resolves through
/// `resolveTypeCallWithBindings`'s gated choke-point. Recognizing the shape
/// here is what lets `alloc.create(ModBox(V))` bind its `$T: Type` param —
/// membership in the head maps only, so selection (visibility, ambiguity)
/// stays with the choke-point.
pub fn isGenericTypeConstructorCallNode(self: *Lowering, node: *const Node) bool {
    if (node.data != .call) return false;
    const head = headNameOfCallee(node.data.call.callee) orelse return false;
    return self.isGenericTypeConstructorHead(head.name);
}

/// The head half of the predicate above: does `name` name a generic struct
/// template or a parameterized protocol?
pub fn isGenericTypeConstructorHead(self: *Lowering, name: []const u8) bool {
    if (self.program_index.contains(.struct_template, name)) return true;
    return self.protocolResolver().resolveParamProtocolHead(name, null) != null;
}

pub fn resolveTypeArg(self: *Lowering, node: *const Node) TypeId {
    const saved_context = self.lexicalContext();
    defer self.restoreLexicalContext(saved_context);
    _ = self.enterSignatureView(node);
    // Prefix `*` (parsed address_of) over a type operand IS the pointer
    // type — `describe(*Padded)`, `List(*T)`-style args, recursively for
    // `**T` (mirrors the resolveTypeWithBindings arm).
    if (node.data == .unary_op and node.data.unary_op.op == .address_of) {
        const inner = self.resolveTypeArg(node.data.unary_op.operand);
        if (inner == .unresolved) return .unresolved;
        return self.module.types.ptrTo(inner);
    }
    if (self.inferring_decl != null and lower_returns.namesOpenBinder(self, node)) return .unresolved;
    // A bare-paren `(A, B)` is a MULTI-RETURN signature — valid only as a
    // function/closure return type, never as a generic type argument.
    if (self.rejectMultiReturnValueType(node, "generic type argument")) return .unresolved;
    // Pack-index access in a type-arg slot (e.g. `type_name($args[0])`
    // or `@typeEq($args[i], i64)`). Same shape as the
    // `resolveTypeWithBindings` arm — looks up the bound pack types
    // and returns the i-th. OOB and no-active-binding emit focused
    // diagnostics rather than silently defaulting to .i64 (the
    // catch-all `else` below) — a silent unimplemented arm.
    if (node.data == .pack_index_type_expr) {
        const pi = node.data.pack_index_type_expr;
        if (self.pack_arg_types) |pat| {
            if (pat.get(pi.pack_name)) |arg_tys| {
                if (pi.index < arg_tys.len) return arg_tys[pi.index];
                if (self.diagnostics) |diags| {
                    diags.addFmt(.err, node.span, "pack-index ${s}[{}] out of bounds: '{s}' has {} element{s}", .{
                        pi.pack_name,                                                        pi.index, pi.pack_name, arg_tys.len,
                        if (arg_tys.len == 1) @as([]const u8, "") else @as([]const u8, "s"),
                    });
                }
                return .unresolved;
            }
        }
        if (self.diagnostics) |diags| {
            diags.addFmt(.err, node.span, "pack-index ${s}[{}] used outside an active pack binding", .{
                pi.pack_name, pi.index,
            });
        }
        return .unresolved;
    }
    // Bare `$<name>` in a type-arg position. Single-type generic
    // bindings (`$R: Type` in `Closure(..$args) -> $R`) live in
    // `type_bindings`; if the name is bound there, return the
    // bound TypeId directly. Pack bindings would otherwise resolve
    // to a slice value, not a single Type — the caller (e.g.
    // `type_name(...)`) expects a single arg.
    if (node.data == .comptime_pack_ref) {
        const cpr = node.data.comptime_pack_ref;
        if (self.type_bindings) |tb| {
            if (tb.get(cpr.pack_name)) |ty| return ty;
        }
    }
    switch (node.data) {
        .identifier => |id| {
            // Check type bindings first (from generic monomorphization)
            if (self.type_bindings) |tb| {
                if (tb.get(id.name)) |ty| return ty;
            }
            // Single-hop visibility + ambiguity gate: a bare type name
            // reachable only over 2+ flat hops is not bare-visible in a
            // reflection / type-arg slot (consistent with normal annotations /
            // 0763); ≥2 direct flat same-name authors are ambiguous (loud
            // diagnostic, consistent with the leaf / 0755) instead of a global
            // first-/last-wins pick; a single source-keyed author resolves to
            // ITS TypeId. A genuinely-undeclared name is NOT authored as a type
            // anywhere → `.proceed`, falling to the "unresolved type"
            // diagnostic below.
            switch (self.headTypeGate(id.name, id.is_raw, node.span)) {
                .ambiguous, .not_visible, .not_a_type => return .unresolved,
                .resolved => |tid| return tid,
                .proceed => {},
            }
            if (self.program_index.lookup(.type_alias, id.name)) |alias_ty| return alias_ty;
            const name_id = self.module.types.internString(id.name);
            if (self.module.types.findByName(name_id)) |t| return t;
            if (self.bareNameMissWaits(id.name)) return .unresolved;
            if (self.diagnostics) |diags| {
                if (unselectedReturnBinder(self, id.name)) |fd|
                    diags.addFmt(.err, node.span, "'{s}' names no type here: the alternative the return of '{s}' selects does not bind it", .{ id.name, fd.name })
                else
                    diags.addFmt(.err, node.span, "unresolved type: '{s}'", .{id.name});
            }
            return .unresolved;
        },
        .type_expr => |te| {
            if (!te.is_raw) {
                if (type_bridge.resolveTypePrimitive(te.name)) |ty| return ty;
            }
            if (self.aliasedFieldAccess(node)) |aliased| return self.resolveTypeArg(aliased);
            // Generic bindings first, mirroring the `.identifier` arm — a
            // `$T` referenced from a type-fn arg inside a parameterized
            // target (`x as @pointeeType(T)`) parses as a type_expr, and the
            // stateless resolver below would fabricate a 0-field stub named
            // "T" instead.
            if (self.type_bindings) |tb| {
                if (tb.get(te.name)) |ty| return ty;
            }
            // A plain nominal spelling names a leaf, and a leaf is asked the
            // way every other position asks it: a dotted one reaches the
            // module it names, and a bare one reaches the author this source
            // sees — never whichever same-name author the global map
            // registered first. A generic or constrained spelling names a
            // head, so it keeps the poison-or-proceed projection.
            const plain = !te.is_generic and te.protocol_constraints.len == 0;
            if (plain and std.mem.indexOfScalar(u8, te.name, '.') != null) {
                if (self.qualifiedNominalTypeArg(te.name, te.is_raw, node.span)) |tid| return tid;
            }
            switch (self.headTypeGate(te.name, te.is_raw, node.span)) {
                .ambiguous, .not_visible, .not_a_type => return .unresolved,
                .resolved => |tid| if (plain) return tid,
                .proceed => {},
            }
            if (self.program_index.lookup(.type_alias, te.name)) |alias_ty| return alias_ty;
            if (plain and self.bareNameMissWaits(te.name)) return .unresolved;
            return type_bridge.resolveAstType(node, &self.module.types, &self.program_index);
        },
        .call => |cl| {
            // `@typeOf(x)` resolves to `inferExprType(x)` at lower
            // time when `x`'s type is statically known (which it
            // is for any expression — type inference always
            // produces a concrete TypeId). Lets
            // `@typeOf(a) == i64` fold the same as
            // `inferExprType(a) == i64`.
            if (cl.callee.data == .identifier and
                std.mem.eql(u8, cl.callee.data.identifier.name, "@typeOf") and
                cl.args.len == 1)
            {
                const aty = self.inferExprType(cl.args[0]);
                // `any`/protocol operands answer the runtime typeId —
                // never fold to the static erased type here (the callers'
                // isStaticTypeArg gates route them dynamic; this is the
                // backstop for paths that reach the fold directly).
                if (aty != .any and self.getProtocolInfo(aty) == null) return aty;
            }
            // Handle type constructor calls: @sizeOf(Sx(f32)), @sizeOf(Complex(u32))
            return self.resolveTypeCallWithBindings(&cl);
        },
        // Wrapped / structural forms (`*T`, `[N]T`, `[]T`, `?T`, fn-ptr, tuple)
        // route through the gated `resolveTypeWithBindings`, whose
        // `resolveCompound` recurses each element through the source-aware leaf
        // (`resolveNominalLeaf`) — so a 2-hop inner leaf (`*COnly`, `[2]COnly`,
        // `(COnly, i64)`) is rejected exactly as in a normal annotation, instead
        // of `type_bridge.resolveAstType`'s ungated global lookup.
        .tuple_literal,
        .tuple_type_expr,
        .pointer_type_expr,
        .many_pointer_type_expr,
        .array_type_expr,
        .slice_type_expr,
        .optional_type_expr,
        .function_type_expr,
        // A parameterized head (`Box(i64)`, or a Type-returning reflection
        // builtin the cast target parses as one — `x as @pointeeType(T)`)
        // resolves through the gated path, which delegates builtins to
        // `resolveTypeCallWithBindings`.
        .parameterized_type_expr,
        // An inline type declaration (`@typeInfo(struct { q: i64; })`) interns
        // through the gated path, which passes THIS lowering as the body
        // recursion hook, so a field / payload type name resolves in the
        // enclosing module's visibility context.
        .struct_decl,
        .enum_decl,
        .union_decl,
        .error_set_decl,
        => return self.resolveTypeWithBindings(node),
        // A module-alias-qualified type name in a type-arg slot
        // (`@sizeOf(sel.Selection)`) parses as a field-access EXPRESSION — unlike
        // the dotted `.type_expr` a declaration annotation produces — so without
        // this arm it falls through to `else` and resolves to `.unresolved`.
        // Reconstruct the qualified `obj.field` name and resolve it
        // through the same alias map a declaration uses. Look it up EXPLICITLY
        // (findByName + alias map) rather than via `resolveNamed`, whose
        // empty-struct-stub fallback would silently fabricate a 0-sized type for
        // an unregistered name (the silent-default trap) — a failed lookup must
        // surface as a diagnostic + `.unresolved`.
        .field_access => {
            if (self.aliasedFieldAccess(node)) |aliased| return self.resolveTypeArg(aliased);
            if (resolveTypeInfoMemberType(self, node)) |t| return t;
            const path = self.qualifiedTypeName(node) orelse {
                if (self.diagnostics) |diags|
                    diags.addFmt(.err, node.span, "unresolved qualified type in type-argument position", .{});
                return .unresolved;
            };
            defer self.alloc.free(path);
            if (self.qualifiedNominalTypeArg(path, node.data.field_access.field_is_raw, node.span)) |ty| return ty;
            switch (self.qualifiedMemberVerdict(path)) {
                .selected => {},
                .missing => |m| {
                    if (self.namespaceMissWaits(m)) return .unresolved;
                    if (self.diagnostics) |diags|
                        diags.addFmt(.err, node.span, "namespace '{s}' has no member '{s}'", .{ m.namespace, m.member });
                    return .unresolved;
                },
                .ambiguous => |alias| {
                    if (self.diagnostics) |diags|
                        alias.diagnose(diags, node.span);
                    return .unresolved;
                },
                .not_qualified => {},
            }
            if (self.diagnostics) |diags| {
                diags.addFmt(.err, node.span, "unresolved qualified type in type-argument position", .{});
            }
            return .unresolved;
        },
        else => return .unresolved,
    }
}

/// The type a qualified path names, when the path proves a terminal author that
/// authors it. The leaf is resolved AS that module, which is what makes
/// `pkg.Row` in a type-argument slot the same type `pkg.Row` names in an
/// annotation. Null when the path is not qualified, its namespace does not
/// answer, or the author's leaf does not resolve — each of which the caller
/// already has a reading for.
pub fn qualifiedNominalTypeArg(self: *Lowering, path: []const u8, leaf_is_raw: bool, span: ast.Span) ?TypeId {
    const sel = switch (self.qualifiedMemberVerdict(path)) {
        .selected => |s| s,
        .not_qualified, .missing, .ambiguous => return null,
    };
    const ty = self.selectedMemberType(sel, leaf_is_raw, span);
    return if (ty == .unresolved) null else ty;
}

/// A type's source spelling, for diagnostics (e.g. "*Point", "[]i32",
/// "Box(i64)"): every nominal leaf, at any depth, named by `sourceLeaf`. An
/// instance lookup and `@typeName` read the table's own spelling instead.
pub fn formatTypeName(self: *Lowering, ty: TypeId) []const u8 {
    return self.module.types.formatTypeName(self.alloc, ty, .{ .ctx = self, .name = sourceLeaf });
}

/// The source spelling of one nominal leaf, or null for the declared spelling.
/// An instance is its template applied to its arguments (`Sink(i64)`), never
/// the mangled instance name that keys it internally. A reader can only act on
/// a name that says which declaration it means, so a spelling with more than
/// one author carries the file that declares THIS one.
fn sourceLeaf(ctx: *anyopaque, ty: TypeId) ?[]const u8 {
    const self: *Lowering = @ptrCast(@alignCast(ctx));
    if (self.module.types.get(ty) == .@"error") return self.module.types.errorSetDiagnosticName(self.alloc, ty);
    if (instanceKeyOf(&self.struct_instances, ty) orelse instanceKeyOf(&self.protocol_instances, ty) orelse self.type_function_mints.get(ty)) |key| {
        const decl = self.program_index.declaration(key.declaration);
        return placedSpelling(self, instanceSpelling(self, decl.name, key.arguments), decl);
    }
    const author = nominalAuthor(self, ty) orelse return null;
    const decl = self.program_index.declaration(author);
    return placedSpelling(self, decl.name, decl);
}

fn instanceKeyOf(cache: *const instances.Cache(TypeId), ty: TypeId) ?instances.Key {
    var it = cache.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == ty) return entry.key_ptr.*;
    }
    return null;
}

fn nominalAuthor(self: *Lowering, ty: TypeId) ?imports.DeclId {
    const table = self.program_index.decl_table orelse return null;
    const name = self.module.types.typeName(ty);
    var claims = table.claimsOf(name);
    while (claims.next()) |claim| {
        const ptr = Lowering.rawNamedTypePtr(table.get(claim.id).ref orelse continue) orelse continue;
        if (self.module.types.type_decl_tids.get(ptr) == ty) return claim.id;
    }
    return null;
}

/// `name(args)`, a pack argument spelled as its types in its place.
fn instanceSpelling(self: *Lowering, name: []const u8, arguments: []const instances.Argument) []const u8 {
    var parts = std.ArrayList([]const u8).empty;
    for (arguments) |arg| switch (arg) {
        .type_id => |t| parts.append(self.alloc, self.formatTypeName(t)) catch return name,
        .pack => |pack| for (pack) |t| parts.append(self.alloc, self.formatTypeName(t)) catch return name,
        .integer => |v| parts.append(self.alloc, std.fmt.allocPrint(self.alloc, "{d}", .{v}) catch return name) catch return name,
        .character, .boolean, .float_bits, .string, .tree, .binding, .integer_binding, .runtime => unreachable,
    };
    const joined = std.mem.join(self.alloc, ", ", parts.items) catch return name;
    return std.fmt.allocPrint(self.alloc, "{s}({s})", .{ name, joined }) catch name;
}

fn placedSpelling(self: *Lowering, spelled: []const u8, decl: imports.DeclInfo) []const u8 {
    if (!hasVisibleRival(self, decl)) return spelled;
    const src = decl.source orelse return spelled;
    return std.fmt.allocPrint(self.alloc, "{s} ({s})", .{ spelled, src }) catch spelled;
}

/// Another author of `decl.name` as a type that the diagnosing file can see.
fn hasVisibleRival(self: *Lowering, decl: imports.DeclInfo) bool {
    const table = self.program_index.decl_table orelse return false;
    const site = self.current_source_file orelse self.main_file orelse "";
    var claims = table.claimsOf(decl.name);
    while (claims.next()) |claim| {
        if (claim.id == decl.id) continue;
        const rival = table.get(claim.id);
        if (!authorsTypeName(rival.ref orelse continue)) continue;
        if (rival.visibility == .private and !std.mem.eql(u8, rival.source.?, site)) continue;
        return true;
    }
    return false;
}

fn authorsTypeName(ref: resolver_mod.RawDeclRef) bool {
    const fd = switch (ref) {
        .fn_decl => |fd| fd,
        else => return Lowering.rawNamedTypePtr(ref) != null,
    };
    const rt = fd.return_type orelse return false;
    return fd.type_params.len > 0 and rt.data == .type_expr and rt.data.type_expr.namesKind();
}

/// Format a type name for function name mangling (identifier-safe).
/// E.g. *Point → "ptr_Point", []i32 → "slice_i32", [3]f64 → "array_3_f64".
/// Check if a param type expression references a type param name (possibly nested).
pub fn matchTypeParam(_: *Lowering, type_node: *const Node, tp_name: []const u8) bool {
    return switch (type_node.data) {
        .type_expr => |te| blk: {
            if (std.mem.eql(u8, te.name, tp_name) or initBoundMatches(type_node, tp_name)) break :blk true;
            for (te.protocol_constraints) |b| if (matchTypeParamStatic(b, tp_name)) break :blk true;
            break :blk false;
        },
        .identifier => |id| std.mem.eql(u8, id.name, tp_name),
        .slice_type_expr => |st| matchTypeParamStatic(st.element_type, tp_name),
        .pointer_type_expr => |pt| matchTypeParamStatic(pt.pointee_type, tp_name),
        .many_pointer_type_expr => |mp| matchTypeParamStatic(mp.element_type, tp_name),
        .optional_type_expr => |ot| matchTypeParamStatic(ot.inner_type, tp_name),
        .array_type_expr => |at| matchTypeParamStatic(at.element_type, tp_name),
        .closure_type_expr => |ct| blk: {
            for (ct.param_types) |pt| if (matchTypeParamStatic(pt, tp_name)) break :blk true;
            if (ct.return_type) |rt| if (matchTypeParamStatic(rt, tp_name)) break :blk true;
            break :blk false;
        },
        .function_type_expr => |ft| blk: {
            for (ft.param_types) |pt| if (matchTypeParamStatic(pt, tp_name)) break :blk true;
            if (ft.return_type) |rt| if (matchTypeParamStatic(rt, tp_name)) break :blk true;
            break :blk false;
        },
        .spread_expr => |s| matchTypeParamStatic(s.operand, tp_name),
        // A failable closure return `Closure() -> $R !E` folds to a `(T, !)`
        // tuple_type_expr, so a `$R` in the value slot lives inside the tuple's
        // field_types — descend so the param is still seen as generic-bearing.
        .tuple_type_expr => |tt| blk: {
            for (tt.field_types) |ft| if (matchTypeParamStatic(ft, tp_name)) break :blk true;
            break :blk false;
        },
        .parameterized_type_expr => |pt| blk: {
            for (pt.args) |a| if (matchTypeParamStatic(a, tp_name)) break :blk true;
            break :blk false;
        },
        .error_type_expr => |ete| ete.binder and std.mem.eql(u8, ete.operands[0], tp_name),
        else => false,
    };
}

/// A binder carrying an `@Init(X)` bound also introduces whatever binder `X`
/// writes (`$I/@Init($T)` declares `$T` too), and that one is inferred from the
/// argument the initializer is formed from — so both matchers see it.
fn initBoundMatches(type_node: *const Node, tp_name: []const u8) bool {
    const target = init_plan.boundTargetNode(type_node) orelse return false;
    return matchTypeParamStatic(target, tp_name);
}

pub fn matchTypeParamStatic(type_node: *const Node, tp_name: []const u8) bool {
    return switch (type_node.data) {
        .type_expr => |te| blk: {
            if (std.mem.eql(u8, te.name, tp_name) or initBoundMatches(type_node, tp_name)) break :blk true;
            for (te.protocol_constraints) |b| if (matchTypeParamStatic(b, tp_name)) break :blk true;
            break :blk false;
        },
        .identifier => |id| std.mem.eql(u8, id.name, tp_name),
        .slice_type_expr => |st| matchTypeParamStatic(st.element_type, tp_name),
        .pointer_type_expr => |pt| matchTypeParamStatic(pt.pointee_type, tp_name),
        .many_pointer_type_expr => |mp| matchTypeParamStatic(mp.element_type, tp_name),
        .optional_type_expr => |ot| matchTypeParamStatic(ot.inner_type, tp_name),
        .array_type_expr => |at| matchTypeParamStatic(at.element_type, tp_name),
        .closure_type_expr => |ct| blk: {
            for (ct.param_types) |pt| if (matchTypeParamStatic(pt, tp_name)) break :blk true;
            if (ct.return_type) |rt| if (matchTypeParamStatic(rt, tp_name)) break :blk true;
            break :blk false;
        },
        .function_type_expr => |ft| blk: {
            for (ft.param_types) |pt| if (matchTypeParamStatic(pt, tp_name)) break :blk true;
            if (ft.return_type) |rt| if (matchTypeParamStatic(rt, tp_name)) break :blk true;
            break :blk false;
        },
        .spread_expr => |s| matchTypeParamStatic(s.operand, tp_name),
        // See the `matchTypeParam` tuple arm — a failable closure return folds
        // to a `(T, !)` tuple_type_expr; descend into its value field(s).
        .tuple_type_expr => |tt| blk: {
            for (tt.field_types) |ft| if (matchTypeParamStatic(ft, tp_name)) break :blk true;
            break :blk false;
        },
        .parameterized_type_expr => |pt| blk: {
            for (pt.args) |a| if (matchTypeParamStatic(a, tp_name)) break :blk true;
            break :blk false;
        },
        .error_type_expr => |ete| ete.binder and std.mem.eql(u8, ete.operands[0], tp_name),
        else => false,
    };
}

/// Whether `bound` is a function-type bound whose result channel is the binder
/// `!$tp_name`.
fn boundBindsChannel(bound: *const Node, tp_name: []const u8) bool {
    if (bound.data != .function_type_expr) return false;
    const n = Lowering.astChannelNode(bound.data.function_type_expr.return_type) orelse return false;
    const ete = n.data.error_type_expr;
    return ete.binder and std.mem.eql(u8, ete.operands[0], tp_name);
}

/// What a binder is matched against: an argument a call passes, or a value a
/// body hands back.
const Source = enum { argument, returned };

/// Extract the concrete type that corresponds to a type param from an arg type.
/// E.g., param type []$T with arg type []i64 → T = i64.
pub fn extractTypeParam(self: *Lowering, type_node: *const Node, arg_ty: TypeId, tp_name: []const u8) ?TypeId {
    return extractBinder(self, type_node, arg_ty, tp_name, .argument);
}

/// The type a return binder takes from `value`, what a body hands back, as
/// for an argument except that a return takes no address of its value:
/// `*$R` binds only from a pointer.
pub fn extractReturnBinder(self: *Lowering, type_node: *const Node, value: TypeId, tp_name: []const u8) ?TypeId {
    return extractBinder(self, type_node, value, tp_name, .returned);
}

fn extractBinder(self: *Lowering, type_node: *const Node, arg_ty: TypeId, tp_name: []const u8, from: Source) ?TypeId {
    // A piece of a returned value nothing types matches any shape, and a
    // binder the return writes there takes it as it is.
    if (from == .returned and arg_ty == .unresolved) return if (matchTypeParamStatic(type_node, tp_name)) .unresolved else null;
    return switch (type_node.data) {
        .type_expr => |te| blk: {
            const init_target = init_plan.boundTargetNode(type_node);
            // A `@BuildBlock`-bounded binder binds only to a block the compiler
            // formed; an ordinary value leaves it unbound, so the parameter
            // resolves to the formation request and the argument is diagnosed
            // there rather than silently binding its own type.
            if (build_block.boundProtocolNode(type_node) != null and std.mem.eql(u8, te.name, tp_name)) {
                break :blk if (self.module.types.blockSite(arg_ty) != null) arg_ty else null;
            }
            if (std.mem.eql(u8, te.name, tp_name)) {
                // An `@Init`-bounded binder binds only to an IMPLEMENTOR: an
                // ordinary expression is formed first, and the formed type is
                // what arrives here (§5.2). Leaving it unbound is what makes
                // the parameter resolve to the formation request.
                if (init_target != null) break :blk if (init_plan.conforms(self, null, arg_ty)) arg_ty else null;
                break :blk arg_ty;
            }
            for (te.protocol_constraints) |b| {
                const ety = extractBinder(self, b, arg_ty, tp_name, from) orelse continue;
                // A bound is not a slot: a callable's bare `!` gives its
                // channel binder the set it converges to.
                if (boundBindsChannel(b, tp_name)) if (self.callableSigOf(arg_ty)) |sig|
                    break :blk self.convergedCallableChannel(sig.params, sig.ret, ety);
                break :blk ety;
            }
            // The init's own type argument, inferred from the argument's
            // ordinary type — or, for a forwarded initializer, from its target.
            const target_node = init_target orelse break :blk null;
            const value_ty = self.module.types.initTarget(arg_ty) orelse arg_ty;
            break :blk extractBinder(self, target_node, value_ty, tp_name, from);
        },
        .identifier => |id| if (std.mem.eql(u8, id.name, tp_name)) arg_ty else null,
        .slice_type_expr => |st| blk: {
            // arg_ty should be a slice → extract element type. An array
            // arg coerces to a slice at a `[]T` param (the same promotion
            // concrete slice params perform), so it binds from its
            // element type too.
            break :blk switch (self.module.types.get(arg_ty)) {
                .slice => |s| extractBinder(self, st.element_type, s.element, tp_name, from),
                .array => |a| extractBinder(self, st.element_type, a.element, tp_name, from),
                else => null,
            };
        },
        .pointer_type_expr => |pt| blk: {
            if (arg_ty.isBuiltin()) break :blk null;
            const info = self.module.types.get(arg_ty);
            break :blk switch (info) {
                .pointer => |p| extractBinder(self, pt.pointee_type, p.pointee, tp_name, from),
                // A `[*]T` is a `*T` to its first element — an indexed element
                // address `*buf[i]` among them.
                .many_pointer => |p| extractBinder(self, pt.pointee_type, p.element, tp_name, from),
                // Auto-address-of: a `*Box($T)` param accepts a by-value
                // `Box($T)` arg (the UFCS receiver `b.m()` / a value passed to a
                // pointer param). Match the pointee against the value arg so the
                // type-var still binds.
                else => if (from == .argument) extractBinder(self, pt.pointee_type, arg_ty, tp_name, from) else null,
            };
        },
        .many_pointer_type_expr => |mp| blk: {
            if (arg_ty.isBuiltin()) break :blk null;
            const info = self.module.types.get(arg_ty);
            break :blk switch (info) {
                .many_pointer => |p| extractBinder(self, mp.element_type, p.element, tp_name, from),
                else => null,
            };
        },
        // A value binds the payload it wraps into; `null`, typed `void`, binds
        // nothing.
        .optional_type_expr => |ot| blk: {
            const payload = switch (arg_ty) {
                .void, .unresolved => break :blk null,
                else => if (!arg_ty.isBuiltin() and self.module.types.get(arg_ty) == .optional)
                    self.module.types.get(arg_ty).optional.child
                else
                    arg_ty,
            };
            break :blk extractBinder(self, ot.inner_type, payload, tp_name, from);
        },
        .array_type_expr => |at| blk: {
            if (arg_ty.isBuiltin()) break :blk null;
            const info = self.module.types.get(arg_ty);
            break :blk switch (info) {
                .array => |a| extractBinder(self, at.element_type, a.element, tp_name, from),
                else => null,
            };
        },
        .closure_type_expr => |ct| blk: {
            if (arg_ty.isBuiltin()) break :blk null;
            const info = self.module.types.get(arg_ty);
            const c_params: []const TypeId, const c_ret: TypeId = switch (info) {
                .closure => |c| .{ c.params, c.ret },
                .function => |f| .{ f.params, f.ret },
                else => break :blk null,
            };
            // Prefer the return position (`Closure(...) -> $R`), then params.
            if (ct.return_type) |rt| {
                if (extractBinder(self, rt, c_ret, tp_name, from)) |ety| break :blk ety;
            }
            for (ct.param_types, 0..) |pt, i| {
                if (i >= c_params.len) break;
                if (extractBinder(self, pt, c_params[i], tp_name, from)) |ety| break :blk ety;
            }
            break :blk null;
        },
        .function_type_expr => |fte| blk: {
            const sig = self.callableSigOf(arg_ty) orelse break :blk null;
            var i: usize = 0;
            for (fte.param_types) |pt| {
                if (pt.data == .spread_expr) {
                    const op = pt.data.spread_expr.operand;
                    const pack_name: ?[]const u8 = switch (op.data) {
                        .type_expr => |te| te.name,
                        .identifier => |id| id.name,
                        else => null,
                    };
                    // `..$A` binds A as the remaining callable parameters.
                    if (pack_name) |n| if (std.mem.eql(u8, n, tp_name))
                        break :blk self.module.types.packType(sig.params[i..]);
                    i = sig.params.len;
                    continue;
                }
                if (i >= sig.params.len) break;
                if (extractBinder(self, pt, sig.params[i], tp_name, from)) |ety| break :blk ety;
                i += 1;
            }
            if (fte.return_type) |rt| {
                if (extractBinder(self, rt, sig.ret, tp_name, from)) |ety| break :blk ety;
            }
            break :blk null;
        },
        .spread_expr => |s| extractBinder(self, s.operand, arg_ty, tp_name, from),
        // A failable closure return `Closure() -> $R !E` folds to a `(T, !)`
        // tuple_type_expr, so this arm is reached when inferring `$R` from a
        // closure ARG's return type; a multi-return `(A, B)` from the value a
        // body hands back.
        .tuple_type_expr => |tt| extractFromFields(self, tt.field_types, arg_ty, tp_name, from),
        .return_type_expr => |rt| extractFromFields(self, rt.field_types, arg_ty, tp_name, from),
        // A field that is not an error set is no channel: `!$E` stays unbound,
        // so the call reports the bound mismatch on the callable.
        .error_type_expr => |ete| if (ete.binder and std.mem.eql(u8, ete.operands[0], tp_name) and
            !arg_ty.isBuiltin() and self.module.types.get(arg_ty) == .@"error") arg_ty else null,
        .parameterized_type_expr => |pt| blk: {
            // A generic-struct param head (`Box($T)`, also reached recursively
            // for a pointer-wrapped `*Box($T)`): the arg is a monomorphized
            // instance whose per-param bindings were recorded at instantiation
            // (`struct_instance_bindings`). Recover the concrete type the i-th
            // template param bound and recurse against the i-th param-head arg,
            // so `$T` is inferred from `Box($T)` ⇔ `Box(i64)` exactly as it is
            // from `[]$T` ⇔ `[]i64`.
            if (arg_ty.isBuiltin()) break :blk null;
            const info = self.module.types.get(arg_ty);
            if (info != .@"struct") break :blk null;
            const inst_name = self.module.types.getString(info.@"struct".name);
            const binds = &(self.struct_instance_bindings.getPtr(inst_name) orelse break :blk null).types;
            // The param head must name the same template the arg instance was
            // stamped from, so the positional args line up with the params.
            const tmpl_name = self.struct_instance_template.get(inst_name) orelse break :blk null;
            const base_name = if (std.mem.lastIndexOfScalar(u8, pt.name, '.')) |dot| pt.name[dot + 1 ..] else pt.name;
            if (!std.mem.eql(u8, base_name, tmpl_name)) break :blk null;
            const author = self.struct_instance_author.get(inst_name) orelse break :blk null;
            for (author.type_params, 0..) |atp, i| {
                if (i >= pt.args.len) break;
                if (atp.is_variadic) break; // type-pack params not inferred here
                const concrete = binds.get(atp.name) orelse continue;
                if (extractBinder(self, pt.args[i], concrete, tp_name, from)) |ety| break :blk ety;
            }
            break :blk null;
        },
        else => null,
    };
}

/// Extract a type param from the fields of a result list. A list that ends in
/// a channel matches as a failable (`extractFromFailableFields`). Any other
/// list binds from two arg shapes:
///   - a failable or product arg (`(i64, string)`): match field-wise against
///     the list.
///   - a bare value: match the list's FIRST field against the whole arg type.
fn extractFromFields(self: *Lowering, field_types: []const *Node, arg_ty: TypeId, tp_name: []const u8, from: Source) ?TypeId {
    if (field_types.len > 0 and field_types[field_types.len - 1].data == .error_type_expr) {
        return extractFromFailableFields(self, field_types[0 .. field_types.len - 1], field_types[field_types.len - 1], arg_ty, tp_name, from);
    }
    if (!arg_ty.isBuiltin()) {
        const info = self.module.types.get(arg_ty);
        if (info == .failable) {
            const n = self.module.types.failableValueSlotCount(info.failable);
            for (field_types, 0..) |ft, i| {
                const aty = if (i < n) self.module.types.failableValueSlotType(info.failable, i) else info.failable.err;
                if (extractBinder(self, ft, aty, tp_name, from)) |ety| return ety;
            }
            return null;
        }
        if (info == .@"struct") {
            for (field_types, 0..) |ft, i| {
                if (i >= info.@"struct".fields.len) break;
                if (extractBinder(self, ft, info.@"struct".fields[i].ty, tp_name, from)) |ety| return ety;
            }
            return null;
        }
    }
    if (field_types.len > 0) return extractBinder(self, field_types[0], arg_ty, tp_name, from);
    return null;
}

/// Extract a type param from a failable result list `(values..., !chan)`. The
/// arg is a value and a channel: a failable `(V, !E)` is `V` and `E`, a pure
/// failable `!E` is `void` and `E`, and any other type `T` is `T` and the
/// empty set. One value field takes the whole value; more take the fields of
/// a product value.
fn extractFromFailableFields(self: *Lowering, values: []const *Node, chan: *const Node, arg_ty: TypeId, tp_name: []const u8, from: Source) ?TypeId {
    const types_ = &self.module.types;
    const value: TypeId, const err: TypeId = if (arg_ty == .unresolved)
        .{ arg_ty, arg_ty }
    else if (arg_ty.isBuiltin())
        .{ arg_ty, types_.emptyErrorSet() }
    else switch (types_.get(arg_ty)) {
        .failable => |f| .{ f.value, f.err },
        .@"error" => .{ .void, arg_ty },
        else => .{ arg_ty, types_.emptyErrorSet() },
    };
    if (values.len == 1) {
        if (extractBinder(self, values[0], value, tp_name, from)) |ety| return ety;
    } else if (values.len > 1 and types_.productLen(value) == values.len) {
        for (values, 0..) |vt, i| {
            if (extractBinder(self, vt, types_.productFieldType(value, i), tp_name, from)) |ety| return ety;
        }
    }
    return extractBinder(self, chan, err, tp_name, from);
}

/// Mangle a TypeId into its mono-key fragment. Thin delegation to the
/// canonical owner (`GenericResolver`, `generics.zig`); kept on `Lowering`
/// because ~30 cross-cutting callers (impl-map keys, conversion keys, shape
/// keys) reach it here, well beyond generic monomorphization.
pub fn mangleTypeName(self: *Lowering, ty: TypeId) []const u8 {
    return self.genericResolver().mangleTypeName(ty);
}

/// Resolve type category names (like "int", "struct", "float") to matching TypeId tag values.
/// Returns a list of TypeId index values that match the category.
pub fn resolveTypeCategoryTags(self: *Lowering, name: []const u8) []const u64 {
    var tags = std.ArrayList(u64).empty;

    if (std.meta.stringToEnum(types.TypeCategory, name)) |category| {
        for (0..self.module.types.infos.items.len) |idx| {
            if (self.module.types.inCategory(TypeId.fromIndex(@intCast(idx)), category))
                tags.append(self.alloc, @intCast(idx)) catch {};
        }
    }
    if (std.mem.eql(u8, name, "float")) {
        tags.append(self.alloc, TypeId.f32.index()) catch {};
        tags.append(self.alloc, TypeId.f64.index()) catch {};
        return tags.items;
    }
    // Interface-kind membership: the directly-reified interface types.
    if (std.mem.eql(u8, name, "interface")) {
        for (self.module.types.infos.items, 0..) |_, idx| {
            const tid = TypeId.fromIndex(@intCast(idx));
            if (self.isErasedProtocolType(tid)) tags.append(self.alloc, @intCast(idx)) catch {};
        }
        return tags.items;
    }
    if (std.mem.eql(u8, name, "bool")) {
        tags.append(self.alloc, TypeId.bool.index()) catch {};
        return tags.items;
    }
    if (std.mem.eql(u8, name, "string")) {
        tags.append(self.alloc, TypeId.string.index()) catch {};
        return tags.items;
    }
    if (std.mem.eql(u8, name, "void")) {
        tags.append(self.alloc, TypeId.void.index()) catch {};
        return tags.items;
    }
    if (std.mem.eql(u8, name, "type") or std.mem.eql(u8, name, "Type")) {
        // A Type value's runtime tag is `.type_value`, so `case type:` matches
        // an Any holding a Type.
        tags.append(self.alloc, TypeId.type_value.index()) catch {};
        return tags.items;
    }

    // Specific type name (e.g., Point, Color) — look up in type registry
    if (tags.items.len == 0) {
        const name_id = self.module.types.internString(name);
        if (self.module.types.findByName(name_id)) |tid| {
            tags.append(self.alloc, tid.index()) catch {};
        }
    }

    return tags.items;
}

/// The type a match arm's payload capture (`case .v: |x|`) binds, from the
/// subject's type: a payload enum arm captures its variant's payload, an
/// error-set arm captures the payload its member declares, an optional arm
/// captures the unwrapped child (mirrors `lowerMatch`'s capture lowering).
/// Null when the subject/pattern supplies no typed payload — the arm-level
/// binding guard diagnoses those at lowering.
pub fn matchCaptureType(self: *Lowering, subject_ty: TypeId, pattern: ?*const Node) ?TypeId {
    // The else member's capture is the subject word in the backing integer.
    if (pattern) |p| {
        const leaf: ?[]const u8 = switch (p.data) {
            .enum_literal => |el| el.name,
            .field_access => |fa| fa.field,
            else => null,
        };
        if (leaf) |l| if (self.isElseMember(subject_ty, l)) return self.enumBackingType(subject_ty);
    }
    if (subject_ty.isBuiltin()) return null;
    if (pattern) |pat| {
        if (pat.data == .field_access) return switch (lower_error.qualifyMatchArm(self, subject_ty, pat)) {
            .ok => |ok| if (ok.payload == .void) null else ok.payload,
            else => null,
        };
    }
    switch (self.module.types.get(subject_ty)) {
        .optional => |o| return o.child,
        .@"enum" => |tu| {
            const pat_name = lower_error.shorthandArmName(pattern) orelse return null;
            for (tu.variants) |f| {
                if (std.mem.eql(u8, self.module.types.strings.get(f.name), pat_name)) return f.payload;
            }
            return null;
        },
        .@"error" => {
            const member = lower_error.errorArmMember(self, subject_ty, pattern) orelse return null;
            const payload = self.module.types.memberPayload(member);
            return if (payload == .void) null else payload;
        },
        else => return null,
    }
}

/// The type a match's arm captures read their payloads from: the subject's,
/// a pointer to a payload enum read as the enum (`lowerMatch` auto-derefs
/// it).
pub fn matchSubjectType(self: *Lowering, me: *const ast.MatchExpr) TypeId {
    const subject_ty = self.narrowedType(me.subject, self.inferExprType(me.subject));
    if (!subject_ty.isBuiltin()) {
        const sinfo = self.module.types.get(subject_ty);
        if (sinfo == .pointer and !sinfo.pointer.pointee.isBuiltin()) {
            const pinfo = self.module.types.get(sinfo.pointer.pointee);
            if (pinfo == .@"enum") return sinfo.pointer.pointee;
        }
    }
    return subject_ty;
}

/// The declaration whose return writes the binder `name` that the bindings in
/// force leave unbound: an alternative the return's bound did not select.
fn unselectedReturnBinder(self: *Lowering, name: []const u8) ?*const ast.FnDecl {
    const fd = self.return_binder_decl orelse return null;
    if (!lower_decl.returnWritesBinder(fd, name)) return null;
    return fd;
}

fn selectedArmType(self: *Lowering, body: *const Node) TypeId {
    if (body.data == .block) {
        const stmts = body.data.block.stmts;
        return if (stmts.len > 0) lower_returns.tailType(self, stmts) else .void;
    }
    return self.inferExprType(body);
}

pub fn inferMatchResultType(self: *Lowering, me: *const ast.MatchExpr) TypeId {
    // A match that selects its arm at lower time is typed by that arm alone.
    if (self.isStaticMatch(me)) if (self.selectInlineMatch(me)) |sel| switch (sel) {
        .body => |arm_body| return selectedArmType(self, arm_body),
        .bound => |arm| {
            const bindings = arm.enter(self);
            defer bindings.leave();
            return selectedArmType(self, arm.body);
        },
        .none_matched, .refused => return .void,
    };
    const subject_ty = matchSubjectType(self, me);
    // Unify the result type across ALL value-producing arms.
    // `null` arms contribute optionality (?T), diverging (`noreturn`) and
    // non-inferable (`.unresolved`) arms don't decide, and the remaining arm
    // types fold through `unifyMatchArmTypes` — the same implicit-coercion
    // lattice the if/else-expression merge feeds `coerceToType`, but joined
    // SYMMETRICALLY so arm order never picks the type (int ⊔ float = the
    // float in BOTH orders, so an f64 payload-capture arm and an int-literal
    // arm join to f64). A pair with no safe coercion in either
    // direction is a true mismatch: diagnose at the offending arm rather than
    // let it reach the backend as a mixed-type phi (LLVM verifier failure, no
    // diagnostic).
    var has_null = false;
    var saw_unresolved = false;
    var saw_noreturn = false;
    var result: ?TypeId = null;
    var typed_node: ?*const Node = null;
    var untyped: ?program_index_mod.Untyped = null;
    var untyped_node: ?*const Node = null;
    for (me.arms) |arm| {
        // A DIVERGING arm (`return`/`raise`/`break`/`continue`, or a `noreturn`
        // expression) never reaches the merge, so it must NOT decide the result
        // type (match analog): letting a diverging FIRST arm decide
        // makes `last_node` a void inner block and returns `.void` early,
        // collapsing a real value-`match` (`z := match e { case .A: { return
        // -9; } case .B: { 20 } }`) to a void statement that `alloca void`s.
        // Skip it — the
        // match is `noreturn` only if EVERY arm diverges (handled after the
        // loop). `armStaticallyDiverges` peels the match-arm block wrapper.
        if (self.armStaticallyDiverges(arm.body)) {
            saw_noreturn = true;
            continue;
        }
        const last_node = if (arm.body.data == .block) blk: {
            if (arm.body.data.block.stmts.len > 0) {
                break :blk arm.body.data.block.stmts[arm.body.data.block.stmts.len - 1];
            }
            break :blk arm.body;
        } else arm.body;

        if (self.armContributesNull(arm.body)) {
            has_null = true;
            continue;
        }

        // Type the arm body with its payload capture in scope — bound by TYPE
        // only (`Ref.none`; nothing is lowered here). Without it, an arm whose
        // value depends on the capture types `.unresolved`.
        var cap_scope: ?Scope = null;
        defer if (cap_scope) |*cs| cs.deinit();
        const saved_scope = self.scope;
        defer self.scope = saved_scope;
        if (arm.capture) |cap| {
            if (matchCaptureType(self, subject_ty, arm.pattern)) |cap_ty| {
                cap_scope = Scope.init(self.alloc, self.scope, &self.next_binding_id);
                cap_scope.?.put(cap, .{ .ref = Ref.none, .ty = cap_ty, .is_alloca = false });
                self.scope = &cap_scope.?;
            }
        }

        // An arm whose type isn't inferable from the AST alone (e.g. a bare
        // enum literal) doesn't decide — keep looking; the caller falls back
        // to the contextual target type if none of the arms resolve.
        const arm_ty = if (arm.body.data == .block and arm.body.data.block.stmts.len > 0)
            lower_returns.tailType(self, arm.body.data.block.stmts)
        else
            self.inferExprType(last_node);
        // A diverging arm (`noreturn` — `return` / `raise` / `break` /
        // `continue`) doesn't produce a value, so it doesn't decide the
        // result type; keep looking. The match is `noreturn` only if EVERY
        // arm diverges (handled after the loop).
        if (arm_ty == .noreturn) {
            saw_noreturn = true;
            continue;
        }
        if (arm_ty == .unresolved) {
            saw_unresolved = true;
            continue;
        }
        if (arm_ty == .void) {
            // A `.void` FIRST decisive arm means "no value" — the match is a
            // statement; later arms' discarded tails don't re-open it.
            if (result == null and untyped == null) return .void;
            // A later void-tail arm doesn't join: in a value match `lowerMatch`
            // substitutes a zero/undef of the result type for a valueless arm.
            continue;
        }
        if (untypedValue(self, arm.body)) |kind| {
            untyped = if (kind == .float) kind else untyped orelse kind;
            untyped_node = untyped_node orelse last_node;
            continue;
        }
        if (result == null) {
            result = arm_ty;
            typed_node = last_node;
            continue;
        }
        if (unifyValueArmTypes(self, result.?, arm_ty)) |joined| {
            result = joined;
        } else if (self.diagnostics) |diags| {
            diags.addFmt(.err, last_node.span, "match arms have incompatible types: '{s}' vs '{s}'", .{
                self.formatTypeName(result.?),
                self.formatTypeName(arm_ty),
            });
        }
    }
    if (untyped) |kind| {
        if (meetUntypedArms(self, result, kind)) |met| {
            result = met;
        } else if (self.diagnostics) |diags| {
            const typed_first = typed_node.?.span.start < untyped_node.?.span.start;
            const first = if (typed_first) result.? else untypedDefault(kind);
            const second = if (typed_first) untypedDefault(kind) else result.?;
            diags.addFmt(.err, (if (typed_first) untyped_node else typed_node).?.span, "match arms have incompatible types: '{s}' vs '{s}'", .{
                self.formatTypeName(first),
                self.formatTypeName(second),
            });
        }
    }
    if (result) |r| {
        if (has_null) return self.module.types.optionalOf(r);
        return r;
    }
    if (saw_unresolved) return .unresolved;
    if (saw_noreturn) return .noreturn; // all arms diverge
    return .void;
}

/// Join two match-arm result types over the implicit-coercion lattice.
/// Numerics join SYMMETRICALLY — a float beats an int, a wider
/// width beats a narrower one — so arm order never decides the type. This
/// deliberately diverges from the if/else-expression merge (first-branch-wins,
/// which silently truncates `i64` into an `i32`-typed first branch) to
/// keep an f64 payload-capture arm and an int-literal arm yielding f64 in
/// BOTH orders. Every non-numeric pair mirrors
/// if/else exactly: the earlier type wins when the later arm's value reaches
/// it, else the join flips to the later type when only that direction does.
/// Null = no safe direction either way: a true mismatch the caller diagnoses.
pub fn unifyValueArmTypes(self: *Lowering, a: TypeId, b: TypeId) ?TypeId {
    if (a == b) return a;
    const a_float = Lowering.isFloat(a);
    const b_float = Lowering.isFloat(b);
    const a_num = a_float or self.isIntEx(a);
    const b_num = b_float or self.isIntEx(b);
    if (a_num and b_num) {
        if (a_float != b_float) return if (a_float) a else b;
        return if (self.typeBitsEx(b) > self.typeBitsEx(a)) b else a;
    }
    if (self.conversionAvailable(b, a, .implicit)) return a;
    if (self.conversionAvailable(a, b, .implicit)) return b;
    return null;
}

/// The type value arms `a` and `b`, inferred as `a_ty` and `b_ty`, meet at.
pub fn meetValueArms(self: *Lowering, a: *const Node, a_ty: TypeId, b: *const Node, b_ty: TypeId) ?TypeId {
    const a_kind = untypedValue(self, a);
    const b_kind = untypedValue(self, b);
    if (a_kind != null and b_kind == null) return meetUntypedArms(self, b_ty, a_kind.?);
    if (b_kind != null and a_kind == null) return meetUntypedArms(self, a_ty, b_kind.?);
    return unifyValueArmTypes(self, a_ty, b_ty);
}

/// The numeric untyped constant `node` yields, a block through its tail with
/// the block's names in scope.
fn untypedValue(self: *Lowering, node: *const Node) ?program_index_mod.Untyped {
    if (node.data == .block) {
        const b = node.data.block;
        if (!b.produces_value or b.stmts.len == 0) return null;
        var locals = lower_returns.Locals.openBlock(self, b.stmts);
        defer locals.close();
        for (b.stmts[0 .. b.stmts.len - 1]) |s| locals.bind(s);
        return untypedValue(self, b.stmts[b.stmts.len - 1]);
    }
    const kind = program_index_mod.untypedConst(node, self) orelse return null;
    return if (kind == .string) null else kind;
}

/// Untyped numeric arms of `kind` beside typed arms meeting at `typed` take
/// `typed` where an untyped operand takes its typed peer's type (an integer a
/// numeric type, a float a float type, through `?`); otherwise their default
/// type joins it.
fn meetUntypedArms(self: *Lowering, typed: ?TypeId, kind: program_index_mod.Untyped) ?TypeId {
    const peer = typed orelse return untypedDefault(kind);
    if (self.floatContext(peer) != null or (kind == .integer and self.integerContext(peer) != null)) return peer;
    return unifyValueArmTypes(self, peer, untypedDefault(kind));
}

fn untypedDefault(kind: program_index_mod.Untyped) TypeId {
    return if (kind == .float) .f64 else .i64;
}

/// Is `name` a runtime type-CATEGORY keyword denoting a tag SET (many
/// types), for the `any`-subject type switch? Single-type names that the
/// category match also accepts (`string` / `bool` / `void`) are NOT listed:
/// the type switch routes those through the concrete-type path so their
/// arms can bind a capture (`case string: |s|`), which a set never can.
/// `type`/`Type` stay set-style (a Type-holding `any` is dispatch-only).
pub fn isRuntimeCategoryName(name: []const u8) bool {
    const cats = [_][]const u8{
        "int",      "signed", "unsigned", "float", "struct",  "interface",
        "enum",     "union",  "slice",    "array", "pointer", "vector",
        "optional", "error",  "closure",  "type",  "Type",
    };
    for (cats) |c| if (std.mem.eql(u8, name, c)) return true;
    return false;
}

/// Check if a match expression is a type-category match (patterns are type/category names).
pub fn isTypeCategoryMatch(me: *const ast.MatchExpr) bool {
    for (me.arms) |arm| {
        if (arm.pattern) |pat| {
            const name = switch (pat.data) {
                .identifier => |id| id.name,
                .type_expr => |te| te.name,
                // An instantiation spelling (`case Buffer(f32):`) names a
                // type by construction — no category/capitalization probe.
                .parameterized_type_expr => return true,
                else => continue,
            };
            const categories = [_][]const u8{
                "int",   "signed",  "unsigned", "float",     "bool",     "string", "void",
                "type",  "Type",    "struct",   "interface", "enum",     "union",  "slice",
                "array", "pointer", "vector",   "closure",   "optional", "error",
            };
            for (categories) |cat| {
                if (std.mem.eql(u8, name, cat)) return true;
            }
            // Also match specific struct/enum type names (e.g., case Point:)
            if (name.len > 0 and name[0] >= 'A' and name[0] <= 'Z') return true;
        }
    }
    return false;
}

/// Check if a param is a type param declaration ($T: Type).
/// A type param declaration has param.name == one of the type_params names.
pub fn isTypeParamDecl(param: *const ast.Param, type_params: []const ast.StructTypeParam) bool {
    for (type_params) |tp| {
        if (std.mem.eql(u8, param.name, tp.name)) return true;
    }
    return false;
}

/// Check if a function has comptime (non-Type) value parameters.
pub fn hasComptimeParams(fd: *const ast.FnDecl) bool {
    for (fd.params) |p| {
        if (p.is_comptime) return true;
    }
    return false;
}

/// A plain free function: no type params (not generic) and an ordinary sx
/// body (not `@extern` / intrinsic / `#compiler`). Only these get
/// an out-of-line identity-addressable slot — the bare-call disambiguation
/// and the shadow-author lowering pass leave every other shape
/// to the existing name-keyed dispatch.
pub fn isPlainFreeFn(fd: *const ast.FnDecl) bool {
    if (fd.type_params.len > 0) return false;
    // An `@extern` import is an external C symbol with no sx-lowerable body —
    // name-keyed first-wins dispatch like a `@extern` body, never a plain free
    // fn. `@export` DEFINES a real body, so it stays plain-free.
    if (fd.extern_export == .extern_) return false;
    return switch (fd.body.data) {
        .intrinsic_expr => false,
        else => true,
    };
}

/// Resolve a generic value-param argument (`$K: u32`) to its compile-time
/// integer AND verify it fits the param's declared integer type. The folded
/// value is bound and mangled into the instantiation name, so a module/generic
/// const arg (`Vec(N, f32)`), a const expression (`Make(M + 1, i64)`), an
/// integral float (`Box(4.0)` → 4), and a literal (`Vec(3, f32)`) all bind the
/// same value a literal would. An out-of-range arg (`Box(5_000_000_000)` for a
/// `u32` param) or a non-const arg emits a clean diagnostic and returns null;
/// the caller bails rather than binding a truncated / fabricated value under a
/// wrong mangled name.
///
/// `type_name` is the param's declared constraint type (`"u32"`, null if
/// unknown). A `u32` count routes through the shared
/// `program_index.foldDimU32` — the SAME fold-and-narrow gate an array dim /
/// `@Vector` lane uses — so the documented "single u32 gate for value-param
/// counts" holds; any other integer type range-checks against
/// `program_index.intTypeRange`; an unrecognised type folds without bounding.
pub fn resolveValueParamArg(self: *Lowering, arg_node: *const Node, param_name: []const u8, type_name: ?[]const u8) ?i64 {
    // Resolve an ALIASED integer constraint (`$K: Count` where `Count :: u32`,
    // `$K: Small` where `Small :: i8`) to its underlying builtin so the range
    // gate below treats it exactly like `$K: u32` / `$K: i8`; an alias that
    // slipped past `intTypeRange` would let `Box(5_000_000_000)` with
    // `$K: Count` bind a truncated value. A non-integer / unrecognised
    // constraint yields null → no range bound (fold only).
    const tn_canon: ?[]const u8 = if (type_name) |tn| self.canonicalIntConstraintName(tn) else null;
    if (tn_canon) |tn| {
        if (std.mem.eql(u8, tn, "u32")) {
            switch (program_index_mod.foldDimU32(arg_node, self, 0)) {
                .ok => |n| return n,
                .not_const, .non_integral_float => {
                    self.diagValueParamNotConst(arg_node, param_name);
                    return null;
                },
                .below_min => |v| {
                    self.diagValueParamRange(arg_node, param_name, tn, v);
                    return null;
                },
                .too_large => |v| {
                    self.diagValueParamRange(arg_node, param_name, tn, v);
                    return null;
                },
            }
        }
    }
    // Non-`u32` integer constraint: fold through the SAME unified count fold
    // so an integral float arg (`Box(4.0)`, `Make(F + 1.5, ...)`) binds the
    // integer it equals, exactly as the `u32` gate above does; a non-integral
    // float / non-const arg is not a valid count.
    const v = switch (program_index_mod.foldCount(arg_node, self)) {
        .int => |iv| iv,
        .non_integral, .not_const => {
            self.diagValueParamNotConst(arg_node, param_name);
            return null;
        },
    };
    if (tn_canon) |tn| {
        if (program_index_mod.intTypeRange(tn)) |r| {
            if (v < r.min or v > r.max) {
                self.diagValueParamRange(arg_node, param_name, tn, v);
                return null;
            }
        }
    }
    return std.math.cast(i64, v) orelse {
        if (self.diagnostics) |d|
            d.addFmt(.err, arg_node.span, "value {} does not fit in parameter {s}: a generic value parameter holds an i64", .{ v, param_name });
        return null;
    };
}

/// Resolve a generic value-param constraint type NAME to its canonical builtin
/// integer type name, chasing a type alias (`Count :: u32` → "u32",
/// `Small :: i8` → "i8") so an ALIASED integer constraint range-checks exactly
/// like the builtin it names. Returns the name unchanged when it is already a
/// builtin integer; null when it isn't an integer type (directly or via alias)
/// — the caller then folds without a range bound rather than guessing. The
/// alias map + type table are the same single sources every other resolver
/// reads, so this can't diverge from how the alias is laid out elsewhere.
pub fn canonicalIntConstraintName(self: *Lowering, name: []const u8) ?[]const u8 {
    if (program_index_mod.intTypeRange(name) != null) return name;
    if (self.program_index.lookup(.type_alias, name)) |tid| {
        const canon = self.module.types.typeName(tid);
        if (program_index_mod.intTypeRange(canon) != null) return canon;
    }
    return null;
}

/// The type a value parameter declared `$N: type_name` reads as: the integer
/// type the constraint names, through an alias, and `i64`, the type its
/// argument folds at, for a constraint that names none.
fn valueParamType(self: *Lowering, type_name: ?[]const u8) TypeId {
    const name = self.canonicalIntConstraintName(type_name orelse return .i64) orelse return .i64;
    return type_bridge.resolveTypePrimitive(name) orelse .i64;
}

pub fn diagValueParamNotConst(self: *Lowering, arg_node: *const Node, param_name: []const u8) void {
    if (self.diagnostics) |d|
        d.addFmt(.err, arg_node.span, "generic value parameter '{s}' must be a compile-time integer constant", .{param_name});
}

pub fn diagValueParamRange(self: *Lowering, arg_node: *const Node, param_name: []const u8, type_name: []const u8, value: i128) void {
    if (self.diagnostics) |d|
        d.addFmt(.err, arg_node.span, "value {} does not fit in {s} parameter {s}", .{ value, type_name, param_name });
}

/// The poison-vs-proceed projection of `headTypeGate` for an UNQUALIFIED
/// parameterized type HEAD that names a generic STRUCT, a parameterized
/// PROTOCOL, or a type-returning function used as a head (`Box(i64)`,
/// `VL(i64)`) — and the alias-registration / type-match sites that likewise
/// only need "poison or proceed". Returns TRUE (the gate's loud diagnostic is
/// already emitted) when the head is `.not_visible` (a 2-flat-hop leak) or
/// `.ambiguous` (≥2 direct flat same-name authors — consistent with the leaf /
/// 0755); FALSE when it resolves or falls open. See `headTypeGate` for the full
/// non-transitive visibility + ambiguity model and the fall-open conditions.
pub fn headTypeLeak(self: *Lowering, name: []const u8, span: ?ast.Span) bool {
    // A head site INSTANTIATES (template / type-fn) rather than substituting a
    // nominal TypeId, so it consumes only the poison-vs-proceed bit of the
    // full author outcome: `.ambiguous` / `.not_visible` (loud diagnostic
    // already emitted by `headTypeGate`) poison; `.resolved` / `.proceed`
    // proceed to instantiation. The head names a declared author, never a
    // builtin.
    return switch (self.headTypeGate(name, true, span)) {
        .ambiguous, .not_visible, .not_a_type => true,
        .proceed, .resolved => false,
    };
}

/// Control-flow outcome of the generic-struct LAYOUT-head selector. Carries no
/// diagnostic for the caller to emit — `selectGenericStructHead` emits inline.
const HeadTemplate = union(enum) {
    template: StructTemplate, // visible bare author OR qualified author → instantiate
    poisoned, // gate already diagnosed → caller returns .unresolved or a recovery value
    not_generic, // name is not a generic struct head → caller's non-struct path
};

/// THE single selector every generic-struct LAYOUT-head site funnels through —
/// no head site reads `struct_template_map` for selection directly. Decides the
/// authoring template for a head named `name`, optionally carrying the COMPLETE
/// qualified spelling (`ns.Box` / `facade.engine_alias.Box`). Emits visibility,
/// ambiguity, and missing-member diagnostics INLINE at `span`,
/// at the same program point and ordering the sites used before (0767/0769/0775),
/// and returns a control-flow-only outcome:
///   - qualified, every namespace edge is proved and the exact terminal author
///     is a generic struct → rebuild that author's template.
///   - qualified, a namespace edge/member is missing → diagnose and poison,
///     `.poisoned` (never the bare global map).
///   - qualified, namespace authors `name` but NOT as a generic struct (a
///     type-fn / named type) → `.not_generic` (caller's non-struct path).
///   - qualified but not a namespace path → `.not_generic`; NEVER use a global
///     template merely because a nested qualifier could not be represented.
///   - bare, ≥2 visible authors / 2-flat-hop only → `headTypeLeak` diagnosed →
///     `.poisoned`.
///   - bare, single visible author → that author (own / 1-hop flat), source-keyed.
///   - bare, visible author IS the canonical map author → the global template
///     (byte-identical single-author path).
///   - not in `struct_template_map` at all → `.not_generic`.
pub fn selectGenericStructHead(self: *Lowering, name: []const u8, qualified_path: ?[]const u8, is_qualified: bool, span: ?ast.Span) HeadTemplate {
    if (is_qualified) {
        const path = qualified_path orelse return .not_generic;
        switch (self.qualifiedMemberVerdict(path)) {
            .selected => |sel| {
                const sd: *const ast.StructDecl = switch (sel.author.raw) {
                    .struct_decl => |decl| decl,
                    .const_decl => |cd| if (cd.value.data == .struct_decl) &cd.value.data.struct_decl else return .not_generic,
                    else => return .not_generic,
                };
                if (!std.mem.eql(u8, sd.name, name) or sd.type_params.len == 0) return .not_generic;
                const tmpl = self.buildGenericStructTemplate(sd, sel.author.source) orelse return .poisoned;
                return .{ .template = tmpl };
            },
            .missing => |m| {
                if (self.namespaceMissWaits(m)) return .poisoned;
                if (self.diagnostics) |d|
                    d.addFmt(.err, span, "namespace '{s}' has no member '{s}'", .{ m.namespace, m.member });
                return .poisoned;
            },
            .ambiguous => |alias| {
                if (self.diagnostics) |d|
                    alias.diagnose(d, span);
                return .poisoned;
            },
            .not_qualified => return .not_generic,
        }
    }
    // Const-alias head (`BoxAlias :: Box;` / `Box :: r.Box;`):
    // follow the alias decl hop-by-hop to its authoring template, each hop
    // resolved from that alias author's own source. Checked BEFORE the map:
    // the alias may share its name with a same-name template that is NOT
    // visible from here (a facade's `Box :: r.Box;` re-export of rich's
    // `Box`), and the map branch would poison on that invisible author.
    // Only fires when the single visible author (own-wins / single-flat)
    // IS an alias-shaped const decl, so real template heads are untouched.
    if (self.current_source_file) |from| {
        if (self.aliasedStructTemplate(name, from)) |t| return .{ .template = t };
    }
    if (self.program_index.lookupPtr(.struct_template, name)) |tmpl| {
        if (self.headTypeLeak(name, span)) return .poisoned;
        if (self.bareVisibleStructTemplate(name)) |vt| return .{ .template = vt };
        return .{ .template = tmpl.* };
    }
    if (self.unregisteredGenericStructTemplate(name)) |vt| {
        if (self.headTypeLeak(name, span)) return .poisoned;
        return .{ .template = vt };
    }
    return .not_generic;
}

/// Node-shaped wrapper for every call-syntax generic head. It reconstructs the
/// complete dotted path once, keeping nested namespace provenance intact.
pub fn selectGenericStructCallee(self: *Lowering, callee: *const Node, span: ?ast.Span) HeadTemplate {
    const hn = headNameOfCallee(callee) orelse return .not_generic;
    if (!hn.is_qualified) return self.selectGenericStructHead(hn.name, null, false, span);
    const path = self.qualifiedTypeName(callee) orelse return .not_generic;
    defer self.alloc.free(path);
    return self.selectGenericStructHead(hn.name, path, true, span);
}

/// Decompose a head callee NODE (`.identifier Box` or `.field_access ns.Box`)
/// into the `(name, alias, is_qualified)` triple `selectGenericStructHead`
/// consumes. `alias` is the namespace identifier only for a `.field_access`
/// whose object is a plain identifier; a nested / non-identifier object is
/// qualified-but-unaliased.
const HeadName = struct { name: []const u8, alias: ?[]const u8, is_qualified: bool };
pub fn headNameOfCallee(callee: *const Node) ?HeadName {
    return switch (callee.data) {
        .identifier => |id| .{ .name = id.name, .alias = null, .is_qualified = false },
        .field_access => |fa| .{
            .name = fa.field,
            .alias = if (fa.object.data == .identifier) fa.object.data.identifier.name else null,
            .is_qualified = true,
        },
        else => null,
    };
}

/// The complete source-aware author outcome of an UNQUALIFIED bare TYPE head —
/// the unified non-transitive visibility + ambiguity gate every bare-type-
/// reference site OUTSIDE the nominal leaf routes through:
/// reflection / type-arg slots, typed array/vector-literal heads, parameterized
/// generic / protocol / type-fn heads, type-as-value, and type-category match
/// arms. Mirrors `selectNominalLeaf`'s author model so a 2-flat-hop type is
/// `.not_visible`, ≥2 direct flat same-name authors are `.ambiguous` (the LOUD
/// diagnostic, consistent with the leaf / 0755 — never a silent global
/// `findByName` / `struct_template_map` first-/last-wins pick), and a single
/// direct flat author resolves to ITS source-keyed TypeId. Falls open
/// (`.proceed`) when import facts are unwired, the source context is absent,
/// `name` is a type parameter of the
/// generic body being lowered, the querying source is the OWN
/// author, a single flat author is not registered yet (a forward / extern /
/// generic template — the caller instantiates it), or `name` is a block-local
/// of this source / no type author at all. Library-internal heads stay visible
/// because every instantiation kind is source-pinned to the template's defining
/// module: the query originates THERE, where the head is a direct
/// flat import. A namespaced `ns.Box(..)` head is an explicit qualified reach
/// and is exempt (the caller skips this gate).
const HeadTypeGate = union(enum) {
    proceed,
    resolved: TypeId,
    ambiguous,
    not_visible,
    /// The querying source's own author of `name` is not a type and hides a
    /// type of that name authored in another module.
    not_a_type,
};
pub fn headTypeGate(self: *Lowering, name: []const u8, raw: bool, span: ?ast.Span) HeadTypeGate {
    const gate = self.selectHeadType(name, raw);
    if (gate == .not_visible and self.bareNameMissWaits(name)) return gate;
    if (self.diagnostics) |d| switch (gate) {
        .ambiguous => d.addFmt(.err, span, "type '{s}' is ambiguous: it is declared in multiple flat-imported modules; qualify the reference or remove the duplicate import", .{name}),
        .not_visible => d.addFmt(.err, span, "type '{s}' is not visible; @import the module that declares it", .{name}),
        .not_a_type => d.addFmt(.err, span, "'{s}' names this module's own declaration, which is not a type", .{name}),
        .proceed, .resolved => {},
    };
    return gate;
}

/// `headTypeGate`'s outcome without its diagnostics, for a position that
/// reads the name as a type only when it denotes one. A bare builtin name is
/// the builtin. `raw` is the backtick escape, which names a declared author.
pub fn selectHeadType(self: *Lowering, name: []const u8, raw: bool) HeadTypeGate {
    if (!raw) if (type_bridge.resolveTypePrimitive(name)) |builtin| return .{ .resolved = builtin };
    if (self.type_bindings) |tb| {
        if (tb.contains(name)) return .proceed;
    }
    // A compiler-maintained `@` contract type has exactly one canonical
    // declaration, so it resolves program-wide and no author set gates it.
    if (contracts.isAtName(name) and contracts.find(name) != null) {
        const sid = self.module.types.internString(name);
        if (self.module.types.findByName(sid)) |tid| return .{ .resolved = tid };
    }
    const from = self.current_source_file orelse return .proceed;
    // A local type in view hides every module author of its name.
    if (self.localTypeInView(name)) |local| if (std.mem.eql(u8, local.source, from)) {
        if (self.module.types.type_decl_tids.get(local.decl)) |tid| return .{ .resolved = tid };
    };
    if (self.program_index.decl_table == null or self.program_index.flat_import_graph == null) return .proceed;

    var res_walk = self.resolver();
    const author_set = res_walk.collectVisibleAuthors(name, self.environmentForSource(from).?, .user_bare_flat);
    defer if (author_set.flat.len > 0) self.alloc.free(author_set.flat);

    // Own author wins outright (own-wins, 0754). Pending / unregistered → .proceed.
    if (author_set.own) |own| switch (own.raw) {
        .const_decl => {
            if (self.program_index.get(.type_alias, own.id)) |tid| return .{ .resolved = tid };
            if (!self.authorNamesNoType(own)) return .proceed;
        },
        else => if (isNamedTypeKind(own.raw)) {
            if (self.namedRefTid(own.raw, name)) |tid| return .{ .resolved = tid };
            return .proceed;
        },
    };

    // Flat type authors
    var flat_type_count: usize = 0;
    var found_tid: ?TypeId = null;
    var flat_tid_count: usize = 0;
    for (author_set.flat) |fa| {
        const is_type = switch (fa.raw) {
            .const_decl => self.program_index.get(.type_alias, fa.id) != null,
            else => isNamedTypeKind(fa.raw),
        };
        if (!is_type) continue;
        flat_type_count += 1;
        const fa_tid: ?TypeId = switch (fa.raw) {
            .const_decl => self.program_index.get(.type_alias, fa.id),
            else => self.namedRefTid(fa.raw, name),
        };
        if (fa_tid) |t| {
            flat_tid_count += 1;
            if (found_tid) |f| {
                if (t != f) return .ambiguous;
            } else found_tid = t;
        }
    }
    if (flat_type_count > 0) {
        // ≥2 authors but not all resolved to one TypeId → ambiguous
        if (flat_type_count >= 2 and !(flat_tid_count == flat_type_count and found_tid != null)) return .ambiguous;
        if (found_tid) |t| return .{ .resolved = t };
        return .proceed; // single author exists but TypeId not registered
    }

    if (self.localTypeInSource(from, name)) return .proceed;
    if (!self.nameAuthoredAsTypeAnywhere(name)) return .proceed;
    if (author_set.own != null) return .not_a_type;
    return .not_visible;
}

/// Single-hop non-transitive visibility + ambiguity gate for an UNQUALIFIED
/// type-returning FUNCTION head used as a type (`Make(N, T)` where
/// `Make :: ($K, $T) -> Type`). A type-fn is a `fn_decl`, so visibility is
/// decided from the ELIGIBLE FUNCTION authors directly reachable from the use
/// site (`flatFnAuthorVisible`) — NOT the module-scope NAME predicate
/// (`isNameVisible`), which a same-name NON-function (a value const, a named
/// type) would wrongly vouch for. Returns TRUE (loud diagnostic already
/// emitted) when the head is AMBIGUOUS (≥2 distinct direct flat same-name
/// type-fn authors, no own author — consistent with the parameterized struct /
/// protocol heads and the leaf, 0755/0767, never a silent `fn_ast_map`
/// first-/last-wins pick) or NOT-VISIBLE (its only directly-visible same-name
/// author is a non-function and the real type-fn author is ≥2 flat hops away).
/// A scope-local (mangled) type-fn or the querying source's OWN function author
/// wins outright (own-wins) and is exempt; falls open when unwired. Diagnostic
/// mirrors the type form (the head IS used as a type here).
pub fn headFnLeak(self: *Lowering, name: []const u8, span: ?ast.Span) bool {
    const from = self.current_source_file orelse return false;
    if (self.scope) |s| if (s.lookupFn(name) != null) return false;
    // Fall open when the import facts aren't wired (comptime callers,
    // directory imports without a main file): the author collector would
    // otherwise return an empty set and wrongly report a genuinely-visible
    // type-fn as not-visible. Mirrors `headTypeGate`'s guard.
    if (self.program_index.decl_table == null or self.program_index.flat_import_graph == null) return false;
    // ≥2 distinct direct flat type-fn authors with no own author — a genuine
    // collision the source cannot disambiguate. Diagnose loudly BEFORE the
    // visibility short-circuit, which would otherwise let the single
    // `fn_ast_map[name]` author silently win.
    if (self.flatFnAuthorAmbiguous(name, from)) {
        if (self.diagnostics) |d|
            d.addFmt(.err, span, "type '{s}' is ambiguous: it is declared in multiple flat-imported modules; qualify the reference or remove the duplicate import", .{name});
        return true;
    }
    // KIND-AWARE: visible iff a directly-reachable (own or 1-hop flat) author
    // is itself a TYPE-FUNCTION. A same-name 1-hop non-function OR an
    // ordinary non-type function does NOT vouch for a type-fn head
    // whose real author is 2 flat hops away.
    if (self.flatFnAuthorVisible(name, from)) return false;
    if (self.diagnostics) |d|
        d.addFmt(.err, span, "type '{s}' is not visible; @import the module that declares it", .{name});
    return true;
}

/// The TYPE-FUNCTION an author denotes: its own declaration, or the terminal
/// declaration of its `alias :: target` chain (`Make2 :: Make`). Null when the
/// author heads no type function. Alias chains resolve from each hop author's
/// own source, so an alias is exactly as good an author as the function it
/// names — a visibility boolean over the alias decl alone would report a
/// perfectly visible `Make2(i64)` as unreachable.
fn typeFnOfAuthor(self: *Lowering, author: resolver_mod.RawAuthor) ?*const ast.FnDecl {
    const sel = self.callableAuthorFn(author) orelse return null;
    return if (sel.decl.type_params.len > 0) sel.decl else null;
}

/// TRUE iff bare `name` has ≥2 DISTINCT direct flat-import authors that are
/// TYPE-FUNCTIONS (a `fn_decl` with ≥1 `$`-param, or an alias naming one — an
/// ordinary same-name function does not count) and the querying source authors
/// NONE itself. The querying source's OWN
/// author wins outright (own-wins), so an own author short-circuits to "not
/// ambiguous" — the existing single-author path instantiates it. Diamond
/// imports of the SAME author collapse in `collectVisibleAuthors`'s
/// author-identity de-dup, so two edges onto one type-fn are NOT ambiguous. The
/// type-fn ambiguity analogue of `flatTypeAuthorCount`'s `.ambiguous` for named
/// type / template heads.
pub fn flatFnAuthorAmbiguous(self: *Lowering, name: []const u8, from: []const u8) bool {
    var res = self.resolver();
    const set = res.collectVisibleAuthors(name, self.environmentForSource(from).?, .user_bare_flat);
    defer if (set.flat.len > 0) self.alloc.free(set.flat);
    if (set.own != null) return false; // own-wins
    var fn_authors: usize = 0;
    for (set.flat) |fa| {
        if (typeFnOfAuthor(self, fa) != null) fn_authors += 1;
    }
    return fn_authors >= 2;
}

/// TRUE iff bare `name` has at least one DIRECTLY-visible author — the
/// querying source's OWN author or a 1-hop flat-import author — that is a
/// TYPE-FUNCTION (a `fn_decl` with ≥1 `$`-param, or an alias naming one). The
/// KIND-AWARE analogue of `isNameVisible` for a type-fn head: a same-name 1-hop
/// NON-function (a value const `Make :: 123`, a named type) does NOT vouch,
/// and — crucially — neither does a same-name 1-hop ORDINARY
/// function (`Make :: () -> i32`, zero `$`-params), which cannot be the type
/// head being instantiated. So a type-fn whose only directly-
/// visible same-name author is a non-fn OR a non-type-fn — its real author 2
/// flat hops away — is correctly invisible. Mirrors `flatFnAuthorAmbiguous`'s
/// type-fn-only author view.
pub fn flatFnAuthorVisible(self: *Lowering, name: []const u8, from: []const u8) bool {
    var res = self.resolver();
    const set = res.collectVisibleAuthors(name, self.environmentForSource(from).?, .user_bare_flat);
    defer if (set.flat.len > 0) self.alloc.free(set.flat);
    if (set.own) |own| {
        if (typeFnOfAuthor(self, own) != null) return true;
    }
    for (set.flat) |fa| {
        if (typeFnOfAuthor(self, fa) != null) return true;
    }
    return false;
}

/// The TYPE-FUNCTION declaration a bare head `name` names, selected from the
/// querying source's OWN visibility domain: a scope-local (mangled) function
/// first, then the visible author — own wins, else its single flat-import
/// author — with `alias :: target` chains followed to their exact terminal.
/// This is what a bare `Make(i64)` instantiates: proving a visible author and
/// then instantiating the name-keyed winner would run another module's body.
/// The declaration map answers only where there is no author picture to select
/// from (a comptime host, unwired import facts) or where no visible author
/// heads a type function — and that second case never instantiates: it is
/// exactly what `headFnLeak` rejects before instantiation, as it does the
/// ≥2-visible-author case (where the first author is returned).
pub fn visibleTypeFnHead(self: *Lowering, name: []const u8) ?*const ast.FnDecl {
    const mapped: ?*const ast.FnDecl = blk: {
        const resolved = if (self.scope) |scope| (scope.lookupFn(name) orelse name) else name;
        const fd = self.program_index.lookup(.function, resolved) orelse break :blk null;
        break :blk if (fd.type_params.len > 0) fd else null;
    };
    if (self.scope) |scope| if (scope.lookupFn(name) != null) return mapped;
    const from = self.current_source_file orelse return mapped;
    if (self.program_index.decl_table == null or self.program_index.flat_import_graph == null) return mapped;

    var res = self.resolver();
    const set = res.collectVisibleAuthors(name, self.environmentForSource(from).?, .user_bare_flat);
    defer if (set.flat.len > 0) self.alloc.free(set.flat);
    if (set.own) |own| {
        if (typeFnOfAuthor(self, own)) |fd| return fd;
    }
    for (set.flat) |fa| {
        if (typeFnOfAuthor(self, fa)) |fd| return fd;
    }
    return mapped;
}

/// The variant `T` reflects into and the Type-valued member of its element
/// record: a struct's fields carry `.type`, an enum's variants `.payload`. Null
/// for a type whose reflected variant carries no `fields` list.
pub const ReflectedFields = struct { kind: []const u8, member: []const u8 };
pub fn reflectedFields(table: *const types.TypeTable, t: TypeId) ?ReflectedFields {
    return switch (table.get(t)) {
        .@"struct" => .{ .kind = "struct", .member = "type" },
        .@"enum" => .{ .kind = "enum", .member = "payload" },
        else => null,
    };
}

pub const ReflectedList = struct { owner: TypeId, element: ReflectedFields };

/// The type whose reflected members `@typeInfo(T).<kind>.fields` lists, paired
/// with the element record that lists them. Null after a diagnosed refusal: `T`
/// names no type, reflects into no member list, or reflects into a kind other
/// than the one spelled. Callers read null as already-reported, so an
/// `.unresolved` `T` that `resolveTypeArg` left silent is diagnosed here.
pub fn resolveTypeInfoFields(self: *Lowering, list: type_bridge.TypeInfoFields, span: ast.Span) ?ReflectedList {
    const before = if (self.diagnostics) |d| d.items.items.len else 0;
    const t = self.resolveTypeArg(list.type_arg);
    if (t == .unresolved) {
        if (self.diagnostics) |d| {
            if (d.items.items.len == before)
                d.addFmt(.err, list.type_arg.span, "reflected members are read off a type; this argument names none", .{});
        }
        return null;
    }
    const reflected = reflectedFields(&self.module.types, t) orelse {
        if (self.diagnostics) |d|
            d.addFmt(.err, span, "reflected members are read off a '.struct' or '.enum'; '{s}' reflects as neither", .{self.formatTypeName(t)});
        return null;
    };
    if (!std.mem.eql(u8, list.kind, reflected.kind)) {
        if (self.diagnostics) |d|
            d.addFmt(.err, span, "'{s}' reflects as '.{s}', not '.{s}'", .{ self.formatTypeName(t), reflected.kind, list.kind });
        return null;
    }
    return .{ .owner = t, .element = reflected };
}

/// The type a reflected member projection names —
/// `@typeInfo(T).struct.fields[i].type` / `@typeInfo(T).enum.fields[i].payload`.
/// Null when `node` spells no projection; `.unresolved` when it spells one that
/// names no type. A tagless variant's payload is `void`.
pub fn resolveTypeInfoMemberType(self: *Lowering, node: *const Node) ?TypeId {
    const p = type_bridge.typeInfoProjection(node) orelse return null;
    const list = self.resolveTypeInfoFields(.{ .type_arg = p.type_arg, .kind = p.kind }, node.span) orelse return .unresolved;
    const table = &self.module.types;
    if (!std.mem.eql(u8, p.member, list.element.member)) {
        if (self.diagnostics) |d|
            d.addFmt(.err, node.span, "a '.{s}' member names its type '.{s}', not '.{s}'", .{ list.element.kind, list.element.member, p.member });
        return .unresolved;
    }
    const idx: usize = switch (program_index_mod.foldDimU32(p.index, self, 0)) {
        .ok => |n| n,
        else => {
            if (self.diagnostics) |d|
                d.addFmt(.err, p.index.span, "a reflected member index must be a non-negative compile-time integer", .{});
            return .unresolved;
        },
    };
    const n = table.memberCount(list.owner) orelse 0;
    if (idx >= n) {
        if (self.diagnostics) |d|
            d.addFmt(.err, p.index.span, "reflected member index {d} out of range ('{s}' has {d} member{s})", .{
                idx, self.formatTypeName(list.owner), n, if (n == 1) @as([]const u8, "") else "s",
            });
        return .unresolved;
    }
    return table.memberType(list.owner, @intCast(idx)) orelse .void;
}

pub fn refuseTypeInfoProjection(self: *Lowering, node: *const Node) TypeId {
    if (self.diagnostics) |d|
        d.addFmt(.err, node.span, "a reflected member projection reads '@typeInfo(T).struct.fields[i].type' or '@typeInfo(T).enum.fields[i].payload'", .{});
    return .unresolved;
}

/// THE lowering of a compiler-formed type constructor. `head` is the `@` name
/// and `args` its argument nodes, however they were spelled: a type position
/// parses `@int(3, .signed)` as a parameterized type, an argument slot parses
/// it as a call, and both arrive here so the two spellings cannot form
/// different types. Null when `head` constructs nothing — the caller then
/// continues with generic-struct / type-fn / named-type resolution.
pub fn resolveFormedType(self: *Lowering, head: []const u8, args: []const *Node, span: ?ast.Span) ?TypeId {
    if (!contracts.isTypeConstructor(head)) return null;
    const table = &self.module.types;
    if (args.len != contracts.constructor_arity) {
        if (self.diagnostics) |d| {
            d.addFmt(.err, span, "'{s}' takes two arguments — write '{s}'", .{ head, contracts.find(head).?.spelling });
        }
        return .unresolved;
    }
    if (std.mem.eql(u8, head, contracts.vector_head)) {
        const length = self.resolveVectorLane(args[0]) orelse return .unresolved;
        return table.vectorOf(self.resolveTypeWithBindings(args[1]), length);
    }
    if (std.mem.eql(u8, head, contracts.array_head)) {
        const length = self.resolveArrayLen(args[0]) orelse return .unresolved;
        return table.arrayOf(self.resolveTypeWithBindings(args[1]), length);
    }
    if (std.mem.eql(u8, head, contracts.slice_head)) {
        const elem = self.resolveTypeWithBindings(args[0]);
        const len_ty = self.resolveSliceLenType(args[1]) orelse return .unresolved;
        return table.sliceOfLen(elem, len_ty);
    }
    const width = self.resolveIntWidth(args[0]) orelse return .unresolved;
    const signed = self.resolveIntSignedness(args[1]) orelse return .unresolved;
    return table.internInteger(width, signed);
}

/// The type a node forms when it spells a compiler-formed constructor, in a
/// position that is not itself a type position (`@int(3, .signed).max`,
/// `@int(4, .unsigned) is unsigned`). Both grammars arrive: a call in the value
/// grammar, a parameterized type expr in the type grammar. Null only when the
/// node is not a constructor spelling; a constructor returns its TypeId as-is,
/// including `.unresolved` when the arguments do not form a type.
pub fn probeFormedType(self: *Lowering, node: *const Node) ?TypeId {
    const Spelling = struct { head: []const u8, args: []const *Node };
    const spelled: Spelling = switch (node.data) {
        .call => |cl| .{
            .head = switch (cl.callee.data) {
                .identifier => |id| id.name,
                else => return null,
            },
            .args = cl.args,
        },
        .parameterized_type_expr => |pt| if (pt.is_raw) return null else .{ .head = pt.name, .args = pt.args },
        else => return null,
    };
    if (!contracts.isTypeConstructor(spelled.head)) return null;
    return resolveFormedType(self, spelled.head, spelled.args, node.span);
}

pub fn resolveTypeCallWithBindings(self: *Lowering, cl: *const ast.Call) TypeId {
    // A namespaced callee (`ns.Box(..)`) is an explicit qualified reach and is
    // exempt from the bare-head visibility gate; only a plain identifier head
    // is policed.
    const is_qualified = cl.callee.data == .field_access;
    const callee_name: []const u8 = switch (cl.callee.data) {
        .identifier => |id| id.name,
        .field_access => |fa| fa.field,
        else => return .unresolved,
    };
    // pointee($P) -> Type — comptime reflection: the target type of a pointer
    // (`pointee(*X)` -> `X`). Folds at lower time so it composes inside any
    // type-arg slot. A non-pointer arg is a loud error.
    if (std.mem.eql(u8, callee_name, "@pointeeType")) {
        if (cl.args.len != 1) {
            if (self.diagnostics) |d|
                d.addFmt(.err, cl.callee.span, "pointee takes one type: pointee($P)", .{});
            return .unresolved;
        }
        const t = self.resolveTypeArg(cl.args[0]);
        if (t == .unresolved) return .unresolved;
        return switch (self.module.types.get(t)) {
            .pointer => |p| p.pointee,
            .many_pointer => |p| p.element,
            else => blk: {
                if (self.diagnostics) |d|
                    d.addFmt(.err, cl.callee.span, "pointee: '{s}' is not a pointer type", .{self.formatTypeName(t)});
                break :blk .unresolved;
            },
        };
    }
    // @envType($F) -> Type — the environment a callable value IS. Folds here
    // like `@pointeeType` so it answers in a type-argument slot.
    if (std.mem.eql(u8, callee_name, "@envType")) {
        if (cl.args.len != 1) {
            if (self.diagnostics) |d|
                d.addFmt(.err, cl.callee.span, "@envType takes one type: @envType($F)", .{});
            return .unresolved;
        }
        const t = self.resolveTypeArg(cl.args[0]);
        if (t == .unresolved) return .unresolved;
        return self.persistEnvType("@envType", t, cl.callee.span) orelse .unresolved;
    }
    if (resolveFormedType(self, callee_name, cl.args, cl.callee.span)) |ty| return ty;
    // Generic-struct head: route through the single layout choke-point (CP-1).
    // Bare → the single bare-VISIBLE author (own / 1-hop flat), source-keyed;
    // qualified `ns.Box(..)` → ns's OWN template (or a missing-member diagnostic);
    // never the global last-wins map for a visible-shadowed or qualified head.
    switch (self.selectGenericStructCallee(cl.callee, cl.callee.span)) {
        .template => |t| return self.instantiateGenericStruct(&t, cl.args),
        .poisoned => return .unresolved,
        .not_generic => {},
    }
    // Parameterized protocol head (`@sizeOf(Series(f32))`,
    // `protocol_kind(Slot(i64))`): the same instantiation the type-expr
    // sibling materializes. Reflection over one instantiation arrives here,
    // where the head parses as a call rather than as a type expression.
    {
        const qualified_path: ?[]const u8 = if (is_qualified) self.qualifiedTypeName(cl.callee) else null;
        defer if (qualified_path) |p| self.alloc.free(p);
        if (self.protocolResolver().resolveParamProtocolHead(callee_name, qualified_path)) |pd| {
            if (!is_qualified and self.headTypeLeak(callee_name, cl.callee.span)) return .unresolved;
            return self.instantiateParamProtocol(pd, cl.args);
        }
    }
    // User-defined type-returning function: Complex(u32), Sx(f32). A
    // qualified head selects the exact terminal namespace author; it must
    // never consult the process-global same-name function map.
    if (is_qualified) {
        const path = self.qualifiedTypeName(cl.callee) orelse return .unresolved;
        defer self.alloc.free(path);
        if (self.qualifiedFnMember(path)) |fd| {
            if (fd.type_params.len > 0) {
                if (self.instantiateTypeFunction(callee_name, callee_name, fd, cl.args)) |ty| return ty;
            }
        }
    } else {
        // The head instantiates the author VISIBLE here (scope-local, own, or
        // its single flat import), following alias chains to their terminal.
        if (self.visibleTypeFnHead(callee_name)) |fd| {
            if (self.headFnLeak(callee_name, cl.callee.span)) return .unresolved;
            if (self.instantiateTypeFunction(callee_name, callee_name, fd, cl.args)) |ty| return ty;
        }
    }
    // Try as a named type
    const name_id = self.module.types.internString(callee_name);
    if (self.module.types.findByName(name_id)) |t| return t;
    // The callee names no known type constructor — not `@Vector`, not a generic
    // struct template (or alias), not a type-returning function, not a named
    // type. A silent `.unresolved` here reaches LLVM emission as a panic;
    // diagnose and poison (the parameterized sibling below already does).
    if (!is_qualified and self.bareNameMissWaits(callee_name)) return .unresolved;
    if (self.diagnostics) |d|
        d.addFmt(.err, cl.callee.span, "unknown type '{s}'", .{callee_name});
    return .unresolved;
}

/// Resolve a parameterized type expr, substituting bindings for type/value params.
/// Handles both built-in types (`@Vector`) and user-defined generic structs.
/// `span` locates the reference for the unresolved-base diagnostic.
pub fn resolveParameterizedWithBindings(self: *Lowering, pt: *const ast.ParameterizedTypeExpr, span: ?ast.Span) TypeId {
    const base_name = if (std.mem.lastIndexOfScalar(u8, pt.name, '.')) |dot| pt.name[dot + 1 ..] else pt.name;
    // A namespaced base (`ns.Box(..)`) is an explicit qualified reach and is
    // exempt from the bare-head visibility gate; only a dotless head is
    // policed.
    const is_qualified = std.mem.indexOfScalar(u8, pt.name, '.') != null;

    // A Type-returning reflection builtin spelled in a TYPE position
    // (`x as @pointeeType(T)` — the cast target parses via
    // parseTypeExpr, so the call arrives as a parameterized type). The
    // `.call` resolver owns these folds — delegate with the same arg nodes.
    if (!pt.is_raw and (std.mem.eql(u8, base_name, "@envType") or
        std.mem.eql(u8, base_name, "@pointeeType")))
    {
        const sp = span orelse (if (pt.args.len > 0) pt.args[0].span else return .unresolved);
        const callee_node = ast.Node{ .data = .{ .identifier = .{ .name = base_name } }, .span = sp };
        const syn = ast.Call{ .callee = @constCast(&callee_node), .args = pt.args };
        return self.resolveTypeCallWithBindings(&syn);
    }

    if (resolveFormedType(self, base_name, pt.args, span)) |ty| return ty;

    // Generic-struct base: route through the single layout choke-point (CP-1).
    // Bare → the single bare-VISIBLE author (own / 1-hop flat), source-keyed;
    // qualified `ns.Box(..)` → ns's OWN template (or a missing-member diagnostic);
    // never the global last-wins map for a visible-shadowed or qualified head.
    {
        switch (self.selectGenericStructHead(base_name, if (is_qualified) pt.name else null, is_qualified, span)) {
            .template => |t| {
                for (pt.args) |a| {
                    if (!isStaticTypeArg(self, a)) continue;
                    _ = self.refuseValuelessProtocol(resolveTypeArg(self, a), a.span, "instantiate with the type argument");
                }
                return self.instantiateGenericStruct(&t, pt.args);
            },
            .poisoned => return .unresolved,
            .not_generic => {},
        }
    }

    // Parameterized protocol used as a value type (`VL(i64)`): materialize a
    // 16-byte protocol value with the type-arg bound (not a 0-field stub).
    // The author is selected from the head's own visibility domain — a bare
    // head from the visible author, a qualified one from the named namespace.
    if (self.protocolResolver().resolveParamProtocolHead(base_name, if (is_qualified) pt.name else null)) |pd| {
        if (!is_qualified and self.headTypeLeak(base_name, span)) return .unresolved;
        return self.instantiateParamProtocol(pd, pt.args);
    }

    // User-defined type-returning function used as a TYPE annotation
    // (`b : Make(N, i64)` where `Make :: ($K: u32, $T: Type) -> Type`). The
    // `.call`-node path (`resolveTypeCallWithBindings`) already routes here;
    // a `parameterized_type_expr` must too, or the function name falls through
    // to the empty-struct stub below and `b.field` / `b.len` fails.
    if (is_qualified) {
        if (self.qualifiedFnMember(pt.name)) |fd| {
            if (fd.type_params.len > 0) {
                if (self.instantiateTypeFunction(base_name, base_name, fd, pt.args)) |ty| return ty;
            }
        }
    } else {
        if (self.visibleTypeFnHead(base_name)) |fd| {
            if (self.headFnLeak(base_name, span)) return .unresolved;
            if (self.instantiateTypeFunction(base_name, base_name, fd, pt.args)) |ty| return ty;
        }
    }

    // The base names no known type constructor — not `@Vector`, not a generic
    // struct template, not a parameterized protocol, not a type-returning
    // function. A silent 0-field stub here would mis-size every downstream
    // `b.field` / `b.len`; emit the diagnostic and poison with `.unresolved`
    // (the `.call`-node sibling `resolveTypeCallWithBindings` already poisons).
    if (!is_qualified and self.bareNameMissWaits(base_name)) return .unresolved;
    if (self.diagnostics) |d|
        d.addFmt(.err, span, "unknown type '{s}'", .{base_name});
    return .unresolved;
}

/// Instantiate a generic struct template with concrete args.
/// E.g., Vec(3, f32) → struct Vec__3_f32 { data: @Vector(3, f32) }
/// A generic-struct instance method selected via the STAMPED authoring decl:
/// the `fn_decl` to monomorphize, the instance's stored type bindings, and the
/// instance (mangled / alias) name the monomorphized function is keyed under.
pub const GenericStructMethod = struct {
    fd: *const ast.FnDecl,
    /// A copy: instantiating a generic grows `struct_instance_bindings`, which
    /// moves its values.
    bindings: std.StringHashMap(TypeId),
    /// The instance's integer parameters (`$N: u32`) by name.
    values: std.StringHashMap(lower.BoundInteger),
    inst_name: []const u8,

    /// Whether the method declares type parameters the instance's bindings do
    /// not cover (`expression :: (self: *Sink($T), value: $I/@Init($V/T))`),
    /// which bind from a call's arguments, not from the instantiation. The
    /// instance's integer parameter a signature spells (`self: *Buf(N)`) is
    /// one it covers.
    pub fn declaresOwnBinders(m: GenericStructMethod) bool {
        for (m.fd.type_params) |tp| {
            if (tp.is_variadic) continue;
            if (!m.bindings.contains(tp.name) and !m.values.contains(tp.name)) return true;
        }
        return false;
    }

    /// The instance's bindings with `own`, what a call binds the method's own
    /// binders to, over them.
    pub fn withOwn(m: GenericStructMethod, own: *const std.StringHashMap(TypeId)) std.StringHashMap(TypeId) {
        var combined = m.bindings.clone() catch @panic("out of memory");
        var it = own.iterator();
        while (it.next()) |e| combined.put(e.key_ptr.*, e.value_ptr.*) catch @panic("out of memory");
        return combined;
    }
};

/// The bindings a call of `gm` with `args` (in declaration order, a dot-call's
/// receiver first) instantiates the method on, as its lowering forms them: the
/// instance's, with what those `args` bind the method's own binders to over
/// them. An inlined comptime method binds its own from the `args` alone; any
/// other method's own binders take the instance's where the `args` leave them.
pub fn instanceCallBindings(resolver: GenericResolver, gm: GenericStructMethod, args: []const *const Node) std.StringHashMap(TypeId) {
    if (Lowering.hasComptimeParams(gm.fd)) {
        var own = resolver.buildTypeBindings(gm.fd, args);
        defer own.deinit();
        return gm.withOwn(&own);
    }
    if (!gm.declaresOwnBinders()) return gm.bindings.clone() catch @panic("out of memory");
    const self = resolver.l;
    const saved_seed = self.impl_binder_seed;
    defer self.impl_binder_seed = saved_seed;
    self.impl_binder_seed = &gm.bindings;
    var own = resolver.buildTypeBindings(gm.fd, args);
    defer own.deinit();
    return gm.withOwn(&own);
}

/// The RETURN type of a call of the selected generic-instance method with
/// `args` (in declaration order, a dot-call's receiver first), resolved in the
/// method's defining module under the bindings the call instantiates it on —
/// the plan-side twin of the instance call's lowering, so a call types before
/// the method has monomorphized. An unannotated method returns the routine's
/// answer for that instance.
pub fn genericInstanceMethodReturnType(self: *Lowering, gm: GenericStructMethod, args: []const *const Node) TypeId {
    var bindings = self.genericResolver().instanceCallBindings(gm, args);
    defer bindings.deinit();
    var scope = generics_mod.installTypeBindings(self, bindings);
    defer scope.exit();
    const saved_values = self.comptime_value_bindings;
    defer self.comptime_value_bindings = saved_values;
    self.comptime_value_bindings = gm.values;
    if (lower_returns.answersReturn(self, gm.fd)) {
        const saved_inline_call = self.inline_call;
        defer self.inline_call = saved_inline_call;
        const inline_call: ?lower_returns.InlineCall = if (Lowering.hasComptimeParams(gm.fd)) call: {
            self.comptime_value_bindings = saved_values;
            defer self.comptime_value_bindings = gm.values;
            break :call lower_returns.typedInlineCall(self, gm.fd, args, bindings);
        } else null;
        defer if (inline_call) |call| call.deinit(self.alloc);
        self.inline_call = inline_call;
        return lower_returns.typeOfDeclaration(self, gm.fd);
    }
    const saved_src = self.lexicalContext();
    defer self.restoreLexicalContext(saved_src);
    self.setFunctionContext(gm.fd);
    return self.resolveTypeWithBindings(gm.fd.return_type.?);
}

/// THE single body-axis reader: select `method` of generic-struct instance
/// `inst_name` via the instance's STAMPED author (`struct_instance_author`),
/// so body-author ≡ layout-author by construction — never the global last-wins
/// `fn_ast_map["Template.method"]` a 2-flat-hop same-name template's method
/// could win. Null when `inst_name` is NOT a generic instance (no author stamp)
/// — the caller's existing non-generic `fn_ast_map` path then handles it
/// (non-generic structs, free fns, FFI), or when the confirmed author declares
/// no such `method` (a normal unresolved-method, handled downstream). A
/// confirmed instance whose author is present but whose bindings are missing is
/// a LOUD invariant failure — instantiation writes both together (CP-2).
pub fn genericInstanceMethod(self: *Lowering, inst_name: []const u8, method: []const u8) ?GenericStructMethod {
    const author = self.struct_instance_author.get(inst_name) orelse return null;
    const bindings = self.struct_instance_bindings.get(inst_name) orelse
        std.debug.panic("generic struct instance '{s}' has an author but no bindings", .{inst_name});
    // INLINE struct method (`Box :: struct { make :: ... }`): selected via the
    // instance's STAMPED author, so the body is the one authored alongside the
    // layout — never the global last-wins `fn_ast_map["Template.method"]` a
    // 2-flat-hop same-name template's method could win.
    if (structMethodFn(author, method)) |fd|
        return .{ .fd = fd, .bindings = bindings.types, .values = bindings.values, .inst_name = inst_name };
    // IMPL-block method (`impl P for Box { ... }`): registered under the
    // template name in `fn_ast_map`, not on the struct decl, so it is keyed by
    // template name (protocol dispatch). The author confirms this IS a generic
    // instance; the method body is the template's registered impl method.
    const tmpl_name = self.struct_instance_template.get(inst_name) orelse return null;
    const tmpl_qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ tmpl_name, method }) catch return null;
    if (self.program_index.lookup(.function, tmpl_qualified)) |fd|
        return .{ .fd = fd, .bindings = bindings.types, .values = bindings.values, .inst_name = inst_name };
    return null;
}

/// The generic-instance method a STATIC head selects (`Box(i64).make(..)`):
/// instantiate the head's template, then read the instance's stamped author
/// (CP-4). Null when the head is not a generic-struct instantiation or the
/// author declares no such method. The head selection is probed with
/// diagnostics off, so a poisoned head reports once — at the dispatch site.
pub fn genericStaticHeadMethod(self: *Lowering, head: *const Node, method: []const u8) ?GenericStructMethod {
    if (head.data != .call) return null;
    const hc = head.data.call;
    const tmpl = blk: {
        const mute = Lowering.Mute.enter(self);
        defer mute.restore();
        break :blk switch (self.selectGenericStructCallee(hc.callee, null)) {
            .template => |t| t,
            .poisoned, .not_generic => return null,
        };
    };
    const inst_ty = self.instantiateGenericStruct(&tmpl, hc.args);
    return self.genericInstanceMethod(self.module.types.formatTypeName(self.alloc, inst_ty, null), method);
}

pub fn ensureGenericInstanceMethodLowered(self: *Lowering, m: GenericStructMethod) ?FuncId {
    // A `@set` accessor mangles as `Inst.name$set` so its monomorph never
    // collides with the same-name `@get`'s `Inst.name` (coexistence).
    const mangled = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ m.inst_name, self.accessorEffName(m.fd) }) catch return null;
    return self.monomorphizeFunction(m.fd, mangled, &m.bindings, &m.values);
}

/// Dispatch a generic-struct-instance method that declares COMPTIME params
/// (`pick :: (self: *Box(T), $o: Ord) -> i64`). The struct already monomorphized
/// for `T` (its bindings live in `m.bindings`), but a comptime value param like
/// `$o` must still bind by INLINING the body the same way a free comptime call
/// does — a plain `call` to a monomorphized FuncId would leave `$o` unresolved.
///
/// Composition: install the struct's type and integer bindings (so `T`, `N`
/// and `*Box(T)` resolve in the body), then inline the body through
/// `lowerComptimeMethodCallArgs` with the receiver as the first argument,
/// binding `self`. That reuses `bindComptimeValueParams` — so
/// `comptimeIntNamed` / `comptimeValueRefNamed` resolve `$o` inside the body,
/// identically to the free-function path.
pub fn lowerComptimeGenericInstanceMethod(
    self: *Lowering,
    m: GenericStructMethod,
    recv_node: *const Node,
    call_args: []const *Node,
    call_span: ast.Span,
) Ref {
    const fd = m.fd;
    var effective_args = std.ArrayList(*Node).empty;
    defer effective_args.deinit(self.alloc);
    effective_args.append(self.alloc, @constCast(recv_node)) catch unreachable;
    effective_args.appendSlice(self.alloc, call_args) catch unreachable;

    // Compose the generic struct's stored bindings with any type parameters
    // declared by the method itself. The latter intentionally win on a same-
    // name shadow. One combined map drives both signature resolution and body
    // lowering, so `T` and a method-local `$R` cannot observe different calls.
    var combined = std.StringHashMap(TypeId).init(self.alloc);
    defer combined.deinit();
    var struct_it = m.bindings.iterator();
    while (struct_it.next()) |entry|
        combined.put(entry.key_ptr.*, entry.value_ptr.*) catch unreachable;
    if (fd.type_params.len > 0) {
        var method_bindings = self.genericResolver().buildTypeBindings(fd, effective_args.items);
        defer method_bindings.deinit();
        var method_it = method_bindings.iterator();
        while (method_it.next()) |entry|
            combined.put(entry.key_ptr.*, entry.value_ptr.*) catch unreachable;

        for (fd.type_params) |tp| {
            if (tp.is_variadic or tp.constraint.data != .type_expr) continue;
            const constraint = tp.constraint.data.type_expr.name;
            const needs_type = tp.constraint.data.type_expr.namesKind() or
                self.isProtocolConstraint(constraint, fd.body.source_file);
            if (!needs_type or combined.contains(tp.name) or m.values.contains(tp.name)) continue;
            if (self.diagnostics) |d|
                d.addFmt(.err, call_span, "cannot infer generic type parameter '{s}' for comptime method '{s}' from this call's arguments", .{ tp.name, fd.name });
            return self.poison(.unresolved);
        }
    }

    const saved_bindings = self.type_bindings;
    self.type_bindings = combined;
    defer self.type_bindings = saved_bindings;
    return self.lowerComptimeMethodCallArgs(fd, effective_args.items, null, true, m.values, call_span);
}

/// Debug invariant (CP coverage lock): the two generic-instance maps written
/// in lockstep at the SAME two writers (instantiation + alias copy) —
/// `struct_instance_template` and `struct_instance_author` — must have
/// coincident keysets. A future writer that registers an instance's layout
/// without stamping its author (a silent body-axis reopen) trips this in a
/// debug `zig build test`, not in production.
pub fn assertInstanceMapsCoincide(self: *Lowering) void {
    if (!std.debug.runtime_safety) return;
    var it = self.struct_instance_template.keyIterator();
    while (it.next()) |k| {
        if (!self.struct_instance_author.contains(k.*))
            std.debug.panic("generic instance '{s}' has a template but no author stamp", .{k.*});
    }
    var it2 = self.struct_instance_author.keyIterator();
    while (it2.next()) |k| {
        if (!self.struct_instance_template.contains(k.*))
            std.debug.panic("generic instance '{s}' has an author but no template stamp", .{k.*});
    }
}

/// The instance name a template takes under `tb`: the template's identity and
/// one mangled fragment per type parameter, in declaration order.
pub fn mangledInstanceName(self: *Lowering, tmpl: *const StructTemplate, tb: *const std.StringHashMap(TypeId)) []const u8 {
    var name_parts = std.ArrayList(u8).empty;
    name_parts.appendSlice(self.alloc, self.declIdentityName(tmpl.name, tmpl.decl)) catch @panic("out of memory while mangling generic struct");
    for (tmpl.type_params) |tp| {
        const ty = tb.get(tp.name) orelse .unresolved;
        name_parts.appendSlice(self.alloc, "__") catch @panic("out of memory while mangling generic struct");
        name_parts.appendSlice(self.alloc, self.mangleTypeName(ty)) catch @panic("out of memory while mangling generic struct");
    }
    return name_parts.items;
}

fn recordStructInstanceShape(self: *Lowering, id: TypeId, tmpl: *const StructTemplate, tb: std.StringHashMap(TypeId), cvb: std.StringHashMap(lower.BoundInteger), pb: std.StringHashMap([]const TypeId)) void {
    var key = std.ArrayList(u8).empty;
    defer key.deinit(self.alloc);
    const author = self.declId(.{ .struct_decl = tmpl.decl }, tmpl.source_file);
    key.appendSlice(self.alloc, std.mem.asBytes(&author)) catch unreachable;
    for (tmpl.type_params) |tp| {
        if (tp.is_variadic) {
            const values = pb.get(tp.name) orelse return;
            key.appendSlice(self.alloc, std.mem.asBytes(&values.len)) catch unreachable;
            for (values) |ty| {
                const canonical = self.module.types.canonicalType(ty);
                key.appendSlice(self.alloc, std.mem.asBytes(&canonical)) catch unreachable;
            }
        } else if (tp.is_type_param) {
            const ty = tb.get(tp.name) orelse return;
            const canonical = self.module.types.canonicalType(ty);
            key.appendSlice(self.alloc, std.mem.asBytes(&canonical)) catch unreachable;
        } else {
            const value = (cvb.get(tp.name) orelse return).value;
            key.appendSlice(self.alloc, std.mem.asBytes(&value)) catch unreachable;
        }
    }
    self.module.types.recordInstanceShape(id, key.items);
}

pub fn instantiateGenericStruct(self: *Lowering, tmpl: *const StructTemplate, args: []const *const Node) TypeId {
    // Build mangled name dynamically: StructName__arg1_arg2. The base carries
    // the TEMPLATE's declaration identity and every argument fragment is the
    // nominal-aware `mangleTypeName` — two same-display-name templates, or one
    // template applied to two same-display-name nominal arguments, must never
    // land on one layout.
    var name_parts = std.ArrayList(u8).empty;
    name_parts.appendSlice(self.alloc, self.declIdentityName(tmpl.name, tmpl.decl)) catch @panic("out of memory while mangling generic struct");

    // Bind type params to args and build name suffix
    const saved_type_bindings = self.type_bindings;
    const saved_value_bindings = self.comptime_value_bindings;
    const saved_pack_bindings = self.pack_bindings;
    const saved_pack_arg_types = self.pack_arg_types;
    // The core installs the bindings of the instance. Each return restores
    // the bindings of the caller.
    defer {
        self.type_bindings = saved_type_bindings;
        self.comptime_value_bindings = saved_value_bindings;
        self.pack_bindings = saved_pack_bindings;
        self.pack_arg_types = saved_pack_arg_types;
    }
    var tb = std.StringHashMap(TypeId).init(self.alloc);
    var cvb = std.StringHashMap(lower.BoundInteger).init(self.alloc);
    var pb = std.StringHashMap([]const TypeId).init(self.alloc);

    for (tmpl.type_params, 0..) |tp, i| {
        if (i >= args.len) break;

        // `..$Ts: []Type` — bind the REMAINING args as a type pack.
        if (tp.is_variadic) {
            var pack_tys = std.ArrayList(TypeId).empty;
            for (args[i..]) |a| {
                // A spread arg `..sources.T` expands to the source pack's
                // per-element (projected) types; a plain arg is one type.
                if (a.data == .spread_expr) {
                    if (self.packResolver().packTypeElems(a.data.spread_expr.operand)) |elems| {
                        defer self.alloc.free(elems);
                        for (elems) |ty| {
                            if (lower_decl.typeCarriesUnresolved(&self.module.types, ty)) return .unresolved;
                            pack_tys.append(self.alloc, ty) catch {};
                            name_parts.appendSlice(self.alloc, "__") catch @panic("out of memory while mangling generic struct");
                            name_parts.appendSlice(self.alloc, self.mangleTypeName(ty)) catch @panic("out of memory while mangling generic struct");
                        }
                        continue;
                    }
                }
                // Multi-return signature is return-only, not a type-pack arg.
                if (self.rejectMultiReturnValueType(a, "generic type argument")) return .unresolved;
                const ty = self.resolveTypeWithBindings(a);
                if (lower_decl.typeCarriesUnresolved(&self.module.types, ty)) return .unresolved;
                pack_tys.append(self.alloc, ty) catch {};
                name_parts.appendSlice(self.alloc, "__") catch @panic("out of memory while mangling generic struct");
                name_parts.appendSlice(self.alloc, self.mangleTypeName(ty)) catch @panic("out of memory while mangling generic struct");
            }
            pb.put(tp.name, pack_tys.toOwnedSlice(self.alloc) catch &.{}) catch {};
            break; // a pack param is always last
        }

        name_parts.appendSlice(self.alloc, "__") catch @panic("out of memory while mangling generic struct");

        if (tp.is_type_param) {
            // A bare-paren `(A, B)` multi-return signature is return-position-only,
            // never a generic type argument.
            if (self.rejectMultiReturnValueType(args[i], "generic type argument")) return .unresolved;
            const ty = self.resolveTypeWithBindings(args[i]);
            // A type parameter that is still pending (the return type of a
            // capturing lambda before it converges), alone or inside a
            // composite type, names no instance yet.
            if (lower_decl.typeCarriesUnresolved(&self.module.types, ty)) return .unresolved;
            tb.put(tp.name, ty) catch {};
            const tname = self.mangleTypeName(ty);
            name_parts.appendSlice(self.alloc, tname) catch @panic("out of memory while mangling generic struct");
        } else {
            // Value param (e.g., $N: u32) — fold to a compile-time integer
            // and range-check against its declared type.
            const val = self.resolveValueParamArg(args[i], tp.name, tp.value_type) orelse return .unresolved;
            cvb.put(tp.name, .{ .value = val, .ty = valueParamType(self, tp.value_type) }) catch {};
            var val_buf: [32]u8 = undefined;
            const val_str = std.fmt.bufPrint(&val_buf, "{d}", .{val}) catch unreachable;
            name_parts.appendSlice(self.alloc, val_str) catch @panic("out of memory while mangling generic struct");
        }
    }

    self.type_bindings = saved_type_bindings;
    self.comptime_value_bindings = saved_value_bindings;
    self.pack_bindings = saved_pack_bindings;
    self.pack_arg_types = saved_pack_arg_types;

    const site = if (args.len > 0) args[0].span else ast.Span{ .start = 0, .end = 0 };
    return instantiateGenericStructBound(self, tmpl, tb, cvb, pb, name_parts.items, site);
}

/// Instantiate a template from RESOLVED bindings: `tb` / `cvb` / `pb` are the
/// type, value and pack bindings by parameter name, and `mangled_name` is the
/// instance's mangled name. A literal that inferred its arguments from its
/// fields reaches this with no type-argument nodes at all — a unique lambda has
/// none to write.
pub fn instantiateGenericStructBound(
    self: *Lowering,
    tmpl: *const StructTemplate,
    tb_in: std.StringHashMap(TypeId),
    cvb: std.StringHashMap(lower.BoundInteger),
    pb: std.StringHashMap([]const TypeId),
    mangled_name: []const u8,
    site: ast.Span,
) TypeId {
    const table = &self.module.types;
    var tb = tb_in;
    const saved_type_bindings = self.type_bindings;
    const saved_value_bindings = self.comptime_value_bindings;
    const saved_pack_bindings = self.pack_bindings;
    const saved_pack_arg_types = self.pack_arg_types;

    var arguments = std.ArrayList(instances.Argument).empty;
    defer arguments.deinit(self.alloc);
    for (tmpl.type_params) |tp| {
        const arg: instances.Argument = if (tp.is_variadic)
            .{ .pack = pb.get(tp.name) orelse &.{} }
        else if (tp.is_type_param)
            .{ .type_id = tb.get(tp.name) orelse return .unresolved }
        else
            .{ .integer = (cvb.get(tp.name) orelse return .unresolved).value };
        arguments.append(self.alloc, arg) catch @panic("out of memory");
    }
    const key: instances.Key = .{
        .declaration = self.declId(.{ .struct_decl = tmpl.decl }, tmpl.source_file),
        .arguments = arguments.items,
    };
    if (self.struct_instances.get(key)) |existing| return existing;
    const owned_mangled = self.instanceName(mangled_name);
    const name_id = table.internString(owned_mangled);

    // Set up bindings and resolve fields. `pack_bindings` makes a
    // pack-shaped field type like `(..$Ts)` resolve to the bound type list.
    self.type_bindings = tb;
    self.comptime_value_bindings = cvb;
    self.pack_bindings = pb;
    self.pack_arg_types = pb;

    // Resolve the field type nodes in the TEMPLATE's source context, not the
    // (possibly cross-module) instantiation site. A field naming a type
    // visible only in the template's module then resolves correctly, and the
    // source-aware nominal leaf classifies main vs imported by the TEMPLATE's
    // file — so an undeclared field type (`y: Missing`) or a value param used
    // as a type (`x: N` for `$N: u32`) is diagnosed at the right authority
    // (the leaf for an imported template, the `UnknownTypeChecker` for a
    // main-file one) instead of silently fabricating a stub / poisoning with
    // `.unresolved` that panics at LLVM emission.
    const saved_src = self.lexicalContext();
    const saved_diag_src = if (self.diagnostics) |d| d.current_source_file else null;
    if (self.declarationEnvironment(.{ .struct_decl = tmpl.decl }, tmpl.source_file)) |env| self.setCurrentEnvironment(env);
    self.enterTypeView(self.writerTypes(tmpl.decl));

    const layout = type_bridge.buildStructLayout(tmpl.decl, table, self);

    self.restoreLexicalContext(saved_src);
    if (self.diagnostics) |d| d.current_source_file = saved_diag_src;

    // Restore bindings
    self.type_bindings = saved_type_bindings;
    self.comptime_value_bindings = saved_value_bindings;
    self.pack_bindings = saved_pack_bindings;
    self.pack_arg_types = saved_pack_arg_types;

    const resolved_layout = layout orelse return .unresolved;

    // Register the monomorphized struct
    const info: types.TypeInfo = .{ .@"struct" = .{ .name = name_id, .fields = resolved_layout.fields } };
    const id = table.intern(info);
    self.struct_instances.put(instances.ownKey(self.alloc, key), id) catch @panic("out of memory");
    recordStructInstanceShape(self, id, tmpl, tb, cvb, pb);

    // Bind the template name to this concrete instance so a method's
    // `self: *Combined` (the template name) resolves to `*Combined__i64_i64`
    // — otherwise `self.field` hits the 0-field generic stub.
    tb.put(tmpl.name, id) catch {};

    // Store the type bindings, template name, and authoring decl for method
    // resolution. The author is stamped from the SAME `tmpl` that built the
    // layout above, so the body axis (CP-4) selects this instance's methods
    // via the layout author — never the global last-wins `fn_ast_map`.
    self.struct_instance_bindings.put(owned_mangled, .{ .types = tb, .values = cvb }) catch {};
    self.struct_instance_template.put(owned_mangled, tmpl.name) catch {};
    self.struct_instance_author.put(owned_mangled, tmpl.decl) catch {};

    self.setCurrentEnvironment(self.declarationEnvironment(.{ .struct_decl = tmpl.decl }, tmpl.source_file));
    self.recordStructDefaults(id, resolved_layout.defaults);
    if (resolved_layout.inferred != .none) self.checkInferredFields(&.{id}, tmpl.decl, resolved_layout);
    self.restoreLexicalContext(saved_src);

    // A GENERIC open-set member is measured per instantiation: the template has
    // no layout, so `max` / `align` / finiteness are checked here, against the
    // instantiation the program actually materialized. A failing instantiation is
    // diagnosed at this site — the declaration is not at fault, since another
    // instantiation may be perfectly admissible.
    if (tmpl.decl.open_variant_of != null) {
        // The head names what the TEMPLATE's module can see, not what this
        // instantiation's site can: a member joins the set it was declared into.
        const saved_head_source = self.lexicalContext();
        defer self.restoreLexicalContext(saved_head_source);
        self.setCurrentEnvironment(self.declarationEnvironment(.{ .struct_decl = tmpl.decl }, tmpl.source_file));
        self.admitOpenVariant(tmpl.decl, id, site);
    }

    return id;
}

/// Instantiate a type-returning function: `Foo :: Complex(u32)` where
/// `Complex :: ($T:Type) -> Type { return struct { value: T; count: u32; }; }`
/// Walks the function body to find the returned struct/enum, resolves field types
/// with the provided type bindings, and registers the result. A fold that
/// waits mints and remembers no instance: it lowers this again once its wait
/// is answered.
pub fn instantiateTypeFunction(self: *Lowering, alias_name: []const u8, template_name: []const u8, fd: *const ast.FnDecl, args: []const *const Node) ?TypeId {
    const table = &self.module.types;

    // Build type bindings from params + args
    const saved_type_bindings = self.type_bindings;
    const saved_value_bindings = self.comptime_value_bindings;
    var tb = std.StringHashMap(TypeId).init(self.alloc);
    var cvb = std.StringHashMap(lower.BoundInteger).init(self.alloc);
    var arguments = std.ArrayList(instances.Argument).empty;
    defer arguments.deinit(self.alloc);

    // Build mangled name. Two namespace targets may author the same
    // type-function spelling and receive the same type arguments; the base
    // carries `fd`'s declaration identity so the second author's lookup cannot
    // return the first author's materialized type before reading its own body.
    var name_parts = std.ArrayList(u8).empty;
    name_parts.appendSlice(self.alloc, self.declIdentityName(template_name, fd)) catch @panic("out of memory while mangling type function");

    for (fd.type_params, 0..) |tp, i| {
        if (i >= args.len) break;
        name_parts.appendSlice(self.alloc, "__") catch @panic("out of memory while mangling type function");

        // Check if this is a Type param ($T: Type) or a value param ($N: u32)
        const is_type_param = if (tp.constraint.data == .type_expr)
            tp.constraint.data.type_expr.namesKind()
        else
            true; // default to type param

        if (is_type_param) {
            const ty = self.resolveTypeWithBindings(args[i]);
            tb.put(tp.name, ty) catch {};
            arguments.append(self.alloc, .{ .type_id = ty }) catch @panic("out of memory");
            const tname = self.mangleTypeName(ty);
            name_parts.appendSlice(self.alloc, tname) catch @panic("out of memory while mangling type function");
        } else {
            // Value param (e.g., $N: u32) — fold to a compile-time integer
            // and range-check against its declared type. A failed bind has
            // already diagnosed itself, so poison to `.unresolved` rather
            // than `null`: `null` makes the caller fall through to the
            // empty-struct placeholder named after the fn, which then
            // cascades a bogus `field not found` on any later access. The
            // struct binder (`instantiateGenericStruct`) poisons the same way.
            const vp_type: ?[]const u8 = if (tp.constraint.data == .type_expr) tp.constraint.data.type_expr.name else null;
            const val = self.resolveValueParamArg(args[i], tp.name, vp_type) orelse return .unresolved;
            cvb.put(tp.name, .{ .value = val, .ty = valueParamType(self, vp_type) }) catch {};
            arguments.append(self.alloc, .{ .integer = val }) catch @panic("out of memory");
            var val_buf: [32]u8 = undefined;
            const val_str = std.fmt.bufPrint(&val_buf, "{d}", .{val}) catch unreachable;
            name_parts.appendSlice(self.alloc, val_str) catch @panic("out of memory while mangling type function");
        }
    }

    const key: instances.Key = .{
        .declaration = self.declId(.{ .fn_decl = fd }, fd.body.source_file),
        .arguments = arguments.items,
    };
    if (self.type_function_instances.get(key)) |existing| return existing;
    // The instance is remembered for every caller, so its body reports its
    // errors under a caller's muted pass too.
    const saved_diagnostics = self.diagnostics;
    self.diagnostics = self.diagnostics orelse self.muted_diagnostics;
    defer self.diagnostics = saved_diagnostics;
    const mangled_name = self.instanceName(name_parts.items);
    const mangled_name_id = table.internString(mangled_name);

    // Activate bindings
    self.type_bindings = tb;
    self.comptime_value_bindings = cvb;
    defer {
        self.type_bindings = saved_type_bindings;
        self.comptime_value_bindings = saved_value_bindings;
    }

    // Resolve the type fn's body (inline struct/union fields, or the returned
    // type expression) in its OWN module, so a 2-flat-hop library type
    // named there is bare-visible — not the cross-module call site. The arg
    // exprs above were already resolved in the caller's context.
    const saved_tf_src = self.lexicalContext();
    defer self.restoreLexicalContext(saved_tf_src);
    self.setFunctionContext(fd);

    // Determine if alias_name is a real alias (e.g., "Foo" for "Complex(u32)")
    // or just the template name itself (inline use like "Sx(f32)")
    const has_alias = !std.mem.eql(u8, alias_name, template_name);

    // Try struct first
    if (findStructInBody(fd.body)) |struct_decl| {
        const layout = type_bridge.buildStructLayout(&struct_decl, table, self) orelse return .unresolved;
        if (self.expansion.awaiting()) return .unresolved;

        // Always register under mangled name
        const mangled_info: types.TypeInfo = .{ .@"struct" = .{
            .name = mangled_name_id,
            .fields = layout.fields,
        } };
        const mangled_id = table.intern(mangled_info);
        self.recordStructDefaults(mangled_id, layout.defaults);
        self.struct_instance_bindings.put(mangled_name, .{ .types = tb, .values = cvb }) catch @panic("out of memory");

        // If there's a real alias, also register under alias name and in alias map
        if (has_alias) {
            const alias_name_id = table.internString(self.instanceName(alias_name));
            const alias_info: types.TypeInfo = .{ .@"struct" = .{
                .name = alias_name_id,
                .fields = layout.fields,
            } };
            const alias_id = table.intern(alias_info);

            self.recordStructDefaults(alias_id, layout.defaults);
            self.struct_instance_bindings.put(table.getString(alias_name_id), .{ .types = tb, .values = cvb }) catch @panic("out of memory");
            if (layout.inferred != .none) self.checkInferredFields(&.{ mangled_id, alias_id }, &struct_decl, layout);

            return rememberTypeFunction(self, key, alias_id, false);
        }

        if (layout.inferred != .none) self.checkInferredFields(&.{mangled_id}, &struct_decl, layout);
        return rememberTypeFunction(self, key, mangled_id, true);
    }

    // Try payload enum/union
    if (findUnionInBody(fd.body)) |enum_decl| {
        const ty = self.instantiateTypeUnion(if (has_alias) self.instanceName(alias_name) else mangled_name, mangled_name, &enum_decl, .{ .types = tb, .values = cvb });
        if (ty == .unresolved) return ty;
        return rememberTypeFunction(self, key, ty, !has_alias);
    }

    if (findReturnTypeExpr(fd.body)) |ret_node| {
        if (self.returnExprMintsType(ret_node)) {
            // A body with LOCALS before its `return` (e.g. `vs := …; return
            // meta.makeEnum(…, vs)`) needs its full body comptime-evaluated so
            // those locals resolve; the bare return-expr path leaves them
            // unresolved.
            // A no-prelude body stays on the simpler `evalComptimeType` path.
            const tid = (if (hasPrelude(fd.body))
                self.evalComptimeTypeBody(fd.body, ret_node)
            else
                self.evalComptimeType(ret_node)) orelse return .unresolved;
            if (self.expansion.awaiting()) return .unresolved;
            self.renameNominalType(tid, if (has_alias) self.instanceName(alias_name) else mangled_name);
            return rememberTypeFunction(self, key, tid, !has_alias);
        }
    }

    // General case: the body returns a TYPE EXPRESSION that is not an inline
    // struct/union/enum — `return [K]T`, `@Vector(K, T)`, `*T`, an alias, etc.
    // Resolve it with the value/type bindings active (so `[K]T` folds K to a
    // compile-time integer). The result is interned structurally, so
    // `Make(N, i64)`, `Make(3, i64)`, and `Make(M + 1, i64)` all yield the
    // same TypeId. `.unresolved` means the return wasn't a type expression
    // (e.g. a value-returning function in a type position) → fall through to
    // the caller's fallback rather than fabricating a type. Statements before
    // the `return` (an early `return` under an `if`) decide the type, so such
    // a body runs on the comptime VM.
    if (findReturnTypeExpr(fd.body)) |ret_node| {
        const ty = if (hasPrelude(fd.body) and lower_decl.fnReturnsTypeValue(fd))
            self.evalComptimeTypeBody(fd.body, ret_node) orelse return .unresolved
        else
            self.resolveTypeWithBindings(ret_node);
        if (self.expansion.awaiting()) return .unresolved;
        if (ty != .unresolved) return rememberTypeFunction(self, key, ty, false);
    }

    return null;
}

fn hasPrelude(body: *const Node) bool {
    return body.data == .block and body.data.block.stmts.len > 0 and body.data.block.stmts[0].data != .return_expr;
}

fn rememberTypeFunction(self: *Lowering, key: instances.Key, ty: TypeId, minted: bool) TypeId {
    const owned = instances.ownKey(self.alloc, key);
    self.type_function_instances.put(owned, ty) catch @panic("out of memory");
    if (minted) self.type_function_mints.put(ty, owned) catch @panic("out of memory");
    return ty;
}

/// The type expression a type-returning function yields: the value of its
/// `return` (block body) or the bare expression (arrow body / `=> [K]T`).
/// Used for a non-struct/union return shape, which the struct/union body
/// walkers above don't match.
pub fn findReturnTypeExpr(body: *const Node) ?*const Node {
    if (body.data == .block) {
        for (body.data.block.stmts) |stmt| {
            if (stmt.data == .return_expr) return stmt.data.return_expr.value;
        }
        return null;
    }
    return body;
}

/// True when a type-fn's return expression mints a type at comptime and must be
/// run through the interpreter rather than statically resolved: its callee
/// (`f`, `ns.f`), selected in the current lexical context, is a NON-generic,
/// bodied, `Type`-returning sx fn — `meta.define`, or a constructor helper that
/// itself ends in one (`meta.makeEnum`).
/// Excludes generic / static type constructors (`@Vector(N,T)`, `Make($T)`,
/// `return [K]T`, `return T`), which the static `resolveTypeWithBindings` path
/// handles.
pub fn returnExprMintsType(self: *Lowering, ret: *const Node) bool {
    if (ret.data != .call) return false;
    const fd = self.calleeFunction(ret.data.call.callee) orelse return false;
    if (fd.type_params.len != 0) return false;
    if (fd.body.data == .block and fd.body.data.block.stmts.len == 0) return false; // bodyless intrinsic
    return lower_decl.fnReturnsTypeValue(fd);
}

/// Instantiate an enum from a type function body under `bindings`, which its
/// payload defaults lower under.
pub fn instantiateTypeUnion(self: *Lowering, alias_name: []const u8, mangled_name: []const u8, ed: *const ast.EnumDecl, bindings: lower.DeclSubstitution.Instance) TypeId {
    const table = &self.module.types;

    var variant_fields = std.ArrayList(types.TypeInfo.EnumInfo.Variant).empty;
    for (ed.variant_names, 0..) |vname, i| {
        const payload_ty: TypeId = if (i < ed.variant_types.len and ed.variant_types[i] != null)
            self.resolveTypeWithBindings(ed.variant_types[i].?)
        else
            .void;
        variant_fields.append(self.alloc, .{
            .name = table.internString(vname),
            .payload = payload_ty,
        }) catch {};
    }
    if (self.expansion.awaiting()) return .unresolved;

    const alias_name_id = table.internString(alias_name);
    const info: types.TypeInfo = .{ .@"enum" = .{
        .name = alias_name_id,
        .variants = variant_fields.items,
    } };
    const id = table.intern(info);
    recordInstanceVariantDefaults(self, id, ed, bindings);

    // Also register under mangled name
    if (!std.mem.eql(u8, alias_name, mangled_name)) {
        const mangled_name_id = table.internString(mangled_name);
        const mangled_info: types.TypeInfo = .{ .@"enum" = .{
            .name = mangled_name_id,
            .variants = variant_fields.items,
        } };
        recordInstanceVariantDefaults(self, table.intern(mangled_info), ed, bindings);
    }

    return id;
}

fn recordInstanceVariantDefaults(self: *Lowering, id: TypeId, ed: *const ast.EnumDecl, bindings: lower.DeclSubstitution.Instance) void {
    self.recordVariantDefaults(id, ed.variant_defaults);
    self.enum_instance_bindings.put(id, bindings) catch @panic("out of memory");
}

/// Walk an AST body to find a struct declaration (from `return struct { ... }` or bare struct expr).
pub fn findStructInBody(body: *const Node) ?ast.StructDecl {
    if (body.data == .struct_decl) return body.data.struct_decl;
    if (body.data == .block) {
        for (body.data.block.stmts) |stmt| {
            if (stmt.data == .return_expr) {
                if (stmt.data.return_expr.value) |val| {
                    if (val.data == .struct_decl) return val.data.struct_decl;
                }
            }
            if (stmt.data == .struct_decl) return stmt.data.struct_decl;
        }
    }
    return null;
}

/// Walk an AST body to find a payload enum declaration.
pub fn findUnionInBody(body: *const Node) ?ast.EnumDecl {
    const isTaggedEnum = struct {
        fn check(node: *const Node) ?ast.EnumDecl {
            if (node.data == .enum_decl and node.data.enum_decl.variant_types.len > 0) {
                return node.data.enum_decl;
            }
            return null;
        }
    };
    if (isTaggedEnum.check(body)) |ed| return ed;
    const stmts = if (body.data == .block) body.data.block.stmts else return null;
    for (stmts) |stmt| {
        if (stmt.data == .return_expr) {
            if (stmt.data.return_expr.value) |val| {
                if (isTaggedEnum.check(val)) |ed| return ed;
            }
        }
        if (isTaggedEnum.check(stmt)) |ed| return ed;
    }
    return null;
}
