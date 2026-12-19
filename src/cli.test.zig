const std = @import("std");
const build_options = @import("build_options");
const corpus_paths = @import("corpus_paths");

var g_threaded: ?std.Io.Threaded = null;
fn testIo() std.Io {
    if (g_threaded == null) g_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    return g_threaded.?.io();
}

fn runSx(a: std.mem.Allocator, args: []const []const u8) !std.process.RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, corpus_paths.sx_exe);
    try argv.appendSlice(a, args);
    return std.process.run(a, testIo(), .{ .argv = argv.items });
}

test "an unknown flag exits 1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try runSx(arena.allocator(), &.{ "build", "cli-error.sx", "--not-a-real-flag" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expectEqualStrings("error: unknown flag '--not-a-real-flag'\n", r.stderr);
}

test "an unknown command prints usage and exits 1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try runSx(arena.allocator(), &.{ "biuld", "cli-error.sx" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expect(std.mem.startsWith(u8, r.stderr, "Usage: sx "));
}

test "sx without arguments prints usage and exits 0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try runSx(arena.allocator(), &.{});
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    try std.testing.expect(std.mem.startsWith(u8, r.stderr, "Usage: sx "));
}

test "--version and -V print the compiler version to stdout and exit 0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const expected = "sx " ++ build_options.version ++ "\n";
    for ([_][]const u8{ "--version", "-V" }) |flag| {
        const r = try runSx(arena.allocator(), &.{flag});
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
        try std.testing.expectEqualStrings(expected, r.stdout);
        try std.testing.expectEqualStrings("", r.stderr);
    }
}

test "a symlinked sx finds its sibling library outside the repository" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.symLink(io, corpus_paths.sx_exe, "bin/sx", .{});
    try tmp.dir.writeFile(io, .{
        .sub_path = "sample.sx",
        .data = "@import \"modules/std.sx\";\nmain :: () { print(\"ok\\n\"); }\n",
    });

    const link_sx = try std.fs.path.join(a, &.{ abs_tmp, "bin", "sx" });
    const r = try std.process.run(a, io, .{
        .argv = &.{ link_sx, "run", "sample.sx" },
        .cwd = .{ .path = abs_tmp },
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    try std.testing.expectEqualStrings("ok\n", r.stdout);
}

test "--uses-non-exempt-encryption writes ITSAppUsesNonExemptEncryption into the bundle's Info.plist" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    const dir = try std.fs.path.join(a, &.{ std.fs.path.dirname(corpus_paths.examples_dir).?, ".sx-tmp", try std.fmt.allocPrint(a, "cli-uses-non-exempt-encryption-{d}", .{std.c.getpid()}) });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, dir);
    defer cwd.deleteTree(io, dir) catch {};
    const src = try std.fs.path.join(a, &.{ dir, "main.sx" });
    try cwd.writeFile(io, .{ .sub_path = src, .data = "@import \"modules/std.sx\";\n\nmain :: () {}\n" });
    const app = try std.fs.path.join(a, &.{ dir, "Probe.app" });
    const r = try runSx(a, &.{ "build", src, "-o", try std.fs.path.join(a, &.{ dir, "Probe" }), "--bundle", app, "--bundle-id", "co.example.probe", "--uses-non-exempt-encryption", "false" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    const plist = try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ app, "Contents", "Info.plist" }), a, .unlimited);
    try std.testing.expect(std.mem.indexOf(u8, plist, "<key>ITSAppUsesNonExemptEncryption</key>\n    <false/>") != null);
}

