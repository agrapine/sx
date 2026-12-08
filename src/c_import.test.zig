const std = @import("std");
const ast = @import("ast.zig");
const c_import = @import("c_import.zig");
const target = @import("target.zig");
const llvm = @import("llvm_api.zig");
const corpus_paths = @import("corpus_paths");

const SRC = "int f(void) { return 1; }";
const HDR = "int f(void);";
const DEP = "#define INNER 1";
const VER = "19.1.7";

const none: []const []const u8 = &.{};

fn baseKey() u64 {
    return c_import.cSourceCacheKey(SRC, &.{HDR}, &.{DEP}, &.{"A=1"}, &.{"-O2"}, &.{"inc"}, none, VER, "arm64-apple-darwin", "/sdk", null, null);
}

test "C compile purpose separates host JIT from a native Linux link target" {
    const a = std.testing.allocator;
    const native: target.TargetConfig = .{};
    const link_libc = (try target.libcHeaderTarget(native, a, .linux)).?;
    defer a.free(link_libc.triple);

    const host_jit = c_import.selectCCompile(.host_jit, null, link_libc.triple);
    try std.testing.expect(!host_jit.use_link_libc);
    try std.testing.expect(host_jit.clang_triple == null);

    const linked_build = c_import.selectCCompile(.linked_build, null, link_libc.triple);
    try std.testing.expect(linked_build.use_link_libc);
    try std.testing.expectEqualStrings(link_libc.triple, linked_build.clang_triple.?);
}

test "cSourceCacheKey: stable when nothing changes" {
    try std.testing.expectEqual(baseKey(), baseKey());
}

test "cSourceCacheKey: source bytes vary the key" {
    const other = c_import.cSourceCacheKey("int f(void) { return 2; }", &.{HDR}, &.{DEP}, &.{"A=1"}, &.{"-O2"}, &.{"inc"}, none, VER, "arm64-apple-darwin", "/sdk", null, null);
    try std.testing.expect(baseKey() != other);
}

test "cSourceCacheKey: declared header content varies the key" {
    const other = c_import.cSourceCacheKey(SRC, &.{"int f(void); int g(void);"}, &.{DEP}, &.{"A=1"}, &.{"-O2"}, &.{"inc"}, none, VER, "arm64-apple-darwin", "/sdk", null, null);
    try std.testing.expect(baseKey() != other);
}

test "cSourceCacheKey: transitive dep content varies the key" {
    const other = c_import.cSourceCacheKey(SRC, &.{HDR}, &.{"#define INNER 2"}, &.{"A=1"}, &.{"-O2"}, &.{"inc"}, none, VER, "arm64-apple-darwin", "/sdk", null, null);
    try std.testing.expect(baseKey() != other);

    // a header is not a dep (same string, different role)
    const as_header = c_import.cSourceCacheKey(SRC, &.{"X"}, none, none, none, none, none, VER, null, null, null, null);
    const as_dep = c_import.cSourceCacheKey(SRC, none, &.{"X"}, none, none, none, none, VER, null, null, null, null);
    try std.testing.expect(as_header != as_dep);
}

test "cSourceCacheKey: defines vary the key (value and order)" {
    const v2 = c_import.cSourceCacheKey(SRC, &.{HDR}, &.{DEP}, &.{"A=2"}, &.{"-O2"}, &.{"inc"}, none, VER, "arm64-apple-darwin", "/sdk", null, null);
    try std.testing.expect(baseKey() != v2);

    const ab = c_import.cSourceCacheKey(SRC, &.{HDR}, &.{DEP}, &.{ "A=1", "B=1" }, &.{"-O2"}, &.{"inc"}, none, VER, "arm64-apple-darwin", "/sdk", null, null);
    const ba = c_import.cSourceCacheKey(SRC, &.{HDR}, &.{DEP}, &.{ "B=1", "A=1" }, &.{"-O2"}, &.{"inc"}, none, VER, "arm64-apple-darwin", "/sdk", null, null);
    try std.testing.expect(ab != ba);
}

test "cSourceCacheKey: flags vary the key" {
    const other = c_import.cSourceCacheKey(SRC, &.{HDR}, &.{DEP}, &.{"A=1"}, &.{"-O3"}, &.{"inc"}, none, VER, "arm64-apple-darwin", "/sdk", null, null);
    try std.testing.expect(baseKey() != other);
}

test "cSourceCacheKey: a define is not a flag (same string, different role)" {
    const as_define = c_import.cSourceCacheKey(SRC, none, none, &.{"X"}, none, none, none, VER, null, null, null, null);
    const as_flag = c_import.cSourceCacheKey(SRC, none, none, none, &.{"X"}, none, none, VER, null, null, null, null);
    try std.testing.expect(as_define != as_flag);
}

