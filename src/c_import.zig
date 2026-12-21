const std = @import("std");
const ast = @import("ast.zig");
const llvm = @import("llvm_api.zig");
const Node = ast.Node;
const c = llvm.c;
const builtin = @import("builtin");
const cvariadic_cursor = @import("ir/types.zig").cvariadic_cursor;
const cache_dir = @import("cache_dir.zig");
const scratch_dir = @import("scratch_dir.zig");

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
/// TRANSITIVE includes BY CONTENT (`dep_bytes` — editing any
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

/// The name of an `#include` and its delimiters.
pub const Include = struct {
    name: []const u8,
    kind: Kind,

    pub const Kind = enum {
        /// `#include "name"`
        quoted,
        /// `#include <name>`
        angle,
    };
};

/// The `#include "x"` and `#include <x>` targets in `source`, appended to
/// `out` in order of appearance. Over-collection (an include inside an
/// inactive `#if` branch) is harmless: an extra existing file gets hashed, a
/// missing one is skipped at resolution.
pub fn scanIncludes(allocator: std.mem.Allocator, source: []const u8, out: *std.ArrayList(Include)) !void {
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, source, pos, '#')) |hash| {
        pos = hash + 1;
        if (!onlyBlanksBefore(source, hash)) continue;
        const line_end = std.mem.indexOfScalarPos(u8, source, hash, '\n') orelse source.len;
        var s = std.mem.trimStart(u8, source[hash + 1 .. line_end], " \t");
        if (!std.mem.startsWith(u8, s, "include")) continue;
        s = std.mem.trimStart(u8, s["include".len..], " \t");
        if (s.len < 2) continue;
        const kind: Include.Kind, const close: u8 = switch (s[0]) {
            '"' => .{ .quoted, '"' },
            '<' => .{ .angle, '>' },
            else => continue,
        };
        const rest = s[1..];
        const end = std.mem.indexOfScalar(u8, rest, close) orelse continue;
        if (end == 0) continue;
        try out.append(allocator, .{ .name = rest[0..end], .kind = kind });
    }
}

/// Whether only spaces and tabs stand between the start of its line and
/// `source[idx]`.
fn onlyBlanksBefore(source: []const u8, idx: usize) bool {
    var i = idx;
    while (i > 0) : (i -= 1) switch (source[i - 1]) {
        '\n' => return true,
        ' ', '\t' => {},
        else => return false,
    };
    return true;
}

pub const CachedHeader = struct {
    bytes: []const u8,
    includes: []const Include,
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
                self.allocator.free(hdr.includes);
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

        const includes = blk: {
            var incs = std.ArrayList(Include).empty;
            errdefer incs.deinit(self.allocator);
            try scanIncludes(self.allocator, bytes, &incs);
            break :blk try incs.toOwnedSlice(self.allocator);
        };
        errdefer self.allocator.free(includes);

        const canonical_owned: ?[:0]u8 = std.Io.Dir.realPathFileAlloc(.cwd(), self.io, raw_path, self.allocator) catch null;
        errdefer if (canonical_owned) |p| self.allocator.free(p);

        const entry: CachedHeader = .{
            .bytes = bytes,
            .includes = includes,
            .canonical_path = if (canonical_owned) |p| p else key,
            .canonical_owned = canonical_owned,
        };
        try self.files.put(key, entry);
        return entry;
    }
};

