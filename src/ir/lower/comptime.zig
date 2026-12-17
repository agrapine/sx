const std = @import("std");
const lower_template = @import("template.zig");
const lower_cpu = @import("cpu.zig");
const literal_fields = @import("../../literal_fields.zig");
const Allocator = std.mem.Allocator;
const ast = @import("../../ast.zig");
const Node = ast.Node;
const types = @import("../types.zig");
const inst_mod = @import("../inst.zig");
const parser_mod = @import("../../parser.zig");
const comptime_vm = @import("../comptime_vm.zig");
const compiler_hooks = @import("../compiler_hooks.zig");
const comptime_value = @import("../comptime_value.zig");
const program_index_mod = @import("../program_index.zig");
const type_bridge = @import("../type_bridge.zig");
const resolver_mod = @import("../resolver.zig");
const generics_mod = @import("../generics.zig");
const ModuleConstInfo = program_index_mod.ModuleConstInfo;

const TypeId = types.TypeId;
const Ref = inst_mod.Ref;
const FuncId = inst_mod.FuncId;
const Function = inst_mod.Function;

const lower = @import("../lower.zig");
const lower_bound = @import("bound.zig");
const lower_generic = @import("generic.zig");
const lower_context_ext = @import("context_ext.zig");
const lower_decl = @import("decl.zig");
const lower_open_set = @import("open_set.zig");
const lower_error = @import("error.zig");
const lower_returns = @import("returns.zig");
const lower_expr = @import("expr.zig");
const Lowering = lower.Lowering;
const Scope = lower.Scope;
const ConstFoldFrame = lower.ConstFoldFrame;
const constFoldFrameContains = lower.constFoldFrameContains;
const SourceConstCtx = lower.SourceConstCtx;
const resolveBuiltin = Lowering.resolveBuiltin;
const isFloat = Lowering.isFloat;

/// Try to convert an array literal's elements into a compile-time
/// ConstantValue.aggregate, a `[N:X]T`'s terminator included. `array_ty` is the
/// array's resolved TypeId; its element type drives type-aware serialization of
/// struct-literal and nested-array elements. A literal at an unterminated
/// slice type folds to a slice over a static `[N]T`. Returns null for any
/// other non-array type or when an element is not a compile-time constant.
pub fn constArrayLiteral(self: *Lowering, elements: []const *const Node, array_ty: TypeId) ?inst_mod.ConstantValue {
    return constArrayLiteralInner(self, elements, array_ty, null);
}

fn appendConstSpreadElements(
    self: *Lowering,
    vals: *std.ArrayList(inst_mod.ConstantValue),
    operand: *const Node,
    dst_elem: TypeId,
    frame: ?*const ConstFoldFrame,
) bool {
    const saved_target = self.target_type;
    self.target_type = null;
    const op_ty = self.inferExprType(operand);
    self.target_type = saved_target;
    if (op_ty == .unresolved or op_ty.isBuiltin()) return false;
    switch (self.module.types.get(op_ty)) {
        .array => |arr| {
            const value = constNaturalValue(self, operand, op_ty, frame) orelse return false;
            for (0..arr.length) |i| {
                const element: inst_mod.ConstantValue = switch (value) {
                    .aggregate => |items| if (i < items.len) items[i] else return false,
                    .zeroinit => self.defaultConstant(arr.element) orelse .zeroinit,
                    .string => |sid| blk: {
                        const bytes = self.module.types.getString(sid);
                        break :blk if (i < bytes.len) .{ .int = bytes[i] } else .{ .int = 0 };
                    },
                    else => return false,
                };
                const converted = self.coerceConstant(element, arr.element, dst_elem) orelse return false;
                vals.append(self.alloc, converted) catch return false;
            }
            return true;
        },
        .@"struct" => {
            const fields = self.literalSpreadTypes(operand) orelse return false;
            defer self.alloc.free(fields);
            const value = constNaturalValue(self, operand, op_ty, frame) orelse return false;
            for (fields, 0..) |field, i| {
                const element: inst_mod.ConstantValue = switch (value) {
                    .aggregate => |items| if (i < items.len) items[i] else return false,
                    .zeroinit => self.defaultConstant(field.ty) orelse .zeroinit,
                    else => return false,
                };
                const converted = self.coerceConstant(element, field.ty, dst_elem) orelse return false;
                vals.append(self.alloc, converted) catch return false;
            }
            return true;
        },
        else => return false,
    }
}

fn constArrayLiteralInner(self: *Lowering, elements: []const *const Node, array_ty: TypeId, frame: ?*const ConstFoldFrame) ?inst_mod.ConstantValue {
    if (self.module.types.sliceInfoOf(array_ty)) |s| {
        if (s.sentinel != null) return null;
        const expanded_len = self.expandedElementCount(elements, false) orelse return null;
        const fields = self.alloc.alloc(inst_mod.ConstantValue, 2) catch return null;
        fields[0] = .{ .global_ref = constArrayGlobalInner(self, elements, s.element, frame) orelse return null };
        fields[1] = .{ .int = @intCast(expanded_len) };
        return .{ .aggregate = fields };
    }
    if (array_ty.isBuiltin()) return null;
    const info: types.TypeInfo.ArrayInfo = switch (self.module.types.get(array_ty)) {
        .array => |a| a,
        else => return null,
    };
    var vals = std.ArrayList(inst_mod.ConstantValue).empty;
    defer vals.deinit(self.alloc);
    for (elements) |elem| {
        if (elem.data == .spread_expr) {
            if (!appendConstSpreadElements(self, &vals, elem.data.spread_expr.operand, info.element, frame)) return null;
        } else {
            const v = constExprValueInner(self, elem, info.element, frame) orelse return null;
            vals.append(self.alloc, v) catch return null;
        }
    }
    if (vals.items.len != info.length) return null;
    if (info.sentinel) |x| vals.append(self.alloc, sentinelConstant(x, info.element)) catch return null;
    return .{ .aggregate = vals.toOwnedSlice(self.alloc) catch return null };
}

/// An array constant by its type and value.
pub const StaticArray = struct {
    ty: TypeId,
    value: inst_mod.ConstantValue,

    pub const Context = struct {
        pub fn hash(_: Context, key: StaticArray) u64 {
            var hasher = std.hash.Wyhash.init(0);
            std.hash.autoHash(&hasher, key.ty);
            key.value.hash(&hasher);
            return hasher.final();
        }

        pub fn eql(_: Context, a: StaticArray, b: StaticArray) bool {
            return a.ty == b.ty and a.value.eql(b.value);
        }
    };
};

pub const StaticArrays = std.HashMap(StaticArray, inst_mod.GlobalId, StaticArray.Context, std.hash_map.default_max_load_percentage);

/// The static `[N]T` global a slice of an array literal of `element`s points
/// at. In a constant it is immutable and shared by every literal of the same
/// value; in a mutable global's initializer it is writable and that slice's
/// own. A `[0]T` has an address too, so an empty slice reads present as a
/// `?[]T`, as a runtime `.[]` does. Null when an element is not a
/// compile-time constant.
pub fn constArrayGlobal(self: *Lowering, elements: []const *const Node, element: TypeId) ?inst_mod.GlobalId {
    return constArrayGlobalInner(self, elements, element, null);
}

fn constArrayGlobalInner(self: *Lowering, elements: []const *const Node, element: TypeId, frame: ?*const ConstFoldFrame) ?inst_mod.GlobalId {
    const expanded_len = self.expandedElementCount(elements, false) orelse return null;
    const ty = self.module.types.arrayOf(element, expanded_len);
    const value: inst_mod.ConstantValue = if (expanded_len == 0)
        .zeroinit
    else
        constArrayLiteralInner(self, elements, ty, frame) orelse return null;
    const name = self.module.types.internString("__sx_array");
    if (self.global_initializer != null)
        return self.module.addGlobal(.{ .name = name, .ty = ty, .init_val = value });
    const entry = self.static_arrays.getOrPut(.{ .ty = ty, .value = value }) catch @panic("out of memory");
    if (!entry.found_existing)
        entry.value_ptr.* = self.module.addGlobal(.{ .name = name, .ty = ty, .init_val = value, .is_const = true });
    return entry.value_ptr.*;
}

/// A `[N:X]T` terminator as a constant of the element type.
fn sentinelConstant(sentinel: i64, elem_ty: TypeId) inst_mod.ConstantValue {
    if (isFloat(elem_ty)) return .{ .float = types.floatFromInt(sentinel, elem_ty) };
    return .{ .int = sentinel };
}

/// `zeroValue`'s constant: zeroed storage, plus the `void` of every `any` and
/// `Type`, the terminator of every `[N:X]T` and the null of every high-bit
/// optional it holds. Null when zeroed storage already IS that value.
pub fn defaultConstant(self: *Lowering, ty: TypeId) ?inst_mod.ConstantValue {
    if (!self.module.types.defaultIsNonZero(ty)) return null;
    if (ty == .any) return nullAnyConstant(self);
    if (ty == .type_value) return .{ .int = TypeId.void.index() };
    switch (self.module.types.get(ty)) {
        .array => |a| {
            const vals = self.alloc.alloc(inst_mod.ConstantValue, a.storageLen()) catch return null;
            @memset(vals, self.defaultConstant(a.element) orelse .zeroinit);
            if (a.sentinel) |x| vals[a.length] = sentinelConstant(x, a.element);
            return .{ .aggregate = vals };
        },
        .@"struct" => |st| {
            const vals = self.alloc.alloc(inst_mod.ConstantValue, st.fields.len) catch return null;
            for (st.fields, 0..) |f, i| vals[i] = self.defaultConstant(f.ty) orelse .zeroinit;
            return .{ .aggregate = vals };
        },
        .optional => return nullConstant(self, ty),
        else => return null,
    }
}

/// The constant `@default` stands for at `ty` — `defaultValue`'s value,
/// folded. Null once refused at `span`, or when a field default does not fold.
pub fn constDefault(self: *Lowering, ty: TypeId, span: ast.Span, frame: ?*const ConstFoldFrame) ?inst_mod.ConstantValue {
    if (self.refuseCursorValue(ty, span, "default-initialize")) return null;
    if (self.refuseDefaultless(ty, span)) return null;
    return constDefaultOf(self, ty, frame);
}

/// `buildDefaultValue`'s constant. Null when a field default does not fold,
/// or the default is one an `impl Default` sets, which runs code.
fn constDefaultOf(self: *Lowering, ty: TypeId, frame: ?*const ConstFoldFrame) ?inst_mod.ConstantValue {
    if (!self.readsAuthoredDefault(ty)) {
        if (isOptional(self, ty)) return nullConstant(self, ty);
        return self.defaultConstant(ty) orelse .zeroinit;
    }
    if (self.implementsDefault(ty)) return unfoldablePart(self, ty);
    switch (self.module.types.get(ty)) {
        .@"struct" => |st| {
            const field_defaults = self.struct_defaults_by_tid.get(ty) orelse &.{};
            const vals = self.alloc.alloc(inst_mod.ConstantValue, st.fields.len) catch return null;
            for (st.fields, vals, 0..) |f, *val, i| {
                val.* = constFieldDefault(self, ty, f.ty, if (i < field_defaults.len) field_defaults[i] else null, frame) orelse return null;
            }
            return .{ .aggregate = vals };
        },
        .array => |a| {
            const element = constDefaultOf(self, a.element, frame) orelse return null;
            const vals = self.alloc.alloc(inst_mod.ConstantValue, a.storageLen()) catch return null;
            @memset(vals[0..a.length], element);
            if (a.sentinel) |x| vals[a.length] = sentinelConstant(x, a.element);
            return .{ .aggregate = vals };
        },
        else => unreachable,
    }
}

/// Publish the default of each type the compiler instantiates itself (see
/// `Module.instance_defaults`). A default that does not fold is left out, and
/// the evaluation that instantiates its type fails there.
pub fn recordInstanceDefaults(self: *Lowering) void {
    _ = buildConfig(self);
    for (self.module.functions.items) |*f| {
        switch (f.intrinsic orelse continue) {
            .@"@cObjectPaths", .@"@linkLibraries", .@"@buildFlags" => recordInstanceDefault(self, f.ret),
            else => {},
        }
    }
}

/// Begin an evaluation of `func_id` that reads and writes `@BuildOptions`
/// through the program's build config.
pub fn evaluate(self: *Lowering, func_id: FuncId) *comptime_vm.Evaluation {
    return comptime_vm.tryEval(self.alloc, self.module, func_id, buildConfig(self), null, self.factScheduler(), self.allowedRecovery());
}

/// The program's build config. Once `@BuildOptions` has registered, the
/// config is bound to it, its default is recorded and the compiler fills
/// `mainDir`, all before an evaluation can materialize the instance.
pub fn buildConfig(self: *Lowering) *compiler_hooks.BuildConfig {
    const config = &self.module.build_config;
    if (config.options_ty == .unresolved) {
        const table = &self.module.types;
        config.options_ty = table.findByName(table.internString("@BuildOptions")) orelse return config;
        if (self.mainDir()) |dir| config.setString(self.alloc, table, "mainDir", dir) catch |err| switch (err) {
            error.OutOfMemory => @panic("out of memory"),
            // A `@BuildOptions` of another shape fails its contract check.
            error.NoSuchField => {},
        };
    }
    recordInstanceDefault(self, config.options_ty);
    return config;
}

fn recordInstanceDefault(self: *Lowering, ty: TypeId) void {
    if (self.module.instance_defaults.contains(ty)) return;
    // The default can fold inside a global's fold, whose wait for the default
    // context it takes no part in.
    const saved_static = self.static_initializer;
    const saved_wait = self.context_wait;
    self.static_initializer = true;
    defer {
        self.static_initializer = saved_static;
        self.context_wait = saved_wait;
    }
    if (self.defaultless(ty) != null) return;
    const value = constDefaultOf(self, ty, null) orelse return;
    self.module.instance_defaults.put(self.module.alloc, ty, value) catch @panic("out of memory");
}

/// The constant a field of `owner` takes when nothing initializes it: its
/// `declared` default, or the default of its type.
fn constFieldDefault(self: *Lowering, owner: TypeId, field_ty: TypeId, declared: ?*const Node, frame: ?*const ConstFoldFrame) ?inst_mod.ConstantValue {
    const expr = declared orelse return constDefaultOf(self, field_ty, frame);
    const pin = Lowering.SubstitutionPin.enter(self, self.memberSubstitution(owner));
    defer pin.restore();
    return constExprValueInner(self, expr, field_ty, frame);
}

/// `nullAny`'s constant: `{ data = null, typeId = void }`.
pub fn nullAnyConstant(self: *Lowering) inst_mod.ConstantValue {
    const words = self.alloc.alloc(inst_mod.ConstantValue, 2) catch @panic("out of memory");
    words[0] = .null_val;
    words[1] = .{ .int = TypeId.void.index() };
    return .{ .aggregate = words };
}

pub fn untypedLeaf(self: *Lowering, node: *const Node) ?program_index_mod.Untyped {
    const name = switch (node.data) {
        .identifier => |id| id.name,
        .type_expr => |te| te.name,
        else => null,
    };
    if (name) |n| {
        if (self.scope) |scope| {
            const scoped = scope.lookupBoundary(n);
            if (scoped.crossed != .none and scoped.constantOwner() == null) return null;
            if (scoped.binding) |binding| return binding.untyped;
        }
        // A bound integer reads at its type, before a same-named declaration.
        if (self.comptime_value_bindings) |cvb| if (cvb.get(n)) |bound| if (self.isIntEx(bound.ty)) return null;
    }
    return untypedSelected(self, constLeaf(self, node) orelse return null);
}

const ConstLeaf = struct {
    value: *const Node,
    declared_type: ?TypeId,
    source: ?[]const u8,
    environment: ?@import("../../imports.zig").EnvironmentId,
    /// The struct declaring a struct constant; null for any other constant.
    owner: ?TypeId = null,

    fn fromSelected(sel: SelectedConst) ConstLeaf {
        return .{ .value = sel.info.value, .declared_type = sel.info.declared_type, .source = sel.source, .environment = sel.environment };
    }
};

/// A struct constant's value lowers under its struct's member substitution;
/// any other constant's under its own (`pinConstValue`).
fn pinConstLeaf(self: *Lowering, leaf: ConstLeaf) ConstEnvironmentPin {
    const owner = leaf.owner orelse return self.pinConstValue(leaf.value, leaf.environment);
    const pin = self.pinConstEnvironment(leaf.environment, self.memberSubstitution(owner));
    if (leaf.value.lexical_block != null) self.setDeclarationContext(leaf.value);
    return pin;
}

fn constLeaf(self: *Lowering, node: *const Node) ?ConstLeaf {
    const name = switch (node.data) {
        .identifier => |id| id.name,
        .type_expr => |te| te.name,
        else => null,
    };
    if (name) |n| switch (self.selectModuleConst(n)) {
        .resolved => |sel| return ConstLeaf.fromSelected(sel),
        else => {},
    };
    if (self.qualifiedTypeName(node)) |path| {
        defer self.alloc.free(path);
        if (std.mem.lastIndexOfScalar(u8, path, '.')) |dot| {
            if (self.selectQualifiedConst(path[0..dot], path[dot + 1 ..])) |sel|
                return ConstLeaf.fromSelected(sel);
        }
    }
    if (node.data == .field_access) {
        const fa = node.data.field_access;
        if (fa.object.data != .identifier) return null;
        const head = fa.object.data.identifier.name;
        if (self.scope) |scope| if (scope.lookup(head) != null) return null;
        const from = self.current_source_file orelse self.main_file orelse return null;
        const ty = switch (self.selectNominalLeaf(head, self.environmentForSource(from).?, fa.object.data.identifier.is_raw)) {
            .resolved => |t| t,
            else => return null,
        };
        const author = self.plain_struct_authors.get(ty) orelse return null;
        const info = self.struct_const_by_tid.get(.{ .ty = ty, .name = self.module.types.internString(fa.field) }) orelse return null;
        return .{ .source = author.source, .environment = self.declarationEnvironment(.{ .struct_decl = author.decl }, author.source), .value = info.value, .declared_type = info.ty, .owner = info.owner };
    }
    return null;
}

fn untypedSelected(self: *Lowering, sel: ConstLeaf) ?program_index_mod.Untyped {
    if (sel.declared_type != null) return null;
    var frame = self.untyped_const_frame;
    while (frame) |f| : (frame = f.parent) {
        if (f.value == sel.value) return null;
    }
    const next = Lowering.ConstValueFrame{ .value = sel.value, .parent = self.untyped_const_frame };
    self.untyped_const_frame = &next;
    defer self.untyped_const_frame = next.parent;
    const pin = pinConstLeaf(self, sel);
    defer pin.unpin();
    return program_index_mod.untypedConst(sel.value, self);
}

/// Try to convert a single AST expression into a compile-time ConstantValue.
/// `expected_ty` is the destination element/field type — it lets aggregate
/// leaves (struct literals, nested arrays) serialize with the correct shape
/// rather than collapsing to null. Returns null if the
/// expression is not constant-foldable here.
pub fn constExprValue(self: *Lowering, expr: *const Node, expected_ty: TypeId) ?inst_mod.ConstantValue {
    return constExprValueInner(self, expr, expected_ty, null);
}

/// The present `?child` constant holding `payload`.
pub fn someConstant(self: *Lowering, child: TypeId, payload: inst_mod.ConstantValue) inst_mod.ConstantValue {
    switch (self.module.types.optionalShape(child)) {
        // A pointer-word or slice optional is the payload's own bytes.
        .pointer_word, .slice => return payload,
        .high_bit => return switch (payload) {
            .int => |v| .{ .int = @bitCast(self.module.types.integerLayout(child).?.storageWord(@bitCast(v))) },
            else => payload,
        },
        .flag => {},
    }
    const fields = self.alloc.alloc(inst_mod.ConstantValue, 2) catch @panic("out of memory");
    fields[0] = payload;
    fields[1] = .{ .boolean = true };
    return .{ .aggregate = fields };
}

/// The payload of `value`, a constant of optional type `opt_ty`; null when the
/// constant is absent.
pub fn constantPayload(self: *Lowering, value: inst_mod.ConstantValue, opt_ty: TypeId) ?inst_mod.ConstantValue {
    const child = self.module.types.get(opt_ty).optional.child;
    return switch (self.module.types.optionalShape(child)) {
        .pointer_word => if (value == .null_val) null else value,
        .high_bit => switch (value) {
            .int => |word| if (@as(u64, @bitCast(word)) == self.module.types.optionalNullWord(child))
                null
            else
                .{ .int = @bitCast(self.module.types.integerLayout(child).?.normalize(@bitCast(word))) },
            else => .{ .int = 0 },
        },
        .slice => switch (value) {
            .null_val => null,
            .aggregate => |fields| if (fields[0] == .null_val and fields[1] == .int and
                @as(u64, @bitCast(fields[1].int)) == self.module.types.optionalNullLen(child)) null else value,
            else => value,
        },
        .flag => switch (value) {
            .aggregate => |fields| if (fields[1] == .boolean and fields[1].boolean) fields[0] else null,
            else => null,
        },
    };
}

/// The null constant of `opt_ty`. A `.null_val` emits as zeroed storage, which
/// a high-bit optional reads as a present 0 and a slice optional as a present
/// empty slice.
pub fn nullConstant(self: *Lowering, opt_ty: TypeId) inst_mod.ConstantValue {
    const child = self.module.types.get(opt_ty).optional.child;
    switch (self.module.types.optionalShape(child)) {
        .high_bit => return .{ .int = @bitCast(self.module.types.optionalNullWord(child)) },
        .slice => {
            const fields = self.alloc.alloc(inst_mod.ConstantValue, 2) catch @panic("out of memory");
            fields[0] = .null_val;
            fields[1] = .{ .int = @bitCast(self.module.types.optionalNullLen(child)) };
            return .{ .aggregate = fields };
        },
        .flag, .pointer_word => return .null_val,
    }
}

/// A string literal's constant at `dst`: the literal takes the shape `dst`
/// names and converts to `dst`. Null when no conversion reaches `dst`.
pub fn constStringLiteral(self: *Lowering, lit: ast.StringLiteral, dst: TypeId, span: ast.Span) ?inst_mod.ConstantValue {
    const bytes = self.stringLiteralBytes(lit);
    const src = self.literalType(dst, bytes.len);
    return switch (self.coercionResolver().classify(src, dst)) {
        .no_op, .array_to_many_ptr => .{ .string = self.module.types.internString(bytes) },
        .array_drop_terminator => blk: {
            const vals = self.alloc.alloc(inst_mod.ConstantValue, bytes.len) catch @panic("out of memory");
            for (bytes, vals) |b, *v| v.* = .{ .int = b };
            break :blk .{ .aggregate = vals };
        },
        .adds_terminator_reject => blk: {
            self.refuseAddedTerminator(src, dst, span, null);
            break :blk null;
        },
        else => null,
    };
}

fn constExprValueInner(self: *Lowering, expr: *const Node, expected_ty: TypeId, frame: ?*const ConstFoldFrame) ?inst_mod.ConstantValue {
    const author = Lowering.AuthorScope.enter(self, expr);
    defer author.leave();
    if (expr.data == .default_value) return constDefault(self, expected_ty, expr.span, frame);
    if (expr.data == .undef_literal) return .zeroinit;
    if (self.readsContext(expr)) return constContextRead(self, expr, expected_ty);
    // An interface-typed leaf is a STATIC position (§6.6): the one operand that
    // coerces names a module-scope global, because a relocatable symbol is what
    // the image can hold. Serializing anything else here would lay the operand's
    // own bytes into the handle's three words.
    if (self.isErasedProtocolType(expected_ty)) return staticInterfaceLeaf(self, expr, expected_ty);
    if (isOptional(self, expected_ty)) {
        switch (expr.data) {
            .null_literal => return nullConstant(self, expected_ty),
            else => {},
        }
        if (!isOptional(self, self.inferExprType(expr))) {
            const child = self.module.types.get(expected_ty).optional.child;
            return someConstant(self, child, constExprValueInner(self, expr, child, frame) orelse return null);
        }
    }
    if (self.literalNodeType(expr, expected_ty)) |src| {
        if (!self.checkConstantLeaf(src, expected_ty, expr.span)) return null;
    }
    if (isFloat(expected_ty) and self.isAdaptableFloat(expr)) {
        if (program_index_mod.evalConstFloatInit(expr, self, expected_ty)) |value|
            return .{ .float = value };
    }
    if (self.untypedString(expr)) |lit| return constStringLiteral(self, lit, expected_ty, expr.span);
    const ctx = SourceConstCtx{ .lowering = self, .frame = frame };
    if (expr.data != .char_literal and program_index_mod.untypedInteger(expr, ctx) != null) {
        const v = program_index_mod.evalConstIntExpr(expr, ctx) orelse return null;
        // An int element in a FLOAT destination converts exactly (the
        // int+float promotion rule, element-wise — `[2]f64 : .[1, 2.5]`).
        if (isFloat(expected_ty)) return .{ .float = types.floatFromInt(v, expected_ty) };
        self.checkIntLiteralFits(v, expected_ty, expr.span);
        return .{ .int = @truncate(v) };
    }
    return switch (expr.data) {
        .char_literal => |cl| blk: {
            if (isFloat(expected_ty)) break :blk .{ .float = @floatFromInt(cl.value) };
            self.checkCharLiteralFits(cl, expected_ty, expr.span);
            break :blk .{ .int = cl.value };
        },
        .bool_literal => |bl| .{ .boolean = bl.value },
        .float_literal => |fl| constFloatLeaf(self, fl.value, expected_ty, expr.span),
        // A `null` in a pointer or optional field is a compile-time
        // constant: the zero pointer, or the optional's null. Without this arm
        // the aggregate is wrongly rejected as non-constant.
        .null_literal => if (expected_ty == .any) nullAnyConstant(self) else if (isOptional(self, expected_ty)) nullConstant(self, expected_ty) else .null_val,
        .unary_op => |uo| switch (uo.op) {
            .negate => switch (uo.operand.data) {
                .float_literal => |fl| constFloatLeaf(self, -fl.value, expected_ty, expr.span),
                else => null,
            },
            .xx => blk: {
                const src = self.inferExprType(uo.operand);
                if (src == .unresolved or expected_ty == .unresolved) break :blk null;
                const value = constNaturalValue(self, uo.operand, src, frame) orelse break :blk null;
                break :blk self.castConstant(value, src, expected_ty, expr.span);
            },
            else => null,
        },
        .array_literal => |al| constArrayLiteralInner(self, al.elements, expected_ty, frame),
        .struct_literal => |sl| if (buildsUnfoldable(self, &sl, expected_ty))
            constUnfoldableLiteral(self, &sl, expected_ty, expr.span, frame)
        else if (sl.field_inits.len == 0 and expected_ty != .unresolved and self.refuseEmptyLiteral(expected_ty, expr.span))
            null
        else
            constStructLiteralInner(self, &sl, expected_ty, expr.span, frame, null, true),
        // An enum tag as an aggregate leaf (`[2]Color = .[.green, .blue]`, or
        // an enum field inside a global struct) serializes to its tag int
        // against the leaf's declared enum type.
        .enum_literal => |el| self.constEnumLiteral(&el, expected_ty, expr.span),
        .cast_expr => |pc| constCastValue(self, &pc, expected_ty, expr.span, frame),
        // Any other shape: a compile-time CONST EXPRESSION over named consts
        // and const-aggregate leaves (`r = K + 1`, `g = LIT.r`, `b = K[1]`)
        // serializes through the shared folders — source-aware, like every
        // const fold. A non-foldable expression (a call, a runtime read)
        // stays null: the caller keeps its fallback (inline re-lowering for
        // struct consts, a loud diagnostic for globals/array consts).
        else => blk: {
            if (expr.data == .identifier) {
                const name = expr.data.identifier.name;
                switch (self.selectModuleConst(name)) {
                    .resolved => |sel| {
                        if (constSelectedValue(self, name, sel, expected_ty, frame)) |value| break :blk value;
                    },
                    else => {},
                }
                if (self.constFuncRef(expr, expected_ty)) |value| break :blk value;
            }
            if (expr.data == .field_access) {
                const fa = expr.data.field_access;
                if (self.qualifiedTypeName(fa.object)) |path| {
                    defer self.alloc.free(path);
                    if (self.selectQualifiedConst(path, fa.field)) |sel| {
                        if (constSelectedValue(self, fa.field, sel, expected_ty, frame)) |value| break :blk value;
                    }
                }
                if (self.qualifiedVariantEnum(expr)) |ty| break :blk constQualifiedVariant(self, expr, ty, expected_ty);
                const object_ty = self.inferExprType(fa.object);
                if (self.module.types.get(object_ty) == .@"struct") {
                    const index = switch (self.mentionField(object_ty, fa.field, expr.span)) {
                        .hit => |hit| hit.index,
                        else => null,
                    };
                    if (index) |i| {
                        if (constNaturalValue(self, fa.object, object_ty, frame)) |value| {
                            if (value == .aggregate) {
                                const field_ty = self.getStructFields(object_ty)[i].ty;
                                if (!self.checkConstantWidens(field_ty, expected_ty, expr.span)) break :blk null;
                                if (self.coerceConstant(value.aggregate[i], field_ty, expected_ty)) |converted| break :blk converted;
                            }
                        }
                    }
                }
            }
            if (self.fieldCall(expr)) |c| {
                if (self.fieldProjection(c)) |field| {
                    if (constNaturalValue(self, field.object, field.object_ty, frame)) |value| {
                        if (value == .aggregate) {
                            if (!self.checkConstantWidens(field.ty, expected_ty, expr.span)) break :blk null;
                            if (self.coerceConstant(value.aggregate[field.index], field.ty, expected_ty)) |converted| break :blk converted;
                        }
                    }
                }
            }
            if (self.isIntEx(expected_ty)) {
                if (program_index_mod.evalConstIntExpr(expr, ctx)) |v| {
                    // An operation's result keeps its type; a named or builtin read adapts as a literal does.
                    const typed = expr.data == .binary_op or expr.data == .index_expr;
                    if (typed and !self.checkConstantWidens(self.inferExprType(expr), expected_ty, expr.span)) break :blk null;
                    self.checkIntLiteralFits(v, expected_ty, expr.span);
                    break :blk inst_mod.ConstantValue{ .int = @truncate(v) };
                }
            }
            if (isFloat(expected_ty)) {
                const source_ty = self.inferExprType(expr);
                if (isFloat(source_ty)) {
                    const v = program_index_mod.evalConstFloatExpr(expr, ctx) orelse break :blk null;
                    break :blk self.coerceConstant(.{ .float = v }, source_ty, expected_ty);
                }
                if (program_index_mod.evalConstIntExpr(expr, ctx)) |v| break :blk inst_mod.ConstantValue{ .float = types.floatFromInt(v, expected_ty) };
            }
            break :blk null;
        },
    };
}

