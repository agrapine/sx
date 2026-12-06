//! `sx --batch`: a worker that runs `sx` commands one after the other.
//!
//! A job is a record on stdin in the format of `c_import.appendWorkerJob`:
//! the argument count, then each argument, each ended by a NUL byte. The
//! arguments are those after `sx` (`ir examples/a.sx --opt 0`). The answer
//! to a job is a line on stdout, `exit <code> <stdout length> <stderr
//! length>` or `signal <number> <stdout length> <stderr length>`, followed by
//! the job's stdout and then its stderr.
//!
//! The worker loads LLVM and Clang once and parses the stdlib once. Each job
//! runs in a forked child, which takes the parsed stdlib trees from the
//! worker's memory and gives back no state: a job sees the worker as it was
//! after its start, never as an earlier job left it.

const std = @import("std");
const sx = @import("sx");
const main = @import("main.zig");

/// A job that runs longer than this is ended with SIGALRM.
const job_timeout_s = 180;

extern "c" fn mkstemp(template: [*:0]u8) c_int;

/// A job runs in a forked process, and Windows has no fork.
pub const run = if (@import("builtin").os.tag == .windows) runUnsupported else runForked;

fn runUnsupported(_: std.mem.Allocator, _: std.Io, _: []const []const u8) !void {
    std.debug.print("error: sx --batch runs each job in a forked process, and Windows has no fork\n", .{});
    return error.Unsupported;
}

fn runForked(allocator: std.mem.Allocator, io: std.Io, stdlib_paths: []const []const u8) !void {
    warmParseCache(allocator, io, stdlib_paths);

    const out_fd = try captureFile();
    const err_fd = try captureFile();

    var jobs_buf: [64 * 1024]u8 = undefined;
    var answers_buf: [64 * 1024]u8 = undefined;
    var jobs = std.Io.File.stdin().readerStreaming(io, &jobs_buf);
    var answers = std.Io.File.stdout().writerStreaming(io, &answers_buf);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    while (true) {
        const count_field = jobs.interface.takeSentinel(0) catch |err| switch (err) {
            error.EndOfStream => if (jobs.interface.bufferedLen() == 0) return else return error.InvalidArguments,
            else => |e| return e,
        };
        const count = std.fmt.parseInt(usize, count_field, 10) catch return error.InvalidArguments;
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const args = try arena.alloc([:0]const u8, count + 1);
        args[0] = "sx";
        for (args[1..]) |*arg| arg.* = try arena.dupeZ(u8, try jobs.interface.takeSentinel(0));

        if (std.c.ftruncate(out_fd, 0) != 0 or std.c.ftruncate(err_fd, 0) != 0) return error.CaptureFailed;
        const status = runJob(allocator, io, args, stdlib_paths, out_fd, err_fd);
        const out = try readCapture(arena, out_fd);
        const err = try readCapture(arena, err_fd);
        switch (status) {
            .exited => |code| try answers.interface.print("exit {d} {d} {d}\n", .{ code, out.len, err.len }),
            .signal => |sig| try answers.interface.print("signal {d} {d} {d}\n", .{ sig, out.len, err.len }),
        }
        try answers.interface.writeAll(out);
        try answers.interface.writeAll(err);
        try answers.interface.flush();
    }
}

const JobStatus = union(enum) { exited: u8, signal: u32 };

/// Forks a child that runs `args` with its stdout and stderr in `out_fd` and
/// `err_fd`, and waits for it.
fn runJob(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const [:0]const u8,
    stdlib_paths: []const []const u8,
    out_fd: std.c.fd_t,
    err_fd: std.c.fd_t,
) JobStatus {
    const pid = std.c.fork();
    if (pid < 0) {
        const msg = "error: sx --batch could not fork the process of a job\n";
        _ = std.c.write(err_fd, msg.ptr, msg.len);
        return .{ .exited = 1 };
    }
    if (pid == 0) {
        _ = std.c.dup2(out_fd, 1);
        _ = std.c.dup2(err_fd, 2);
        const null_fd = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY });
        if (null_fd >= 0) _ = std.c.dup2(null_fd, 0);
        sx.heap.adoptThread();
        _ = std.c.alarm(job_timeout_s);
        main.runCommand(allocator, io, args, stdlib_paths) catch |err| {
            std.debug.print("error: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
        std.process.exit(0);
    }
    var status: c_int = 0;
    while (std.c.waitpid(pid, &status, 0) < 0) {}
    const raw: u32 = @bitCast(status);
    const sig = raw & 0x7f;
    return if (sig == 0) .{ .exited = @intCast((raw >> 8) & 0xff) } else .{ .signal = sig };
}

/// An unlinked file the jobs write their streams to.
fn captureFile() !std.c.fd_t {
    const dir = if (std.c.getenv("TMPDIR")) |t| std.mem.span(t) else "/tmp";
    var template_buf: [std.fs.max_path_bytes]u8 = undefined;
    const template = try std.fmt.bufPrintZ(&template_buf, "{s}/sx-batch-XXXXXX", .{std.mem.trimEnd(u8, dir, "/")});
    const fd = mkstemp(template.ptr);
    if (fd < 0) return error.CaptureFailed;
    _ = std.c.unlink(template.ptr);
    return fd;
}

fn readCapture(allocator: std.mem.Allocator, fd: std.c.fd_t) ![]u8 {
    const end = std.c.lseek(fd, 0, std.c.SEEK.END);
    if (end < 0) return error.CaptureFailed;
    const bytes = try allocator.alloc(u8, @intCast(end));
    var done: usize = 0;
    while (done < bytes.len) {
        const n = std.c.pread(fd, bytes[done..].ptr, bytes.len - done, @intCast(done));
        if (n <= 0) return error.CaptureFailed;
        done += @intCast(n);
    }
    if (std.c.lseek(fd, 0, std.c.SEEK.SET) != 0) return error.CaptureFailed;
    return bytes;
}

/// Parses each file that `modules/std.sx` reaches into the parse cache of
/// `sx.imports`.
fn warmParseCache(allocator: std.mem.Allocator, io: std.Io, stdlib_paths: []const []const u8) void {
    var comp = sx.core.Compilation.init(allocator, io, "sx-batch-warm.sx", "@import \"modules/std.sx\";\n", .{}, stdlib_paths);
    defer comp.deinit();
    comp.parse() catch return;
    comp.resolveImports() catch return;
    var it = comp.import_sources.keyIterator();
    while (it.next()) |path| {
        if (std.mem.eql(u8, path.*, comp.file_path)) continue;
        sx.imports.cacheParse(allocator, io, path.*) catch {};
    }
}