/// A walk of the includes that its roots reach. A quoted include resolves
/// against the directory of its includer, then against the include dirs. An
/// angle include resolves against the include dirs only. The walk skips an
/// include that resolves to no file, such as a system header or a
/// conditionally-absent include. The walk reaches each file once, a root
/// included.
const IncludeWalk = struct {
    allocator: std.mem.Allocator,
    cache: *IncludeDepCache,
    include_dirs: []const []const u8,
    /// Borrows the paths that `addRoot` gets, the canonical paths of `cache`
    /// and `owned_paths`.
    visited: std.StringHashMap(void),
    owned_paths: std.ArrayList([]u8) = .empty,
    queue: std.ArrayList(Pending) = .empty,
    item_idx: usize = 0,
    include_idx: usize = 0,

    const Pending = struct {
        path: []const u8,
        includes: []const Include,
    };

    fn init(allocator: std.mem.Allocator, cache: *IncludeDepCache, include_dirs: []const []const u8) IncludeWalk {
        return .{
            .allocator = allocator,
            .cache = cache,
            .include_dirs = include_dirs,
            .visited = std.StringHashMap(void).init(allocator),
        };
    }

    fn deinit(walk: *IncludeWalk) void {
        walk.visited.deinit();
        walk.queue.deinit(walk.allocator);
        for (walk.owned_paths.items) |p| walk.allocator.free(p);
        walk.owned_paths.deinit(walk.allocator);
    }

    /// Adds the file at `path`, whose canonical path is `canonical_path`
    /// when it resolves, and walks its `includes`.
    fn addRoot(walk: *IncludeWalk, path: []const u8, canonical_path: ?[]const u8, includes: []const Include) !void {
        if (walk.visited.contains(path)) return;
        if (canonical_path) |canonical| {
            if (walk.visited.contains(canonical)) return;
            try walk.visited.put(canonical, {});
        }
        try walk.visited.put(path, {});
        try walk.queue.append(walk.allocator, .{ .path = path, .includes = includes });
    }

    /// The next file that an include reaches, or null at the end of the walk.
    fn next(walk: *IncludeWalk) !?CachedHeader {
        while (walk.item_idx < walk.queue.items.len) {
            const item = walk.queue.items[walk.item_idx];
            if (walk.include_idx == item.includes.len) {
                walk.item_idx += 1;
                walk.include_idx = 0;
                continue;
            }
            const inc = item.includes[walk.include_idx];
            walk.include_idx += 1;
            if (try walk.resolve(item.path, inc)) |hdr| return hdr;
        }
        return null;
    }

    fn resolve(walk: *IncludeWalk, includer: []const u8, inc: Include) !?CachedHeader {
        if (std.fs.path.isAbsolute(inc.name)) {
            if (walk.visited.contains(inc.name)) return null;
            const hdr = (try walk.cache.load(inc.name)) orelse return null;
            if (walk.visited.contains(hdr.canonical_path)) return null;
            try walk.reach(inc.name, hdr);
            return hdr;
        }
        var dir_idx: usize = switch (inc.kind) {
            .quoted => 0,
            .angle => 1,
        };
        while (dir_idx <= walk.include_dirs.len) : (dir_idx += 1) {
            const dir = if (dir_idx == 0) dirName(includer) else walk.include_dirs[dir_idx - 1];
            const cand = try std.fs.path.join(walk.allocator, &.{ dir, inc.name });
            var kept = false;
            defer if (!kept) walk.allocator.free(cand);
            if (walk.visited.contains(cand)) return null;
            const hdr = (try walk.cache.load(cand)) orelse continue;
            if (walk.visited.contains(hdr.canonical_path)) return null;
            try walk.owned_paths.append(walk.allocator, cand);
            kept = true;
            try walk.reach(cand, hdr);
            return hdr;
        }
        return null;
    }

    fn reach(walk: *IncludeWalk, path: []const u8, hdr: CachedHeader) !void {
        try walk.visited.put(path, {});
        try walk.visited.put(hdr.canonical_path, {});
        try walk.queue.append(walk.allocator, .{ .path = path, .includes = hdr.includes });
    }
};

/// The CONTENTS of every file in the transitive closure of includes
/// reachable from `root_path`/`root_bytes` (see `IncludeWalk`), for
/// cache-key participation — editing any header the compile actually reads
/// must change the key.
pub fn collectIncludeDepBytes(
    allocator: std.mem.Allocator,
    cache: *IncludeDepCache,
    root_path: []const u8,
    root_bytes: []const u8,
    include_dirs: []const []const u8,
) ![]const []const u8 {
    var root_incs = std.ArrayList(Include).empty;
    defer root_incs.deinit(allocator);
    try scanIncludes(allocator, root_bytes, &root_incs);

    const real_root_owned: ?[:0]u8 = std.Io.Dir.realPathFileAlloc(.cwd(), cache.io, root_path, allocator) catch null;
    defer if (real_root_owned) |p| allocator.free(p);

    // The walk borrows `real_root_owned` and `root_incs`, so it deinits first.
    var walk = IncludeWalk.init(allocator, cache, include_dirs);
    defer walk.deinit();
    try walk.addRoot(root_path, real_root_owned, root_incs.items);

    var dep_bytes = std.ArrayList([]const u8).empty;
    errdefer dep_bytes.deinit(allocator);
    while (try walk.next()) |hdr| try dep_bytes.append(allocator, hdr.bytes);
    return try dep_bytes.toOwnedSlice(allocator);
}

pub const KeyedCFiles = enum {
    /// The declared headers: they give the declarations that the sx compile reads.
    headers,
    /// The declared headers and the `@source` files: a linked binary holds the
    /// objects of the sources.
    headers_and_sources,
};

