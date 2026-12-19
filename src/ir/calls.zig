const std = @import("std");
const lower_template = @import("lower/template.zig");
const ast = @import("../ast.zig");
const contracts = @import("../contracts.zig");
const types = @import("types.zig");
const type_bridge = @import("type_bridge.zig");
const lower = @import("lower.zig");
const lower_closure = @import("lower/closure.zig");
const inst = @import("inst.zig");
const program_index = @import("program_index.zig");

const Node = ast.Node;
const TypeId = types.TypeId;
const intrinsics = @import("intrinsics.zig");
const init_plan = @import("lower/init_plan.zig");
const FuncId = inst.FuncId;
const BuiltinId = inst.BuiltinId;
const Lowering = lower.Lowering;

/// The classification of a call expression: which dispatch path lowering will
/// take, the IR type the call evaluates to, and the properties (selected
/// target, enum variant, receiver / `__sx_ctx` prepend, default-arg expansion)
/// that path implies.
///
/// `plan(c)` is the single point that recognises a call form; `resultType(c)`
/// is the thin "just the type" projection (`plan(c).return_type`). `lowerCall`
/// owns its own dispatch.
pub const CallPlan = struct {
    kind: Kind,
    return_type: TypeId,
    target: Target = .none,
    /// Enum variant tag, for the construction kinds.
    variant: ?u32 = null,
    /// Lowering prepends the receiver as arg 0 (UFCS / instance-method forms).
    prepends_receiver: bool = false,
    /// Lowering prepends the implicit `__sx_ctx` as arg 0.
    prepends_ctx: bool = false,
    /// The caller omits trailing positional args the callee provides defaults
    /// for, so lowering splices them in (`expandCallDefaults` / `appendDefaultArgs`).
    expands_defaults: bool = false,

    pub const Kind = enum {
        builtin,
        reflection,
        generic_fn,
        /// A plain free function — resolved (`target.func`) or known only by
        /// AST and lowered lazily (`target.named`).
        direct_fn,
        closure,
        fn_pointer,
        /// A nominal carrying `impl (sig) for T`: the call is its `call`, with
        /// the callee expression as the receiver.
        callable_nominal,
        protocol_dispatch,
        /// A required method of an open set, dispatched on the receiver's tag.
        open_set_dispatch,
        struct_method,
        /// Free-function UFCS: `recv.fn(args)` → `fn(recv, args)`, where `fn`
        /// is a plain free function and `recv` is a value (not a namespace /
        /// type prefix). Distinct from `namespace_fn` precisely because the
        /// receiver IS prepended (`prepends_receiver`).
        free_fn_ufcs,
        runtime_instance,
        runtime_static,
        /// `pkg.fn(args)` — the receiver is a namespace / module prefix, NOT a
        /// value, so nothing is prepended.
        namespace_fn,
        enum_construct,
        enum_shorthand,
        unresolved,
    };

    /// What `plan` selected. The active arm is disambiguated by `kind`:
    /// e.g. a `.named` under `.reflection` is a builtin name, under
    /// `.direct_fn` a lazily-lowered fn, under `.closure` a binding.
    pub const Target = union(enum) {
        none,
        builtin: BuiltinId,
        /// A resolved (lowered) free / method / namespace function.
        func: FuncId,
        /// A callee carried by name — reflection builtin, generic / lazy fn,
        /// closure / fn-pointer binding, or a not-yet-lowered namespace fn.
        named: []const u8,
        /// An exact callable author selected before any signature consumer.
        /// Carries the resolved `*FnDecl` + source so planning, contextual
        /// typing, defaults, lowering and monomorphization all read ONE author.
        /// Bare same-name collisions and namespace-qualified calls share this
        /// identity-bearing arm; the FuncId is materialized on demand.
        selected: Lowering.SelectedFunc,
        /// Protocol method, by index in the protocol's method table.
        protocol_method: u32,
        /// Runtime-class method (Obj-C / JNI), with its static-ness.
        runtime_method: struct { name: []const u8, is_static: bool },
        /// A namespace-selected global whose exact type is callable.  Keeping
        /// its GlobalId in the plan prevents a later bare-name lookup from
        /// rebinding `pkg.cb()` to another module's same-spelled global.
        callable_global: program_index.GlobalInfo,
        /// Enum type under construction.
        constructed: TypeId,
    };
};

/// The substitution of a declaration written at module level: it binds nothing.
const module_level: lower.DeclSubstitution = .{ .bindings = .{ .own = null }, .local_types = null, .locals = .hidden };

