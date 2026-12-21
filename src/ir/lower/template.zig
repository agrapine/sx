//! A generic function named as a value. The value denotes the declaration
//! and the environment it is declared in, at compile time: its type is a
//! type of its own, with no field, so it takes no storage and no runtime
//! choice. A call through such a value specializes the declaration at the
//! call's own types, as a call by the declaration's name does.

const std = @import("std");
const ast = @import("../../ast.zig");
const types = @import("../types.zig");
const lower = @import("../lower.zig");
const lower_comptime = @import("comptime.zig");
const lower_returns = @import("returns.zig");
const lower_call = @import("call.zig");

const TypeId = types.TypeId;
const Lowering = lower.Lowering;

/// The declaration a template type denotes, and the names it is reached by:
/// `name` dispatches the declaration, and `alias` names the template from a
/// body its declaration is not visible in.
pub const Template = struct {
    decl: *const ast.FnDecl,
    name: []const u8,
    alias: []const u8,
};

/// The same local declaration can occur in two enclosing specializations.
/// Its mangled name identifies the declaration in one such body.
pub const Local = struct {
    ty: TypeId,
    instance: lower.DeclSubstitution.Instance,
    scope: lower.Scope,
    types: ?*const lower.LocalTypes,
    call: ?lower_returns.InlineCall,
    nodes: std.StringHashMap(lower_comptime.ComptimeArgument),

    fn capture(l: *Lowering, name: []const u8, fd: *const ast.FnDecl, ty: TypeId) *Local {
        const env = l.alloc.create(Local) catch @panic("out of memory");
        env.* = .{
            .ty = ty,
            .instance = l.local_fn_bindings.get(name).?,
            .scope = lower.Scope.init(l.alloc, null, &l.next_binding_id),
            .types = l.writerTypes(fd),
            .call = if (l.inline_call) |call| call.clone(l.alloc) else null,
            .nodes = std.StringHashMap(lower_comptime.ComptimeArgument).init(l.alloc),
        };
        var current = l.scope;
        while (current) |scope| : (current = scope.parent) {
            var names = scope.fn_names.iterator();
            while (names.next()) |e| {
                if (!env.scope.fn_names.contains(e.key_ptr.*))
                    env.scope.fn_names.put(e.key_ptr.*, e.value_ptr.*) catch @panic("out of memory");
            }
        }
        if (env.call) |call| {
            var params = lower_returns.ComptimeParams.of(l, call.fd, null);
            for (call.values) |value| {
                const at = params.next() orelse break;
                const param = call.fd.params[at.param].name;
                env.nodes.put(param, value) catch @panic("out of memory");
                if (value == .node) env.scope.put(param, .{
                    .ref = .none,
                    .ty = .unresolved,
                    .is_alloca = false,
                    .alias_node = @constCast(value.node),
                    .origin = .comptime_param,
                });
            }
        }
        return env;
    }

    pub fn bind(env: *const Local, bindings: *std.StringHashMap(TypeId)) void {
        const outer = env.instance.types orelse return;
        var it = outer.iterator();
        while (it.next()) |e| {
            if (!bindings.contains(e.key_ptr.*))
                bindings.put(e.key_ptr.*, e.value_ptr.*) catch @panic("out of memory");
        }
    }
};

/// Whether naming `fd` as a value makes a template: a parameter of `fd` is a
/// comptime parameter, or its type writes a binder.
pub fn isTemplate(fd: *const ast.FnDecl) bool {
    if (fd.type_params.len == 0) return false;
    for (fd.params) |p| if (p.is_comptime or p.is_pack or ast.writesBinder(p.type_expr)) return true;
    return false;
}

/// The type of `fd` named as a value. A declaration at module level has one
/// template type in every scope and module that names it. A body-local
/// declaration has one for each specialization of its body, which its
/// mangled `name` identifies.
pub fn typeOf(self: *Lowering, fd: *const ast.FnDecl, name: []const u8) TypeId {
    const local = self.body_local_fns.contains(fd);
    if (local) {
        if (self.local_templates.get(name)) |env| return env.ty;
    } else if (self.template_types.get(fd)) |ty| return ty;
    self.next_nominal_id += 1;
    const tbl = &self.module.types;
    // The display name is no identifier, so no name lookup finds the type.
    const display = std.fmt.allocPrint(self.alloc, "<generic {s}>", .{fd.name}) catch @panic("out of memory");
    const ty = tbl.internNominal(.{ .@"struct" = .{ .name = tbl.internString(display), .fields = &.{} } }, self.next_nominal_id);
    const keep = self.alloc;
    const alias = std.fmt.allocPrint(keep, "$template${d}", .{self.next_nominal_id}) catch @panic("out of memory");
    if (local) {
        self.local_templates.put(keep, name, Local.capture(self, name, fd, ty)) catch @panic("out of memory");
    } else self.template_types.put(fd, ty) catch @panic("out of memory");
    self.templates.put(ty, .{ .decl = fd, .name = keep.dupe(u8, name) catch @panic("out of memory"), .alias = alias }) catch @panic("out of memory");
    self.template_aliases.put(alias, ty) catch @panic("out of memory");
    return ty;
}

/// Looking up the last segment of a qualified name as a bare identifier
/// would also search the caller's locals.
pub fn selectedType(self: *Lowering, sf: Lowering.SelectedFunc) ?TypeId {
    if (!isTemplate(sf.decl)) return null;
    if (self.template_types.get(sf.decl)) |ty| return ty;
    return typeOf(self, sf.decl, lower_call.selectedDispatchName(self, &sf));
}

/// The template `ty` denotes; null when `ty` is no template type.
pub fn of(self: *const Lowering, ty: TypeId) ?Template {
    if (ty.isBuiltin() or self.templates.count() == 0) return null;
    return self.templates.get(ty);
}