test "cSourceCacheKey: include dirs vary the key" {
    const other = c_import.cSourceCacheKey(SRC, &.{HDR}, &.{DEP}, &.{"A=1"}, &.{"-O2"}, &.{"other"}, none, VER, "arm64-apple-darwin", "/sdk", null, null);
    try std.testing.expect(baseKey() != other);
}

test "cSourceCacheKey: libc args vary the key" {
    // Same source, same flags, same (absent) --target: only the libc differs.
    // A native Linux build varies it by how the link resolves, so an object
    // compiled against glibc must never be served to a musl link.
    const musl = c_import.cSourceCacheKey(SRC, none, none, none, none, none, &.{ "-idirafter", "/zig/libc/include/x86_64-linux-musl" }, VER, null, null, null, null);
    const glibc = c_import.cSourceCacheKey(SRC, none, none, none, none, none, &.{ "-idirafter", "/zig/libc/include/x86-linux-gnu" }, VER, null, null, null, null);
    const host = c_import.cSourceCacheKey(SRC, none, none, none, none, none, none, VER, null, null, null, null);
    try std.testing.expect(musl != glibc);
    try std.testing.expect(musl != host);
    try std.testing.expect(glibc != host);
}

test "cSourceCacheKey: a libc arg is not an include dir (same string, different role)" {
    const as_inc = c_import.cSourceCacheKey(SRC, none, none, none, none, &.{"X"}, none, VER, null, null, null, null);
    const as_libc = c_import.cSourceCacheKey(SRC, none, none, none, none, none, &.{"X"}, VER, null, null, null, null);
    try std.testing.expect(as_inc != as_libc);
}

test "cSourceCacheKey: llvm version varies the key" {
    const other = c_import.cSourceCacheKey(SRC, &.{HDR}, &.{DEP}, &.{"A=1"}, &.{"-O2"}, &.{"inc"}, none, "20.0.0", "arm64-apple-darwin", "/sdk", null, null);
    try std.testing.expect(baseKey() != other);
}

test "objectMagicOk: accepts Mach-O and ELF, rejects garbage and truncation" {
    try std.testing.expect(c_import.objectMagicOk(&.{ 0xcf, 0xfa, 0xed, 0xfe, 0x00 })); // Mach-O 64
    try std.testing.expect(c_import.objectMagicOk(&.{ 0xce, 0xfa, 0xed, 0xfe })); // Mach-O 32
    try std.testing.expect(c_import.objectMagicOk(&.{ 0x7f, 'E', 'L', 'F', 0x02 }));
    try std.testing.expect(c_import.objectMagicOk(&.{ 0x00, 'a', 's', 'm', 0x01 })); // wasm
    try std.testing.expect(!c_import.objectMagicOk("not an object file"));
    try std.testing.expect(!c_import.objectMagicOk(&.{ 0xcf, 0xfa, 0xed })); // truncated magic
    try std.testing.expect(!c_import.objectMagicOk(&.{}));
}

test "cSourceCacheKey: triple and sysroot vary the key; absent is not empty" {
    const other_triple = c_import.cSourceCacheKey(SRC, &.{HDR}, &.{DEP}, &.{"A=1"}, &.{"-O2"}, &.{"inc"}, none, VER, "x86_64-apple-darwin", "/sdk", null, null);
    try std.testing.expect(baseKey() != other_triple);

    const other_sysroot = c_import.cSourceCacheKey(SRC, &.{HDR}, &.{DEP}, &.{"A=1"}, &.{"-O2"}, &.{"inc"}, none, VER, "arm64-apple-darwin", "/ndk", null, null);
    try std.testing.expect(baseKey() != other_sysroot);

    const absent = c_import.cSourceCacheKey(SRC, none, none, none, none, none, none, VER, null, null, null, null);
    const empty = c_import.cSourceCacheKey(SRC, none, none, none, none, none, none, VER, "", "", null, null);
    try std.testing.expect(absent != empty);
}

var g_test_threaded: ?std.Io.Threaded = null;
fn testIo() std.Io {
    if (g_test_threaded == null) {
        g_test_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    }
    return g_test_threaded.?.io();
}

/// Parse `header` as the one `@include` of an `@import c` unit and return the
/// synthesized extern decls.
fn importHeader(
    alloc: std.mem.Allocator,
    header: []const u8,
    flags: []const []const u8,
) !c_import.CImportResult {
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "h.h", .data = header });
    var buf: [4096]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buf);
    const path = try std.fmt.allocPrint(alloc, "{s}/h.h", .{buf[0..len]});
    return switch (try c_import.processCImport(alloc, &.{path}, &.{}, flags)) {
        .success => |result| result,
        .failure => error.CompileError,
    };
}