/// `operand as T` over a constant operand: the operand's constant in its own
/// type, cast to `T`, then carried to `expected_ty` implicitly.
pub fn constCastValue(self: *Lowering, pc: *const ast.CastExpr, expected_ty: TypeId, span: ast.Span, frame: ?*const ConstFoldFrame) ?inst_mod.ConstantValue {
    if (pc.is_checked) return null;
    const dst = self.resolveTypeArg(pc.type_expr);
    const src = self.inferExprType(pc.operand);
    if (dst == .unresolved or src == .unresolved) return null;
    const value = constNaturalValue(self, pc.operand, src, frame) orelse return null;
    const cast = self.castConstant(value, src, dst, span) orelse return null;
    if (!self.checkConstantWidens(dst, expected_ty, span)) return null;
    return self.coerceConstant(cast, dst, expected_ty);
}

/// A float literal's constant at `expected_ty`. An integer destination takes
/// the float only when it is integral.
fn constFloatLeaf(self: *Lowering, value: f64, expected_ty: TypeId, span: ast.Span) ?inst_mod.ConstantValue {
    if (self.isIntEx(expected_ty)) return .{ .int = self.foldIntegralFloat(value, expected_ty, span) orelse return null };
    return .{ .float = self.adoptFloatValue(value, expected_ty, span) };
}

fn isOptional(self: *Lowering, ty: TypeId) bool {
    return !ty.isBuiltin() and self.module.types.get(ty) == .optional;
}

pub fn foldFieldInt(self: *Lowering, node: *const Node, frame: ?*const ConstFoldFrame) ?i64 {
    const c = self.fieldCall(node) orelse return null;
    const field = self.fieldProjection(c) orelse return null;
    if (!self.isIntEx(field.ty)) return null;
    const value = constNaturalValue(self, field.object, field.object_ty, frame) orelse return null;
    if (value != .aggregate) return null;
    const member = value.aggregate[field.index];
    return if (member == .int) member.int else null;
}

fn constSelectedValue(self: *Lowering, name: []const u8, sel: SelectedConst, expected_ty: TypeId, frame: ?*const ConstFoldFrame) ?inst_mod.ConstantValue {
    if (sel.info.poisoned) return null;
    if (constFoldFrameContains(frame, name, sel.environment)) return null;
    const f = ConstFoldFrame{ .name = name, .environment = sel.environment, .parent = frame };
    const pin = self.pinConstValue(sel.info.value, sel.environment);
    defer pin.unpin();
    const value = if (sel.info.declared_type != null)
        self.numericConstValue(sel.info, .{ .lowering = self, .frame = &f }) orelse
            constExprValueInner(self, sel.info.value, sel.info.ty, &f) orelse return null
    else
        constNaturalValue(self, sel.info.value, sel.info.ty, &f) orelse return null;
    return self.coerceConstant(value, sel.info.ty, expected_ty);
}

/// Serialize an enum-literal initializer (`.Variant`) into a static constant
/// of the destination enum type `ty`, holding the variant's tag value. The tag
/// respects explicit variant values (`enum { a; b :: 5; }`); the enum's
/// backing width is applied by the const emitters via the destination type's
/// LLVM type. A non-enum destination is diagnosed loudly rather than silently
/// zero-initialized.
pub fn constEnumLiteral(self: *Lowering, el: *const ast.EnumLiteral, ty: TypeId, span: ast.Span) ?inst_mod.ConstantValue {
    if (!ty.isBuiltin()) {
        const info = self.module.types.get(ty);
        if (info == .@"enum") {
            const e = info.@"enum";
            if (self.findVariantIndex(e.variants, el.name)) |i| return variantConstant(self, e, i, "", span);
            if (self.diagnostics) |d|
                d.addFmt(.err, span, "'.{s}' is not a variant of enum '{s}'", .{ el.name, self.module.types.getString(e.name) });
            return null;
        }
    }
    if (self.diagnostics) |d|
        d.addFmt(.err, span, "enum-literal global initializer '.{s}' is only supported for a plain enum destination type", .{el.name});
    return null;
}

/// A qualified variant spelling `E.X`, `ty` the enum `E` names, serialized
/// against the destination type `expected_ty`.
pub fn constQualifiedVariant(self: *Lowering, node: *const Node, ty: TypeId, expected_ty: TypeId) ?inst_mod.ConstantValue {
    const fa = node.data.field_access;
    const e = self.module.types.get(ty).@"enum";
    const prefix = self.qualifiedTypeName(fa.object).?;
    defer self.alloc.free(prefix);
    const value = variantConstant(self, e, self.findVariantIndex(e.variants, fa.field).?, prefix, node.span) orelse return null;
    return self.coerceConstant(value, ty, expected_ty);
}

/// The constant of the variant at `index` of enum `e`, spelled under `prefix`
/// (empty for `.name`). A payload variant spelled so is refused.
fn variantConstant(self: *Lowering, e: types.TypeInfo.EnumInfo, index: u32, prefix: []const u8, span: ast.Span) ?inst_mod.ConstantValue {
    const variant = e.variants[index];
    if (variant.payload != .void) {
        self.refuseBarePayloadVariant(prefix, self.module.types.getString(variant.name), variant.payload, span);
        return null;
    }
    if (e.values) |vals| {
        if (index < vals.len) return tagConstant(self, e, vals[index]);
    }
    return tagConstant(self, e, index);
}

/// The constant of a payload-free value of enum `e` with tag `tag`. A
/// payload-free enum is its tag; one laid out as `{ tag, payload area }` (it
/// carries a payload or states its layout) holds the tag over a zeroed area.
fn tagConstant(self: *Lowering, e: types.TypeInfo.EnumInfo, tag: i64) inst_mod.ConstantValue {
    if (!e.hasPayload() and e.layout == null) return .{ .int = tag };
    const fields = self.alloc.alloc(inst_mod.ConstantValue, 2) catch @panic("out of memory");
    fields[0] = .{ .int = tag };
    fields[1] = .zeroinit;
    return .{ .aggregate = fields };
}

/// Whether struct literal `sl` builds a `ty` no constant holds: a union, or
/// a variant of an enum with a payload.
pub fn buildsUnfoldable(self: *Lowering, sl: *const ast.StructLiteral, ty: TypeId) bool {
    if (!ty.isBuiltin() and self.module.types.get(ty) == .@"union") return true;
    return buildsVariant(self, sl, ty);
}

/// Whether struct literal `sl` builds a variant of `ty`, an enum with a
/// payload: `.name{ … }` or `E.name{ … }`.
fn buildsVariant(self: *Lowering, sl: *const ast.StructLiteral, ty: TypeId) bool {
    const te = sl.type_expr orelse return false;
    if (ty.isBuiltin() or self.module.types.get(ty) != .@"enum" or !self.module.types.get(ty).@"enum".hasPayload()) return false;
    return switch (te.data) {
        .enum_literal => true,
        .field_access => |fa| self.payloadEnumHead(fa) == ty,
        else => false,
    };
}

/// The constant of union or variant literal `sl` at `ty`: `unfoldablePart`'s,
/// once each value the literal holds folds as a struct literal's field does.
/// Null once refused, or when one does not fold.
pub fn constUnfoldableLiteral(self: *Lowering, sl: *const ast.StructLiteral, ty: TypeId, span: ast.Span, frame: ?*const ConstFoldFrame) ?inst_mod.ConstantValue {
    if (sl.init_block != null) return null;
    if (self.module.types.get(ty) == .@"union") {
        if (!self.checkUnionLiteral(sl, ty, span)) return null;
        for (sl.field_inits) |fi| {
            const member_ty = self.fieldLvalueResolve(ty, fi.name.?).?.valueType();
            _ = constExprValueInner(self, fi.value, member_ty, frame) orelse return null;
        }
    } else {
        _ = constVariantPayload(self, sl, ty, span, frame) orelse return null;
    }
    return unfoldablePart(self, ty);
}

/// The constant of the payload variant literal `sl` gives a `ty`: the
/// variant's declared default for empty braces, a struct payload's literal,
/// the payload type's default for other empty braces, or the single value.
/// Null once refused, or when it does not fold.
fn constVariantPayload(self: *Lowering, sl: *const ast.StructLiteral, ty: TypeId, span: ast.Span, frame: ?*const ConstFoldFrame) ?inst_mod.ConstantValue {
    const name = switch (sl.type_expr.?.data) {
        .enum_literal => |el| el.name,
        .field_access => |fa| fa.field,
        else => unreachable,
    };
    const e = self.module.types.get(ty).@"enum";
    const index = self.bracedVariant(name, ty, e, span) orelse return null;
    const payload_ty = e.variants[index].payload;
    if (sl.field_inits.len == 0) {
        if (self.variantDefault(ty, index)) |declared| return constFieldDefault(self, ty, payload_ty, declared, frame);
    }
    if (!payload_ty.isBuiltin() and self.module.types.get(payload_ty) == .@"struct") {
        var payload_sl = sl.*;
        payload_sl.type_expr = null;
        payload_sl.struct_name = null;
        return constStructLiteralInner(self, &payload_sl, payload_ty, span, frame, null, true);
    }
    if (sl.field_inits.len == 0) {
        if (self.refuseDefaultlessPayload(ty, name, payload_ty, span)) return null;
        return constDefaultOf(self, payload_ty, frame);
    }
    if (self.refuseExtraPayloadValues(name, payload_ty, sl.field_inits.len, span)) return null;
    return constExprValueInner(self, sl.field_inits[0].value, payload_ty, frame);
}

/// The constant of a `ty` part no constant holds: a default an `impl
/// Default` sets, which runs code, a variant with a payload, or a union
/// literal. Null, or a zero value standing in under `unfoldable_probe`,
/// which records it.
pub fn unfoldablePart(self: *Lowering, ty: TypeId) ?inst_mod.ConstantValue {
    const probe = if (self.unfoldable_probe) |*p| p else return null;
    probe.reached = true;
    return self.defaultConstant(ty) orelse .zeroinit;
}

/// Try to convert a struct literal into a compile-time ConstantValue.aggregate of the
/// struct's fields in declaration order, filling missing fields from the struct's
/// field defaults. Returns null if any value is not constant-foldable.
pub fn constStructLiteral(self: *Lowering, sl: *const ast.StructLiteral, ty: TypeId, span: ast.Span, frame: ?*const ConstFoldFrame, contextual: bool) ?inst_mod.ConstantValue {
    return constStructLiteralInner(self, sl, ty, span, frame, null, contextual);
}

fn constStructLiteralInner(self: *Lowering, sl: *const ast.StructLiteral, ty: TypeId, span: ast.Span, frame: ?*const ConstFoldFrame, field_index: ?u32, contextual: bool) ?inst_mod.ConstantValue {
    if (sl.init_block != null) return null;
    if (!contextual and sl.struct_name == null and sl.type_expr == null) {
        const value = constAnonLiteral(self, sl, frame) orelse return null;
        return if (field_index) |i| value.aggregate[i] else value;
    }
    if (ty.isBuiltin()) return null;
    const ti = self.module.types.get(ty);
    if (ti == .array) {
        if (field_index != null) return null;
        if (sl.field_inits.len == 0) return null;
        const info = ti.array;
        var vals = std.ArrayList(inst_mod.ConstantValue).empty;
        defer vals.deinit(self.alloc);
        for (sl.field_inits) |fi| {
            if (fi.value.data == .spread_expr) {
                if (!appendConstSpreadElements(self, &vals, fi.value.data.spread_expr.operand, info.element, frame)) return null;
            } else if (fi.name != null and !fi.was_shorthand) {
                if (self.diagnostics) |d|
                    d.add(.err, "cannot use a named field initializer in an array literal", fi.name_span orelse fi.value.span);
                return null;
            } else {
                const v = constExprValueInner(self, fi.value, info.element, frame) orelse return null;
                vals.append(self.alloc, v) catch return null;
            }
        }
        if (vals.items.len != info.length) {
            if (self.diagnostics) |d|
                d.addFmt(.err, span, "array literal has {d} elements, expected {d}", .{ vals.items.len, info.length });
            return null;
        }
        if (info.sentinel) |x| vals.append(self.alloc, sentinelConstant(x, info.element)) catch return null;
        return .{ .aggregate = vals.toOwnedSlice(self.alloc) catch return null };
    }
    if (ti != .@"struct") return null;
    if (!self.checkPlainInitializerNames(sl, ty)) return null;
    const struct_fields = ti.@"struct".fields;
    const field_defaults: []const ?*const Node = self.struct_defaults_by_tid.get(ty) orelse &.{};

    const selected = self.alloc.alloc(?inst_mod.ConstantValue, struct_fields.len) catch return null;
    defer self.alloc.free(selected);
    @memset(selected, null);
    var indices = Lowering.StructLiteralIndices.init(self, sl, ty);
    defer indices.deinit(self.alloc);
    for (sl.field_inits) |fi| {
        if (fi.value.data == .spread_expr) {
            const operand = fi.value.data.spread_expr.operand;
            const fields = self.literalSpreadTypes(operand) orelse return null;
            defer self.alloc.free(fields);
            const operand_ty = self.inferExprType(operand);
            const value = constNaturalValue(self, operand, operand_ty, frame) orelse return null;
            for (fields, 0..) |field, i| {
                const index = indices.spread(self, field.name, fi.value.span) orelse return null;
                const element = switch (value) {
                    .aggregate => |values| values[i],
                    .zeroinit => self.defaultConstant(field.ty) orelse .zeroinit,
                    else => return null,
                };
                const converted = self.coerceConstant(element, field.ty, struct_fields[index].ty) orelse return null;
                selected[index] = converted;
            }
        } else {
            const index = indices.plain(self, fi) orelse return null;
            if (field_index) |wanted| {
                if (index != wanted) continue;
            }
            const expected_ty = struct_fields[index].ty;
            const value = constExprValueInner(self, fi.value, expected_ty, frame) orelse return null;
            selected[index] = value;
        }
    }
    const vals = if (field_index == null)
        self.alloc.alloc(inst_mod.ConstantValue, struct_fields.len) catch return null
    else
        null;
    for (struct_fields, selected, 0..) |sf, value, i| {
        if (field_index) |wanted| {
            if (i != wanted) continue;
        }
        const resolved = value orelse blk: {
            const declared = if (i < field_defaults.len) field_defaults[i] else null;
            if (declared == null and self.refuseOmittedField(ty, i, span)) return null;
            break :blk constFieldDefault(self, ty, sf.ty, declared, frame) orelse return null;
        };
        if (field_index != null) return resolved;
        vals.?[i] = resolved;
    }
    return .{ .aggregate = vals.? };
}

fn constNaturalValue(self: *Lowering, expr: *const Node, ty: TypeId, frame: ?*const ConstFoldFrame) ?inst_mod.ConstantValue {
    if (expr.data == .struct_literal) return constStructLiteralInner(self, &expr.data.struct_literal, ty, expr.span, frame, null, false);
    return constExprValueInner(self, expr, ty, frame);
}

fn constAnonLiteral(self: *Lowering, sl: *const ast.StructLiteral, frame: ?*const ConstFoldFrame) ?inst_mod.ConstantValue {
    var shape = literal_fields.Anonymous(inst_mod.ConstantValue){};
    defer shape.deinit(self.alloc);
    const saved_target = self.target_type;
    self.target_type = null;
    defer self.target_type = saved_target;
    for (sl.field_inits) |fi| {
        if (fi.value.data == .spread_expr) {
            const operand = fi.value.data.spread_expr.operand;
            const fields = self.literalSpreadTypes(operand) orelse return null;
            defer self.alloc.free(fields);
            const value = constNaturalValue(self, operand, self.inferExprType(operand), frame) orelse return null;
            for (fields, 0..) |field, i| {
                const element = switch (value) {
                    .aggregate => |values| values[i],
                    .zeroinit => self.defaultConstant(field.ty) orelse .zeroinit,
                    else => return null,
                };
                shape.contribute(self.alloc, field.name, .spread, element) catch unreachable;
            }
        } else {
            const value = constNaturalValue(self, fi.value, self.inferExprType(fi.value), frame) orelse return null;
            shape.contribute(self.alloc, fi.name, .direct, value) catch {
                if (self.diagnostics) |d| d.addFmt(.err, fi.name_span orelse fi.value.span, "field '{s}' initialized twice", .{fi.name.?});
                return null;
            };
        }
    }
    const values = self.alloc.alloc(inst_mod.ConstantValue, shape.named.items.len + shape.unnamed.items.len) catch return null;
    for (shape.named.items, values[0..shape.named.items.len]) |field, *value| value.* = field.value;
    @memcpy(values[shape.named.items.len..], shape.unnamed.items);
    return .{ .aggregate = values };
}

/// The default context's value at `path`, a `readsContext` node in a static
/// initializer. Null anywhere else, where `context` is the one in force when
/// the code runs, and for a global's read before the default context is
/// emitted, which waits for it. A comptime wrapper can emit the default context
/// before the scan settles it.
fn staticContextValue(self: *Lowering, path: *const Node) ?lower_context_ext.ContextValue {
    if (!self.static_initializer) return null;
    if (!self.context_settled and self.context_default_frame == null and !self.program_index.contains(.global, "kDefaultContext")) {
        if (self.context_wait == null) self.context_wait = self.reportMark();
        return null;
    }
    return self.defaultContextValue(path);
}

/// The constant a read of `context` folds to at `expected_ty`.
fn constContextRead(self: *Lowering, path: *const Node, expected_ty: TypeId) ?inst_mod.ConstantValue {
    const read = staticContextValue(self, path) orelse return null;
    if (!self.checkConstantLeaf(read.ty, expected_ty, path.span)) return null;
    if (isOptional(self, expected_ty) and !isOptional(self, read.ty)) {
        const child = self.module.types.get(expected_ty).optional.child;
        return someConstant(self, child, self.coerceConstant(read.value, read.ty, child) orelse return null);
    }
    return self.coerceConstant(read.value, read.ty, expected_ty);
}

/// The handle a static interface-typed position folds to. Null after a
/// located refusal: the position is judged on the written shape, so an operand
/// that is not a module-scope global's path never reaches the image.
fn staticInterfaceLeaf(self: *Lowering, expr: *const Node, expected_ty: TypeId) ?inst_mod.ConstantValue {
    var operand = expr;
    while (operand.data == .unary_op and operand.data.unary_op.op == .xx) operand = operand.data.unary_op.operand;
    if (self.readsContext(operand)) return constContextRead(self, operand, expected_ty);
    if (self.protocolErasureConst(operand, expected_ty)) |folded| return folded;
    const d = self.diagnostics orelse return null;
    const shown = self.formatTypeName(expected_ty);
    if (operand.data == .struct_literal and operand.data.struct_literal.field_inits.len == 0) {
        const id = d.addFmtId(.err, expr.span, "'.{{ }}' is a struct literal, not a '{s}' handle", .{shown});
        d.addHelpFmt(id, expr.span, null, "a static '{s}' position names a module-scope global of a conforming type", .{shown});
        return null;
    }
    const id = d.addFmtId(.err, expr.span, "a static '{s}' position takes a module-scope global, and this operand is not one", .{shown});
    d.addHelpFmt(id, expr.span, null, "the handle borrows the global's own symbol, which is what the image can hold; a path rooted at a global VALUE ('g.field') is refused for the same reason", .{});
    return null;
}

/// What a node projects to among the comptime constants.
pub const ComptimeLookup = union(enum) {
    /// A name in `comptime_constants`, or a named field of one that is a
    /// `.struct_val`.
    value: Lowering.ComptimeValue,
    /// The node does not read a comptime constant.
    not_comptime,
    /// The field access names a field that its comptime struct does not have.
    missing_field: *const ast.FieldAccess,

    pub fn get(self: ComptimeLookup) ?Lowering.ComptimeValue {
        return switch (self) {
            .value => |v| v,
            .not_comptime, .missing_field => null,
        };
    }
};

/// Project a node to a comptime constant. A comptime struct is not a
/// namespace: a field it does not have is `.missing_field`.
pub fn evalComptimeValue(self: *Lowering, node: *const Node) ComptimeLookup {
    switch (node.data) {
        .identifier => |id| {
            if (self.rangeCursorValue(id.name)) |v| return .{ .value = .{ .int_val = v } };
            return if (self.comptime_constants.get(id.name)) |v| .{ .value = v } else .not_comptime;
        },
        .call => {
            const c = self.fieldCall(node) orelse return .not_comptime;
            const obj = evalComptimeValue(self, c.args[0]).get() orelse return .not_comptime;
            if (obj != .struct_val) return .not_comptime;
            const index = self.comptimeIndexOf(c.args[1]) orelse self.evalComptimeInt(c.args[1]) orelse return .not_comptime;
            if (index < 0 or index >= obj.struct_val.len) return .not_comptime;
            return .{ .value = obj.struct_val[@intCast(index)].value };
        },
        .field_access => |*fa| {
            const obj = switch (evalComptimeValue(self, fa.object)) {
                .value => |v| v,
                .not_comptime => return .not_comptime,
                .missing_field => |missing| return .{ .missing_field = missing },
            };
            if (obj != .struct_val) return .not_comptime;
            for (obj.struct_val) |f| {
                if (std.mem.eql(u8, f.name, fa.field)) return .{ .value = f.value };
            }
            return .{ .missing_field = fa };
        },
        else => return .not_comptime,
    }
}

/// Report each read of a comptime struct field that does not exist in
/// `node`, through `!`, `and`, `or` and comparisons. A short-circuited operand
/// is checked too.
pub fn reportMissingComptimeFields(self: *Lowering, node: *const Node) void {
    switch (node.data) {
        .field_access => switch (evalComptimeValue(self, node)) {
            .missing_field => |fa| reportMissingComptimeField(self, fa, node.span),
            .value, .not_comptime => {},
        },
        .unary_op => |uo| reportMissingComptimeFields(self, uo.operand),
        .binary_op => |bo| {
            reportMissingComptimeFields(self, bo.lhs);
            reportMissingComptimeFields(self, bo.rhs);
        },
        else => {},
    }
}

pub fn reportMissingComptimeField(self: *Lowering, fa: *const ast.FieldAccess, span: ast.Span) void {
    const d = self.diagnostics orelse return;
    const owner = self.qualifiedTypeName(fa.object);
    defer if (owner) |o| self.alloc.free(o);
    d.addFmt(.err, span, "'{s}' has no field '{s}'", .{ owner orelse "@host", fa.field });
}

/// The type of the comptime constant that `node` reads: the exact type of a
/// scalar (`@host.safety` is `bool`), and for a struct value (`@host`,
/// `@host.cpu.x86`) the struct that the contract module declares, reached
/// through the declared fields. `.unresolved` for a struct value whose
/// declaration is not in the program. Null when `node` reads no comptime
/// constant.
pub fn comptimeValueType(self: *Lowering, node: *const Node) ?TypeId {
    const lookup = evalComptimeValue(self, node);
    if (lookup == .missing_field) return .unresolved;
    return switch (lookup.get() orelse return null) {
        .bool_val => .bool,
        .int_val => .i64,
        .enum_tag => |et| et.ty,
        .target_variant => null,
        .struct_val => comptimeStructType(self, node) orelse .unresolved,
    };
}

/// The declared struct type of the comptime struct value that `node` reads.
pub fn comptimeStructType(self: *Lowering, node: *const Node) ?TypeId {
    switch (node.data) {
        .identifier => |id| {
            const cv = self.comptime_constants.get(id.name) orelse return null;
            if (cv != .struct_val) return null;
            return self.module.types.findByName(self.module.types.internString(id.name));
        },
        .field_access => |fa| {
            const parent = comptimeStructType(self, fa.object) orelse return null;
            const info = self.module.types.get(parent);
            if (info != .@"struct") return null;
            const name = self.module.types.internString(fa.field);
            for (info.@"struct".fields) |f| {
                if (f.name == name) return f.ty;
            }
            return null;
        },
        else => return null,
    }
}

/// Evaluate a compile-time condition for `inline if`.
/// Handles target/value comparisons, `not`, and short-circuit `and` / `or`
/// chains.
pub fn evalComptimeCondition(self: *Lowering, node: *const Node) ?bool {
    return evalComptimeConditionDepth(self, node, 0);
}

