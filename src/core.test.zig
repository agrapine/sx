const std = @import("std");
const core = @import("core.zig");
const corpus_paths = @import("corpus_paths");

var g_threaded: ?std.Io.Threaded = null;
fn testIo() std.Io {
    if (g_threaded == null) g_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    return g_threaded.?.io();
}

/// Whether lowering a program that imports the standard library and never
/// calls the stdlib build driver gives the driver a body.
fn lowersBuildDriver(alloc: std.mem.Allocator, drives_build: bool) !bool {
    const source = "@import \"modules/std.sx\";\n\nmain :: () {\n}\n";
    var comp = core.Compilation.init(alloc, testIo(), "main.sx", source, .{}, &.{corpus_paths.library_dir});
    defer comp.deinit();
    comp.drives_build = drives_build;
    try comp.parse();
    try comp.resolveImports();
    var module = try comp.lowerToIR();
    defer module.deinit();
    for (module.functions.items) |func| {
        if (std.mem.eql(u8, module.types.getString(func.name), "defaultPipeline")) {
            return func.blocks.items.len > 0;
        }
    }
    return false;
}

test "lowering forces the build driver only in a compilation that drives a build" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(!try lowersBuildDriver(arena.allocator(), false));
    try std.testing.expect(try lowersBuildDriver(arena.allocator(), true));
}
