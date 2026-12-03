const std = @import("std");
const corpus_paths = @import("corpus_paths");

// Io.Threaded defaults to an empty environment. Pass host environ so child sx finds PATH and cc.
fn currentEnviron() std.process.Environ {
    const raw: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    return .{ .block = .{ .slice = std.mem.span(raw) } };
}

var g_threaded: ?std.Io.Threaded = null;
fn testIo() std.Io {
    if (g_threaded == null) {
        g_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{ .environ = currentEnviron() });
    }
    return g_threaded.?.io();
}

fn buildReport(a: std.mem.Allocator, io: std.Io, repo_root: []const u8, out_bin: []const u8) !void {
    const src = try std.fs.path.join(a, &.{ repo_root, "bench", "report.sx" });
    const r = try std.process.run(a, io, .{
        .argv = &.{ corpus_paths.sx_exe, "build", src, "-o", out_bin },
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
}

fn expectMissingShape(
    a: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    dir: []const u8,
    bin: []const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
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
    const codec_path = try std.fs.path.join(a, &.{ dir, "missing-shape-codec.jsonl" });
    try cwd.writeFile(io, .{ .sub_path = codec_path, .data = filtered.items });

    const board_run = try std.process.run(a, io, .{ .argv = &.{ bin, "--board", "codec", codec_path } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, board_run.term);
    try std.testing.expectEqualStrings("", board_run.stdout);
    try std.testing.expect(std.mem.indexOf(u8, board_run.stderr, "no lines for shape large") != null);
}

fn stripKeyFromMatchingLines(
    a: std.mem.Allocator,
    src: []const u8,
    match_sub: []const u8,
    key_prefix: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, src, '\n');
    var matched: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.indexOf(u8, line, match_sub) != null) {
            const start = std.mem.indexOf(u8, line, key_prefix) orelse return error.KeyNotFound;
            const end = std.mem.indexOfAnyPos(u8, line, start + key_prefix.len, ",}") orelse return error.KeyNotFound;
            if (line[end] == ',') {
                try out.appendSlice(a, line[0..start]);
                try out.appendSlice(a, line[end + 1 ..]);
            } else if (start > 0 and line[start - 1] == ',') {
                try out.appendSlice(a, line[0 .. start - 1]);
                try out.appendSlice(a, line[end..]);
            } else {
                try out.appendSlice(a, line[0..start]);
                try out.appendSlice(a, line[end..]);
            }
            matched += 1;
        } else {
            try out.appendSlice(a, line);
        }
        try out.append(a, '\n');
    }
    try std.testing.expect(matched > 0);
    return out.items;
}

fn expectInvalidCores(
    a: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    dir: []const u8,
    bin: []const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
    const call_src = try cwd.readFileAlloc(
        io,
        try std.fs.path.join(a, &.{ repo_root, "bench", "grpc", "results", "call.jsonl" }),
        a,
        .unlimited,
    );
    const bad_call = try std.mem.replaceOwned(u8, a, call_src, "\"cores\":\"4\"", "\"cores\":\"four\"");
    const call_path = try std.fs.path.join(a, &.{ dir, "invalid-cores-call.jsonl" });
    try cwd.writeFile(io, .{ .sub_path = call_path, .data = bad_call });
    const codec_path = try std.fs.path.join(a, &.{ repo_root, "bench", "grpc", "results", "codec.jsonl" });

    const r = try std.process.run(a, io, .{ .argv = &.{ bin, codec_path, call_path } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, "invalid cores 'four'") != null);
}

fn expectMissingKeys(
    a: std.mem.Allocator,
    io: std.Io,
    repo_root: []const u8,
    dir: []const u8,
    bin: []const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
    const codec_orig = try std.fs.path.join(a, &.{ repo_root, "bench", "grpc", "results", "codec.jsonl" });
    const call_orig = try std.fs.path.join(a, &.{ repo_root, "bench", "grpc", "results", "call.jsonl" });

    const codec_src = try cwd.readFileAlloc(io, codec_orig, a, .unlimited);
    const bad_codec = try stripKeyFromMatchingLines(a, codec_src, "\"impl\":\"sx\",\"shape\":\"small\",\"op\":\"decode\"", "\"ns\":");
    const codec_path = try std.fs.path.join(a, &.{ dir, "missing-key-codec.jsonl" });
    try cwd.writeFile(io, .{ .sub_path = codec_path, .data = bad_codec });

    const codec_table = try std.process.run(a, io, .{ .argv = &.{ bin, codec_path, call_orig } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, codec_table.term);
    try std.testing.expectEqualStrings("", codec_table.stdout);
    try std.testing.expect(std.mem.indexOf(u8, codec_table.stderr, "missing ns") != null);

    const clients_src = try cwd.readFileAlloc(
        io,
        try std.fs.path.join(a, &.{ repo_root, "bench", "grpc", "results", "call-clients.jsonl" }),
        a,
        .unlimited,
    );
    const bad_clients = try stripKeyFromMatchingLines(a, clients_src, "\"client\":\"sx\"", "\"client_hwm_kb\":");
    const clients_path = try std.fs.path.join(a, &.{ dir, "missing-key-clients.jsonl" });
    try cwd.writeFile(io, .{ .sub_path = clients_path, .data = bad_clients });

    const clients_run = try std.process.run(a, io, .{ .argv = &.{ bin, "--clients", clients_path } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, clients_run.term);
    try std.testing.expectEqualStrings("", clients_run.stdout);
    try std.testing.expect(std.mem.indexOf(u8, clients_run.stderr, "missing client_hwm_kb") != null);
}

fn expectBlankLineNumbers(
    a: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    bin: []const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
    const http_path = try std.fs.path.join(a, &.{ dir, "blank2.jsonl" });
    try cwd.writeFile(io, .{
        .sub_path = http_path,
        .data = "\n\n{\"date\":\"2026-07-02\",\"cpu\":\"Apple M5 Max\",\"run\":\"fiber handler model\",\"scenario\":\"inline plain\"}\n",
    });

    const r = try std.process.run(a, io, .{ .argv = &.{ bin, "--board", "http", http_path } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expectEqualStrings("", r.stdout);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, ":3: missing requests_per_s") != null);
}

test "bench/report.sx rejects missing shapes, invalid cores, missing keys, and counts blank lines in error line numbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir).?;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    const bin = try std.fs.path.join(a, &.{ dir, "report" });
    try buildReport(a, io, repo_root, bin);

    try expectMissingShape(a, io, repo_root, dir, bin);
    try expectInvalidCores(a, io, repo_root, dir, bin);
    try expectMissingKeys(a, io, repo_root, dir, bin);
    try expectBlankLineNumbers(a, io, dir, bin);
}
