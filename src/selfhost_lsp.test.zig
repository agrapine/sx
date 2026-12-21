const std = @import("std");
const corpus_paths = @import("corpus_paths");

// The installed sx builds compiler/driver/main.sx, and an editor session runs
// `sx-boot lsp` through its stdin and stdout. The program prints at compile
// time: the server sends that output to its stderr, not into the messages on
// its stdout. The server starts outside the workspace, and app/view.sx spells
// its import from the workspace root.

const main_source =
    \\@import "modules/std.sx";
    \\
    \\Point :: struct {
    \\    x: i64;
    \\    y: i64;
    \\}
    \\
    \\add :: (a: i64, b: i64) -> i64 {
    \\    return a + b;
    \\}
    \\
    \\main :: () {
    \\    p := Point{ x = 1, y = 2 };
    \\    total := add(p.x, p.y);
    \\    print("{}\n", total + ANNOUNCED);
    \\}
    \\
    \\announce :: () -> i64 {
    \\    print("compile time\n");
    \\    return 0;
    \\}
    \\
    \\ANNOUNCED :: @run announce();
    \\
    \\@import "app/view.sx";
    \\
    \\uses :: () -> i64 => one();
    \\
;

const Session = struct {
    a: std.mem.Allocator,
    io: std.Io,
    child: std.process.Child,
    reader: std.Io.File.Reader,

    fn send(self: *Session, body: []const u8) !void {
        const stdin = self.child.stdin.?;
        try stdin.writeStreamingAll(self.io, try std.fmt.allocPrint(self.a, "Content-Length: {d}\r\n\r\n", .{body.len}));
        try stdin.writeStreamingAll(self.io, body);
    }

    fn receive(self: *Session) !std.json.Value {
        const r = &self.reader.interface;
        var length: ?usize = null;
        while (true) {
            const line = std.mem.trimEnd(u8, try r.takeSentinel('\n'), "\r");
            if (line.len == 0) break;
            if (std.mem.startsWith(u8, line, "Content-Length: ")) length = try std.fmt.parseInt(usize, line["Content-Length: ".len..], 10);
        }
        const body = try r.readAlloc(self.a, length orelse return error.MissingContentLength);
        return std.json.parseFromSliceLeaky(std.json.Value, self.a, body, .{});
    }

    fn request(self: *Session, id: i64, method: []const u8, params: []const u8) !std.json.Value {
        try self.send(try std.fmt.allocPrint(self.a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ id, method, params }));
        const answer = try self.receive();
        try std.testing.expectEqual(id, answer.object.get("id").?.integer);
        return answer;
    }

    fn notify(self: *Session, method: []const u8, params: []const u8) !void {
        try self.send(try std.fmt.allocPrint(self.a, "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{s}}}", .{ method, params }));
    }

    /// The diagnostics of the next `publishDiagnostics`, which must be for `uri`.
    fn diagnostics(self: *Session, uri: []const u8) ![]std.json.Value {
        const note = try self.receive();
        try std.testing.expectEqualStrings("textDocument/publishDiagnostics", note.object.get("method").?.string);
        const params = note.object.get("params").?.object;
        try std.testing.expectEqualStrings(uri, params.get("uri").?.string);
        return params.get("diagnostics").?.array.items;
    }
};

fn jsonString(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, s, .{});
}

fn position(a: std.mem.Allocator, uri: []const u8, line: usize, character: usize) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":{s}}},\"position\":{{\"line\":{d},\"character\":{d}}}}}", .{ try jsonString(a, uri), line, character });
}

fn expectPosition(value: std.json.Value, line: i64, character: i64) !void {
    try std.testing.expectEqual(line, value.object.get("line").?.integer);
    try std.testing.expectEqual(character, value.object.get("character").?.integer);
}

fn startSession(a: std.mem.Allocator, io: std.Io, sx_boot: []const u8, cwd: []const u8, env: *const std.process.Environ.Map, read_buf: []u8) !Session {
    var session: Session = .{
        .a = a,
        .io = io,
        .child = try std.process.spawn(io, .{
            .argv = &.{ sx_boot, "lsp" },
            .cwd = .{ .path = cwd },
            .environ_map = env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }),
        .reader = undefined,
    };
    session.reader = session.child.stdout.?.readerStreaming(io, read_buf);
    return session;
}

fn endSession(session: *Session) !void {
    const shutdown = try session.request(99, "shutdown", "null");
    try std.testing.expect(shutdown.object.get("result").? == .null);
    try session.notify("exit", "null");
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try session.child.wait(session.io));
}

