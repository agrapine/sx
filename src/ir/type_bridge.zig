const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const Node = ast.Node;
const ir_types = @import("types.zig");
const TypeId = ir_types.TypeId;
const TypeInfo = ir_types.TypeInfo;
const TypeTable = ir_types.TypeTable;
const StringId = ir_types.StringId;
const type_resolver = @import("type_resolver.zig");
const program_index_mod = @import("program_index.zig");
const contracts = @import("../contracts.zig");
/// The declaration facts (`ProgramIndex`), threaded explicitly through every
/// name-resolving entry point so a bare name like `ShaderHandle` (declared
/// `ShaderHandle :: u32`) resolves to its target rather than a fresh
/// empty-struct stub, and a named-const array dimension (`N :: 16; [N]T`)
/// resolves to the same length as a literal one. There is no hidden state —
/// callers pass the index, or `null` for contexts that see no declarations
/// (e.g. unit tests).
pub const Facts = ?*const program_index_mod.ProgramIndex;

/// Binding-free element-recursion adapter for `TypeResolver.resolveCompound`:
/// nested element types resolve through `type_bridge.resolveAstType` (the
/// registration-time path — no generic/pack bindings). Lets type_bridge reuse
/// the single canonical structural-shape constructor instead of carrying its
/// own compound algorithm.
const StatelessInner = struct {
    table: *TypeTable,
    facts: Facts,
    pub fn resolveInner(self: StatelessInner, node: *const Node) TypeId {
        return resolveAstType(node, self.table, self.facts);
    }
    pub fn expandStructSpread(self: StatelessInner, node: *const Node, _: usize) ?[]const TypeInfo.StructInfo.Field {
        return structSpreadFields(self.table, self.resolveInner(node.data.spread_expr.operand)) catch null;
    }
    /// No expression is typed here: a `name := value;` field stays untyped.
    pub fn defaultType(_: StatelessInner, _: *const Node) ?TypeId {
        return null;
    }
    pub fn checkInferredFields(_: StatelessInner, _: []const TypeId, _: *const ast.StructDecl, _: StructLayout) void {}
    pub fn recordStructDefaults(_: StatelessInner, _: TypeId, _: []const ?*const Node) void {}
    pub fn recordVariantDefaults(_: StatelessInner, _: TypeId, _: []const ?*const Node) void {}
    /// Bare TYPE-NAME twin of `resolveInner`, for callers that hold a name
    /// rather than an AST node (an error-set reference `!Named`). Flat:
    /// registered name → alias → stub, no visibility scoping.
    pub fn resolveName(self: StatelessInner, name: []const u8) TypeId {
        return resolveTypeName(name, self.table, self.facts, false);
    }
    pub fn aliasType(self: StatelessInner, name: []const u8) ?TypeId {
        const facts = self.facts orelse return null;
        return facts.lookup(.type_alias, name);
    }
    pub fn namespacedErrorSetType(_: StatelessInner, _: []const u8) ?TypeId {
        return null;
    }
    pub fn errorOwnerSource(_: StatelessInner) StringId {
        return .empty;
    }
    /// Fixed-array dimension at registration time: a literal `[16]T`, a named
    /// module-global const `N :: 16; [N]T` (typed `N : i64 : 16` too), or a
    /// constant-foldable expression over those (`[M + 1]`, `[(M + 1) * 2]`).
    /// Folds and narrows through the shared `program_index.foldDimU32` (min 0) —
    /// the SAME range-checked fold-to-u32 the stateful body-lowering path uses —
    /// so a dimension resolves to one length on every registration-time path
    /// (aliases, inline union/enum fields) and matches the direct form, and
    /// an oversized-but-valid `i64` dim returns null instead of
    /// panicking the `@intCast`. Returns null when the dimension
    /// isn't a compile-time integer (a runtime value / non-comptime call, or a
    /// name not bound to an integer const), is negative, or doesn't fit a `u32`.
    /// Null propagates to `resolveCompound`, which yields the `.unresolved`
    /// sentinel rather than fabricating a 0 length that silently gives a 0-byte
    /// array and out-of-bounds element access; the registration caller surfaces
    /// the unresolved alias/type as a clean diagnostic.
    pub fn resolveArrayLen(self: StatelessInner, len_node: *const Node) ?u32 {
        return switch (program_index_mod.foldDimU32(len_node, self, 0)) {
            .ok => |n| n,
            else => null,
        };
    }
    pub fn refuseInferredArrayLength(_: StatelessInner, _: ast.Span) void {}
    /// Leaf-name lookup for the shared dimension evaluator: a name that resolves
    /// to a module-global integer constant → its value. Shares
    /// `program_index.moduleConstInt` with the stateful body-lowering resolver so
    /// the two paths cannot disagree on which named consts a dimension resolves
    /// to. The non-negative check is applied once, on the final
    /// dimension value in `resolveArrayLen` — not here, so an intermediate
    /// operand may legitimately be negative.
    pub fn lookupDimName(self: StatelessInner, name: []const u8) ?i128 {
        const facts = self.facts orelse return null;
        return program_index_mod.moduleConstInt(facts, self.table, name);
    }
    /// Pack-length leaf for the shared integer-expression evaluator. The
    /// registration-time path has no pack-arity information (packs are bound
    /// during body lowering), so a `<pack>.len` dimension is never a
    /// compile-time integer here → null → the clean unresolved-dim diagnostic.
    pub fn lookupConstAggLen(_: StatelessInner, _: []const u8) ?i64 {
        return null;
    }
    pub fn lookupConstArrayElem(_: StatelessInner, _: []const u8, _: i64, _: ?ast.Span) ?i128 {
        return null;
    }
    pub fn lookupConstStructField(_: StatelessInner, _: []const u8, _: []const u8, _: ?ast.Span) ?i128 {
        return null;
    }
    pub fn lookupPackLen(_: StatelessInner, _: []const u8) ?i64 {
        return null;
    }
    /// Registration time holds no generic bindings, so a constructor whose
    /// width is a bound `$N` cannot resolve here; a builtin type name does,
    /// through the same `TypeTable.integerBound` the body-lowering ctx answers
    /// with.
    pub fn typeLimitInt(self: StatelessInner, receiver: *const Node, field: []const u8) ?i128 {
        return program_index_mod.builtinNameLimit(self.table, receiver, field);
    }
    // A type-query builtin call (`field_count`/`@sizeOf`/`@alignOf`) needs to
    // resolve a type-expr arg (and, for `field_count`, type-param bindings),
    // which the registration-time path lacks. Folded on the body-lowering path
    // (`Lowering`); null here → the clean unresolved-dim diagnostic.
    pub fn evalConstCallInt(_: StatelessInner, _: *const Node) ?i64 {
        return null;
    }
    pub fn evalConstFieldAccessInt(_: StatelessInner, _: *const Node) ?i64 {
        return null;
    }
    pub fn lookupQualifiedConst(_: StatelessInner, _: []const u8, _: []const u8) ?i128 {
        return null;
    }
    pub fn lookupQualifiedConstFloat(_: StatelessInner, _: []const u8, _: []const u8) ?f64 {
        return null;
    }
    pub fn qualifiedNameIsFloatTyped(_: StatelessInner, _: []const u8, _: []const u8) bool {
        return false;
    }
    pub fn lookupQualifiedConstNode(_: StatelessInner, _: *const Node) ?i128 {
        return null;
    }

    pub fn lookupQualifiedConstNodeFloat(_: StatelessInner, _: *const Node) ?f64 {
        return null;
    }

    pub fn qualifiedNodeIsFloatTyped(_: StatelessInner, _: *const Node) bool {
        return false;
    }

    pub fn untypedLeaf(self: StatelessInner, node: *const Node) ?program_index_mod.Untyped {
        return program_index_mod.moduleUntypedLeaf(self.facts orelse return null, self.table, node);
    }
    pub fn floatLeafType(self: StatelessInner, node: *const Node) ?TypeId {
        return program_index_mod.moduleFloatLeafType(self.facts orelse return null, node);
    }
    pub fn adoptFloatValue(_: StatelessInner, value: f64, ty: TypeId, _: ast.Span) f64 {
        return if (ty == .f32) @as(f32, @floatCast(value)) else value;
    }
    pub fn lookupFloatName(self: StatelessInner, name: []const u8) ?f64 {
        const facts = self.facts orelse return null;
        return program_index_mod.moduleConstFloat(facts, self.table, name);
    }
    /// True iff `name` is a FLOAT-typed module const — the registration-time twin
    /// of `Lowering.nameIsFloatTyped`, routed through the SAME
    /// `program_index.moduleConstIsFloatTyped` so the int folder's division arm
    /// classifies a const-leaf division identically on the alias-registration path
    /// as on the direct form (the unify-or-diverge
    /// rule extended to the division guard).
    pub fn nameIsFloatTyped(self: StatelessInner, name: []const u8) bool {
        const facts = self.facts orelse return false;
        return program_index_mod.moduleConstIsFloatTyped(facts, self.table, name);
    }
};