fn evalComptimeConditionDepth(self: *Lowering, node: *const Node, depth: u32) ?bool {
    // Const chains recurse through module_const_map; a (rejected-elsewhere
    // but representable) self-referential const must not loop here.
    if (depth > 16) return null;
    if (evalComptimeValue(self, node).get()) |cv| {
        if (cv == .bool_val) return cv.bool_val;
    }
    switch (node.data) {
        .bool_literal => |bl| return bl.value,
        .unary_op => |uo| {
            if (uo.op != .not) return null;
            const inner = evalComptimeConditionDepth(self, uo.operand, depth + 1) orelse return null;
            return !inner;
        },
        // A bare identifier naming a module const folds through the const's
        // value expression (`ENABLED :: false`, chains, `F :: @host.os == .ios`).
        // Only a bool-shaped fold counts; anything else stays runtime.
        .identifier => |id| switch (self.selectModuleConst(id.name)) {
            .resolved => |sel| {
                if (sel.info.poisoned) return null;
                const restore = self.pinConstValue(sel.info.value, sel.environment);
                defer restore.unpin();
                return evalComptimeConditionDepth(self, sel.info.value, depth + 1);
            },
            .none => {
                const info = self.program_index.lookup(.module_const, id.name) orelse return null;
                if (info.poisoned) return null;
                return evalComptimeConditionDepth(self, info.value, depth + 1);
            },
            .own_opaque, .not_a_const, .ambiguous => return null,
        },
        .binary_op => {},
        else => return null,
    }
    const bo = &node.data.binary_op;
    if (bo.op == .and_op or bo.op == .or_op) reportMissingComptimeFields(self, bo.rhs);
    if (bo.op == .and_op) {
        const lhs = evalComptimeConditionDepth(self, bo.lhs, depth + 1) orelse return null;
        if (!lhs) return false;
        return evalComptimeConditionDepth(self, bo.rhs, depth + 1);
    }
    if (bo.op == .or_op) {
        const lhs = evalComptimeConditionDepth(self, bo.lhs, depth + 1) orelse return null;
        if (lhs) return true;
        return evalComptimeConditionDepth(self, bo.rhs, depth + 1);
    }
    if (bo.op != .eq and bo.op != .neq) return null;
    return compareComptimeValue(self, evalComptimeValue(self, bo.lhs).get() orelse return null, bo);
}

/// `cv == rhs` (or `!=`, per `bo.op`) against the literal spelling `bo.rhs`.
pub fn compareComptimeValue(self: *Lowering, cv: Lowering.ComptimeValue, bo: *const ast.BinaryOp) ?bool {
    switch (cv) {
        .enum_tag => |et| {
            const result = et.tag == (enumVariantOf(self, bo.rhs, et.ty) orelse return null);
            return if (bo.op == .eq) result else !result;
        },
        .target_variant => |tv| {
            const variant_name = switch (bo.rhs.data) {
                .enum_literal => |el| el.name,
                else => return null,
            };
            const result = std.mem.eql(u8, tv.variant, variant_name);
            return if (bo.op == .eq) result else !result;
        },
        .int_val => |iv| {
            // RHS must be an integer literal
            const rhs_val: i64 = switch (bo.rhs.data) {
                .int_literal => |il| il.value,
                .char_literal => |cl| cl.value,
                else => return null,
            };
            const result = iv == rhs_val;
            return if (bo.op == .eq) result else !result;
        },
        .bool_val => |bv| {
            const rhs_val = switch (bo.rhs.data) {
                .bool_literal => |bl| bl.value,
                else => return null,
            };
            const result = bv == rhs_val;
            return if (bo.op == .eq) result else !result;
        },
        .struct_val => return null,
    }
}

/// The selection an `inline match` folds to: a single arm body, or nothing
/// (no arm matched and no `else:` — the runtime form's skip-to-merge,
/// expressed statically).
pub const InlineMatchSel = union(enum) {
    body: *const Node,
    /// The arm of a callable pattern, which lowers with `bindings` in force.
    bound: BoundArm,
    none_matched,
    /// An arm's pattern is refused, and the refusal is reported.
    refused,
};

/// An arm whose pattern writes binders, and the type bindings it lowers under:
/// the ones in force, with each binder the pattern writes. The selection owns
/// `bindings`.
pub const BoundArm = struct {
    body: *const Node,
    bindings: std.StringHashMap(TypeId),

    /// Put `bindings` in force for one visit of `body`.
    pub fn enter(arm: BoundArm, self: *Lowering) ArmBindings {
        const outer = self.type_bindings;
        self.type_bindings = arm.bindings;
        return .{ .l = self, .outer = outer };
    }
};

/// The bindings a `BoundArm` put in force, and the ones it put them over.
pub const ArmBindings = struct {
    l: *Lowering,
    outer: ?std.StringHashMap(TypeId),

    /// Free the arm's bindings and put back the ones they were put over.
    pub fn leave(scope: ArmBindings) void {
        scope.l.type_bindings.?.deinit();
        scope.l.type_bindings = scope.outer;
    }
};

/// Whether `me` selects its arm at lower time: an `inline match`, or a match
/// on a binder of the return of the body being lowered, which the body binds
/// from its answer.
pub fn isStaticMatch(self: *Lowering, me: *const ast.MatchExpr) bool {
    if (me.is_comptime) return true;
    const fd = self.return_binder_decl orelse return false;
    return lower_decl.bodyBindsReturnBinder(self, fd, subjectName(me) orelse return false);
}

/// The name a match subject spells when it is a bare name.
pub fn subjectName(me: *const ast.MatchExpr) ?[]const u8 {
    return switch (me.subject.data) {
        .identifier => |id| id.name,
        .type_expr => |te| te.name,
        else => null,
    };
}

/// The arm an `inline match` selects at lower time: by the folded value of its
/// subject, else by the bound type its subject names. Null when neither folds,
/// and the match is a runtime one. Lowering and return inference both select
/// through here, so a body's inferred return is the selected arm's.
pub fn selectInlineMatch(self: *Lowering, me: *const ast.MatchExpr) ?InlineMatchSel {
    if (evalComptimeMatch(self, me)) |arm_body| return .{ .body = arm_body };
    return evalStaticTypeMatch(self, me);
}

/// Fold an `inline match T { case <category|Type>: … }` whose SUBJECT is a
/// statically-BOUND generic type param: classify the bound type against
/// each arm at lower time and select the first match (else-arm fallback).
/// The siblings are DROPPED WHOLE — each kind arm only type-checks for its
/// own kind (`x.ptr` exists on slices, `x as @Interface` on protocol
/// values), so lowering them all would reject every mixed-kind generic
/// body. Same discipline as `evalComptimeMatch` / `inline if` branch
/// elimination; a `compile_error(…)` arm fires only when SELECTED.
/// Null → not foldable here (subject isn't a bound type param) — the
/// caller keeps the runtime tag-switch lowering.
pub fn evalStaticTypeMatch(self: *Lowering, me: *const ast.MatchExpr) ?InlineMatchSel {
    const sname = subjectName(me) orelse return null;
    const tb = self.type_bindings orelse return null;
    const subject_tid = tb.get(sname) orelse return null;
    for (me.arms) |arm| {
        const pat = arm.pattern orelse continue; // else: handled below
        if (boundedBinder(pat)) |binder| {
            if (self.diagnostics) |d|
                d.addFmt(.err, binder.span, "a binder in a type pattern takes no bound: '${s}' captures what the subject holds at its place", .{binder.data.type_expr.name});
            return .refused;
        }
        const pname: ?[]const u8 = switch (pat.data) {
            .identifier => |id| if (id.is_raw) null else id.name,
            .type_expr => |te| if (te.is_generic) {
                var bindings = if (self.type_bindings) |in_force| in_force.clone() catch @panic("out of memory") else std.StringHashMap(TypeId).init(self.alloc);
                bindings.put(te.name, subject_tid) catch @panic("out of memory");
                return .{ .bound = .{ .body = arm.body, .bindings = bindings } };
            } else if (te.is_raw) null else te.name,
            .function_type_expr, .slice_type_expr, .array_type_expr, .optional_type_expr, .pointer_type_expr, .many_pointer_type_expr, .tuple_type_expr, .return_type_expr, .parameterized_type_expr, .closure_type_expr => if (ast.writesBinder(pat)) {
                const names = writtenBinders(self, pat);
                defer self.alloc.free(names);
                const bindings = bindPattern(self, pat, names, subject_tid) orelse continue;
                return .{ .bound = .{ .body = arm.body, .bindings = bindings } };
            } else if (pat.data == .function_type_expr) null else blk: {
                if (!type_bridge.isTypeShapedAstNode(pat, &self.module.types)) return null;
                break :blk null;
            },
            .error_type_expr, .spread_expr => {
                if (!ast.writesBinder(pat)) return .none_matched;
                if (self.diagnostics) |d|
                    d.addFmt(.err, pat.span, "a type pattern captures through a slice, an array, an optional, a pointer, a result list or a callable; this pattern captures through none of them", .{});
                return .refused;
            },
            else => blk: {
                // A composite type expression (`case ?i64:`, `case [:0]u8:`)
                // names one type; any other pattern is a value pattern.
                if (!type_bridge.isTypeShapedAstNode(pat, &self.module.types)) return null;
                break :blk null;
            },
        };
        if (pname) |name| {
            // A bound type binder names the type it is bound to.
            if (tb.get(name)) |bound| {
                if (self.module.types.sameType(bound, subject_tid)) return .{ .body = arm.body };
                continue;
            }
            if (unboundAlternativeName(self, name)) continue;
            if (self.staticTypeMatchesCategory(subject_tid, name)) return .{ .body = arm.body };
        } else {
            if (namesUnboundAlternativeBinder(self, pat, tb)) continue;
            if (self.module.types.sameType(self.resolveTypeArg(pat), subject_tid)) return .{ .body = arm.body };
        }
    }
    for (me.arms) |arm| {
        if (arm.pattern == null) return .{ .body = arm.body };
    }
    return .none_matched;
}

/// The alternatives of the bound on the return binder that the static match
/// `me` is on, and that no arm of `me` selects for each type of. Null when the
/// subject is no return binder whose bound lists alternatives, or when an arm
/// is refused or does not fold, which the selection reports or lowers at run
/// time.
pub fn uncoveredReturnAlternatives(self: *Lowering, me: *const ast.MatchExpr) ?[]const *const Node {
    const fd = self.return_binder_decl orelse return null;
    const subject = subjectName(me) orelse return null;
    if (!lower_decl.bodyBindsReturnBinder(self, fd, subject)) return null;
    const alts = binderAlternatives(fd.return_type.?, subject) orelse return null;
    for (me.arms) |arm| if (arm.pattern == null) return &.{};
    const names = lower_bound.alternativeNames(self, alts);
    defer self.alloc.free(names);
    var missing = std.ArrayList(*const Node).empty;
    for (alts.alternatives) |alt| {
        const covered = if (lower_bound.alternativeRank(alt, names) == .concrete)
            armSelectsFor(self, me, subject, alt, names) orelse {
                missing.deinit(self.alloc);
                return null;
            }
        else for (me.arms) |arm| {
            if (patternCoversShape(self, arm.pattern.?, alt, names, subject)) break true;
        } else false;
        if (!covered) missing.append(self.alloc, alt) catch @panic("out of memory");
    }
    return missing.toOwnedSlice(self.alloc) catch @panic("out of memory");
}

/// The alternatives the bound of the binder `name` lists, where the type
/// expression `node` writes that binder.
fn binderAlternatives(node: *const Node, name: []const u8) ?ast.BoundAlternatives {
    return switch (node.data) {
        .type_expr => |te| if (!te.is_generic or !std.mem.eql(u8, te.name, name)) null else for (te.protocol_constraints) |c| {
            if (c.data == .bound_alternatives) break c.data.bound_alternatives;
        } else null,
        .slice_type_expr => |st| binderAlternatives(st.element_type, name),
        .array_type_expr => |at| binderAlternatives(at.element_type, name),
        .optional_type_expr => |ot| binderAlternatives(ot.inner_type, name),
        .pointer_type_expr => |pt| binderAlternatives(pt.pointee_type, name),
        .many_pointer_type_expr => |mp| binderAlternatives(mp.element_type, name),
        .parameterized_type_expr => |pt| binderAlternativesOf(pt.args, name),
        .tuple_type_expr => |tt| binderAlternativesOf(tt.field_types, name),
        .return_type_expr => |rt| binderAlternativesOf(rt.field_types, name),
        .function_type_expr => |ft| binderAlternativesOf(ft.param_types, name) orelse
            if (ft.return_type) |rt| binderAlternatives(rt, name) else null,
        else => null,
    };
}

fn binderAlternativesOf(nodes: []const *Node, name: []const u8) ?ast.BoundAlternatives {
    for (nodes) |n| if (binderAlternatives(n, name)) |alts| return alts;
    return null;
}

/// Whether an arm of `me` selects for the type the concrete alternative `alt`
/// names, with `subject` bound to that type and none of `names` bound, as in
/// the specialization that selects `alt`. Null when an arm is refused or does
/// not fold.
fn armSelectsFor(self: *Lowering, me: *const ast.MatchExpr, subject: []const u8, alt: *const Node, names: []const []const u8) ?bool {
    const outer = self.type_bindings;
    var probe = outer.?.clone() catch @panic("out of memory");
    for (names) |n| _ = probe.remove(n);
    probe.put(subject, self.resolveTypeWithBindings(alt)) catch @panic("out of memory");
    self.type_bindings = probe;
    defer {
        self.type_bindings.?.deinit();
        self.type_bindings = outer;
    }
    return switch (evalStaticTypeMatch(self, me) orelse return null) {
        .body => true,
        .bound => |arm| {
            var bindings = arm.bindings;
            bindings.deinit();
            return true;
        },
        .none_matched => false,
        .refused => null,
    };
}

/// Whether the arm pattern `pat` selects for each type the alternative `alt`
/// admits, where `alt` holds names of `names`. The subject's own name takes
/// every type, a category takes each shape of its kind, and any other pattern
/// takes `alt` when it takes each of its places.
fn patternCoversShape(self: *Lowering, pat: *const Node, alt: *const Node, names: []const []const u8, subject: []const u8) bool {
    if (spelledName(pat)) |name| {
        if (std.mem.eql(u8, name, subject)) return true;
        if (shapeCategory(alt)) |category| if (std.mem.eql(u8, name, category)) return true;
    }
    return placeCovers(self, pat, alt, names);
}

/// The category each type of the shape `alt` belongs to.
fn shapeCategory(alt: *const Node) ?[]const u8 {
    return switch (alt.data) {
        .slice_type_expr => "slice",
        .array_type_expr => "array",
        .optional_type_expr => "optional",
        .pointer_type_expr, .many_pointer_type_expr => "pointer",
        else => null,
    };
}

/// Whether the place `pat` of a pattern takes each type the place `alt` of an
/// alternative holds. A binder takes any type, and a name of `names` that
/// `alt` holds is taken by the same name. A place that holds no such name is
/// taken by a pattern that names its type. A shape is taken by the same shape
/// whose places take its places. A function type holds every callable of its
/// signature, so only a callable pattern, which writes a binder, takes it.
fn placeCovers(self: *Lowering, pat: *const Node, alt: *const Node, names: []const []const u8) bool {
    switch (pat.data) {
        .type_expr => |te| if (te.is_generic) return true,
        .error_type_expr => |ete| if (ete.binder) return alt.data == .error_type_expr,
        else => {},
    }
    if (heldName(alt, names)) |held| {
        if ((pat.data == .error_type_expr) != (alt.data == .error_type_expr)) return false;
        return std.mem.eql(u8, spelledName(pat) orelse return false, held);
    }
    if (alt.data == .error_type_expr or pat.data == .error_type_expr) return sameChannelSpelling(pat, alt);
    if (!holdsAny(alt, names) and !ast.writesBinder(pat)) {
        if (holdsAny(pat, names)) return false;
        return self.module.types.sameType(self.resolveTypeWithBindings(pat), self.resolveTypeWithBindings(alt));
    }
    return switch (alt.data) {
        .slice_type_expr => |a| pat.data == .slice_type_expr and pat.data.slice_type_expr.sentinel == a.sentinel and
            placeCovers(self, pat.data.slice_type_expr.element_type, a.element_type, names),
        .array_type_expr => |a| pat.data == .array_type_expr and pat.data.array_type_expr.sentinel == a.sentinel and
            sameLength(self, pat.data.array_type_expr.length, a.length) and
            placeCovers(self, pat.data.array_type_expr.element_type, a.element_type, names),
        .optional_type_expr => |a| pat.data == .optional_type_expr and
            placeCovers(self, pat.data.optional_type_expr.inner_type, a.inner_type, names),
        .pointer_type_expr => |a| pat.data == .pointer_type_expr and
            placeCovers(self, pat.data.pointer_type_expr.pointee_type, a.pointee_type, names),
        .many_pointer_type_expr => |a| pat.data == .many_pointer_type_expr and pat.data.many_pointer_type_expr.sentinel == a.sentinel and
            placeCovers(self, pat.data.many_pointer_type_expr.element_type, a.element_type, names),
        .tuple_type_expr => |a| pat.data == .tuple_type_expr and placesCover(self, pat.data.tuple_type_expr.field_types, a.field_types, names),
        .return_type_expr => |a| pat.data == .return_type_expr and placesCover(self, pat.data.return_type_expr.field_types, a.field_types, names),
        .parameterized_type_expr => |a| pat.data == .parameterized_type_expr and std.mem.eql(u8, pat.data.parameterized_type_expr.name, a.name) and
            placesCover(self, pat.data.parameterized_type_expr.args, a.args, names),
        .function_type_expr => |a| blk: {
            if (pat.data != .function_type_expr or !ast.writesBinder(pat)) break :blk false;
            const p = pat.data.function_type_expr;
            if (!placesCover(self, p.param_types, a.param_types, names)) break :blk false;
            const pr = p.return_type orelse break :blk a.return_type == null;
            break :blk placeCovers(self, pr, a.return_type orelse break :blk false, names);
        },
        else => false,
    };
}

fn placesCover(self: *Lowering, pats: []const *Node, alts: []const *Node, names: []const []const u8) bool {
    if (pats.len != alts.len) return false;
    for (pats, alts) |p, a| if (!placeCovers(self, p, a, names)) return false;
    return true;
}

/// The name of `names` that the place `alt` holds whole: `R` or `$R`, and
/// `!E` or `!$E`.
fn heldName(alt: *const Node, names: []const []const u8) ?[]const u8 {
    const name = switch (alt.data) {
        .type_expr => |te| te.name,
        .identifier => |id| id.name,
        .error_type_expr => |ete| if (ete.operands.len == 1) ete.operands[0] else return null,
        else => return null,
    };
    for (names) |n| if (std.mem.eql(u8, n, name)) return n;
    return null;
}

fn holdsAny(node: *const Node, names: []const []const u8) bool {
    for (names) |n| if (lower_generic.matchTypeParamStatic(node, n)) return true;
    return false;
}

/// The bare name a type place spells: `T`, or the one set of `!T`.
fn spelledName(node: *const Node) ?[]const u8 {
    return switch (node.data) {
        .type_expr => |te| if (te.is_generic or te.is_raw) null else te.name,
        .identifier => |id| if (id.is_raw) null else id.name,
        .error_type_expr => |ete| if (!ete.binder and ete.operands.len == 1) ete.operands[0] else null,
        else => null,
    };
}