/// The template the bare `name` holds: a local binding of a template type, the
/// alias of a template a comptime argument carries into a body, or a comptime
/// parameter bound to one.
pub fn named(self: *Lowering, name: []const u8) ?Template {
    if (self.templates.count() == 0) return null;
    if (self.scope) |scope| if (scope.lookupNearest(name)) |near| {
        if (near == .local_fn) return null;
        return of(self, self.bindingType(scope.lookupPtr(name).?));
    };
    const ty = self.template_aliases.get(name) orelse ofComptimeParam(self, name) orelse return null;
    return self.templates.get(ty);
}

/// The identifier a comptime parameter bound to the template `ty` stands for in
/// the body it is substituted into.
pub fn aliasNode(self: *Lowering, ty: TypeId, span: ast.Span) *const ast.Node {
    const node = self.alloc.create(ast.Node) catch @panic("out of memory");
    node.* = .{ .span = span, .data = .{ .identifier = .{ .name = of(self, ty).?.alias } } };
    return node;
}

/// The type of the bare `name` in value position when it names a template:
/// the alias a comptime argument carries, or a generic function.
pub fn valueType(self: *Lowering, name: []const u8) ?TypeId {
    if (self.template_aliases.get(name)) |ty| return ty;
    const eff = if (self.scope) |scope| scope.lookupFn(name) orelse name else name;
    if (!std.mem.eql(u8, eff, name)) {
        const fd = self.program_index.lookup(.function, eff) orelse return null;
        return if (isTemplate(fd)) typeOf(self, fd, eff) else null;
    }
    const source = self.current_source_file orelse return null;
    switch (self.selectCallableAuthor(name, self.environmentForSource(source).?, .all)) {
        .func => |sf| return selectedType(self, sf),
        .none => {
            const fd = self.program_index.lookup(.function, name) orelse return null;
            return if (isTemplate(fd)) typeOf(self, fd, name) else null;
        },
        .ambiguous, .not_callable => return null,
    }
}

/// Refuse a template value where a value of another type is wanted: a
/// template has no runtime form to store or choose between. True when it
/// reported.
pub fn refuseConversion(self: *Lowering, from: TypeId, to: TypeId, span: ?ast.Span) bool {
    const t = of(self, from) orelse return false;
    if (to == from or to == .unresolved) return false;
    if (self.diagnostics) |d| {
        const id = d.addFmtId(.err, span, "the generic function '{s}' has no runtime value, so it cannot become '{s}'", .{ t.decl.name, self.formatTypeName(to) });
        d.addHelpFmt(id, span, null, "call it, bind it with ':=', or pass it where a compile-time value is taken", .{});
    }
    return true;
}

/// Refuse the template `ty` where it would take runtime storage: `what` names
/// the storage. True when it reported.
pub fn refuseStorage(self: *Lowering, ty: TypeId, span: ast.Span, what: []const u8) bool {
    const t = of(self, ty) orelse return false;
    if (self.diagnostics) |d| {
        const id = d.addFmtId(.err, span, "the generic function '{s}' has no runtime value, so it cannot be {s}", .{ t.decl.name, what });
        d.addHelpFmt(id, span, null, "call it, bind it with ':=', or pass it where a compile-time value is taken", .{});
    }
    return true;
}

/// Refuse an element of the array literal `al` that is a template when the
/// literal builds an array or a vector of templates. True when it reported.
pub fn refuseElement(self: *Lowering, ty: TypeId, al: *const ast.ArrayLiteral, span: ast.Span) bool {
    if (self.templates.count() == 0 or ty.isBuiltin()) return false;
    const element = switch (self.module.types.get(ty)) {
        .array => |a| a.element,
        .vector => |v| v.element,
        else => return false,
    };
    if (of(self, element) == null) return false;
    const at = for (al.elements) |e| {
        if (of(self, self.inferExprType(e)) != null) break e.span;
    } else span;
    return refuseStorage(self, element, at, "an element of an array");
}

/// Refuse the address of `operand` when it holds a template. True when it
/// reported.
pub fn refuseAddress(self: *Lowering, operand: *const ast.Node) bool {
    if (self.templates.count() == 0) return false;
    return refuseStorage(self, self.inferExprType(operand), operand.span, "addressed");
}

/// The template type `node` denotes when it is a bare name that holds or
/// names a template.
pub fn ofNode(self: *Lowering, node: *const ast.Node) ?TypeId {
    if (node.data != .identifier) return null;
    const name = node.data.identifier.name;
    if (self.scope) |scope| if (scope.lookupPtr(name)) |binding| {
        const ty = self.bindingType(binding);
        return if (of(self, ty) != null) ty else null;
    };
    return ofComptimeParam(self, name) orelse valueType(self, name);
}

/// The template the comptime parameter `name` binds in the body being typed:
/// the inline call's argument, or the node the parameter stands for.
pub fn ofComptimeParam(self: *Lowering, name: []const u8) ?TypeId {
    if (self.templates.count() == 0) return null;
    if (self.comptime_param_nodes) |cpn| if (cpn.get(name)) |bound| return switch (bound) {
        .node => |n| if (n.data == .identifier) self.template_aliases.get(n.data.identifier.name) else null,
        .runtime => null,
    };
    const call = self.inline_call orelse return null;
    var params = lower_returns.ComptimeParams.of(self, call.fd, null);
    var k: usize = 0;
    while (params.next()) |at| : (k += 1) {
        if (k >= call.values.len) break;
        if (!std.mem.eql(u8, call.fd.params[at.param].name, name)) continue;
        return switch (call.values[k]) {
            .node => |n| if (n.data == .identifier) self.template_aliases.get(n.data.identifier.name) else null,
            .runtime => null,
        };
    }
    return null;
}
