const std = @import("std");
const imports = @import("../imports.zig");
const types = @import("types.zig");
const ast = @import("../ast.zig");

pub const Argument = union(enum) {
    type_id: types.TypeId,
    integer: i64,
    character: i64,
    boolean: bool,
    float_bits: u64,
    string: []const u8,
    /// A literal tree other than a scalar or a string, as its rendering.
    tree: []const u8,
    pack: []const types.TypeId,
    binding: struct { name: []const u8, ty: types.TypeId },
    integer_binding: struct { name: []const u8, value: i64 },
    /// A comptime argument with no value at compile time.
    runtime,

    pub fn literal(node: *const ast.Node) ?Argument {
        return switch (node.data) {
            .int_literal => |v| .{ .integer = v.value },
            .char_literal => |v| .{ .character = v.value },
            .bool_literal => |v| .{ .boolean = v.value },
            .float_literal => |v| .{ .float_bits = @bitCast(v.value) },
            .string_literal => |v| .{ .string = v.raw },
            else => null,
        };
    }
};

pub const Key = struct {
    declaration: imports.DeclId,
    arguments: []const Argument,

    pub const Context = struct {
        pub fn hash(_: Context, key: Key) u64 {
            var h = std.hash.Wyhash.init(0);
            std.hash.autoHash(&h, key.declaration);
            std.hash.autoHashStrat(&h, key.arguments, .DeepRecursive);
            return h.final();
        }

        pub fn eql(_: Context, a: Key, b: Key) bool {
            return a.declaration == b.declaration and argumentsEql(a.arguments, b.arguments);
        }
    };
};

pub fn argumentsEql(a: []const Argument, b: []const Argument) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (std.meta.activeTag(x) != std.meta.activeTag(y)) return false;
        const equal = switch (x) {
            .string => |v| std.mem.eql(u8, v, y.string),
            .tree => |v| std.mem.eql(u8, v, y.tree),
            .pack => |v| std.mem.eql(types.TypeId, v, y.pack),
            .binding => |v| v.ty == y.binding.ty and std.mem.eql(u8, v.name, y.binding.name),
            .integer_binding => |v| v.value == y.integer_binding.value and std.mem.eql(u8, v.name, y.integer_binding.name),
            .runtime => true,
            inline else => |v, tag| v == @field(y, @tagName(tag)),
        };
        if (!equal) return false;
    }
    return true;
}

pub fn Cache(comptime Value: type) type {
    return std.HashMap(Key, Value, Key.Context, std.hash_map.default_max_load_percentage);
}

pub fn appendBindings(alloc: std.mem.Allocator, arguments: *std.ArrayList(Argument), bindings: *const std.StringHashMap(types.TypeId)) void {
    const start = arguments.items.len;
    arguments.ensureUnusedCapacity(alloc, bindings.count()) catch @panic("out of memory");
    var it = bindings.iterator();
    while (it.next()) |entry| arguments.appendAssumeCapacity(.{ .binding = .{ .name = entry.key_ptr.*, .ty = entry.value_ptr.* } });
    if (bindings.count() > 1) std.mem.sort(Argument, arguments.items[start..], {}, bindingLessThan);
}

fn bindingLessThan(_: void, a: Argument, b: Argument) bool {
    return lessThan({}, a.binding.name, b.binding.name);
}

pub fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn ownKey(alloc: std.mem.Allocator, key: Key) Key {
    return .{ .declaration = key.declaration, .arguments = ownArguments(alloc, key.arguments) };
}

pub fn ownArguments(alloc: std.mem.Allocator, arguments: []const Argument) []const Argument {
    const args = alloc.dupe(Argument, arguments) catch @panic("out of memory");
    for (args) |*arg| switch (arg.*) {
        .string => |s| arg.string = alloc.dupe(u8, s) catch @panic("out of memory"),
        .tree => |s| arg.tree = alloc.dupe(u8, s) catch @panic("out of memory"),
        .pack => |p| arg.pack = alloc.dupe(types.TypeId, p) catch @panic("out of memory"),
        .binding => |*b| b.name = alloc.dupe(u8, b.name) catch @panic("out of memory"),
        .integer_binding => |*b| b.name = alloc.dupe(u8, b.name) catch @panic("out of memory"),
        else => {},
    };
    return args;
}
