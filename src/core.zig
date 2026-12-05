const std = @import("std");
const ast = @import("ast.zig");
const parser = @import("parser.zig");
const imports = @import("imports.zig");
const errors = @import("errors.zig");
const c_import = @import("c_import.zig");
const ir = @import("ir/ir.zig");
const target_mod = @import("target.zig");
const Node = ast.Node;

pub const TargetConfig = target_mod.TargetConfig;
pub const JniClassEmission = target_mod.JniClassEmission;

/// A C runtime shim that lowering adds to an AOT build when the program needs it.
pub const RuntimeShim = enum {
    jni_env_tl,
    trace,
    fiber,

    /// The path relative to a stdlib root.
    pub fn path(shim: RuntimeShim) []const u8 {
        return switch (shim) {
            .jni_env_tl => "vendors/sx_jni_runtime/sx_jni_env_tl.c",
            .trace => "vendors/sx_trace_runtime/sx_trace.c",
            .fiber => "vendors/sx_fiber_runtime/sx_fiber.c",
        };
    }
};

pub const Compilation = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file_path: []const u8,
    source: [:0]const u8,
    diagnostics: errors.DiagnosticList,
    target_config: TargetConfig,
    stdlib_paths: []const []const u8 = &.{},
    /// The caller drives a build after `generateCode`, invoking the stdlib build
    /// driver `defaultPipeline` or the `@onBuild` override that replaces it; only
    /// then does lowering force the driver's body.
    drives_build: bool = false,
    /// Canonical file paths whose `@test(...)` declarations should be compiled
    /// when `target_config.is_test` is true. Transitively imported files outside
    /// this list compile as dependencies only.
    test_target_files: []const []const u8 = &.{},

    // Pipeline results
    root: ?*Node = null,
    resolved_root: ?*Node = null,
    import_sources: std.StringHashMap([:0]const u8),
    import_graph: std.StringHashMap(std.StringHashMap(void)),
    /// Flat-only subset of `import_graph` (bare `@import` edges, no namespaced
    /// `ns :: @import`). Borrowed by `ProgramIndex.flat_import_graph`.
    flat_import_graph: std.StringHashMap(std.StringHashMap(void)),
    /// Every module resolution reached, keyed by canonical path — including the
    /// backends imported inside an unselected module-scope `inline if` branch.
    /// Borrowed by `ProgramIndex.module_cache`: lowering reads a branch-local
    /// import back out of it when it splices the branch that owns it.
    module_cache: imports.ModuleCache,
    ir_emitter: ?ir.LLVMEmitter = null,
    /// Lowered IR module, kept alive past `generateCode` so post-link
    /// callbacks can re-enter the interpreter to invoke sx functions
    /// (e.g. `platform.bundle.bundleMain` after `target.link`).
    ir_module: ?*ir.Module = null,
    /// C sources requested by the lowering pass (not in the user's AST).
    /// E.g. the JNI env TL runtime when `context.jni` is used. Merged with
    /// AST sources in `collectCImportSources`.
    lowering_extra_c_sources: std.ArrayList(c_import.CImportInfo) = .empty,
    /// sx-defined `@JniClass("...")` declarations whose Java sources were
    /// rendered during lowering, ordered by runtime path. Surfaced to the sx
    /// Android bundler (`library/modules/platform/bundle.sx`) through the
    /// `jniClass*` / `jniMainRuntimePaths` build options; the bundler writes
    /// `.java` files + runs `javac` + `d8` + bundles `classes.dex` into the APK.
    lowering_jni_class_decls: std.ArrayList(JniClassEmission) = .empty,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, file_path: []const u8, source: [:0]const u8, target_config: TargetConfig, stdlib_paths: []const []const u8) Compilation {
        return .{
            .allocator = allocator,
            .io = io,
            .file_path = file_path,
            .source = source,
            .diagnostics = errors.DiagnosticList.init(allocator, source, file_path),
            .import_sources = std.StringHashMap([:0]const u8).init(allocator),
            .import_graph = std.StringHashMap(std.StringHashMap(void)).init(allocator),
            .flat_import_graph = std.StringHashMap(std.StringHashMap(void)).init(allocator),
            .module_cache = imports.ModuleCache.init(allocator, stdlib_paths),
            .target_config = target_config,
            .stdlib_paths = stdlib_paths,
        };
    }

    pub fn deinit(self: *Compilation) void {
        if (self.ir_emitter) |*e| e.deinit();
        if (self.ir_module) |m| {
            m.deinit();
            self.allocator.destroy(m);
        }
        self.diagnostics.deinit();
    }

    pub fn parse(self: *Compilation) !void {
        var p = try parser.Parser.init(self.allocator, self.source);
        p.diagnostics = &self.diagnostics;
        self.root = p.parse() catch return error.CompileError;
    }

    pub fn resolveImports(self: *Compilation) !void {
        const root = self.root orelse return error.CompileError;
        var chain = std.StringHashMap(void).init(self.allocator);
        const cache = &self.module_cache;
        const base_dir = imports.dirName(self.file_path);

        // Wire import_sources to diagnostics BEFORE resolving imports, so a parse
        // error in an imported file (reported mid-resolution, which then aborts
        // before the post-resolution wiring below) can resolve its caret against
        // the imported file's OWN source. The map pointer is stable; per-file
        // entries fill in as imports load. The main-file source is seeded here
        // too so a root-file diagnostic resolves identically.
        self.import_sources.put(self.file_path, self.source) catch {};
        self.diagnostics.import_sources = &self.import_sources;

        var mod = imports.resolveImports(
            self.allocator,
            self.io,
            root,
            base_dir,
            self.file_path,
            &chain,
            cache,
            &self.import_sources,
            &self.diagnostics,
            &self.import_graph,
            &self.flat_import_graph,
        ) catch return error.CompileError;
        // Core's imports can reach the entry file itself: that import is this
        // module, not a second copy of its declarations.
        cache.modules.put(imports.canonicalizePath(self.allocator, self.file_path) catch self.file_path, mod) catch {};
        imports.loadCoreModule(
            self.allocator,
            self.io,
            &mod,
            &chain,
            cache,
            &self.import_sources,
            &self.diagnostics,
            &self.import_graph,
            &self.flat_import_graph,
        ) catch return error.CompileError;

        // Build a root node from the resolved module's decls
        const new_root = try self.allocator.create(Node);
        new_root.* = .{
            .span = root.span,
            .data = .{ .root = .{ .decls = mod.decls } },
        };
        self.resolved_root = new_root;
    }

    /// Lower AST → IR once and store it on `self.ir_module`. Reused by
    /// `generateCode()` if called afterwards so callers (such as `sx test`
    /// running comptime-stage tests) never lower twice.
    pub fn lowerOnly(self: *Compilation) !*ir.Module {
        if (self.ir_module) |mod| return mod;
        const ir_mod_ptr = try self.allocator.create(ir.Module);
        ir_mod_ptr.* = try self.lowerToIR();
        self.ir_module = ir_mod_ptr;
        return ir_mod_ptr;
    }

    /// Generate code via the IR pipeline: lower AST → IR → LLVM.
    pub fn generateCode(self: *Compilation) !void {
        // Heap-allocate the IR module so its address is stable during emit
        const ir_mod_ptr = try self.lowerOnly();
        var emitter = ir.LLVMEmitter.init(self.allocator, ir_mod_ptr, "sx_module", self.target_config);
        emitter.setDebugContext(&self.import_sources, &self.diagnostics.lines, self.file_path);
        emitter.emit();
        // Keep the IR module alive past LLVM emission so post-link
        // callbacks can re-enter the interpreter via `invokeByName`.
        self.ir_emitter = emitter;
        // A comptime `@run` raised an unhandled error — the diagnostic + trace
        // were already printed to stderr; abort before JIT/link.
        if (emitter.comptime_failed) return error.ComptimeError;
        if (emitter.emission_failed) return error.CodegenError;

        // Never feed malformed IR to LLVM's optimizer. Then run the selected
        // middle-end pipeline once, before any caller can print or emit the
        // module, and verify the transformed module as a second invariant gate.
        try self.ir_emitter.?.verifyWithMessage();
        if (self.target_config.opt_level.toLLVMPassPipeline() != null) {
            try self.ir_emitter.?.optimize();
            try self.ir_emitter.?.verifyWithMessage();
        }
    }

    /// Re-enter the IR interpreter after `generateCode` (and after linking,
    /// if applicable) to invoke a named sx function. Used for the post-link
    /// bundling callback. Returns the function's return value, or null if the
    /// name doesn't resolve to a function in the lowered module.
    pub fn invokeByName(self: *Compilation, name: []const u8, pass_options: bool) !?ir.Value {
        const mod = self.ir_module orelse return null;
        var found_id: ?ir.FuncId = null;
        for (mod.functions.items, 0..) |func, i| {
            const fname = mod.types.getString(func.name);
            if (std.mem.eql(u8, fname, name)) {
                found_id = ir.FuncId.fromIndex(@intCast(i));
                break;
            }
        }
        const fid = found_id orelse return null;
        return try self.invokeByFuncId(fid, pass_options);
    }

    /// Re-enter the evaluator and call an already-resolved function id. The
    /// post-link build callback, captured at `@run` time by `@onBuild`.
    /// `pass_options` passes the `*@BuildOptions` instance as the callback's
    /// arg (`cb: (opt: *@BuildOptions) -> bool`); false for the no-arg form.
    pub fn invokeByFuncId(self: *Compilation, id: ir.FuncId, pass_options: bool) !ir.Value {
        const mod = self.ir_module orelse return error.NoIRModule;
        // The build driver (post-link callback) runs on the comptime VM. There
        // is **no fallback**: a side-effecting post-link callback can't safely
        // re-run on a second evaluator (double execution), so a VM bail is a
        // hard build error. The bail reason is in
        // `comptime_vm.last_bail_reason` (surfaced by `main.printInterpBailDiag`).
        const evaluation = ir.comptime_vm.runBuildCallback(self.allocator, mod, id, &mod.build_config, &self.import_sources, pass_options, null, .{});
        defer evaluation.destroy();
        return evaluation.completed() orelse error.ComptimeVmBail;
    }

    /// `@BuildOptions.linkFlags` as accumulated by `@run`.
    pub fn getBuildLinkFlags(self: *Compilation) []const []const u8 {
        const mod = self.ir_module orelse return &.{};
        return mod.build_config.getStrings(self.allocator, &mod.types, "linkFlags") catch &.{};
    }

    /// `@BuildOptions.frameworks` as accumulated by `@run`.
    pub fn getBuildFrameworks(self: *Compilation) []const []const u8 {
        const mod = self.ir_module orelse return &.{};
        return mod.build_config.getStrings(self.allocator, &mod.types, "frameworks") catch &.{};
    }

    /// `@BuildOptions.outputPath` when `@run` set it.
    pub fn getBuildOutputPath(self: *Compilation) ?[]const u8 {
        const mod = self.ir_module orelse return null;
        const p = mod.build_config.getString(&mod.types, "outputPath");
        return if (p.len == 0) null else p;
    }

    /// The `?string` field `name` of `@BuildOptions`; null when unset or null.
    pub fn getBuildOptionalString(self: *Compilation, name: []const u8) ?[]const u8 {
        const mod = self.ir_module orelse return null;
        return mod.build_config.getOptionalString(&mod.types, name);
    }

    /// `@BuildOptions.wasmShell` when `@run` set it.
    pub fn getBuildWasmShell(self: *Compilation) ?[]const u8 {
        const mod = self.ir_module orelse return null;
        const p = mod.build_config.getString(&mod.types, "wasmShell");
        return if (p.len == 0) null else p;
    }

    /// Get the post-link callback function id (set via `@onBuild(fn)`), if any.
    pub fn getPostLinkCallback(self: *Compilation) ?ir.FuncId {
        const mod = self.ir_module orelse return null;
        return mod.build_config.post_link_callback_fn;
    }

    /// Whether the post-link callback takes the `*@BuildOptions` handle arg (the
    /// `@onBuild(cb)` form). Drives the `pass_options` flag at invocation.
    pub fn getPostLinkTakesOptions(self: *Compilation) bool {
        const mod = self.ir_module orelse return false;
        return mod.build_config.post_link_takes_options;
    }

    /// Collect C import source info — both from user-written `@import c { ... }`
    /// blocks in the AST AND from lowering-time auto-injections (currently:
    /// the JNI env TL runtime when `context.jni` / `@JniCall`-with-omitted-env
    /// is used). The lower-side auto-injections live in
    /// `lowering_extra_c_sources` and are populated by `lowerToIR` based on
    /// `Lowering.needs_jni_env_tl_runtime` etc.
    pub fn collectCImportSources(self: *Compilation) ![]c_import.CImportInfo {
        const root = self.resolved_root orelse self.root orelse return &.{};
        const ast_sources = try c_import.collectCImportSources(self.allocator, root);
        if (self.lowering_extra_c_sources.items.len == 0) return ast_sources;
        var merged = std.ArrayList(c_import.CImportInfo).empty;
        try merged.appendSlice(self.allocator, ast_sources);
        try merged.appendSlice(self.allocator, self.lowering_extra_c_sources.items);
        return merged.toOwnedSlice(self.allocator);
    }

    /// The C units that the cache key of a linked binary reads before lowering:
    /// each `@import c` unit of import resolution and, for an AOT target, each
    /// runtime shim that lowering can add.
    pub fn linkableCUnits(self: *Compilation) ![]const c_import.CImportInfo {
        var units = std.ArrayList(c_import.CImportInfo).empty;
        try units.appendSlice(self.allocator, self.module_cache.c_imports.items);
        if (self.target_config.is_aot) {
            for (std.enums.values(RuntimeShim)) |shim| {
                if (try self.runtimeShimUnit(shim)) |unit| try units.append(self.allocator, unit);
            }
        }
        return units.toOwnedSlice(self.allocator);
    }

    fn runtimeShimUnit(self: *Compilation, shim: RuntimeShim) !?c_import.CImportInfo {
        const abs_path = (try self.resolveStdlibPath(shim.path())) orelse return null;
        const sources = try self.allocator.alloc([]const u8, 1);
        sources[0] = abs_path;
        return .{ .sources = sources, .includes = &.{}, .defines = &.{}, .flags = &.{} };
    }

    /// Resolve a stdlib-relative path through the configured `stdlib_paths`.
    /// Returns the first candidate whose absolute path resolves to an
    /// existing file. Used by lower-side auto-injected C sources.
    fn resolveStdlibPath(self: *Compilation, rel: []const u8) !?[]const u8 {
        for (self.stdlib_paths) |root_path| {
            const candidate = try std.fmt.allocPrintSentinel(self.allocator, "{s}/{s}", .{ root_path, rel }, 0);
            if (imports.isFile(candidate)) return candidate;
            self.allocator.free(candidate);
        }
        return null;
    }

    /// Lower the parsed AST to the sx IR module (shadow pipeline).
    pub fn lowerToIR(self: *Compilation) !ir.Module {
        const root = self.resolved_root orelse self.root orelse return ir.Module.init(self.allocator);

        var module = ir.Module.init(self.allocator);
        if (self.target_config.isWasm32()) {
            module.types.pointer_size = 4;
        }
        var lowering = ir.Lowering.init(&module);
        lowering.main_file = self.file_path;
        lowering.stdlib_paths = self.stdlib_paths;
        lowering.drives_build = self.drives_build;
        lowering.test_target_files = self.test_target_files;
        lowering.import_sources = &self.import_sources;
        lowering.resolved_root = root;
        lowering.target_config = self.target_config;
        lowering.diagnostics = &self.diagnostics;
        lowering.program_index.import_graph = &self.import_graph;
        lowering.program_index.flat_import_graph = &self.flat_import_graph;
        lowering.program_index.decl_table = &self.module_cache.declarations;
        lowering.program_index.module_cache = &self.module_cache;
        lowering.lowerRoot(root);
        lowering.program_index.lookup_memo.release();
        var violations = ir.verify.verifyModule(&module, lowering.allowedRecovery());
        defer violations.deinit();
        ir.verify.require(&module, violations);
        // Every `@extern(<ref>)` must name a @library constant or a named
        // `@import c` unit — a typo'd ref otherwise resolves silently through
        // whatever image happens to carry the symbol. Runs after `lowerRoot`,
        // which splices each selected module-scope expansion group into
        // `root`, so a declaration written inside one is checked like any
        // other.
        try c_import.validateExternRefs(self.allocator, root, &self.diagnostics);
        if (self.diagnostics.hasErrors()) return error.CompileError;
        lowering.assertNoPoisonBeforeError(&self.diagnostics);

        // AOT outputs compile and link the C runtime shims; the JIT resolves
        // their symbols directly from the host `sx` executable via dlsym.
        if (self.target_config.is_aot) {
            for (std.enums.values(RuntimeShim)) |shim| {
                const needed = switch (shim) {
                    .jni_env_tl => lowering.needs_jni_env_tl_runtime,
                    .trace => lowering.needs_trace_runtime or moduleReachesExtern(self.allocator, &module, "sx_trace_"),
                    .fiber => moduleReachesExtern(self.allocator, &module, "sx_fiber_"),
                };
                if (!needed) continue;
                if (try self.runtimeShimUnit(shim)) |unit| try self.lowering_extra_c_sources.append(self.allocator, unit);
            }
        }

        try self.collectJniClassEmissions(&lowering);

        return module;
    }

    /// Walk `lowering.program_index`'s `.runtime_class` facet and render Java
    /// sources for every sx-defined `@JniClass("...")` declaration. Renders
    /// happen here so the AST + class-registry snapshot stay confined to the
    /// lowering pass; the downstream APK pipeline only needs each class's
    /// `{runtime_path, java_source, superclass, is_main}`.
    fn collectJniClassEmissions(self: *Compilation, lowering: *ir.Lowering) !void {
        // The `.runtime_class` facet selects each decl under both its bare and
        // its qualified name — dedupe by runtime_path so a single decl emits
        // one .java.
        var seen = std.StringHashMap(void).init(self.allocator);
        defer seen.deinit();

        // Class registry passed to jni_java_emit for `*Foo` cross-class refs
        // and `extends = Alias` resolution.
        var registry = std.StringHashMap([]const u8).init(self.allocator);
        defer registry.deinit();
        var it_reg = lowering.program_index.iterator(.runtime_class);
        while (it_reg.next()) |entry| {
            try registry.put(entry.name, entry.value.runtime_path);
        }

        // Derive the `System.loadLibrary` argument from the `-o` basename
        // (e.g. `/tmp/libsxchess.so` → `sxchess`). When `-o` is unset the
        // emitter omits the static init block; the user must then arrange
        // .so loading via another class.
        const lib_name = libNameFromOutputPath(self.target_config.output_path);

        var it = lowering.program_index.iterator(.runtime_class);
        while (it.next()) |entry| {
            const fcd = entry.value;
            if (fcd.is_extern) continue;
            if (fcd.runtime != .jni_class) continue;
            if (seen.contains(fcd.runtime_path)) continue;
            try seen.put(fcd.runtime_path, {});

            // Every class loads the library: the system starts a service in a
            // process no Activity of the app has run in.
            const emit_opts: ir.jni_java_emit.Options = .{
                .classes = &registry,
                .lib_name = lib_name,
            };
            try self.lowering_jni_class_decls.append(self.allocator, .{
                .runtime_path = try self.allocator.dupe(u8, fcd.runtime_path),
                .java_source = try ir.jni_java_emit.emitJavaSource(self.allocator, fcd, emit_opts),
                .superclass = try ir.jni_java_emit.javaSuperclass(self.allocator, fcd, emit_opts),
                .is_main = fcd.is_main,
            });
        }
        std.mem.sort(JniClassEmission, self.lowering_jni_class_decls.items, {}, struct {
            fn lessThan(_: void, l: JniClassEmission, r: JniClassEmission) bool {
                return std.mem.lessThan(u8, l.runtime_path, r.runtime_path);
            }
        }.lessThan);
    }

    /// `/path/to/libfoo.so` → `foo`. Anything else → null (caller skips
    /// emitting the `System.loadLibrary` init block).
    fn libNameFromOutputPath(output_path: ?[]const u8) ?[]const u8 {
        const path = output_path orelse return null;
        const basename = std.fs.path.basename(path);
        if (!std.mem.startsWith(u8, basename, "lib")) return null;
        if (!std.mem.endsWith(u8, basename, ".so")) return null;
        return basename[3 .. basename.len - 3];
    }

    /// True when any runtime-reachable extern function in `module` has a
    /// name that starts with `prefix`: `sx_trace_` for a symbol of
    /// `sx_trace.c`, such as `trace.swap` under `--opt 0`/`--opt 1` or
    /// `trace.printCurrent()`, and `sx_fiber_` for one of `sx_fiber.c`.
    fn moduleReachesExtern(alloc: std.mem.Allocator, module: *const ir.Module, prefix: []const u8) bool {
        var reach = ir.reachability.compute(alloc, module) catch return false;
        defer reach.deinit();
        for (module.functions.items, 0..) |f, i| {
            if (!f.is_extern) continue;
            if (!reach.emits(ir.FuncId.fromIndex(@intCast(i)))) continue;
            const name = module.types.getString(f.name);
            if (std.mem.startsWith(u8, name, prefix)) return true;
        }
        return false;
    }

    /// Java sources rendered from sx-defined `@JniClass("...")` decls during
    /// lowering. Empty unless `lowerToIR` has run.
    pub fn getJniClassEmissions(self: *const Compilation) []const JniClassEmission {
        return self.lowering_jni_class_decls.items;
    }

    /// Render every collected diagnostic to stderr. Called once per pipeline:
    /// on the failing stage's `catch`, or after the last stage on the success
    /// path (warnings and their notes only surface there).
    pub fn renderDiagnostics(self: *const Compilation) void {
        self.diagnostics.renderStderr();
    }
};