test "a build flag sets its @BuildOptions field over the value of @run, and a field without its flag keeps the @run value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const dir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    try tmp.dir.writeFile(io, .{
        .sub_path = "options.sx",
        .data =
        \\@import "modules/std.sx";
        \\@import "modules/build.sx";
        \\
        \\configure :: () {
        \\    opts := @buildOptions();
        \\    opts.outputPath = "run-out";
        \\    opts.bundlePath = "run.app";
        \\    opts.bundleId = "run.id";
        \\    opts.appVersion = "1.0.0";
        \\    opts.buildNumber = "1";
        \\    opts.usesNonExemptEncryption = true;
        \\    opts.codesignIdentity = "run-identity";
        \\    opts.provisioningProfile = "run.mobileprovision";
        \\    opts.manifestPath = "run.xml";
        \\    opts.keystorePath = "run.keystore";
        \\    opts.linkerScript = "run.ld";
        \\    opts.entry = "run_entry";
        \\}
        \\@run configure();
        \\
        \\build :: (opt: *@BuildOptions) -> bool {
        \\    print("{} {} {} {} {} {}\n", opt.outputPath, opt.bundlePath, opt.bundleId, opt.appVersion, opt.buildNumber, opt.usesNonExemptEncryption);
        \\    print("{} {} {} {} {} {}\n", opt.codesignIdentity, opt.provisioningProfile, opt.manifestPath, opt.keystorePath, opt.linkerScript, opt.entry);
        \\    return true;
        \\}
        \\@run @onBuild(build);
        \\
        \\main :: () { }
        \\
        ,
    });
    for ([_]struct { flags: []const []const u8, stdout: []const u8 }{
        .{
            .flags = &.{},
            .stdout = "run-out run.app run.id 1.0.0 1 true\nrun-identity run.mobileprovision run.xml run.keystore run.ld run_entry\n",
        },
        .{
            .flags = &.{
                "-o",                           "cli-out",
                "--bundle",                     "cli.app",
                "--bundle-id",                  "cli.id",
                "--app-version",                "2.0.0",
                "--build-number",               "2",
                "--uses-non-exempt-encryption", "false",
                "--codesign-identity",          "cli-identity",
                "--provisioning-profile",       "cli.mobileprovision",
                "--manifest",                   "cli.xml",
                "--keystore",                   "cli.keystore",
                "--linker-script",              "cli.ld",
                "--entry",                      "cli_entry",
            },
            .stdout = "cli-out cli.app cli.id 2.0.0 2 false\ncli-identity cli.mobileprovision cli.xml cli.keystore cli.ld cli_entry\n",
        },
        .{
            .flags = &.{ "--apk", "cli.apk" },
            .stdout = "run-out cli.apk run.id 1.0.0 1 true\nrun-identity run.mobileprovision run.xml run.keystore run.ld run_entry\n",
        },
    }) |case| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ corpus_paths.sx_exe, "build", "options.sx" });
        try argv.appendSlice(a, case.flags);
        const r = try std.process.run(a, io, .{ .argv = argv.items, .cwd = .{ .path = dir } });
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
        try std.testing.expectEqualStrings(case.stdout, r.stdout);
    }
}

test "a call of an @intrinsic of another architecture than the target's is an error at the call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    // SSE2 is in every x86-64 CPU, so the declaration needs no `@cpu.require`.
    try tmp.dir.createDirPath(io, "lib/modules/std/arch");
    try tmp.dir.writeFile(io, .{
        .sub_path = "lib/modules/std/arch/probe.sx",
        .data = "probe :: scope {\n    madd :: (a: @Vector(8, i16), b: @Vector(8, i16)) -> @Vector(4, i32) @intrinsic(\"llvm.x86.sse2.pmadd.wd\");\n}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "main.sx",
        .data = "@import \"modules/std.sx\";\n@import \"modules/std/arch/probe.sx\";\n\nmain :: () {\n    a : @Vector(8, i16) = .[1, 2, 3, 4, 5, 6, 7, 8];\n    print(\"{}\\n\", probe.madd(a, a)[0]);\n}\n",
    });

    var env = std.process.Environ.Map.init(a);
    try env.put("SX_STDLIB_PATH", try std.fs.path.join(a, &.{ abs_tmp, "lib" }));
    const r = try std.process.run(a, io, .{
        .argv = &.{ corpus_paths.sx_exe, "build", "main.sx", "--target", "aarch64-linux-gnu", "-o", "main" },
        .cwd = .{ .path = abs_tmp },
        .environ_map = &env,
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, "'llvm.x86.sse2.pmadd.wd' is an intrinsic of 'x86', and the target is not") != null);
}

test "sx --batch answers each job with the exit, stdout and stderr that the command gives in a process of its own" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const abs_tmp = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    try tmp.dir.writeFile(io, .{ .sub_path = "good.sx", .data = "@import \"modules/std.sx\";\nmain :: () -> i32 { print(\"hi\\n\"); 0 }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.sx", .data = "@import \"modules/std.sx\";\nmain :: () -> i32 { x : i32 = \"a\"; x }\n" });

    const jobs = [_][]const []const u8{
        &.{ "ir", "good.sx", "--opt", "0" },
        &.{ "ir", "bad.sx", "--opt", "0" },
        &.{ "ir", "good.sx", "--opt", "0" },
    };
    var records: std.ArrayList(u8) = .empty;
    for (jobs) |job| {
        try records.print(a, "{d}\x00", .{job.len});
        for (job) |arg| try records.print(a, "{s}\x00", .{arg});
    }
    var child = try std.process.spawn(io, .{
        .argv = &.{ corpus_paths.sx_exe, "--batch" },
        .cwd = .{ .path = abs_tmp },
        .stdin = .pipe,
        .stdout = .pipe,
    });
    try child.stdin.?.writeStreamingAll(io, records.items);
    child.stdin.?.close(io);
    child.stdin = null;
    var buf: [4096]u8 = undefined;
    var answers = child.stdout.?.readerStreaming(io, &buf);
    for (jobs) |job| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, corpus_paths.sx_exe);
        try argv.appendSlice(a, job);
        const alone = try std.process.run(a, io, .{ .argv = argv.items, .cwd = .{ .path = abs_tmp } });
        const header = try a.dupe(u8, try answers.interface.takeSentinel('\n'));
        const stdout = try answers.interface.readAlloc(a, alone.stdout.len);
        const stderr = try answers.interface.readAlloc(a, alone.stderr.len);
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "exit {d} {d} {d}", .{ alone.term.exited, alone.stdout.len, alone.stderr.len }), header);
        try std.testing.expectEqualStrings(alone.stdout, stdout);
        try std.testing.expectEqualStrings(alone.stderr, stderr);
    }
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(io));
}

