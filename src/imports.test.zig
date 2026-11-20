// Flat-import name-resolution data retention.

const std = @import("std");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const imports = @import("imports.zig");
const errors = @import("errors.zig");

var g_test_threaded: ?std.Io.Threaded = null;
fn testIo() std.Io {
    if (g_test_threaded == null) {
        g_test_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    }
    return g_test_threaded.?.io();
}

const Facts = struct {
    table: imports.DeclTable,
    diags: errors.DiagnosticList,
};

/// Parse `main_path`, resolve its imports, then build the raw import facts —
/// the exact path `core.zig` drives. `alloc` must be an arena that outlives the
/// returned views (they point into AST + cache memory it owns).
fn buildFacts(alloc: std.mem.Allocator, io: std.Io, absdir: []const u8, main_path: []const u8) !Facts {
    const main_bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, main_path, alloc, .limited(1 << 20));
    const main_source = try alloc.dupeZ(u8, main_bytes);
    var p = try parser.Parser.init(alloc, main_source);
    const root = p.parse() catch return error.ParseFailed;

    var diags = errors.DiagnosticList.init(alloc, main_source, main_path);
    var chain = std.StringHashMap(void).init(alloc);
    var cache = imports.ModuleCache.init(alloc, &.{});
    var import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);
    var flat_import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);

    const mod = try imports.resolveImports(
        alloc,
        io,
        root,
        absdir,
        main_path,
        &chain,
        &cache,
        null,
        &diags,
        &import_graph,
        &flat_import_graph,
    );

    _ = mod;
    return .{ .table = cache.declarations, .diags = diags };
}

fn expectTag(ref: imports.RawDeclRef, expected: std.meta.Tag(imports.RawDeclRef)) !void {
    try std.testing.expectEqual(expected, std.meta.activeTag(ref));
}

fn hasErr(diags: *const errors.DiagnosticList, needle: []const u8) bool {
    for (diags.items.items) |d| {
        if (d.level == .err and std.mem.indexOf(u8, d.message, needle) != null) return true;
    }
    return false;
}

test "flat-import authors retain identities and exclude namespace edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.sx", .data = "greet :: () -> i64 { 1 }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.sx", .data = "greet :: () -> i64 { 2 }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "nsmod.sx", .data = "helper :: () -> i64 { 3 }\n" });
    const main_src =
        \\@import "a.sx";
        \\@import "b.sx";
        \\ns :: @import "nsmod.sx";
        \\main :: () -> i32 { 0 }
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data = main_src });

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const absdir = dirbuf[0..dirlen];

    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    const a_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/a.sx", .{absdir}));
    const b_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/b.sx", .{absdir}));
    const ns_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/nsmod.sx", .{absdir}));

    const main_bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, main_path, alloc, .limited(1 << 20));
    const main_source = try alloc.dupeZ(u8, main_bytes);
    var p = try parser.Parser.init(alloc, main_source);
    const root = p.parse() catch return error.ParseFailed;

    var chain = std.StringHashMap(void).init(alloc);
    var cache = imports.ModuleCache.init(alloc, &.{});
    var import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);
    var flat_import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);

    const mod = try imports.resolveImports(
        alloc,
        io,
        root,
        absdir,
        main_path,
        &chain,
        &cache,
        null,
        null,
        &import_graph,
        &flat_import_graph,
    );

    var facts = Facts{ .table = cache.declarations, .diags = errors.DiagnosticList.init(alloc, main_source, main_path) };

    // The MERGED scope the first-wins resolver consumes is unchanged: mergeFlat
    // still drops the second `greet`, so `mod.decls` carries exactly ONE — and
    // it is a.sx's author (the first flat import), not b.sx's.
    var greet_count: usize = 0;
    var merged_greet: ?*const ast.FnDecl = null;
    for (mod.decls) |decl| {
        const name = decl.data.declName() orelse continue;
        if (!std.mem.eql(u8, name, "greet")) continue;
        greet_count += 1;
        if (decl.data == .fn_decl) merged_greet = &decl.data.fn_decl;
    }
    try std.testing.expectEqual(@as(usize, 1), greet_count);

    const a_idx = facts.table.fileScope(a_path) orelse return error.MissingAIndex;
    const b_idx = facts.table.fileScope(b_path) orelse return error.MissingBIndex;
    const a_greet = switch (facts.table.get(a_idx.names.get("greet") orelse return error.MissingAGreet).ref.?) {
        .fn_decl => |fd| fd,
        else => return error.AGreetNotFn,
    };
    const b_greet = switch (facts.table.get(b_idx.names.get("greet") orelse return error.MissingBGreet).ref.?) {
        .fn_decl => |fd| fd,
        else => return error.BGreetNotFn,
    };
    // Distinct authoring decls — not the same node deduped down to one.
    try std.testing.expect(a_greet != b_greet);
    // First-wins: the surviving merged-scope `greet` is a.sx's author.
    try std.testing.expect(merged_greet == a_greet);

    // flat_import_graph carries the two bare `@import` edges, NOT the
    // namespaced `ns :: @import` edge.
    const flat = facts.table.directImports(&flat_import_graph, mod.environment) orelse return error.MissingFlatEdges;
    try std.testing.expect(flat.contains(a_path));
    try std.testing.expect(flat.contains(b_path));
    try std.testing.expect(!flat.contains(ns_path));

    // The full import_graph DOES record the namespaced edge (the contrast that
    // makes the flat-graph exclusion meaningful).
    const full = facts.table.directImports(&import_graph, mod.environment) orelse return error.MissingFullEdges;
    try std.testing.expect(full.contains(a_path));
    try std.testing.expect(full.contains(b_path));
    try std.testing.expect(full.contains(ns_path));
}

