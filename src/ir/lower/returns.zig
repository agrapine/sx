//! Return inference: the type a function returns when no annotation and no
//! call binding names it. A body is typed under its own root scope — its
//! parameters, a pack function's prefix parameters and elements, a lambda's
//! parameters and env fields — never under its caller's names.

const std = @import("std");
const ast = @import("../../ast.zig");
const Node = ast.Node;
const types = @import("../types.zig");
const inst_mod = @import("../inst.zig");
const instances = @import("../instances.zig");
const lower = @import("../lower.zig");
const lower_bound = @import("bound.zig");
const lower_closure = @import("closure.zig");
const lower_comptime = @import("comptime.zig");
const lower_decl = @import("decl.zig");
const lower_generic = @import("generic.zig");
const lower_juxtaposition = @import("juxtaposition.zig");
const lower_error = @import("error.zig");
const generics_mod = @import("../generics.zig");
const lower_stmt = @import("stmt.zig");
const program_index_mod = @import("../program_index.zig");

const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const Lowering = lower.Lowering;
const Scope = lower.Scope;

/// A body's inferred return: `void` for no value, the value's type for one,
/// the positional product for several. `untyped` names the value no type
/// could be given to (a lone `null`, or a value nothing types).
pub const Inferred = union(enum) {
    type: TypeId,
    untyped: ast.Span,
};

/// What a function's body answers for its return: the type, the value no type
/// could be given to, a binder in the written return no value binds, or the
/// type a binder bound to a piece nothing types leaves.
pub const Answer = union(enum) {
    type: TypeId,
    untyped: ast.Span,
    unbound: Unbound,
    recovered: Recovered,

    fn of(raw: Inferred) Answer {
        return switch (raw) {
            .type => |ty| .{ .type = ty },
            .untyped => |span| .{ .untyped = span },
        };
    }
};

/// A return binder no value binds, and what the body hands back: `void` for
/// no value.
pub const Unbound = struct {
    binder: []const u8,
    value: TypeId,
};

/// The return a binder bound to a piece of the value nothing types leaves:
/// the written return with that piece in the binder's place.
pub const Recovered = struct {
    binder: []const u8,
    type: TypeId,
};

/// A local template's type identifies its captured environment. Its call
/// arguments can change during recursion without changing that environment.
pub const Frame = struct {
    body: *const Node,
    template_type: ?TypeId,
    types_at_entry: usize,
    outer: ?*Frame,
    leans: bool = false,

    /// A caller can generate a different template at each recursive step.
    /// A repeated call that builds its own callee is still a cycle.
    fn formedBy(self: *const Frame) ?*const Node {
        const ty = self.template_type orelse return null;
        const caller = self.outer orelse return null;
        return if (ty.index() >= caller.types_at_entry) caller.body else null;
    }
};

/// The return of `body` typed under `root`. `tail_value` holds where the
/// signature demands a value — an arrow body, a bare `-> $R` binder — so with
/// no `return` value the body's tail is the value. Null for a recursive
/// call. Under `key`, an answer that leans on no unfinished one is kept
/// once the declared returns are being settled.
pub fn infer(self: *Lowering, body: *const Node, tail_value: bool, root: *Scope, key: ?instances.Key, sig: ?lower_closure.CallableSig, template_type: ?TypeId) ?Inferred {
    var frame = Frame{
        .body = body,
        .template_type = template_type,
        .types_at_entry = self.module.types.infos.items.len,
        .outer = self.inferring_returns,
    };
    var at = self.inferring_returns;
    while (at) |other| : (at = other.outer) {
        if (other.body != body) continue;
        if (other.template_type != template_type) {
            const caller = frame.formedBy() orelse continue;
            if (other.formedBy() != caller) continue;
        }
        leanOn(self, other);
        return null;
    }
    self.inferring_returns = &frame;
    defer self.inferring_returns = frame.outer;

    const saved_scope = self.scope;
    self.scope = root;
    defer self.scope = saved_scope;
    const saved_target = self.target_type;
    self.target_type = null;
    defer self.target_type = saved_target;

    var walk = Walk{ .l = self, .sig = sig };
    if (tail_value and body.data != .block) {
        walk.value(body);
    } else {
        walk.visit(body);
        if (tail_value and walk.values == 0) {
            const stmts = body.data.block.stmts;
            if (stmts.len > 0) walk.tail(stmts);
        }
    }
    const answer = walk.answer();
    if (key) |k| if (!frame.leans and self.returns_settled) {
        self.inferred_returns.put(instances.ownKey(self.alloc, k), answer) catch @panic("out of memory");
    };
    return answer;
}

/// Mark every inference running inside `in_progress` as leaning on it.
fn leanOn(self: *Lowering, in_progress: *const Frame) void {
    var at = self.inferring_returns;
    while (at) |frame| : (at = frame.outer) {
        if (frame == in_progress) return;
        frame.leans = true;
    }
}

/// The identity `fd`'s answer is kept under: its declaration, the type
/// bindings in force and an inline call's comptime arguments. None for a
/// body-local function, whose root reaches its declaring scope, and under a
/// runtime class, which `Self` resolves to.
fn declarationKey(self: *Lowering, fd: *const ast.FnDecl, arguments: *std.ArrayList(instances.Argument)) ?instances.Key {
    if (self.body_local_fns.contains(fd) or self.current_runtime_class != null) return null;
    const declaration = self.declIdOf(.{ .fn_decl = fd }) orelse return null;
    if (self.type_bindings) |*bindings| instances.appendBindings(self.alloc, arguments, bindings);
    appendInlineArguments(self, fd, arguments);
    return .{ .declaration = declaration, .arguments = arguments.items };
}

/// An inline call of a comptime function and the values its comptime
/// parameters bind there, which tell its instances apart.
pub const InlineCall = struct {
    fd: *const ast.FnDecl,
    arguments: []const instances.Argument,
    /// What each of `arguments` binds its parameter to.
    values: []const lower_comptime.ComptimeArgument,

    pub fn clone(call: InlineCall, alloc: std.mem.Allocator) InlineCall {
        const arguments = alloc.dupe(instances.Argument, call.arguments) catch @panic("out of memory");
        for (arguments) |*argument| switch (argument.*) {
            .string, .tree => |*bytes| bytes.* = alloc.dupe(u8, bytes.*) catch @panic("out of memory"),
            else => {},
        };
        return .{ .fd = call.fd, .arguments = arguments, .values = alloc.dupe(lower_comptime.ComptimeArgument, call.values) catch @panic("out of memory") };
    }

    pub fn deinit(call: InlineCall, alloc: std.mem.Allocator) void {
        for (call.arguments) |argument| switch (argument) {
            .string, .tree => |bytes| alloc.free(bytes),
            else => {},
        };
        alloc.free(call.arguments);
        alloc.free(call.values);
    }
};