test "sx --batch that starts with SIGCHLD ignored answers its job and exits" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const abs_tmp = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    try tmp.dir.writeFile(io, .{ .sub_path = "good.sx", .data = "@import \"modules/std.sx\";\nmain :: () -> i32 { 0 }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "jobs", .data = "4\x00ir\x00good.sx\x00--opt\x000\x00" });

    // exec keeps the ignored disposition that the trap sets.
    const r = try std.process.run(a, io, .{
        .argv = &.{ "/bin/sh", "-c", "trap '' CHLD; exec \"$0\" --batch < jobs", corpus_paths.sx_exe },
        .cwd = .{ .path = abs_tmp },
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromSeconds(60), .clock = .awake } },
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    try std.testing.expect(std.mem.startsWith(u8, r.stdout, "exit 0 "));
}

/// Runs `sx test` in `cwd` with stdout and stderr on pipes. The link of the
/// test binary needs the host environment, which `testIo` does not pass.
fn runSxTest(a: std.mem.Allocator, io: std.Io, cwd: []const u8, args: []const []const u8) !std.process.RunResult {
    const raw: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    const host: std.process.Environ = .{ .block = .{ .slice = std.mem.span(raw) } };
    var env = try host.createMap(a);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ corpus_paths.sx_exe, "test" });
    try argv.appendSlice(a, args);
    return std.process.run(a, io, .{ .argv = argv.items, .cwd = .{ .path = cwd }, .environ_map = &env });
}

/// Runs sx in `cwd` with the host environment, which a link needs.
fn runSxIn(a: std.mem.Allocator, io: std.Io, cwd: []const u8, args: []const []const u8) !std.process.RunResult {
    const raw: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    const host: std.process.Environ = .{ .block = .{ .slice = std.mem.span(raw) } };
    var env = try host.createMap(a);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, corpus_paths.sx_exe);
    try argv.appendSlice(a, args);
    return std.process.run(a, io, .{ .argv = argv.items, .cwd = .{ .path = cwd }, .environ_map = &env });
}

test "sx test exits 1 when no test matches a filter, and 0 with --allow-empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    // The runtime-only file is selected in the test binary, the file with a
    // comptime stage in the compiler.
    try tmp.dir.writeFile(io, .{
        .sub_path = "runtime.sx",
        .data = "@import \"modules/std.sx\";\n\n@test(\"one passes\") {\n    try test.expectEqual(1, 1);\n}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "both.sx",
        .data = "@import \"modules/std.sx\";\n\n@test(\"one passes\", stage = .both) {\n    try test.expectEqual(1, 1);\n}\n",
    });

    // `packages` holds a test file in each of two directories, so `sx test`
    // compiles two packages.
    try tmp.dir.createDirPath(io, "packages/a");
    try tmp.dir.createDirPath(io, "packages/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "packages/a/a.sx", .data = "@import \"modules/std.sx\";\n\n@test(\"one passes\") {\n    try test.expectEqual(1, 1);\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "packages/b/b.sx", .data = "@import \"modules/std.sx\";\n\n@test(\"one passes\") {\n    try test.expectEqual(1, 1);\n}\n" });

    const runs = [_][]const []const u8{
        &.{"runtime.sx"},
        &.{"both.sx"},
        &.{"packages"},
        &.{ "packages", "--list" },
    };
    for (runs) |run| {
        const none = try runSxTest(a, io, abs_tmp, try std.mem.concat(a, []const u8, &.{ run, &.{ "--filter", "no_such_test" } }));
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, none.term);
        try std.testing.expect(std.mem.endsWith(u8, none.stderr, "error: no test matches the filter 'no_such_test' (--allow-empty accepts a run of no test)\n"));

        const allowed = try runSxTest(a, io, abs_tmp, try std.mem.concat(a, []const u8, &.{ run, &.{ "--filter", "no_such_test", "--allow-empty" } }));
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, allowed.term);
    }
}