fn findFn(result: c_import.CImportResult, name: []const u8) !ast.FnDecl {
    for (result.fn_decls) |d| {
        if (d.data == .fn_decl and std.mem.eql(u8, d.data.fn_decl.name, name)) return d.data.fn_decl;
    }
    return error.NoSuchDecl;
}

fn isCursorParam(p: ast.Param) bool {
    return p.type_expr.data == .type_expr and
        std.mem.eql(u8, p.type_expr.data.type_expr.name, "@VaList");
}

test "processCImport: a variadic prototype imports with the `...` tail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try importHeader(alloc,
        \\int tally(int n, ...);
        \\int fixed(int n);
    , &.{});

    const tally = try findFn(result, "tally");
    try std.testing.expect(tally.is_c_variadic);
    try std.testing.expectEqual(@as(usize, 1), tally.params.len);

    const fixed = try findFn(result, "fixed");
    try std.testing.expect(!fixed.is_c_variadic);
}

// C23 permits a variadic prototype with no named parameter, so the fixed count
// may be zero.
test "processCImport: a zero-fixed C23 variadic prototype imports with the tail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try importHeader(alloc, "long long all(...);", &.{"-std=c23"});

    const all = try findFn(result, "all");
    try std.testing.expect(all.is_c_variadic);
    try std.testing.expectEqual(@as(usize, 0), all.params.len);
}

test "processCImport: a `va_list` parameter imports as the `@VaList` boundary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try importHeader(alloc,
        \\#include <stdarg.h>
        \\int direct(const char *fmt, va_list ap);
        \\typedef va_list aliased_t;
        \\int aliased(aliased_t ap);
        \\int builtin(__builtin_va_list ap);
    , &.{});

    const direct = try findFn(result, "direct");
    try std.testing.expectEqual(@as(usize, 2), direct.params.len);
    try std.testing.expect(!isCursorParam(direct.params[0]));
    try std.testing.expect(isCursorParam(direct.params[1]));

    // A typedef of `va_list` is still the same list.
    try std.testing.expect(isCursorParam((try findFn(result, "aliased")).params[0]));
    try std.testing.expect(isCursorParam((try findFn(result, "builtin")).params[0]));
}

// The cursor is recognized by typedef identity. Nothing that merely
// canonicalizes to what `va_list` canonicalizes to on some target — `char *`
// here, an array of records elsewhere — may reach the boundary.
test "processCImport: a `va_list` lookalike stays an ordinary parameter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const result = try importHeader(alloc,
        \\typedef char *lookalike_t;
        \\struct __va_list_tag { int gp_offset; };
        \\int by_typedef(lookalike_t ap);
        \\int by_pointer(char *ap);
        \\int by_array(struct __va_list_tag ap[1]);
    , &.{});

    try std.testing.expect(!isCursorParam((try findFn(result, "by_typedef")).params[0]));
    try std.testing.expect(!isCursorParam((try findFn(result, "by_pointer")).params[0]));
    try std.testing.expect(!isCursorParam((try findFn(result, "by_array")).params[0]));
}

test "scanIncludes collects quoted and angle includes in order and skips noise" {
    const src =
        \\#include "a.h"
        \\  #  include   "sub/b.h"
        \\#include <openssl/ssl.h>
        \\#includex "not_an_include.h"
        \\int f(void); #include "after_code.h"
        \\#include ""
        \\#include <>
        \\#include "c.h"
    ;
    var out = std.ArrayList(c_import.Include).empty;
    try c_import.scanIncludes(std.testing.allocator, src, &out);
    defer out.deinit(std.testing.allocator);
    const expected = [_]c_import.Include{
        .{ .name = "a.h", .kind = .quoted },
        .{ .name = "sub/b.h", .kind = .quoted },
        .{ .name = "openssl/ssl.h", .kind = .angle },
        .{ .name = "c.h", .kind = .quoted },
    };
    try std.testing.expectEqual(expected.len, out.items.len);
    for (expected, out.items) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqual(want.kind, got.kind);
    }
}

test "cSourceCacheKey: the CPU and the features vary the key" {
    const v3 = c_import.cSourceCacheKey(SRC, &.{HDR}, &.{DEP}, &.{"A=1"}, &.{"-O2"}, &.{"inc"}, none, VER, "arm64-apple-darwin", "/sdk", "x86-64-v3", null);
    try std.testing.expect(baseKey() != v3);
    const v3_avx512 = c_import.cSourceCacheKey(SRC, &.{HDR}, &.{DEP}, &.{"A=1"}, &.{"-O2"}, &.{"inc"}, none, VER, "arm64-apple-darwin", "/sdk", "x86-64-v3", "+avx512f");
    try std.testing.expect(v3 != v3_avx512);
}