test "imports: mixed non-fn/fn same-name collision stays first-wins in merged scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "a.sx", .data = "Widget :: struct { x: i64; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.sx", .data = "Widget :: () -> i64 { 7 }\n" });
    const main_src =
        \\@import "a.sx";
        \\@import "b.sx";
        \\main :: () -> i32 { 0 }
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data = main_src });

    var dirbuf: [4096]u8 = undefined;
    const dirlen = try tmp.dir.realPath(io, &dirbuf);
    const absdir = dirbuf[0..dirlen];
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});

    const main_bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, main_path, alloc, .limited(1 << 20));
    const main_source = try alloc.dupeZ(u8, main_bytes);
    var p = try parser.Parser.init(alloc, main_source);
    const root = p.parse() catch return error.ParseFailed;

    var chain = std.StringHashMap(void).init(alloc);
    var cache = imports.ModuleCache.init(alloc, &.{});
    var import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);
    var flat_import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);

    const mod = try imports.resolveImports(
        alloc,
        io,
        root,
        absdir,
        main_path,
        &chain,
        &cache,
        null,
        null,
        &import_graph,
        &flat_import_graph,
    );

    // Exactly ONE `Widget` survives the merged scope, and it is a.sx's STRUCT —
    // the function author did not displace or duplicate it.
    var widget_count: usize = 0;
    var merged_is_struct = false;
    for (mod.decls) |decl| {
        const name = decl.data.declName() orelse continue;
        if (!std.mem.eql(u8, name, "Widget")) continue;
        widget_count += 1;
        merged_is_struct = decl.data == .struct_decl;
    }
    try std.testing.expectEqual(@as(usize, 1), widget_count);
    try std.testing.expect(merged_is_struct);
}

// Flat imports: each module's authored decls land in ITS OWN scalar index keyed
// by path. Two modules authoring the same `fn`, the same `struct`, and a
// value-vs-type same spelling are ALL retained per-source — no cross-module
// first-wins at the index level. A `const_decl` is stored raw (`.const_decl`),
// not pre-classified into value/fn.
test "flat import declarations retain distinct raw authors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // a.sx: dup() fn, Box struct, Shape as a VALUE const.
    try tmp.dir.writeFile(io, .{ .sub_path = "a.sx", .data = "dup :: () -> i64 { 1 }\nBox :: struct { x: i64; }\nShape :: 7;\n" });
    // b.sx: dup() fn, Box struct, Shape as a TYPE (same spelling as a.sx's value).
    try tmp.dir.writeFile(io, .{ .sub_path = "b.sx", .data = "dup :: () -> i64 { 2 }\nBox :: struct { y: i64; }\nShape :: struct { z: i64; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data = "@import \"a.sx\";\n@import \"b.sx\";\nmain :: () -> i32 { 0 }\n" });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    // Canonical keys for imported modules.
    const a_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/a.sx", .{absdir}));
    const b_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/b.sx", .{absdir}));

    var facts = try buildFacts(alloc, io, absdir, main_path);

    const a_idx = facts.table.fileScope(a_path) orelse return error.MissingAIndex;
    const b_idx = facts.table.fileScope(b_path) orelse return error.MissingBIndex;
    const m_idx = facts.table.fileScope(main_path) orelse return error.MissingMainIndex;

    // The index records its own source path.
    try std.testing.expectEqualStrings(a_path, a_idx.source);

    // main authors `main` as a fn.
    try expectTag(facts.table.get(m_idx.names.get("main") orelse return error.MissingMain).ref.?, .fn_decl);

    // Same-name fn retained per source — two DISTINCT FnDecls.
    const a_dup = facts.table.get(a_idx.names.get("dup") orelse return error.MissingADup).ref.?;
    const b_dup = facts.table.get(b_idx.names.get("dup") orelse return error.MissingBDup).ref.?;
    try expectTag(a_dup, .fn_decl);
    try expectTag(b_dup, .fn_decl);
    try std.testing.expect(a_dup.fn_decl != b_dup.fn_decl);

    // Same-name struct retained per source — two DISTINCT StructDecls.
    const a_box = facts.table.get(a_idx.names.get("Box") orelse return error.MissingABox).ref.?;
    const b_box = facts.table.get(b_idx.names.get("Box") orelse return error.MissingBBox).ref.?;
    try expectTag(a_box, .struct_decl);
    try expectTag(b_box, .struct_decl);
    try std.testing.expect(a_box.struct_decl != b_box.struct_decl);

    // Value-vs-type same spelling across modules: a.sx's `Shape` is a raw const
    // (NOT pre-classified), b.sx's `Shape` is a struct. Both coexist by source.
    try expectTag(facts.table.get(a_idx.names.get("Shape") orelse return error.MissingAShape).ref.?, .const_decl);
    try expectTag(facts.table.get(b_idx.names.get("Shape") orelse return error.MissingBShape).ref.?, .struct_decl);

    // No spurious diagnostics — these are distinct files, not same-module dups.
    try std.testing.expect(!hasErr(&facts.diags, "duplicate top-level"));
}