/// A key of the C files of `infos`, for the cache key of a compile that reads
/// them. Each unit's defines and flags participate in order. Each keyed file
/// participates by path and content, and each file that the unit's keyed files
/// reach through includes by content (`IncludeWalk`, with the include
/// dirs that the compile gives). A file that cannot be read participates as
/// absent.
pub fn cFilesKey(allocator: std.mem.Allocator, io: std.Io, infos: []const CImportInfo, files: KeyedCFiles) !u64 {
    const Wyhash = std.hash.Wyhash;
    var dep_cache = IncludeDepCache.init(allocator, io);
    defer dep_cache.deinit();
    var key = Wyhash.hash(0, "sx-c-files-v1");
    for (infos) |info| {
        key = Wyhash.hash(key, "\x01unit");
        for (info.defines) |d| {
            key = Wyhash.hash(key, "\x01define");
            key = Wyhash.hash(key, d);
        }
        for (info.flags) |f| {
            key = Wyhash.hash(key, "\x01flag");
            key = Wyhash.hash(key, f);
        }
        const inc_dirs = try allocator.alloc([]const u8, info.includes.len);
        defer allocator.free(inc_dirs);
        for (info.includes, inc_dirs) |inc, *dir| dir.* = dirName(inc);
        var walk = IncludeWalk.init(allocator, &dep_cache, inc_dirs);
        defer walk.deinit();
        const keyed: []const []const []const u8 = switch (files) {
            .headers => &.{info.includes},
            .headers_and_sources => &.{ info.includes, info.sources },
        };
        for (keyed) |paths| for (paths) |path| {
            key = Wyhash.hash(key, "\x01file");
            key = Wyhash.hash(key, path);
            const file = (try dep_cache.load(path)) orelse {
                key = Wyhash.hash(key, "\x01absent");
                continue;
            };
            key = Wyhash.hash(key, "\x01bytes");
            key = Wyhash.hash(key, file.bytes);
            try walk.addRoot(path, file.canonical_path, file.includes);
        };
        while (try walk.next()) |dep| {
            key = Wyhash.hash(key, "\x01dep");
            key = Wyhash.hash(key, dep.bytes);
        }
    }
    return key;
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

/// The object of the cache entry at `path`, which a hit marks used. Null
/// when the entry is missing, unreadable or no object.
fn loadCachedObject(io: std.Io, path: [:0]const u8) ?c.LLVMMemoryBufferRef {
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
    cache_dir.markUsed(io, path);
    return buf;
}

var g_cache_tmp_seq: std.atomic.Value(u64) = .init(0);
var g_worker_exe: ?[]const u8 = null;

/// Registers the `sx` executable that runs the `__compile-c-objects` workers.
/// With none registered (such as in unit test binaries), the build process
/// compiles every C unit.
pub fn setWorkerExe(path: ?[]const u8) void {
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
    std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = tmp, .data = data }) catch {
        std.Io.Dir.deleteFile(.cwd(), io, tmp) catch {};
        return false;
    };
    std.Io.Dir.rename(.cwd(), tmp, .cwd(), cache_path, io) catch {
        std.Io.Dir.deleteFile(.cwd(), io, tmp) catch {};
        return false;
    };
    return true;
}

/// Exclusive per-key advisory lock on `<cache_path>.lock` so concurrent `sx`
/// processes compiling the same cold C unit compile it once and reuse the
/// cached object. Best-effort: after an OS error it holds no lock.
pub const CacheLock = struct {
    file: ?std.Io.File = null,

    /// Waits for the lock, then sets the last use of the lock file to now.
    pub fn acquire(allocator: std.mem.Allocator, io: std.Io, cache_path: []const u8) CacheLock {
        if (comptime builtin.os.tag == .windows) return .{};
        const lock_path = std.fmt.allocPrint(allocator, "{s}.lock", .{cache_path}) catch return .{};
        defer allocator.free(lock_path);
        while (true) {
            const file = std.Io.Dir.createFile(.cwd(), io, lock_path, .{ .truncate = false }) catch return .{};
            const named = lockNamed(io, file, lock_path) catch {
                file.close(io);
                return .{};
            };
            if (named) {
                file.setTimestampsNow(io) catch {};
                return .{ .file = file };
            }
            file.close(io);
        }
    }

    /// Locks `file`, then tells whether `path` still names it. The collector
    /// removes a lock file only while it holds the lock (`cache_dir`): a lock
    /// that waited on the removed file locks a file that no build opens again.
    fn lockNamed(io: std.Io, file: std.Io.File, path: []const u8) !bool {
        try file.lock(io, .exclusive);
        const held = try file.stat(io);
        const named = std.Io.Dir.statFile(.cwd(), io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => |e| return e,
        };
        return held.inode == named.inode;
    }

    pub fn release(self: *CacheLock, io: std.Io) void {
        if (self.file) |file| {
            file.unlock(io);
            file.close(io);
            self.file = null;
        }
    }
};

