//! The layout of `.sx-cache` and the removal of its entries.
//!
//! - `c/<hh>/<key>.o`: objects of `@import c` sources. They do not depend on
//!   the sx compiler.
//! - `sx-<compiler>/<hh>/<key>.<ext>`: entries of one sx compiler (`.run`
//!   objects of `sx run --cache`, `.test` binaries of `sx test`).
//! - `sx-<compiler>/used`: its modification time is the last use of the
//!   generation. A generation without it was last used at the modification
//!   time of its directory.
//! - `gc`: its modification time is the start of the last collection.
//!
//! `<hh>` is the high byte of the key. The modification time of an entry is
//! the time of its last use: a hit sets it to now.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;

pub const root = ".sx-cache";

/// A file or a generation used in this window stays: a concurrent build can
/// still hold its path.
pub const grace_ns: i96 = 10 * std.time.ns_per_min;
/// `maintain` collects at most once in this window.
pub const collect_interval_ns: i96 = std.time.ns_per_min;
pub const default_cap_mib: u64 = 2048;

const stamp_name = "gc";
const used_name = "used";
const generation_prefix = "sx-";
const generation_hex_len = 8;

/// `.sx-cache/c/<hh>/<key>.<ext>`.
pub fn cEntryPath(allocator: std.mem.Allocator, key: u64, ext: []const u8) ![:0]u8 {
    return std.fmt.allocPrintSentinel(allocator, root ++ "/c/{x:0>2}/{x:0>16}.{s}", .{ key >> 56, key, ext }, 0);
}

/// `.sx-cache/sx-<compiler>/<hh>/<key>.<ext>`, where `<compiler>` is the high
/// 32 bits of the compiler hash. Marks the generation as used now when it
/// exists.
pub fn compilerEntryPath(allocator: std.mem.Allocator, io: Io, compiler: u64, key: u64, ext: []const u8) ![:0]u8 {
    var used_buf: [root.len + 1 + generation_prefix.len + generation_hex_len + 1 + used_name.len]u8 = undefined;
    const used_path = std.fmt.bufPrint(&used_buf, root ++ "/" ++ generation_prefix ++ "{x:0>8}/" ++ used_name, .{compiler >> 32}) catch unreachable;
    if (Io.Dir.createFile(.cwd(), io, used_path, .{ .truncate = false })) |used| {
        defer used.close(io);
        used.setTimestampsNow(io) catch {};
    } else |_| {}
    return std.fmt.allocPrintSentinel(allocator, root ++ "/" ++ generation_prefix ++ "{x:0>8}/{x:0>2}/{x:0>16}.{s}", .{ compiler >> 32, key >> 56, key, ext }, 0);
}

/// The name of the generation directory of `compiler`.
pub fn generationName(buf: *[generation_prefix.len + generation_hex_len]u8, compiler: u64) []const u8 {
    return std.fmt.bufPrint(buf, generation_prefix ++ "{x:0>8}", .{compiler >> 32}) catch unreachable;
}

/// Sets the last use of the file at `path` to now. The timestamps are set
/// through an open file: `Dir.setTimestamps` panics on Windows.
pub fn markUsed(io: Io, path: []const u8) void {
    // Windows sets the timestamps of a file only through a handle with write
    // access. POSIX needs none, and refuses write access to a running
    // executable.
    const file = Io.Dir.openFile(.cwd(), io, path, .{ .mode = if (builtin.os.tag == .windows) .write_only else .read_only }) catch return;
    defer file.close(io);
    file.setTimestampsNow(io) catch {};
}

/// The size cap from `SX_CACHE_MAX_MB` (MiB).
pub fn capBytes() u64 {
    const raw = if (std.c.getenv("SX_CACHE_MAX_MB")) |value| std.mem.span(value) else "";
    const mib = capMib(raw) catch blk: {
        std.debug.print("warning: SX_CACHE_MAX_MB='{s}' is not a whole number of MiB. The cache cap is {d} MiB.\n", .{ raw, default_cap_mib });
        break :blk default_cap_mib;
    };
    return std.math.mul(u64, mib, 1024 * 1024) catch std.math.maxInt(u64);
}