/// The inline call `args` makes to `fd` as its lowering binds it: each
/// comptime parameter's value in `bound`, up to the first `bound` lacks.
pub fn boundInlineCall(self: *Lowering, fd: *const ast.FnDecl, args: []const *const Node, bound: std.StringHashMap(lower_comptime.ComptimeArgument)) InlineCall {
    var call = InlineCallBuilder{ .l = self, .fd = fd };
    var params = ComptimeParams.of(self, fd, args);
    while (params.next()) |at| {
        if (!call.add(bound.get(fd.params[at.param].name) orelse break)) break;
    }
    return call.finish();
}

/// The inline call `args` makes to `fd` as its call types: each comptime
/// argument's value read in the caller's frame as its lowering reads it, up to
/// the first the lowering refuses. `callee` holds the bindings `fd`'s binders
/// take from the call.
pub fn typedInlineCall(self: *Lowering, fd: *const ast.FnDecl, args: []const *const Node, callee: std.StringHashMap(TypeId)) InlineCall {
    var call = InlineCallBuilder{ .l = self, .fd = fd };
    var params = ComptimeParams.of(self, fd, args);
    while (params.next()) |at| {
        const value = lower_comptime.argumentBinding(self, fd, &fd.params[at.param], args[at.arg], callee) orelse break;
        if (!call.add(value)) break;
    }
    return call.finish();
}

const InlineCallBuilder = struct {
    l: *Lowering,
    fd: *const ast.FnDecl,
    arguments: std.ArrayList(instances.Argument) = .empty,
    values: std.ArrayList(lower_comptime.ComptimeArgument) = .empty,

    /// Append what `value` binds. A payload variant with no value at compile
    /// time keys as `runtime`: the body cannot read it at compile time, so it
    /// tells no two calls apart. False for a literal no argument spells.
    fn add(b: *InlineCallBuilder, value: lower_comptime.ComptimeArgument) bool {
        const argument: instances.Argument = switch (value) {
            .node => |literal| valueArgument(b.l, literal) orelse return false,
            .runtime => .runtime,
        };
        b.arguments.append(b.l.alloc, argument) catch @panic("out of memory");
        b.values.append(b.l.alloc, value) catch @panic("out of memory");
        return true;
    }

    fn finish(b: *InlineCallBuilder) InlineCall {
        return .{
            .fd = b.fd,
            .arguments = b.arguments.toOwnedSlice(b.l.alloc) catch @panic("out of memory"),
            .values = b.values.toOwnedSlice(b.l.alloc) catch @panic("out of memory"),
        };
    }
};

/// The argument the value the literal tree `literal` spells keys as: a string
/// as its bytes, a scalar as `instances.Argument.literal` spells it, and any
/// other tree as its rendering.
fn valueArgument(self: *Lowering, literal: *const Node) ?instances.Argument {
    if (literal.data == .string_literal)
        return .{ .string = self.alloc.dupe(u8, self.stringLiteralBytes(literal.data.string_literal)) catch @panic("out of memory") };
    if (instances.Argument.literal(literal)) |argument| return argument;
    // A template keys as its alias, one per declaration.
    if (literal.data == .identifier) if (self.template_aliases.contains(literal.data.identifier.name))
        return .{ .tree = self.alloc.dupe(u8, literal.data.identifier.name) catch @panic("out of memory") };
    var text = std.ArrayList(u8).empty;
    if (!renderLiteral(self, literal, &text)) {
        text.deinit(self.alloc);
        return null;
    }
    return .{ .tree = text.toOwnedSlice(self.alloc) catch @panic("out of memory") };
}

/// Write the literal tree `node` to `out`, each part delimited by its length
/// or its kind. False for a node that is no literal tree.
fn renderLiteral(self: *Lowering, node: *const Node, out: *std.ArrayList(u8)) bool {
    switch (node.data) {
        .string_literal => |lit| {
            const bytes = self.stringLiteralBytes(lit);
            out.print(self.alloc, "s{d}:{s}", .{ bytes.len, bytes }) catch @panic("out of memory");
        },
        .int_literal => |v| out.print(self.alloc, "i{d};", .{v.value}) catch @panic("out of memory"),
        .char_literal => |v| out.print(self.alloc, "c{d};", .{v.value}) catch @panic("out of memory"),
        .bool_literal => |v| out.print(self.alloc, "b{d};", .{@intFromBool(v.value)}) catch @panic("out of memory"),
        .float_literal => |v| out.print(self.alloc, "f{x};", .{@as(u64, @bitCast(v.value))}) catch @panic("out of memory"),
        .null_literal => out.appendSlice(self.alloc, "n;") catch @panic("out of memory"),
        .enum_literal => |e| out.print(self.alloc, ".{d}:{s}", .{ e.name.len, e.name }) catch @panic("out of memory"),
        .call => |call| {
            if (call.callee.data != .enum_literal) return false;
            const name = call.callee.data.enum_literal.name;
            out.print(self.alloc, ".{d}:{s}({d}:", .{ name.len, name, call.args.len }) catch @panic("out of memory");
            for (call.args) |arg| if (!renderLiteral(self, arg, out)) return false;
        },
        .struct_literal => |sl| {
            if (sl.struct_name != null or sl.type_expr != null or sl.init_block != null) return false;
            out.print(self.alloc, "{{{d}:", .{sl.field_inits.len}) catch @panic("out of memory");
            for (sl.field_inits) |field| {
                const name = field.name orelse "";
                out.print(self.alloc, "{d}:{s}=", .{ name.len, name }) catch @panic("out of memory");
                if (!renderLiteral(self, field.value, out)) return false;
            }
        },
        .array_literal => |al| {
            if (al.type_expr != null) return false;
            out.print(self.alloc, "[{d}:", .{al.elements.len}) catch @panic("out of memory");
            for (al.elements) |element| if (!renderLiteral(self, element, out)) return false;
        },
        else => return false,
    }
    return true;
}