test "sx test of files in two directories compiles each directory into a binary of its own and sums their results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const abs_tmp = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];

    try tmp.dir.createDirPath(io, "left");
    try tmp.dir.createDirPath(io, "right");
    try tmp.dir.writeFile(io, .{
        .sub_path = "left/a.sx",
        .data = "@import \"modules/std.sx\";\n\n@test(\"left passes\", stage = .both) {\n    try test.expectEqual(1, 1);\n}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "right/b.sx",
        .data = "@import \"modules/std.sx\";\n\n@test(\"right passes\") {\n    try test.expectEqual(2, 2);\n}\n\n@test(\"right fails\") {\n    try test.expectEqual(2, 3);\n}\n",
    });

    const both = try runSxTest(a, io, abs_tmp, &.{"."});
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, both.term);
    try std.testing.expect(std.mem.indexOf(u8, both.stderr, "Compiled left/a.sx") != null);
    try std.testing.expect(std.mem.indexOf(u8, both.stderr, "Compiled right/b.sx") != null);
    try std.testing.expect(std.mem.indexOf(u8, both.stderr, "2 packages: 3 passed · 1 failed") != null);

    const filtered = try runSxTest(a, io, abs_tmp, &.{ ".", "--filter", "right passes" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, filtered.term);
    try std.testing.expect(std.mem.indexOf(u8, filtered.stderr, "2 packages: 1 passed") != null);
}

test "sx test of packages that stops on a failure leaves no file in .sx-tmp" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const abs_tmp = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];

    const passing = "@import \"modules/std.sx\";\n\n@test(\"passes\") {\n    try test.expectEqual(1, 1);\n}\n";
    for ([_][]const u8{ "a", "b", "c" }) |dir| try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a/a.sx", .data = "@import \"modules/std.sx\";\n\n@test(\"does not compile\") {\n    x : i32 = \"a\";\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/b.sx", .data = passing });
    try tmp.dir.writeFile(io, .{ .sub_path = "c/c.sx", .data = passing });

    const r = try runSxTest(a, io, abs_tmp, &.{ ".", "--no-cache", "--fail-fast" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, "error: the tests of a did not compile") != null);
    var left = try tmp.dir.openDir(io, ".sx-tmp", .{ .iterate = true });
    defer left.close(io);
    var it = left.iterate();
    try std.testing.expectEqual(@as(?std.Io.Dir.Entry, null), try it.next(io));
}

test "sx test of packages prints the sum as failed when a test binary ends on a signal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const abs_tmp = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];

    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.createDirPath(io, "b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/a.sx", .data = "@import \"modules/std.sx\";\n\n@test(\"traps\") {\n    @trap();\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/b.sx", .data = "@import \"modules/std.sx\";\n\n@test(\"passes\") {\n    try test.expectEqual(1, 1);\n}\n" });

    // With --direct the test runs in the binary's own process, so the trap
    // ends the binary.
    const r = try runSxTest(a, io, abs_tmp, &.{ ".", "--direct" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, "error: the test binary of a ended on signal") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, "  ✗  2 packages: 1 passed") != null);
}

test "sx test of packages does not lower a package of compile-time tests again when nothing changed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const abs_tmp = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];

    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.createDirPath(io, "b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/a.sx", .data = "@import \"modules/std.sx\";\n\n@test(\"compile time\", stage = .comptime) {\n    try test.expectEqual(1, 1);\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/b.sx", .data = "@import \"modules/std.sx\";\n\n@test(\"runtime\") {\n    try test.expectEqual(1, 1);\n}\n" });

    const first = try runSxTest(a, io, abs_tmp, &.{ ".", "--time" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, first.term);
    try std.testing.expect(std.mem.indexOf(u8, first.stderr, "\n  lower ") != null);

    const second = try runSxTest(a, io, abs_tmp, &.{ ".", "--time" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, second.term);
    try std.testing.expect(std.mem.indexOf(u8, second.stderr, "\n  lower ") == null);
    try std.testing.expect(std.mem.indexOf(u8, second.stderr, "2 packages: 2 passed") != null);
}

test "a failed test names the sx test command that runs it alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    try tmp.dir.writeFile(io, .{
        .sub_path = "fails.sx",
        .data = "@import \"modules/std.sx\";\n\n@test(\"it's wrong\") {\n    try test.expectEqual(1, 2);\n}\n\n@test(\"it's right\") {\n    try test.expectEqual(1, 1);\n}\n",
    });

    const r = try runSxTest(a, io, abs_tmp, &.{"fails.sx"});
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, "    run it again: sx test 'fails.sx::it'\\''s wrong' --exact\n") != null);

    const again = try runSxTest(a, io, abs_tmp, &.{ "fails.sx::it's wrong", "--exact" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, again.term);
    try std.testing.expect(std.mem.indexOf(u8, again.stderr, "0 passed · 1 failed") != null);
}