/// Call result typing for the call arm of expression typing. Discovers the
/// IR type a call
/// expression evaluates to — across builtins / reflection builtins, generic
/// and plain free functions (lowered or lazy via `fn_ast_map`), closure /
/// function-typed locals, protocol dispatch, runtime-class instance/static
/// methods, struct (UFCS) methods, qualified namespace calls, and
/// enum construction.
///
/// A `*Lowering` facade (like `ExprTyper` / `PackResolver`): call
/// typing reads live lexical-scope / target-type state and the function /
/// runtime-class / protocol resolver helpers, so it borrows `*Lowering` rather
/// than re-threading every field.
pub const CallResolver = struct {
    l: *Lowering,

    /// Domain-aware classification for a field-access callee.  This is the
    /// single namespace/value boundary shared by call planning and lowering.
    /// In particular, `.never_qualified` is reserved for syntax which cannot
    /// be a qualified call at all; a selected non-function is retained as
    /// `.non_callable` and can never fall through to an unrelated bare member.
    pub const CallableValue = struct {
        global: program_index.GlobalInfo,
        member: []const u8,
    };

    pub const QualifiedCall = union(enum) {
        never_qualified,
        value_receiver,
        type_prefix,
        func: Lowering.SelectedFunc,
        callable_value: CallableValue,
        non_callable: struct { member: []const u8, span: ast.Span },
        missing: struct { namespace: []const u8, member: []const u8, span: ast.Span },
        not_visible: struct { alias: []const u8, span: ast.Span },
        ambiguous: struct { alias: Lowering.AmbiguousQualified, span: ast.Span },
    };

    /// Infer the IR type a call expression evaluates to (without lowering it).
    pub fn resultType(self: CallResolver, c: *const ast.Call) TypeId {
        return self.plan(c).return_type;
    }

    /// The plan twin of lowering's `callValue`: how a call through a callable
    /// VALUE of type `ty` types. `target` names the value; a callable nominal
    /// names its own `call` instead, because that is what lowering dispatches.
    fn callableValuePlan(self: CallResolver, ty: TypeId, target: CallPlan.Target, c: *const ast.Call) ?CallPlan {
        if (lower_template.of(self.l, ty)) |tmpl| return self.templatePlan(tmpl, c);
        return switch (self.l.callableShapeOf(ty) orelse return null) {
            .unique => |u| .{
                .kind = .closure,
                .return_type = lower_closure.formationCallResult(self.l, u, c.args),
                .target = target,
                .prepends_ctx = self.l.implicit_ctx_enabled,
            },
            .nominal => |cn| .{
                .kind = .callable_nominal,
                .return_type = cn.ret,
                .target = .{ .named = cn.qualified },
                .prepends_receiver = true,
            },
            .closure => |ci| .{
                .kind = .closure,
                .return_type = ci.ret,
                .target = target,
                .prepends_ctx = self.l.implicit_ctx_enabled,
            },
            .fn_ptr => |fi| .{
                .kind = .fn_pointer,
                .return_type = fi.ret,
                .target = target,
                .prepends_ctx = self.l.implicit_ctx_enabled and !fi.call_conv.isC(),
            },
        };
    }

    fn templatePlan(self: CallResolver, tmpl: lower_template.Template, c: *const ast.Call) CallPlan {
        return .{
            .kind = .generic_fn,
            .return_type = self.l.genericResolver().inferReturn(tmpl.decl, c, self.l.local_templates.get(tmpl.name)),
            .target = .{ .named = tmpl.name },
            .expands_defaults = defaultsFor(tmpl.decl, c.args.len),
        };
    }

    fn localCallablePlan(self: CallResolver, name: []const u8, c: *const ast.Call) ?CallPlan {
        const scope = self.l.scope orelse return null;
        const binding = scope.lookupPtr(name) orelse return null;
        return self.callableValuePlan(self.l.narrowedType(c.callee, self.l.bindingType(binding)), .{ .named = name }, c);
    }

    /// Classify a call: pick the dispatch kind / target / variant and derive
    /// the result type and prepend / default-expansion properties. The single
    /// source of truth for "what kind of call is this?".
    pub fn plan(self: CallResolver, c: *const ast.Call) CallPlan {
        if (c.callee.data == .identifier) {
            const bare_name = c.callee.data.identifier.name;
            // Resolve local function name (bare → mangled) and UFCS aliases
            const name = blk: {
                const scoped = if (self.l.scope) |scope| scope.lookupFn(bare_name) orelse bare_name else bare_name;
                if (self.l.ufcsAliasTarget(bare_name)) |target| {
                    break :blk if (self.l.scope) |scope| scope.lookupFn(target) orelse target else target;
                }
                break :blk scoped;
            };
            if (lower_template.named(self.l, bare_name)) |tmpl| return self.templatePlan(tmpl, c);
            if (contracts.isTypeConstructor(bare_name)) {
                return refl(bare_name, .type_value);
            }
            if (Lowering.resolveBuiltin(bare_name)) |bid| {
                const rt: TypeId = switch (bid) {
                    .math_sqrt,
                    .math_abs,
                    .math_floor,
                    .math_ceil,
                    .math_trunc,
                    .math_round,
                    .math_copysign,
                    .math_fma,
                    .math_sin,
                    .math_cos,
                    .math_tan,
                    .math_asin,
                    .math_acos,
                    .math_atan,
                    .math_atan2,
                    .math_exp,
                    .math_exp2,
                    .math_log,
                    .math_log2,
                    .math_log10,
                    .math_pow,
                    .math_saturating_add,
                    .math_saturating_sub,
                    => if (c.args.len >= 1) self.l.inferExprType(c.args[0]) else .unresolved,
                    .math_add_overflow,
                    .math_sub_overflow,
                    .math_mul_overflow,
                    => blk: {
                        if (c.args.len < 1) break :blk .unresolved;
                        const inner = self.l.inferExprType(c.args[0]);
                        if (inner == .unresolved) break :blk .unresolved;
                        break :blk self.l.module.types.internProduct(&.{ inner, .bool }, null);
                    },
                    .@"@sizeOf", .@"@alignOf", .bit_leading_zeros, .bit_trailing_zeros, .bit_count_ones => .i64,
                    .bit_byte_swap, .bit_reverse, .bit_rotate_left, .bit_rotate_right => if (c.args.len >= 1) self.l.inferExprType(c.args[0]) else .unresolved,
                    .simd_mask => if (c.args.len == 1) self.l.bitMaskType(self.l.inferExprType(c.args[0])) orelse .unresolved else .unresolved,
                    .simd_select => if (c.args.len >= 2) self.l.inferExprType(c.args[1]) else .unresolved,
                    .simd_min, .simd_max => if (c.args.len >= 1) self.l.inferExprType(c.args[0]) else .unresolved,
                    .simd_reduce_add, .simd_reduce_min, .simd_reduce_max => if (c.args.len == 1) self.l.vectorElemType(self.l.inferExprType(c.args[0])) orelse .unresolved else .unresolved,
                    else => .unresolved,
                };
                return .{ .kind = .builtin, .return_type = rt, .target = .{ .builtin = bid } };
            }
            // `@unbox(T, v)` types as `T` and `@inner(v)` as the interned
            // `?any` — shapes the registry's fixed `ret` cannot carry.
            if (std.mem.eql(u8, bare_name, "@inner")) {
                return refl(bare_name, self.l.module.types.optionalOf(.any));
            }
            if (std.mem.eql(u8, bare_name, "@unbox") or std.mem.eql(u8, bare_name, "@variant")) {
                const target = if (c.args.len >= 2 and self.l.isStaticTypeArg(c.args[0]))
                    self.l.resolveTypeArg(c.args[0])
                else
                    TypeId.unresolved;
                return refl(bare_name, target);
            }
            // `@convert(T, v)` and `@reinterpret(T, v)` type as `T`; `@tag(v)`
            // as the enum's tag type, or `any` for a boxed `v`.
            if (std.mem.eql(u8, bare_name, "@convert")) {
                const target = if (c.args.len >= 2 and self.l.isStaticTypeArg(c.args[0]))
                    self.l.resolveTypeArg(c.args[0])
                else
                    TypeId.unresolved;
                return refl(bare_name, target);
            }
            if (std.mem.eql(u8, bare_name, "@reinterpret") or std.mem.eql(u8, bare_name, "@simdSplat")) {
                const target = if (c.args.len == 2 and self.l.isStaticTypeArg(c.args[0]))
                    self.l.resolveTypeArg(c.args[0])
                else
                    TypeId.unresolved;
                return refl(bare_name, target);
            }
            if (std.mem.eql(u8, bare_name, "@tag")) {
                const vt = if (c.args.len == 1) self.l.inferExprType(c.args[0]) else TypeId.unresolved;
                const rt: TypeId = if (vt == .any)
                    .any
                else if (!vt.isBuiltin() and self.l.module.types.get(vt) == .@"enum")
                    self.l.module.types.get(vt).@"enum".tag_type
                else
                    .unresolved;
                return refl(bare_name, rt);
            }
            if (std.mem.eql(u8, bare_name, "@field")) {
                return refl(bare_name, if (self.l.fieldProjection(c.*)) |field| field.ty else .any);
            }
            // Reflection intrinsics lower through `tryLowerReflectionCall`, not
            // the `BuiltinId` dispatch above — but a pack-fn caller still needs
            // their result type to mangle with the right tag. The registry owns
            // that type, so this asks it rather than restating the list.
            if (intrinsics.findByName(bare_name)) |id| {
                if (intrinsics.byId(id).ret) |rt| return refl(bare_name, rt);
                // A registry entry with no fixed `ret` and no computed arm above
                // falls through to the declaration, where an unbound template
                // return leaf resolves as `.unresolved`.
            }
            // Keywords: bare names the compiler recognizes with no declaration, so
            // the registry has nothing to say about them.
            if (std.mem.eql(u8, bare_name, "__interp_print_frames")) return refl(bare_name, .void);
            if (std.mem.eql(u8, bare_name, "__trace_resolve_frame"))
                return refl(bare_name, self.l.traceFrameType() orelse .unresolved);
            // Bare same-name flat collision: route through the ONE
            // author producer `selectedFreeAuthor` so `plan` types the call as the
            // SAME author the lowering call-path binds — the two cannot
            // disagree. `.ambiguous` / `.none` fall through to the first-wins
            // path below, byte-for-byte; `.not_callable` means the visible
            // author is a value, so the name-keyed function arms below must not
            // answer for it.
            var author_declines = false;
            switch (self.selectedFreeAuthor(c)) {
                .func => |sf| {
                    if (sf.decl.type_params.len > 0) return .{
                        .kind = .generic_fn,
                        .return_type = self.l.genericResolver().inferGenericReturnType(sf.decl, c),
                        .target = .{ .selected = sf },
                        .expands_defaults = defaultsFor(sf.decl, c.args.len),
                    };
                    return .{
                        .kind = .direct_fn,
                        .return_type = self.plainReturn(sf.decl, .caller),
                        .target = .{ .selected = sf },
                        .expands_defaults = defaultsFor(sf.decl, c.args.len),
                    };
                },
                .not_callable => author_declines = true,
                .ambiguous, .none => {},
            }
            // A callable local shadows any same-named module fn: lowering
            // dispatches through the LOCAL, so typing binds it before the
            // name-keyed arms or the two disagree on the callee.
            if (self.l.callableLocalShadow(bare_name)) {
                if (self.localCallablePlan(bare_name, c)) |p| return p;
            }
            if (!author_declines) {
                // Generic function — infer return type via type bindings.
                if (self.l.program_index.lookup(.function, name)) |fd| {
                    if (fd.type_params.len > 0) {
                        return .{
                            .kind = .generic_fn,
                            .return_type = self.l.genericResolver().inferGenericReturnType(fd, c),
                            .target = .{ .named = name },
                            .expands_defaults = defaultsFor(fd, c.args.len),
                        };
                    }
                }
                // Declared (lowered) function — return type from its signature.
                if (self.l.resolveFuncByName(name)) |fid| {
                    const func = &self.l.module.functions.items[@intFromEnum(fid)];
                    return .{
                        .kind = .direct_fn,
                        .return_type = self.slotReturn(func.ret, name),
                        .target = .{ .func = fid },
                        .prepends_ctx = func.has_implicit_ctx,
                        .expands_defaults = if (self.l.program_index.lookup(.function, name)) |fd| defaultsFor(fd, c.args.len) else false,
                    };
                }
                // Not lowered yet (lazy lowering): take the return type from the
                // declared AST. A void/return-less fn is void — not an
                // `.unresolved` guess.
                if (self.l.program_index.lookup(.function, name)) |fd| {
                    return .{
                        .kind = .direct_fn,
                        .return_type = self.plainReturn(fd, .caller),
                        .target = .{ .named = name },
                        .expands_defaults = defaultsFor(fd, c.args.len),
                    };
                }
            }
            // Local callable binding — extract its return type so `try` /
            // `catch` on the call see the (possibly failable) result.
            if (self.localCallablePlan(bare_name, c)) |p| return p;
            // A module global holding a callable value. `globalValueRef` is the
            // producer lowering's `resolveGlobalRef` reads, so a global typing
            // answers for is one the call path can dispatch through.
            if (self.l.globalValueRef(bare_name)) |gi| {
                if (self.callableValuePlan(gi.ty, .{ .callable_global = gi }, c)) |p| return p;
            }
        } else if (c.callee.data == .field_access) {
            const cfa = c.callee.data.field_access;
            // `Box(i64).make(args)` — an instantiation head is a TYPE
            // receiver, so the member is a static method of that instance,
            // typed under the instance's bindings. No namespace path can
            // spell a `.call` head, so this precedes the qualified
            // classification (which reads such a head as a value receiver).
            if (self.l.genericStaticHeadMethod(cfa.object, cfa.field)) |gm| {
                return .{
                    .kind = .namespace_fn,
                    .return_type = self.l.genericInstanceMethodReturnType(gm, c.args),
                    .target = .{ .named = cfa.field },
                    .prepends_ctx = self.l.implicit_ctx_enabled,
                    .expands_defaults = defaultsFor(gm.fd, c.args.len),
                };
            }
            const qualified_call = self.classifyQualifiedCall(c);

            // Namespace-qualified free function. Resolve the COMPLETE path
            // once (`a.b.c.fn`, at arbitrary depth), before receiver typing or
            // any qualified-name compatibility map can collapse its author.
            // A value-shadowed root and an ordinary authored intermediate
            // return `.none`, leaving method/static dispatch below untouched.
            switch (qualified_call) {
                .func => |sf| return self.selectedNamespacePlan(sf, c),
                .callable_value => |cv| return self.callableValuePlan(cv.global.ty, .{ .callable_global = cv.global }, c) orelse
                    .{ .kind = .unresolved, .return_type = .unresolved },
                .non_callable, .missing, .not_visible, .ambiguous => return .{ .kind = .unresolved, .return_type = .unresolved },
                .never_qualified, .value_receiver, .type_prefix => {},
            }

            const recv_ty = if (qualified_call == .value_receiver)
                self.l.inferExprType(cfa.object)
            else
                TypeId.unresolved;
            // `value.site()` on an `@Init(T)` and `content.site()` on a build
            // block answer `?@SourceSite`; the lowering decides both on the
            // receiver's type ahead of every name-keyed path, and so does the
            // plan.
            if (std.mem.eql(u8, cfa.field, init_plan.site_method) and
                (self.l.initTargetOf(recv_ty) != null or self.l.module.types.blockSite(recv_ty) != null))
            {
                if (self.l.sourceSiteType()) |tid| return refl(cfa.field, self.l.module.types.optionalOf(tid));
            }
            // Receiver is a protocol type → protocol method dispatch. The
            // receiver may be erased directly (`P`), a view (`*P`), or the
            // optional of either (`?P` / `?*P` — the
            // lowering dispatches all four; the plan must agree or the call
            // types as unresolved and e.g. `for v.items()` refuses).
            {
                var proto_recv = recv_ty;
                if (!proto_recv.isBuiltin()) {
                    const oi = self.l.module.types.get(proto_recv);
                    if (oi == .optional) proto_recv = oi.optional.child;
                }
                if (!proto_recv.isBuiltin()) {
                    const pi2 = self.l.module.types.get(proto_recv);
                    if (pi2 == .pointer and self.l.getProtocolInfo(pi2.pointer.pointee) != null) proto_recv = pi2.pointer.pointee;
                }
                if (self.l.getProtocolInfo(proto_recv)) |proto_info| {
                    for (proto_info.methods, 0..) |m, mi| {
                        if (std.mem.eql(u8, m.name, cfa.field)) return .{
                            .kind = .protocol_dispatch,
                            .return_type = m.ret_type,
                            .target = .{ .protocol_method = @intCast(mi) },
                            .prepends_receiver = true,
                        };
                    }
                }
            }
            // Receiver is an open set (or a pointer to one) and the field names
            // a method the set requires: the call types as that method's
            // return, the way lowering dispatches it.
            {
                var set_recv = recv_ty;
                if (!set_recv.isBuiltin()) {
                    const si = self.l.module.types.get(set_recv);
                    if (si == .pointer) set_recv = si.pointer.pointee;
                }
                if (self.l.openSetOf(set_recv)) |set| {
                    if (Lowering.openSetRequiredMethod(set, cfa.field)) |m| return .{
                        .kind = .open_set_dispatch,
                        .return_type = self.l.openSetMethodReturnType(set, m),
                        .prepends_receiver = true,
                    };
                }
            }
            // Runtime-class instance method: look up the method's declared
            // return type so chained calls (e.g.
            // `UIWindow.alloc().initWithWindowScene(scene)`) resolve. The
            // method is found along the `extends =` chain, as lowering finds
            // it; the return type resolves against the receiver's class so
            // an inherited `*Self` is the receiver.
            if (self.l.receiverRuntimeClass(recv_ty)) |fcd| {
                if (self.l.findRuntimeMethodInChain(fcd, cfa.field)) |found| {
                    if (!found.method.is_static) return .{
                        .kind = .runtime_instance,
                        .return_type = self.l.resolveRuntimeMethodReturnType(fcd, found.method),
                        .target = .{ .runtime_method = .{ .name = found.method.name, .is_static = false } },
                        .prepends_receiver = true,
                    };
                }
            }
            // Struct field holding a CALLABLE value, called directly
            // (`box.run(args)` where `run: Closure(..) -> R`). Mirrors the
            // lowering dispatch (call.zig callable-field arm) which runs in the
            // value-receiver path BEFORE instance-method dispatch — so a
            // callable field shadows a same-named method, exactly as lowering
            // binds it. Without this the call typed as `.unresolved`: value
            // returns marshalled as garbage, failable returns couldn't be
            // `try`/`catch`-ed. Lowering owns the dispatch; plan only needs the
            // field's `.ret` so typing matches.
            switch (self.l.lookupField(recv_ty, cfa.field)) {
                .hit, .private => |h| if (self.callableValuePlan(h.ty, .{ .named = cfa.field }, c)) |p| return p,
                .missing => {},
            }
            // Instance method call: obj.method(args) → StructName.method.
            {
                var obj_ty = recv_ty;
                if (!obj_ty.isBuiltin()) {
                    const oi = self.l.module.types.get(obj_ty);
                    if (oi == .pointer) obj_ty = oi.pointer.pointee;
                }
                if (!obj_ty.isBuiltin()) {
                    const oi = self.l.module.types.get(obj_ty);
                    // An enum's or a union's methods are its impls'.
                    if (oi == .@"enum" or oi == .@"union") {
                        if (self.l.plainStructMethod(obj_ty, cfa.field)) |method|
                            return self.plainStructMethodPlan(method, c, true);
                    }
                    if (oi == .@"struct") {
                        // Generic-struct INSTANCE method: resolve plan-side
                        // through the SAME stamped-author reader the dispatch
                        // uses (CP-4), return type under the instance's
                        // bindings — call-result typing must work before the
                        // method has ever monomorphized (with no
                        // plan arm, a first-use `inst.method()` chain typed
                        // `.unresolved` and lowered to a silent zero).
                        {
                            const inst_name = self.l.module.types.getString(oi.@"struct".name);
                            if (self.l.genericInstanceMethod(inst_name, cfa.field)) |gm| {
                                const args = self.l.alloc.alloc(*const Node, c.args.len + 1) catch @panic("out of memory");
                                defer self.l.alloc.free(args);
                                args[0] = cfa.object;
                                @memcpy(args[1..], c.args);
                                return .{
                                    .kind = .struct_method,
                                    .return_type = self.l.genericInstanceMethodReturnType(gm, args),
                                    .target = .{ .named = cfa.field },
                                    .prepends_receiver = true,
                                    .prepends_ctx = self.l.implicit_ctx_enabled,
                                    .expands_defaults = defaultsFor(gm.fd, c.args.len + 1),
                                };
                            }
                        }
                        // Plain nominal struct: select the method from the
                        // receiver TypeId's author before consulting the
                        // global `StructName.method` compatibility map. Two
                        // namespace modules may both declare `Thing`; their
                        // distinct TypeIds must carry distinct method bodies.
                        if (self.l.plainStructMethod(obj_ty, cfa.field)) |method|
                            return self.plainStructMethodPlan(method, c, true);
                        if (!self.l.hasPlainStructAuthor(obj_ty)) {
                            const struct_name = self.l.module.types.getString(oi.@"struct".name);
                            const qualified = std.fmt.allocPrint(self.l.alloc, "{s}.{s}", .{ struct_name, cfa.field }) catch cfa.field;
                            if (self.l.resolveFuncByName(qualified)) |fid| {
                                const func = &self.l.module.functions.items[@intFromEnum(fid)];
                                return .{
                                    .kind = .struct_method,
                                    .return_type = self.slotReturn(func.ret, qualified),
                                    .target = .{ .func = fid },
                                    .prepends_receiver = true,
                                    .prepends_ctx = func.has_implicit_ctx,
                                    .expands_defaults = if (self.l.program_index.lookup(.function, qualified)) |fd| defaultsFor(fd, c.args.len + 1) else false,
                                };
                            }
                        }
                    }
                }
            }
            // Free-function UFCS: `recv.fn(args)` → `fn(recv, args)`. lowerCall
            // reaches this only when the receiver is a VALUE (the
            // `is_namespace == false` path), in which case it prepends the
            // receiver and fixes up a `*T` first param. Mirror that boundary so
            // the plan carries `prepends_receiver`, distinct from a true
            // namespace call (`pkg.fn()`), which must NOT prepend.
            if (qualified_call == .value_receiver) {
                // Free-fn dot-dispatch is OPT-IN (mirror lowerCall's gate so
                // plan and dispatch agree): only a `ufcs` alias or a fn
                // declared `name :: ufcs (...)` classifies as free_fn_ufcs.
                // A plain fn falls through (lowering emits the tailored
                // not-a-ufcs-function diagnostic).
                const alias_target = self.l.ufcsAliasTarget(cfa.field);
                const eff_field = alias_target orelse cfa.field;
                const ufcs_fd = self.l.ufcsFunction(eff_field);
                const opted_in = alias_target != null or (ufcs_fd != null and ufcs_fd.?.is_ufcs);
                if (!opted_in) return .{ .kind = .unresolved, .return_type = .unresolved };
                // Generic ufcs target: infer the return type with the
                // RECEIVER prepended so binding positions align with
                // fd.params[0] (mirrors the lowering side's eff_args).
                if (ufcs_fd) |fd0p| {
                    if (fd0p.type_params.len > 0) {
                        const eff_call_args = self.l.alloc.alloc(*ast.Node, c.args.len + 1) catch
                            return .{ .kind = .unresolved, .return_type = .unresolved };
                        eff_call_args[0] = cfa.object;
                        @memcpy(eff_call_args[1..], c.args);
                        // Typing and dispatch must use the same receiver-selected declaration.
                        const sel_args = self.l.alloc.alloc(*const ast.Node, c.args.len + 1) catch
                            return .{ .kind = .unresolved, .return_type = .unresolved };
                        sel_args[0] = cfa.object;
                        for (c.args, 0..) |a, i| sel_args[i + 1] = a;
                        var amb = false;
                        const fd = self.l.selectUfcsGenericByReceiver(eff_field, sel_args, &amb) orelse fd0p;
                        var c2 = c.*;
                        c2.args = eff_call_args;
                        return .{
                            .kind = .free_fn_ufcs,
                            .return_type = self.l.genericResolver().inferGenericReturnType(fd, &c2),
                            .target = .{ .named = eff_field },
                            .prepends_receiver = true,
                            .expands_defaults = defaultsFor(fd, c.args.len + 1),
                        };
                    }
                }
                // Value-receiver free-fn UFCS (`recv.fn(args)` → `fn(recv, args)`)
                // routes through the SAME author producer `selectedFreeAuthor` as a
                // bare call, so the planned target / return type IS the author
                // lowering dispatches — they can't disagree under a flat same-name
                // collision. Without this, the plan types the first-wins winner
                // while lowering binds the selected shadow, mis-tagging the call's
                // result (a string-typed winner over an i64 shadow boxes a raw int
                // as a string pointer → segfault).
                // `.ambiguous` / `.none` fall through to the first-wins path below,
                // unchanged.
                switch (self.selectedFreeAuthor(c)) {
                    .func => |sf| return .{
                        .kind = .free_fn_ufcs,
                        .return_type = self.plainReturn(sf.decl, .caller),
                        .target = .{ .selected = sf },
                        .prepends_receiver = true,
                        .expands_defaults = defaultsFor(sf.decl, c.args.len + 1),
                    },
                    .ambiguous, .not_callable, .none => {},
                }
                if (self.l.resolveFuncByName(eff_field)) |fid| {
                    const func = &self.l.module.functions.items[@intFromEnum(fid)];
                    return .{
                        .kind = .free_fn_ufcs,
                        .return_type = self.slotReturn(func.ret, eff_field),
                        .target = .{ .func = fid },
                        .prepends_receiver = true,
                        .prepends_ctx = func.has_implicit_ctx,
                        .expands_defaults = if (ufcs_fd) |fd| defaultsFor(fd, c.args.len + 1) else false,
                    };
                }
                if (ufcs_fd) |bfd| {
                    return .{
                        .kind = .free_fn_ufcs,
                        .return_type = self.plainReturn(bfd, .caller),
                        .target = .{ .named = eff_field },
                        .prepends_receiver = true,
                        .expands_defaults = defaultsFor(bfd, c.args.len + 1),
                    };
                }
            }

            // Type.variant(args) — qualified construction; runtime static; or a
            // qualified namespace function. Reached for namespace / type
            // prefixes (and inert for value receivers handled above).
            const head_ty: ?TypeId = switch (self.l.staticStructHead(cfa.object)) {
                .resolved => |owner_ty| head: {
                    if (self.l.plainStructMethod(owner_ty, cfa.field)) |method|
                        return self.plainStructMethodPlan(method, c, false);
                    if (self.l.methodSetIsKnown(owner_ty))
                        return .{ .kind = .unresolved, .return_type = .unresolved };
                    break :head owner_ty;
                },
                .ambiguous, .not_visible => return .{ .kind = .unresolved, .return_type = .unresolved },
                .none => null,
            };
            // A qualified head (`ns.Shape.circle(…)`) names its enum here alone.
            if (head_ty) |ty| {
                if (!ty.isBuiltin() and self.l.module.types.get(ty) == .@"enum") return .{
                    .kind = .enum_construct,
                    .return_type = ty,
                    .target = .{ .constructed = ty },
                    .variant = self.l.resolveVariantIndex(ty, cfa.field),
                };
            }
            // Runtime-class static method: `Alias.static_method(args)`.
            if (self.l.findRuntimeClassMethod(cfa.object, cfa.field)) |found| return .{
                .kind = .runtime_static,
                .return_type = self.l.resolveRuntimeMethodReturnType(found.fcd, found.method),
                .target = .{ .runtime_method = .{ .name = found.method.name, .is_static = true } },
            };
            const type_name = switch (cfa.object.data) {
                .identifier => |id| id.name,
                .type_expr => |te| te.name,
                else => null,
            };
            if (type_name) |tn| {
                const type_name_id = self.l.module.types.internString(tn);
                if (head_ty orelse self.l.module.types.findByName(type_name_id)) |ty| {
                    const ti = self.l.module.types.get(ty);
                    if (ti == .@"enum") return .{
                        .kind = .enum_construct,
                        .return_type = ty,
                        .target = .{ .constructed = ty },
                        .variant = self.l.resolveVariantIndex(ty, cfa.field),
                    };
                }
                // Qualified function call. `resolveFuncByName` only finds
                // ALREADY-LOWERED functions; namespace imports are typically
                // lowered lazily on demand, so a fresh `pkg.hello()` call site
                // may resolve through `fn_ast_map` first. Without this, the
                // call's return type silently falls through to `.unresolved`
                // and any pack-fn caller (e.g. `print("{}\n", pkg.hello())`)
                // mangles the arg, mis-tagging the actual string in the Any box.
                const qualified = std.fmt.allocPrint(self.l.alloc, "{s}.{s}", .{ tn, cfa.field }) catch cfa.field;
                if (self.l.resolveFuncByName(qualified)) |fid| {
                    const func = &self.l.module.functions.items[@intFromEnum(fid)];
                    return .{
                        .kind = .namespace_fn,
                        .return_type = self.slotReturn(func.ret, qualified),
                        .target = .{ .func = fid },
                        .prepends_ctx = func.has_implicit_ctx,
                        .expands_defaults = if (self.l.program_index.lookup(.function, qualified)) |fd| defaultsFor(fd, c.args.len) else false,
                    };
                }
                if (self.l.program_index.lookup(.function, qualified)) |qfd| {
                    // Generic callee: the declared return type is the unbound
                    // `T` stub — infer through the call's bindings, exactly
                    // like the bare-identifier path above.
                    if (qfd.type_params.len > 0) return .{
                        .kind = .generic_fn,
                        .return_type = self.l.genericResolver().inferGenericReturnType(qfd, c),
                        .target = .{ .named = qualified },
                        .expands_defaults = defaultsFor(qfd, c.args.len),
                    };
                    return .{
                        .kind = .namespace_fn,
                        .return_type = self.plainReturn(qfd, .callee),
                        .target = .{ .named = qualified },
                        .expands_defaults = defaultsFor(qfd, c.args.len),
                    };
                }
                // Namespace aliases sometimes register the function under its
                // bare name (matches `lowerCall`'s effective-name resolution).
                if (self.l.program_index.lookup(.function, cfa.field)) |bfd| {
                    if (bfd.type_params.len > 0) return .{
                        .kind = .generic_fn,
                        .return_type = self.l.genericResolver().inferGenericReturnType(bfd, c),
                        .target = .{ .named = cfa.field },
                        .expands_defaults = defaultsFor(bfd, c.args.len),
                    };
                    // `bfd` was found by its BARE name (a re-exported alias —
                    // `make :: inner.make` — registers the callee under `make`,
                    // not under the facade-qualified `facade.make`). The
                    // qualified spelling may select no declaration of its own,
                    // and pinning the return type to a null source would fall
                    // back to the CALL SITE's context — wrongly rejecting a
                    // return type (e.g. a `(Thing, !E)` multi-return whose
                    // `Thing` is bare-visible only inside the callee's module)
                    // as "not visible". The authoritative defining module is
                    // `bfd`'s own source.
                    return .{
                        .kind = .namespace_fn,
                        .return_type = self.plainReturn(bfd, .callee),
                        .target = .{ .named = cfa.field },
                        .expands_defaults = defaultsFor(bfd, c.args.len),
                    };
                }
            }
        } else if (c.callee.data == .lambda) {
            // An immediately-invoked lambda carries its callable signature in
            // the lambda expression itself.  Type the call from that closure
            // instead of leaving a module-level `@run` const `.unresolved`
            // until global emission.
            const callee_ty = self.l.inferExprType(c.callee);
            if (!callee_ty.isBuiltin()) {
                const info = self.l.module.types.get(callee_ty);
                if (info == .closure) {
                    return .{ .kind = .closure, .return_type = info.closure.ret };
                }
            }
        } else if (c.callee.data == .enum_literal) {
            // A target-typed `.method(args)` on a plain struct is the static
            // method shorthand twin of `Type.method(args)`. Select it by the
            // target's nominal TypeId before treating the spelling as an enum
            // variant, so planning and lowering agree on both the body and
            // result type under same-name struct collisions.
            if (self.l.target_type) |tgt| {
                if (self.l.plainStructMethod(tgt, c.callee.data.enum_literal.name)) |method|
                    return self.plainStructMethodPlan(method, c, false);
                if (self.l.hasPlainStructAuthor(tgt))
                    return .{ .kind = .unresolved, .return_type = .unresolved };
            }
            // .Variant(args) — dot-shorthand construction. Result type is
            // whatever target type is in scope; absent one it stays unresolved.
            const rt = self.l.target_type orelse .unresolved;
            var variant: ?u32 = null;
            if (self.l.target_type) |tgt| {
                if (!tgt.isBuiltin()) {
                    const ti = self.l.module.types.get(tgt);
                    if (ti == .@"enum")
                        variant = self.l.resolveVariantIndex(tgt, c.callee.data.enum_literal.name);
                }
            }
            return .{
                .kind = .enum_shorthand,
                .return_type = rt,
                .target = if (variant != null) .{ .constructed = rt } else .none,
                .variant = variant,
            };
        }
        // Every other callee shape lowers as an expression, where any callable
        // value — including a nominal carrying `impl (sig) for T` — is called.
        switch (c.callee.data) {
            .identifier, .field_access, .enum_literal => {},
            else => if (self.callableValuePlan(self.l.inferExprType(c.callee), .none, c)) |p| return p,
        }
        return .{ .kind = .unresolved, .return_type = .unresolved };
    }

    /// THE single producer of the bare / value-UFCS same-name call author
    /// verdict. Both `plan` (typing, via its `.selected` arm) and
    /// `lowerCall` (default expansion / param typing / dispatch) consume THIS one
    /// result, so they can never pick different same-name authors for the same
    /// call. Side-effect-free: it consults ONLY the author selector
    /// (`selectCallableAuthor`) — never return-type inference or type-arg
    /// resolution — so `lowerCall` can compute it eagerly without emitting a
    /// premature diagnostic the full `plan` would (e.g. `cast(type)`'s type-arg).
    ///
    /// - identifier callee: a bare call, which dispatches every sx-bodied shape
    ///   (plain, generic, comptime, pack) from the declaration itself, so all
    ///   four are selectable. The gate mirrors `plan`/`lowerCall` — a builtin, a
    ///   scope-mangled / UFCS-aliased name, or a locally-shadowed name is never
    ///   a same-name free-fn collision → `.none`.
    /// - field-access callee with a VALUE receiver: a free-function UFCS
    ///   (`recv.fn(args)`), whose generic / pack shapes are dispatched by the
    ///   receiver-matching UFCS path — so only plain free authors are selected
    ///   here. A namespace / type prefix receiver → `.none`. The
    ///   verdict over-selects a struct-method / protocol / extern call whose
    ///   field happens to name a free fn, but those dispatch BEFORE the free-fn
    ///   UFCS path in both `plan` and `lowerCall`, so the verdict is consumed only
    ///   when the call truly is a free-fn UFCS.
    pub fn selectedFreeAuthor(self: CallResolver, c: *const ast.Call) Lowering.BareCallee {
        const caller_file = self.l.current_source_file orelse return .none;
        switch (c.callee.data) {
            .identifier => |id| {
                const bare_name = id.name;
                if (Lowering.resolveBuiltin(bare_name) != null) return .none;
                const scoped = if (self.l.scope) |scope| scope.lookupFn(bare_name) orelse bare_name else bare_name;
                const name = if (self.l.ufcsAliasTarget(bare_name)) |target|
                    (if (self.l.scope) |scope| scope.lookupFn(target) orelse target else target)
                else
                    scoped;
                if (!std.mem.eql(u8, name, bare_name)) return .none;
                if (self.l.scope) |scope| if (scope.lookup(bare_name) != null) return .none;
                return self.l.selectCallableAuthor(bare_name, self.l.environmentForSource(caller_file).?, .all);
            },
            .field_access => |cfa| {
                if (!self.objectIsValue(cfa.object)) return .none;
                return self.l.selectCallableAuthor(cfa.field, self.l.environmentForSource(caller_file).?, .non_generic);
            },
            else => return .none,
        }
    }

    fn terminalSpan(callee: *const Node, member: []const u8) ast.Span {
        const width: u32 = @intCast(@min(member.len, callee.span.end -| callee.span.start));
        return .{ .start = callee.span.end - width, .end = callee.span.end };
    }

    pub fn pathSliceSpan(callee: *const Node, path: []const u8, part: []const u8) ast.Span {
        const off = @intFromPtr(part.ptr) - @intFromPtr(path.ptr);
        const logical_end = @min(path.len, off + part.len);
        const source_width: usize = callee.span.end -| callee.span.start;
        return .{
            .start = callee.span.start,
            .end = callee.span.start + @as(u32, @intCast(@min(source_width, logical_end))),
        };
    }

    fn selectedGlobal(self: CallResolver, sel: Lowering.QualifiedMember) ?program_index.GlobalInfo {
        if (self.l.authorGlobal(sel.author)) |g| return g;
        // Duplicate extern declarations may intentionally share the one
        // registered symbol.  The raw selected author still proves that this
        // fallback denotes the same global domain, rather than a same-spelled
        // value from another module.
        if (sel.author.raw == .var_decl)
            return self.l.program_index.lookup(.global, sel.member);
        return null;
    }

    fn selectedObjectIsValue(self: CallResolver, sel: Lowering.QualifiedMember) bool {
        return switch (sel.author.raw) {
            .var_decl => true,
            .const_decl => self.l.program_index.get(.module_const, sel.author.id) != null,
            else => false,
        };
    }

    /// Classify a possibly-qualified call before any signature consumer or
    /// receiver inference.  Runtime/lexical roots own the value domain first;
    /// only then may a namespace path select an exact declaration.  A selected
    /// terminal declaration is authoritative even when it is not callable.
    pub fn classifyQualifiedCall(self: CallResolver, c: *const ast.Call) QualifiedCall {
        if (c.callee.data != .field_access) return .never_qualified;
        const fa = c.callee.data.field_access;
        if (fa.object.data == .type_expr) {
            // Reserved type spellings parse as `.type_expr` even when an
            // invalid value binding with that spelling exists. The semantic
            // pass owns the reserved-name diagnostic, but call planning must
            // still honor the lexical value long enough to avoid a bogus
            // namespace/static arity cascade (`i8.update(7)`).
            if (self.l.scope) |scope| {
                if (scope.lookup(fa.object.data.type_expr.name) != null) return .value_receiver;
            }
            return .type_prefix;
        }

        const path = self.l.qualifiedTypeName(c.callee) orelse return .value_receiver;
        const root_end = std.mem.indexOfScalar(u8, path, '.') orelse {
            self.l.alloc.free(path);
            return .value_receiver;
        };
        const root = path[0..root_end];
        if (self.l.identifierBindsVisibleValue(root)) {
            self.l.alloc.free(path);
            return .value_receiver;
        }

        // Runtime classes have their own declaration/type domain: the
        // source-visible runtime-class registration is positive proof of a
        // type/static receiver and must win before terminal-name UFCS fallback
        // (`Cls.alloc` must never bind std.mem.alloc).
        if (self.l.program_index.contains(.runtime_class, root) and self.l.isNameVisible(root)) {
            self.l.alloc.free(path);
            return .type_prefix;
        }

        // Remember a root which is a namespace somewhere in the program but
        // is not carried into this source. If no visible type/static head wins
        // below, this is a terminal visibility error — not evidence that the
        // spelling is a runtime receiver whose terminal may UFCS-cross-bind.
        const hidden_alias: ?[]const u8 = switch (self.l.namespaceAliasVerdict(root)) {
            .none => if (self.l.aliasDeclaredAnywhere(root))
                (self.l.alloc.dupe(u8, root) catch @panic("out of memory while retaining hidden namespace diagnostic"))
            else
                null,
            .target, .ambiguous => null,
        };
        const hidden_span = pathSliceSpan(c.callee, path, root);

        switch (self.l.qualifiedMemberVerdict(path)) {
            .selected => |sel| {
                if (self.l.selectedFunction(sel)) |fd| {
                    self.l.alloc.free(path);
                    return .{ .func = .{
                        .decl = fd,
                        .source = fd.body.source_file orelse sel.author.source,
                    } };
                }
                if (self.selectedGlobal(sel)) |global| {
                    if (self.l.callableSigOf(global.ty) != null) {
                        self.l.alloc.free(path);
                        return .{ .callable_value = .{ .global = global, .member = fa.field } };
                    }
                }
                self.l.alloc.free(path);
                return .{ .non_callable = .{ .member = fa.field, .span = terminalSpan(c.callee, fa.field) } };
            },
            .missing => |m| {
                // Failure names borrow `path`; retain this diagnostic-sized
                // allocation for the lowering lifetime.
                return .{ .missing = .{
                    .namespace = m.namespace,
                    .member = m.member,
                    .span = pathSliceSpan(c.callee, path, m.member),
                } };
            },
            .ambiguous => |alias| {
                return .{ .ambiguous = .{
                    .alias = alias,
                    .span = pathSliceSpan(c.callee, path, alias.name),
                } };
            },
            .not_qualified => {},
        }
        self.l.alloc.free(path);

        // The full path stopped at an ordinary authored member.  Classify the
        // complete receiver prefix: an exact global/const remains a runtime
        // value; a nominal head remains a static/type prefix.
        const object_path = self.l.qualifiedTypeName(fa.object) orelse return .value_receiver;
        switch (self.l.qualifiedMemberVerdict(object_path)) {
            .selected => |sel| {
                const is_value = self.selectedObjectIsValue(sel);
                self.l.alloc.free(object_path);
                if (is_value) return .value_receiver;
                return switch (self.l.staticStructHead(fa.object)) {
                    .resolved, .ambiguous, .not_visible => .type_prefix,
                    .none => .type_prefix,
                };
            },
            .missing => |m| return .{ .missing = .{
                .namespace = m.namespace,
                .member = m.member,
                .span = pathSliceSpan(fa.object, object_path, m.member),
            } },
            .ambiguous => |alias| return .{ .ambiguous = .{
                .alias = alias,
                .span = pathSliceSpan(fa.object, object_path, alias.name),
            } },
            .not_qualified => self.l.alloc.free(object_path),
        }
        return switch (self.l.staticStructHead(fa.object)) {
            .resolved, .ambiguous, .not_visible => .type_prefix,
            .none => if (hidden_alias) |alias|
                .{ .not_visible = .{ .alias = alias, .span = hidden_span } }
            else
                .value_receiver,
        };
    }

    fn refl(name: []const u8, rt: TypeId) CallPlan {
        return .{ .kind = .reflection, .return_type = rt, .target = .{ .named = name } };
    }

    /// The return a call to the declared slot named `name` types as.
    fn slotReturn(self: CallResolver, ret: TypeId, name: []const u8) TypeId {
        if (ret != .unresolved) return ret;
        const fd = self.l.program_index.lookup(.function, name) orelse return ret;
        return self.l.returnOfSlot(fd, ret);
    }

    /// Where a callee's written return resolves: the call's context, or the
    /// callee's own module.
    const WrittenIn = enum { caller, callee };

    /// The return a call to `fd`, a function with no type parameters written
    /// at module level, types as before it lowers: its written return with the
    /// channel a bare `!` converged to, or the routine's answer. Both are read
    /// under `fd`'s own substitution, which binds nothing, not under that of
    /// the instance the call is typed in.
    fn plainReturn(self: CallResolver, fd: *const ast.FnDecl, written_in: WrittenIn) TypeId {
        const pin = Lowering.SubstitutionPin.enter(self.l, module_level);
        defer pin.restore();
        const rt = self.l.writtenReturn(fd) orelse return self.l.returnOfCallee(fd);
        return self.l.withInferredChannel(fd, switch (written_in) {
            .caller => self.l.resolveType(rt),
            .callee => self.l.resolveTypeInEnvironment(self.l.functionEnvironment(fd), rt),
        });
    }

    /// Build a namespace-call plan exclusively from the selected declaration.
    /// No process-global name lookup is permitted here: the exact author drives
    /// result typing, implicit-context ABI and default availability.
    fn selectedNamespacePlan(self: CallResolver, sf: Lowering.SelectedFunc, c: *const ast.Call) CallPlan {
        const fd = sf.decl;
        const ret_ty: TypeId = if (fd.type_params.len > 0)
            self.l.genericResolver().inferGenericReturnType(fd, c)
        else if (self.l.declFuncId(fd)) |fid|
            self.l.returnOfSlot(fd, self.l.module.functions.items[@intFromEnum(fid)].ret)
        else
            self.plainReturn(fd, .callee);
        const has_ctx = if (self.l.declFuncId(fd)) |fid|
            self.l.module.functions.items[@intFromEnum(fid)].has_implicit_ctx
        else
            self.l.funcWantsImplicitCtx(fd);
        return .{
            .kind = if (fd.type_params.len > 0) .generic_fn else .namespace_fn,
            .return_type = ret_ty,
            .target = .{ .selected = sf },
            .prepends_ctx = has_ctx,
            .expands_defaults = defaultsFor(fd, c.args.len),
        };
    }

    /// Build the typing half of a nominally-selected plain-struct method call.
    /// Concrete methods already have a decl-identity FuncId whose signature was
    /// resolved in the author's source. Generic methods infer with the receiver
    /// prepended, matching the lowering-side binding shape.
    fn plainStructMethodPlan(self: CallResolver, method: Lowering.PlainStructMethod, c: *const ast.Call, prepends_receiver: bool) CallPlan {
        const fd = method.fd;
        const ret_ty: TypeId = if (fd.type_params.len > 0) blk: {
            // GenericResolver builds argument-derived bindings in the CALLER's
            // visibility context and pins only the declared return type to the
            // callee. Pinning this whole operation to the callee would make a
            // caller-owned argument resolve through the wrong module.
            break :blk if (!prepends_receiver)
                self.l.genericResolver().inferGenericReturnType(fd, c)
            else infer: {
                const fa = c.callee.data.field_access;
                const eff_args = self.l.alloc.alloc(*ast.Node, c.args.len + 1) catch break :infer TypeId.unresolved;
                eff_args[0] = fa.object;
                @memcpy(eff_args[1..], c.args);
                var c2 = c.*;
                c2.args = eff_args;
                break :infer self.l.genericResolver().inferGenericReturnType(fd, &c2);
            };
        } else if (self.l.declFuncId(fd)) |fid|
            self.l.returnOfSlot(fd, self.l.module.functions.items[@intFromEnum(fid)].ret)
        else blk: {
            const saved = self.l.lexicalContext();
            self.l.setFunctionContext(fd);
            const ret = self.l.resolveReturnType(fd);
            self.l.restoreLexicalContext(saved);
            break :blk ret;
        };
        const has_ctx = if (self.l.declFuncId(fd)) |fid|
            self.l.module.functions.items[@intFromEnum(fid)].has_implicit_ctx
        else
            self.l.funcWantsImplicitCtx(fd);
        return .{
            .kind = if (prepends_receiver) .struct_method else .namespace_fn,
            .return_type = ret_ty,
            .target = .{ .named = self.l.plainStructMethodName(method) },
            .prepends_receiver = prepends_receiver,
            .prepends_ctx = has_ctx,
            .expands_defaults = defaultsFor(fd, c.args.len + @intFromBool(prepends_receiver)),
        };
    }

    /// True when a field-access receiver is a value (so `recv.fn(...)` is a
    /// method / UFCS call), false when it is a bare namespace / type prefix
    /// (so `pkg.fn(...)` is a namespace call). This is exactly the negation of
    /// `lowerCall`'s `is_namespace`: a non-identifier object is always a value;
    /// an identifier / type_expr is a value iff it names a local or a global.
    /// `pub` so `lowerCall` sources its namespace/value boundary here rather
    /// than re-deriving it — one definition, shared by typing and lowering.
    pub fn objectIsValue(self: CallResolver, obj: *const Node) bool {
        if (obj.data == .type_expr) {
            if (self.l.scope) |scope| {
                if (scope.lookup(obj.data.type_expr.name) != null) return true;
            }
            return false;
        }
        const path = self.l.qualifiedTypeName(obj) orelse return true;
        defer self.l.alloc.free(path);
        const root_end = std.mem.indexOfScalar(u8, path, '.') orelse path.len;
        if (self.l.identifierBindsVisibleValue(path[0..root_end])) return true;
        if (root_end == path.len) {
            return switch (self.l.namespaceAliasVerdict(path)) {
                .target, .ambiguous => false,
                .none => switch (self.l.staticStructHead(obj)) {
                    .resolved, .ambiguous, .not_visible => false,
                    .none => true,
                },
            };
        }
        return switch (self.l.qualifiedMemberVerdict(path)) {
            .selected => |sel| if (self.selectedObjectIsValue(sel))
                true
            else switch (self.l.staticStructHead(obj)) {
                .resolved, .ambiguous, .not_visible => false,
                .none => false,
            },
            .missing, .ambiguous => false,
            .not_qualified => switch (self.l.staticStructHead(obj)) {
                .resolved, .ambiguous, .not_visible => false,
                .none => true,
            },
        };
    }

    /// True when a call supplying `supplied` leading params (user args plus a
    /// prepended receiver for methods) omits a trailing param the callee
    /// defaults — i.e. lowering will splice that default in.
    fn defaultsFor(fd: *const ast.FnDecl, supplied: usize) bool {
        if (supplied >= fd.params.len) return false;
        return fd.params[supplied].default_expr != null;
    }
};
