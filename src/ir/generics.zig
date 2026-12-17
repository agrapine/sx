const std = @import("std");
const ast = @import("../ast.zig");
const lower_template = @import("lower/template.zig");
const lower_bound = @import("lower/bound.zig");
const types = @import("types.zig");
const type_bridge = @import("type_bridge.zig");
const lower = @import("lower.zig");
const init_plan = @import("lower/init_plan.zig");
const lower_returns = @import("lower/returns.zig");
const lower_pack = @import("lower/pack.zig");
const lower_generic = @import("lower/generic.zig");
const program_index = @import("program_index.zig");

const Node = ast.Node;
const TypeId = types.TypeId;
const Lowering = lower.Lowering;

/// A value with no type of its own: an untyped constant, or a bare `.[…]`
/// whose elements are all such values.
fn isContextualArgument(l: *Lowering, node: *const Node) bool {
    return switch (node.data) {
        .array_literal => |al| al.type_expr == null and for (al.elements) |elem| {
            if (!isContextualArgument(l, elem)) break false;
        } else true,
        else => program_index.untypedConst(node, l) != null,
    };
}

/// Whether `node`'s value holds a value whose type is its target's (`xx v`,
/// `null`, `---`): that value itself, or an operation, branch or literal with
/// one as an operand, arm or field.
fn holdsTargetTypedValue(node: *const Node) bool {
    return switch (node.data) {
        .null_literal, .undef_literal => true,
        .unary_op => |u| switch (u.op) {
            .xx => true,
            .negate, .bit_not => holdsTargetTypedValue(u.operand),
            else => false,
        },
        .binary_op => |b| switch (b.op) {
            .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor, .shl, .shr => holdsTargetTypedValue(b.lhs) or holdsTargetTypedValue(b.rhs),
            else => false,
        },
        .if_expr => |ie| holdsTargetTypedValue(ie.then_branch) or if (ie.else_branch) |eb| holdsTargetTypedValue(eb) else false,
        .match_expr => |me| for (me.arms) |arm| {
            if (holdsTargetTypedValue(arm.body)) break true;
        } else false,
        .block => |blk| blk.produces_value and blk.stmts.len > 0 and holdsTargetTypedValue(blk.stmts[blk.stmts.len - 1]),
        .struct_literal => |sl| for (sl.field_inits) |fi| {
            if (holdsTargetTypedValue(fi.value)) break true;
        } else false,
        else => false,
    };
}

fn contextualArgumentFits(l: *Lowering, node: *const Node, ty: TypeId) bool {
    if (node.data == .array_literal) {
        const elements = node.data.array_literal.elements;
        const elem_ty = literalElementType(l, ty, elements.len) orelse return false;
        return for (elements) |elem| {
            if (!contextualArgumentFits(l, elem, elem_ty)) break false;
        } else true;
    }
    return switch (program_index.untypedConst(node, l).?) {
        .integer => l.isIntEx(ty) or Lowering.isFloat(ty),
        .float => Lowering.isFloat(ty),
        .string => l.stringLiteralFits(ty),
    };
}

/// Whether an untyped argument at a parameter written `type_expr` fits the
/// binding its binder has: a bare `.[…]` descends each slice or array layer
/// that wraps the binder.
fn contextualParamFits(l: *Lowering, node: *const Node, type_expr: *const Node, binding: TypeId) bool {
    if (node.data == .array_literal) {
        const elem_expr = switch (type_expr.data) {
            .slice_type_expr => |st| st.element_type,
            .array_type_expr => |at| at.element_type,
            else => return contextualArgumentFits(l, node, binding),
        };
        return for (node.data.array_literal.elements) |elem| {
            if (!contextualParamFits(l, elem, elem_expr, binding)) break false;
        } else true;
    }
    return contextualArgumentFits(l, node, binding);
}

/// The element type a bare `.[…]` of `length` elements takes at `ty`: an array
/// or vector of that length, or a slice.
fn literalElementType(l: *Lowering, ty: TypeId, length: usize) ?TypeId {
    if (l.module.types.sliceInfoOf(ty)) |s| return s.element;
    if (ty.isBuiltin()) return null;
    return switch (l.module.types.get(ty)) {
        .array => |a| if (a.length == length) a.element else null,
        .vector => |v| if (v.length == length) v.element else null,
        else => null,
    };
}

/// A float outranks an earlier binding, `f64` outranking `f32`, and arrays or
/// vectors of one shape join their elements; otherwise the first binding
/// stands.
fn widerBinding(l: *Lowering, prev: ?TypeId, ty: TypeId) TypeId {
    const bound = prev orelse return ty;
    if (ty == .f64 or (ty == .f32 and bound != .f64)) return ty;
    if (bound.isBuiltin() or ty.isBuiltin()) return bound;
    const table = &l.module.types;
    return switch (table.get(bound)) {
        .array => |a| switch (table.get(ty)) {
            .array => |b| if (a.length == b.length and a.sentinel == b.sentinel)
                table.arrayOfSentinel(widerBinding(l, a.element, b.element), a.length, a.sentinel)
            else
                bound,
            else => bound,
        },
        .vector => |a| switch (table.get(ty)) {
            .vector => |b| if (a.length == b.length) table.vectorOf(widerBinding(l, a.element, b.element), a.length) else bound,
            else => bound,
        },
        else => bound,
    };
}

/// A reading of a call's value argument that a binding routine takes in place
/// of the lowering's, for a caller that binds the call before the body that
/// makes it lowers.
pub const ArgumentTyper = struct {
    context: *const anyopaque,
    typeOf: *const fn (context: *const anyopaque, arg: *const Node) TypeId,
};

