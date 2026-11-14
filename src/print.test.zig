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

/// Print every `.sx` under `dir` that parses and parse the print back: the
/// two trees are the same.
fn roundTripTree(alloc: std.mem.Allocator, io: std.Io, dir: []const u8, failures: *usize) !usize {
    var d = try std.Io.Dir.openDirAbsolute(io, dir, .{ .iterate = true });
    defer d.close(io);
    var walker = try d.walk(alloc);
    defer walker.deinit();
    var count: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".sx")) continue;
        const path = try std.fs.path.join(alloc, &.{ dir, entry.path });
        const bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, path, alloc, .limited(10 * 1024 * 1024));
        const source = try alloc.dupeZ(u8, bytes);
        const tree = parse(alloc, source) catch |err| switch (err) {
            error.ParseError => continue,
            else => return err,
        };
        count += 1;
        const text = try printed(alloc, tree);
        var reparser = try Parser.init(alloc, text);
        const reparsed = reparser.parse() catch |err| {
            const at = reparser.err_offset orelse 0;
            std.debug.print("{s}: the print does not parse ({s}): {s} at:\n{s}\n", .{ path, @errorName(err), reparser.err_msg orelse "", text[at -| 60..@min(text.len, at + 20)] });
            failures.* += 1;
            continue;
        };
        if (!sameTree(tree, reparsed)) {
            const n = @min(tree.data.root.decls.len, reparsed.data.root.decls.len);
            for (tree.data.root.decls[0..n], reparsed.data.root.decls[0..n]) |x, y| {
                if (sameTree(x, y)) continue;
                std.debug.print("{s}: the print parses to another tree:\n{s}\n---\n{s}\n", .{ path, source[x.span.start..x.span.end], try printed(alloc, x) });
                break;
            }
            failures.* += 1;
        }
    }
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