/// Whether two error channels that write no binder are spelled alike.
fn sameChannelSpelling(a: *const Node, b: *const Node) bool {
    if (a.data != .error_type_expr or b.data != .error_type_expr) return false;
    const x = a.data.error_type_expr;
    const y = b.data.error_type_expr;
    if (x.empty_set != y.empty_set or x.operands.len != y.operands.len) return false;
    for (x.operands, y.operands) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

fn sameLength(self: *Lowering, a: ?*const Node, b: ?*const Node) bool {
    const la = a orelse return b == null;
    const lb = b orelse return false;
    return (evalComptimeInt(self, la) orelse return false) == (evalComptimeInt(self, lb) orelse return false);
}

/// Whether the type pattern `pat` names a binder that an alternative of a
/// bound in force introduces and `tb` leaves unbound.
fn namesUnboundAlternativeBinder(self: *Lowering, pat: *const Node, tb: std.StringHashMap(TypeId)) bool {
    const name = switch (pat.data) {
        .identifier => |id| id.name,
        .type_expr => |te| if (te.is_generic) return false else te.name,
        .slice_type_expr => |st| return namesUnboundAlternativeBinder(self, st.element_type, tb),
        .array_type_expr => |at| return namesUnboundAlternativeBinder(self, at.element_type, tb),
        .optional_type_expr => |ot| return namesUnboundAlternativeBinder(self, ot.inner_type, tb),
        .pointer_type_expr => |pt| return namesUnboundAlternativeBinder(self, pt.pointee_type, tb),
        .many_pointer_type_expr => |mp| return namesUnboundAlternativeBinder(self, mp.element_type, tb),
        .parameterized_type_expr => |pt| {
            for (pt.args) |a| if (namesUnboundAlternativeBinder(self, a, tb)) return true;
            return false;
        },
        .tuple_type_expr => |tt| {
            for (tt.field_types) |f| if (namesUnboundAlternativeBinder(self, f, tb)) return true;
            return false;
        },
        .function_type_expr => |ft| {
            for (ft.param_types) |p| if (namesUnboundAlternativeBinder(self, p, tb)) return true;
            return if (ft.return_type) |rt| namesUnboundAlternativeBinder(self, rt, tb) else false;
        },
        else => return false,
    };
    return !tb.contains(name) and unboundAlternativeName(self, name);
}

fn unboundAlternativeName(self: *Lowering, name: []const u8) bool {
    if (self.return_binder_decl) |fd| if (lower_decl.returnWritesBinder(fd, name)) return true;
    if (self.current_fn_decl) |fd| if (generics_mod.GenericResolver.introducedByAlternative(fd, name)) return true;
    return false;
}

/// The first binder in the type pattern `pat` that carries a bound.
fn boundedBinder(pat: *const Node) ?*const Node {
    return switch (pat.data) {
        .type_expr => |te| if (te.is_generic and te.protocol_constraints.len > 0) pat else null,
        .slice_type_expr => |st| boundedBinder(st.element_type),
        .array_type_expr => |at| boundedBinder(at.element_type),
        .optional_type_expr => |ot| boundedBinder(ot.inner_type),
        .pointer_type_expr => |pt| boundedBinder(pt.pointee_type),
        .many_pointer_type_expr => |mp| boundedBinder(mp.element_type),
        .parameterized_type_expr => |pt| boundedBinderOf(pt.args),
        .tuple_type_expr => |tt| boundedBinderOf(tt.field_types),
        .return_type_expr => |rt| boundedBinderOf(rt.field_types),
        .function_type_expr => |ft| boundedBinderOf(ft.param_types) orelse if (ft.return_type) |rt| boundedBinder(rt) else null,
        .closure_type_expr => |ct| boundedBinderOf(ct.param_types) orelse if (ct.return_type) |rt| boundedBinder(rt) else null,
        else => null,
    };
}

fn boundedBinderOf(nodes: []const *Node) ?*const Node {
    for (nodes) |n| if (boundedBinder(n)) |b| return b;
    return null;
}

/// The binders `pat` writes, in written order.
pub fn writtenBinders(self: *Lowering, pat: *const Node) []const []const u8 {
    var names = std.ArrayList([]const u8).empty;
    _ = ast.eachBinder(pat, NameCollector{ .alloc = self.alloc, .names = &names });
    return names.toOwnedSlice(self.alloc) catch @panic("out of memory");
}

const NameCollector = struct {
    alloc: std.mem.Allocator,
    names: *std.ArrayList([]const u8),

    pub fn binder(c: NameCollector, name: []const u8) bool {
        for (c.names.items) |n| if (std.mem.eql(u8, n, name)) return true;
        c.names.append(c.alloc, name) catch @panic("out of memory");
        return true;
    }
};

/// The bindings a structural type pattern (`case []$E:`, `case () -> $U:`)
/// selects with when `subject` has the shape it spells: the bindings in
/// force, with each of `names` bound to the type the pattern takes it from
/// `subject`. A callable pattern asks the rule of the callable bound
/// `$F/() -> $U`; any other pattern, with its names bound, must be `subject`
/// itself, so a name written twice binds one type. Null when a name takes no
/// type from `subject` or the shape differs; the bindings in force are left
/// as they were.
pub fn bindPattern(self: *Lowering, pat: *const Node, names: []const []const u8, subject: TypeId) ?std.StringHashMap(TypeId) {
    if (pat.data == .function_type_expr and self.callableSigOf(subject) == null) return null;
    const outer = self.type_bindings;
    defer self.type_bindings = outer;
    self.type_bindings = if (outer) |tb| tb.clone() catch @panic("out of memory") else std.StringHashMap(TypeId).init(self.alloc);
    const bindings = &self.type_bindings.?;
    const matched = for (names) |name| {
        const ty = self.extractTypeParam(pat, subject, name) orelse break false;
        if (ty == .unresolved) break false;
        bindings.put(name, ty) catch @panic("out of memory");
    } else if (pat.data == .function_type_expr)
        lower_bound.callableMismatch(self, pat.data.function_type_expr, subject) == null
    else
        self.module.types.sameType(self.resolveTypeWithBindings(pat), subject);
    if (matched) return bindings.*;
    bindings.deinit();
    return null;
}

/// The interface-kind membership answer: is `tid` a directly-reified interface
/// type? A Type derived from an instance carries the concrete's tag and is not
/// one; a constraint mints no type at all.
pub fn isErasedProtocolType(self: *Lowering, tid: TypeId) bool {
    if (tid.isBuiltin()) return false;
    const pi = self.getProtocolInfo(tid) orelse return false;
    return pi.isErased();
}

/// Does the STATIC type `tid` belong to category `name` (or equal the
/// specific type `name` denotes)? Mirrors `resolveTypeCategoryTags`'s
/// runtime classification arm for arm so the static fold and the runtime
/// tag switch can never disagree on what a category means.
pub fn staticTypeMatchesCategory(self: *Lowering, tid: TypeId, name: []const u8) bool {
    const tt = &self.module.types;
    if (std.mem.eql(u8, name, "int")) return tt.isIntegerType(tid);
    // `signed` / `unsigned` partition `int`; neither reaches a float.
    if (std.mem.eql(u8, name, "signed") or std.mem.eql(u8, name, "unsigned")) {
        if (!staticTypeMatchesCategory(self, tid, "int")) return false;
        return tt.isUnsignedInt(tid) == std.mem.eql(u8, name, "unsigned");
    }
    if (std.mem.eql(u8, name, "float")) return tid == .f32 or tid == .f64;
    if (std.mem.eql(u8, name, "bool")) return tid == .bool;
    if (std.mem.eql(u8, name, "string")) return tid == .string;
    if (std.mem.eql(u8, name, "void")) return tid == .void;
    if (std.mem.eql(u8, name, "type") or std.mem.eql(u8, name, "Type")) return tid == .type_value;
    if (std.mem.eql(u8, name, "slice")) return tt.sliceInfoOf(tid) != null;
    // A builtin name (`case i64:`, `case f32:`) names that builtin.
    if (type_bridge.resolveTypePrimitive(name)) |prim| return tid == prim;
    if (tid.isBuiltin()) return false;
    const info = tt.get(tid);
    // `interface` and `struct` are disjoint: an interface handle is backed by a
    // struct in the type table, and only the interface word names it.
    if (std.mem.eql(u8, name, "interface")) return isErasedProtocolType(self, tid);
    if (std.mem.eql(u8, name, "struct")) return info == .@"struct" and !info.@"struct".is_protocol;
    if (std.mem.eql(u8, name, "enum")) return info == .@"enum";
    if (std.mem.eql(u8, name, "union")) return info == .@"union";
    if (std.mem.eql(u8, name, "array")) return info == .array;
    if (std.mem.eql(u8, name, "pointer")) return info == .pointer or info == .many_pointer;
    if (std.mem.eql(u8, name, "vector")) return info == .vector;
    if (std.mem.eql(u8, name, "optional")) return info == .optional;
    if (std.mem.eql(u8, name, "error")) return info == .@"error";
    if (std.mem.eql(u8, name, "closure")) return info == .closure;
    // A specific type name: generic bindings, then aliases, then the table.
    if (self.type_bindings) |tb| {
        if (tb.get(name)) |bound| return self.module.types.sameType(bound, tid);
    }
    if (self.program_index.lookup(.type_alias, name)) |alias_ty| return self.module.types.sameType(alias_ty, tid);
    const name_id = self.module.types.internString(name);
    if (self.module.types.findByName(name_id)) |t| return self.module.types.sameType(t, tid);
    return false;
}

/// The variant a `case` arm names against `enum_name`, the enum a `@host` field
/// is a variant of: `.leaf`, or `target.Enum.leaf` spelling that enum. The
/// prefix is judged on the spelling, since the enum's declaration need not be
/// reachable from the arm; it is judged at all because `unknown` is a variant
/// of both target enums. Null for an arm spelled any other way.
fn targetArmVariant(pattern: *const Node, enum_name: []const u8) ?[]const u8 {
    return switch (pattern.data) {
        .enum_literal => |el| el.name,
        .field_access => |fa| if (isTargetEnumPath(fa.object, enum_name)) fa.field else null,
        else => null,
    };
}

fn isTargetEnumPath(node: *const Node, enum_name: []const u8) bool {
    if (node.data != .field_access) return false;
    const fa = node.data.field_access;
    if (fa.object.data != .identifier) return false;
    return std.mem.eql(u8, fa.object.data.identifier.name, "target") and std.mem.eql(u8, fa.field, enum_name);
}

/// The variant of the enum `ty` an arm or `==` operand names: `.leaf`, or a
/// leaf qualified by a prefix denoting `ty`. A `@host` enum also takes the
/// `targetArmVariant` spelling. Null for any other spelling, or a leaf naming
/// no variant.
fn enumVariantOf(self: *Lowering, node: *const Node, ty: TypeId) ?u32 {
    const leaf = switch (node.data) {
        .enum_literal => |el| el.name,
        .field_access => |fa| if (lower_error.armPrefixType(self, fa.object) == ty or
            (isHostEnum(self, ty) and isTargetEnumPath(fa.object, self.module.types.typeName(ty)))) fa.field else return null,
        else => return null,
    };
    return self.findVariantIndex(self.module.types.get(ty).@"enum".variants, leaf);
}

fn isHostEnum(self: *Lowering, ty: TypeId) bool {
    const host = self.comptime_constants.get("@host") orelse return false;
    for (host.struct_val) |field| {
        if (field.value == .enum_tag and field.value.enum_tag.ty == ty) return true;
    }
    return false;
}

/// Report every arm of an `inline match` on a `@host` field that
/// `targetArmVariant` cannot read, whichever arm the target selects.
fn refuseTargetArms(self: *Lowering, me: *const ast.MatchExpr, enum_name: []const u8) void {
    const d = self.diagnostics orelse return;
    for (me.arms) |arm| {
        const pattern = arm.pattern orelse continue;
        if (targetArmVariant(pattern, enum_name) != null) continue;
        d.addFmt(.err, pattern.span, "this arm names no variant of 'target.{s}'", .{enum_name});
    }
}

/// The arm body an `inline match` over a foldable subject selects; null when
/// the subject does not fold or no arm matches.
pub fn evalComptimeMatch(self: *Lowering, me: *const ast.MatchExpr) ?*const Node {
    const sel = selectComptimeArm(self, me, evalComptimeValue(self, me.subject).get() orelse return null) orelse return null;
    return if (sel == .body) sel.body else null;
}

/// The arm an `inline match` over the subject value `cv` selects; null when no
/// arm pattern can test a value of `cv`'s kind.
pub fn selectComptimeArm(self: *Lowering, me: *const ast.MatchExpr, cv: Lowering.ComptimeValue) ?InlineMatchSel {
    switch (cv) {
        .enum_tag => |et| {
            var selected: ?*const Node = null;
            for (me.arms) |arm| {
                const pattern = arm.pattern orelse continue;
                const tag = enumVariantOf(self, pattern, et.ty) orelse {
                    if (self.diagnostics) |d| d.addFmt(.err, pattern.span, "this arm names no variant of '{s}{s}'", .{ if (isHostEnum(self, et.ty)) "target." else "", self.formatTypeName(et.ty) });
                    continue;
                };
                if (selected == null and tag == et.tag) selected = arm.body;
            }
            if (selected) |body| return .{ .body = body };
        },
        .int_val => |iv| for (me.arms) |arm| {
            const pattern = arm.pattern orelse continue;
            const rhs_val: i64 = switch (pattern.data) {
                .int_literal => |il| il.value,
                .char_literal => |cl| cl.value,
                else => continue,
            };
            if (iv == rhs_val) return .{ .body = arm.body };
        },
        .bool_val => |bv| for (me.arms) |arm| {
            const pattern = arm.pattern orelse continue;
            if (pattern.data == .bool_literal and pattern.data.bool_literal.value == bv) return .{ .body = arm.body };
        },
        .target_variant => |tv| {
            refuseTargetArms(self, me, tv.enum_name);
            for (me.arms) |arm| {
                const pattern = arm.pattern orelse continue;
                const name = targetArmVariant(pattern, tv.enum_name) orelse continue;
                if (std.mem.eql(u8, tv.variant, name)) return .{ .body = arm.body };
            }
        },
        .struct_val => return null,
    }
    for (me.arms) |arm| {
        if (arm.pattern == null) return .{ .body = arm.body };
    }
    return .none_matched;
}

/// Evaluate an `inline for` range bound to a comptime integer. Delegates to
/// the shared `program_index.evalConstIntExpr` — the SAME integer folder the
/// array dimension / `@Vector` lane / value-param count paths build on — so a
/// literal, a comptime constant (cursor), a module/generic const
/// (`inline for 0..M`), a `<pack>.len` leaf, a DIRECT integral float
/// (`0..-2.0` → -2), and any constant-foldable expression over those
/// (`inline for 0..(M + 1)`) all resolve identically. A range bound is an
/// ENDPOINT, not a count (specs.md §2), so it deliberately does NOT take the
/// `foldCount` float-const-leaf fallback the count sites add: it accepts a
/// direct integral float but leaves a float-const-leaf expression to the int
/// folder (negatives are valid here, unlike a count).
pub fn evalComptimeInt(self: *Lowering, node: *const Node) ?i64 {
    return std.math.cast(i64, program_index_mod.evalConstIntExpr(node, self) orelse return null);
}

/// Lower a `@run expr` that appears as a top-level constant binding:
///   NAME :: @run expr;
/// Creates a comptime function wrapping the expression (for later
/// interpretation), plus a global constant to hold the result. While a fold
/// awaits, no constant is made: its wrapper could call bodies the fold returns
/// to their stubs, and the fold's next attempt reads the constant again.
pub fn lowerComptimeGlobal(self: *Lowering, declaration: @import("../../imports.zig").DeclId, cd: *const ast.ConstDecl) void {
    const name = cd.name;
    const expr = cd.value.data.comptime_expr.expr;
    const type_ann = cd.type_annotation;
    if (self.program_index.get(.global, declaration) != null) return;
    if (self.expansion.awaiting()) return;
    // A cyclic reference reaches the constant while its initializer lowers and
    // reads no global.
    const lowering = self.lowering_comptime_globals.getOrPut(declaration) catch @panic("out of memory");
    if (lowering.found_existing) return;
    defer _ = self.lowering_comptime_globals.remove(declaration);
    const declared: ?TypeId = if (type_ann) |n| self.resolveTypeWithBindings(n) else null;
    const func_id = createRunInitializer(self, name, expr, declared);
    if (self.expansion.awaiting()) return;
    const global_ty = runGlobalType(self, self.module.getFunction(func_id).ret);

    // Add a global constant whose initializer will be filled by the interpreter.
    const name_id = self.module.types.internString(name);
    const gid = self.module.addGlobal(.{
        .name = name_id,
        .ty = global_ty,
        .init_val = null, // will be filled by interpreter at emit time
        .is_const = true,
        .comptime_func = func_id,
    });
    self.module.getFunctionMut(func_id).initializes = gid;
    lower_decl.placeConstGlobal(self, gid, cd);

    // Register for runtime lookup: identifier resolution emits global_get
    self.putGlobal(declaration, name, .{ .id = gid, .ty = global_ty });
    self.constantRegistered(declaration, gid, func_id);
}

/// The wrapper a global's `@run expr` initializer runs. It returns `declared`,
/// else `expr`'s own type. A failable `@run` (bare, no `catch`) keeps its error
/// channel on the return so emit can halt on an escaping error; a handled
/// `@run … catch …` arrives already non-failable.
pub fn createRunInitializer(self: *Lowering, name: []const u8, expr: *const Node, declared: ?TypeId) FuncId {
    const expr_ty = self.inferExprType(expr);
    const channel = self.errorChannelOf(expr_ty);
    const func_ret: TypeId = if (declared) |ty|
        (if (channel) |ch| self.module.types.internFailable(ty, ch) else ty)
    else
        expr_ty;
    // The result crosses into the runtime image, which is what makes this an
    // escape site (specs.md §6.9).
    return self.createComptimeFunction(name, .ordinary, expr, func_ret);
}

/// The type a global holds when its `@run` wrapper returns `ret`: the success
/// value of a failable `ret`, `void` for a bare error set.
pub fn runGlobalType(self: *Lowering, ret: TypeId) TypeId {
    const ch = self.errorChannelOf(ret) orelse return ret;
    return if (ret == ch) .void else self.failableSuccessType(ret);
}

/// The wrapper of a global whose initializer holds a part no constant holds:
/// it builds the value in the global's own storage, where a `default` an
/// `impl Default` provides runs on the slot it initializes, and returns it.
pub fn createGlobalBuilder(self: *Lowering, name: []const u8, expr: *const Node, global: inst_mod.GlobalId, ty: TypeId) FuncId {
    const func_id = buildComptimeWrapper(self, name, .ordinary, &.{}, expr, ty, global);
    self.module.getFunctionMut(func_id).builds_in_place = true;
    return func_id;
}

/// Lower a standalone `@run expr;` at the top level (side-effect only).
/// Creates a comptime function that the interpreter should execute.
pub fn lowerComptimeSideEffect(self: *Lowering, expr: *const Node) void {
    // A failable side-effect `@run f();` returns the failable tuple so the
    // emit-time runner can detect an escaping error and halt;
    // non-failable side effects stay `void`.
    const expr_ty = self.inferExprType(expr);
    const ret: TypeId = if (self.errorChannelOf(expr_ty) != null) expr_ty else .void;
    _ = self.createComptimeFunction("__run", .ordinary, expr, ret);
}

/// Lower a `@run expr` that appears inline within an expression.
/// Creates a comptime function and emits a `call` to it, so the
/// interpreter can evaluate it and replace with the constant result.
pub fn lowerInlineComptime(self: *Lowering, expr: *const Node) Ref {
    const own_ty = self.inferExprType(expr);
    const ret_ty: TypeId = if (program_index_mod.untypedConst(expr, self) != null) self.target_type orelse own_ty else own_ty;
    const func_id = self.createComptimeFunction("__ct", .ordinary, expr, ret_ty);
    // Carry the binding const's name (when this `@run` initializes one) onto the
    // wrapper so a comptime-init failure names the user const, not `__ct_N`.
    if (self.comptime_const_name) |cname| {
        self.module.getFunctionMut(func_id).comptime_display_name = self.module.types.internString(cname);
    }
    // Emit a call to the comptime function. At interpretation time,
    // this will be evaluated and the result inlined as a constant.
    const func = &self.module.functions.items[@intFromEnum(func_id)];
    const final_args: []const Ref = if (func.has_implicit_ctx)
        self.alloc.dupe(Ref, &.{self.current_ctx_ref}) catch &.{}
    else
        &.{};
    const result = self.builder.call(func_id, final_args, func.ret);
    // A failable wrapper's escaping error halts the build where the call folds,
    // so the `@run` is its success value.
    const channel = self.errorChannelOf(func.ret) orelse return result;
    if (channel == func.ret) return self.builder.constInt(0, .void);
    return self.extractSuccessValue(result, func.ret, self.failableSuccessType(func.ret));
}

/// Lower a `@insert expr` statement. Evaluates `expr` at compile time to get
/// a string, parses it as sx code, and lowers each statement inline.
pub fn lowerInsertExpr(self: *Lowering, expr: *const Node) void {
    _ = self.lowerInsertExprValue(expr);
}

/// Like lowerInsertExpr but returns the value of the last parsed expression.
pub fn lowerInsertExprValue(self: *Lowering, expr: *const Node) Ref {
    // Step 1: Substitute comptime param nodes (e.g., replace $fmt with its literal)
    const substituted = if (self.comptime_param_nodes) |cpn|
        self.substituteComptimeNodes(expr, cpn) catch return self.typelessRecovery()
    else
        expr;

    // Step 2: Evaluate the expression to get a string. Null is a park or a
    // diagnosed failure — do not splice.
    const code_str = self.evalComptimeString(substituted) orelse return self.builder.constInt(0, .void);

    // Step 3: Parse the string as sx code and lower each statement.
    // The last expression's value is captured as the return value.
    var p = parser_mod.Parser.init(self.alloc, code_str) catch {
        if (self.diagnostics) |d|
            d.addFmt(.err, expr.span, "`@insert` could not parse the produced string", .{});
        return self.builder.constInt(0, .void);
    };
    var last_val: Ref = self.builder.constInt(0, .void);
    while (!p.atEof()) {
        const stmt = p.parseStmt() catch {
            if (self.diagnostics) |d| {
                const msg = p.err_msg orelse "invalid sx";
                d.addFmt(.err, expr.span, "`@insert` produced invalid sx: {s}", .{msg});
            }
            return last_val;
        };
        if (p.atEof()) {
            // Last statement — try to capture as expression value
            // tryLowerAsExpr internally calls lowerStmt for statement nodes,
            // so the else branch must not call lowerStmt again.
            if (self.tryLowerAsExpr(stmt)) |val| {
                last_val = val;
            }
        } else {
            self.lowerStmt(stmt);
        }
    }
    return last_val;
}

/// Register an empty forward nominal type named by each `meta.declare("Name")`
/// call reachable from `expr` (and, if `expr` calls a function, that function's
/// body). Runs before the comptime expression lowers so a `*Name` self-reference
/// resolves to this forward slot. Idempotent (skips an already-registered name).
fn preregisterForwardTypes(self: *Lowering, expr: *const Node) void {
    const alias_environment = self.environmentForSource(self.current_source_file);
    scanDeclareNames(self, expr, alias_environment, 0);
    if (expr.data != .call) return;
    const fd = self.calleeFunction(expr.data.call.callee) orelse return;
    const context = self.lexicalContext();
    defer self.restoreLexicalContext(context);
    self.setFunctionContext(fd);
    scanDeclareNames(self, fd.body, alias_environment, 0);
}

fn scanDeclareNames(self: *Lowering, node: *const Node, alias_environment: ?@import("../../imports.zig").EnvironmentId, depth: u32) void {
    if (depth > 64) return;
    switch (node.data) {
        .call => |c| {
            if (c.args.len == 1 and c.args[0].data == .string_literal and
                callsMetaDeclare(self, c.callee))
            {
                const nm = c.args[0].data.string_literal.raw;
                const nid = self.module.types.internString(nm);
                const tid = self.module.types.findByName(nid) orelse self.module.types.internNominal(.{
                    .@"enum" = .{
                        .name = nid,
                        .variants = &.{},
                        .defined = false, // forward placeholder — never-completed `declare` stays rejected
                    },
                }, 0);
                // Bind the name as a type alias too: a `Name :: <ctor>()` decl
                // makes `Name` a const_decl author, so a `*Name` self-reference
                // resolves through the forward-ALIAS path — which checks
                // `type_aliases_by_source`, not `findByName`. Without this the
                // alias path returns a pending empty-struct stub instead.
                self.putTypeAlias(self.program_index.synthetic(nm, alias_environment), nm, tid);
            }
            for (c.args) |a| scanDeclareNames(self, a, alias_environment, depth + 1);
        },
        .block => |b| for (b.stmts) |s| scanDeclareNames(self, s, alias_environment, depth + 1),
        .return_expr => |r| if (r.value) |v| scanDeclareNames(self, v, alias_environment, depth + 1),
        .var_decl => |v| if (v.value) |val| scanDeclareNames(self, val, alias_environment, depth + 1),
        .const_decl => |cd| scanDeclareNames(self, cd.value, alias_environment, depth + 1),
        .struct_literal => |sl| for (sl.field_inits) |fi| scanDeclareNames(self, fi.value, alias_environment, depth + 1),
        .self_block => |sb| {
            scanDeclareNames(self, sb.operand, alias_environment, depth + 1);
            scanDeclareNames(self, sb.block, alias_environment, depth + 1);
        },
        .array_literal => |al| for (al.elements) |e| scanDeclareNames(self, e, alias_environment, depth + 1),
        else => {},
    }
}

fn callsMetaDeclare(self: *Lowering, callee: *const Node) bool {
    const id = self.calleeDeclaration(callee) orelse return false;
    return self.isMetaMember(id, "declare");
}

/// Evaluate a `Type`-returning expression at compile time → its `TypeId`.
/// `expr` (a call to any bodied `-> Type` fn) is wrapped in a throwaway comptime
/// fn and run through the interpreter with the type-mint table enabled, so the
/// `meta.declare`/`meta.define` calls reached inside it mutate the real type
/// table. The result value is a `.type_tag`. A type minted via `meta.define` is
/// already named (the name travels in its `TypeInfo`); a caller needing a
/// different identity name (the type-fn mangled-name path) renames afterwards
/// via `renameNominalType`. Returns null (caller poisons) if evaluation didn't
/// yield a Type.
pub fn evalComptimeType(self: *Lowering, expr: *const Node) ?TypeId {
    // Pre-register every `meta.declare("Name")` forward type BEFORE lowering, so
    // a self-referential `*Name` payload resolves (the name is a known forward
    // type when the body lowers). Done up-front rather than at declare's
    // lowering because a `*Name` can lower before its `meta.declare` within the
    // same body. `meta.declare` returns this same slot; `meta.define` completes
    // it.
    preregisterForwardTypes(self, expr);
    // The wrapper returns a `Type` value → `.type_value` (the dedicated 8-byte
    // handle). The VM converts `func.ret` — `.type_value` → `.type_tag`; an
    // `.any` return would box the result and bail.
    const func_id = self.createComptimeFunction("__ctype", .expansion, expr, .type_value);
    return self.runComptimeTypeFunc(func_id, expr.span);
}

/// Comptime-evaluate a type-fn BODY that has local statements before its
/// `return` (the plain `evalComptimeType` only sees the return expression, so a
/// local declared before it is unresolved). Lowers the pre-return statements as
/// a prelude, then the return expression. Only used for bodies that actually
/// have a prelude — the no-prelude case stays on `evalComptimeType`.
pub fn evalComptimeTypeBody(self: *Lowering, body: *const Node, ret_expr: *const Node) ?TypeId {
    // Scan the WHOLE body for `meta.declare("Name")` (a local
    // `h := meta.declare(…)` is in the prelude, not the return) so forward types
    // register before lowering.
    preregisterForwardTypes(self, body);
    const prelude = preludeBeforeReturn(body);
    // Return type `.type_value` (a `Type` value) — see `evalComptimeType`.
    const func_id = self.createComptimeFunctionWithPrelude("__ctype", .expansion, prelude, ret_expr, .type_value);
    return self.runComptimeTypeFunc(func_id, ret_expr.span);
}

/// The statements of a block body that PRECEDE its first `return` — the locals a
/// type-fn binds before minting. Empty for a non-block (arrow) body.
fn preludeBeforeReturn(body: *const Node) []const *const Node {
    if (body.data != .block) return &.{};
    const stmts = body.data.block.stmts;
    for (stmts, 0..) |stmt, i| {
        if (stmt.data == .return_expr) return stmts[0..i];
    }
    return &.{};
}

/// Run a comptime type-construction function and post-process its result: render
/// any interp bail as a build-gating diagnostic and reject a
/// `meta.declare()` never completed by `meta.define()` (a zero-field nominal
/// slot that would otherwise panic at codegen). `span` locates both diagnostics.
pub fn runComptimeTypeFunc(self: *Lowering, func_id: FuncId, span: ast.Span) ?TypeId {
    // The scan-time context comes from the EARLY-emitted
    // `kDefaultContext` (see `evalComptimeType` — assembly + emission
    // run before the body lowers, and the emission's erasure folds force the
    // protocol thunks). No separate thunk-forcing here.

    // If lowering this type-fn's BODY already emitted an error (e.g. a rejected
    // coercion like `[*]T → []T`), the function holds malformed IR —
    // a slice value that is really a bare 8-byte pointer, etc. Running the VM on it
    // would dereference garbage (a comptime Addr is a real host pointer, so a bad
    // data pointer FAULTS, defeating the VM's bail-not-crash guards which only catch
    // malformed Refs, not malformed comptime DATA). The user's real diagnostic is
    // already on the list; skip the eval and let `hasErrors()` abort the build.
    if (self.diagnostics) |d| if (d.hasErrors()) return null;

    // The comptime VM is the SOLE evaluator. A
    // type-fn runs on the VM; a bail is ALWAYS a build-gating diagnostic, never a
    // fallback. The VM is hardened against malformed lowering-time IR (it BAILS,
    // never panics; see `comptime_vm.refTy`/`badRef`), and bails BEFORE any table
    // mutation, so a failed mint never leaves a partial type.
    const evaluation = evaluate(self, func_id);
    if (evaluation.state == .parked) {
        self.expansion.parkEvaluation(evaluation, "this compile-time type construction", lower_open_set.describeFact(self, evaluation.state.parked), span, self.current_source_file);
        return null;
    }
    defer evaluation.destroy();
    const vm_result = evaluation.completed();
    if (vm_result) |v| {
        const tid_vm = v.asTypeId() orelse return null;
        return checkComptimeTypeResult(self, tid_vm, span);
    }

    // VM bailed: render a build-gating diagnostic naming the reason — NOT poison
    // to `.unresolved` silently and let that crash at LLVM emission ("unresolved
    // type reached LLVM emission") or hide behind a downstream cascade.
    // The VM's bail reason carries the precise cause (e.g. "comptime
    // define(): duplicate variant name 'x'"), so a comptime type-construction
    // failure (1179/1180) produces its proper user diagnostic.
    if (self.diagnostics) |d| {
        d.addFmt(.err, span, "comptime type construction failed: {s}", .{comptime_vm.last_bail_reason orelse "<unknown>"});
    }
    return null;
}

/// Post-check a comptime type-construction result. A `meta.declare("X")` never
/// completed by a `meta.define(handle, …)` leaves
/// a forward enum PLACEHOLDER (`defined == false`); sizing /
/// constructing / emitting it panics at codegen (`verifySizes`: llvm_size !=
/// ir_size). Reject it loudly here. An *explicitly* defined empty type (an empty
/// struct / tuple / enum — `defined == true`, possibly 0 fields)
/// is a legitimate result and passes through. Returns the type, or null after
/// gating the build.
fn checkComptimeTypeResult(self: *Lowering, tid: TypeId, span: ast.Span) ?TypeId {
    if (!tid.isBuiltin()) {
        const info = self.module.types.get(tid);
        if (info == .@"enum" and !info.@"enum".defined) {
            if (self.diagnostics) |d|
                d.addFmt(.err, span, "type '{s}' is declared but never defined — complete it with meta.define(handle, info)", .{self.module.types.getString(info.@"enum".name)});
            return null;
        }
    }
    return tid;
}

/// Rename a nominal type to a new name, re-keying `intern_map` so
/// `findByName(name)` resolves it. Used by the type-fn instantiation path to
/// give a comptime-minted type its mangled instantiation name (identity /
/// Contract 1). A no-op for a non-nominal / already-named-as-requested type.
pub fn renameNominalType(self: *Lowering, tid: TypeId, name: []const u8) void {
    const tbl = &self.module.types;
    const new_name_id = tbl.internString(name);
    var info = tbl.get(tid);
    switch (info) {
        .@"enum" => |*e| {
            if (e.name == new_name_id) return;
            e.name = new_name_id;
        },
        else => return,
    }
    tbl.replaceKeyedInfo(tid, info);
}

/// Does this array literal spell a comptime `[N]Type` list? A single element
/// naming a declared type settles it — the remaining elements are then held to
/// the same kind, so a stray value diagnoses as the element-kind error it is
/// instead of falling into numeric element-type inference.
pub fn arrayLiteralIsTypeList(self: *Lowering, al: *const ast.ArrayLiteral) bool {
    for (al.elements) |element| {
        switch (element.data) {
            .identifier => |id| if (self.isKnownTypeName(id.name)) return true,
            .type_expr => |te| if (self.isKnownTypeName(te.name)) return true,
            .parameterized_type_expr,
            .pointer_type_expr,
            .slice_type_expr,
            .array_type_expr,
            .optional_type_expr,
            .many_pointer_type_expr,
            => return true,
            else => {},
        }
    }
    return false;
}

/// Resolve one type-list element to canonical type identity. A value element,
/// or one naming a protocol rather than a concrete type, is the element-kind
/// error.
fn resolveTypeListElement(self: *Lowering, element: *const Node) ?TypeId {
    switch (element.data) {
        .int_literal,
        .float_literal,
        .string_literal,
        .bool_literal,
        .char_literal,
        .null_literal,
        .enum_literal,
        .struct_literal,
        .array_literal,
        .tuple_literal,
        => {
            if (self.diagnostics) |d|
                d.addFmt(.err, element.span, "a type list holds types — this element is a value", .{});
            return null;
        },
        else => {},
    }
    const ty = self.resolveTypeWithBindings(element);
    if (ty == .unresolved) {
        if (self.diagnostics) |d|
            d.addFmt(.err, element.span, "type-list element does not name a type", .{});
        return null;
    }
    if (!ty.isBuiltin()) {
        const info = self.module.types.get(ty);
        if (info == .@"struct" and info.@"struct".is_protocol) {
            if (self.diagnostics) |d|
                d.addFmt(.err, element.span, "a type list holds concrete types — '{s}' is a constraint or interface", .{self.formatTypeName(ty)});
            return null;
        }
    }
    return ty;
}

/// Evaluate a comptime `[N]Type` iterable: an array literal written in place,
/// or a constant (or alias chain) bound to one. Null when the node is not a
/// type list; element-kind failures diagnose and also answer null.
pub fn evalComptimeTypeList(self: *Lowering, node: *const Node) ?[]const TypeId {
    switch (node.data) {
        .array_literal => |al| {
            if (!arrayLiteralIsTypeList(self, &al)) return null;
            return resolveTypeListElements(self, al.elements);
        },
        .identifier => |id| return lookupTypeList(self, id.name, 0),
        else => return null,
    }
}

fn lookupTypeList(self: *Lowering, name: []const u8, depth: u8) ?[]const TypeId {
    if (depth > 8) return null;
    if (self.comptime_type_lists.get(name)) |list| return list;
    const target = self.comptime_type_list_aliases.get(name) orelse return null;
    return lookupTypeList(self, target, depth + 1);
}

fn resolveTypeListElements(self: *Lowering, elements: []const *Node) ?[]const TypeId {
    const tys = self.alloc.alloc(TypeId, elements.len) catch return null;
    for (elements, 0..) |element, i| {
        tys[i] = resolveTypeListElement(self, element) orelse return null;
    }
    return tys;
}

/// Register `NAME :: .[A, B];` as a comptime type list. Returns true when the
/// constant is one — the caller then skips the runtime-global path, since a
/// list of types has no runtime bytes.
pub fn registerComptimeTypeList(self: *Lowering, cd: *const ast.ConstDecl) bool {
    if (cd.value.data != .array_literal) return false;
    const al = &cd.value.data.array_literal;
    if (!arrayLiteralIsTypeList(self, al) and !annotationIsTypeArray(self, cd.type_annotation)) return false;
    // A list whose elements failed the kind check still registers — as empty,
    // so its `inline for` sites read a type list (no cascade) and unroll
    // nothing while the element diagnostic stands.
    const tys = resolveTypeListElements(self, al.elements) orelse &[_]TypeId{};
    self.comptime_type_lists.put(cd.name, tys) catch {};
    return true;
}

/// Record `M :: L;` as a type-list alias. Names only — the target may not be
/// registered yet, and the chain resolves at the `inline for` site.
pub fn registerComptimeTypeListAlias(self: *Lowering, cd: *const ast.ConstDecl) void {
    if (cd.value.data != .identifier) return;
    self.comptime_type_list_aliases.put(cd.name, cd.value.data.identifier.name) catch {};
}

fn annotationIsTypeArray(self: *Lowering, annotation: ?*Node) bool {
    const node = annotation orelse return false;
    if (node.data != .array_type_expr) return false;
    const ty = self.resolveTypeWithBindings(node.data.array_type_expr.element_type);
    return ty == .type_value;
}

/// Evaluate an expression at compile time, returning its string value.
/// Returns null if evaluation fails.
pub fn evalComptimeString(self: *Lowering, expr: *const Node) ?[:0]const u8 {
    // Case 1: String literal — return it directly (no need for interpreter)
    if (expr.data == .string_literal) {
        const str = self.stringLiteralBytes(expr.data.string_literal);
        return self.alloc.dupeZ(u8, str) catch null;
    }

    // A non-string expression never reaches the VM: wrapping it as
    // `-> string` would hand `regToValue` a fat-pointer load of an integer.
    const expr_ty = self.inferExprType(expr);
    if (expr_ty != .string and expr_ty != .string_z) {
        if (self.diagnostics) |d| {
            if (!d.hasErrors())
                d.addFmt(.err, expr.span, "`@insert` requires a string", .{});
        }
        return null;
    }

    // Case 2: evaluate on the comptime VM (the SOLE evaluator), reusing
    // the parent module. The parent's `scanDecls` pass has already registered
    // every type / protocol / impl / thunk the comptime call may need
    // (Allocator, SystemAllocator, Context, the per-impl thunks); a fresh empty
    // module would miss those and break `context.allocator.X`.
    //
    // Lowering-time IR can be malformed (e.g. a `ret Ref.none` left by an
    // unresolved name — see `0737`); the VM is hardened to BAIL (never panic) on
    // it, so `tryEval` yields null and we return null. The real user diagnostic
    // (the visibility error, …) was already emitted while lowering the inserted
    // expression. `regToValue` dupes the result string into `self.alloc`, so it
    // outlives the VM's arena.
    const ct_func_id = self.createComptimeFunction("__insert", .expansion, expr, .string);
    const evaluation = evaluate(self, ct_func_id);
    if (evaluation.state == .parked) {
        self.expansion.parkEvaluation(evaluation, "this `@insert`", lower_open_set.describeFact(self, evaluation.state.parked), expr.span, self.current_source_file);
        return null;
    }
    defer evaluation.destroy();
    const result = evaluation.completed() orelse {
        // A park already recorded the wait. A bail with no earlier diagnostic
        // is a silent hole unless we report it here.
        if (self.diagnostics) |d| {
            if (!d.hasErrors()) {
                d.addFmt(.err, expr.span, "cannot evaluate this `@insert`; it must produce a string at compile time: {s}", .{comptime_vm.last_bail_reason orelse "<unknown>"});
            }
        }
        return null;
    };
    const str = switch (result) {
        .string => |s| s,
        else => {
            if (self.diagnostics) |d|
                d.addFmt(.err, expr.span, "`@insert` requires a string", .{});
            return null;
        },
    };
    return self.alloc.dupeZ(u8, str) catch null;
}

/// Lower the direct callee of a comptime expression into the ct module.
/// Transitive dependencies are resolved lazily via the shared fn_ast_map.
pub fn lowerComptimeDeps(self: *Lowering, ct: *Lowering, expr: *const Node) void {
    if (expr.data != .call) return;
    if (expr.data.call.callee.data != .identifier) return;
    const name = expr.data.call.callee.data.identifier.name;
    if (resolveBuiltin(name) != null) return;
    if (self.program_index.lookup(.function, name)) |fd| {
        if (ct.resolveFuncByName(name) == null) {
            ct.lowerFunction(fd, name, false);
        }
    }
}

/// Substitute comptime parameter identifiers with their actual AST nodes.
/// A parameter with no value at compile time is refused at its argument.
pub fn substituteComptimeNodes(self: *Lowering, node: *const Node, cpn: std.StringHashMap(ComptimeArgument)) error{ NoValue, OutOfMemory }!*const Node {
    // Direct identifier match
    if (node.data == .identifier) {
        if (cpn.get(node.data.identifier.name)) |bound| return switch (bound) {
            .node => |replacement| replacement,
            .runtime => |at| noCompileTimeValue(self, at, node.data.identifier.name),
        };
    }

    // Recurse into call arguments
    if (node.data == .call) {
        var changed = false;
        const new_args = try self.alloc.alloc(*Node, node.data.call.args.len);
        for (node.data.call.args, 0..) |arg, i| {
            const substituted = try self.substituteComptimeNodes(arg, cpn);
            new_args[i] = @constCast(substituted);
            if (substituted != arg) changed = true;
        }
        if (changed) {
            const new_node = try self.alloc.create(Node);
            new_node.* = .{
                .span = node.span,
                .data = .{ .call = .{
                    .callee = node.data.call.callee,
                    .args = new_args,
                } },
            };
            return new_node;
        }
    }

    return node;
}

/// Lower a call to a function with comptime params by inlining its body.
/// Comptime params are substituted, `@insert` expressions are evaluated.
/// `order` is the written order of a named call's argument positions.
pub fn lowerComptimeCall(self: *Lowering, fd: *const ast.FnDecl, call_node: *const ast.Call, order: ?[]const usize) Ref {
    return lowerComptimeCallWithReceiver(self, fd, call_node, order, false);
}

pub fn lowerLocalTemplateCall(self: *Lowering, fd: *const ast.FnDecl, c: *const ast.Call, order: ?[]const usize, env: *lower_template.Local) Ref {
    var own = self.genericResolver().buildTypeBindings(fd, c.args);
    defer own.deinit();
    env.bind(&own);
    const bindings = BodyBindings{ .types = .{ .own = own }, .values = env.instance.values, .local = env };
    return lowerComptimeCallArgsMode(self, fd, c.args, order, .{ .declaring = &env.scope }, false, bindings, c.callee.span);
}

pub fn lowerComptimeUfcsCall(self: *Lowering, fd: *const ast.FnDecl, call_node: *const ast.Call, order: ?[]const usize) Ref {
    return lowerComptimeCallWithReceiver(self, fd, call_node, order, true);
}

fn lowerComptimeCallWithReceiver(
    self: *Lowering,
    fd: *const ast.FnDecl,
    call_node: *const ast.Call,
    order: ?[]const usize,
    first_arg_is_receiver: bool,
) Ref {
    if (fd.llvm_intrinsic != null) return lower_cpu.lowerLlvmIntrinsicCall(self, fd, call_node, order);
    var own = self.genericResolver().buildTypeBindings(fd, call_node.args);
    defer own.deinit();
    if (!self.body_local_fns.contains(fd))
        return lowerComptimeCallArgsMode(self, fd, call_node.args, order, .module, first_arg_is_receiver, .{ .types = .{ .own = own }, .values = null }, call_node.callee.span);
    const site = declarationSite(self, fd);
    const declared_at: lower.DeclSubstitution.Instance = if (site) |at| self.local_fn_bindings.get(at.mangled).? else .{ .types = null, .values = null };
    var declared = if (declared_at.types) |in_force| in_force.clone() catch @panic("out of memory") else std.StringHashMap(TypeId).init(self.alloc);
    defer declared.deinit();
    var it = own.iterator();
    while (it.next()) |binding| declared.put(binding.key_ptr.*, binding.value_ptr.*) catch @panic("out of memory");
    const bindings: BodyBindings = .{ .types = .{ .own = declared }, .values = declared_at.values };
    return lowerComptimeCallArgsMode(self, fd, call_node.args, order, .{ .declaring = if (site) |at| at.scope else null }, first_arg_is_receiver, bindings, call_node.callee.span);
}

const DeclarationSite = struct { scope: *Scope, mangled: []const u8 };

/// The scope on the current chain that declares the body-local function `fd`.
pub fn declaringScope(self: *Lowering, fd: *const ast.FnDecl) ?*Scope {
    const site = declarationSite(self, fd) orelse return null;
    return site.scope;
}

/// The scope on the current chain that declares the body-local function `fd`,
/// and the name it declares it under.
fn declarationSite(self: *Lowering, fd: *const ast.FnDecl) ?DeclarationSite {
    var at = self.scope;
    while (at) |scope| : (at = scope.parent) {
        const mangled = scope.fn_names.get(fd.name) orelse continue;
        if (self.program_index.lookup(.function, mangled) == fd) return .{ .scope = scope, .mangled = mangled };
    }
    return null;
}

/// Inline a selected comptime METHOD with a hygienic call frame. `call_args`
/// is the effective declaration-order argument list: instance callers prepend
/// the receiver, while static callers pass their source arguments unchanged.
///
/// Argument expressions are staged in a scope which can read the caller but
/// contains no callee formals. Only after every runtime argument has been
/// evaluated once do we install the formals in a parentless callee scope. This
/// gives inline methods ordinary call semantics: an earlier formal cannot
/// shadow a caller local used by a later argument, and the method body cannot
/// capture or overwrite caller locals merely because it was inlined.
/// `declared_values` are the compile-time integers in force where the method
/// is declared.
pub fn lowerComptimeMethodCallArgs(
    self: *Lowering,
    fd: *const ast.FnDecl,
    call_args: []const *Node,
    order: ?[]const usize,
    first_arg_is_receiver: bool,
    declared_values: ?std.StringHashMap(lower.BoundInteger),
    call_span: ast.Span,
) Ref {
    return lowerComptimeCallArgsMode(self, fd, call_args, order, .module, first_arg_is_receiver, .{ .types = .ambient, .values = declared_values }, call_span);
}

/// The names an inlined comptime body sees besides its own.
const CalleeScope = union(enum) {
    /// None of the caller's: a module-level function or a method.
    module,
    /// A body-local function's declaring scope, across a nested function's
    /// boundary: its siblings resolve, an enclosing runtime value does not.
    declaring: ?*Scope,
};

/// The substitution an inlined comptime body lowers under.
const BodyBindings = struct {
    types: Types,
    local: ?*lower_template.Local = null,
    /// The compile-time integers in force where the callee is declared: the
    /// integer parameters of the generic instance a method belongs to, or those
    /// of the body that declares a body-local function or struct. A
    /// module-level declaration has none, whatever the caller binds.
    values: ?std.StringHashMap(lower.BoundInteger),

    const Types = union(enum) {
        /// The one in effect at the call: the callee's own bindings the method
        /// entry installs.
        ambient,
        /// A free comptime function's own binders, inferred from the call's
        /// arguments, over the binders in force where a body-local one is
        /// declared. They type its parameters and its body; its arguments
        /// lower under the caller's.
        own: std.StringHashMap(TypeId),
    };
};

/// What the callee's own declarations, its parameter and return types, resolve
/// under for `BodyBindings`. The call's arguments resolve under the caller's.
const CalleeDeclarations = struct {
    l: *Lowering,
    types: ?generics_mod.TypeBindingScope = null,
    saved_values: ?std.StringHashMap(lower.BoundInteger),

    fn enter(l: *Lowering, body_bindings: BodyBindings) CalleeDeclarations {
        var scope = CalleeDeclarations{ .l = l, .saved_values = l.comptime_value_bindings };
        switch (body_bindings.types) {
            .ambient => {},
            .own => |own| scope.types = generics_mod.installTypeBindings(l, own),
        }
        l.comptime_value_bindings = body_bindings.values;
        return scope;
    }

    fn exit(scope: *CalleeDeclarations) void {
        if (scope.types) |*binders| binders.exit();
        scope.l.comptime_value_bindings = scope.saved_values;
    }
};

/// The caller's side of an isolated inline call: a scope over the caller's,
/// and everything else the caller binds by name. The callee body sees none of
/// it. A pack argument (`args[i]`) is a node of the call site, so it lowers and
/// types here, under the frame the caller was itself inlined into.
pub const InlineArgFrame = struct {
    scope: ?*Scope,
    type_bindings: ?std.StringHashMap(TypeId),
    comptime_param_nodes: ?std.StringHashMap(ComptimeArgument),
    comptime_value_bindings: ?std.StringHashMap(lower.BoundInteger),
    comptime_value_ref_bindings: ?std.StringHashMap(Ref),
    pack_arg_nodes: ?std.StringHashMap([]const *const Node),
    pack_param_count: ?std.StringHashMap(u32),
    pack_arg_types: ?std.StringHashMap([]const TypeId),
    pack_constraint: ?std.StringHashMap([]const u8),
    pack_bindings: ?std.StringHashMap([]const TypeId),
    range_cursor: ?*const lower.RangeCursor,
    parent: ?*const InlineArgFrame,

    /// The names in force now, with `scope` standing for the scope.
    fn capture(l: *const Lowering, scope: ?*Scope) InlineArgFrame {
        return .{
            .scope = scope,
            .type_bindings = l.type_bindings,
            .comptime_param_nodes = l.comptime_param_nodes,
            .comptime_value_bindings = l.comptime_value_bindings,
            .comptime_value_ref_bindings = l.comptime_value_ref_bindings,
            .pack_arg_nodes = l.pack_arg_nodes,
            .pack_param_count = l.pack_param_count,
            .pack_arg_types = l.pack_arg_types,
            .pack_constraint = l.pack_constraint,
            .pack_bindings = l.pack_bindings,
            .range_cursor = l.range_cursor,
            .parent = l.inline_arg_frame,
        };
    }

    fn install(frame: *const InlineArgFrame, l: *Lowering) void {
        l.scope = frame.scope;
        l.type_bindings = frame.type_bindings;
        l.comptime_param_nodes = frame.comptime_param_nodes;
        l.comptime_value_bindings = frame.comptime_value_bindings;
        l.comptime_value_ref_bindings = frame.comptime_value_ref_bindings;
        l.pack_arg_nodes = frame.pack_arg_nodes;
        l.pack_param_count = frame.pack_param_count;
        l.pack_arg_types = frame.pack_arg_types;
        l.pack_constraint = frame.pack_constraint;
        l.pack_bindings = frame.pack_bindings;
        l.range_cursor = frame.range_cursor;
        l.inline_arg_frame = frame.parent;
    }

    pub fn lowerArg(frame: *const InlineArgFrame, l: *Lowering, arg: *const Node) Ref {
        const body = capture(l, l.scope);
        frame.install(l);
        defer body.install(l);
        return l.lowerExpr(arg);
    }

    pub fn argType(frame: *const InlineArgFrame, l: *Lowering, arg: *const Node) TypeId {
        const body = capture(l, l.scope);
        frame.install(l);
        defer body.install(l);
        return l.inferExprType(arg);
    }
};

const StagedRuntimeArg = struct {
    name: []const u8,
    ty: TypeId,
    value: Ref,
};

/// Validate the source argument count using the same explicit-vs-inferred type
/// parameter rule as the binder below. Comptime calls consume AST arguments
/// themselves, before the ordinary call path, so leaving this check to
/// `checkCallArity` silently discarded extras and accepted missing required
/// params. Returns true after emitting a diagnostic.
fn checkComptimeCallArity(
    self: *Lowering,
    fd: *const ast.FnDecl,
    supplied: usize,
    type_args_explicit: bool,
    first_arg_is_receiver: bool,
    span: ast.Span,
) bool {
    const params = fd.params;
    var min: usize = 0;
    var max: ?usize = 0;
    for (params) |*param| {
        if (self.genericResolver().declaresTypeSlot(fd, param) and !type_args_explicit) continue;
        if (param.is_variadic) {
            max = null;
            break;
        }
        max.? += 1;
        if (param.default_expr == null) min = max.?;
    }
    if (supplied >= min and (max == null or supplied <= max.?)) return false;

    if (self.diagnostics) |d| {
        const recv: usize = @intFromBool(first_arg_is_receiver);
        const got = supplied -| recv;
        const lo = min -| recv;
        const got_verb: []const u8 = if (got == 1) "was" else "were";
        if (max == null) {
            const suffix: []const u8 = if (lo == 1) "" else "s";
            d.addFmt(.err, span, "'{s}' expects at least {d} argument{s}, but {d} {s} given", .{ fd.name, lo, suffix, got, got_verb });
        } else if (max.? -| recv == lo) {
            const suffix: []const u8 = if (lo == 1) "" else "s";
            d.addFmt(.err, span, "'{s}' expects {d} argument{s}, but {d} {s} given", .{ fd.name, lo, suffix, got, got_verb });
        } else {
            d.addFmt(.err, span, "'{s}' expects between {d} and {d} arguments, but {d} {s} given", .{ fd.name, lo, max.? -| recv, got, got_verb });
        }
    }
    return true;
}

/// Lower one runtime argument of an inlined comptime call with the same
/// essential adaptations as an ordinary call: contextual typing, implicit
/// address-of for lvalues, node-aware protocol erasure, value-position
/// lowering, and final coercion to the declaration's parameter type.
fn lowerComptimeRuntimeArg(
    self: *Lowering,
    arg: *const Node,
    demand: Lowering.ParamDemand,
    is_receiver: bool,
) Ref {
    var dem = self.enterDemand(demand);
    defer dem.restore();
    // A callable binder coerces to nothing: the value's own shape is the answer.
    const param_ty = demand.coerceType() orelse .unresolved;

    if (param_ty != .unresolved) {
        if (self.foldComptimeFloatInit(arg, param_ty)) |folded| return folded;
    }

    // T lvalue -> *T: pass the caller's storage, never a loaded temporary.
    if (!param_ty.isBuiltin()) {
        const param_info = self.module.types.get(param_ty);
        if (param_info == .pointer) {
            const pointee = param_info.pointer.pointee;
            if (arg.data == .identifier) {
                const name = arg.data.identifier.name;
                const local = if (self.scope) |scope| scope.lookup(name) else null;
                if (local) |binding| {
                    if (self.localArgAddress(arg, binding, param_ty)) |address| return address;
                } else if (self.resolveGlobalRef(name, null)) |global| {
                    if (self.module.types.sameType(global.ty, pointee) and !self.rootIsConstant(name)) {
                        const place = self.lowerExprAsPtr(arg);
                        const place_ty = self.builder.getRefType(place);
                        return if (self.module.types.sameType(place_ty, param_ty))
                            place
                        else
                            self.builder.emit(.{ .addr_of = .{ .operand = place } }, param_ty);
                    }
                }
            }
            if ((arg.data == .field_access or arg.data == .index_expr or arg.data == .deref_expr) and
                self.inferExprType(arg) == pointee)
            {
                const place = self.lowerExprAsPtr(arg);
                const place_ty = self.builder.getRefType(place);
                if (self.module.types.sameType(place_ty, param_ty)) return place;
                if (place_ty == pointee)
                    return self.builder.emit(.{ .addr_of = .{ .operand = place } }, param_ty);
            }

            // Ordinary dot dispatch spills a non-addressable T receiver when
            // the method expects `self: *T`. Comptime methods must do the same
            // instead of asking the generic coercer to invent `T -> *T`.
            if (is_receiver and self.inferExprType(arg) == pointee) {
                self.target_type = pointee;
                const value = self.lowerExpr(arg);
                const value_ty = self.builder.getRefType(value);
                const coerced = if (value_ty != pointee)
                    self.coerceToType(value, value_ty, pointee)
                else
                    value;
                const slot = self.builder.alloca(pointee);
                self.builder.store(slot, coerced);
                return slot;
            }
        }
    }

    // Concrete -> handle keeps the argument AST so the parameter borrows
    // the lvalue it is given.
    if (self.getProtocolInfo(param_ty) != null) {
        const concrete_ty = self.inferExprType(arg);
        if (concrete_ty != .unresolved and concrete_ty != param_ty and concrete_ty != .any and
            !concrete_ty.isBuiltin() and self.getProtocolInfo(concrete_ty) == null)
        {
            const concrete_info = self.module.types.get(concrete_ty);
            if (concrete_info == .@"struct" or concrete_info == .pointer) {
                const value = self.lowerExpr(arg);
                return self.buildProtocolErasure(value, arg, concrete_ty, param_ty);
            }
        }
    }

    // Concrete lvalue -> *Protocol: build a borrowed view around its real
    // address, matching the direct-call path.
    if (!param_ty.isBuiltin() and
        (arg.data == .identifier or arg.data == .field_access or arg.data == .index_expr or arg.data == .deref_expr))
    {
        const param_info = self.module.types.get(param_ty);
        if (param_info == .pointer and self.getProtocolInfo(param_info.pointer.pointee) != null) {
            const concrete_ty = self.inferExprType(arg);
            if (concrete_ty != .unresolved and !concrete_ty.isBuiltin() and concrete_ty != param_info.pointer.pointee and
                self.getProtocolInfo(concrete_ty) == null and self.module.types.get(concrete_ty) == .@"struct")
            {
                const place = self.lowerExprAsPtr(arg);
                const place_ty = self.builder.getRefType(place);
                const address = if (place_ty == concrete_ty)
                    self.builder.emit(.{ .addr_of = .{ .operand = place } }, self.module.types.ptrTo(concrete_ty))
                else
                    place;
                if (self.viewOfConcreteAddr(address, concrete_ty, param_ty)) |view| return view;
            }
        }
    }

    const saved_force_block_value = self.force_block_value;
    self.force_block_value = true;
    defer self.force_block_value = saved_force_block_value;
    var value = self.lowerExpr(arg);
    var value_ty = self.builder.getRefType(value);

    // Dot dispatch permits a *T receiver for a value-receiver `self: T`.
    if (is_receiver and !value_ty.isBuiltin()) {
        const value_info = self.module.types.get(value_ty);
        if (value_info == .pointer and self.module.types.sameType(value_info.pointer.pointee, param_ty)) {
            value = self.builder.load(value, param_ty);
            value_ty = param_ty;
        }
    }

    if (param_ty != .unresolved and value_ty != param_ty)
        value = self.coerceToType(value, value_ty, param_ty);
    return value;
}

/// What a comptime parameter binds in the body that declares it.
pub const ComptimeArgument = union(enum) {
    /// The node each use of the parameter stands for: a literal of the
    /// call-site argument's value, or a default argument, which is the
    /// callee's own.
    node: *const Node,
    /// A payload variant written at the call site whose payload has no value
    /// at compile time. The parameter's bound value lowers from it in the
    /// caller's frame; a use that needs its value at compile time is refused
    /// at it.
    runtime: *const Node,
};

/// A call-site argument, or a part of one, read at a type in the caller's frame.
const ArgumentValue = union(enum) {
    /// A literal tree of its value, which reads the same in any scope.
    literal: *const Node,
    /// A payload leaf with no value at compile time.
    runtime,
    /// Its reason is reported, or the fold awaits it.
    refused,
};

/// What a comptime parameter's call-site argument binds as. The caller's
/// frame is current here, and the body substitutes the parameter under its
/// own scope, where none of the caller's names resolve: so the argument binds
/// a literal of its value. Each leaf of a payload variant folds on its own,
/// and a leaf with no value at compile time leaves the parameter `runtime`.
/// Null when the argument has no value at compile time: the reason is
/// reported, or the fold awaits it.
fn comptimeArgument(self: *Lowering, fd: *const ast.FnDecl, param: *const ast.Param, arg: *const Node, body_bindings: BodyBindings) ?ComptimeArgument {
    const param_ty = param_ty: {
        var callee = CalleeDeclarations.enter(self, body_bindings);
        defer callee.exit();
        break :param_ty self.resolveParamTypeInEnvironment(self.functionEnvironment(fd), param);
    };
    const written = callerFrameNode(self, arg) catch return null;
    // A type that names a binder of its own (`$v: $T`) is the argument's.
    const ty = if (param_ty == .unresolved) self.inferExprType(written) else param_ty;
    return switch (argumentValue(self, written, ty, param.name, false)) {
        .literal => |node| .{ .node = node },
        .runtime => .{ .runtime = arg },
        .refused => null,
    };
}

/// What comptime parameter `param` of `fd` binds for the call argument `arg`,
/// read as `comptimeArgument` reads it, with nothing reported. `callee` holds
/// the bindings `fd`'s binders take from the call. Null when the lowering
/// refuses it.
pub fn argumentBinding(self: *Lowering, fd: *const ast.FnDecl, param: *const ast.Param, arg: *const Node, callee: std.StringHashMap(TypeId)) ?ComptimeArgument {
    const mute = Lowering.Mute.enter(self);
    defer mute.restore();
    const param_ty = param_ty: {
        var own = generics_mod.installTypeBindings(self, callee);
        defer own.exit();
        break :param_ty self.resolveParamTypeInEnvironment(self.functionEnvironment(fd), param);
    };
    const written = (if (self.inferring_returns != null) routineFrameNode(self, arg) else callerFrameNode(self, arg)) catch return null;
    const ty = if (param_ty == .unresolved) self.inferExprType(written) else param_ty;
    return switch (argumentValue(self, written, ty, param.name, false)) {
        .literal => |node| .{ .node = node },
        .runtime => .{ .runtime = arg },
        .refused => null,
    };
}

/// `node` with each name a return inference binds at compile time replaced by
/// what it binds: a local constant, or a comptime parameter of the inline call
/// whose body it infers.
fn routineFrameNode(self: *Lowering, node: *const Node) error{ NoValue, OutOfMemory }!*const Node {
    var frame = std.StringHashMap(ComptimeArgument).init(self.alloc);
    defer frame.deinit();
    if (self.inline_call) |call| {
        var params = lower_returns.ComptimeParams.of(self, call.fd, null);
        var k: usize = 0;
        while (params.next()) |at| : (k += 1) {
            if (k >= call.values.len) break;
            try frame.put(call.fd.params[at.param].name, call.values[k]);
        }
    }
    const saved_cpn = self.comptime_param_nodes;
    const saved_cursor = self.range_cursor;
    self.comptime_param_nodes = frame;
    self.range_cursor = null;
    defer {
        self.comptime_param_nodes = saved_cpn;
        self.range_cursor = saved_cursor;
    }
    return callerFrameNode(self, node);
}

/// `node` with each name the caller binds at compile time replaced by what
/// it binds: a comptime parameter of the body the call is written in, an
/// `inline for` cursor, or a local constant a return inference binds. A
/// comptime wrapper sees none of them.
fn callerFrameNode(self: *Lowering, node: *const Node) error{ NoValue, OutOfMemory }!*const Node {
    switch (node.data) {
        .identifier => |id| {
            if (self.comptime_param_nodes) |cpn| if (cpn.get(id.name)) |bound| return switch (bound) {
                .node => |replacement| replacement,
                .runtime => |at| noCompileTimeValue(self, at, id.name),
            };
            const binding = if (self.scope) |scope| scope.lookup(id.name) else null;
            // A local constant a return inference binds stands for what it is
            // declared from.
            if (binding) |b| if (b.constant_of) |of| {
                const saved_scope = self.scope;
                defer self.scope = saved_scope;
                if (b.constant_scope) |declared_in| self.scope = declared_in;
                return callerFrameNode(self, of);
            };
            if (binding == null or binding.?.origin == .range_index) if (self.rangeCursorValue(id.name)) |value| {
                const literal = try self.alloc.create(Node);
                literal.* = .{ .span = node.span, .source_file = node.source_file, .data = .{ .int_literal = .{ .value = value } } };
                return literal;
            };
            return node;
        },
        .call => |call| {
            var changed = false;
            const args = try self.alloc.alloc(*Node, call.args.len);
            for (call.args, 0..) |arg, i| {
                const substituted = try callerFrameNode(self, arg);
                args[i] = @constCast(substituted);
                if (substituted != arg) changed = true;
            }
            if (!changed) return node;
            const copy = try self.alloc.create(Node);
            copy.* = node.*;
            copy.data = .{ .call = .{ .callee = call.callee, .args = args } };
            return copy;
        },
        .binary_op => |op| {
            const lhs = try callerFrameNode(self, op.lhs);
            const rhs = try callerFrameNode(self, op.rhs);
            if (lhs == op.lhs and rhs == op.rhs) return node;
            const copy = try self.alloc.create(Node);
            copy.* = node.*;
            copy.data = .{ .binary_op = .{ .op = op.op, .lhs = @constCast(lhs), .rhs = @constCast(rhs) } };
            return copy;
        },
        .unary_op => |op| {
            const operand = try callerFrameNode(self, op.operand);
            if (operand == op.operand) return node;
            const copy = try self.alloc.create(Node);
            copy.* = node.*;
            copy.data = .{ .unary_op = .{ .op = op.op, .operand = @constCast(operand) } };
            return copy;
        },
        else => return node,
    }
}

fn noCompileTimeValue(self: *Lowering, at: *const Node, name: []const u8) error{NoValue} {
    if (self.diagnostics) |d|
        d.addFmt(.err, at.span, "this argument has no value at compile time, so comptime parameter '{s}' has none", .{name});
    return error.NoValue;
}

/// `node` read at `ty` in the caller's frame. A literal tree stands for itself,
/// a struct literal as the value it builds; a payload variant folds each payload
/// leaf; any other value of an enum with payloads has no literal, so it is
/// refused; anything else folds on the VM. A `leaf` of a payload variant may
/// have no value at compile time: the parameter's bound value still reads it at
/// run time.
fn argumentValue(self: *Lowering, node: *const Node, ty: TypeId, param_name: []const u8, leaf: bool) ArgumentValue {
    // A template is its declaration: the body names it by its alias.
    const template: ?TypeId = if (lower_template.of(self, ty) != null) ty else lower_template.ofNode(self, node);
    if (template) |t| return .{ .literal = lower_template.aliasNode(self, t, node.span) };
    if (isLiteralTree(node)) {
        if (node.data == .struct_literal) if (builtStruct(self, node, ty)) |built| return .{ .literal = built };
        return .{ .literal = node };
    }
    const info: ?types.TypeInfo = if (ty.isBuiltin()) null else self.module.types.get(ty);
    if (info != null and info.? == .@"enum") {
        if (payloadVariant(self, node, info.?.@"enum")) |variant| return payloadValue(self, node, variant, param_name);
        if (info.?.@"enum".hasPayload()) {
            if (leaf) return .runtime;
            diagVariantLiteral(self, param_name, ty, node.span);
            return .refused;
        }
    }
    const errors = if (self.diagnostics) |d| d.errorCount() else 0;
    // A payload leaf's runtime value is no error here: the bound value reads
    // it at run time.
    const mute: ?Lowering.Mute = if (leaf) Lowering.Mute.enter(self) else null;
    const muted = self.muted_errors;
    const crossed = self.crossed_recoveries;
    const func_id = self.createComptimeFunction("__ct", .expansion, node, ty);
    if (mute) |m| m.restore();
    if (self.muted_errors != muted) return if (leaf) .runtime else .refused;
    if (self.diagnostics) |d| if (d.errorCount() != errors) return .refused;
    // A recovery value the enclosing function holds has its reason reported,
    // or awaited. Any other fails the evaluation, which reports below.
    if (self.builder.holdsRecovery(func_id) and (self.expansion.awaiting() or self.crossed_recoveries != crossed)) return .refused;
    const evaluation = evaluate(self, func_id);
    if (evaluation.state == .parked) {
        self.expansion.parkEvaluation(evaluation, "this comptime argument", lower_open_set.describeFact(self, evaluation.state.parked), node.span, self.current_source_file);
        return .refused;
    }
    defer evaluation.destroy();
    const value = evaluation.completed() orelse {
        if (leaf) return .runtime;
        // A recovery value the evaluation reached has its reason reported, or
        // awaits: every body it calls reports under a muted pass too.
        if (evaluation.reachedRecovery()) return .refused;
        if (self.diagnostics) |d|
            d.addFmt(.err, node.span, "this argument has no value at compile time, so comptime parameter '{s}' has none", .{param_name});
        return .refused;
    };
    if (valueLiteral(self, value, ty, node)) |literal| return .{ .literal = literal };
    if (self.diagnostics) |d|
        d.addFmt(.err, node.span, "comptime parameter '{s}' cannot bind a '{s}' computed at compile time; write it as a literal", .{ param_name, self.formatTypeName(ty) });
    return .refused;
}

/// The struct literal tree `node` spelled as the value it builds at the struct
/// type `ty`: its fields in declared order, each default filled in. Null when
/// it does not fold, or no literal spells what it builds.
fn builtStruct(self: *Lowering, node: *const Node, ty: TypeId) ?*const Node {
    if (ty.isBuiltin() or self.module.types.get(ty) != .@"struct") return null;
    const mute = Lowering.Mute.enter(self);
    const muted = self.muted_errors;
    const func_id = self.createComptimeFunction("__ct", .expansion, node, ty);
    mute.restore();
    if (self.muted_errors != muted) return null;
    const evaluation = evaluate(self, func_id);
    defer evaluation.destroy();
    if (evaluation.state == .parked) return null;
    return valueLiteral(self, evaluation.completed() orelse return null, ty, node);
}

/// The payload variant `node` constructs with one written argument.
fn payloadVariant(self: *Lowering, node: *const Node, info: types.TypeInfo.EnumInfo) ?types.TypeInfo.EnumInfo.Variant {
    if (node.data != .call or node.data.call.callee.data != .enum_literal or node.data.call.args.len != 1) return null;
    const index = self.findTaggedVariant(info, node.data.call.callee.data.enum_literal.name) orelse return null;
    const variant = info.variants[index];
    return if (variant.payload == .void) null else variant;
}

fn payloadValue(self: *Lowering, node: *const Node, variant: types.TypeInfo.EnumInfo.Variant, param_name: []const u8) ArgumentValue {
    const call = node.data.call;
    const payload = switch (argumentValue(self, call.args[0], variant.payload, param_name, true)) {
        .literal => |literal| literal,
        else => |other| return other,
    };
    const args = self.alloc.alloc(*Node, 1) catch @panic("out of memory");
    args[0] = @constCast(payload);
    const folded = self.alloc.create(Node) catch @panic("out of memory");
    folded.* = node.*;
    folded.data = .{ .call = .{ .callee = call.callee, .args = args } };
    return .{ .literal = folded };
}

/// True when `node` names nothing: a literal, a variant literal, or an untyped
/// aggregate literal of such.
fn isLiteralTree(node: *const Node) bool {
    return switch (node.data) {
        .string_literal, .int_literal, .float_literal, .bool_literal, .char_literal, .enum_literal, .null_literal => true,
        .call => |call| call.callee.data == .enum_literal and for (call.args) |arg| {
            if (!isLiteralTree(arg)) break false;
        } else true,
        .struct_literal => |sl| sl.struct_name == null and sl.type_expr == null and sl.init_block == null and for (sl.field_inits) |field| {
            if (!isLiteralTree(field.value)) break false;
        } else true,
        .array_literal => |al| al.type_expr == null and for (al.elements) |element| {
            if (!isLiteralTree(element)) break false;
        } else true,
        else => false,
    };
}

/// A literal tree of `value` at `ty`, spanning `at`. Null for a type no
/// literal spells.
fn valueLiteral(self: *Lowering, value: comptime_value.Value, ty: TypeId, at: *const Node) ?*const Node {
    const data: Node.Data = data: {
        if (ty == .string or ty == .string_z) switch (value) {
            .string => |text| break :data .{ .string_literal = .{ .raw = self.alloc.dupe(u8, text) catch @panic("out of memory"), .form = .lines } },
            else => return null,
        };
        if (ty == .bool) switch (value) {
            .boolean => |b| break :data .{ .bool_literal = .{ .value = b } },
            else => return null,
        };
        if (self.isIntEx(ty)) switch (value) {
            .int => |v| break :data .{ .int_literal = .{ .value = v } },
            else => return null,
        };
        if (Lowering.isFloat(ty)) switch (value) {
            .float => |v| break :data .{ .float_literal = .{ .value = v } },
            else => return null,
        };
        if (ty.isBuiltin()) return null;
        switch (self.module.types.get(ty)) {
            .@"enum" => |e| {
                if (e.hasPayload() or value != .int) return null;
                for (e.variants) |v| {
                    const name = self.module.types.getString(v.name);
                    if (self.resolveVariantValue(ty, name) == value.int) break :data .{ .enum_literal = .{ .name = name } };
                }
                return null;
            },
            .@"struct" => |s| {
                if (s.is_protocol or value != .aggregate or value.aggregate.len != s.fields.len) return null;
                const fields = self.alloc.alloc(ast.StructFieldInit, s.fields.len) catch @panic("out of memory");
                for (s.fields, value.aggregate, 0..) |field, field_value, i| fields[i] = .{
                    .name = self.module.types.getString(field.name),
                    .value = @constCast(valueLiteral(self, field_value, field.ty, at) orelse return null),
                };
                break :data .{ .struct_literal = .{ .struct_name = null, .field_inits = fields } };
            },
            .array => |a| {
                if (value != .aggregate or value.aggregate.len != a.length) return null;
                const elements = self.alloc.alloc(*Node, a.length) catch @panic("out of memory");
                for (value.aggregate, 0..) |element, i|
                    elements[i] = @constCast(valueLiteral(self, element, a.element, at) orelse return null);
                break :data .{ .array_literal = .{ .elements = elements } };
            },
            else => return null,
        }
    };
    const literal = self.alloc.create(Node) catch @panic("out of memory");
    literal.* = .{ .span = at.span, .source_file = at.source_file, .data = data };
    return literal;
}

/// The value of an inlined call whose comptime parameter has no value: the
/// body has nothing to specialize, so none of it lowers.
fn unboundCallValue(self: *Lowering, fd: *const ast.FnDecl, body_bindings: BodyBindings) Ref {
    const context = self.lexicalContext();
    defer self.restoreLexicalContext(context);
    self.setFunctionContext(fd);
    var callee = CalleeDeclarations.enter(self, body_bindings);
    defer callee.exit();
    const ret_ty = self.resolveReturnType(fd);
    return if (self.expansion.awaiting()) self.awaiting(ret_ty) else self.poison(ret_ty);
}

/// Evaluates the runtime argument bound to `fd.params[param_idx]` and stages
/// it for the callee's scope. A written argument lowers under the caller's
/// substitution and locals. The parameter's declared default (`is_default`) is
/// the callee's own expression: it lowers under the callee's declarations, and
/// none of the caller's locals is in view.
fn stageRuntimeArg(
    self: *Lowering,
    fd: *const ast.FnDecl,
    param_idx: usize,
    arg_node: *const Node,
    is_receiver: bool,
    is_default: bool,
    body_bindings: BodyBindings,
    runtime_args: *std.ArrayList(StagedRuntimeArg),
) void {
    const demand = demand: {
        var callee = CalleeDeclarations.enter(self, body_bindings);
        defer callee.exit();
        break :demand lower_bound.paramDemand(self, fd, param_idx);
    };
    const arg_val = if (is_default) default: {
        var callee = CalleeDeclarations.enter(self, body_bindings);
        defer callee.exit();
        const caller_scope = self.scope;
        defer self.scope = caller_scope;
        self.scope = null;
        break :default lowerComptimeRuntimeArg(self, arg_node, demand, is_receiver);
    } else lowerComptimeRuntimeArg(self, arg_node, demand, is_receiver);
    // A callable-binder parameter's local IS the value handed to it.
    const pty = demand.coerceType() orelse self.builder.getRefType(arg_val);
    runtime_args.append(self.alloc, .{ .name = fd.params[param_idx].name, .ty = pty, .value = arg_val }) catch unreachable;
}

fn lowerComptimeCallArgsMode(
    self: *Lowering,
    fd: *const ast.FnDecl,
    call_args: []const *Node,
    order: ?[]const usize,
    callee: CalleeScope,
    first_arg_is_receiver: bool,
    body_bindings: BodyBindings,
    call_span: ast.Span,
) Ref {
    const type_args_explicit = self.genericResolver().typesPassedExplicitly(fd, call_args);
    if (checkComptimeCallArity(self, fd, call_args.len, type_args_explicit, first_arg_is_receiver, call_span))
        return self.poison(.unresolved);

    const caller_scope = self.scope;
    const at_entry = InlineArgFrame.capture(self, caller_scope);
    defer at_entry.install(self);
    var staging_scope = Scope.init(self.alloc, caller_scope, &self.next_binding_id);
    defer staging_scope.deinit();
    var callee_scope = Scope.init(self.alloc, if (callee == .declaring) callee.declaring else null, &self.next_binding_id);
    if (callee == .declaring) callee_scope.boundary = .nested_fn;
    defer callee_scope.deinit();
    // Pack arguments lower over the caller's scope, never over the staging
    // scope, which the value params and a slice variadic bind into.
    var pack_arg_scope = Scope.init(self.alloc, caller_scope, &self.next_binding_id);
    defer pack_arg_scope.deinit();
    var caller = at_entry;
    caller.scope = &pack_arg_scope;
    self.scope = &staging_scope;

    // Build comptime param substitution map: param_name → the node its argument binds as
    var cpn = std.StringHashMap(ComptimeArgument).init(self.alloc);
    var call_arg_idx: usize = 0;
    var runtime_args = std.ArrayList(StagedRuntimeArg).empty;
    defer runtime_args.deinit(self.alloc);
    // The parameter each call position binds to a runtime argument, for a
    // named call to evaluate in `order` once every position is bound.
    const ordered_params = self.alloc.alloc(?usize, if (order != null) call_args.len else 0) catch unreachable;
    @memset(ordered_params, null);
    var unbound = false;
    // When the fn declares a pack param, the slice of call-site arg nodes is
    // recorded under the pack name so the body's `args[$i]` lowering can
    // substitute the i-th arg with its concrete-typed value instead of the
    // `[]Any` slice load.
    var pack_arg_name: ?[]const u8 = null;
    var pack_arg_slice: []const *const Node = &.{};

    for (fd.params, 0..) |param, param_idx| {
        if (self.genericResolver().declaresTypeSlot(fd, &param)) {
            if (type_args_explicit and call_arg_idx < call_args.len) call_arg_idx += 1;
            continue;
        }
        if (param.is_variadic) {
            // Variadic param: pack remaining call args into []Any slice
            self.lowerVariadicArgs(param.name, call_args, call_arg_idx);
            // Runtime slice-variadics are not pack functions, so a comptime
            // method can still reach this helper when another `$` param is
            // present. lowerVariadicArgs binds into the staging scope; carry
            // its value into the callee scope like every other runtime formal.
            if (staging_scope.map.get(param.name)) |binding| {
                const value = if (binding.is_alloca)
                    self.builder.load(binding.ref, binding.ty)
                else
                    binding.ref;
                runtime_args.append(self.alloc, .{ .name = param.name, .ty = binding.ty, .value = value }) catch unreachable;
            }
            // Only heterogeneous pack form `..$args` (is_comptime AND
            // is_variadic) registers for typed indexing. Plain
            // `args: ..Any` keeps the existing []Any path so stdlib's
            // `format`/`print` continue boxing through Any.
            if (param.is_comptime and call_arg_idx <= call_args.len) {
                pack_arg_name = param.name;
                pack_arg_slice = call_args[call_arg_idx..];
                // Stamp each pack arg with the caller's source so the
                // body's typed `args[i]` substitution (via packArgNodeAt,
                // lowered under the defining-module pin set below) resolves
                // its bare names in the CALLER's visibility context — the
                // same treatment the fixed comptime params get below.
                // Without it a caller-owned helper passed to an imported
                // metaprogram (`std.print("{}", caller_fn())`) resolves
                // under the callee's module and is reported "not visible".
                for (call_args[call_arg_idx..]) |pack_arg| {
                    self.stampCallerSource(pack_arg);
                }
            }
            break; // variadic is always the last param
        }
        const pos = call_arg_idx;
        const arg_node: *const Node = if (pos < call_args.len) blk: {
            call_arg_idx += 1;
            break :blk call_args[pos];
        } else param.default_expr orelse break;
        if (param.is_comptime) {
            self.stampCallerSource(@constCast(arg_node));
            if (pos >= call_args.len) {
                cpn.put(param.name, .{ .node = arg_node }) catch {};
            } else if (comptimeArgument(self, fd, &param, arg_node, body_bindings)) |bound| {
                cpn.put(param.name, bound) catch {};
            } else unbound = true;
        } else if (order != null) {
            ordered_params[pos] = param_idx;
        } else {
            stageRuntimeArg(self, fd, param_idx, arg_node, first_arg_is_receiver and param_idx == 0, pos >= call_args.len, body_bindings, &runtime_args);
        }
    }
    if (order) |o| for (o) |pos| {
        const param_idx = ordered_params[pos] orelse continue;
        stageRuntimeArg(self, fd, param_idx, call_args[pos], first_arg_is_receiver and param_idx == 0, false, body_bindings, &runtime_args);
    };
    if (unbound) {
        self.scope = &callee_scope;
        return unboundCallValue(self, fd, body_bindings);
    }
    const inline_call = lower_returns.boundInlineCall(self, fd, call_args, cpn);
    defer inline_call.deinit(self.alloc);

    // Runtime expressions above all saw caller bindings and no callee
    // formals. Now install the staged values in the hygienic body scope.
    self.scope = &callee_scope;
    for (runtime_args.items) |arg| {
        const slot = self.builder.alloca(arg.ty);
        self.builder.store(slot, arg.value);
        if (self.scope) |scope|
            scope.put(arg.name, .{ .ref = slot, .ty = arg.ty, .is_alloca = true });
    }

    // Bind enum comptime params (`$o: Ord`, `$s: Shape`) to the variant their
    // argument names — both into `comptime_value_bindings` (the variant tag, so
    // a downstream lowerer can read the constant for an identifier) AND as a
    // scoped value (so `if o == .a` / `if s == .circle` lowers as an ordinary
    // comparison). Saved/restored around the body so
    // nested comptime calls don't leak the outer call's bindings. A
    // non-constant / unknown-variant arg is a loud diagnostic (never a silent
    // default) per the value-param rules.
    const saved_value_bindings = self.comptime_value_bindings;
    const saved_value_ref_bindings = self.comptime_value_ref_bindings;
    // The body's comptime values are its own: it starts from the integers in
    // force where it is declared, and none of the caller's seed its maps.
    var value_bindings: ?std.StringHashMap(lower.BoundInteger) = if (body_bindings.values) |values|
        values.clone() catch @panic("out of memory")
    else
        std.StringHashMap(lower.BoundInteger).init(self.alloc);
    var value_ref_bindings: ?std.StringHashMap(Ref) = std.StringHashMap(Ref).init(self.alloc);
    // Payload enum payload expressions belong to the caller. Materialize them
    // in the staging scope (whose parent is the caller), then transfer only the
    // resulting comptime formal bindings into the callee scope. This keeps the
    // body hygienic without making `.circle(caller_local)` lose its authored
    // scope.
    const body_scope = self.scope;
    self.scope = &staging_scope;
    self.bindComptimeValueParams(fd, cpn, &value_bindings, &value_ref_bindings);
    self.scope = body_scope;
    for (fd.params) |param| {
        if (!param.is_comptime or param.is_variadic) continue;
        if (staging_scope.map.get(param.name)) |binding|
            callee_scope.put(param.name, binding);
    }
    self.comptime_value_bindings = value_bindings;
    self.comptime_value_ref_bindings = value_ref_bindings;
    self.pack_arg_nodes = null;
    self.pack_param_count = null;
    self.pack_constraint = null;
    self.range_cursor = null;
    self.inline_arg_frame = &caller;
    // The pack types travel with the type substitution they belong to.
    if (body_bindings.types == .own) {
        self.pack_arg_types = null;
        self.pack_bindings = null;
    }
    defer {
        if (value_bindings) |*vb| vb.deinit();
        if (value_ref_bindings) |*vrb| vrb.deinit();
        self.comptime_value_bindings = saved_value_bindings;
        self.comptime_value_ref_bindings = saved_value_ref_bindings;
    }
    // A payload left to run time that failed to lower has its reason reported.
    var bound_values = cpn.iterator();
    while (bound_values.next()) |entry| if (entry.value_ptr.* == .runtime) {
        const value = value_ref_bindings.?.get(entry.key_ptr.*) orelse continue;
        if (self.isRecovery(value)) return unboundCallValue(self, fd, body_bindings);
    };

    // Install comptime param nodes and lower the function body inline
    const saved_cpn = self.comptime_param_nodes;
    self.comptime_param_nodes = cpn;
    defer self.comptime_param_nodes = saved_cpn;

    // The inlined body is a DIFFERENT function's statements sharing the
    // caller's instruction stream, so an enclosing build replay must not
    // intercept them (spec §7.2: an expression belongs to the nearest active
    // block scope, and this body is in none). The callee's own `run` pushes
    // its scope onto the cleared stack.
    const saved_build_scopes = self.build_scopes;
    self.build_scopes = .empty;
    defer {
        self.build_scopes.deinit(self.alloc);
        self.build_scopes = saved_build_scopes;
    }

    // Install pack-arg-node binding. Mirrors `comptime_param_nodes`:
    // each call owns its own map, nested calls shadow. `lowerIndexExpr`
    // reads the map for `args[<int_literal>]` substitution.
    const saved_pan = self.pack_arg_nodes;
    var pan_map: std.StringHashMap([]const *const Node) = undefined;
    var pan_installed = false;
    if (pack_arg_name) |pn| {
        pan_map = std.StringHashMap([]const *const Node).init(self.alloc);
        pan_map.put(pn, pack_arg_slice) catch {};
        self.pack_arg_nodes = pan_map;
        pan_installed = true;
    }
    defer {
        if (pan_installed) pan_map.deinit();
        self.pack_arg_nodes = saved_pan;
    }

    // Pin the lowering to the metaprogram's OWN module for the body (and
    // its return type + anything it `@insert`s, e.g. `buildFormat` /
    // `anyToString` inside `std.print` / `log.*`), so those bare names
    // resolve in the defining module's visibility context rather than the
    // call site's. The call-site ARGS above are deliberately lowered
    // BEFORE this, in the caller's context. Mirrors `lowerFunctionBodyInto`,
    // which switches to `func.source_file`. The defining path is stamped on
    // the body node by `resolveImports`; a sourceless body keeps the
    // caller's context.
    const saved_source = self.lexicalContext();
    defer self.restoreLexicalContext(saved_source);
    self.setFunctionContext(fd);
    var own_bindings: ?generics_mod.TypeBindingScope = switch (body_bindings.types) {
        .ambient => null,
        .own => |own| generics_mod.installTypeBindings(self, own),
    };
    defer if (own_bindings) |*b| b.exit();
    if (body_bindings.local) |env| {
        self.enterTypeView(env.types);
        if (env.call) |call| bindComptimeConstants(self, call.fd, env.nodes, &callee_scope);
    }
    bindComptimeConstants(self, fd, cpn, &callee_scope);

    // An inlined comptime body is still a function boundary for cleanup. Its
    // explicit `return` may emit defers declared inside the body, but must not
    // observe caller defers that happen to precede the inline call.
    const saved_func_defer_base = self.func_defer_base;
    self.func_defer_base = self.defer_stack.items.len;
    defer self.func_defer_base = saved_func_defer_base;

    const saved_inline_call = self.inline_call;
    self.inline_call = inline_call;
    defer self.inline_call = saved_inline_call;

    // The body is lowered by the SAME owner a real function's body goes
    // through, so the demand its declared return type carries, the tail's
    // destination, return position, failable assembly, named-return synthesis
    // and the missing-value rule are all decided in one place. Only the EXIT
    // differs, and the target installed here is what every exit reads.
    //
    // Installed unconditionally: no syntactic property of the body can decide
    // whether it needs one. An `@insert`'s text is parsed during lowering, so
    // a `return` it generates is invisible to any pre-scan of the AST — and a
    // body with no exit context of its own emits the CALLER's `ret`.
    const ret_ty = self.resolveReturnType(fd);
    const binder = lower_decl.callableReturnBinder(self, fd);
    const inline_exit = classifyInlineExit(self, ret_ty, binder != null);
    const saved_exit = self.inline_return_target;
    self.inline_return_target = inline_exit;
    defer self.inline_return_target = saved_exit;

    // A return-position callable binder belongs to the body that declares it:
    // the callee's exits answer the callee's, and an enclosing body's is not
    // answered by them.
    const saved_pcr = self.pending_callable_return;
    const saved_fcr = self.fixed_callable_ret;
    const saved_forming = self.forming_instance;
    defer self.forming_instance = saved_forming;
    self.forming_instance = lower_returns.formingInstance(self, fd);
    var return_binders = lower_decl.installReturnBinder(self, fd, ret_ty);
    defer return_binders.exit();
    defer {
        self.pending_callable_return = saved_pcr;
        self.fixed_callable_ret = saved_fcr;
    }

    // The inlined body is its own failable body: a `raise` in it exits THAT
    // function, not a `try { … }` boundary the call site happens to sit in.
    const saved_boundary = self.error_boundary;
    self.error_boundary = null;
    defer self.error_boundary = saved_boundary;

    // A caller's cast converts the call's value; the body lowers as without it.
    const saved_cast_operand = self.cast_operand;
    self.cast_operand = null;
    defer self.cast_operand = saved_cast_operand;

    // The callee's named-return slots are ITS body's to synthesize, and an
    // enclosing `-> (x: A, y: B)` caller's are not. They live in a scope of
    // their own so binding them cannot overwrite a caller local of the same
    // name; `lowerDemandedBody` opens the body's own block scope beneath it.
    const saved_nrn = self.named_return_names;
    const saved_nrd = self.named_return_defaults;
    self.named_return_names = null;
    self.named_return_defaults = null;
    defer {
        self.named_return_names = saved_nrn;
        self.named_return_defaults = saved_nrd;
    }
    var named_return_scope = Scope.init(self.alloc, self.scope, &self.next_binding_id);
    defer named_return_scope.deinit();
    const saved_body_scope = self.scope;
    self.scope = &named_return_scope;
    defer self.scope = saved_body_scope;
    self.bindNamedReturnSlots(fd, ret_ty, &named_return_scope);

    self.lowerFunctionBody(fd.body, ret_ty, lower_returns.valueAnswersReturn(self, fd));
    if (!self.expansion.awaiting()) self.refuseUntypedReturn(fd, fd.name, ret_ty);

    // The call's value is formed at the destination and nowhere else.
    switch (inline_exit.dest) {
        .value => |v| {
            self.builder.switchToBlock(v.join);
            return self.builder.load(v.slot, ret_ty);
        },
        .callable => |join| {
            self.builder.switchToBlock(join);
            const fixed = self.fixed_callable_ret orelse return self.typelessRecovery();
            return self.builder.blockParam(join, 0, fixed);
        },
        .unit => |join| {
            self.builder.switchToBlock(join);
            return self.builder.constInt(0, .void);
        },
        .poison => |join| {
            self.builder.switchToBlock(join);
            return self.typelessRecovery();
        },
        // The body closed the position it was inlined into. There is no live
        // place left to hold a result, and nothing that could read one.
        .diverges => return .none,
    }
}

/// Bind in `scope` each comptime value parameter of `fd` that `cpn` gives a
/// value, as a constant of the parameter's declared type. An enum parameter is
/// left to its own binder.
pub fn bindComptimeConstants(self: *Lowering, fd: *const ast.FnDecl, cpn: std.StringHashMap(ComptimeArgument), scope: *Scope) void {
    for (fd.params) |*param| {
        if (!param.is_comptime or param.is_variadic) continue;
        const node = switch (cpn.get(param.name) orelse continue) {
            .node => |node| node,
            .runtime => continue,
        };
        const declared = self.resolveParamTypeInEnvironment(self.functionEnvironment(fd), param);
        if (!declared.isBuiltin() and self.module.types.get(declared) == .@"enum") continue;
        scope.put(param.name, comptimeConstant(self, param.name, node, declared));
    }
}

/// `node` bound as the local constant `name` of type `declared`, or of its own
/// type when `declared` is unresolved. A value of another type is refused at
/// `node`, in the source that wrote it.
pub fn comptimeConstant(self: *Lowering, name: []const u8, node: *const Node, declared: TypeId) lower.Binding {
    const author = Lowering.AuthorScope.enter(self, node);
    defer author.leave();
    const saved_target = self.target_type;
    self.target_type = if (declared == .unresolved) null else declared;
    const value = self.lowerExpr(node);
    self.target_type = saved_target;
    const value_ty = self.builder.getRefType(value);
    const ty = if (declared == .unresolved) value_ty else declared;
    const saved_span = self.builder.current_span;
    defer self.builder.current_span = saved_span;
    self.builder.current_span = .{ .start = node.span.start, .end = node.span.end };
    const bound = bound: {
        if (value_ty == ty) break :bound value;
        if (!self.checkAssignable(value_ty, ty, node.span, "initialize", name)) break :bound self.poison(ty);
        const checked = self.coerceChecked(value, value_ty, ty);
        break :bound if (checked.refused) self.poison(ty) else checked.ref;
    };
    return .{ .ref = bound, .ty = ty, .is_alloca = false, .origin = .comptime_param, .temporary = !lower_expr.namesStorage(self, node) };
}

/// Where an inlined callee's body exits to, read off its resolved return type.
/// The slot and the join are materialized HERE — at the call position, before
/// any of the body's control flow exists — so every exit finds them live.
fn classifyInlineExit(self: *Lowering, ret_ty: TypeId, binds_from_body: bool) Lowering.InlineExit {
    if (binds_from_body) return .{ .ret_ty = ret_ty, .dest = .{ .callable = self.freshBlockWithParams("ct.ret_done", &.{ret_ty}) } };
    if (ret_ty == .noreturn) return .{ .ret_ty = ret_ty, .dest = .diverges };
    if (ret_ty == .void) return .{ .ret_ty = ret_ty, .dest = .{ .unit = self.freshBlock("ct.ret_done") } };
    if (ret_ty == .unresolved) return .{ .ret_ty = ret_ty, .dest = .{ .poison = self.freshBlock("ct.ret_done") } };
    const slot = self.builder.alloca(ret_ty);
    return .{ .ret_ty = ret_ty, .dest = .{ .value = .{ .slot = slot, .join = self.freshBlock("ct.ret_done") } } };
}

/// Bind each enum comptime value parameter of an inlined call to the variant
/// its argument names. Two stores are written:
///   - `int_store` (`comptime_value_bindings`, param → tag): the variant TAG, so
///     `comptimeIntNamed(param)` reads it and the param stays usable in a type
///     position (`[o]i64`).
///   - `ref_store` (`comptime_value_ref_bindings`, param → Ref): the full
///     `enum_init(tag, payload)` of a payload enum, read through
///     `comptimeValueRefNamed(param)`.
/// The scope holds the bound value, so `if o == .a` lowers as an enum
/// comparison and a payload read works off the value. A non-constant argument,
/// or one naming an unknown variant, emits a diagnostic and binds nothing.
/// `bindComptimeConstants` binds every other value parameter.
pub fn bindComptimeValueParams(
    self: *Lowering,
    fd: *const ast.FnDecl,
    cpn: std.StringHashMap(ComptimeArgument),
    int_store: *?std.StringHashMap(lower.BoundInteger),
    ref_store: *?std.StringHashMap(Ref),
) void {
    for (fd.params) |param| {
        if (!param.is_comptime or param.is_variadic) continue;
        const arg_node = switch (cpn.get(param.name) orelse continue) {
            inline else => |node| node,
        };

        // Resolve the param's declared constraint type in the function's own
        // defining module (the enum/union may be bare-visible only there).
        const constraint_ty = self.resolveParamTypeInEnvironment(self.functionEnvironment(fd), &param);
        if (constraint_ty.isBuiltin()) continue;
        const info = self.module.types.get(constraint_ty);
        switch (info) {
            .@"enum" => |e| if (e.hasPayload())
                self.bindPayloadEnumValueParam(param.name, constraint_ty, e, arg_node, int_store, ref_store)
            else
                self.bindEnumValueParam(param.name, constraint_ty, e, arg_node, int_store),
            else => {},
        }
    }
}

/// Record `param → tag` in `int_store` (lazily creating/activating it, seeded
/// from any outer-active bindings so a surrounding comptime call's value params
/// stay visible). Shared by the enum and payload enum binders.
pub fn recordComptimeTag(self: *Lowering, store: *?std.StringHashMap(lower.BoundInteger), name: []const u8, tag: i64, enum_ty: TypeId) void {
    if (store.* == null) {
        var m = std.StringHashMap(lower.BoundInteger).init(self.alloc);
        if (self.comptime_value_bindings) |outer| {
            var it = outer.iterator();
            while (it.next()) |e| m.put(e.key_ptr.*, e.value_ptr.*) catch {};
        }
        store.* = m;
        self.comptime_value_bindings = store.*;
    }
    store.*.?.put(name, .{ .value = tag, .ty = enum_ty }) catch {};
    self.comptime_value_bindings = store.*;
}

/// Record `param → value Ref` in `ref_store` (lazily creating/activating it,
/// seeded from any outer-active ref bindings). Companion to `recordComptimeTag`
/// for the full materialized value of a non-scalar comptime value param.
pub fn recordComptimeValueRef(self: *Lowering, store: *?std.StringHashMap(Ref), name: []const u8, ref: Ref) void {
    if (store.* == null) {
        var m = std.StringHashMap(Ref).init(self.alloc);
        if (self.comptime_value_ref_bindings) |outer| {
            var it = outer.iterator();
            while (it.next()) |e| m.put(e.key_ptr.*, e.value_ptr.*) catch {};
        }
        store.* = m;
        self.comptime_value_ref_bindings = store.*;
    }
    store.*.?.put(name, ref) catch {};
    self.comptime_value_ref_bindings = store.*;
}

/// Bind a payload-less `.@"enum"` comptime value param. The arg must be a
/// constant enum literal (`.b`) naming a known variant; records the tag and
/// scopes an `enum_init(tag, none)`.
pub fn bindEnumValueParam(
    self: *Lowering,
    name: []const u8,
    constraint_ty: TypeId,
    enum_info: types.TypeInfo.EnumInfo,
    arg_node: *const Node,
    int_store: *?std.StringHashMap(lower.BoundInteger),
) void {
    // The argument must be a constant enum literal (`.b`). A non-literal arg
    // (a runtime value, an arbitrary expression) cannot bind a compile-time
    // variant tag — diagnose loudly rather than fabricate one.
    if (arg_node.data != .enum_literal) {
        if (self.diagnostics) |d|
            d.addFmt(.err, arg_node.span, "comptime enum value parameter '{s}' must be a constant enum literal of '{s}'", .{ name, self.formatTypeName(constraint_ty) });
        return;
    }
    const variant_name = arg_node.data.enum_literal.name;
    if (!self.enumHasVariant(enum_info.variants, variant_name)) {
        self.emitBadEnumVariant(constraint_ty, enum_info, variant_name, arg_node.span);
        return;
    }

    const tag = self.resolveVariantValue(constraint_ty, variant_name);
    self.recordComptimeTag(int_store, name, tag, constraint_ty);

    if (self.scope) |scope| {
        const enum_val = self.builder.enumInit(tag, Ref.none, constraint_ty);
        const slot = self.builder.alloca(constraint_ty);
        self.builder.store(slot, enum_val);
        scope.put(name, .{ .ref = slot, .ty = constraint_ty, .is_alloca = true });
    }
}

fn diagVariantLiteral(self: *Lowering, name: []const u8, constraint_ty: TypeId, span: ast.Span) void {
    if (self.diagnostics) |d|
        d.addFmt(.err, span, "comptime enum value parameter '{s}' must be a constant variant literal of '{s}' (e.g. `.variant` or `.variant(payload)`)", .{ name, self.formatTypeName(constraint_ty) });
}

/// Bind a payload-carrying enum comptime value param. The arg is one of two
/// constant forms:
///   - a bare variant literal `.point` (no payload), an `.enum_literal` node, or
///   - a payload variant `.circle(5.0)`, a `.call` node whose callee is an
///     `.enum_literal`.
/// Both must name a known variant. Records the variant TAG in `int_store` (so
/// `comptimeIntNamed`/`if s == .circle` work) AND the full materialized
/// `enum_init(tag, payload)` value in `ref_store` + scope (so a payload read off
/// the bound value resolves). A non-constant arg (any other node shape) or an
/// unknown variant is a loud diagnostic.
pub fn bindPayloadEnumValueParam(
    self: *Lowering,
    name: []const u8,
    constraint_ty: TypeId,
    union_info: types.TypeInfo.EnumInfo,
    arg_node: *const Node,
    int_store: *?std.StringHashMap(lower.BoundInteger),
    ref_store: *?std.StringHashMap(Ref),
) void {
    // Identify the variant name from either accepted literal shape.
    const variant_name: []const u8 = switch (arg_node.data) {
        .enum_literal => |el| el.name,
        .call => |c| if (c.callee.data == .enum_literal) c.callee.data.enum_literal.name else {
            diagVariantLiteral(self, name, constraint_ty, arg_node.span);
            return;
        },
        else => {
            diagVariantLiteral(self, name, constraint_ty, arg_node.span);
            return;
        },
    };

    if (self.findTaggedVariant(union_info, variant_name) == null) {
        self.emitBadEnumVariant(constraint_ty, union_info, variant_name, arg_node.span);
        return;
    }

    const tag = self.resolveVariantIndex(constraint_ty, variant_name);
    self.recordComptimeTag(int_store, name, @intCast(tag), constraint_ty);

    // Materialize the full value by lowering the argument expression with the
    // constraint as its target type — `.circle(5.0)` lowers to an
    // `enum_init(tag, payload)`, `.point` to `enum_init(tag, none)`. This runs
    // in the CALLER's scope/source context (the arg was authored there), which
    // is exactly where its payload sub-expressions must resolve.
    const saved_target = self.target_type;
    self.target_type = constraint_ty;
    const value = self.lowerExpr(arg_node);
    self.target_type = saved_target;

    self.recordComptimeValueRef(ref_store, name, value);

    if (self.scope) |scope| {
        const slot = self.builder.alloca(constraint_ty);
        self.builder.store(slot, value);
        scope.put(name, .{ .ref = slot, .ty = constraint_ty, .is_alloca = true });
    }
}

/// True iff `variants` contains `variant_name`.
pub fn enumHasVariant(self: *Lowering, variants: []const types.TypeInfo.EnumInfo.Variant, variant_name: []const u8) bool {
    const name_id = self.module.types.internString(variant_name);
    for (variants) |v| {
        if (v.name == name_id) return true;
    }
    return false;
}

/// Which comptime phase a wrapper body belongs to (§7.9's phase law).
pub const ComptimePhase = enum {
    /// Evaluated DURING lowering, so its result can still add declarations:
    /// a type-fn body, an `@insert`. Nothing it observes about an open set is
    /// final.
    expansion,
    /// Evaluated after the convergence fixpoint — a `@run` constant, a `@run`
    /// side effect, a body-local `@run`. Sees the final sets.
    ordinary,
};

/// Creates a temporary function marked `is_comptime = true` that wraps
/// the given expression as its return value. Returns the FuncId.
pub fn createComptimeFunction(self: *Lowering, prefix: []const u8, phase: ComptimePhase, expr: *const Node, ret_ty: TypeId) FuncId {
    return self.createComptimeFunctionWithPrelude(prefix, phase, &.{}, expr, ret_ty);
}

/// Like `createComptimeFunction`, but lowers `prelude` statements (e.g. a
/// type-fn body's local declarations) into the comptime function's scope BEFORE
/// the result `expr`, so the expr can reference names they bind. Used to
/// comptime-evaluate a generic type-fn body that has locals before its `return`
/// (the non-prelude path only sees the return expression).
pub fn createComptimeFunctionWithPrelude(self: *Lowering, prefix: []const u8, phase: ComptimePhase, prelude: []const *const Node, expr: *const Node, ret_ty: TypeId) FuncId {
    return buildComptimeWrapper(self, prefix, phase, prelude, expr, ret_ty, null);
}

/// A comptime wrapper returning `expr`, built in global `into` when given.
fn buildComptimeWrapper(self: *Lowering, prefix: []const u8, phase: ComptimePhase, prelude: []const *const Node, expr: *const Node, ret_ty: TypeId, into: ?inst_mod.GlobalId) FuncId {
    // EVERY comptime wrapper body (type-fn, @run-at-scan, @insert, …) lowers
    // through here — and it (or a lazily-lowered callee) may read
    // `context.allocator`, which only exists once the Context is ASSEMBLED
    // and whose VALUE the VM materializes from the EMITTED
    // `kDefaultContext` constant. Best-effort early assembly +
    // emission at the one choke point; both defer silently when something
    // isn't registered yet.
    self.assembleContextEarly();
    // The body reads the `name := value;` fields that have a type by now.
    _ = self.typeWaitingFields();
    self.emitDefaultContextGlobalEarly();
    var buf: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "{s}_{d}", .{ prefix, self.comptime_counter }) catch prefix;
    self.comptime_counter += 1;

    // Flow narrowing is per-function: this wrapper body has its
    // own `Ref` space (overlapping the caller's), so isolate it from the
    // caller's `narrowed`/`narrowed_refs` to avoid a false-positive unwrap gate.
    var nested_guard = Lowering.NestedBodyGuard.enter(self);
    defer nested_guard.restore();

    // Save current builder + lowering state. The wrapper fn we're
    // about to build runs the comptime expression in isolation — it must NOT
    // inherit pack bindings (which would substitute caller's `args` inside
    // the wrapper) or comptime-param bindings (which would substitute
    // caller's `$fmt` inside the wrapper's @insert children). Without these
    // saves, nested comptime calls leak outer state into the interp-executed
    // wrapper, producing garbage stores (a null `storeAtRawPtr`). The guard
    // above owns the inlined-body exit.
    const saved_cursor = self.builder.cursor;
    const saved_scope = self.scope;
    const saved_ctx_ref = self.current_ctx_ref;
    const saved_pan = self.pack_arg_nodes;
    const saved_ppc = self.pack_param_count;
    const saved_pat = self.pack_arg_types;
    const saved_cpn = self.comptime_param_nodes;
    const saved_target_type = self.target_type;
    const saved_func_defer_base = self.func_defer_base;
    const saved_force_block_value = self.force_block_value;
    self.pack_arg_nodes = null;
    self.pack_param_count = null;
    self.pack_arg_types = null;
    self.comptime_param_nodes = null;
    self.target_type = null;
    self.func_defer_base = self.defer_stack.items.len;
    self.force_block_value = false;
    // A wrapper nested inside an expansion-driving body drives expansion too:
    // its result feeds the outer one, which is still being evaluated during
    // lowering.
    const saved_phase = self.comptime_phase;
    self.comptime_phase = if (saved_phase == .expansion) .expansion else phase;
    defer {
        self.comptime_phase = saved_phase;
        self.current_ctx_ref = saved_ctx_ref;
        self.pack_arg_nodes = saved_pan;
        self.pack_param_count = saved_ppc;
        self.pack_arg_types = saved_pat;
        self.comptime_param_nodes = saved_cpn;
        self.target_type = saved_target_type;
        self.func_defer_base = saved_func_defer_base;
        self.force_block_value = saved_force_block_value;
    }

    // Build params: implicit `__sx_ctx` at slot 0 when the program
    // uses Context (so the body's `context.X` reads + transitive calls
    // resolve cleanly). The comptime function's top-level invocation
    // supplies `&kDefaultContext` (interp via callWithDefaultContext;
    // codegen via the comptime-eval glue in emit_llvm).
    const wants_ctx = self.implicit_ctx_enabled;
    const params_slice = blk: {
        if (!wants_ctx) break :blk &[_]Function.Param{};
        const owned = self.alloc.alloc(Function.Param, 1) catch break :blk &[_]Function.Param{};
        owned[0] = .{
            .name = self.module.types.internString("__sx_ctx"),
            .ty = self.module.types.ptrTo(.void),
        };
        break :blk owned;
    };

    // Create the comptime function
    const name_id = self.module.types.internString(name);
    const func_id = self.builder.beginFunction(name_id, params_slice, ret_ty);

    // Mark as comptime + has_implicit_ctx
    const fn_mut = self.module.getFunctionMut(func_id);
    fn_mut.comptime_role = .run_wrapper;
    fn_mut.has_implicit_ctx = wants_ctx;
    fn_mut.source_file = self.current_source_file;

    // Create entry block
    const entry_name = self.module.types.internString("entry");
    const entry = self.builder.appendBlock(entry_name, &.{});
    self.builder.switchToBlock(entry);
    if (wants_ctx) self.current_ctx_ref = Ref.fromIndex(0);

    // Chain to the enclosing scope: the expression reads the local constants
    // visible at the @run site, and none of its runtime values.
    var ct_scope = Scope.init(self.alloc, saved_scope, &self.next_binding_id);
    ct_scope.boundary = .comptime_eval;
    ct_scope.owner = saved_cursor.func;
    self.scope = &ct_scope;

    // Lower any prelude statements (type-fn body locals) so the result
    // expression can reference the names they bind. Empty for the common
    // single-expression case.
    self.declareLocalTypes(prelude);
    for (prelude) |stmt| self.lowerStmt(stmt);

    const result = if (ret_ty == .unresolved or self.errorChannelOf(ret_ty) != null)
        self.lowerMarkedExpr(expr, false)
    else if (ret_ty == .void)
        self.lowerExpr(expr)
    else if (into) |global|
        lowerIntoGlobal(self, expr, ret_ty, global)
    else
        lowerComptimeResult(self, expr, ret_ty);
    // A type the expression declares has none until the wrapper lowers it, so
    // an `.unresolved` request is asked again once the expression has lowered,
    // and the value converts to the answer.
    const ret = if (ret_ty == .unresolved) self.inferExprType(expr) else ret_ty;
    if (ret == .unresolved) {
        if (self.diagnostics) |d| if (!d.hasErrors() and !self.isRecovery(result))
            d.add(.err, "cannot infer the type of this comptime expression", expr.span);
    }
    self.module.getFunctionMut(func_id).ret = ret;
    if (ret == .void) {
        self.builder.retVoid();
    } else if (!ret.isBuiltin() and self.module.types.get(ret) == .failable) {
        const saved_span = self.builder.current_span;
        defer self.builder.current_span = saved_span;
        self.builder.current_span = .{ .start = expr.span.start, .end = expr.span.end };
        self.lowerFailableSuccessReturn(result, ret, expr.span);
    } else if (ret_ty == .unresolved and ret != .unresolved) {
        self.builder.ret(convertComptimeResult(self, result, expr, ret), ret);
    } else {
        self.builder.ret(result, ret);
    }

    self.builder.finalize();
    self.wrapperEnded(func_id);

    // Restore builder state
    self.scope = saved_scope;
    ct_scope.deinit();
    self.builder.restoreCursor(saved_cursor);

    return func_id;
}

