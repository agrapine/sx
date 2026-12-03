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

/// Whether a failable `main` built for `target_config` compiles the trace
/// runtime `sx_trace.c`.
fn compilesTraceRuntime(alloc: std.mem.Allocator, target_config: core.TargetConfig) !bool {
    const source = "Fault :: error { bad; }\n\nmain :: () -> !Fault {\n    raise .bad;\n}\n";
    var tc = target_config;
    tc.is_aot = true;
    var comp = core.Compilation.init(alloc, testIo(), "main.sx", source, tc, &.{corpus_paths.library_dir});
    defer comp.deinit();
    try comp.parse();
    try comp.resolveImports();
    var module = try comp.lowerToIR();
    defer module.deinit();
    for (comp.lowering_extra_c_sources.items) |info| {
        for (info.sources) |path| {
            if (std.mem.endsWith(u8, path, "sx_trace.c")) return true;
        }
    }
    return false;
}

test "a failable main compiles the trace runtime on a hosted target alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(try compilesTraceRuntime(a, .{ .triple = "aarch64-linux-gnu", .opt_level = .default }));
    try std.testing.expect(!try compilesTraceRuntime(a, .{ .triple = "aarch64-unknown-none-elf", .opt_level = .none }));
    try std.testing.expect(!try compilesTraceRuntime(a, .{ .triple = "aarch64-unknown-none-elf", .sox = true, .opt_level = .none }));
}