test "directory import keeps member-file environments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/one.sx", .data = "from_one :: () -> i64 { 1 }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/two.sx", .data = "Two :: struct { v: i64; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data = "@import \"lib\";\nmain :: () -> i32 { 0 }\n" });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    const one_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/lib/one.sx", .{absdir}));
    const two_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/lib/two.sx", .{absdir}));
    const lib_path = try std.fmt.allocPrint(alloc, "{s}/lib", .{absdir});
    var facts = try buildFacts(alloc, io, absdir, main_path);
    try std.testing.expect(facts.table.fileScope(lib_path) == null);
    const one = facts.table.fileScope(one_path) orelse return error.MissingEnvironment;
    const two = facts.table.fileScope(two_path) orelse return error.MissingEnvironment;
    try expectTag(facts.table.get(one.names.get("from_one").?).ref.?, .fn_decl);
    try expectTag(facts.table.get(two.names.get("Two").?).ref.?, .struct_decl);
}

// Namespaced file import (`g :: @import "point.sx"`): recorded as a namespace
// edge whose `target_module_path` is the aliased file, AND as a
// `.namespace_decl` in the importer's scalar index.
test "namespaced file import captures target_module_path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "point.sx", .data = "Point :: struct { x: i64; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data = "g :: @import \"point.sx\";\nmain :: () -> i32 { 0 }\n" });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    // Canonical key for the imported module.
    const point_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/point.sx", .{absdir}));

    var facts = try buildFacts(alloc, io, absdir, main_path);

    const main_edges = (facts.table.fileScope(main_path) orelse return error.MissingEnvironment).namespaces;
    const g = main_edges.get("g") orelse return error.MissingGEdge;
    try std.testing.expectEqualStrings("g", g.alias);
    try std.testing.expectEqualStrings(try imports.canonicalizePath(alloc, main_path), g.importer_source);
    try std.testing.expectEqualStrings(point_path, g.target_module_path);
    try std.testing.expect(g.own_decls.len >= 1);

    // The alias is also a `.namespace_decl` in the importer's scalar index.
    const m_idx = facts.table.fileScope(main_path) orelse return error.MissingMainIndex;
    try expectTag(facts.table.get(m_idx.names.get("g") orelse return error.MissingGRef).ref.?, .namespace_decl);
}

test "namespaced directory import targets its member file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/m.sx", .data = "helper :: () -> i64 { 9 }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data = "pkg :: @import \"pkg\";\nmain :: () -> i32 { 0 }\n" });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    const pkg_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/pkg/m.sx", .{absdir}));

    var facts = try buildFacts(alloc, io, absdir, main_path);

    const main_edges = (facts.table.fileScope(main_path) orelse return error.MissingEnvironment).namespaces;
    const pkg = main_edges.get("pkg") orelse return error.MissingPkgEdge;
    try std.testing.expectEqualStrings(pkg_path, pkg.target_module_path);
}

// C-import namespace (`c :: @import c { @include ... }`): recorded as a namespace
// edge. With no separate sx module, the target is the importing file itself.
test "c-import namespace recorded as an edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "ch.h", .data = "int cm_add(int a, int b);\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data = "cmod :: @import c {\n    @include \"ch.h\";\n};\nmain :: () -> i32 { 0 }\n" });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});

    var facts = try buildFacts(alloc, io, absdir, main_path);

    const main_edges = (facts.table.fileScope(main_path) orelse return error.MissingEnvironment).namespaces;
    const cmod = main_edges.get("cmod") orelse return error.MissingCmodEdge;
    try std.testing.expectEqualStrings("cmod", cmod.alias);
    try std.testing.expectEqualStrings(main_path, cmod.target_module_path);

    const m_idx = facts.table.fileScope(main_path) orelse return error.MissingMainIndex;
    try expectTag(facts.table.get(m_idx.names.get("cmod") orelse return error.MissingCmodRef).ref.?, .namespace_decl);
}