/// The resident memory of process `pid`, in KiB.
fn residentKiB(a: std.mem.Allocator, io: std.Io, pid: std.process.Child.Id) !u64 {
    if (@import("builtin").os.tag == .linux) {
        const file = try std.Io.Dir.cwd().openFile(io, try std.fmt.allocPrint(a, "/proc/{d}/status", .{pid}), .{});
        defer file.close(io);
        // procfs gives the file a size of 0, where a positional reader stops.
        var reader = file.readerStreaming(io, &.{});
        const status = try reader.interface.allocRemaining(a, .limited(1 << 16));
        var lines = std.mem.splitScalar(u8, status, '\n');
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "VmRSS:")) return std.fmt.parseInt(u64, std.mem.trim(u8, line["VmRSS:".len..], " \tkB"), 10);
        }
        return error.MissingVmRSS;
    }
    const ps = try std.process.run(a, io, .{ .argv = &.{ "ps", "-o", "rss=", "-p", try std.fmt.allocPrint(a, "{d}", .{pid}) } });
    return std.fmt.parseInt(u64, std.mem.trim(u8, ps.stdout, " \n"), 10);
}

/// 300 completion and 300 hover requests that reach into the std import
/// closure of `<workspace>/main.sx` leave the resident memory of the server
/// within 16 MiB of its size after the first completion and hover.
fn expectSteadyMemory(a: std.mem.Allocator, io: std.Io, sx_boot: []const u8, dir: []const u8, workspace: []const u8, env: *const std.process.Environ.Map) !void {
    const uri = try std.fmt.allocPrint(a, "file://{s}/main.sx", .{workspace});
    var read_buf: [4096]u8 = undefined;
    var session = try startSession(a, io, sx_boot, dir, env, &read_buf);
    errdefer session.child.kill(io);
    _ = try session.request(1, "initialize", try std.fmt.allocPrint(a, "{{\"rootUri\":{s},\"capabilities\":{{}}}}", .{try jsonString(a, try std.fmt.allocPrint(a, "file://{s}", .{workspace}))}));
    // `add` on line 13 and `print` on line 14.
    const completion = try position(a, uri, 13, 15);
    const hover = try position(a, uri, 14, 5);
    _ = try session.request(2, "textDocument/completion", completion);
    _ = try session.request(3, "textDocument/hover", hover);
    const before = try residentKiB(a, io, session.child.id.?);
    var id: i64 = 10;
    while (id < 610) : (id += 2) {
        _ = try session.request(id, "textDocument/completion", completion);
        _ = try session.request(id + 1, "textDocument/hover", hover);
    }
    const after = try residentKiB(a, io, session.child.id.?);
    if (after > before + 16 * 1024) {
        std.debug.print("the resident memory of sx-boot lsp went from {d} KiB to {d} KiB\n", .{ before, after });
        return error.MemoryGrew;
    }
    try endSession(&session);
}

/// An editor starts the server with no environment, from a folder that holds
/// the workspace and a toolchain with the library next to its executable, and
/// gives the executable as a path relative to that folder. The server enters
/// the workspace and still finds the library: the check of `main.sx` reports
/// no error, and `print` resolves into std.
fn expectLibraryBesideExecutable(a: std.mem.Allocator, io: std.Io, sx_boot: []const u8, dir: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const home = try std.fs.path.join(a, &.{ dir, "home" });
    try cwd.createDirPath(io, try std.fs.path.join(a, &.{ home, "tools", "sx", "bin" }));
    try cwd.symLink(io, sx_boot, try std.fs.path.join(a, &.{ home, "tools", "sx", "bin", "sx-boot" }), .{});
    try cwd.symLink(io, corpus_paths.library_dir, try std.fs.path.join(a, &.{ home, "tools", "sx", "library" }), .{ .is_directory = true });
    const project = try std.fs.path.join(a, &.{ home, "project" });
    try cwd.createDirPath(io, project);
    const source = "@import \"modules/std.sx\";\n\nmain :: () {\n    print(\"{}\\n\", 1);\n}\n";
    const main_path = try std.fs.path.join(a, &.{ project, "main.sx" });
    try cwd.writeFile(io, .{ .sub_path = main_path, .data = source });
    const uri = try std.fmt.allocPrint(a, "file://{s}", .{main_path});

    var no_env = std.process.Environ.Map.init(a);
    var read_buf: [4096]u8 = undefined;
    var session = try startSession(a, io, "tools/sx/bin/sx-boot", home, &no_env, &read_buf);
    errdefer session.child.kill(io);
    _ = try session.request(1, "initialize", try std.fmt.allocPrint(a, "{{\"rootUri\":{s},\"capabilities\":{{}}}}", .{try jsonString(a, try std.fmt.allocPrint(a, "file://{s}", .{project}))}));
    try session.notify("textDocument/didOpen", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":{s},\"languageId\":\"sx\",\"version\":1,\"text\":{s}}}}}", .{ try jsonString(a, uri), try jsonString(a, source) }));
    const errors = try session.diagnostics(uri);
    for (errors) |e| std.debug.print("unexpected diagnostic: {s}\n", .{e.object.get("message").?.string});
    try std.testing.expectEqual(@as(usize, 0), errors.len);
    const definition = try session.request(2, "textDocument/definition", try position(a, uri, 3, 5));
    const result = definition.object.get("result").?;
    try std.testing.expect(result == .object);
    try std.testing.expect(std.mem.endsWith(u8, result.object.get("uri").?.string, "/modules/std.sx"));
    try endSession(&session);
}