/// `expr` built in `global`, a `ty`, and read back.
fn lowerIntoGlobal(self: *Lowering, expr: *const Node, ty: TypeId, global: inst_mod.GlobalId) Ref {
    const saved_static = self.static_literal;
    self.static_literal = true;
    defer self.static_literal = saved_static;
    const saved_initializer = self.static_initializer;
    self.static_initializer = true;
    defer self.static_initializer = saved_initializer;
    const slot = self.builder.emit(.{ .global_addr = global }, self.module.types.ptrTo(ty));
    if (Lowering.initializesInPlace(expr)) self.target_slot = .{ .ptr = slot, .ty = ty };
    const value = lowerComptimeResult(self, expr, ty);
    self.target_slot = null;
    self.builder.store(slot, value);
    return self.builder.load(slot, ty);
}

/// `expr` lowered at `ret_ty` and converted to it as an initializer converts.
fn lowerComptimeResult(self: *Lowering, expr: *const Node, ret_ty: TypeId) Ref {
    self.target_type = ret_ty;
    const value = self.lowerExpr(expr);
    self.target_type = null;
    return convertComptimeResult(self, value, expr, ret_ty);
}

/// `value`, lowered from `expr`, converted to `ret_ty` as an initializer
/// converts.
fn convertComptimeResult(self: *Lowering, value: Ref, expr: *const Node, ret_ty: TypeId) Ref {
    const value_ty = self.builder.getRefType(value);
    if (value_ty == ret_ty or value_ty == .void) return value;
    const saved_span = self.builder.current_span;
    defer self.builder.current_span = saved_span;
    self.builder.current_span = .{ .start = expr.span.start, .end = expr.span.end };
    return self.coerceToType(value, value_ty, ret_ty);
}

