const std = @import("std");
const corpus_paths = @import("corpus_paths");

// The installed sx builds each Stage 3 compiler (bootstrap/stage3), and that
// compiler compiles the unmodified compiler/driver/main.sx. Stage 3 emits
// Linux executables on every host, so the driver is checked as a file and is
// not executed.

const Stage3 = struct {
    /// The `<arch>` of `bootstrap/stage3/sx3_<arch>.sx`.
    arch: []const u8,
    machine: std.elf.EM,
};

test "the arm64 Stage 3 compiler builds the SX driver as a static AArch64 ELF executable" {
    try checkDriverBuild(.{ .arch = "arm64", .machine = .AARCH64 });
}

test "the x86_64 Stage 3 compiler builds the SX driver as a static x86-64 ELF executable" {
    try checkDriverBuild(.{ .arch = "x86_64", .machine = .X86_64 });
}

fn checkDriverBuild(stage3: Stage3) !void {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = corpus_paths.build_root;
    const cwd = std.Io.Dir.cwd();

    // A directory that this process makes new: each output in it is one that
    // this run wrote.
    const sandbox = try std.fs.path.join(a, &.{ root, ".sx-tmp" });
    try cwd.createDirPath(io, sandbox);
    const dir = try std.fs.path.join(a, &.{ sandbox, try std.fmt.allocPrint(a, "stage3-driver-{s}-{d}", .{ stage3.arch, std.c.getpid() }) });
    try cwd.deleteTree(io, dir);
    try cwd.createDir(io, dir, .default_dir);
    defer cwd.deleteTree(io, dir) catch {};

    const source = try std.fmt.allocPrint(a, "{s}/bootstrap/stage3/sx3_{s}.sx", .{ root, stage3.arch });
    const compiler = try std.fs.path.join(a, &.{ dir, "sx3" });
    try runCommand(a, io, &.{ corpus_paths.sx_exe, "build", source, "-o", compiler }, dir);

    // Stage 3 opens the imports of the driver and bootstrap/stage3/std_boot.sx
    // relative to its working directory.
    const driver = try std.fs.path.join(a, &.{ dir, "driver" });
    try runCommand(a, io, &.{ compiler, "compiler/driver/main.sx", "-o", driver }, root);

    try checkStaticElf(io, driver, stage3.machine);
}

fn runCommand(a: std.mem.Allocator, io: std.Io, argv: []const []const u8, cwd: []const u8) !void {
    const result = try std.process.run(a, io, .{ .argv = argv, .cwd = .{ .path = cwd } });
    switch (result.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    std.debug.print("`{s}` in {s} ended with {any}\n--- stdout ---\n{s}\n--- stderr ---\n{s}\n", .{
        try std.mem.join(a, " ", argv), cwd, result.term, result.stdout, result.stderr,
    });
    return error.CommandFailed;
}

fn checkStaticElf(io: std.Io, path: []const u8, machine: std.elf.EM) !void {
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| {
        std.debug.print("{s}: the compiler exited 0 and wrote no output ({t})\n", .{ path, err });
        return error.NoOutput;
    };
    defer file.close(io);
    if ((try file.stat(io)).size == 0) {
        std.debug.print("{s}: the output is empty\n", .{path});
        return error.EmptyOutput;
    }

    var buffer: [256]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const header = std.elf.Header.read(&reader.interface) catch |err| {
        std.debug.print("{s}: the output is not an ELF file ({t})\n", .{ path, err });
        return error.NotElf;
    };
    if (!header.is_64 or header.endian != .little or header.type != .EXEC or header.machine != machine) {
        std.debug.print("{s}: the output is a {s} {t}-endian ELF file of type {any} for machine {any}, not a 64-bit little-endian EXEC for {any}\n", .{
            path, if (header.is_64) "64-bit" else "32-bit", header.endian, header.type, header.machine, machine,
        });
        return error.WrongElfKind;
    }

    var loads: usize = 0;
    var headers = header.iterateProgramHeaders(&reader);
    while (try headers.next()) |program_header| switch (program_header.p_type) {
        std.elf.PT_LOAD => loads += 1,
        std.elf.PT_INTERP, std.elf.PT_DYNAMIC => {
            std.debug.print("{s}: the output has a {s} program header, so it is not statically linked\n", .{
                path, if (program_header.p_type == std.elf.PT_INTERP) "PT_INTERP" else "PT_DYNAMIC",
            });
            return error.NotStatic;
        },
        else => {},
    };
    if (loads == 0) {
        std.debug.print("{s}: the output has no PT_LOAD program header\n", .{path});
        return error.NoLoadSegment;
    }
}