test "sx test --slowest with an integer that is not positive is an error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    try tmp.dir.writeFile(io, .{
        .sub_path = "one.sx",
        .data = "@import \"modules/std.sx\";\n\n@test(\"one passes\") {\n    try test.expectEqual(1, 1);\n}\n",
    });

    const r = try runSxTest(a, io, abs_tmp, &.{ "one.sx", "--slowest", "0" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expectEqualStrings("error: --slowest requires a positive integer, got '0'\n", r.stderr);
}

fn slowestLines(stderr: []const u8) !usize {
    const header = "Slowest tests:\n";
    const at = std.mem.indexOf(u8, stderr, header) orelse return error.TestUnexpectedResult;
    return std.mem.count(u8, stderr[at + header.len ..], "\n");
}

test "the test binary takes the argument after --slowest as the count only when it is a positive integer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    try tmp.dir.writeFile(io, .{
        .sub_path = "two.sx",
        .data = "@import \"modules/std.sx\";\n\n@test(\"first passes\") {\n    try test.expectEqual(1, 1);\n}\n\n@test(\"second passes\") {\n    try test.expectEqual(2, 2);\n}\n",
    });

    const built = try runSxTest(a, io, abs_tmp, &.{ "two.sx", "--no-run", "-o", "tbin" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, built.term);
    const tbin = try std.fs.path.join(a, &.{ abs_tmp, "tbin" });

    const counted = try std.process.run(a, io, .{ .argv = &.{ tbin, "--slowest", "1" }, .cwd = .{ .path = abs_tmp } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, counted.term);
    try std.testing.expectEqual(@as(usize, 1), try slowestLines(counted.stderr));

    const flagged = try std.process.run(a, io, .{ .argv = &.{ tbin, "--slowest", "--verbose" }, .cwd = .{ .path = abs_tmp } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, flagged.term);
    try std.testing.expectEqual(@as(usize, 2), try slowestLines(flagged.stderr));
    try std.testing.expect(std.mem.indexOf(u8, flagged.stderr, "PASS  second passes") != null);
}

test "sx test with stderr on a pipe writes a progress line each interval while the compile runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    try tmp.dir.writeFile(io, .{
        .sub_path = "slow.sx",
        .data =
        \\@import "modules/std.sx";
        \\
        \\slowCompile :: () -> i64 {
        \\    c.usleep(2_300_000);
        \\    return 1;
        \\}
        \\
        \\SLOW :: @run slowCompile();
        \\
        \\@test("a compile that sleeps passes") {
        \\    try test.expectEqual(SLOW, 1);
        \\}
        \\
        ,
    });

    const r = try runSxTest(a, io, abs_tmp, &.{ "--progress-interval", "1", "slow.sx" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    const compiled = std.mem.indexOf(u8, r.stderr, "  ✓ Compiled slow.sx  (") orelse return error.TestUnexpectedResult;
    var lines = std.mem.tokenizeScalar(u8, r.stderr[0..compiled], '\n');
    var progress_lines: usize = 0;
    while (lines.next()) |line| {
        try std.testing.expect(std.mem.startsWith(u8, line, "  ⋯ Compiling slow.sx... ("));
        try std.testing.expect(std.mem.endsWith(u8, line, "s)"));
        progress_lines += 1;
    }
    try std.testing.expect(progress_lines >= 2);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr[compiled..], "Compiling") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, "1 passed") != null);
}

test "sx test with stderr on a pipe writes no progress line when the compile ends within the interval" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    try tmp.dir.writeFile(io, .{
        .sub_path = "quick.sx",
        .data = "@import \"modules/std.sx\";\n\n@test(\"a short compile passes\") {\n    try test.expectEqual(1, 1);\n}\n",
    });

    const t0 = std.Io.Timestamp.now(io, .awake);
    const r = try runSxTest(a, io, abs_tmp, &.{ "--progress-interval", "120", "quick.sx" });
    const secs = t0.durationTo(std.Io.Timestamp.now(io, .awake)).toSeconds();
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    try std.testing.expect(std.mem.startsWith(u8, r.stderr, "  ✓ Compiled quick.sx  ("));
    try std.testing.expect(secs < 120);
}

test "sx test compiles the test binary again after a change to an @source file or to a header that it includes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    try tmp.dir.writeFile(io, .{
        .sub_path = "value.sx",
        .data =
        \\@import "modules/std.sx";
        \\
        \\lib :: @import c {
        \\    @source "value.c";
        \\};
        \\repro_value :: () -> i32 @extern(lib);
        \\
        \\@test("the C source gives 1") {
        \\    try test.expectEqual(repro_value(), 1);
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "offset.h", .data = "#define REPRO_OFFSET 0\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "value.c", .data = "#include \"offset.h\"\nint repro_value(void) { return 1 + REPRO_OFFSET; }\n" });
    const first = try runSxTest(a, io, abs_tmp, &.{"value.sx"});
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, first.term);

    try tmp.dir.writeFile(io, .{ .sub_path = "value.c", .data = "#include \"offset.h\"\nint repro_value(void) { return 2 + REPRO_OFFSET; }\n" });
    const source_changed = try runSxTest(a, io, abs_tmp, &.{"value.sx"});
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, source_changed.term);
    try std.testing.expect(std.mem.indexOf(u8, source_changed.stderr, "actual: 2") != null);

    try tmp.dir.writeFile(io, .{ .sub_path = "offset.h", .data = "#define REPRO_OFFSET 1\n" });
    const header_changed = try runSxTest(a, io, abs_tmp, &.{"value.sx"});
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, header_changed.term);
    try std.testing.expect(std.mem.indexOf(u8, header_changed.stderr, "actual: 3") != null);
}

