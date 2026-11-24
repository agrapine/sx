const std = @import("std");
const corpus_paths = @import("corpus_paths");

var g_threaded: ?std.Io.Threaded = null;
fn testIo() std.Io {
    if (g_threaded == null) g_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    return g_threaded.?.io();
}

fn buildReport(a: std.mem.Allocator, io: std.Io, repo_root: []const u8, out_bin: []const u8) !void {
    const src = try std.fs.path.join(a, &.{ repo_root, "bench", "report.sx" });
    const r = try std.process.run(a, io, .{
        .argv = &.{ corpus_paths.sx_exe, "build", src, "-o", out_bin },
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
}

test "bench/report.sx exits 1 when codec.jsonl has no lines for a shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir).?;
    const dir = try std.fs.path.join(a, &.{ repo_root, ".sx-tmp", "bench-report-missing-shape" });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, dir) catch {};

    const bin = try std.fs.path.join(a, &.{ dir, "report" });
    try buildReport(a, io, repo_root, bin);

    const codec_src = try cwd.readFileAlloc(
        io,
        try std.fs.path.join(a, &.{ repo_root, "bench", "grpc", "results", "codec.jsonl" }),
        a,
        .unlimited,
    );
    var filtered: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, codec_src, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.indexOf(u8, line, "\"shape\":\"large\"") != null) continue;
        try filtered.appendSlice(a, line);
        try filtered.append(a, '\n');
    }
    const codec_path = try std.fs.path.join(a, &.{ dir, "codec.jsonl" });
    try cwd.writeFile(io, .{ .sub_path = codec_path, .data = filtered.items });
    const call_path = try std.fs.path.join(a, &.{ repo_root, "bench", "grpc", "results", "call.jsonl" });

    const table_run = try std.process.run(a, io, .{ .argv = &.{ bin, codec_path, call_path } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, table_run.term);
    try std.testing.expectEqualStrings("", table_run.stdout);
    try std.testing.expect(std.mem.indexOf(u8, table_run.stderr, "no lines for shape large") != null);

    const board_run = try std.process.run(a, io, .{ .argv = &.{ bin, "--board", "codec", codec_path } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, board_run.term);
    try std.testing.expectEqualStrings("", board_run.stdout);
    try std.testing.expect(std.mem.indexOf(u8, board_run.stderr, "no lines for shape large") != null);
}

test "bench/report.sx exits 1 when call.jsonl has a non-integer cores value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir).?;
    const dir = try std.fs.path.join(a, &.{ repo_root, ".sx-tmp", "bench-report-invalid-cores" });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, dir) catch {};

    const bin = try std.fs.path.join(a, &.{ dir, "report" });
    try buildReport(a, io, repo_root, bin);

    const call_src = try cwd.readFileAlloc(
        io,
        try std.fs.path.join(a, &.{ repo_root, "bench", "grpc", "results", "call.jsonl" }),
        a,
        .unlimited,
    );
    const bad_call = try std.mem.replaceOwned(u8, a, call_src, "\"cores\":\"4\"", "\"cores\":\"four\"");
    const call_path = try std.fs.path.join(a, &.{ dir, "call.jsonl" });
    try cwd.writeFile(io, .{ .sub_path = call_path, .data = bad_call });
    const codec_path = try std.fs.path.join(a, &.{ repo_root, "bench", "grpc", "results", "codec.jsonl" });

    const r = try std.process.run(a, io, .{ .argv = &.{ bin, codec_path, call_path } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, "invalid cores 'four'") != null);
}