/// `fd`'s comptime value parameters in order, each with the position of the
/// call argument it takes: a type slot takes one only when the call spells its
/// types, and a variadic parameter, or one the call leaves to its default,
/// ends them.
pub const ComptimeParams = struct {
    l: *Lowering,
    fd: *const ast.FnDecl,
    arg_count: ?usize,
    explicit: bool,
    param: usize = 0,
    arg: usize = 0,

    pub fn of(l: *Lowering, fd: *const ast.FnDecl, args: ?[]const *const Node) ComptimeParams {
        return .{
            .l = l,
            .fd = fd,
            .arg_count = if (args) |a| a.len else null,
            .explicit = if (args) |a| l.genericResolver().typesPassedExplicitly(fd, a) else false,
        };
    }

    pub fn next(it: *ComptimeParams) ?struct { param: usize, arg: usize } {
        const resolver = it.l.genericResolver();
        while (it.param < it.fd.params.len) {
            const p = &it.fd.params[it.param];
            const index = it.param;
            it.param += 1;
            if (resolver.declaresTypeSlot(it.fd, p)) {
                if (it.explicit) it.arg += 1;
                continue;
            }
            if (p.is_variadic) return null;
            if (it.arg_count) |n| if (it.arg >= n) return null;
            const arg = it.arg;
            it.arg += 1;
            if (p.is_comptime) return .{ .param = index, .arg = arg };
        }
        return null;
    }
};

fn appendInlineArguments(self: *Lowering, fd: *const ast.FnDecl, arguments: *std.ArrayList(instances.Argument)) void {
    const call = self.inline_call orelse return;
    if (call.fd != fd) return;
    arguments.appendSlice(self.alloc, call.arguments) catch @panic("out of memory");
}

/// The number the function instance `key` forms its literals under.
pub fn instanceOwner(self: *Lowering, key: instances.Key) u32 {
    if (self.instance_owners.get(key)) |n| return n;
    const n: u32 = @intCast(self.instance_owners.count());
    self.instance_owners.put(instances.ownKey(self.alloc, key), n) catch @panic("out of memory");
    return n;
}

/// The instance `fd`'s body forms its literals under: its declaration and,
/// for a generic or body-local one, the type bindings in force, and for an
/// inline call the comptime arguments it takes. Null for a declaration the
/// index does not hold. Only call inputs identify the instance. Its inferred
/// return can itself be a literal of this instance.
pub fn formingInstance(self: *Lowering, fd: *const ast.FnDecl) ?u32 {
    const declaration = self.declIdOf(.{ .fn_decl = fd }) orelse return null;
    var arguments = std.ArrayList(instances.Argument).empty;
    defer arguments.deinit(self.alloc);
    if (fd.type_params.len > 0 or self.body_local_fns.contains(fd)) {
        if (self.type_bindings) |*bindings| instances.appendBindings(self.alloc, &arguments, bindings);
    }
    appendInlineArguments(self, fd, &arguments);
    return instanceOwner(self, .{ .declaration = declaration, .arguments = arguments.items });
}

const Walk = struct {
    l: *Lowering,
    /// The signature a return-position callable binder types each value under.
    sig: ?lower_closure.CallableSig = null,
    values: usize = 0,
    /// The typed value the answer met last, and the type met so far.
    met: ?*const Node = null,
    ty: ?TypeId = null,
    null_span: ?ast.Span = null,
    untyped_span: ?ast.Span = null,

    /// Visit `node`'s returns, each statement's names bound for the
    /// statements after it and each capture for its body. A function or a
    /// compile-time evaluation `node` holds owns the returns written in it.
    fn visit(w: *Walk, node: *const Node) void {
        switch (node.data) {
            .return_expr => |rs| if (rs.value) |v| {
                w.value(v);
                w.visit(v);
            },
            .block => |blk| {
                var locals = Locals.openBlock(w.l, blk.stmts);
                defer locals.close();
                for (blk.stmts) |s| {
                    w.visit(s);
                    locals.bind(s);
                }
            },
            .if_expr => |ie| {
                w.visit(ie.condition);
                if (ie.binding_name) |name| {
                    var locals = Locals.open(w.l);
                    defer locals.close();
                    locals.bindPayload(name, ie.condition);
                    w.visit(ie.then_branch);
                } else w.visit(ie.then_branch);
                if (ie.else_branch) |eb| w.visit(eb);
            },
            .while_expr => |we| {
                w.visit(we.condition);
                var locals = Locals.open(w.l);
                defer locals.close();
                if (we.binding_name) |name| locals.bindPayload(name, we.condition);
                w.visit(we.body);
            },
            .for_expr => |*fe| {
                w.operands([]ast.ForIterable, fe.iterables);
                var locals = Locals.open(w.l);
                defer locals.close();
                locals.bindCaptures(fe);
                w.visit(fe.body);
            },
            .match_expr => |*me| {
                w.visit(me.subject);
                if (w.l.isStaticMatch(me)) if (w.l.selectInlineMatch(me)) |sel| switch (sel) {
                    .body => |arm_body| return w.visit(arm_body),
                    .bound => |arm| {
                        const bindings = arm.enter(w.l);
                        defer bindings.leave();
                        return w.visit(arm.body);
                    },
                    .none_matched, .refused => return,
                };
                const subject_ty = lower_generic.matchSubjectType(w.l, me);
                for (me.arms) |arm| {
                    var locals = Locals.open(w.l);
                    defer locals.close();
                    locals.bindArmCapture(subject_ty, &arm);
                    w.visit(arm.body);
                }
            },
            .catch_expr => |*ce| {
                w.visit(ce.operand);
                var locals = Locals.open(w.l);
                defer locals.close();
                locals.bindCaught(ce);
                w.visit(ce.body);
            },
            .lambda => |lam| for (lam.env) |field| w.visit(field.value),
            .juxtaposition => |jx| {
                w.visit(jx.expr);
                // A trailing block is a function's body; an aggregate's
                // brace group is its field values.
                if (lower_juxtaposition.constructs(w.l, jx.expr)) w.visit(jx.block);
                if (jx.init_block) |block| w.visit(block);
            },
            .fn_decl, .comptime_expr, .insert_expr => {},
            inline else => |payload| w.operands(@TypeOf(payload), payload),
        }
    }

    /// Visit each node `v` holds.
    fn operands(w: *Walk, comptime T: type, v: T) void {
        if (comptime !ast.holdsNode(T)) return;
        switch (@typeInfo(T)) {
            .pointer => |p| switch (p.size) {
                .one => w.visit(v),
                .slice => for (v) |element| w.operands(p.child, element),
                else => {},
            },
            .optional => |o| if (v) |inner| w.operands(o.child, inner),
            .@"struct" => |s| inline for (s.fields) |f| w.operands(f.type, @field(v, f.name)),
            .@"union" => switch (v) {
                inline else => |payload| w.operands(@TypeOf(payload), payload),
            },
            else => {},
        }
    }

    /// Meet the last of `stmts` as the value, with the names the statements
    /// before it bind in scope.
    fn tail(w: *Walk, stmts: []const *Node) void {
        var locals = Locals.openBlock(w.l, stmts);
        defer locals.close();
        for (stmts[0 .. stmts.len - 1]) |s| locals.bind(s);
        w.value(stmts[stmts.len - 1]);
    }

    fn value(w: *Walk, v: *const Node) void {
        w.values += 1;
        if (v.data == .null_literal) {
            if (w.null_span == null) w.null_span = v.span;
            return;
        }
        const saved_sig = w.l.lambda_sig_target;
        w.l.lambda_sig_target = w.sig;
        const ty = w.l.inferExprType(v);
        w.l.lambda_sig_target = saved_sig;
        if (ty == .noreturn) return;
        if (ty == .unresolved) {
            if (w.untyped_span == null) w.untyped_span = v.span;
            return;
        }
        if (w.ty) |prev| {
            w.ty = w.l.meetValueArms(w.met.?, prev, v, ty) orelse prev;
        } else w.ty = ty;
        w.met = v;
    }

    fn answer(w: *const Walk) Inferred {
        if (w.ty) |ty| {
            if (w.null_span == null) return .{ .type = ty };
            if (ty == .void) return .{ .untyped = w.null_span.? };
            if (!ty.isBuiltin() and w.l.module.types.get(ty) == .optional) return .{ .type = ty };
            return .{ .type = w.l.module.types.optionalOf(ty) };
        }
        if (w.null_span) |span| return .{ .untyped = span };
        if (w.untyped_span) |span| return .{ .untyped = span };
        return .{ .type = .void };
    }
};