/// One job of a `sx __compile-c-objects` worker, from the fields
/// `<cache_path> <src> [--cpu <cpu>] [--features <features>] [-- <clang_args...>]`.
const WorkerJob = struct {
    cache_path: []const u8,
    src: []const u8,
    cpu: ?[]const u8 = null,
    features: ?[]const u8 = null,
    clang_args: []const []const u8 = &.{},

    fn parse(fields: []const []const u8) !WorkerJob {
        if (fields.len < 2) return error.InvalidArguments;
        var job: WorkerJob = .{ .cache_path = fields[0], .src = fields[1] };
        var i: usize = 2;
        while (i < fields.len) : (i += 1) {
            if (std.mem.eql(u8, fields[i], "--")) {
                job.clang_args = fields[i + 1 ..];
                break;
            } else if (std.mem.eql(u8, fields[i], "--cpu")) {
                i += 1;
                if (i >= fields.len) return error.InvalidArguments;
                job.cpu = fields[i];
            } else if (std.mem.eql(u8, fields[i], "--features")) {
                i += 1;
                if (i >= fields.len) return error.InvalidArguments;
                job.features = fields[i];
            } else {
                return error.InvalidArguments;
            }
        }
        return job;
    }
};

/// Appends the record of one worker job to `out`: the field count, then each
/// field, each ended by a NUL byte.
pub fn appendWorkerJob(allocator: std.mem.Allocator, out: *std.ArrayList(u8), fields: []const []const u8) !void {
    try out.print(allocator, "{d}\x00", .{fields.len});
    for (fields) |field| {
        try out.appendSlice(allocator, field);
        try out.append(allocator, 0);
    }
}

/// The `sx __compile-c-objects` worker. For each job record of `jobs` (see
/// `appendWorkerJob`), it compiles the source into the cache unless the cache
/// holds it, then writes `1` to `acks`, or `0` when the compile failed. It
/// returns at the end of `jobs`.
pub fn runCompileWorker(allocator: std.mem.Allocator, io: std.Io, jobs: *std.Io.Reader, acks: *std.Io.Writer) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    while (true) {
        const count_field = jobs.takeSentinel(0) catch |err| switch (err) {
            error.EndOfStream => if (jobs.bufferedLen() == 0) return else return error.InvalidArguments,
            else => |e| return e,
        };
        const count = std.fmt.parseInt(usize, count_field, 10) catch return error.InvalidArguments;
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const fields = try arena.alloc([]const u8, count);
        for (fields) |*field| field.* = try arena.dupe(u8, try jobs.takeSentinel(0));
        const job = try WorkerJob.parse(fields);
        const compiled = if (compileWorkerJob(arena, io, job)) |_| true else |_| false;
        try acks.writeByte(if (compiled) '1' else '0');
        try acks.flush();
    }
}

fn compileWorkerJob(allocator: std.mem.Allocator, io: std.Io, job: WorkerJob) !void {
    if (std.fs.path.dirname(job.cache_path)) |dir| {
        std.Io.Dir.createDirPath(.cwd(), io, dir) catch {};
    }
    const cache_path = try allocator.dupeZ(u8, job.cache_path);
    var lock = CacheLock.acquire(allocator, io, cache_path);
    defer lock.release(io);
    if (loadCachedObject(io, cache_path)) |existing| {
        c.LLVMDisposeMemoryBuffer(existing);
        return;
    }

    const src_z = try allocator.dupeZ(u8, job.src);
    const cpu_z: ?[:0]u8 = if (job.cpu) |cpu| try allocator.dupeZ(u8, cpu) else null;
    const features_z: ?[:0]u8 = if (job.features) |feat| try allocator.dupeZ(u8, feat) else null;
    const c_args = try allocator.alloc([*c]const u8, job.clang_args.len);
    for (job.clang_args, c_args) |arg, *c_arg| c_arg.* = (try allocator.dupeZ(u8, arg)).ptr;

    var err_msg: [*c]u8 = null;
    const obj_buf = c.sx_clang_compile_to_object(
        src_z.ptr,
        if (c_args.len > 0) @ptrCast(c_args.ptr) else null,
        @intCast(c_args.len),
        if (cpu_z) |p| p.ptr else null,
        if (features_z) |p| p.ptr else null,
        &err_msg,
    );
    if (obj_buf == null) {
        if (err_msg) |e| {
            defer std.c.free(err_msg);
            std.debug.print("clang compile error for '{s}': {s}\n", .{ job.src, std.mem.span(e) });
        }
        return error.CompileError;
    }
    defer c.LLVMDisposeMemoryBuffer(obj_buf);

    if (!saveCachedObject(allocator, obj_buf, io, cache_path)) return error.CacheWriteFailed;
}