test "sx test compiles the test binary again after a change to a header that an @source file includes with angle brackets through an @include directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    try tmp.dir.writeFile(io, .{
        .sub_path = "value.sx",
        .data =
        \\@import "modules/std.sx";
        \\
        \\lib :: @import c {
        \\    @include "inc/anchor.h";
        \\    @source "value.c";
        \\};
        \\repro_value :: () -> i32 @extern(lib);
        \\
        \\@test("the C source gives 1") {
        \\    try test.expectEqual(repro_value(), 1);
        \\}
        \\
        ,
    });
    try tmp.dir.createDirPath(io, "inc");
    try tmp.dir.writeFile(io, .{ .sub_path = "inc/anchor.h", .data = "int repro_value(void);\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "inc/offset.h", .data = "#define REPRO_OFFSET 0\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "value.c", .data = "#include <offset.h>\nint repro_value(void) { return 1 + REPRO_OFFSET; }\n" });
    const first = try runSxTest(a, io, abs_tmp, &.{"value.sx"});
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, first.term);

    try tmp.dir.writeFile(io, .{ .sub_path = "inc/offset.h", .data = "#define REPRO_OFFSET 1\n" });
    const header_changed = try runSxTest(a, io, abs_tmp, &.{"value.sx"});
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, header_changed.term);
    try std.testing.expect(std.mem.indexOf(u8, header_changed.stderr, "actual: 2") != null);
}

test "sx test compiles the test binary again after a change to an @source file of a module that a module-scope inline if imports" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    try tmp.dir.writeFile(io, .{
        .sub_path = "value.sx",
        .data =
        \\@import "modules/std.sx";
        \\
        \\inline if true {
        \\    @import "unit.sx";
        \\}
        \\
        \\@test("the C source gives 1") {
        \\    try test.expectEqual(repro_value(), 1);
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "unit.sx", .data = "lib :: @import c {\n    @source \"value.c\";\n};\nrepro_value :: () -> i32 @extern(lib);\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "value.c", .data = "int repro_value(void) { return 1; }\n" });
    const first = try runSxTest(a, io, abs_tmp, &.{"value.sx"});
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, first.term);

    try tmp.dir.writeFile(io, .{ .sub_path = "value.c", .data = "int repro_value(void) { return 2; }\n" });
    const source_changed = try runSxTest(a, io, abs_tmp, &.{"value.sx"});
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, source_changed.term);
    try std.testing.expect(std.mem.indexOf(u8, source_changed.stderr, "actual: 2") != null);
}

