const std = @import("std");
const ast = @import("../ast.zig");
const imports = @import("../imports.zig");
const types = @import("types.zig");
const inst = @import("inst.zig");
const errors = @import("../errors.zig");
const type_resolver = @import("type_resolver.zig");
const resolver = @import("resolver.zig");

const Node = ast.Node;
const TypeId = types.TypeId;

/// Owned copy of a generic struct template (AST pointers are copied/interned to survive imports)
pub const StructTemplate = struct {
    name: []const u8,
    type_params: []const TemplateParam,
    field_names: []const []const u8,
    /// Raw AST pointers, copied from heap nodes; null for a field whose type
    /// is its default's.
    field_type_nodes: []const ?*const Node,
    // The authoring `StructDecl` — the NON-optional identity that selects this
    // template's method bodies at instantiation. Stamped per-instance into
    // `struct_instance_author` from the SAME template that builds the layout, so
    // layout-author and body-author are one object and can never re-diverge (a
    // method body is resolved via this decl's own `methods`, never by the global
    // last-wins `fn_ast_map["Name.method"]`).
    decl: *const ast.StructDecl,
    // The module that DECLARED this template. Instantiation resolves the
    // field type nodes in THIS source context, not the (possibly cross-module)
    // instantiation site — so a field naming a type visible only in the
    // template's module resolves correctly, and the source-aware nominal leaf
    // classifies main vs imported by the TEMPLATE's file (an undeclared field
    // type or a value param used as a type is diagnosed at the right authority,
    // never silently stubbed). Null only when the decl carried no source file
    // (synthesized / comptime registration).
    source_file: ?[]const u8 = null,
};
pub const TemplateParam = struct {
    name: []const u8,
    is_type_param: bool, // true for $T: Type, false for $N: u32
    is_variadic: bool = false, // `..$Ts: []Type` — binds remaining type args as a pack
    // Declared constraint type NAME for a value (non-type) param (`$K: u32` →
    // "u32"), used to range-check the folded arg at instantiation; null for a
    // type/variadic param or when the constraint isn't a plain type name.
    value_type: ?[]const u8 = null,
};

pub const ProtocolMethodInfo = struct {
    name: []const u8,
    param_types: []const TypeId, // excluding self
    ret_type: TypeId, // a `Self` return is encoded as *void
    // Era-2 per-method erasability: true iff the signature is expressible
    // with `Self` unknown (`Self` only as the receiver). An excluded method
    // has no vtable / `inline` slot; erased dispatch refuses it and points at
    // the generic-bound path. Conformance still requires an impl for it.
    dispatchable: bool = true,
    // When !dispatchable: the first offending parameter's name, or null
    // when the return type is what mentions `Self`.
    self_param: ?[]const u8 = null,
};

/// Where a protocol method's signature mentions `Self` outside the receiver:
/// the first offending parameter's name, or `param_name = null` for the
/// return type.
pub const SelfOccurrence = struct {
    param_name: ?[]const u8,
};