/// The object Clang makes from `source`, written to a file named `name`, with
/// `args` and the `--cpu` CPU. Null when Clang does not compile it.
fn compileSource(name: []const u8, source: []const u8, args: []const [*c]const u8, cpu: ?[*:0]const u8) !llvm.c.LLVMMemoryBufferRef {
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = source });
    var buf: [4096]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buf);
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "{s}/{s}", .{ buf[0..len], name }, 0);
    defer std.testing.allocator.free(path);

    var err_msg: [*c]u8 = null;
    const obj = llvm.c.sx_clang_compile_to_object(path.ptr, @constCast(args.ptr), @intCast(args.len), cpu, null, &err_msg);
    if (err_msg != null) std.c.free(err_msg);
    return obj;
}

/// True when Clang compiles `source` for `triple` with the `--cpu` CPU.
fn compilesForCpu(triple: [*:0]const u8, source: []const u8, cpu: ?[*:0]const u8) !bool {
    const obj = try compileSource("unit.c", source, &.{ "-target", triple }, cpu);
    if (obj == null) return false;
    llvm.c.LLVMDisposeMemoryBuffer(obj);
    return true;
}

fn definesStrongSymbol(obj: llvm.c.LLVMMemoryBufferRef, name: []const u8) !bool {
    var err_msg: [*c]u8 = null;
    const list = llvm.c.sx_clang_object_strong_definitions(obj, &err_msg);
    if (list == null) {
        std.c.free(err_msg);
        return error.NotAnObject;
    }
    defer llvm.c.sx_clang_free_symbol_list(list);
    for (0..@intCast(list.*.num_names)) |i| {
        if (std.mem.eql(u8, std.mem.span(list.*.names[i]), name)) return true;
    }
    return false;
}

fn hasSection(obj: llvm.c.LLVMMemoryBufferRef, name: []const u8) !bool {
    var err_msg: [*c]u8 = null;
    const binary = llvm.c.LLVMCreateBinary(obj, null, &err_msg);
    if (binary == null) {
        llvm.c.LLVMDisposeMessage(err_msg);
        return error.NotAnObject;
    }
    defer llvm.c.LLVMDisposeBinary(binary);
    const it = llvm.c.LLVMObjectFileCopySectionIterator(binary);
    defer llvm.c.LLVMDisposeSectionIterator(it);
    while (llvm.c.LLVMObjectFileIsSectionIteratorAtEnd(binary, it) == 0) : (llvm.c.LLVMMoveToNextSection(it)) {
        const section = llvm.c.LLVMGetSectionName(it) orelse continue;
        if (std.mem.eql(u8, std.mem.span(section), name)) return true;
    }
    return false;
}

test "@import c compiles a source for the --cpu CPU" {
    const needs_avx2 =
        \\#ifndef __AVX2__
        \\#error "the unit compiles without AVX2"
        \\#endif
        \\int f(void) { return 1; }
    ;
    try std.testing.expect(!try compilesForCpu("x86_64-linux-gnu", needs_avx2, null));
    try std.testing.expect(try compilesForCpu("x86_64-linux-gnu", needs_avx2, "x86-64-v3"));
}

test "an AArch64 --cpu gives the features of the CPU to the C compile" {
    const needs_aes =
        \\#ifndef __ARM_FEATURE_AES
        \\#error "the unit compiles without AES"
        \\#endif
        \\int f(void) { return 1; }
    ;
    try std.testing.expect(!try compilesForCpu("aarch64-linux-gnu", needs_aes, null));
    try std.testing.expect(try compilesForCpu("aarch64-linux-gnu", needs_aes, "neoverse-n1"));
}

test "a .S source goes through the preprocessor and a .s source does not" {
    const source =
        \\#define ENTRY sx_entry
        \\.text
        \\.globl ENTRY
        \\ENTRY:
        \\  ret
        \\
    ;
    const args: []const [*c]const u8 = &.{ "-target", "x86_64-linux-gnu" };
    const preprocessed = try compileSource("entry.S", source, args, null);
    try std.testing.expect(preprocessed != null);
    defer llvm.c.LLVMDisposeMemoryBuffer(preprocessed);
    try std.testing.expect(try definesStrongSymbol(preprocessed, "sx_entry"));
    try std.testing.expect(!try definesStrongSymbol(preprocessed, "ENTRY"));

    const as_written = try compileSource("entry.s", source, args, null);
    try std.testing.expect(as_written != null);
    defer llvm.c.LLVMDisposeMemoryBuffer(as_written);
    try std.testing.expect(try definesStrongSymbol(as_written, "ENTRY"));
}

