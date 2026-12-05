//! An entry of the `sx run --cache` object cache. A hit does not lower the
//! program, and lowering is what splices the taken branch of each
//! module-scope `inline if` into the root: the entry thus keeps, with the
//! object, what the run reads from the lowered root.

const std = @import("std");
const c_import = @import("c_import.zig");

/// What `sx run` reads from the lowered root of a program.
pub const Inputs = struct {
    /// The `@import c` units the JIT compiles and loads with the object.
    c_units: []const c_import.CImportInfo,
    /// The `@library` names the JIT loads.
    libraries: []const []const u8,
    /// The `@framework` names the JIT loads on macOS.
    frameworks: []const []const u8,
    /// The root holds a top-level `@run`, so the run prints the build-done
    /// marker before `main`.
    has_top_level_run: bool,
};

pub const Entry = struct {
    inputs: Inputs,
    object: []const u8,
};

/// The bytes of `entry`: its inputs as ZON, a NUL byte, then its object.
pub fn encode(allocator: std.mem.Allocator, entry: Entry) ![]u8 {
    var out = std.Io.Writer.Allocating.init(allocator);
    errdefer out.deinit();
    try std.zon.stringify.serialize(entry.inputs, .{ .whitespace = false }, &out.writer);
    try out.writer.writeByte(0);
    try out.writer.writeAll(entry.object);
    return out.toOwnedSlice();
}

/// The entry `bytes` hold. Its object is a slice of `bytes`.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Entry {
    const end = std.mem.indexOfScalar(u8, bytes, 0) orelse return error.NoInputs;
    const inputs = try std.zon.parse.fromSliceAlloc(Inputs, allocator, bytes[0..end :0], null, .{});
    return .{ .inputs = inputs, .object = bytes[end + 1 ..] };
}