/// The most processes that compile `jobs` jobs at one time: at most 16, and
/// at most the CPU count minus 2.
fn workerLimit(jobs: usize) usize {
    const cpus = std.Thread.getCpuCount() catch 1;
    return @min(jobs, 16, @max(1, cpus -| 2));
}

/// Runs `Pool.run(pool)` on `count` threads and waits for them. `Pool.run`
/// must not allocate: `sx.heap.allocator` serves one thread.
fn runOnThreads(allocator: std.mem.Allocator, comptime Pool: type, pool: *Pool, count: usize) !void {
    const threads = try allocator.alloc(std.Thread, count);
    defer allocator.free(threads);
    var spawned: usize = 0;
    for (threads) |*t| {
        t.* = std.Thread.spawn(.{}, Pool.run, .{pool}) catch break;
        spawned += 1;
    }
    if (spawned == 0) Pool.run(pool);
    for (threads[0..spawned]) |t| t.join();
}

/// `sx __compile-c-objects` workers: each thread starts one worker and gives
/// it the next job record each time the worker acknowledges one.
const CompileWorkers = struct {
    io: std.Io,
    argv: []const []const u8,
    records: []const []const u8,
    next: std.atomic.Value(usize) = .init(0),

    fn run(self: *CompileWorkers) void {
        var child = std.process.spawn(self.io, .{
            .argv = self.argv,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        }) catch return;
        self.feed(child.stdin.?, child.stdout.?);
        child.stdin.?.close(self.io);
        child.stdin = null;
        _ = child.wait(self.io) catch {};
    }

    /// Returns when no job is left or the worker stops answering. The build
    /// process compiles each job that no worker put in the cache.
    fn feed(self: *CompileWorkers, jobs: std.Io.File, acks: std.Io.File) void {
        while (true) {
            const idx = self.next.fetchAdd(1, .monotonic);
            if (idx >= self.records.len) return;
            jobs.writeStreamingAll(self.io, self.records[idx]) catch return;
            var ack: [1]u8 = undefined;
            while ((acks.readStreaming(self.io, &.{&ack}) catch return) == 0) {}
        }
    }
};

/// Runs each argv as one process, at most `workerLimit` at one time.
const ProcessPool = struct {
    io: std.Io,
    argvs: []const []const []const u8,
    results: []Result,
    next: std.atomic.Value(usize) = .init(0),

    const Result = enum { not_started, failed, succeeded };

    fn run(self: *ProcessPool) void {
        while (true) {
            const idx = self.next.fetchAdd(1, .monotonic);
            if (idx >= self.argvs.len) return;
            var child = std.process.spawn(self.io, .{ .argv = self.argvs[idx] }) catch continue;
            const term = child.wait(self.io) catch {
                self.results[idx] = .failed;
                continue;
            };
            self.results[idx] = if (term == .exited and term.exited == 0) .succeeded else .failed;
        }
    }
};

/// An object of an `@import c` source for a linker.
pub const CObject = union(enum) {
    /// An object in the cache, which the linker reads at this path.
    cached: [:0]const u8,
    /// An object in memory only.
    memory: c.LLVMMemoryBufferRef,
};

const CompiledObject = struct {
    src: []const u8,
    buf: c.LLVMMemoryBufferRef,
    /// The cache entry that holds the bytes of `buf`.
    cached: ?[:0]const u8,
};

/// Compiles the C sources of `infos` for the JIT, each to an object in memory.
pub fn compileCToObjects(
    allocator: std.mem.Allocator,
    io: std.Io,
    infos: []const CImportInfo,
    target_config: @import("target.zig").TargetConfig,
) ![]c.LLVMMemoryBufferRef {
    const compiled = try compileCObjects(allocator, io, infos, target_config, .host_jit);
    defer allocator.free(compiled);
    errdefer for (compiled) |obj| c.LLVMDisposeMemoryBuffer(obj.buf);
    const bufs = try allocator.alloc(c.LLVMMemoryBufferRef, compiled.len);
    for (compiled, bufs) |obj, *buf| buf.* = obj.buf;
    return bufs;
}