test "a COFF COMDAT of selection any defines no strong symbol, and a COMDAT of no duplicates does" {
    const source =
        \\inline __attribute__((noinline)) int shared() { return 1; }
        \\extern "C" int use_shared(void) { return shared(); }
    ;
    const obj = try compileSource("unit.cc", source, &.{ "-target", "x86_64-windows-msvc", "-ffunction-sections" }, null);
    try std.testing.expect(obj != null);
    defer llvm.c.LLVMDisposeMemoryBuffer(obj);
    try std.testing.expect(!try definesStrongSymbol(obj, "?shared@@YAHXZ"));
    try std.testing.expect(try definesStrongSymbol(obj, "use_shared"));
}

test "an assembly source with --noexecstack marks the stack not executable" {
    const source =
        \\.text
        \\.globl sx_entry
        \\sx_entry:
        \\  ret
        \\
    ;
    const plain = try compileSource("entry.s", source, &.{ "-target", "x86_64-linux-gnu" }, null);
    try std.testing.expect(plain != null);
    defer llvm.c.LLVMDisposeMemoryBuffer(plain);
    try std.testing.expect(!try hasSection(plain, ".note.GNU-stack"));

    const no_exec_stack = try compileSource("entry.s", source, &.{ "-target", "x86_64-linux-gnu", "-Wa,--noexecstack" }, null);
    try std.testing.expect(no_exec_stack != null);
    defer llvm.c.LLVMDisposeMemoryBuffer(no_exec_stack);
    try std.testing.expect(try hasSection(no_exec_stack, ".note.GNU-stack"));
}

test "collectIncludeDepBytes tracks a parent header reached through a symlinked directory" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const real_shared = "#define SHARED_VAL 42\n";
    const decoy_shared = "#define SHARED_VAL 999\n";
    const a_header = "#include \"../shared.h\"\n";
    const unit_src = "#include \"link/a.h\"\n#include \"missing.h\"\nint f(void) { return SHARED_VAL; }\n";

    try tmp.dir.createDirPath(io, "real_root/sub");
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.writeFile(io, .{ .sub_path = "real_root/shared.h", .data = real_shared });
    try tmp.dir.writeFile(io, .{ .sub_path = "real_root/sub/a.h", .data = a_header });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/shared.h", .data = decoy_shared });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/unit.c", .data = unit_src });
    try tmp.dir.symLink(io, "../real_root/sub", "work/link", .{ .is_directory = true });

    const unit_path = try tmp.dir.realPathFileAlloc(io, "work/unit.c", alloc);
    defer alloc.free(unit_path);
    var dep_cache = c_import.IncludeDepCache.init(alloc, io);
    defer dep_cache.deinit();

    const deps = try c_import.collectIncludeDepBytes(alloc, &dep_cache, unit_path, unit_src, &.{});
    defer alloc.free(deps);
    try std.testing.expectEqual(@as(usize, 2), deps.len);
    try std.testing.expectEqualStrings(a_header, deps[0]);
    try std.testing.expectEqualStrings(real_shared, deps[1]);
}

test "collectIncludeDepBytes resolves an angle include in the include dirs only and a quoted include beside its includer first" {
    const alloc = std.testing.allocator;
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const vendored = "#define LOCAL 1\n";
    const beside = "#define LOCAL 2\n";
    const unit_src = "#include <local.h>\n#include \"local.h\"\n";

    try tmp.dir.createDirPath(io, "inc");
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.writeFile(io, .{ .sub_path = "inc/local.h", .data = vendored });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/local.h", .data = beside });
    try tmp.dir.writeFile(io, .{ .sub_path = "work/unit.c", .data = unit_src });

    const unit_path = try tmp.dir.realPathFileAlloc(io, "work/unit.c", alloc);
    defer alloc.free(unit_path);
    const inc_dir = try tmp.dir.realPathFileAlloc(io, "inc", alloc);
    defer alloc.free(inc_dir);
    var dep_cache = c_import.IncludeDepCache.init(alloc, io);
    defer dep_cache.deinit();

    const deps = try c_import.collectIncludeDepBytes(alloc, &dep_cache, unit_path, unit_src, &.{inc_dir});
    defer alloc.free(deps);
    try std.testing.expectEqual(@as(usize, 2), deps.len);
    try std.testing.expectEqualStrings(vendored, deps[0]);
    try std.testing.expectEqualStrings(beside, deps[1]);
}

