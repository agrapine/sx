const std = @import("std");
const cache_dir = @import("cache_dir.zig");

const io = std.testing.io;
const hour_ns: i96 = std.time.ns_per_hour;

fn writeAt(dir: std.Io.Dir, path: []const u8, size: usize, used: std.Io.Timestamp) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    const data = try std.testing.allocator.alloc(u8, size);
    defer std.testing.allocator.free(data);
    @memset(data, 'x');
    try dir.writeFile(io, .{ .sub_path = path, .data = data });
    try setUsed(dir, path, used);
}

fn setUsed(dir: std.Io.Dir, path: []const u8, used: std.Io.Timestamp) !void {
    try dir.setTimestamps(io, path, .{ .access_timestamp = .{ .new = used }, .modify_timestamp = .{ .new = used } });
}

fn exists(dir: std.Io.Dir, path: []const u8) bool {
    dir.access(io, path, .{}) catch return false;
    return true;
}

fn ago(now: std.Io.Timestamp, ns: i96) std.Io.Timestamp {
    return .{ .nanoseconds = now.nanoseconds - ns };
}

test "an entry path shards by the high byte of the key, and a compiler entry sits in its generation" {
    const a = std.testing.allocator;
    const c_path = try cache_dir.cEntryPath(a, 0xab12_3456_789a_bcde, "o");
    defer a.free(c_path);
    try std.testing.expectEqualStrings(".sx-cache/c/ab/ab123456789abcde.o", c_path);

    const run_path = try cache_dir.compilerEntryPath(a, io, 0x0123_4567_89ab_cdef, 0x0f00_0000_0000_0001, "run");
    defer a.free(run_path);
    try std.testing.expectEqualStrings(".sx-cache/sx-01234567/0f/0f00000000000001.run", run_path);
}

test "collect removes a file at the top of the cache once it is unused for the grace window" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const now = std.Io.Timestamp.now(io, .real);
    try writeAt(tmp.dir, "c-0123456789abcdef.o", 8, ago(now, hour_ns));
    try writeAt(tmp.dir, "0123456789abcdef.run", 8, now);

    try cache_dir.collect(std.testing.allocator, io, tmp.dir, .{ .now = now, .cap_bytes = 1 << 30, .current_generation = null });
    try std.testing.expect(!exists(tmp.dir, "c-0123456789abcdef.o"));
    try std.testing.expect(exists(tmp.dir, "0123456789abcdef.run"));
}

test "collect removes the generation of another compiler once it is unused for the grace window" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const now = std.Io.Timestamp.now(io, .real);
    try writeAt(tmp.dir, "sx-00000001/ab/ab00000000000001.run", 8, ago(now, hour_ns));
    try setUsed(tmp.dir, "sx-00000001", ago(now, hour_ns));
    try writeAt(tmp.dir, "sx-00000002/ab/ab00000000000002.run", 8, ago(now, hour_ns));
    try setUsed(tmp.dir, "sx-00000002", ago(now, hour_ns));
    try writeAt(tmp.dir, "sx-00000003/ab/ab00000000000003.run", 8, ago(now, hour_ns));

    try cache_dir.collect(std.testing.allocator, io, tmp.dir, .{ .now = now, .cap_bytes = 1 << 30, .current_generation = "sx-00000002" });
    try std.testing.expect(!exists(tmp.dir, "sx-00000001"));
    try std.testing.expect(exists(tmp.dir, "sx-00000002/ab/ab00000000000002.run"));
    try std.testing.expect(exists(tmp.dir, "sx-00000003/ab/ab00000000000003.run"));
}

test "collect evicts the least recently used entries until the cache fits its cap, and keeps an entry used in the grace window" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const now = std.Io.Timestamp.now(io, .real);
    try writeAt(tmp.dir, "c/01/0100000000000000.o", 100, ago(now, 3 * hour_ns));
    try writeAt(tmp.dir, "sx-00000001/02/0200000000000000.test", 100, ago(now, 2 * hour_ns));
    try writeAt(tmp.dir, "c/03/0300000000000000.o", 100, ago(now, hour_ns));
    try writeAt(tmp.dir, "c/04/0400000000000000.o", 100, now);
    try writeAt(tmp.dir, "c/05/0500000000000000.o", 100, now);

    try cache_dir.collect(std.testing.allocator, io, tmp.dir, .{ .now = now, .cap_bytes = 150, .current_generation = "sx-00000001" });
    try std.testing.expect(!exists(tmp.dir, "c/01/0100000000000000.o"));
    try std.testing.expect(!exists(tmp.dir, "sx-00000001/02/0200000000000000.test"));
    try std.testing.expect(!exists(tmp.dir, "c/03/0300000000000000.o"));
    try std.testing.expect(exists(tmp.dir, "c/04/0400000000000000.o"));
    try std.testing.expect(exists(tmp.dir, "c/05/0500000000000000.o"));
}

test "collect removes a stale lock file, which is no entry" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const now = std.Io.Timestamp.now(io, .real);
    try writeAt(tmp.dir, "c/ab/ab00000000000000.o", 8, ago(now, hour_ns));
    try writeAt(tmp.dir, "c/ab/ab00000000000000.o.lock", 0, ago(now, hour_ns));

    try cache_dir.collect(std.testing.allocator, io, tmp.dir, .{ .now = now, .cap_bytes = 1 << 30, .current_generation = null });
    try std.testing.expect(exists(tmp.dir, "c/ab/ab00000000000000.o"));
    try std.testing.expect(!exists(tmp.dir, "c/ab/ab00000000000000.o.lock"));
}
