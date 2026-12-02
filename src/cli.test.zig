const std = @import("std");
const build_options = @import("build_options");
const corpus_paths = @import("corpus_paths");

var g_threaded: ?std.Io.Threaded = null;
fn testIo() std.Io {
    if (g_threaded == null) g_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    return g_threaded.?.io();
}

fn runSx(a: std.mem.Allocator, args: []const []const u8) !std.process.RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, corpus_paths.sx_exe);
    try argv.appendSlice(a, args);
    return std.process.run(a, testIo(), .{ .argv = argv.items });
}

test "an unknown flag exits 1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try runSx(arena.allocator(), &.{ "build", "cli-error.sx", "--not-a-real-flag" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expectEqualStrings("error: unknown flag '--not-a-real-flag'\n", r.stderr);
}

test "an unknown command prints usage and exits 1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try runSx(arena.allocator(), &.{ "biuld", "cli-error.sx" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expect(std.mem.startsWith(u8, r.stderr, "Usage: sx "));
}

test "sx without arguments prints usage and exits 0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try runSx(arena.allocator(), &.{});
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    try std.testing.expect(std.mem.startsWith(u8, r.stderr, "Usage: sx "));
}

test "--version and -V print the compiler version to stdout and exit 0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const expected = "sx " ++ build_options.version ++ "\n";
    for ([_][]const u8{ "--version", "-V" }) |flag| {
        const r = try runSx(arena.allocator(), &.{flag});
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
        try std.testing.expectEqualStrings(expected, r.stdout);
        try std.testing.expectEqualStrings("", r.stderr);
    }
}

test "a symlinked sx finds its sibling library outside the repository" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.symLink(io, corpus_paths.sx_exe, "bin/sx", .{});
    try tmp.dir.writeFile(io, .{
        .sub_path = "sample.sx",
        .data = "@import \"modules/std.sx\";\nmain :: () { print(\"ok\\n\"); }\n",
    });

    const link_sx = try std.fs.path.join(a, &.{ abs_tmp, "bin", "sx" });
    const r = try std.process.run(a, io, .{
        .argv = &.{ link_sx, "run", "sample.sx" },
        .cwd = .{ .path = abs_tmp },
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    try std.testing.expectEqualStrings("ok\n", r.stdout);
}

test "--uses-non-exempt-encryption writes ITSAppUsesNonExemptEncryption into the bundle's Info.plist" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    const dir = try std.fs.path.join(a, &.{ std.fs.path.dirname(corpus_paths.examples_dir).?, ".sx-tmp", "cli-uses-non-exempt-encryption" });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, dir) catch {};
    const src = try std.fs.path.join(a, &.{ dir, "main.sx" });
    try cwd.writeFile(io, .{ .sub_path = src, .data = "@import \"modules/std.sx\";\n\nmain :: () {}\n" });
    const app = try std.fs.path.join(a, &.{ dir, "Probe.app" });
    const r = try runSx(a, &.{ "build", src, "-o", try std.fs.path.join(a, &.{ dir, "Probe" }), "--bundle", app, "--bundle-id", "co.example.probe", "--uses-non-exempt-encryption", "false" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    const plist = try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ app, "Contents", "Info.plist" }), a, .unlimited);
    try std.testing.expect(std.mem.indexOf(u8, plist, "<key>ITSAppUsesNonExemptEncryption</key>\n    <false/>") != null);
}

test "a call of an @intrinsic of another architecture than the target's is an error at the call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    // SSE2 is in every x86-64 CPU, so the declaration needs no `@cpu.require`.
    try tmp.dir.createDirPath(io, "lib/modules/std/arch");
    try tmp.dir.writeFile(io, .{
        .sub_path = "lib/modules/std/arch/probe.sx",
        .data = "probe :: scope {\n    madd :: (a: @Vector(8, i16), b: @Vector(8, i16)) -> @Vector(4, i32) @intrinsic(\"llvm.x86.sse2.pmadd.wd\");\n}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main.sx",
        .data = "@import \"modules/std.sx\";\n@import \"modules/std/arch/probe.sx\";\n\nmain :: () {\n    a : @Vector(8, i16) = .[1, 2, 3, 4, 5, 6, 7, 8];\n    print(\"{}\\n\", probe.madd(a, a)[0]);\n}\n",
    });

    var env = std.process.Environ.Map.init(a);
    try env.put("SX_STDLIB_PATH", try std.fs.path.join(a, &.{ abs_tmp, "lib" }));
    const r = try std.process.run(a, io, .{
        .argv = &.{ corpus_paths.sx_exe, "build", "main.sx", "--target", "aarch64-linux-gnu", "-o", "main" },
        .cwd = .{ .path = abs_tmp },
        .environ_map = &env,
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, "'llvm.x86.sse2.pmadd.wd' is an intrinsic of 'x86', and the target is not") != null);
}