/// True when `node` (a type-expr AST) names `Self` ANYWHERE — at the leaf or
/// nested inside any compound: `*Self`, `[*]Self`, `?Self`, `[]Self`,
/// `[2]Self`, `Box(Self)`, fn/closure types, multi-return lists. The
/// `"]Self"` suffix check covers sentinel slices (`[:0]Self`), which the
/// parser folds into a flat `type_expr` name.
pub fn typeNodeContainsSelf(node: *const Node) bool {
    return switch (node.data) {
        .type_expr => |te| te.namesSelf() or std.mem.endsWith(u8, te.name, "]Self"),
        .identifier => |id| !id.is_raw and std.mem.eql(u8, id.name, "Self"),
        .pointer_type_expr => |pt| typeNodeContainsSelf(pt.pointee_type),
        .many_pointer_type_expr => |mp| typeNodeContainsSelf(mp.element_type),
        .optional_type_expr => |opt| typeNodeContainsSelf(opt.inner_type),
        .slice_type_expr => |st| typeNodeContainsSelf(st.element_type),
        .array_type_expr => |at| typeNodeContainsSelf(at.element_type),
        .parameterized_type_expr => |pt| blk: {
            for (pt.args) |arg| {
                if (typeNodeContainsSelf(arg)) break :blk true;
            }
            break :blk false;
        },
        .function_type_expr => |ft| blk: {
            for (ft.param_types) |p| {
                if (typeNodeContainsSelf(p)) break :blk true;
            }
            break :blk if (ft.return_type) |rt| typeNodeContainsSelf(rt) else false;
        },
        .closure_type_expr => |ct| blk: {
            for (ct.param_types) |p| {
                if (typeNodeContainsSelf(p)) break :blk true;
            }
            break :blk if (ct.return_type) |rt| typeNodeContainsSelf(rt) else false;
        },
        .return_type_expr => |rt| blk: {
            for (rt.field_types) |f| {
                if (typeNodeContainsSelf(f)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// Era-2 erasability classifier: where (if anywhere) `method`'s signature
/// mentions `Self` outside the receiver. The receiver is already stripped by
/// the parser (`params` are the extra args only), so any hit makes the method
/// non-dispatchable — with `Self` unknown at an erased call site, the
/// signature is not expressible. Null = dispatchable.
pub fn protocolMethodSelfOccurrence(method: ast.ProtocolMethodDecl) ?SelfOccurrence {
    for (method.params, 0..) |p, i| {
        if (typeNodeContainsSelf(p)) {
            const pname: ?[]const u8 = if (i < method.param_names.len) method.param_names[i] else null;
            return .{ .param_name = pname };
        }
    }
    if (method.return_type) |rt| {
        if (typeNodeContainsSelf(rt)) return .{ .param_name = null };
    }
    return null;
}

pub const ProtocolDeclInfo = struct {
    name: []const u8,
    kind: ast.ProtocolKind,
    methods: []const ProtocolMethodInfo,

    /// True for the kind whose values are erased ({ctx, typeId, vtable}).
    pub fn isErased(self: ProtocolDeclInfo) bool {
        return self.kind == .erased;
    }
};

pub const ModuleConstInfo = struct {
    value: *const Node,
    ty: TypeId,
    declared_type: ?TypeId = null,
    poisoned: bool = false,
};

pub fn isIntegralFloat(v: f64) bool {
    return std.math.isFinite(v) and @trunc(v) == v;
}

/// An integral `f64` (`4.0`) → its exact value; a non-integral (`4.5`),
/// infinite, NaN, or out-of-`i128`-range float → null. THE single place
/// the "an integral float counts as an integer count" rule lives, shared by the
/// `.float_literal` leaf of `evalConstIntExpr` (a direct `[4.0]T` dim) and
/// `moduleConstInt` (a float-typed module const `N : f64 : 4.0` used as a
/// count). One source, so an integral float resolves to the SAME integer at
/// every dimension / lane / count / value-param / inline-for site; positivity
/// and u32-range are still enforced downstream by `foldDimU32`.
pub fn floatToIntExact(v: f64) ?i128 {
    if (!isIntegralFloat(v)) return null;
    if (v < -0x1p127 or v >= 0x1p127) return null;
    return @intFromFloat(v);
}

/// A frame in the chain of module consts currently being folded by
/// `moduleConstInt`. Stack-allocated (each recursive frame lives on the Zig
/// call stack), so cycle detection needs no allocation.
const ModuleConstFrame = struct {
    name: []const u8,
    parent: ?*const ModuleConstFrame,
};

fn moduleConstFrameContains(frame: ?*const ModuleConstFrame, name: []const u8) bool {
    var cur = frame;
    while (cur) |c| : (cur = c.parent) {
        if (std.mem.eql(u8, c.name, name)) return true;
    }
    return false;
}

/// `<IntType>.min` / `.max` for a receiver that is a bare builtin type NAME —
/// the answer a ctx with no type-resolution state can still give. A backtick
/// raw receiver names a value, not a type.
pub fn builtinNameLimit(table: *types.TypeTable, receiver: *const Node, field: []const u8) ?i128 {
    if (!type_resolver.TypeResolver.isIntLimitField(field)) return null;
    const name = switch (receiver.data) {
        .identifier => |id| if (id.is_raw) return null else id.name,
        .type_expr => |te| if (te.is_raw) return null else te.name,
        else => return null,
    };
    const ty = type_resolver.TypeResolver.resolvePrimitive(name) orelse return null;
    return table.integerBound(ty, std.mem.eql(u8, field, "max"));
}

/// Folding context for a module-const EXPRESSION RHS (`N :: M + 1`): a leaf name
/// resolves to another module const via `moduleConstInt`, recursively, so the
/// SAME shared `evalConstIntExpr` that folds an inline dim expression (`[M + 1]`)
/// also folds an expression hidden behind a const name. `frame` is the chain of
/// const names currently being resolved; a name already on it is a cyclic
/// definition (`N :: N`; `N :: M + 1; M :: N`) — which has no compile-time
/// integer value — so it folds to null (→ the clean "not a compile-time integer
/// constant" diagnostic) rather than recursing forever. No pack arity at module
/// scope, so `lookupPackLen` is always null.
const ModuleConstCtx = struct {
    index: *const ProgramIndex,
    table: *types.TypeTable,
    frame: ?*const ModuleConstFrame,
    pub fn lookupDimName(self: ModuleConstCtx, name: []const u8) ?i128 {
        return moduleConstIntFramed(self.index, self.table, name, self.frame);
    }
    /// A module const's RHS reaches this ctx as a tree of SPELLINGS — no
    /// generic bindings, so a constructor whose width is a bound `$N` cannot
    /// resolve here. A builtin type name does, through the same
    /// `TypeTable.integerBound` every other ctx answers with.
    pub fn typeLimitInt(self: ModuleConstCtx, receiver: *const Node, field: []const u8) ?i128 {
        return builtinNameLimit(self.table, receiver, field);
    }
    pub fn lookupConstAggLen(_: ModuleConstCtx, _: []const u8) ?i64 {
        return null;
    }
    pub fn lookupConstArrayElem(_: ModuleConstCtx, _: []const u8, _: i64, _: ?ast.Span) ?i128 {
        return null;
    }
    pub fn lookupConstStructField(_: ModuleConstCtx, _: []const u8, _: []const u8, _: ?ast.Span) ?i128 {
        return null;
    }
    pub fn lookupPackLen(_: ModuleConstCtx, _: []const u8) ?i64 {
        return null;
    }
    // A type-query builtin call (`field_count`/`@sizeOf`/`@alignOf`) needs to
    // resolve a type EXPRESSION arg, which this stateless module-const ctx cannot
    // do (no `resolveTypeArg` / type-param bindings). The body-lowering ctx folds
    // these; here it is null (a module const `N :: field_count(S)` folds through
    // the source-aware path, not this global-map ctx).
    pub fn evalConstCallInt(_: ModuleConstCtx, _: *const Node) ?i64 {
        return null;
    }
    pub fn evalConstFieldAccessInt(_: ModuleConstCtx, _: *const Node) ?i64 {
        return null;
    }
    pub fn lookupQualifiedConst(_: ModuleConstCtx, _: []const u8, _: []const u8) ?i128 {
        return null;
    }
    pub fn lookupQualifiedConstFloat(_: ModuleConstCtx, _: []const u8, _: []const u8) ?f64 {
        return null;
    }
    pub fn qualifiedNameIsFloatTyped(_: ModuleConstCtx, _: []const u8, _: []const u8) bool {
        return false;
    }
    pub fn lookupQualifiedConstNode(_: ModuleConstCtx, _: *const Node) ?i128 {
        return null;
    }
    pub fn lookupQualifiedConstNodeFloat(_: ModuleConstCtx, _: *const Node) ?f64 {
        return null;
    }
    pub fn qualifiedNodeIsFloatTyped(_: ModuleConstCtx, _: *const Node) bool {
        return false;
    }
    pub fn untypedLeaf(self: ModuleConstCtx, node: *const Node) ?Untyped {
        const name = switch (node.data) {
            .identifier => |id| id.name,
            .type_expr => |te| te.name,
            else => return null,
        };
        if (moduleConstFrameContains(self.frame, name)) return null;
        const ci = self.index.lookup(.module_const, name) orelse return null;
        if (ci.declared_type != null) return null;
        const frame = ModuleConstFrame{ .name = name, .parent = self.frame };
        return untypedConst(ci.value, ModuleConstCtx{ .index = self.index, .table = self.table, .frame = &frame });
    }
    pub fn floatLeafType(self: ModuleConstCtx, node: *const Node) ?TypeId {
        return moduleFloatLeafType(self.index, node);
    }
    pub fn adoptFloatValue(_: ModuleConstCtx, value: f64, ty: TypeId, _: ast.Span) f64 {
        return if (ty == .f32) @as(f32, @floatCast(value)) else value;
    }
    pub fn lookupFloatName(self: ModuleConstCtx, name: []const u8) ?f64 {
        return moduleConstFloatFramed(self.index, self.table, name, self.frame);
    }
    /// True iff `name` names a FLOAT-valued const (see `moduleConstFloatValuedFramed`),
    /// resolved through the SAME cycle-guarded frame so a float-const leaf that
    /// references another const is judged consistently with `lookupFloatName`.
    pub fn nameIsFloatTyped(self: ModuleConstCtx, name: []const u8) bool {
        return moduleConstFloatValuedFramed(self.index, self.table, name, self.frame);
    }
};

/// True iff `ty` is a float type — one half of the float-valued-const test the
/// int folder's division arm relies on. Module consts only ever carry the builtin
/// `f32` / `f64`.
pub fn isFloatConstType(ty: TypeId) bool {
    return ty == .f32 or ty == .f64;
}

/// An untyped constant — a literal, an unannotated `::` constant bound to one,
/// numeric arithmetic or a bitwise operation over them, or a shift of an
/// untyped integer — takes its type from each use's destination. A shift's
/// amount may be a runtime value. A string carries its literal, which each use
/// lowers.
pub const Untyped = union(enum) {
    integer,
    float,
    string: ast.StringLiteral,
};

pub fn untypedConst(node: *const Node, ctx: anytype) ?Untyped {
    return switch (node.data) {
        .int_literal, .char_literal => .integer,
        .float_literal => .float,
        .string_literal => |lit| .{ .string = lit },
        .unary_op => |u| switch (u.op) {
            .negate => untypedNumeric(u.operand, ctx),
            .bit_not => untypedInteger(u.operand, ctx),
            else => null,
        },
        .binary_op => |b| untypedBinary(b, ctx),
        .identifier, .type_expr, .field_access => ctx.untypedLeaf(node),
        else => null,
    };
}

pub fn untypedBinary(b: ast.BinaryOp, ctx: anytype) ?Untyped {
    // The right operand is checked first: a chain leans left, so a typed
    // operand fails it without walking the chain.
    return switch (b.op) {
        .add, .sub, .mul, .div, .mod => blk: {
            const rhs = untypedNumeric(b.rhs, ctx) orelse break :blk null;
            const lhs = untypedNumeric(b.lhs, ctx) orelse break :blk null;
            break :blk if (lhs == .float or rhs == .float) .float else .integer;
        },
        .bit_and, .bit_or, .bit_xor => if (untypedInteger(b.rhs, ctx) != null) untypedInteger(b.lhs, ctx) else null,
        .shl, .shr => untypedInteger(b.lhs, ctx),
        else => null,
    };
}

fn untypedNumeric(node: *const Node, ctx: anytype) ?Untyped {
    const u = untypedConst(node, ctx) orelse return null;
    return if (u == .string) null else u;
}

pub fn untypedInteger(node: *const Node, ctx: anytype) ?Untyped {
    const u = untypedConst(node, ctx) orelse return null;
    return if (u == .integer) u else null;
}

pub fn isAdaptableFloat(node: *const Node, ctx: anytype) bool {
    const u = untypedConst(node, ctx) orelse return false;
    return u == .float;
}

/// The literal an untyped string constant names.
pub fn untypedString(node: *const Node, ctx: anytype) ?ast.StringLiteral {
    const u = untypedConst(node, ctx) orelse return null;
    return if (u == .string) u.string else null;
}

pub fn floatOperandTypes(b: ast.BinaryOp, lhs: ?TypeId, rhs: ?TypeId, ctx: anytype) struct { lhs: ?TypeId, rhs: ?TypeId } {
    const adapts = switch (b.op) {
        .add, .sub, .mul, .div, .mod, .eq, .neq, .lt, .lte, .gt, .gte => true,
        else => false,
    };
    const left = adapts and isAdaptableFloat(b.lhs, ctx);
    const right = adapts and isAdaptableFloat(b.rhs, ctx);
    return .{
        .lhs = if (left and !right and (rhs == .f32 or rhs == .f64)) rhs else lhs,
        .rhs = if (right and !left and (lhs == .f32 or lhs == .f64)) lhs else rhs,
    };
}

pub fn constFloatType(node: *const Node, ctx: anytype) ?TypeId {
    return switch (node.data) {
        .float_literal => .f64,
        .unary_op => |u| if (u.op == .negate) constFloatType(u.operand, ctx) else null,
        .binary_op => |b| blk: {
            const operands = floatOperandTypes(b, constFloatType(b.lhs, ctx), constFloatType(b.rhs, ctx), ctx);
            break :blk operands.lhs orelse operands.rhs;
        },
        else => ctx.floatLeafType(node),
    };
}

pub fn moduleUntypedLeaf(index: *const ProgramIndex, table: *types.TypeTable, node: *const Node) ?Untyped {
    return (ModuleConstCtx{ .index = index, .table = table, .frame = null }).untypedLeaf(node);
}

pub fn moduleFloatLeafType(index: *const ProgramIndex, node: *const Node) ?TypeId {
    const name = switch (node.data) {
        .identifier => |id| id.name,
        .type_expr => |te| te.name,
        .field_access => |fa| {
            const receiver = switch (fa.object.data) {
                .type_expr => |te| if (te.is_raw) return null else te.name,
                .identifier => |id| if (id.is_raw) return null else id.name,
                else => return null,
            };
            if (type_resolver.TypeResolver.floatLimitFor(receiver, fa.field) == null) return null;
            return type_resolver.TypeResolver.resolvePrimitive(receiver);
        },
        else => return null,
    };
    const ci = index.lookup(.module_const, name) orelse return null;
    return if (isFloatConstType(ci.ty)) ci.ty else null;
}

pub fn evalConstFloatInit(node: *const Node, ctx: anytype, ty: TypeId) ?f64 {
    if (!isFloatValuedExpr(node, ctx)) {
        if (evalConstIntExpr(node, ctx)) |iv| return types.floatFromInt(iv, ty);
    }
    const value = evalConstFloatExpr(node, ctx) orelse return null;
    if (isAdaptableFloat(node, ctx)) return ctx.adoptFloatValue(value, ty, node.span);
    return if (ty == .f32) @as(f32, @floatCast(value)) else value;
}

/// True iff `name` is a FLOAT-valued module const — judged by the const's VALUE,
/// not only its DECLARED type, so it catches both a typed float const
/// (`K : f64 : 4.0`, `F : f64 : 2.5`) AND an UNTYPED float-EXPRESSION const
/// (`ME :: 4.0 + 1.0`), whose pass-0 placeholder type is `i64` even though its
/// value is float. The int folder's division arm consults this to tell a FLOAT
/// division apart from an integer one even when both operands fold to integers
/// (`K / 3`, `ME / 3`). `frame` cycle-guards a const whose value references
/// another const; a name already on the chain has no compile-time value → not
/// float-valued.
fn moduleConstFloatValuedFramed(index: *const ProgramIndex, table: *types.TypeTable, name: []const u8, parent: ?*const ModuleConstFrame) bool {
    if (moduleConstFrameContains(parent, name)) return false;
    const ci = index.lookup(.module_const, name) orelse return false;
    if (ci.poisoned) return false;
    if (isFloatConstType(ci.ty)) return true;
    var frame = ModuleConstFrame{ .name = name, .parent = parent };
    return isFloatValuedExpr(ci.value, ModuleConstCtx{ .index = index, .table = table, .frame = &frame });
}

/// A module const may serve as an integer COUNT only when its DECLARED type is
/// numeric — an integer of any width or a float (an integral float folds to its
/// int via `floatToIntExact`). `moduleConstIntFramed` consults this so a count
/// is gated on `ModuleConstInfo.ty`, not just the shape of the initializer node:
/// a `string`/`bool`/pointer/struct-typed const can never be folded into a count
/// off an integer-looking initializer — reading the `int_literal` node of
/// `N : string : 4` would fold `[N]i64` to 4 and ignore the `string` annotation.
pub fn isCountableConstType(table: *const types.TypeTable, ty: TypeId) bool {
    return switch (ty) {
        .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64, .usize, .isize, .f32, .f64 => true,
        else => if (ty.isBuiltin()) false else switch (table.get(ty)) {
            .signed, .unsigned => true,
            else => false,
        },
    };
}

fn moduleConstIntFramed(index: *const ProgramIndex, table: *types.TypeTable, name: []const u8, parent: ?*const ModuleConstFrame) ?i128 {
    if (moduleConstFrameContains(parent, name)) return null;
    const ci = index.lookup(.module_const, name) orelse return null;
    if (!isCountableConstType(table, ci.ty)) return null;
    var frame = ModuleConstFrame{ .name = name, .parent = parent };
    const ctx = ModuleConstCtx{ .index = index, .table = table, .frame = &frame };
    if (ci.ty == .f32) return floatToIntExact(evalConstFloatInit(ci.value, ctx, ci.ty) orelse return null);
    return evalConstIntExpr(ci.value, ctx);
}

/// A name bound to a module-global integer constant → its value, else null.
/// SINGLE source for both array-dimension resolvers — the stateful
/// body-lowering path (`Lowering.comptimeIntNamed`) and the stateless
/// registration-time path (`type_bridge.StatelessInner`). They must agree on
/// which named consts a `[N]T` dimension resolves to; if they diverge, an array
/// laid out via a type alias (`Arr :: [N]T`, stateless) gets a different length
/// than the direct form (`a : [N]T`, stateful) — that miscompile class.
/// Every const's RHS is folded through the shared `evalConstIntExpr`, so an
/// untyped (`N :: 16`) / typed (`N : i64 : 16`) literal, an integral float
/// (`N : f64 : 4.0` → 4, via `floatToIntExact`; `4.5` → null), AND an expression
/// RHS over other consts (`M :: 2; N :: M + 1` → 3) all resolve identically and
/// everywhere a count is accepted. Cyclic consts fold to null (see
/// `ModuleConstCtx`).
pub fn moduleConstInt(index: *const ProgramIndex, table: *types.TypeTable, name: []const u8) ?i128 {
    return moduleConstIntFramed(index, table, name, null);
}

fn moduleConstFloatFramed(index: *const ProgramIndex, table: *types.TypeTable, name: []const u8, parent: ?*const ModuleConstFrame) ?f64 {
    if (moduleConstFrameContains(parent, name)) return null;
    const ci = index.lookup(.module_const, name) orelse return null;
    if (!isCountableConstType(table, ci.ty)) return null;
    var frame = ModuleConstFrame{ .name = name, .parent = parent };
    return evalConstFloatInit(ci.value, ModuleConstCtx{ .index = index, .table = table, .frame = &frame }, ci.ty);
}

pub fn moduleConstFloat(index: *const ProgramIndex, table: *types.TypeTable, name: []const u8) ?f64 {
    return moduleConstFloatFramed(index, table, name, null);
}

/// True iff `name` is a FLOAT-valued module const — judged by VALUE, so it covers
/// a typed float const (`K : f64 : 4.0`), an untyped float-EXPRESSION const
/// (`ME :: 4.0 + 1.0`, whose placeholder type is `i64`), and a non-integral float
/// const (`F : f64 : 2.5`). SINGLE source for the stateful (`Lowering`) and
/// stateless (`type_bridge`) division-arm float checks, so they agree on which
/// const-leaf divisions are float.
pub fn moduleConstIsFloatTyped(index: *const ProgramIndex, table: *types.TypeTable, name: []const u8) bool {
    return moduleConstFloatValuedFramed(index, table, name, null);
}

pub fn isFloatValuedExpr(node: *const Node, ctx: anytype) bool {
    return switch (node.data) {
        .float_literal => true,
        .int_literal => false,
        .char_literal => false,
        .identifier => |id| ctx.nameIsFloatTyped(id.name) or qualifiedDottedIsFloat(id.name, ctx),
        .type_expr => |te| ctx.nameIsFloatTyped(te.name) or qualifiedDottedIsFloat(te.name, ctx),
        .field_access => |fa| blk: {
            // A backtick RAW receiver (`` `f64.epsilon ``) is an ordinary field
            // READ on a value whose spelling shadows a builtin type, NOT the
            // numeric-limit accessor — so it is not a float leaf. Only a BARE type receiver folds to a float limit.
            const obj_name: ?[]const u8 = switch (fa.object.data) {
                .identifier => |id| if (id.is_raw) null else id.name,
                .type_expr => |te| if (te.is_raw) null else te.name,
                else => null,
            };
            if (obj_name) |on| {
                if (type_resolver.TypeResolver.floatLimitFor(on, fa.field) != null) break :blk true;
                // A QUALIFIED-import-member float const (`m.PI`): so
                // the int folder's division guard classifies `m.K / 3` as float
                // division exactly as it does a bare `K / 3`.
                if (ctx.qualifiedNameIsFloatTyped(on, fa.field)) break :blk true;
            }
            if (ctx.qualifiedNodeIsFloatTyped(node)) break :blk true;
            break :blk false;
        },
        .unary_op => |u| isFloatValuedExpr(u.operand, ctx),
        .binary_op => |b| isFloatValuedExpr(b.lhs, ctx) or isFloatValuedExpr(b.rhs, ctx),
        else => false,
    };
}

/// A namespace-qualified const written in TYPE-argument position (`@Vector(m.N,
/// f32)`, a generic value-param `Vec(m.N, …)`) reaches the const folders as a
/// SINGLE dotted name — a `type_expr` / `identifier` whose `name` is `"m.N"` —
/// not the `field_access` node the EXPRESSION position (`[m.N]T`) produces.
/// Split on the LAST `.` so the complete namespace prefix is preserved
/// (`facade.engine_alias.N` -> prefix `facade.engine_alias`, member `N`). The
/// lowering context proves every prefix edge; stateless contexts simply return
/// null as before. Null for an unqualified name (no `.`).
fn qualifiedDottedInt(name: []const u8, ctx: anytype) ?i128 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    return ctx.lookupQualifiedConst(name[0..dot], name[dot + 1 ..]);
}
fn qualifiedDottedFloat(name: []const u8, ctx: anytype) ?f64 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    return ctx.lookupQualifiedConstFloat(name[0..dot], name[dot + 1 ..]);
}
fn qualifiedDottedIsFloat(name: []const u8, ctx: anytype) bool {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return false;
    return ctx.qualifiedNameIsFloatTyped(name[0..dot], name[dot + 1 ..]);
}

/// Evaluate a constant integer expression to its exact value. THE single
/// integer-expression folder for the compiler — untyped integer constants,
/// array dimensions (`[N]T`, `[M + 1]T`), `@Vector` lane counts
/// (`@Vector(N, f32)`), generic value-param args (`Vec(N, f32)`), and
/// `inline for 0..M` bounds all route here so they cannot disagree on what a
/// given expression evaluates to (the two-resolver class of bug). Folds
/// `+ - * / %` and unary `-`, and over untyped operands `<< >> & | ^ ~`, in
/// `i128` over int literals, integral float literals (`[4.0]T` → 4, via
/// `floatToIntExact`), and named module / comptime consts — recursively, so
/// nested and parenthesised forms (`[M + N - 1]`, `[(M + 1) * 2]`) fold (a
/// grouping `(…)` carries no AST node; the parser returns the inner expression).
///
/// ONE exception keeps a float operation out of integer arithmetic: a `/` whose
/// lhs/rhs is float-valued (`5.0 / 2.0`, `K / 3` with `K : f64 : 4.0`) is FLOAT
/// division, NOT integer truncation, so this folder refuses it (`isFloatValuedExpr`)
/// and lets `evalConstFloatExpr` + the unified narrowing rule see the true
/// value. `+ - *` need no such guard — they agree between int and
/// float arithmetic for the integral operands this folder ever sees.
///
/// Leaves resolve through the ctx, so each call site shares the SAME folding
/// logic while contributing its own bindings:
///   - `ctx.lookupDimName(name)` — a name bound to a compile-time integer. The
///     stateful body-lowering ctx sees comptime constants, generic `$N` value
///     bindings, and module consts; the stateless registration ctx sees module
///     consts only.
///   - `ctx.lookupPackLen(name)` — a `<pack>.len` leaf → the pack's
///     monomorphised arity. Only the body-lowering ctx knows pack arities; the
///     stateless ctx returns null.
///   - `ctx.typeLimitInt(receiver, field)` — a `<IntType>.min`/`.max` leaf →
///     the queried type's limit. The receiver is a NODE, so a ctx that resolves
///     type constructors answers for `@int(2, .unsigned).max` as well as for a
///     spelling.
///
/// Returns null when any operand is not a compile-time integer (a runtime value,
/// a non-comptime call, an unbound name), a shift amount is negative, or the
/// arithmetic overflows `i128` / divides by zero: the caller then emits the
/// clean compile-halting diagnostic, never a fabricated length / lane count /
/// value-param.
pub fn evalConstIntExpr(node: *const Node, ctx: anytype) ?i128 {
    return foldConstInt(node, ctx) catch null;
}

pub const IntConstFault = error{ Overflow, DivisionByZero };

/// `evalConstIntExpr`, reporting an overflow or a division by zero.
pub fn foldConstInt(node: *const Node, ctx: anytype) IntConstFault!?i128 {
    if (isFloatValuedExpr(node, ctx)) return floatToIntExact(evalConstFloatExpr(node, ctx) orelse return null);
    return switch (node.data) {
        .int_literal => |lit| @as(u64, @bitCast(lit.value)),
        .char_literal => |lit| lit.value,
        .default_value => 0,
        // An integral float literal (`[4.0]T`) folds to its integer; `4.5` → null.
        .float_literal => |lit| floatToIntExact(lit.value),
        .identifier => |id| ctx.lookupDimName(id.name) orelse qualifiedDottedInt(id.name, ctx),
        .type_expr => |te| ctx.lookupDimName(te.name) orelse qualifiedDottedInt(te.name, ctx),
        .field_access => |fa| blk: {
            // A backtick RAW receiver (`` `i64.max ``, `` `f64.epsilon ``) is an
            // ordinary field READ on a value whose spelling shadows a builtin
            // type name, NOT a numeric-limit / pack-arity accessor — so it is
            // never a compile-time leaf here; its field is a runtime value.
            // Only a BARE type/name receiver folds a
            // `<pack>.len` / `<IntType>.min`/`.max`. Mirrors the same `is_raw`
            // guard `isFloatValuedExpr` already applies, so the const cluster
            // (this folder, `evalConstFloatExpr`, `isFloatValuedExpr`) agrees.
            const obj_name: ?[]const u8 = switch (fa.object.data) {
                .identifier => |id| if (id.is_raw) null else id.name,
                .type_expr => |te| if (te.is_raw) null else te.name,
                else => null,
            };
            if (obj_name) |on| {
                // `<pack>.len` resolves to the monomorphised arity (e.g. an
                // `inline for 0..xs.len` bound); `<array const>.len` to the
                // const's element count.
                if (std.mem.eql(u8, fa.field, "len")) {
                    if (ctx.lookupPackLen(on)) |n| break :blk n;
                    if (ctx.lookupConstAggLen(on)) |n| break :blk n;
                    break :blk null;
                }
            }
            // `<IntType>.min` / `.max` — the queried type's limit, read from the
            // RECEIVER so a constructor spelling (`[@int(2, .unsigned).max]T`)
            // folds wherever a name does. The ctx resolves the receiver and
            // answers through `TypeTable.integerBound`, so `[u8.max]T` agrees
            // with `u8.max` in expression position.
            if (ctx.typeLimitInt(fa.object, fa.field)) |v| break :blk v;
            if (obj_name) |on| {
                // A struct const's integer field (`LIT.r`) folds to the
                // SELECTED author's field value.
                if (ctx.lookupConstStructField(on, fa.field, node.span)) |v| break :blk v;
                // A QUALIFIED-import-member const (`m.CAP`): `on`
                // names a namespace alias and `fa.field` a const in its target
                // module. Tried last so a same-named struct-const / numeric-limit
                // receiver keeps its existing meaning.
                if (ctx.lookupQualifiedConst(on, fa.field)) |v| break :blk v;
            }
            if (ctx.lookupQualifiedConstNode(node)) |v| break :blk v;
            // A member-count projection off a type-query builtin call
            // (`@typeInfo(T).struct.fields.len`); the ctx resolves the type.
            if (ctx.evalConstFieldAccessInt(node)) |v| break :blk v;
            // Any other field access is not a compile-time integer leaf.
            break :blk null;
        },
        // `K[<const idx>]` over an ARRAY const folds to the element's value
        // (bounds-checked at fold time — out of range diagnoses, never wraps).
        .index_expr => |ie| blk: {
            const on: ?[]const u8 = switch (ie.object.data) {
                .identifier => |id| if (id.is_raw) null else id.name,
                else => null,
            };
            const name = on orelse break :blk null;
            const idx = try foldConstInt(ie.index, ctx) orelse break :blk null;
            break :blk ctx.lookupConstArrayElem(name, std.math.cast(i64, idx) orelse break :blk null, node.span);
        },
        // A pure int-returning type-query builtin call (`field_count(T)`,
        // `@sizeOf(T)`, `@alignOf(T)`) folds to its constant when the ctx can
        // resolve the type arg — the body-lowering ctx (with type-param bindings)
        // can; the stateless registration ctxs return null. This is what lets a
        // reflection-derived count drive an `inline for` bound / array dim, the
        // same as a plain `K :: 3` const.
        .call => if (ctx.evalConstCallInt(node)) |v| v else null,
        .unary_op => |u| switch (u.op) {
            .negate => try std.math.negate(try foldConstInt(u.operand, ctx) orelse return null),
            .bit_not => if (untypedConst(node, ctx) == null) null else ~(try foldConstInt(u.operand, ctx) orelse return null),
            else => null,
        },
        .binary_op => |b| {
            switch (b.op) {
                .add, .sub, .mul, .div, .mod => {},
                .shl, .shr, .bit_and, .bit_or, .bit_xor => if (untypedBinary(b, ctx) == null) return null,
                else => return null,
            }
            const l = try foldConstInt(b.lhs, ctx) orelse return null;
            const r = try foldConstInt(b.rhs, ctx) orelse return null;
            return foldIntOperation(b.op, l, r);
        },
        else => null,
    };
}

/// `l op r` over `i128`. Null for a negative shift amount.
fn foldIntOperation(op: ast.BinaryOp.Op, l: i128, r: i128) IntConstFault!?i128 {
    return switch (op) {
        .add => try std.math.add(i128, l, r),
        .sub => try std.math.sub(i128, l, r),
        .mul => try std.math.mul(i128, l, r),
        .div => try std.math.divTrunc(i128, l, r),
        .mod => l - try std.math.divTrunc(i128, l, r) * r,
        .bit_and => l & r,
        .bit_or => l | r,
        .bit_xor => l ^ r,
        .shl => if (r < 0) null else if (l == 0) 0 else try std.math.shlExact(i128, l, std.math.cast(u7, r) orelse return error.Overflow),
        .shr => if (r < 0) null else l >> (std.math.cast(u7, r) orelse 127),
        else => unreachable,
    };
}

/// Float operations retain their width; only integer-valued subtrees use integer arithmetic.
pub fn evalConstFloatExpr(node: *const Node, ctx: anytype) ?f64 {
    if (!isFloatValuedExpr(node, ctx)) {
        if (evalConstIntExpr(node, ctx)) |iv| return @floatFromInt(iv);
    }
    return switch (node.data) {
        .float_literal => |lit| lit.value,
        .identifier => |id| ctx.lookupFloatName(id.name) orelse qualifiedDottedFloat(id.name, ctx),
        .type_expr => |te| ctx.lookupFloatName(te.name) orelse qualifiedDottedFloat(te.name, ctx),
        .field_access => |fa| blk: {
            // A numeric-limit accessor on a builtin FLOAT type (`f64.trueMin`,
            // `f32.epsilon`, `f64.max`, …) is a compile-time float leaf — the
            // float twin of `evalConstIntExpr`'s `<IntType>.min`/`.max` arm, via
            // the SAME `type_resolver` fold (the facility `lowerNumericLimit`
            // uses) so the two evaluators can't disagree on what `f64.max`
            // evaluates to. Integer limits and `<pack>.len` are already resolved
            // by the int delegation above, so only the float-limit case remains.
            // A backtick RAW receiver (`` `f64.epsilon ``) is an ordinary field
            // READ on a value that shadows a builtin float type name, NOT the
            // numeric-limit accessor — its field is a runtime value, never a
            // compile-time leaf. Mirrors the `is_raw`
            // guard `isFloatValuedExpr` already applies; only a BARE type receiver
            // folds a float limit.
            const obj_name: ?[]const u8 = switch (fa.object.data) {
                .identifier => |id| if (id.is_raw) null else id.name,
                .type_expr => |te| if (te.is_raw) null else te.name,
                else => null,
            };
            if (obj_name) |on| {
                if (type_resolver.TypeResolver.floatLimitFor(on, fa.field)) |v| break :blk v;
                // A QUALIFIED-import-member float const (`m.PI`) —
                // the float twin of the int folder's qualified-const arm.
                if (ctx.lookupQualifiedConstFloat(on, fa.field)) |v| break :blk v;
            }
            if (ctx.lookupQualifiedConstNodeFloat(node)) |v| break :blk v;
            break :blk null;
        },
        .unary_op => |u| switch (u.op) {
            .negate => {
                const v = evalConstFloatExpr(u.operand, ctx) orelse return null;
                return -v;
            },
            else => null,
        },
        .binary_op => |b| {
            const operands = floatOperandTypes(b, constFloatType(b.lhs, ctx), constFloatType(b.rhs, ctx), ctx);
            const l = evalConstFloatInit(b.lhs, ctx, operands.lhs orelse .f64) orelse return null;
            const r = evalConstFloatInit(b.rhs, ctx, operands.rhs orelse .f64) orelse return null;
            if (constFloatType(node, ctx) == .f32) {
                const lf: f32 = @floatCast(l);
                const rf: f32 = @floatCast(r);
                return switch (b.op) {
                    .add => lf + rf,
                    .sub => lf - rf,
                    .mul => lf * rf,
                    .div => if (rf == 0.0) null else lf / rf,
                    .mod => if (rf == 0.0) null else @rem(lf, rf),
                    else => null,
                };
            }
            return switch (b.op) {
                .add => l + r,
                .sub => l - r,
                .mul => l * r,
                .div => if (r == 0.0) null else l / r,
                // `%` mirrors `evalConstIntExpr`'s `.mod` (and codegen's `frem`):
                // `@rem` truncated remainder, so `5.5 % 2.0` = 1.5 surfaces as a
                // non-integral float instead of silently truncating.
                .mod => if (r == 0.0) null else @rem(l, r),
                else => null,
            };
        },
        else => null,
    };
}

/// The outcome of folding a compile-time COUNT expression to an integer under
/// the unified float→int narrowing rule. THE single int-or-
/// integral-float count fold: `foldDimU32` (array dim / `@Vector` lane / u32 value-
/// param) and the non-`u32` value-param gate both route through `foldCount`,
/// so no count site can disagree on which floats fold (the unify-or-
/// diverge rule extended to floats).
pub const CountFold = union(enum) {
    /// An integer expression, or an INTEGRAL compile-time float (`[F + 1.5]` → 4).
    int: i128,
    /// A compile-time float that is not integral (`[F + 0.25]` → 2.75).
    non_integral: f64,
    /// Not a compile-time constant (runtime value, unbound name, or overflow).
    not_const,
};

/// Fold `node` to an integer count, accepting an INTEGRAL compile-time float as the
/// integer it equals (`4.0`, `F + 1.5`, a const folding to either) and surfacing a
/// NON-integral compile-time float distinctly so the caller can reject it. Reuses
/// the SAME facility the typed local/field/param/const sites use — `evalConstIntExpr`
/// first (so int literals, named consts, `.min`/`.max`, and a DIRECT integral float
/// literal `4.0` all fold through the single int folder), then, only when that
/// yields no integer, `evalConstFloatExpr` + `floatToIntExact` (so an integral SUM
/// built from a non-integral float-const leaf, `F + 1.5` = 4.0, still folds, while
/// `F + 0.25` = 2.75 reports as non-integral). No parallel integral check.
pub fn foldCount(node: *const Node, ctx: anytype) CountFold {
    if (evalConstIntExpr(node, ctx)) |v| return .{ .int = v };
    const fv = evalConstFloatExpr(node, ctx) orelse return .not_const;
    if (floatToIntExact(fv)) |iv| return .{ .int = iv };
    return .{ .non_integral = fv };
}

/// The outcome of folding a comptime count and narrowing it to a `u32`
/// (array dimension / `@Vector` lane / value-param count). `foldDimU32` is the
/// SINGLE place a folded integer becomes a `u32`, so the narrowing is
/// range-checked exactly once and no call site does a bare `@intCast` that could
/// panic the compiler on a valid-but-oversized fold (a literal `5_000_000_000`
/// is a valid `i64` yet `> maxInt(u32)`). Each call site maps a
/// non-`.ok` variant onto its own clean diagnostic + `.unresolved` / abort.
pub const DimU32 = union(enum) {
    /// Folded to a `u32` in `[min, maxInt(u32)]`.
    ok: u32,
    /// Not a compile-time integer (runtime value, unbound name, or overflow).
    not_const,
    /// Folded, but below the required minimum (a negative dim, a non-positive lane).
    below_min: i128,
    /// Folded, but greater than `maxInt(u32)` — too large for a `u32` count.
    too_large: i128,
    /// A compile-time float that is not integral (`[F + 0.25]`) — under the unified
    /// float→int rule it cannot serve as an integer count; reported, never truncated.
    non_integral_float: f64,
};

/// Fold `node` to a `u32` count through `foldCount` (the unified int-or-
/// integral-float fold), then range-check against `[min, maxInt(u32)]`. THE single
/// fold-to-u32 for every array dimension, `@Vector` lane, and value-param count —
/// routing all of them here guarantees the narrowing is checked once and can never
/// abort the compiler. This one conversion is the `u32` gate.
pub fn foldDimU32(node: *const Node, ctx: anytype, min: u32) DimU32 {
    const v = switch (foldCount(node, ctx)) {
        .int => |iv| iv,
        .non_integral => |fv| return .{ .non_integral_float = fv },
        .not_const => return .not_const,
    };
    if (v < min) return .{ .below_min = v };
    if (v > std.math.maxInt(u32)) return .{ .too_large = v };
    return .{ .ok = @intCast(v) };
}

/// THE single source of array-dimension diagnostic wording. Both array-dim
/// resolvers — the stateful body-lowering path (`Lowering.resolveArrayLen`) and
/// the stateless registration-time path (the alias-registration site, via
/// `type_bridge.foldArrayDim`) — emit through here, so an oversized / negative /
/// non-const dimension reports the SAME message regardless of whether it was
/// written directly (`a : [N]T`) or via a type alias (`Arr :: [N]T`). Folding
/// the wording into one place is the diagnostic-accuracy half of the
/// unify-or-diverge story: `foldDimU32` is the single fold, this is the single
/// message map. Only call with a non-`.ok` result (the `.ok` arm is a no-op).
pub fn reportDimError(diag: *errors.DiagnosticList, span: ?ast.Span, result: DimU32) void {
    switch (result) {
        .ok => {},
        .below_min => |v| diag.addFmt(.err, span, "array dimension must be non-negative, got {}", .{v}),
        .too_large => |v| diag.addFmt(.err, span, "array dimension {} does not fit in u32", .{v}),
        .not_const => diag.addFmt(.err, span, "array dimension must be a compile-time integer constant", .{}),
        .non_integral_float => |v| diag.addFmt(.err, span, "array dimension must be an integer, but '{d}' is a non-integral float", .{v}),
    }
}

/// The inclusive `[min, max]` integer range a value of a fixed-width integer
/// type can hold, addressed by the type NAME as written on a generic value-param
/// constraint (`$K: u32`). null for a non-integer / unrecognised name — the
/// caller then skips the range check (folds without bounding) rather than
/// guessing. THE single declared-type → range map for the value-param gate,
/// so the bound at every binding site agrees. The `u32` count case is gated
/// through `foldDimU32` instead (the documented dim/lane/value-param u32 gate);
/// both encode the same `[0, maxInt(u32)]`.
pub const IntRange = struct { min: i128, max: i128 };
pub fn intTypeRange(name: []const u8) ?IntRange {
    const eql = std.mem.eql;
    if (eql(u8, name, "u8")) return .{ .min = 0, .max = std.math.maxInt(u8) };
    if (eql(u8, name, "u16")) return .{ .min = 0, .max = std.math.maxInt(u16) };
    if (eql(u8, name, "u32")) return .{ .min = 0, .max = std.math.maxInt(u32) };
    if (eql(u8, name, "u64") or eql(u8, name, "usize")) return .{ .min = 0, .max = std.math.maxInt(u64) };
    if (eql(u8, name, "i8")) return .{ .min = std.math.minInt(i8), .max = std.math.maxInt(i8) };
    if (eql(u8, name, "i16")) return .{ .min = std.math.minInt(i16), .max = std.math.maxInt(i16) };
    if (eql(u8, name, "i32")) return .{ .min = std.math.minInt(i32), .max = std.math.maxInt(i32) };
    if (eql(u8, name, "i64") or eql(u8, name, "isize") or eql(u8, name, "int"))
        return .{ .min = std.math.minInt(i64), .max = std.math.maxInt(i64) };
    return null;
}

pub const GlobalInfo = struct { id: inst.GlobalId, ty: TypeId, poisoned: bool = false };

/// One `@context.extend` declaration, collected program-wide by
/// `collectContextExtensions` (design/context-extension.md). Three consumers
/// read these entries: Context assembly, the no-context registered-field
/// diagnostic, and LSP per-field provenance — so each entry keeps its spans
/// and declaring file alongside the field data.
pub const ContextFieldDecl = struct {
    /// Context field name (the program-global Context namespace).
    name: []const u8,
    /// Span of the field-name token in the declaring file.
    name_span: ast.Span,
    /// Declared field type (unresolved AST — resolution happens at assembly).
    type_expr: *const ast.Node,
    /// Declared default value; null = missing, which the collection pass rejects.
    default_expr: ?*const ast.Node,
    /// Span of the whole `@context.extend … ;` declaration.
    span: ast.Span,
    /// Declaring source file — `Node.source_file` as stamped by import
    /// resolution. This is the same normalized spelling the program index
    /// uses for module identity everywhere (the by-source caches), so it
    /// doubles as the module path and as the primary sort key.
    module_path: []const u8,
    /// False when the entry failed collection validation (field-name collision /
    /// missing default — the error is already emitted). Assembly and default
    /// emission skip invalid entries; the field enumeration keeps them.
    valid: bool = true,
};

/// A UFCS alias declaration: the free function it names, and — for a `private`
/// alias — the file it rewrites calls in. A public alias dispatches
/// program-wide.
pub const UfcsAlias = struct {
    target: []const u8,
    private_source: ?[]const u8 = null,
};

/// Everything lowering knows about ONE declaration. A declaration carries at
/// most one of each fact; which facts it carries follows from what it declares.
pub const DeclFacts = struct {
    function: ?*const ast.FnDecl = null,
    runtime_class: ?*const ast.RuntimeClassDecl = null,
    global: ?GlobalInfo = null,
    type_alias: ?TypeId = null,
    struct_template: ?StructTemplate = null,
    protocol: ?ProtocolDeclInfo = null,
    protocol_ast: ?*const ast.ProtocolDecl = null,
    module_const: ?ModuleConstInfo = null,
    ufcs_alias: ?UfcsAlias = null,
};

pub const Fact = std.meta.FieldEnum(DeclFacts);

pub fn FactValue(comptime fact: Fact) type {
    return @typeInfo(@FieldType(DeclFacts, @tagName(fact))).optional.child;
}

pub const ProgramIndex = struct {
    alloc: std.mem.Allocator,
    /// Identities for a lowering with no driver behind it (the unit tests, the
    /// comptime VM): `declarations()` prefers the borrowed `decl_table`.
    owned_decl_table: imports.DeclTable,
    /// The declaration facts, keyed by identity.
    facts: std.AutoHashMap(imports.DeclId, DeclFacts),
    /// Per-fact name → identity. Selection only; never storage.
    names: [std.meta.fields(Fact).len]std.StringHashMap(imports.DeclId),
    environment_names: std.AutoHashMap(imports.EnvironmentId, std.StringHashMap(imports.DeclId)),
    /// Erased/bound protocol TypeId → its declaration.
    protocol_types: std.AutoHashMap(TypeId, imports.DeclId),
    /// Runtime-class TypeId → the declaration whose `.runtime_class` fact is
    /// that class.
    runtime_class_types: std.AutoHashMap(TypeId, imports.DeclId),
    lookup_memo: resolver.LookupMemo,

    // ── Import / visibility ──
    /// Module path → set of directly imported paths (param_impl visibility
    /// filter). Borrowed view.
    import_graph: ?*std.StringHashMap(std.StringHashMap(void)) = null,
    /// Module path → set of directly FLAT-imported paths — the subset of
    /// `import_graph` edges from a bare `@import` (never a namespaced
    /// `ns :: @import`). The bare-name disambiguation walks this to
    /// decide which same-name authors a flat importer can reach. Borrowed view.
    flat_import_graph: ?*std.StringHashMap(std.StringHashMap(void)) = null,
    /// Shared import environments and declaration identities, borrowed and appended to.
    decl_table: ?*imports.DeclTable = null,
    /// Every resolved module keyed by canonical path. A `@import` written
    /// inside a module-scope expansion body resolves re-entrantly but stays
    /// contained; the splice reads its module back out of here. Borrowed view.
    module_cache: ?*const imports.ModuleCache = null,

    // ── Context extension (design/context-extension.md) ──
    /// Every `@context.extend` declaration in the compilation, sorted by
    /// (declaring module path, field name). Collected UNCONDITIONALLY —
    /// also in no-context builds, where the declarations are inert but the
    /// list still powers the registered-field diagnostic. Set once by
    /// `collectContextExtensions`; entries that failed validation (collision /
    /// missing default) are kept with `valid = false` so
    /// downstream diagnostics can still enumerate them.
    context_extensions: []ContextFieldDecl = &.{},

    pub fn init(alloc: std.mem.Allocator) ProgramIndex {
        var names: [std.meta.fields(Fact).len]std.StringHashMap(imports.DeclId) = undefined;
        for (&names) |*index| index.* = std.StringHashMap(imports.DeclId).init(alloc);
        return .{
            .alloc = alloc,
            .owned_decl_table = imports.DeclTable.init(alloc),
            .facts = std.AutoHashMap(imports.DeclId, DeclFacts).init(alloc),
            .names = names,
            .environment_names = .init(alloc),
            .protocol_types = std.AutoHashMap(TypeId, imports.DeclId).init(alloc),
            .runtime_class_types = std.AutoHashMap(TypeId, imports.DeclId).init(alloc),
            .lookup_memo = .init(alloc),
        };
    }

    pub fn deinit(self: *ProgramIndex) void {
        self.owned_decl_table.deinit();
        self.facts.deinit();
        for (&self.names) |*index| index.deinit();
        var it = self.environment_names.valueIterator();
        while (it.next()) |index| index.deinit();
        self.environment_names.deinit();
        self.protocol_types.deinit();
        self.runtime_class_types.deinit();
        self.lookup_memo.deinit();
    }

    // ── Identities ──

    pub fn declarations(self: *ProgramIndex) *imports.DeclTable {
        return self.decl_table orelse &self.owned_decl_table;
    }

    pub fn declaration(self: *const ProgramIndex, id: imports.DeclId) imports.DeclInfo {
        return (self.decl_table orelse &self.owned_decl_table).get(id);
    }

    pub fn idForRef(self: *const ProgramIndex, ref: imports.RawDeclRef) ?imports.DeclId {
        return (self.decl_table orelse &self.owned_decl_table).declIdForRef(ref);
    }

    /// The identity of the declaration `ref` authors, interning it when the
    /// driver's walk never reached it (a synthesized or comptime-registered
    /// declaration).
    pub fn internRef(self: *ProgramIndex, ref: imports.RawDeclRef, environment: ?imports.EnvironmentId) imports.DeclId {
        const name = switch (ref) {
            inline else => |d| d.name,
        };
        return self.declarations().internRefInEnvironment(environment, name, ref, null) catch @panic("out of memory");
    }

    pub fn internDecl(self: *ProgramIndex, decl: *const Node, environment: ?imports.EnvironmentId) imports.DeclId {
        return self.declarations().internInEnvironment(environment, decl) catch @panic("out of memory");
    }

    /// A fresh identity for a name lowering mints with no authoring AST node.
    pub fn synthetic(self: *ProgramIndex, name: []const u8, environment: ?imports.EnvironmentId) imports.DeclId {
        return self.declarations().syntheticInEnvironment(environment, name) catch @panic("out of memory");
    }

    pub fn flatImports(self: *const ProgramIndex, environment: imports.EnvironmentId) ?std.StringHashMap(void) {
        const table = self.decl_table orelse &self.owned_decl_table;
        const graph = self.flat_import_graph orelse return null;
        return table.directImports(graph, environment);
    }

    /// Make `path` a flat import of the file `source`.
    pub fn addFlatImport(self: *ProgramIndex, source: []const u8, path: []const u8) void {
        const graph = self.flat_import_graph orelse return;
        const edges = graph.getPtr(source) orelse return;
        const edge = edges.getOrPut(path) catch @panic("out of memory");
        if (!edge.found_existing) self.lookup_memo.flatImportsChanged();
    }

    // ── Facts ──

    pub fn nameIndex(self: *const ProgramIndex, comptime fact: Fact) *const std.StringHashMap(imports.DeclId) {
        return &self.names[@intFromEnum(fact)];
    }

    pub fn get(self: *const ProgramIndex, comptime fact: Fact, id: imports.DeclId) ?FactValue(fact) {
        const row = self.facts.getPtr(id) orelse return null;
        return @field(row, @tagName(fact));
    }

    pub fn getPtr(self: *ProgramIndex, comptime fact: Fact, id: imports.DeclId) ?*FactValue(fact) {
        const row = self.facts.getPtr(id) orelse return null;
        if (@field(row, @tagName(fact)) == null) return null;
        return &@field(row, @tagName(fact)).?;
    }

    pub fn forRef(self: *const ProgramIndex, comptime fact: Fact, ref: imports.RawDeclRef) ?FactValue(fact) {
        return self.get(fact, self.idForRef(ref) orelse return null);
    }

    pub fn lookup(self: *const ProgramIndex, comptime fact: Fact, name: []const u8) ?FactValue(fact) {
        return self.get(fact, self.nameIndex(fact).get(name) orelse return null);
    }

    pub fn lookupPtr(self: *ProgramIndex, comptime fact: Fact, name: []const u8) ?*FactValue(fact) {
        return self.getPtr(fact, self.names[@intFromEnum(fact)].get(name) orelse return null);
    }

    pub fn lookupInEnvironment(self: *const ProgramIndex, comptime fact: Fact, environment: ?imports.EnvironmentId, name: []const u8) ?FactValue(fact) {
        const index = self.environment_names.get(environment orelse return null) orelse return null;
        return self.get(fact, index.get(name) orelse return null);
    }

    pub fn containsInEnvironment(self: *const ProgramIndex, comptime fact: Fact, environment: ?imports.EnvironmentId, name: []const u8) bool {
        return self.lookupInEnvironment(fact, environment, name) != null;
    }

    pub fn contains(self: *const ProgramIndex, comptime fact: Fact, name: []const u8) bool {
        return self.lookup(fact, name) != null;
    }

    /// Give `id` this fact without touching any name index.
    pub fn set(self: *ProgramIndex, comptime fact: Fact, id: imports.DeclId, value: FactValue(fact)) void {
        const gop = self.facts.getOrPut(id) catch @panic("out of memory");
        if (!gop.found_existing) gop.value_ptr.* = .{};
        if (fact == .type_alias and gop.value_ptr.type_alias != value) self.lookup_memo.aliasChanged(id);
        @field(gop.value_ptr, @tagName(fact)) = value;
    }

    /// Store the fact on `id` and make `name` select it.
    pub fn put(self: *ProgramIndex, comptime fact: Fact, id: imports.DeclId, name: []const u8, value: FactValue(fact)) void {
        self.set(fact, id, value);
        self.names[@intFromEnum(fact)].put(name, id) catch @panic("out of memory");
        const env = self.declaration(id).environment orelse return;
        const gop = self.environment_names.getOrPut(env) catch @panic("out of memory");
        if (!gop.found_existing) gop.value_ptr.* = std.StringHashMap(imports.DeclId).init(self.alloc);
        gop.value_ptr.put(name, id) catch @panic("out of memory");
    }

    /// Take `fact` away from this one declaration. Its names keep selecting
    /// it and answer null; another declaration's same-named fact is untouched.
    pub fn dropFact(self: *ProgramIndex, comptime fact: Fact, id: imports.DeclId) void {
        if (self.facts.getPtr(id)) |row| {
            if (fact == .type_alias and row.type_alias != null) self.lookup_memo.aliasChanged(id);
            @field(row, @tagName(fact)) = null;
        }
    }

    // ── Kind-specific accessors ──

    pub fn protocolInfo(self: *const ProgramIndex, ty: TypeId) ?ProtocolDeclInfo {
        return self.get(.protocol, self.protocol_types.get(ty) orelse return null);
    }

    pub fn bindProtocolType(self: *ProgramIndex, ty: TypeId, id: imports.DeclId) void {
        self.protocol_types.put(ty, id) catch {};
    }

    /// The runtime class whose type `ty` is.
    pub fn runtimeClassOf(self: *const ProgramIndex, ty: TypeId) ?*const ast.RuntimeClassDecl {
        return self.get(.runtime_class, self.runtime_class_types.get(ty) orelse return null);
    }

    pub fn bindRuntimeClassType(self: *ProgramIndex, ty: TypeId, id: imports.DeclId) void {
        self.runtime_class_types.put(ty, id) catch @panic("out of memory");
    }

    /// The function declaration `ref` authors — reading it out of the facts, or
    /// unwrapping the author itself the first time and recording it.
    pub fn functionForAuthor(self: *ProgramIndex, ref: imports.RawDeclRef, environment: ?imports.EnvironmentId) ?*const ast.FnDecl {
        const id = self.internRef(ref, environment);
        if (self.get(.function, id)) |fd| return fd;
        const authored = self.declaration(id).ref orelse return null;
        const fd = switch (authored) {
            .fn_decl => |fd| fd,
            .const_decl => |cd| if (cd.value.data == .fn_decl) &cd.value.data.fn_decl else return null,
            else => return null,
        };
        self.set(.function, id, fd);
        return fd;
    }

    pub fn registerFunction(self: *ProgramIndex, name: []const u8, fd: *const ast.FnDecl, environment: ?imports.EnvironmentId) void {
        const id = self.internRef(.{ .fn_decl = fd }, environment);
        self.put(.function, id, name, fd);
    }

    /// Walk every `(name, fact)` pair: the names that select a declaration
    /// carrying `fact`, with that declaration's value.
    pub fn Iterator(comptime fact: Fact) type {
        return struct {
            index: *const ProgramIndex,
            names: std.StringHashMap(imports.DeclId).Iterator,

            pub const Entry = struct { name: []const u8, id: imports.DeclId, value: FactValue(fact) };

            pub fn next(self: *@This()) ?Entry {
                while (self.names.next()) |e| {
                    if (self.index.get(fact, e.value_ptr.*)) |v|
                        return .{ .name = e.key_ptr.*, .id = e.value_ptr.*, .value = v };
                }
                return null;
            }
        };
    }

    pub fn iterator(self: *const ProgramIndex, comptime fact: Fact) Iterator(fact) {
        return .{ .index = self, .names = self.names[@intFromEnum(fact)].iterator() };
    }
};
