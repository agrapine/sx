const std = @import("std");
const core = @import("core.zig");
const target = @import("target.zig");
const corpus_paths = @import("corpus_paths");

var g_threaded: ?std.Io.Threaded = null;
fn testIo() std.Io {
    if (g_threaded == null) g_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    return g_threaded.?.io();
}

/// Whether lowering a program that imports the standard library and never
/// calls the stdlib build driver gives the driver a body.
fn lowersBuildDriver(alloc: std.mem.Allocator, drives_build: bool) !bool {
    const source = "@import \"modules/std.sx\";\n\nmain :: () {\n}\n";
    var comp = core.Compilation.init(alloc, testIo(), "main.sx", source, .{}, &.{corpus_paths.library_dir});
    defer comp.deinit();
    comp.drives_build = drives_build;
    try comp.parse();
    try comp.resolveImports();
    var module = try comp.lowerToIR();
    defer module.deinit();
    for (module.functions.items) |func| {
        if (std.mem.eql(u8, module.types.getString(func.name), "defaultPipeline")) {
            return func.blocks.items.len > 0;
        }
    }
    return false;
}

test "lowering forces the build driver only in a compilation that drives a build" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(!try lowersBuildDriver(arena.allocator(), false));
    try std.testing.expect(try lowersBuildDriver(arena.allocator(), true));
}

/// Whether a failable `main` built for `target_config` compiles the trace
/// runtime `sx_trace.c`.
fn compilesTraceRuntime(alloc: std.mem.Allocator, target_config: core.TargetConfig) !bool {
    const source = "Fault :: error { bad; }\n\nmain :: () -> !Fault {\n    raise .bad;\n}\n";
    var tc = target_config;
    tc.is_aot = true;
    var comp = core.Compilation.init(alloc, testIo(), "main.sx", source, tc, &.{corpus_paths.library_dir});
    defer comp.deinit();
    try comp.parse();
    try comp.resolveImports();
    var module = try comp.lowerToIR();
    defer module.deinit();
    for (comp.lowering_extra_c_sources.items) |info| {
        for (info.sources) |path| {
            if (std.mem.endsWith(u8, path, "sx_trace.c")) return true;
        }
    }
    return false;
}

test "a failable main compiles the trace runtime on a hosted target alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(try compilesTraceRuntime(a, .{ .triple = "aarch64-linux-gnu", .opt_level = .default }));
    try std.testing.expect(!try compilesTraceRuntime(a, .{ .triple = "aarch64-unknown-none-elf", .opt_level = .none }));
    try std.testing.expect(!try compilesTraceRuntime(a, .{ .triple = "aarch64-unknown-none-elf", .sox = true, .opt_level = .none }));
}

/// How many `global_addr` instructions the body of `name` holds, lowered from
/// `source` for the host.
fn globalAddrCount(alloc: std.mem.Allocator, source: [:0]const u8, name: []const u8) !usize {
    var comp = core.Compilation.init(alloc, testIo(), "main.sx", source, .{}, &.{corpus_paths.library_dir});
    defer comp.deinit();
    try comp.parse();
    try comp.resolveImports();
    var module = try comp.lowerToIR();
    defer module.deinit();
    for (module.functions.items) |func| {
        if (!std.mem.eql(u8, module.types.getString(func.name), name)) continue;
        var count: usize = 0;
        for (func.blocks.items) |block| {
            for (block.insts.items) |inst| {
                if (inst.op == .global_addr) count += 1;
            }
        }
        return count;
    }
    return error.FunctionNotFound;
}

test "a naked function takes no default context, and a C-convention function takes it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\@import "modules/std.sx";
        \\
        \\entry :: () @abi(.naked) @export("entry") {
        \\    asm volatile { "nop" };
        \\}
        \\
        \\cEntry :: () @abi(.c) @export("c_entry") { }
        \\
        \\main :: () { }
        \\
    ;
    try std.testing.expectEqual(@as(usize, 0), try globalAddrCount(arena.allocator(), source, "entry"));
    try std.testing.expectEqual(@as(usize, 1), try globalAddrCount(arena.allocator(), source, "c_entry"));
}

const DebugLines = struct { scope: u32, insts: []const u32 };

