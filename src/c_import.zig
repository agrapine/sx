const std = @import("std");
const ast = @import("ast.zig");
const llvm = @import("llvm_api.zig");
const Node = ast.Node;
const c = llvm.c;
const builtin = @import("builtin");
const cvariadic_cursor = @import("ir/types.zig").cvariadic_cursor;

pub const CSourceLocation = struct {
    file: []const u8,
    line: u32,
};

/// Derive the NDK sysroot path from the NDK root (which by convention
/// lives in `target_config.sysroot` on Android — see target.zig's
/// Android link branch + main.zig's auto-discovery). Returns a NUL-
/// terminated path suitable for clang's `--sysroot <path>` argv.
fn androidSysrootFromNdkRoot(allocator: std.mem.Allocator, ndk_root: []const u8) ![:0]u8 {
    const host_tag: []const u8 = if (builtin.os.tag == .macos) "darwin-x86_64" else "linux-x86_64";
    return try std.fmt.allocPrintSentinel(allocator, "{s}/toolchains/llvm/prebuilt/{s}/sysroot", .{ ndk_root, host_tag }, 0);
}

pub const CImportResult = struct {
    fn_decls: []const *Node,
    /// Source locations for each fn_decl (parallel array, same indices).
    locations: []const CSourceLocation,
};

pub const CImportOutcome = union(enum) {
    success: CImportResult,
    failure: struct {
        header: []const u8,
        message: []const u8,
    },
};

/// Info collected from c_import_decl AST nodes for native compilation.
pub const CImportInfo = struct {
    sources: []const []const u8,
    includes: []const []const u8,
    defines: []const []const u8,
    flags: []const []const u8,
};

pub const CCompilePurpose = enum {
    host_jit,
    linked_build,
};

pub const CCompileSelection = struct {
    clang_triple: ?[]const u8,
    use_link_libc: bool,
};

pub fn selectCCompile(
    purpose: CCompilePurpose,
    configured_triple: ?[]const u8,
    link_libc_triple: ?[]const u8,
) CCompileSelection {
    const use_link_libc = purpose == .linked_build and link_libc_triple != null;
    return .{
        .clang_triple = if (use_link_libc) link_libc_triple.? else configured_triple,
        .use_link_libc = use_link_libc,
    };
}

/// Cache key for one compiled `@source` member. Everything that can
/// change the produced object participates: the source bytes, the
/// unit's declared `@include` headers BY CONTENT, the source's
/// TRANSITIVE quoted includes BY CONTENT (`dep_bytes` — editing any
/// header the compile actually reads invalidates), defines / flags /
/// include dirs in declaration order, the arguments that point the unit
/// at the zig libc and libc++ headers, the toolchain version, the Clang
/// target, the sysroot, and the `--cpu` CPU and features. Section tags
/// keep equal strings in different roles distinct (a define never aliases
/// a flag, an absent triple never aliases an empty one).
pub fn cSourceCacheKey(
    source_bytes: []const u8,
    header_bytes: []const []const u8,
    dep_bytes: []const []const u8,
    defines: []const []const u8,
    flags: []const []const u8,
    include_dirs: []const []const u8,
    libc_args: []const []const u8,
    llvm_version: []const u8,
    triple: ?[]const u8,
    sysroot: ?[]const u8,
    cpu: ?[]const u8,
    features: ?[]const u8,
) u64 {
    const Wyhash = std.hash.Wyhash;
    var key = Wyhash.hash(0, "sx-c-import-v2");
    key = Wyhash.hash(key, source_bytes);
    key = Wyhash.hash(key, "\x01headers");
    for (header_bytes) |hb| key = Wyhash.hash(key, hb);
    key = Wyhash.hash(key, "\x01deps");
    for (dep_bytes) |db| key = Wyhash.hash(key, db);
    key = Wyhash.hash(key, "\x01defines");
    for (defines) |d| key = Wyhash.hash(key, d);
    key = Wyhash.hash(key, "\x01flags");
    for (flags) |f| key = Wyhash.hash(key, f);
    key = Wyhash.hash(key, "\x01incdirs");
    for (include_dirs) |inc| key = Wyhash.hash(key, inc);
    key = Wyhash.hash(key, "\x01libcargs");
    for (libc_args) |arg| key = Wyhash.hash(key, arg);
    key = Wyhash.hash(key, "\x01llvm");
    key = Wyhash.hash(key, llvm_version);
    if (triple) |t| {
        key = Wyhash.hash(key, "\x01triple");
        key = Wyhash.hash(key, t);
    }
    if (sysroot) |sr| {
        key = Wyhash.hash(key, "\x01sysroot");
        key = Wyhash.hash(key, sr);
    }
    if (cpu) |cp| {
        key = Wyhash.hash(key, "\x01cpu");
        key = Wyhash.hash(key, cp);
    }
    if (features) |f| {
        key = Wyhash.hash(key, "\x01features");
        key = Wyhash.hash(key, f);
    }
    return key;
}

/// Quoted `#include "x"` targets in `source`, appended to `out` in
/// order of appearance. Angle includes (<...>) are system headers and
/// never participate in invalidation. Over-collection (an include
/// inside an inactive `#if` branch) is harmless: an extra existing
/// file gets hashed, a missing one is skipped at resolution.
pub fn scanQuotedIncludes(allocator: std.mem.Allocator, source: []const u8, out: *std.ArrayList([]const u8)) !void {
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |line| {
        var s = std.mem.trimStart(u8, line, " \t");
        if (s.len == 0 or s[0] != '#') continue;
        s = std.mem.trimStart(u8, s[1..], " \t");
        if (!std.mem.startsWith(u8, s, "include")) continue;
        s = std.mem.trimStart(u8, s["include".len..], " \t");
        if (s.len < 2 or s[0] != '"') continue;
        const rest = s[1..];
        const end = std.mem.indexOfScalar(u8, rest, '"') orelse continue;
        if (end == 0) continue;
        try out.append(allocator, rest[0..end]);
    }
}

pub const CachedHeader = struct {
    bytes: []const u8,
    quoted_includes: []const []const u8,
    canonical_path: []const u8,
    canonical_owned: ?[:0]u8 = null,
};

pub const IncludeDepCache = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    files: std.StringHashMap(?CachedHeader),

    pub fn init(allocator: std.mem.Allocator, io: std.Io) IncludeDepCache {
        return .{
            .allocator = allocator,
            .io = io,
            .files = std.StringHashMap(?CachedHeader).init(allocator),
        };
    }

    pub fn deinit(self: *IncludeDepCache) void {
        var it = self.files.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.*) |hdr| {
                self.allocator.free(hdr.bytes);
                self.allocator.free(hdr.quoted_includes);
                if (hdr.canonical_owned) |p| self.allocator.free(p);
            }
        }
        self.files.deinit();
    }

    /// Reads `raw_path` without lexical normalization so symlinked parent
    /// directories followed by `..` resolve identically to Clang.
    pub fn load(self: *IncludeDepCache, raw_path: []const u8) !?CachedHeader {
        if (self.files.get(raw_path)) |cached| return cached;
        const key = try self.allocator.dupe(u8, raw_path);
        errdefer self.allocator.free(key);

        const bytes = std.Io.Dir.readFileAlloc(.cwd(), self.io, raw_path, self.allocator, .limited(64 * 1024 * 1024)) catch {
            try self.files.put(key, null);
            return null;
        };
        errdefer self.allocator.free(bytes);

        const quoted_includes = blk: {
            var incs = std.ArrayList([]const u8).empty;
            errdefer incs.deinit(self.allocator);
            try scanQuotedIncludes(self.allocator, bytes, &incs);
            break :blk try incs.toOwnedSlice(self.allocator);
        };
        errdefer self.allocator.free(quoted_includes);

        const canonical_owned: ?[:0]u8 = std.Io.Dir.realPathFileAlloc(.cwd(), self.io, raw_path, self.allocator) catch null;
        errdefer if (canonical_owned) |p| self.allocator.free(p);

        const entry: CachedHeader = .{
            .bytes = bytes,
            .quoted_includes = quoted_includes,
            .canonical_path = if (canonical_owned) |p| p else key,
            .canonical_owned = canonical_owned,
        };
        try self.files.put(key, entry);
        return entry;
    }
};