// ── Source-const folding ────────────────────────────────────────

/// Resolve a name to a compile-time integer across the three const tables.
/// A comptime binding (generic value param / inline-for cursor) wins first;
/// otherwise the name is a SOURCE-AWARE module const, folded with nested
/// leaves resolved own-wins.
pub fn comptimeIntNamed(self: *Lowering, name: []const u8) ?i128 {
    if (self.rangeCursorValue(name)) |v| return v;
    if (self.comptime_constants.get(name)) |cv| switch (cv) {
        .int_val => |iv| return iv,
        else => {},
    };
    if (self.comptime_value_bindings) |cvb| {
        if (cvb.get(name)) |bound| return bound.value;
    }
    if (self.scope) |scope| {
        const scoped = scope.lookupBoundary(name);
        const constant_owner = scoped.constantOwner();
        if (scoped.crossed != .none and constant_owner == null) return null;
        if (scoped.binding) |binding| {
            if (binding.untyped_integer) |v| return v;
            if (!binding.isConstant() or !self.isIntEx(binding.ty)) return null;
            if (constant_owner) |owner| return switch (self.builder.refOpIn(owner, binding.ref) orelse return null) {
                .const_int => |v| self.intConstantValue(v, binding.ty),
                else => null,
            };
            return self.intConstantValue(self.foldedInt(binding.ref) orelse return null, binding.ty);
        }
    }
    return self.foldSourceConstInt(name, self.module_const_frame);
}