/// Fold a registration-time array dimension to its `DimU32` outcome through the
/// SAME shared `program_index.foldDimU32` that `StatelessInner.resolveArrayLen`
/// uses — but surface the reason instead of collapsing it to `null`. The
/// alias-registration site calls this so an unresolved `Arr :: [N]T` alias can
/// emit the PRECISE dim diagnostic (oversized `[5_000_000_000]` / negative /
/// non-const) that matches the stateful direct form, rather than one generic
/// "not a compile-time integer constant" message for every failure (the
/// stateful/stateless diagnostic divergence).
pub fn foldArrayDim(len_node: *const Node, table: *TypeTable, facts: Facts) program_index_mod.DimU32 {
    const si = StatelessInner{ .table = table, .facts = facts };
    return program_index_mod.foldDimU32(len_node, si, 0);
}

// ── AST Node → TypeId ───────────────────────────────────────────────────
// Resolve an AST type node into an IR TypeId. Used during lowering when
// we only have the parsed AST (no codegen type registry).

pub fn resolveAstType(node: ?*const Node, table: *TypeTable, facts: Facts) TypeId {
    // A null node means a caller reached type resolution without a type node.
    // Every current caller either passes a non-optional node or handles the
    // "no type" case itself (returning `.void`), so this is a caller bug — and
    // `.i64` here would silently fabricate an 8-byte int. Surface it via the
    // `.unresolved` sentinel (trips the sizeOf/toLLVMType panic at codegen).
    const n = node orelse return .unresolved;
    const si = StatelessInner{ .table = table, .facts = facts };
    return switch (n.data) {
        .type_expr => |te| resolveTypeName(te.name, table, facts, te.is_raw),
        .identifier => |id| resolveTypeName(id.name, table, facts, id.is_raw),
        // Structural shapes (`*T`/`[*]T`/`[]T`/`?T`/`[N]T`, functions, plain
        // closures, plain tuples) are owned by the single canonical
        // `TypeResolver.resolveCompound` — no independent compound algorithm
        // lives here. resolveCompound never returns null for these
        // kinds, so `.?` is total.
        .pointer_type_expr,
        .many_pointer_type_expr,
        .slice_type_expr,
        .optional_type_expr,
        .array_type_expr,
        .function_type_expr,
        => type_resolver.TypeResolver.resolveCompound(table, n, si).?,
        // Plain closures/tuples are owned by resolveCompound (above). It returns
        // null for the PACK-shaped forms — `Closure(..p)` and spread tuples —
        // because expanding a pack needs bindings. type_bridge has none, so it
        // preserves the pack SHAPE statelessly (e.g. `Into(Block)` resolves a
        // `Closure(..p)` field type at registration time). These tiny fallbacks
        // are the only stateless-specific shape code left; the stateful expand
        // lives in PackResolver.
        .closure_type_expr => |ct| type_resolver.TypeResolver.resolveCompound(table, n, si) orelse resolveClosurePackShape(&ct, table, facts),
        .tuple_type_expr => |tt| type_resolver.TypeResolver.resolveCompound(table, n, si) orelse resolveTupleSpreadShape(&tt, table, facts),
        // A multi-return signature resolves to its REUSED tuple TypeId — the ABI
        // is a tuple; only its meaning ("multiple return values", return-only,
        // destructure-only) differs, which the AST node (not the TypeId) carries.
        .return_type_expr => type_resolver.TypeResolver.resolveCompound(table, n, si) orelse .unresolved,
        .pack_index_type_expr => {
            // Pack-index `$args[N]` in a type position must be resolved
            // against an active pack binding — `type_bridge` has no access
            // to that state. The pack-aware caller (lowering's
            // `resolveTypeWithBindings`) handles this case directly *before*
            // delegating here, so reaching this bare path means the binding
            // was missing. `.i64` would silently fabricate an 8-byte int;
            // return `.unresolved` so it surfaces (trips the sizeOf/toLLVMType
            // panic at codegen).
            std.debug.print("type_bridge: pack-index type expression encountered outside a pack-aware context — returning .unresolved\n", .{});
            return .unresolved;
        },
        .tuple_literal => |tl| resolveTupleLiteralAsType(&tl, table, facts),
        .parameterized_type_expr => |pt| resolveParameterizedType(&pt, table, facts),
        // An unannotated param. Its type must be resolved from context
        // (contextual closure typing, generic binding, or pack substitution)
        // *before* reaching here; if it doesn't, returning a plausible `.i64`
        // silently fabricates an 8-byte int (the classic silent-default trap).
        // Return the dedicated `.unresolved` sentinel — never a legitimate
        // type — so the omission surfaces; the lowering-side `resolveParamType`
        // turns it into a real diagnostic.
        .inferred_type => .unresolved,
        // Inline type declarations (used as field types). Enum/union bodies are
        // built through the shared `inner`-parameterized builders; the stateless
        // path passes `si` (the `StatelessInner` already constructed above) — the
        // same `resolveInner` recursion hook `resolveCompound` receives.
        .enum_decl => |ed| resolveInlineEnum(&ed, table, si),
        .struct_decl => |sd| resolveInlineStruct(&sd, table, si),
        .union_decl => |ud| resolveInlineUnion(&ud, table, si),
        // The owner key must be the node's stable inner pointer, not the
        // switch payload's copy.
        .error_set_decl => internErrorSetDecl(&n.data.error_set_decl, table, si),
        .error_type_expr => |ete| resolveErrorType(&ete, table, si),
        // A bare spread element (`..Ts`) reaching here is BY DESIGN, not a caller
        // bug: `resolveClosurePackShape` / `resolveTupleSpreadShape` preserve a
        // pack-shaped type (`Closure(..p)`, `Tuple(..Ts)`) statelessly by resolving
        // each element individually, and a spread element is not itself a type —
        // it's a placeholder the stateful `PackResolver` expands once bindings
        // exist. Return the `.unresolved` sentinel (same as the `else`, so an
        // unexpanded spread still trips the sizeOf/toLLVMType tripwire if it ever
        // reaches codegen), but
        // WITHOUT the `else`'s "caller bug" debug print, which this expected case
        // does not warrant.
        .spread_expr => .unresolved,
        else => {
            // A non-type AST node reached type resolution — a caller bug.
            // Returning a plausible `.i64` would silently fabricate an 8-byte
            // int; return the `.unresolved` sentinel so it surfaces (and trips
            // the sizeOf/toLLVMType panic if it ever reaches codegen).
            std.debug.print("type_bridge: unhandled node type {s} in type position — returning .unresolved\n", .{@tagName(n.data)});
            return .unresolved;
        },
    };
}

