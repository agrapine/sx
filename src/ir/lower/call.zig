const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../../ast.zig");
const contracts = @import("../../contracts.zig");
const Node = ast.Node;
const types = @import("../types.zig");
const inst_mod = @import("../inst.zig");
const intrinsics = @import("../intrinsics.zig");
const type_bridge = @import("../type_bridge.zig");
const errors = @import("../../errors.zig");
const program_index_mod = @import("../program_index.zig");
const ProtocolMethodInfo = program_index_mod.ProtocolMethodInfo;
const GlobalInfo = program_index_mod.GlobalInfo;
const CallResolver = @import("../calls.zig").CallResolver;
const init_plan = @import("init_plan.zig");
const build_block = @import("build_block.zig");
const lower_generic = @import("generic.zig");
const lower_decl = @import("decl.zig");
const lower_open_set = @import("open_set.zig");
const lower_closure = @import("closure.zig");
const lower_cpu = @import("cpu.zig");
const lower_protocol = @import("protocol.zig");
const lower_bound = @import("bound.zig");
const generics_mod = @import("../generics.zig");

const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const BlockId = inst_mod.BlockId;
const FuncId = inst_mod.FuncId;
const Function = inst_mod.Function;

const lower = @import("../lower.zig");
const Lowering = lower.Lowering;
const ParamDemand = Lowering.ParamDemand;
const SelectedFunc = Lowering.SelectedFunc;
const isTypeParamDecl = Lowering.isTypeParamDecl;
const isPackFn = Lowering.isPackFn;
const headNameOfCallee = Lowering.headNameOfCallee;
const hasComptimeParams = Lowering.hasComptimeParams;

/// Compiler-internal dispatch/monomorphization base for an exactly-selected
/// declaration.  Encode the complete source path and stable declaration
/// location/ordinal: hashes can collide, source+name alone does not distinguish
/// overload/local/synthesized declarations, and pointer text is nondeterministic.
/// A synthesized zero-span declaration must have a DeclId; otherwise there is
/// no stable identity to emit and compilation fails loudly.
fn selectedDispatchName(self: *Lowering, sf: *const SelectedFunc) []const u8 {
    const decl_id = if (self.program_index.decl_table) |dt|
        dt.declIdForRef(.{ .fn_decl = sf.decl })
    else
        null;
    if (sf.decl.name_span.start == 0 and sf.decl.name_span.end == 0 and decl_id == null)
        @panic("selected synthesized function has no stable declaration identity");

    var out = std.ArrayList(u8).empty;
    out.appendSlice(self.alloc, sf.decl.name) catch @panic("out of memory while mangling selected function");
    out.appendSlice(self.alloc, "$src$") catch @panic("out of memory while mangling selected function");
    const hex = "0123456789abcdef";
    for (sf.source) |byte| {
        out.append(self.alloc, hex[byte >> 4]) catch @panic("out of memory while mangling selected function");
        out.append(self.alloc, hex[byte & 0xf]) catch @panic("out of memory while mangling selected function");
    }
    var numeric: [96]u8 = undefined;
    const span_fragment = std.fmt.bufPrint(&numeric, "$span${d}_{d}", .{ sf.decl.name_span.start, sf.decl.name_span.end }) catch unreachable;
    out.appendSlice(self.alloc, span_fragment) catch @panic("out of memory while mangling selected function");
    if (decl_id) |id| {
        const ordinal_fragment = std.fmt.bufPrint(&numeric, "$decl${d}", .{@intFromEnum(id)}) catch unreachable;
        out.appendSlice(self.alloc, ordinal_fragment) catch @panic("out of memory while mangling selected function");
    }
    return out.toOwnedSlice(self.alloc) catch @panic("out of memory while mangling selected function");
}

/// Whether a value-receiver dot-call's object is a value the call reads: every
/// object but a `super` or runtime-class static head and a call denoting a type.
fn dotCallObjectIsValue(self: *Lowering, fa: *const ast.FieldAccess) bool {
    switch (fa.object.data) {
        .identifier => |id| {
            if (std.mem.eql(u8, id.name, "super")) return false;
            if (self.findRuntimeClassMethod(fa.object, fa.field) != null) return false;
        },
        .call => switch (self.inferExprType(fa.object)) {
            .unresolved, .type_value => return false,
            else => {},
        },
        else => {},
    }
    return true;
}

/// Whether the dispatch passes a value-receiver dot-call's object as the call's
/// first argument: a value object whose field the call does not invoke.
fn receiverIsFirstArgument(self: *Lowering, c: *const ast.Call, fa: *const ast.FieldAccess) bool {
    return dotCallObjectIsValue(self, fa) and self.callableShapeOf(self.inferExprType(c.callee)) == null;
}

/// The node a method call passes as its receiver: `p.*.m()` passes the
/// pointer itself, so mutations through `self: *T` reach its pointee.
fn methodReceiverNode(object: *const Node) *const Node {
    return if (object.data == .deref_expr) object.data.deref_expr.operand else object;
}

/// A dot-call's receiver as it evaluates: its value, or its place when the
/// method it dispatches to takes it by address.
const Receiver = union(enum) { value: Ref, place: Ref };

fn lowerReceiver(self: *Lowering, fa: *const ast.FieldAccess, args: []const *Node, sel_author: ?*SelectedFunc) Receiver {
    const node = methodReceiverNode(fa.object);
    if (receiverPlace(self, node, fa.field, args, sel_author)) |place| return .{ .place = place };
    return .{ .value = self.lowerExpr(node) };
}

/// The storage of a struct or union receiver read through a pointer or held
/// in addressable storage, when its method takes it by address; null for any
/// other receiver.
fn receiverPlace(self: *Lowering, node: *const Node, method: []const u8, args: []const *Node, sel_author: ?*SelectedFunc) ?Ref {
    const ty = self.inferExprType(node);
    if (ty.isBuiltin()) return null;
    switch (self.module.types.get(ty)) {
        .@"struct" => |st| if (st.is_protocol) return null,
        .@"union" => {},
        else => return null,
    }
    if (self.program_index.runtimeClassOf(ty) != null) return null;
    const fd = receiverMethodDecl(self, node, ty, method, args, sel_author) orelse return null;
    if (fd.params.len == 0 or fd.params[0].type_expr.data != .pointer_type_expr) return null;
    if (node.data == .field_access) {
        if (self.fieldReadRoot(&node.data.field_access)) |root| return self.fieldReadAddress(&node.data.field_access, root).ptr;
    }
    if (!self.exprHasAddressableStorage(node)) return null;
    return self.lowerExprAsPtr(node);
}

/// The declaration a dot-call on a struct or union receiver dispatches to,
/// looked up in the dispatch's order; null for an open set receiver, a pack
/// ufcs function, an ambiguous generic ufcs call, and a function lowered
/// without a declaration.
fn receiverMethodDecl(self: *Lowering, node: *const Node, ty: TypeId, method: []const u8, args: []const *Node, sel_author: ?*SelectedFunc) ?*const ast.FnDecl {
    if (openSetReceiver(self, ty) != null) return null;
    if (self.getStructTypeName(ty)) |sname| {
        if (self.genericInstanceMethod(sname, method)) |gm| return gm.fd;
        if (self.plainStructMethod(ty, method)) |m| return m.fd;
        if (!self.methodSetIsKnown(ty)) {
            const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ sname, method }) catch unreachable;
            if (self.program_index.lookup(.function, qualified)) |fd| return fd;
            if (self.resolveFuncByName(qualified) != null) return null;
        }
    }
    const alias_target = self.ufcsAliasTarget(method);
    const eff_method = alias_target orelse method;
    const ufcs_fd = self.ufcsFunction(eff_method);
    if (alias_target == null and !(ufcs_fd != null and ufcs_fd.?.is_ufcs)) return null;
    if (ufcs_fd) |fd| {
        if (isPackFn(fd)) return null;
        if (fd.type_params.len > 0) {
            const eff_args = self.alloc.alloc(*const Node, args.len + 1) catch unreachable;
            defer self.alloc.free(eff_args);
            eff_args[0] = node;
            for (args, eff_args[1..]) |a, *e| e.* = a;
            var amb = false;
            const selected = self.selectUfcsGenericByReceiver(eff_method, eff_args, &amb);
            return if (amb) null else selected orelse fd;
        }
    }
    return if (sel_author) |sf| sf.decl else ufcs_fd;
}

/// A named call's written `order` over an argument list with the receiver
/// prepended: the receiver first, then the written arguments.
fn receiverFirst(self: *Lowering, order: ?[]const usize) ?[]const usize {
    const written = order orelse return null;
    const shifted = self.alloc.alloc(usize, written.len + 1) catch unreachable;
    shifted[0] = 0;
    for (written, shifted[1..]) |k, *s| s.* = k + 1;
    return shifted;
}

/// The ufcs function a dot-call resolves to when ANY of its parameters is
/// destination-first (`$I/@Init(T)`), or null when the dot-call is anything else.
/// Answers the same questions the ufcs dispatch arm asks, in the same order — the
/// receiver's own type answers first, an alias names its target, and a generic
/// family is selected by the receiver — so a call only re-spells itself where that
/// arm would have taken it anyway.
const DestinationFirstUfcs = struct {
    fd: *const ast.FnDecl,
    name: []const u8,
};

fn destinationFirstUfcs(self: *Lowering, fa: *const ast.FieldAccess, call_args: []const *Node) ?DestinationFirstUfcs {
    const alias_target = self.ufcsAliasTarget(fa.field);
    const eff_field = alias_target orelse fa.field;
    const fd0 = self.ufcsFunction(eff_field) orelse return null;
    if (alias_target == null and !fd0.is_ufcs) return null;

    // A method the receiver's own type provides wins over a free function.
    if (receiverProvidesMethod(self, self.inferExprType(fa.object), fa.field)) return null;

    var fd = fd0;
    if (fd0.type_params.len > 0) {
        var eff_args = std.ArrayList(*const Node).empty;
        defer eff_args.deinit(self.alloc);
        eff_args.append(self.alloc, fa.object) catch return null;
        for (call_args) |a| eff_args.append(self.alloc, a) catch return null;
        var amb = false;
        if (self.selectUfcsGenericByReceiver(eff_field, eff_args.items, &amb)) |sel| {
            fd = sel;
        } else if (amb) {
            // A tie between receivers is a fact only the dot-call has: the ordinary
            // spelling would pick one silently, so the dispatch arm keeps this one
            // and reports it with the receiver in hand.
            return null;
        }
        // A family that cannot bind from this call is diagnosed better by the
        // ordinary spelling — the same message, naming the parameter it could not
        // infer — so the call is re-spelled and says it there.
        // The receiver chose an author the NAME does not: an ordinary call resolves
        // by name, so re-spelling this one would call the other declaration. The
        // dispatch arm keeps it — and cannot form the receiver there, so a case that
        // REACHES this line is a hole. Two destination-first declarations present
        // the same first-parameter shape, so the ranking above cannot separate them
        // and lands on `amb` first; that is what makes this unreachable.
        if (fd != fd0) return null;
    }
    if (fd.params.len == 0) return null;
    if (init_plan.boundTargetNode(fd.params[0].type_expr) != null)
        return .{ .fd = fd, .name = eff_field };
    // A destination-first parameter PAST the receiver re-spells only when the
    // receiver is what that first parameter takes. The name alone does not
    // settle it: the map's winner may be an unrelated declaration that happens
    // to share the name, and re-spelling for it would hand the receiver to a
    // parameter it does not fit.
    for (fd.params[1..]) |p| {
        if (init_plan.boundTargetNode(p.type_expr) == null) continue;
        if (!receiverFitsFirstParam(self, fd, self.inferExprType(fa.object))) return null;
        return .{ .fd = fd, .name = eff_field };
    }
    return null;
}

const ComptimeUfcs = union(enum) {
    none,
    ambiguous: []const u8,
    cannot_infer: []const u8,
    match: *const ast.FnDecl,
};

/// The ufcs function a dot-call resolves to when it carries comptime value
/// parameters (`$order: Order`, etc.) and is not a pack function. Like
/// `destinationFirstUfcs` and comptime struct methods, these own their own
/// AST argument evaluation and must dispatch before the ordinary arg loop.
fn comptimeUfcs(
    self: *Lowering,
    fa: *const ast.FieldAccess,
    call_args: []const *Node,
    sel_author: ?*SelectedFunc,
) ComptimeUfcs {
    const alias_target = self.ufcsAliasTarget(fa.field);
    const eff_field = alias_target orelse fa.field;
    const fd0 = if (sel_author) |sf| sf.decl else self.ufcsFunction(eff_field) orelse return .none;
    if (alias_target == null and !fd0.is_ufcs) return .none;

    // A method the receiver's own type provides wins over a free function.
    const recv_node = methodReceiverNode(fa.object);
    if (receiverProvidesMethod(self, self.inferExprType(recv_node), fa.field)) return .none;

    var fd = fd0;
    if (sel_author == null and fd0.type_params.len > 0) {
        var eff_args = std.ArrayList(*const Node).empty;
        defer eff_args.deinit(self.alloc);
        eff_args.append(self.alloc, recv_node) catch return .none;
        for (call_args) |a| eff_args.append(self.alloc, a) catch return .none;
        var amb = false;
        if (self.selectUfcsGenericByReceiver(eff_field, eff_args.items, &amb)) |sel| {
            fd = sel;
        } else if (amb) {
            if (!isPackFn(fd0) and hasComptimeParams(fd0)) return .{ .ambiguous = eff_field };
            return .none;
        } else if (!self.ufcsGenericBindsAll(fd0, eff_args.items)) {
            if (!isPackFn(fd0) and hasComptimeParams(fd0)) return .{ .cannot_infer = eff_field };
            return .none;
        }
    }
    if (isPackFn(fd) or !hasComptimeParams(fd)) return .none;
    return .{ .match = fd };
}

/// Would `recv_ty` be accepted at `fd`'s first parameter? A parameter whose
/// type is not resolvable here is left to the ordinary call to judge.
fn receiverFitsFirstParam(self: *Lowering, fd: *const ast.FnDecl, recv_ty: TypeId) bool {
    if (recv_ty == .unresolved) return false;
    const want = self.resolveTypeArg(fd.params[0].type_expr);
    if (want == .unresolved) return true;
    if (self.module.types.sameType(want, recv_ty)) return true;
    const pi = self.getProtocolInfo(want) orelse return false;
    if (!pi.isErased()) return false;
    const cname = self.resolveConcreteTypeName(recv_ty) orelse return false;
    return self.firstUnimplementedMethod(want, cname, recv_ty) == null;
}

/// A destination-first target cannot be dispatched from the fall-through arm: the
/// receiver was lowered on the way down, and that parameter takes the expression
/// rather than its value (§5.2). The dot-call spelling is re-read as an ordinary
/// call BEFORE anything is lowered, so reaching a dispatch means it was not — the
/// call is refused rather than handed a receiver it cannot accept. It sits after
/// every more specific refusal this arm makes, so it shadows none of them.
fn refuseDestinationFirstDispatch(self: *Lowering, fd: *const ast.FnDecl, spelled: []const u8, recv_ty: TypeId, span: ast.Span) bool {
    if (fd.params.len == 0) return false;
    if (init_plan.boundTargetNode(fd.params[0].type_expr) == null) return false;
    if (self.diagnostics) |d| {
        const id = d.addFmtId(.err, span, "'{s}' takes its first argument unevaluated, so it cannot be dispatched on a '{s}' value", .{ spelled, self.formatTypeName(recv_ty) });
        d.addHelpFmt(id, span, null, "spell it as a call ('{s}(receiver, …)') — the receiver IS that argument", .{spelled});
    }
    return true;
}

/// Does a value of `ty` answer `name` ITSELF — as a member of any kind the
/// method-call path can resolve? The gate re-spells a dot-call as a free call only
/// when this is false, so every kind the path handles has to be asked about here.
///
/// There is no single query that answers it: the path resolves members from five
/// separate registries, in arms spread across this function. The census below
/// mirrors those arms one for one, with the line each answers for — a member kind
/// added to the path without a line here is a dot-call the gate would steal.
///
///   - a CALLABLE field of that name — a closure or a function pointer — which the
///     path calls instead of dispatching a method (`o.flush()` on a `Closure()`
///     field). A field of any OTHER type is not a member call at all: the path has
///     no arm for it, so it is left to the free function exactly as a plain ufcs
///     leaves it;
///   - a method the type's own declaration carries (`plainStructMethod`);
///   - a method of a GENERIC instance, which carries a separate author stamp and
///     is intentionally absent from `plainStructMethod` (`genericInstanceMethod`);
///   - a method an `impl` contributed, keyed `<Type>.<name>` in the function map;
///   - a runtime-class member (`@JniClass` and its parallels);
///   - a protocol's method, on an erased value;
///   - a set's required method, on a set value;
///   - and any of these through a POINTER or an OPTIONAL, which the path reaches
///     by loading or narrowing first.
fn receiverProvidesMethod(self: *Lowering, ty: TypeId, name: []const u8) bool {
    if (ty == .unresolved) return false;

    // A CALLABLE field of that name: the path calls the field. A field of another
    // type has no arm at all, so declining to it would leave the call to the very
    // dispatch this gate exists to avoid.
    switch (self.lookupField(ty, name)) {
        .hit, .private => |h| if (self.callableSigOf(h.ty) != null) return true,
        .missing => {},
    }

    if (self.plainStructMethod(ty, name) != null) return true;
    if (self.getStructTypeName(ty)) |sname| {
        if (self.genericInstanceMethod(sname, name) != null) return true;
        if (!self.methodSetIsKnown(ty)) {
            const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ sname, name }) catch return true;
            if (self.program_index.lookup(.function, qualified) != null) return true;
        }
    }
    if (self.receiverRuntimeClass(ty) != null) return true;
    if (self.getProtocolInfo(ty)) |pi| {
        if (protocolHasMethod(pi, name)) return true;
    }
    if (self.openSetOf(ty)) |set| {
        if (lower_open_set.requiredMethod(set, name) != null) return true;
    }
    if (!ty.isBuiltin()) {
        const info = self.module.types.get(ty);
        if (info == .pointer) return receiverProvidesMethod(self, info.pointer.pointee, name);
        if (info == .optional) return receiverProvidesMethod(self, info.optional.child, name);
    }
    return false;
}

/// True iff every type-parameter of generic ufcs/free-fn `fd` binds to a
/// concrete (present) type given `args_ast` (receiver prepended). A param the
/// argument shapes can't pin is simply absent from the bindings map (e.g. a
/// `*Future($R)` receiver param against a `*Box(i64)` argument never binds `R`).
pub fn ufcsGenericBindsAll(self: *Lowering, fd: *const ast.FnDecl, args_ast: []const *const Node) bool {
    var b = self.genericResolver().buildTypeBindings(fd, args_ast);
    defer b.deinit();
    for (fd.type_params) |tp| {
        if (!self.genericResolver().bindsTypeArgument(tp, fd.body.source_file)) continue;
        if (b.contains(tp.name)) continue;
        // A callable binder, and the channel binder its bound introduces, are
        // decided by what the argument LOWERS to, so they discriminate no
        // overload here.
        if (callableBinderOf(fd, tp.name) != null or channelBinderOf(fd, tp.name) != null) continue;
        return false;
    }
    return true;
}

/// The parameter whose callable bound takes the callable's channel into the
/// binder `name` (`$F/() -> ($R, !$E)` for `E`).
fn channelBinderOf(fd: *const ast.FnDecl, name: []const u8) ?*const ast.Param {
    for (fd.params) |*p| {
        const bound = Lowering.callableBound(p.type_expr) orelse continue;
        const ret = bound.data.function_type_expr.return_type orelse continue;
        const fields: []const *Node = switch (ret.data) {
            .tuple_type_expr => |tt| tt.field_types,
            .return_type_expr => |rt| rt.field_types,
            else => &.{ret},
        };
        if (fields.len == 0) continue;
        const channel = fields[fields.len - 1];
        if (channel.data != .error_type_expr) continue;
        const ete = channel.data.error_type_expr;
        if (ete.binder and std.mem.eql(u8, ete.operands[0], name)) return p;
    }
    return null;
}

/// The parameter whose own function-type bound is written on `name`.
fn callableBinderOf(fd: *const ast.FnDecl, name: []const u8) ?*const ast.Param {
    for (fd.params) |*p| {
        if (Lowering.boundOnBinder(p.type_expr, name)) return p;
    }
    return null;
}

/// True if `fd`'s receiver param (`params[0]`) is a CONCRETE/structured type
/// (`*Task($R)`, `Box($R)`, `*Foo`, `[]T`, …) rather than a BARE type-parameter
/// receiver (`$T` / `T` / `*$T`) that matches ANY receiver. Used to prefer the
/// more receiver-specific overload when several same-named generic ufcs bind.
/// POINTER LAYERS ARE PEELED: a receiver's specificity is its core type, not
/// the `*` wrapper — `*Box($T)` (core `Box`, concrete) is strictly more specific
/// than `*$T` (core `$T`, bare), so the structurally-narrower overload wins
/// instead of tying.
pub fn ufcsReceiverConcrete(fd: *const ast.FnDecl) bool {
    if (fd.params.len == 0) return false;
    var te = fd.params[0].type_expr;
    while (te.data == .pointer_type_expr) te = te.data.pointer_type_expr.pointee_type;
    const bare: ?[]const u8 = switch (te.data) {
        .comptime_pack_ref => |c| c.pack_name,
        .identifier => |id| id.name,
        .type_expr => |t| t.name,
        else => null, // parameterized (Box($T)) / array / slice → concrete
    };
    if (bare) |nm| {
        for (fd.type_params) |tp| {
            if (std.mem.eql(u8, tp.name, nm)) return false; // bare `$T` receiver
        }
    }
    return true;
}

/// Rank one candidate `maybe_fd` into the running (best, best_concrete, tie)
/// selection state: skip non-(generic ufcs) and non-binding candidates; a
/// strictly more receiver-specific candidate wins outright; two distinct
/// equally-specific binders set `tie`; a less-specific one is ignored. Re-export
/// aliases (same `*FnDecl` reached twice) are deduped by identity.
fn rankUfcsCand(self: *Lowering, maybe_fd: ?*const ast.FnDecl, args_ast: []const *const Node, best: *?*const ast.FnDecl, best_concrete: *bool, tie: *bool) void {
    const fd = maybe_fd orelse return;
    if (!(fd.type_params.len > 0 and fd.is_ufcs)) return;
    if (!self.ufcsGenericBindsAll(fd, args_ast)) return;
    const concrete = ufcsReceiverConcrete(fd);
    if (best.*) |b| {
        if (b == fd) return; // same decl via a re-export — dedup
        if (concrete and !best_concrete.*) {
            best.* = fd;
            best_concrete.* = true;
            tie.* = false; // strictly more specific wins outright
        } else if (concrete == best_concrete.*) {
            tie.* = true; // two distinct equally-specific binders
        }
        // else: strictly less specific → ignore
    } else {
        best.* = fd;
        best_concrete.* = concrete;
    }
}

pub fn ufcsFunction(self: *Lowering, name: []const u8) ?*const ast.FnDecl {
    const environment = self.current_environment orelse self.environmentForSource(self.current_source_file) orelse return null;
    var resolver = self.resolver();
    const candidates = resolver.collectInContext(name, self.lookupContext(environment));
    defer self.alloc.free(candidates.flat);
    if (candidates.own) |author| {
        return if (self.callableAuthorFn(author)) |selected| selected.decl else null;
    }
    for (candidates.flat) |author| {
        if (self.callableAuthorFn(author)) |selected| return selected.decl;
    }
    return null;
}

pub fn selectUfcsGenericByReceiver(self: *Lowering, name: []const u8, args_ast: []const *const Node, ambiguous: *bool) ?*const ast.FnDecl {
    ambiguous.* = false;
    const environment = self.current_environment orelse self.environmentForSource(self.current_source_file) orelse return null;
    var resolver = self.resolver();
    const candidates = resolver.collectInContext(name, self.lookupContext(environment));
    defer self.alloc.free(candidates.flat);
    var best: ?*const ast.FnDecl = null;
    var best_concrete = false;
    var tie = false;
    if (candidates.own) |author| {
        if (self.callableAuthorFn(author)) |selected|
            rankUfcsCand(self, selected.decl, args_ast, &best, &best_concrete, &tie);
    }
    for (candidates.flat) |author| {
        if (self.callableAuthorFn(author)) |selected|
            rankUfcsCand(self, selected.decl, args_ast, &best, &best_concrete, &tie);
    }
    ambiguous.* = tie;
    return if (tie) null else best;
}

/// True when every module authoring `name` declares it `private` (and at
/// least one does). Steers the visibility-gate diagnostic: "@import the
/// module that declares it" is useless advice for a private name.
fn nameAuthoredOnlyPrivately(self: *Lowering, name: []const u8) bool {
    const decls = self.program_index.decl_table orelse return false;
    var any = false;
    var claims = decls.claimsOf(name);
    while (claims.next()) |claim| {
        const info = decls.get(claim.id);
        if (info.ref == null) continue;
        if (info.visibility != .private) return false;
        any = true;
    }
    return any;
}

/// True when `name` is bound in the current lexical scope to a CALLABLE
/// value — a fn-pointer or closure local. Such a binding shadows any
/// same-named top-level fn in call position: the call must
/// dispatch indirectly through the LOCAL, so every program-fn path — the
/// non-transitive-visibility gate, the early pack/comptime/generic
/// dispatch, and direct name dispatch — is skipped for it. Without this,
/// an importer's unrelated module-scope `h` hijacks (or the visibility
/// gate rejects) an imported module's own `h := ...; h(...)` sites.
/// A pack-element alias is excluded (the substitution path owns it), as
/// is a non-callable binding: it falls through to the program-fn paths and
/// the trailing any-binding indirect-call fallback.
/// Nearest-scope resolution: a nested local fn decl at a
/// NEARER level owns the name — `lookupNearest` walks the chain once,
/// consulting BOTH per-level namespaces, so an outer callable var never
/// beats an inner nested fn (and vice versa).
pub fn callableLocalShadow(self: *Lowering, name: []const u8) bool {
    const scope = self.scope orelse return false;
    const near = scope.lookupNearest(name) orelse return false;
    var binding = switch (near) {
        // Nested local fn is nearest: the mangled-name direct-dispatch
        // path owns the call (innermost wins) — no value shadow.
        .local_fn => return false,
        .binding => |b| b,
    };
    if (binding.alias_node != null and binding.alias_scope == null) return false;
    return self.callableSigOf(self.bindingType(&binding)) != null;
}

/// Call the function a unique lambda's env `env_addr` belongs to. The value IS
/// the env, so the address stands in for the fat pointer a `Closure` carries.
fn callUniqueLambda(self: *Lowering, template: lower_closure.UniqueLambda, env_addr: Ref, args: []Ref) Ref {
    const u = if (template.func == .formation) blk: {
        const arg_types = self.alloc.alloc(TypeId, args.len) catch unreachable;
        defer self.alloc.free(arg_types);
        for (args, arg_types) |arg, *ty| ty.* = self.builder.getRefType(arg);
        break :blk lower_closure.specializeFormationLambda(self, template, arg_types);
    } else template;
    const fid = u.func.lowered;
    coerceClosureCallArgs(self, args, u.params);
    var call_args = std.ArrayList(Ref).empty;
    defer call_args.deinit(self.alloc);
    if (self.module.functions.items[fid.index()].has_implicit_ctx) {
        call_args.append(self.alloc, self.current_ctx_ref) catch unreachable;
    }
    call_args.append(self.alloc, env_addr) catch unreachable;
    call_args.appendSlice(self.alloc, args) catch unreachable;
    const owned = self.alloc.dupe(Ref, call_args.items) catch unreachable;
    return self.builder.emit(.{ .call = .{ .callee = fid, .args = owned } }, u.ret);
}

/// Call the `call` that `impl (sig) for T` declares. The callee expression IS
/// the receiver, so the receiver fixup a method call uses decides whether `call`
/// gets it by value or by address; `recv_addr` is the receiver's storage when
/// the cell already produced it, so an lvalue callee is evaluated once.
///
/// The dispatch key is the declaration itself: `cn.qualified` is a spelled
/// `Type.call` that two same-display-name conformers share.
fn callNominal(
    self: *Lowering,
    cn: lower_protocol.CallableNominal,
    recv_node: *const Node,
    recv: Ref,
    recv_addr: ?Ref,
    recv_ty: TypeId,
    args: []const Ref,
    c: *const ast.Call,
    span: ast.Span,
) Ref {
    if (self.checkCallArity(cn.fd, cn.qualified, args.len + 1, true, span)) return self.poison(.unresolved);
    const fid = self.declFuncId(cn.fd) orelse return Ref.none;
    if (!self.lowered_fids.contains(fid)) {
        self.lowered_fids.put(fid, {}) catch @panic("out of memory");
        self.lowerFunctionBodyInto(cn.fd, fid, cn.qualified);
    }
    var call_args = std.ArrayList(Ref).empty;
    defer call_args.deinit(self.alloc);
    call_args.append(self.alloc, recv) catch unreachable;
    call_args.appendSlice(self.alloc, args) catch unreachable;
    self.appendDefaultArgs(cn.fd, &call_args, c.callee, null, null);
    const func = &self.module.functions.items[@intFromEnum(fid)];
    const ret_ty = func.ret;
    const params = func.params;
    self.fixupMethodReceiver(&call_args, func, recv_node, recv_ty, recv_addr);
    // `coerceCallArgs` can add a function to the module and invalidate `func`,
    // so its fields are read above.
    const final_args = self.prependCtxIfNeeded(func, call_args.items);
    self.coerceCallArgs(final_args, params);
    return self.builder.call(fid, final_args, ret_ty);
}

/// The callee VALUE a call dispatches through: the value itself, the address of
/// the storage holding it when the cell produced one, and where it came from —
/// which selects the arity checker that shape's diagnostics come from.
const CalleeValue = struct {
    ty: TypeId,
    /// `Ref.none` for a unique lambda's env, which is called through `addr`.
    ref: Ref,
    addr: ?Ref = null,
    node: *const Node,
    name: ?[]const u8 = null,
    origin: Origin,

    /// Which arity checker and argument coercion the value's shape uses.
    const Origin = union(enum) {
        /// A local binding: a fn pointer dispatches through its own checker.
        local: lower.Binding,
        /// A module global read by bare name, whose `*T` params take the
        /// address of a `T` argument.
        bare_global,
        /// A selected namespace member, a field, or any other expression.
        value,
    };
};

/// The value a call dispatches through, read before its arguments evaluate
/// (specs: Function Call), or null when the callee is not a value. Each
/// `lowerCall` arm that calls a value consumes this capture, so the conditions
/// here are the ones that select that arm.
fn calleeBeforeArgs(
    self: *Lowering,
    c: *const ast.Call,
    qualified: CallResolver.QualifiedCall,
    bare_author: Lowering.BareCallee,
) ?CalleeValue {
    const cv: CalleeValue = switch (c.callee.data) {
        .identifier => |id| named: {
            if (resolveBuiltin(id.name) != null) return null;
            if (self.scope) |scope| if (scope.lookupNearestBoundary(id.name)) |nb| {
                var binding = switch (nb.near) {
                    .binding => |b| b,
                    .local_fn => return null,
                };
                // A return inference's local constant has no ref: it is what it
                // is declared from.
                if (binding.constant_of) |of| {
                    binding.ty = self.inferExprType(c.callee);
                    if (self.callableShapeOf(binding.ty) == null) return null;
                    break :named .{
                        .ty = binding.ty,
                        .ref = self.inferredConstant(of, binding.constant_scope),
                        .node = c.callee,
                        .name = id.name,
                        .origin = .{ .local = binding },
                    };
                }
                const shape = self.callableShapeOf(binding.ty) orelse return null;
                // A fn-pointer pack-element alias dispatches through its substitution.
                if (shape == .fn_ptr and binding.alias_node != null) return null;
                const scoped: lower.Scope.ScopedBinding = .{ .binding = binding, .crossed = nb.crossed, .owner = nb.owner };
                const ref = if (scoped.constantOwner()) |owner|
                    self.constantAgain(owner, binding.ref, binding.ty) orelse return null
                else if (nb.crossed != .none)
                    return null
                else if (binding.is_alloca) Ref.none else binding.ref;
                break :named .{
                    .ty = binding.ty,
                    .ref = ref,
                    .addr = if (binding.is_alloca) binding.ref else null,
                    .node = c.callee,
                    .name = id.name,
                    .origin = .{ .local = binding },
                };
            };
            // A module global answers only when no function does.
            switch (bare_author) {
                .func, .ambiguous => return null,
                .not_callable => {},
                .none => {
                    const func_name = bareCalleeFnName(self, id.name);
                    if (self.program_index.contains(.function, func_name) or self.resolveFuncByName(func_name) != null) return null;
                },
            }
            const gi = self.resolveGlobalRef(id.name, c.callee.span) orelse return null;
            break :named globalCallee(self, gi, id.name, c.callee, .bare_global) orelse return null;
        },
        .field_access => |fa| field: {
            if (qualified == .callable_value) {
                const selected = qualified.callable_value;
                break :field globalCallee(self, selected.global, selected.member, c.callee, .value) orelse return null;
            }
            if (qualified != .value_receiver or !dotCallObjectIsValue(self, &fa)) return null;
            const field_ty = self.inferExprType(c.callee);
            const addr: ?Ref = switch (self.callableShapeOf(field_ty) orelse return null) {
                .unique, .nominal => if (self.isLvalueExpr(c.callee)) self.lowerExprAsPtr(c.callee) else blk: {
                    const value = self.lowerExpr(c.callee);
                    const slot = self.builder.alloca(field_ty);
                    self.builder.store(slot, value);
                    break :blk slot;
                },
                .closure, .fn_ptr => null,
            };
            break :field .{
                .ty = field_ty,
                .ref = if (addr == null) self.lowerExpr(c.callee) else Ref.none,
                .addr = addr,
                .node = c.callee,
                .name = fa.field,
                .origin = .value,
            };
        },
        .enum_literal => return null,
        else => expr: {
            // The call's destination is its result's, never the callee's.
            const saved_target = self.target_type;
            self.target_type = null;
            defer self.target_type = saved_target;
            // Unique-typed and nominal storage is written through its address,
            // so an lvalue callee is lowered as a place — ONCE. A `_{ … }` IIFE
            // infers as Closure and lowers as its env, so a Closure / fn-pointer
            // callee is classified on the LOWERED ref.
            const inferred = self.inferExprType(c.callee);
            if (self.callableShapeOf(inferred)) |shape| switch (shape) {
                .unique, .nominal => {
                    const addr: ?Ref = if (self.isLvalueExpr(c.callee)) self.lowerExprAsPtr(c.callee) else null;
                    break :expr .{
                        .ty = inferred,
                        .ref = if (addr == null) self.lowerExpr(c.callee) else Ref.none,
                        .addr = addr,
                        .node = c.callee,
                        .origin = .value,
                    };
                },
                .closure, .fn_ptr => {},
            };
            const callee_ref = self.lowerExpr(c.callee);
            break :expr .{ .ty = self.builder.getRefType(callee_ref), .ref = callee_ref, .node = c.callee, .origin = .value };
        },
    };
    if (!cv.ref.isNone() or self.uniqueLambdaOf(cv.ty) != null) return cv;
    var read = cv;
    read.ref = self.builder.load(cv.addr.?, cv.ty);
    return read;
}

/// The function name a bare callee spelling dispatches to: a ufcs alias's
/// target, and a nested local fn's mangled name.
fn bareCalleeFnName(self: *Lowering, name: []const u8) []const u8 {
    const spelled = self.ufcsAliasTarget(name) orelse name;
    return if (self.scope) |scope| scope.lookupFn(spelled) orelse spelled else spelled;
}

/// Call a callable VALUE through the one classification `callableShapeOf`
/// makes. Null when the value is not callable at all, so a cell can fall
/// through to its remaining dispatch.
fn callValue(self: *Lowering, cv: CalleeValue, c: *const ast.Call, args: []Ref, span: ast.Span) ?Ref {
    switch (self.callableShapeOf(cv.ty) orelse return null) {
        .unique => |u| {
            if (checkCallableValueArgs(self, "closure", cv.name, args, .{ .fixed = u.params.len, .pack_start = null }, c, span)) return self.poison(.unresolved);
            const env_addr = if (cv.ref.isNone())
                uniqueEnvAddress(self, cv.ty, cv.addr.?, true).?
            else
                uniqueEnvAddress(self, cv.ty, cv.ref, false).?;
            return callUniqueLambda(self, u, env_addr, args);
        },
        .nominal => |cn| return callNominal(self, cn, cv.node, cv.ref, cv.addr, cv.ty, args, c, span),
        .closure => |ci| {
            if (checkCallableValueArgs(self, "closure", cv.name, args, .{ .fixed = ci.params.len, .pack_start = ci.pack_start }, c, span)) return self.poison(.unresolved);
            const callee_ref = cv.ref;
            coerceClosureCallArgs(self, args, ci.params);
            // Closure trampolines carry `__sx_ctx` at slot 0; emit_llvm builds
            // the call as [ctx, env, user_args].
            const owned = if (self.implicit_ctx_enabled) blk: {
                const arr = self.alloc.alloc(Ref, args.len + 1) catch unreachable;
                arr[0] = self.current_ctx_ref;
                @memcpy(arr[1..], args);
                break :blk arr;
            } else self.alloc.dupe(Ref, args) catch unreachable;
            return self.builder.emit(.{ .call_closure = .{ .callee = callee_ref, .args = owned } }, ci.ret);
        },
        .fn_ptr => |fi| {
            if (cv.origin == .local) {
                if (rejectLeftoverSpreadPlaceholder(self, "a function pointer", args, c, span)) return self.poison(.unresolved);
                return indirectCallThroughLocal(self, cv.name orelse "", cv.origin.local, cv.ref, args, span);
            }
            if (checkCallableValueArgs(self, "function pointer", cv.name, args, fnPointerShape(fi), c, span)) return self.poison(.unresolved);
            const callee_ref = cv.ref;
            if (cv.origin == .bare_global) {
                coerceGlobalFnPointerArgs(self, args, fi, c);
            } else {
                coerceFnPointerCallArgs(self, args, fi);
            }
            var final_args = std.ArrayList(Ref).empty;
            defer final_args.deinit(self.alloc);
            if (self.fnPtrTypeWantsCtx(cv.ty)) final_args.append(self.alloc, self.current_ctx_ref) catch unreachable;
            final_args.appendSlice(self.alloc, args) catch unreachable;
            const owned = self.alloc.dupe(Ref, final_args.items) catch unreachable;
            return self.builder.emit(.{ .call_indirect = .{ .callee = callee_ref, .args = owned } }, fi.ret);
        },
    }
}

/// The callee a module global names, or null when the global is not callable.
/// A MUTABLE global carries its live storage, so a `call` taking `self: *T`
/// writes through the global itself; a `::` const lives in `.rodata` and is
/// called through a copy.
fn globalCallee(self: *Lowering, gi: GlobalInfo, name: []const u8, node: *const Node, origin: CalleeValue.Origin) ?CalleeValue {
    const addressed = switch (self.callableShapeOf(gi.ty) orelse return null) {
        .unique, .nominal => !self.module.globals.items[gi.id.index()].is_const,
        .closure, .fn_ptr => false,
    };
    return .{
        .ty = gi.ty,
        .ref = if (addressed) Ref.none else self.builder.emit(.{ .global_get = gi.id }, gi.ty),
        .addr = if (addressed) self.builder.emit(.{ .global_addr = gi.id }, self.module.types.ptrTo(gi.ty)) else null,
        .node = node,
        .name = name,
        .origin = origin,
    };
}

/// Argument coercion for a call through a module-global function pointer. A
/// `*T` param takes the ADDRESS of a `T` argument: an identifier naming an
/// alloca passes that storage, every other expression a copy.
fn coerceGlobalFnPointerArgs(self: *Lowering, args: []Ref, info: types.TypeInfo.FunctionInfo, c: *const ast.Call) void {
    // A tuple/pack spread expands one AST arg to N lowered args, so `c.args[ai]`
    // only aligns while `ai` is in range — a spliced element falls back to its
    // lowered ref's type.
    for (args, 0..) |*arg, ai| {
        if (ai >= info.params.len) break;
        const dst_ty = info.params[ai];
        const src_ty = self.builder.getRefType(arg.*);
        if (!dst_ty.isBuiltin()) {
            const dti = self.module.types.get(dst_ty);
            if (dti == .pointer and self.module.types.sameType(dti.pointer.pointee, src_ty) and src_ty != .void) {
                if (ai < c.args.len and c.args[ai].data == .identifier) {
                    if (self.scope) |scope| {
                        if (scope.lookup(c.args[ai].data.identifier.name)) |binding| {
                            if (binding.is_alloca) {
                                self.exposeAddress(binding);
                                arg.* = self.builder.emit(.{ .addr_of = .{ .operand = binding.ref } }, dst_ty);
                                continue;
                            }
                        }
                    }
                }
                const slot = self.builder.alloca(src_ty);
                self.builder.store(slot, arg.*);
                arg.* = slot;
                continue;
            }
        }
        arg.* = self.coerceToType(arg.*, src_ty, dst_ty);
    }
    if (info.is_c_variadic) self.promoteCVariadicArgs(args, info.params.len);
}

/// The env address behind a value of unique type `ty`: a `*$F` names one
/// directly, a binding names its own storage.
fn uniqueEnvAddress(self: *Lowering, ty: TypeId, ref: Ref, is_alloca: bool) ?Ref {
    if (self.uniqueLambdaOf(ty) != null) {
        if (is_alloca) return ref;
        const slot = self.builder.alloca(ty);
        self.builder.store(slot, ref);
        return slot;
    }
    if (ty.isBuiltin()) return null;
    const info = self.module.types.get(ty);
    if (info != .pointer or self.uniqueLambdaOf(info.pointer.pointee) == null) return null;
    return if (is_alloca) self.builder.load(ref, ty) else ref;
}

/// Indirect call through `callee_ref`, the value of a local binding (fn-pointer
/// local, or the trailing any-binding fallback). Checks arity against the
/// fn-pointer's signature (arg coercion min()-truncates, so a wrong-arity call
/// would otherwise silently drop args), coerces args to the param types, and
/// prepends the implicit ctx when the pointee signature wants it.
fn indirectCallThroughLocal(self: *Lowering, name: []const u8, binding: lower.Binding, callee_ref: Ref, args: []Ref, span: ast.Span) Ref {
    // Arity: the fn TYPE's params are user-visible (no __sx_ctx slot —
    // `fnPtrTypeWantsCtx` prepends it from the calling convention) and a
    // pack-variadic signature (`pack_start != null`) binds per call shape,
    // so it is exempt. A C-variadic tail takes whatever follows the fixed
    // prefix; every other signature is exact.
    if (!binding.ty.isBuiltin()) {
        const bti = self.module.types.get(binding.ty);
        if (bti == .function and bti.function.pack_start == null) {
            const want = bti.function.params.len;
            const exact = !bti.function.is_c_variadic;
            if (args.len < want or (exact and args.len > want)) {
                if (self.diagnostics) |d| {
                    const s: []const u8 = if (want == 1) "" else "s";
                    const verb: []const u8 = if (args.len == 1) "was" else "were";
                    const at_least: []const u8 = if (exact) "" else "at least ";
                    d.addFmt(.err, span, "'{s}' expects {s}{d} argument{s}, but {d} {s} given", .{ name, at_least, want, s, args.len, verb });
                }
                return self.poison(.unresolved);
            }
        }
    }
    const ret_ty = if (!binding.ty.isBuiltin()) blk: {
        const bti = self.module.types.get(binding.ty);
        break :blk if (bti == .function) bti.function.ret else .i64;
    } else .i64;
    // Coerce user args to the fn-pointer's param types — same as
    // the closure-value and global-fn-pointer
    // paths. The arg loop already applied implicit address-of
    // for `*T` params (resolveCallParamTypes now surfaces the
    // `.function` param types), so this completes value
    // coercions like a `?T` wrap. Without it a concrete arg to a
    // `?T` fn-ptr param reaches `call_indirect` unconverted.
    if (!binding.ty.isBuiltin()) {
        const bti = self.module.types.get(binding.ty);
        if (bti == .function) coerceFnPointerCallArgs(self, args, bti.function);
    }
    var final_args = std.ArrayList(Ref).empty;
    defer final_args.deinit(self.alloc);
    if (self.fnPtrTypeWantsCtx(binding.ty)) {
        final_args.append(self.alloc, self.current_ctx_ref) catch unreachable;
    }
    final_args.appendSlice(self.alloc, args) catch unreachable;
    const owned = self.alloc.dupe(Ref, final_args.items) catch unreachable;
    return self.builder.emit(.{ .call_indirect = .{ .callee = callee_ref, .args = owned } }, ret_ty);
}

/// Whether the callee MAY declare a slice-variadic param (`..xs: []T`).
/// Consulted by the value-spread expansion in the arg loop: an ARRAY spread
/// into a slice variadic must stay whole (the packVariadicCallArgs fast path
/// takes the array AS the slice), so expansion is skipped when this returns
/// true. Conservative: an unresolvable callee (field-access method we can't
/// name here, unknown identifier) reports true — the placeholder path then
/// keeps existing behavior (slice-variadic pass-through or an arity
/// diagnostic), never a desynced expansion.
fn calleeMayHaveVariadicParam(self: *Lowering, c: *const ast.Call, sel_author: ?*SelectedFunc, qualified_callable: ?GlobalInfo) bool {
    if (qualified_callable != null) return false;
    const fd: ?*const ast.FnDecl = blk: {
        if (sel_author) |sf| break :blk sf.decl;
        switch (c.callee.data) {
            .identifier => |id| {
                const eff = if (self.scope) |scope| scope.lookupFn(id.name) orelse id.name else id.name;
                if (self.program_index.lookup(.function, eff)) |fd| break :blk fd;
                // A local closure / fn-pointer binding has a fixed signature —
                // it can never be slice-variadic.
                if (self.scope) |scope| {
                    if (scope.lookup(id.name) != null) break :blk null;
                }
                return true; // unknown callee — stay conservative
            },
            .field_access => |fa| {
                if (self.callResolver().objectIsValue(fa.object)) {
                    const recv_ty = self.inferExprType(fa.object);
                    if (self.plainStructMethod(recv_ty, fa.field)) |method| break :blk method.fd;
                    if (self.methodSetIsKnown(recv_ty)) return true;
                } else switch (self.staticStructHead(fa.object)) {
                    .resolved => |owner_ty| {
                        if (self.plainStructMethod(owner_ty, fa.field)) |method| break :blk method.fd;
                        if (self.methodSetIsKnown(owner_ty)) return true;
                    },
                    .ambiguous, .not_visible => return true,
                    .none => {},
                }
                // Namespaced / UFCS free fn by bare member name; anything we
                // can't resolve stays conservative.
                const eff = self.ufcsAliasTarget(fa.field) orelse fa.field;
                if (self.ufcsFunction(eff)) |fd| break :blk fd;
                return true;
            },
            else => return true,
        }
    };
    const f = fd orelse return false;
    for (f.params) |p| {
        if (p.is_variadic) return true;
    }
    return false;
}

/// Whether a generic declaration parameter denotes a TYPE which must be bound
/// before the comptime body can resolve its signature/body. Comptime value
/// params (`$o: Ord`, `$n: i64`) use the value-binding machinery instead.
fn comptimeTypeParamNeedsBinding(self: *Lowering, tp: ast.StructTypeParam, source: ?[]const u8) bool {
    if (tp.is_variadic or tp.constraint.data != .type_expr) return false;
    const constraint = tp.constraint.data.type_expr.name;
    return tp.constraint.data.type_expr.namesKind() or
        self.isProtocolConstraint(constraint, source);
}

fn comptimeMethodBindingsComplete(
    self: *Lowering,
    fd: *const ast.FnDecl,
    bindings: *const std.StringHashMap(TypeId),
    span: ast.Span,
) bool {
    for (fd.type_params) |tp| {
        if (!comptimeTypeParamNeedsBinding(self, tp, fd.body.source_file) or bindings.contains(tp.name)) continue;
        if (self.diagnostics) |d|
            d.addFmt(.err, span, "cannot infer generic type parameter '{s}' for comptime method '{s}' from this call's arguments", .{ tp.name, fd.name });
        return false;
    }
    return true;
}

/// Inline a selected plain-struct comptime method through one effective AST
/// argument list. Instance calls prepend their receiver; static and
/// target-typed shorthand calls do not. The shared comptime helper stages the
/// whole list before installing any formal, so all call forms get identical
/// target typing, pointer adaptation, single evaluation, and body hygiene.
/// `order` is the written order of a named call's `call_args` positions.
fn lowerComptimePlainStructMethod(
    self: *Lowering,
    method: Lowering.PlainStructMethod,
    recv_node: ?*const Node,
    call_args: []const *Node,
    order: ?[]const usize,
    call_span: ast.Span,
) Ref {
    const fd = method.fd;
    var effective_args = std.ArrayList(*Node).empty;
    defer effective_args.deinit(self.alloc);
    if (recv_node) |receiver| effective_args.append(self.alloc, @constCast(receiver)) catch unreachable;
    effective_args.appendSlice(self.alloc, call_args) catch unreachable;

    var method_bindings: ?std.StringHashMap(TypeId) = null;
    var binding_scope: ?generics_mod.TypeBindingScope = null;
    defer {
        if (binding_scope) |*bs| bs.exit();
        if (method_bindings) |*bindings| bindings.deinit();
    }
    if (fd.type_params.len > 0) {
        method_bindings = self.genericResolver().buildTypeBindings(fd, effective_args.items);
        if (!comptimeMethodBindingsComplete(self, fd, &method_bindings.?, call_span)) return self.poison(.unresolved);
        binding_scope = generics_mod.installTypeBindings(self, method_bindings.?);
    }

    const effective_order = if (recv_node != null) receiverFirst(self, order) else order;
    const declared_values = switch (self.memberSubstitution(method.owner_ty).bindings) {
        .instance => |instance| instance.values,
        .ambient, .own => null,
    };
    return self.lowerComptimeMethodCallArgs(fd, effective_args.items, effective_order, recv_node != null, declared_values, call_span);
}

/// A type function — a `-> Type` generic declaring only `$` parameters —
/// called in value position with compile-time type arguments is the `Type`
/// its instance is; a monomorphized body cannot lower a `return struct { … }`.
fn typeFunctionCallValue(self: *Lowering, name: []const u8, fd: *const ast.FnDecl, c: *const ast.Call) ?Ref {
    if (!lower_decl.fnReturnsTypeValue(fd)) return null;
    for (fd.params) |*p| if (!isTypeParamDecl(p, fd.type_params)) return null;
    const resolver = self.genericResolver();
    for (fd.type_params, 0..) |tp, i| {
        if (i >= c.args.len) break;
        if (resolver.bindsTypeArgument(tp, fd.body.source_file) and !resolver.argBindsType(c.args[i])) return null;
    }
    const ty = self.instantiateTypeFunction(name, name, fd, c.args) orelse return null;
    if (ty == .unresolved) return self.poison(.unresolved);
    return self.builder.constType(ty);
}

pub fn lowerCall(self: *Lowering, c_in: *const ast.Call) Ref {
    self.openCall(c_in);
    defer _ = self.open_calls.pop();
    defer self.endExposedProofs();
    var c = c_in;
    // A bare reserved-type-name spelling in call position parses as a
    // `.type_expr` (e.g. `i8(4)`), but if a function of that name is in
    // scope — a backtick-declared sx fn or a `@import c` extern fn whose C
    // name collides with a reserved type spelling — it is a CALL to that
    // function. `TypeName(val)` is not a cast (casts are `cast(T, val)`), so
    // there is no ambiguity. Rewrite the callee to an identifier so the
    // normal call machinery resolves it, symmetric to the bare-value
    // reference that already resolves via scope/globals.
    //
    // Scoped to RAW provenance: only a backtick (`is_raw`) or `@import c`
    // extern fn declaration may legally carry a reserved-name spelling
    // (the decl check rejects every bare reserved-name sx fn). Refusing the
    // rewrite for a non-raw match keeps a genuine reserved type spelling a
    // type — belt-and-suspenders should any future path ever reintroduce a
    // non-raw reserved-name callee.
    if (c.callee.data == .type_expr) {
        const tname = c.callee.data.type_expr.name;
        const eff = if (self.scope) |scope| scope.lookupFn(tname) orelse tname else tname;
        const fd: ?*const ast.FnDecl = self.program_index.lookup(.function, eff) orelse
            self.program_index.lookup(.function, tname);
        if (fd) |decl| if (decl.is_raw) {
            const id_node = self.alloc.create(Node) catch unreachable;
            id_node.* = .{ .span = c.callee.span, .data = .{ .identifier = .{ .name = tname, .is_raw = true } } };
            const rewritten = self.alloc.create(ast.Call) catch unreachable;
            rewritten.* = .{ .callee = id_node, .args = c.args };
            c = rewritten;
        };
    }
    // Select an identity-bearing call author ONCE before any signature
    // consumer. Bare same-name collisions use the flat-author selector;
    // namespace calls use the arbitrary-depth qualified-member selector. The
    // two forms are mutually exclusive. Defaults, contextual argument typing,
    // specialized/generic lowering and final dispatch all consume this exact
    // `FnDecl` + source pair rather than re-looking up a collapsed global name.
    var qualified_call_verdict = self.callResolver().classifyQualifiedCall(c);
    if (c.callee.data == .field_access) {
        const fa = &c.callee.data.field_access;
        if (qualified_call_verdict == .value_receiver and receiverIsFirstArgument(self, c, fa))
            self.open_calls.items[self.open_calls.items.len - 1].receiver = fa.object;
    }
    var bare_author_verdict: Lowering.BareCallee = switch (qualified_call_verdict) {
        .never_qualified, .value_receiver => self.callResolver().selectedFreeAuthor(c),
        .type_prefix, .func, .callable_value, .non_callable, .missing, .not_visible, .ambiguous => .none,
    };
    const bare_author: ?*SelectedFunc = switch (bare_author_verdict) {
        .func => |*sf| sf,
        else => null,
    };
    const qualified_author: ?*SelectedFunc = switch (qualified_call_verdict) {
        .func => |*sf| sf,
        else => null,
    };
    const qualified_callable: ?CallResolver.CallableValue = switch (qualified_call_verdict) {
        .callable_value => |cv| cv,
        else => null,
    };
    const sel_author: ?*SelectedFunc = bare_author orelse qualified_author;
    const author_ambiguous = bare_author_verdict == .ambiguous;
    // The bare name's visible author is a VALUE: this spelling denotes that
    // declaration here, so no name-keyed function lookup may answer for it.
    const author_not_callable = bare_author_verdict == .not_callable;
    // Either verdict forbids reading a signature off the name-keyed winner
    // (`sel_author` / `fn_ast_map`).
    const author_declines = author_ambiguous or author_not_callable;

    // A proved namespace path that fails at one edge/member is terminal. Emit
    // the selector's exact failure now and do not evaluate argument side effects
    // before reporting a call which cannot exist.
    switch (qualified_call_verdict) {
        .missing => |m| {
            if (self.diagnostics) |d|
                d.addFmt(.err, m.span, "namespace '{s}' has no member '{s}'", .{ m.namespace, m.member });
            return self.poison(.unresolved);
        },
        .not_visible => |hidden| {
            if (self.diagnostics) |d|
                d.addFmt(.err, hidden.span, "namespace '{s}' is not visible; @import the module that declares it", .{hidden.alias});
            return self.poison(.unresolved);
        },
        .ambiguous => |amb| {
            if (self.diagnostics) |d|
                amb.alias.diagnose(d, amb.span);
            return self.poison(.unresolved);
        },
        .non_callable => |nc| {
            if (self.diagnostics) |d|
                d.addFmt(.err, nc.span, "cannot call '{s}' — this namespace member is not callable", .{nc.member});
            return self.poison(.unresolved);
        },
        .never_qualified, .value_receiver, .type_prefix, .func, .callable_value => {},
    }
    // Named-argument mapping (specs: Named Arguments) — rewrite
    // `f(a, name = v)` into declaration order with defaults filled, BEFORE
    // positional default expansion (a named call never reaches it: mapping
    // fills every default itself, middle holes included).
    var written_order: ?[]const usize = null;
    if (mapNamedArgs(self, c, sel_author, qualified_author != null, if (qualified_callable) |cv| cv.global else null, author_declines)) |mapped| {
        c = mapped.call;
        written_order = mapped.order;
    }
    // Expand default parameter values for bare identifier callees:
    // when the caller omits trailing positional args, fill them in
    // from the callee's `param: T = expr` declarations.
    if (self.expandCallDefaults(c, sel_author, qualified_author != null, author_declines)) |expanded| c = expanded;
    // Check reflection builtins first (before lowering args — some args are type names, not values)
    if (c.callee.data == .identifier) {
        if (contracts.isTypeConstructor(c.callee.data.identifier.name)) {
            const ty = self.resolveTypeCallWithBindings(c);
            return if (ty != .unresolved) self.builder.constType(ty) else self.poison(.unresolved);
        }
        if (self.tryLowerReflectionCall(c.callee.data.identifier.name, c)) |ref| return ref;
        // Atomic intrinsics (@atomicLoad/@atomicStore): a type arg + value args,
        // so lower them here (before generic arg lowering) like reflection calls.
        if (self.tryLowerAtomicIntrinsic(c.callee.data.identifier.name, c)) |ref| return ref;
        if (self.tryLowerVolatileIntrinsic(c.callee.data.identifier.name, c)) |ref| return ref;
        if (self.tryLowerCursorIntrinsic(c.callee.data.identifier.name, c)) |ref| return ref;
        if (self.tryLowerBitIntrinsic(c.callee.data.identifier.name, c)) |ref| return ref;
        if (self.tryLowerSimdIntrinsic(c.callee.data.identifier.name, c)) |ref| return ref;
        if (self.tryLowerMathIntrinsic(c.callee.data.identifier.name, c)) |ref| return ref;
    }
    // Qualified intrinsic spelling is legal too. Only dispatch a compiler
    // recognizer after the full namespace path selected the exact declaration
    // and proved that its body is intrinsic; the terminal name alone is not
    // authority (intrinsic identity is module + name).
    if (qualified_author) |sf| {
        if (sf.decl.body.data == .intrinsic_expr) {
            if (self.tryLowerReflectionCall(sf.decl.name, c)) |ref| return ref;
            if (self.tryLowerAtomicIntrinsic(sf.decl.name, c)) |ref| return ref;
            if (self.tryLowerVolatileIntrinsic(sf.decl.name, c)) |ref| return ref;
            if (self.tryLowerCursorIntrinsic(sf.decl.name, c)) |ref| return ref;
            if (self.tryLowerBitIntrinsic(sf.decl.name, c)) |ref| return ref;
            if (self.tryLowerSimdIntrinsic(sf.decl.name, c)) |ref| return ref;
            if (self.tryLowerMathIntrinsic(sf.decl.name, c)) |ref| return ref;
        }
    }

    if (c.callee.data == .identifier) {
        const id_name = c.callee.data.identifier.name;
        const eff_name = bareCalleeFnName(self, id_name);
        // C-import visibility: deny calls to C fn_decls not in the caller's module scope.
        // A callable local binding shadows any extern C declaration of the same name.
        if (!callableLocalShadow(self, id_name) and !self.isCImportVisible(eff_name)) {
            if (self.diagnostics) |d|
                d.addFmt(.err, c.callee.span, "C function '{s}' not visible; add @import for the module that declares it", .{eff_name});
            return self.poison(.unresolved);
        }
        // Non-transitive `@import` visibility check. Apply only when the
        // user-typed name resolved as-is to a top-level fn — local-scope
        // mangling (eff_name != id_name) and UFCS alias rewriting are
        // compiler indirections and stay exempt. A callable LOCAL binding
        // shadows the top-level fn entirely: the call targets
        // the local, so the program-fn visibility gate must not fire.
        // An intrinsic is a compiler feature, not a library export, so import
        // visibility does not gate it — the same reason `@sizeOf` / `@mathSqrt` /
        // `@atomicLoad` resolve with no import (their folds run before this
        // check). The evaluate-mode intrinsics DO reach here, because the VM
        // services them as ordinary declared calls; exempting them keeps every
        // intrinsic reachable on the same terms.
        if (std.mem.eql(u8, eff_name, id_name) and
            self.ufcsAliasTarget(id_name) == null and
            !self.respelled_ufcs_callees.contains(c.callee) and
            self.program_index.contains(.function, eff_name) and
            !callableLocalShadow(self, id_name) and
            intrinsics.findByName(eff_name) == null and
            !self.isNameVisible(eff_name))
        {
            if (self.bareNameMissWaits(id_name)) return self.awaiting(.unresolved);
            if (self.diagnostics) |d| {
                if (nameAuthoredOnlyPrivately(self, eff_name))
                    d.addFmt(.err, c.callee.span, "'{s}' is private to its declaring module", .{eff_name})
                else
                    d.addFmt(.err, c.callee.span, "'{s}' is not visible; @import the module that declares it", .{eff_name});
            }
            return self.poison(.unresolved);
        }
    }

    // Early detection of comptime-expanded calls (e.g. print) — skip arg evaluation
    // since lowerComptimeCall re-evaluates args from AST (avoiding double evaluation)
    if (c.callee.data == .identifier) {
        const early_name = bareCalleeFnName(self, c.callee.data.identifier.name);
        // The early pack/comptime/generic dispatch reads
        // the SAME author the call resolver SELECTED — not the first-wins
        // winner. A bare call selects every sx-bodied shape, so a selected
        // pack / comptime / generic author monomorphizes HERE, from the
        // caller's own author; a selected plain author falls through to the
        // main dispatch, which CONSUMES `sel_author` and binds it. Without
        // this the early path would dispatch the first-wins winner and
        // disagree with the main dispatch — the selected author's bare call
        // would invoke another module's function. On the common path
        // (`sel_author == null`) this reads the winner exactly as before —
        // byte-identical, since the selector reroutes nothing there.
        // A callable LOCAL binding shadows the top-level fn:
        // the early pack/comptime/generic program-fn dispatch must not
        // consume the call — the main dispatch routes it indirect through
        // the local. (`sel_author` is already `.none` for any shadowed
        // name, so only the first-wins map lookup needs the gate.)
        const early_fd: ?*const ast.FnDecl = if (sel_author) |sf|
            sf.decl
        else if (author_declines or callableLocalShadow(self, c.callee.data.identifier.name))
            null
        else
            self.program_index.lookup(.function, early_name);
        if (early_fd) |fd| {
            const shadowed = if (self.scope) |scope| scope.lookup(c.callee.data.identifier.name) != null else false;
            if (fd.body.data == .intrinsic_expr and !shadowed) {
                if (self.tryLowerReflectionCall(fd.name, c)) |ref| return ref;
                if (self.tryLowerAtomicIntrinsic(fd.name, c)) |ref| return ref;
                if (self.tryLowerVolatileIntrinsic(fd.name, c)) |ref| return ref;
                if (self.tryLowerCursorIntrinsic(fd.name, c)) |ref| return ref;
                if (self.tryLowerBitIntrinsic(fd.name, c)) |ref| return ref;
                if (self.tryLowerSimdIntrinsic(fd.name, c)) |ref| return ref;
                if (self.tryLowerMathIntrinsic(fd.name, c)) |ref| return ref;
            }
            if (fd.llvm_intrinsic != null) return lower_cpu.lowerLlvmIntrinsicCall(self, fd, c, written_order);
            if (isPackFn(fd)) {
                // Protocol packs (`..$xs/P`) and comptime type-packs
                // (`..$args`) both monomorphize per call shape.
                return self.lowerPackFnCall(fd, c, written_order);
            }
            if (hasComptimeParams(fd)) {
                return self.lowerComptimeCall(fd, c, written_order);
            }
            // Early detection of generic function calls — skip arg lowering for type params
            // because lowerGenericCall resolves type params from AST nodes, not lowered refs.
            // Only if the name is NOT shadowed by a local variable (closure, fn ptr, etc.).
            // A selected author is never generic (`isPlainFreeFn` excludes
            // `type_params > 0`), so this branch fires only on the winner.
            if (fd.type_params.len > 0 and !shadowed) {
                if (typeFunctionCallValue(self, c.callee.data.identifier.name, fd, c)) |ty| return ty;
                if (self.expandSpreadArgNodes(c.args)) |expanded| {
                    const syn_call = ast.Call{ .callee = c.callee, .args = expanded };
                    return self.lowerCall(&syn_call);
                }
                // Monomorphization binds args by parameter position and drops
                // the rest, so the count has to answer for itself here — the
                // arity check the main dispatch runs is downstream of this arm.
                if (self.checkCallArity(fd, c.callee.data.identifier.name, c.args.len, false, c.callee.span)) return self.poison(.unresolved);
                const types_explicit = self.genericResolver().typesPassedExplicitly(fd, c.args);
                // Resolve the DECLARED param demands up front — in the callee's
                // source, with $T bindings inferred from the arg nodes — and
                // align them to the ARG positions (inference calls omit the
                // type-param slots). Each resolvable param supplies its arg's
                // target exactly like the direct-call path: without it, an
                // `xx local` arg to a protocol param lowers node-lessly and
                // the later value-wise coercion copies the local into a frame
                // temp and borrows THAT instead of the local. An
                // unresolvable param slot keeps a null target (the ambient
                // target must still not leak into the arg).
                const arg_demands = astCalleeParamTypes(self, fd, c.args);
                var lowered_args = std.ArrayList(Ref).empty;
                defer lowered_args.deinit(self.alloc);
                lowered_args.appendNTimes(self.alloc, Ref.none, c.args.len) catch unreachable;
                for (0..c.args.len) |n| {
                    const ai = if (written_order) |order| order[n] else n;
                    const arg = c.args[ai];
                    // Skip type param args only when types are passed explicitly
                    if (types_explicit and ai < fd.params.len and isTypeParamDecl(&fd.params[ai], fd.type_params)) continue;
                    var dem = self.enterDemand(if (ai < arg_demands.len) arg_demands[ai] else .none);
                    defer dem.restore();
                    const tgt: ?TypeId = self.target_type;
                    lowered_args.items[ai] = blk: {
                        // A `$I/@Init(T)` param forms its recipe instead of
                        // evaluating the argument (same arm as the direct
                        // path below).
                        if (tgt) |ptv| {
                            if (self.initTargetOf(ptv)) |target| break :blk self.formInitPlan(arg, target);
                            // A `$B/@BuildBlock(P)` param forms its block from
                            // the trailing body, or takes one already formed.
                            if (self.blockProtocolOf(ptv)) |protocol| break :blk self.formBuildBlock(arg, protocol);
                        }
                        // Protocol param targets erase node-aware
                        // (same arm as the direct path).
                        if (tgt) |ptv| {
                            if (protocolArgErasure(self, arg, ptv)) |ib| break :blk ib;
                        }
                        // A `@VaList` param is the C boundary: the argument
                        // names a live list and its PLACE crosses (same arm
                        // as the direct path) — a cursor has no value form
                        // for `lowerExpr` to read.
                        if (tgt) |ptv| {
                            if (self.boundaryCursorArg(arg, ptv)) |place| break :blk place;
                        }
                        break :blk self.lowerExpr(arg);
                    };
                }
                return self.lowerGenericCall(fd, early_name, c, lowered_args.items);
            }
        }
    }

    // Exactly-selected qualified pack/comptime functions own AST argument
    // evaluation and therefore dispatch before the ordinary arg loop. Generic
    // runtime functions still need the lowered values and dispatch afterward.
    // The identity-bearing name keeps same-spelled pack monos from two modules
    // distinct; comptime lowering consumes the exact declaration directly.
    if (qualified_author) |sf| {
        if (sf.decl.llvm_intrinsic != null) return lower_cpu.lowerLlvmIntrinsicCall(self, sf.decl, c, written_order);
        if (isPackFn(sf.decl))
            return self.lowerPackFnCallNamed(sf.decl, selectedDispatchName(self, sf), c, null, written_order);
        if (hasComptimeParams(sf.decl))
            return self.lowerComptimeCall(sf.decl, c, written_order);
    }

    // A static type head that is ambiguous or not visible is terminal: report it
    // before the arguments, which have no parameter types to lower against.
    const static_head: Lowering.StaticStructHead = switch (c.callee.data) {
        .field_access => |fa| if (qualified_author == null and qualified_call_verdict == .type_prefix)
            self.staticStructHead(fa.object)
        else
            .none,
        else => .none,
    };
    switch (static_head) {
        .ambiguous => {
            const fa = c.callee.data.field_access;
            if (self.diagnostics) |d| {
                if (fa.object.data == .field_access and fa.object.data.field_access.object.data == .identifier) {
                    const alias = fa.object.data.field_access.object.data.identifier.name;
                    d.addFmt(.err, fa.object.span, "namespace '{s}' is ambiguous: aliases from multiple flat-imported modules point at different targets; declare the alias locally", .{alias});
                } else {
                    const head = self.qualifiedTypeName(fa.object) orelse "<type>";
                    d.addFmt(.err, fa.object.span, "type '{s}' is ambiguous: it is declared in multiple flat-imported modules; qualify the reference or remove the duplicate import", .{head});
                }
            }
            return self.poison(.unresolved);
        },
        .not_visible => {
            const fa = c.callee.data.field_access;
            if (self.diagnostics) |d| {
                const head = self.qualifiedTypeName(fa.object) orelse "<type>";
                d.addFmt(.err, fa.object.span, "type '{s}' is not visible; @import the module that declares it", .{head});
            }
            return self.poison(.unresolved);
        },
        .resolved, .none => {},
    }

    // Selected static plain-struct pack/comptime methods must dispatch before
    // ordinary argument lowering: both specialized lowerers consume and lower
    // the AST arguments themselves. Reaching the later namespace/static arm
    // after the loop below would evaluate every argument twice. The same rule
    // applies to the target-typed `.method(...)` shorthand.
    const early_static_method: ?Lowering.PlainStructMethod = switch (c.callee.data) {
        .field_access => |fa| switch (static_head) {
            .resolved => |owner_ty| self.plainStructMethod(owner_ty, fa.field),
            .ambiguous, .not_visible, .none => null,
        },
        .enum_literal => |el| if (self.target_type) |tgt| self.plainStructMethod(tgt, el.name) else null,
        else => null,
    };
    if (early_static_method) |method| {
        if (isPackFn(method.fd)) return self.lowerPackFnCallNamed(method.fd, self.plainStructMethodName(method), c, null, written_order);
        if (hasComptimeParams(method.fd))
            return lowerComptimePlainStructMethod(self, method, null, c.args, written_order, c.callee.span);
    }

    // Instance pack/comptime methods also own AST argument evaluation. Select
    // the nominal author before the ordinary arg loop and splice the receiver
    // into pack calls so declaration positions line up with `self`.
    if (qualified_author == null and qualified_call_verdict == .value_receiver and c.callee.data == .field_access) {
        const fa = c.callee.data.field_access;
        {
            const recv_ty = self.inferExprType(fa.object);
            if (self.plainStructMethod(recv_ty, fa.field)) |method| {
                if (isPackFn(method.fd)) {
                    const eff_args = self.alloc.alloc(*Node, c.args.len + 1) catch return Ref.none;
                    eff_args[0] = @constCast(fa.object);
                    @memcpy(eff_args[1..], c.args);
                    const syn_call = ast.Call{ .callee = c.callee, .args = eff_args };
                    return self.lowerPackFnCallNamed(method.fd, self.plainStructMethodName(method), &syn_call, fa.object, receiverFirst(self, written_order));
                }
                if (hasComptimeParams(method.fd))
                    return lowerComptimePlainStructMethod(self, method, fa.object, c.args, written_order, c.callee.span);
            }
            // Generic-struct instances carry a separate author stamp and are
            // intentionally absent from plainStructMethod. Select their
            // comptime methods here too, before the ordinary argument loop,
            // otherwise every runtime argument is evaluated once here and a
            // second time by the inline helper below.
            if (self.getStructTypeName(recv_ty)) |inst_name| {
                if (self.genericInstanceMethod(inst_name, fa.field)) |gm| {
                    if (hasComptimeParams(gm.fd))
                        return self.lowerComptimeGenericInstanceMethod(gm, fa.object, c.args, c.callee.span);
                }
            }
        }
    }

    // `value.write(dest)` on an `@Init(T)` owns its own argument, and must be
    // decided before any name-keyed path: `write` is a common free / UFCS
    // function name, and the recipe's own operation wins over all of them.
    if (c.callee.data == .field_access) {
        const fa = c.callee.data.field_access;
        if (std.mem.eql(u8, fa.field, init_plan.write_method)) {
            if (self.initTargetOf(self.inferExprType(fa.object))) |target|
                return self.lowerInitWrite(target, fa.object, c.args, c.callee.span);
        }
        // `value.site()` — the initializer's own provenance, baked per formation
        // site. Decided here for the same reason `write` is.
        if (std.mem.eql(u8, fa.field, init_plan.site_method)) {
            const recv_ty = self.inferExprType(fa.object);
            if (self.initTargetOf(recv_ty) != null)
                return self.lowerInitSite(recv_ty, c.args, c.callee.span);
        }
        // `content.run(*sink)` / `content.shape()` / `content.site()` — the
        // build-block operations, decided on the receiver's TYPE before any
        // name-keyed path, exactly as `write` is: the body they replay belongs to
        // the block's formation site, not to any declaration.
        {
            const recv_ty = self.inferExprType(fa.object);
            if (self.module.types.blockSite(recv_ty) != null) {
                if (std.mem.eql(u8, fa.field, build_block.run_method)) {
                    return self.lowerBuildBlockRun(fa.object, recv_ty, c.args, c.callee.span);
                }
                if (std.mem.eql(u8, fa.field, build_block.shape_method)) {
                    return self.lowerBuildBlockShape(recv_ty, c.args, c.callee.span);
                }
                if (std.mem.eql(u8, fa.field, build_block.site_method)) {
                    return self.lowerBuildBlockSite(recv_ty, c.args, c.callee.span);
                }
                if (self.diagnostics) |d| {
                    const id = d.addFmtId(.err, c.callee.span, "'{s}' has no '{s}' — a build block's operations are '.{s}(sink)', '.{s}()', and '.{s}()'", .{ self.formatTypeName(recv_ty), fa.field, build_block.run_method, build_block.shape_method, build_block.site_method });
                    d.addHelpFmt(id, c.callee.span, null, "the block's own body is what it carries; nothing else reads it", .{});
                }
                return self.poison(.unresolved);
            }
        }

        // A ufcs function whose FIRST parameter is DESTINATION-FIRST — bounded by
        // `@Init(T)` — never takes an evaluated receiver: that parameter wants the
        // expression, not its value (§5.2). The receiver IS that first argument, so
        // the call is the ordinary spelling of itself and lowers as one. Decided
        // HERE, before the receiver or any argument is lowered, because evaluating
        // them at the boundary is precisely what the parameter forbids.
        // ...and only when the callee is a VALUE-receiver dot-call. A type prefix
        // (`Box.emit(3)`) or a namespace path (`lib.emit(6)`) is a qualified name
        // whose left side is not an argument at all — the qualified branch owns
        // those. `.never_qualified` is admitted with `.value_receiver`: a receiver
        // that is an expression rather than a name (`Label{ … }.emit()`) never had
        // a qualified reading to consider.
        const value_receiver_call = switch (qualified_call_verdict) {
            .never_qualified, .value_receiver => true,
            .type_prefix, .func, .callable_value, .non_callable, .missing, .not_visible, .ambiguous => false,
        };
        if (value_receiver_call and !author_declines) {
            if (destinationFirstUfcs(self, &fa, c.args)) |target| {
                const args = self.expandSpreadArgNodes(c.args) orelse c.args;
                if (self.checkCallArity(target.fd, fa.field, args.len + 1, true, c.callee.span)) return self.poison(.unresolved);
                const syn_args = self.alloc.alloc(*Node, args.len + 1) catch unreachable;
                syn_args[0] = @constCast(fa.object);
                @memcpy(syn_args[1..], args);
                const callee = self.synthNode(.{ .identifier = .{ .name = target.name } }, c.callee.span, c.callee.source_file);
                self.respelled_ufcs_callees.put(self.alloc, callee, {}) catch {};
                const syn_call = ast.Call{ .callee = callee, .args = syn_args };
                return self.lowerCall(&syn_call);
            }
            switch (comptimeUfcs(self, &fa, c.args, sel_author)) {
                .none => {},
                .ambiguous => |eff_field| {
                    if (self.diagnostics) |d|
                        d.addFmt(.err, c.callee.span, "ambiguous ufcs call '{s}': multiple overloads' receivers match — qualify the call", .{eff_field});
                    return self.poison(.unresolved);
                },
                .cannot_infer => |eff_field| {
                    if (self.diagnostics) |d|
                        d.addFmt(.err, c.callee.span, "cannot infer generic type parameter for ufcs call '{s}' (no visible overload's receiver matches)", .{eff_field});
                    return self.poison(.unresolved);
                },
                .match => |target_fd| {
                    if (author_ambiguous) {
                        if (self.diagnostics) |d|
                            d.addFmt(.err, c.callee.span, "'{s}' is ambiguous; declared by multiple imported modules — qualify the call", .{fa.field});
                        return self.poison(.unresolved);
                    }
                    const args = self.expandSpreadArgNodes(c.args) orelse c.args;
                    const syn_args = self.alloc.alloc(*Node, args.len + 1) catch unreachable;
                    syn_args[0] = @constCast(methodReceiverNode(fa.object));
                    @memcpy(syn_args[1..], args);
                    const syn_call = ast.Call{ .callee = c.callee, .args = syn_args };
                    return self.lowerComptimeUfcsCall(target_fd, &syn_call, receiverFirst(self, written_order));
                },
            }
        }
    }

    // Lower args (with target type propagation for xx conversions)
    var args = std.ArrayList(Ref).empty;
    defer args.deinit(self.alloc);
    // Try to resolve param types for target_type context
    const param_types = self.resolveCallParamTypes(c, sel_author, qualified_author != null, if (qualified_callable) |cv| cv.global else null, author_declines);
    // For enum_literal callees (.Variant(payload)), resolve the payload target type
    // from the union field type so struct literal fields get proper coercion.
    // Resolve through optional layers — a `?E` destination constructs the E
    // and wraps at the coercion site.
    var enum_payload_ty: ?TypeId = null;
    if (c.callee.data == .enum_literal) {
        var target = self.target_type orelse .unresolved;
        while (!target.isBuiltin()) {
            const info = self.module.types.get(target);
            if (info == .@"enum" and info.@"enum".hasPayload()) {
                const tag = self.resolveVariantIndex(target, c.callee.data.enum_literal.name);
                if (tag < info.@"enum".variants.len) {
                    enum_payload_ty = info.@"enum".variants[tag].payload;
                }
                break;
            }
            if (info != .optional) break;
            target = info.optional.child;
        }
    }
    // A dot-call's receiver is its first argument (specs: UFCS); it and a
    // callee value evaluate before the written ones.
    const first_receiver: ?Receiver = switch (c.callee.data) {
        .field_access => |fa| if (qualified_call_verdict == .value_receiver and receiverIsFirstArgument(self, c, &fa))
            lowerReceiver(self, &fa, c.args, sel_author)
        else
            null,
        else => null,
    };
    const callee_value = calleeBeforeArgs(self, c, qualified_call_verdict, bare_author_verdict);
    // Running PARAMETER index: a spread expands one
    // AST arg into N lowered args, so the AST loop index stops matching the
    // callee's parameter positions after any spread. `param_idx` advances by
    // the EXPANDED width, so every post-spread arg is target-typed / coerced
    // against its true parameter — indexing `param_types` by the raw AST
    // index typed `f(..pair, null)`'s `null` against the wrong param (a
    // present-zero optional instead of none).
    var param_idx: usize = 0;
    // A named call's arguments evaluate in written order, each landing at its
    // parameter position; named arguments refuse a spread, so a position is
    // one parameter.
    if (written_order) |order| {
        args.appendNTimes(self.alloc, Ref.none, c.args.len) catch unreachable;
        for (order) |k| args.items[k] = lowerCallArg(self, c.args[k], k, param_types, enum_payload_ty);
    } else for (c.args) |arg| {
        if (arg.data == .spread_expr) {
            // Pack spread `..xs` / `..xs.method` → expand to N positional
            // args here. A runtime-slice spread (`..arr`) is left as a
            // placeholder for the slice-variadic path (packVariadicCallArgs).
            if (self.packSpreadRefs(arg.data.spread_expr.operand, arg.span)) |elems| {
                defer self.alloc.free(elems);
                for (elems) |e| args.append(self.alloc, e) catch unreachable;
                param_idx += elems.len;
                continue;
            }
            // Value spread (specs.md §"Tuple parallels"): `..t` on a concrete
            // TUPLE expands to its elements — this is how a materialized pack
            // `.(..xs)` is re-spread. A fixed ARRAY expands the same way, but
            // only when the callee provably has no slice-variadic param:
            // `sum(..arr)` into `..xs: []T` passes the WHOLE array as the
            // slice (the packVariadicCallArgs fast path), which stays as the
            // placeholder below.
            expand: {
                const op_ty = self.inferExprType(arg.data.spread_expr.operand);
                if (op_ty.isBuiltin()) break :expand;
                const op_info = self.module.types.get(op_ty);
                // A STRUCT value spreads field-wise like a tuple — the
                // materialized-pack carrier is an anonymous positional
                // struct (`stored := .{ ..xs };` → `f(..stored)`).
                if (op_info != .array and op_info != .@"struct") break :expand;
                if (op_info == .array and calleeMayHaveVariadicParam(self, c, sel_author, if (qualified_callable) |cv| cv.global else null)) break :expand;
                if (self.valueSpreadRefs(arg.data.spread_expr.operand, arg.span)) |elems| {
                    defer self.alloc.free(elems);
                    for (elems) |e| args.append(self.alloc, e) catch unreachable;
                    param_idx += elems.len;
                    continue;
                }
            }
            args.append(self.alloc, Ref.none) catch unreachable;
            param_idx += 1;
            continue;
        }
        args.append(self.alloc, lowerCallArg(self, arg, param_idx, param_types, enum_payload_ty)) catch unreachable;
        param_idx += 1;
    }

    switch (c.callee.data) {
        .identifier => |id| {
            const func_name = bareCalleeFnName(self, id.name);

            // Check builtins first (these are handled natively by interpreter and emitter)
            if (resolveBuiltin(id.name)) |bid| {
                const ret_ty: TypeId = switch (bid) {
                    .@"@sizeOf", .@"@alignOf", .bit_leading_zeros, .bit_trailing_zeros, .bit_count_ones => .i64,
                    .bit_byte_swap, .bit_reverse, .bit_rotate_left, .bit_rotate_right => if (c.args.len >= 1) self.inferExprType(c.args[0]) else .unresolved,
                    else => .void,
                };
                return self.builder.callBuiltin(bid, args.items, ret_ty);
            }
            // Check scope first: local variables (closures, fn ptrs) shadow
            // global functions. NEAREST-scope resolution across BOTH local
            // namespaces (value bindings AND nested local fn decls):
            // whichever is declared at the inner level wins — an outer
            // callable var must not hijack an inner nested fn, nor vice
            // versa (specs §Variable Shadowing).
            if (self.scope) |scope| {
                if (scope.lookupNearestBoundary(id.name)) |nb| switch (nb.near) {
                    // A nested local fn is nearest: the mangled `func_name`
                    // direct dispatch below owns the call. Legal even across a
                    // nested-fn boundary — siblings are static.
                    .local_fn => {},
                    .binding => |binding| {
                        if (!binding.ty.isBuiltin()) {
                            const ty_info = self.module.types.get(binding.ty);
                            // A callable binding (closure value / fn pointer)
                            // reached only ACROSS a nested-fn boundary is the
                            // enclosing function's local — dispatching through
                            // it reads a dead env/fn Ref (Bus error).
                            // Diagnose for BOTH closure and fn-pointer
                            // shapes — even a non-capturing closure that would
                            // happen to run must not silently legitimize the
                            // reference. A NON-callable crossed binding falls
                            // through unused: the enclosing local is invisible
                            // to a static nested fn, so the name correctly
                            // resolves to the module-scope callable below. A
                            // compile-time evaluation calls a local constant
                            // whose value `calleeBeforeArgs` emitted again.
                            if (nb.crossed != .none and callee_value == null and (ty_info == .closure or ty_info == .function or
                                self.uniqueLambdaThrough(binding.ty) != null or self.callableNominalThrough(binding.ty) != null))
                            {
                                return self.crossedBinding(id.name, c.callee.span, .{ .binding = binding, .crossed = nb.crossed, .owner = nb.owner }, .unresolved);
                            }
                        }
                    },
                };
            }
            // A callable local shadows any same-named top-level fn: dispatch
            // through the LOCAL before the author / name-based program-fn paths
            // below, otherwise an importer's unrelated module-scope fn hijacks
            // the call. A callable global is captured only when no function
            // answers for the name.
            if (callee_value) |cv| {
                if (callValue(self, cv, c, args.items, c.callee.span)) |r| return r;
            }
            // A genuine flat same-name collision — bind the
            // author the call resolver selected (own-author-wins, or the single
            // flat-reachable author), or reject a bare call to a name ≥2
            // imported modules author. `selectedFreeAuthor` (computed once
            // above, and the exact verdict `plan` consumes for typing) is the
            // single producer; lowering CONSUMES it rather than re-resolving
            // the name, so typing and dispatch read the SAME author and can't
            // disagree. Reached only for an identifier callee, so
            // `sel_author` / `author_ambiguous` here are the bare verdict.
            if (author_ambiguous) {
                if (self.diagnostics) |d|
                    d.addFmt(.err, c.callee.span, "'{s}' is ambiguous; declared by multiple imported modules — qualify the call", .{func_name});
                return self.poison(.unresolved);
            }
            // `args.items` is the post-expansion count: trailing defaults
            // were filled by `expandCallDefaults`, comptime-pack spreads
            // expanded element-wise above.
            {
                const arity_fd: ?*const ast.FnDecl = if (sel_author) |sf|
                    sf.decl
                else if (author_not_callable)
                    null
                else
                    self.program_index.lookup(.function, func_name);
                if (arity_fd) |fd| {
                    // A leftover slice/array-spread placeholder into a callee
                    // with NO variadic slot to consume it: diagnose the spread
                    // itself — an arity error alone counts the
                    // placeholder as one arg, and a count that happens to line
                    // up emits undef for the slot.
                    if (!fnDeclHasVariadicParam(fd)) {
                        var buf: [160]u8 = undefined;
                        const what = std.fmt.bufPrint(&buf, "'{s}'", .{id.name}) catch id.name;
                        if (rejectLeftoverSpreadPlaceholder(self, what, args.items, c, c.callee.span)) return self.poison(.unresolved);
                    }
                    if (self.checkCallArity(fd, id.name, args.items.len, false, c.callee.span)) return self.poison(.unresolved);
                }
            }
            if (sel_author) |sf| {
                const fid = self.selectedFuncId(sf);
                const func = &self.module.functions.items[@intFromEnum(fid)];
                const ret_ty = func.ret;
                const params = func.params;
                // The RESOLVED author's decl drives variadic packing — not a
                // first-wins re-lookup by name, whose variadic shape may
                // differ.
                self.packVariadicCallArgs(sf.decl, c, &args);
                const final_args = self.prependCtxIfNeeded(func, args.items);
                self.coerceCallArgs(final_args, params);
                if (func.is_c_variadic) self.promoteCVariadicArgs(final_args, params.len);
                return self.builder.call(fid, final_args, ret_ty);
            }
            // A value-authored name has no callable declaration here, so the
            // name-keyed map does not answer for it.
            const named_fd: ?*const ast.FnDecl = if (author_not_callable) null else self.program_index.lookup(.function, func_name);
            // Check for comptime-expanded or generic functions
            if (named_fd) |fd| {
                if (hasComptimeParams(fd)) {
                    return self.lowerComptimeCall(fd, c, written_order);
                }
                if (fd.type_params.len > 0) {
                    // Runtime dispatch already handled above (before arg lowering)
                    return self.lowerGenericCall(fd, func_name, c, args.items);
                }
            }
            // Look up declared/extern function — try lazy lowering if not yet lowered
            if (!author_not_callable) {
                // First attempt: function may already be declared (from scanDecls)
                // but not yet lowered. Try lazy lowering if needed.
                if (self.program_index.contains(.function, func_name) and !self.lowered_functions.contains(func_name)) {
                    self.lazyLowerFunction(func_name);
                }
                if (self.resolveFuncByName(func_name)) |fid| {
                    const func = &self.module.functions.items[@intFromEnum(fid)];
                    const ret_ty = func.ret;
                    const params = func.params;
                    // Pack variadic args into a slice if the function has a variadic param
                    if (self.program_index.lookup(.function, func_name)) |fd| {
                        self.packVariadicCallArgs(fd, c, &args);
                    }
                    const final_args = self.prependCtxIfNeeded(func, args.items);
                    // Coerce arguments to match parameter types
                    self.coerceCallArgs(final_args, params);
                    if (func.is_c_variadic) self.promoteCVariadicArgs(final_args, params.len);
                    return self.builder.call(fid, final_args, ret_ty);
                }
            }
            // May be a variable holding a function pointer (non-closure).
            // Function-typed bindings dispatch through the program-fn paths
            // above; this trailing fallback covers every other
            // binding shape.
            if (self.scope) |scope| {
                // A binding reachable only across a nested-fn boundary is an
                // enclosing local — never a valid indirect-call target here
                // (mirrors the callable-binding gate above).
                const sb = scope.lookupBoundary(id.name);
                if (sb.crossed != .none) {
                    return self.crossedBinding(id.name, c.callee.span, sb, .unresolved);
                }
                if (scope.lookup(id.name)) |binding| {
                    // No variadic slot on any binding-typed callee — a leftover
                    // slice/array spread placeholder must not reach the
                    // indirect call as undef.
                    if (rejectLeftoverSpreadPlaceholder(self, "a function pointer", args.items, c, c.callee.span)) return self.poison(.unresolved);
                    const callee_ref = if (binding.is_alloca) self.builder.load(binding.ref, binding.ty) else binding.ref;
                    return indirectCallThroughLocal(self, id.name, binding, callee_ref, args.items, c.callee.span);
                }
            }
            // A generic type-CONSTRUCTOR head (`List(i64)`, `ModBox(V)`)
            // parses as a call in the value grammar. Like every other type
            // literal in expression position it lowers to a first-class
            // `Type` value — which is what a `$T: Type` argument slot reads.
            if (self.isGenericTypeConstructorHead(id.name)) {
                const ty = self.resolveTypeCallWithBindings(c);
                if (ty != .unresolved) return self.builder.constType(ty);
            }
            // Unresolved function call
            if (self.bareNameMissWaits(id.name)) return self.awaiting(.unresolved);
            return self.emitMiss(id.name, c.callee.span, .bare);
        },
        .field_access => |fa| {
            if (qualified_callable) |selected| {
                if (callee_value) |cv| {
                    if (callValue(self, cv, c, args.items, c.callee.span)) |r| return r;
                }
                return self.emitError(selected.member, c.callee.span);
            }

            // `super.method(args)` from inside a `main = true` (or any
            // sx-defined `@JniClass`) bodied method. Dispatch via
            // CallNonvirtual<T>Method against the parent class
            // resolved from the enclosing fcd's `extends =` clause.
            if (fa.object.data == .identifier and
                std.mem.eql(u8, fa.object.data.identifier.name, "super"))
            {
                return self.lowerSuperCall(fa.field, args.items, c.callee.span);
            }

            // `Alias.method(args)` where Alias is a runtime-class
            // identifier and `method` a class method it declares.
            if (self.findRuntimeClassMethod(fa.object, fa.field)) |found| {
                return self.lowerRuntimeStaticCall(found.fcd, found.method, args.items, c.callee.span);
            }

            // Type constructor call: Sx(f32).user(0.5) — obj is a call that returns a type
            if (fa.object.data == .call) {
                const inner_call = &fa.object.data.call;
                // Generic struct STATIC-METHOD head (`Box(i64).make(..)` or the
                // qualified `a.Box(i64).make(..)`): the layout author is chosen
                // by the single head choke-point (CP-1) and the method body by
                // the instance's STAMPED author (CP-4), so layout-author ≡
                // body-author for BOTH bare and qualified heads (#1 / #2).
                switch (self.selectGenericStructCallee(inner_call.callee, inner_call.callee.span)) {
                    .poisoned => return self.typelessRecovery(),
                    .template => |t| {
                        const inst_ty = self.instantiateGenericStruct(&t, inner_call.args);
                        const inst_name = self.module.types.formatTypeName(self.alloc, inst_ty, null);
                        if (self.genericInstanceMethod(inst_name, fa.field)) |gm| {
                            if (checkInstanceCallArity(self, gm, inst_ty, args.items.len, false, c.callee.span)) return self.poison(.unresolved);
                            // The method's own binders bind from this call's
                            // arguments, the instance's bindings seeding the rest.
                            if (gm.declaresOwnBinders()) {
                                const saved_seed = self.impl_binder_seed;
                                defer self.impl_binder_seed = saved_seed;
                                self.impl_binder_seed = &gm.bindings;
                                var own = callBindings(self, gm.fd, c.callee.span, c.args, args.items, &gm.values) orelse return self.poison(.unresolved);
                                defer own.deinit();
                                var gbindings = gm.withOwn(&own);
                                defer gbindings.deinit();
                                const base = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ gm.inst_name, self.accessorEffName(gm.fd) }) catch fa.field;
                                const gmangled = self.genericResolver().mangleGenericName(base, gm.fd, &gbindings, &gm.values);
                                if (self.monomorphizeFunction(gm.fd, gmangled, &gbindings, &gm.values)) |fid| {
                                    var value_args = monomorphArgs(self, gm.fd, c.args, args.items, c.callee, gbindings, &gm.values);
                                    defer value_args.deinit(self.alloc);
                                    const func = &self.module.functions.items[@intFromEnum(fid)];
                                    const ret_ty = func.ret;
                                    const final_args = self.prependCtxIfNeeded(func, value_args.items);
                                    self.coerceCallArgs(final_args, func.params);
                                    return self.builder.call(fid, final_args, ret_ty);
                                }
                            }
                            if (self.ensureGenericInstanceMethodLowered(gm)) |fid| {
                                const func = &self.module.functions.items[@intFromEnum(fid)];
                                self.appendDefaultArgs(gm.fd, &args, c.callee, gm.bindings, &gm.values);
                                const final_args = self.prependCtxIfNeeded(func, args.items);
                                self.coerceCallArgs(final_args, func.params);
                                return self.builder.call(fid, final_args, func.ret);
                            }
                        }
                    },
                    .not_generic => {},
                }

                // The head selects its author: a bare head the scope-local or
                // program function, a qualified head (`s.R(i64).value(42)`)
                // the exact terminal member, exempt from the bare-head gate. A
                // value root (`s := Box{…}`) is a UFCS receiver, not a qualifier.
                const TypeFnHead = struct { name: []const u8, fd: *const ast.FnDecl, qualified: bool };
                const type_fn_head: ?TypeFnHead = switch (inner_call.callee.data) {
                    .identifier => |id| bare: {
                        const resolved = if (self.scope) |scope| (scope.lookupFn(id.name) orelse id.name) else id.name;
                        const fd = self.program_index.lookup(.function, resolved) orelse break :bare null;
                        break :bare .{ .name = id.name, .fd = fd, .qualified = false };
                    },
                    .field_access => |member| qualified: {
                        const path = self.qualifiedTypeName(inner_call.callee) orelse break :qualified null;
                        defer self.alloc.free(path);
                        if (self.identifierBindsVisibleValue(path[0..std.mem.indexOfScalar(u8, path, '.').?])) break :qualified null;
                        const fd = self.qualifiedFnMember(path) orelse break :qualified null;
                        break :qualified .{ .name = member.field, .fd = fd, .qualified = true };
                    },
                    else => null,
                };

                if (type_fn_head) |head| {
                    // Only a `-> Type` generic is a type constructor. A
                    // value-returning generic reaches here as an ordinary
                    // method receiver (`el(Leaf{…}).opacity(…)`), and
                    // instantiating it as a type would resolve its VALUE
                    // arguments in type position.
                    if (head.fd.type_params.len > 0 and lower_decl.fnReturnsTypeValue(head.fd)) {
                        if (!head.qualified and self.headFnLeak(head.name, inner_call.callee.span)) return self.poison(.unresolved);
                        // Try instantiate as type function
                        if (self.instantiateTypeFunction(head.name, head.name, head.fd, inner_call.args)) |result_ty| {
                            const type_info = self.module.types.get(result_ty);
                            if (type_info == .@"enum") {
                                // Qualified enum construction: Type.variant(payload)
                                if (self.elseMemberCall(result_ty, fa.field, args.items, c.callee.span)) |ref| return ref;
                                if (!self.hasVariant(result_ty, fa.field)) {
                                    self.emitBadEnumVariant(result_ty, type_info.@"enum", fa.field, c.callee.span);
                                    return self.builder.enumInit(0, Ref.none, result_ty);
                                }
                                // ORDINAL indexes `variants[]` (payload-type
                                // lookup); the EXPLICIT tag value is what's
                                // stored at runtime so match/C-interop agree.
                                const ord = self.resolveVariantIndex(result_ty, fa.field);
                                const tag = self.resolveVariantValue(result_ty, fa.field);
                                var payload = if (args.items.len > 0) args.items[0] else Ref.none;
                                if (!payload.isNone()) {
                                    const variants = type_info.@"enum".variants;
                                    if (ord < variants.len) {
                                        const field_ty = variants[ord].payload;
                                        if (field_ty != .void) {
                                            const payload_ty = self.builder.getRefType(payload);
                                            if (field_ty != payload_ty) {
                                                payload = self.coerceToType(payload, payload_ty, field_ty);
                                            }
                                        }
                                    }
                                }
                                return self.builder.enumInit(tag, payload, result_ty);
                            }
                        }
                    }
                }
            }

            // Namespace-qualified call (e.g. `std.print`) vs method / UFCS
            // call on a value (`recv.method`). This boundary decides whether
            // the receiver is prepended, so it MUST agree with the call
            // plan's `free_fn_ufcs` (prepends) vs `namespace_fn` (does not)
            // classification — source it from the single definition in
            // `CallResolver` rather than re-deriving it here.
            const is_namespace = qualified_call_verdict != .value_receiver;

            if (is_namespace) {
                // Arbitrary-depth namespace function selected before defaults /
                // argument lowering. Every callable shape dispatches by this
                // declaration identity: generic monomorphs use an author-stable
                // key, sx bodies materialize the exact declaration, and
                // extern/intrinsic stubs use that declaration's registered fid.
                if (qualified_author) |sf| {
                    const fd = sf.decl;
                    if (fd.type_params.len > 0) {
                        if (typeFunctionCallValue(self, fa.field, fd, c)) |ty| return ty;
                        return self.lowerGenericCall(fd, selectedDispatchName(self, sf), c, args.items);
                    }
                    if (self.checkCallArity(fd, fd.name, args.items.len, false, c.callee.span)) return self.poison(.unresolved);
                    const fid: FuncId = if (fd.extern_export == .extern_ or fd.body.data == .intrinsic_expr)
                        self.declFuncId(fd) orelse declared: {
                            const saved_source = self.lexicalContext();
                            self.setFunctionContext(fd);
                            self.declareFunction(fd, fd.name);
                            self.restoreLexicalContext(saved_source);
                            break :declared self.declFuncId(fd) orelse return self.emitError(fd.name, c.callee.span);
                        }
                    else
                        self.selectedFuncId(sf);
                    const func = &self.module.functions.items[@intFromEnum(fid)];
                    self.packVariadicCallArgs(fd, c, &args);
                    const final_args = self.prependCtxIfNeeded(func, args.items);
                    self.coerceCallArgs(final_args, func.params);
                    if (func.is_c_variadic) self.promoteCVariadicArgs(final_args, func.params.len);
                    return self.builder.call(fid, final_args, func.ret);
                }

                // A static method on a plain struct is selected from the
                // nominal type head's author, not the global last-wins
                // `StructName.method` entry. This precedes
                // namespace-name stripping so `a.Thing.init()` retains a's
                // TypeId and body provenance end to end.
                switch (static_head) {
                    .resolved => |owner_ty| {
                        if (self.plainStructMethod(owner_ty, fa.field)) |method| {
                            const fd = method.fd;
                            const dispatch_name = self.plainStructMethodName(method);
                            if (isPackFn(fd)) return self.lowerPackFnCallNamed(fd, dispatch_name, c, null, written_order);
                            if (hasComptimeParams(fd))
                                return lowerComptimePlainStructMethod(self, method, null, c.args, written_order, c.callee.span);
                            if (fd.type_params.len > 0) return self.lowerGenericCall(fd, dispatch_name, c, args.items);
                            if (self.checkCallArity(fd, dispatch_name, args.items.len, false, c.callee.span)) return self.poison(.unresolved);
                            self.appendDefaultArgs(fd, &args, c.callee, null, null);
                            const fid = self.ensurePlainStructMethodLowered(method);
                            const func = &self.module.functions.items[@intFromEnum(fid)];
                            const ret_ty = func.ret;
                            const params = func.params;
                            const has_ctx = func.has_implicit_ctx;
                            const is_c_variadic = func.is_c_variadic;
                            self.packVariadicCallArgs(fd, c, &args);
                            const final_args = blk: {
                                if (!has_ctx) break :blk args.items;
                                const new_args = self.alloc.alloc(Ref, args.items.len + 1) catch break :blk args.items;
                                new_args[0] = self.current_ctx_ref;
                                @memcpy(new_args[1..], args.items);
                                break :blk new_args;
                            };
                            self.coerceCallArgs(final_args, params);
                            if (is_c_variadic) self.promoteCVariadicArgs(final_args, params.len);
                            return self.builder.call(fid, final_args, ret_ty);
                        }
                        if (self.methodSetIsKnown(owner_ty))
                            return self.emitError(fa.field, c.callee.span);
                    },
                    .ambiguous, .not_visible, .none => {},
                }

                // Namespace call: module.func(args) — don't prepend object
                const func_name = fa.field;
                // Also try qualified name: Namespace.method (for struct methods)
                const ns_name: ?[]const u8 = switch (fa.object.data) {
                    .identifier => |id| id.name,
                    .type_expr => |te| te.name,
                    // `alias.Type.method()` — strip the alias so the existing
                    // `Type.method` qualified machinery resolves the static.
                    .field_access => self.namespaceRootedMember(fa.object),
                    else => null,
                };
                const qualified_name = if (ns_name) |n|
                    std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ n, fa.field }) catch func_name
                else
                    func_name;
                // The carry gate: a plain-identifier root that is
                // a namespace ALIAS (not a type / fn global name — those are
                // the `Type.method` paths below) must be visible under the
                // carry rule, and its fn members dispatch pinned to the
                // alias's TARGET module — never the global first-wins
                // qualified registration, never the last-wins bare fallback.
                gate: {
                    // A qualified call which selected an exact author above has
                    // already returned and must never be re-selected through
                    // this one-segment gate.
                    if (qualified_author != null) break :gate;
                    if (fa.object.data != .identifier) break :gate;
                    const oname = fa.object.data.identifier.name;
                    if (self.identifierBindsVisibleValue(oname)) break :gate;
                    switch (self.namespaceAliasVerdict(oname)) {
                        .target => |target| {
                            const fd = self.namespaceFnMember(&target, fa.field) orelse {
                                if (self.diagnostics) |d|
                                    d.addFmt(.err, c.callee.span, "namespace '{s}' has no member '{s}'", .{ oname, fa.field });
                                return self.poison(.unresolved);
                            };
                            // Extern / builtin / #compiler bodies keep their
                            // literal global symbol — the existing bare-name
                            // machinery below resolves them.
                            switch (fd.body.data) {
                                .intrinsic_expr => break :gate,
                                else => {},
                            }
                            if (hasComptimeParams(fd)) return self.lowerComptimeCall(fd, c, written_order);
                            if (fd.type_params.len > 0) return self.lowerGenericCall(fd, fa.field, c, args.items);
                            if (self.checkCallArity(fd, fa.field, args.items.len, false, c.callee.span)) return self.poison(.unresolved);
                            var sf = SelectedFunc{ .decl = fd, .source = target.target_module_path };
                            const fid = self.selectedFuncId(&sf);
                            const func = &self.module.functions.items[@intFromEnum(fid)];
                            self.packVariadicCallArgs(fd, c, &args);
                            const final_args = self.prependCtxIfNeeded(func, args.items);
                            self.coerceCallArgs(final_args, func.params);
                            if (func.is_c_variadic) self.promoteCVariadicArgs(final_args, func.params.len);
                            return self.builder.call(fid, final_args, func.ret);
                        },
                        .ambiguous => {
                            if (self.diagnostics) |d|
                                d.addFmt(.err, fa.object.span, "namespace '{s}' is ambiguous: aliases from multiple flat-imported modules point at different targets; declare the alias locally", .{oname});
                            return self.poison(.unresolved);
                        },
                        .none => {
                            if (self.aliasDeclaredAnywhere(oname)) {
                                if (self.diagnostics) |d|
                                    d.addFmt(.err, fa.object.span, "namespace '{s}' is not visible; @import the module that declares it", .{oname});
                                return self.poison(.unresolved);
                            }
                        },
                    }
                }
                // Check for comptime-expanded or generic functions (try both names)
                const effective_name = if (self.program_index.lookup(.function, qualified_name) != null) qualified_name else func_name;
                if (self.program_index.lookup(.function, effective_name)) |fd| {
                    if (hasComptimeParams(fd)) {
                        return self.lowerComptimeCall(fd, c, written_order);
                    }
                    if (fd.type_params.len > 0) {
                        return self.lowerGenericCall(fd, effective_name, c, args.items);
                    }
                }
                if (self.program_index.contains(.function, effective_name) and !self.lowered_functions.contains(effective_name)) {
                    self.lazyLowerFunction(effective_name);
                }
                if (self.resolveFuncByName(effective_name)) |fid| {
                    const func = &self.module.functions.items[@intFromEnum(fid)];
                    const ret_ty = func.ret;
                    const params = func.params;
                    if (self.program_index.lookup(.function, effective_name)) |fd| {
                        if (self.checkCallArity(fd, effective_name, args.items.len, false, c.callee.span)) return self.poison(.unresolved);
                        self.packVariadicCallArgs(fd, c, &args);
                    }
                    const final_args = self.prependCtxIfNeeded(func, args.items);
                    self.coerceCallArgs(final_args, params);
                    if (func.is_c_variadic) self.promoteCVariadicArgs(final_args, params.len);
                    return self.builder.call(fid, final_args, ret_ty);
                }
                // Check if this is Type.variant(payload) — qualified enum construction
                const head_ty: ?TypeId = switch (static_head) {
                    .resolved => |ty| ty,
                    .ambiguous, .not_visible, .none => if (ns_name) |type_name| self.module.types.findByName(self.module.types.internString(type_name)) else null,
                };
                if (head_ty) |union_ty| {
                    const type_info = self.module.types.get(union_ty);
                    if (type_info == .@"enum") {
                        if (self.elseMemberCall(union_ty, func_name, args.items, c.callee.span)) |ref| return ref;
                        if (!self.hasVariant(union_ty, func_name)) {
                            self.emitBadEnumVariant(union_ty, type_info.@"enum", func_name, c.callee.span);
                            return self.builder.enumInit(0, Ref.none, union_ty);
                        }
                        // ORDINAL indexes `fields[]`; the EXPLICIT tag value
                        // is stored at runtime.
                        const ord = self.resolveVariantIndex(union_ty, func_name);
                        const tag = self.resolveVariantValue(union_ty, func_name);
                        var payload = if (args.items.len > 0) args.items[0] else Ref.none;
                        // Coerce payload to match the variant's payload type
                        if (!payload.isNone()) {
                            const variants = type_info.@"enum".variants;
                            if (ord < variants.len and variants[ord].payload != .void) {
                                const field_ty = variants[ord].payload;
                                const payload_ty = self.builder.getRefType(payload);
                                if (field_ty != payload_ty) {
                                    payload = self.coerceToType(payload, payload_ty, field_ty);
                                }
                            }
                        }
                        return self.builder.enumInit(tag, payload, union_ty);
                    }
                }
                return self.emitError(func_name, c.callee.span);
            }

            if (callee_value) |cv| {
                if (callValue(self, cv, c, args.items, c.callee.span)) |r| return r;
            }

            // Method call: obj.method(args) → prepend obj (or &obj for *Self receivers)
            const effective_obj_node = methodReceiverNode(fa.object);
            var obj_ty = self.inferExprType(effective_obj_node);
            const receiver = first_receiver orelse Receiver{ .value = self.lowerExpr(effective_obj_node) };
            const recv_place: ?Ref = switch (receiver) {
                .value => null,
                .place => |p| p,
            };
            var obj = switch (receiver) {
                .value, .place => |r| r,
            };
            // A recovery receiver with no type has no method to look up.
            if (self.isTypelessRecovery(obj)) return obj;

            // A guard-narrowed optional receiver dispatches through its
            // child implicitly — parity with field reads and the
            // coercion sites.
            if (!obj_ty.isBuiltin()) {
                const oinfo_nrw = self.module.types.get(obj_ty);
                if (oinfo_nrw == .optional and self.narrowed_refs.contains(obj)) {
                    obj_ty = oinfo_nrw.optional.child;
                    obj = self.builder.emit(.{ .optional_unwrap = .{ .operand = obj } }, obj_ty);
                }
            }

            // Receiver is an OPEN SET (or a pointer to one) and the field names a
            // method the set requires: dispatch on the tag word. The arm hands the
            // member its own storage INSIDE the slot, so a method that writes
            // through `self` writes into the receiver (spec: Open Sets — dispatch).
            if (openSetReceiver(self, obj_ty)) |set_ty| {
                if (self.openSetOf(set_ty)) |set| {
                    if (lower_open_set.requiredMethod(set, fa.field)) |method| {
                        const addr = openSetReceiverAddress(self, obj, obj_ty, set_ty, fa.object);
                        return self.emitOpenSetDispatch(addr, set, method, args.items, c.callee.span);
                    }
                }
            }

            // Check if receiver is a protocol type → dispatch through
            // vtable/fn_ptrs — but only for the protocol's OWN methods. A
            // non-member field falls through to the free-fn ufcs machinery
            // (`context.allocator.create(Session)` — a ufcs fn taking the
            // protocol value as its first param).
            if (self.getProtocolInfo(obj_ty)) |proto_info| {
                if (protocolHasMethod(proto_info, fa.field)) {
                    return self.emitProtocolDispatch(obj, obj_ty, proto_info, fa.field, args.items, c.callee.span);
                }
            }

            // Receiver is `*Protocol` (a borrowed VIEW, erasure model): load
            // the protocol value through the pointer and dispatch as usual —
            // ctx and vtable/fn-ptr words are in the pointee.
            if (!obj_ty.isBuiltin()) {
                const oi = self.module.types.get(obj_ty);
                if (oi == .pointer) {
                    if (self.getProtocolInfo(oi.pointer.pointee)) |proto_info| {
                        if (protocolHasMethod(proto_info, fa.field)) {
                            const pv = self.builder.load(obj, oi.pointer.pointee);
                            return self.emitProtocolDispatch(pv, oi.pointer.pointee, proto_info, fa.field, args.items, c.callee.span);
                        }
                    }
                }
            }

            // Check if receiver is `?Protocol` — for sentinel-shaped
            // optionals (Protocol has ctx as first ptr field, and a
            // null ctx is the "none" state) the unwrap is a no-op
            // structurally. Treat the optional value as the protocol
            // value and dispatch. Calling a method on a null protocol
            // is undefined (same as derefing a null pointer); user
            // guards with `if x != null` first.
            if (!obj_ty.isBuiltin()) {
                const opt_info = self.module.types.get(obj_ty);
                if (opt_info == .optional) {
                    const pay_ty = opt_info.optional.child;
                    if (self.getProtocolInfo(pay_ty)) |proto_info| {
                        if (protocolHasMethod(proto_info, fa.field)) {
                            return self.emitProtocolDispatch(obj, pay_ty, proto_info, fa.field, args.items, c.callee.span);
                        }
                    }
                    // `?*P` (optional VIEW): the optional of a
                    // pointer is pointer-sentinel-shaped, so the optional
                    // value IS the `*P` word — load the pointee protocol
                    // value and dispatch, same as the plain `*P` arm.
                    // Calling on null is undefined, like `?P` above.
                    if (!pay_ty.isBuiltin()) {
                        const pay_info = self.module.types.get(pay_ty);
                        if (pay_info == .pointer) {
                            if (self.getProtocolInfo(pay_info.pointer.pointee)) |proto_info| {
                                if (protocolHasMethod(proto_info, fa.field)) {
                                    const pv = self.builder.load(obj, pay_info.pointer.pointee);
                                    return self.emitProtocolDispatch(pv, pay_info.pointer.pointee, proto_info, fa.field, args.items, c.callee.span);
                                }
                            }
                        }
                    }
                }
            }

            var method_args = std.ArrayList(Ref).empty;
            defer method_args.deinit(self.alloc);
            method_args.append(self.alloc, obj) catch unreachable;
            for (args.items) |a| {
                method_args.append(self.alloc, a) catch unreachable;
            }

            // Runtime-class DSL: `inst.method(args)` where `inst`'s
            // type is an alias declared by `@JniClass("...") { ... }`
            // (or its parallel forms). Routes to the JNI dispatch
            // shape, descriptor derived from the sx signature.
            if (self.receiverRuntimeClass(obj_ty)) |fcd| {
                return self.lowerRuntimeMethodCall(fcd, fa.field, obj, args.items, c.callee.span);
            }
            const struct_name = self.getStructTypeName(obj_ty);

            // Try to resolve the method by struct type name
            if (struct_name) |sname| {
                // Try direct qualified name: StructName.method
                const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ sname, fa.field }) catch fa.field;
                const nominal_method = self.plainStructMethod(obj_ty, fa.field);
                const nominal_author = self.methodSetIsKnown(obj_ty);

                // Generic-struct instance method: select the body via the
                // instance's STAMPED author (CP-4), so the dispatched method is
                // the one authored alongside this instance's layout — never the
                // global last-wins `fn_ast_map["Template.method"]`.
                if (self.genericInstanceMethod(sname, fa.field)) |gm| {
                    // A comptime method (`pick :: (self: *Box(T), $o: Ord)`) must
                    // INLINE so its `$o` binds — a plain `call` to a monomorphized
                    // FuncId would leave `o` unresolved. The struct is already
                    // monomorphized for `T`; this composes that with the
                    // comptime-value-param binding (`bindComptimeValueParams`).
                    if (hasComptimeParams(gm.fd)) {
                        return self.lowerComptimeGenericInstanceMethod(gm, effective_obj_node, c.args, c.callee.span);
                    }
                    if (checkInstanceCallArity(self, gm, obj_ty, method_args.items.len, true, c.callee.span)) return self.poison(.unresolved);
                    // Binders of the method's own: monomorphize over the
                    // instance's bindings PLUS what this call's arguments bind,
                    // so one instance can answer at several argument types.
                    if (gm.declaresOwnBinders()) {
                        const saved_seed = self.impl_binder_seed;
                        defer self.impl_binder_seed = saved_seed;
                        self.impl_binder_seed = &gm.bindings;
                        var eff_args = std.ArrayList(*const Node).empty;
                        defer eff_args.deinit(self.alloc);
                        eff_args.append(self.alloc, effective_obj_node) catch unreachable;
                        for (c.args) |a| eff_args.append(self.alloc, a) catch unreachable;
                        var own = callBindings(self, gm.fd, c.callee.span, eff_args.items, method_args.items, &gm.values) orelse return self.poison(.unresolved);
                        defer own.deinit();
                        var gbindings = gm.withOwn(&own);
                        defer gbindings.deinit();
                        const base = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ gm.inst_name, self.accessorEffName(gm.fd) }) catch fa.field;
                        const gmangled = self.genericResolver().mangleGenericName(base, gm.fd, &gbindings, &gm.values);
                        if (self.monomorphizeFunction(gm.fd, gmangled, &gbindings, &gm.values)) |fid| {
                            var value_args = monomorphArgs(self, gm.fd, eff_args.items, method_args.items, c.callee, gbindings, &gm.values);
                            defer value_args.deinit(self.alloc);
                            const func = &self.module.functions.items[@intFromEnum(fid)];
                            const ret_ty = func.ret;
                            self.fixupMethodReceiver(&value_args, func, effective_obj_node, obj_ty, recv_place);
                            const final_args = self.prependCtxIfNeeded(func, value_args.items);
                            self.coerceCallArgs(final_args, func.params);
                            return self.builder.call(fid, final_args, ret_ty);
                        }
                    }
                    if (self.ensureGenericInstanceMethodLowered(gm)) |fid| {
                        const func = &self.module.functions.items[@intFromEnum(fid)];
                        const ret_ty = func.ret;
                        const params = func.params;
                        self.fixupMethodReceiver(&method_args, func, effective_obj_node, obj_ty, recv_place);
                        self.appendDefaultArgs(gm.fd, &method_args, c.callee, gm.bindings, &gm.values);
                        const final_args = self.prependCtxIfNeeded(func, method_args.items);
                        self.coerceCallArgs(final_args, params);
                        return self.builder.call(fid, final_args, ret_ty);
                    }
                }

                // Generic method on a non-template struct: `obj.method($T, ...)`
                // or inferred form `obj.method(val)` where val's type pins $T.
                const generic_method_fd: ?*const ast.FnDecl = if (nominal_method) |m|
                    m.fd
                else if (nominal_author)
                    null
                else
                    self.program_index.lookup(.function, qualified);
                if (generic_method_fd) |gen_fd| {
                    if (gen_fd.type_params.len > 0) {
                        // Effective AST args: prepend receiver so positions
                        // line up with fd.params (which has self at index 0).
                        var eff_args = std.ArrayList(*const Node).empty;
                        defer eff_args.deinit(self.alloc);
                        eff_args.append(self.alloc, effective_obj_node) catch unreachable;
                        for (c.args) |a| eff_args.append(self.alloc, a) catch unreachable;

                        var gbindings = callBindings(self, gen_fd, c.callee.span, eff_args.items, method_args.items, null) orelse return self.poison(.unresolved);
                        defer gbindings.deinit();

                        const generic_base = if (nominal_method) |m| self.plainStructMethodName(m) else qualified;
                        const gmangled = self.genericResolver().mangleGenericName(generic_base, gen_fd, &gbindings, null);
                        if (self.monomorphizeFunction(gen_fd, gmangled, &gbindings, null)) |gfid| {
                            var gvalue_args = monomorphArgs(self, gen_fd, eff_args.items, method_args.items, c.callee, gbindings, null);
                            defer gvalue_args.deinit(self.alloc);
                            const gfunc = &self.module.functions.items[@intFromEnum(gfid)];
                            const gret_ty = gfunc.ret;
                            self.fixupMethodReceiver(&gvalue_args, gfunc, effective_obj_node, obj_ty, recv_place);
                            const final_args = self.prependCtxIfNeeded(gfunc, gvalue_args.items);
                            self.coerceCallArgs(final_args, gfunc.params);
                            return self.builder.call(gfid, final_args, gret_ty);
                        }
                    }
                }

                // Non-generic plain struct method: lower the declaration into
                // its own identity-addressed FuncId. This must precede the
                // compatibility name path below; that path cannot distinguish
                // same-display-name nominal structs.
                if (nominal_method) |method| {
                    const fd = method.fd;
                    const dispatch_name = self.plainStructMethodName(method);
                    if (self.checkCallArity(fd, dispatch_name, method_args.items.len, true, c.callee.span)) return self.poison(.unresolved);
                    const fid = self.ensurePlainStructMethodLowered(method);
                    const func = &self.module.functions.items[@intFromEnum(fid)];
                    const ret_ty = func.ret;
                    const params = func.params;
                    const has_ctx = func.has_implicit_ctx;
                    self.fixupMethodReceiver(&method_args, func, effective_obj_node, obj_ty, recv_place);
                    self.appendDefaultArgs(fd, &method_args, c.callee, null, null);
                    const final_args = blk: {
                        if (!has_ctx) break :blk method_args.items;
                        const new_args = self.alloc.alloc(Ref, method_args.items.len + 1) catch break :blk method_args.items;
                        new_args[0] = self.current_ctx_ref;
                        @memcpy(new_args[1..], method_args.items);
                        break :blk new_args;
                    };
                    self.coerceCallArgs(final_args, params);
                    return self.builder.call(fid, final_args, ret_ty);
                }

                // Try non-generic qualified method
                if (!nominal_author) {
                    const plain_method_fd = self.program_index.lookup(.function, qualified);
                    if (plain_method_fd) |fd| {
                        if (self.checkCallArity(fd, qualified, method_args.items.len, true, c.callee.span)) return self.poison(.unresolved);
                        if (!self.lowered_functions.contains(qualified)) {
                            self.lazyLowerFunction(qualified);
                        }
                    }
                    if (self.resolveFuncByName(qualified)) |fid| {
                        const func = &self.module.functions.items[@intFromEnum(fid)];
                        const ret_ty = func.ret;
                        const params = func.params;
                        const has_ctx = func.has_implicit_ctx;
                        self.fixupMethodReceiver(&method_args, func, effective_obj_node, obj_ty, recv_place);
                        if (plain_method_fd) |fd| self.appendDefaultArgs(fd, &method_args, c.callee, null, null);
                        // coerceCallArgs can trigger protocol thunk creation
                        // (module.addFunction), invalidating func pointer.
                        // Use pre-extracted params/ret_ty (+ has_ctx) instead of
                        // func.* after this.
                        const final_args = blk: {
                            if (!has_ctx) break :blk method_args.items;
                            const new_args = self.alloc.alloc(Ref, method_args.items.len + 1) catch break :blk method_args.items;
                            new_args[0] = self.current_ctx_ref;
                            @memcpy(new_args[1..], method_args.items);
                            break :blk new_args;
                        };
                        self.coerceCallArgs(final_args, params);
                        return self.builder.call(fid, final_args, ret_ty);
                    }
                }
            }

            // Free-function dot-call (`recv.fn(args)` → `fn(recv, args)`)
            // is OPT-IN: only a fn declared `name :: ufcs (...) {...}` or a
            // `name :: ufcs target;` alias dispatches. A plain fn is
            // callable only by direct call — a dot-call on one gets a
            // tailored diagnostic rather than silently becoming a method.
            //
            // A free-function UFCS target with a
            // genuine flat same-name collision dispatches to the author the
            // call PLAN selected for the receiver's source — the SAME author
            // plan typed the call's result as, so dispatch and typing can't
            // disagree (without this, a string-typed winner over
            // an i64 shadow boxes a raw int as a string pointer → segfault).
            // The plan is the single producer; lowering consumes its verdict
            // (`sel_author` / `cplan.ambiguous_collision`, computed once above)
            // rather than re-resolving the field name. `.ambiguous` → loud
            // diagnostic; otherwise the existing first-wins lazy path.
            const alias_target = self.ufcsAliasTarget(fa.field);
            const eff_field = alias_target orelse fa.field;
            const ufcs_fd = self.ufcsFunction(eff_field);
            const ufcs_opted_in = alias_target != null or (ufcs_fd != null and ufcs_fd.?.is_ufcs);

            if (ufcs_opted_in) {
                if (author_ambiguous) {
                    if (self.diagnostics) |d|
                        d.addFmt(.err, c.callee.span, "'{s}' is ambiguous; declared by multiple imported modules — qualify the call", .{fa.field});
                    return self.poison(.unresolved);
                }
                // A pack ufcs target (`worker: Closure(..) -> $R, ..$args`):
                // route through the SAME pack-call path the direct call uses,
                // with the receiver spliced in as the first arg so the pack
                // boundary, the `$R` closure-return binding, and the pack
                // expansion all line up with `fd.params[0]`.
                // `lowerPackFnCall` reads only `call_node.args` (never the
                // callee), so a synthetic spliced-args call is sufficient.
                if (ufcs_fd) |fd| {
                    if (isPackFn(fd)) {
                        // `lowerPackFnCall` only READS these nodes; the const-cast
                        // back to `*Node` (Call.args' element type) is sound.
                        var syn_args = std.ArrayList(*Node).empty;
                        defer syn_args.deinit(self.alloc);
                        syn_args.append(self.alloc, @constCast(effective_obj_node)) catch unreachable;
                        for (c.args) |a| syn_args.append(self.alloc, a) catch unreachable;
                        const syn_call = ast.Call{ .callee = c.callee, .args = syn_args.items };
                        return self.lowerPackFnCall(fd, &syn_call, receiverFirst(self, written_order));
                    }
                }
                // Generic ufcs target: monomorphize with the receiver's AST
                // node prepended so bindings align with fd.params[0].
                if (ufcs_fd) |fd0| {
                    if (fd0.type_params.len > 0) {
                        var eff_args = std.ArrayList(*const Node).empty;
                        defer eff_args.deinit(self.alloc);
                        eff_args.append(self.alloc, effective_obj_node) catch unreachable;
                        for (c.args) |arg| eff_args.append(self.alloc, arg) catch unreachable;
                        var fd = fd0;
                        var amb = false;
                        if (self.selectUfcsGenericByReceiver(eff_field, eff_args.items, &amb)) |sel| {
                            fd = sel;
                        } else if (amb) {
                            if (self.diagnostics) |d|
                                d.addFmt(.err, c.callee.span, "ambiguous ufcs call '{s}': multiple overloads' receivers match — qualify the call", .{eff_field});
                            return self.poison(.unresolved);
                        } else if (!self.ufcsGenericBindsAll(fd0, eff_args.items)) {
                            if (self.diagnostics) |d|
                                d.addFmt(.err, c.callee.span, "cannot infer generic type parameter for ufcs call '{s}' (no visible overload's receiver matches)", .{eff_field});
                            return self.poison(.unresolved);
                        }
                        // Nothing more specific applies now: a receiver already
                        // lowered cannot reach a destination-first parameter.
                        if (refuseDestinationFirstDispatch(self, fd, fa.field, obj_ty, c.callee.span)) return self.poison(.unresolved);
                        var gbindings = callBindings(self, fd, c.callee.span, eff_args.items, method_args.items, null) orelse return self.poison(.unresolved);
                        defer gbindings.deinit();
                        const gmangled = self.genericResolver().mangleGenericName(eff_field, fd, &gbindings, null);
                        if (self.monomorphizeFunction(fd, gmangled, &gbindings, null)) |gfid| {
                            const gfunc = &self.module.functions.items[@intFromEnum(gfid)];
                            const gret_ty = gfunc.ret;
                            const gparams = gfunc.params;
                            // Strip type-decl slots. method_args[0] is the
                            // receiver (a VALUE — a type-expr receiver
                            // classifies as a namespace call, never here),
                            // so fd.params[0] is a value param.
                            var gvalue_args = std.ArrayList(Ref).empty;
                            defer gvalue_args.deinit(self.alloc);
                            gvalue_args.append(self.alloc, method_args.items[0]) catch unreachable;
                            const types_explicit = self.genericResolver().typesPassedExplicitly(fd, eff_args.items);
                            var arg_idx: usize = 1;
                            for (fd.params[1..], 1..) |p, pi| {
                                if (isTypeParamDecl(&p, fd.type_params)) {
                                    if (types_explicit) arg_idx += 1;
                                    continue;
                                }
                                if (arg_idx < method_args.items.len) {
                                    gvalue_args.append(self.alloc, method_args.items[arg_idx]) catch unreachable;
                                } else {
                                    const dv = self.lowerDefaultArg(fd, pi, c.callee, gbindings, null) orelse break;
                                    gvalue_args.append(self.alloc, dv) catch unreachable;
                                }
                                arg_idx += 1;
                            }
                            self.fixupMethodReceiver(&gvalue_args, gfunc, effective_obj_node, obj_ty, recv_place);
                            const final_args = self.prependCtxIfNeeded(gfunc, gvalue_args.items);
                            self.coerceCallArgs(final_args, gparams);
                            return self.builder.call(gfid, final_args, gret_ty);
                        }
                        return self.emitError(eff_field, c.callee.span);
                    }
                }
                const ufcs_arity_fd: ?*const ast.FnDecl = if (sel_author) |sf| sf.decl else ufcs_fd;
                if (ufcs_arity_fd) |fd_df| {
                    if (refuseDestinationFirstDispatch(self, fd_df, fa.field, obj_ty, c.callee.span)) return self.poison(.unresolved);
                }
                if (ufcs_arity_fd) |fd| {
                    if (self.checkCallArity(fd, fa.field, method_args.items.len, true, c.callee.span)) return self.poison(.unresolved);
                }
                const ufcs_fid: ?FuncId = blk_uf: {
                    if (sel_author) |sf| {
                        break :blk_uf self.selectedFuncId(sf);
                    }
                    if (ufcs_fd != null) {
                        if (!self.lowered_functions.contains(eff_field)) {
                            self.lazyLowerFunction(eff_field);
                        }
                    }
                    break :blk_uf self.resolveFuncByName(eff_field);
                };
                if (ufcs_fid) |fid| {
                    const func = &self.module.functions.items[@intFromEnum(fid)];
                    const ret_ty = func.ret;
                    const params = func.params;
                    // Same implicit address-of as a struct-defined method: if the
                    // free function's first param is `*T` and the receiver is a
                    // value `T`, pass its address instead of a by-value copy
                    self.fixupMethodReceiver(&method_args, func, effective_obj_node, obj_ty, recv_place);
                    if (ufcs_arity_fd) |fd| self.appendDefaultArgs(fd, &method_args, c.callee, null, null);
                    const final_args = self.prependCtxIfNeeded(func, method_args.items);
                    self.coerceCallArgs(final_args, params);
                    return self.builder.call(fid, final_args, ret_ty);
                }
                return self.emitError(eff_field, c.callee.span);
            }

            // A fn by this name exists but is not dot-callable: tailored help.
            if (ufcs_fd != null) {
                if (self.diagnostics) |d| {
                    const id = d.addFmtId(.err, c.callee.span, "'{s}' is not a ufcs function — a plain function does not dispatch via dot-call", .{fa.field});
                    d.addHelpFmt(id, c.callee.span, null, "call it directly (`{s}(receiver, ...)`) or declare it `{s} :: ufcs (...) {{ ... }}`", .{ fa.field, fa.field });
                }
                return self.poison(.unresolved);
            }
            return self.emitMiss(fa.field, c.callee.span, .dot_call);
        },
        .enum_literal => |el| {
            const target_opt: ?TypeId = self.target_type;

            // Try struct-method dispatch first: .{...}.method() where target is a struct
            if (target_opt) |tgt| {
                if (!tgt.isBuiltin()) {
                    const target_info = self.module.types.get(tgt);
                    if (target_info == .@"struct") {
                        const struct_name = self.module.types.typeName(tgt);
                        const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ struct_name, el.name }) catch el.name;
                        if (self.plainStructMethod(tgt, el.name)) |method| {
                            const fd = method.fd;
                            const dispatch_name = self.plainStructMethodName(method);
                            if (fd.type_params.len > 0) return self.lowerGenericCall(fd, dispatch_name, c, args.items);
                            if (self.checkCallArity(fd, dispatch_name, args.items.len, false, c.callee.span)) return self.poison(.unresolved);
                            self.appendDefaultArgs(fd, &args, c.callee, null, null);
                            const fid = self.ensurePlainStructMethodLowered(method);
                            const func = &self.module.functions.items[@intFromEnum(fid)];
                            const ret_ty = func.ret;
                            const params = func.params;
                            const final_args = self.prependCtxIfNeeded(func, args.items);
                            self.coerceCallArgs(final_args, params);
                            return self.builder.call(fid, final_args, ret_ty);
                        }
                        if (self.hasPlainStructAuthor(tgt))
                            return self.emitError(el.name, c.callee.span);
                        if (self.program_index.lookup(.function, qualified)) |fd| {
                            if (fd.type_params.len > 0) {
                                return self.lowerGenericCall(fd, qualified, c, args.items);
                            }
                            if (!self.lowered_functions.contains(qualified)) {
                                self.lazyLowerFunction(qualified);
                            }
                        }
                        if (self.resolveFuncByName(qualified)) |fid| {
                            const func = &self.module.functions.items[@intFromEnum(fid)];
                            const ret_ty = func.ret;
                            const params = func.params;
                            const final_args = self.prependCtxIfNeeded(func, args.items);
                            self.coerceCallArgs(final_args, params);
                            return self.builder.call(fid, final_args, ret_ty);
                        }
                    }
                }
            }

            // .Variant(payload) — payload enum construction, or the else member
            // of an integer-backed enum. Requires the target to be one of those.
            const target = blk: {
                if (target_opt) |tgt| {
                    // A `?E` destination constructs the E and wraps at the
                    // coercion site — resolve through optional layers, same
                    // as the bare-literal path.
                    var t = tgt;
                    while (!t.isBuiltin()) {
                        const info = self.module.types.get(t);
                        if (info == .@"enum" and (info.@"enum".hasPayload() or self.isElseMember(t, el.name))) break :blk t;
                        if (info != .optional) break;
                        t = info.optional.child;
                    }
                }
                if (self.diagnostics) |diags| {
                    diags.addFmt(.err, c.callee.span, "cannot infer enum type for '.{s}' \u{2014} use an explicit type or assign to a typed variable", .{el.name});
                }
                return self.poison(.unresolved);
            };
            // Validate the variant EXISTS before resolving its index —
            // `resolveVariantIndex` returns 0 for an unknown name, which would
            // silently build the zeroth variant (`.int_(7)` on a renamed enum
            // constructing `.null`). `target` is a payload enum per the blk above.
            if (self.elseMemberCall(target, el.name, args.items, c.callee.span)) |ref| return ref;
            if (!self.hasVariant(target, el.name)) {
                self.emitBadEnumVariant(target, self.module.types.get(target).@"enum", el.name, c.callee.span);
                return self.builder.enumInit(0, Ref.none, target);
            }
            // ORDINAL indexes `fields[]`; the EXPLICIT tag value is stored at
            // runtime so a payloadful match/C-interop agree.
            const ord = self.resolveVariantIndex(target, el.name);
            const tag = self.resolveVariantValue(target, el.name);
            var payload = if (args.items.len > 0) args.items[0] else Ref.none;
            // Coerce payload to match the field type. Coerce from the value's
            // ACTUAL lowered type (`getRefType`), not a re-inference of the
            // arg node: an anonymous payload literal (`.key_up(.{ ... })`)
            // re-infers as the STEERING target (the union type itself, from a
            // return/binding context), and that phantom `union → payload`
            // mismatch trips the unmodeled-coercion guard. The
            // lowered ref's type is authoritative.
            if (!payload.isNone() and !target.isBuiltin()) {
                const info = self.module.types.get(target);
                if (info == .@"enum") {
                    const variants = info.@"enum".variants;
                    if (ord < variants.len and variants[ord].payload != .void) {
                        const field_ty = variants[ord].payload;
                        const payload_ty = self.builder.getRefType(payload);
                        if (field_ty != payload_ty) {
                            payload = self.coerceToType(payload, payload_ty, field_ty);
                        }
                    }
                }
            }
            return self.builder.enumInit(tag, payload, target);
        },
        else => {
            // Indirect call through an expression: closure values use
            // `call_closure`, fn pointers `call_indirect`.
            const cv = callee_value.?;
            if (callValue(self, cv, c, args.items, c.callee.span)) |r| return r;
            // An unknown callee still dispatches with the fn-pointer ABI: the
            // implicit ctx is prepended when the pointee's convention wants it.
            var final_args = std.ArrayList(Ref).empty;
            defer final_args.deinit(self.alloc);
            if (self.fnPtrTypeWantsCtx(cv.ty)) {
                final_args.append(self.alloc, self.current_ctx_ref) catch unreachable;
            }
            final_args.appendSlice(self.alloc, args.items) catch unreachable;
            const owned = self.alloc.dupe(Ref, final_args.items) catch unreachable;
            return self.builder.emit(.{ .call_indirect = .{ .callee = cv.ref, .args = owned } }, .i64);
        },
    }
}

/// What an identifier argument naming local storage of `T` passes to a `*T`
/// parameter: that storage's address, so the callee's writes reach it. An
/// enclosing function's storage, reached across a nested function's or a
/// compile-time evaluation's boundary, has no address here. Null when
/// `binding` is no storage of the pointee's type.
pub fn localArgAddress(self: *Lowering, arg: *const Node, binding: lower.Binding, param_ty: TypeId) ?Ref {
    if (!binding.is_alloca or !self.module.types.sameType(binding.ty, self.module.types.get(param_ty).pointer.pointee)) return null;
    const name = arg.data.identifier.name;
    const sb = self.scope.?.lookupBoundary(name);
    if (sb.crossed != .none) return self.crossedBinding(name, arg.span, sb, param_ty);
    self.exposeAddress(binding);
    return self.builder.emit(.{ .addr_of = .{ .operand = binding.ref } }, param_ty);
}

/// Lowers the argument bound to parameter slot `ai` under that parameter's
/// demand: its value, or what a destination-first, build-block or cursor
/// parameter takes in place of one.
fn lowerCallArg(self: *Lowering, arg: *const Node, ai: usize, param_types: []const ParamDemand, enum_payload_ty: ?TypeId) Ref {
    // Beyond the declared parameters the ambient target stands — a
    // C-variadic tail types from it — and no signature rides with it.
    var dem = self.enterDemand(if (ai < param_types.len) param_types[ai] else null);
    defer dem.restore();
    const pt: ?TypeId = if (ai < param_types.len) param_types[ai].coerceType() else null;
    if (enum_payload_ty) |ept| {
        if (ai == 0) self.target_type = ept;
    }
    // A `$I/@Init(T)` parameter is destination-first (spec §5.2): the
    // argument is NOT evaluated at the call boundary. Form the recipe and
    // pass it; the callee decides when — and whether — the expression runs.
    // This precedes every value-shaped arm below, all of which would evaluate.
    if (pt) |ptv| {
        if (self.initTargetOf(ptv)) |target| return self.formInitPlan(arg, target);
        // A `$B/@BuildBlock(P)` parameter takes the trailing block's body
        // (§6.2 rule 1) or a block already formed (rule 2). Neither is an
        // ordinary value, so this precedes every value-shaped arm below.
        if (self.blockProtocolOf(ptv)) |protocol| return self.formBuildBlock(arg, protocol);
        // A `@VaList` parameter is the C boundary: the argument names a
        // live list and its PLACE crosses. Precedes every value-shaped arm
        // below — a cursor has no value form for them to read.
        if (self.boundaryCursorArg(arg, ptv)) |r| return r;
    }
    // Implicit float→int narrowing of a compile-time float argument
    // (incl. an expanded `param: T = expr` default) follows the unified
    // rule: an integral comptime float folds, a non-integral one errors.
    if (pt) |ptv| {
        if (self.foldComptimeFloatInit(arg, ptv)) |folded| return folded;
    }
    // Implicit address-of: when param expects *T and arg is an identifier
    // with an alloca of type T, pass the alloca pointer directly (reference
    // semantics, so mutations through the pointer are visible to the caller).
    if (pt != null and arg.data == .identifier) {
        const ptv = pt.?;
        if (!ptv.isBuiltin()) {
            const pti = self.module.types.get(ptv);
            if (pti == .pointer) {
                const nm = arg.data.identifier.name;
                const local = if (self.scope) |scope| scope.lookup(nm) else null;
                if (local) |binding| {
                    if (self.localArgAddress(arg, binding, ptv)) |address| return address;
                } else if (self.resolveGlobalRef(nm, null)) |gi| {
                    // MUTABLE global arg to a `*T` param: pass the global's
                    // LIVE address (`global_addr` via lowerExprAsPtr), not a
                    // loaded copy the callee would mutate in vain — the
                    // explicit-call sibling of the UFCS-receiver rule.
                    // A `::` const global is excluded (no `*T` into `.rodata`
                    // — would SIGBUS / slip past the const-write guard); it
                    // falls through to the value copy below.
                    if (self.module.types.sameType(gi.ty, pti.pointer.pointee) and !self.rootIsConstant(nm)) {
                        const ptr_ty = self.module.types.ptrTo(gi.ty);
                        const place = self.lowerExprAsPtr(arg);
                        if (self.builder.getRefType(place) == ptr_ty) return place;
                        return self.builder.emit(.{ .addr_of = .{ .operand = place } }, ptr_ty);
                    }
                }
            }
        }
    }
    // Implicit address-of for compound lvalues (field access / index /
    // deref / force-unwrapped optional place): when the param expects `*T`
    // and the arg is an addressable lvalue of type `T`, pass the lvalue's
    // real address (GEP) — same reference semantics as the identifier case
    // above.
    if (pt != null and (arg.data == .field_access or arg.data == .index_expr or arg.data == .deref_expr or
        ((self.fieldCall(arg) != null or arg.data == .force_unwrap) and self.exprHasAddressableStorage(arg))))
    {
        const ptv = pt.?;
        if (!ptv.isBuiltin()) {
            const pti = self.module.types.get(ptv);
            if (pti == .pointer and self.inferExprType(arg) == pti.pointer.pointee) {
                // `lowerExprAsPtr` yields the lvalue's address, typed
                // either as `*T` already (index/deref) or as the pointee
                // `T` (a field "place" ref); normalize to `*T` — exactly
                // what `@field_access` does.
                self.exposeAddressOf(arg);
                const place = self.lowerExprAsPtr(arg);
                const place_ty = self.builder.getRefType(place);
                if (place_ty == ptv) return place;
                if (place_ty == pti.pointer.pointee) return self.builder.emit(.{ .addr_of = .{ .operand = place } }, ptv);
            }
        }
    }
    // Concrete lvalue → interface param: erase NODE-AWARE so the lvalue
    // BORROWS (`mem.free(gpa, t)` aliases gpa) — the node-less coerceCallArgs
    // layer would misread the lvalue as an rvalue and refuse.
    if (pt) |ptv| {
        if (protocolArgErasure(self, arg, ptv)) |r| return r;
    }
    // Concrete lvalue → `*Protocol` param: the borrowed-VIEW coercion
    // (erasure model). Take the lvalue's REAL address,
    // build the borrow-mode protocol value around it (ctx = that address,
    // so mutations through the view reach the original), spill the value
    // to a frame slot and pass the slot's address. Mirrors the implicit
    // address-of arms above; rvalue args never reach here (no lvalue
    // shape) and are refused at the node-less layer (coerceCallArgs).
    if (pt != null and (arg.data == .identifier or arg.data == .field_access or
        arg.data == .index_expr or arg.data == .deref_expr or (self.fieldCall(arg) != null and self.exprHasAddressableStorage(arg))))
    {
        const ptv = pt.?;
        if (!ptv.isBuiltin()) {
            const pti = self.module.types.get(ptv);
            if (pti == .pointer and self.getProtocolInfo(pti.pointer.pointee) != null) {
                const cty = self.inferExprType(arg);
                if (cty != .unresolved and !cty.isBuiltin() and cty != pti.pointer.pointee and
                    self.getProtocolInfo(cty) == null and self.module.types.get(cty) == .@"struct")
                {
                    const place = self.lowerExprAsPtr(arg);
                    const place_ty = self.builder.getRefType(place);
                    const addr = if (place_ty == cty)
                        self.builder.emit(.{ .addr_of = .{ .operand = place } }, self.module.types.ptrTo(cty))
                    else
                        place;
                    if (self.viewOfConcreteAddr(addr, cty, ptv)) |v| return v;
                }
            }
        }
    }
    // An argument is a VALUE position: a block-form `if C { A } else { B }`
    // / `match` used directly as an argument yields its branch value, not a
    // statement-if's bare `void 0`.
    const saved_fbv = self.force_block_value;
    self.force_block_value = true;
    const val = self.lowerExpr(arg);
    self.force_block_value = saved_fbv;
    // Passing a `*T` where a `T` value is expected — a by-reference loop
    // capture (`for *m in xs`), a `*T` parameter, or any pointer local —
    // otherwise slips through to LLVM as an opaque "call parameter type
    // does not match function signature" verifier error. Flag it at the
    // call site with a `.*` fix-it.
    if (pt) |ptv| {
        const vt = self.builder.getRefType(val);
        const vti = self.module.types.get(vt);
        if (vti == .pointer and self.module.types.sameType(vti.pointer.pointee, ptv)) {
            if (self.diagnostics) |d| {
                const tn = self.formatTypeName(ptv);
                if (arg.data == .identifier) {
                    const nm = arg.data.identifier.name;
                    const lead: []const u8 = if (self.refCapturePointee(arg) != null) "by-reference loop capture" else "argument";
                    const fix = std.fmt.allocPrint(self.alloc, "{s}.*", .{nm}) catch nm;
                    const pid = d.addFmtId(.err, arg.span, "{s} '{s}' has type '*{s}', but '{s}' is expected here", .{ lead, nm, tn, tn });
                    d.addHelpFmt(pid, arg.span, fix, "dereference it to pass the value: `{s}`", .{fix});
                } else {
                    const pid = d.addFmtId(.err, arg.span, "this argument has type '*{s}', but '{s}' is expected here", .{ tn, tn });
                    d.addHelpFmt(pid, arg.span, null, "dereference it with `.*` to pass the value", .{});
                }
            }
        }
    }
    return val;
}

/// Emit a diagnostic for code that needs `Context` (allocator
/// protocol, `push .{...}` / `push Context{...}`, the `context` identifier) when
/// the program hasn't registered the type — i.e. doesn't transitively
/// import `modules/std.sx`. Returns a placeholder Ref so the lowering
/// can keep going and surface any additional errors.
pub fn diagnoseMissingContext(self: *Lowering, what: []const u8) Ref {
    if (self.diagnostics) |d| {
        const span = ast.Span{ .start = 0, .end = 0 };
        const id = d.addFmtId(.err, span, "{s} requires the Context type — add `@import \"modules/std.sx\";` (or a module that imports it)", .{what});
        // A no-context build may still COMPILE `@context.extend`
        // declarations (they are inert without Context). Show what the
        // program's context would have been, so the demand is traceable.
        self.noteRegisteredContextFields(id);
    }
    return self.poison(.unresolved);
}

/// The `Allocator` value currently installed as `context.allocator`.
pub fn ambientAllocator(self: *Lowering) ?Ref {
    if (!self.implicit_ctx_enabled or self.current_ctx_ref == Ref.none) return null;
    const ctx_ty = self.module.types.findByName(self.module.types.internString("Context")) orelse return null;
    const af = self.contextFieldByName("allocator") orelse return null;
    const ctx = self.builder.load(self.current_ctx_ref, ctx_ty);
    return self.builder.structGet(ctx, af.index, af.ty);
}

/// Prepend the caller's current `__sx_ctx` to `args` when the callee
/// has the implicit context param. Returns either the original `args`
/// (when no prepend is needed) or a newly-allocated slice with ctx at
/// slot 0. The returned slice is mutable so callers can pass it
/// straight into `coerceCallArgs`. Direct callers that built the args
/// themselves with __sx_ctx already prepended (protocol thunks, FFI
/// wrappers) should NOT call this — they already manage slot 0.
pub fn prependCtxIfNeeded(self: *Lowering, callee: *const Function, args: []Ref) []Ref {
    if (!callee.has_implicit_ctx) return args;
    const new_args = self.alloc.alloc(Ref, args.len + 1) catch return args;
    new_args[0] = self.current_ctx_ref;
    @memcpy(new_args[1..], args);
    return new_args;
}

/// Concrete arg at an INTERFACE param target: erase NODE-AWARE so
/// `buildProtocolErasure` classifies from the AST and BORROWS lvalues
/// (`mem.free(gpa, t)` aliases `gpa`). A literal-with-init-block materializes
/// through a temp slot, which the node-LESS refStorageAddress heuristic
/// would misread as an lvalue. Returns null when the shape doesn't apply
/// (caller falls through to its normal path).
fn protocolArgErasure(self: *Lowering, arg: *const Node, pt: TypeId) ?Ref {
    if (self.getProtocolInfo(pt) == null) return null;
    const cty = self.inferExprType(arg);
    if (cty == .unresolved or cty == pt or cty == .any or cty.isBuiltin()) return null;
    if (self.getProtocolInfo(cty) != null) return null; // already erased
    const ci = self.module.types.get(cty);
    if (ci != .@"struct" and ci != .pointer) return null;
    const val = self.lowerExpr(arg);
    return self.buildProtocolErasure(val, arg, cty, pt);
}

fn protocolHasMethod(proto_info: anytype, name: []const u8) bool {
    for (proto_info.methods) |m| {
        if (std.mem.eql(u8, m.name, name)) return true;
    }
    return false;
}

/// The IR function a name denotes. The name selects ONE declaration and that
/// declaration owns its function, so two same-spelled declarations, or an sx
/// function and the C symbol a renamed extern binds, never answer for each
/// other. A name no declaration owns — a monomorph instance, a thunk — is
/// answered by the module's own symbol index, under its C symbol when it names
/// a renamed extern.
pub fn resolveFuncByName(self: *Lowering, name: []const u8) ?FuncId {
    if (self.program_index.lookup(.function, name)) |fd| {
        if (self.declFuncId(fd)) |fid| return fid;
    }
    const symbol = self.extern_name_map.get(name) orelse name;
    return self.module.funcIdByName(self.module.types.internString(symbol));
}

/// The `BuiltinId` (IR op tag) a call lowers to, or null when the name has no
/// `call_builtin` form. `BuiltinId` is an IR-level concern — which op the
/// instruction carries — and is deliberately NOT the same axis as the registry's
/// `Id`, which says which DECLARATION was called.
///
/// "print" is not here — it's a comptime-expanded function, not a builtin.
/// "out" is not either — it's a plain sx function over libc `write`.
pub fn resolveBuiltin(name: []const u8) ?inst_mod.BuiltinId {
    // Every name must be a registered intrinsic to get a builtin op at all.
    const id = intrinsics.findByName(name) orelse return null;
    return switch (id) {
        .@"@mathSqrt" => .math_sqrt,
        .@"@mathAbs" => .math_abs,
        .@"@mathFloor" => .math_floor,
        .@"@mathCeil" => .math_ceil,
        .@"@mathTrunc" => .math_trunc,
        .@"@mathRound" => .math_round,
        .@"@mathCopySign" => .math_copysign,
        .@"@mathFma" => .math_fma,
        .@"@mathSin" => .math_sin,
        .@"@mathCos" => .math_cos,
        .@"@mathTan" => .math_tan,
        .@"@mathAsin" => .math_asin,
        .@"@mathAcos" => .math_acos,
        .@"@mathAtan" => .math_atan,
        .@"@mathAtan2" => .math_atan2,
        .@"@mathExp" => .math_exp,
        .@"@mathExp2" => .math_exp2,
        .@"@mathLog" => .math_log,
        .@"@mathLog2" => .math_log2,
        .@"@mathLog10" => .math_log10,
        .@"@mathPow" => .math_pow,
        .@"@mathAddOverflow" => .math_add_overflow,
        .@"@mathSubOverflow" => .math_sub_overflow,
        .@"@mathMulOverflow" => .math_mul_overflow,
        .@"@mathSaturatingAdd" => .math_saturating_add,
        .@"@mathSaturatingSub" => .math_saturating_sub,
        .@"@bitLeadingZeros" => .bit_leading_zeros,
        .@"@bitTrailingZeros" => .bit_trailing_zeros,
        .@"@bitCountOnes" => .bit_count_ones,
        .@"@bitByteSwap" => .bit_byte_swap,
        .@"@bitReverse" => .bit_reverse,
        .@"@bitRotateLeft" => .bit_rotate_left,
        .@"@bitRotateRight" => .bit_rotate_right,
        .@"@simdMask" => .simd_mask,
        .@"@simdSelect" => .simd_select,
        .@"@simdMin" => .simd_min,
        .@"@simdMax" => .simd_max,
        .@"@simdReduceAdd" => .simd_reduce_add,
        .@"@simdReduceMin" => .simd_reduce_min,
        .@"@simdReduceMax" => .simd_reduce_max,
        .@"@sizeOf" => .@"@sizeOf",
        .@"@alignOf" => .@"@alignOf",

        // No `call_builtin` form. The reflection intrinsics fold to a constant in
        // `tryLowerReflectionCall`; `type_name` / `type_is_unsigned` / `@typeInfo`
        // DO have builtin ops but are emitted directly by their folds (as the
        // non-static fallback), never routed through here; the atomics lower to
        // dedicated atomic ops. Listed exhaustively on purpose — a new intrinsic
        // must decide here rather than fall through a catch-all.
        .@"@typeOf",
        .@"@typeName",
        .@"@pointeeType",
        .@"@isFlags",
        .@"@errorName",
        .@"@errorPayload",
        .@"@len",
        .@"@field",
        .@"@inner",
        .@"@typeEq",
        .@"@unbox",
        .@"@tag",
        .@"@variant",
        .@"@as",
        .@"@convert",
        .@"@coerce",
        .@"@intCast",
        .@"@reinterpret",
        .@"@anyElement",
        .@"@rawAnyData",
        .@"@rawMakeAny",
        .@"@typeInfo",
        .@"@atomicLoad",
        .@"@atomicStore",
        .@"@atomicFetchAdd",
        .@"@atomicFetchSub",
        .@"@atomicFetchAnd",
        .@"@atomicFetchOr",
        .@"@atomicFetchXor",
        .@"@atomicFetchMin",
        .@"@atomicFetchMax",
        .@"@atomicSwap",
        .@"@atomicFence",
        .@"@atomicCmpxchg",
        .@"@atomicCmpxchgWeak",
        .@"@volatileLoad",
        .@"@volatileStore",
        .@"@simdSplat",
        .@"@isComptime",
        .@"@tests",
        .@"@error",
        .@"@vaStart",
        .@"@vaArg",
        .@"@vaCopy",
        .@"@vaEnd",
        .@"@envType",
        .@"@envOf",
        .@"@callPtr",
        // evaluate-only: the VM services these; they never lower at all.
        .@"@rawDeclareType",
        .@"@rawRegisterType",
        .@"@cObjectPaths",
        .@"@linkLibraries",
        .@"@emitObject",
        .@"@link",
        .@"@buildFlags",
        .@"@comptimeFsOpen",
        .@"@comptimeFsClose",
        .@"@comptimeFsRead",
        .@"@comptimeFsWrite",
        .@"@comptimeFsSeek",
        .@"@comptimeFsSetLength",
        .@"@comptimeFsModifiedSeconds",
        .@"@comptimeFsAccess",
        .@"@comptimeFsCreateDir",
        .@"@comptimeFsDeleteFile",
        .@"@comptimeFsDeleteDir",
        .@"@comptimeFsRename",
        .@"@comptimeFsSetMode",
        .@"@comptimeFsSetModifiedSeconds",
        .@"@comptimeFsRealPath",
        .@"@comptimeFsSymLink",
        .@"@comptimeFsReadLink",
        .@"@comptimeFsOpenDir",
        .@"@comptimeFsReadDir",
        .@"@comptimeFsCloseDir",
        .@"@buildOptions",
        .@"@onBuild",
        .@"@rawIntern",
        .@"@rawTextOf",
        .@"@rawFindType",
        .@"@rawTypeKind",
        .@"@rawTypeName",
        .@"@rawFieldCount",
        .@"@rawFieldName",
        .@"@rawFieldType",
        .@"@rawVariantValue",
        .@"@rawPointerTo",
        => null,
    };
}

// ── Generic calls ─────────────────────────────────────────────

/// Build `tp.name -> TypeId` bindings for a generic call.
/// `args_ast` must be parallel to `fd.params`; for dot-calls the caller
/// prepends the receiver's AST node so positions align with `fd.params[0] = self`.
/// Caller owns the returned map and must call `.deinit()`.
/// Lower a call to a generic function by monomorphizing it with inferred type arguments.
pub fn lowerGenericCall(self: *Lowering, fd: *const ast.FnDecl, base_name: []const u8, call_node: *const ast.Call, lowered_args: []Ref) Ref {
    var bindings = callBindings(self, fd, call_node.callee.span, call_node.args, lowered_args, null) orelse return self.poison(.unresolved);
    defer bindings.deinit();

    const types_passed_explicitly = self.genericResolver().typesPassedExplicitly(fd, call_node.args);
    const mangled_name = self.genericResolver().mangleGenericName(base_name, fd, &bindings, null);

    const instance = blk: {
        self.mono_sites.append(self.alloc, .{
            .source = call_node.callee.source_file orelse self.current_source_file,
            .span = call_node.callee.span,
            .caller_func = self.builder.cursor.func,
        }) catch {};
        defer self.mono_sites.items.len -= 1;
        break :blk self.monomorphizeFunction(fd, mangled_name, &bindings, null);
    };
    if (instance) |fid| {
        const func = &self.module.functions.items[@intFromEnum(fid)];
        const ret_ty = func.ret;
        const params = func.params;
        // Build value-only args (skip type param declaration args)
        var value_args = std.ArrayList(Ref).empty;
        defer value_args.deinit(self.alloc);
        var arg_idx: usize = 0;
        for (fd.params) |p| {
            if (isTypeParamDecl(&p, fd.type_params)) {
                if (types_passed_explicitly) arg_idx += 1;
                continue;
            }
            if (arg_idx < lowered_args.len) {
                value_args.append(self.alloc, lowered_args[arg_idx]) catch unreachable;
            }
            arg_idx += 1;
        }
        // A C-variadic monomorph takes whatever follows its fixed parameters:
        // the tail arguments ride behind the value params and cross under the
        // shared promotion/admissibility rule.
        const fixed_count = value_args.items.len;
        if (func.is_c_variadic) {
            while (arg_idx < lowered_args.len) : (arg_idx += 1) {
                value_args.append(self.alloc, lowered_args[arg_idx]) catch unreachable;
            }
        }
        const final_args = self.prependCtxIfNeeded(func, value_args.items);
        self.coerceCallArgs(final_args, params);
        if (func.is_c_variadic) {
            const ctx_off: usize = final_args.len - value_args.items.len;
            self.promoteCVariadicArgs(final_args, ctx_off + fixed_count);
        }
        return self.builder.call(fid, final_args, ret_ty);
    }

    return self.emitError(base_name, call_node.callee.span);
}

/// The arguments a monomorph of generic `fd` takes, from `lowered` parallel to
/// `args_ast` (a dot-call's receiver first). A type parameter's declaration
/// takes no argument: the type argument a call spells for it is bound, not
/// passed. Each omitted trailing parameter takes its default under `own` and
/// `values`. Caller owns the list.
fn monomorphArgs(
    self: *Lowering,
    fd: *const ast.FnDecl,
    args_ast: []const *const Node,
    lowered: []const Ref,
    call_site: *const Node,
    own: std.StringHashMap(TypeId),
    values: ?*const std.StringHashMap(lower.BoundInteger),
) std.ArrayList(Ref) {
    const types_explicit = self.genericResolver().typesPassedExplicitly(fd, args_ast);
    var out = std.ArrayList(Ref).empty;
    var arg_idx: usize = 0;
    for (fd.params, 0..) |*p, pi| {
        if (isTypeParamDecl(p, fd.type_params)) {
            if (types_explicit) arg_idx += 1;
            continue;
        }
        defer arg_idx += 1;
        if (arg_idx < lowered.len) {
            out.append(self.alloc, lowered[arg_idx]) catch unreachable;
        } else {
            const dv = self.lowerDefaultArg(fd, pi, call_site, own, values) orelse break;
            out.append(self.alloc, dv) catch unreachable;
        }
    }
    return out;
}

/// The bindings a call mangles and monomorphizes on: what the argument NODES
/// say, then what the lowered callable arguments ARE. `args_ast` and `lowered`
/// are parallel to `fd.params`; a dot-call prepends its receiver to both.
///
/// Null once a type argument the call cannot bind is diagnosed: monomorphizing
/// with it unbound stamps `.unresolved` through the body. An `@Init` binder
/// waits on the binders its target names, so those are named first. A binder
/// `integers` names is an integer parameter of the receiver's instance
/// (`self: *Buf(N)`), which the call does not bind.
fn callBindings(
    self: *Lowering,
    fd: *const ast.FnDecl,
    span: ast.Span,
    args_ast: []const *const Node,
    lowered: []Ref,
    integers: ?*const std.StringHashMap(lower.BoundInteger),
) ?std.StringHashMap(TypeId) {
    var bindings = self.genericResolver().buildTypeBindings(fd, args_ast);
    liftChannellessCallables(self, fd, span, args_ast, lowered);
    bindCallableBinders(self, fd, args_ast, lowered, &bindings);
    for ([2]bool{ false, true }) |init_round| for (fd.type_params) |tp| {
        if (init_plan.isInitBinder(fd, tp.name) != init_round) continue;
        if (!self.genericResolver().bindsTypeArgument(tp, fd.body.source_file)) continue;
        if (bindings.contains(tp.name)) continue;
        if (integers) |values| if (values.contains(tp.name)) continue;
        if (self.diagnostics) |d| {
            d.addFmt(.err, span, "cannot infer generic type parameter '{s}' for '{s}' from this call's arguments", .{ tp.name, fd.name });
        }
        bindings.deinit();
        return null;
    };
    return bindings;
}

/// A callable argument with no error channel, at a bound that takes the
/// channel into a binder (`$F/() -> ($R, !$E)`), is lifted: the bound calls
/// it as `(R, !error {})`, with its result as the success.
fn liftChannellessCallables(self: *Lowering, fd: *const ast.FnDecl, span: ast.Span, args_ast: []const *const Node, lowered: []Ref) void {
    const types_explicit = self.genericResolver().typesPassedExplicitly(fd, args_ast);
    var arg_idx: usize = 0;
    for (fd.params) |*p| {
        if (isTypeParamDecl(p, fd.type_params)) {
            if (types_explicit) arg_idx += 1;
            continue;
        }
        defer arg_idx += 1;
        if (arg_idx >= lowered.len) return;
        if (!boundTakesChannel(p)) continue;
        const sig = self.callableSigOf(self.builder.getRefType(lowered[arg_idx])) orelse continue;
        if (self.errorChannelOf(sig.ret) != null) continue;
        lowered[arg_idx] = lower_closure.liftChannelless(self, lowered[arg_idx], sig, span);
    }
}

fn boundTakesChannel(p: *const ast.Param) bool {
    const bound = Lowering.callableBound(p.type_expr) orelse return false;
    const channel = Lowering.astChannelNode(bound.data.function_type_expr.return_type) orelse return false;
    return channel.data.error_type_expr.binder;
}

/// Rebind each type parameter a callable-binder argument speaks for from the
/// value that argument lowered to. A callable's type is its shape, not its
/// annotation: a `_{ … }` literal IS its env struct, and a lambda with no `-> R`
/// takes its return from its body — neither is known until the argument is
/// lowered. Binders the function-type bound introduces extract from that
/// signature. An argument that lowered to something uncallable keeps the
/// annotation's binding, so the bound diagnoses it.
fn bindCallableBinders(
    self: *Lowering,
    fd: *const ast.FnDecl,
    args_ast: []const *const Node,
    lowered_args: []Ref,
    bindings: *std.StringHashMap(TypeId),
) void {
    const types_explicit = self.genericResolver().typesPassedExplicitly(fd, args_ast);
    for (fd.type_params) |tp| {
        var arg_idx: usize = 0;
        for (fd.params) |param| {
            const is_type_decl = isTypeParamDecl(&param, fd.type_params);
            defer if (!is_type_decl) {
                arg_idx += 1;
            };
            if (is_type_decl) {
                if (types_explicit) arg_idx += 1;
                continue;
            }
            if (arg_idx >= lowered_args.len) continue;
            if (Lowering.callableBound(param.type_expr) == null) continue;
            if (!self.matchTypeParam(param.type_expr, tp.name)) continue;
            const arg_ref = lowered_args[arg_idx];
            const arg_ty = self.builder.getRefType(arg_ref);
            if (self.callableSigOf(arg_ty) == null) continue;
            if (self.extractTypeParam(param.type_expr, arg_ty, tp.name)) |ty| {
                bindings.put(tp.name, ty) catch {};
            }
        }
    }
}

/// The five `Ordering` variants by declaration-order tag. INVARIANT: the sx
/// `Ordering` enum (library/modules/std/atomic.sx) and the IR `AtomicOrdering`
/// enum (inst.zig) declare these variants in the SAME order, so a comptime-bound
/// ordering's tag indexes this list. Keep all three in sync.
fn atomicOrderingFromTag(tag: i128) ?inst_mod.AtomicOrdering {
    return switch (tag) {
        0 => .relaxed,
        1 => .acquire,
        2 => .release,
        3 => .acqRel,
        4 => .seqCst,
        else => null,
    };
}

/// Resolve an ordering argument to the IR `AtomicOrdering`. Accepts a bare enum
/// literal (`.seqCst`) OR a comptime-bound identifier (a `$o: Ordering` param
/// forwarded into the intrinsic — read its bound variant tag via
/// `comptimeIntNamed`). Returns null for a non-constant ordering — the caller
/// turns that into a loud diagnostic (never a silent default).
fn atomicOrderingFromNode(self: *Lowering, node: *const Node) ?inst_mod.AtomicOrdering {
    if (node.data == .enum_literal) {
        const n = node.data.enum_literal.name;
        if (std.mem.eql(u8, n, "relaxed")) return .relaxed;
        if (std.mem.eql(u8, n, "acquire")) return .acquire;
        if (std.mem.eql(u8, n, "release")) return .release;
        if (std.mem.eql(u8, n, "acqRel")) return .acqRel;
        if (std.mem.eql(u8, n, "seqCst")) return .seqCst;
        return null;
    }
    if (node.data == .identifier) {
        if (self.comptimeIntNamed(node.data.identifier.name)) |tag| return atomicOrderingFromTag(tag);
    }
    return null;
}

/// Is `name` one of `std/atomic.sx`'s intrinsics? Asks the registry, then
/// narrows by id — exhaustively, so a new intrinsic must classify itself here
/// instead of defaulting to "not an atomic".
fn isAtomicIntrinsic(name: []const u8) bool {
    const id = intrinsics.findByName(name) orelse return false;
    return switch (id) {
        .@"@atomicLoad",
        .@"@atomicStore",
        .@"@atomicFetchAdd",
        .@"@atomicFetchSub",
        .@"@atomicFetchAnd",
        .@"@atomicFetchOr",
        .@"@atomicFetchXor",
        .@"@atomicFetchMin",
        .@"@atomicFetchMax",
        .@"@atomicSwap",
        .@"@atomicFence",
        .@"@atomicCmpxchg",
        .@"@atomicCmpxchgWeak",
        => true,

        .@"@sizeOf",
        .@"@alignOf",
        .@"@typeOf",
        .@"@typeName",
        .@"@pointeeType",
        .@"@isFlags",
        .@"@errorName",
        .@"@errorPayload",
        .@"@len",
        .@"@field",
        .@"@inner",
        .@"@typeEq",
        .@"@unbox",
        .@"@tag",
        .@"@variant",
        .@"@as",
        .@"@convert",
        .@"@coerce",
        .@"@intCast",
        .@"@reinterpret",
        .@"@anyElement",
        .@"@rawAnyData",
        .@"@rawMakeAny",
        .@"@typeInfo",
        .@"@mathSqrt",
        .@"@mathAbs",
        .@"@mathFloor",
        .@"@mathCeil",
        .@"@mathTrunc",
        .@"@mathRound",
        .@"@mathCopySign",
        .@"@mathFma",
        .@"@mathSin",
        .@"@mathCos",
        .@"@mathTan",
        .@"@mathAsin",
        .@"@mathAcos",
        .@"@mathAtan",
        .@"@mathAtan2",
        .@"@mathExp",
        .@"@mathExp2",
        .@"@mathLog",
        .@"@mathLog2",
        .@"@mathLog10",
        .@"@mathPow",
        .@"@mathAddOverflow",
        .@"@mathSubOverflow",
        .@"@mathMulOverflow",
        .@"@mathSaturatingAdd",
        .@"@mathSaturatingSub",
        .@"@bitLeadingZeros",
        .@"@bitTrailingZeros",
        .@"@bitCountOnes",
        .@"@bitByteSwap",
        .@"@bitReverse",
        .@"@bitRotateLeft",
        .@"@bitRotateRight",
        .@"@simdMask",
        .@"@simdSplat",
        .@"@simdSelect",
        .@"@simdMin",
        .@"@simdMax",
        .@"@simdReduceAdd",
        .@"@simdReduceMin",
        .@"@simdReduceMax",
        .@"@volatileLoad",
        .@"@volatileStore",
        .@"@isComptime",
        .@"@tests",
        .@"@error",
        .@"@vaStart",
        .@"@vaArg",
        .@"@vaCopy",
        .@"@vaEnd",
        .@"@envType",
        .@"@envOf",
        .@"@callPtr",
        .@"@rawDeclareType",
        .@"@rawRegisterType",
        .@"@cObjectPaths",
        .@"@linkLibraries",
        .@"@emitObject",
        .@"@link",
        .@"@buildFlags",
        .@"@comptimeFsOpen",
        .@"@comptimeFsClose",
        .@"@comptimeFsRead",
        .@"@comptimeFsWrite",
        .@"@comptimeFsSeek",
        .@"@comptimeFsSetLength",
        .@"@comptimeFsModifiedSeconds",
        .@"@comptimeFsAccess",
        .@"@comptimeFsCreateDir",
        .@"@comptimeFsDeleteFile",
        .@"@comptimeFsDeleteDir",
        .@"@comptimeFsRename",
        .@"@comptimeFsSetMode",
        .@"@comptimeFsSetModifiedSeconds",
        .@"@comptimeFsRealPath",
        .@"@comptimeFsSymLink",
        .@"@comptimeFsReadLink",
        .@"@comptimeFsOpenDir",
        .@"@comptimeFsReadDir",
        .@"@comptimeFsCloseDir",
        .@"@buildOptions",
        .@"@onBuild",
        .@"@rawIntern",
        .@"@rawTextOf",
        .@"@rawFindType",
        .@"@rawTypeKind",
        .@"@rawTypeName",
        .@"@rawFieldCount",
        .@"@rawFieldName",
        .@"@rawFieldType",
        .@"@rawVariantValue",
        .@"@rawPointerTo",
        => false,
    };
}

/// Recognize the atomic intrinsics and lower them to dedicated atomic IR ops:
///   @atomicLoad($T, ptr: *T, o: Ordering) -> T
///   @atomicStore($T, ptr: *T, v: T, o: Ordering)
/// The `Ordering` arg MUST be a constant enum literal — read statically here and
/// baked into the op (the op carries no runtime ordering operand). `T` must be a
/// scalar of size 1/2/4/8/16. Both constraints are loud diagnostics, never silent
/// defaults. Returns null if `name` is not an atomic intrinsic.
///
/// Gated on the registry: a name reaches the ordering/type checks below only if
/// `modules/std/atomic.sx` declares it as an intrinsic.
pub fn tryLowerAtomicIntrinsic(self: *Lowering, name: []const u8, c: *const ast.Call) ?Ref {
    if (!isAtomicIntrinsic(name)) return null;

    // Fence is a standalone op — ordering only, no `$T`/ptr (different shape).
    if (std.mem.eql(u8, name, "@atomicFence")) {
        if (c.args.len != 1) {
            if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "atomicFence expects 1 argument", .{});
            return self.poison(.unresolved);
        }
        const ordering = atomicOrderingFromNode(self, c.args[0]) orelse {
            if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "fence ordering must be a constant ordering literal", .{});
            return self.poison(.unresolved);
        };
        // LLVM has no monotonic/unordered fence — `.relaxed` is invalid.
        if (ordering == .relaxed) {
            if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "fence ordering cannot be .relaxed (use .acquire / .release / .acqRel / .seqCst)", .{});
            return self.poison(.unresolved);
        }
        self.builder.emitVoid(.{ .atomic_fence = .{ .ordering = ordering } }, .void);
        return Ref.none; // fence has a void result
    }

    const is_load = std.mem.eql(u8, name, "@atomicLoad");
    const is_store = std.mem.eql(u8, name, "@atomicStore");
    const rmw_kind = rmwKindFromName(name); // @atomicFetchAdd/Sub/And/Or/Xor/Min/Max
    const is_cmpxchg = std.mem.eql(u8, name, "@atomicCmpxchg");
    const is_cmpxchg_weak = std.mem.eql(u8, name, "@atomicCmpxchgWeak");
    const is_cas = is_cmpxchg or is_cmpxchg_weak;
    if (!is_load and !is_store and rmw_kind == null and !is_cas) return null;

    // ($T, ptr[, operand/val], ordering): load=3, store/rmw=4.
    // cmpxchg ($T, ptr, expected, desired, success, failure): 6.
    const expected: usize = if (is_load) 3 else if (is_cas) 6 else 4;
    if (c.args.len != expected) {
        if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "{s} expects {d} arguments", .{ name, expected });
        return self.poison(.unresolved);
    }

    const elem_ty = self.resolveTypeArg(c.args[0]);
    // Atomic-eligible T = a SCALAR that LLVM can load/store atomically: integer,
    // float, bool, pointer, optional pointer (a null pointer word), enum
    // (integer-backed), or vector. Aggregates (struct/array/slice/string/tuple/…)
    // are rejected LOUDLY here — without the kind check a same-sized aggregate
    // (`[8]u8`, an 8-byte struct) slips through and the user gets a raw LLVM
    // verifier error instead of a clean diagnostic.
    const scalar_ok = switch (self.module.types.get(elem_ty)) {
        .signed, .unsigned, .usize, .isize, .f32, .f64, .bool, .pointer, .many_pointer, .@"enum", .vector => true,
        .optional => |o| switch (self.module.types.get(o.child)) {
            .pointer, .many_pointer => true,
            else => false,
        },
        else => false,
    };
    const size = self.typeSizeBytes(elem_ty);
    if (!scalar_ok or (size != 1 and size != 2 and size != 4 and size != 8 and size != 16)) {
        if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "atomic ops require a scalar type (integer/float/bool/pointer/optional pointer/enum/vector) of size 1/2/4/8/16 bytes — '{s}' is not eligible", .{self.formatTypeName(elem_ty)});
        return self.poison(.unresolved);
    }
    // RMW (A.1) is restricted to INTEGER types: arithmetic/bitwise/min-max on
    // floats (fadd/fsub) and pointers is out of scope — reject loudly rather
    // than emit invalid LLVM. A swap also takes a pointer or an optional
    // pointer: both are one pointer word.
    if (rmw_kind) |kind| {
        const int_ok = switch (self.module.types.get(elem_ty)) {
            .signed, .unsigned, .usize, .isize => true,
            .pointer, .many_pointer => kind == .xchg,
            .optional => |o| kind == .xchg and switch (self.module.types.get(o.child)) {
                .pointer, .many_pointer => true,
                else => false,
            },
            else => false,
        };
        if (!int_ok) {
            if (kind == .xchg) {
                if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "atomic swap requires an integer, a pointer or an optional pointer type — '{s}' is not eligible", .{self.formatTypeName(elem_ty)});
            } else {
                if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "atomic read-modify-write requires an integer type — '{s}' is not eligible", .{self.formatTypeName(elem_ty)});
            }
            return self.poison(.unresolved);
        }
    }
    // The `?T` result of a CAS is null on success. A bare pointer `T` is
    // refused: its `?T` is one pointer word, where a failure that read null
    // is a success. An optional pointer `T` gives a flagged `??*U`.
    if (is_cas) {
        const cas_ok = switch (self.module.types.get(elem_ty)) {
            .signed, .unsigned, .usize, .isize => true,
            .optional => |o| switch (self.module.types.get(o.child)) {
                .pointer, .many_pointer => true,
                else => false,
            },
            else => false,
        };
        if (!cas_ok) {
            if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "atomic compare-exchange requires an integer or an optional pointer type — '{s}' is not eligible", .{self.formatTypeName(elem_ty)});
            return self.poison(.unresolved);
        }
    }

    // CAS resolves TWO orderings (success, failure) and validates the LLVM rule
    // that the failure ordering may not be .release / .acqRel and may not be
    // stronger than the success ordering. Handled in its own branch (different
    // arity + dual-ordering shape) before the single-ordering path below.
    if (is_cas) {
        const succ_node = c.args[4];
        const fail_node = c.args[5];
        const success_ordering = atomicOrderingFromNode(self, succ_node) orelse {
            if (self.diagnostics) |d| d.addFmt(.err, succ_node.span, "atomic ordering must be a constant ordering literal (.relaxed / .acquire / .release / .acqRel / .seqCst)", .{});
            return self.poison(.unresolved);
        };
        const failure_ordering = atomicOrderingFromNode(self, fail_node) orelse {
            if (self.diagnostics) |d| d.addFmt(.err, fail_node.span, "atomic ordering must be a constant ordering literal (.relaxed / .acquire / .release / .acqRel / .seqCst)", .{});
            return self.poison(.unresolved);
        };
        // The FAILURE ordering describes a load that does NOT write, so LLVM
        // forbids .release / .acqRel there, and forbids it being stronger than
        // the SUCCESS ordering. Strength rank: relaxed=0 < acquire=release=1 <
        // acqRel=2 < seqCst=3.
        if (failure_ordering == .release or failure_ordering == .acqRel) {
            if (self.diagnostics) |d| d.addFmt(.err, fail_node.span, "atomic compare-exchange failure ordering cannot be .release or .acqRel (use .relaxed / .acquire / .seqCst)", .{});
            return self.poison(.unresolved);
        }
        if (atomicOrderingRank(failure_ordering) > atomicOrderingRank(success_ordering)) {
            if (self.diagnostics) |d| d.addFmt(.err, fail_node.span, "atomic compare-exchange failure ordering ('.{s}') cannot be stronger than the success ordering ('.{s}')", .{ @tagName(failure_ordering), @tagName(success_ordering) });
            return self.poison(.unresolved);
        }

        // The pointer takes no target type. The compared and the new value
        // convert to `T`, whatever type the result goes to.
        const saved_cas_target = self.target_type;
        defer self.target_type = saved_cas_target;
        self.target_type = null;
        const cas_ptr = self.lowerExpr(c.args[1]);
        self.target_type = elem_ty;
        const raw_cmp = self.lowerExpr(c.args[2]);
        const cmp = self.coerceToType(raw_cmp, self.builder.getRefType(raw_cmp), elem_ty);
        const raw_new = self.lowerExpr(c.args[3]);
        const new = self.coerceToType(raw_new, self.builder.getRefType(raw_new), elem_ty);
        // Result type is `?T` (null = success; failure carries the actual value).
        const opt_ty = self.module.types.optionalOf(elem_ty);
        return self.builder.emit(.{ .atomic_cmpxchg = .{
            .ptr = cas_ptr,
            .cmp = cmp,
            .new = new,
            .val_ty = elem_ty,
            .success_ordering = success_ordering,
            .failure_ordering = failure_ordering,
            .weak = is_cmpxchg_weak,
        } }, opt_ty);
    }

    const ord_node = c.args[expected - 1];
    const ordering = atomicOrderingFromNode(self, ord_node) orelse {
        if (self.diagnostics) |d| d.addFmt(.err, ord_node.span, "atomic ordering must be a constant ordering literal (.relaxed / .acquire / .release / .acqRel / .seqCst)", .{});
        return self.poison(.unresolved);
    };
    // Per-op ordering validity (LLVM rejects these). A load can't release; a
    // store can't acquire; neither can acqRel. (RMW accepts all orderings.)
    if (is_load and (ordering == .release or ordering == .acqRel)) {
        if (self.diagnostics) |d| d.addFmt(.err, ord_node.span, "atomic load ordering cannot be .release or .acqRel (use .relaxed / .acquire / .seqCst)", .{});
        return self.poison(.unresolved);
    }
    if (is_store and (ordering == .acquire or ordering == .acqRel)) {
        if (self.diagnostics) |d| d.addFmt(.err, ord_node.span, "atomic store ordering cannot be .acquire or .acqRel (use .relaxed / .release / .seqCst)", .{});
        return self.poison(.unresolved);
    }

    const saved_target = self.target_type;
    defer self.target_type = saved_target;
    self.target_type = null;
    const ptr = self.lowerExpr(c.args[1]);
    if (is_load) {
        return self.builder.emit(.{ .atomic_load = .{ .ptr = ptr, .ordering = ordering } }, elem_ty);
    }
    self.target_type = elem_ty;
    const raw_val = self.lowerExpr(c.args[2]);
    const val = self.coerceToType(raw_val, self.builder.getRefType(raw_val), elem_ty);
    if (rmw_kind) |kind| {
        // RMW returns the OLD value (result type = T).
        return self.builder.emit(.{ .atomic_rmw = .{ .ptr = ptr, .operand = val, .val_ty = elem_ty, .ordering = ordering, .kind = kind } }, elem_ty);
    }
    self.builder.emitVoid(.{ .atomic_store = .{ .ptr = ptr, .val = val, .val_ty = elem_ty, .ordering = ordering } }, .void);
    return Ref.none; // store has a void result
}

/// Is `name` one of the volatile-access intrinsics? Asks the registry, then
/// narrows by id — exhaustively, so a new intrinsic must classify itself here
/// instead of defaulting to "not a volatile access".
fn isVolatileIntrinsic(name: []const u8) bool {
    const id = intrinsics.findByName(name) orelse return false;
    return switch (id) {
        .@"@volatileLoad",
        .@"@volatileStore",
        => true,

        .@"@isComptime",
        .@"@tests",
        .@"@error",
        .@"@vaStart",
        .@"@vaArg",
        .@"@vaCopy",
        .@"@vaEnd",
        .@"@envType",
        .@"@envOf",
        .@"@callPtr",
        .@"@sizeOf",
        .@"@alignOf",
        .@"@typeOf",
        .@"@typeName",
        .@"@pointeeType",
        .@"@isFlags",
        .@"@errorName",
        .@"@errorPayload",
        .@"@len",
        .@"@field",
        .@"@inner",
        .@"@typeEq",
        .@"@unbox",
        .@"@tag",
        .@"@variant",
        .@"@as",
        .@"@convert",
        .@"@coerce",
        .@"@intCast",
        .@"@reinterpret",
        .@"@anyElement",
        .@"@rawAnyData",
        .@"@rawMakeAny",
        .@"@typeInfo",
        .@"@mathSqrt",
        .@"@mathAbs",
        .@"@mathFloor",
        .@"@mathCeil",
        .@"@mathTrunc",
        .@"@mathRound",
        .@"@mathCopySign",
        .@"@mathFma",
        .@"@mathSin",
        .@"@mathCos",
        .@"@mathTan",
        .@"@mathAsin",
        .@"@mathAcos",
        .@"@mathAtan",
        .@"@mathAtan2",
        .@"@mathExp",
        .@"@mathExp2",
        .@"@mathLog",
        .@"@mathLog2",
        .@"@mathLog10",
        .@"@mathPow",
        .@"@mathAddOverflow",
        .@"@mathSubOverflow",
        .@"@mathMulOverflow",
        .@"@mathSaturatingAdd",
        .@"@mathSaturatingSub",
        .@"@bitLeadingZeros",
        .@"@bitTrailingZeros",
        .@"@bitCountOnes",
        .@"@bitByteSwap",
        .@"@bitReverse",
        .@"@bitRotateLeft",
        .@"@bitRotateRight",
        .@"@simdMask",
        .@"@simdSplat",
        .@"@simdSelect",
        .@"@simdMin",
        .@"@simdMax",
        .@"@simdReduceAdd",
        .@"@simdReduceMin",
        .@"@simdReduceMax",
        .@"@atomicLoad",
        .@"@atomicStore",
        .@"@atomicFetchAdd",
        .@"@atomicFetchSub",
        .@"@atomicFetchAnd",
        .@"@atomicFetchOr",
        .@"@atomicFetchXor",
        .@"@atomicFetchMin",
        .@"@atomicFetchMax",
        .@"@atomicSwap",
        .@"@atomicFence",
        .@"@atomicCmpxchg",
        .@"@atomicCmpxchgWeak",
        .@"@rawDeclareType",
        .@"@rawRegisterType",
        .@"@cObjectPaths",
        .@"@linkLibraries",
        .@"@emitObject",
        .@"@link",
        .@"@buildFlags",
        .@"@comptimeFsOpen",
        .@"@comptimeFsClose",
        .@"@comptimeFsRead",
        .@"@comptimeFsWrite",
        .@"@comptimeFsSeek",
        .@"@comptimeFsSetLength",
        .@"@comptimeFsModifiedSeconds",
        .@"@comptimeFsAccess",
        .@"@comptimeFsCreateDir",
        .@"@comptimeFsDeleteFile",
        .@"@comptimeFsDeleteDir",
        .@"@comptimeFsRename",
        .@"@comptimeFsSetMode",
        .@"@comptimeFsSetModifiedSeconds",
        .@"@comptimeFsRealPath",
        .@"@comptimeFsSymLink",
        .@"@comptimeFsReadLink",
        .@"@comptimeFsOpenDir",
        .@"@comptimeFsReadDir",
        .@"@comptimeFsCloseDir",
        .@"@buildOptions",
        .@"@onBuild",
        .@"@rawIntern",
        .@"@rawTextOf",
        .@"@rawFindType",
        .@"@rawTypeKind",
        .@"@rawTypeName",
        .@"@rawFieldCount",
        .@"@rawFieldName",
        .@"@rawFieldType",
        .@"@rawVariantValue",
        .@"@rawPointerTo",
        => false,
    };
}

/// Recognize the volatile intrinsics and lower them to the volatile IR ops:
///   @volatileLoad($T, address: *T) -> T
///   @volatileStore($T, address: *T, value: T)
/// `T` may be any type with storage — the access is an ordinary typed
/// load/store that the optimizer must keep, so integers, floats, pointers and
/// aggregates all qualify. A valueless `T` (`void`, a constraint protocol, a
/// comptime `Type`) has nothing to access and is a loud diagnostic.
///
/// Gated on the registry: a name reaches the checks below only if
/// `modules/std/mem.sx` declares it as an intrinsic. The `@` sigil is part of
/// the name, and `contracts` refuses the declaration in any other module.
pub fn tryLowerVolatileIntrinsic(self: *Lowering, name: []const u8, c: *const ast.Call) ?Ref {
    if (!isVolatileIntrinsic(name)) return null;

    const is_load = std.mem.eql(u8, name, "@volatileLoad");
    const expected: usize = if (is_load) 2 else 3;
    if (c.args.len != expected) {
        reportIntrinsicError(self, c.callee.span, "{s} expects {d} arguments", .{ name, expected });
        return self.poison(.unresolved);
    }

    const elem_ty = self.resolveTypeArg(c.args[0]);
    const has_storage = switch (self.module.types.get(elem_ty)) {
        .void, .noreturn, .pack, .protocol, .type_value, .unresolved => false,
        else => true,
    };
    if (!has_storage or self.typeSizeBytes(elem_ty) == 0) {
        reportIntrinsicError(self, c.args[0].span, "volatile access requires a type with storage — '{s}' is not eligible", .{self.formatTypeName(elem_ty)});
        return self.poison(.unresolved);
    }

    const ptr = self.lowerExpr(c.args[1]);
    if (is_load) return self.builder.emit(.{ .volatile_load = .{ .operand = ptr } }, elem_ty);

    // `value: T` takes the coercion any typed parameter takes — `target_type`
    // steers literal lowering, `coerceToType` converts what a differently-typed
    // expression produced. The conversion belongs here: signedness lives in the
    // sx type, and the store the backend builds is one untyped value wide.
    const saved_target = self.target_type;
    self.target_type = elem_ty;
    defer self.target_type = saved_target;
    const raw_val = self.lowerExpr(c.args[2]);
    const val = self.coerceToType(raw_val, self.builder.getRefType(raw_val), elem_ty);

    self.builder.emitVoid(.{ .volatile_store = .{ .ptr = ptr, .val = val, .val_ty = elem_ty } }, .void);
    return Ref.none; // store has a void result
}

fn reportIntrinsicError(self: *Lowering, span: ast.Span, comptime fmt: []const u8, args: anytype) void {
    const d = self.diagnostics orelse return;
    if (self.mono_sites.items.len > 0) {
        const site = self.mono_sites.items[0];
        const saved_file = d.current_source_file;
        d.current_source_file = site.source;
        const id = d.addFmtId(.err, site.span, fmt, args);
        d.current_source_file = saved_file;
        d.addNoteFmt(id, span, "in generic instantiation here", .{});
    } else {
        d.addFmt(.err, span, fmt, args);
    }
}

/// Bit intrinsics (`modules/std/bits.sx`):
///   - `@bitLeadingZeros` / `@bitTrailingZeros` / `@bitCountOnes`: any integer -> `i64`
///   - `@bitByteSwap`: 8, 16, 32, or 64-bit integer -> same type
///   - `@bitReverse`: any integer -> same type
///   - `@bitRotateLeft` / `@bitRotateRight`: (any integer, any integer count) -> same type
/// Operands keep their own type so a wrong one is diagnosed at the call.
pub fn tryLowerBitIntrinsic(self: *Lowering, name: []const u8, c: *const ast.Call) ?Ref {
    const id = intrinsics.findByName(name) orelse return null;
    const bid: inst_mod.BuiltinId = switch (id) {
        .@"@bitLeadingZeros" => .bit_leading_zeros,
        .@"@bitTrailingZeros" => .bit_trailing_zeros,
        .@"@bitCountOnes" => .bit_count_ones,
        .@"@bitByteSwap" => .bit_byte_swap,
        .@"@bitReverse" => .bit_reverse,
        .@"@bitRotateLeft" => .bit_rotate_left,
        .@"@bitRotateRight" => .bit_rotate_right,
        else => return null,
    };
    const is_rotate = bid == .bit_rotate_left or bid == .bit_rotate_right;
    const expected_arity: usize = if (is_rotate) 2 else 1;
    if (c.args.len != expected_arity) {
        reportIntrinsicError(self, c.callee.span, "{s} expects {d} {s}", .{
            name,
            expected_arity,
            if (expected_arity == 1) "argument" else "arguments",
        });
        return self.poison(.unresolved);
    }
    const saved_target = self.target_type;
    self.target_type = null;
    const val = self.lowerExpr(c.args[0]);
    const ty = self.builder.getRefType(val);
    if (ty == .unresolved) {
        self.target_type = saved_target;
        return self.poison(.unresolved);
    }
    const val_layout = self.module.types.integerLayout(ty) orelse {
        self.target_type = saved_target;
        reportIntrinsicError(self, c.args[0].span, "{s} expects an integer, got '{s}'", .{ name, self.formatTypeName(ty) });
        return self.poison(.unresolved);
    };
    if (is_rotate) {
        const count = self.lowerExpr(c.args[1]);
        self.target_type = saved_target;
        const count_ty = self.builder.getRefType(count);
        if (count_ty == .unresolved) return self.poison(.unresolved);
        const count_layout = self.module.types.integerLayout(count_ty) orelse {
            reportIntrinsicError(self, c.args[1].span, "{s} expects an integer count, got '{s}'", .{ name, self.formatTypeName(count_ty) });
            return self.poison(.unresolved);
        };
        // Normalize `count` to `ty` representing Euclidean `count mod width`.
        // For power-of-2 widths (all standard 8/16/32/64-bit types), `llvm.fshl`/`fshr`
        // reduces its shift operand modulo `width` itself, and two's-complement
        // widen/narrow preserves residues mod 2^k with zero extra instructions.
        const width = val_layout.width;
        const shift_amt = if ((width & (width - 1)) == 0) blk: {
            if (count_layout.width < width) break :blk self.builder.widen(count, count_ty, ty);
            if (count_layout.width > width) break :blk self.builder.narrow(count, count_ty, ty);
            if (count_ty != ty) break :blk self.builder.emit(.{ .bitcast = .{ .operand = count, .from = count_ty, .to = ty } }, ty);
            break :blk count;
        } else blk: {
            const w_u64 = self.builder.constInt(@intCast(width), .u64);
            if (count_layout.signed) {
                const wide = if (count_layout.width < 64)
                    self.builder.widen(count, count_ty, .i64)
                else if (count_ty != .i64)
                    self.builder.emit(.{ .bitcast = .{ .operand = count, .from = count_ty, .to = .i64 } }, .i64)
                else
                    count;
                const w_i64 = self.builder.constInt(@intCast(width), .i64);
                const rem = self.builder.emit(.{ .mod = .{ .lhs = wide, .rhs = w_i64 } }, .i64);
                const pos = self.builder.add(rem, w_i64, .i64);
                const pos_u64 = self.builder.emit(.{ .bitcast = .{ .operand = pos, .from = .i64, .to = .u64 } }, .u64);
                const euclid = self.builder.emit(.{ .mod = .{ .lhs = pos_u64, .rhs = w_u64 } }, .u64);
                break :blk self.builder.narrow(euclid, .u64, ty);
            } else {
                const wide = if (count_layout.width < 64)
                    self.builder.widen(count, count_ty, .u64)
                else if (count_ty != .u64)
                    self.builder.emit(.{ .bitcast = .{ .operand = count, .from = count_ty, .to = .u64 } }, .u64)
                else
                    count;
                const euclid = self.builder.emit(.{ .mod = .{ .lhs = wide, .rhs = w_u64 } }, .u64);
                break :blk self.builder.narrow(euclid, .u64, ty);
            }
        };
        return self.builder.callBuiltin(bid, &.{ val, shift_amt }, ty);
    }
    self.target_type = saved_target;
    if (bid == .bit_byte_swap) {
        if (val_layout.width != 8 and val_layout.width != 16 and val_layout.width != 32 and val_layout.width != 64) {
            reportIntrinsicError(self, c.args[0].span, "{s} expects an 8, 16, 32, or 64-bit integer, got '{s}'", .{ name, self.formatTypeName(ty) });
            return self.poison(.unresolved);
        }
        return self.builder.callBuiltin(bid, &.{val}, ty);
    }
    if (bid == .bit_reverse) {
        return self.builder.callBuiltin(bid, &.{val}, ty);
    }
    return self.builder.callBuiltin(bid, &.{val}, .i64);
}

fn isNumericVectorElem(self: *Lowering, elem: TypeId) bool {
    return elem == .f32 or elem == .f64 or self.module.types.integerLayout(elem) != null;
}

/// SIMD intrinsics (`modules/std/simd.sx`):
///   - `@simdMask(lanes)`: `@Vector(N, bool)` (1..=64 lanes) -> `@int(N, .unsigned)`
///   - `@simdSplat($V: Type, value)`: broadcast scalar to `@Vector(N, T)`
///   - `@simdSelect(cond, a, b)`: lane-wise select on `@Vector(N, bool)` and `@Vector(N, T)`
///   - `@simdMin(a, b)` / `@simdMax(a, b)`: lane-wise min/max on numeric vectors
///   - `@simdReduceAdd(v)` / `@simdReduceMin(v)` / `@simdReduceMax(v)`: horizontal reductions
pub fn tryLowerSimdIntrinsic(self: *Lowering, name: []const u8, c: *const ast.Call) ?Ref {
    const id = intrinsics.findByName(name) orelse return null;
    switch (id) {
        .@"@simdMask",
        .@"@simdSplat",
        .@"@simdSelect",
        .@"@simdMin",
        .@"@simdMax",
        .@"@simdReduceAdd",
        .@"@simdReduceMin",
        .@"@simdReduceMax",
        => {},
        else => return null,
    }
    const expected_arity: usize = switch (id) {
        .@"@simdMask", .@"@simdReduceAdd", .@"@simdReduceMin", .@"@simdReduceMax" => 1,
        .@"@simdSplat", .@"@simdMin", .@"@simdMax" => 2,
        .@"@simdSelect" => 3,
        else => unreachable,
    };
    if (c.args.len != expected_arity) {
        reportIntrinsicError(self, c.callee.span, "{s} expects {d} {s}", .{
            name,
            expected_arity,
            if (expected_arity == 1) "argument" else "arguments",
        });
        return self.poison(.unresolved);
    }

    if (id == .@"@simdSplat") {
        if (!self.isStaticTypeArg(c.args[0])) {
            reportIntrinsicError(self, c.args[0].span, "{s} expects a '@Vector(N, T)' type as its first argument", .{name});
            return self.poison(.unresolved);
        }
        const vec_ty = self.resolveTypeArg(c.args[0]);
        if (vec_ty == .unresolved) return self.poison(.unresolved);
        const vec_info = switch (self.module.types.get(vec_ty)) {
            .vector => |v| v,
            else => {
                reportIntrinsicError(self, c.args[0].span, "{s} expects a '@Vector(N, T)' type, got '{s}'", .{ name, self.formatTypeName(vec_ty) });
                return self.poison(.unresolved);
            },
        };
        const saved_target = self.target_type;
        self.target_type = vec_info.element;
        const val = self.lowerExpr(c.args[1]);
        self.target_type = saved_target;
        const val_ty = self.builder.getRefType(val);
        if (val_ty == .unresolved) return self.poison(.unresolved);
        const lane = if (self.module.types.sameType(val_ty, vec_info.element))
            val
        else blk: {
            const coercions = self.coercionResolver();
            if (coercions.isNumericScalar(val_ty) and coercions.isNumericScalar(vec_info.element)) {
                const fits = switch (coercions.numericMeet(val_ty, vec_info.element)) {
                    .type => |t| self.module.types.sameType(t, vec_info.element),
                    else => false,
                };
                if (fits) break :blk self.coerceToType(val, val_ty, vec_info.element);
            }
            reportIntrinsicError(self, c.args[1].span, "{s} expects lane type '{s}' for '{s}', got '{s}'", .{
                name,
                self.formatTypeName(vec_info.element),
                self.formatTypeName(vec_ty),
                self.formatTypeName(val_ty),
            });
            return self.poison(.unresolved);
        };
        return self.builder.emit(.{ .vec_splat = .{ .operand = lane } }, vec_ty);
    }

    const saved_target = self.target_type;
    self.target_type = null;
    defer self.target_type = saved_target;

    switch (id) {
        .@"@simdMask" => {
            const val = self.lowerExpr(c.args[0]);
            const ty = self.builder.getRefType(val);
            if (ty == .unresolved) return self.poison(.unresolved);
            const mask_ty = self.bitMaskType(ty) orelse {
                reportIntrinsicError(self, c.args[0].span, "{s} expects a '@Vector(N, bool)' of 1 to 64 lanes, got '{s}'", .{ name, self.formatTypeName(ty) });
                return self.poison(.unresolved);
            };
            return self.builder.callBuiltin(.simd_mask, &.{val}, mask_ty);
        },
        .@"@simdSelect" => {
            const cond = self.lowerExpr(c.args[0]);
            const a = self.lowerExpr(c.args[1]);
            const b = self.lowerExpr(c.args[2]);
            const cond_ty = self.builder.getRefType(cond);
            const a_ty = self.builder.getRefType(a);
            const b_ty = self.builder.getRefType(b);
            if (cond_ty == .unresolved or a_ty == .unresolved or b_ty == .unresolved) return self.poison(.unresolved);
            if (!self.module.types.isBoolVector(cond_ty)) {
                reportIntrinsicError(self, c.args[0].span, "{s} expects a '@Vector(N, bool)' mask, got '{s}'", .{ name, self.formatTypeName(cond_ty) });
                return self.poison(.unresolved);
            }
            const cond_len = self.module.types.get(cond_ty).vector.length;
            const a_info = switch (self.module.types.get(a_ty)) {
                .vector => |v| v,
                else => {
                    reportIntrinsicError(self, c.args[1].span, "{s} expects a '@Vector(N, T)' operand, got '{s}'", .{ name, self.formatTypeName(a_ty) });
                    return self.poison(.unresolved);
                },
            };
            if (a_info.length != cond_len) {
                reportIntrinsicError(self, c.args[1].span, "{s} mask has {d} lanes but operand has {d} lanes", .{ name, cond_len, a_info.length });
                return self.poison(.unresolved);
            }
            if (!self.module.types.sameType(a_ty, b_ty)) {
                reportIntrinsicError(self, c.args[2].span, "{s} expects both vector operands to have type '{s}', got '{s}'", .{ name, self.formatTypeName(a_ty), self.formatTypeName(b_ty) });
                return self.poison(.unresolved);
            }
            return self.builder.callBuiltin(.simd_select, &.{ cond, a, b }, a_ty);
        },
        .@"@simdMin", .@"@simdMax" => {
            const a = self.lowerExpr(c.args[0]);
            const b = self.lowerExpr(c.args[1]);
            const a_ty = self.builder.getRefType(a);
            const b_ty = self.builder.getRefType(b);
            if (a_ty == .unresolved or b_ty == .unresolved) return self.poison(.unresolved);
            const elem = self.vectorElemType(a_ty) orelse {
                reportIntrinsicError(self, c.args[0].span, "{s} expects a numeric '@Vector(N, T)', got '{s}'", .{ name, self.formatTypeName(a_ty) });
                return self.poison(.unresolved);
            };
            if (!isNumericVectorElem(self, elem)) {
                reportIntrinsicError(self, c.args[0].span, "{s} expects a numeric '@Vector(N, T)', got '{s}'", .{ name, self.formatTypeName(a_ty) });
                return self.poison(.unresolved);
            }
            if (!self.module.types.sameType(a_ty, b_ty)) {
                reportIntrinsicError(self, c.args[1].span, "{s} expects both operands to have type '{s}', got '{s}'", .{ name, self.formatTypeName(a_ty), self.formatTypeName(b_ty) });
                return self.poison(.unresolved);
            }
            const bid: inst_mod.BuiltinId = if (id == .@"@simdMin") .simd_min else .simd_max;
            return self.builder.callBuiltin(bid, &.{ a, b }, a_ty);
        },
        .@"@simdReduceAdd", .@"@simdReduceMin", .@"@simdReduceMax" => {
            const v = self.lowerExpr(c.args[0]);
            const v_ty = self.builder.getRefType(v);
            if (v_ty == .unresolved) return self.poison(.unresolved);
            const elem = self.vectorElemType(v_ty) orelse {
                reportIntrinsicError(self, c.args[0].span, "{s} expects a numeric '@Vector(N, T)', got '{s}'", .{ name, self.formatTypeName(v_ty) });
                return self.poison(.unresolved);
            };
            if (!isNumericVectorElem(self, elem)) {
                reportIntrinsicError(self, c.args[0].span, "{s} expects a numeric '@Vector(N, T)', got '{s}'", .{ name, self.formatTypeName(v_ty) });
                return self.poison(.unresolved);
            }
            const bid: inst_mod.BuiltinId = switch (id) {
                .@"@simdReduceAdd" => .simd_reduce_add,
                .@"@simdReduceMin" => .simd_reduce_min,
                .@"@simdReduceMax" => .simd_reduce_max,
                else => unreachable,
            };
            return self.builder.callBuiltin(bid, &.{v}, elem);
        },
        else => unreachable,
    }
}

fn isFloatScalarOrVector(self: *Lowering, ty: TypeId) bool {
    if (ty == .f32 or ty == .f64) return true;
    if (self.vectorElemType(ty)) |elem| return elem == .f32 or elem == .f64;
    return false;
}

fn isMathAbsType(self: *Lowering, ty: TypeId) bool {
    if (ty == .f32 or ty == .f64) return true;
    if (self.module.types.integerLayout(ty)) |l| return l.signed;
    if (self.vectorElemType(ty)) |elem| {
        if (elem == .f32 or elem == .f64) return true;
        if (self.module.types.integerLayout(elem)) |l| return l.signed;
    }
    return false;
}

fn isIntScalarOrVector(self: *Lowering, ty: TypeId) bool {
    if (self.module.types.integerLayout(ty) != null) return true;
    if (self.vectorElemType(ty)) |elem| return self.module.types.integerLayout(elem) != null;
    return false;
}

/// Math intrinsics (`modules/std/math/scalar.sx`, `modules/std/math/checked.sx`):
///   - Hardware LLVM intrinsics (float scalar or float `@Vector`):
///     `@mathSqrt`, `@mathFloor`, `@mathCeil`, `@mathTrunc`, `@mathRound`,
///     `@mathCopySign`, `@mathFma`, `@mathSin`, `@mathCos`, `@mathExp`,
///     `@mathExp2`, `@mathLog`, `@mathLog2`, `@mathLog10`, `@mathPow`
///   - `@mathAbs`: float/float-vec (`llvm.fabs`) or signed int/signed-int-vec (`llvm.abs`)
///   - Scalar C99 libm (`f32` or `f64`):
///     `@mathTan`, `@mathAsin`, `@mathAcos`, `@mathAtan`, `@mathAtan2`
///   - Integer overflow (`llvm.{s,u}{add,sub,mul}.with.overflow`, scalar int -> `(T, bool)`):
///     `@mathAddOverflow`, `@mathSubOverflow`, `@mathMulOverflow`
///   - Integer saturating (`llvm.{s,u}{add,sub}.sat`, scalar int or int `@Vector` -> `T`):
///     `@mathSaturatingAdd`, `@mathSaturatingSub`
pub fn tryLowerMathIntrinsic(self: *Lowering, name: []const u8, c: *const ast.Call) ?Ref {
    const id = intrinsics.findByName(name) orelse return null;
    const bid: inst_mod.BuiltinId = switch (id) {
        .@"@mathSqrt" => .math_sqrt,
        .@"@mathAbs" => .math_abs,
        .@"@mathFloor" => .math_floor,
        .@"@mathCeil" => .math_ceil,
        .@"@mathTrunc" => .math_trunc,
        .@"@mathRound" => .math_round,
        .@"@mathCopySign" => .math_copysign,
        .@"@mathFma" => .math_fma,
        .@"@mathSin" => .math_sin,
        .@"@mathCos" => .math_cos,
        .@"@mathTan" => .math_tan,
        .@"@mathAsin" => .math_asin,
        .@"@mathAcos" => .math_acos,
        .@"@mathAtan" => .math_atan,
        .@"@mathAtan2" => .math_atan2,
        .@"@mathExp" => .math_exp,
        .@"@mathExp2" => .math_exp2,
        .@"@mathLog" => .math_log,
        .@"@mathLog2" => .math_log2,
        .@"@mathLog10" => .math_log10,
        .@"@mathPow" => .math_pow,
        .@"@mathAddOverflow" => .math_add_overflow,
        .@"@mathSubOverflow" => .math_sub_overflow,
        .@"@mathMulOverflow" => .math_mul_overflow,
        .@"@mathSaturatingAdd" => .math_saturating_add,
        .@"@mathSaturatingSub" => .math_saturating_sub,
        else => return null,
    };
    const expected_arity: usize = switch (bid) {
        .math_fma => 3,
        .math_copysign,
        .math_pow,
        .math_atan2,
        .math_add_overflow,
        .math_sub_overflow,
        .math_mul_overflow,
        .math_saturating_add,
        .math_saturating_sub,
        => 2,
        else => 1,
    };
    if (c.args.len != expected_arity) {
        reportIntrinsicError(self, c.callee.span, "{s} expects {d} {s}", .{
            name,
            expected_arity,
            if (expected_arity == 1) "argument" else "arguments",
        });
        return self.poison(.unresolved);
    }
    const is_overflow = switch (bid) {
        .math_add_overflow, .math_sub_overflow, .math_mul_overflow => true,
        else => false,
    };
    const is_saturating = switch (bid) {
        .math_saturating_add, .math_saturating_sub => true,
        else => false,
    };
    const scalar_float_only = switch (bid) {
        .math_tan, .math_asin, .math_acos, .math_atan, .math_atan2 => true,
        else => false,
    };
    const saved_target = self.target_type;
    defer self.target_type = saved_target;

    // Preserve a valid math target type (e.g. `x : f32 = @mathSqrt(16.0)`)
    // without leaking non-math targets like `any` or `i64` into float literals.
    self.target_type = if (saved_target) |st| blk: {
        if (is_overflow) {
            if (!st.isBuiltin()) {
                switch (self.module.types.get(st)) {
                    .@"struct" => |s| if (s.fields.len == 2 and s.fields[1].ty == .bool and self.module.types.integerLayout(s.fields[0].ty) != null)
                        break :blk s.fields[0].ty,
                    else => {},
                }
            }
            break :blk null;
        }
        const ok = if (bid == .math_abs)
            isMathAbsType(self, st)
        else if (is_saturating)
            isIntScalarOrVector(self, st)
        else if (scalar_float_only)
            (st == .f32 or st == .f64)
        else
            isFloatScalarOrVector(self, st);
        break :blk if (ok) st else null;
    } else null;

    const a0 = self.lowerExpr(c.args[0]);
    const ty = self.builder.getRefType(a0);
    if (ty == .unresolved) return self.poison(.unresolved);

    if (is_overflow) {
        if (self.module.types.integerLayout(ty) == null) {
            reportIntrinsicError(self, c.args[0].span, "{s} expects an integer, got '{s}'", .{ name, self.formatTypeName(ty) });
            return self.poison(.unresolved);
        }
    } else if (is_saturating) {
        if (!isIntScalarOrVector(self, ty)) {
            reportIntrinsicError(self, c.args[0].span, "{s} expects an integer or integer vector, got '{s}'", .{ name, self.formatTypeName(ty) });
            return self.poison(.unresolved);
        }
    } else if (bid == .math_abs) {
        if (!isMathAbsType(self, ty)) {
            reportIntrinsicError(self, c.args[0].span, "{s} expects a float, signed integer, or numeric vector, got '{s}'", .{ name, self.formatTypeName(ty) });
            return self.poison(.unresolved);
        }
    } else if (scalar_float_only) {
        if (ty != .f32 and ty != .f64) {
            reportIntrinsicError(self, c.args[0].span, "{s} expects a float (f32 or f64), got '{s}'", .{ name, self.formatTypeName(ty) });
            return self.poison(.unresolved);
        }
    } else {
        if (!isFloatScalarOrVector(self, ty)) {
            reportIntrinsicError(self, c.args[0].span, "{s} expects a float or float vector, got '{s}'", .{ name, self.formatTypeName(ty) });
            return self.poison(.unresolved);
        }
    }

    if (expected_arity == 1) {
        return self.builder.callBuiltin(bid, &.{a0}, ty);
    }

    self.target_type = ty;
    const a1_raw = self.lowerExpr(c.args[1]);
    const a1_ty = self.builder.getRefType(a1_raw);
    if (a1_ty == .unresolved) return self.poison(.unresolved);
    const a1 = if (a1_ty != ty) self.coerceToType(a1_raw, a1_ty, ty) else a1_raw;

    if (expected_arity == 2) {
        const ret_ty = if (is_overflow)
            self.module.types.internProduct(&.{ ty, .bool }, null)
        else
            ty;
        return self.builder.callBuiltin(bid, &.{ a0, a1 }, ret_ty);
    }

    const a2_raw = self.lowerExpr(c.args[2]);
    const a2_ty = self.builder.getRefType(a2_raw);
    if (a2_ty == .unresolved) return self.poison(.unresolved);
    const a2 = if (a2_ty != ty) self.coerceToType(a2_raw, a2_ty, ty) else a2_raw;
    return self.builder.callBuiltin(bid, &.{ a0, a1, a2 }, ty);
}

/// The element type of a `@Vector(N, T)`, or null for any other `ty`.
pub fn vectorElemType(self: *Lowering, ty: TypeId) ?TypeId {
    if (ty == .unresolved or ty.isBuiltin()) return null;
    return switch (self.module.types.get(ty)) {
        .vector => |v| v.element,
        else => null,
    };
}

/// The type `@simdMask` of a `ty` gives: `@int(N, .unsigned)` for a
/// `@Vector(N, bool)` of 1 to 64 lanes; null for any other `ty`.
pub fn bitMaskType(self: *Lowering, ty: TypeId) ?TypeId {
    if (!self.module.types.isBoolVector(ty)) return null;
    const lanes = self.module.types.get(ty).vector.length;
    if (lanes > 64) return null;
    return self.module.types.internInteger(@intCast(lanes), false);
}

/// Strength rank of an atomic ordering, for the compare-exchange rule that the
/// failure ordering may not be stronger than the success ordering.
/// relaxed=0 < acquire=release=1 < acqRel=2 < seqCst=3.
fn atomicOrderingRank(o: inst_mod.AtomicOrdering) u8 {
    return switch (o) {
        .relaxed => 0,
        .acquire, .release => 1,
        .acqRel => 2,
        .seqCst => 3,
    };
}

/// Map an `atomicFetch*` intrinsic name to its RMW kind (null if not one).
fn rmwKindFromName(name: []const u8) ?inst_mod.RmwKind {
    if (std.mem.eql(u8, name, "@atomicFetchAdd")) return .add;
    if (std.mem.eql(u8, name, "@atomicFetchSub")) return .sub;
    if (std.mem.eql(u8, name, "@atomicFetchAnd")) return .@"and";
    if (std.mem.eql(u8, name, "@atomicFetchOr")) return .@"or";
    if (std.mem.eql(u8, name, "@atomicFetchXor")) return .xor;
    if (std.mem.eql(u8, name, "@atomicFetchMin")) return .min;
    if (std.mem.eql(u8, name, "@atomicFetchMax")) return .max;
    if (std.mem.eql(u8, name, "@atomicSwap")) return .xchg; // swap = exchange RMW
    return null;
}

/// Is `name` dispatched by `tryLowerReflectionCall`? Either a registered
/// reflection intrinsic, or one of the bare KEYWORDS the compiler recognizes with
/// no declaration at all (`__interp_print_frames`, …). The two are listed apart
/// because only the first group answers to the registry; conflating them makes a
/// name with no declaration look like an intrinsic.
fn isReflectionCall(name: []const u8) bool {
    const keywords = [_][]const u8{
        "__interp_print_frames", "__trace_resolve_frame",
    };
    for (keywords) |k| {
        if (std.mem.eql(u8, name, k)) return true;
    }
    const id = intrinsics.findByName(name) orelse return false;
    return switch (id) {
        .@"@sizeOf",
        .@"@alignOf",
        .@"@typeOf",
        .@"@typeName",
        .@"@pointeeType",
        .@"@isFlags",
        .@"@errorName",
        .@"@errorPayload",
        .@"@len",
        .@"@field",
        .@"@inner",
        .@"@typeEq",
        .@"@unbox",
        .@"@tag",
        .@"@variant",
        .@"@as",
        .@"@convert",
        .@"@coerce",
        .@"@intCast",
        .@"@reinterpret",
        .@"@anyElement",
        .@"@rawAnyData",
        .@"@rawMakeAny",
        .@"@typeInfo",
        .@"@isComptime",
        .@"@tests",
        .@"@error",
        .@"@envType",
        .@"@envOf",
        .@"@callPtr",
        => true,

        // Lowered elsewhere: math and bit scans -> `call_builtin`, atomics ->
        // atomic ops, volatile -> volatile load/store ops.
        .@"@mathSqrt",
        .@"@mathAbs",
        .@"@mathFloor",
        .@"@mathCeil",
        .@"@mathTrunc",
        .@"@mathRound",
        .@"@mathCopySign",
        .@"@mathFma",
        .@"@mathSin",
        .@"@mathCos",
        .@"@mathTan",
        .@"@mathAsin",
        .@"@mathAcos",
        .@"@mathAtan",
        .@"@mathAtan2",
        .@"@mathExp",
        .@"@mathExp2",
        .@"@mathLog",
        .@"@mathLog2",
        .@"@mathLog10",
        .@"@mathPow",
        .@"@mathAddOverflow",
        .@"@mathSubOverflow",
        .@"@mathMulOverflow",
        .@"@mathSaturatingAdd",
        .@"@mathSaturatingSub",
        .@"@bitLeadingZeros",
        .@"@bitTrailingZeros",
        .@"@bitCountOnes",
        .@"@bitByteSwap",
        .@"@bitReverse",
        .@"@bitRotateLeft",
        .@"@bitRotateRight",
        .@"@simdMask",
        .@"@simdSplat",
        .@"@simdSelect",
        .@"@simdMin",
        .@"@simdMax",
        .@"@simdReduceAdd",
        .@"@simdReduceMin",
        .@"@simdReduceMax",
        .@"@atomicLoad",
        .@"@atomicStore",
        .@"@atomicFetchAdd",
        .@"@atomicFetchSub",
        .@"@atomicFetchAnd",
        .@"@atomicFetchOr",
        .@"@atomicFetchXor",
        .@"@atomicFetchMin",
        .@"@atomicFetchMax",
        .@"@atomicSwap",
        .@"@atomicFence",
        .@"@atomicCmpxchg",
        .@"@atomicCmpxchgWeak",
        .@"@volatileLoad",
        .@"@volatileStore",
        .@"@vaStart",
        .@"@vaArg",
        .@"@vaCopy",
        .@"@vaEnd",
        .@"@rawDeclareType",
        .@"@rawRegisterType",
        .@"@cObjectPaths",
        .@"@linkLibraries",
        .@"@emitObject",
        .@"@link",
        .@"@buildFlags",
        .@"@comptimeFsOpen",
        .@"@comptimeFsClose",
        .@"@comptimeFsRead",
        .@"@comptimeFsWrite",
        .@"@comptimeFsSeek",
        .@"@comptimeFsSetLength",
        .@"@comptimeFsModifiedSeconds",
        .@"@comptimeFsAccess",
        .@"@comptimeFsCreateDir",
        .@"@comptimeFsDeleteFile",
        .@"@comptimeFsDeleteDir",
        .@"@comptimeFsRename",
        .@"@comptimeFsSetMode",
        .@"@comptimeFsSetModifiedSeconds",
        .@"@comptimeFsRealPath",
        .@"@comptimeFsSymLink",
        .@"@comptimeFsReadLink",
        .@"@comptimeFsOpenDir",
        .@"@comptimeFsReadDir",
        .@"@comptimeFsCloseDir",
        .@"@buildOptions",
        .@"@onBuild",
        .@"@rawIntern",
        .@"@rawTextOf",
        .@"@rawFindType",
        .@"@rawTypeKind",
        .@"@rawTypeName",
        .@"@rawFieldCount",
        .@"@rawFieldName",
        .@"@rawFieldType",
        .@"@rawVariantValue",
        .@"@rawPointerTo",
        => false,
    };
}

/// The type a reflection argument names, for the C-variadic cursor rule alone,
/// or null when the argument names none. A bare name goes through the nominal
/// leaf, so an alias of the cursor answers with it; a composite expression is
/// resolved only where it spells the cursor, leaving every other argument to the
/// single resolution its own builtin performs.
fn reflectionArgTypeForCursorCheck(self: *Lowering, a: *const Node) ?TypeId {
    const named: []const u8, const raw = switch (a.data) {
        .type_expr => |te| .{ te.name, te.is_raw },
        .identifier => |id| .{ id.name, id.is_raw },
        else => return if (self.isStaticTypeArg(a) and self.mentionsCursorType(a)) self.resolveTypeArg(a) else null,
    };
    if (self.scope) |s| if (s.lookup(named) != null) return null;
    const from = self.current_source_file orelse self.main_file orelse return null;
    return switch (self.selectNominalLeaf(named, self.environmentForSource(from).?, raw)) {
        .resolved => |t| t,
        else => null,
    };
}

/// The packed length-word row of a boxed value's tag: nonzero exactly when the
/// value is a fat pointer, whose count and buffer live in its header.
fn boxedLenRow(self: *Lowering, recv: Ref) Ref {
    const args = self.alloc.dupe(Ref, &.{recv}) catch return self.builder.constInt(0, .i64);
    return self.builder.callBuiltin(.rt_slice_len_info, args, .i64);
}

fn zextLoadI64(self: *Lowering, at: Ref, nbytes: u8) Ref {
    const load_ty: TypeId = switch (nbytes) {
        1 => .u8,
        2 => .u16,
        4 => .u32,
        else => .u64,
    };
    const word = self.builder.load(at, load_ty);
    return self.builder.widen(word, load_ty, .i64);
}

fn zextLoadWidthI64(self: *Lowering, at: Ref, w: Ref) Ref {
    const b = &self.builder;
    const slot = b.alloca(.i64);
    const w1 = self.freshBlock("view.len.w1");
    const nw1 = self.freshBlock("view.len.nw1");
    const w2 = self.freshBlock("view.len.w2");
    const nw2 = self.freshBlock("view.len.nw2");
    const w4 = self.freshBlock("view.len.w4");
    const w8 = self.freshBlock("view.len.w8");
    const merge = self.freshBlock("view.len.merge");

    const c1 = b.emit(.{ .cmp_le = .{ .lhs = w, .rhs = b.constInt(1, .i64) } }, .bool);
    b.condBr(c1, w1, &.{}, nw1, &.{});

    b.switchToBlock(w1);
    b.store(slot, zextLoadI64(self, at, 1));
    b.br(merge, &.{});

    b.switchToBlock(nw1);
    const c2 = b.emit(.{ .cmp_le = .{ .lhs = w, .rhs = b.constInt(2, .i64) } }, .bool);
    b.condBr(c2, w2, &.{}, nw2, &.{});

    b.switchToBlock(w2);
    b.store(slot, zextLoadI64(self, at, 2));
    b.br(merge, &.{});

    b.switchToBlock(nw2);
    const c4 = b.emit(.{ .cmp_le = .{ .lhs = w, .rhs = b.constInt(4, .i64) } }, .bool);
    b.condBr(c4, w4, &.{}, w8, &.{});

    b.switchToBlock(w4);
    b.store(slot, zextLoadI64(self, at, 4));
    b.br(merge, &.{});

    b.switchToBlock(w8);
    b.store(slot, zextLoadI64(self, at, 8));
    b.br(merge, &.{});

    b.switchToBlock(merge);
    return b.load(slot, .i64);
}

/// The count a fat pointer's header carries: the row's byte-width word at the
/// row's offset, masked to the row's bit width and sign-extended when the row
/// says signed.
fn boxedFatLen(self: *Lowering, recv: Ref, row: Ref) Ref {
    const b = &self.builder;
    const one = b.constInt(1, .i64);
    const bits = b.emit(.{ .bit_and = .{ .lhs = row, .rhs = b.constInt(0xFF, .i64) } }, .i64);
    const shifted_off = b.emit(.{ .shr = .{ .lhs = row, .rhs = b.constInt(16, .i64) } }, .i64);
    const off = b.emit(.{ .bit_and = .{ .lhs = shifted_off, .rhs = b.constInt(0xFFFF, .i64) } }, .i64);
    const shifted_sign = b.emit(.{ .shr = .{ .lhs = row, .rhs = b.constInt(8, .i64) } }, .i64);
    const is_signed = b.emit(.{ .bit_and = .{ .lhs = shifted_sign, .rhs = one } }, .i64);

    const bytes = b.anyData(recv, self.module.types.manyPtrTo(.u8));
    const at = b.emit(.{ .index_gep = .{ .lhs = bytes, .rhs = off } }, self.module.types.ptrTo(.u8));
    const w = b.div(b.add(bits, b.constInt(7, .i64), .i64), b.constInt(8, .i64), .i64);
    const word = zextLoadWidthI64(self, at, w);

    const top_bit = b.sub(bits, one, .i64);
    const top = b.emit(.{ .shl = .{ .lhs = one, .rhs = top_bit } }, .i64);
    const mask = b.emit(.{ .bit_or = .{ .lhs = b.sub(top, one, .i64), .rhs = top } }, .i64);
    const count = b.emit(.{ .bit_and = .{ .lhs = word, .rhs = mask } }, .i64);
    const sign = b.mul(is_signed, b.emit(.{ .bit_and = .{ .lhs = count, .rhs = top } }, .i64), .i64);
    return b.sub(count, b.mul(b.constInt(2, .i64), sign, .i64), .i64);
}

fn boxedTableCount(self: *Lowering, recv: Ref, _: Ref) Ref {
    const args = self.alloc.dupe(Ref, &.{recv}) catch return self.builder.constInt(0, .i64);
    return self.builder.callBuiltin(.rt_member_count, args, .i64);
}

/// The buffer a fat pointer's header names — pointer_size bytes at its front.
fn boxedHeaderBuffer(self: *Lowering, recv: Ref) Ref {
    const bytes = self.builder.anyData(recv, self.module.types.manyPtrTo(.u8));
    return zextLoadI64(self, bytes, self.module.types.pointer_size);
}

/// Merge two i64 readings of a boxed value through a stack slot, choosing by
/// whether its tag says fat pointer.
fn boxedFatMerge(
    self: *Lowering,
    recv: Ref,
    comptime fat: fn (*Lowering, Ref, Ref) Ref,
    comptime flat: fn (*Lowering, Ref, Ref) Ref,
) Ref {
    const row = boxedLenRow(self, recv);
    const is_fat = self.builder.emit(.{ .cmp_ne = .{ .lhs = row, .rhs = self.builder.constInt(0, .i64) } }, .bool);
    const slot = self.builder.alloca(.i64);
    const fat_bb = self.freshBlock("view.fat");
    const flat_bb = self.freshBlock("view.flat");
    const merge_bb = self.freshBlock("view.merge");
    self.builder.condBr(is_fat, fat_bb, &.{}, flat_bb, &.{});

    self.builder.switchToBlock(fat_bb);
    self.builder.store(slot, fat(self, recv, row));
    self.builder.br(merge_bb, &.{});

    self.builder.switchToBlock(flat_bb);
    self.builder.store(slot, flat(self, recv, row));
    self.builder.br(merge_bb, &.{});

    self.builder.switchToBlock(merge_bb);
    return self.builder.load(slot, .i64);
}

/// The `any` an intrinsic reads its receiver through: the argument itself when
/// it is already boxed, otherwise a view over its storage.
fn boxedReceiver(self: *Lowering, arg: *const Node) Ref {
    const ty = self.inferExprType(arg);
    const val = self.lowerExpr(arg);
    return if (ty == .any) val else self.boxAnyOf(val, ty, arg);
}

/// `@unbox($T, v)` — the typed load of `v`'s boxed storage as `T`. No tag
/// check: `T` names what the storage holds, and the load is the operation.
fn lowerUnboxIntrinsic(self: *Lowering, c: *const ast.Call) Ref {
    if (c.args.len != 2) {
        if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "@unbox takes 2 arguments, got {d}", .{c.args.len});
        return self.poison(.unresolved);
    }
    const target = if (self.isStaticTypeArg(c.args[0])) self.resolveTypeArg(c.args[0]) else TypeId.unresolved;
    if (target == .unresolved) {
        if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "@unbox expects a type known at compile time", .{});
        return self.poison(.unresolved);
    }
    return self.builder.emit(.{ .unbox_any = .{ .operand = boxedReceiver(self, c.args[1]) } }, target);
}

/// `@variant(E, index, payload)` — the enum value holding the `index`-th
/// variant `@typeInfo(E).enum.fields` lists, built as its construction
/// `.name{payload}` builds it.
fn lowerVariantIntrinsic(self: *Lowering, c: *const ast.Call) Ref {
    if (c.args.len != 3) {
        if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "@variant takes 3 arguments, got {d}", .{c.args.len});
        return self.poison(.unresolved);
    }
    const ty = if (self.isStaticTypeArg(c.args[0])) self.resolveTypeArg(c.args[0]) else TypeId.unresolved;
    if (ty == .unresolved) {
        if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "@variant expects an enum type known at compile time", .{});
        return self.poison(.unresolved);
    }
    if (ty.isBuiltin() or self.module.types.get(ty) != .@"enum") {
        if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "@variant builds an enum value, and '{s}' is not an enum", .{self.formatTypeName(ty)});
        return self.builder.constUndef(ty);
    }
    const e = self.module.types.get(ty).@"enum";
    const index = self.comptimeIndexOf(c.args[1]) orelse self.evalComptimeInt(c.args[1]) orelse {
        if (self.diagnostics) |d| d.addFmt(.err, c.args[1].span, "@variant takes its variant index as a compile-time integer", .{});
        return self.builder.constUndef(ty);
    };
    if (index < 0 or index >= e.variants.len) {
        if (self.diagnostics) |d| d.addFmt(.err, c.args[1].span, "variant index {d} out of range ('{s}' has {d} variant{s})", .{
            index, self.formatTypeName(ty), e.variants.len, if (e.variants.len == 1) @as([]const u8, "") else "s",
        });
        return self.builder.constUndef(ty);
    }
    const variant = e.variants[@intCast(index)];
    const tag = self.resolveVariantValue(ty, self.module.types.getString(variant.name));
    const saved_target = self.target_type;
    self.target_type = if (variant.payload == .void) null else variant.payload;
    const raw = self.lowerExpr(c.args[2]);
    self.target_type = saved_target;
    const src_ty = self.builder.getRefType(raw);
    if (variant.payload == .void) {
        if (src_ty != .void) {
            if (self.diagnostics) |d| d.addFmt(.err, c.args[2].span, "variant '{s}' carries no payload — pass '{{}}', got '{s}'", .{ self.module.types.getString(variant.name), self.formatTypeName(src_ty) });
        }
        return self.builder.enumInit(tag, Ref.none, ty);
    }
    if (self.refuseVoidElement(src_ty, variant.payload, variant.name, 0, c.args[2].span)) return self.builder.enumInit(tag, self.zeroValue(variant.payload), ty);
    return self.builder.enumInit(tag, self.coerceToType(raw, src_ty, variant.payload), ty);
}

/// `@tag(v)` — an enum value's tag. A typed enum yields the tag in its tag
/// type: a payload-free value IS the tag, a payload-carrying one reads its
/// tag word. A boxed value yields a view of the tag word typed by its tag
/// type.
fn lowerTagIntrinsic(self: *Lowering, c: *const ast.Call) Ref {
    if (c.args.len != 1) {
        if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "@tag takes 1 argument, got {d}", .{c.args.len});
        return self.poison(.unresolved);
    }
    const ty = self.inferExprType(c.args[0]);
    const val = self.lowerExpr(c.args[0]);
    if (ty == .any) return boxedTagView(self, val);
    if (!ty.isBuiltin() and self.module.types.get(ty) == .@"enum") {
        const e = self.module.types.get(ty).@"enum";
        if (e.hasPayload()) return self.builder.emit(.{ .enum_tag = .{ .operand = val } }, e.tag_type);
        return self.builder.emit(.{ .bitcast = .{ .operand = val, .from = ty, .to = e.tag_type } }, e.tag_type);
    }
    if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "@tag takes an enum value or an `any`, got '{s}'", .{self.formatTypeName(ty)});
    return self.poison(.unresolved);
}

/// A view of a boxed enum's tag word, typed by its tag type.
fn boxedTagView(self: *Lowering, av: Ref) Ref {
    const b = &self.builder;
    const type_word = b.structGet(av, 1, .type_value);
    const tag_args = self.alloc.dupe(Ref, &.{type_word}) catch return Ref.none;
    const tag_ty = b.callBuiltin(.rt_variant_tag_type, tag_args, .type_value);
    return b.makeAny(tag_ty, b.anyData(av, self.module.types.ptrTo(.void)));
}

/// `@as(T, v)` — the compiler's conversions of `v` to `T`: every arm of the
/// coercion ladder except the user `Into` fallback and the unchecked unbox. A
/// boxed `v` dispatches on its runtime tag over the scalar sources that
/// convert to `T`; a pairing with no conversion stops the program.
fn lowerAsIntrinsic(self: *Lowering, c: *const ast.Call) Ref {
    if (c.args.len != 2) {
        if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "@as takes 2 arguments, got {d}", .{c.args.len});
        return self.poison(.unresolved);
    }
    const dst = if (self.isStaticTypeArg(c.args[0])) self.resolveTypeArg(c.args[0]) else TypeId.unresolved;
    if (dst == .unresolved) {
        if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "@as expects a type known at compile time", .{});
        return self.poison(.unresolved);
    }
    const src = self.inferExprType(c.args[1]);
    const saved_target = self.target_type;
    self.target_type = if (src == .any) .any else dst;
    const val = self.lowerExpr(c.args[1]);
    self.target_type = saved_target;
    const src_ty = self.builder.getRefType(val);
    if (src_ty == .any) return boxedAs(self, val, dst, c.callee.span);
    // Interface re-erasure is not a conversion: it is the assertion `p.(Q)`.
    const xx_plan = self.coercionResolver().classifyXX(src_ty, dst);
    if (xx_plan == .reerase_protocol or xx_plan == .reerase_protocol_wrap) return refuseAs(self, src_ty, dst, c.callee.span);
    if (!self.conversionAvailable(src_ty, dst, .explicit)) return refuseAs(self, src_ty, dst, c.callee.span);
    return self.coerceExplicit(val, src_ty, dst);
}

fn refuseAs(self: *Lowering, src_ty: TypeId, dst: TypeId, span: ast.Span) Ref {
    if (self.diagnostics) |d| d.addFmt(.err, span, "@as has no conversion from '{s}' to '{s}'", .{ self.formatTypeName(src_ty), self.formatTypeName(dst) });
    return self.builder.constUndef(dst);
}

const boxed_as_sources = [_]TypeId{ .bool, .f32, .f64 };

/// Whether a boxed source of type `s` converts to `dst` without a diagnostic:
/// modeled scalar plans and optional payload conversions.
fn boxedAsConverts(self: *Lowering, s: TypeId, dst: TypeId) bool {
    return switch (self.coercionResolver().classify(s, dst)) {
        .no_op, .integer_retype, .widen, .narrow, .int_to_float, .float_to_int, .bool_to_number, .number_to_bool, .int_to_enum, .enum_to_int, .error_to_int => true,
        .optional_wrap => boxedAsConverts(self, s, self.module.types.get(dst).optional.child),
        else => false,
    };
}

fn boxedAs(self: *Lowering, av: Ref, dst: TypeId, span: ast.Span) Ref {
    const b = &self.builder;
    const type_word = b.structGet(av, 1, .type_value);
    const slot = b.alloca(dst);
    const merge_bb = self.freshBlock("as.merge");
    const refuse_bb = self.freshBlock("as.refuse");
    var cases = std.ArrayList(inst_mod.SwitchBranch.Case).empty;
    defer cases.deinit(self.alloc);
    var srcs = std.ArrayList(TypeId).empty;
    defer srcs.deinit(self.alloc);
    var blocks = std.ArrayList(inst_mod.BlockId).empty;
    defer blocks.deinit(self.alloc);
    var candidates = std.ArrayList(TypeId).empty;
    defer candidates.deinit(self.alloc);
    candidates.append(self.alloc, dst) catch return Ref.none;
    if (!dst.isBuiltin() and self.module.types.get(dst) == .optional) {
        const child = self.module.types.get(dst).optional.child;
        if (child != dst) candidates.append(self.alloc, child) catch return Ref.none;
    }
    for (boxed_as_sources) |s| {
        var seen = false;
        for (candidates.items) |c| seen = seen or c == s;
        if (!seen) candidates.append(self.alloc, s) catch return Ref.none;
    }
    for (candidates.items) |s| {
        if (self.module.types.integerLayout(s) != null) continue;
        if (!boxedAsConverts(self, s, dst)) continue;
        const bb = self.freshBlock("as.from");
        cases.append(self.alloc, .{ .value = @intCast(self.module.types.canonicalType(s).index()), .target = bb, .args = &.{} }) catch return Ref.none;
        srcs.append(self.alloc, s) catch return Ref.none;
        blocks.append(self.alloc, bb) catch return Ref.none;
    }
    var integer_cases = std.ArrayList(inst_mod.SwitchBranch.CategoryCase).empty;
    defer integer_cases.deinit(self.alloc);
    for ([_]TypeId{ .i64, .u64 }) |word| {
        if (!boxedAsConverts(self, word, dst)) continue;
        const bb = self.freshBlock("as.integer");
        integer_cases.append(self.alloc, .{ .category = if (word == .i64) .signed else .unsigned, .target = bb }) catch return Ref.none;
    }
    b.categorySwitchBr(type_word, cases.items, integer_cases.items, refuse_bb);
    for (integer_cases.items) |case| {
        b.switchToBlock(case.target);
        const args = self.alloc.dupe(Ref, &.{av}) catch return Ref.none;
        const word: TypeId = if (case.category == .signed) .i64 else .u64;
        const loaded = b.callBuiltin(.read_integer, args, word);
        b.store(slot, self.coerceExplicit(loaded, word, dst));
        b.br(merge_bb, &.{});
    }
    for (srcs.items, blocks.items) |s, bb| {
        b.switchToBlock(bb);
        const loaded = b.emit(.{ .unbox_any = .{ .operand = av } }, s);
        b.store(slot, self.coerceExplicit(loaded, s, dst));
        b.br(merge_bb, &.{});
    }
    b.switchToBlock(refuse_bb);
    if (self.runtimeBinding("asRefused")) |fid| {
        const callee = self.module.functions.items[@intFromEnum(fid)];
        var args = [_]Ref{ b.constType(dst), av };
        _ = b.call(fid, self.prependCtxIfNeeded(&callee, &args), callee.ret);
    } else if (self.diagnostics) |d| d.addFmt(.err, span, "@as writes its refusal through modules/std/core.sx, which is not in the program", .{});
    b.emitUnreachable();
    b.switchToBlock(merge_bb);
    return b.load(slot, dst);
}

/// `@convert(T, v, alloc = context.allocator)` — the `impl Into(T) for S`
/// conversion, funded from `alloc`. An interface or open-set target has no
/// allocating conversion; a pair with no impl is a diagnostic.
fn lowerConvertIntrinsic(self: *Lowering, c: *const ast.Call) Ref {
    if (c.args.len < 2 or c.args.len > 3) {
        if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "@convert takes 2 or 3 arguments, got {d}", .{c.args.len});
        return self.poison(.unresolved);
    }
    const dst = if (self.isStaticTypeArg(c.args[0])) self.resolveTypeArg(c.args[0]) else TypeId.unresolved;
    if (dst == .unresolved) {
        if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "@convert expects a type known at compile time", .{});
        return self.poison(.unresolved);
    }
    if (self.getProtocolInfo(dst) != null) {
        if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "'@convert({s}, …)' allocates, but an interface handle borrows its referent — write 'v.({s})'", .{ self.formatTypeName(dst), self.formatTypeName(dst) });
        return self.builder.constUndef(dst);
    }
    if (self.isOpenSet(dst)) {
        if (self.diagnostics) |d| {
            const id = d.addFmtId(.err, c.callee.span, "'@convert({s}, …)' is not a conversion that allocates: '{s}' holds its member inline", .{ self.formatTypeName(dst), self.formatTypeName(dst) });
            d.addHelpFmt(id, c.callee.span, null, "forming a set value is ordinary value formation — write 'v.({s})', or let the expected type form it", .{self.formatTypeName(dst)});
        }
        return self.builder.constUndef(dst);
    }
    const val = self.lowerExpr(c.args[1]);
    const src_ty = self.builder.getRefType(val);
    var alloc: ?Ref = null;
    if (c.args.len == 3) {
        const alloc_ty = self.module.types.findByName(self.module.types.internString("Allocator")) orelse {
            if (self.diagnostics) |d| d.addFmt(.err, c.args[2].span, "@convert's allocator needs the 'Allocator' interface in scope — @import \"modules/std.sx\"", .{});
            return self.builder.constUndef(dst);
        };
        const saved_target = self.target_type;
        self.target_type = alloc_ty;
        const av = self.lowerExpr(c.args[2]);
        self.target_type = saved_target;
        const avt = self.builder.getRefType(av);
        alloc = if (avt == alloc_ty) av else self.coerceOrErase(av, avt, alloc_ty, c.args[2]);
    }
    if (self.lowerConvert(val, c.args[1], src_ty, dst, alloc)) |converted| return converted;
    if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "no 'impl Into({s}) for {s}'", .{ self.formatTypeName(dst), self.formatTypeName(src_ty) });
    return self.builder.constUndef(dst);
}

/// `@coerce(T, v)` — the ladder `xx` and `.(T)` enter: `@as`, then
/// `@convert` from the context allocator when the compiler's conversions
/// make no progress. A boxed `v` converts by its runtime type as `@as` does;
/// an interface handle at another interface is the assertion `p.(Q)`.
fn lowerCoerceIntrinsic(self: *Lowering, c: *const ast.Call) Ref {
    if (c.args.len != 2) {
        if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "@coerce takes 2 arguments, got {d}", .{c.args.len});
        return self.poison(.unresolved);
    }
    const dst = if (self.isStaticTypeArg(c.args[0])) self.resolveTypeArg(c.args[0]) else TypeId.unresolved;
    if (dst == .unresolved) {
        if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "@coerce expects a type known at compile time", .{});
        return self.poison(.unresolved);
    }
    const src = self.inferExprType(c.args[1]);
    const saved_target = self.target_type;
    self.target_type = if (src == .any) .any else dst;
    const val = self.lowerExpr(c.args[1]);
    self.target_type = saved_target;
    const src_ty = self.builder.getRefType(val);
    if (src_ty == .any) return boxedAs(self, val, dst, c.callee.span);
    const xx_plan = self.coercionResolver().classifyXX(src_ty, dst);
    if (xx_plan == .reerase_protocol or xx_plan == .reerase_protocol_wrap) {
        if (self.diagnostics) |d| {
            const target = if (!dst.isBuiltin() and self.module.types.get(dst) == .optional) self.module.types.get(dst).optional.child else dst;
            d.addFmt(.err, c.callee.span, "an interface handle re-erases through the assertion 'p.({s})'", .{self.formatTypeName(target)});
        }
        return self.builder.constUndef(dst);
    }
    return self.lowerCoerce(val, c.args[1], src_ty, dst);
}

/// `@reinterpret(T, v)` reads `v`'s bytes as `T` without conversion, through
/// a source-typed slot explicitly aligned for both types. Their sizes must
/// be equal and non-zero.
fn lowerReinterpretIntrinsic(self: *Lowering, c: *const ast.Call) Ref {
    if (c.args.len != 2) {
        if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "@reinterpret takes 2 arguments, got {d}", .{c.args.len});
        return self.poison(.unresolved);
    }
    const dst = if (self.isStaticTypeArg(c.args[0])) self.resolveTypeArg(c.args[0]) else TypeId.unresolved;
    if (dst == .unresolved) {
        if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "@reinterpret expects a type known at compile time", .{});
        return self.poison(.unresolved);
    }
    // No ambient target: a destination type converts `v` before its bytes are
    // ever taken.
    const saved_target = self.target_type;
    self.target_type = null;
    const val = self.lowerExpr(c.args[1]);
    self.target_type = saved_target;
    const src = self.builder.getRefType(val);
    const src_size = self.typeSizeBytes(src);
    const dst_size = self.typeSizeBytes(dst);
    if (src_size != dst_size or src_size == 0) {
        if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "@reinterpret needs two types of the same, non-zero size: '{s}' is {d} bytes, the value's '{s}' is {d}", .{ self.formatTypeName(dst), dst_size, self.formatTypeName(src), src_size });
        return self.builder.constUndef(dst);
    }
    const alignment = @max(self.typeAlignBytes(src), self.typeAlignBytes(dst));
    const slot = self.builder.allocaAligned(src, alignment);
    self.builder.store(slot, val);
    return self.builder.load(slot, dst);
}

pub fn intCastErrorSet(self: *Lowering) ?TypeId {
    const set = self.module.types.findByName(self.module.types.internString("IntCastError")) orelse return null;
    if (self.module.types.get(set) != .@"error") return null;
    return if (self.module.types.errorSetMember(set, "OutOfRange") == .one) set else null;
}

fn integerValue(layout: types.IntLayout, raw: i64) i128 {
    const bits = layout.normalize(@bitCast(raw));
    return if (layout.signed) @as(i64, @bitCast(bits)) else bits;
}

fn lowerIntCastIntrinsic(self: *Lowering, c: *const ast.Call) Ref {
    if (c.args.len != 2) {
        if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "@intCast takes 2 arguments, got {d}", .{c.args.len});
        return self.typelessRecovery();
    }
    const dst = if (self.isStaticTypeArg(c.args[0])) self.resolveTypeArg(c.args[0]) else TypeId.unresolved;
    if (dst == .unresolved) {
        if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "@intCast expects a type known at compile time", .{});
        return self.typelessRecovery();
    }
    const dst_layout = self.module.types.integerLayout(dst) orelse {
        if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "@intCast expects an integer destination type, got '{s}'", .{self.formatTypeName(dst)});
        return self.typelessRecovery();
    };
    const saved_target = self.target_type;
    self.target_type = null;
    const val = self.lowerExpr(c.args[1]);
    self.target_type = saved_target;
    const src = self.builder.getRefType(val);
    const src_layout = self.module.types.integerLayout(src) orelse {
        if (self.diagnostics) |d| d.addFmt(.err, c.args[1].span, "@intCast expects an integer value, got '{s}'", .{self.formatTypeName(src)});
        return self.typelessRecovery();
    };
    const dst_min = integerValue(dst_layout, dst_layout.limit(false));
    const dst_max = integerValue(dst_layout, dst_layout.limit(true));
    if (self.foldedInt(val)) |raw| {
        const value = integerValue(src_layout, raw);
        if (value < dst_min or value > dst_max) {
            if (self.diagnostics) |d| d.addFmt(.err, c.args[1].span, "@intCast value {d} is out of range for '{s}' ({d}..{d})", .{ value, self.formatTypeName(dst), dst_min, dst_max });
        }
    }
    const set = self.intCastErrorSet() orelse {
        if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "@intCast needs 'IntCastError' in scope — @import \"modules/std/core.sx\"", .{});
        return self.typelessRecovery();
    };
    const result_ty = self.module.types.internFailable(dst, set);
    var fits = self.builder.constBool(true);
    // Only bounds inside the source range can fail; their comparisons retain the source signedness.
    if (integerValue(src_layout, src_layout.limit(false)) < dst_min) {
        fits = self.builder.emit(.{ .cmp_ge = .{ .lhs = val, .rhs = self.builder.constInt(dst_layout.limit(false), src) } }, .bool);
    }
    if (integerValue(src_layout, src_layout.limit(true)) > dst_max) {
        const upper = self.builder.emit(.{ .cmp_le = .{ .lhs = val, .rhs = self.builder.constInt(dst_layout.limit(true), src) } }, .bool);
        fits = self.builder.emit(.{ .bool_and = .{ .lhs = fits, .rhs = upper } }, .bool);
    }
    const ok_bb = self.freshBlock("intcast.ok");
    const fail_bb = self.freshBlock("intcast.fail");
    const merge_bb = self.freshBlockWithParams("intcast.merge", &.{result_ty});
    self.builder.condBr(fits, ok_bb, &.{}, fail_bb, &.{});
    self.builder.switchToBlock(ok_bb);
    const conversion = inst_mod.Conversion{ .operand = val, .from = src, .to = dst };
    const value = self.builder.emit(if (dst_layout.width < src_layout.width)
        .{ .narrow = conversion }
    else if (dst_layout.width > src_layout.width)
        .{ .widen = conversion }
    else
        .{ .bitcast = conversion }, dst);
    const ok_result = self.buildFailableTuple(result_ty, &.{value}, self.builder.constInt(0, set));
    self.builder.br(merge_bb, &.{ok_result});
    self.builder.switchToBlock(fail_bb);
    self.emitTracePush(self.placeholderTraceFrame());
    const tag = self.builder.constInt(@intCast(self.module.types.errorSetMember(set, "OutOfRange").one), set);
    const fail_result = self.buildFailableTuple(result_ty, &.{self.builder.constUndef(dst)}, tag);
    self.builder.br(merge_bb, &.{fail_result});
    self.builder.switchToBlock(merge_bb);
    return self.builder.blockParam(merge_bb, 0, result_ty);
}

pub fn fieldCall(_: *Lowering, node: *const Node) ?ast.Call {
    if (node.data != .call) return null;
    const c = node.data.call;
    if (c.callee.data != .identifier or !std.mem.eql(u8, c.callee.data.identifier.name, "@field") or c.args.len != 2) return null;
    return c;
}

pub const FieldProjection = struct {
    object: *const Node,
    object_ty: TypeId,
    index: u32,
    ty: TypeId,
};

const FieldSelection = union(enum) {
    dynamic,
    field: FieldProjection,
    out_of_bounds: struct { object_ty: TypeId, index: i64 },
};

fn selectField(self: *Lowering, c: ast.Call) FieldSelection {
    if (c.args.len != 2) return .dynamic;
    const saved_target = self.target_type;
    self.target_type = null;
    defer self.target_type = saved_target;
    const ty = self.inferExprType(c.args[0]);
    if (self.module.types.get(ty) != .@"struct") return .dynamic;
    const index = self.comptimeIndexOf(c.args[1]) orelse self.evalComptimeInt(c.args[1]) orelse return .dynamic;
    const field_ty = self.module.types.memberType(ty, index) orelse return .{ .out_of_bounds = .{ .object_ty = ty, .index = index } };
    return .{ .field = .{ .object = c.args[0], .object_ty = ty, .index = @intCast(index), .ty = field_ty } };
}

pub fn fieldProjection(self: *Lowering, c: ast.Call) ?FieldProjection {
    return switch (selectField(self, c)) {
        .field => |field| field,
        else => null,
    };
}

fn diagFieldBounds(self: *Lowering, ty: TypeId, index: i64, span: ast.Span) void {
    if (self.diagnostics) |d| d.addFmt(.err, span, "field index {d} out of bounds — '{s}' has {d} fields", .{ index, self.formatTypeName(ty), self.module.types.get(ty).@"struct".fields.len });
}

pub const FieldPlace = struct { ptr: Ref, ty: TypeId };

pub fn resolveFieldPlace(self: *Lowering, field: FieldProjection) ?FieldPlace {
    if (!self.exprHasAddressableStorage(field.object)) return null;
    const base = self.getExprAlloca(field.object) orelse self.lowerExprAsPtr(field.object);
    return .{ .ptr = self.builder.structGepTyped(base, field.index, self.module.types.ptrTo(field.ty), field.object_ty), .ty = field.ty };
}

pub fn lowerFieldPlace(self: *Lowering, node: *const Node) ?FieldPlace {
    if (self.fieldCall(node)) |c| {
        switch (selectField(self, c)) {
            .field => |field| if (self.resolveFieldPlace(field)) |place| return place,
            .out_of_bounds => |bad| {
                diagFieldBounds(self, bad.object_ty, bad.index, c.args[1].span);
                return null;
            },
            .dynamic => {},
        }
    }
    if (self.diagnostics) |d| d.add(.err, "field access needs a compile-time index and addressable struct storage", node.span);
    return null;
}

fn lowerBoxedViewIntrinsic(self: *Lowering, id: intrinsics.Id, c: *const ast.Call) Ref {
    const entry = intrinsics.byId(id);
    const sentinel = self.builder.constInt(0, if (id == .@"@len") .i64 else .any);
    if (c.args.len != entry.arity) {
        if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "{s} takes {d} argument{s}, got {d}", .{
            entry.name, entry.arity, if (entry.arity == 1) @as([]const u8, "") else "s", c.args.len,
        });
        return sentinel;
    }
    if (id == .@"@field") {
        switch (selectField(self, c.*)) {
            .field => |field| {
                const saved_target = self.target_type;
                self.target_type = null;
                defer self.target_type = saved_target;
                return self.builder.structGet(self.lowerExpr(field.object), field.index, field.ty);
            },
            .out_of_bounds => |bad| {
                diagFieldBounds(self, bad.object_ty, bad.index, c.args[1].span);
                return self.typelessRecovery();
            },
            .dynamic => {},
        }
    }
    // A spelled type folds to its part count. A partless spelled type is an
    // error, where a runtime tag of that kind answers 0. A module-scope value
    // is not in the local scope, so the static test alone does not tell it
    // from a type name: only an argument that infers to no value type folds.
    if (id == .@"@len" and self.isStaticTypeArg(c.args[0])) {
        const arg_ty = self.inferExprType(c.args[0]);
        const ty = if (arg_ty == .type_value or arg_ty == .unresolved) self.resolveTypeArg(c.args[0]) else TypeId.unresolved;
        if (ty != .unresolved) {
            if (self.module.types.memberCount(ty)) |n| return self.builder.constInt(n, .i64);
            if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "@len of '{s}': the type has no parts", .{self.formatTypeName(ty)});
            return sentinel;
        }
    }
    const recv = boxedReceiver(self, c.args[0]);
    if (id == .@"@len") return boxedFatMerge(self, recv, boxedFatLen, boxedTableCount);

    // The index lowers under its declared `i64` parameter, so an ambient `any`
    // target does not leak into it.
    const saved_target = self.target_type;
    self.target_type = .i64;
    const idx = self.positionI64(self.lowerExpr(c.args[1]));
    self.target_type = saved_target;

    // A fat pointer's parts stride from the buffer its header names, off a
    // member table of ONE row — the element. Every other kind's parts sit in
    // the boxed storage at offset row `idx`.
    const b = &self.builder;
    const row = boxedLenRow(self, recv);
    const is_fat = b.emit(.{ .cmp_ne = .{ .lhs = row, .rhs = b.constInt(0, .i64) } }, .bool);
    const elem_args = self.alloc.dupe(Ref, &.{ recv, b.constInt(0, .i64) }) catch return sentinel;
    const row_args = self.alloc.dupe(Ref, &.{ recv, idx }) catch return sentinel;
    const slot = b.alloca(.any);
    const fat_bb = self.freshBlock("part.fat");
    const flat_bb = self.freshBlock("part.flat");
    const merge_bb = self.freshBlock("part.merge");
    b.condBr(is_fat, fat_bb, &.{}, flat_bb, &.{});

    b.switchToBlock(fat_bb);
    const elem = b.callBuiltin(.rt_member_type, elem_args, .type_value);
    const size_args = self.alloc.dupe(Ref, &.{elem}) catch return sentinel;
    const stride = b.mul(idx, b.callBuiltin(.@"rt_@sizeOf", size_args, .i64), .i64);
    b.store(slot, b.makeAny(elem, b.add(boxedHeaderBuffer(self, recv), stride, .i64)));
    b.br(merge_bb, &.{});

    b.switchToBlock(flat_bb);
    const member = b.callBuiltin(.rt_member_type, row_args, .type_value);
    const offset = b.callBuiltin(.rt_field_offset, row_args, .i64);
    b.store(slot, b.makeAny(member, b.add(b.anyData(recv, .i64), offset, .i64)));
    b.br(merge_bb, &.{});

    b.switchToBlock(merge_bb);
    return b.load(slot, .any);
}

/// `@inner(v)` — the payload of a boxed optional as a `?any`. The row names
/// the probe: a flag byte or the storage word's high byte at the row's offset,
/// or the leading pointer word. The payload sits at the front of the boxed
/// storage in every shape.
fn lowerInnerIntrinsic(self: *Lowering, c: *const ast.Call) Ref {
    const b = &self.builder;
    const opt_any = self.module.types.optionalOf(.any);
    if (c.args.len != 1) {
        if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "@inner takes 1 argument, got {d}", .{c.args.len});
        return b.constNull(opt_any);
    }
    const recv = boxedReceiver(self, c.args[0]);
    const child_args = self.alloc.dupe(Ref, &.{ recv, b.constInt(0, .i64) }) catch return b.constNull(opt_any);
    const child = b.callBuiltin(.rt_member_type, child_args, .type_value);
    const payload = b.makeAny(child, b.anyData(recv, .i64));

    const row_args = self.alloc.dupe(Ref, &.{recv}) catch return b.constNull(opt_any);
    const row = b.callBuiltin(.rt_optional_probe, row_args, .i64);
    const shape = b.emit(.{ .bit_and = .{ .lhs = row, .rhs = b.constInt(0xFF, .i64) } }, .i64);
    const offset = b.emit(.{ .shr = .{ .lhs = row, .rhs = b.constInt(8, .i64) } }, .i64);
    const bytes = b.anyData(recv, self.module.types.manyPtrTo(.u8));
    const at = b.emit(.{ .index_gep = .{ .lhs = bytes, .rhs = offset } }, self.module.types.ptrTo(.u8));
    // Non-zero exactly when the optional is present.
    const probe = b.alloca(.i64);
    const flag_bb = self.freshBlock("inner.flag");
    const word_bb = self.freshBlock("inner.word");
    const high_bb = self.freshBlock("inner.high");
    const probed_bb = self.freshBlock("inner.probed");
    b.switchBr(shape, &.{
        .{ .value = @intFromEnum(types.OptionalShape.pointer_word), .target = word_bb, .args = &.{} },
        .{ .value = @intFromEnum(types.OptionalShape.high_bit), .target = high_bb, .args = &.{} },
    }, flag_bb, &.{});

    b.switchToBlock(flag_bb);
    b.store(probe, zextLoadI64(self, at, 1));
    b.br(probed_bb, &.{});

    b.switchToBlock(word_bb);
    b.store(probe, zextLoadI64(self, bytes, self.module.types.pointer_size));
    b.br(probed_bb, &.{});

    b.switchToBlock(high_bb);
    const high = b.emit(.{ .bit_and = .{ .lhs = zextLoadI64(self, at, 1), .rhs = b.constInt(0x80, .i64) } }, .i64);
    b.store(probe, b.emit(.{ .bit_xor = .{ .lhs = high, .rhs = b.constInt(0x80, .i64) } }, .i64));
    b.br(probed_bb, &.{});

    b.switchToBlock(probed_bb);
    const present = b.emit(.{ .cmp_ne = .{ .lhs = b.load(probe, .i64), .rhs = b.constInt(0, .i64) } }, .bool);
    const slot = b.alloca(opt_any);
    const some_bb = self.freshBlock("inner.some");
    const none_bb = self.freshBlock("inner.none");
    const merge_bb = self.freshBlock("inner.merge");
    b.condBr(present, some_bb, &.{}, none_bb, &.{});

    b.switchToBlock(some_bb);
    b.store(slot, b.optionalWrap(payload, opt_any));
    b.br(merge_bb, &.{});

    b.switchToBlock(none_bb);
    b.store(slot, b.constNull(opt_any));
    b.br(merge_bb, &.{});

    b.switchToBlock(merge_bb);
    return b.load(slot, opt_any);
}

/// Try to lower a call as a reflection intrinsic (expanded inline during
/// lowering). Returns null if the call is not one.
///
/// Gated on `isReflectionCall`, so a user function that happens to be named
/// `field_count` is an ordinary call rather than a silently-hijacked fold.
pub fn tryLowerReflectionCall(self: *Lowering, name: []const u8, c: *const ast.Call) ?Ref {
    if (!isReflectionCall(name)) return null;
    // Strict `$T: Type` guard for the type-introspection builtins. A
    // value argument (`6`, `true`, `5.2`, a struct) is rejected with a
    // diagnostic instead of being silently reinterpreted as a TypeId
    // index / sized via its `typeof`. One shared
    // classification covers all 7; it runs before dispatch.
    if (self.reflectionTypeArgGuard(name, c)) |sentinel| return sentinel;

    // The C-variadic cursor's storage is the target's, substituted where its
    // declaration's fields would land, so no reflection builtin publishes a
    // shape for it — nor for a type whose own layout is built out of one.
    for (c.args) |a| {
        const arg_ty = reflectionArgTypeForCursorCheck(self, a) orelse continue;
        if (self.refuseCursorInspection(arg_ty, a.span)) return self.reflectionErrorSentinel(name);
    }

    // `meta.declare(name)` and `meta.define(handle, info)` are ordinary sx
    // functions (`modules/std/meta.sx`) written over the `@` primitives
    // (`@rawDeclareType` / `@rawRegisterType`), so they are not intercepted
    // here. (`preregisterForwardTypes` scans for calls that resolve to
    // `meta.declare` with a literal name, so a `*Name` self-reference
    // forward-registers before the body lowers; `meta.declare` calls
    // `@rawDeclareType`, which returns that slot. The `.enum(…)` arg to
    // `meta.define` infers `TypeInfo` from the sx fn's declared param type via
    // the ordinary call path's target-type threading.)
    if (std.mem.eql(u8, name, "@typeInfo")) {
        // Reflection-into-data: resolve `$T` at lower time, then emit a
        // `callBuiltin(.@"@typeInfo", [const_type])` the interp executes
        // against its type table, constructing the same value `define`
        // decodes so the two round-trip.
        if (c.args.len != 1) {
            if (self.diagnostics) |d| d.addFmt(.err, c.callee.span, "@typeInfo($T) takes one type argument", .{});
            return self.poison(.unresolved);
        }
        const ti_ty = self.module.types.typeInfoType();
        if (!self.isStaticTypeArg(c.args[0])) {
            // Runtime Type: load the const record by tag.
            const tp = self.lowerExpr(c.args[0]);
            const args_owned = self.alloc.dupe(Ref, &.{tp}) catch return Ref.none;
            return self.builder.callBuiltin(.@"@typeInfo", args_owned, ti_ty);
        }
        const t = self.resolveTypeArg(c.args[0]);
        // Every type-table kind reflects (TypeInfo is exhaustive
        // over kinds; the VM's record builder classifies each and fails
        // loudly on an unclassified one). Only an unresolved arg rejects.
        if (t == .unresolved) {
            if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "@typeInfo: unresolved type argument", .{});
            return self.poison(.unresolved);
        }
        const type_ref = self.builder.constType(t);
        const args_owned = self.alloc.dupe(Ref, &.{type_ref}) catch return Ref.none;
        return self.builder.callBuiltin(.@"@typeInfo", args_owned, ti_ty);
    }
    if (std.mem.eql(u8, name, "@envType")) {
        if (self.persistArity(name, c)) |sentinel| return sentinel;
        const env_ty = self.persistEnvType(name, self.resolveTypeArg(c.args[0]), c.args[0].span);
        return self.builder.constType(env_ty orelse .unresolved);
    }
    if (std.mem.eql(u8, name, "@callPtr")) {
        const ptr_void = self.module.types.ptrTo(.void);
        if (self.persistArity(name, c)) |_| return self.builder.constNull(ptr_void);
        const ty = self.resolveTypeArg(c.args[0]);
        _ = self.persistEnvType(name, ty, c.args[0].span) orelse return self.builder.constNull(ptr_void);
        const fid = lower_closure.callTrampolineOf(self, ty) orelse {
            if (self.diagnostics) |d| d.addFmt(.err, c.args[0].span, "@callPtr: '{s}' has no trampoline", .{self.formatTypeName(ty)});
            return self.builder.constNull(ptr_void);
        };
        return self.builder.emit(.{ .func_ref = fid }, ptr_void);
    }
    if (std.mem.eql(u8, name, "@envOf")) {
        if (self.persistArity(name, c)) |sentinel| return sentinel;
        _ = self.persistEnvType(name, self.inferExprType(c.args[0]), c.args[0].span) orelse return self.poison(.unresolved);
        return self.lowerExpr(c.args[0]);
    }
    if (std.mem.eql(u8, name, "@sizeOf")) {
        // @sizeOf(T) → const_int(sizeof(T)); runtime Type arg → tag-indexed
        // size-table read. Same static/dynamic split as type_name —
        // the dynamic path never touches resolveTypeArg.
        if (!self.isStaticTypeArg(c.args[0])) {
            const arg_ref = self.lowerExpr(c.args[0]);
            const args_owned = self.alloc.dupe(Ref, &.{arg_ref}) catch return self.builder.constInt(0, .i64);
            return self.builder.callBuiltin(.@"rt_@sizeOf", args_owned, .i64);
        }
        const ty = self.resolveTypeArg(c.args[0]);
        self.settleLayout(ty, c.args[0].span);
        // An open set's layout follows the members declared anywhere in the
        // program, so its size is not a literal here: the op carries the type and
        // the frozen layout answers it (spec: Open Sets).
        if (self.openSetLayoutDependsOnSet(ty))
            return self.builder.emit(.{ .open_set_layout = .{ .measured = ty, .query = .size } }, .i64);
        const size: i64 = @intCast(self.typeSizeBytes(ty));
        return self.builder.constInt(size, .i64);
    }
    if (std.mem.eql(u8, name, "@alignOf")) {
        if (!self.isStaticTypeArg(c.args[0])) {
            const arg_ref = self.lowerExpr(c.args[0]);
            const args_owned = self.alloc.dupe(Ref, &.{arg_ref}) catch return self.builder.constInt(0, .i64);
            return self.builder.callBuiltin(.@"rt_@alignOf", args_owned, .i64);
        }
        const ty = self.resolveTypeArg(c.args[0]);
        self.settleLayout(ty, c.args[0].span);
        if (self.openSetLayoutDependsOnSet(ty))
            return self.builder.emit(.{ .open_set_layout = .{ .measured = ty, .query = .alignment } }, .i64);
        const a: i64 = @intCast(self.module.types.typeAlignBytes(ty));
        return self.builder.constInt(a, .i64);
    }
    if (std.mem.eql(u8, name, "@typeName")) {
        // @typeName(T):
        //   - Statically resolvable arg (type expression, pack
        //     index, generic binding, etc.) → fold to const_string
        //     at lower time.
        //   - Dynamic arg (e.g. `list[i]` indexing into a
        //     `$args`-derived []Type slice) → emit a
        //     `callBuiltin(.type_name, [arg_ref])`. The interp's
        //     arm reads the runtime `.type_tag`
        //     and returns the per-position name. Without this
        //     split, the catch-all `else => .i64` in
        //     `resolveTypeArg` silently returns "i64" for every
        //     dynamic call — exactly the silent-arm pattern the
        //     project's REJECTED PATTERNS forbid.
        if (self.isStaticTypeArg(c.args[0])) {
            const ty = self.resolveTypeArg(c.args[0]);
            const tn_str = self.module.types.formatTypeName(self.alloc, ty, null);
            const sid = self.module.types.internString(tn_str);
            return self.builder.constString(sid);
        }
        const arg_ref = self.lowerExpr(c.args[0]);
        const args_owned = self.alloc.dupe(Ref, &.{arg_ref}) catch return self.builder.constString(self.module.types.internString(""));
        return self.builder.callBuiltin(.type_name, args_owned, .string);
    }
    if (std.mem.eql(u8, name, "@typeEq")) {
        if (c.args.len < 2) return self.builder.constBool(false);
        const a_static = self.isStaticTypeArg(c.args[0]);
        const b_static = self.isStaticTypeArg(c.args[1]);
        if (!a_static or !b_static) {
            const ra = if (a_static) self.builder.constType(self.resolveTypeArg(c.args[0])) else self.lowerExpr(c.args[0]);
            const rb = if (b_static) self.builder.constType(self.resolveTypeArg(c.args[1])) else self.lowerExpr(c.args[1]);
            const args_owned = self.alloc.dupe(Ref, &.{ ra, rb }) catch return self.builder.constBool(false);
            return self.builder.callBuiltin(.rt_type_eq, args_owned, .bool);
        }
        const a = self.resolveTypeArg(c.args[0]);
        const b = self.resolveTypeArg(c.args[1]);
        return self.builder.constBool(self.module.types.sameType(a, b));
    }
    if (std.mem.eql(u8, name, "@isFlags")) {
        if (!self.isStaticTypeArg(c.args[0])) {
            const arg_ref = self.lowerExpr(c.args[0]);
            const args_owned = self.alloc.dupe(Ref, &.{arg_ref}) catch return self.builder.constBool(false);
            return self.builder.callBuiltin(.rt_is_flags, args_owned, .bool);
        }
        const ty = self.resolveTypeArg(c.args[0]);
        if (!ty.isBuiltin()) {
            const info = self.module.types.get(ty);
            if (info == .@"enum") return self.builder.constBool(info.@"enum".is_flags);
        }
        return self.builder.constBool(false);
    }
    if (std.mem.eql(u8, name, "@isComptime")) {
        // True under the comptime interpreter, false in compiled code — the
        // op decides per backend (it can't fold here, since the same IR
        // serves both). Lets stdlib gate a comptime-only diagnostic branch.
        return self.builder.emit(.{ .is_comptime = {} }, .bool);
    }
    if (std.mem.eql(u8, name, "@tests")) {
        if (self.ensureTestEntriesSliceGlobal()) |g| {
            return self.builder.emit(.{ .global_get = g.gid }, g.ty);
        }
        return self.builder.constInt(0, .void);
    }
    if (std.mem.eql(u8, name, "__interp_print_frames")) {
        // Backs `trace.printInterpreterFrames()`: dumps the interp call
        // chain at comptime, no-op in compiled code.
        return self.builder.emit(.{ .interp_print_frames = {} }, .void);
    }
    if (std.mem.eql(u8, name, "__trace_resolve_frame")) {
        // Backs `trace.sx`'s formatter: a raw trace-buffer u64 → a `trace.Frame`.
        // Compiled code reinterprets the operand as `*trace.Frame` and loads it;
        // the interp unpacks (func_id, span.start) and resolves it.
        const frame_ty = self.traceFrameType() orelse {
            if (self.diagnostics) |d| d.addFmt(.err, null, "`__trace_resolve_frame` needs `trace.Frame` (from modules/std/trace.sx)", .{});
            return self.builder.constInt(0, .void);
        };
        const arg = self.lowerExpr(c.args[0]);
        return self.builder.emit(.{ .trace_resolve = .{ .operand = arg } }, frame_ty);
    }
    if (std.mem.eql(u8, name, "@errorName")) {
        // `Owner.Member` — the error value's runtime member id read out of the
        // qualified-name table. An `any` receiver holds the member word in its
        // boxed storage, so the read goes through the view first.
        if (c.args.len < 1) return self.builder.constString(self.module.types.internString(""));
        const raw = self.lowerExpr(c.args[0]);
        const e = if (self.inferExprType(c.args[0]) == .any)
            self.builder.emit(.{ .unbox_any = .{ .operand = raw } }, .u32)
        else
            raw;
        return self.builder.emit(.{ .error_name_get = .{ .operand = e } }, .string);
    }
    if (std.mem.eql(u8, name, "@errorPayload")) {
        if (c.args.len < 1) return self.builder.constInt(0, .any);
        return self.lowerErrorPayload(c.args[0], c.callee.span);
    }
    if (intrinsics.findByName(name)) |id| switch (id) {
        .@"@len", .@"@field" => return lowerBoxedViewIntrinsic(self, id, c),
        .@"@inner" => return lowerInnerIntrinsic(self, c),
        .@"@unbox" => return lowerUnboxIntrinsic(self, c),
        .@"@tag" => return lowerTagIntrinsic(self, c),
        .@"@variant" => return lowerVariantIntrinsic(self, c),
        .@"@as" => return lowerAsIntrinsic(self, c),
        .@"@convert" => return lowerConvertIntrinsic(self, c),
        .@"@coerce" => return lowerCoerceIntrinsic(self, c),
        .@"@intCast" => return lowerIntCastIntrinsic(self, c),
        .@"@reinterpret" => return lowerReinterpretIntrinsic(self, c),
        else => {},
    };
    if (std.mem.eql(u8, name, "@anyElement")) {
        // @anyElement(elem, av, idx) → element view into an array/vector held
        // by `av`: pure stride math, `{elem, av.data + idx * @sizeOf(elem)}`.
        // A static `elem` folds its size and tag to constants; a runtime Type
        // reads the rt size table. Bounds are the caller's (same OOB rule as
        // the field family).
        if (c.args.len < 3) return self.builder.constInt(0, .any);
        const av = boxedReceiver(self, c.args[1]);
        // The index lowers under its declared i64 param type — an ambient
        // `any` target (this call in return/arg position) must not leak
        // into an `xx` index argument.
        const saved_target = self.target_type;
        self.target_type = .i64;
        const idx = self.positionI64(self.lowerExpr(c.args[2]));
        self.target_type = saved_target;
        var tag: Ref = undefined;
        var elem_size: Ref = undefined;
        if (self.isStaticTypeArg(c.args[0])) {
            const elem_ty = self.resolveTypeArg(c.args[0]);
            tag = self.builder.constType(elem_ty);
            elem_size = self.builder.constInt(@intCast(self.module.types.typeSizeBytes(elem_ty)), .i64);
        } else {
            tag = self.lowerExpr(c.args[0]);
            const sz_args = self.alloc.dupe(Ref, &.{tag}) catch return self.builder.constInt(0, .any);
            elem_size = self.builder.callBuiltin(.@"rt_@sizeOf", sz_args, .i64);
        }
        const stride = self.builder.emit(.{ .mul = .{ .lhs = idx, .rhs = elem_size } }, .i64);
        const base = self.builder.anyData(av, .i64);
        const addr = self.builder.add(base, stride, .i64);
        return self.builder.makeAny(tag, addr);
    }
    if (std.mem.eql(u8, name, "@rawAnyData")) {
        // @rawAnyData(av) → the view's data pointer (raw `any` layer).
        if (c.args.len < 1) return self.builder.constInt(0, .i64);
        const av = self.lowerExpr(c.args[0]);
        return self.builder.anyData(av, self.module.types.ptrTo(.void));
    }
    if (std.mem.eql(u8, name, "@rawMakeAny")) {
        // @rawMakeAny(tp, data) → assemble a view (raw `any` layer, UNCHECKED
        // at runtime: the caller asserts `data` points at a live, aligned
        // value of `tp`). The data arg lowers under its DECLARED param type
        // (*void) — without this, an ambient target (e.g. this call in
        // `-> any` return position) leaks into an `xx` argument and boxes
        // the pointer itself.
        if (c.args.len < 2) return self.builder.constInt(0, .any);
        const tp = if (self.isStaticTypeArg(c.args[0]))
            self.builder.constType(self.resolveTypeArg(c.args[0]))
        else
            self.lowerExpr(c.args[0]);
        const saved_target = self.target_type;
        self.target_type = self.module.types.ptrTo(.void);
        const data = self.lowerExpr(c.args[1]);
        self.target_type = saved_target;
        // REFUSE a non-pointer data operand outright — welding a non-address
        // word (or worse, a 16-byte `any`) into the data slot is never
        // meaningful, and the runtime contract can't catch it.
        const data_ty = self.builder.getRefType(data);
        const data_is_ptr = switch (self.module.types.get(data_ty)) {
            .pointer, .many_pointer => true,
            else => false,
        };
        if (!data_is_ptr) {
            if (self.diagnostics) |d| {
                d.addFmt(.err, c.args[1].span, "@rawMakeAny expects a pointer for 'data' (got '{s}') — pass the value's address (`*v`, or a @rawAnyData result)", .{self.formatTypeName(data_ty)});
            }
            return self.builder.constInt(0, .any);
        }
        return self.builder.makeAny(tp, data);
    }
    if (std.mem.eql(u8, name, "@typeOf")) {
        // @typeOf(val) — produce a Type value (`.type_value`, a bare i64 handle).
        if (c.args.len < 1) return self.builder.constType(.void);
        const arg_ty = self.inferExprType(c.args[0]);
        if (arg_ty == .any) {
            // Runtime: the held value's type is the view's typeId word
            // (field 1 — the {data, typeId} layout). Read it out AS the
            // 8-byte `.type_value` handle.
            const val = self.lowerExpr(c.args[0]);
            return self.builder.structGet(val, 1, .type_value);
        } else if (self.isOpenSet(arg_ty)) {
            // An open set value answers with the MEMBER it carries, read from
            // its tag word — the set is what the slot is declared as, never
            // what it holds.
            const val = self.lowerExpr(c.args[0]);
            const slot = self.openSetSlotAddress(arg_ty, val, c.args[0]);
            return self.openSetMemberTypeId(arg_ty, slot);
        } else if (self.getProtocolInfo(arg_ty) != null) {
            // A PROTOCOL value answers its CONCRETE type — the typeId
            // word at slot 1, same position as an any's.
            const val = self.lowerExpr(c.args[0]);
            return self.protocolTypeIdWord(val);
        } else {
            return self.builder.constType(arg_ty);
        }
    }
    if (std.mem.eql(u8, name, "@pointeeType")) {
        // VALUE-position `@pointeeType(P)` — a comptime Type value. It ALSO
        // resolves in TYPE position (a type-arg slot routes through
        // `resolveTypeArg` → `resolveTypeCallWithBindings`); this is the
        // value-position twin (e.g. assigned to a `Type` field like
        // `VariantInfo.payload`, or a `$P: Type` arg's value), routed through
        // the SAME resolver so the two positions never disagree. Without this
        // it falls through to generic-function lowering → "cannot infer …".
        const ty = self.resolveTypeCallWithBindings(c);
        return self.builder.constType(ty);
    }
    return null;
}

/// Strict `$T: Type` classification shared by the 7 type-introspection
/// builtins. An argument denotes a type iff it is a spelled /
/// compile-time type or generic type parameter (the `isStaticTypeArg`
/// shapes), or a runtime `Type` value — which is `.type_value`-typed at
/// runtime (`@typeOf(x)`, a `[]Type` element `list[i]`, a `Type`-typed
/// local / field / param). Any other expression — a value of type
/// i64 / f64 / bool / a struct — is NOT a type.
pub fn reflectionArgIsType(self: *Lowering, arg: *const Node) bool {
    if (self.isStaticTypeArg(arg)) return true;
    // Either a bare `Type` value (`.type_value`) or an `Any` that may hold a Type
    // — the boxed reflection path (`case type: type_name(val)` where `val: Any`,
    // the runtime tag deciding). Both are valid reflection arguments.
    const ty = self.inferExprType(arg);
    return ty == .type_value or ty == .any;
}

/// Each persist primitive takes exactly one argument. Returns null when the
/// call has it, else the poison of the diagnosed call — the argument
/// handlers index `args[0]` unconditionally.
pub fn persistArity(self: *Lowering, name: []const u8, c: *const ast.Call) ?Ref {
    if (c.args.len == 1) return null;
    if (self.diagnostics) |d|
        d.addFmt(.err, c.callee.span, "{s} takes one argument, got {d}", .{ name, c.args.len });
    return self.poison(.unresolved);
}

/// The environment `@envType` / `@envOf` / `@callPtr` answer for `ty`, or
/// null after diagnosing why it has none. An erased `Closure` is refused by
/// design: it carries an environment instead of being one, which is why
/// `closure` returns it unchanged.
pub fn persistEnvType(self: *Lowering, name: []const u8, ty: TypeId, span: ast.Span) ?TypeId {
    if (lower_closure.envTypeOf(self, ty)) |env| return env;
    if (self.diagnostics) |d| {
        const is_closure = !ty.isBuiltin() and self.module.types.get(ty) == .closure;
        if (is_closure) {
            d.addFmt(.err, span, "{s}: a 'Closure' carries its environment rather than being one — 'closure' returns it unchanged", .{name});
        } else {
            d.addFmt(.err, span, "{s} expects a callable value's type; '{s}' is not one", .{ name, self.formatTypeName(ty) });
        }
    }
    return null;
}

/// Guard for the type-introspection builtins (`@sizeOf`, `@alignOf`,
/// `@typeName`, `@typeEq`, `@isFlags`): every argument must denote a type. A
/// value argument is rejected with a diagnostic rather than silently
/// reinterpreted as a TypeId index or sized via its `typeof`.
///
/// Returns null when `name` is not a guarded builtin OR every argument
/// is a type (→ fall through to normal dispatch). Returns a harmless
/// result-typed sentinel Ref when a violation was diagnosed; the
/// emitted `.err` gates the build so the value is never observed.
pub fn reflectionTypeArgGuard(self: *Lowering, name: []const u8, c: *const ast.Call) ?Ref {
    const arity: usize = if (std.mem.eql(u8, name, "@typeEq"))
        2
    else if (std.mem.eql(u8, name, "@sizeOf") or
        std.mem.eql(u8, name, "@alignOf") or
        std.mem.eql(u8, name, "@typeName") or
        std.mem.eql(u8, name, "@isFlags"))
        1
    else
        return null;

    var ok = true;
    if (c.args.len != arity) {
        if (self.diagnostics) |d| {
            d.addFmt(.err, c.callee.span, "{s} expects {d} type argument{s}, got {d}", .{
                name, arity, if (arity == 1) @as([]const u8, "") else "s", c.args.len,
            });
        }
        ok = false;
    } else {
        for (c.args) |a| {
            if (self.reflectionArgIsType(a)) continue;
            if (self.recoveryBinding(a)) |value| if (self.isTypelessRecovery(value)) {
                ok = false;
                continue;
            };
            if (self.diagnostics) |d| {
                if (a.data == .comptime_pack_ref) {
                    d.addFmt(.err, a.span, "'$' introduces a generic parameter only in its declaration; write '{s}' here", .{a.data.comptime_pack_ref.pack_name});
                } else if (a.data == .type_expr and a.data.type_expr.is_generic) {
                    d.addFmt(.err, a.span, "'$' introduces a generic parameter only in its declaration; write '{s}' here", .{a.data.type_expr.name});
                } else {
                    d.addFmt(.err, a.span, "{s} expects a type, got '{s}'", .{
                        name, self.formatTypeName(self.inferExprType(a)),
                    });
                }
            }
            ok = false;
        }
    }
    if (ok) return null;
    return self.reflectionErrorSentinel(name);
}

/// Result-typed placeholder returned after `reflectionTypeArgGuard`
/// diagnoses a non-type argument: a string for `@typeName`, a bool for
/// the predicate builtins, an int for the size / count builtins. Never
/// observed at runtime — the diagnostic already fails the build — but
/// keeps the IR well-typed so lowering can finish and report every
/// error in one pass.
pub fn reflectionErrorSentinel(self: *Lowering, name: []const u8) Ref {
    if (std.mem.eql(u8, name, "@typeName"))
        return self.builder.constString(self.module.types.internString(""));
    if (std.mem.eql(u8, name, "@typeEq") or std.mem.eql(u8, name, "@isFlags"))
        return self.builder.constBool(false);
    return self.builder.constInt(0, .i64);
}

/// Clone one declared default into this call. Ordinary defaults carry the
/// function author's source so `lowerExpr` resolves their bare names under the
/// signature's authority. `@caller` is the deliberate exception: it is
/// re-authored at the call site, preserving caller file/span/function.
///
/// Either way the call-site provenance is retained, because a `@caller` nested
/// inside a larger default has no other route to the caller's identity.
///
/// The default lowers under `fd`'s substitution: the enclosing body's for a
/// function declared inside one, else what this call binds `fd`'s parameters
/// to: `own` its type parameters, `values` the integer parameters of the
/// generic instance `fd` is a method of.
fn defaultArgAtCall(
    self: *Lowering,
    fd: *const ast.FnDecl,
    dflt: *const Node,
    call_site: *const Node,
    own: ?std.StringHashMap(TypeId),
    values: ?*const std.StringHashMap(lower.BoundInteger),
) ?*Node {
    const author_environment = self.functionEnvironment(fd);
    const n = self.alloc.create(Node) catch return null;
    n.* = dflt.*;
    const caller_site = lower.DefaultCallSite{
        .source = call_site.source_file orelse self.current_source_file,
        .span = call_site.span,
        .caller_func = self.builder.cursor.func,
        .node = call_site,
    };
    if (dflt.data == .caller_site) {
        n.span = call_site.span;
        n.source_file = call_site.source_file orelse self.current_source_file;
    } else if (author_environment) |env| {
        n.source_file = self.program_index.declarations().environment(env).source;
    }
    self.authored_call_defaults.put(n, .{
        .site = caller_site,
        .environment = if (dflt.data == .caller_site) self.current_environment else author_environment,
        .substitution = .{
            .bindings = if (self.body_local_fns.contains(fd))
                .ambient
            else if (values) |v|
                .{ .instance = .{ .types = own, .values = v.* } }
            else
                .{ .own = own },
            .local_types = if (dflt.data == .caller_site) self.captureLocalTypes() else self.writerTypes(fd),
            .locals = .hidden,
        },
    }) catch return null;
    return n;
}

/// After args have been lowered, append the lowered values of any
/// `param: T = default_expr` defaults for positions past `args.items.len`.
/// Stops at the first param without a default. Used at method-dispatch
/// sites whose callee is a field_access (so `expandCallDefaults` can't
/// handle them up front). Defaults resolve under the declaration author's
/// source; caller bindings do not implicitly capture into a callee signature.
/// `own` and `values` are what this call binds `fd`'s parameters to.
pub fn appendDefaultArgs(self: *Lowering, fd: *const ast.FnDecl, args: *std.ArrayList(Ref), call_site: *const Node, own: ?std.StringHashMap(TypeId), values: ?*const std.StringHashMap(lower.BoundInteger)) void {
    if (args.items.len >= fd.params.len) return;
    var i: usize = args.items.len;
    while (i < fd.params.len) : (i += 1) {
        const v = self.lowerDefaultArg(fd, i, call_site, own, values) orelse break;
        args.append(self.alloc, v) catch unreachable;
    }
}

/// Lower `fd.params[idx]`'s `= default_expr` at this call site, or null when
/// the param has no default. Generic dot-dispatch cannot use
/// `appendDefaultArgs`: its value-arg list skips type-decl slots, so a param
/// index is not an arg index — it fills each omitted slot by index instead.
pub fn lowerDefaultArg(self: *Lowering, fd: *const ast.FnDecl, idx: usize, call_site: *const Node, own: ?std.StringHashMap(TypeId), values: ?*const std.StringHashMap(lower.BoundInteger)) ?Ref {
    const dflt = fd.params[idx].default_expr orelse return null;

    // Defaults are argument expressions too: give aggregate/enum/null
    // shorthand the declaration's parameter target instead of leaking an
    // ambient target from the enclosing caller. Resolve the type in the
    // function author's source (resolveDeclParamType owns that pin). The
    // default cannot capture caller locals; contextual values such as
    // `context.allocator` resolve through the implicit context channel.
    // The target is the parameter type under what this call binds.
    var binding_scope: ?generics_mod.TypeBindingScope = if (own) |b| generics_mod.installTypeBindings(self, b) else null;
    const saved_values = self.comptime_value_bindings;
    if (values) |v| self.comptime_value_bindings = v.*;
    const demand = lower_bound.paramDemand(self, fd, idx);
    self.comptime_value_bindings = saved_values;
    if (binding_scope) |*bs| bs.exit();
    var dem = self.enterDemand(demand);
    defer dem.restore();
    const authored = defaultArgAtCall(self, fd, dflt, call_site, own, values) orelse return null;
    return self.lowerExpr(authored);
}

/// Reject a direct call whose argument count cannot bind to the callee's
/// declared parameter list. `supplied` counts the args as they bind to
/// params — receiver included for dot-dispatch, defaults not
/// appended. Returns true when a diagnostic was emitted (the call must
/// not lower). Pack / comptime / `#compiler` / intrinsic callees bind
/// args through their own dispatch and are exempt.
pub fn checkCallArity(self: *Lowering, fd: *const ast.FnDecl, callee_name: []const u8, supplied: usize, has_receiver: bool, span: ast.Span) bool {
    const bounds = arityMismatch(fd, supplied) orelse return false;
    reportCallArity(self, bounds, callee_name, supplied, has_receiver, span);
    return true;
}

/// `checkCallArity` for a method of a generic struct instance, the callee
/// named by the instance's source spelling (`Box(i64).set`). `recv_ty` is the
/// instance or a pointer to it.
fn checkInstanceCallArity(self: *Lowering, gm: lower_generic.GenericStructMethod, recv_ty: TypeId, supplied: usize, has_receiver: bool, span: ast.Span) bool {
    const bounds = arityMismatch(gm.fd, supplied) orelse return false;
    const info = self.module.types.get(recv_ty);
    const inst_ty = if (info == .pointer) info.pointer.pointee else recv_ty;
    const name = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ self.formatTypeName(inst_ty), gm.fd.name }) catch gm.fd.name;
    reportCallArity(self, bounds, name, supplied, has_receiver, span);
    return true;
}

const ArityBounds = struct { min: usize, max: ?usize };

/// The argument counts `fd` binds, when `supplied` is not one of them.
fn arityMismatch(fd: *const ast.FnDecl, supplied: usize) ?ArityBounds {
    if (hasComptimeParams(fd) or isPackFn(fd)) return null;
    switch (fd.body.data) {
        .intrinsic_expr => return null,
        else => {},
    }
    // Args bind to the params that declare no type parameter of their own:
    // a type-decl slot is filled by inference, and `lowerGenericCall` reads
    // it from the arg list only in the all-slots-spelled form accepted below.
    var min: usize = 0;
    var count: usize = 0;
    // A `...` binds no `Param`, so the tail shows in the signature flag
    // rather than in the loop below.
    var variadic = fd.is_c_variadic;
    for (fd.params) |p| {
        if (isTypeParamDecl(&p, fd.type_params)) continue;
        if (p.is_variadic) {
            variadic = true;
            break;
        }
        count += 1;
        if (p.default_expr == null) min = count;
    }
    const max: ?usize = if (variadic) null else count;
    if (supplied >= min and (max == null or supplied <= max.?)) return null;
    if (fd.type_params.len > 0 and supplied == fd.params.len) return null;
    return .{ .min = min, .max = max };
}

fn reportCallArity(self: *Lowering, bounds: ArityBounds, callee_name: []const u8, supplied: usize, has_receiver: bool, span: ast.Span) void {
    const d = self.diagnostics orelse return;
    // Dot-dispatch report counts the user-visible args: the receiver
    // slot is implicit at the call site, so it is elided from both
    // the expected and the supplied counts.
    const recv: usize = @intFromBool(has_receiver);
    const got = supplied -| recv;
    const lo = bounds.min -| recv;
    const got_verb: []const u8 = if (got == 1) "was" else "were";
    if (bounds.max == null) {
        const s: []const u8 = if (lo == 1) "" else "s";
        d.addFmt(.err, span, "'{s}' expects at least {d} argument{s}, but {d} {s} given", .{ callee_name, lo, s, got, got_verb });
    } else if (bounds.max.? -| recv == lo) {
        const s: []const u8 = if (lo == 1) "" else "s";
        d.addFmt(.err, span, "'{s}' expects {d} argument{s}, but {d} {s} given", .{ callee_name, lo, s, got, got_verb });
    } else {
        d.addFmt(.err, span, "'{s}' expects between {d} and {d} arguments, but {d} {s} given", .{ callee_name, lo, bounds.max.? -| recv, got, got_verb });
    }
}

/// The arity contract a callable VALUE states: how many fixed parameters it
/// binds, whether a per-call-site type pack binds the rest, and whether a
/// C-variadic tail carries them.
const CallableShape = struct {
    fixed: usize,
    pack_start: ?u32 = null,
    is_c_variadic: bool = false,
};

fn fnPointerShape(info: types.TypeInfo.FunctionInfo) CallableShape {
    return .{ .fixed = info.params.len, .pack_start = info.pack_start, .is_c_variadic = info.is_c_variadic };
}

/// Coerce a fn-pointer call's arguments: the fixed prefix to the signature's
/// parameter types, then — past a C-variadic tail — through the default argument
/// promotions and the admissibility rule every C-variadic call site shares.
fn coerceFnPointerCallArgs(self: *Lowering, args: []Ref, info: types.TypeInfo.FunctionInfo) void {
    coerceClosureCallArgs(self, args, info.params);
    if (info.is_c_variadic) self.promoteCVariadicArgs(args, info.params.len);
}

/// Argument validation for a call through a callable VALUE — a closure
/// value or a fn-pointer value — which has no `ast.FnDecl` for the
/// decl-based `checkCallArity` to consume. `shape.fixed` counts the
/// callable TYPE's user-visible params (closure/function type params
/// never include the implicit `__sx_ctx` slot — that is prepended
/// separately per `fnPtrTypeWantsCtx` / `implicit_ctx_enabled`); `args`
/// the lowered user args with tuple/pack spreads already expanded
/// positionally. Two rejections:
///   1. a leftover `Ref.none` spread placeholder — a runtime slice/array
///      spread has no statically-known length to expand and a callable
///      value has no variadic slot to pack into; emitting it would reach
///      the call op as undef (silent garbage);
///   2. an arg-count mismatch — a closure and a fixed fn-pointer type carry
///      no defaults, so their arity is exact; a C-variadic tail bounds only
///      the fixed count from below and takes whatever follows.
/// A pack-variadic callable shape (`Closure(..$args)`, `pack_start !=
/// null`) is skipped entirely, mirroring `checkCallArity`'s `isPackFn`
/// bail — its arity is bound per call site, not by the fixed count.
/// Returns true when a diagnostic was emitted; the call is then a poison.
fn checkCallableValueArgs(
    self: *Lowering,
    kind: []const u8,
    name: ?[]const u8,
    args: []const Ref,
    shape: CallableShape,
    c: *const ast.Call,
    span: ast.Span,
) bool {
    if (shape.pack_start != null) return false;
    {
        var buf: [128]u8 = undefined;
        const what: []const u8 = std.fmt.bufPrint(&buf, "a {s}", .{kind}) catch kind;
        if (rejectLeftoverSpreadPlaceholder(self, what, args, c, span)) return true;
    }
    const wrong = if (shape.is_c_variadic) args.len < shape.fixed else args.len != shape.fixed;
    if (wrong) {
        if (self.diagnostics) |d| {
            const s: []const u8 = if (shape.fixed == 1) "" else "s";
            const verb: []const u8 = if (args.len == 1) "was" else "were";
            const at_least: []const u8 = if (shape.is_c_variadic) "at least " else "";
            if (name) |n| {
                d.addFmt(.err, span, "'{s}' expects {s}{d} argument{s}, but {d} {s} given", .{ n, at_least, shape.fixed, s, args.len, verb });
            } else {
                d.addFmt(.err, span, "this {s} expects {s}{d} argument{s}, but {d} {s} given", .{ kind, at_least, shape.fixed, s, args.len, verb });
            }
        }
        return true;
    }
    return false;
}

/// Reject a leftover `Ref.none` spread placeholder in a lowered arg list.
/// The only producer is a runtime slice/array spread
/// that no variadic slot consumed — it has no statically-known length to
/// expand into positional args, and emitting the placeholder would reach
/// the call op as undef (silent garbage). `what` names the callee for the
/// message ("a closure", "a function pointer", "'name'"). Returns true
/// when a diagnostic was emitted; the call is then a poison.
fn rejectLeftoverSpreadPlaceholder(self: *Lowering, what: []const u8, args: []const Ref, c: *const ast.Call, span: ast.Span) bool {
    for (args) |a| {
        if (a.isNone()) {
            if (self.diagnostics) |d| {
                // Locate the offending spread arg for the span (the only
                // producer of a leftover placeholder is a spread_expr).
                var sp_span = span;
                for (c.args) |an| {
                    if (an.data == .spread_expr) {
                        sp_span = an.span;
                        break;
                    }
                }
                const id = d.addFmtId(.err, sp_span, "cannot spread this value into {s} — a runtime slice/array has no statically-known length to expand into positional arguments", .{what});
                d.addHelpFmt(id, sp_span, null, "spread a tuple (or a comptime pack) instead, or pass the elements individually", .{});
            }
            return true;
        }
    }
    return false;
}

/// True when `fd` declares a variadic param (any surface form —
/// `name: ..T`, the slice variadic `..name: []T`, or an extern
/// C `...` tail): its call sites legitimately carry a spread placeholder
/// into `packVariadicCallArgs`, so the leftover-placeholder rejection
/// must not fire for it.
fn fnDeclHasVariadicParam(fd: *const ast.FnDecl) bool {
    for (fd.params) |p| {
        if (p.is_variadic) return true;
    }
    return false;
}

/// When a bare-identifier call omits trailing positional args and the
/// callee's signature provides defaults for them, return a fresh Call
/// node with the defaults filled in. Returns null when no expansion is
/// needed (callee unknown, all args provided, or no defaults available).
/// The callee declaration a named-argument call maps against, plus how many
/// leading params the call shape binds implicitly (1 for a value-receiver
/// method/ufcs dot-call and for a callable-nominal value, else 0).
const NamedCallee = struct {
    fd: *const ast.FnDecl,
    source: ?[]const u8,
    receiver_params: usize,
};

/// The callee expression is the receiver, so mapping starts past `call`'s first param.
fn namedNominalCallee(self: *Lowering, ty: TypeId) ?NamedCallee {
    const cn = self.callableNominalThrough(ty) orelse return null;
    return .{ .fd = cn.fd, .source = cn.fd.body.source_file, .receiver_params = 1 };
}

/// Resolve the declaration whose parameter NAMES a named-argument call binds
/// against. Mirrors `expandCallDefaults`' author resolution (bare/qualified/
/// static-struct/enum-literal callees) and adds the value-receiver dot-call
/// shapes (plain-struct method, ufcs fn — an alias resolves names against the
/// TARGET's declared params) and a callable-nominal VALUE (maps against its
/// `call`, past the receiver). Null when no declaration is known (closure /
/// fn-pointer values, builtins, interface methods) — those bind positionally
/// only.
fn namedCalleeDecl(
    self: *Lowering,
    c: *const ast.Call,
    sel_author: ?*const SelectedFunc,
    qualified_selected: bool,
    qualified_callable: ?GlobalInfo,
    author_declines: bool,
) ?NamedCallee {
    switch (c.callee.data) {
        .identifier => |id| {
            if (self.scope) |scope| {
                if (scope.lookupNearest(id.name)) |near| switch (near) {
                    .binding => |b| {
                        if (namedNominalCallee(self, b.ty)) |nc| return nc;
                        if (callableLocalShadow(self, id.name)) return null;
                    },
                    .local_fn => {},
                };
            }
            if (!author_declines) {
                if (sel_author) |sf| return .{ .fd = sf.decl, .source = sf.source, .receiver_params = 0 };
                const eff_name = bareCalleeFnName(self, id.name);
                if (self.program_index.lookup(.function, eff_name)) |fd| {
                    return .{ .fd = fd, .source = fd.body.source_file, .receiver_params = 0 };
                }
            }
            if (self.globalValueRef(id.name)) |gi| return namedNominalCallee(self, gi.ty);
            return null;
        },
        .field_access => |fa| {
            // A namespace-selected callable value maps against its `call`. A
            // qualified Closure has no names.
            if (qualified_callable) |gi| return namedNominalCallee(self, gi.ty);
            if (qualified_selected) return .{ .fd = sel_author.?.decl, .source = sel_author.?.source, .receiver_params = 0 };
            if (!self.callResolver().objectIsValue(fa.object)) {
                switch (self.staticStructHead(fa.object)) {
                    .resolved => |owner_ty| {
                        if (self.plainStructMethod(owner_ty, fa.field)) |method| {
                            return .{ .fd = method.fd, .source = method.fd.body.source_file, .receiver_params = 0 };
                        }
                        return null;
                    },
                    .ambiguous, .not_visible => return null,
                    .none => {},
                }
                const obj_name: ?[]const u8 = switch (fa.object.data) {
                    .identifier => |oid| oid.name,
                    .type_expr => |te| te.name,
                    else => null,
                };
                if (obj_name) |name| {
                    if (!self.identifierBindsVisibleValue(name)) {
                        const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ name, fa.field }) catch fa.field;
                        if (self.program_index.lookup(.function, qualified) orelse self.program_index.lookup(.function, fa.field)) |fd| {
                            return .{ .fd = fd, .source = fd.body.source_file, .receiver_params = 0 };
                        }
                        return null;
                    }
                }
            }
            // A callable field maps against its own declaration. A Closure /
            // fn-pointer / unique field has no names.
            const recv_ty = self.inferExprType(fa.object);
            switch (self.lookupField(recv_ty, fa.field)) {
                .hit, .private => |h| if (self.callableShapeOf(h.ty) != null) return namedNominalCallee(self, h.ty),
                .missing => {},
            }
            // Value receiver: `obj.m(args)` binds the first param to `obj`.
            var obj_ty = recv_ty;
            if (!obj_ty.isBuiltin()) {
                const oi = self.module.types.get(obj_ty);
                if (oi == .pointer) obj_ty = oi.pointer.pointee;
            }
            if (self.plainStructMethod(obj_ty, fa.field)) |method| {
                return .{ .fd = method.fd, .source = method.fd.body.source_file, .receiver_params = 1 };
            }
            const alias_target = self.ufcsAliasTarget(fa.field);
            if (self.ufcsFunction(alias_target orelse fa.field)) |fd| {
                if (fd.is_ufcs or alias_target != null) {
                    return .{ .fd = fd, .source = fd.body.source_file, .receiver_params = 1 };
                }
            }
            return null;
        },
        .enum_literal => |el| {
            const tgt = self.target_type orelse return null;
            const method = self.plainStructMethod(tgt, el.name) orelse return null;
            return .{ .fd = method.fd, .source = method.fd.body.source_file, .receiver_params = 0 };
        },
        else => return namedNominalCallee(self, self.inferExprType(c.callee)),
    }
}

/// A parameter of type `pty` is an ERASED closure slot — `Closure(…)` itself or
/// the child of an optional one. Such a slot takes no trailing block: erasing a
/// block is an allocation, written where it is paid.
fn isClosureSlot(self: *Lowering, pty: TypeId) bool {
    if (pty.isBuiltin()) return false;
    const info = self.module.types.get(pty);
    if (info == .closure) return true;
    return info == .optional and !info.optional.child.isBuiltin() and
        self.module.types.get(info.optional.child) == .closure;
}

/// Strip `named_arg` wrappers in place of a failed mapping: downstream
/// lowering sees each value as a plain positional node (the build aborts on
/// the mapping diagnostic before codegen; this only prevents an
/// unknown-node cascade).
fn stripNamedArgs(self: *Lowering, c: *const ast.Call) NamedCall {
    var new_args = std.ArrayList(*Node).empty;
    for (c.args) |a| switch (a.data) {
        .named_arg => |na| new_args.append(self.alloc, na.value) catch unreachable,
        // A failed trailing block DROPS from the stripped call — keeping it
        // as a phantom positional arg would stack an arity error on top of
        // the mapping diagnostic.
        .trailing_block => {},
        else => new_args.append(self.alloc, a) catch unreachable,
    };
    const new_call = self.alloc.create(ast.Call) catch unreachable;
    new_call.* = .{ .callee = c.callee, .args = new_args.toOwnedSlice(self.alloc) catch unreachable };
    return .{ .call = new_call };
}

/// Levenshtein distance for the unknown-name did-you-mean suggestion.
fn editDistance(alloc: std.mem.Allocator, a: []const u8, b: []const u8) usize {
    var prev = alloc.alloc(usize, b.len + 1) catch return a.len + b.len;
    defer alloc.free(prev);
    var cur = alloc.alloc(usize, b.len + 1) catch return a.len + b.len;
    defer alloc.free(cur);
    for (prev, 0..) |*p, j| p.* = j;
    for (a, 0..) |ca, i| {
        cur[0] = i + 1;
        for (b, 0..) |cb, j| {
            const cost: usize = if (ca == cb) 0 else 1;
            cur[j + 1] = @min(@min(cur[j] + 1, prev[j + 1] + 1), prev[j] + cost);
        }
        std.mem.swap([]usize, &prev, &cur);
    }
    return prev[b.len];
}

/// A call rewritten into declaration order. `order` lists its argument
/// positions in written order — unwritten defaults last — when the mapping
/// moved a written argument ahead of one written before it.
pub const NamedCall = struct {
    call: *ast.Call,
    order: ?[]const usize = null,
};

/// Named-argument mapping pass (specs: Named Arguments). Runs at `lowerCall`
/// entry BEFORE default expansion: rewrites a call carrying `name = value`
/// args into a purely positional call in declaration order, filling skipped
/// defaulted params from their declarations (same authored-default mechanics
/// as `expandCallDefaults`). Returns null when the call has no named args.
/// Every mapping error diagnoses here and returns the call with the named
/// wrappers stripped, so downstream lowering never sees a `named_arg` node.
///
/// Rules enforced: positional-then-named; per-param at-most-once (positional
/// overlap and receiver overlap included); unknown name with did-you-mean;
/// positional-only zones (variadic tails, packs, comptime `$` params);
/// missing required params reported by name. A positional overflow past a
/// variadic param keeps flowing into the tail as before.
pub fn mapNamedArgs(
    self: *Lowering,
    c: *const ast.Call,
    sel_author: ?*const SelectedFunc,
    qualified_selected: bool,
    qualified_callable: ?GlobalInfo,
    author_declines: bool,
) ?NamedCall {
    var any_named = false;
    var has_block = false;
    for (c.args) |a| {
        if (a.data == .named_arg) any_named = true;
        if (a.data == .trailing_block) has_block = true;
    }
    if (!any_named and !has_block) return null;

    const callee_name: []const u8 = switch (c.callee.data) {
        .identifier => |id| id.name,
        .field_access => |fa| fa.field,
        .enum_literal => |el| el.name,
        else => "callee",
    };
    const callee = namedCalleeDecl(self, c, sel_author, qualified_selected, qualified_callable, author_declines) orelse {
        if (self.diagnostics) |d| {
            if (has_block) {
                d.addFmt(.err, c.callee.span, "cannot use a trailing block here — '{s}' has no known declaration (closure and function-pointer values bind their arguments explicitly)", .{callee_name});
            } else {
                d.addFmt(.err, c.callee.span, "cannot use named arguments here — '{s}' has no known parameter names (closure and function-pointer values, builtins, and interface methods bind positionally)", .{callee_name});
            }
        }
        return stripNamedArgs(self, c);
    };
    const fd = callee.fd;
    const off = callee.receiver_params;
    const nparams = fd.params.len;

    const slots = self.alloc.alloc(?*Node, nparams) catch return stripNamedArgs(self, c);
    for (slots) |*s| s.* = null;
    var tail = std.ArrayList(*Node).empty;
    var variadic_idx: ?usize = null;
    for (fd.params, 0..) |p, i| {
        if (p.is_variadic) {
            variadic_idx = i;
            break;
        }
    }

    var pos: usize = off;
    var seen_named = false;
    var errored = false;
    // The parameter each bound argument fills, in written order.
    var written = std.ArrayList(usize).empty;
    defer written.deinit(self.alloc);
    for (c.args) |a| {
        switch (a.data) {
            .named_arg => |na| {
                seen_named = true;
                var idx: ?usize = null;
                for (fd.params, 0..) |p, i| {
                    if (std.mem.eql(u8, p.name, na.name)) {
                        idx = i;
                        break;
                    }
                }
                const i = idx orelse {
                    errored = true;
                    if (self.diagnostics) |d| {
                        var best: ?[]const u8 = null;
                        // Suggest only near-misses; scale with name length so a
                        // short name never matches a distant one.
                        var best_dist: usize = @max(1, na.name.len / 3) + 1;
                        for (fd.params) |p| {
                            const dist = editDistance(self.alloc, p.name, na.name);
                            if (dist < best_dist) {
                                best_dist = dist;
                                best = p.name;
                            }
                        }
                        if (best) |b| {
                            d.addFmt(.err, a.span, "'{s}' has no parameter named '{s}' — did you mean '{s}'?", .{ callee_name, na.name, b });
                        } else {
                            d.addFmt(.err, a.span, "'{s}' has no parameter named '{s}'", .{ callee_name, na.name });
                        }
                    }
                    continue;
                };
                const p = fd.params[i];
                if (p.is_variadic or p.is_pack) {
                    errored = true;
                    if (self.diagnostics) |d|
                        d.addFmt(.err, a.span, "variadic parameter '{s}' cannot be bound by name — a variadic tail is positional-only", .{p.name});
                    continue;
                }
                if (p.is_comptime) {
                    errored = true;
                    if (self.diagnostics) |d|
                        d.addFmt(.err, a.span, "comptime parameter '${s}' cannot be bound by name — comptime `$` parameters bind through the type/value argument machinery", .{p.name});
                    continue;
                }
                if (i < off) {
                    errored = true;
                    if (self.diagnostics) |d|
                        d.addFmt(.err, a.span, "parameter '{s}' is already bound by the receiver of this call", .{p.name});
                    continue;
                }
                if (slots[i] != null or i < pos) {
                    errored = true;
                    if (self.diagnostics) |d|
                        d.addFmt(.err, a.span, "parameter '{s}' is bound more than once", .{p.name});
                    continue;
                }
                slots[i] = na.value;
                written.append(self.alloc, i) catch unreachable;
            },
            .spread_expr => {
                errored = true;
                if (self.diagnostics) |d|
                    d.addFmt(.err, a.span, "a spread argument cannot be combined with named arguments — pass the call positionally", .{});
            },
            .trailing_block => |tb| {
                // Trailing block binds the callee's LAST declared parameter
                // (specs: Trailing Blocks): a non-variadic Closure whose
                // parameters the block's header spells (an optional closure
                // slot wraps like any named closure argument), rejected as a
                // duplicate against a named or positional binding of the same
                // parameter.
                if (nparams == off) {
                    errored = true;
                    if (self.diagnostics) |d|
                        d.addFmt(.err, a.span, "'{s}' cannot take a trailing block — it has no parameters", .{callee_name});
                    continue;
                }
                const last = nparams - 1;
                const p = fd.params[last];
                if (p.is_variadic or p.is_pack) {
                    errored = true;
                    if (self.diagnostics) |d|
                        d.addFmt(.err, a.span, "'{s}' cannot take a trailing block — its last parameter '..{s}' is variadic; a variadic tail binds positionally", .{ callee_name, p.name });
                    continue;
                }
                const pty = self.resolveDeclParamType(fd, last);
                const block_params = tb.lambda.data.lambda.params;
                // Dual bind (spec §7.1): a `$B/@BuildBlock(P)` last parameter
                // makes the SAME source block a build block instead of a
                // closure. A build block is replayed against a sink, not
                // called, so it takes no header. Asked through the shared
                // classifier: the binder may already be bound to an
                // implementor at this call (a block forwarded from the
                // caller), and that is still a block parameter.
                if (self.blockProtocolOf(pty) != null) {
                    // The refused header still binds: an unbound block
                    // parameter reports a second time as a missing one.
                    if (tb.has_header) {
                        errored = true;
                        if (self.diagnostics) |d|
                            d.addFmt(.err, a.span, "'{s}' takes a build block for '{s}' — a build block has no parameter header", .{ callee_name, p.name });
                    }
                    if (last < pos) {
                        errored = true;
                        if (self.diagnostics) |d|
                            d.addFmt(.err, a.span, "parameter '{s}' is bound both by a positional argument and by the trailing block", .{p.name});
                        continue;
                    }
                    if (slots[last] != null) {
                        errored = true;
                        if (self.diagnostics) |d|
                            d.addFmt(.err, a.span, "parameter '{s}' is bound both by a named argument and by the trailing block", .{p.name});
                        continue;
                    }
                    slots[last] = tb.lambda;
                    written.append(self.alloc, last) catch unreachable;
                    continue;
                }
                // A `$F/(…) -> R` last parameter names the block's signature in
                // its bound, not in a type: the binder takes the block's own
                // unique type, so the arity comes from the bound's spelling.
                // Nothing else binds a block — an erased `Closure` slot least of
                // all, since erasing one is an allocation.
                const want = if (lower_bound.boundCallableSig(self, fd.params[last].type_expr)) |sig|
                    sig.params.len
                else {
                    errored = true;
                    if (self.diagnostics) |d| {
                        const id = d.addFmtId(.err, a.span, "'{s}' cannot take a trailing block — its last parameter '{s}' is '{s}', which is neither `$F/(…) -> R` nor `@BuildBlock(P)`", .{ callee_name, p.name, self.formatTypeName(pty) });
                        if (isClosureSlot(self, pty))
                            d.addHelpFmt(id, a.span, null, "erasing a block is an allocation, so it is written where it is paid: `{s}(mem.closure(|…| …))`", .{callee_name})
                        else
                            d.addHelpFmt(id, a.span, null, "declare '{s}' as `$F/(…) -> R` to receive the block as a closure, or as `@BuildBlock(P)` to receive it as a build block", .{p.name});
                    }
                    continue;
                };
                if (want != block_params.len) {
                    errored = true;
                    if (self.diagnostics) |d|
                        d.addFmt(.err, a.span, "'{s}' takes {d} parameter{s} in the block for '{s}' — its header binds {d}", .{ callee_name, want, if (want == 1) @as([]const u8, "") else "s", p.name, block_params.len });
                    continue;
                }
                if (last < pos) {
                    errored = true;
                    if (self.diagnostics) |d|
                        d.addFmt(.err, a.span, "parameter '{s}' is bound both by a positional argument and by the trailing block", .{p.name});
                    continue;
                }
                if (slots[last] != null) {
                    errored = true;
                    if (self.diagnostics) |d|
                        d.addFmt(.err, a.span, "parameter '{s}' is bound both by a named argument and by the trailing block", .{p.name});
                    continue;
                }
                slots[last] = tb.lambda;
                written.append(self.alloc, last) catch unreachable;
            },
            else => {
                if (seen_named) {
                    errored = true;
                    if (self.diagnostics) |d|
                        d.addFmt(.err, a.span, "positional argument after a named argument — name it or move it before the named arguments", .{});
                    continue;
                }
                if (variadic_idx != null and pos >= variadic_idx.?) {
                    tail.append(self.alloc, a) catch {};
                    continue;
                }
                if (pos >= nparams) {
                    errored = true;
                    if (self.diagnostics) |d|
                        d.addFmt(.err, a.span, "too many positional arguments in call to '{s}' — it has {d} parameter{s}", .{ callee_name, nparams - off, if (nparams - off == 1) @as([]const u8, "") else "s" });
                    continue;
                }
                slots[pos] = a;
                written.append(self.alloc, pos) catch unreachable;
                pos += 1;
            },
        }
    }
    // Fill skipped defaulted params; report missing required ones BY NAME.
    // This runs on the ERRORED path too: the rewritten call stays
    // arity-complete (defaults + undef holes), so the mapping diagnostic is
    // the only error — never a checkCallArity cascade on top. The build
    // aborts before codegen either way.
    var missing = std.ArrayList([]const u8).empty;
    defer missing.deinit(self.alloc);
    for (fd.params[off..], off..) |p, i| {
        if (slots[i] != null) continue;
        if (p.is_variadic or p.is_pack) continue; // an empty tail is legal
        if (p.default_expr) |def| {
            slots[i] = defaultArgAtCall(self, fd, def, c.callee, null, null) orelse return stripNamedArgs(self, c);
        } else {
            missing.append(self.alloc, p.name) catch {};
            const undef = self.alloc.create(Node) catch unreachable;
            undef.* = .{ .span = c.callee.span, .data = .undef_literal };
            slots[i] = undef;
        }
    }
    if (!errored and missing.items.len > 0) {
        if (self.diagnostics) |d| {
            var buf = std.ArrayList(u8).empty;
            defer buf.deinit(self.alloc);
            for (missing.items, 0..) |name, i| {
                if (i > 0) buf.appendSlice(self.alloc, ", ") catch {};
                buf.append(self.alloc, '\'') catch {};
                buf.appendSlice(self.alloc, name) catch {};
                buf.append(self.alloc, '\'') catch {};
            }
            const s: []const u8 = if (missing.items.len == 1) "" else "s";
            d.addFmt(.err, c.callee.span, "call to '{s}' is missing required parameter{s} {s}", .{ callee_name, s, buf.items });
        }
    }

    var new_args = std.ArrayList(*Node).empty;
    for (fd.params[off..], off..) |p, i| {
        if (p.is_variadic) break;
        new_args.append(self.alloc, slots[i].?) catch return stripNamedArgs(self, c);
    }
    for (tail.items) |a| new_args.append(self.alloc, a) catch {};
    const new_call = self.alloc.create(ast.Call) catch return stripNamedArgs(self, c);
    new_call.* = .{ .callee = c.callee, .args = new_args.toOwnedSlice(self.alloc) catch return stripNamedArgs(self, c) };
    if (off == 0) {
        bindSplicedDefaults(self, fd, new_call.args);
    } else if (c.callee.data == .field_access) {
        var bound = std.ArrayList(*const Node).empty;
        defer bound.deinit(self.alloc);
        bound.append(self.alloc, c.callee.data.field_access.object) catch unreachable;
        bound.appendSlice(self.alloc, new_call.args) catch unreachable;
        bindSplicedDefaults(self, fd, bound.items);
    }
    return .{ .call = new_call, .order = if (errored) null else writtenOrder(self, written.items, off, new_call.args.len) };
}

/// The positions of a mapped call's `len` arguments in written order, from the
/// parameters `written` names (receiver parameters `off` excluded), unwritten
/// defaults last. Null when declaration order already is written order.
fn writtenOrder(self: *Lowering, written: []const usize, off: usize, len: usize) ?[]const usize {
    if (std.sort.isSorted(usize, written, {}, std.sort.asc(usize))) return null;
    var order = std.ArrayList(usize).initCapacity(self.alloc, len) catch unreachable;
    for (written) |i| order.appendAssumeCapacity(i - off);
    for (0..len) |pos| {
        if (std.mem.indexOfScalar(usize, order.items[0..written.len], pos) == null) order.appendAssumeCapacity(pos);
    }
    return order.items;
}

/// A generic callee's spliced defaults lower under what the call binds its
/// type parameters to. `args` are the call's arguments in parameter order.
fn bindSplicedDefaults(self: *Lowering, fd: *const ast.FnDecl, args: []const *const Node) void {
    if (fd.type_params.len == 0) return;
    const bindings = self.genericResolver().buildTypeBindings(fd, args);
    for (args) |a| {
        const entry = self.authored_call_defaults.getPtr(a) orelse continue;
        if (entry.substitution.bindings == .own) entry.substitution.bindings = .{ .own = bindings };
    }
}

pub fn expandCallDefaults(
    self: *Lowering,
    c: *const ast.Call,
    sel_author: ?*const SelectedFunc,
    qualified_selected: bool,
    author_declines: bool,
) ?*ast.Call {
    const fd = blk: {
        switch (c.callee.data) {
            .identifier => |id| {
                const eff_name = bareCalleeFnName(self, id.name);
                // For a genuine flat same-name
                // collision the omitted trailing args are filled from the
                // author the call resolver selected — its `*FnDecl` defaults —
                // not the first-wins winner's. lowering consumes the ONE author
                // verdict (`selectedFreeAuthor`, computed once in `lowerCall`)
                // rather than re-resolving the name, so default expansion and
                // dispatch agree on the author. `.ambiguous` declines to expand
                // (the call path emits the single diagnostic); a non-collision
                // call keeps the first-wins winner. Reading `.decl` only keeps
                // `materialized` null — inspecting defaults must not lower the
                // author.
                if (author_declines) return null;
                if (sel_author) |sf| break :blk sf.decl;
                // A callable LOCAL binding shadows the top-level fn: the
                // shadowed-out global's defaults must
                // not expand — their exprs' side effects would run and the
                // spliced args would reach the local's call_indirect as
                // phantom extras.
                if (callableLocalShadow(self, id.name)) return null;
                break :blk self.program_index.lookup(.function, eff_name) orelse return null;
            },
            // Namespace call `mod.fn(args)` — args map directly to params
            // (no `self` prepend), so default expansion is the same shape as
            // a bare call. A METHOD call `value.method(args)` prepends `self`
            // (arg/param counts are offset), so it's excluded: only treat the
            // receiver as a namespace when it isn't a value in scope.
            .field_access => |fa| {
                // An exact namespace author was selected once at lowerCall's
                // entry. Its declaration is the sole source of defaults; do
                // not rediscover the path through qualified/bare maps here.
                if (qualified_selected) break :blk sel_author.?.decl;
                // Static plain-struct methods need their OWN author's defaults.
                // Selecting after global expansion is too late: the wrong AST
                // default may already have been evaluated and appended.
                if (!self.callResolver().objectIsValue(fa.object)) {
                    switch (self.staticStructHead(fa.object)) {
                        .resolved => |owner_ty| {
                            if (self.plainStructMethod(owner_ty, fa.field)) |method| break :blk method.fd;
                            if (self.methodSetIsKnown(owner_ty)) return null;
                        },
                        // A doomed type head must not splice (and later
                        // evaluate) a default from an unrelated global winner.
                        .ambiguous, .not_visible => return null,
                        .none => {},
                    }
                }
                const obj_name: ?[]const u8 = switch (fa.object.data) {
                    .identifier => |id| id.name,
                    .type_expr => |te| te.name,
                    else => null,
                };
                const name = obj_name orelse return null;
                if (self.identifierBindsVisibleValue(name)) return null;
                const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ name, fa.field }) catch fa.field;
                break :blk self.program_index.lookup(.function, qualified) orelse self.program_index.lookup(.function, fa.field) orelse return null;
            },
            .enum_literal => |el| {
                const tgt = self.target_type orelse return null;
                const method = self.plainStructMethod(tgt, el.name) orelse return null;
                break :blk method.fd;
            },
            else => return null,
        }
    };
    // Param slots the written args actually consume:
    // a spread arg supplies its operand's WIDTH, not one — a 2-tuple spread
    // into `(a: i64, b: i64 = 99)` supplies BOTH params, so no default may be
    // filled (counting the spread node as one arg filled `b`'s default on top
    // and over-supplied the call into an arity error). A spread whose width
    // is not statically known (runtime slice, unresolvable operand) declines
    // the expansion entirely — the arity check / variadic packing downstream
    // then judges the un-expanded call honestly.
    var supplied: usize = 0;
    for (c.args) |a| {
        if (a.data == .spread_expr) {
            supplied += spreadArgWidth(self, a.data.spread_expr.operand) orelse return null;
        } else {
            supplied += 1;
        }
    }
    // A call that infers its type arguments writes none for a type
    // parameter's declaration: its arguments bind the other parameters.
    const resolver = self.genericResolver();
    const skips_type_slots = fd.type_params.len > 0 and !resolver.typesPassedExplicitly(fd, c.args);
    var defaults = std.ArrayList(*ast.Node).empty;
    defer defaults.deinit(self.alloc);
    var bound: usize = 0;
    for (fd.params) |*p| {
        if (skips_type_slots and resolver.declaresTypeSlot(fd, p)) continue;
        if (bound < supplied) {
            bound += 1;
            continue;
        }
        const def = p.default_expr orelse break;
        defaults.append(self.alloc, defaultArgAtCall(self, fd, def, c.callee, null, null) orelse return null) catch return null;
    }
    if (defaults.items.len == 0) return null;
    const new_args = std.mem.concat(self.alloc, *ast.Node, &.{ c.args, defaults.items }) catch return null;
    const new_call = self.alloc.create(ast.Call) catch return null;
    new_call.* = .{ .callee = c.callee, .args = new_args };
    bindSplicedDefaults(self, fd, new_args);
    return new_call;
}

/// Statically-known number of positional args a spread operand expands to:
/// a comptime pack's arity, a tuple's field count, or a fixed array's
/// length. Null when the width is unknowable at compile time (runtime
/// slice, unresolved operand) — callers must decline rather than guess.
fn spreadArgWidth(self: *Lowering, operand: *const Node) ?usize {
    if (operand.data == .identifier) {
        if (self.pack_param_count) |ppc| {
            if (ppc.get(operand.data.identifier.name)) |n| return n;
        }
    }
    const op_ty = self.inferExprType(operand);
    if (op_ty.isBuiltin()) return null;
    const info = self.module.types.get(op_ty);
    return switch (info) {
        .@"struct" => |s| s.fields.len,
        .array => |a| a.length,
        else => null,
    };
}

/// Resolve parameter types for a call expression (for target_type context).
/// Returns empty slice if the function can't be resolved.
/// Return the param types of a Function from the caller's POV — i.e.
/// skipping the synthetic `__sx_ctx` slot when present. lowerCall's
/// arg-lowering uses these to set `target_type` per arg, and user
/// args don't include `__sx_ctx`, so the slot must be elided.
pub fn userParamTypes(self: *Lowering, func: *const Function) []TypeId {
    const start: usize = if (func.has_implicit_ctx) 1 else 0;
    var types_list = std.ArrayList(TypeId).empty;
    if (func.params.len > start) {
        for (func.params[start..]) |p| {
            types_list.append(self.alloc, p.ty) catch unreachable;
        }
    }
    return types_list.items;
}

/// Coerce already-lowered closure-call arguments to the closure's declared
/// parameter types. The arg-lowering loop only sets `target_type`
/// (which steers literal lowering) but does NOT itself coerce, so a concrete
/// `7` flowing into a `?i64` param would reach `call_closure` as a bare `i64`
/// (read ABSENT by the callee) and a `null` as a bare pointer (LLVM verifier
/// failure). `args` are the USER args (no implicit ctx); `params` the closure's
/// user-visible param types. Coerces in place.
fn coerceClosureCallArgs(self: *Lowering, args: []Ref, params: []const TypeId) void {
    const n = @min(args.len, params.len);
    for (0..n) |i| {
        if (args[i].isNone()) continue; // spread placeholder
        const at = self.builder.getRefType(args[i]);
        if (at != params[i]) args[i] = self.coerceToType(args[i], at, params[i]);
    }
}

fn astCalleeParamTypes(self: *Lowering, fd: *const ast.FnDecl, args: []const *const Node) []const ParamDemand {
    var gbindings: ?std.StringHashMap(TypeId) = null;
    defer if (gbindings) |*gb| gb.deinit();
    var binding_scope: ?generics_mod.TypeBindingScope = null;
    defer if (binding_scope) |*bs| bs.exit();
    if (fd.type_params.len > 0) {
        gbindings = self.genericResolver().buildTypeBindings(fd, args);
        binding_scope = generics_mod.installTypeBindings(self, gbindings.?);
    }
    return paramDemandsInForce(self, fd, args);
}

/// What a call of generic-instance method `gm` with `args` (a dot-call's
/// receiver first) asks of each argument, under the bindings the call
/// instantiates the method on.
fn instanceCalleeParamTypes(self: *Lowering, gm: lower_generic.GenericStructMethod, args: []const *const Node) []const ParamDemand {
    var bindings = self.genericResolver().instanceCallBindings(gm, args);
    defer bindings.deinit();
    var binding_scope = generics_mod.installTypeBindings(self, bindings);
    defer binding_scope.exit();
    const saved_values = self.comptime_value_bindings;
    defer self.comptime_value_bindings = saved_values;
    self.comptime_value_bindings = gm.values;
    return paramDemandsInForce(self, gm.fd, args);
}

/// What a call of `fd` with `args` asks of each argument, under the
/// substitution in force.
fn paramDemandsInForce(self: *Lowering, fd: *const ast.FnDecl, args: []const *const Node) []const ParamDemand {
    // A call that infers its type arguments writes none for a type
    // parameter's declaration, so the demands align to the arguments written.
    const skips_type_slots = fd.type_params.len > 0 and !self.genericResolver().typesPassedExplicitly(fd, args);
    var demands = std.ArrayList(ParamDemand).empty;
    for (fd.params, 0..) |*p, param_idx| {
        if (skips_type_slots and isTypeParamDecl(p, fd.type_params)) continue;
        demands.append(self.alloc, lower_bound.paramDemand(self, fd, param_idx)) catch unreachable;
    }
    // `..name: []U` asserts every tail argument is a `U`, so each tail slot
    // demands the ELEMENT, not the slice the parameter is written as.
    if (fd.params.len > 0 and fd.params[fd.params.len - 1].is_variadic) {
        const declared = self.resolveTypeWithBindings(fd.params[fd.params.len - 1].type_expr);
        if (self.module.types.sliceInfoOf(declared)) |slice| {
            const tail = ParamDemand{ .coerce = slice.element };
            demands.items[demands.items.len - 1] = tail;
            while (demands.items.len < args.len) demands.append(self.alloc, tail) catch unreachable;
        }
    }
    return demands.items;
}

/// Whether a ufcs declaration's FIRST parameter takes this receiver. The bare
/// field name is shared with every same-named ufcs in the program, so the
/// receiver is what says which declaration a dot-call names. A binder receiver
/// (`self: $T`) takes any.
fn receiverFits(self: *Lowering, obj_ty: TypeId, receiver: ParamDemand) bool {
    const want = receiver.coerceType() orelse return false;
    if (want == .unresolved) return true;
    return peelPointers(self, want) == peelPointers(self, obj_ty);
}

/// The type under any `*` layers — a receiver's identity is its core type.
fn peelPointers(self: *Lowering, ty: TypeId) TypeId {
    var t = ty;
    while (!t.isBuiltin()) {
        const info = self.module.types.get(t);
        if (info != .pointer) break;
        t = info.pointer.pointee;
    }
    return t;
}

/// A slot list that carries no declaration — an already-lowered signature, a
/// closure value, a protocol method — demands a plain coercion at every slot.
fn coerceDemands(self: *Lowering, tys: []const TypeId) []const ParamDemand {
    const out = self.alloc.alloc(ParamDemand, tys.len) catch return &.{};
    for (tys, 0..) |t, i| out[i] = .{ .coerce = t };
    return out;
}

/// The slots a runtime-class method's written arguments fill, `Self` naming
/// the class `fcd`. An instance method's leading `*Self` is bound by the
/// receiver, not written at the call site.
fn runtimeMethodDemands(self: *Lowering, fcd: *const ast.RuntimeClassDecl, md: ast.RuntimeMethodDecl) []const ParamDemand {
    const start: usize = if (md.is_static) 0 else 1;
    if (md.params.len <= start) return &.{};
    const out = self.alloc.alloc(ParamDemand, md.params.len - start) catch return &.{};
    for (md.params[start..], out) |p_node, *d| d.* = .{ .coerce = self.resolveRuntimeClassMemberType(fcd, p_node) };
    return out;
}

fn variantParamTypes(self: *Lowering, ty: TypeId, name: []const u8) ?[]const ParamDemand {
    if (ty.isBuiltin()) return null;
    const info = self.module.types.get(ty);
    if (info != .@"enum") return null;
    for (info.@"enum".variants) |variant| {
        if (std.mem.eql(u8, self.module.types.getString(variant.name), name))
            return if (variant.payload == .void) &.{} else coerceDemands(self, &.{variant.payload});
    }
    return null;
}

pub fn resolveCallParamTypes(
    self: *Lowering,
    c: *const ast.Call,
    sel_author: ?*SelectedFunc,
    qualified_selected: bool,
    qualified_callable: ?GlobalInfo,
    author_declines: bool,
) []const ParamDemand {
    // Target-typed static method shorthand (`.make(args)` where the expected
    // type is a struct) has no receiver: every declared param is supplied by
    // the written args, exactly like `Type.make(args)`.
    if (c.callee.data == .enum_literal) {
        const tgt = self.target_type orelse return &.{};
        const method = self.plainStructMethod(tgt, c.callee.data.enum_literal.name) orelse return &.{};
        return astCalleeParamTypes(self, method.fd, c.args);
    }
    // Method calls: obj.method(args) — resolve param types from the method signature,
    // skipping the first param (self) since it's prepended later.
    if (c.callee.data == .field_access) {
        const fa = c.callee.data.field_access;

        // An exactly-selected namespace global keeps its callable type and
        // source identity; no same-name bare/global lookup participates.
        if (qualified_callable) |global| {
            if (self.callableSigOf(global.ty)) |sig| return coerceDemands(self, sig.params);
            return &.{};
        }

        // Exact namespace selection precedes every name-keyed signature path.
        // Args map directly to all declared params (no receiver prepend).
        if (qualified_selected) return astCalleeParamTypes(self, sel_author.?.decl, c.args);

        if (fa.object.data == .identifier and std.mem.eql(u8, fa.object.data.identifier.name, "super")) {
            const fcd = self.current_runtime_class orelse return &.{};
            const found = self.superMethod(fcd, fa.field) orelse return &.{};
            return runtimeMethodDemands(self, found.fcd, found.method);
        }

        if (fa.object.data == .call and self.isTypeReturningCallNode(fa.object)) {
            if (variantParamTypes(self, self.resolveTypeArg(fa.object), fa.field)) |params| return params;
        }
        if (self.genericStaticHeadMethod(fa.object, fa.field)) |method| {
            if (method.declaresOwnBinders()) return instanceCalleeParamTypes(self, method, c.args);
            var scope = generics_mod.installTypeBindings(self, method.bindings);
            defer scope.exit();
            const saved_values = self.comptime_value_bindings;
            defer self.comptime_value_bindings = saved_values;
            self.comptime_value_bindings = method.values;
            var demands = std.ArrayList(ParamDemand).empty;
            for (method.fd.params, 0..) |_, i| {
                demands.append(self.alloc, lower_bound.paramDemand(self, method.fd, i)) catch unreachable;
            }
            return demands.items;
        }

        // Static plain-struct method: all declared params are user args. Select
        // by the source-aware type head before namespace/global name lookup.
        if (!self.callResolver().objectIsValue(fa.object)) {
            switch (self.staticStructHead(fa.object)) {
                .resolved => |owner_ty| {
                    if (variantParamTypes(self, owner_ty, fa.field)) |params| return params;
                    if (self.plainStructMethod(owner_ty, fa.field)) |method|
                        return astCalleeParamTypes(self, method.fd, c.args);
                    if (self.methodSetIsKnown(owner_ty)) return &.{};
                },
                .ambiguous, .not_visible => return &.{},
                .none => {},
            }
        }

        if (self.findRuntimeClassMethod(fa.object, fa.field)) |found| {
            return runtimeMethodDemands(self, found.fcd, found.method);
        }

        // Namespace/static call: `Type.method(args)` where `Type` is a type
        // identifier (not a value in scope). Args correspond to ALL params
        // — no self prepend — so target_type for arg lowering must include
        // the leading param. Skipping it would lose the protocol context
        // for `xx ptr` inline-cast args.
        if (fa.object.data == .identifier or fa.object.data == .type_expr) {
            const obj_name = if (fa.object.data == .identifier) fa.object.data.identifier.name else fa.object.data.type_expr.name;
            var selected_namespace_fd: ?*const ast.FnDecl = null;
            const is_value = self.identifierBindsVisibleValue(obj_name);
            if (!is_value) {
                // Resolve the member from the selected namespace target before
                // consulting process-global qualified/bare maps. This includes
                // extern re-exports (`abs :: native.abs`), whose literal C
                // symbol has no FuncId under the re-exporting name.
                // Without the signature here, the ambient expression target
                // leaks into argument lowering (a `-> bool` caller truncated a
                // byte count to i1 before calling libc).
                switch (self.namespaceAliasVerdict(obj_name)) {
                    .target => |target| {
                        if (self.namespaceFnMember(&target, fa.field)) |fd| {
                            selected_namespace_fd = fd;
                            // Plain/generic/builtin aliases already have
                            // qualified planning paths that bind/substitute
                            // their parameters. Only extern aliases collapse
                            // to a literal bare symbol and therefore need this
                            // target-pinned AST signature fast path.
                            if (fd.extern_export == .extern_)
                                return astCalleeParamTypes(self, fd, c.args);
                        }
                    },
                    .ambiguous, .none => {},
                }
                const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ obj_name, fa.field }) catch return &.{};
                if (self.resolveFuncByName(qualified)) |fid| {
                    const func = &self.module.functions.items[@intFromEnum(fid)];
                    return coerceDemands(self, self.userParamTypes(func));
                }
                if (self.program_index.lookup(.function, qualified)) |fd| {
                    return astCalleeParamTypes(self, fd, c.args);
                }
                // A plain function re-export may collapse to its terminal
                // symbol without registering an outer `alias.member` AST key
                // (notably a multi-hop facade such as
                // `fs.delete_file :: backend.delete_file`). Dispatch already
                // follows namespaceFnMember to that terminal declaration; use
                // the SAME selected declaration as the final signature
                // fallback. Leaving the arg target empty makes explicit `xx`
                // casts materialize `.unresolved` loads that survive to LLVM.
                if (selected_namespace_fd) |fd|
                    return astCalleeParamTypes(self, fd, c.args);
            }
        }

        const obj_ty = self.inferExprType(fa.object);
        if (openSetReceiver(self, obj_ty)) |set_ty| {
            if (self.openSetOf(set_ty)) |set| {
                if (lower_open_set.requiredMethod(set, fa.field)) |method| {
                    const saved_source = self.lexicalContext();
                    self.setCurrentEnvironment(self.declarationEnvironment(.{ .open_set_decl = set.decl }, set.source_file));
                    defer self.restoreLexicalContext(saved_source);
                    const demands = self.alloc.alloc(ParamDemand, method.params.len) catch return &.{};
                    for (method.params, 0..) |param, i|
                        demands[i] = .{ .coerce = self.resolveTypeWithBindings(param) };
                    return demands;
                }
            }
        }
        // Protocol-typed receiver: look up the method on the protocol decl. The
        // protocol's ProtocolMethodInfo.param_types already excludes self.
        // The receiver may be erased directly (`P`), a view (`*P`), or the
        // optional of either (`?P` / `?*P`) — same look-through as the plan
        // and dispatch arms (enum-literal args through a view
        // dispatch lost their param target and typed from the ambient
        // destination instead).
        const proto_recv = blk: {
            var t = obj_ty;
            if (!t.isBuiltin()) {
                const oi = self.module.types.get(t);
                if (oi == .optional) t = oi.optional.child;
            }
            if (!t.isBuiltin()) {
                const pi2 = self.module.types.get(t);
                if (pi2 == .pointer and self.getProtocolInfo(pi2.pointer.pointee) != null) t = pi2.pointer.pointee;
            }
            break :blk t;
        };
        if (self.getProtocolInfo(proto_recv)) |proto_info| {
            for (proto_info.methods) |m| {
                if (std.mem.eql(u8, m.name, fa.field)) return coerceDemands(self, m.param_types);
            }
        }
        // `*Protocol` receiver (borrowed view): same lookup through the
        // pointee.
        if (!obj_ty.isBuiltin()) {
            const oi = self.module.types.get(obj_ty);
            if (oi == .pointer) {
                if (self.getProtocolInfo(oi.pointer.pointee)) |proto_info| {
                    for (proto_info.methods) |m| {
                        if (std.mem.eql(u8, m.name, fa.field)) return coerceDemands(self, m.param_types);
                    }
                }
            }
        }
        // Optional-protocol receiver (`?GPU`): same as above but the
        // protocol type sits inside the optional's payload.
        if (!obj_ty.isBuiltin()) {
            const opt_info = self.module.types.get(obj_ty);
            if (opt_info == .optional) {
                if (self.getProtocolInfo(opt_info.optional.child)) |proto_info| {
                    for (proto_info.methods) |m| {
                        if (std.mem.eql(u8, m.name, fa.field)) return coerceDemands(self, m.param_types);
                    }
                }
            }
        }
        // A callable struct field is called as a value: pick up the callee's
        // param types from the field so each arg gets the right target_type
        // during lowering.
        switch (self.lookupField(obj_ty, fa.field)) {
            .hit, .private => |h| if (self.callableSigOf(h.ty)) |sig| return coerceDemands(self, sig.params),
            .missing => {},
        }
        // Runtime-class receiver (`@ObjcClass` / `@JniClass` / etc.):
        // resolve the method through the `extends =` chain.
        // Without this path, `target_type` for each arg falls back to
        // whatever `self.target_type` was on entry — typically the
        // enclosing fn's return type — which silently truncates `xx ptr`
        // casts inside e.g. a `BOOL`-returning method body.
        if (self.receiverRuntimeClass(obj_ty)) |fcd| {
            if (self.findRuntimeMethodInChain(fcd, fa.field)) |found| {
                const saved_fc = self.current_runtime_class;
                defer self.current_runtime_class = saved_fc;
                self.current_runtime_class = found.fcd;
                return runtimeMethodDemands(self, found.fcd, found.method);
            }
        }
        if (self.getStructTypeName(obj_ty)) |sname| {
            // Generic-instance method with binders of its own: the instance's
            // bindings seed them, the call's arguments supply the rest. Asked
            // before the plain-struct path because that one cannot see a method
            // an impl block registered under the TEMPLATE's name.
            if (self.genericInstanceMethod(sname, fa.field)) |gm| {
                if (gm.declaresOwnBinders()) {
                    const eff_args = self.alloc.alloc(*const Node, c.args.len + 1) catch return &.{};
                    eff_args[0] = fa.object;
                    for (c.args, 0..) |a, i| eff_args[i + 1] = a;
                    const all = instanceCalleeParamTypes(self, gm, eff_args);
                    return if (all.len > 0) all[1..] else &.{};
                }
            }
            // Plain nominal struct: resolve the selected author's signature,
            // with the receiver prepended for generic binding, then elide the
            // receiver slot from the user-argument target types.
            if (self.plainStructMethod(obj_ty, fa.field)) |method| {
                const eff_args = self.alloc.alloc(*const Node, c.args.len + 1) catch return &.{};
                eff_args[0] = fa.object;
                for (c.args, 0..) |a, i| eff_args[i + 1] = a;
                const all = astCalleeParamTypes(self, method.fd, eff_args);
                return if (all.len > 0) all[1..] else &.{};
            }
            if (!self.methodSetIsKnown(obj_ty)) {
                const qualified = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ sname, fa.field }) catch return &.{};
                // Try already-lowered functions first
                if (self.resolveFuncByName(qualified)) |fid| {
                    const func = &self.module.functions.items[@intFromEnum(fid)];
                    // Skip both `__sx_ctx` (if present) AND `self` param;
                    // caller args include neither.
                    const skip: usize = (if (func.has_implicit_ctx) @as(usize, 1) else 0) + 1;
                    if (func.params.len > skip) {
                        var demands = std.ArrayList(ParamDemand).empty;
                        for (func.params[skip..]) |p| {
                            demands.append(self.alloc, .{ .coerce = p.ty }) catch unreachable;
                        }
                        return demands.items;
                    }
                }
                // Try AST map (not yet lowered)
                if (self.program_index.lookup(.function, qualified)) |fd| {
                    if (fd.params.len > 0) {
                        // A generic method's params (`xs: []$T`) only have a
                        // meaning under this call site's bindings. Resolving them
                        // unbound INTERNS the poison (`[]unresolved`) into the
                        // TypeTable, where `resolveTypeCategoryTags`'s category
                        // scan later hands it to `anyToString`'s `case slice`
                        // arm and monomorphizes an uncompilable
                        // `slice_to_string__unresolved`. Bind first,
                        // receiver prepended so positions line up with
                        // `fd.params[0] = self`.
                        var eff_args = std.ArrayList(*const Node).empty;
                        defer eff_args.deinit(self.alloc);
                        eff_args.append(self.alloc, fa.object) catch unreachable;
                        for (c.args) |a| eff_args.append(self.alloc, a) catch unreachable;
                        const all = astCalleeParamTypes(self, fd, eff_args.items);
                        return if (all.len > 1) all[1..] else &.{};
                    }
                }
                // Generic-struct instance method param types: select the method
                // body via the instance's STAMPED author (CP-4), substituting the
                // instance's bindings so `T → concrete`. The param source-pin
                // follows the selected `fd` (its own `body.source_file`).
                if (self.genericInstanceMethod(sname, fa.field)) |gm| {
                    if (gm.fd.params.len > 0) {
                        var scope = generics_mod.installTypeBindings(self, gm.bindings);
                        defer scope.exit();
                        const saved_values = self.comptime_value_bindings;
                        defer self.comptime_value_bindings = saved_values;
                        self.comptime_value_bindings = gm.values;
                        var demands = std.ArrayList(ParamDemand).empty;
                        for (1..gm.fd.params.len) |i| {
                            demands.append(self.alloc, lower_bound.paramDemand(self, gm.fd, i)) catch unreachable;
                        }
                        return demands.items;
                    }
                }
            }
        }
        if (namedCalleeDecl(self, c, sel_author, qualified_selected, null, false)) |callee| {
            if (callee.receiver_params == 1) {
                var eff_args = std.ArrayList(*const Node).empty;
                defer eff_args.deinit(self.alloc);
                eff_args.append(self.alloc, fa.object) catch unreachable;
                for (c.args) |a| eff_args.append(self.alloc, a) catch unreachable;
                var amb = false;
                const fd = if (callee.fd.type_params.len > 0 and callee.fd.is_ufcs)
                    self.selectUfcsGenericByReceiver(fa.field, eff_args.items, &amb) orelse callee.fd
                else
                    callee.fd;
                const all = astCalleeParamTypes(self, fd, eff_args.items);
                if (!amb and all.len > 1 and receiverFits(self, obj_ty, all[0])) return all[1..];
            }
        }
        return &.{};
    }
    // Every other callee shape lowers as an expression, and a callable value
    // there wants the same argument demand a named one gets.
    if (c.callee.data != .identifier) {
        if (self.callableSigOf(self.inferExprType(c.callee))) |sig| return coerceDemands(self, sig.params);
        return &.{};
    }
    const bare_name = c.callee.data.identifier.name;
    // Callable VALUE bound in scope (`g := || …; g(args)`): type each arg
    // against the callee value's declared parameter types so a `?T` param wraps
    // the argument — without this the args lower with no target type and reach
    // `call_closure` unconverted (a concrete arg arrives as a bare payload that
    // reads ABSENT; `null` reaches a `{T,i1}` slot as a bare pointer → LLVM
    // verifier failure). A local value shadows a same-named function, so this
    // precedes the function-name resolution below.
    if (self.scope) |scope| {
        if (scope.lookup(bare_name)) |binding| {
            if (self.callableSigOf(binding.ty)) |sig| return coerceDemands(self, sig.params);
        }
    }
    const name = bareCalleeFnName(self, bare_name);

    // A genuine flat same-name collision must type this
    // call's args against the author the call resolver selected, not the
    // first-wins winner's params. lowering consumes the ONE author verdict
    // (`selectedFreeAuthor`, computed once in `lowerCall`) rather than
    // re-resolving the name, so arg lowering (implicit address-of, coercion)
    // matches the author actually dispatched — otherwise a `*T`-param shadow
    // gets a `T` value arg that is later bit-cast to a pointer (segfault). The
    // FuncId materializes into the SHARED verdict (once), so dispatch reuses
    // it. A non-collision call falls to the existing first-wins path below,
    // byte-for-byte.
    if (sel_author) |sf| {
        const fid = self.selectedFuncId(sf);
        const func = &self.module.functions.items[@intFromEnum(fid)];
        return coerceDemands(self, self.userParamTypes(func));
    }

    // A value-authored or ambiguous name has no callable declaration here, so
    // the name-keyed maps must not type its arguments — the same gate dispatch
    // applies, or the args coerce to a function the call never reaches.
    if (!author_declines) {
        // A named variadic tail's slots demand its ELEMENT type, which only the
        // declaration spells — the lowered signature carries the packed slice.
        if (self.program_index.lookup(.function, name)) |fd| {
            if (fd.params.len > 0 and fd.params[fd.params.len - 1].is_variadic)
                return astCalleeParamTypes(self, fd, c.args);
        }
        // Check declared functions
        if (self.resolveFuncByName(name)) |fid| {
            const func = &self.module.functions.items[@intFromEnum(fid)];
            return coerceDemands(self, self.userParamTypes(func));
        }

        // Check AST map for function signatures
        if (self.program_index.lookup(.function, name)) |fd| {
            return astCalleeParamTypes(self, fd, c.args);
        }
    }

    // A module global holding a callable value (quiet author-aware lookup —
    // param typing only; the call site diagnoses ambiguity / visibility).
    if (self.globalValueRef(bare_name)) |gi| {
        if (self.callableSigOf(gi.ty)) |sig| return coerceDemands(self, sig.params);
    }

    return &.{};
}

/// How lowering a call selects its callee by name: a free function's author,
/// a namespace member, or a module global that holds a callable value.
const CalleeSelection = struct {
    qualified: CallResolver.QualifiedCall,
    bare: Lowering.BareCallee,

    /// Null when the call names a namespace member that selects nothing.
    fn of(self: *Lowering, c: *const ast.Call) ?CalleeSelection {
        const resolver = self.callResolver();
        const qualified = resolver.classifyQualifiedCall(c);
        const bare: Lowering.BareCallee = switch (qualified) {
            .never_qualified, .value_receiver => resolver.selectedFreeAuthor(c),
            .type_prefix, .func, .callable_value => .none,
            .non_callable, .missing, .not_visible, .ambiguous => return null,
        };
        return .{ .qualified = qualified, .bare = bare };
    }

    fn author(sel: *CalleeSelection) ?*SelectedFunc {
        return switch (sel.bare) {
            .func => |*sf| sf,
            else => switch (sel.qualified) {
                .func => |*sf| sf,
                else => null,
            },
        };
    }

    fn callable(sel: CalleeSelection) ?GlobalInfo {
        return switch (sel.qualified) {
            .callable_value => |cv| cv.global,
            else => null,
        };
    }

    fn authorDeclines(sel: CalleeSelection) bool {
        return sel.bare == .ambiguous or sel.bare == .not_callable;
    }

    fn callee(sel: *CalleeSelection, self: *Lowering, c: *const ast.Call) ?NamedCallee {
        return namedCalleeDecl(self, c, sel.author(), sel.qualified == .func, sel.callable(), sel.authorDeclines());
    }
};

/// The declaration a call reaches, with the bindings of the generic struct
/// instance when it is a method of one.
pub const WrittenCallee = struct {
    fd: *const ast.FnDecl,
    instance: ?std.StringHashMap(TypeId) = null,
};

/// The declaration `c` calls, as lowering `c` selects it, read before or after
/// `c` lowers: a function, a ufcs function, a method or a callable nominal's
/// `call`. Null for a callee with no declaration: a closure or function-pointer
/// value, a builtin or a protocol method.
pub fn writtenCallee(self: *Lowering, c: *const ast.Call) ?WrittenCallee {
    if (c.callee.data == .field_access) {
        const fa = c.callee.data.field_access;
        if (self.callResolver().objectIsValue(fa.object)) {
            if (self.getStructTypeName(self.inferExprType(fa.object))) |sname| {
                if (self.genericInstanceMethod(sname, fa.field)) |gm| return .{ .fd = gm.fd, .instance = gm.bindings };
            }
        }
    }
    var sel = CalleeSelection.of(self, c) orelse return null;
    const callee = sel.callee(self, c) orelse return null;
    return .{ .fd = callee.fd };
}

/// The type of the parameter each written argument of `c` binds, as lowering
/// `c` resolves it, read before `c` lowers: null for an argument no parameter
/// types, and in place of the list when the callee resolves to no signature.
pub fn writtenParamTypes(self: *Lowering, c: *const ast.Call) ?[]const ?TypeId {
    var sel = CalleeSelection.of(self, c) orelse return null;
    const sel_author = sel.author();
    const qualified_callable = sel.callable();
    const author_declines = sel.authorDeclines();
    const callee = sel.callee(self, c);
    const off = if (callee) |nc| nc.receiver_params else 0;
    // Declaration order past the receiver. A pack or comptime call binds its
    // fixed parameters from the declaration. A shadowing author's come from its
    // declaration too, so reading them lowers no body.
    const demands: []const ParamDemand = demands: {
        if (callee) |nc| if (isPackFn(nc.fd) or hasComptimeParams(nc.fd)) {
            const fixed = self.alloc.alloc(ParamDemand, nc.fd.params.len -| off) catch unreachable;
            for (fixed, off..) |*d, i| d.* = if (Lowering.isPackParam(nc.fd.params[i])) .none else lower_bound.paramDemand(self, nc.fd, i);
            break :demands fixed;
        };
        if (c.callee.data == .identifier and sel.bare == .func) break :demands astCalleeParamTypes(self, sel.bare.func.decl, c.args);
        break :demands self.resolveCallParamTypes(c, sel_author, sel.qualified == .func, qualified_callable, author_declines);
    };
    if (callee == null and demands.len == 0) return null;
    const params = self.alloc.alloc(?TypeId, c.args.len) catch unreachable;
    @memset(params, null);
    var pos: usize = 0;
    for (c.args, params) |a, *param| switch (a.data) {
        .named_arg => |na| if (callee) |nc| for (nc.fd.params, 0..) |p, i| {
            if (i < off or !std.mem.eql(u8, p.name, na.name)) continue;
            if (i - off < demands.len) param.* = demands[i - off].coerceType();
            break;
        },
        .spread_expr => |se| pos += spreadArgWidth(self, se.operand) orelse 1,
        .trailing_block => {},
        else => {
            if (pos < demands.len) param.* = demands[pos].coerceType();
            pos += 1;
        },
    };
    return params;
}

/// The open set a method-call receiver of type `ty` names — the set itself, or the
/// set a `*P` receiver points at. Dispatch reads the slot through a pointer, so
/// both spellings reach the same routine.
fn openSetReceiver(self: *Lowering, ty: TypeId) ?TypeId {
    if (self.isOpenSet(ty)) return ty;
    if (ty.isBuiltin()) return null;
    const info = self.module.types.get(ty);
    if (info != .pointer) return null;
    return if (self.isOpenSet(info.pointer.pointee)) info.pointer.pointee else null;
}

/// The address of the slot to dispatch on. A `*P` receiver IS that address; an
/// lvalue set value is dispatched in place, so a method writing through `self`
/// writes the receiver's own storage. An rvalue has no storage, so it gets a
/// temporary — the value is about to be discarded either way.
fn openSetReceiverAddress(self: *Lowering, obj: Ref, obj_ty: TypeId, set_ty: TypeId, obj_node: *const Node) Ref {
    if (obj_ty != set_ty) return obj;
    return self.openSetSlotAddress(set_ty, obj, obj_node);
}