/// The source lines that the debug info of `-O0` gives the function whose
/// symbol is `symbol`: the line of its `DISubprogram`, then the line of each of
/// its instructions in order.
fn debugLines(alloc: std.mem.Allocator, source: [:0]const u8, symbol: []const u8) !DebugLines {
    var comp = core.Compilation.init(alloc, testIo(), "main.sx", source, .{ .opt_level = .none }, &.{corpus_paths.library_dir});
    defer comp.deinit();
    try comp.parse();
    try comp.resolveImports();
    try comp.generateCode();
    const ir = comp.ir_emitter.?.dumpToString();

    const define = try std.fmt.allocPrint(alloc, " @{s}(", .{symbol});
    var lines = std.mem.splitScalar(u8, ir, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "define ") or std.mem.indexOf(u8, line, define) == null) continue;
        const scope = try metadataLine(alloc, ir, try dbgId(line));
        var insts: std.ArrayList(u32) = .empty;
        while (lines.next()) |body_line| {
            if (std.mem.eql(u8, body_line, "}")) break;
            if (std.mem.indexOf(u8, body_line, "!dbg !") == null) continue;
            try insts.append(alloc, try metadataLine(alloc, ir, try dbgId(body_line)));
        }
        return .{ .scope = scope, .insts = insts.items };
    }
    return error.FunctionNotFound;
}

fn dbgId(line: []const u8) ![]const u8 {
    const at = (std.mem.lastIndexOf(u8, line, "!dbg !") orelse return error.NoDebugLocation) + "!dbg ".len;
    var end = at + 1;
    while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
    return line[at..end];
}

/// The `line:` of the metadata node `id` of `ir`.
fn metadataLine(alloc: std.mem.Allocator, ir: []const u8, id: []const u8) !u32 {
    const head = try std.fmt.allocPrint(alloc, "\n{s} = ", .{id});
    const at = std.mem.indexOf(u8, ir, head) orelse return error.MetadataNotFound;
    const node = ir[at + head.len ..][0 .. std.mem.indexOfScalar(u8, ir[at + head.len ..], '\n') orelse return error.MetadataNotFound];
    const field = (std.mem.indexOf(u8, node, "line: ") orelse return error.MetadataHasNoLine) + "line: ".len;
    var end = field;
    while (end < node.len and std.ascii.isDigit(node[end])) end += 1;
    return std.fmt.parseInt(u32, node[field..end], 10);
}

test "debug info gives a function the lines of its own declaration and closing brace, not the line of its first call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const source =
        \\@import "modules/std.sx";
        \\
        \\show :: (n: i64) {
        \\    print("{}\n", n);
        \\}
        \\
        \\main :: () {
        \\    show(1);
        \\    show(2);
        \\}
        \\
    ;
    const show = try debugLines(arena.allocator(), source, "sx.show");
    try std.testing.expectEqual(@as(u32, 3), show.scope);
    // The spill of `n`, the body, and the implicit return.
    try std.testing.expectEqualSlices(u32, &.{ 3, 3, 4, 4, 5 }, show.insts);
    const main = try debugLines(arena.allocator(), source, "main");
    try std.testing.expectEqual(@as(u32, 7), main.scope);
    try std.testing.expectEqualSlices(u32, &.{ 8, 9, 10 }, main.insts);
}

test "a .none link gives a static ELF executable that starts at the entry the linker script places" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const dir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    try tmp.dir.writeFile(io, .{ .sub_path = "kernel.ld", .data = "SECTIONS {\n  . = 0x40080000;\n  .text : { *(.text*) }\n}\n" });

    const source = "_start :: () @abi(.naked) @export(\"_start\") {\n    asm volatile { \"b .\" };\n}\n";
    const tc: core.TargetConfig = .{
        .triple = "aarch64-unknown-none-elf",
        .is_aot = true,
        .reloc_model = .static,
        .code_model = .small,
        .linker_script = try std.fs.path.join(a, &.{ dir, "kernel.ld" }),
        .entry = "_start",
    };
    var comp = core.Compilation.init(a, io, "kernel.sx", source, tc, &.{corpus_paths.library_dir});
    defer comp.deinit();
    try comp.parse();
    try comp.resolveImports();
    try comp.generateCode();
    const object = try std.fs.path.joinZ(a, &.{ dir, "kernel.o" });
    try comp.ir_emitter.?.emitObject(object.ptr);
    const elf = try std.fs.path.join(a, &.{ dir, "kernel.elf" });
    try target.link(a, io, object, &.{}, elf, &.{}, &.{}, tc, false, dir);

    const bytes = try tmp.dir.readFileAlloc(io, "kernel.elf", a, .limited(1 << 20));
    const header = std.mem.bytesToValue(std.elf.Elf64.Ehdr, bytes[0..@sizeOf(std.elf.Elf64.Ehdr)]);
    try std.testing.expectEqual(std.elf.ET.EXEC, header.type);
    try std.testing.expectEqual(std.elf.EM.AARCH64, header.machine);
    try std.testing.expectEqual(@as(u64, 0x40080000), header.entry);
    for (0..header.phnum) |idx| {
        const at = header.phoff + idx * header.phentsize;
        const phdr = std.mem.bytesToValue(std.elf.Elf64.Phdr, bytes[at..][0..@sizeOf(std.elf.Elf64.Phdr)]);
        try std.testing.expect(phdr.type != .INTERP and phdr.type != .DYNAMIC);
    }
}