/// The transitive closure of quoted includes reachable from
/// `root_path`/`root_bytes`, each include resolved against its
/// includer's directory first and the unit's include dirs second;
/// unresolvable names (system or conditionally-absent includes) are
/// skipped. Returns the file CONTENTS of every dependency for
/// cache-key participation — editing any header the compile actually
/// reads must change the key.
pub fn collectIncludeDepBytes(
    allocator: std.mem.Allocator,
    cache: *IncludeDepCache,
    root_path: []const u8,
    root_bytes: []const u8,
    include_dirs: []const []const u8,
) ![]const []const u8 {
    const Pending = struct {
        path: []const u8,
        owned_path: ?[]u8 = null,
        quoted_includes: []const []const u8,
    };

    var root_incs = std.ArrayList([]const u8).empty;
    defer root_incs.deinit(allocator);
    try scanQuotedIncludes(allocator, root_bytes, &root_incs);

    var dep_bytes = std.ArrayList([]const u8).empty;
    errdefer dep_bytes.deinit(allocator);

    const real_root_owned: ?[:0]u8 = std.Io.Dir.realPathFileAlloc(.cwd(), cache.io, root_path, allocator) catch null;
    defer if (real_root_owned) |p| allocator.free(p);

    var queue = std.ArrayList(Pending).empty;
    defer {
        for (queue.items) |item| {
            if (item.owned_path) |p| allocator.free(p);
        }
        queue.deinit(allocator);
    }

    // `visited` borrows `real_root_owned` and `queue` paths, so it deinits first.
    var visited = std.StringHashMap(void).init(allocator);
    defer visited.deinit();
    try visited.put(root_path, {});
    if (real_root_owned) |real_root| {
        try visited.put(real_root, {});
    }

    try queue.append(allocator, .{ .path = root_path, .quoted_includes = root_incs.items });

    var idx: usize = 0;
    while (idx < queue.items.len) : (idx += 1) {
        const item = queue.items[idx];
        const base = dirName(item.path);
        for (item.quoted_includes) |inc| {
            if (std.fs.path.isAbsolute(inc)) {
                if (visited.contains(inc)) continue;
                const hdr = (try cache.load(inc)) orelse continue;
                if (visited.contains(hdr.canonical_path)) continue;
                try visited.put(inc, {});
                try visited.put(hdr.canonical_path, {});
                try dep_bytes.append(allocator, hdr.bytes);
                try queue.append(allocator, .{ .path = inc, .quoted_includes = hdr.quoted_includes });
                continue;
            }
            var dir_idx: usize = 0;
            while (dir_idx <= include_dirs.len) : (dir_idx += 1) {
                const dir = if (dir_idx == 0) base else include_dirs[dir_idx - 1];
                const cand = try std.fs.path.join(allocator, &.{ dir, inc });
                var kept = false;
                defer if (!kept) allocator.free(cand);
                if (visited.contains(cand)) break;
                const hdr = (try cache.load(cand)) orelse continue;
                if (visited.contains(hdr.canonical_path)) break;
                try queue.append(allocator, .{ .path = cand, .owned_path = cand, .quoted_includes = hdr.quoted_includes });
                kept = true;
                try visited.put(cand, {});
                try visited.put(hdr.canonical_path, {});
                try dep_bytes.append(allocator, hdr.bytes);
                break;
            }
        }
    }
    return try dep_bytes.toOwnedSlice(allocator);
}

var clang_parse_lock: std.atomic.Mutex = .unlocked;

/// Parse C headers to extract function declarations as synthetic AST nodes.
/// Called during import resolution (no LLVM context needed).
pub fn processCImport(
    allocator: std.mem.Allocator,
    includes: []const []const u8,
    defines: []const []const u8,
    flags: []const []const u8,
) !CImportOutcome {
    // Build clang args: -I dirs, -D defines, raw flags
    var args_list = std.ArrayList([*c]const u8).empty;

    for (includes) |inc| {
        const dir = dirName(inc);
        const arg = try allocPrintZ(allocator, "-I{s}", .{dir});
        try args_list.append(allocator, arg.ptr);
    }
    for (defines) |def| {
        const arg = try allocPrintZ(allocator, "-D{s}", .{def});
        try args_list.append(allocator, arg.ptr);
    }
    for (flags) |flag| {
        const arg = try allocator.dupeZ(u8, flag);
        try args_list.append(allocator, arg.ptr);
    }

    var all_decls = std.ArrayList(*Node).empty;
    var all_locs = std.ArrayList(CSourceLocation).empty;

    for (includes) |header| {
        const header_z = try allocator.dupeZ(u8, header);
        var err_msg: [*c]u8 = null;

        const args_ptr: [*c][*c]const u8 = if (args_list.items.len > 0)
            @ptrCast(args_list.items.ptr)
        else
            null;

        while (!clang_parse_lock.tryLock()) {
            std.Thread.yield() catch {};
        }
        defer clang_parse_lock.unlock();

        const info = c.sx_clang_parse_header(
            header_z.ptr,
            args_ptr,
            @intCast(args_list.items.len),
            &err_msg,
        );

        if (info == null) {
            defer std.c.free(err_msg);
            return .{ .failure = .{
                .header = header,
                .message = try allocator.dupe(u8, std.mem.span(err_msg)),
            } };
        }
        defer c.sx_clang_free_header_info(info);

        const funcs = info.*.functions;
        const num: usize = @intCast(info.*.num_functions);

        for (0..num) |i| {
            const fi = funcs[i];
            const name = try allocator.dupe(u8, std.mem.span(fi.name));

            // Build params
            var params = std.ArrayList(ast.Param).empty;
            const np: usize = @intCast(fi.num_params);
            for (0..np) |j| {
                const pi = fi.params[j];
                const pname_raw = std.mem.span(pi.name);
                const pname = if (pname_raw.len > 0)
                    try allocator.dupe(u8, pname_raw)
                else
                    try std.fmt.allocPrint(allocator, "p{d}", .{j});
                const ptype_node = if (pi.is_va_list != 0)
                    try makeTypeExprNode(allocator, cvariadic_cursor)
                else
                    try mapCTypeToSxNode(allocator, std.mem.span(pi.type_spelling));

                try params.append(allocator, .{
                    .name = pname,
                    .name_span = .{ .start = 0, .end = 0 },
                    .type_expr = ptype_node,
                    // Extern C param names (`i16`, `i8`, …) are RAW — exempt from
                    // the reserved-type-name binding check; generated bindings
                    // must import without hand-edits.
                    .is_raw = true,
                });
            }

            // Return type
            const ret_str = std.mem.span(fi.return_type);
            const ret_node = if (std.mem.eql(u8, ret_str, "void"))
                null
            else
                try mapCTypeToSxNode(allocator, ret_str);

            // Extern-import body: an empty block + `extern_export = .extern_` (no
            // LIB / csym — symbols resolve at runtime). Same shape the
            // `@extern` attribute produces; lowering reads `extern_export`.
            const extern_body = try allocator.create(Node);
            extern_body.* = .{
                .span = .{ .start = 0, .end = 0 },
                .data = .{ .block = .{ .stmts = &.{}, .produces_value = false } },
            };

            const fn_node = try allocator.create(Node);
            fn_node.* = .{
                .span = .{ .start = 0, .end = 0 },
                .data = .{
                    .fn_decl = .{
                        .name = name,
                        .params = try params.toOwnedSlice(allocator),
                        .return_type = ret_node,
                        .body = extern_body,
                        .extern_export = .extern_,
                        .is_c_variadic = fi.is_variadic != 0,
                        // A C function whose own NAME collides with a reserved type
                        // spelling (`int i8(int);`) is RAW — exempt from the
                        // reserved-type-name decl check so generated bindings import
                        // without hand-edits.
                        .is_raw = true,
                    },
                },
            };

            try all_decls.append(allocator, fn_node);

            // Collect source location
            const src_file = if (fi.source_file) |sf|
                try allocator.dupe(u8, std.mem.span(sf))
            else
                header;
            try all_locs.append(allocator, .{
                .file = src_file,
                .line = @intCast(fi.source_line),
            });
        }
    }

    return .{ .success = .{
        .fn_decls = try all_decls.toOwnedSlice(allocator),
        .locations = try all_locs.toOwnedSlice(allocator),
    } };
}