test "sx run --cache lowers the program again after a change to a header that it declares" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    try tmp.dir.writeFile(io, .{
        .sub_path = "main.sx",
        .data =
        \\@import "modules/std.sx";
        \\
        \\lib :: @import c {
        \\    @include "scale.h";
        \\    @source "scale.c";
        \\};
        \\
        \\main :: () {
        \\    print("{}\n", lib.repro_scale(21));
        \\}
        \\
        ,
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "scale.h", .data = "int repro_scale(int x);\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "scale.c", .data = "#include \"scale.h\"\nint repro_scale(int x) { return x * 2; }\n" });
    const argv: []const []const u8 = &.{ corpus_paths.sx_exe, "run", "--cache", "main.sx" };
    const first = try std.process.run(a, io, .{ .argv = argv, .cwd = .{ .path = abs_tmp } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, first.term);
    try std.testing.expectEqualStrings("42\n", first.stdout);

    try tmp.dir.writeFile(io, .{ .sub_path = "scale.h", .data = "int repro_scale(int x, int y);\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "scale.c", .data = "#include \"scale.h\"\nint repro_scale(int x, int y) { return x * y; }\n" });
    const header_changed = try std.process.run(a, io, .{ .argv = argv, .cwd = .{ .path = abs_tmp } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, header_changed.term);
    try std.testing.expect(std.mem.indexOf(u8, header_changed.stderr, "'repro_scale' expects 2 arguments, but 1 was given") != null);
}

test "sx run of a program whose JIT fails and whose AOT build exits non-zero exits with its code and leaves no file in $TMPDIR" {
    // libc.so.6 exports pthread_atfork only as a non-default version, which
    // the JIT does not find. The link takes it from libc_nonshared.a.
    if (!@import("builtin").target.isGnuLibC()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const abs_tmp = dirbuf[0..dirlen];

    try tmp.dir.createDirPath(io, "scratch");
    try tmp.dir.writeFile(io, .{
        .sub_path = "atfork.sx",
        .data =
        \\libc :: @library "c";
        \\pthread_atfork :: (prepare: *void, parent: *void, child: *void) -> i32 @extern(libc);
        \\
        \\main :: () -> i32 {
        \\    _ = pthread_atfork(null, null, null);
        \\    3
        \\}
        \\
        ,
    });
    const raw: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    const host: std.process.Environ = .{ .block = .{ .slice = std.mem.span(raw) } };
    var env = try host.createMap(a);
    try env.put("TMPDIR", try std.fs.path.join(a, &.{ abs_tmp, "scratch" }));
    const r = try std.process.run(a, io, .{
        .argv = &.{ corpus_paths.sx_exe, "run", "atfork.sx" },
        .cwd = .{ .path = abs_tmp },
        .environ_map = &env,
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 3 }, r.term);

    const scratch = try tmp.dir.openDir(io, "scratch", .{ .iterate = true });
    defer scratch.close(io);
    var it = scratch.iterate();
    if (try it.next(io)) |entry| {
        std.debug.print("left in $TMPDIR: {s}\n", .{entry.name});
        return error.TestExpectedEmptyTmpdir;
    }
}

test "sx build --compile-only writes the relocatable object of a sox program and links nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const dir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    try tmp.dir.writeFile(io, .{ .sub_path = "app.sx", .data = "start :: () -> i64 @abi(.c) @export(\"_start\") { return 7; }\n" });

    const r = try std.process.run(a, io, .{
        .argv = &.{ corpus_paths.sx_exe, "build", "app.sx", "--target", "aarch64-sox", "--compile-only", "--opt", "2" },
        .cwd = .{ .path = dir },
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    try std.testing.expectEqualStrings("compiled: app.o\n", r.stderr);
    const bytes = try tmp.dir.readFileAlloc(io, "app.o", a, .limited(1 << 20));
    const header = std.mem.bytesToValue(std.elf.Elf64.Ehdr, bytes[0..@sizeOf(std.elf.Elf64.Ehdr)]);
    try std.testing.expectEqual(std.elf.ET.REL, header.type);
    try std.testing.expectEqual(std.elf.EM.AARCH64, header.machine);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "app", .{}));
}

test "a --sysroot that names no directory is an error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const dir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    try tmp.dir.writeFile(io, .{ .sub_path = "ret7.sx", .data = "main :: () -> i32 { return 7; }\n" });

    const missing = try std.fs.path.join(a, &.{ dir, "no_such_sysroot" });
    const r = try runSxIn(a, io, dir, &.{ "build", "--sysroot", missing, "ret7.sx", "-o", "ret7" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "error: --sysroot '{s}' is not a directory\n", .{missing}), r.stderr);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "ret7", .{}));
}

test "an @source file compiles against the C headers of the --sysroot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const dir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    try tmp.dir.createDirPath(io, "empty_sysroot");
    try tmp.dir.writeFile(io, .{ .sub_path = "puts7.c", .data = "#include <stdio.h>\nint puts7(void) { return puts(\"7\"); }\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "use.sx",
        .data =
        \\lib :: @import c {
        \\    @source "puts7.c";
        \\};
        \\puts7 :: () -> i32 @extern(lib);
        \\main :: () -> i32 { return puts7(); }
        \\
        ,
    });

    const r = try runSxIn(a, io, dir, &.{ "build", "--sysroot", "empty_sysroot", "use.sx", "-o", "use" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, "'stdio.h' file not found") != null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "use", .{}));
}

test "--code-model kernel on an AArch64 target is an error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try runSx(arena.allocator(), &.{ "build", "cli-error.sx", "--target", "aarch64-none", "--code-model", "kernel" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expectEqualStrings("error: --code-model kernel is not a code model of the target 'aarch64-unknown-none-elf'\n", r.stderr);
}

test "--code-model large on an AArch64 ELF target with PIC is an error that names --reloc-model static" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const r = try runSx(arena.allocator(), &.{ "build", "cli-error.sx", "--target", "aarch64-none", "--code-model", "large" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expectEqualStrings("error: --code-model large on the target 'aarch64-unknown-none-elf' takes --reloc-model static\n", r.stderr);
}

test "a linker script on a hosted target is an error at the link, from the flag and from @BuildOptions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const dir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    try tmp.dir.writeFile(io, .{ .sub_path = "flag.sx", .data = "main :: () { }\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "options.sx",
        .data = "@import \"modules/build.sx\";\n\nconfigure :: () {\n    opts := @buildOptions();\n    opts.linkerScript = \"kernel.ld\";\n}\n@run configure();\n\nmain :: () { }\n",
    });
    const refusal = "error: --linker-script applies to a .none or .sox target alone\n";
    for ([_][]const []const u8{
        &.{ corpus_paths.sx_exe, "build", "flag.sx", "--linker-script", "kernel.ld" },
        &.{ corpus_paths.sx_exe, "build", "options.sx" },
    }) |argv| {
        const r = try std.process.run(a, io, .{ .argv = argv, .cwd = .{ .path = dir } });
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
        try std.testing.expect(std.mem.startsWith(u8, r.stderr, refusal));
    }
}

test "a wasm32 program with bare function values compiles at opt 0 and opt 3" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const example = try std.fs.path.join(a, &.{ corpus_paths.examples_dir, "platform", "1668-platform-wasm-function-values.sx" });
    for ([_][]const u8{ "0", "3" }) |opt| {
        const r = try runSx(a, &.{ "ir", example, "--target", "wasm", "--opt", opt });
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
    }
}