/// The names a run of statements binds, for typing what follows them. Each
/// binding statement opens a scope of its own over the one before it, and each
/// name aliases what it is declared from, typed under the scope in force at its
/// declaration (`Binding.alias_scope`), so a name types only when a value
/// reaches it and a shadowing name reads the one it shadows.
pub const Locals = struct {
    l: *Lowering,
    /// The scope in force at `open`, restored by `close`.
    saved: ?*Scope,
    scopes: std.ArrayList(*Scope) = .empty,
    /// The alias nodes the bindings own.
    nodes: std.ArrayList(*Node) = .empty,
    /// The local types the block declares, which each of its type declarations
    /// sees whether or not it is declared yet.
    block_types: ?*const lower.LocalTypes = null,

    pub fn open(l: *Lowering) Locals {
        return .{ .l = l, .saved = l.scope };
    }

    /// Open the names a block's statements bind, its local types declared
    /// before any statement as the block's lowering declares them.
    pub fn openBlock(l: *Lowering, stmts: []const *Node) Locals {
        var locals = open(l);
        const s = locals.push();
        lower_stmt.declareLocalTypes(l, stmts);
        locals.block_types = &s.block_types;
        return locals;
    }

    /// Restore the scope in force at `open` and free every scope and node
    /// opened since.
    pub fn close(self: *Locals) void {
        self.l.scope = self.saved;
        for (self.scopes.items) |s| {
            s.deinit();
            self.l.alloc.destroy(s);
        }
        self.scopes.deinit(self.l.alloc);
        for (self.nodes.items) |n| self.l.alloc.destroy(n);
        self.nodes.deinit(self.l.alloc);
    }

    /// A new scope over the one in force, made the one in force.
    fn push(self: *Locals) *Scope {
        const s = self.l.alloc.create(Scope) catch @panic("out of memory");
        s.* = Scope.init(self.l.alloc, self.l.scope, &self.l.next_binding_id);
        self.scopes.append(self.l.alloc, s) catch @panic("out of memory");
        self.l.scope = s;
        return s;
    }

    /// A node a binding aliases, owned until `close`.
    fn node(self: *Locals, span: ast.Span, data: Node.Data) *Node {
        const n = self.l.alloc.create(Node) catch @panic("out of memory");
        n.* = .{ .span = span, .data = data };
        self.nodes.append(self.l.alloc, n) catch @panic("out of memory");
        return n;
    }

    /// Bind `name` to `of`, typed under the scope in force here.
    fn alias(self: *Locals, name: []const u8, of: *Node, extra: Lazy) void {
        const declared_in = self.l.scope;
        self.push().put(name, .{
            .ref = Ref.none,
            .ty = .unresolved,
            .is_alloca = false,
            .is_ref_capture = extra.by_ref,
            .alias_node = of,
            .alias_scope = declared_in,
            .constant_of = if (extra.origin == .local_const) of else null,
            .constant_scope = if (extra.origin == .local_const) declared_in else null,
            .origin = extra.origin,
            .untyped = extra.untyped,
        });
    }

    /// What an aliasing binding records besides its node.
    const Lazy = struct {
        by_ref: bool = false,
        origin: lower.Binding.Origin = .other,
        untyped: ?program_index_mod.Untyped = null,
    };

    /// `of` read at `annotation` when one is written.
    fn annotated(self: *Locals, span: ast.Span, of: ?*Node, annotation: ?*Node) ?*Node {
        const t = annotation orelse return of;
        if (t.data == .array_type_expr and t.data.array_type_expr.length == null) {
            const mute = Lowering.Mute.enter(self.l);
            defer mute.restore();
            const ty = self.l.resolveDeclTypeAnnotation(t, of);
            if (!ty.isBuiltin() and self.l.module.types.get(ty) == .array) {
                const at = t.data.array_type_expr;
                const len_node = self.node(t.span, .{ .int_literal = .{ .value = self.l.module.types.get(ty).array.length } });
                const concrete = self.node(t.span, .{ .array_type_expr = .{ .length = len_node, .element_type = at.element_type, .sentinel = at.sentinel } });
                return self.node(span, .{ .cast_expr = .{ .operand = of orelse concrete, .type_expr = concrete, .is_checked = false } });
            }
            return null;
        }
        return self.node(span, .{ .cast_expr = .{ .operand = of orelse t, .type_expr = t, .is_checked = false } });
    }

    /// Bind what `stmt` declares for the statements after it.
    pub fn bind(self: *Locals, stmt: *Node) void {
        switch (stmt.data) {
            .fn_decl => |*fd| self.bindFn(fd.name, fd),
            .struct_decl, .enum_decl, .union_decl, .error_set_decl => self.bindType(stmt.data.declName().?, stmt),
            .var_decl => |vd| {
                const of = self.annotated(stmt.span, vd.value, vd.type_annotation) orelse {
                    if (vd.type_annotation != null) self.push().put(vd.name, .{ .ref = Ref.none, .ty = .unresolved, .is_alloca = false });
                    return;
                };
                self.alias(vd.name, of, .{});
            },
            .const_decl => |cd| {
                switch (cd.value.data) {
                    .fn_decl => return self.bindFn(cd.name, &cd.value.data.fn_decl),
                    .struct_decl, .enum_decl, .union_decl, .error_set_decl => return self.bindType(cd.name, cd.value),
                    else => {},
                }
                const untyped = if (cd.type_annotation == null) program_index_mod.untypedConst(cd.value, self.l) else null;
                const of = self.annotated(stmt.span, cd.value, cd.type_annotation) orelse {
                    self.push().put(cd.name, .{ .ref = Ref.none, .ty = .unresolved, .is_alloca = false, .origin = .local_const });
                    return;
                };
                self.alias(cd.name, of, .{ .origin = .local_const, .untyped = untyped });
            },
            .destructure_decl => |dd| {
                const declared_in = self.l.scope;
                const s = self.push();
                for (dd.names, 0..) |name, i| {
                    if (std.mem.eql(u8, name, "_")) continue;
                    s.put(name, .{ .ref = Ref.none, .ty = .unresolved, .is_alloca = false, .alias_node = dd.value, .alias_scope = declared_in, .alias_element = @intCast(i) });
                }
            },
            else => {},
        }
    }

    /// Declare the body-local function `fd` as `name` for the body forming it,
    /// the function that body's lowering declares, which a compile-time
    /// evaluation the inference runs calls.
    fn bindFn(self: *Locals, name: []const u8, fd: *const ast.FnDecl) void {
        _ = self.push();
        _ = lower_stmt.declareBodyLocalFn(self.l, name, fd);
    }

    /// Declare the local type `written` declares as `name` for the body
    /// forming it, the type that body's lowering declares.
    fn bindType(self: *Locals, name: []const u8, written: *const Node) void {
        const s = self.push();
        if (self.block_types) |declared| {
            s.block_types.deinit();
            s.block_types = declared.clone() catch @panic("out of memory");
        }
        lower_stmt.declareBodyLocalType(self.l, name, written);
    }

    /// Bind `name` to the payload of the optional `of` (`if v := o`,
    /// `while v := o`).
    pub fn bindPayload(self: *Locals, name: []const u8, of: *Node) void {
        self.alias(name, self.node(of.span, .{ .force_unwrap = .{ .operand = of } }), .{});
    }

    /// Bind a `for`'s captures: a range position as `i64`, an element as the
    /// first element of its iterable or its annotation, `*x` as a pointer to it.
    pub fn bindCaptures(self: *Locals, fe: *const ast.ForExpr) void {
        for (fe.captures, 0..) |cap, i| {
            if (i >= fe.iterables.len) break;
            const it = fe.iterables[i];
            if (it.is_range) {
                self.push().put(cap.name, .{ .ref = Ref.none, .ty = .i64, .is_alloca = false, .origin = .range_index });
                continue;
            }
            const zero = self.node(it.expr.span, .{ .int_literal = .{ .value = 0 } });
            const element = self.node(it.expr.span, .{ .index_expr = .{ .object = it.expr, .index = zero } });
            const of = self.annotated(it.expr.span, element, cap.type_annotation) orelse {
                self.push().put(cap.name, .{ .ref = Ref.none, .ty = .unresolved, .is_alloca = false, .origin = .for_element });
                continue;
            };
            self.alias(cap.name, of, .{ .by_ref = cap.by_ref, .origin = .for_element });
        }
    }

    /// Bind a `catch`'s error at the channel its handler takes.
    pub fn bindCaught(self: *Locals, ce: *const ast.CatchExpr) void {
        const name = ce.binding orelse return;
        const channel = lower_error.caughtChannel(self.l, ce) orelse TypeId.unresolved;
        self.push().put(name, .{ .ref = Ref.none, .ty = channel, .is_alloca = false, .origin = .catch_err });
    }

    /// Bind a match arm's capture at the type the subject's arm captures.
    pub fn bindArmCapture(self: *Locals, subject_ty: TypeId, arm: *const ast.MatchArm) void {
        const name = arm.capture orelse return;
        const ty = lower_generic.matchCaptureType(self.l, subject_ty, arm.pattern) orelse return;
        self.push().put(name, .{ .ref = Ref.none, .ty = ty, .is_alloca = false, .origin = .match_payload });
    }
};