/// The cap in MiB that the value `raw` of `SX_CACHE_MAX_MB` gives. An empty
/// value is the same as no value: `default_cap_mib`.
pub fn capMib(raw: []const u8) std.fmt.ParseIntError!u64 {
    if (raw.len == 0) return default_cap_mib;
    return std.fmt.parseInt(u64, raw, 10);
}

/// Collects `.sx-cache` when it exists and no process started to collect it
/// within `collect_interval_ns`. One process collects at a time. The others
/// skip. `compilerHash` gives the hash of the running compiler, whose
/// generation stays.
pub fn maintain(allocator: std.mem.Allocator, io: Io, compilerHash: *const fn (std.mem.Allocator, Io) ?u64) void {
    var dir = std.Io.Dir.openDir(.cwd(), io, root, .{ .iterate = true }) catch return;
    defer dir.close(io);
    const now = Io.Timestamp.now(io, .real);
    const seen: ?i96 = if (dir.statFile(io, stamp_name, .{})) |st| st.mtime.nanoseconds else |_| null;
    if (seen) |started| {
        if (now.nanoseconds - started < collect_interval_ns) return;
    }
    // Of the processes that find no stamp, only the one that creates it collects.
    const stamp = dir.createFile(io, stamp_name, .{ .truncate = false, .exclusive = seen == null }) catch return;
    defer stamp.close(io);
    if (!(stamp.tryLock(io, .exclusive) catch false)) return;
    defer stamp.unlock(io);
    if (seen) |started| {
        // Another process collected between the first read and the lock.
        const st = stamp.stat(io) catch return;
        if (st.mtime.nanoseconds != started) return;
    }
    stamp.setTimestampsNow(io) catch return;

    var name_buf: [generation_prefix.len + generation_hex_len]u8 = undefined;
    collect(allocator, io, dir, .{
        .now = now,
        .cap_bytes = capBytes(),
        .current_generation = if (compilerHash(allocator, io)) |h| generationName(&name_buf, h) else null,
    }) catch {};
}

pub const CollectOptions = struct {
    now: Io.Timestamp,
    cap_bytes: u64,
    /// The generation directory of the running compiler, which stays.
    current_generation: ?[]const u8,

    fn staleBefore(opts: CollectOptions) i96 {
        return opts.now.nanoseconds - grace_ns;
    }
};

pub const Entry = struct {
    /// Relative to the cache root.
    path: []const u8,
    size: u64,
    used: i96,
};

/// Removes from the cache root `dir`, each only when unused for `grace_ns`:
/// the files at the top of the root (where the layout puts no entry), the
/// generations of other compilers, staging files, lock files that no build
/// holds, and the least recently used entries while the entries take more
/// than `cap_bytes`.
pub fn collect(allocator: std.mem.Allocator, io: Io, dir: std.Io.Dir, opts: CollectOptions) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    evict(io, dir, try scan(arena_state.allocator(), io, dir, opts), opts);
}

/// The entries of the cache root `dir`, allocated in `arena`. It removes all
/// that `collect` removes except the entries.
pub fn scan(arena: std.mem.Allocator, io: Io, dir: std.Io.Dir, opts: CollectOptions) ![]Entry {
    const stale_before = opts.staleBefore();
    var entries: std.ArrayList(Entry) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        switch (e.kind) {
            .file => {
                if (std.mem.eql(u8, e.name, stamp_name)) continue;
                const st = dir.statFile(io, e.name, .{}) catch continue;
                if (st.mtime.nanoseconds < stale_before) dir.deleteFile(io, e.name) catch {};
            },
            .directory => {
                if (std.mem.eql(u8, e.name, "c")) {
                    try scanShards(arena, io, dir, e.name, stale_before, &entries);
                } else if (isGenerationName(e.name)) {
                    const current = if (opts.current_generation) |cur| std.mem.eql(u8, cur, e.name) else false;
                    if (!current) {
                        const used = generationUsed(io, dir, e.name) orelse continue;
                        if (used < stale_before) {
                            dir.deleteTree(io, e.name) catch {};
                            continue;
                        }
                    }
                    try scanShards(arena, io, dir, e.name, stale_before, &entries);
                }
            },
            else => {},
        }
    }
    return entries.items;
}

