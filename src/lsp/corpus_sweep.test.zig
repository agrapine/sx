const std = @import("std");
const corpus_paths = @import("corpus_paths");
const sx = @import("sx");
const doc_mod = sx.lsp.document;
const imports = sx.imports;

// Drives `DocumentStore.analyzeDocument` over every `.sx` file in the example
// corpus in process. Analysis must complete without panicking; clean parse or
// sema errors record a null index and return.

/// Stderr output from a passing test causes `zig build test` to emit
/// `failed command:` even on exit 0; every print stays behind this gate.
fn sweepVerbose() bool {
    return std.c.getenv("SX_LSP_SWEEP_VERBOSE") != null;
}

fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Collects every `.sx` directly under each category subdir of `dir`, skipping
/// `expected/` and nested companion fixture directories.
fn collectCorpusFiles(alloc: std.mem.Allocator, io: std.Io, dir: []const u8) ![]const []const u8 {
    var d = std.Io.Dir.openDirAbsolute(io, dir, .{ .iterate = true }) catch return &.{};
    defer d.close(io);

    var sub_names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (std.mem.eql(u8, entry.name, "expected")) continue;
        try sub_names.append(alloc, try alloc.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, sub_names.items, {}, lessThanPath);

    var files: std.ArrayList([]const u8) = .empty;
    for (sub_names.items) |name| {
        const sub = try std.fs.path.join(alloc, &.{ dir, name });
        var sd = std.Io.Dir.openDirAbsolute(io, sub, .{ .iterate = true }) catch continue;
        defer sd.close(io);
        var sit = sd.iterate();
        while (sit.next(io) catch null) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".sx")) continue;
            try files.append(alloc, try std.fs.path.join(alloc, &.{ sub, entry.name }));
        }
    }
    std.mem.sort([]const u8, files.items, {}, lessThanPath);
    return files.toOwnedSlice(alloc);
}

const batch_size: usize = 32;

const SweepWorkerCtx = struct {
    files: []const []const u8,
    next: *std.atomic.Value(usize),
    root_path: []const u8,
    verbose: bool,
    errors: []?anyerror,
};

fn sweepWorker(ctx: *const SweepWorkerCtx, slot: usize) void {
    sweepWorkerRun(ctx) catch |err| {
        ctx.errors[slot] = err;
    };
}

fn sweepWorkerRun(ctx: *const SweepWorkerCtx) !void {
    // `smp_allocator` reuses freed memory. On `page_allocator` each arena
    // chunk is an mmap and an munmap, and the munmaps of many workers
    // serialize in the kernel: the sweep then gets slower as workers are added.
    var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var store_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer store_arena.deinit();

    var file_arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer file_arena.deinit();

    const lib_paths = [_][]const u8{corpus_paths.library_dir};
    var store = doc_mod.DocumentStore.init(store_arena.allocator(), io, &lib_paths, std.heap.smp_allocator);
    defer store.deinit();
    store.root_path = ctx.root_path;

    while (true) {
        const start = ctx.next.fetchAdd(batch_size, .monotonic);
        if (start >= ctx.files.len) return;
        const end = @min(start + batch_size, ctx.files.len);
        for (ctx.files[start..end]) |path| {
            if (ctx.verbose) std.debug.print("[lsp-sweep] {s}\n", .{path});
            defer _ = file_arena.reset(.{ .retain_with_limit = 64 * 1024 });
            const bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, path, file_arena.allocator(), .limited(10 * 1024 * 1024));
            const doc = try store.openOrUpdate(path, bytes, 1);
            store.analyzeDocument(doc) catch {};
            store.evictExceptPrefix(corpus_paths.library_dir);
        }
    }
}

/// Analyzes every `.sx` file in `dir`'s category subdirs across worker threads
/// while keeping `library/` documents cached per worker.
fn sweepDirectory(alloc: std.mem.Allocator, io: std.Io, dir: []const u8) !usize {
    const files = try collectCorpusFiles(alloc, io, dir);
    if (files.len == 0) return 0;

    // `imports.canonicalizePath` caches the process cwd using the single-threaded
    // `heap.allocator`; initialize it on the main thread before spawning workers.
    _ = imports.canonicalizePath(alloc, ".") catch {};

    const worker_count = @min(sx.corpus_run_tests.workerCount(), files.len);
    const worker_errors = try alloc.alloc(?anyerror, worker_count);
    @memset(worker_errors, null);
    var next = std.atomic.Value(usize).init(0);
    const ctx = SweepWorkerCtx{
        .files = files,
        .next = &next,
        .root_path = std.fs.path.dirname(corpus_paths.examples_dir) orelse "",
        .verbose = sweepVerbose(),
        .errors = worker_errors,
    };

    const threads = try alloc.alloc(std.Thread, worker_count - 1);
    var spawned: usize = 0;
    for (1..worker_count) |slot| {
        threads[spawned] = std.Thread.spawn(.{}, sweepWorker, .{ &ctx, slot }) catch break;
        spawned += 1;
    }
    sweepWorker(&ctx, 0);
    for (threads[0..spawned]) |t| t.join();

    for (worker_errors) |maybe_err| {
        if (maybe_err) |err| return err;
    }
    return files.len;
}

test "lsp corpus sweep: every examples/*.sx analyzes without panicking" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();

    const n = try sweepDirectory(arena.allocator(), threaded.io(), corpus_paths.examples_dir);
    if (sweepVerbose()) std.debug.print("[lsp-sweep] examples: analyzed {d} files without a crash\n", .{n});
    try std.testing.expect(n > 0);
}