/// The type `binding` reads as. An aliasing binding types its node, under the
/// scope it was declared in when it records one; a destructure target as its
/// element, and a `*x` capture as a pointer to what it aliases. A binding that
/// records its scope keeps the type it reads as, so each name types once.
pub fn bindingType(self: *Lowering, binding: *lower.Binding) TypeId {
    const of = binding.alias_node orelse return binding.ty;
    const declared_in = binding.alias_scope;
    const element = binding.alias_element;
    const by_ref = binding.is_ref_capture;
    const ty = blk: {
        const saved = self.scope;
        defer self.scope = saved;
        if (declared_in) |s| self.scope = s;
        const ty = self.inferExprType(of);
        if (element) |i| break :blk elementType(self, ty, i);
        if (by_ref and ty != .unresolved) break :blk self.module.types.ptrTo(ty);
        break :blk ty;
    };
    if (declared_in != null) {
        binding.ty = ty;
        binding.alias_node = null;
        binding.alias_scope = null;
        binding.alias_element = null;
    }
    return ty;
}

/// The type a destructure binds at position `i` of a value of type `ty`: a
/// struct's field, a failable's value slot or its error.
fn elementType(self: *Lowering, ty: TypeId, i: u32) TypeId {
    if (ty.isBuiltin()) return .unresolved;
    switch (self.module.types.get(ty)) {
        .@"struct" => |st| return if (i < st.fields.len) st.fields[i].ty else .unresolved,
        .failable => |f| {
            const n_vals = self.module.types.failableValueSlotCount(f);
            if (i < n_vals) return self.module.types.failableValueSlotType(f, i);
            return if (i == n_vals) f.err else .unresolved;
        },
        else => return .unresolved,
    }
}

/// The type of the last of `stmts`, with the names the statements before it
/// bind in scope.
pub fn tailType(self: *Lowering, stmts: []const *Node) TypeId {
    var locals = Locals.openBlock(self, stmts);
    defer locals.close();
    for (stmts[0 .. stmts.len - 1]) |s| locals.bind(s);
    return self.inferExprType(stmts[stmts.len - 1]);
}

/// The scope a declaration's root sits in: none for a module-level function or
/// an instance, the declaring scope behind a nested-function boundary for a
/// body-local one.
fn declarationParent(self: *Lowering, fd: *const ast.FnDecl) ?*Scope {
    if (!self.body_local_fns.contains(fd)) return null;
    if (lower_comptime.declaringScope(self, fd)) |scope| return scope;
    return self.scope;
}