// Duplicate-name invariant: a same-module authored duplicate top-level
// name is DIAGNOSED, not silently dropped. The parser/decl-checker does not
// catch it, so `resolveImports` surfaces it where `addOwnDecl` refuses the
// second author.
test "same-module duplicate top-level name is diagnosed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data = "foo :: () -> i64 { 1 }\nfoo :: () -> i64 { 2 }\nmain :: () -> i32 { 0 }\n" });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});

    var facts = try buildFacts(alloc, io, absdir, main_path);

    try std.testing.expect(hasErr(&facts.diags, "duplicate top-level declaration 'foo'"));
    // The surviving author is still in the scalar index (first-wins, not lost).
    const m_idx = facts.table.fileScope(main_path) orelse return error.MissingMainIndex;
    try expectTag(facts.table.get(m_idx.names.get("foo") orelse return error.MissingFoo).ref.?, .fn_decl);
}

// The duplicate-name invariant also covers NAMESPACE ALIASES. A
// `dup :: @import "…"` alias colliding with a same-module authored name is a
// duplicate in EITHER order — `addNamespace` (alias second) and `addOwnDecl`
// (alias first) each refuse the second author and the site diagnoses it.
// Surviving author is whichever came FIRST.
test "fn-then-namespace-alias same-module collision is diagnosed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "lib.sx", .data = "helper :: () -> i64 { 9 }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data = "dup :: () -> i64 { 1 }\ndup :: @import \"lib.sx\";\nmain :: () -> i32 { 0 }\n" });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});

    var facts = try buildFacts(alloc, io, absdir, main_path);

    try std.testing.expect(hasErr(&facts.diags, "duplicate top-level declaration 'dup'"));
    // The fn came first, so it survives in the scalar index; the alias dropped.
    const m_idx = facts.table.fileScope(main_path) orelse return error.MissingMainIndex;
    try expectTag(facts.table.get(m_idx.names.get("dup") orelse return error.MissingDup).ref.?, .fn_decl);
}

test "namespace-alias-then-fn same-module collision is diagnosed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "lib.sx", .data = "helper :: () -> i64 { 9 }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data = "dup :: @import \"lib.sx\";\ndup :: () -> i64 { 1 }\nmain :: () -> i32 { 0 }\n" });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});

    var facts = try buildFacts(alloc, io, absdir, main_path);

    try std.testing.expect(hasErr(&facts.diags, "duplicate top-level declaration 'dup'"));
    // The alias came first, so the namespace_decl survives; the fn dropped.
    const m_idx = facts.table.fileScope(main_path) orelse return error.MissingMainIndex;
    try expectTag(facts.table.get(m_idx.names.get("dup") orelse return error.MissingDup).ref.?, .namespace_decl);
}

// ── canonicalizePath ──

// One file, many spellings: absolute (under CWD), cwd-relative, redundant-`./`,
// and `seg/../` all canonicalize to the SAME key. This is the mechanism that
// keeps an absolute entry path from splitting the module cache into two
// identities for the same source file.
test "canonicalizePath: abs + cwd-relative + redundant ./ and .. spellings unify" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "mod.sx", .data = "x :: 1;\n" });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];

    const abs_spelling = try std.fmt.allocPrint(alloc, "{s}/mod.sx", .{absdir});
    const canon = try imports.canonicalizePath(alloc, abs_spelling);

    // The tmp dir lives under the test-runner CWD, so the canonical spelling is
    // the cwd-RELATIVE one — the same spelling diagnostics display.
    try std.testing.expect(canon.len > 0);
    try std.testing.expect(canon[0] != '/');

    // Redundant-`./` and `seg/../` variants of the SAME absolute path unify.
    const dotted = try std.fmt.allocPrint(alloc, "{s}/./mod.sx", .{absdir});
    try std.testing.expectEqualStrings(canon, try imports.canonicalizePath(alloc, dotted));
    const upped = try std.fmt.allocPrint(alloc, "{s}/sub/../mod.sx", .{absdir});
    try std.testing.expectEqualStrings(canon, try imports.canonicalizePath(alloc, upped));

    // The cwd-relative spelling is a fixpoint (canonicalizing it changes nothing),
    // and a `./`-prefixed relative spelling collapses to it.
    try std.testing.expectEqualStrings(canon, try imports.canonicalizePath(alloc, canon));
    const rel_dotted = try std.fmt.allocPrint(alloc, "./{s}", .{canon});
    try std.testing.expectEqualStrings(canon, try imports.canonicalizePath(alloc, rel_dotted));
}

test "canonicalizePath: absolute paths under CWD return one caller-owned allocation" {
    const alloc = std.testing.allocator;
    const cwd = imports.processCwd() orelse return error.MissingCwd;
    const absolute = try std.fmt.allocPrint(alloc, "{s}/sub/../a.sx", .{cwd});
    defer alloc.free(absolute);

    const canonical = try imports.canonicalizePath(alloc, absolute);
    defer alloc.free(canonical);
    try std.testing.expectEqualStrings("a.sx", canonical);
}