// ---------------------------------------------------------------------------
// Native C compilation (compile to .o, not LLVM module)
// ---------------------------------------------------------------------------

// ── extern ref validation ───────────────────────────────────────────

/// Every declaration list reachable from the root, each once.
const ReachableLists = struct {
    seen: ast.DeclLists,
    lists: std.ArrayList([]const *Node) = .empty,

    fn collect(self: *ReachableLists, arena: std.mem.Allocator, decls: []const *Node) !void {
        if (!self.seen.enter(decls)) return;
        try self.lists.append(arena, decls);
        for (decls) |d| switch (d.data) {
            .namespace_decl => |ns| try self.collect(arena, ns.decls),
            .scope_decl => |scope| try self.collect(arena, scope.decls),
            else => {},
        };
    }
};

/// The name and members of a scope or namespace declaration.
fn container(d: *const Node) ?struct { name: []const u8, decls: []const *Node } {
    return switch (d.data) {
        .namespace_decl => |ns| .{ .name = ns.name, .decls = ns.decls },
        .scope_decl => |scope| .{ .name = scope.name, .decls = scope.decls },
        else => null,
    };
}

/// Whether `ref` names an extern target: a `@library` constant by its bare
/// name or by any dotted suffix of its enclosing scope path (`libc`,
/// `c.libc`, `s.c.libc`), or a NAMED `@import c` unit, which lowers to a
/// namespace wrapping its c_import_decl.
fn namesExternTarget(lists: []const []const *Node, ref: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, ref, '.') orelse {
        for (lists) |list| for (list) |d| switch (d.data) {
            .library_decl => |ld| if (std.mem.eql(u8, ld.name, ref)) return true,
            .namespace_decl => |ns| if (std.mem.eql(u8, ns.name, ref)) {
                for (ns.decls) |nd| if (nd.data == .c_import_decl) return true;
            },
            else => {},
        };
        return false;
    };
    for (lists) |list| for (list) |d| {
        const outer = container(d) orelse continue;
        if (std.mem.eql(u8, outer.name, ref[0..dot]) and pathNamesLibrary(outer.decls, ref[dot + 1 ..])) return true;
    };
    return false;
}

fn pathNamesLibrary(decls: []const *Node, path: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, path, '.') orelse {
        for (decls) |d| if (d.data == .library_decl and std.mem.eql(u8, d.data.library_decl.name, path)) return true;
        return false;
    };
    for (decls) |d| {
        const inner = container(d) orelse continue;
        if (std.mem.eql(u8, inner.name, path[0..dot]) and pathNamesLibrary(inner.decls, path[dot + 1 ..])) return true;
    }
    return false;
}

const ExternRefCheck = struct {
    lists: []const []const *Node,
    verdicts: std.StringHashMap(bool),
    walked: ast.DeclLists,
    checked: std.AutoHashMap(*const Node, void),
    diags: *@import("errors.zig").DiagnosticList,

    fn check(self: *ExternRefCheck, decls: []const *Node) !void {
        if (!self.walked.enter(decls)) return;
        for (decls) |d| {
            switch (d.data) {
                .fn_decl => |fd| {
                    // A library reference rides on the `@extern(LIB)` attribute
                    // (extern_lib); it must name a declared @library / @import c unit.
                    if (fd.extern_export != .extern_) continue;
                    const ref = fd.extern_lib orelse continue;
                    if ((try self.checked.getOrPut(d)).found_existing) continue;
                    const verdict = try self.verdicts.getOrPut(ref);
                    if (!verdict.found_existing) verdict.value_ptr.* = namesExternTarget(self.lists, ref);
                    if (!verdict.value_ptr.*) {
                        self.diags.addFmtInFile(.err, d.source_file, d.span, "extern library '{s}' is not declared; expected a @library constant or a named '@import c' unit", .{ref});
                    }
                },
                .namespace_decl => |ns| try self.check(ns.decls),
                .scope_decl => |scope| try self.check(scope.decls),
                else => {},
            }
        }
    }
};

/// Validate every `@extern(<ref>)` in the merged program: the ref must
/// name a `@library` constant or a NAMED `@import c` unit. Refs are
/// author-side module-local names, but modules merge flat or
/// namespaced into one tree, so existence is checked program-wide.
/// Decls synthesized from `@include` headers carry no ref and are
/// exempt.
pub fn validateExternRefs(allocator: std.mem.Allocator, root: *const Node, diags: *@import("errors.zig").DiagnosticList) !void {
    if (root.data != .root) return;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var reachable = ReachableLists{ .seen = .init(arena) };
    try reachable.collect(arena, root.data.root.decls);
    var check = ExternRefCheck{
        .lists = reachable.lists.items,
        .verdicts = .init(arena),
        .walked = .init(arena),
        .checked = .init(arena),
        .diags = diags,
    };
    try check.check(root.data.root.decls);
}

/// A cached entry must at least LOOK like an object file (Mach-O,
/// ELF, or wasm magic) — a truncated or garbage entry falls back to a
/// fresh compile instead of poisoning the link with an opaque error.
pub fn objectMagicOk(data: []const u8) bool {
    if (data.len < 4) return false;
    if (data[0] == 0x7f and data[1] == 'E' and data[2] == 'L' and data[3] == 'F') return true;
    if (data[0] == 0xcf and data[1] == 0xfa and data[2] == 0xed and data[3] == 0xfe) return true; // Mach-O 64
    if (data[0] == 0xce and data[1] == 0xfa and data[2] == 0xed and data[3] == 0xfe) return true; // Mach-O 32
    if (data[0] == 0x00 and data[1] == 'a' and data[2] == 's' and data[3] == 'm') return true; // wasm (emcc -c)
    return false;
}

fn loadCachedObject(path: [:0]const u8) ?c.LLVMMemoryBufferRef {
    var buf: c.LLVMMemoryBufferRef = null;
    var err_msg: [*c]u8 = null;
    if (c.LLVMCreateMemoryBufferWithContentsOfFile(path.ptr, &buf, &err_msg) != 0) {
        if (err_msg != null) c.LLVMDisposeMessage(err_msg);
        return null;
    }
    const start = c.LLVMGetBufferStart(buf);
    const size = c.LLVMGetBufferSize(buf);
    if (start == null or size < 4) {
        c.LLVMDisposeMemoryBuffer(buf);
        return null;
    }
    const data = @as([*]const u8, @ptrCast(start))[0..size];
    if (!objectMagicOk(data)) {
        c.LLVMDisposeMemoryBuffer(buf);
        return null;
    }
    return buf;
}

var g_cache_tmp_seq: std.atomic.Value(u64) = .init(0);
var g_worker_exe: ?[]const u8 = null;

/// Registers the `sx` executable path used to spawn parallel C compile workers.
/// Leaves subprocess workers disabled when unset (such as in unit test binaries).
pub fn setWorkerExe(path: []const u8) void {
    g_worker_exe = path;
}

// Best-effort, never fails the build: stage inside the cache directory and
// rename atomically into place so concurrent readers never observe partial writes.
fn saveCachedObject(allocator: std.mem.Allocator, obj_buf: c.LLVMMemoryBufferRef, io: std.Io, cache_path: [:0]const u8) bool {
    const start = c.LLVMGetBufferStart(obj_buf);
    const size = c.LLVMGetBufferSize(obj_buf);
    if (start == null or size == 0) return false;
    const data = @as([*]const u8, @ptrCast(start))[0..size];
    const dir = std.fs.path.dirname(cache_path) orelse ".";
    const seq = g_cache_tmp_seq.fetchAdd(1, .monotonic);
    const tmp = std.fmt.allocPrint(allocator, "{s}/.tmp-c-{d}-{d}", .{ dir, std.c.getpid(), seq }) catch return false;
    defer allocator.free(tmp);
    if (!std.mem.eql(u8, dir, ".")) {
        std.Io.Dir.createDirPath(.cwd(), io, dir) catch return false;
    }
    std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = tmp, .data = data }) catch return false;
    std.Io.Dir.rename(.cwd(), tmp, .cwd(), cache_path, io) catch {
        std.Io.Dir.deleteFile(.cwd(), io, tmp) catch {};
        return false;
    };
    return true;
}