/// Lowering-time accessor for the full materialized value of a NON-scalar
/// comptime value param (a payload enum literal, a struct/array aggregate):
/// returns the IR `Ref` of the bound value (e.g. the `enum_init(tag, payload)`
/// of a `$s: Shape` bound to `.circle(5.0)`), or null if `name` is not a
/// non-scalar comptime value binding. Companion to `comptimeIntNamed`, which
/// returns the comptime-readable SCALAR (the variant tag) for the same param.
pub fn comptimeValueRefNamed(self: *Lowering, name: []const u8) ?Ref {
    if (self.comptime_value_ref_bindings) |crb| {
        if (crb.get(name)) |r| return r;
    }
    return null;
}

/// Source-aware INTEGER fold of a module const `name`. Select the
/// SOURCE-AWARE author (own-wins; ≥2 flat-visible → ambiguous → null, the loud
/// diagnostic is the reference site's job), then fold ITS RHS with nested const
/// leaves resolved through `SourceConstCtx` — each leaf re-selects its OWN
/// source author, NOT the global last-wins `module_const_map`. So a shadowed
/// `K :: M + 1` folds `M` to the SELECTED author's `M`, coherently whether `K`
/// is read as a value (`return K`) or used as an array dimension / count
/// (`[K]u8`). `frame` (keyed by name + author-source) cycle-guards a const
/// whose value references another const. With a single author the selected `ci`
/// IS the global one and every nested leaf has exactly one author.
pub fn foldSourceConstInt(self: *Lowering, name: []const u8, frame: ?*const ConstFoldFrame) ?i128 {
    return switch (self.selectModuleConst(name)) {
        .resolved => |sel| {
            if (constFoldFrameContains(frame, name, sel.environment)) return null;
            if (!program_index_mod.isCountableConstType(&self.module.types, sel.info.ty)) return null;
            var f = ConstFoldFrame{ .name = name, .environment = sel.environment, .parent = frame };
            const restore = self.pinConstValue(sel.info.value, sel.environment);
            defer restore.unpin();
            const ctx = SourceConstCtx{ .lowering = self, .frame = &f };
            if (sel.info.ty == .f32) return program_index_mod.floatToIntExact(program_index_mod.evalConstFloatInit(sel.info.value, ctx, sel.info.ty) orelse return null);
            return program_index_mod.evalConstIntExpr(sel.info.value, ctx);
        },
        .own_opaque, .not_a_const, .ambiguous, .none => null,
    };
}

/// Resolve a QUALIFIED module const `ns.field` (a namespaced-import member —
/// `m :: @import "lib.sx"; … m.CAP`) to its authoring source + info.
/// The alias `ns` is resolved in the CURRENT source context — the file
/// that wrote `ns.field`, since an alias binds in its declaring file, not the
/// use site — then `field` is read from that target module's per-source const
/// cache (`module_consts_by_source`). Null when `ns` is not a visible namespace
/// alias, is ambiguous, or names no such const there. Diagnostic-free: a
/// speculative const fold must not emit (a real "name resolves nowhere" error is
/// the reference site's job), so the ambiguous-alias case folds to null here.
pub fn selectQualifiedConst(self: *Lowering, ns: []const u8, field: []const u8) ?SelectedConst {
    // Resolve the alias from the use-site source — the file that wrote `ns.field`
    // (where `ns` binds). A main-file body carries a null `current_source_file`
    // (it IS the root), so fall back to `main_file`, matching `selectModuleConst`.
    const from = self.current_source_file orelse self.main_file orelse return null;
    if (self.identifierBindsVisibleValue(ns[0 .. std.mem.indexOfScalar(u8, ns, '.') orelse ns.len])) return null;
    const path = std.fmt.allocPrint(self.alloc, "{s}.{s}", .{ ns, field }) catch return null;
    defer self.alloc.free(path);
    const sel = switch (self.qualifiedMemberVerdictFrom(path, from)) {
        .selected => |s| s,
        .not_qualified, .missing, .ambiguous => return null,
    };
    const src = sel.author.source;
    const ci = self.program_index.get(.module_const, sel.author.id) orelse return null;
    return .{ .info = ci, .source = src, .environment = self.program_index.declaration(sel.author.id).environment };
}

/// Source-aware INTEGER fold of a qualified const `ns.field`: the
/// qualified twin of `foldSourceConstInt`. Resolve the namespace member to its
/// authoring source, then fold ITS RHS PINNED to that source so nested const
/// leaves (`CAP :: BASE + 1`, `BASE` authored in the target module) re-select
/// against the target module, not the use site. `frame` (keyed by name +
/// author-source) cycle-guards a const whose value references another const.
pub fn foldQualifiedConstInt(self: *Lowering, ns: []const u8, field: []const u8, frame: ?*const ConstFoldFrame) ?i128 {
    const sel = self.selectQualifiedConst(ns, field) orelse return null;
    if (constFoldFrameContains(frame, field, sel.environment)) return null;
    if (!program_index_mod.isCountableConstType(&self.module.types, sel.info.ty)) return null;
    var f = ConstFoldFrame{ .name = field, .environment = sel.environment, .parent = frame };
    const restore = self.pinConstValue(sel.info.value, sel.environment);
    defer restore.unpin();
    const ctx = SourceConstCtx{ .lowering = self, .frame = &f };
    if (sel.info.ty == .f32) return program_index_mod.floatToIntExact(program_index_mod.evalConstFloatInit(sel.info.value, ctx, sel.info.ty) orelse return null);
    return program_index_mod.evalConstIntExpr(sel.info.value, ctx);
}