test "relativePath climbs back into the cwd by its name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cwd = imports.processCwd() orelse return error.MissingCwd;
    // `../app` and `x.sx` share no segment: from `../app`, the way back to
    // `x.sx` passes the cwd itself.
    const expected = try std.fmt.allocPrint(alloc, "../{s}/x.sx", .{std.fs.path.basename(cwd)});
    try std.testing.expectEqualStrings(expected, (try imports.relativePath(alloc, "../app", "x.sx")).?);
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "WorkingDir: a $PWD other than the real cwd respells nothing" {
    const alloc = std.testing.allocator;
    const cwd = imports.processCwd() orelse return error.MissingCwd;
    const parent = std.fs.path.dirname(cwd) orelse return error.SkipZigTest;

    const saved: ?[:0]u8 = if (std.c.getenv("PWD")) |p| try alloc.dupeZ(u8, std.mem.span(p)) else null;
    defer if (saved) |p| {
        _ = setenv("PWD", p, 1);
        alloc.free(p);
    } else {
        _ = unsetenv("PWD");
    };
    const parent_z = try alloc.dupeZ(u8, parent);
    defer alloc.free(parent_z);
    _ = setenv("PWD", parent_z, 1);

    const working_dir = imports.WorkingDir.read(alloc);
    defer working_dir.deinit(alloc);
    const outside = try std.fmt.allocPrint(alloc, "{s}/elsewhere/lib", .{parent});
    defer alloc.free(outside);
    const canonical = try working_dir.canonicalize(alloc, outside);
    defer alloc.free(canonical);
    try std.testing.expectEqualStrings(outside, canonical);
}

test "relativePath relates a path through the $PWD spelling of the cwd" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real/shared");
    try tmp.dir.createDirPath(io, "real/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/shared/where.sx", .data = "x :: 1;\n" });
    try tmp.dir.symLink(io, "real", "link", .{ .is_directory = true });
    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];

    const saved: ?[:0]u8 = if (std.c.getenv("PWD")) |p| try alloc.dupeZ(u8, std.mem.span(p)) else null;
    defer if (saved) |p| {
        _ = setenv("PWD", p, 1);
    } else {
        _ = unsetenv("PWD");
    };
    const before = try alloc.dupeZ(u8, imports.processCwd() orelse return error.MissingCwd);
    _ = setenv("PWD", try std.fmt.allocPrintSentinel(alloc, "{s}/link/shared", .{absdir}, 0), 1);
    imports.enterDirectory(try std.fmt.allocPrintSentinel(alloc, "{s}/real/shared", .{absdir}, 0));
    defer imports.enterDirectory(before);

    const file = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/link/shared/where.sx", .{absdir}));
    try std.testing.expectEqualStrings("where.sx", file);
    const main_dir = try std.fmt.allocPrint(alloc, "{s}/link/sub", .{absdir});
    try std.testing.expectEqualStrings("../shared/where.sx", (try imports.relativePath(alloc, main_dir, file)).?);
}

test "relativePath keeps the getcwd path where the $PWD one opens another file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a/sub");
    try tmp.dir.createDirPath(io, "b/real");
    try tmp.dir.createDirPath(io, "b/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/sub/x.sx", .data = "x :: 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/sub/x.sx", .data = "x :: 2;\n" });
    try tmp.dir.symLink(io, "../b/real", "a/link", .{ .is_directory = true });
    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];

    const saved: ?[:0]u8 = if (std.c.getenv("PWD")) |p| try alloc.dupeZ(u8, std.mem.span(p)) else null;
    defer if (saved) |p| {
        _ = setenv("PWD", p, 1);
    } else {
        _ = unsetenv("PWD");
    };
    const before = try alloc.dupeZ(u8, imports.processCwd() orelse return error.MissingCwd);
    _ = setenv("PWD", try std.fmt.allocPrintSentinel(alloc, "{s}/a/link", .{absdir}, 0), 1);
    imports.enterDirectory(try std.fmt.allocPrintSentinel(alloc, "{s}/b/real", .{absdir}, 0));
    defer imports.enterDirectory(before);

    // From `$PWD`, `../sub` is `a/sub`; the kernel climbs it from `b/real`.
    const file = try std.fmt.allocPrint(alloc, "{s}/a/sub/x.sx", .{absdir});
    const rel = (try imports.relativePath(alloc, "../sub", file)).?;
    try std.testing.expect(imports.sameFileIdentity(alloc, try std.fs.path.join(alloc, &.{ "../sub", rel }), file));
}

test "enterDirectory: a path is spelled against the directory entered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    const inside = try std.fmt.allocPrint(alloc, "{s}/a.sx", .{absdir});

    const before = try alloc.dupeZ(u8, imports.processCwd() orelse return error.MissingCwd);
    imports.enterDirectory(try alloc.dupeZ(u8, absdir));
    defer imports.enterDirectory(before);

    try std.testing.expectEqualStrings("a.sx", try imports.canonicalizePath(alloc, inside));
}