// ── Internal helpers ─────────────────────────────────────────────────────

/// Resolve a bare type name. The algorithm lives in `type_resolver.zig`
/// (`TypeResolver.resolveNamed`, the single source); `type_bridge` forwards the
/// caller-threaded `facts`.
/// `skip_builtin` carries the backtick raw escape.
fn resolveTypeName(name: []const u8, table: *TypeTable, facts: Facts, skip_builtin: bool) TypeId {
    return type_resolver.TypeResolver.resolveNamed(name, table, facts, null, skip_builtin);
}

/// Builtin primitive keyword → TypeId. The keyword table lives in
/// `type_resolver.zig` (`TypeResolver.resolvePrimitive`); re-exported here.
/// Single source of truth: the table is defined once, there.
pub const resolveTypePrimitive = type_resolver.TypeResolver.resolvePrimitive;

/// Pack-shaped `Closure(..p)` resolved without bindings: the canonical
/// `resolveCompound` builds plain closures and defers pack-shaped ones (returns
/// null). type_bridge can't expand the pack (no state), so it preserves the
/// pack SHAPE — a `closureTypePack` whose prefix is the fixed params. The
/// stateful expand lives in `PackResolver.resolveClosureTypeWithBindings`.
fn resolveClosurePackShape(ct: *const ast.ClosureTypeExpr, table: *TypeTable, facts: Facts) TypeId {
    const alloc = table.alloc;
    var param_ids = std.ArrayList(TypeId).empty;
    for (ct.param_types) |pt| {
        param_ids.append(alloc, resolveAstType(pt, table, facts)) catch unreachable;
    }
    const ret_id = if (ct.return_type) |rt| resolveAstType(rt, table, facts) else TypeId.void;
    return table.closureTypePack(param_ids.items, ret_id, @intCast(param_ids.items.len));
}

/// Spread tuple `(..xs)` resolved without bindings: `resolveCompound` builds
/// plain tuples and defers spread ones. type_bridge can't expand the pack, so
/// each field resolves individually (a spread field is not a type → resolves to
/// `.unresolved`). The stateful expand lives in
/// `PackResolver.resolveTupleTypeWithBindings`.
fn resolveTupleSpreadShape(tt: *const ast.TupleTypeExpr, table: *TypeTable, facts: Facts) TypeId {
    const alloc = table.alloc;
    var field_ids = std.ArrayList(TypeId).empty;
    for (tt.field_types) |ft| {
        field_ids.append(alloc, resolveAstType(ft, table, facts)) catch unreachable;
    }
    var name_ids: ?[]const StringId = null;
    if (tt.field_names) |names| {
        var ids = std.ArrayList(StringId).empty;
        for (names) |n| {
            ids.append(alloc, table.internString(n)) catch unreachable;
        }
        name_ids = ids.items;
    }
    return table.internFieldsAsProductOrFailable(field_ids.items, name_ids);
}