test "a compile worker compiles a job into the cache, acknowledges it, and acknowledges a job the cache holds" {
    const alloc = std.testing.allocator;
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "good.c", .data = "int sx_worker_fn(void) { return 7; }\n" });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir_path);
    const good = try std.fs.path.join(alloc, &.{ dir_path, "good.c" });
    defer alloc.free(good);
    const good_obj = try std.fs.path.join(alloc, &.{ dir_path, "cache/good.o" });
    defer alloc.free(good_obj);

    var records = std.ArrayList(u8).empty;
    defer records.deinit(alloc);
    try c_import.appendWorkerJob(alloc, &records, &.{ good_obj, good, "--", "-target", "x86_64-linux-gnu" });
    try c_import.appendWorkerJob(alloc, &records, &.{ good_obj, good, "--", "-target", "x86_64-linux-gnu" });

    var jobs: std.Io.Reader = .fixed(records.items);
    var ack_buf: [8]u8 = undefined;
    var acks: std.Io.Writer = .fixed(&ack_buf);
    try c_import.runCompileWorker(alloc, io, &jobs, &acks);
    try std.testing.expectEqualStrings("11", acks.buffered());

    const obj_bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, good_obj, alloc, .limited(1024 * 1024));
    defer alloc.free(obj_bytes);
    try std.testing.expect(c_import.objectMagicOk(obj_bytes));
}

test "a job record with an option and no value stops the compile worker" {
    const alloc = std.testing.allocator;
    var records = std.ArrayList(u8).empty;
    defer records.deinit(alloc);
    try c_import.appendWorkerJob(alloc, &records, &.{ "unit.o", "unit.c", "--cpu" });

    var jobs: std.Io.Reader = .fixed(records.items);
    var ack_buf: [8]u8 = undefined;
    var acks: std.Io.Writer = .fixed(&ack_buf);
    try std.testing.expectError(error.InvalidArguments, c_import.runCompileWorker(alloc, testIo(), &jobs, &acks));
}

test "a cold build of 20 C sources starts at most 16 compile workers, and a linked build reads each object at its cache path" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", a);

    // A new key for each run: the cache in the working directory outlives it.
    var nonce: u64 = undefined;
    io.random(std.mem.asBytes(&nonce));
    const files = 20;
    var sources: [files][]const u8 = undefined;
    for (&sources, 0..) |*src, i| {
        const name = try std.fmt.allocPrint(a, "f{d}.c", .{i});
        const text = try std.fmt.allocPrint(a, "int sx_batch_{d}(void) {{ return {d}; }} /* {x} */\n", .{ i, i, nonce });
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = text });
        src.* = try std.fs.path.join(a, &.{ dir_path, name });
    }
    const log_path = try std.fs.path.join(a, &.{ dir_path, "workers.log" });
    const worker = try std.fmt.allocPrint(a, "#!/bin/sh\necho launch >> '{s}'\n'{s}' \"$@\"\necho \"exit $?\" >> '{s}'\n", .{ log_path, corpus_paths.sx_exe, log_path });
    try tmp.dir.writeFile(io, .{ .sub_path = "worker.sh", .data = worker, .flags = .{ .permissions = .executable_file } });

    c_import.setWorkerExe(try std.fs.path.join(a, &.{ dir_path, "worker.sh" }));
    defer c_import.setWorkerExe(null);
    const infos = [_]c_import.CImportInfo{.{ .sources = &sources, .includes = &.{}, .defines = &.{}, .flags = &.{} }};
    const objects = try c_import.compileCForLink(a, io, &infos, .{ .self_contained = .off });
    defer for (objects) |object| switch (object) {
        .cached => |path| {
            std.Io.Dir.deleteFile(.cwd(), io, path) catch {};
            std.Io.Dir.deleteFile(.cwd(), io, std.fmt.allocPrint(a, "{s}.lock", .{path}) catch continue) catch {};
        },
        .memory => |buf| llvm.c.LLVMDisposeMemoryBuffer(buf),
    };

    const log = std.Io.Dir.readFileAlloc(.cwd(), io, log_path, a, .limited(64 * 1024)) catch "";
    const launches = std.mem.count(u8, log, "launch\n");
    try std.testing.expect(launches <= 16);
    if ((std.Thread.getCpuCount() catch 1) >= 4) try std.testing.expect(launches >= 2);
    try std.testing.expectEqual(launches, std.mem.count(u8, log, "exit 0\n"));

    try std.testing.expectEqual(@as(usize, files), objects.len);
    for (objects) |object| {
        try std.testing.expect(object == .cached);
        const name = std.fs.path.basename(object.cached);
        try std.testing.expect(std.mem.startsWith(u8, object.cached, ".sx-cache/c/"));
        try std.testing.expectEqualStrings(name[0..2], std.fs.path.basename(std.fs.path.dirname(object.cached).?));
    }
}