fn localTemplateType(self: *Lowering, fd: *const ast.FnDecl, parent: ?*Scope) ?TypeId {
    const scope = parent orelse return null;
    const name = scope.fn_names.get(fd.name) orelse return null;
    const env = self.local_templates.get(name) orelse return null;
    return env.ty;
}

/// `fd`'s inferred return, typed under its own root: each value parameter at
/// its declared type, a comptime value parameter at its annotation, a
/// synthesized protocol default's receiver at the conformer registered for it.
pub fn ofDeclaration(self: *Lowering, fd: *const ast.FnDecl) ?Answer {
    const answer = shapeAnswer(self, fd, ofBody(self, fd) orelse return null);
    // A return-position callable binder names a callable: a body handing back
    // none answers nothing.
    if (answer == .type and answer.type == .void and lower_decl.callableReturnBinder(self, fd) != null) return .{ .untyped = fd.body.span };
    return answer;
}

fn ofBody(self: *Lowering, fd: *const ast.FnDecl) ?Inferred {
    if (fd.body.data == .intrinsic_expr) return .{ .type = .void };
    const saved_call = self.inline_call;
    self.inline_call = callReadBy(self, fd);
    defer self.inline_call = saved_call;
    var arguments = std.ArrayList(instances.Argument).empty;
    defer arguments.deinit(self.alloc);
    const key = declarationKey(self, fd, &arguments);
    if (key) |k| if (self.inferred_returns.get(k)) |answer| return answer;
    const saved_decl = self.inferring_decl;
    const saved_use = self.open_binder_use;
    const open = openReturn(self, fd) != null;
    self.inferring_decl = if (open) fd else null;
    self.open_binder_use = null;
    defer {
        self.inferring_decl = saved_decl;
        self.open_binder_use = saved_use;
    }
    const saved_context = self.lexicalContext();
    defer self.restoreLexicalContext(saved_context);
    self.setFunctionContext(fd);
    const parent = declarationParent(self, fd);
    var root = Scope.init(self.alloc, parent, &self.next_binding_id);
    defer root.deinit();
    if (parent != null) root.boundary = .nested_fn;
    for (fd.params, 0..) |p, i| {
        if (p.is_variadic or p.is_pack) continue;
        if (p.type_expr.data == .inferred_type) continue;
        const pty = if (i == 0) self.protocol_impl_receiver_types.get(fd) orelse self.resolveTypeWithBindings(p.type_expr) else self.resolveTypeWithBindings(p.type_expr);
        root.put(p.name, .{ .ref = Ref.fromIndex(@intCast(i)), .ty = pty, .is_alloca = false });
    }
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
    const saved_forming = self.forming_instance;
    self.forming_instance = if (fd.type_params.len > 0 and key != null)
        instanceOwner(self, key.?)
    else
        formingInstance(self, fd);
    defer self.forming_instance = saved_forming;
    const binder = lower_decl.callableReturnBinder(self, fd);
    const sig = if (binder) |b| self.boundCallableSig(b) else null;
    const answer = infer(self, fd.body, fd.is_arrow or binder != null or open, &root, key, sig, localTemplateType(self, fd, parent));
    if (answer) |a| if (a == .untyped) if (self.open_binder_use) |use| refuseCircularBinder(self, fd, use);
    return answer;
}

/// Whether the type position `node` names an open binder of the return being
/// inferred. The binder takes its type from the values the body hands back,
/// so a value typed through it types nothing while they are inferred; the
/// first such position is kept for the report when no other value types the
/// return.
pub fn namesOpenBinder(self: *Lowering, node: *const Node) bool {
    const fd = self.inferring_decl.?;
    const name = switch (node.data) {
        .type_expr => |te| te.name,
        .identifier => |id| id.name,
        else => return false,
    };
    const rtn = openReturn(self, fd) orelse return false;
    const binder = if (rtn.data == .type_expr) rtn else blk: {
        var binders = std.ArrayList(*const Node).empty;
        defer binders.deinit(self.alloc);
        _ = openBinder(self, fd, rtn, &binders);
        for (binders.items) |b| if (std.mem.eql(u8, b.data.type_expr.name, name)) break :blk b;
        return false;
    };
    if (binder == node or !std.mem.eql(u8, binder.data.type_expr.name, name)) return false;
    if (self.open_binder_use == null) self.open_binder_use = node;
    return true;
}

fn refuseCircularBinder(self: *Lowering, fd: *const ast.FnDecl, use: *const Node) void {
    const d = self.diagnostics orelse return;
    const name = switch (use.data) {
        .type_expr => |te| te.name,
        .identifier => |id| id.name,
        else => unreachable,
    };
    const id = d.addFmtId(.err, use.span, "'{s}' is the return type of '{s}', which takes its type from the values the body hands back, and each of them reads '{s}' for its type", .{ name, fd.name, name });
    d.addHelpFmt(id, use.span, null, "hand back a value whose type does not name '{s}', or write the return type", .{name});
}

/// The inline call whose comptime parameters `fd`'s body reads: a call to
/// `fd`, or the call a body-local `fd` is written in. Another function's body
/// reads none.
fn callReadBy(self: *Lowering, fd: *const ast.FnDecl) ?InlineCall {
    const call = self.inline_call orelse return null;
    if (call.fd == fd or self.body_local_fns.contains(fd)) return call;
    return null;
}

/// `fd`'s written return when it holds a binder no parameter introduces and
/// the bindings in force leave unbound (`-> $R`, `-> ?$R`, `-> ($A, $B)`),
/// other than a return-position callable binder: the value the body hands
/// back binds it.
pub fn openReturn(self: *Lowering, fd: *const ast.FnDecl) ?*const Node {
    const rtn = fd.return_type orelse return null;
    if (Lowering.callableBound(rtn) != null) return null;
    _ = openBinder(self, fd, rtn, null) orelse return null;
    return rtn;
}