test "sx ir-dump --target lowers the branch that the target selects and prunes the other" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const dir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    try tmp.dir.writeFile(io, .{
        .sub_path = "target.sx",
        .data = "@import \"modules/build.sx\";\nmain :: () { inline if @host.os == .linux { x: i64 = \"bad\"; } }\n",
    });
    const linux = try std.process.run(a, io, .{ .argv = &.{ corpus_paths.sx_exe, "ir-dump", "--target", "x86_64-linux", "target.sx" }, .cwd = .{ .path = dir } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, linux.term);
    try std.testing.expect(std.mem.indexOf(u8, linux.stderr, "cannot initialize 'x' of type 'i64'") != null);
    const macos = try std.process.run(a, io, .{ .argv = &.{ corpus_paths.sx_exe, "ir-dump", "--target", "macos", "target.sx" }, .cwd = .{ .path = dir } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, macos.term);
}

test "a std module that the imports of core reach lowers as the entry file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try std.process.run(a, testIo(), .{
        .argv = &.{ corpus_paths.sx_exe, "ir-dump", "library/modules/std/c.sx" },
        .cwd = .{ .path = corpus_paths.build_root },
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
}

test "the unit tests run with the library of this checkout as SX_STDLIB_PATH, whatever value the build inherits" {
    const value = std.c.getenv("SX_STDLIB_PATH") orelse return error.TestExpectedStdlibPath;
    try std.testing.expectEqualStrings(corpus_paths.library_dir, std.mem.span(value));
}

test "a configure for an OS other than the host's runs no g++, and the clang_shim.cpp compile carries the target and the CPU of the build" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const dir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    // With an LLVM prefix that holds no headers, the compile of the shim
    // fails at its first LLVM header, and the compile of sx, which links the
    // shim object, never starts. The prefix is also new to the build cache,
    // so the build runs the compile and prints its command. The PATH of the
    // build is the empty prefix: it holds no g++.
    const target = if (@import("builtin").os.tag == .linux) "aarch64-macos" else "x86_64-linux-gnu";
    const raw: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    var env = try std.process.Environ.createMap(.{ .block = .{ .slice = std.mem.span(raw) } }, a);
    try env.put("PATH", dir);
    const r = try std.process.run(a, io, .{
        .argv = &.{
            corpus_paths.zig_exe,
            "build",
            "sx",
            try std.fmt.allocPrint(a, "-Dtarget={s}", .{target}),
            "-Dcpu=baseline",
            try std.fmt.allocPrint(a, "-Dllvm-prefix={s}", .{dir}),
            "--prefix",
            try std.fs.path.join(a, &.{ dir, "out" }),
            "--verbose",
        },
        .cwd = .{ .path = corpus_paths.build_root },
        .environ_map = &env,
    });
    var lines = std.mem.splitScalar(u8, r.stderr, '\n');
    const command = while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "clang_shim.cpp") != null) break line;
    } else return error.TestExpectedShimCompile;
    try std.testing.expect(std.mem.indexOf(u8, command, try std.fmt.allocPrint(a, "-target {s} ", .{target})) != null);
    try std.testing.expect(std.mem.indexOf(u8, command, "-mcpu=baseline ") != null);
}

test "the corpus run of zig build gives sx the library of this checkout over a conflicting SX_STDLIB_PATH" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const dir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    try tmp.dir.createDirPath(io, "modules");
    try tmp.dir.writeFile(io, .{ .sub_path = "modules/std.sx", .data = "ShadowLibraryOnly :: 1;\n" });
    const raw: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    var env = try std.process.Environ.createMap(.{ .block = .{ .slice = std.mem.span(raw) } }, a);
    try env.put("SX_STDLIB_PATH", dir);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ corpus_paths.zig_exe, "build", "test-corpus", "-Dname=examples/generics/0205-generics-generic-method-dot-call.sx" });
    try argv.appendSlice(a, corpus_paths.configure_args);
    // The corpus runner fails when the name selects no example.
    const r = try std.process.run(a, io, .{
        .argv = argv.items,
        .cwd = .{ .path = corpus_paths.build_root },
        .environ_map = &env,
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
}

test "an option of the installed sx given two times fails the configure with the error of the option and no panic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw: [*:null]const ?[*:0]const u8 = @ptrCast(std.c.environ);
    var env = try std.process.Environ.createMap(.{ .block = .{ .slice = std.mem.span(raw) } }, a);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ corpus_paths.zig_exe, "build", "-l" });
    try argv.appendSlice(a, corpus_paths.configure_args);
    try argv.appendSlice(a, &.{ "-Dversion=1", "-Dversion=2" });
    const r = try std.process.run(a, testIo(), .{
        .argv = argv.items,
        .cwd = .{ .path = corpus_paths.build_root },
        .environ_map = &env,
    });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, r.term);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, "error: Expected -Dversion to be a string, but received a list.") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, "panic") == null);
}
