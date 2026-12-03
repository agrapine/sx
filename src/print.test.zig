const std = @import("std");
const corpus_paths = @import("corpus_paths");
const Parser = @import("parser.zig").Parser;
const print = @import("print.zig");
const ast = @import("ast.zig");
const Node = ast.Node;

var g_test_threaded: ?std.Io.Threaded = null;
fn test_io() std.Io {
    if (g_test_threaded == null) {
        g_test_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    }
    return g_test_threaded.?.io();
}

fn parse(alloc: std.mem.Allocator, source: [:0]const u8) !*Node {
    var parser = try Parser.init(alloc, source);
    return parser.parse();
}

fn printed(alloc: std.mem.Allocator, node: *const Node) ![:0]const u8 {
    var aw = std.Io.Writer.Allocating.init(alloc);
    try print.printNode(node, &aw.writer);
    return try alloc.dupeZ(u8, aw.writer.toArrayList().items);
}

/// Two trees are the same apart from where their text sits.
fn sameTree(a: *const Node, b: *const Node) bool {
    return a.visibility == b.visibility and sameValue(Node.Data, a.data, b.data);
}

fn sameValue(comptime T: type, a: T, b: T) bool {
    if (T == ast.Span or T == ?ast.Span or T == []const ast.Span) return true;
    switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .one => return if (p.child == Node) sameTree(a, b) else sameValue(p.child, a.*, b.*),
            .slice => {
                if (a.len != b.len) return false;
                for (a, b) |x, y| if (!sameValue(p.child, x, y)) return false;
                return true;
            },
            else => return a == b,
        },
        .optional => |o| {
            if (a == null or b == null) return a == null and b == null;
            return sameValue(o.child, a.?, b.?);
        },
        .@"struct" => |s| {
            inline for (s.fields) |f| {
                const position = comptime std.mem.endsWith(u8, f.name, "_start") or std.mem.endsWith(u8, f.name, "_starts");
                if (!position and !sameValue(f.type, @field(a, f.name), @field(b, f.name))) return false;
            }
            return true;
        },
        .@"union" => {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            switch (a) {
                inline else => |payload, tag| return sameValue(@TypeOf(payload), payload, @field(b, @tagName(tag))),
            }
        },
        else => return std.meta.eql(a, b),
    }
}

const max_print_workers: usize = 6;

const PrintWorkerResult = struct {
    count: usize = 0,
    failures: usize = 0,
    err: ?anyerror = null,
    log: std.Io.Writer.Allocating,
};

const PrintWorkerCtx = struct {
    paths: []const []const u8,
    next: *std.atomic.Value(usize),
    results: []PrintWorkerResult,
};

fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn roundTripWorker(ctx: *const PrintWorkerCtx, slot: usize) void {
    roundTripWorkerRun(ctx, &ctx.results[slot]) catch |err| {
        ctx.results[slot].err = err;
    };
}

fn roundTripWorkerRun(ctx: *const PrintWorkerCtx, result: *PrintWorkerResult) !void {
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var file_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer file_arena.deinit();

    while (true) {
        const idx = ctx.next.fetchAdd(1, .monotonic);
        if (idx >= ctx.paths.len) return;
        const path = ctx.paths[idx];
        defer _ = file_arena.reset(.retain_capacity);
        const file_alloc = file_arena.allocator();

        const bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, path, file_alloc, .limited(10 * 1024 * 1024));
        const source = try file_alloc.dupeZ(u8, bytes);
        const tree = parse(file_alloc, source) catch |err| switch (err) {
            error.ParseError => continue,
            else => return err,
        };
        result.count += 1;
        const text = try printed(file_alloc, tree);
        var reparser = try Parser.init(file_alloc, text);
        const reparsed = reparser.parse() catch |err| {
            const at = reparser.err_offset orelse 0;
            try result.log.writer.print(
                "{s}: the print does not parse ({s}): {s} at:\n{s}\n",
                .{ path, @errorName(err), reparser.err_msg orelse "", text[at -| 60..@min(text.len, at + 20)] },
            );
            result.failures += 1;
            continue;
        };
        if (!sameTree(tree, reparsed)) {
            const n = @min(tree.data.root.decls.len, reparsed.data.root.decls.len);
            for (tree.data.root.decls[0..n], reparsed.data.root.decls[0..n]) |x, y| {
                if (sameTree(x, y)) continue;
                try result.log.writer.print(
                    "{s}: the print parses to another tree:\n{s}\n---\n{s}\n",
                    .{ path, source[x.span.start..x.span.end], try printed(file_alloc, x) },
                );
                break;
            }
            result.failures += 1;
        }
    }
}