/// FLOAT counterpart of `foldQualifiedConstInt` — the qualified
/// twin of `foldSourceConstFloat`, so a qualified non-integral float const
/// (`m.PI`) folds the same way its bare-name sibling does.
pub fn foldQualifiedConstFloat(self: *Lowering, ns: []const u8, field: []const u8, frame: ?*const ConstFoldFrame) ?f64 {
    const sel = self.selectQualifiedConst(ns, field) orelse return null;
    if (constFoldFrameContains(frame, field, sel.environment)) return null;
    if (!program_index_mod.isCountableConstType(&self.module.types, sel.info.ty)) return null;
    var f = ConstFoldFrame{ .name = field, .environment = sel.environment, .parent = frame };
    const restore = self.pinConstValue(sel.info.value, sel.environment);
    defer restore.unpin();
    return program_index_mod.evalConstFloatInit(sel.info.value, SourceConstCtx{ .lowering = self, .frame = &f }, sel.info.ty);
}

/// "Is the qualified const `ns.field` FLOAT-valued" — the
/// qualified twin of `sourceConstIsFloatTyped`, consulted by the int folder's
/// division guard so `m.K / 3` (with `m.K : f64`) is recognised as float
/// division exactly as a bare `K / 3` is.
pub fn qualifiedConstIsFloatTyped(self: *Lowering, ns: []const u8, field: []const u8, frame: ?*const ConstFoldFrame) bool {
    const sel = self.selectQualifiedConst(ns, field) orelse return false;
    if (sel.info.poisoned) return false;
    if (constFoldFrameContains(frame, field, sel.environment)) return false;
    if (program_index_mod.isFloatConstType(sel.info.ty)) return true;
    var f = ConstFoldFrame{ .name = field, .environment = sel.environment, .parent = frame };
    const restore = self.pinConstValue(sel.info.value, sel.environment);
    defer restore.unpin();
    return program_index_mod.isFloatValuedExpr(sel.info.value, SourceConstCtx{ .lowering = self, .frame = &f });
}

/// AST-shaped qualified-const folds for a nested field-access chain. The
/// generic constant evaluator cannot flatten `facade.engine_alias.N` itself;
/// the stateful lowering context owns the allocator and the namespace graph,
/// so reconstruct and route it through the same full-path selector here.
pub fn foldQualifiedConstNodeInt(self: *Lowering, node: *const Node, frame: ?*const ConstFoldFrame) ?i128 {
    if (self.readsContext(node)) {
        const read = staticContextValue(self, node) orelse return null;
        if (!program_index_mod.isCountableConstType(&self.module.types, read.ty)) return null;
        return switch (read.value) {
            .int => |v| self.intConstantValue(v, read.ty),
            .float => |v| program_index_mod.floatToIntExact(v),
            .zeroinit => 0,
            else => null,
        };
    }
    const path = self.qualifiedTypeName(node) orelse return null;
    defer self.alloc.free(path);
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return null;
    return self.foldQualifiedConstInt(path[0..dot], path[dot + 1 ..], frame);
}

pub fn foldQualifiedConstNodeFloat(self: *Lowering, node: *const Node, frame: ?*const ConstFoldFrame) ?f64 {
    if (self.readsContext(node)) {
        const read = staticContextValue(self, node) orelse return null;
        if (!program_index_mod.isCountableConstType(&self.module.types, read.ty)) return null;
        return switch (read.value) {
            .int => |v| @floatFromInt(self.intConstantValue(v, read.ty)),
            .float => |v| v,
            .zeroinit => 0,
            else => null,
        };
    }
    const sel = constLeaf(self, node) orelse return null;
    const path = self.qualifiedTypeName(node) orelse return null;
    defer self.alloc.free(path);
    if (constFoldFrameContains(frame, path, sel.environment)) return null;
    const f = ConstFoldFrame{ .name = path, .environment = sel.environment, .parent = frame };
    const restore = pinConstLeaf(self, sel);
    defer restore.unpin();
    return program_index_mod.evalConstFloatInit(sel.value, SourceConstCtx{ .lowering = self, .frame = &f }, sel.declared_type orelse .f64);
}

pub fn qualifiedConstNodeIsFloatTyped(self: *Lowering, node: *const Node, frame: ?*const ConstFoldFrame) bool {
    if (self.readsContext(node)) return self.static_initializer and isFloat(self.inferExprType(node));
    const sel = constLeaf(self, node) orelse return false;
    if (sel.declared_type) |ty| return isFloat(ty);
    const path = self.qualifiedTypeName(node) orelse return false;
    defer self.alloc.free(path);
    if (constFoldFrameContains(frame, path, sel.environment)) return false;
    const f = ConstFoldFrame{ .name = path, .environment = sel.environment, .parent = frame };
    const restore = pinConstLeaf(self, sel);
    defer restore.unpin();
    return program_index_mod.isFloatValuedExpr(sel.value, SourceConstCtx{ .lowering = self, .frame = &f });
}

/// Float counterpart of `foldSourceConstInt`.
pub fn foldSourceConstFloat(self: *Lowering, name: []const u8, frame: ?*const ConstFoldFrame) ?f64 {
    return switch (self.selectModuleConst(name)) {
        .resolved => |sel| {
            if (constFoldFrameContains(frame, name, sel.environment)) return null;
            if (!program_index_mod.isCountableConstType(&self.module.types, sel.info.ty)) return null;
            var f = ConstFoldFrame{ .name = name, .environment = sel.environment, .parent = frame };
            const restore = self.pinConstValue(sel.info.value, sel.environment);
            defer restore.unpin();
            return program_index_mod.evalConstFloatInit(sel.info.value, SourceConstCtx{ .lowering = self, .frame = &f }, sel.info.ty);
        },
        .own_opaque, .not_a_const, .ambiguous, .none => null,
    };
}

/// Source-aware "is `name` a FLOAT-valued module const": judge the
/// SELECTED author's value, with nested const leaves resolved source-aware.
pub fn sourceConstIsFloatTyped(self: *Lowering, name: []const u8, frame: ?*const ConstFoldFrame) bool {
    return switch (self.selectModuleConst(name)) {
        .resolved => |sel| {
            if (sel.info.poisoned) return false;
            if (constFoldFrameContains(frame, name, sel.environment)) return false;
            if (program_index_mod.isFloatConstType(sel.info.ty)) return true;
            var f = ConstFoldFrame{ .name = name, .environment = sel.environment, .parent = frame };
            const restore = self.pinConstValue(sel.info.value, sel.environment);
            defer restore.unpin();
            return program_index_mod.isFloatValuedExpr(sel.info.value, SourceConstCtx{ .lowering = self, .frame = &f });
        },
        .own_opaque, .not_a_const, .ambiguous, .none => false,
    };
}

/// A selected module const plus the SOURCE that authored it. `source` pins the
/// context in which the const's RHS leaves must be folded: a same-name
/// `K :: M + 1` selected from author `a.sx` folds its nested `M` against `a.sx`,
/// not against whichever module read `K`. `source` is null only on the
/// fully-unwired fallback (no source partition at all), where the RHS resolves
/// through the global registration context unchanged.
pub const SelectedConst = struct {
    info: ModuleConstInfo,
    source: ?[]const u8,
    environment: ?@import("../../imports.zig").EnvironmentId,
};

const ConstAuthor = union(enum) {
    resolved: SelectedConst,
    /// The reader's OWN module authors `name` as a const, but no per-source
    /// value registered — an unsupported const shape (e.g. an array-literal
    /// const). The own author owns the name: the read must NOT borrow another
    /// module's same-named const, so callers treat it as unresolvable.
    own_opaque,
    /// The reader's OWN module authors `name` as something other than a const
    /// — a type, a function, a global, a namespace. That author hides every
    /// flat import's same-named const, so no const answers for the name.
    not_a_const,
    ambiguous,
    none,
};

/// The source-aware module-const author of `name` from the querying module —
/// the value-const analogue of `selectNominalLeaf` (types) and
/// `selectCallableAuthor` (functions). Selects over the ONE graph-walk
/// collector and reads the value from the SELECTED author's per-source cache
/// (`module_consts_by_source`), never the global last-wins `module_const_map`:
///
/// - **own-wins**: the querying module's OWN author is selected outright; one
///   of another kind → `.not_a_const`.
/// - else the FLAT-import-reachable const authors: exactly one → it; ≥2 distinct
/// → `.ambiguous` (never a silent first-/last-wins pick).
/// - none visible → `.none` (a namespaced-only const must be qualified `ns.X`;
///   a non-const name folds to `.none` too).
///
/// A main-file body carries a null `current_source_file` (it IS the root), so
/// the querying module is `main_file` there; a fully unwired index (no source
/// at all) falls open to the global registration, covering the registration /
/// comptime-host path.
pub fn selectModuleConst(self: *Lowering, name: []const u8) ConstAuthor {
    const from = self.current_source_file orelse self.main_file orelse {
        if (self.program_index.lookup(.module_const, name)) |ci| return .{ .resolved = .{ .info = ci, .source = null, .environment = null } };
        return .none;
    };
    var res = self.resolver();
    const set = res.collectVisibleAuthors(name, self.environmentForSource(from).?, .user_bare_flat);
    defer if (set.flat.len > 0) self.alloc.free(set.flat);
    if (set.own) |o| {
        if (self.program_index.get(.module_const, o.id)) |ci| return .{ .resolved = .{ .info = ci, .source = o.source, .environment = self.program_index.declaration(o.id).environment } };
        // The reader's own module authors `name` as a const that never
        // materialized a per-source value (unsupported shape). Owning the
        // name blocks borrowing a flat import's / the global registration's
        // same-named const.
        if (o.raw == .const_decl) return .own_opaque;
        return .not_a_const;
    }
    var the_one: ?SelectedConst = null;
    var count: usize = 0;
    for (set.flat) |fa| {
        const ci = self.program_index.get(.module_const, fa.id) orelse continue;
        count += 1;
        if (count >= 2) return .ambiguous;
        the_one = .{ .info = ci, .source = fa.source, .environment = self.program_index.declaration(fa.id).environment };
    }
    if (the_one) |sc| return .{ .resolved = sc };
    return .none;
}

/// Select the const that carries `name`'s VALUE SHAPE, following an
/// identifier-RHS alias chain to its terminal target. An alias's registered
/// value node is the identifier it was declared with, so a shape test against
/// it ("is this an array_literal?") would fail on every alias of an aggregate
/// while the alias folds fine in scalar positions. Returns the terminal
/// author, so the caller pins the right source. A chain that leaves the const
/// domain, or one that loops, yields null.
const ShapedConst = struct {
    name: []const u8,
    selected: SelectedConst,
};

fn selectShapedConst(self: *Lowering, name: []const u8, frame: ?*const ConstFoldFrame) ?ShapedConst {
    // Each hop resolves from the PREVIOUS hop's author, so a chain whose middle
    // link is visible only inside its own module still follows. The pin is
    // restored on every exit path, including the terminal return.
    const entry = self.pinConstEnvironment(self.current_environment, .{ .bindings = .{ .own = null }, .local_types = null, .locals = .hidden });
    defer entry.unpin();

    var current = name;
    var hops: u32 = 0;
    while (hops < 64) : (hops += 1) {
        const sel = switch (self.selectModuleConst(current)) {
            .resolved => |s| s,
            .own_opaque, .not_a_const, .ambiguous, .none => return null,
        };
        if (sel.info.poisoned) return null;
        if (constFoldFrameContains(frame, current, sel.environment)) return null;
        if (sel.info.value.data != .identifier) return .{ .name = current, .selected = sel };
        const id = sel.info.value.data.identifier;
        if (id.is_raw) return null;
        if (sel.environment) |env| self.setCurrentEnvironment(env);
        if (sel.info.value.lexical_block != null) self.setDeclarationContext(sel.info.value);
        current = id.name;
    }
    return null;
}

fn constAlreadyMaterialized(self: *Lowering, name: []const u8, environment: ?@import("../../imports.zig").EnvironmentId) bool {
    const g = self.program_index.lookupInEnvironment(.global, environment, name) orelse return false;
    return !g.poisoned;
}

pub fn foldConstAggLen(self: *Lowering, name: []const u8, frame: ?*const ConstFoldFrame, require_value: bool) ?i64 {
    const shaped = selectShapedConst(self, name, frame) orelse return null;
    const sel = shaped.selected;
    const len: i64 = if (!sel.info.ty.isBuiltin() and self.module.types.get(sel.info.ty) == .array)
        @intCast(self.module.types.get(sel.info.ty).array.length)
    else if (sel.info.value.data == .array_literal)
        @intCast(sel.info.value.data.array_literal.elements.len)
    else
        return null;
    if (require_value and !constAlreadyMaterialized(self, shaped.name, sel.environment)) {
        const mute = Lowering.Mute.enter(self);
        defer mute.restore();
        if (constSelectedValue(self, shaped.name, sel, sel.info.ty, frame) == null) return null;
    }
    return len;
}

/// `K[<const idx>]` over an ARRAY const: the element's compile-time integer
/// value, folded in the AUTHOR's context. Out-of-range diagnoses loudly —
/// never a wrap or a silent null-into-runtime.
pub fn foldConstArrayElem(self: *Lowering, name: []const u8, idx: i64, span: ?ast.Span, frame: ?*const ConstFoldFrame) ?i128 {
    const shaped = selectShapedConst(self, name, frame) orelse return null;
    const sel = shaped.selected;
    if (sel.info.value.data != .array_literal) return null;
    const elems = sel.info.value.data.array_literal.elements;
    if (idx < 0 or idx >= elems.len) {
        if (self.diagnostics) |d|
            d.addFmt(.err, span, "index {d} is out of bounds for constant '{s}' ({d} elements)", .{ idx, name, elems.len });
        return null;
    }
    var f = ConstFoldFrame{ .name = shaped.name, .environment = sel.environment, .parent = frame };
    const restore = self.pinConstValue(sel.info.value, sel.environment);
    defer restore.unpin();
    return program_index_mod.evalConstIntExpr(elems[@intCast(idx)], SourceConstCtx{ .lowering = self, .frame = &f });
}

/// `<comptime struct>.field` as a compile-time integer — a name in
/// `comptime_constants` bound to a struct value, projected by field name.
/// Keyed by name + field, never by node.
pub fn foldComptimeStructField(self: *Lowering, name: []const u8, field: []const u8) ?i64 {
    const cv = self.comptime_constants.get(name) orelse return null;
    if (cv != .struct_val) return null;
    for (cv.struct_val) |f| {
        if (!std.mem.eql(u8, f.name, field)) continue;
        return if (f.value == .int_val) f.value.int_val else null;
    }
    return null;
}

/// `<struct const>.field` as a compile-time integer — the field's value in
/// the selected author's literal, folded in the author's context.
pub fn foldConstStructField(self: *Lowering, name: []const u8, field: []const u8, span: ?ast.Span, frame: ?*const ConstFoldFrame) ?i128 {
    const shaped = selectShapedConst(self, name, frame) orelse return null;
    const sel = shaped.selected;
    if (sel.info.value.data != .struct_literal) return null;
    const sl = &sel.info.value.data.struct_literal;
    // `selectShapedConst` restores the READER's source on every exit path, and
    // the author pin below re-enters the const's own file — where every field
    // is nameable. The mention answers here, between the two.
    if (self.privateFieldHere(sel.info.ty, field)) {
        if (self.diagnostics) |d|
            d.addFmt(.err, span, "field '{s}' is private to its declaring file", .{field});
        return null;
    }
    const index = switch (self.lookupField(sel.info.ty, field)) {
        .hit, .private => |hit| hit.index,
        .missing => return null,
    };
    const field_ty = self.getStructFields(sel.info.ty)[index].ty;
    if (!program_index_mod.isCountableConstType(&self.module.types, field_ty)) return null;
    const f = ConstFoldFrame{ .name = shaped.name, .environment = sel.environment, .parent = frame };
    const restore = self.pinConstValue(sel.info.value, sel.environment);
    defer restore.unpin();
    const value = constStructLiteralInner(self, sl, sel.info.ty, sel.info.value.span, &f, index, sel.info.declared_type != null) orelse return null;
    return switch (value) {
        .int => |v| self.intConstantValue(v, field_ty),
        .float => |v| program_index_mod.floatToIntExact(v),
        .zeroinit => 0,
        else => null,
    };
}

/// The module const `name` names as written in `source`, or null.
pub fn sourceModuleConst(self: *Lowering, source: []const u8, name: []const u8) ?ModuleConstInfo {
    return self.program_index.lookupInEnvironment(.module_const, self.environmentForSource(source), name);
}

pub const GlobalAuthor = union(enum) {
    /// The visible author's OWN global (per-source partition) — emit it.
    resolved: program_index_mod.GlobalInfo,
    /// The visible author declares `name` but NOT as a global (a const, fn,
    /// type, ...) — skip the global arm and let the later arms decide.
    not_a_global,
    /// ≥2 distinct flat-visible authors and none is the reader's own.
    ambiguous,
    /// `name` is authored somewhere, but no author is visible from the
    /// reading module (namespaced-only / beyond one flat hop).
    not_visible,
    /// No raw author anywhere — a compiler-synthesized global (FFI metadata,
    /// trace machinery, ...). Emit the global registration directly.
    untracked,
};

/// The source-aware GLOBAL author of `name` from the querying module — the
/// global-variable analogue of `selectModuleConst`. The global registry
/// (`global_names`) is last-wins across modules; this selects the AUTHOR
/// first (own wins, then the single direct flat author) and reads the
/// global from the SELECTED author's per-source partition, so a module
/// whose own `K` is a const (or whose flat import authors `K`) never has a
/// bare `K` hijacked by an unrelated module's same-named global.
pub fn selectGlobalAuthor(self: *Lowering, name: []const u8) GlobalAuthor {
    const from = self.current_source_file orelse self.main_file orelse return .untracked;
    return switch (visibleAuthor(self, from, name)) {
        .author => |a| globalAuthorAt(self, a),
        .ambiguous => .ambiguous,
        .none => if (anyRawAuthor(self, name)) .not_visible else .untracked,
    };
}

pub const VisibleAuthor = union(enum) {
    author: resolver_mod.RawAuthor,
    /// ≥2 distinct flat-visible authors and none is the reader's own.
    ambiguous,
    none,
};

/// The author bare `name` selects from `from`: its own, else its single flat author.
pub fn visibleAuthor(self: *Lowering, from: []const u8, name: []const u8) VisibleAuthor {
    var res = self.resolver();
    const set = res.collectVisibleAuthors(name, self.environmentForSource(from).?, .user_bare_flat);
    defer if (set.flat.len > 0) self.alloc.free(set.flat);
    if (set.own) |o| return .{ .author = o };
    if (set.flat.len >= 2) return .ambiguous;
    if (set.flat.len == 1) return .{ .author = set.flat[0] };
    return .none;
}

fn globalAuthorAt(self: *Lowering, author: resolver_mod.RawAuthor) GlobalAuthor {
    if (authorGlobal(self, author)) |g| return .{ .resolved = g };
    return .not_a_global;
}

/// The global `author` declares. A read from compile-time code lowers a `@run`
/// constant pass 2 has not reached yet, in the constant's own environment.
/// Runtime code, which pass 1 also types, lowers none: pass 2 keeps every other
/// `@run` in declaration order.
pub fn authorGlobal(self: *Lowering, author: resolver_mod.RawAuthor) ?program_index_mod.GlobalInfo {
    if (self.program_index.get(.global, author.id)) |g| return g;
    if (author.raw == .const_decl) {
        if (self.followAliasChain(author)) |terminal| {
            if (terminal.id != author.id) return authorGlobal(self, terminal);
        }
    }
    if (self.comptime_phase == null or author.raw != .const_decl) return null;
    const cd = author.raw.const_decl;
    if (cd.value.data != .comptime_expr) return null;
    var reentry = Lowering.FnBodyReentry.enterCached(self);
    defer reentry.restore();
    self.scope = null;
    self.setAuthorContext(author.id);
    self.enterTypeView(null);
    self.lowerComptimeGlobal(author.id, cd);
    return self.program_index.get(.global, author.id);
}

/// Exact slot type for a selected global author. For an annotated `var_decl`,
/// re-resolves the type annotation in the author's declaration environment so
/// a stale TypeId in the process-wide global index cannot substitute a
/// same-display-name type from another module.
pub fn selectedGlobalType(self: *Lowering, author: resolver_mod.RawAuthor, gi: program_index_mod.GlobalInfo) TypeId {
    if (author.raw == .var_decl) {
        if (author.raw.var_decl.type_annotation) |annotation| {
            if (annotation.data != .array_type_expr or annotation.data.array_type_expr.length != null) {
                const exact_ty = self.resolveTypeInEnvironment(self.program_index.declaration(author.id).environment, annotation);
                if (exact_ty != .unresolved) return exact_ty;
            }
        }
    }
    return gi.ty;
}

/// The global `name` reads: a registered one, else the one a compile-time read
/// registers for the `@run` constant `name` selects, or one reached through a
/// const alias (`alias :: ns.global`).
pub fn lookupGlobal(self: *Lowering, name: []const u8) ?program_index_mod.GlobalInfo {
    if (self.program_index.lookup(.global, name)) |g| return g;
    if (self.program_index.decl_table != null) {
        const from = self.current_source_file orelse self.main_file orelse return null;
        if (self.environmentForSource(from) != null) {
            return switch (self.selectGlobalAuthor(name)) {
                .resolved => |g| g,
                .not_a_global, .ambiguous, .not_visible, .untracked => null,
            };
        }
    }
    return null;
}

/// `resolveGlobalRef` without its diagnostics — the global a bare name reads,
/// or null when no single author answers. Typing consumes this so it can never
/// name a global the call path refuses, and never double-reports the refusal.
pub fn globalValueRef(self: *Lowering, name: []const u8) ?program_index_mod.GlobalInfo {
    const gi = self.lookupGlobal(name) orelse return null;
    return switch (self.selectGlobalAuthor(name)) {
        .resolved => |g| g,
        .untracked => gi,
        .not_a_global, .ambiguous, .not_visible => null,
    };
}

/// The source-aware global for a bare reference to `name`, or null when the
/// reference does not (visibly) resolve to a global — the ambiguous /
/// not-visible outcomes diagnose here and return null so the caller's
/// fall-through path runs. Sites needing custom placeholder emission use
/// `selectGlobalAuthor` directly.
pub fn resolveGlobalRef(self: *Lowering, name: []const u8, span: ?ast.Span) ?program_index_mod.GlobalInfo {
    const gi = self.lookupGlobal(name) orelse return null;
    switch (self.selectGlobalAuthor(name)) {
        .resolved => |g| return g,
        .not_a_global => return null,
        .ambiguous => {
            if (self.diagnostics) |d|
                d.addFmt(.err, span, "'{s}' is ambiguous: it is declared in multiple flat-imported modules; qualify the reference or remove the duplicate import", .{name});
            return null;
        },
        .not_visible => {
            if (self.diagnostics) |d|
                d.addFmt(.err, span, "'{s}' is not visible; @import the module that declares it", .{name});
            return null;
        },
        .untracked => return gi,
    }
}

/// True when ANY module's raw-decl index carries `name` — distinguishes a
/// user-authored-but-not-visible name from a compiler-synthesized one.
fn anyRawAuthor(self: *Lowering, name: []const u8) bool {
    const decls = self.program_index.decl_table orelse return false;
    var claims = decls.claimsOf(name);
    while (claims.next()) |claim| {
        const info = decls.get(claim.id);
        if (info.ref != null and info.visibility == .public) return true;
    }
    return false;
}

/// A const's value is its declaration's own code: it resolves in the author's
/// environment and under no generic substitution of the reader's.
const ConstEnvironmentPin = struct {
    lowering: *Lowering,
    saved: Lowering.LexicalContext,
    use_site: UseSiteValues,
    substitution: Lowering.SubstitutionPin,

    /// The use site's value bindings, each of which hides a same-named module
    /// alias, and the global it initializes.
    const UseSiteValues = struct {
        global_initializer: ?*const ast.VarDecl,
        scope: ?*Scope,
        range_cursor: ?*const lower.RangeCursor,
        comptime_param_nodes: ?std.StringHashMap(ComptimeArgument),
        comptime_value_ref_bindings: ?std.StringHashMap(Ref),
        pack_arg_nodes: ?std.StringHashMap([]const *const Node),
        pack_param_count: ?std.StringHashMap(u32),
        pack_arg_types: ?std.StringHashMap([]const TypeId),

        fn take(l: *Lowering) UseSiteValues {
            var values: UseSiteValues = undefined;
            inline for (std.meta.fields(UseSiteValues)) |f| {
                @field(values, f.name) = @field(l, f.name);
                @field(l, f.name) = null;
            }
            return values;
        }

        fn restore(values: UseSiteValues, l: *Lowering) void {
            inline for (std.meta.fields(UseSiteValues)) |f| @field(l, f.name) = @field(values, f.name);
        }
    };

    pub fn unpin(self: ConstEnvironmentPin) void {
        self.lowering.restoreLexicalContext(self.saved);
        self.substitution.restore();
        self.use_site.restore(self.lowering);
    }
};

/// A pinned constant sees its declaring environment, its writer's
/// substitution, and none of the use site's values.
pub fn pinConstEnvironment(self: *Lowering, environment: ?@import("../../imports.zig").EnvironmentId, substitution: lower.DeclSubstitution) ConstEnvironmentPin {
    const saved = self.lexicalContext();
    const use_site: ConstEnvironmentPin.UseSiteValues = .take(self);
    if (environment) |env| self.setCurrentEnvironment(env);
    return .{ .lowering = self, .saved = saved, .use_site = use_site, .substitution = .enter(self, substitution) };
}

pub fn pinConstValue(self: *Lowering, node: *const Node, environment: ?@import("../../imports.zig").EnvironmentId) ConstEnvironmentPin {
    const pin = self.pinConstEnvironment(environment, .{ .bindings = .{ .own = null }, .local_types = self.writerTypes(node), .locals = .hidden });
    if (node.lexical_block != null) self.setDeclarationContext(node);
    return pin;
}

/// Fold integral compile-time floats into integer initializers and diagnose
/// non-integral constants. Null leaves nonconstant expressions and other
/// type pairs to ordinary lowering and coercion.
pub fn foldComptimeFloatInit(self: *Lowering, node: *const Node, dst: TypeId) ?Ref {
    if (!self.isIntEx(dst)) return null;
    const author = Lowering.AuthorScope.enter(self, node);
    defer author.leave();
    const default_substitution: ?Lowering.SubstitutionPin = if (self.authored_call_defaults.get(node)) |dflt| .enter(self, dflt.substitution) else null;
    defer if (default_substitution) |pin| pin.restore();
    // PURE & side-effect-free, so it runs FIRST: a runtime / non-comptime /
    // non-numeric node — incl. a `$pack[i]` index expression — folds to null
    // and is left to the normal path untouched. (Calling `inferExprType` on
    // a pack-index value before this guard would spuriously resolve the
    // enclosing pack type outside an active binding.)
    const ctx = lower.ValueFoldCtx{ .lowering = self };
    const fv = program_index_mod.evalConstFloatExpr(node, ctx) orelse return null;
    // Only a FLOAT-flavored initializer narrows here; a plain comptime int
    // (`5`, `M + 2`) is left to the normal integer path. Safe to infer now —
    // `evalConstFloatExpr` only succeeds for literal / const-arithmetic
    // nodes, never an unbound pack index. `inferExprType` is the primary
    // signal, but it reads a const's DECLARED type — which is a placeholder
    // `i64` for an untyped float-EXPRESSION const (`ME :: 4.0 + 1.0`), so
    // `ME / 2` would look like integer division; `isFloatValuedExpr` (judging
    // by VALUE) catches that case so it narrows under the unified rule too.
    if (!isFloat(self.inferExprType(node)) and !program_index_mod.isFloatValuedExpr(node, ctx)) return null;
    return self.builder.constInt(self.foldIntegralFloat(fv, dst, node.span) orelse 0, dst);
}
