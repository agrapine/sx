//! A generic function named as a value. The value denotes the declaration
//! and the environment it is declared in, at compile time: its type is a
//! type of its own, with no field, so it takes no storage and no runtime
//! choice. A call through such a value specializes the declaration at the
//! call's own types, as a call by the declaration's name does.

const std = @import("std");
const ast = @import("../../ast.zig");
const types = @import("../types.zig");
const lower = @import("../lower.zig");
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

/// Whether naming `fd` as a value makes a template: a parameter of `fd` is a
/// comptime parameter, or its type writes a binder.
pub fn isTemplate(fd: *const ast.FnDecl) bool {
    if (fd.type_params.len == 0) return false;
    for (fd.params) |p| if (p.is_comptime or p.is_pack or ast.writesBinder(p.type_expr)) return true;
    return false;
}

/// The type of `fd` named as a value. One declaration has one template type,
/// in every scope and module that names it.
pub fn typeOf(self: *Lowering, fd: *const ast.FnDecl, name: []const u8) TypeId {
    if (self.template_types.get(fd)) |ty| return ty;
    self.next_nominal_id += 1;
    const tbl = &self.module.types;
    // The display name is no identifier, so no name lookup finds the type.
    const display = std.fmt.allocPrint(self.alloc, "<generic {s}>", .{fd.name}) catch @panic("out of memory");
    const ty = tbl.internNominal(.{ .@"struct" = .{ .name = tbl.internString(display), .fields = &.{} } }, self.next_nominal_id);
    const keep = self.alloc;
    const alias = std.fmt.allocPrint(keep, "__template_{d}", .{self.next_nominal_id}) catch @panic("out of memory");
    self.template_types.put(fd, ty) catch @panic("out of memory");
    self.templates.put(ty, .{ .decl = fd, .name = keep.dupe(u8, name) catch @panic("out of memory"), .alias = alias }) catch @panic("out of memory");
    self.template_aliases.put(alias, ty) catch @panic("out of memory");
    return ty;
}

/// The template `ty` denotes; null when `ty` is no template type.
pub fn of(self: *const Lowering, ty: TypeId) ?Template {
    if (self.templates.count() == 0) return null;
    return self.templates.get(ty);
}

/// The template the bare `name` holds: a local binding of a template type, the
/// alias of a template a comptime argument carries into a body, or a comptime
/// parameter bound to one.
pub fn named(self: *Lowering, name: []const u8) ?Template {
    if (self.templates.count() == 0) return null;
    if (self.scope) |scope| if (scope.lookupPtr(name)) |binding| return of(self, self.bindingType(binding));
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
        .func => |sf| {
            if (!isTemplate(sf.decl)) return null;
            var selected = sf;
            return typeOf(self, sf.decl, lower_call.selectedDispatchName(self, &selected));
        },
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
        const id = d.addFmtId(.err, span, "the generic function '{s}' has no runtime value, so it cannot become a '{s}'", .{ t.decl.name, self.formatTypeName(to) });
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
    if (named(self, name)) |t| return self.template_types.get(t.decl);
    return valueType(self, name);
}

/// The template the comptime parameter `name` binds in the body being typed:
/// the inline call's argument, or the node the parameter stands for.
pub fn ofComptimeParam(self: *Lowering, name: []const u8) ?TypeId {
    if (self.templates.count() == 0) return null;
    if (self.comptime_param_nodes) |cpn| if (cpn.get(name)) |bound| return switch (bound) {
        .node => |n| ofNode(self, n),
        .runtime => null,
    };
    const call = self.inline_call orelse return null;
    var params = lower_returns.ComptimeParams.of(self, call.fd, null);
    var k: usize = 0;
    while (params.next()) |at| : (k += 1) {
        if (k >= call.values.len) break;
        if (!std.mem.eql(u8, call.fd.params[at.param].name, name)) continue;
        return switch (call.values[k]) {
            .node => |n| ofNode(self, n),
            .runtime => null,
        };
    }
    return null;
}