pub const GenericResolver = struct {
    l: *Lowering,
    argument_typer: ?ArgumentTyper = null,

    pub const instanceCallBindings = lower_generic.instanceCallBindings;

    pub fn mangleTypeName(self: GenericResolver, ty: TypeId) []const u8 {
        if (self.l.module.types.canonicalType(ty) != ty) {
            const info = self.l.module.types.get(ty);
            const is_instance = info == .@"struct" and self.l.struct_instance_template.contains(self.l.module.types.getString(info.@"struct".name));
            if (!is_instance)
                return std.fmt.allocPrint(self.l.alloc, "annotation_{d}", .{ty.index()}) catch @panic("out of memory while mangling type");
        }
        // Builtin types
        if (ty == .i8) return "i8";
        if (ty == .i16) return "i16";
        if (ty == .i32) return "i32";
        if (ty == .i64) return "i64";
        if (ty == .u8) return "u8";
        if (ty == .u16) return "u16";
        if (ty == .u32) return "u32";
        if (ty == .u64) return "u64";
        if (ty == .f32) return "f32";
        if (ty == .f64) return "f64";
        if (ty == .bool) return "bool";
        if (ty == .void) return "void";
        if (ty == .string) return "string";
        if (ty == .any) return "any";
        if (ty == .usize) return "usize";
        if (ty == .isize) return "isize";

        const info = self.l.module.types.get(ty);
        return switch (info) {
            // A nominal type's mangle includes its `nominal_id` when nonzero so two
            // same-DISPLAY-name authors in different sources produce
            // DISTINCT monomorph symbols (`struct_to_string__Box` vs
            // `struct_to_string__Box__n1`) instead of one symbol with conflicting
            // signatures. `nominal_id == 0` (the single-author / structural case)
            // appends nothing.
            .@"struct" => |s| self.mangleNominalName(self.l.module.types.getString(s.name), s.nominal_id),
            .@"union" => |u| self.mangleNominalName(self.l.module.types.getString(u.name), u.nominal_id),
            .@"enum" => |e| self.mangleNominalName(self.l.module.types.getString(e.name), e.nominal_id),
            .pointer => |p| blk: {
                const inner = self.mangleTypeName(p.pointee);
                break :blk std.fmt.allocPrint(self.l.alloc, "ptr_{s}", .{inner}) catch @panic("out of memory while mangling type");
            },
            .many_pointer => |p| blk: {
                const inner = self.mangleTypeName(p.element);
                break :blk if (p.sentinel) |x|
                    std.fmt.allocPrint(self.l.alloc, "mptrs{d}_{s}", .{ x, inner }) catch @panic("out of memory while mangling type")
                else
                    std.fmt.allocPrint(self.l.alloc, "mptr_{s}", .{inner}) catch @panic("out of memory while mangling type");
            },
            .slice => |s| blk: {
                const inner = self.mangleTypeName(s.element);
                break :blk if (s.sentinel) |x|
                    std.fmt.allocPrint(self.l.alloc, "SLs{d}_{s}", .{ x, inner }) catch @panic("out of memory while mangling type")
                else
                    std.fmt.allocPrint(self.l.alloc, "SL_{s}", .{inner}) catch @panic("out of memory while mangling type");
            },
            .array => |a| blk: {
                const inner = self.mangleTypeName(a.element);
                break :blk if (a.sentinel) |x|
                    std.fmt.allocPrint(self.l.alloc, "ARs{d}_{d}_{s}", .{ x, a.length, inner }) catch @panic("out of memory while mangling type")
                else
                    std.fmt.allocPrint(self.l.alloc, "AR_{d}_{s}", .{ a.length, inner }) catch @panic("out of memory while mangling type");
            },
            // A width the aliases do not name is an ordinary identifier, so a
            // formed int takes a shape fragment like every other formed type —
            // never the bare `u7` a struct of that spelling mangles to.
            .signed => |w| std.fmt.allocPrint(self.l.alloc, "int_{d}_s", .{w}) catch @panic("out of memory while mangling type"),
            .unsigned => |w| std.fmt.allocPrint(self.l.alloc, "int_{d}_u", .{w}) catch @panic("out of memory while mangling type"),
            .optional => |o| blk: {
                const inner = self.mangleTypeName(o.child);
                break :blk std.fmt.allocPrint(self.l.alloc, "opt_{s}", .{inner}) catch @panic("out of memory while mangling type");
            },
            .vector => |v| blk: {
                const inner = self.mangleTypeName(v.element);
                break :blk std.fmt.allocPrint(self.l.alloc, "vec_{d}_{s}", .{ v.length, inner }) catch @panic("out of memory while mangling type");
            },
            // The formation site joins the key: two sites forming the same `T`
            // are distinct implementors, and a shared mono would bake the first
            // site's `site()` into the second's writes.
            .closure => |c| if (c.init_target) |it|
                std.fmt.allocPrint(self.l.alloc, "init{d}_{s}", .{ c.init_site, self.mangleTypeName(it) }) catch @panic("out of memory while mangling type")
            else if (c.build_protocol) |bp|
                std.fmt.allocPrint(self.l.alloc, "block_{s}", .{self.mangleTypeName(bp)}) catch @panic("out of memory while mangling type")
            else
                self.mangleParamList("cl", c.params, c.ret),
            // The convention, the C tail, and a pack shape join a function
            // type's identity, so they join its monomorph key — as a mandatory
            // fixed-position field block BEFORE the parameter and return
            // fragments: fn + convention (c|w|d) + tail (v|f) + pack (p<N>|n).
            // Every function type writes every field, so no type-name fragment
            // can absorb a neighbour's metadata.
            .function => |f| blk: {
                var head = std.ArrayList(u8).empty;
                head.appendSlice(self.l.alloc, "fn") catch @panic("out of memory while mangling type");
                head.append(self.l.alloc, switch (f.call_conv) {
                    .c => 'c',
                    .win64 => 'w',
                    .default => 'd',
                }) catch @panic("out of memory while mangling type");
                head.append(self.l.alloc, if (f.is_c_variadic) 'v' else 'f') catch @panic("out of memory while mangling type");
                if (f.pack_start) |ps| {
                    const tag = std.fmt.allocPrint(self.l.alloc, "p{d}", .{ps}) catch @panic("out of memory while mangling type");
                    head.appendSlice(self.l.alloc, tag) catch @panic("out of memory while mangling type");
                } else {
                    head.append(self.l.alloc, 'n') catch @panic("out of memory while mangling type");
                }
                break :blk self.mangleParamList(head.items, f.params, f.ret);
            },
            // The channel is part of a failable's identity: two callees that
            // agree on the value slots and differ on the set they raise key to
            // distinct monomorphs.
            .failable => |f| std.fmt.allocPrint(self.l.alloc, "fl_{s}_{s}", .{
                self.mangleTypeName(f.value),
                self.mangleTypeName(f.err),
            }) catch @panic("out of memory while mangling type"),
            .@"error" => |e| self.mangleErrorMembers(e),
            else => @tagName(info),
        };
    }

    /// An error keys by its MEMBERS. A member-less channel (`!`, `!dyn`) is
    /// identified by its spelling instead, whose punctuation the key carries as
    /// `_`.
    fn mangleErrorMembers(self: GenericResolver, e: types.TypeInfo.ErrorSetInfo) []const u8 {
        var buf = std.ArrayList(u8).empty;
        buf.appendSlice(self.l.alloc, "er") catch @panic("out of memory while mangling type");
        if (e.tags.len == 0) {
            for (self.l.module.types.getString(e.name)) |c| {
                const safe = if (std.ascii.isAlphanumeric(c)) c else '_';
                buf.append(self.l.alloc, safe) catch @panic("out of memory while mangling type");
            }
            return buf.items;
        }
        for (e.tags) |tag| {
            const frag = std.fmt.allocPrint(self.l.alloc, "_{d}", .{tag}) catch @panic("out of memory while mangling type");
            buf.appendSlice(self.l.alloc, frag) catch @panic("out of memory while mangling type");
        }
        return buf.items;
    }

    /// Append a `__n<id>` disambiguator to a nominal type's display name when its
    /// `nominal_id` is nonzero (a same-name shadow); id 0 returns the
    /// name unchanged so single-author mangling is byte-identical.
    fn mangleNominalName(self: GenericResolver, name: []const u8, nominal_id: u32) []const u8 {
        if (nominal_id == 0) return name;
        return std.fmt.allocPrint(self.l.alloc, "{s}__n{d}", .{ name, nominal_id }) catch @panic("out of memory while mangling nominal type");
    }

    fn mangleParamList(self: GenericResolver, prefix: []const u8, params: []const TypeId, ret: TypeId) []const u8 {
        var buf = std.ArrayList(u8).empty;
        buf.appendSlice(self.l.alloc, prefix) catch @panic("out of memory while mangling callable type");
        for (params) |p| {
            buf.append(self.l.alloc, '_') catch @panic("out of memory while mangling callable type");
            buf.appendSlice(self.l.alloc, self.mangleTypeName(p)) catch @panic("out of memory while mangling callable type");
        }
        buf.appendSlice(self.l.alloc, "__") catch @panic("out of memory while mangling callable type");
        buf.appendSlice(self.l.alloc, self.mangleTypeName(ret)) catch @panic("out of memory while mangling callable type");
        return buf.items;
    }

    /// Mangle a generic call site into "base__Type1_Type2".
    /// Returns a heap-allocated string owned by the lowering allocator.
    /// `integers` are the integer parameters of the instance a method belongs
    /// to, which a binder its signature spells (`self: *Buf(N)`) takes.
    pub fn mangleGenericName(
        self: GenericResolver,
        base_name: []const u8,
        fd: *const ast.FnDecl,
        bindings: *const std.StringHashMap(TypeId),
        integers: ?*const std.StringHashMap(lower.BoundInteger),
    ) []const u8 {
        var mangled = std.ArrayList(u8).empty;
        mangled.appendSlice(self.l.alloc, self.l.declIdentityName(base_name, fd)) catch @panic("out of memory while mangling generic function");
        for (fd.type_params) |tp| {
            mangled.appendSlice(self.l.alloc, "__") catch @panic("out of memory while mangling generic function");
            const integer = if (integers) |values| values.get(tp.name) else null;
            if (bindings.get(tp.name) == null and integer != null) {
                mangled.print(self.l.alloc, "{d}", .{integer.?.value}) catch @panic("out of memory while mangling generic function");
            } else {
                const type_name_str = self.mangleTypeName(bindings.get(tp.name) orelse .unresolved);
                mangled.appendSlice(self.l.alloc, type_name_str) catch @panic("out of memory while mangling generic function");
            }
        }
        return mangled.toOwnedSlice(self.l.alloc) catch @panic("out of memory while mangling generic function");
    }

    /// Append a comptime parameter VALUE's mono fragment to `buf` (int/bool
    /// verbatim, float with `.`/`-` escaped, string hashed) so distinct
    /// comptime-value call sites get distinct monos. Returns false for a node
    /// whose value the identity cannot encode — a name, a call, an operator
    /// expression — leaving the refusal to the caller.
    pub fn appendComptimeValueMangle(self: GenericResolver, buf: *std.ArrayList(u8), node: *const Node) bool {
        switch (node.data) {
            .int_literal => |lit| {
                var tmp: [32]u8 = undefined;
                const written = std.fmt.bufPrint(&tmp, "{d}", .{lit.value}) catch unreachable;
                buf.appendSlice(self.l.alloc, written) catch @panic("out of memory while mangling comptime value");
            },
            .char_literal => |lit| {
                var tmp: [32]u8 = undefined;
                const written = std.fmt.bufPrint(&tmp, "c{d}", .{lit.value}) catch unreachable;
                buf.appendSlice(self.l.alloc, written) catch @panic("out of memory while mangling comptime value");
            },
            .bool_literal => |lit| {
                buf.appendSlice(self.l.alloc, if (lit.value) "true" else "false") catch @panic("out of memory while mangling comptime value");
            },
            .float_literal => |lit| {
                var tmp: [64]u8 = undefined;
                const written = std.fmt.bufPrint(&tmp, "{d}", .{lit.value}) catch unreachable;
                for (written) |c| {
                    buf.append(self.l.alloc, if (c == '.') '_' else if (c == '-') 'n' else c) catch @panic("out of memory while mangling comptime value");
                }
            },
            .string_literal => |lit| {
                // Encode the complete bytes. A hash is not an identity key.
                buf.appendSlice(self.l.alloc, "s") catch @panic("out of memory while mangling comptime value");
                const hex = "0123456789abcdef";
                for (lit.raw) |byte| {
                    buf.append(self.l.alloc, hex[byte >> 4]) catch @panic("out of memory while mangling comptime value");
                    buf.append(self.l.alloc, hex[byte & 0xf]) catch @panic("out of memory while mangling comptime value");
                }
            },
            else => return false,
        }
        return true;
    }

    // ── Type-parameter substitution ─────────────────────────────────────

    /// A bare identifier naming a type param BOUND by the enclosing
    /// monomorphization (`outer :: ($T: Type, …) { inner(T); }`) is a type
    /// argument: `resolveTypeArg`'s identifier arm resolves it through the
    /// active `type_bindings` — but `isTypeShapedAstNode` only knows
    /// REGISTERED type names, so Strategy 1 skipped it and the callee
    /// diagnosed "cannot infer". Folded type expressions
    /// (`@pointeeType(T)`) already passed; a bound `T` must too.
    fn argIsBoundTypeParam(self: GenericResolver, arg: *const Node) bool {
        if (arg.data != .identifier) return false;
        const tb = if (self.l.type_bindings) |*b| b else return false;
        return tb.contains(arg.data.identifier.name);
    }

    /// An inline-for member cursor's `.type` / `.payload` is a type argument
    /// (`nameOf(f.type)` binds `$T`). `aliasedFieldAccess` re-roots it to the
    /// spelled `@typeInfo` projection. `isTypeShapedAstNode` is stateless and
    /// cannot look up the capture.
    fn argIsAliasedMemberType(self: GenericResolver, arg: *const Node) bool {
        const aliased = self.l.aliasedFieldAccess(arg) orelse return false;
        return type_bridge.typeInfoProjection(aliased) != null;
    }

    /// A name the call site resolves to a type, bare or qualified (`ns.T`), an
    /// alias (`Handle :: *i32`) included. A local of that name is a value. A
    /// bare name only an undecided group can declare parks the fold on it.
    fn argNamesType(self: GenericResolver, arg: *const Node) bool {
        return switch (arg.data) {
            .identifier => |id| {
                if (self.l.scope) |scope| if (scope.lookup(id.name) != null) return false;
                return self.l.selectHeadType(id.name, id.is_raw) == .resolved or self.l.bareNameMissWaits(id.name);
            },
            .field_access => self.l.isStaticTypeArg(arg),
            else => false,
        };
    }

    /// Whether `arg` spells a type a `$T: Type` slot binds from. A prefix `*`
    /// over one is its pointer type.
    fn argIsType(self: GenericResolver, arg: *const Node) bool {
        if (arg.data == .unary_op and arg.data.unary_op.op == .address_of)
            return self.argIsType(arg.data.unary_op.operand);
        return type_bridge.isTypeShapedAstNode(arg, &self.l.module.types) or
            self.l.isTypeReturningCallNode(arg) or
            self.l.isGenericTypeConstructorCallNode(arg) or
            self.argIsBoundTypeParam(arg) or
            self.argIsAliasedMemberType(arg) or
            self.argNamesType(arg);
    }

    /// A runtime `Type` value — `@typeOf` of an `any`, or a member type
    /// projected from one — fills a type slot but binds nothing at the call.
    fn argIsRuntimeType(self: GenericResolver, arg: *const Node) bool {
        return switch (arg.data) {
            .call, .field_access => !self.l.isStaticTypeArg(arg),
            else => false,
        };
    }

    /// Whether `arg` binds a `$T: Type` slot at the call.
    pub fn argBindsType(self: GenericResolver, arg: *const Node) bool {
        return !self.argIsRuntimeType(arg) and self.argIsType(arg);
    }

    /// Whether a generic call spells its type arguments. Exact arity answers on
    /// its own; a `...` tail or omitted defaulted trailing params keep the
    /// arity open, so the answer comes from what stands in the type-parameter
    /// positions. `args_ast` is parallel to `fd.params` (dot-call callers
    /// prepend the receiver's node).
    pub fn typesPassedExplicitly(self: GenericResolver, fd: *const ast.FnDecl, args_ast: []const *const Node) bool {
        if (!fd.is_c_variadic) {
            if (args_ast.len == fd.params.len) {
                // A defaulted type slot may be the one the call omits.
                for (fd.params, 0..) |*param, pi| {
                    if (param.default_expr != null and self.declaresTypeSlot(fd, param) and !self.argIsType(args_ast[pi])) return false;
                }
                return true;
            }
            if (args_ast.len > fd.params.len) return false;
        }
        for (fd.params, 0..) |*param, pi| {
            if (pi >= args_ast.len) {
                if (param.default_expr == null) return false;
                continue;
            }
            if (!self.declaresTypeSlot(fd, param)) continue;
            if (!self.argIsType(args_ast[pi])) return false;
        }
        return true;
    }

    /// Whether `tp` is a TYPE parameter a call must bind — constrained by
    /// `Type` or by a protocol. Comptime VALUE params (`$N: u32`) and `..$Ts`
    /// packs bind through their own dispatch, so they answer false.
    pub fn bindsTypeArgument(self: GenericResolver, tp: ast.StructTypeParam, source: ?[]const u8) bool {
        if (tp.is_variadic) return false;
        if (tp.constraint.data != .type_expr) return false;
        const cname = tp.constraint.data.type_expr.name;
        return tp.constraint.data.type_expr.namesKind() or self.l.isProtocolConstraint(cname, source);
    }

    /// Whether `param` declares a type parameter (`$T: Type`, `$T: Proto`): a
    /// slot its argument fills only when the call spells its type arguments.
    /// A comptime value parameter (`$tag: string`) always takes its argument.
    pub fn declaresTypeSlot(self: GenericResolver, fd: *const ast.FnDecl, param: *const ast.Param) bool {
        for (fd.type_params) |tp| {
            if (std.mem.eql(u8, tp.name, param.name)) return self.bindsTypeArgument(tp, fd.body.source_file);
        }
        return false;
    }

    /// Build the `$T → concrete TypeId` bindings for a generic call site.
    /// Strategy 1: explicit type args (the param named `$T` IS a type
    /// expression). Strategy 2: infer from value params that use `T`
    /// (`a: $T`, `items: []$T`), picking the widest match.
    pub fn buildTypeBindings(
        self: GenericResolver,
        fd: *const ast.FnDecl,
        args_ast: []const *const Node,
    ) std.StringHashMap(TypeId) {
        var bindings = std.StringHashMap(TypeId).init(self.l.alloc);
        const types_passed_explicitly = self.typesPassedExplicitly(fd, args_ast);
        // An `@Init` binder binds to the implementor formed for its target, and
        // the target may name the call's other binders (`$I/@Init(Tagged($U))`),
        // so those bind first.
        var target_scope: ?std.StringHashMap(TypeId) = null;
        defer if (target_scope) |*m| m.deinit();
        for ([2]bool{ false, true }) |init_round| for (fd.type_params) |tp| {
            if (init_plan.isInitBinder(fd, tp.name) != init_round) continue;
            if (init_round and target_scope == null) target_scope = self.formationBindings(fd, &bindings);
            var found = false;
            // Strategy 1: explicit — the param whose name matches `tp.name` IS
            // the `$T: Type` declaration; the arg at that position is a type expression.
            if (types_passed_explicitly) {
                for (fd.params, 0..) |param, pi| {
                    if (std.mem.eql(u8, param.name, tp.name)) {
                        if (pi < args_ast.len and self.argBindsType(args_ast[pi])) {
                            const ty = self.l.resolveTypeArg(args_ast[pi]);
                            bindings.put(tp.name, ty) catch {};
                            found = true;
                        }
                        break;
                    }
                }
            }
            if (found) continue;
            // Strategy 2: infer from value params that USE the type param
            // (e.g. a: $T, b: T, items: []$T). Pick widest type across matches.
            var inferred_ty: ?TypeId = null;
            // Two rounds over the value parameters: the arguments that carry a
            // type of their own bind `$T` first; an untyped argument then takes
            // what they bound whenever it converts to it, and otherwise
            // contributes its own default.
            for ([2]bool{ false, true }) |literal_round| {
                var s2_arg_idx: usize = 0;
                for (fd.params) |param| {
                    const is_type_decl = self.declaresTypeSlot(fd, &param);
                    defer if (!is_type_decl) {
                        s2_arg_idx += 1;
                    };
                    if (is_type_decl) {
                        if (types_passed_explicitly) s2_arg_idx += 1;
                        continue;
                    }
                    const matched = self.l.matchTypeParam(param.type_expr, tp.name);
                    if (matched) {
                        if (s2_arg_idx < args_ast.len) {
                            const arg_node = args_ast[s2_arg_idx];
                            if (isContextualArgument(self.l, arg_node) != literal_round) continue;
                            if (literal_round and inferred_ty != null and contextualParamFits(self.l, arg_node, param.type_expr, inferred_ty.?)) continue;
                            // A written lambda literal IS its env struct; the
                            // binder takes that type before the literal lowers.
                            if (Lowering.boundOnBinder(param.type_expr, tp.name) and arg_node.data == .lambda and arg_node.data.lambda.has_env) {
                                if (self.l.lambdaEnvType(&arg_node.data.lambda)) |env_ty| {
                                    if (inferred_ty == null) inferred_ty = env_ty;
                                    continue;
                                }
                            }
                            const inferred = if (self.argument_typer) |typer|
                                typer.typeOf(typer.context, args_ast[s2_arg_idx])
                            else
                                // A guard-narrowed container argument binds through its
                                // payload — `[]$T` against `[]i64`, not `?[]i64`.
                                self.l.narrowedContainerChild(args_ast[s2_arg_idx]) orelse
                                    self.argumentType(fd, &bindings, param.type_expr, args_ast[s2_arg_idx]);
                            // An argument at a binder has no target, so one a
                            // target-typed value leaves untyped binds nothing;
                            // with no target a `null` types as void.
                            if ((inferred == .unresolved or inferred == .void) and holdsTargetTypedValue(arg_node)) continue;
                            // A bare fn NAME has no inferable expression type — it
                            // is a value whose type lives in its declaration. Bind
                            // `$F` to that signature so the instance's param is a
                            // callable, not a bare integer word.
                            const arg_ty = if (inferred == .unresolved)
                                self.l.bareFnNameSignature(args_ast[s2_arg_idx]) orelse inferred
                            else
                                inferred;
                            // An `@Init`-bounded binder binds to the IMPLEMENTOR the
                            // argument forms into, not to the argument's own type
                            // (§5.2); the init's type argument still binds from the
                            // ordinary type through `extractTypeParam` below.
                            const extracted = self.formedBinding(target_scope, param.type_expr, tp.name, args_ast[s2_arg_idx], arg_ty) orelse
                                self.l.blockBinderType(param.type_expr, tp.name, args_ast[s2_arg_idx], arg_ty) orelse
                                self.l.extractTypeParam(param.type_expr, arg_ty, tp.name);
                            // The binder a function-type bound is written on is
                            // answered by the argument's own SHAPE, which an
                            // unlowered `|x|` does not have yet. Committing what
                            // the annotation guessed would key the instance on
                            // slots nothing has decided.
                            if (extracted != null and Lowering.boundOnBinder(param.type_expr, tp.name) and
                                carriesUnresolved(self.l, extracted.?)) continue;
                            if (extracted) |ety| inferred_ty = widerBinding(self.l, inferred_ty, ety);
                        }
                    }
                }
            }
            if (inferred_ty) |ty| {
                bindings.put(tp.name, ty) catch {};
                continue;
            }
            // A binder the arguments cannot speak for: a blanket impl's method
            // names the IMPL's binders, which the carrier's instantiation bound.
            if (self.l.impl_binder_seed) |seed| {
                if (seed.get(tp.name)) |ty| {
                    bindings.put(tp.name, ty) catch {};
                    continue;
                }
            }
            if (self.typeParamDefault(fd, tp.name, &bindings)) |ty| bindings.put(tp.name, ty) catch {};
        };
        bindAlternativeCaptures(self.l, fd, &bindings);
        return bindings;
    }

    /// Whether `name` is introduced only inside the alternatives of a bound
    /// of `fd`'s parameters (`$T/i64 | []$E`): the selected alternative binds
    /// it, so no argument needs to.
    pub fn introducedByAlternative(fd: *const ast.FnDecl, name: []const u8) bool {
        for (fd.type_params) |tp| for (tp.protocol_constraints) |c| {
            if (c.data != .bound_alternatives) continue;
            for (c.data.bound_alternatives.alternatives) |alt| if (!noBinderNamed(alt, name)) return true;
        };
        return false;
    }

    fn noBinderNamed(node: *const Node, name: []const u8) bool {
        const Find = struct {
            name: []const u8,
            pub fn binder(f: @This(), n: []const u8) bool {
                return !std.mem.eql(u8, f.name, n);
            }
        };
        return ast.eachBinder(node, Find{ .name = name });
    }

    /// The type a `$T: Type = D` parameter's default `D` names, read where `fd`
    /// is declared under the binders the call has bound so far.
    fn typeParamDefault(self: GenericResolver, fd: *const ast.FnDecl, name: []const u8, bound: *const std.StringHashMap(TypeId)) ?TypeId {
        const default_expr = for (fd.params) |*param| {
            if (!std.mem.eql(u8, param.name, name)) continue;
            if (!self.declaresTypeSlot(fd, param)) return null;
            break param.default_expr orelse return null;
        } else return null;
        var in_scope = self.formationBindings(fd, bound);
        defer in_scope.deinit();
        var scope = installTypeBindings(self.l, in_scope);
        defer scope.exit();
        const saved = self.l.lexicalContext();
        defer self.l.restoreLexicalContext(saved);
        self.l.setFunctionContext(fd);
        const ty = self.l.resolveTypeArg(default_expr);
        return if (ty == .unresolved) null else ty;
    }

    /// An argument's type where its parameter is written: under the signature
    /// a callable bound spells, as it lowers, and otherwise under no target,
    /// since what it binds is the argument's own type. The bound reads `fd`'s
    /// binders as the call has bound them so far.
    fn argumentType(self: GenericResolver, fd: *const ast.FnDecl, bound: *const std.StringHashMap(TypeId), param_type: *const Node, arg: *const Node) TypeId {
        const sig = if (Lowering.callableBound(param_type) != null) sig: {
            var in_scope = self.formationBindings(fd, bound);
            defer in_scope.deinit();
            // A binder the call has not bound yet types nothing in the bound.
            for (fd.type_params) |tp| if (!bound.contains(tp.name)) in_scope.put(tp.name, .unresolved) catch unreachable;
            var scope = installTypeBindings(self.l, in_scope);
            defer scope.exit();
            break :sig self.l.boundCallableSig(param_type);
        } else null;
        var demand = self.l.enterDemand(if (sig) |s| .{ .callable = s } else .none);
        defer demand.restore();
        return self.l.inferExprType(arg);
    }

    /// What an `@Init` binder's target resolves under: the names in force at the
    /// call, the instance's binders over them, and the call's own over those. A
    /// binder of `fd` the call left unbound names nothing.
    fn formationBindings(self: GenericResolver, fd: *const ast.FnDecl, bound: *const std.StringHashMap(TypeId)) std.StringHashMap(TypeId) {
        var in_scope = if (self.l.type_bindings) |tb| tb.clone() catch unreachable else std.StringHashMap(TypeId).init(self.l.alloc);
        if (self.l.impl_binder_seed) |seed| {
            var it = seed.iterator();
            while (it.next()) |e| in_scope.put(e.key_ptr.*, e.value_ptr.*) catch unreachable;
        }
        for (fd.type_params) |tp| {
            if (bound.get(tp.name)) |ty| {
                in_scope.put(tp.name, ty) catch unreachable;
            } else _ = in_scope.remove(tp.name);
        }
        return in_scope;
    }

    /// What an `@Init` binder binds to, its target read under `target_scope`.
    /// Null before `target_scope` is built, and while the target awaits a binder
    /// the call left unbound.
    fn formedBinding(
        self: GenericResolver,
        target_scope: ?std.StringHashMap(TypeId),
        param_type: *const Node,
        tp_name: []const u8,
        arg: *const Node,
        arg_ty: TypeId,
    ) ?TypeId {
        const in_scope = target_scope orelse return null;
        var scope = installTypeBindings(self.l, in_scope);
        defer scope.exit();
        const target_node = init_plan.boundTargetNode(param_type) orelse return null;
        if (init_plan.awaitsBinder(self.l, target_node)) return null;
        return self.l.initBinderType(param_type, tp_name, arg, arg_ty);
    }

    /// The element type a bare `.[…]` binds from its elements, as arguments
    /// bind one `$T`. An element inference cannot type (`null`, `.a`) binds
    /// nothing.
    pub fn elementBinding(self: GenericResolver, elements: []const *Node) ?TypeId {
        var bound: ?TypeId = null;
        for ([2]bool{ false, true }) |literal_round| {
            for (elements) |elem| {
                if (elem.data == .spread_expr) {
                    if (literal_round) continue;
                    const fields = self.l.literalSpreadTypes(elem.data.spread_expr.operand) orelse continue;
                    defer self.l.alloc.free(fields);
                    for (fields) |field| {
                        if (field.ty == .void or field.ty == .unresolved or field.ty == .noreturn) continue;
                        bound = widerBinding(self.l, bound, field.ty);
                    }
                    continue;
                }
                if (isContextualArgument(self.l, elem) != literal_round) continue;
                if (literal_round and bound != null and contextualArgumentFits(self.l, elem, bound.?)) continue;
                const ty = self.l.inferExprType(elem);
                if (ty == .void or ty == .unresolved or ty == .noreturn) continue;
                bound = widerBinding(self.l, bound, ty);
            }
        }
        return bound;
    }

    /// Whether the routine answers the return of `fd` called under `bindings`.
    fn answeredInline(self: GenericResolver, fd: *const ast.FnDecl, bindings: std.StringHashMap(TypeId)) bool {
        var scope = installTypeBindings(self.l, bindings);
        defer scope.exit();
        return lower_returns.answersReturn(self.l, fd);
    }

    /// Infer the return type of a generic function call by resolving type bindings.
    pub fn inferGenericReturnType(self: GenericResolver, fd: *const ast.FnDecl, c: *const ast.Call) TypeId {
        return self.inferReturn(fd, c, null);
    }

    pub fn inferReturn(self: GenericResolver, fd: *const ast.FnDecl, c: *const ast.Call, local: ?*lower_template.Local) TypeId {
        if (Lowering.isPackFn(fd)) if (lower_pack.packCallReturn(self.l, fd, c)) |ty| return ty;
        // ONE binding builder: the same `buildTypeBindings` the lowering /
        // monomorphization path uses, so plan-side return typing can't
        // disagree with the instance actually dispatched. A builder that binds
        // only BARE `$T` value params leaves a structured param (`[]$T`, `*$T`)
        // unbound, so the planned return type of e.g. `gfirst(xs: []$T) -> T`
        // is the `T` stub and print's Any boxing mis-tags the value.
        var tmp_bindings = self.buildTypeBindings(fd, c.args);
        defer tmp_bindings.deinit();
        if (local) |env| env.bind(&tmp_bindings);
        // An inline call's comptime arguments tell the instances the routine
        // answers apart.
        const saved_inline_call = self.l.inline_call;
        defer self.l.inline_call = saved_inline_call;
        const inline_call: ?lower_returns.InlineCall = if (Lowering.hasComptimeParams(fd) and !Lowering.isPackFn(fd) and self.answeredInline(fd, tmp_bindings))
            lower_returns.typedInlineCall(self.l, fd, c.args, tmp_bindings)
        else
            null;
        defer if (inline_call) |call| call.deinit(self.l.alloc);
        self.l.inline_call = inline_call;

        // A TYPE param the arguments leave unbound resolves as `.unresolved`:
        // its return leaf names the template's own parameter, which has no
        // declaration to find, and the call path owns the `cannot infer`
        // diagnostic for it.
        for (fd.type_params) |tp| {
            if (!self.bindsTypeArgument(tp, fd.body.source_file)) continue;
            if (tmp_bindings.contains(tp.name)) continue;
            tmp_bindings.put(tp.name, .unresolved) catch {};
        }

        // Resolve return type with whatever bindings we built. Even an
        // empty `tmp_bindings` is a valid input — non-generic literal
        // return types (e.g. `walk(..$args) -> string`) still need to
        // resolve through `resolveTypeWithBindings` rather than fall back
        // to `.i64`. A blanket `.i64` silently misclassifies a pack-fn call
        // whose return type is a fixed literal: every consumer (e.g. print's
        // pack-shape mangling) then infers `i64` and routes the value through
        // the wrong Any tag.
        var scope = TypeBindingScope.enter(self.l, tmp_bindings);
        defer scope.exit();
        // Resolve the return type in the function's DEFINING module, exactly
        // as `monomorphizeFunction` does — so a name in the return type (e.g.
        // the error set of a value-failable `(… , !E)`) resolves to the SAME
        // TypeId the instance's real signature uses, not whatever a re-export
        // alias at the call site resolves it to. The pin is what keeps a
        // re-exported generic value-failable's `!E` an error, so the
        // planned call result carries a channel `errorChannelOf` can read.
        // The binding-building above
        // stays in the call-site context (its args are typed there).
        const saved_src = self.l.lexicalContext();
        defer self.l.restoreLexicalContext(saved_src);
        self.l.setFunctionContext(fd);
        const saved_scope = self.l.scope;
        const saved_values = self.l.comptime_value_bindings;
        const saved_nodes = self.l.comptime_param_nodes;
        defer if (local != null) {
            self.l.scope = saved_scope;
            self.l.comptime_value_bindings = saved_values;
            self.l.comptime_param_nodes = saved_nodes;
        };
        if (local) |env| {
            self.l.scope = &env.scope;
            self.l.enterTypeView(env.types);
            self.l.comptime_value_bindings = env.instance.values;
            self.l.comptime_param_nodes = env.nodes;
            if (inline_call == null) self.l.inline_call = env.call;
        }
        if (lower_returns.answersReturn(self.l, fd)) return self.l.resolveReturnType(fd);
        return self.l.resolveTypeWithBindings(fd.return_type.?);
    }
};