/// Print every `.sx` under `dir` that parses and parse the print back: the
/// two trees are the same.
fn roundTripTree(alloc: std.mem.Allocator, io: std.Io, dir: []const u8, failures: *usize) !usize {
    var d = try std.Io.Dir.openDirAbsolute(io, dir, .{ .iterate = true });
    defer d.close(io);
    var walker = try d.walk(alloc);
    defer walker.deinit();
    var paths: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".sx")) continue;
        try paths.append(alloc, try std.fs.path.join(alloc, &.{ dir, entry.path }));
    }
    if (paths.items.len == 0) return 0;
    std.mem.sort([]const u8, paths.items, {}, lessThanPath);

    const cores = std.Thread.getCpuCount() catch 4;
    const desired = @max(@as(usize, 1), @min(max_print_workers, cores -| 2));
    const worker_count = @min(desired, paths.items.len);

    var results: [max_print_workers]PrintWorkerResult = undefined;
    for (results[0..worker_count]) |*r| {
        r.* = .{ .log = std.Io.Writer.Allocating.init(std.heap.page_allocator) };
    }
    defer for (results[0..worker_count]) |*r| r.log.deinit();

    var next = std.atomic.Value(usize).init(0);
    const ctx = PrintWorkerCtx{
        .paths = paths.items,
        .next = &next,
        .results = results[0..worker_count],
    };

    var threads: [max_print_workers]std.Thread = undefined;
    var spawned: usize = 0;
    for (1..worker_count) |slot| {
        threads[spawned] = std.Thread.spawn(.{}, roundTripWorker, .{ &ctx, slot }) catch break;
        spawned += 1;
    }
    roundTripWorker(&ctx, 0);
    for (threads[0..spawned]) |t| t.join();

    var count: usize = 0;
    var first_err: ?anyerror = null;
    for (results[0..worker_count]) |*r| {
        const written = r.log.writer.buffered();
        if (written.len > 0) std.debug.print("{s}", .{written});
        count += r.count;
        failures.* += r.failures;
        if (first_err == null and r.err != null) first_err = r.err;
    }
    if (first_err) |err| return err;
    return count;
}

test "print: every corpus and library program prints to source that parses to the same tree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = test_io();
    var failures: usize = 0;
    try std.testing.expect(try roundTripTree(arena.allocator(), io, corpus_paths.examples_dir, &failures) > 0);
    try std.testing.expect(try roundTripTree(arena.allocator(), io, corpus_paths.library_dir, &failures) > 0);
    try std.testing.expectEqual(0, failures);
}

test "print: a heredoc whose lines open with END and up to 70 underscores parses back to the same tree" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var src = std.Io.Writer.Allocating.init(alloc);
    try src.writer.writeAll("s :: @string EOT\n");
    for (0..71) |n| {
        try src.writer.writeAll("END");
        try src.writer.splatByteAll('_', n);
        try src.writer.writeByte('\n');
    }
    try src.writer.writeAll("EOT;\n");
    const tree = try parse(alloc, try alloc.dupeZ(u8, src.writer.buffered()));
    const reparsed = try parse(alloc, try printed(alloc, tree));
    try std.testing.expect(sameTree(tree, reparsed));
}