/// Exclusive per-key advisory lock on `<cache_path>.lock` so concurrent `sx`
/// processes compiling the same cold C unit compile it once and reuse the
/// cached object. Best-effort: returns null fd on any OS error.
const CacheLock = struct {
    fd: ?std.c.fd_t = null,

    fn acquire(allocator: std.mem.Allocator, cache_path: [:0]const u8) CacheLock {
        if (comptime builtin.os.tag == .windows) return .{};
        const lock_path = std.fmt.allocPrintSentinel(allocator, "{s}.lock", .{cache_path}, 0) catch return .{};
        defer allocator.free(lock_path);
        const fd = std.c.open(lock_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true }, @as(c_uint, 0o644));
        if (fd < 0) return .{};
        while (true) {
            const rc = std.c.flock(fd, std.posix.LOCK.EX);
            if (rc == 0) return .{ .fd = fd };
            if (std.c.errno(rc) == .INTR) continue;
            _ = std.c.close(fd);
            return .{};
        }
    }

    fn release(self: *CacheLock) void {
        if (comptime builtin.os.tag == .windows) return;
        if (self.fd) |fd| {
            _ = std.c.flock(fd, std.posix.LOCK.UN);
            _ = std.c.close(fd);
            self.fd = null;
        }
    }
};

/// Subprocess worker for `sx __compile-c-object <cache_path> <src> [--cpu <cpu>] [--features <features>] [-- <clang_args...>]`.
pub fn runCompileWorker(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    if (args.len < 2) return error.InvalidArguments;
    const cache_path_arg = args[0];
    const src_arg = args[1];
    var cpu_arg: ?[]const u8 = null;
    var features_arg: ?[]const u8 = null;
    var clang_args: []const []const u8 = &.{};

    var arg_i: usize = 2;
    while (arg_i < args.len) : (arg_i += 1) {
        if (std.mem.eql(u8, args[arg_i], "--")) {
            clang_args = args[arg_i + 1 ..];
            break;
        } else if (std.mem.eql(u8, args[arg_i], "--cpu")) {
            arg_i += 1;
            if (arg_i >= args.len) return error.InvalidArguments;
            cpu_arg = args[arg_i];
        } else if (std.mem.eql(u8, args[arg_i], "--features")) {
            arg_i += 1;
            if (arg_i >= args.len) return error.InvalidArguments;
            features_arg = args[arg_i];
        } else {
            return error.InvalidArguments;
        }
    }

    if (std.fs.path.dirname(cache_path_arg)) |dir| {
        std.Io.Dir.createDirPath(.cwd(), io, dir) catch {};
    }

    const cache_path = try allocator.dupeZ(u8, cache_path_arg);
    defer allocator.free(cache_path);
    const src_z = try allocator.dupeZ(u8, src_arg);
    defer allocator.free(src_z);
    const cpu_z: ?[:0]u8 = if (cpu_arg) |cpu| try allocator.dupeZ(u8, cpu) else null;
    defer if (cpu_z) |p| allocator.free(p);
    const features_z: ?[:0]u8 = if (features_arg) |feat| try allocator.dupeZ(u8, feat) else null;
    defer if (features_z) |p| allocator.free(p);

    var lock = CacheLock.acquire(allocator, cache_path);
    defer lock.release();
    if (loadCachedObject(cache_path)) |existing| {
        c.LLVMDisposeMemoryBuffer(existing);
        return;
    }

    const c_args_owned = try allocator.alloc([:0]u8, clang_args.len);
    var duped: usize = 0;
    defer {
        for (c_args_owned[0..duped]) |s| allocator.free(s);
        allocator.free(c_args_owned);
    }
    const c_args_ptrs = try allocator.alloc([*c]const u8, clang_args.len);
    defer allocator.free(c_args_ptrs);
    for (clang_args, 0..) |a, idx| {
        c_args_owned[idx] = try allocator.dupeZ(u8, a);
        duped += 1;
        c_args_ptrs[idx] = c_args_owned[idx].ptr;
    }

    const args_ptr: [*c][*c]const u8 = if (c_args_ptrs.len > 0) @ptrCast(c_args_ptrs.ptr) else null;
    const cpu_ptr: ?[*:0]const u8 = if (cpu_z) |p| p.ptr else null;
    const features_ptr: ?[*:0]const u8 = if (features_z) |p| p.ptr else null;
    var err_msg: [*c]u8 = null;
    const obj_buf = c.sx_clang_compile_to_object(
        src_z.ptr,
        args_ptr,
        @intCast(c_args_ptrs.len),
        cpu_ptr,
        features_ptr,
        &err_msg,
    );
    if (obj_buf == null) {
        if (err_msg) |e| {
            defer std.c.free(err_msg);
            std.debug.print("clang compile error for '{s}': {s}\n", .{ src_arg, std.mem.span(e) });
        }
        return error.CompileError;
    }
    defer c.LLVMDisposeMemoryBuffer(obj_buf);

    if (!saveCachedObject(allocator, obj_buf, io, cache_path)) return error.CacheWriteFailed;
}

