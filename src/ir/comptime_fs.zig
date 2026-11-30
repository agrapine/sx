//! The file system of the machine that runs the compiler, behind the
//! `@comptimeFs*` intrinsics of std/fs/comptime.sx. Each call goes to the
//! host's libc with the host's flags, layouts and errno, whatever the target
//! of the build.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const linux = std.os.linux;

/// A failed call: the host errno, and the name of the error-set member it is.
/// `name` is null for an errno that no member names.
pub const Failure = struct {
    errno: i32,
    name: ?[]const u8,
};

pub fn Result(comptime T: type) type {
    return union(enum) { ok: T, failed: Failure };
}

fn failure(e: c.E) Failure {
    const name: ?[]const u8 = switch (e) {
        .NOENT => "FileNotFound",
        .EXIST => "PathAlreadyExists",
        .ACCES => "AccessDenied",
        .PERM => "PermissionDenied",
        .NOTDIR => "NotDir",
        .ISDIR => "IsDir",
        .NOTEMPTY => "DirNotEmpty",
        .NAMETOOLONG => "NameTooLong",
        .LOOP => "SymLinkLoop",
        .NOSPC, .DQUOT => "NoSpaceLeft",
        .ROFS => "ReadOnlyFileSystem",
        .BUSY, .TXTBSY => "FileBusy",
        .XDEV => "CrossDevice",
        .FBIG => "FileTooBig",
        .INVAL => "InvalidArgument",
        .AGAIN => "WouldBlock",
        .NOMEM, .MFILE, .NFILE => "SystemResources",
        else => null,
    };
    return .{ .errno = @intCast(@intFromEnum(e)), .name = name };
}

fn lastErrno() c.E {
    return @enumFromInt(c._errno().*);
}

fn failed(comptime T: type) Result(T) {
    return .{ .failed = failure(lastErrno()) };
}

/// The `fs.OpenMode` of std/fs.sx: read, write (create and truncate), append
/// (create), read and write. A created file has the permissions 0o644.
pub fn open(path: [*:0]const u8, mode: i32) Result(i64) {
    var flags: c.O = .{};
    switch (mode) {
        0 => {},
        1 => {
            flags.ACCMODE = .WRONLY;
            flags.CREAT = true;
            flags.TRUNC = true;
        },
        2 => {
            flags.ACCMODE = .WRONLY;
            flags.CREAT = true;
            flags.APPEND = true;
        },
        3 => flags.ACCMODE = .RDWR,
        else => return .{ .failed = failure(.INVAL) },
    }
    flags.CLOEXEC = true;
    while (true) {
        const fd = c.open(path, flags, @as(c_uint, 0o644));
        if (fd >= 0) return .{ .ok = fd };
        if (lastErrno() != .INTR) return failed(i64);
    }
}

pub fn close(fd: i64) Result(void) {
    if (c.close(@intCast(fd)) != 0) return failed(void);
    return .{ .ok = {} };
}

pub fn read(fd: i64, out: []u8) Result(i64) {
    while (true) {
        const n = c.read(@intCast(fd), out.ptr, out.len);
        if (n >= 0) return .{ .ok = n };
        if (lastErrno() != .INTR) return failed(i64);
    }
}

pub fn write(fd: i64, data: []const u8) Result(i64) {
    while (true) {
        const n = c.write(@intCast(fd), data.ptr, data.len);
        if (n >= 0) return .{ .ok = n };
        if (lastErrno() != .INTR) return failed(i64);
    }
}

/// `from` is the `fs.SeekFrom` of std/fs.sx: set, current, end.
pub fn seek(fd: i64, offset: i64, from: i32) Result(i64) {
    const whence: c.whence_t = switch (from) {
        0 => c.SEEK.SET,
        1 => c.SEEK.CUR,
        2 => c.SEEK.END,
        else => return .{ .failed = failure(.INVAL) },
    };
    const at = c.lseek(@intCast(fd), offset, whence);
    if (at < 0) return failed(i64);
    return .{ .ok = at };
}

pub fn setLength(fd: i64, len: i64) Result(void) {
    if (c.ftruncate(@intCast(fd), len) != 0) return failed(void);
    return .{ .ok = {} };
}