/// Compiles the C sources of `infos` for a linker. A linker reads each cached
/// object at its cache path, with no copy.
pub fn compileCForLink(
    allocator: std.mem.Allocator,
    io: std.Io,
    infos: []const CImportInfo,
    target_config: @import("target.zig").TargetConfig,
) ![]CObject {
    const compiled = try compileCObjects(allocator, io, infos, target_config, .linked_build);
    defer allocator.free(compiled);
    errdefer for (compiled) |obj| c.LLVMDisposeMemoryBuffer(obj.buf);
    const objects = try allocator.alloc(CObject, compiled.len);
    for (compiled, objects) |obj, *object| {
        if (obj.cached) |path| {
            c.LLVMDisposeMemoryBuffer(obj.buf);
            object.* = .{ .cached = path };
        } else {
            object.* = .{ .memory = obj.buf };
        }
    }
    return objects;
}

/// Compiles C sources to native objects through the persistent
/// content-addressed cache (`.sx-cache/c/<hh>/<key>.o`, see `cache_dir`).
/// A `@source` unit recompiles only when its cache key changes. See
/// `cSourceCacheKey` for what participates. When two or more units miss,
/// at most `workerLimit` `sx __compile-c-objects` workers compile them, each
/// many units. Any cache-machinery failure (unreadable input for hashing,
/// corrupt entry, a worker that stops) falls back to a compile in this
/// process. The cache can never fail a build.
fn compileCObjects(
    allocator: std.mem.Allocator,
    io: std.Io,
    infos: []const CImportInfo,
    target_config: @import("target.zig").TargetConfig,
    purpose: CCompilePurpose,
) ![]CompiledObject {
    const CompileJob = struct {
        src: []const u8,
        /// Null for a unit that the cache holds.
        src_z: ?[:0]const u8,
        args_ptr: [*c][*c]const u8,
        args_len: c_int,
        cache_path: ?[:0]const u8,
        obj_buf: ?c.LLVMMemoryBufferRef = null,
    };

    var jobs = std.ArrayList(CompileJob).empty;
    defer jobs.deinit(allocator);
    errdefer for (jobs.items) |job| if (job.obj_buf) |buf| c.LLVMDisposeMemoryBuffer(buf);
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
        // Cross-compile target: forward -target when set. A zig libc header
        // set names its link target instead — it owns the libc below, and
        // `target_config.triple` is null for a native build.
        if (selection.clang_triple) |triple| {
            try args_list.append(allocator, "-target");
            try args_list.append(allocator, (try allocator.dupeZ(u8, triple)).ptr);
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
        } else if (target_config.sysroot) |sr| {
            // The GNU toolchain of clang takes the system headers from
            // `--sysroot` alone; `-isysroot` is the SDK of an Apple target.
            try args_list.append(allocator, if (target_config.isMacOS() or target_config.isIOS()) "-isysroot" else "--sysroot");
            try args_list.append(allocator, (try allocator.dupeZ(u8, sr)).ptr);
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
                    cache_path = try cache_dir.cEntryPath(allocator, key, "o");
                    cached_obj = loadCachedObject(io, cache_path.?);
                } else |_| {}
            }

            const job_idx = jobs.items.len;
            try jobs.append(allocator, .{
                .src = src,
                .src_z = if (cached_obj == null) try allocator.dupeZ(u8, src) else null,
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

    if (g_worker_exe) |worker_exe| {
        const worker_count = workerLimit(cacheable_misses.items.len);
        if (cacheable_misses.items.len >= 2 and worker_count >= 2) {
            const cpu_str = std.mem.span(target_config.getCpu());
            // Built on this thread: the worker threads do not allocate.
            const records = try allocator.alloc([]const u8, cacheable_misses.items.len);
            var built: usize = 0;
            defer {
                for (records[0..built]) |record| allocator.free(record);
                allocator.free(records);
            }
            var fields = std.ArrayList([]const u8).empty;
            defer fields.deinit(allocator);
            for (cacheable_misses.items, records) |job_idx, *record| {
                const job = jobs.items[job_idx];
                fields.clearRetainingCapacity();
                try fields.appendSlice(allocator, &.{ job.cache_path.?, job.src, "--cpu", cpu_str });
                if (target_config.features) |f| try fields.appendSlice(allocator, &.{ "--features", std.mem.span(f) });
                const c_argc: usize = @intCast(job.args_len);
                if (c_argc > 0) {
                    try fields.append(allocator, "--");
                    for (job.args_ptr[0..c_argc]) |arg| try fields.append(allocator, std.mem.span(arg));
                }
                var bytes = std.ArrayList(u8).empty;
                defer bytes.deinit(allocator);
                try appendWorkerJob(allocator, &bytes, fields.items);
                record.* = try bytes.toOwnedSlice(allocator);
                built += 1;
            }
            var workers: CompileWorkers = .{
                .io = io,
                .argv = &.{ worker_exe, "__compile-c-objects" },
                .records = records,
            };
            try runOnThreads(allocator, CompileWorkers, &workers, worker_count);
        }
    }

    var compiled = std.ArrayList(CompiledObject).empty;
    errdefer compiled.deinit(allocator);
    for (jobs.items) |*job| {
        var in_cache = job.obj_buf != null;
        if (job.obj_buf == null) {
            if (job.cache_path) |cp| {
                job.obj_buf = loadCachedObject(io, cp);
                in_cache = job.obj_buf != null;
            }
        }
        if (job.obj_buf == null) {
            if (job.cache_path) |cp| {
                if (std.fs.path.dirname(cp)) |dir| std.Io.Dir.createDirPath(.cwd(), io, dir) catch {};
            }
            var lock: CacheLock = if (job.cache_path) |cp| CacheLock.acquire(allocator, io, cp) else .{};
            defer lock.release(io);
            if (job.cache_path) |cp| {
                job.obj_buf = loadCachedObject(io, cp);
                in_cache = job.obj_buf != null;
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

                if (job.cache_path) |cp| in_cache = saveCachedObject(allocator, obj_buf, io, cp);
                job.obj_buf = obj_buf;
            }
        }
        try compiled.append(allocator, .{
            .src = job.src,
            .buf = job.obj_buf.?,
            .cached = if (in_cache) job.cache_path.? else null,
        });
    }

    // Cross-object duplicate strong definitions are diagnosed here, before
    // they surface as an opaque dylib/binary link failure: every `@import c`
    // unit shares one link namespace — there is no per-unit symbol
    // isolation. Scan failures are non-fatal — the linker
    // remains the backstop.
    var sym_owner = std.StringHashMap(usize).init(allocator);
    defer sym_owner.deinit();
    for (compiled.items, 0..) |obj, i| {
        var err_msg: [*c]u8 = null;
        const list = c.sx_clang_object_strong_definitions(obj.buf, &err_msg);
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
                    std.debug.print("error: C symbol '{s}' is defined by multiple '@import c' sources: '{s}' and '{s}' — all units share one link namespace\n", .{ disp, compiled.items[gop.value_ptr.*].src, obj.src });
                    return error.CompileError;
                }
            } else {
                gop.value_ptr.* = i;
            }
        }
    }

    return try compiled.toOwnedSlice(allocator);
}