/// Compile C sources to native object files (in memory), through a
/// persistent content-addressed cache (`.sx-cache/c-<key>.o`, default
/// on). A `@source` unit recompiles only when its cache key changes —
/// see `cSourceCacheKey` for what participates. Any cache-machinery
/// failure (unreadable input for hashing, corrupt entry) falls back to
/// a fresh compile; the cache can never fail a build.
/// Returns list of LLVMMemoryBufferRef (each containing a .o file).
pub fn compileCToObjects(
    allocator: std.mem.Allocator,
    io: std.Io,
    infos: []const CImportInfo,
    target_config: @import("target.zig").TargetConfig,
    purpose: CCompilePurpose,
) ![]c.LLVMMemoryBufferRef {
    const CompileJob = struct {
        src: []const u8,
        src_z: ?[:0]const u8,
        args_ptr: [*c][*c]const u8,
        args_len: c_int,
        cache_path: ?[:0]const u8,
        obj_buf: ?c.LLVMMemoryBufferRef = null,
    };

    var obj_bufs = std.ArrayList(c.LLVMMemoryBufferRef).empty;
    var labels = std.ArrayList([]const u8).empty; // source path per buffer, for diagnostics
    var jobs = std.ArrayList(CompileJob).empty;
    defer jobs.deinit(allocator);
    var cacheable_misses = std.ArrayList(usize).empty;
    defer cacheable_misses.deinit(allocator);
    var dep_cache = IncludeDepCache.init(allocator, io);
    defer dep_cache.deinit();

    var ver_maj: c_uint = 0;
    var ver_min: c_uint = 0;
    var ver_pat: c_uint = 0;
    c.LLVMGetVersion(&ver_maj, &ver_min, &ver_pat);
    const llvm_version = try std.fmt.allocPrint(allocator, "{d}.{d}.{d}", .{ ver_maj, ver_min, ver_pat });
    const configured_triple: ?[]const u8 = if (target_config.triple) |t| std.mem.span(t) else null;
    const opt_flag = target_config.opt_level.toClangFlag();
    // `jit_emutls` serves the JIT's TLS. A linked build uses native TLS on
    // every triple, including those whose Clang default is emulated.
    const tls_flag: [:0]const u8 = switch (purpose) {
        .host_jit => "-femulated-tls",
        .linked_build => "-fno-emulated-tls",
    };
    const libc = switch (purpose) {
        .host_jit => null,
        .linked_build => try @import("target.zig").libcIncludeDirs(allocator, io, target_config),
    };
    const selection = selectCCompile(
        purpose,
        configured_triple,
        if (libc) |lh| lh.triple else null,
    );
    // Target linked by the zig backend: the embedded clang has no libc
    // headers for it. Point it at the bundled-zig libc include set
    // (musl/glibc/darwin, mirroring `zig cc`) so `<string.h>`/`<stdio.h>`
    // resolve, and a C++ source at the libc++ headers and macros of that zig,
    // as `zig c++` does (a C source reads none of the macros). `-nostdlibinc`
    // drops the standard system dirs (keeping clang's own builtin headers)
    // so a host's `/usr/include` cannot supply a second libc behind these —
    // the link resolves exactly one. See target.libcIncludeDirs.
    // libc++'s C headers (`<stdlib.h>`, …) `#include_next` the libc ones, so
    // the libc dirs come after the `-stdlib++-isystem` dirs, which the driver
    // puts after every `-isystem` dir: they go in as `-idirafter`. The order
    // is zig's: libc++, clang's builtin headers, libc, all after a user `-I`.
    // The libc the unit compiles against is not implied by the other key
    // material: the same source, flags and (absent) `--target` compile against
    // the host libc or against zig's musl depending on how the link resolves.
    var libc_args = std.ArrayList([:0]const u8).empty;
    if (selection.use_link_libc) {
        const lh = libc.?;
        try libc_args.append(allocator, "-nostdlibinc");
        for (lh.cxx_dirs) |dir| {
            try libc_args.append(allocator, "-stdlib++-isystem");
            try libc_args.append(allocator, try allocator.dupeZ(u8, dir));
        }
        for (lh.dirs) |dir| {
            try libc_args.append(allocator, "-idirafter");
            try libc_args.append(allocator, try allocator.dupeZ(u8, dir));
        }
        for (lh.cxx_defines) |def| {
            try libc_args.append(allocator, try allocPrintZ(allocator, "-D{s}", .{def}));
        }
    }
    var codegen_flags = std.ArrayList([:0]const u8).empty;
    try target_config.cCodegenFlags(&codegen_flags, allocator);

    for (infos) |info| {
        if (info.sources.len == 0) continue;

        // Build clang args: -I dirs, -D defines, raw flags
        var args_list = std.ArrayList([*c]const u8).empty;
        // Cross-compile target: forward -target / -isysroot when set. A zig
        // libc header set names its link target instead — it owns the libc
        // below, and `target_config.triple` is null for a native build.
        if (selection.clang_triple) |triple| {
            try args_list.append(allocator, "-target");
            try args_list.append(allocator, (try allocator.dupeZ(u8, triple)).ptr);
        }
        if (target_config.sysroot) |sr| {
            try args_list.append(allocator, "-isysroot");
            try args_list.append(allocator, (try allocator.dupeZ(u8, sr)).ptr);
        }
        // Android: route through the NDK sysroot so bionic headers resolve.
        // The embedded clang library doesn't know how to be an Android cross-
        // compiler on its own. `target_config.sysroot` holds the NDK root
        // by convention (main.zig auto-fills it for --target android), so
        // derive the headers/libs sysroot inside it.
        if (target_config.isAndroid()) {
            if (target_config.sysroot) |ndk_root| {
                const sysroot = try androidSysrootFromNdkRoot(allocator, ndk_root);
                try args_list.append(allocator, "--sysroot");
                try args_list.append(allocator, sysroot.ptr);
            }
        }
        for (libc_args.items) |arg| try args_list.append(allocator, arg.ptr);
        try args_list.append(allocator, opt_flag.ptr);
        try args_list.append(allocator, tls_flag.ptr);
        for (codegen_flags.items) |flag| try args_list.append(allocator, flag.ptr);
        var inc_dirs = std.ArrayList([]const u8).empty;
        for (info.includes) |inc| {
            const dir = dirName(inc);
            try inc_dirs.append(allocator, dir);
            try args_list.append(allocator, (try allocPrintZ(allocator, "-I{s}", .{dir})).ptr);
        }
        for (info.defines) |def| {
            try args_list.append(allocator, (try allocPrintZ(allocator, "-D{s}", .{def})).ptr);
        }
        for (info.flags) |flag| {
            try args_list.append(allocator, (try allocator.dupeZ(u8, flag)).ptr);
        }

        // The effective optimization flag participates in the persistent cache
        // key. User flags follow it (and therefore may deliberately override it).
        var cache_flags = std.ArrayList([]const u8).empty;
        try cache_flags.append(allocator, opt_flag);
        try cache_flags.append(allocator, tls_flag);
        for (codegen_flags.items) |flag| try cache_flags.append(allocator, flag);
        try cache_flags.appendSlice(allocator, info.flags);

        const args_ptr: [*c][*c]const u8 = if (args_list.items.len > 0)
            @ptrCast(args_list.items.ptr)
        else
            null;
        const args_len: c_int = @intCast(args_list.items.len);

        // Declared headers participate in the cache key BY CONTENT; an
        // unreadable one disables caching for this unit, never the build.
        var header_bytes = std.ArrayList([]const u8).empty;
        var cache_ok = true;
        for (info.includes) |inc| {
            const hdr = (try dep_cache.load(inc)) orelse {
                cache_ok = false;
                break;
            };
            try header_bytes.append(allocator, hdr.bytes);
        }

        for (info.sources) |src| {
            var cache_path: ?[:0]const u8 = null;
            var cached_obj: ?c.LLVMMemoryBufferRef = null;
            if (cache_ok) {
                if (std.Io.Dir.readFileAlloc(.cwd(), io, src, allocator, .limited(64 * 1024 * 1024))) |src_bytes| {
                    defer allocator.free(src_bytes);
                    const dep_bytes = collectIncludeDepBytes(allocator, &dep_cache, src, src_bytes, inc_dirs.items) catch &.{};
                    defer if (dep_bytes.len > 0) allocator.free(dep_bytes);
                    const key = cSourceCacheKey(
                        src_bytes,
                        header_bytes.items,
                        dep_bytes,
                        info.defines,
                        cache_flags.items,
                        inc_dirs.items,
                        libc_args.items,
                        llvm_version,
                        selection.clang_triple,
                        target_config.sysroot,
                        std.mem.span(target_config.getCpu()),
                        std.mem.span(target_config.getFeatures()),
                    );
                    cache_path = try std.fmt.allocPrintSentinel(allocator, ".sx-cache/c-{x:0>16}.o", .{key}, 0);
                    cached_obj = loadCachedObject(cache_path.?);
                } else |_| {}
            }

            const job_idx = jobs.items.len;
            const src_z: ?[:0]const u8 = if (cached_obj == null) try allocator.dupeZ(u8, src) else null;
            try jobs.append(allocator, .{
                .src = src,
                .src_z = src_z,
                .args_ptr = args_ptr,
                .args_len = args_len,
                .cache_path = cache_path,
                .obj_buf = cached_obj,
            });
            if (cached_obj == null and cache_path != null) {
                try cacheable_misses.append(allocator, job_idx);
            }
        }
    }

    if (cacheable_misses.items.len > 0) {
        std.Io.Dir.createDirPath(.cwd(), io, ".sx-cache") catch {};
    }

    if (g_worker_exe) |worker_exe| {
        if (cacheable_misses.items.len >= 2) {
            const cpus = std.Thread.getCpuCount() catch 1;
            const max_workers: usize = @min(16, @max(1, cpus -| 2));
            const worker_count: usize = @min(cacheable_misses.items.len, max_workers);
            if (worker_count >= 2) {
                const cpu_str = std.mem.span(target_config.getCpu());
                const features_opt: ?[]const u8 = if (target_config.features) |f| std.mem.span(f) else null;
                // Build every child argv on the main thread: `sx.heap.allocator`
                // serves one thread, so worker threads only spawn and wait via `io`.
                const worker_argvs = try allocator.alloc([]const []const u8, cacheable_misses.items.len);
                var built_argvs: usize = 0;
                defer {
                    for (worker_argvs[0..built_argvs]) |argv| allocator.free(argv);
                    allocator.free(worker_argvs);
                }
                for (cacheable_misses.items, 0..) |job_idx, m_idx| {
                    const job = jobs.items[job_idx];
                    const c_argc: usize = @intCast(job.args_len);
                    const feat_len: usize = if (features_opt != null) 2 else 0;
                    const clang_len: usize = if (c_argc > 0) 1 + c_argc else 0;
                    const argv = try allocator.alloc([]const u8, 6 + feat_len + clang_len);
                    var k: usize = 0;
                    argv[k] = worker_exe;
                    k += 1;
                    argv[k] = "__compile-c-object";
                    k += 1;
                    argv[k] = job.cache_path.?;
                    k += 1;
                    argv[k] = job.src;
                    k += 1;
                    argv[k] = "--cpu";
                    k += 1;
                    argv[k] = cpu_str;
                    k += 1;
                    if (features_opt) |feat| {
                        argv[k] = "--features";
                        k += 1;
                        argv[k] = feat;
                        k += 1;
                    }
                    if (c_argc > 0) {
                        argv[k] = "--";
                        k += 1;
                        for (0..c_argc) |arg_i| {
                            argv[k] = std.mem.span(job.args_ptr[arg_i]);
                            k += 1;
                        }
                    }
                    std.debug.assert(k == argv.len);
                    worker_argvs[m_idx] = argv;
                    built_argvs += 1;
                }

                const WorkerCtx = struct {
                    io: std.Io,
                    argvs: []const []const []const u8,
                    next_idx: std.atomic.Value(usize),

                    fn run(ctx: *@This()) void {
                        while (true) {
                            const m_idx = ctx.next_idx.fetchAdd(1, .monotonic);
                            if (m_idx >= ctx.argvs.len) return;
                            var child = std.process.spawn(ctx.io, .{
                                .argv = ctx.argvs[m_idx],
                                .stdin = .ignore,
                                .stdout = .ignore,
                                .stderr = .ignore,
                            }) catch continue;
                            _ = child.wait(ctx.io) catch {};
                        }
                    }
                };

                var worker_ctx: WorkerCtx = .{
                    .io = io,
                    .argvs = worker_argvs,
                    .next_idx = .init(0),
                };
                const threads = try allocator.alloc(std.Thread, worker_count);
                defer allocator.free(threads);
                var spawned: usize = 0;
                for (0..worker_count) |_| {
                    threads[spawned] = std.Thread.spawn(.{}, WorkerCtx.run, .{&worker_ctx}) catch break;
                    spawned += 1;
                }
                for (threads[0..spawned]) |t| t.join();
            }
        }
    }

    for (jobs.items) |*job| {
        if (job.obj_buf == null) {
            if (job.cache_path) |cp| {
                job.obj_buf = loadCachedObject(cp);
            }
        }
        if (job.obj_buf == null) {
            var lock: CacheLock = if (job.cache_path) |cp| CacheLock.acquire(allocator, cp) else .{};
            defer lock.release();
            if (job.cache_path) |cp| {
                job.obj_buf = loadCachedObject(cp);
            }
            if (job.obj_buf == null) {
                var err_msg: [*c]u8 = null;
                const obj_buf = c.sx_clang_compile_to_object(
                    job.src_z.?.ptr,
                    job.args_ptr,
                    job.args_len,
                    target_config.getCpu(),
                    target_config.features,
                    &err_msg,
                );

                if (obj_buf == null) {
                    if (err_msg) |e| {
                        defer std.c.free(err_msg);
                        std.debug.print("clang compile error for '{s}': {s}\n", .{ job.src, std.mem.span(e) });
                    }
                    return error.CompileError;
                }

                if (job.cache_path) |cp| _ = saveCachedObject(allocator, obj_buf, io, cp);
                job.obj_buf = obj_buf;
            }
        }
        try obj_bufs.append(allocator, job.obj_buf.?);
        try labels.append(allocator, job.src);
    }

    // Cross-object duplicate strong definitions are diagnosed here, before
    // they surface as an opaque dylib/binary link failure: every `@import c`
    // unit shares one link namespace — there is no per-unit symbol
    // isolation. Scan failures are non-fatal — the linker
    // remains the backstop.
    var sym_owner = std.StringHashMap(usize).init(allocator);
    defer sym_owner.deinit();
    for (obj_bufs.items, 0..) |buf, i| {
        var err_msg: [*c]u8 = null;
        const list = c.sx_clang_object_strong_definitions(buf, &err_msg);
        if (list == null) {
            if (err_msg != null) c.LLVMDisposeMessage(err_msg);
            continue;
        }
        defer c.sx_clang_free_symbol_list(list);
        const prefix = std.mem.span(list.*.global_prefix);
        const n: usize = @intCast(list.*.num_names);
        for (0..n) |j| {
            const nm = std.mem.span(list.*.names[j]);
            const gop = try sym_owner.getOrPut(try allocator.dupe(u8, nm));
            if (gop.found_existing) {
                if (gop.value_ptr.* != i) {
                    const disp = if (std.mem.startsWith(u8, nm, prefix)) nm[prefix.len..] else nm;
                    std.debug.print("error: C symbol '{s}' is defined by multiple '@import c' sources: '{s}' and '{s}' — all units share one link namespace\n", .{ disp, labels.items[gop.value_ptr.*], labels.items[i] });
                    return error.CompileError;
                }
            } else {
                gop.value_ptr.* = i;
            }
        }
    }

    return try obj_bufs.toOwnedSlice(allocator);
}

