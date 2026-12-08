const std = @import("std");
const builtin = @import("builtin");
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
    const file = try dir.openFile(io, path, .{ .mode = .write_only });
    defer file.close(io);
    try file.setTimestamps(io, .{ .access_timestamp = .{ .new = used }, .modify_timestamp = .{ .new = used } });
}

fn lastUse(dir: std.Io.Dir, path: []const u8) !i96 {
    return (try dir.statFile(io, path, .{})).mtime.nanoseconds;
}

fn exists(dir: std.Io.Dir, path: []const u8) bool {
    _ = dir.statFile(io, path, .{}) catch |err| return err == error.IsDir;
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

test "markUsed sets the last use of a file to now" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const now = std.Io.Timestamp.now(io, .real);
    try writeAt(tmp.dir, "entry.o", 8, ago(now, hour_ns));
    const path = try tmp.dir.realPathFileAlloc(io, "entry.o", a);
    defer a.free(path);

    cache_dir.markUsed(io, path);
    try std.testing.expect(try lastUse(tmp.dir, "entry.o") >= now.nanoseconds - std.time.ns_per_s);
}

test "a compiler entry path marks its generation used through the used file of the generation" {
    const a = std.testing.allocator;
    var compiler: u64 = undefined;
    io.random(std.mem.asBytes(&compiler));
    var name_buf: [11]u8 = undefined;
    const generation = try std.fs.path.join(a, &.{ cache_dir.root, cache_dir.generationName(&name_buf, compiler) });
    defer a.free(generation);
    try std.Io.Dir.createDirPath(.cwd(), io, generation);
    defer std.Io.Dir.deleteTree(.cwd(), io, generation) catch {};
    const now = std.Io.Timestamp.now(io, .real);

    const path = try cache_dir.compilerEntryPath(a, io, compiler, 1, "test");
    defer a.free(path);
    var dir = try std.Io.Dir.openDir(.cwd(), io, generation, .{});
    defer dir.close(io);
    try std.testing.expect(try lastUse(dir, "used") >= now.nanoseconds - std.time.ns_per_s);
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

test "collect removes the generation of another compiler once its used file, or else its directory, is unused for the grace window" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const now = std.Io.Timestamp.now(io, .real);
    try writeAt(tmp.dir, "sx-00000001/ab/ab00000000000001.run", 8, ago(now, hour_ns));
    try writeAt(tmp.dir, "sx-00000001/used", 0, ago(now, hour_ns));
    try writeAt(tmp.dir, "sx-00000002/ab/ab00000000000002.run", 8, ago(now, hour_ns));
    try writeAt(tmp.dir, "sx-00000002/used", 0, ago(now, hour_ns));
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

test "evict keeps an entry that a build used after the scan" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const now = std.Io.Timestamp.now(io, .real);
    try writeAt(tmp.dir, "c/01/0100000000000000.o", 100, ago(now, 3 * hour_ns));
    try writeAt(tmp.dir, "c/02/0200000000000000.o", 100, ago(now, 2 * hour_ns));
    const opts: cache_dir.CollectOptions = .{ .now = now, .cap_bytes = 50, .current_generation = null };

    const entries = try cache_dir.scan(arena_state.allocator(), io, tmp.dir, opts);
    try setUsed(tmp.dir, "c/01/0100000000000000.o", now);
    cache_dir.evict(io, tmp.dir, entries, opts);
    try std.testing.expect(exists(tmp.dir, "c/01/0100000000000000.o"));
    try std.testing.expect(!exists(tmp.dir, "c/02/0200000000000000.o"));
}

test "collect removes a stale lock file that no build holds, and keeps one that a build holds" {
    // A build makes no lock file on Windows (`CacheLock` in c_import.zig).
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const now = std.Io.Timestamp.now(io, .real);
    try writeAt(tmp.dir, "c/ab/ab00000000000000.o", 8, ago(now, hour_ns));
    try writeAt(tmp.dir, "c/ab/ab00000000000000.o.lock", 0, ago(now, hour_ns));
    try writeAt(tmp.dir, "c/cd/cd00000000000000.o.lock", 0, ago(now, hour_ns));
    const held = try tmp.dir.openFile(io, "c/cd/cd00000000000000.o.lock", .{});
    defer held.close(io);
    try held.lock(io, .exclusive);
    defer held.unlock(io);

    try cache_dir.collect(std.testing.allocator, io, tmp.dir, .{ .now = now, .cap_bytes = 1 << 30, .current_generation = null });
    try std.testing.expect(exists(tmp.dir, "c/ab/ab00000000000000.o"));
    try std.testing.expect(!exists(tmp.dir, "c/ab/ab00000000000000.o.lock"));
    try std.testing.expect(exists(tmp.dir, "c/cd/cd00000000000000.o.lock"));
}

test "an empty SX_CACHE_MAX_MB gives the default cap, and a value that is not a whole number is an error" {
    try std.testing.expectEqual(cache_dir.default_cap_mib, try cache_dir.capMib(""));
    try std.testing.expectEqual(@as(u64, 64), try cache_dir.capMib("64"));
    try std.testing.expectError(error.InvalidCharacter, cache_dir.capMib("64M"));
}