// Treat a tuple value literal as the corresponding tuple TYPE — valid only when
// every element is itself a type expression. A non-type element (e.g. the `1`
// in `(i32, 1)`) means this literal is NOT a type: refuse to fabricate a tuple
// and return the `.unresolved` sentinel (never `.i64`, which would silently lie
// about the size). type_bridge is stateless and has no diagnostics;
// the user-facing diagnostic is emitted by the stateful caller
// (`Lowering.resolveTupleLiteralTypeArg`), which validates before delegating
// here, so the valid path below builds the tuple and the invalid path never
// reaches it from lowering. The sentinel is the backstop for any other
// (binding-free) caller.
fn resolveTupleLiteralAsType(tl: *const ast.TupleLiteral, table: *TypeTable, facts: Facts) TypeId {
    const alloc = table.alloc;
    var field_ids = std.ArrayList(TypeId).empty;
    var name_ids_list = std.ArrayList(StringId).empty;
    var any_named = false;
    for (tl.elements) |el| {
        if (!isTypeShapedAstNode(el.value, table)) return .unresolved;
        field_ids.append(alloc, resolveAstType(el.value, table, facts)) catch unreachable;
        if (el.name) |n| {
            any_named = true;
            name_ids_list.append(alloc, table.internString(n)) catch unreachable;
        } else {
            name_ids_list.append(alloc, table.internString("")) catch unreachable;
        }
    }
    const names: ?[]const StringId = if (any_named) name_ids_list.items else null;
    return table.internFieldsAsProductOrFailable(field_ids.items, names);
}