/// Whether `ty` leaves a signature slot undecided.
fn carriesUnresolved(l: *Lowering, ty: TypeId) bool {
    if (ty == .unresolved) return true;
    const sig = l.callableSigOf(ty) orelse return false;
    for (sig.params) |p| if (p == .unresolved) return true;
    return sig.ret == .unresolved;
}

/// The per-element types of a `.pack` binding, or null for any other type.
fn packElements(l: *Lowering, ty: TypeId) ?[]const TypeId {
    if (ty == .unresolved or ty.isBuiltin()) return null;
    const info = l.module.types.get(ty);
    return if (info == .pack) info.pack.elements else null;
}

/// Scoped override of `Lowering.type_bindings`: install a binding set for the
/// duration of a substitution, restoring the prior set on `exit`.
///
/// Installing the map INSTALLS PACK EXPANSION with it. A `.pack` binding — what
/// `$F/(..$A)` binds A to — is read off the pack maps, not off `type_bindings`,
/// so a `Closure(..A)` resolved without them collapses to a 0-arity shape that
/// reaches codegen.
pub const TypeBindingScope = struct {
    l: *Lowering,
    saved: ?std.StringHashMap(TypeId),
    saved_pack_arg_types: ?std.StringHashMap([]const TypeId),
    saved_pack_bindings: ?std.StringHashMap([]const TypeId),
    packs: ?std.StringHashMap([]const TypeId),

    pub fn enter(l: *Lowering, bindings: std.StringHashMap(TypeId)) TypeBindingScope {
        var scope = TypeBindingScope{
            .l = l,
            .saved = l.type_bindings,
            .saved_pack_arg_types = l.pack_arg_types,
            .saved_pack_bindings = l.pack_bindings,
            .packs = null,
        };
        l.type_bindings = bindings;

        var probe = bindings.valueIterator();
        const has_pack = while (probe.next()) |v| {
            if (packElements(l, v.*) != null) break true;
        } else false;
        if (!has_pack) return scope;

        var packs = std.StringHashMap([]const TypeId).init(l.alloc);
        if (l.pack_arg_types) |current| {
            var it = current.iterator();
            while (it.next()) |e| packs.put(e.key_ptr.*, e.value_ptr.*) catch {};
        }
        var it = bindings.iterator();
        while (it.next()) |e| {
            if (packElements(l, e.value_ptr.*)) |elems| packs.put(e.key_ptr.*, elems) catch {};
        }
        scope.packs = packs;
        l.pack_arg_types = packs;
        l.pack_bindings = packs;
        return scope;
    }

    pub fn exit(self: *TypeBindingScope) void {
        self.l.type_bindings = self.saved;
        self.l.pack_arg_types = self.saved_pack_arg_types;
        self.l.pack_bindings = self.saved_pack_bindings;
        if (self.packs) |*p| p.deinit();
    }
};