/// Compile C sources using emcc for Emscripten/WASM targets.
/// Shells out to `emcc -c` for each source file, returns temp object file paths.
// First line of `emcc --version` (the toolchain component of emcc
// cache keys); "" when it cannot be determined — keys then share one
// unversioned bucket, which only risks staleness across emsdk
// upgrades, never wrong content for a fixed toolchain.
fn emccVersionLine(allocator: std.mem.Allocator, io: std.Io) []const u8 {
    const tmp = std.fmt.allocPrint(allocator, "/tmp/sx_emcc_ver_{d}", .{std.c.getpid()}) catch return "";
    const cmd = std.fmt.allocPrint(allocator, "emcc --version 2>/dev/null | head -1 > {s}", .{tmp}) catch return "";
    var child = std.process.spawn(io, .{ .argv = &.{ "sh", "-c", cmd } }) catch return "";
    const result = child.wait(io) catch return "";
    if (result != .exited or result.exited != 0) return "";
    const line = std.Io.Dir.readFileAlloc(.cwd(), io, tmp, allocator, .limited(4096)) catch return "";
    std.Io.Dir.deleteFile(.cwd(), io, tmp) catch {};
    return std.mem.trim(u8, line, " \t\r\n");
}

pub fn compileCWithEmcc(
    allocator: std.mem.Allocator,
    io: std.Io,
    infos: []const CImportInfo,
    target_config: @import("target.zig").TargetConfig,
    tmp_dir: []const u8,
) ![]const []const u8 {
    var paths = std.ArrayList([]const u8).empty;
    var obj_idx: usize = 0;
    var dep_cache = IncludeDepCache.init(allocator, io);
    defer dep_cache.deinit();

    const emcc = target_config.linker orelse "emcc";
    const triple: []const u8 = if (target_config.isWasm64()) "wasm64-emscripten" else "wasm32-emscripten";
    const opt_flag = target_config.opt_level.toClangFlag();
    var emcc_version: ?[]const u8 = null; // resolved lazily, once, only if a unit exists
    var codegen_flags = std.ArrayList([:0]const u8).empty;
    try target_config.cCodegenFlags(&codegen_flags, allocator);

    for (infos) |info| {
        if (info.sources.len == 0) continue;

        var inc_dirs = std.ArrayList([]const u8).empty;
        for (info.includes) |inc| {
            try inc_dirs.append(allocator, dirName(inc));
        }

        // Same cache participation as the native path: declared headers
        // by content; an unreadable one disables caching, never the build.
        // Skip caching when `--linker` overrides emcc (e.g. a test stub).
        var header_bytes = std.ArrayList([]const u8).empty;
        var cache_ok = target_config.linker == null;
        if (cache_ok) {
            for (info.includes) |inc| {
                const hdr = (try dep_cache.load(inc)) orelse {
                    cache_ok = false;
                    break;
                };
                try header_bytes.append(allocator, hdr.bytes);
            }
        }

        for (info.sources) |src| {
            var cache_flags = std.ArrayList([]const u8).empty;
            try cache_flags.append(allocator, opt_flag);
            for (codegen_flags.items) |flag| try cache_flags.append(allocator, flag);
            try cache_flags.appendSlice(allocator, info.flags);
            var cache_path: ?[:0]const u8 = null;
            if (cache_ok) {
                if (std.Io.Dir.readFileAlloc(.cwd(), io, src, allocator, .limited(64 * 1024 * 1024))) |src_bytes| {
                    defer allocator.free(src_bytes);
                    if (emcc_version == null) emcc_version = emccVersionLine(allocator, io);
                    const dep_bytes = collectIncludeDepBytes(allocator, &dep_cache, src, src_bytes, inc_dirs.items) catch &.{};
                    defer if (dep_bytes.len > 0) allocator.free(dep_bytes);
                    const key = cSourceCacheKey(
                        src_bytes,
                        header_bytes.items,
                        dep_bytes,
                        info.defines,
                        cache_flags.items,
                        inc_dirs.items,
                        &.{}, // emcc brings emscripten's own libc headers
                        emcc_version.?,
                        triple,
                        null,
                        std.mem.span(target_config.getCpu()),
                        std.mem.span(target_config.getFeatures()),
                    );
                    cache_path = try std.fmt.allocPrintSentinel(allocator, ".sx-cache/c-{x:0>16}.o", .{key}, 0);
                    if (loadCachedObject(cache_path.?)) |cached| {
                        // The linker only reads it — hand the cache path over
                        // directly, no copy into tmp_dir.
                        c.LLVMDisposeMemoryBuffer(cached);
                        try paths.append(allocator, cache_path.?);
                        continue;
                    }
                } else |_| {}
            }

            const out_path = try std.fmt.allocPrint(allocator, "{s}/sx_emcc_{d}.o", .{ tmp_dir, obj_idx });
            obj_idx += 1;

            var argv = std.ArrayList([]const u8).empty;
            try argv.appendSlice(allocator, &.{ emcc, "-c", opt_flag, src, "-o", out_path });
            try argv.append(allocator, try std.fmt.allocPrint(allocator, "-mcpu={s}", .{target_config.getCpu()}));
            if (target_config.baselineHasFeature("simd128") orelse false) try argv.append(allocator, "-msimd128");
            for (codegen_flags.items) |flag| try argv.append(allocator, flag);
            // wasm64: compile C sources with memory64 support
            if (target_config.isWasm64()) {
                try argv.append(allocator, "-sMEMORY64");
            }
            for (inc_dirs.items) |dir| {
                try argv.append(allocator, try std.fmt.allocPrint(allocator, "-I{s}", .{dir}));
            }
            for (info.defines) |def| {
                try argv.append(allocator, try std.fmt.allocPrint(allocator, "-D{s}", .{def}));
            }
            for (info.flags) |flag| {
                try argv.append(allocator, flag);
            }

            const argv_slice = try argv.toOwnedSlice(allocator);
            var child = std.process.spawn(io, .{ .argv = argv_slice }) catch {
                std.debug.print("error: failed to spawn emcc for '{s}'\n", .{src});
                return error.CompileError;
            };
            const result = child.wait(io) catch return error.CompileError;
            if (result != .exited or result.exited != 0) {
                std.debug.print("error: emcc failed for '{s}'\n", .{src});
                return error.CompileError;
            }

            if (cache_path) |cp| {
                const seq = g_cache_tmp_seq.fetchAdd(1, .monotonic);
                if (std.fmt.allocPrint(allocator, ".sx-cache/.tmp-c-{d}-{d}", .{ std.c.getpid(), seq })) |tmp| {
                    defer allocator.free(tmp);
                    std.Io.Dir.createDirPath(.cwd(), io, ".sx-cache") catch {};
                    if (std.Io.Dir.copyFile(.cwd(), out_path, .cwd(), tmp, io, .{})) |_| {
                        std.Io.Dir.rename(.cwd(), tmp, .cwd(), cp, io) catch {
                            std.Io.Dir.deleteFile(.cwd(), io, tmp) catch {};
                        };
                    } else |_| {}
                } else |_| {}
            }
            try paths.append(allocator, out_path);
        }
    }

    return try paths.toOwnedSlice(allocator);
}