test "sameFileIdentity: distinct spellings of one file match; distinct and unstattable files do not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "mod.sx", .data = "x :: 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other.sx", .data = "y :: 2;\n" });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];

    const mod = try std.fmt.allocPrint(alloc, "{s}/mod.sx", .{absdir});
    const other = try std.fmt.allocPrint(alloc, "{s}/other.sx", .{absdir});

    const dotted = try std.fmt.allocPrint(alloc, "{s}/./mod.sx", .{absdir});
    try std.testing.expect(imports.sameFileIdentity(alloc, mod, dotted));

    // Symlink-following: the link and its target are one file.
    try tmp.dir.symLink(io, "mod.sx", "link.sx", .{});
    const link = try std.fmt.allocPrint(alloc, "{s}/link.sx", .{absdir});
    try std.testing.expect(imports.sameFileIdentity(alloc, mod, link));

    try std.testing.expect(!imports.sameFileIdentity(alloc, mod, other));

    const missing = try std.fmt.allocPrint(alloc, "{s}/absent.sx", .{absdir});
    try std.testing.expect(!imports.sameFileIdentity(alloc, mod, missing));
    try std.testing.expect(!imports.sameFileIdentity(alloc, missing, missing));
}

test "ImportPaths: a spelling names the importing directory's file before a library root's, and itself when nothing is there" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.createDirPath(io, "lib/pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/util.sx", .data = "x :: 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/util.sx", .data = "x :: 2;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/only.sx", .data = "y :: 3;\n" });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    const app = try std.fmt.allocPrint(alloc, "{s}/app", .{absdir});
    const lib = try std.fmt.allocPrint(alloc, "{s}/lib", .{absdir});

    var paths = imports.ImportPaths.init(alloc, null, &.{lib});

    const beside = try paths.resolve(app, "util.sx");
    try std.testing.expectEqual(imports.Target.Kind.file, beside.kind);
    try std.testing.expectEqualStrings(try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/util.sx", .{app})), beside.path);

    const in_library = try paths.resolve(app, "only.sx");
    try std.testing.expectEqualStrings(try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/only.sx", .{lib})), in_library.path);

    try std.testing.expectEqual(imports.Target.Kind.directory, (try paths.resolve(app, "pkg")).kind);

    const absent = try paths.resolve(app, "nowhere/absent.sx");
    try std.testing.expectEqual(imports.Target.Kind.missing, absent.kind);
    try std.testing.expectEqualStrings("nowhere/absent.sx", absent.path);
}

test "ImportPaths: a file that cannot be read is still the spelling's target, before a library root's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "app");
    try tmp.dir.createDirPath(io, "lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/util.sx", .data = "x :: 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lib/util.sx", .data = "x :: 2;\n" });
    try tmp.dir.setFilePermissions(io, "app/util.sx", .fromMode(0), .{});

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    const app = try std.fmt.allocPrint(alloc, "{s}/app", .{absdir});
    const lib = try std.fmt.allocPrint(alloc, "{s}/lib", .{absdir});

    var paths = imports.ImportPaths.init(alloc, null, &.{lib});
    const target = try paths.resolve(app, "util.sx");
    try std.testing.expectEqual(imports.Target.Kind.file, target.kind);
    try std.testing.expectEqualStrings(try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/util.sx", .{app})), target.path);
}

test "ImportPaths: a spelling is looked up once for the directory it is written in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "mod.sx", .data = "x :: 1;\n" });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];

    var paths = imports.ImportPaths.init(alloc, null, &.{});
    const first = try paths.resolve(absdir, "mod.sx");
    try tmp.dir.deleteFile(io, "mod.sx");
    const second = try paths.resolve(absdir, "mod.sx");
    try std.testing.expectEqual(imports.Target.Kind.file, second.kind);
    try std.testing.expectEqualStrings(first.path, second.path);
}

// `link/../other.sx` reaches `real/other.sx` through the kernel and collapses
// to the sibling `other.sx` lexically.
test "ImportPaths: a `..` through a symlinked directory keeps the spelling the kernel followed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real/inner");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/other.sx", .data = "x :: 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other.sx", .data = "x :: 2;\n" });
    try tmp.dir.symLink(io, "real/inner", "link", .{ .is_directory = true });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];

    var paths = imports.ImportPaths.init(alloc, null, &.{});
    const target = try paths.resolve(absdir, "link/../other.sx");
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(alloc, "{s}/link/../other.sx", .{absdir}), target.path);
}

test "ImportPaths: a directory lists its .sx files in byte order, and the file named after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pkg/nested.sx");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/b.sx", .data = "b :: 2;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/a.sx", .data = "a :: 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/notes.txt", .data = "\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg.sx", .data = "p :: 0;\n" });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];

    var paths = imports.ImportPaths.init(alloc, null, &.{});
    const pkg = try paths.resolve(absdir, "pkg");
    const listing = (try paths.listing(io, pkg.path)) orelse return error.MissingListing;

    try std.testing.expectEqual(@as(usize, 2), listing.files.len);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(alloc, "{s}/a.sx", .{pkg.path}), listing.files[0]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(alloc, "{s}/b.sx", .{pkg.path}), listing.files[1]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(alloc, "{s}.sx", .{pkg.path}), listing.sibling orelse return error.MissingSibling);
}