/// Removes the least recently used of `entries` while they take more than
/// `opts.cap_bytes`, each only when unused for `grace_ns`. It reads the last
/// use of an entry again just before it removes the entry: a build that used
/// the entry after the scan can hold its path.
pub fn evict(io: Io, dir: std.Io.Dir, entries: []Entry, opts: CollectOptions) void {
    const stale_before = opts.staleBefore();
    var total: u64 = 0;
    for (entries) |entry| total +|= entry.size;
    if (total <= opts.cap_bytes) return;
    std.mem.sort(Entry, entries, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return a.used < b.used;
        }
    }.lt);
    for (entries) |entry| {
        if (total <= opts.cap_bytes or entry.used >= stale_before) break;
        const st = dir.statFile(io, entry.path, .{}) catch |err| {
            if (err == error.FileNotFound) total -|= entry.size;
            continue;
        };
        if (st.mtime.nanoseconds >= stale_before) continue;
        dir.deleteFile(io, entry.path) catch continue;
        total -|= entry.size;
    }
}

fn isGenerationName(name: []const u8) bool {
    if (name.len != generation_prefix.len + generation_hex_len) return false;
    if (!std.mem.startsWith(u8, name, generation_prefix)) return false;
    for (name[generation_prefix.len..]) |ch| {
        if (!std.ascii.isHex(ch)) return false;
    }
    return true;
}

/// The last use of the generation `name` of the cache root `dir`.
fn generationUsed(io: Io, dir: std.Io.Dir, name: []const u8) ?i96 {
    var generation = dir.openDir(io, name, .{}) catch return null;
    defer generation.close(io);
    const st = generation.statFile(io, used_name, .{}) catch (generation.stat(io) catch return null);
    return st.mtime.nanoseconds;
}

/// Appends the entries of each shard of `top` to `entries`. Removes the stale
/// staging files (`.tmp-*`) and the stale lock files (`*.lock`) that no build
/// holds, which are no entries.
fn scanShards(arena: std.mem.Allocator, io: Io, root_dir: std.Io.Dir, top: []const u8, stale_before: i96, entries: *std.ArrayList(Entry)) !void {
    var top_dir = root_dir.openDir(io, top, .{ .iterate = true }) catch return;
    defer top_dir.close(io);
    var shards = top_dir.iterate();
    while (try shards.next(io)) |shard| {
        if (shard.kind != .directory) continue;
        var shard_dir = top_dir.openDir(io, shard.name, .{ .iterate = true }) catch continue;
        defer shard_dir.close(io);
        var files = shard_dir.iterate();
        while (try files.next(io)) |file| {
            if (file.kind != .file) continue;
            const st = shard_dir.statFile(io, file.name, .{}) catch continue;
            const stale = st.mtime.nanoseconds < stale_before;
            if (std.mem.endsWith(u8, file.name, ".lock")) {
                if (stale) removeUnheldLock(io, shard_dir, file.name);
                continue;
            }
            if (std.mem.startsWith(u8, file.name, ".tmp-")) {
                if (stale) shard_dir.deleteFile(io, file.name) catch {};
                continue;
            }
            try entries.append(arena, .{
                .path = try std.fs.path.join(arena, &.{ top, shard.name, file.name }),
                .size = st.size,
                .used = st.mtime.nanoseconds,
            });
        }
    }
}

/// Removes the lock file `name` of `dir` unless a build holds its lock. It
/// holds the lock while it removes the file: a build that waits on the lock
/// then finds that the path no longer names the file it locked.
fn removeUnheldLock(io: Io, dir: std.Io.Dir, name: []const u8) void {
    const file = dir.openFile(io, name, .{}) catch return;
    defer file.close(io);
    if (!(file.tryLock(io, .exclusive) catch false)) return;
    defer file.unlock(io);
    dir.deleteFile(io, name) catch {};
}
