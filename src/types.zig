const std = @import("std");
const ast = @import("ast.zig");
const ir_types = @import("ir/types.zig");
const Node = ast.Node;

/// Editor-indexing and parse-time name metadata — used by `src/sema.zig` (the
/// language-server symbol/type index) for navigation, completion, and hover, and
/// by `src/parser.zig` for parse-time primitive-name classification. This is NOT
/// a compiler type model: it carries no type-resolution surface (no widening,
/// convertibility, or layout). The canonical model the compiler resolves, lowers,
/// and lays out against is `TypeId` / `TypeTable` in `src/ir/types.zig`. Keep this
/// display- and classification-only; never add resolution semantics here.
pub const Type = union(enum) {
    // Variable-width integers (1–64 bits)
    signed: u8,
    unsigned: u8,
    // Fixed-width floats
    f32,
    f64,
    // Other
    void_type,
    boolean,
    string_type,
    enum_type: []const u8,
    struct_type: []const u8,
    struct_instance: *const StructInstance,
    union_type: []const u8,
    array_type: ArrayTypeInfo,
    slice_type: SliceTypeInfo,
    pointer_type: PointerTypeInfo,
    many_pointer_type: ManyPointerTypeInfo,
    vector_type: VectorTypeInfo,
    function_type: FunctionTypeInfo,
    closure_type: ClosureTypeInfo,
    any_type,
    usize_type,
    isize_type,
    optional_type: OptionalTypeInfo,
    meta_type: MetaTypeInfo,
    tuple_type: TupleTypeInfo,
    error_type: []const u8,
    /// Type resolution failed (sema couldn't infer/resolve). A dedicated
    /// sentinel — never a legitimate type — so callers can't mistake it for a
    /// real result the way a fabricated `s(64)` would be. Mirrors
    /// `ir.TypeId.unresolved`.
    unresolved,

    /// `is_raw` records whether the inner type-name came from a backtick raw
    /// reference (`` `i32 ``) or an already-resolved user type. It is the
    /// `skip_builtin` the resolver MUST pass when re-resolving the stored inner
    /// name — without it `resolveTypeNameStr` would reclassify a user type
    /// named `i32` as the builtin int, diverging from codegen. The field is
    /// REQUIRED (no default) so a construction site cannot silently drop it.
    pub const SliceTypeInfo = struct {
        element_name: []const u8,
        is_raw: bool,
        sentinel: ?i64 = null,
    };

    pub const PointerTypeInfo = struct {
        pointee: ?*const Type = null,
        pointee_name: []const u8,
        is_raw: bool,
    };

    pub const ManyPointerTypeInfo = struct {
        element_name: []const u8,
        is_raw: bool,
        sentinel: ?i64 = null,
    };

    pub const FunctionTypeInfo = struct {
        param_types: []const Type,
        return_type: *const Type,
        /// The convention exactly as written — `.default` when the annotation
        /// carries no `@abi(...)`. Two signatures that differ only here are
        /// different types, so hover and completion must keep them apart.
        abi: ast.ABI,
        /// The parameter list ends in a `...` C-variadic tail, whose fixed
        /// count is `param_types.len`.
        is_c_variadic: bool,
    };

    pub const ClosureTypeInfo = struct {
        param_types: []const Type,
        return_type: *const Type,
    };

    pub const ArrayTypeInfo = struct {
        element_name: []const u8,
        /// null = the dimension could not be folded to a compile-time integer
        /// by the editor index (an identifier const it couldn't resolve, or a
        /// non-const expression). Explicit "unknown" rather than a fabricated
        /// concrete length — this is hover/metadata, not codegen.
        length: ?u32,
        is_raw: bool,
        sentinel: ?i64 = null,
    };

    pub const VectorTypeInfo = struct {
        element_name: []const u8,
        length: u32,
    };

    pub const OptionalTypeInfo = struct {
        child_name: []const u8,
        is_raw: bool,
    };

    pub const MetaTypeInfo = struct {
        name: []const u8,
    };

    pub const TupleTypeInfo = struct {
        field_names: ?[]const []const u8, // null for positional tuples
        field_types: []const Type,
    };

    pub fn failableSuccess(self: Type) ?Type {
        if (self == .error_type) return .void_type;
        if (self != .tuple_type) return null;
        const fields = self.tuple_type.field_types;
        if (fields.len == 0 or fields[fields.len - 1] != .error_type) return null;
        if (fields.len == 2) return fields[0];
        return .{ .tuple_type = .{
            .field_types = fields[0 .. fields.len - 1],
            .field_names = if (self.tuple_type.field_names) |names| names[0 .. names.len - 1] else null,
        } };
    }

    // Convenience constructors
    pub fn s(width: u8) Type {
        return .{ .signed = width };
    }

    pub fn u(width: u8) Type {
        return .{ .unsigned = width };
    }

    pub const StructInstance = struct {
        name: []const u8,
        key: @import("editor_index.zig").InstanceKey,
        field_names: []const []const u8,
        field_types: []const Type,
    };

    pub fn fromName(name: []const u8) ?Type {
        if (name.len == 0) return null;
        if (ir_types.lookupIntAlias(name)) |layout| {
            return if (layout.signed) Type.s(layout.width) else Type.u(layout.width);
        }
        return switch (name[0]) {
            's' => if (std.mem.eql(u8, name, "string")) .string_type else null,
            'u' => if (std.mem.eql(u8, name, "usize")) .usize_type else null,
            'i' => if (std.mem.eql(u8, name, "isize")) .isize_type else null,
            'b' => if (std.mem.eql(u8, name, "bool")) .boolean else null,
            'f' => {
                if (std.mem.eql(u8, name, "f32")) return .f32;
                if (std.mem.eql(u8, name, "f64")) return .f64;
                return null;
            },
            '?' => if (name.len >= 2) .{ .optional_type = .{ .child_name = name[1..], .is_raw = false } } else null,
            'a' => if (std.mem.eql(u8, name, "any")) .any_type else null,
            'v' => if (std.mem.eql(u8, name, "void")) .void_type else null,
            '[' => {
                const end = std.mem.indexOfScalar(u8, name, ']') orelse return null;
                if (end + 1 == name.len) return null;
                const element = name[end + 1 ..];
                var parts = std.mem.splitScalar(u8, name[1..end], ':');
                const shape = parts.next().?;
                const sentinel: ?i64 = if (parts.next()) |value| std.fmt.parseInt(i64, value, 10) catch return null else null;
                if (parts.next() != null) return null;
                if (std.mem.eql(u8, shape, "*")) return .{ .many_pointer_type = .{ .element_name = element, .is_raw = false, .sentinel = sentinel } };
                if (shape.len == 0) return .{ .slice_type = .{ .element_name = element, .is_raw = false, .sentinel = sentinel } };
                const length: ?u32 = if (std.mem.eql(u8, shape, "_")) null else std.fmt.parseInt(u32, shape, 10) catch return null;
                return .{ .array_type = .{ .element_name = element, .length = length, .is_raw = false, .sentinel = sentinel } };
            },
            '*' => if (name.len >= 2) .{ .pointer_type = .{ .pointee_name = name[1..], .is_raw = false } } else null,
            '@' => {
                // @Vector(N,T)
                if (name.len >= 11 and std.mem.startsWith(u8, name, "@Vector(") and name[name.len - 1] == ')') {
                    const inner = name[8 .. name.len - 1];
                    if (std.mem.indexOfScalar(u8, inner, ',')) |comma| {
                        const length = std.fmt.parseInt(u32, inner[0..comma], 10) catch return null;
                        const elem_name = inner[comma + 1 ..];
                        if (elem_name.len > 0) {
                            return .{ .vector_type = .{ .element_name = elem_name, .length = length } };
                        }
                    }
                }
                return null;
            },
            else => null,
        };
    }

    /// Returns the canonical type name for this type, or null for complex types.
    /// Used for looking up impl methods on non-struct types (e.g., i32.eq).
    pub fn toName(self: Type) ?[]const u8 {
        return switch (self) {
            .signed => |w| switch (w) {
                8 => "i8",
                16 => "i16",
                32 => "i32",
                64 => "i64",
                else => null,
            },
            .unsigned => |w| switch (w) {
                8 => "u8",
                16 => "u16",
                32 => "u32",
                64 => "u64",
                else => null,
            },
            .f32 => "f32",
            .f64 => "f64",
            .boolean => "bool",
            .string_type => "string",
            .void_type => "void",
            .usize_type => "usize",
            .isize_type => "isize",
            .struct_type => |n| n,
            .struct_instance => |i| i.name,
            .enum_type => |n| n,
            .union_type => |n| n,
            else => null,
        };
    }

    pub fn fromTypeExpr(node: *Node) ?Type {
        if (node.data != .type_expr) return null;
        // A backtick raw type reference (`` `i32 ``) is the LITERAL name used as
        // a type — it must skip this builtin/reserved classifier and resolve
        // through user-defined types only, mirroring the codegen-
        // side `resolveNamed`'s `skip_builtin`. Returning null lets the sema
        // callers fall through to their struct/enum/alias registry lookup.
        if (node.data.type_expr.is_raw) return null;
        return fromName(node.data.type_expr.name);
    }

    pub fn isStruct(self: Type) bool {
        return switch (self) {
            .struct_type, .struct_instance => true,
            else => false,
        };
    }

    pub fn isOptional(self: Type) bool {
        return switch (self) {
            .optional_type => true,
            else => false,
        };
    }

    pub fn isSlice(self: Type) bool {
        return switch (self) {
            .slice_type => true,
            else => false,
        };
    }

    pub fn isPointer(self: Type) bool {
        return switch (self) {
            .pointer_type => true,
            else => false,
        };
    }

    pub fn isManyPointer(self: Type) bool {
        return switch (self) {
            .many_pointer_type => true,
            else => false,
        };
    }

    pub fn isArray(self: Type) bool {
        return switch (self) {
            .array_type => true,
            else => false,
        };
    }

    fn fmtAlloc(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ![]const u8 {
        var buf: [128]u8 = undefined;
        const result = std.fmt.bufPrint(&buf, fmt, args) catch
            return try std.fmt.allocPrint(allocator, fmt, args);
        return try allocator.dupe(u8, result);
    }

    /// Format type name for mangling and display (e.g. "i32", "u8", "f64")
    pub fn displayName(self: Type, allocator: std.mem.Allocator) ![]const u8 {
        return switch (self) {
            .signed => |w| {
                if (w != 8 and w != 16 and w != 32 and w != 64)
                    return fmtAlloc(allocator, "@int({d}, .signed)", .{w});
                var buf: [4]u8 = undefined;
                const result = std.fmt.bufPrint(&buf, "i{d}", .{w}) catch unreachable;
                return try allocator.dupe(u8, result);
            },
            .unsigned => |w| {
                if (w != 8 and w != 16 and w != 32 and w != 64)
                    return fmtAlloc(allocator, "@int({d}, .unsigned)", .{w});
                var buf: [4]u8 = undefined;
                const result = std.fmt.bufPrint(&buf, "u{d}", .{w}) catch unreachable;
                return try allocator.dupe(u8, result);
            },
            .f32 => "f32",
            .f64 => "f64",
            .boolean => "bool",
            .string_type => "string",
            .void_type => "void",
            .any_type => "any",
            .usize_type => "usize",
            .isize_type => "isize",
            .unresolved => "<unresolved>",
            .error_type => |name| fmtAlloc(allocator, "!{s}", .{name}),
            .enum_type => |name| name,
            .struct_type => |name| name,
            .struct_instance => |i| i.name,
            .union_type => |name| name,
            .slice_type => |info| {
                if (info.sentinel) |x| return fmtAlloc(allocator, "[:{d}]{s}", .{ x, info.element_name });
                return fmtAlloc(allocator, "[]{s}", .{info.element_name});
            },
            .pointer_type => |info| return fmtAlloc(allocator, "*{s}", .{info.pointee_name}),
            .many_pointer_type => |info| {
                if (info.sentinel) |x| return fmtAlloc(allocator, "[*:{d}]{s}", .{ x, info.element_name });
                return fmtAlloc(allocator, "[*]{s}", .{info.element_name});
            },
            .array_type => |info| {
                const n = info.length orelse {
                    if (info.sentinel) |x| return fmtAlloc(allocator, "[_:{d}]{s}", .{ x, info.element_name });
                    return fmtAlloc(allocator, "[_]{s}", .{info.element_name});
                };
                if (info.sentinel) |x| return fmtAlloc(allocator, "[{d}:{d}]{s}", .{ n, x, info.element_name });
                return fmtAlloc(allocator, "[{d}]{s}", .{ n, info.element_name });
            },
            .vector_type => |info| return fmtAlloc(allocator, "@Vector({d},{s})", .{ info.length, info.element_name }),
            .function_type => |info| {
                var buf = std.ArrayList(u8).empty;
                try buf.append(allocator, '(');
                for (info.param_types, 0..) |pt, i| {
                    if (i > 0) try buf.appendSlice(allocator, ", ");
                    try buf.appendSlice(allocator, try pt.displayName(allocator));
                }
                if (info.is_c_variadic) {
                    if (info.param_types.len > 0) try buf.appendSlice(allocator, ", ");
                    try buf.appendSlice(allocator, "...");
                }
                try buf.append(allocator, ')');
                if (!std.meta.eql(info.return_type.*, Type.void_type)) {
                    try buf.appendSlice(allocator, " -> ");
                    try buf.appendSlice(allocator, try info.return_type.displayName(allocator));
                }
                switch (info.abi) {
                    .default => {},
                    .c => try buf.appendSlice(allocator, " @abi(.c)"),
                    .win64 => try buf.appendSlice(allocator, " @abi(.win64)"),
                    .naked => try buf.appendSlice(allocator, " @abi(.naked)"),
                }
                return try buf.toOwnedSlice(allocator);
            },
            .closure_type => |info| {
                var buf = std.ArrayList(u8).empty;
                try buf.appendSlice(allocator, "Closure(");
                for (info.param_types, 0..) |pt, i| {
                    if (i > 0) try buf.appendSlice(allocator, ", ");
                    try buf.appendSlice(allocator, try pt.displayName(allocator));
                }
                try buf.append(allocator, ')');
                if (!std.meta.eql(info.return_type.*, Type.void_type)) {
                    try buf.appendSlice(allocator, " -> ");
                    try buf.appendSlice(allocator, try info.return_type.displayName(allocator));
                }
                return try buf.toOwnedSlice(allocator);
            },
            .optional_type => |info| return fmtAlloc(allocator, "?{s}", .{info.child_name}),
            .meta_type => |info| info.name,
            .tuple_type => |info| {
                var buf = std.ArrayList(u8).empty;
                try buf.append(allocator, '(');
                for (info.field_types, 0..) |ft, i| {
                    if (i > 0) try buf.appendSlice(allocator, ", ");
                    if (info.field_names) |names| {
                        try buf.appendSlice(allocator, names[i]);
                        try buf.appendSlice(allocator, ": ");
                    }
                    try buf.appendSlice(allocator, try ft.displayName(allocator));
                }
                try buf.append(allocator, ')');
                return try buf.toOwnedSlice(allocator);
            },
        };
    }
};