test "ImportPaths: the file named after a directory is listed with it when it cannot be read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/a.sx", .data = "a :: 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg.sx", .data = "p :: 0;\n" });
    try tmp.dir.setFilePermissions(io, "pkg.sx", .fromMode(0), .{});

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];

    var paths = imports.ImportPaths.init(alloc, null, &.{});
    const pkg = try paths.resolve(absdir, "pkg");
    const listing = (try paths.listing(io, pkg.path)) orelse return error.MissingListing;
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(alloc, "{s}.sx", .{pkg.path}), listing.sibling orelse return error.MissingSibling);
}

// ── DeclTable unit tests ──

// Every source / imported / namespaced declaration gets a stable DeclId; the
// RawDeclRef → DeclId → AST node round-trip holds; a generic struct is keyable
// by DeclId; and the namespace target records its members' ids.
test "namespace members and wrapped declarations retain their identities" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = testIo();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "lib.sx", .data = "helper :: () -> i64 { 9 }\nBox :: struct($T: Type) { v: T; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "geom.sx", .data = "Point :: struct { x: i64; }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "main.sx", .data = "@import \"lib.sx\";\ng :: @import \"geom.sx\";\nmain :: () -> i32 { 0 }\n" });

    var dirbuf: [4096]u8 = undefined;
    const absdir = dirbuf[0..try tmp.dir.realPath(io, &dirbuf)];
    const main_path = try std.fmt.allocPrint(alloc, "{s}/main.sx", .{absdir});
    // Canonical key for the imported module.
    const lib_path = try imports.canonicalizePath(alloc, try std.fmt.allocPrint(alloc, "{s}/lib.sx", .{absdir}));

    const main_bytes = try std.Io.Dir.readFileAlloc(.cwd(), io, main_path, alloc, .limited(1 << 20));
    const main_source = try alloc.dupeZ(u8, main_bytes);
    var p = try parser.Parser.init(alloc, main_source);
    const root = p.parse() catch return error.ParseFailed;

    var diags = errors.DiagnosticList.init(alloc, main_source, main_path);
    var chain = std.StringHashMap(void).init(alloc);
    var cache = imports.ModuleCache.init(alloc, &.{});
    var import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);
    var flat_import_graph = std.StringHashMap(std.StringHashMap(void)).init(alloc);

    const mod = try imports.resolveImports(
        alloc,
        io,
        root,
        absdir,
        main_path,
        &chain,
        &cache,
        null,
        &diags,
        &import_graph,
        &flat_import_graph,
    );

    var facts = Facts{ .table = cache.declarations, .diags = diags };
    _ = mod;
    const table = &facts.table;
    defer table.deinit();

    // Every module author resolves to a DeclId that round-trips to the same node
    // and carries the matching name + source. (verifyRoundTrip also asserts this
    // in Debug; this pins the public lookup API too.)
    var seen: usize = 0;
    for (table.environments.items) |env| {
        var nit = env.names.iterator();
        while (nit.next()) |kv| {
            const id = kv.value_ptr.*;
            const info = table.get(id);
            try std.testing.expectEqual(id, table.declIdForRef(info.ref.?).?);
            try std.testing.expectEqualStrings(kv.key_ptr.*, info.name);
            try std.testing.expectEqualStrings(env.source, info.source.?);
            seen += 1;
        }
    }
    try std.testing.expect(seen > 0);

    // The generic struct `Box` (authored in lib.sx) is keyable by DeclId via its
    // inner *StructDecl, and the id reports DeclKind.@"struct" + name "Box".
    const lib_idx = facts.table.fileScope(lib_path) orelse return error.MissingLibIndex;
    const box_ref = facts.table.get(lib_idx.names.get("Box") orelse return error.MissingBox).ref.?;
    const box_sd = switch (box_ref) {
        .struct_decl => |sd| sd,
        .const_decl => |cd| if (cd.value.data == .struct_decl) &cd.value.data.struct_decl else return error.BoxNotStruct,
        else => return error.BoxNotStruct,
    };
    const box_id = table.declIdForRef(.{ .struct_decl = box_sd }) orelse return error.BoxNoDeclId;
    try std.testing.expectEqual(imports.DeclKind.@"struct", table.get(box_id).kind);
    try std.testing.expectEqualStrings("Box", table.get(box_id).name);

    // The namespaced `geom.sx` target records its members' DeclIds (here: Point),
    // each round-tripping to a DeclInfo named "Point".
    const aliases = (facts.table.fileScope(main_path) orelse return error.MissingEnvironment).namespaces;
    const target = aliases.get("g") orelse return error.MissingAlias;
    try std.testing.expect(target.member_ids.len >= 1);
    var found_point = false;
    for (target.member_ids) |id| {
        if (std.mem.eql(u8, table.get(id).name, "Point")) found_point = true;
    }
    try std.testing.expect(found_point);
}