// First line of `emcc --version` (the toolchain component of emcc
// cache keys); "" when it cannot be determined — keys then share one
// unversioned bucket, which only risks staleness across emsdk
// upgrades, never wrong content for a fixed toolchain.
fn emccVersionLine(allocator: std.mem.Allocator, io: std.Io) []const u8 {
    const tmp = std.fmt.allocPrint(allocator, "{s}/sx-emcc-ver-{d}", .{ scratch_dir.path(), std.c.getpid() }) catch return "";
    const cmd = std.fmt.allocPrint(allocator, "emcc --version 2>/dev/null | head -1 > {s}", .{tmp}) catch return "";
    var child = std.process.spawn(io, .{ .argv = &.{ "sh", "-c", cmd } }) catch return "";
    const result = child.wait(io) catch return "";
    if (result != .exited or result.exited != 0) return "";
    const line = std.Io.Dir.readFileAlloc(.cwd(), io, tmp, allocator, .limited(4096)) catch return "";
    std.Io.Dir.deleteFile(.cwd(), io, tmp) catch {};
    return std.mem.trim(u8, line, " \t\r\n");
}

/// Compiles C sources with `emcc -c` for Emscripten/WASM targets, at most
/// `workerLimit` at one time, and returns the object paths for the linker: a
/// cached object at its cache path, a new object in `tmp_dir`.
pub fn compileCWithEmcc(
    allocator: std.mem.Allocator,
    io: std.Io,
    infos: []const CImportInfo,
    target_config: @import("target.zig").TargetConfig,
    tmp_dir: []const u8,
) ![]const []const u8 {
    const EmccJob = struct {
        src: []const u8,
        out_path: []const u8,
        cache_path: ?[:0]const u8,
    };
    var paths = std.ArrayList([]const u8).empty;
    errdefer paths.deinit(allocator);
    var jobs = std.ArrayList(EmccJob).empty;
    defer jobs.deinit(allocator);
    var argvs = std.ArrayList([]const []const u8).empty;
    defer {
        for (argvs.items) |argv| allocator.free(argv);
        argvs.deinit(allocator);
    }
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
                    cache_path = try cache_dir.cEntryPath(allocator, key, "o");
                    if (loadCachedObject(io, cache_path.?)) |cached| {
                        c.LLVMDisposeMemoryBuffer(cached);
                        try paths.append(allocator, cache_path.?);
                        continue;
                    }
                } else |_| {}
            }

            const out_path = try std.fmt.allocPrint(allocator, "{s}/sx_emcc_{d}.o", .{ tmp_dir, jobs.items.len });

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

            try argvs.append(allocator, try argv.toOwnedSlice(allocator));
            try jobs.append(allocator, .{ .src = src, .out_path = out_path, .cache_path = cache_path });
            try paths.append(allocator, out_path);
        }
    }

    if (jobs.items.len == 0) return try paths.toOwnedSlice(allocator);

    const results = try allocator.alloc(ProcessPool.Result, jobs.items.len);
    defer allocator.free(results);
    @memset(results, .not_started);
    var pool: ProcessPool = .{ .io = io, .argvs = argvs.items, .results = results };
    try runOnThreads(allocator, ProcessPool, &pool, workerLimit(jobs.items.len));

    var failed = false;
    for (jobs.items, results) |job, result| switch (result) {
        .not_started => {
            std.debug.print("error: failed to spawn emcc for '{s}'\n", .{job.src});
            failed = true;
        },
        .failed => {
            std.debug.print("error: emcc failed for '{s}'\n", .{job.src});
            failed = true;
        },
        .succeeded => if (job.cache_path) |cp| copyIntoCache(allocator, io, job.out_path, cp),
    };
    if (failed) return error.CompileError;

    return try paths.toOwnedSlice(allocator);
}