/// The first binder `node`, a return type of `fd`, holds that no parameter
/// introduces and the bindings in force leave unbound; each of them is
/// appended to `all` when it is given.
fn openBinder(self: *Lowering, fd: *const ast.FnDecl, node: *const Node, all: ?*std.ArrayList(*const Node)) ?*const Node {
    switch (node.data) {
        .type_expr => |te| {
            if (!te.is_generic) return null;
            for (fd.type_params) |tp| if (std.mem.eql(u8, tp.name, te.name)) return null;
            if (!lower_decl.bodyBindsReturnBinder(self, fd, te.name))
                if (self.type_bindings) |bindings| if (bindings.get(te.name)) |ty| if (ty != .unresolved) return null;
            if (self.comptime_value_bindings) |values| if (values.contains(te.name)) return null;
            if (all) |list| list.append(self.alloc, node) catch @panic("out of memory");
            return node;
        },
        .pointer_type_expr => |pte| return openBinder(self, fd, pte.pointee_type, all),
        .many_pointer_type_expr => |mpte| return openBinder(self, fd, mpte.element_type, all),
        .slice_type_expr => |ste| return openBinder(self, fd, ste.element_type, all),
        .array_type_expr => |ate| return openBinder(self, fd, ate.element_type, all),
        .optional_type_expr => |ote| return openBinder(self, fd, ote.inner_type, all),
        .parameterized_type_expr => |pte| return openBinderIn(self, fd, pte.args, all),
        .tuple_type_expr => |tte| return openBinderIn(self, fd, tte.field_types, all),
        .return_type_expr => |rte| return openBinderIn(self, fd, rte.field_types, all),
        .closure_type_expr => |cte| return openBinderOfSignature(self, fd, cte.param_types, cte.return_type, all),
        .function_type_expr => |fte| return openBinderOfSignature(self, fd, fte.param_types, fte.return_type, all),
        else => return null,
    }
}

fn openBinderIn(self: *Lowering, fd: *const ast.FnDecl, nodes: []const *Node, all: ?*std.ArrayList(*const Node)) ?*const Node {
    var first: ?*const Node = null;
    for (nodes) |n| if (openBinder(self, fd, n, all)) |b| {
        if (all == null) return b;
        first = first orelse b;
    };
    return first;
}

fn openBinderOfSignature(self: *Lowering, fd: *const ast.FnDecl, params: []const *Node, ret: ?*Node, all: ?*std.ArrayList(*const Node)) ?*const Node {
    const in_params = openBinderIn(self, fd, params, all);
    if (in_params != null and all == null) return in_params;
    const in_return = if (ret) |rt| openBinder(self, fd, rt, all) else null;
    return in_params orelse in_return;
}

/// `raw`, what `fd`'s body hands back, read through `fd`'s written return:
/// each open binder takes what unifying the return with the value binds it to,
/// so `-> ?$R` over an `i64` is `?i64`, and a bare `-> $R` is the value. A
/// binder that meets a piece nothing types takes it, and the answer is
/// recovered. An extern has no body, so nothing binds its binders.
pub fn shapeAnswer(self: *Lowering, fd: *const ast.FnDecl, raw: Inferred) Answer {
    const rtn = openReturn(self, fd) orelse return .of(raw);
    if (rtn.data == .type_expr and fd.extern_export != .extern_) return .of(raw);
    var binders = std.ArrayList(*const Node).empty;
    defer binders.deinit(self.alloc);
    const first = openBinder(self, fd, rtn, &binders).?;
    if (fd.extern_export == .extern_) return .{ .unbound = .{ .binder = first.data.type_expr.name, .value = .void } };
    const value = switch (raw) {
        .type => |ty| ty,
        .untyped => |span| return .{ .untyped = span },
    };
    var bindings = if (self.type_bindings) |in_force| in_force.clone() catch @panic("out of memory") else std.StringHashMap(TypeId).init(self.alloc);
    defer bindings.deinit();
    var recovered: ?[]const u8 = null;
    for (binders.items) |binder| {
        const name = binder.data.type_expr.name;
        const ty = lower_generic.extractReturnBinder(self, rtn, value, name) orelse return .{ .unbound = .{ .binder = name, .value = value } };
        if (ty == .unresolved) recovered = recovered orelse name;
        bindings.put(name, ty) catch @panic("out of memory");
    }
    var scope = generics_mod.installTypeBindings(self, bindings);
    defer scope.exit();
    const answered = lower_error.withInferredChannel(self, fd, self.resolveTypeWithBindings(rtn));
    if (recovered) |name| return .{ .recovered = .{ .binder = name, .type = answered } };
    return .{ .type = answered };
}

/// Check the bounds on each open binder of `fd`'s return against what
/// `ret_ty`, the routine's answer, binds it to. A bound may name any of `fd`'s
/// type parameters.
pub fn checkReturnBinderBounds(self: *Lowering, fd: *const ast.FnDecl, ret_ty: TypeId) void {
    if (self.diagnostics == null) return;
    const rtn = openReturn(self, fd) orelse return;
    if (rtn.data == .type_expr and rtn.data.type_expr.protocol_constraints.len == 0) return;
    var binders = std.ArrayList(*const Node).empty;
    defer binders.deinit(self.alloc);
    _ = openBinder(self, fd, rtn, &binders);
    var names = std.ArrayList([]const u8).empty;
    defer names.deinit(self.alloc);
    for (fd.type_params) |tp| names.append(self.alloc, tp.name) catch @panic("out of memory");
    const none = std.StringHashMap(TypeId).init(self.alloc);
    const bindings = if (self.type_bindings) |*tb| tb else &none;
    for (binders.items) |binder| {
        const te = binder.data.type_expr;
        if (te.protocol_constraints.len == 0) continue;
        const bound_ty = if (binder == rtn) ret_ty else lower_generic.extractReturnBinder(self, rtn, ret_ty, te.name) orelse continue;
        lower_bound.checkBinder(self, te.name, te.protocol_constraints, bound_ty, names.items, bindings, self.current_source_file);
    }
}

/// Whether `fd` returns the type of the value its body hands back: it has no
/// annotation, or a return holding an open binder.
pub fn valueAnswersReturn(self: *Lowering, fd: *const ast.FnDecl) bool {
    return fd.return_type == null or openReturn(self, fd) != null;
}

/// Whether the routine answers `fd`'s return: the value its body hands back
/// does, or its annotation is a callable binder the bindings in force leave
/// open.
pub fn answersReturn(self: *Lowering, fd: *const ast.FnDecl) bool {
    return valueAnswersReturn(self, fd) or lower_decl.callableReturnBinder(self, fd) != null;
}

/// The return type `fd` writes when it names the return: null when the
/// routine answers it.
pub fn writtenReturn(self: *Lowering, fd: *const ast.FnDecl) ?*const Node {
    if (answersReturn(self, fd)) return null;
    return fd.return_type;
}

/// `fd`'s inferred return as a type: `.unresolved` while it is being
/// inferred or when no value types it.
pub fn typeOfDeclaration(self: *Lowering, fd: *const ast.FnDecl) TypeId {
    const answer = ofDeclaration(self, fd) orelse return .unresolved;
    return switch (answer) {
        .type => |ty| ty,
        .recovered => |r| r.type,
        .untyped, .unbound => .unresolved,
    };
}