test "environment claims separate scope paths and reject a second author of one name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var p = try parser.Parser.init(alloc, "x :: 1; x :: 2; x :: 3; x :: 4;");
    const root = try p.parse();
    const nodes = root.data.root.decls;
    var table = imports.DeclTable.init(std.testing.allocator);
    defer table.deinit();

    const file = try table.internEnvironment("environment.sx", &.{});
    var spelling = "./environment.sx".*;
    const geo = try table.internEnvironment(&spelling, &.{"geo"});
    spelling[0] = '!';
    try std.testing.expectEqual(file, table.fileEnvironment("./environment.sx").?);
    const nested = try table.internEnvironment("environment.sx", &.{ "geo", "detail" });
    try std.testing.expect(file != geo and geo != nested);
    try std.testing.expectEqual(geo, try table.internEnvironment("environment.sx", &.{"geo"}));
    try std.testing.expect(table.fileEnvironment("missing.sx") == null);
    try std.testing.expect(try table.claim(file, nodes[0]));
    try std.testing.expect(try table.claim(geo, nodes[1]));
    try std.testing.expect(try table.claim(nested, nodes[2]));
    try std.testing.expect(!try table.claim(geo, nodes[3]));

    const a = table.rawAuthor(file, "x").?;
    const b = table.rawAuthor(geo, "x").?;
    const c = table.rawAuthor(nested, "x").?;
    try std.testing.expect(a.id != b.id and b.id != c.id and a.id != c.id);
    try std.testing.expectEqual(geo, table.get(b.id).environment.?);
    try std.testing.expect(table.get(b.id).node.? == nodes[1]);
    try std.testing.expect(table.declIdForRef(imports.rawDeclRefOf(nodes[3]).?) == null);
}

test "claims of one name are given in environment order whatever order they were made in" {
    var table = imports.DeclTable.init(std.testing.allocator);
    defer table.deinit();

    var environments: [3]imports.EnvironmentId = undefined;
    inline for (.{ "a.sx", "b.sx", "c.sx" }, &environments) |path, *env| env.* = try table.internEnvironment(path, &.{});
    inline for (.{ 2, 0, 1 }) |made| try table.bind(environments[made], "x", try table.internSynthetic(null, "x"));

    var claims = table.claimsOf("x");
    for (environments) |env| try std.testing.expectEqual(env, claims.next().?.environment);
    try std.testing.expect(claims.next() == null);
}

test "scope blocks merge by path and keep file-owned declarations and lexical parents" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var p = try parser.Parser.init(
        alloc,
        "geo :: scope { x :: 1; detail :: scope {} } geo :: scope { y :: 2; detail :: scope {} }",
    );
    const root = try p.parse();
    var other_parser = try parser.Parser.init(alloc, "geo :: scope { x :: 3; }");
    const other_root = try other_parser.parse();
    var table = imports.DeclTable.init(std.testing.allocator);
    defer table.deinit();
    const file = try table.internEnvironment("blocks.sx", &.{});
    const root_block = try table.addBlock(file, null, root);
    var first: ?imports.LexicalBlockId = null;
    var first_nested: ?imports.LexicalBlockId = null;
    for (root.data.root.decls) |node| {
        try ast.stampLexicalBlock(node, root_block, &table.signature_writers);
        try std.testing.expect(try table.claim(file, node));
        const block = try table.addScopeBlock(root_block, node);
        const env = table.block(block).environment;
        for (node.data.scope_decl.decls) |member| {
            try ast.stampLexicalBlock(member, block, &table.signature_writers);
            try std.testing.expect(try table.claim(env, member));
        }
        const nested = try table.addScopeBlock(block, node.data.scope_decl.decls[1]);
        try std.testing.expectEqual(block, table.block(nested).parent.?);
        if (first) |previous| {
            try std.testing.expect(previous != block);
            try std.testing.expectEqual(table.block(previous).environment, env);
            try std.testing.expectEqual(table.block(first_nested.?).environment, table.block(nested).environment);
        } else {
            first = block;
            first_nested = nested;
        }
    }
    const geo = table.block(first.?).environment;
    try std.testing.expectEqual(@as(u32, 3), table.environment(geo).names.count());
    const other_file = try table.internEnvironment("other.sx", &.{});
    const other_block = try table.addBlock(other_file, null, other_root);
    const other_scope = other_root.data.root.decls[0];
    try ast.stampLexicalBlock(other_scope, other_block, &table.signature_writers);
    try std.testing.expect(try table.claim(other_file, other_scope));
    const other_body = try table.addScopeBlock(other_block, other_scope);
    const other_geo = table.block(other_body).environment;
    try std.testing.expect(geo != other_geo);
    try std.testing.expectEqual(table.environment(geo).scope.?, table.environment(other_geo).scope.?);
    const other_x = other_scope.data.scope_decl.decls[0];
    try ast.stampLexicalBlock(other_x, other_body, &table.signature_writers);
    try std.testing.expect(try table.claim(other_geo, other_x));
    const x = table.environment(geo).names.get("x").?;
    const y = table.environment(geo).names.get("y").?;
    try std.testing.expect(x != table.environment(other_geo).names.get("x").?);
    try std.testing.expect(table.get(x).lexical_block.? != table.get(y).lexical_block.?);
    try std.testing.expectEqual(geo, table.get(try table.intern("blocks.sx", table.get(y).node.?)).environment.?);
}