/// Copies the object at `path` to the cache entry `cache_path`. A failure
/// leaves the cache without the entry.
fn copyIntoCache(allocator: std.mem.Allocator, io: std.Io, path: []const u8, cache_path: [:0]const u8) void {
    const dir = std.fs.path.dirname(cache_path) orelse ".";
    const seq = g_cache_tmp_seq.fetchAdd(1, .monotonic);
    const tmp = std.fmt.allocPrint(allocator, "{s}/.tmp-c-{d}-{d}", .{ dir, std.c.getpid(), seq }) catch return;
    defer allocator.free(tmp);
    std.Io.Dir.createDirPath(.cwd(), io, dir) catch return;
    std.Io.Dir.copyFile(.cwd(), path, .cwd(), tmp, io, .{}) catch {
        std.Io.Dir.deleteFile(.cwd(), io, tmp) catch {};
        return;
    };
    std.Io.Dir.rename(.cwd(), tmp, .cwd(), cache_path, io) catch {
        std.Io.Dir.deleteFile(.cwd(), io, tmp) catch {};
    };
}

/// The paths a linker reads `objects` from: a cached object at its cache
/// path, an object in memory written to `tmp_dir`.
pub fn writeCObjectFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    objects: []const CObject,
    tmp_dir: []const u8,
) ![]const []const u8 {
    const paths = try allocator.alloc([]const u8, objects.len);
    for (objects, paths, 0..) |object, *path, i| switch (object) {
        .cached => |cache_path| path.* = cache_path,
        .memory => |buf| {
            path.* = try std.fmt.allocPrint(allocator, "{s}/sx_c_{d}.o", .{ tmp_dir, i });
            const start = c.LLVMGetBufferStart(buf);
            const size = c.LLVMGetBufferSize(buf);
            const data = @as([*]const u8, @ptrCast(start))[0..size];
            std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = path.*, .data = data }) catch {
                std.debug.print("failed to write temp object: {s}\n", .{path.*});
                return error.CompileError;
            };
            c.LLVMDisposeMemoryBuffer(buf);
        },
    };
    return paths;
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