/// Add to `bindings` the captures of the alternative each bound binder of
/// `fd` selects (`$T/i64 | []$E` binds `E` when `T` is a slice). A binder that
/// matches no alternative adds none; its bound check reports it.
fn bindAlternativeCaptures(l: *Lowering, fd: *const ast.FnDecl, bindings: *std.StringHashMap(TypeId)) void {
    for (fd.type_params) |tp| for (tp.protocol_constraints) |c| {
        if (c.data != .bound_alternatives) continue;
        const ty = bindings.get(tp.name) orelse continue;
        const saved = l.type_bindings;
        l.type_bindings = bindings.*;
        defer l.type_bindings = saved;
        var selected = lower_bound.selectAlternative(l, c.data.bound_alternatives, ty) orelse continue;
        defer selected.deinit();
        var it = selected.iterator();
        while (it.next()) |e| if (!bindings.contains(e.key_ptr.*)) bindings.put(e.key_ptr.*, e.value_ptr.*) catch @panic("out of memory");
    };
}

/// Install `bindings` as the substitution in force, pack expansion included,
/// until the returned scope exits.
pub fn installTypeBindings(l: *Lowering, bindings: std.StringHashMap(TypeId)) TypeBindingScope {
    return TypeBindingScope.enter(l, bindings);
}