test "a cache lock sets the last use of its lock file to now" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const now = std.Io.Timestamp.now(io, .real);
    const hour_ago: std.Io.Timestamp = .{ .nanoseconds = now.nanoseconds - std.time.ns_per_hour };
    {
        const file = try tmp.dir.createFile(io, "unit.o.lock", .{});
        defer file.close(io);
        try file.setTimestamps(io, .{ .access_timestamp = .{ .new = hour_ago }, .modify_timestamp = .{ .new = hour_ago } });
    }
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir_path);
    const cache_path = try std.fs.path.join(a, &.{ dir_path, "unit.o" });
    defer a.free(cache_path);

    var lock = c_import.CacheLock.acquire(a, io, cache_path);
    defer lock.release(io);
    try std.testing.expect(lock.file != null);
    try std.testing.expect((try tmp.dir.statFile(io, "unit.o.lock", .{})).mtime.nanoseconds >= now.nanoseconds - std.time.ns_per_s);
}

test "a cache lock that waited on a lock file that the collector removed locks the file at the path" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = testIo();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir_path);
    const cache_path = try std.fs.path.join(a, &.{ dir_path, "unit.o" });
    defer a.free(cache_path);

    const collector = try tmp.dir.createFile(io, "unit.o.lock", .{});
    try collector.lock(io, .exclusive);
    const Build = struct {
        fn run(build_io: std.Io, path: []const u8, held: *?std.Io.File.INode) void {
            var lock = c_import.CacheLock.acquire(std.testing.allocator, build_io, path);
            defer lock.release(build_io);
            const file = lock.file orelse return;
            held.* = (file.stat(build_io) catch return).inode;
        }
    };
    var held: ?std.Io.File.INode = null;
    const build = try std.Thread.spawn(.{}, Build.run, .{ io, cache_path, &held });
    // The build opens the lock file and waits on its lock in this time.
    try io.sleep(.fromMilliseconds(200), .awake);
    try tmp.dir.deleteFile(io, "unit.o.lock");
    collector.unlock(io);
    collector.close(io);
    build.join();

    const named = try tmp.dir.statFile(io, "unit.o.lock", .{});
    try std.testing.expectEqual(@as(?std.Io.File.INode, named.inode), held);
}

/// Assembles each source for `triple` and links the objects with the JITLink
/// dry run, once without and once with the eh-frame registration plugin.
fn jitlinkDryRun(triple: [*:0]const u8, sources: []const []const u8) !void {
    var objects: [3]llvm.c.LLVMMemoryBufferRef = undefined;
    var assembled: usize = 0;
    defer for (objects[0..assembled]) |object| llvm.c.LLVMDisposeMemoryBuffer(object);
    for (sources) |source| {
        objects[assembled] = (try compileSource("unit.s", source, &.{ "-target", triple }, null)) orelse return error.AssemblyFailed;
        assembled += 1;
    }
    for ([_]c_int{ 0, 1 }) |register_eh_frames| {
        const failure = llvm.c.sx_jitlink_dry_run(triple, &objects, assembled, register_eh_frames);
        if (failure != null) {
            defer std.c.free(failure);
            std.debug.print("{s}\n", .{failure});
            return error.JitLinkFailed;
        }
    }
}