/// The whole seconds of the modification time of the open file `fd`.
pub fn modifiedSeconds(fd: i64) Result(i64) {
    if (builtin.os.tag == .linux) {
        var stx: linux.Statx = undefined;
        const rc = linux.statx(@intCast(fd), "", linux.AT.EMPTY_PATH, .{ .MTIME = true }, &stx);
        const e = linux.errno(rc);
        if (e != .SUCCESS) return .{ .failed = failure(e) };
        return .{ .ok = stx.mtime.sec };
    }
    var st: c.Stat = undefined;
    if (c.fstat(@intCast(fd), &st) != 0) return failed(i64);
    return .{ .ok = st.mtime().sec };
}

pub fn access(path: [*:0]const u8) Result(void) {
    if (c.access(path, c.F_OK) != 0) return failed(void);
    return .{ .ok = {} };
}

pub fn createDir(path: [*:0]const u8, mode: u32) Result(void) {
    if (c.mkdir(path, @intCast(mode)) != 0) return failed(void);
    return .{ .ok = {} };
}

pub fn deleteFile(path: [*:0]const u8) Result(void) {
    if (c.unlink(path) != 0) return failed(void);
    return .{ .ok = {} };
}

pub fn deleteDir(path: [*:0]const u8) Result(void) {
    if (c.rmdir(path) != 0) return failed(void);
    return .{ .ok = {} };
}

pub fn rename(old: [*:0]const u8, new: [*:0]const u8) Result(void) {
    if (c.rename(old, new) != 0) return failed(void);
    return .{ .ok = {} };
}

pub fn setMode(path: [*:0]const u8, mode: u32) Result(void) {
    if (c.chmod(path, @intCast(mode)) != 0) return failed(void);
    return .{ .ok = {} };
}

/// Sets the modification time of `path` to `seconds`, and keeps its access
/// time.
pub fn setModifiedSeconds(path: [*:0]const u8, seconds: i64) Result(void) {
    const times = [2]c.timespec{ c.UTIME.OMIT, .{ .sec = @intCast(seconds), .nsec = 0 } };
    if (c.utimensat(c.AT.FDCWD, path, &times, 0) != 0) return failed(void);
    return .{ .ok = {} };
}

/// Writes the resolved path of `path` to `out`, and gives its length.
pub fn realPath(path: [*:0]const u8, out: []u8) Result(usize) {
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const resolved = c.realpath(path, &buf) orelse return failed(usize);
    const text = std.mem.sliceTo(resolved, 0);
    if (text.len > out.len) return .{ .failed = failure(.NAMETOOLONG) };
    @memcpy(out[0..text.len], text);
    return .{ .ok = text.len };
}

pub fn symLink(target: [*:0]const u8, path: [*:0]const u8) Result(void) {
    if (c.symlink(target, path) != 0) return failed(void);
    return .{ .ok = {} };
}

/// Writes the target the symbolic link `path` holds to `out`, as readlink(2)
/// does: a target that fills `out` can be longer. A path that is no symbolic
/// link fails as `NotLink`.
pub fn readLink(path: [*:0]const u8, out: []u8) Result(usize) {
    const n = c.readlink(path, out.ptr, out.len);
    if (n >= 0) return .{ .ok = @intCast(n) };
    const e = lastErrno();
    if (e == .INVAL) return .{ .failed = .{ .errno = @intCast(@intFromEnum(e)), .name = "NotLink" } };
    return .{ .failed = failure(e) };
}

pub fn openDir(path: [*:0]const u8) Result(i64) {
    const dir = c.opendir(path) orelse return failed(i64);
    return .{ .ok = @intCast(@intFromPtr(dir)) };
}

/// Writes the name of the next entry of `dir` other than `.` and `..` to
/// `out`, and gives its length; null at the end of the directory.
pub fn readDir(dir: i64, out: []u8) Result(?usize) {
    const handle: *c.DIR = @ptrFromInt(@as(usize, @intCast(dir)));
    while (true) {
        c._errno().* = 0;
        const entry = c.readdir(handle) orelse {
            const e = lastErrno();
            if (e == .SUCCESS) return .{ .ok = null };
            return .{ .failed = failure(e) };
        };
        const name = std.mem.sliceTo(&entry.name, 0);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        if (name.len > out.len) return .{ .failed = failure(.NAMETOOLONG) };
        @memcpy(out[0..name.len], name);
        return .{ .ok = name.len };
    }
}

pub fn closeDir(dir: i64) Result(void) {
    const handle: *c.DIR = @ptrFromInt(@as(usize, @intCast(dir)));
    if (c.closedir(handle) != 0) return failed(void);
    return .{ .ok = {} };
}
