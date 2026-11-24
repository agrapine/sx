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

test "bench/report.sx exits 1 when a required JSONL key is absent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    const repo_root = std.fs.path.dirname(corpus_paths.examples_dir).?;
    const dir = try std.fs.path.join(a, &.{ repo_root, ".sx-tmp", "bench-report-missing-key" });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, dir) catch {};

    const bin = try std.fs.path.join(a, &.{ dir, "report" });
    try buildReport(a, io, repo_root, bin);

    const codec_orig = try std.fs.path.join(a, &.{ repo_root, "bench", "grpc", "results", "codec.jsonl" });
    const call_orig = try std.fs.path.join(a, &.{ repo_root, "bench", "grpc", "results", "call.jsonl" });

    const codec_src = try cwd.readFileAlloc(io, codec_orig, a, .unlimited);
    const bad_codec = try stripKeyFromMatchingLines(a, codec_src, "\"impl\":\"sx\",\"shape\":\"small\",\"op\":\"decode\"", "\"ns\":");
    const codec_path = try std.fs.path.join(a, &.{ dir, "codec.jsonl" });
    try cwd.writeFile(io, .{ .sub_path = codec_path, .data = bad_codec });

    const codec_table = try std.process.run(a, io, .{ .argv = &.{ bin, codec_path, call_orig } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, codec_table.term);
    try std.testing.expectEqualStrings("", codec_table.stdout);
    try std.testing.expect(std.mem.indexOf(u8, codec_table.stderr, "missing ns") != null);

    const call_src = try cwd.readFileAlloc(io, call_orig, a, .unlimited);
    const bad_call = try stripKeyFromMatchingLines(
        a,
        call_src,
        "\"impl\":\"tonic\",\"transport\":\"h2c\",\"cores\":\"1\",\"load\":\"pingpong\",\"kind\":\"unary\"",
        "\"calls_per_s\":",
    );
    const call_path = try std.fs.path.join(a, &.{ dir, "call.jsonl" });
    try cwd.writeFile(io, .{ .sub_path = call_path, .data = bad_call });

    const call_table = try std.process.run(a, io, .{ .argv = &.{ bin, codec_orig, call_path } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, call_table.term);
    try std.testing.expectEqualStrings("", call_table.stdout);
    try std.testing.expect(std.mem.indexOf(u8, call_table.stderr, "missing calls_per_s") != null);

    const clients_src = try cwd.readFileAlloc(
        io,
        try std.fs.path.join(a, &.{ repo_root, "bench", "grpc", "results", "call-clients.jsonl" }),
        a,
        .unlimited,
    );
    const bad_clients = try stripKeyFromMatchingLines(a, clients_src, "\"client\":\"sx\"", "\"client_hwm_kb\":");
    const clients_path = try std.fs.path.join(a, &.{ dir, "call-clients.jsonl" });
    try cwd.writeFile(io, .{ .sub_path = clients_path, .data = bad_clients });

    const clients_run = try std.process.run(a, io, .{ .argv = &.{ bin, "--clients", clients_path } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, clients_run.term);
    try std.testing.expectEqualStrings("", clients_run.stdout);
    try std.testing.expect(std.mem.indexOf(u8, clients_run.stderr, "missing client_hwm_kb") != null);

    const zlib_src = try cwd.readFileAlloc(
        io,
        try std.fs.path.join(a, &.{ repo_root, "docs", "benchmarks", "compression.jsonl" }),
        a,
        .unlimited,
    );
    const bad_zlib = try stripKeyFromMatchingLines(a, zlib_src, "\"impl\":\"sx\"", "\"encode_ns\":");
    const zlib_path = try std.fs.path.join(a, &.{ dir, "compression.jsonl" });
    try cwd.writeFile(io, .{ .sub_path = zlib_path, .data = bad_zlib });

    const zlib_run = try std.process.run(a, io, .{ .argv = &.{ bin, "--board", "zlib", zlib_path } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, zlib_run.term);
    try std.testing.expectEqualStrings("", zlib_run.stdout);
    try std.testing.expect(std.mem.indexOf(u8, zlib_run.stderr, "missing encode_ns") != null);

    const http_src = try cwd.readFileAlloc(
        io,
        try std.fs.path.join(a, &.{ repo_root, "bench", "results", "httpz.jsonl" }),
        a,
        .unlimited,
    );
    const bad_http = try stripKeyFromMatchingLines(a, http_src, "\"inline plain\"", "\"requests_per_s\":");
    const http_path = try std.fs.path.join(a, &.{ dir, "httpz.jsonl" });
    try cwd.writeFile(io, .{ .sub_path = http_path, .data = bad_http });

    const http_run = try std.process.run(a, io, .{ .argv = &.{ bin, "--board", "http", http_path } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, http_run.term);
    try std.testing.expectEqualStrings("", http_run.stdout);
    try std.testing.expect(std.mem.indexOf(u8, http_run.stderr, "missing requests_per_s") != null);
}