// No `.subsections_via_symbols`: `__text` is one block. Lasm_saves and
// Lfde_only are functions at local labels. Lasm_saves, _unwinds_to and
// Lfde_only have records of the DWARF mode, the others compact records.
const macho_arm64_unit =
    \\        .text
    \\        .globl _asm_seven
    \\        .p2align 2
    \\_asm_seven:
    \\        .cfi_startproc
    \\        mov x0, #7
    \\        ret
    \\        .cfi_endproc
    \\Lasm_saves:
    \\        .cfi_startproc
    \\        stp x19, x30, [sp, #-16]!
    \\        .cfi_adjust_cfa_offset 16
    \\        .cfi_rel_offset x19, 0
    \\        .cfi_rel_offset x30, 8
    \\        mov x0, x30
    \\        bl _unwinds_to
    \\        ldp x19, x30, [sp], #16
    \\        .cfi_adjust_cfa_offset -16
    \\        ret
    \\        .cfi_endproc
    \\        .globl _unwinds_to
    \\        .p2align 2
    \\_unwinds_to:
    \\        .cfi_startproc simple
    \\        .cfi_def_cfa sp, 0
    \\        ret
    \\        .cfi_endproc
    \\Lfde_only:
    \\        .cfi_startproc
    \\        .cfi_escape 0x2e, 0x10
    \\        ret
    \\        .cfi_endproc
    \\        .globl _asm_unwinds
    \\        .p2align 2
    \\_asm_unwinds:
    \\        .cfi_startproc
    \\        stp x29, x30, [sp, #-16]!
    \\        mov x29, sp
    \\        .cfi_def_cfa w29, 16
    \\        .cfi_offset w30, -8
    \\        .cfi_offset w29, -16
    \\        bl Lasm_saves
    \\        bl Lfde_only
    \\        ldp x29, x30, [sp], #16
    \\        ret
    \\        .cfi_endproc
    \\
;

fn machoArm64WeakUnit(comptime user: []const u8) []const u8 {
    return
    \\        .text
    \\        .globl _shared
    \\        .weak_definition _shared
    \\        .p2align 2
    \\_shared:
    \\        .cfi_startproc
    \\        stp x19, x30, [sp, #-16]!
    \\        .cfi_adjust_cfa_offset 16
    \\        .cfi_rel_offset x19, 0
    \\        .cfi_rel_offset x30, 8
    \\        mov x0, #1
    \\        ldp x19, x30, [sp], #16
    \\        .cfi_adjust_cfa_offset -16
    \\        ret
    \\        .cfi_endproc
    \\        .globl
    ++ " " ++ user ++ "\n" ++
        \\        .p2align 2
        \\
    ++ user ++ ":\n" ++
        \\        .cfi_startproc
        \\        stp x29, x30, [sp, #-16]!
        \\        mov x29, sp
        \\        .cfi_def_cfa w29, 16
        \\        .cfi_offset w30, -8
        \\        .cfi_offset w29, -16
        \\        bl _shared
        \\        ldp x29, x30, [sp], #16
        \\        ret
        \\        .cfi_endproc
        \\
    ;
}

const macho_x86_64_unit =
    \\        .text
    \\        .globl _asm_seven
    \\        .p2align 4
    \\_asm_seven:
    \\        .cfi_startproc
    \\        pushq %rbp
    \\        .cfi_def_cfa_offset 16
    \\        .cfi_offset %rbp, -16
    \\        movq %rsp, %rbp
    \\        .cfi_def_cfa_register %rbp
    \\        movl $7, %eax
    \\        popq %rbp
    \\        retq
    \\        .cfi_endproc
    \\Lasm_saves:
    \\        .cfi_startproc
    \\        pushq %rbx
    \\        .cfi_adjust_cfa_offset 8
    \\        .cfi_rel_offset %rbx, 0
    \\        movq 8(%rsp), %rdi
    \\        callq _unwinds_to
    \\        popq %rbx
    \\        .cfi_adjust_cfa_offset -8
    \\        retq
    \\        .cfi_endproc
    \\        .globl _unwinds_to
    \\        .p2align 4
    \\_unwinds_to:
    \\        .cfi_startproc simple
    \\        .cfi_def_cfa %rsp, 8
    \\        .cfi_offset %rip, -8
    \\        retq
    \\        .cfi_endproc
    \\Lfde_only:
    \\        .cfi_startproc
    \\        .cfi_escape 0x2e, 0x10
    \\        retq
    \\        .cfi_endproc
    \\        .globl _asm_unwinds
    \\        .p2align 4
    \\_asm_unwinds:
    \\        .cfi_startproc
    \\        pushq %rbp
    \\        .cfi_def_cfa_offset 16
    \\        .cfi_offset %rbp, -16
    \\        movq %rsp, %rbp
    \\        .cfi_def_cfa_register %rbp
    \\        callq Lasm_saves
    \\        callq Lfde_only
    \\        popq %rbp
    \\        retq
    \\        .cfi_endproc
    \\
;

fn machoX8664WeakUnit(comptime user: []const u8) []const u8 {
    return
    \\        .text
    \\        .globl _shared
    \\        .weak_definition _shared
    \\        .p2align 4
    \\_shared:
    \\        .cfi_startproc
    \\        pushq %rbx
    \\        .cfi_adjust_cfa_offset 8
    \\        .cfi_rel_offset %rbx, 0
    \\        movl $1, %eax
    \\        popq %rbx
    \\        .cfi_adjust_cfa_offset -8
    \\        retq
    \\        .cfi_endproc
    \\        .globl
    ++ " " ++ user ++ "\n" ++
        \\        .p2align 4
        \\
    ++ user ++ ":\n" ++
        \\        .cfi_startproc
        \\        pushq %rbp
        \\        .cfi_def_cfa_offset 16
        \\        .cfi_offset %rbp, -16
        \\        movq %rsp, %rbp
        \\        .cfi_def_cfa_register %rbp
        \\        callq _shared
        \\        popq %rbp
        \\        retq
        \\        .cfi_endproc
        \\
    ;
}

test "JITLink links Mach-O arm64 functions at local labels, a weak function of two objects and DWARF unwind on any host" {
    try jitlinkDryRun("arm64-apple-macos11", &.{ macho_arm64_unit, machoArm64WeakUnit("_use_shared_a"), machoArm64WeakUnit("_use_shared_b") });
}

test "JITLink links Mach-O x86-64 functions at local labels, a weak function of two objects and DWARF unwind on any host" {
    try jitlinkDryRun("x86_64-apple-macos11", &.{ macho_x86_64_unit, machoX8664WeakUnit("_use_shared_a"), machoX8664WeakUnit("_use_shared_b") });
}