/// For build mode: write .o buffers to temp files, return paths for the linker.
pub fn writeCObjectFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    obj_bufs: []c.LLVMMemoryBufferRef,
    tmp_dir: []const u8,
) ![]const []const u8 {
    var paths = std.ArrayList([]const u8).empty;

    for (obj_bufs, 0..) |buf, i| {
        const path = try std.fmt.allocPrint(allocator, "{s}/sx_c_{d}.o", .{ tmp_dir, i });
        const start = c.LLVMGetBufferStart(buf);
        const size = c.LLVMGetBufferSize(buf);
        const data = @as([*]const u8, @ptrCast(start))[0..size];
        std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = path, .data = data }) catch {
            std.debug.print("failed to write temp object: {s}\n", .{path});
            return error.CompileError;
        };
        try paths.append(allocator, path);
        c.LLVMDisposeMemoryBuffer(buf);
    }

    return try paths.toOwnedSlice(allocator);
}

/// Walk the resolved AST and collect CImportInfo from all c_import_decl nodes.
/// Deduplicates by source pointer identity (shared nodes from import propagation).
pub fn collectCImportSources(allocator: std.mem.Allocator, root: *const Node) ![]CImportInfo {
    if (root.data != .root) return &.{};

    var infos = std.ArrayList(CImportInfo).empty;
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();
    var visited = ast.DeclLists.init(allocator);
    defer visited.deinit();

    // Aliased imports lower to namespace_decl nodes and NEST when a
    // namespaced module declares its own named unit — recurse, or a
    // unit two aliases deep is silently never compiled and its symbols
    // resolve from whatever process image carries the same names (the
    // extractLibraries depth bug in c_import form).
    //
    // Dedup is by CONTENT (sources + includes + defines + flags), not
    // node identity: one module imported through several aliased paths
    // materializes several copies of its c_import_decl, and collecting
    // each copy would compile (and link!) the same unit repeatedly —
    // duplicate-symbol death at AOT link time.
    const walker = struct {
        // Lexically normalized: the SAME file reached through different
        // import chains spells differently ("src/app/../repo/../db/../..
        // /vendor/x.c" vs "src/db/../../vendor/x.c") and must dedup.
        fn appendNormalized(key: *std.ArrayList(u8), alloc: std.mem.Allocator, path: []const u8) !void {
            const norm = std.fs.path.resolve(alloc, &.{path}) catch path;
            try key.appendSlice(alloc, norm);
            try key.append(alloc, 0);
        }

        fn contentKey(alloc: std.mem.Allocator, ci: anytype) ![]const u8 {
            var key = std.ArrayList(u8).empty;
            for (ci.sources) |s| {
                try appendNormalized(&key, alloc, s);
            }
            try key.append(alloc, 1);
            for (ci.includes) |s| {
                try appendNormalized(&key, alloc, s);
            }
            try key.append(alloc, 1);
            for (ci.defines) |s| {
                try key.appendSlice(alloc, s);
                try key.append(alloc, 0);
            }
            try key.append(alloc, 1);
            for (ci.flags) |s| {
                try key.appendSlice(alloc, s);
                try key.append(alloc, 0);
            }
            return try key.toOwnedSlice(alloc);
        }

        fn walkList(
            infos_: *std.ArrayList(CImportInfo),
            seen_: *std.StringHashMap(void),
            visited_: *ast.DeclLists,
            alloc: std.mem.Allocator,
            decls: []const *Node,
        ) std.mem.Allocator.Error!void {
            if (!visited_.enter(decls)) return;
            for (decls) |d| {
                try walkNode(infos_, seen_, visited_, alloc, d);
            }
        }

        fn walkNode(
            infos_: *std.ArrayList(CImportInfo),
            seen_: *std.StringHashMap(void),
            visited_: *ast.DeclLists,
            alloc: std.mem.Allocator,
            d: *const Node,
        ) std.mem.Allocator.Error!void {
            switch (d.data) {
                .c_import_decl => |ci| {
                    if (ci.sources.len > 0) {
                        const key = try contentKey(alloc, ci);
                        if (!seen_.contains(key)) {
                            try seen_.put(key, {});
                            try infos_.append(alloc, .{
                                .sources = ci.sources,
                                .includes = ci.includes,
                                .defines = ci.defines,
                                .flags = ci.flags,
                            });
                        }
                    }
                },
                .namespace_decl => |ns| try walkList(infos_, seen_, visited_, alloc, ns.decls),
                .scope_decl => |scope| try walkList(infos_, seen_, visited_, alloc, scope.decls),
                .spread_decl => |spread| try walkNode(infos_, seen_, visited_, alloc, spread.source),
                else => {},
            }
        }
    };
    try walker.walkList(&infos, &seen, &visited, allocator, root.data.root.decls);

    return try infos.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// C type → sx type mapping
// ---------------------------------------------------------------------------

fn mapCTypeToSxNode(
    allocator: std.mem.Allocator,
    c_type: []const u8,
) !*Node {
    const trimmed = std.mem.trim(u8, c_type, " ");

    // Pointer types (trailing *)
    if (std.mem.endsWith(u8, trimmed, "*")) {
        const base = std.mem.trim(u8, trimmed[0 .. trimmed.len - 1], " ");

        // const char * → [*:0]u8 (C's string pointer)
        if (std.mem.eql(u8, base, "const char") or std.mem.eql(u8, base, "char const")) {
            return makeManyPointerTypeNode(allocator, "u8", 0);
        }
        // char * → [*]u8 (a writable byte buffer carries no terminator promise)
        if (std.mem.eql(u8, base, "char")) {
            return makeManyPointerTypeNode(allocator, "u8", null);
        }
        // unsigned char * / const unsigned char * → [*]u8
        if (std.mem.eql(u8, base, "unsigned char") or
            std.mem.eql(u8, base, "const unsigned char") or
            std.mem.eql(u8, base, "unsigned char const"))
        {
            return makeManyPointerTypeNode(allocator, "u8", null);
        }
        // void * / const void * → *void
        if (std.mem.eql(u8, base, "void") or std.mem.eql(u8, base, "const void")) {
            return makePointerTypeNode(allocator, "void");
        }
        // int * → *i32
        if (std.mem.eql(u8, base, "int") or std.mem.eql(u8, base, "const int")) {
            return makePointerTypeNode(allocator, "i32");
        }
        // unsigned int * / unsigned * → *u32
        if (std.mem.eql(u8, base, "unsigned int") or std.mem.eql(u8, base, "unsigned") or std.mem.eql(u8, base, "const unsigned int")) {
            return makePointerTypeNode(allocator, "u32");
        }
        // float * → *f32
        if (std.mem.eql(u8, base, "float") or std.mem.eql(u8, base, "const float")) {
            return makePointerTypeNode(allocator, "f32");
        }
        // double * → *f64
        if (std.mem.eql(u8, base, "double") or std.mem.eql(u8, base, "const double")) {
            return makePointerTypeNode(allocator, "f64");
        }
        // short * → *i16
        if (std.mem.eql(u8, base, "short") or std.mem.eql(u8, base, "const short")) {
            return makePointerTypeNode(allocator, "i16");
        }
        // Pointer to pointer → *void
        if (std.mem.endsWith(u8, base, "*")) {
            return makePointerTypeNode(allocator, "void");
        }
        // Remove const qualifier and retry
        if (std.mem.startsWith(u8, base, "const ")) {
            const without_const = try std.fmt.allocPrint(allocator, "{s} *", .{base[6..]});
            return mapCTypeToSxNode(allocator, without_const);
        }
        // Default: struct/opaque pointer → *void
        return makePointerTypeNode(allocator, "void");
    }

    // Direct types
    if (std.mem.eql(u8, trimmed, "int") or std.mem.eql(u8, trimmed, "signed int")) return makeTypeExprNode(allocator, "i32");
    if (std.mem.eql(u8, trimmed, "unsigned int") or std.mem.eql(u8, trimmed, "unsigned")) return makeTypeExprNode(allocator, "u32");
    if (std.mem.eql(u8, trimmed, "long") or std.mem.eql(u8, trimmed, "long int") or std.mem.eql(u8, trimmed, "signed long")) return makeTypeExprNode(allocator, "i64");
    if (std.mem.eql(u8, trimmed, "unsigned long") or std.mem.eql(u8, trimmed, "unsigned long int")) return makeTypeExprNode(allocator, "u64");
    if (std.mem.eql(u8, trimmed, "long long") or std.mem.eql(u8, trimmed, "long long int")) return makeTypeExprNode(allocator, "i64");
    if (std.mem.eql(u8, trimmed, "unsigned long long") or std.mem.eql(u8, trimmed, "unsigned long long int")) return makeTypeExprNode(allocator, "u64");
    if (std.mem.eql(u8, trimmed, "short") or std.mem.eql(u8, trimmed, "short int") or std.mem.eql(u8, trimmed, "signed short")) return makeTypeExprNode(allocator, "i16");
    if (std.mem.eql(u8, trimmed, "unsigned short") or std.mem.eql(u8, trimmed, "unsigned short int")) return makeTypeExprNode(allocator, "u16");
    if (std.mem.eql(u8, trimmed, "char") or std.mem.eql(u8, trimmed, "signed char")) return makeTypeExprNode(allocator, "u8");
    if (std.mem.eql(u8, trimmed, "unsigned char")) return makeTypeExprNode(allocator, "u8");
    if (std.mem.eql(u8, trimmed, "float")) return makeTypeExprNode(allocator, "f32");
    if (std.mem.eql(u8, trimmed, "double")) return makeTypeExprNode(allocator, "f64");
    if (std.mem.eql(u8, trimmed, "size_t")) return makeTypeExprNode(allocator, "u64");
    if (std.mem.eql(u8, trimmed, "_Bool") or std.mem.eql(u8, trimmed, "bool")) return makeTypeExprNode(allocator, "u8");

    // Default: unknown type → i64 (treat as opaque integer-sized value)
    return makeTypeExprNode(allocator, "i64");
}

// ---------------------------------------------------------------------------
// AST node construction helpers
// ---------------------------------------------------------------------------

fn makeTypeExprNode(allocator: std.mem.Allocator, name: []const u8) !*Node {
    const node = try allocator.create(Node);
    node.* = .{
        .span = .{ .start = 0, .end = 0 },
        .data = .{ .type_expr = .{ .name = name } },
    };
    return node;
}

fn makePointerTypeNode(allocator: std.mem.Allocator, pointee: []const u8) !*Node {
    const inner = try makeTypeExprNode(allocator, pointee);
    const node = try allocator.create(Node);
    node.* = .{
        .span = .{ .start = 0, .end = 0 },
        .data = .{ .pointer_type_expr = .{ .pointee_type = inner } },
    };
    return node;
}

fn makeManyPointerTypeNode(allocator: std.mem.Allocator, element: []const u8, sentinel: ?i64) !*Node {
    const inner = try makeTypeExprNode(allocator, element);
    const node = try allocator.create(Node);
    node.* = .{
        .span = .{ .start = 0, .end = 0 },
        .data = .{ .many_pointer_type_expr = .{ .element_type = inner, .sentinel = sentinel } },
    };
    return node;
}

fn makeSliceTypeNode(allocator: std.mem.Allocator, element: []const u8) !*Node {
    const inner = try makeTypeExprNode(allocator, element);
    const node = try allocator.create(Node);
    node.* = .{
        .span = .{ .start = 0, .end = 0 },
        .data = .{ .slice_type_expr = .{ .element_type = inner } },
    };
    return node;
}

// ---------------------------------------------------------------------------
// Utility
// ---------------------------------------------------------------------------

fn allocPrintZ(allocator: std.mem.Allocator, comptime fmt: []const u8, args: anytype) ![:0]u8 {
    return allocator.dupeZ(u8, try std.fmt.allocPrint(allocator, fmt, args));
}

fn dirName(path: []const u8) []const u8 {
    var last_sep: usize = 0;
    var found = false;
    for (path, 0..) |ch, i| {
        if (ch == '/') {
            last_sep = i;
            found = true;
        }
    }
    return if (found) path[0..last_sep] else ".";
}