/// The return of a call to `fd` read before its body lowers, under `fd`'s own
/// context: its annotation, or the routine's answer.
pub fn returnOfCallee(self: *Lowering, fd: *const ast.FnDecl) TypeId {
    const saved = self.lexicalContext();
    defer self.restoreLexicalContext(saved);
    self.setFunctionContext(fd);
    return self.resolveReturnType(fd);
}

/// The return a call to the declared function `fd` types as: the slot's
/// settled return, or the routine's while the slot is not settled yet.
pub fn returnOfSlot(self: *Lowering, fd: *const ast.FnDecl, ret: TypeId) TypeId {
    if (writtenReturn(self, fd) != null or ret != .unresolved) return ret;
    return returnOfCallee(self, fd);
}

/// A pack instance's inferred return, kept under the instance's `key`: the
/// fixed-prefix parameters at their declared types and each pack element under
/// its synthesized name, with the pack maps the caller installed.
pub fn ofPackInstance(self: *Lowering, fd: *const ast.FnDecl, key: instances.Key, pack_index: usize, element_names: []const []const u8, element_types: []const TypeId, tail_value: bool) ?Inferred {
    if (self.inferred_returns.get(key)) |answer| return answer;
    const saved_call = self.inline_call;
    self.inline_call = callReadBy(self, fd);
    defer self.inline_call = saved_call;
    var root = Scope.init(self.alloc, null, &self.next_binding_id);
    defer root.deinit();
    for (fd.params, 0..) |p, i| {
        if (i == pack_index) break;
        if (p.type_expr.data == .inferred_type) continue;
        const pty = if (p.is_comptime) self.resolveTypeWithBindings(p.type_expr) else self.resolveDeclParamType(fd, i);
        root.put(p.name, .{ .ref = Ref.fromIndex(@intCast(i)), .ty = pty, .is_alloca = false });
    }
    for (element_names, element_types, 0..) |name, ty, i| {
        root.put(name, .{ .ref = Ref.fromIndex(@intCast(i)), .ty = ty, .is_alloca = false });
    }
    return infer(self, fd.body, tail_value, &root, key, null, null);
}

/// A lambda's inferred return: its parameters and the fields of its env
/// behind a lambda boundary over the enclosing scope. `tail_value` holds for an
/// expression body and for a lambda that hands back a value its demand's
/// binder leaves open.
pub fn ofLambda(self: *Lowering, lam: *const ast.Lambda, params: []const TypeId, env_struct_ty: ?TypeId, tail_value: bool) ?Inferred {
    var root = Scope.init(self.alloc, self.scope, &self.next_binding_id);
    defer root.deinit();
    root.boundary = .lambda;
    if (env_struct_ty) |env_ty| {
        if (!env_ty.isBuiltin()) {
            const info = self.module.types.get(env_ty);
            if (info == .@"struct") {
                for (info.@"struct".fields) |field| {
                    root.put(self.module.types.getString(field.name), .{ .ref = Ref.fromIndex(0), .ty = field.ty, .is_alloca = false });
                }
            }
        }
    }
    for (lam.params, params) |p, ty| root.put(p.name, .{ .ref = Ref.fromIndex(0), .ty = ty, .is_alloca = false });
    return infer(self, lam.body, tail_value, &root, null, null, null);
}

/// Refuse what types no return for `fd` once its body has lowered with
/// `ret_ty`: the value its return could not be typed from, the binder no value
/// binds, or the binder only a piece nothing types binds.
pub fn refuseUntyped(self: *Lowering, fd: *const ast.FnDecl, name: []const u8, ret_ty: TypeId) void {
    if (ret_ty != .unresolved and openReturn(self, fd) == null) return;
    if (!answersReturn(self, fd)) return;
    refuseAnswer(self, fd, name, ofDeclaration(self, fd) orelse return);
}

/// Refuse `answer` when it types no return for `fd`. An untyped value and a
/// binder only a piece nothing types binds are refused only while nothing else
/// stops the build.
pub fn refuseAnswer(self: *Lowering, fd: *const ast.FnDecl, name: []const u8, answer: Answer) void {
    switch (answer) {
        .type => {},
        .untyped => |span| refuseUntypedValue(self, span, name),
        .recovered => |r| {
            const d = self.diagnostics orelse return;
            if (d.hasErrors()) return;
            self.refuseNothingTyped(d, fd.return_type.?.span, "cannot bind '${s}' in the return type of '{s}': nothing types what its body hands back for it", .{ r.binder, name });
        },
        .unbound => |u| {
            const d = self.diagnostics orelse return;
            const span = fd.return_type.?.span;
            if (fd.extern_export == .extern_) {
                d.addFmt(.err, span, "cannot bind '${s}' in the return type of '{s}': an extern has no body to bind it", .{ u.binder, name });
            } else if (u.value == .void) {
                d.addFmt(.err, span, "cannot bind '${s}' in the return type of '{s}': its body hands back no value", .{ u.binder, name });
            } else d.addFmt(.err, span, "cannot bind '${s}' in the return type of '{s}' from the '{s}' its body hands back", .{ u.binder, name, returnSpelling(self, u.value) });
        },
    }
}

/// `ty` spelled as a return writes it: several values as their result list.
fn returnSpelling(self: *Lowering, ty: TypeId) []const u8 {
    if (!self.module.types.isAnonStruct(ty)) return self.formatTypeName(ty);
    var parts = std.ArrayList([]const u8).empty;
    defer parts.deinit(self.alloc);
    for (self.module.types.get(ty).@"struct".fields) |field| parts.append(self.alloc, self.formatTypeName(field.ty)) catch @panic("out of memory");
    const list = std.mem.join(self.alloc, ", ", parts.items) catch @panic("out of memory");
    return std.fmt.allocPrint(self.alloc, "({s})", .{list}) catch @panic("out of memory");
}

/// Refuse `span`, the value a return could not be typed from, once its body
/// has lowered and nothing else stops the build. A null `name` is a lambda's.
pub fn refuseUntypedValue(self: *Lowering, span: ast.Span, name: ?[]const u8) void {
    const d = self.diagnostics orelse return;
    if (d.hasErrors()) return;
    if (name) |n| {
        self.refuseNothingTyped(d, span, "cannot infer the return type of '{s}' from this value; annotate the return type", .{n});
    } else self.refuseNothingTyped(d, span, "cannot infer the return type of this lambda from this value; annotate the return type", .{});
}