test "an editor session runs on sx-boot lsp from initialize to exit" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = corpus_paths.build_root;
    const cwd = std.Io.Dir.cwd();

    const sandbox = try std.fs.path.join(a, &.{ root, ".sx-tmp" });
    try cwd.createDirPath(io, sandbox);
    const dir = try std.fs.path.join(a, &.{ sandbox, try std.fmt.allocPrint(a, "selfhost-lsp-{d}", .{std.c.getpid()}) });
    try cwd.deleteTree(io, dir);
    try cwd.createDir(io, dir, .default_dir);
    defer cwd.deleteTree(io, dir) catch {};

    const sx_boot = try std.fs.path.join(a, &.{ dir, "sx-boot" });
    const built = try std.process.run(a, io, .{ .argv = &.{ corpus_paths.sx_exe, "build", "compiler/driver/main.sx", "-o", sx_boot }, .cwd = .{ .path = root } });
    if (built.term != .exited or built.term.exited != 0) {
        std.debug.print("sx build compiler/driver/main.sx ended with {any}\n{s}{s}\n", .{ built.term, built.stdout, built.stderr });
        return error.DriverBuildFailed;
    }

    const workspace = try std.fs.path.join(a, &.{ dir, "workspace" });
    try cwd.createDir(io, workspace, .default_dir);
    const main_path = try std.fs.path.join(a, &.{ workspace, "main.sx" });
    try cwd.writeFile(io, .{ .sub_path = main_path, .data = main_source });
    try cwd.createDirPath(io, try std.fs.path.join(a, &.{ workspace, "app" }));
    try cwd.createDirPath(io, try std.fs.path.join(a, &.{ workspace, "lib" }));
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ workspace, "app", "view.sx" }), .data = "@import \"lib/util.sx\";\n" });
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ workspace, "lib", "util.sx" }), .data = "one :: () -> i64 {\n    return 1;\n}\n" });
    const root_uri = try std.fmt.allocPrint(a, "file://{s}", .{workspace});
    const uri = try std.fmt.allocPrint(a, "file://{s}", .{main_path});

    var env = std.process.Environ.Map.init(a);
    try env.put("SX_STDLIB_PATH", corpus_paths.library_dir);
    var read_buf: [4096]u8 = undefined;
    var session = try startSession(a, io, sx_boot, dir, &env, &read_buf);
    errdefer session.child.kill(io);

    const init = try session.request(1, "initialize", try std.fmt.allocPrint(a, "{{\"rootUri\":{s},\"capabilities\":{{}}}}", .{try jsonString(a, root_uri)}));
    const caps = init.object.get("result").?.object.get("capabilities").?.object;
    try std.testing.expectEqual(@as(i64, 1), caps.get("textDocumentSync").?.object.get("change").?.integer);
    try std.testing.expect(caps.get("hoverProvider").?.bool);
    try std.testing.expect(caps.get("definitionProvider").?.bool);
    try std.testing.expectEqualStrings(".", caps.get("completionProvider").?.object.get("triggerCharacters").?.array.items[0].string);
    try session.notify("initialized", "{}");

    try session.notify("textDocument/didOpen", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":{s},\"languageId\":\"sx\",\"version\":1,\"text\":{s}}}}}", .{ try jsonString(a, uri), try jsonString(a, main_source) }));
    try std.testing.expectEqual(@as(usize, 0), (try session.diagnostics(uri)).len);

    const broken = try std.mem.replaceOwned(u8, a, main_source, "add(p.x, p.y)", "add(p.x, missing)");
    try session.notify("textDocument/didChange", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":{s},\"version\":2}},\"contentChanges\":[{{\"text\":{s}}}]}}", .{ try jsonString(a, uri), try jsonString(a, broken) }));
    const errors = try session.diagnostics(uri);
    try std.testing.expectEqual(@as(usize, 1), errors.len);
    try std.testing.expectEqualStrings("undefined identifier: missing", errors[0].object.get("message").?.string);
    try expectPosition(errors[0].object.get("range").?.object.get("start").?, 13, 22);
    try expectPosition(errors[0].object.get("range").?.object.get("end").?, 13, 29);

    try session.notify("textDocument/didChange", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":{s},\"version\":3}},\"contentChanges\":[{{\"text\":{s}}}]}}", .{ try jsonString(a, uri), try jsonString(a, main_source) }));
    try std.testing.expectEqual(@as(usize, 0), (try session.diagnostics(uri)).len);

    // `total := add(p.x, p.y);` is line 13, and `add` starts at character 13.
    const completion = try session.request(2, "textDocument/completion", try position(a, uri, 13, 15));
    var labels: std.ArrayList([]const u8) = .empty;
    for (completion.object.get("result").?.array.items) |item| try labels.append(a, item.object.get("label").?.string);
    try std.testing.expect(labels.items.len > 0);
    for (labels.items) |label| try std.testing.expect(std.mem.startsWith(u8, label, "ad"));
    try std.testing.expectEqualStrings("add", labels.items[0]);

    const hover = try session.request(3, "textDocument/hover", try position(a, uri, 13, 14));
    try std.testing.expectEqualStrings("```sx\nadd :: (a: i64, b: i64) -> i64\n```", hover.object.get("result").?.object.get("contents").?.object.get("value").?.string);

    const definition = (try session.request(4, "textDocument/definition", try position(a, uri, 13, 14))).object.get("result").?.object;
    try std.testing.expectEqualStrings(uri, definition.get("uri").?.string);
    try expectPosition(definition.get("range").?.object.get("start").?, 7, 0);
    try expectPosition(definition.get("range").?.object.get("end").?, 7, 3);

    // `print` is declared in library/modules/std.sx.
    const imported = (try session.request(5, "textDocument/definition", try position(a, uri, 14, 5))).object.get("result").?.object;
    try std.testing.expect(std.mem.endsWith(u8, imported.get("uri").?.string, "/modules/std.sx"));

    // `one` is declared in lib/util.sx, under the working directory of the server.
    const nested = (try session.request(6, "textDocument/definition", try position(a, uri, 26, 22))).object.get("result").?.object;
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "file://{s}/lib/util.sx", .{workspace}), nested.get("uri").?.string);

    try endSession(&session);

    // With no workspace `main.sx`, an open file is its own entry. A file with
    // no `main` is a module: its check reports the errors of loading it.
    const module_path = try std.fs.path.join(a, &.{ dir, "module.sx" });
    const module_source = "@import \"modules/std.sx\";\n\ntwice :: (v: i64) -> i64 {\n    return v * 2;\n}\n";
    try cwd.writeFile(io, .{ .sub_path = module_path, .data = module_source });
    const module_uri = try std.fmt.allocPrint(a, "file://{s}", .{module_path});
    var module_buf: [4096]u8 = undefined;
    var module_session = try startSession(a, io, sx_boot, dir, &env, &module_buf);
    errdefer module_session.child.kill(io);
    _ = try module_session.request(1, "initialize", "{\"capabilities\":{}}");
    try module_session.notify("textDocument/didOpen", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":{s},\"languageId\":\"sx\",\"version\":1,\"text\":{s}}}}}", .{ try jsonString(a, module_uri), try jsonString(a, module_source) }));
    try std.testing.expectEqual(@as(usize, 0), (try module_session.diagnostics(module_uri)).len);
    const unclosed = try std.mem.replaceOwned(u8, a, module_source, "return v * 2;\n}", "return v * 2;\n");
    try module_session.notify("textDocument/didChange", try std.fmt.allocPrint(a, "{{\"textDocument\":{{\"uri\":{s},\"version\":2}},\"contentChanges\":[{{\"text\":{s}}}]}}", .{ try jsonString(a, module_uri), try jsonString(a, unclosed) }));
    try std.testing.expectEqual(@as(usize, 1), (try module_session.diagnostics(module_uri)).len);
    try endSession(&module_session);

    try expectSteadyMemory(a, io, sx_boot, dir, workspace, &env);
    try expectLibraryBesideExecutable(a, io, sx_boot, dir);
}