// Returns true when this AST node, on its own, denotes a type rather than a
// value. Used to guard tuple-literal-as-type reinterpretation: a tuple literal
// becomes a tuple type only when every element is a type.
pub fn isTypeShapedAstNode(node: *const Node, table: *TypeTable) bool {
    return switch (node.data) {
        .type_expr,
        .pointer_type_expr,
        .many_pointer_type_expr,
        .array_type_expr,
        .slice_type_expr,
        .optional_type_expr,
        .function_type_expr,
        .closure_type_expr,
        .tuple_type_expr,
        .return_type_expr,
        .parameterized_type_expr,
        .pack_index_type_expr,
        .comptime_pack_ref,
        => true,
        .identifier => |id| table.findByName(table.internString(id.name)) != null,
        // Prefix `*` parses as address_of in the value grammar; over a
        // type-shaped operand it IS the pointer type (`describe(*Padded)`).
        .unary_op => |uop| uop.op == .address_of and isTypeShapedAstNode(uop.operand, table),
        // A call to a comptime type-query / projection builtin whose RESULT is a
        // Type — `field_type(T, i)`, `pointee(P)`, `@typeOf(x)` — or to a
        // compiler-formed type constructor (`@Vector(3, f32)`). These are
        // type-shaped, so an arg / initializer like `field_type(T, i)` resolves
        // through `resolveTypeArg` (which routes `.call` to
        // `resolveTypeCallWithBindings`, folding the index — incl. an `inline for`
        // loop var) rather than through value inference (which cannot fold the
        // index → "cannot infer generic type parameter"). Value-returning calls
        // stay non-type-shaped (the `else` below).
        .call => |c| switch (c.callee.data) {
            .identifier => |id| isTypeReturningBuiltinName(id.name) or contracts.isTypeConstructor(id.name),
            else => false,
        },
        // A reflected member projection (`@typeInfo(T).struct.fields[i].type`)
        // is a Type, so a `$T: Type` argument slot spelled with one binds
        // through `resolveTypeArg`, not through value inference.
        .field_access => typeInfoProjection(node) != null,
        .tuple_literal => |tl| blk: {
            for (tl.elements) |el| {
                if (!isTypeShapedAstNode(el.value, table)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

/// The parts of a reflected member list — `@typeInfo(T).<kind>.fields`. `kind`
/// travels as spelled; which kind `T` reflects into is resolution's.
pub const TypeInfoFields = struct {
    type_arg: *const Node,
    kind: []const u8,
};

/// The member list `node` spells, or null when it spells none.
pub fn typeInfoFields(node: *const Node) ?TypeInfoFields {
    const list = switch (node.data) {
        .field_access => |fa| fa,
        else => return null,
    };
    if (!std.mem.eql(u8, list.field, "fields")) return null;
    const kind = switch (list.object.data) {
        .field_access => |fa| fa,
        else => return null,
    };
    const call = switch (kind.object.data) {
        .call => |c| c,
        else => return null,
    };
    switch (call.callee.data) {
        .identifier => |id| if (!std.mem.eql(u8, id.name, "@typeInfo")) return null,
        else => return null,
    }
    if (call.args.len != 1) return null;
    return .{ .type_arg = call.args[0], .kind = kind.field };
}

/// The parts of a reflected member projection —
/// `@typeInfo(T).<kind>.fields[<index>].<member>`. `kind` and `member` travel
/// as spelled; which pairing names a type is resolution's.
pub const TypeInfoProjection = struct {
    type_arg: *const Node,
    kind: []const u8,
    index: *const Node,
    member: []const u8,
};

/// The projection `node` spells, or null when it spells none.
pub fn typeInfoProjection(node: *const Node) ?TypeInfoProjection {
    const member = switch (node.data) {
        .field_access => |fa| fa,
        else => return null,
    };
    const element = switch (member.object.data) {
        .index_expr => |ix| ix,
        else => return null,
    };
    const list = typeInfoFields(element.object) orelse return null;
    return .{
        .type_arg = list.type_arg,
        .kind = list.kind,
        .index = element.index,
        .member = member.field,
    };
}

/// Whether `node` spells a `@typeInfo` projection that
/// `Lowering.evalConstFieldAccessInt` folds to a compile-time integer: a member
/// list's `.len`, a struct member's `.index` or `.offset`, or an enum member's
/// `.value`. Pass 0 registers a module constant bound to one of these, so the
/// set must stay equal to what the folder answers.
pub fn typeInfoIntProjection(node: *const Node) bool {
    if (node.data == .field_access and std.mem.eql(u8, node.data.field_access.field, "len"))
        return typeInfoFields(node.data.field_access.object) != null;
    const p = typeInfoProjection(node) orelse return false;
    if (std.mem.eql(u8, p.kind, "struct")) return std.mem.eql(u8, p.member, "index") or std.mem.eql(u8, p.member, "offset");
    return std.mem.eql(u8, p.kind, "enum") and std.mem.eql(u8, p.member, "value");
}

/// Whether `node` grows from a `@typeInfo` call through member / index links,
/// whatever the chain spells. Arity is no part of the root: `@typeInfo` takes
/// one argument, so a chain over any other count names no type either.
pub fn typeInfoRooted(node: *const Node) bool {
    var cur = node;
    while (true) {
        switch (cur.data) {
            .field_access => |fa| cur = fa.object,
            .index_expr => |ix| cur = ix.object,
            .call => |c| return switch (c.callee.data) {
                .identifier => |id| std.mem.eql(u8, id.name, "@typeInfo"),
                else => false,
            },
            else => return false,
        }
    }
}

/// Comptime builtins whose call result IS a `Type` (so a call to one is
/// type-shaped). The type-CONSTRUCTOR builtins `@Vector`/generic-struct heads are
/// already covered by `.parameterized_type_expr`; this names the type-QUERY /
/// projection builtins that parse as a plain `.call`.
pub fn isTypeReturningBuiltinName(name: []const u8) bool {
    return std.mem.eql(u8, name, "@pointeeType") or
        std.mem.eql(u8, name, "@typeOf");
}

fn resolveParameterizedType(pt: *const ast.ParameterizedTypeExpr, table: *TypeTable, facts: Facts) TypeId {
    // Strip module prefix (e.g. "std.Box" → "Box")
    const base_name = if (std.mem.lastIndexOfScalar(u8, pt.name, '.')) |dot| pt.name[dot + 1 ..] else pt.name;
    // @Vector(N, T) is a built-in parameterized type
    if (std.mem.eql(u8, base_name, contracts.vector_head)) {
        if (pt.args.len == 2) {
            // The lane count is a literal or a named module-const integer — the
            // same dimension forms a fixed array accepts. An unresolvable count
            // is NOT a 0-lane vector (which would silently mis-size every load /
            // store); yield `.unresolved` so the failure surfaces.
            const si = StatelessInner{ .table = table, .facts = facts };
            const length = si.resolveArrayLen(pt.args[0]) orelse return .unresolved;
            const elem = resolveAstType(pt.args[1], table, facts);
            return table.vectorOf(elem, length);
        }
    }
    // @Array(N, T) is the named form of `[N]T`
    if (std.mem.eql(u8, base_name, contracts.array_head)) {
        if (pt.args.len == 2) {
            const si = StatelessInner{ .table = table, .facts = facts };
            const length = si.resolveArrayLen(pt.args[0]) orelse return .unresolved;
            const elem = resolveAstType(pt.args[1], table, facts);
            return table.arrayOf(elem, length);
        }
    }
    // @Slice(T, Len) is a fat pointer `{ptr, Len}`; `@Slice(T, i64)` is `[]T`
    if (std.mem.eql(u8, base_name, contracts.slice_head)) {
        if (pt.args.len == 2) {
            const elem = resolveAstType(pt.args[0], table, facts);
            const len_ty = resolveAstType(pt.args[1], table, facts);
            if (!table.isIntegerType(len_ty)) return .unresolved;
            return table.sliceOfLen(elem, len_ty);
        }
    }
    if (std.mem.eql(u8, base_name, contracts.int_head)) {
        if (pt.args.len != 2) return .unresolved;
        const si = StatelessInner{ .table = table, .facts = facts };
        const width_u32 = switch (program_index_mod.foldDimU32(pt.args[0], si, 1)) {
            .ok => |n| n,
            else => return .unresolved,
        };
        if (width_u32 > ir_types.max_int_width) return .unresolved;
        const signed: bool = switch (pt.args[1].data) {
            .enum_literal => |el| blk: {
                if (std.mem.eql(u8, el.name, "signed")) break :blk true;
                if (std.mem.eql(u8, el.name, "unsigned")) break :blk false;
                return .unresolved;
            },
            else => return .unresolved,
        };
        return table.internInteger(@intCast(width_u32), signed);
    }
    // Generic struct instantiation — register as named type
    const name_id = table.internString(pt.name);
    return table.intern(.{ .@"struct" = .{ .name = name_id, .fields = &.{} } });
}

// ── Inline type declarations ─────────────────────────────────────────

/// Inline-enum resolution for a FIELD-type position (`x: enum {...}`). Payload
/// type NAMES resolve through the injected `inner` recursion hook: the stateless
/// `StatelessInner` (flat) when reached from `resolveAstType`, or `*Lowering`
/// (visibility-aware) when reached from `Lowering.resolveTypeWithBindings` — so a
/// payload name resolves in the enclosing module's context.
/// The TOP-LEVEL per-decl nominal identity path (`Lowering.registerEnumDecl`)
/// shares the body via `buildEnumInfo` but interns under its own nominal id.
pub fn resolveInlineEnum(ed: *const ast.EnumDecl, table: *TypeTable, inner: anytype) TypeId {
    const name_id = table.internString(ed.name);
    // Anonymous inline enums are keyed by shape and payload defaults, same as structs.
    if (std.mem.eql(u8, ed.name, "__anon")) {
        const id = table.internAnonDefaults(buildEnumInfo(ed, table, inner), ed.variant_defaults);
        inner.recordVariantDefaults(id, ed.variant_defaults);
        return id;
    }
    if (table.findByName(name_id)) |existing| return existing;
    const info = buildEnumInfo(ed, table, inner);
    const id = table.internNominal(info, 0);
    table.updatePreservingKey(id, info);
    inner.recordVariantDefaults(id, ed.variant_defaults);
    return id;
}

/// Every member's tag: a stated one is its constant, an unstated one is the
/// previous tag's successor — plus one, or in a flags enum the bit above the
/// previous tag — and a bare first member is 0 (a flag, 1). Null when the tags
/// are the member indices, which every reader takes as the default.
pub fn memberTags(ed: *const ast.EnumDecl, alloc: std.mem.Allocator) ?[]const i64 {
    var any_stated = false;
    for (ed.variant_values) |v| any_stated = any_stated or v != null;
    if (!ed.is_flags and !any_stated) return null;
    var vals = std.ArrayList(i64).empty;
    var next: i64 = if (ed.is_flags) 1 else 0;
    for (0..ed.variant_names.len) |i| {
        const stated: ?i64 = if (i < ed.variant_values.len) (if (ed.variant_values[i]) |vv| enumVariantConst(vv) else null) else null;
        const tag = stated orelse next;
        vals.append(alloc, tag) catch unreachable;
        next = if (!ed.is_flags) (std.math.add(i64, tag, 1) catch tag) else if (tag <= 0) 1 else @as(i64, 1) << @intCast(64 - @clz(@as(u64, @bitCast(tag))));
    }
    return vals.items;
}

/// The integer a stated tag spells — an int or char literal, optionally
/// negated; null for any other expression, which registration diagnoses.
pub fn enumVariantConst(vv: *const Node) ?i64 {
    return switch (vv.data) {
        .int_literal => |il| il.value,
        .char_literal => |cl| cl.value,
        .unary_op => |uo| if (uo.op == .negate) (if (enumVariantConst(uo.operand)) |v| -v else null) else null,
        else => null,
    };
}

/// Build the `TypeInfo` body for an enum decl WITHOUT interning the top-level
/// nominal slot — the shared body-BUILDER behind both the stateless inline
/// field-type path (`resolveInlineEnum`) and the stateful per-decl registration
/// (`Lowering.registerEnumDecl`, which interns it under a per-decl nominal
/// identity so two same-name top-level enums get DISTINCT TypeIds). Payload
/// structs / variant field types ARE interned here — they are distinct nested
/// nominals, not the enum's own identity.
pub fn buildEnumInfo(ed: *const ast.EnumDecl, table: *TypeTable, inner: anytype) TypeInfo {
    const alloc = table.alloc;
    const name_id = table.internString(ed.name);

    const has_payloads = ed.variant_types.len > 0;
    if (has_payloads) {
        var fields = std.ArrayList(TypeInfo.EnumInfo.Variant).empty;
        for (ed.variant_names, 0..) |vn, i| {
            var field_ty: TypeId = .void;
            if (i < ed.variant_types.len) {
                if (ed.variant_types[i]) |vt| {
                    // For inline structs (__anon), rename to EnumName.variant_name.
                    // Only when the enum itself is NAMED: an anonymous enum
                    // would qualify every payload as `__anon.<variant>`, and
                    // two anon enums sharing a variant name would collide on
                    // it — those route
                    // through the shape-keyed path instead.
                    if (vt.data == .struct_decl and !std.mem.eql(u8, ed.name, "__anon")) {
                        const sd = &vt.data.struct_decl;
                        if (std.mem.eql(u8, sd.name, "__anon")) {
                            const qualified = std.fmt.allocPrint(alloc, "{s}.{s}", .{ ed.name, vn }) catch "__anon";
                            const qname_id = table.internString(qualified);
                            const defaults = alloc.alloc(?*const Node, sd.field_names.len) catch unreachable;
                            for (defaults, 0..) |*slot, k| slot.* = if (k < sd.field_defaults.len) sd.field_defaults[k] else null;
                            if (table.findByName(qname_id)) |existing| {
                                field_ty = existing;
                            } else {
                                var sfields = std.ArrayList(TypeInfo.StructInfo.Field).empty;
                                var inferred: StructLayout.Inferred = .none;
                                for (sd.field_names, sd.field_types, defaults) |fname, ftype_node, default| {
                                    const fty = if (ftype_node) |node| inner.resolveInner(node) else typed: {
                                        const ty = inner.defaultType(default.?);
                                        if (ty == null) inferred = .untyped else if (inferred == .none) inferred = .typed;
                                        break :typed ty orelse .unresolved;
                                    };
                                    sfields.append(alloc, .{
                                        .name = table.internString(fname),
                                        .ty = fty,
                                    }) catch unreachable;
                                }
                                const sinfo: TypeInfo = .{ .@"struct" = .{
                                    .name = qname_id,
                                    .fields = sfields.items,
                                } };
                                field_ty = table.internNominal(sinfo, 0);
                                table.updatePreservingKey(field_ty, sinfo);
                                if (inferred != .none) {
                                    const members = alloc.alloc(?usize, sfields.items.len) catch unreachable;
                                    for (members, 0..) |*member, k| member.* = k;
                                    inner.checkInferredFields(&.{field_ty}, sd, .{ .fields = sfields.items, .defaults = defaults, .explicit_members = members, .inferred = inferred });
                                }
                            }
                            inner.recordStructDefaults(field_ty, defaults);
                        } else {
                            field_ty = inner.resolveInner(vt);
                        }
                    } else {
                        field_ty = inner.resolveInner(vt);
                    }
                }
            }
            fields.append(alloc, .{
                .name = table.internString(vn),
                .payload = field_ty,
            }) catch unreachable;
        }
        // A struct backing type is the stated layout, its first field the tag
        // (`enum struct { tag: u32; _: u32; payload: [30]u32; }`); an integer
        // backing type is the tag alone.
        var backing_type: ?TypeId = null;
        var tag_type: ?TypeId = null;
        if (ed.backing_type) |bt| {
            const backing_ty = inner.resolveInner(bt);
            const backing_info = table.get(backing_ty);
            if (backing_info == .@"struct") {
                backing_type = backing_ty;
                if (backing_info.@"struct".fields.len > 0) {
                    tag_type = backing_info.@"struct".fields[0].ty;
                }
            } else {
                tag_type = backing_ty;
            }
        }

        var info: TypeInfo = .{ .@"enum" = .{
            .name = name_id,
            .variants = fields.items,
            .tag_type = tag_type orelse .i64,
            .layout = backing_type,
            .values = memberTags(ed, alloc),
        } };
        info.@"enum".else_member = elseMemberIfLegal(ed, table, info.@"enum");
        return info;
    }

    // Plain enum (no payloads)
    var variants = std.ArrayList(TypeInfo.EnumInfo.Variant).empty;
    for (ed.variant_names) |vn| {
        variants.append(alloc, .{ .name = table.internString(vn) }) catch unreachable;
    }
    const explicit_vals = memberTags(ed, alloc);
    // Resolve backing type for sized enums (e.g. enum u32 { ... })
    var enum_backing: ?TypeId = null;
    if (ed.backing_type) |bt| {
        // Only use simple backing types (u8, u16, u32, etc.), not struct backing (enum struct)
        if (bt.data != .struct_decl) {
            enum_backing = inner.resolveInner(bt);
        }
    }

    var info: TypeInfo = .{ .@"enum" = .{
        .name = name_id,
        .variants = variants.items,
        .is_flags = ed.is_flags,
        .values = explicit_vals,
        .tag_type = enum_backing orelse .i64,
    } };
    info.@"enum".else_member = elseMemberIfLegal(ed, table, info.@"enum");
    return info;
}

/// The declared `else` member, recorded only where it is legal: a payload-less
/// enum with an integer tag and no layout. An illegal one is recorded nowhere,
/// so no construction or match routes through it; the declaration sites
/// diagnose it.
pub fn elseMemberIfLegal(ed: *const ast.EnumDecl, table: *TypeTable, e: TypeInfo.EnumInfo) ?StringId {
    const name = ed.else_name orelse return null;
    const struct_backing = if (ed.backing_type) |bt| bt.data == .struct_decl else false;
    if (e.hasPayload() or e.layout != null or struct_backing or !table.isIntegerType(e.tag_type)) return null;
    return table.internString(name);
}

pub fn structSpreadFields(table: *TypeTable, ty: TypeId) error{ InvalidOperand, PrivateField }![]const TypeInfo.StructInfo.Field {
    const info = table.get(ty);
    if (info != .@"struct") return error.InvalidOperand;
    for (info.@"struct".fields) |field| {
        if (field.visibility == .private) return error.PrivateField;
    }
    return info.@"struct".fields;
}

pub const StructLayout = struct {
    fields: []const TypeInfo.StructInfo.Field,
    defaults: []const ?*const Node,
    explicit_members: []const ?usize,
    inferred: Inferred,

    /// What the layout's `name := value;` fields took from their defaults:
    /// `untyped` when one took no type.
    pub const Inferred = enum { none, typed, untyped };
};

pub fn buildStructLayout(sd: *const ast.StructDecl, table: *TypeTable, inner: anytype) ?StructLayout {
    const alloc = table.alloc;
    var fields = std.ArrayList(TypeInfo.StructInfo.Field).empty;
    var defaults = std.ArrayList(?*const Node).empty;
    var explicit_members = std.ArrayList(?usize).empty;
    var inferred: StructLayout.Inferred = .none;
    for (sd.field_names, sd.field_types, 0..) |fname, written, i| {
        const node = written orelse {
            const ty = inner.defaultType(sd.field_defaults[i].?);
            if (ty == null) inferred = .untyped else if (inferred == .none) inferred = .typed;
            fields.append(alloc, .{
                .name = table.internString(fname),
                .ty = ty orelse .unresolved,
                .visibility = if (i < sd.field_visibilities.len) sd.field_visibilities[i] else .public,
            }) catch @panic("out of memory");
            defaults.append(alloc, sd.field_defaults[i]) catch @panic("out of memory");
            explicit_members.append(alloc, i) catch @panic("out of memory");
            continue;
        };
        if (node.data == .spread_expr) {
            const spread = inner.expandStructSpread(node, fields.items.len) orelse return null;
            fields.appendSlice(alloc, spread) catch @panic("out of memory");
            defaults.appendNTimes(alloc, null, spread.len) catch @panic("out of memory");
            explicit_members.appendNTimes(alloc, null, spread.len) catch @panic("out of memory");
            continue;
        }
        const name = if (fname.len == 0)
            std.fmt.allocPrint(alloc, "{d}", .{fields.items.len}) catch @panic("out of memory")
        else
            fname;
        fields.append(alloc, .{
            .name = table.internString(name),
            .ty = inner.resolveInner(node),
            .visibility = if (i < sd.field_visibilities.len) sd.field_visibilities[i] else .public,
        }) catch @panic("out of memory");
        defaults.append(alloc, if (i < sd.field_defaults.len) sd.field_defaults[i] else null) catch @panic("out of memory");
        explicit_members.append(alloc, i) catch @panic("out of memory");
    }
    return .{ .fields = fields.items, .defaults = defaults.items, .explicit_members = explicit_members.items, .inferred = inferred };
}

pub fn resolveInlineStruct(sd: *const ast.StructDecl, table: *TypeTable, inner: anytype) TypeId {
    const name_id = table.internString(sd.name);

    const is_anon = std.mem.eql(u8, sd.name, "__anon");
    if (!is_anon) {
        if (table.findByName(name_id)) |existing| return existing;
    }

    const layout = buildStructLayout(sd, table, inner) orelse return .unresolved;
    const info: TypeInfo = .{ .@"struct" = .{
        .name = name_id,
        .fields = layout.fields,
    } };
    const id = if (!is_anon)
        table.internNominal(info, 0)
    else if (layout.inferred == .untyped)
        table.internUntypedAnon(info, layout.defaults)
    else
        table.internAnonDefaults(info, layout.defaults);
    if (!is_anon) table.updatePreservingKey(id, info);
    inner.recordStructDefaults(id, layout.defaults);
    if (layout.inferred != .none) inner.checkInferredFields(&.{id}, sd, layout);
    return id;
}

/// Inline-union resolution for a FIELD-type position. Field type NAMES resolve
/// through the injected `inner` hook (flat `StatelessInner` from `resolveAstType`,
/// or visibility-aware `*Lowering` from `resolveTypeWithBindings`). The
/// TOP-LEVEL per-decl nominal identity path
/// (`Lowering.registerUnionDecl`) shares the body via `buildUnionInfo` but interns
/// under its own nominal id.
pub fn resolveInlineUnion(ud: *const ast.UnionDecl, table: *TypeTable, inner: anytype) TypeId {
    const name_id = table.internString(ud.name);
    // Anonymous inline unions are shape-keyed, same as structs.
    if (std.mem.eql(u8, ud.name, "__anon")) {
        return table.internAnonShape(buildUnionInfo(ud, table, inner));
    }
    if (table.findByName(name_id)) |existing| return existing;
    const info = buildUnionInfo(ud, table, inner);
    const id = table.internNominal(info, 0);
    table.updatePreservingKey(id, info);
    return id;
}

/// Build the `TypeInfo` body for a union decl WITHOUT interning the top-level
/// nominal slot — the shared body-BUILDER behind both the stateless inline
/// field-type path (`resolveInlineUnion`) and the stateful per-decl registration
/// (`Lowering.registerUnionDecl`).
pub fn buildUnionInfo(ud: *const ast.UnionDecl, table: *TypeTable, inner: anytype) TypeInfo {
    const alloc = table.alloc;
    const name_id = table.internString(ud.name);

    var fields = std.ArrayList(TypeInfo.StructInfo.Field).empty;
    for (ud.field_names, ud.field_types) |fname, ftype_node| {
        const field_ty = inner.resolveInner(ftype_node);
        fields.append(alloc, .{
            .name = table.internString(fname),
            .ty = field_ty,
        }) catch unreachable;
    }
    return .{ .@"union" = .{
        .name = name_id,
        .fields = fields.items,
    } };
}

/// The error body of `Foo :: error { A, B }`. The declaration owns its
/// members, so two sets listing the same spelling own two different members,
/// and each member carries the payload type it declares. A declaration with
/// no members owns none, so every one of them is the empty set.
pub fn errorSetDeclInfo(esd: *const ast.ErrorSetDecl, table: *TypeTable, inner: anytype) TypeInfo {
    return errorSetDeclInfoOwned(esd, table, inner, esd.name);
}

/// `errorSetDeclInfo` with the owner spelling supplied: an inline `error { … }`
/// operand of a composition is owned by that composition, so its members render
/// under the composition's name.
pub fn errorSetDeclInfoOwned(esd: *const ast.ErrorSetDecl, table: *TypeTable, inner: anytype, owner_name: []const u8) TypeInfo {
    const alloc = table.alloc;
    const name_id = table.internString(owner_name);
    const owner = table.internErrorOwner(@ptrCast(esd), name_id);
    table.setOwnerSource(owner, inner.errorOwnerSource());

    var member_ids = std.ArrayList(u32).empty;
    defer member_ids.deinit(alloc);
    for (esd.tag_names, 0..) |tn, i| {
        const member = table.internMember(owner, tn);
        if (i < esd.tag_types.len) {
            if (esd.tag_types[i]) |payload| table.setMemberPayload(member, inner.resolveInner(payload));
        }
        member_ids.append(alloc, member) catch unreachable;
    }
    return table.errorSetInfo(.empty, member_ids.items);
}

pub fn internErrorSetDecl(esd: *const ast.ErrorSetDecl, table: *TypeTable, inner: anytype) TypeId {
    const id = table.intern(errorSetDeclInfo(esd, table, inner));
    table.setErrorOwnerType(@ptrCast(esd), id);
    return id;
}

/// Append the members the channel operand `name` contributes to `out`: a named
/// set contributes every member it declares, `Set.Member` the one it names.
/// False when the spelling names no error set.
pub fn channelOperandMembers(name: []const u8, table: *TypeTable, inner: anytype, out: *std.ArrayList(u32)) bool {
    if (inner.namespacedErrorSetType(name)) |set| {
        out.appendSlice(table.alloc, table.get(set).@"error".tags) catch unreachable;
        return true;
    }
    if (qualifiedChannelMember(name, table, inner)) |member| {
        out.append(table.alloc, member) catch unreachable;
        return true;
    }
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
        if (channelHeadErrorSet(name[0..dot], table, inner) != null) return false;
    }
    const set = inner.resolveName(name);
    if (set.isBuiltin()) return false;
    const info = table.get(set);
    if (info != .@"error") return false;
    out.appendSlice(table.alloc, info.@"error".tags) catch unreachable;
    return true;
}

/// The member id `Set.Member` names, or null when the head is not an error
/// set (declared, aliased, or namespaced) or the head carries no single member
/// of that name.
fn qualifiedChannelMember(name: []const u8, table: *TypeTable, inner: anytype) ?u32 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    const head = name[0..dot];
    _ = channelHeadErrorSet(head, table, inner) orelse return null;
    const set = inner.resolveName(head);
    if (set.isBuiltin() or table.get(set) != .@"error") return null;
    return switch (table.errorSetMember(set, name[dot + 1 ..])) {
        .one => |m| m,
        else => null,
    };
}

fn channelHeadErrorSet(head: []const u8, table: *TypeTable, inner: anytype) ?TypeId {
    if (table.findByName(table.internString(head))) |probe| {
        if (probe.isBuiltin() or table.get(probe) != .@"error") return null;
        return probe;
    }
    if (inner.aliasType(head)) |aliased| {
        if (aliased.isBuiltin() or table.get(aliased) != .@"error") return null;
        return aliased;
    }
    // A namespaced head (`ns.Set`) is not in the name table or the alias map.
    if (inner.namespacedErrorSetType(head)) |set| {
        if (set.isBuiltin() or table.get(set) != .@"error") return null;
        return set;
    }
    return null;
}

/// The error channel of a failable signature: `!Set` → that declared set
/// (registered by `internErrorSetDecl`); `!Set.Member` → the singleton channel
/// carrying that member; `!(A | B)` → the channel their members merge into. A
/// bare `!` — and a composition whose operands do not all name a set — is a
/// placeholder keyed by the channel's own spelling, refined per failable
/// function by the whole-program SCC pass.
pub fn resolveErrorType(ete: *const ast.ErrorTypeExpr, table: *TypeTable, inner: anytype) TypeId {
    if (ete.empty_set) return table.emptyErrorSet();
    if (ete.namedSet()) |name| {
        if (inner.namespacedErrorSetType(name)) |set| {
            return set;
        }
        if (qualifiedChannelMember(name, table, inner)) |member| {
            return table.errorSetType(.empty, &.{member});
        }
        // resolveName of the dotted spelling mints a struct used as the failable err.
        const head_is_set = if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot|
            channelHeadErrorSet(name[0..dot], table, inner) != null
        else
            false;
        if (!head_is_set) {
            return inner.resolveName(name);
        }
    } else if (ete.operands.len > 0) compose: {
        var members = std.ArrayList(u32).empty;
        defer members.deinit(table.alloc);
        for (ete.operands) |op| {
            if (!channelOperandMembers(op, table, inner, &members)) break :compose;
        }
        return table.errorSetType(.empty, members.items);
    }
    // `!` and `|` are not legal type/identifier names, so a spelling built from
    // them can never collide with a user-declared set.
    const spelling = if (ete.operands.len == 0)
        "!"
    else
        std.mem.join(table.alloc, " | ", ete.operands) catch return .unresolved;
    const name_id = table.internString(spelling);
    if (table.findByName(name_id)) |existing| return existing;
    return table.errorSetType(name_id, &.{});
}
