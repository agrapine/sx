const std = @import("std");
const sx = @import("sx");
const build_options = @import("build_options");

pub fn main(init: std.process.Init) !void {
    const allocator = sx.heap.allocator;
    const io = init.io;
    const args = try init.minimal.args.toSlice(allocator);

    if (args.len >= 2 and std.mem.eql(u8, args[1], "__compile-c-objects")) {
        var jobs_buf: [64 * 1024]u8 = undefined;
        var acks_buf: [1]u8 = undefined;
        var jobs = std.Io.File.stdin().readerStreaming(io, &jobs_buf);
        var acks = std.Io.File.stdout().writerStreaming(io, &acks_buf);
        sx.c_import.runCompileWorker(allocator, io, &jobs.interface, &acks.interface) catch std.process.exit(1);
        return;
    }

    if (std.process.executablePathAlloc(io, allocator)) |exe_path| {
        sx.c_import.setWorkerExe(exe_path);
    } else |_| {}

    // Stdlib discovered from binary location (or $SX_STDLIB_PATH override).
    // Empty slice on hosts where discovery fails — imports fall back to CWD.
    const stdlib_paths = sx.imports.discoverStdlibPaths(allocator) catch &[_][]const u8{};

    if (args.len >= 2 and std.mem.eql(u8, args[1], "--batch")) {
        if (args.len != 2) {
            std.debug.print("error: --batch takes no other argument\n", .{});
            std.process.exit(1);
        }
        @import("batch_cmd.zig").run(allocator, io, stdlib_paths) catch std.process.exit(1);
        return;
    }

    try runCommand(allocator, io, args, stdlib_paths);
}

/// Runs the command of `args` (`args[0]` is the program name) to its end. A
/// failed command exits the process.
pub fn runCommand(allocator: std.mem.Allocator, io: std.Io, args: []const [:0]const u8, stdlib_paths: []const []const u8) !void {
    if (args.len < 2) {
        printUsage();
        return;
    }

    const command = args[1];

    if (std.mem.eql(u8, command, "--version") or std.mem.eql(u8, command, "-V")) {
        const line = "sx " ++ build_options.version ++ "\n";
        _ = std.c.write(1, line.ptr, line.len);
        return;
    }

    // LSP subcommand doesn't need a file argument
    if (std.mem.eql(u8, command, "lsp")) {
        runLsp(allocator, io, stdlib_paths);
        return;
    }

    if (std.mem.eql(u8, command, "run") or std.mem.eql(u8, command, "build") or std.mem.eql(u8, command, "test")) {
        sx.cache_dir.maintain(allocator, io, &compilerSelfHash);
    }

    // Test subcommand has its own path/filter/runner flag grammar
    if (std.mem.eql(u8, command, "test")) {
        @import("test_cmd.zig").run(allocator, io, args[2..], stdlib_paths) catch std.process.exit(1);
        return;
    }

    // Parse flags and positional arguments
    var input_path: ?[]const u8 = null;
    var target_config = sx.target.TargetConfig{};
    var lib_paths = std.ArrayList([]const u8).empty;
    var framework_paths = std.ArrayList([]const u8).empty;
    var link_flags = std.ArrayList([]const u8).empty;
    var show_timing: bool = false;
    var explicit_opt: bool = false;
    var enable_cache: bool = false;

    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--target")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --target requires a value\n", .{});
                std.process.exit(1);
            }
            try sx.target.setTarget(&target_config, allocator, args[i]);
        } else if (std.mem.eql(u8, arg, "--cpu")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --cpu requires a value\n", .{});
                std.process.exit(1);
            }
            target_config.cpu = (try allocator.dupeZ(u8, args[i])).ptr;
        } else if (std.mem.eql(u8, arg, "--opt")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --opt requires a value\n", .{});
                std.process.exit(1);
            }
            target_config.opt_level = parseOptLevel(args[i]) orelse {
                std.debug.print("error: invalid --opt value '{s}' (expected: none/0, less/1, default/2, aggressive/3)\n", .{args[i]});
                std.process.exit(1);
            };
            explicit_opt = true;
        } else if (std.mem.eql(u8, arg, "-o")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: -o requires a value\n", .{});
                std.process.exit(1);
            }
            target_config.output_path = args[i];
        } else if (std.mem.eql(u8, arg, "--linker")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --linker requires a value\n", .{});
                std.process.exit(1);
            }
            target_config.linker = args[i];
        } else if (std.mem.eql(u8, arg, "--self-contained")) {
            target_config.self_contained = .on;
        } else if (std.mem.eql(u8, arg, "--no-self-contained")) {
            target_config.self_contained = .off;
        } else if (std.mem.eql(u8, arg, "--sysroot")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --sysroot requires a value\n", .{});
                std.process.exit(1);
            }
            target_config.setSysroot(io, args[i]) catch {
                std.debug.print("error: --sysroot '{s}' is not a directory\n", .{args[i]});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--bundle")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --bundle requires a path (e.g. MyApp.app)\n", .{});
                std.process.exit(1);
            }
            target_config.bundle_path = args[i];
        } else if (std.mem.eql(u8, arg, "--apk")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --apk requires a path (e.g. out.apk)\n", .{});
                std.process.exit(1);
            }
            target_config.apk_path = args[i];
        } else if (std.mem.eql(u8, arg, "--manifest")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --manifest requires a path\n", .{});
                std.process.exit(1);
            }
            target_config.manifest_path = args[i];
        } else if (std.mem.eql(u8, arg, "--keystore")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --keystore requires a path\n", .{});
                std.process.exit(1);
            }
            target_config.keystore_path = args[i];
        } else if (std.mem.eql(u8, arg, "--bundle-id")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --bundle-id requires a value (e.g. co.swipelab.myapp)\n", .{});
                std.process.exit(1);
            }
            target_config.bundle_id = args[i];
        } else if (std.mem.eql(u8, arg, "--app-version")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --app-version requires a value (e.g. 1.2.0)\n", .{});
                std.process.exit(1);
            }
            target_config.app_version = args[i];
        } else if (std.mem.eql(u8, arg, "--build-number")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --build-number requires a value (e.g. 42)\n", .{});
                std.process.exit(1);
            }
            target_config.build_number = args[i];
        } else if (std.mem.eql(u8, arg, "--uses-non-exempt-encryption")) {
            i += 1;
            const value: ?bool = if (i >= args.len) null else if (std.mem.eql(u8, args[i], "true")) true else if (std.mem.eql(u8, args[i], "false")) false else null;
            target_config.uses_non_exempt_encryption = value orelse {
                std.debug.print("error: --uses-non-exempt-encryption requires true or false\n", .{});
                std.process.exit(1);
            };
        } else if (std.mem.eql(u8, arg, "--codesign-identity")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --codesign-identity requires a value\n", .{});
                std.process.exit(1);
            }
            target_config.codesign_identity = args[i];
        } else if (std.mem.eql(u8, arg, "--provisioning-profile")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --provisioning-profile requires a path\n", .{});
                std.process.exit(1);
            }
            target_config.provisioning_profile = args[i];
        } else if (std.mem.eql(u8, arg, "--entitlements")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --entitlements requires a path\n", .{});
                std.process.exit(1);
            }
            target_config.entitlements_path = args[i];
        } else if (std.mem.eql(u8, arg, "--time")) {
            show_timing = true;
        } else if (std.mem.eql(u8, arg, "--cache")) {
            enable_cache = true;
        } else if (std.mem.eql(u8, arg, "--emit-obj")) {
            target_config.emit_obj = true;
        } else if (std.mem.eql(u8, arg, "--compile-only")) {
            target_config.compile_only = true;
        } else if (std.mem.eql(u8, arg, "--linker-script")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --linker-script requires a path\n", .{});
                std.process.exit(1);
            }
            target_config.linker_script = args[i];
        } else if (std.mem.eql(u8, arg, "--entry")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --entry requires a symbol\n", .{});
                std.process.exit(1);
            }
            target_config.entry = args[i];
        } else if (codegenFlag(&target_config, allocator, args, &i) catch std.process.exit(1)) {} else if (std.mem.startsWith(u8, arg, "-L")) {
            if (arg.len > 2) {
                try lib_paths.append(allocator, arg[2..]);
            } else {
                i += 1;
                if (i >= args.len) {
                    std.debug.print("error: -L requires a value\n", .{});
                    std.process.exit(1);
                }
                try lib_paths.append(allocator, args[i]);
            }
        } else if (std.mem.startsWith(u8, arg, "-F")) {
            if (arg.len > 2) {
                try framework_paths.append(allocator, arg[2..]);
            } else {
                i += 1;
                if (i >= args.len) {
                    std.debug.print("error: -F requires a value\n", .{});
                    std.process.exit(1);
                }
                try framework_paths.append(allocator, args[i]);
            }
        } else if (std.mem.eql(u8, arg, "--lflags")) {
            i += 1;
            if (i >= args.len) {
                std.debug.print("error: --lflags requires a value\n", .{});
                std.process.exit(1);
            }
            try link_flags.append(allocator, args[i]);
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            input_path = arg;
        } else {
            std.debug.print("error: unknown flag '{s}'\n", .{arg});
            std.process.exit(1);
        }
    }

    target_config.lib_paths = try lib_paths.toOwnedSlice(allocator);
    target_config.framework_paths = try framework_paths.toOwnedSlice(allocator);
    target_config.extra_link_flags = try link_flags.toOwnedSlice(allocator);
    resolveCpu(allocator, &target_config) catch std.process.exit(1);
    checkCodeModel(target_config) catch std.process.exit(1);

    // Auto-discover iOS SDK once so both the C compile path and the link
    // path see the same sysroot. Honors any explicit --sysroot.
    if (target_config.isIOS() and target_config.sysroot == null) {
        const sdk_name: []const u8 = if (target_config.isIOSSimulator()) "iphonesimulator" else "iphoneos";
        target_config.sysroot = sx.target.discoverAppleSdk(allocator, io, sdk_name) catch null;
    }

    // Same idea for Android — the NDK root must be visible to BOTH the
    // C-import compile path (so `--sysroot ndk/.../sysroot` finds bionic
    // headers) and the link path. By convention, target_config.sysroot
    // holds the NDK root on Android (target.zig's link branch + c_import.zig
    // both read it). Honors any explicit --sysroot.
    if (target_config.isAndroid() and target_config.sysroot == null) {
        target_config.sysroot = sx.target.discoverAndroidNdk(allocator, io) catch null;
    }

    const raw_input = input_path orelse {
        printUsage();
        std.process.exit(1);
    };
    // Canonicalize the entry path the same way `@import`-resolved paths are
    // keyed: an absolute entry that lives under the CWD becomes
    // the cwd-relative spelling, so the entry file's OWN diagnostics display
    // identically to a relative invocation. Identity-guarded — a respelling
    // that stops naming the same file (or a nonexistent entry) keeps the
    // user's spelling.
    const path = sx.imports.canonicalizeEntryPath(allocator, raw_input);

    if (std.mem.eql(u8, command, "build")) {
        target_config.is_aot = true;
        // `--emit-obj` keeps a debuggable object; DWARF only emits at opt
        // none/less, so default to -O0 unless the user set --opt explicitly.
        if (target_config.emit_obj and !explicit_opt) target_config.opt_level = .none;
        if (target_config.compile_only) {
            const object_name = target_config.output_path orelse try std.fmt.allocPrint(allocator, "{s}.o", .{deriveOutputName(path)});
            compileObject(allocator, io, path, object_name, target_config, show_timing, stdlib_paths) catch std.process.exit(1);
            return;
        }
        const output_name = target_config.output_path orelse blk: {
            const base = deriveOutputName(path);
            if (target_config.isEmscripten()) {
                break :blk try std.fmt.allocPrint(allocator, "{s}.html", .{base});
            }
            if (target_config.isUefi()) {
                break :blk try std.fmt.allocPrint(allocator, "{s}.efi", .{base});
            }
            break :blk base;
        };
        compile(allocator, io, path, output_name, target_config, show_timing, enable_cache, stdlib_paths) catch std.process.exit(1);
    } else if (std.mem.eql(u8, command, "ir")) {
        emitIR(allocator, io, path, target_config, stdlib_paths) catch std.process.exit(1);
    } else if (std.mem.eql(u8, command, "ir-dump")) {
        dumpSir(allocator, io, path, target_config, stdlib_paths) catch std.process.exit(1);
    } else if (std.mem.eql(u8, command, "ir-bin")) {
        dumpSirBin(allocator, io, path, target_config, stdlib_paths) catch std.process.exit(1);
    } else if (std.mem.eql(u8, command, "asm")) {
        emitAsm(allocator, io, path, target_config, stdlib_paths) catch std.process.exit(1);
    } else if (std.mem.eql(u8, command, "run")) {
        if (target_config.isWasm()) {
            std.debug.print("error: 'run' is not supported for wasm targets. Use 'build' instead.\n", .{});
            std.process.exit(1);
        }
        // Default to -O0 for run (faster compile) unless user explicitly set --opt
        if (!explicit_opt) target_config.opt_level = .none;
        var timer = Timing.init(io, show_timing);

        // Read + parse + resolveImports (for cache key)
        timer.mark();
        const source = readSource(allocator, io, path) catch std.process.exit(1);
        timer.record("read");

        var comp = sx.core.Compilation.init(allocator, io, path, source, target_config, stdlib_paths);
        defer comp.deinit();

        timer.mark();
        comp.parse() catch {
            comp.renderDiagnostics();
            std.process.exit(1);
        };
        timer.record("parse");

        timer.mark();
        comp.resolveImports() catch {
            comp.renderDiagnostics();
            std.process.exit(1);
        };
        timer.record("imports");

        // Cache check — use .o files (precompiled object, skip IR compilation in JIT)
        const root = comp.resolved_root orelse comp.root orelse return;

        // Pre-JIT entry-point check. The ORC `main` lookup in
        // runJITFromObject does NOT reliably report "no main" — it can report
        // success while leaving the address at garbage (0x0 or a small
        // non-zero value), which then gets called and segfaults. Reject
        // programs with no `main` here, before any codegen/JIT, with a clean
        // diagnostic + non-zero exit.
        if (!hasMainEntry(allocator, root)) {
            std.debug.print("error: no 'main' function found — 'sx run' requires a top-level 'main' entry point\n", .{});
            std.process.exit(1);
        }

        // A failed compiler self-hash disables the cache for this process
        // (slower, never stale) — the key must always carry the compiler's
        // identity.
        const self_hash: ?u64 = if (enable_cache) compilerSelfHash(allocator, io) else null;
        // The C object cache compiles the `@source` files on each run: only
        // the declared headers shape the cached object.
        const cache_entry: ?[:0]const u8 = if (self_hash) |h| entry: {
            const c_files = sx.c_import.cFilesKey(allocator, io, comp.module_cache.c_imports.items, .headers) catch std.process.exit(1);
            break :entry sx.cache_dir.compilerEntryPath(allocator, io, h, sx.target.computeCacheKey(source, &comp.import_sources, c_files, target_config, h), "run") catch std.process.exit(1);
        } else null;

        timer.mark();
        const program: struct { object: sx.llvm_api.c.LLVMMemoryBufferRef, inputs: sx.run_cache.Inputs } = blk: {
            if (cache_entry) |entry_path| {
                if (loadRunEntry(allocator, io, entry_path)) |entry| {
                    sx.cache_dir.markUsed(io, entry_path);
                    timer.record("cache");
                    const object = sx.llvm_api.c.LLVMCreateMemoryBufferWithMemoryRangeCopy(entry.object.ptr, entry.object.len, entry_path.ptr);
                    break :blk .{ .object = object, .inputs = entry.inputs };
                }
            }

            // Cache MISS — codegen (including verification + optimization) and
            // emit the resulting object to memory.
            comp.generateCode() catch {
                comp.renderDiagnostics();
                std.process.exit(1);
            };
            timer.record("codegen");

            timer.mark();
            const buf = comp.ir_emitter.?.emitObjectToMemory() catch std.process.exit(1);
            timer.record("emit");

            const inputs = jitInputs(allocator, &comp, root) catch std.process.exit(1);

            // Save the entry before the JIT takes ownership of the object.
            // A later hit skips lowering, so a compile whose warnings or
            // compile-time host effects would vanish is never cached.
            if (cache_entry) |entry_path| {
                if (!comp.diagnostics.hasWarnings() and !comp.ir_emitter.?.warned and !comp.ir_module.?.comptime_host_effects) {
                    saveRunEntry(allocator, io, entry_path, .{ .inputs = inputs, .object = memoryBufferBytes(buf) });
                }
            }

            break :blk .{ .object = buf, .inputs = inputs };
        };

        if (target_config.compile_only) {
            comp.renderDiagnostics();
            timer.printAll();
            return;
        }

        timer.mark();
        const c_objects = compileCForJIT(allocator, io, program.inputs.c_units, target_config) catch {
            comp.renderDiagnostics();
            std.process.exit(1);
        };
        timer.record("c-import");

        comp.renderDiagnostics();

        // dlopen @library dependencies so JIT can resolve extern symbols.
        // They also become PRIORITY search targets for the JIT, in
        // declaration order, consulted before the process-wide fallback.
        // They stay loaded until the process ends, as a built binary's do.
        var priority_dylibs = std.ArrayList([:0]const u8).empty;
        for (program.inputs.libraries) |lib_name| {
            if (loadLibrary(allocator, lib_name, target_config.lib_paths)) |loaded_path| {
                priority_dylibs.append(allocator, loaded_path) catch {};
            } else {
                const e = std.c.dlerror();
                if (e) |msg| std.debug.print("warning: could not load library '{s}': {s}\n", .{ lib_name, std.mem.span(msg) });
            }
        }

        // The Objective-C runtime finds a class only in a loaded image, and a
        // program can name the classes of a framework with no C symbol of
        // it, so each `@framework` loads here as a built binary links it. A
        // framework the host does not have (UIKit on macOS) is skipped.
        if (comptime @import("builtin").os.tag == .macos) {
            for (program.inputs.frameworks) |fw| loadFramework(allocator, fw, target_config.framework_paths);
        }

        // JIT from precompiled object (relocation only, no IR compilation)
        sx.llvm_api.initNativeTarget();
        timer.mark();
        // Phase separator: emit a clear delimiter between any @run output
        // (which prints via the interp to stderr) and the JIT-executed
        // main's runtime output (which writes to stdout). Without this,
        // test logs and human-eye reads interleave compile-time and
        // run-time output ambiguously. Only when top-level @run exists —
        // pure-runtime tests keep their current snapshots.
        if (program.inputs.has_top_level_run) {
            // Stay on the same stream as the @run output (stdout, via
            // core.flushInterpOutput): the
            // user doesn't distinguish build-time `print` from
            // runtime `print` at the call site, and the delimiter is
            // meaningless if it lands on a different stream than the
            // output it's separating.
            const marker = "--- build done ---\n";
            _ = std.c.write(1, marker.ptr, marker.len);
        }
        const exit_code = sx.target.runJITFromObject(program.object, c_objects, priority_dylibs.items) catch {
            // JIT failed — fall back to AOT
            timer.record("jit-fail");
            const term = runAOT(allocator, io, path, target_config, &timer, enable_cache, stdlib_paths) catch {
                timer.printAll();
                std.process.exit(1);
            };
            timer.printAll();
            switch (term) {
                .exited => |code| if (code != 0) std.process.exit(code),
                .signal, .stopped, .unknown => std.process.exit(1),
            }
            return;
        };
        timer.record("jit");
        timer.printAll();

        if (exit_code != 0) std.process.exit(exit_code);
    } else {
        printUsage();
        std.process.exit(1);
    }
}

/// What `sx run` reads from `root` once lowering spliced the taken branch of
/// each module-scope `inline if` into it.
fn jitInputs(allocator: std.mem.Allocator, comp: *sx.core.Compilation, root: *const sx.ast.Node) !sx.run_cache.Inputs {
    return .{
        .c_units = try comp.collectCImportSources(),
        .libraries = try extractLibraries(allocator, root),
        .frameworks = try extractFrameworks(allocator, root),
        .has_top_level_run = hasTopLevelRun(root),
    };
}

/// Compile C sources from @import c blocks to in-memory objects for the JIT.
fn compileCForJIT(allocator: std.mem.Allocator, io: std.Io, c_units: []const sx.c_import.CImportInfo, target_config: sx.target.TargetConfig) ![]sx.llvm_api.c.LLVMMemoryBufferRef {
    if (c_units.len == 0) return &.{};
    return try sx.c_import.compileCToObjects(allocator, io, c_units, target_config);
}

/// Compile C sources from @import c blocks to .o files for linking.
fn compileCForBuild(allocator: std.mem.Allocator, io: std.Io, comp: *sx.core.Compilation, tmp_dir: []const u8) ![]const []const u8 {
    const c_infos = try comp.collectCImportSources();
    if (c_infos.len == 0) return &.{};

    // For Emscripten targets, use emcc to cross-compile C sources
    if (comp.target_config.isEmscripten()) {
        return try sx.c_import.compileCWithEmcc(allocator, io, c_infos, comp.target_config, tmp_dir);
    }

    const objects = try sx.c_import.compileCForLink(allocator, io, c_infos, comp.target_config);
    return try sx.c_import.writeCObjectFiles(allocator, io, objects, tmp_dir);
}

/// Resolves `--cpu` (`TargetConfig.resolveCpu`) once `--target` is known.
pub fn resolveCpu(allocator: std.mem.Allocator, target_config: *sx.target.TargetConfig) !void {
    target_config.resolveCpu(allocator) catch |err| switch (err) {
        error.NativeCpuForeignArch => {
            std.debug.print("error: --cpu native gives the CPU of the host ({s}), and the target '{s}' has a different architecture\n", .{
                @tagName(@import("builtin").cpu.arch), std.mem.span(target_config.triple.?),
            });
            return error.CompileError;
        },
        error.EmptyCpu => {
            std.debug.print("error: --cpu requires a CPU name\n", .{});
            return error.CompileError;
        },
        error.UnknownCpu => {
            std.debug.print("error: --cpu '{s}' is not a CPU of the target '{s}'\n", .{
                std.mem.span(target_config.cpu.?), targetTripleLabel(target_config.*),
            });
            return error.CompileError;
        },
        else => return err,
    };
}

/// `sx.target.parseCodegenFlag`, which prints the error of a missing or
/// unknown value.
pub fn codegenFlag(target_config: *sx.target.TargetConfig, allocator: std.mem.Allocator, args: []const []const u8, i: *usize) !bool {
    const flag = args[i.*];
    return sx.target.parseCodegenFlag(target_config, allocator, args, i) catch |err| {
        switch (err) {
            error.MissingFlagValue => std.debug.print("error: {s} requires a value\n", .{flag}),
            error.UnknownCodeModel => std.debug.print("error: invalid --code-model value '{s}' (expected: default, tiny, small, kernel, large)\n", .{args[i.*]}),
            error.UnknownRelocModel => std.debug.print("error: invalid --reloc-model value '{s}' (expected: static, pic)\n", .{args[i.*]}),
            else => return err,
        }
        return error.CompileError;
    };
}

/// Refuses a `--code-model` that LLVM does not compile the target with.
pub fn checkCodeModel(target_config: sx.target.TargetConfig) !void {
    if (target_config.takesCodeModel()) return;
    const triple = if (target_config.triple) |t| std.mem.span(t) else sx.target.defaultTargetTriple();
    var static = target_config;
    static.reloc_model = .static;
    if (static.takesCodeModel()) {
        std.debug.print("error: --code-model {s} on the target '{s}' takes --reloc-model static\n", .{ @tagName(target_config.code_model), triple });
    } else {
        std.debug.print("error: --code-model {s} is not a code model of the target '{s}'\n", .{ @tagName(target_config.code_model), triple });
    }
    return error.CompileError;
}

fn targetTripleLabel(target_config: sx.target.TargetConfig) []const u8 {
    if (target_config.triple) |t| return std.mem.span(t);
    return "host";
}

pub fn parseOptLevel(s: []const u8) ?sx.target.TargetConfig.OptLevel {
    if (std.mem.eql(u8, s, "none") or std.mem.eql(u8, s, "0")) return .none;
    if (std.mem.eql(u8, s, "less") or std.mem.eql(u8, s, "1")) return .less;
    if (std.mem.eql(u8, s, "default") or std.mem.eql(u8, s, "2")) return .default;
    if (std.mem.eql(u8, s, "aggressive") or std.mem.eql(u8, s, "3")) return .aggressive;
    return null;
}

fn printUsage() void {
    std.debug.print(
        \\Usage: sx <command> [options] <file.sx>
        \\
        \\Commands:
        \\  run    Build and run immediately
        \\  build  Build binary in current directory
        \\  test   Discover and run @test blocks (`sx test --help` for options)
        \\  ir     Print LLVM IR to stdout
        \\  asm    Emit assembly (.s) file
        \\  lsp    Start language server (LSP)
        \\
        \\Options:
        \\  --target <target>   Target triple or shorthand: wasm, macos, linux, windows, ios, ios-sim, aarch64-none, aarch64-sox, x86_64-uefi (default: host)
        \\  --cpu <name>        LLVM CPU name, or native for the host CPU (default: apple-m1 on
        \\                      macOS aarch64, generic on other targets)
        \\  --opt <level>       Optimization: none/0, less/1, default/2, aggressive/3
        \\  -o <path>           Output path
        \\  -L <path>           Library search path (repeatable)
        \\  --features <list>   LLVM target features (e.g. +lse,-neon), after those of --cpu
        \\  --code-model <m>    Code model: default, tiny, small, kernel, large (default: default)
        \\  --reloc-model <m>   Relocation model: static, pic (default: pic)
        \\  --no-builtins       Take no call as a call of a C library function LLVM knows
        \\  --compile-only      Write the object (<name>.o, or -o) and do not link. With
        \\                      `run`: compile (into the cache with --cache) and do not run
        \\  --linker-script <path>  Linker script of a .none or .sox link
        \\  --entry <symbol>    Entry symbol of a .none, .sox, .uefi or Windows link
        \\  --linker <cmd>      Linker command (default: cc; ld.lld for .none and .sox; lld-link for .uefi)
        \\  --sysroot <path>    Sysroot for cross-compilation
        \\  --lflags <flag>      Extra linker flag (repeatable, e.g. --lflags -sUSE_SDL=2)
        \\  --bundle <Name.app> Wrap the binary in an iOS/macOS .app bundle (after linking)
        \\  --bundle-id <id>    CFBundleIdentifier (required with --bundle)
        \\  --app-version <v>   The app's version (CFBundleShortVersionString, android:versionName)
        \\  --build-number <n>  The app's build number (CFBundleVersion, android:versionCode)
        \\  --uses-non-exempt-encryption <true|false>  ITSAppUsesNonExemptEncryption of an iOS/macOS bundle
        \\  --codesign-identity <name>   Codesigning identity (e.g. "Apple Development: ...")
        \\  --provisioning-profile <path>  .mobileprovision to embed (required for device)
        \\  --entitlements <path>  Entitlements plist (auto-extracted from profile if omitted)
        \\  --cache             Enable build caching
        \\  --emit-obj          Keep the debuggable object (DWARF; implies -O0) for lldb/gdb
        \\  --time              Show compilation timing breakdown
        \\  --version, -V       Print compiler version
        \\  --batch             Run the jobs on stdin, each the arguments of one sx command,
        \\                      and answer each with its exit, stdout and stderr on stdout
        \\
    , .{});
}

fn runLsp(allocator: std.mem.Allocator, io: std.Io, stdlib_paths: []const []const u8) void {
    const Transport = sx.lsp.transport.Transport;
    const Server = sx.lsp.server.Server;

    const stdin_file = std.Io.File.stdin();
    const stdout_file = std.Io.File.stdout();

    var read_buf: [4096]u8 = undefined;
    var stdin_reader = stdin_file.readerStreaming(io, &read_buf);

    var message_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    var transport = Transport.init(message_arena.allocator(), io, &stdin_reader.interface, stdout_file);
    var server = Server.init(allocator, message_arena.allocator(), &transport, io, stdlib_paths);

    while (true) {
        defer _ = message_arena.reset(.retain_capacity);
        const msg = transport.readMessage() catch |err| {
            if (err == error.EndOfStream) break;
            std.debug.print("lsp: read error: {}\n", .{err});
            break;
        };

        const keep_going = server.handleMessage(msg);

        if (!keep_going) break;
    }
}

fn deriveOutputName(input_path: []const u8) []const u8 {
    // Get basename (strip directory)
    var start: usize = 0;
    for (input_path, 0..) |ch, idx| {
        if (ch == '/' or ch == '\\') start = idx + 1;
    }
    const basename = input_path[start..];
    // Strip .sx extension
    if (std.mem.endsWith(u8, basename, ".sx")) {
        return basename[0 .. basename.len - 3];
    }
    return basename;
}

/// Format the "interpreter bailed during X" message, attaching the IR op
/// and the source location (line:col) when the interpreter captured them.
fn printInterpBailDiag(comp: *const sx.core.Compilation, label: []const u8, err: anyerror) void {
    _ = comp;
    // The comptime VM is the sole evaluator; a bail sets comptime_vm.last_bail_reason.
    if (sx.ir.comptime_vm.last_bail_reason) |reason| {
        std.debug.print("error: {s} failed: {s}: {s}\n", .{ label, @errorName(err), reason });
        return;
    }
    std.debug.print("error: {s} failed: {s}\n", .{ label, @errorName(err) });
}

fn readSource(allocator: std.mem.Allocator, io: std.Io, input_path: []const u8) ![:0]const u8 {
    const source_bytes = std.Io.Dir.readFileAlloc(.cwd(), io, input_path, allocator, .limited(10 * 1024 * 1024)) catch |err| {
        std.debug.print("error: cannot read '{s}': {}\n", .{ input_path, err });
        return error.CompileError;
    };
    return try allocator.dupeZ(u8, source_bytes);
}

fn compilePipeline(allocator: std.mem.Allocator, io: std.Io, input_path: []const u8, target_config: sx.target.TargetConfig, timer: *Timing, stdlib_paths: []const []const u8) !sx.core.Compilation {
    timer.mark();
    const source = try readSource(allocator, io, input_path);
    timer.record("read");

    var comp = sx.core.Compilation.init(allocator, io, input_path, source, target_config, stdlib_paths);
    errdefer comp.deinit();

    timer.mark();
    comp.parse() catch {
        comp.renderDiagnostics();
        return error.CompileError;
    };
    timer.record("parse");

    timer.mark();
    comp.resolveImports() catch {
        comp.renderDiagnostics();
        return error.CompileError;
    };
    timer.record("imports");

    timer.mark();
    comp.generateCode() catch {
        comp.renderDiagnostics();
        return error.CompileError;
    };
    timer.record("codegen");

    comp.renderDiagnostics();
    return comp;
}

fn dumpSir(allocator: std.mem.Allocator, io: std.Io, input_path: []const u8, target_config: sx.target.TargetConfig, stdlib_paths: []const []const u8) !void {
    const source = try readSource(allocator, io, input_path);
    var comp = sx.core.Compilation.init(allocator, io, input_path, source, target_config, stdlib_paths);
    defer comp.deinit();

    comp.parse() catch {
        comp.renderDiagnostics();
        return error.CompileError;
    };
    comp.resolveImports() catch {
        comp.renderDiagnostics();
        return error.CompileError;
    };

    var ir_module = comp.lowerToIR() catch {
        comp.renderDiagnostics();
        return error.CompileError;
    };
    defer ir_module.deinit();
    comp.renderDiagnostics();

    var aw = std.Io.Writer.Allocating.init(allocator);
    sx.ir.printModule(&ir_module, &aw.writer) catch return error.CompileError;
    var result = aw.writer.toArrayList();
    defer result.deinit(allocator);
    // Emit to stdout (fd 1), not stderr: `ir-dump` is a data-emitting command
    // meant to be piped/redirected. Matches `sx ir`'s stdout routing.
    _ = std.c.write(1, result.items.ptr, result.items.len);
}

fn dumpSirBin(allocator: std.mem.Allocator, io: std.Io, input_path: []const u8, target_config: sx.target.TargetConfig, stdlib_paths: []const []const u8) !void {
    const source = try readSource(allocator, io, input_path);
    var comp = sx.core.Compilation.init(allocator, io, input_path, source, target_config, stdlib_paths);
    defer comp.deinit();

    comp.parse() catch {
        comp.renderDiagnostics();
        return error.CompileError;
    };
    comp.resolveImports() catch {
        comp.renderDiagnostics();
        return error.CompileError;
    };

    var ir_module = comp.lowerToIR() catch {
        comp.renderDiagnostics();
        return error.CompileError;
    };
    defer ir_module.deinit();
    comp.renderDiagnostics();

    const bytes = sx.ir.serialize.encodeModule(allocator, &ir_module, .{
        .import_sources = &comp.import_sources,
        .main_file = input_path,
    }) catch return error.CompileError;
    defer allocator.free(bytes);

    if (target_config.output_path) |out_path| {
        const out_file = try std.Io.Dir.createFile(.cwd(), io, out_path, .{});
        defer out_file.close(io);
        try out_file.writeStreamingAll(io, bytes);
    } else {
        var written: usize = 0;
        while (written < bytes.len) {
            const rc = std.c.write(1, bytes[written..].ptr, bytes.len - written);
            if (rc <= 0) return error.CompileError;
            written += @intCast(rc);
        }
    }
}

fn emitIR(allocator: std.mem.Allocator, io: std.Io, input_path: []const u8, target_config: sx.target.TargetConfig, stdlib_paths: []const []const u8) !void {
    var timer = Timing.init(io, false);
    var comp = try compilePipeline(allocator, io, input_path, target_config, &timer, stdlib_paths);
    defer comp.deinit();
    comp.ir_emitter.?.printIR();
}

fn emitAsm(allocator: std.mem.Allocator, io: std.Io, input_path: []const u8, target_config: sx.target.TargetConfig, stdlib_paths: []const []const u8) !void {
    var timer = Timing.init(io, false);
    var comp = try compilePipeline(allocator, io, input_path, target_config, &timer, stdlib_paths);
    defer comp.deinit();
    const asm_path = target_config.output_path orelse blk: {
        const name = deriveOutputName(input_path);
        break :blk try std.fmt.allocPrint(allocator, "{s}.s", .{name});
    };
    const asm_path_z = try allocator.dupeZ(u8, asm_path);
    comp.ir_emitter.?.emitAssembly(asm_path_z.ptr) catch return error.CompileError;
    std.debug.print("emitted: {s}\n", .{asm_path});
}

/// `sx build --compile-only`: writes the object of the program to
/// `object_path` and links nothing. The build driver does not run, so the
/// program's `@onBuild` callback and `@BuildOptions` take no part. The object
/// holds the sx code alone, so a program that compiles C sources is refused.
fn compileObject(allocator: std.mem.Allocator, io: std.Io, input_path: []const u8, object_path: []const u8, target_config: sx.target.TargetConfig, show_timing: bool, stdlib_paths: []const []const u8) !void {
    var timer = Timing.init(io, show_timing);
    var comp = try compilePipeline(allocator, io, input_path, target_config, &timer, stdlib_paths);
    defer comp.deinit();
    for (try comp.collectCImportSources()) |info| {
        if (info.sources.len == 0) continue;
        std.debug.print("error: --compile-only writes the object of the sx code alone, and the program compiles the C source '{s}'\n", .{info.sources[0]});
        return error.CompileError;
    }
    if (std.mem.lastIndexOfScalar(u8, object_path, '/')) |sep| {
        if (sep > 0) std.Io.Dir.createDirPath(.cwd(), io, object_path[0..sep]) catch {};
    }
    const object_path_z = try allocator.dupeZ(u8, object_path);
    timer.mark();
    comp.ir_emitter.?.emitObject(object_path_z.ptr) catch return error.CompileError;
    timer.record("emit");
    timer.printAll();
    std.debug.print("compiled: {s}\n", .{object_path});
}

fn compile(allocator: std.mem.Allocator, io: std.Io, input_path: []const u8, output_path: []const u8, target_config: sx.target.TargetConfig, show_timing: bool, enable_cache: bool, stdlib_paths: []const []const u8) !void {
    var timer = Timing.init(io, show_timing);
    try compileWithTimer(allocator, io, input_path, output_path, target_config, &timer, enable_cache, stdlib_paths);
    timer.printAll();
}

/// Driver-side adapter behind the `@link` build-pipeline primitive. The
/// comptime VM can't link itself (it must not depend on `target`), so it
/// dispatches `@link(...)` through a `BuildHooks` whose `ctx` is one of these. The
/// VM passes the full object list; `target.link` takes (first object, rest), but
/// treats both as plain inputs, so the split is immaterial.
const BuildHooksCtx = struct {
    comp: *sx.core.Compilation,
    obj_path: [:0]const u8,
    tmp_dir: []const u8,
    allocator: std.mem.Allocator,
    io: std.Io,
    base_config: sx.target.TargetConfig,
    has_jni_main: bool,

    /// `@emitObject()` — emit the already verified/optimized module to its object file,
    /// return the path. The sx driver calls this; the compiler does not emit on its own.
    fn emitObject(ctx_opaque: *anyopaque) anyerror![]const u8 {
        const self: *BuildHooksCtx = @ptrCast(@alignCast(ctx_opaque));
        const e = if (self.comp.ir_emitter) |*p| p else return error.NoEmitter;
        try e.emitObject(self.obj_path.ptr);
        return self.obj_path;
    }

    fn link(
        ctx_opaque: *anyopaque,
        objects: []const []const u8,
        output: []const u8,
        libraries: []const []const u8,
        frameworks: []const []const u8,
        flags: []const []const u8,
        target: []const u8,
    ) anyerror!void {
        _ = target; // the triple is already encoded in base_config (CLI-derived).
        const self: *BuildHooksCtx = @ptrCast(@alignCast(ctx_opaque));
        if (objects.len == 0) return error.NoObjects;
        var cfg = self.base_config;
        // The passed `flags` are already the full merged set (`@buildFlags()` returns
        // the merged CLI + `@run` flags), so use them as-is rather than re-unioning.
        cfg.extra_link_flags = flags;
        try sx.target.link(self.allocator, self.io, objects[0], objects[1..], output, libraries, frameworks, cfg, self.has_jni_main, self.tmp_dir);
    }
};

fn compileWithTimer(allocator: std.mem.Allocator, io: std.Io, input_path: []const u8, output_path: []const u8, target_config: sx.target.TargetConfig, timer: *Timing, enable_cache: bool, stdlib_paths: []const []const u8) !void {
    // Read + parse + resolveImports (fast: ~0.5ms)
    timer.mark();
    const source = try readSource(allocator, io, input_path);
    timer.record("read");

    var comp = sx.core.Compilation.init(allocator, io, input_path, source, target_config, stdlib_paths);
    defer comp.deinit();
    comp.drives_build = true;

    timer.mark();
    comp.parse() catch {
        comp.renderDiagnostics();
        return error.CompileError;
    };
    timer.record("parse");

    // Auto-import the stdlib build driver so `defaultPipeline` (+ the build
    // primitives) is always present to drive the build — the program need not
    // import the prelude (e.g. minimal asm tests). A flat import is idempotent if
    // it's already pulled in transitively. BUILD-path only: the JIT `sx run` path
    // emits + executes in-process and never invokes defaultPipeline.
    if (comp.root) |r| {
        const imp = try allocator.create(sx.ast.Node);
        imp.* = .{ .span = r.span, .source_file = input_path, .data = .{ .import_decl = .{ .path = "modules/build.sx", .name = null } } };
        const old_decls = r.data.root.decls;
        const new_decls = try allocator.alloc(*sx.ast.Node, old_decls.len + 1);
        new_decls[0] = imp;
        @memcpy(new_decls[1..], old_decls);
        r.data.root.decls = new_decls;
    }

    timer.mark();
    comp.resolveImports() catch {
        comp.renderDiagnostics();
        return error.CompileError;
    };
    timer.record("imports");

    // Codegen only. There is NO auto-emit / auto-link: the build is driven
    // entirely by the sx `defaultPipeline` (or a user `@run @onBuild(...)`
    // override), invoked after codegen below. `@emitObject` (verify + object
    // emission) and `@link` run as sx-called ACTIONS through the build hooks.
    // The `--cache` object cache does not reach this path: it short-circuits
    // codegen, and the sx build program that runs after codegen may call
    // `@emitObject`, which needs the codegen'd module in memory —
    // `defaultPipeline` always does, an `@onBuild` override drives the build
    // itself and need not. `.sx-cache` here holds only the C-import objects
    // c_import.zig writes.
    _ = enable_cache;
    timer.mark();
    comp.generateCode() catch {
        comp.renderDiagnostics();
        return error.CompileError;
    };
    timer.record("codegen");

    comp.renderDiagnostics();

    _ = try emitAndLinkCompilation(allocator, io, &comp, output_path, target_config, timer, false);
}

/// Write each `@BuildOptions` field that a build flag gives over the value
/// `@run` set. A field whose flag is absent keeps the `@run` value.
fn writeBuildFlags(allocator: std.mem.Allocator, bc: *sx.ir.compiler_hooks.BuildConfig, table: *const sx.ir.TypeTable, cfg: sx.target.TargetConfig) !void {
    if (cfg.bundle_path orelse cfg.apk_path) |v| try bc.setString(allocator, table, "bundlePath", v);
    if (cfg.bundle_id) |v| try bc.setString(allocator, table, "bundleId", v);
    if (cfg.app_version) |v| try bc.setString(allocator, table, "appVersion", v);
    if (cfg.build_number) |v| try bc.setString(allocator, table, "buildNumber", v);
    if (cfg.uses_non_exempt_encryption) |v| try bc.setOptionalBool(allocator, table, "usesNonExemptEncryption", v);
    if (cfg.codesign_identity) |v| try bc.setString(allocator, table, "codesignIdentity", v);
    if (cfg.provisioning_profile) |v| try bc.setString(allocator, table, "provisioningProfile", v);
    if (cfg.manifest_path) |v| try bc.setString(allocator, table, "manifestPath", v);
    if (cfg.keystore_path) |v| try bc.setString(allocator, table, "keystorePath", v);
    if (cfg.linker_script) |v| try bc.setString(allocator, table, "linkerScript", v);
    if (cfg.entry) |v| try bc.setString(allocator, table, "entry", v);
}

/// Emit object(s), compile C imports, and invoke the sx build driver
/// (`defaultPipeline` or `@onBuild`) to link a codegen'd `Compilation` into
/// `output_path`. Returns the resolved final output path.
pub fn emitAndLinkCompilation(
    allocator: std.mem.Allocator,
    io: std.Io,
    comp: *sx.core.Compilation,
    output_path: []const u8,
    target_config: sx.target.TargetConfig,
    timer: *Timing,
    quiet: bool,
) ![]const u8 {
    // Build artifacts live in a directory no other invocation writes, so
    // concurrent builds from one cwd each link their own objects.
    const tmp_root = ".sx-tmp";
    var build_id: u64 = undefined;
    io.random(std.mem.asBytes(&build_id));
    const tmp_dir = try std.fmt.allocPrint(allocator, tmp_root ++ "/build-{x:0>16}", .{build_id});
    try std.Io.Dir.createDirPath(.cwd(), io, tmp_dir);
    defer {
        std.Io.Dir.deleteTree(.cwd(), io, tmp_dir) catch {};
        std.Io.Dir.deleteDir(.cwd(), io, tmp_root) catch {};
    }

    // Read after lowering, which splices each taken module-scope `inline if` /
    // `inline match` / `inline for` group into the root: until then a group's
    // `@library` and `@framework` declarations sit inside its driver.
    const root = comp.resolved_root orelse comp.root orelse return error.CompileError;
    const libs = try extractLibraries(allocator, root);
    var fws = try extractFrameworks(allocator, root);

    // Compile C sources from @import c blocks to .o files
    timer.mark();
    const c_obj_paths = compileCForBuild(allocator, io, comp, tmp_dir) catch {
        std.debug.print("error: C import compilation failed\n", .{});
        return error.CompileError;
    };
    timer.record("c-import");

    // Merge build config (from @run blocks) with CLI config
    var merged_config = target_config;
    const build_flags = comp.getBuildLinkFlags();
    const build_fws = comp.getBuildFrameworks();
    if (build_fws.len > 0) {
        var merged_fws: std.ArrayList([]const u8) = .empty;
        for (fws) |f| try merged_fws.append(allocator, f);
        for (build_fws) |f| try merged_fws.append(allocator, f);
        // Shadow the outer `fws` for the rest of the function by reassignment.
        fws = try merged_fws.toOwnedSlice(allocator);
    }

    if (build_flags.len > 0) {
        var all_flags: std.ArrayList([]const u8) = .empty;
        for (target_config.extra_link_flags) |f| try all_flags.append(allocator, f);
        for (build_flags) |f| try all_flags.append(allocator, f);
        merged_config.extra_link_flags = try all_flags.toOwnedSlice(allocator);
    }
    // Override output path from @run if set (and no explicit -o was given on CLI)
    const final_output = if (target_config.output_path == null)
        (comp.getBuildOutputPath() orelse output_path)
    else
        output_path;

    // Override WASM shell template from @run if set
    if (comp.getBuildWasmShell()) |shell| {
        merged_config.wasm_shell_path = shell;
    }

    if (comp.ir_module) |mod| try writeBuildFlags(allocator, &mod.build_config, &mod.types, target_config);
    merged_config.linker_script = target_config.linker_script orelse comp.getBuildOptionalString("linkerScript");
    merged_config.entry = target_config.entry orelse comp.getBuildOptionalString("entry");

    // Ensure output directory exists
    if (std.mem.lastIndexOfScalar(u8, final_output, '/')) |sep| {
        if (sep > 0) {
            std.Io.Dir.createDirPath(.cwd(), io, final_output[0..sep]) catch {};
        }
    }

    // A kept --emit-obj object must outlive the build directory: the binary's
    // debug map resolves to its link-time path.
    const obj_path = if (target_config.emit_obj)
        try std.fmt.allocPrintSentinel(allocator, "{s}.o", .{final_output}, 0)
    else
        try std.fmt.allocPrintSentinel(allocator, "{s}/main.o", .{tmp_dir}, 0);

    // NO auto-link here — the sx `defaultPipeline` (or a user `@onBuild`
    // override) calls `@link` (and `@emitObject`) as actions through these hooks.
    // The ctx lives on this stack frame so it outlives the callback below.
    var build_ctx = BuildHooksCtx{
        .comp = comp,
        .obj_path = obj_path,
        .tmp_dir = tmp_dir,
        .allocator = allocator,
        .io = io,
        .base_config = merged_config,
        .has_jni_main = for (comp.getJniClassEmissions()) |em| {
            if (em.is_main) break true;
        } else false,
    };
    var build_hooks = sx.ir.compiler_hooks.BuildHooks{
        .ctx = &build_ctx,
        .emit_object = BuildHooksCtx.emitObject,
        .link = BuildHooksCtx.link,
    };

    // The `@BuildOptions` snapshot the post-link callback reads: the build
    // flags, the linked binary's path and the target facts, so the sx bundler
    // has one state to read.
    if (comp.ir_module) |mod| {
        const table = &mod.types;
        const bc = &mod.build_config;
        try bc.setString(allocator, table, "binaryPath", final_output);
        bc.build_hooks = &build_hooks;
        // Target triple + framework lists drive the sx bundler's per-platform
        // branching (iOS device vs simulator vs macOS) and `Frameworks/`
        // embedding. A host build (no `--target`) exposes the HOST triple so the
        // bundler's `isMacos()`/`isIos()`/… predicates resolve; left empty, a
        // host macOS `.app` would get the flat iOS-style layout.
        const triple_str = if (merged_config.triple) |t| std.mem.span(t) else sx.target.defaultTargetTriple();
        try bc.setString(allocator, table, "targetTriple", triple_str);
        try bc.setStrings(allocator, table, "targetFrameworks", fws);
        try bc.setStrings(allocator, table, "targetFrameworkPaths", merged_config.framework_paths);
        // C companion objects / link libraries for the sx driver's
        // `@cObjectPaths()` / `@linkLibraries()` primitives. Slices reference
        // emitAndLinkCompilation locals that outlive the callback.
        bc.c_object_paths = c_obj_paths;
        bc.link_libraries = try linkLibraries(allocator, libs, comp.ir_module.?);
        try bc.setString(allocator, table, "outputPath", final_output);
        bc.merged_link_flags = merged_config.extra_link_flags;
        // sx-defined `@JniClass` decls flow from the compiler's lowering
        // pass — pre-rendered Java sources + the runtime_path for each.
        const jni_decls = comp.getJniClassEmissions();
        if (jni_decls.len > 0) {
            // If the output path was set via `opts.outputPath` in `@run`
            // (not CLI -o), the Java sources were rendered during lowering
            // before we knew the .so basename and they're missing the
            // `static { System.loadLibrary(...); }` block. Inject it now
            // using the final resolved output.
            const lib_name: ?[]const u8 = blk: {
                const base = std.fs.path.basename(final_output);
                if (!std.mem.startsWith(u8, base, "lib")) break :blk null;
                if (!std.mem.endsWith(u8, base, ".so")) break :blk null;
                break :blk base[3 .. base.len - 3];
            };
            const fps = try allocator.alloc([]const u8, jni_decls.len);
            const srcs = try allocator.alloc([]const u8, jni_decls.len);
            const supers = try allocator.alloc([]const u8, jni_decls.len);
            var mains: std.ArrayList([]const u8) = .empty;
            for (jni_decls, 0..) |em, idx| {
                fps[idx] = em.runtime_path;
                srcs[idx] = em.java_source;
                supers[idx] = em.superclass;
                if (lib_name) |ln| srcs[idx] = try sx.ir.jni_java_emit.injectLoadLibrary(allocator, em.java_source, ln);
                if (em.is_main) try mains.append(allocator, em.runtime_path);
            }
            try bc.setStrings(allocator, table, "jniClassRuntimePaths", fps);
            try bc.setStrings(allocator, table, "jniClassJavaSources", srcs);
            try bc.setStrings(allocator, table, "jniClassSuperclasses", supers);
            try bc.setStrings(allocator, table, "jniMainRuntimePaths", mains.items);
        }
    }

    // Post-link build driver. Either the user registered an `@onBuild(cb)`
    // override (bundling is `@run @onBuild(bundleMain);` — bundleMain runs the
    // emit+link core then wraps the `.app`/`.apk`), or we run the stdlib
    // `defaultPipeline` (emit + link; it fails with a precise hint if a bundle was
    // requested via `--bundle`/`--apk` but no bundler was registered). The CLI
    // bundle flags only feed `BuildConfig` (bundle_path/id/…) — there is no Zig
    // bundler shim; bundling is entirely sx-driven. A `false` return fails the build.
    timer.mark();
    if (comp.getPostLinkCallback()) |fid| {
        const ret = comp.invokeByFuncId(fid, comp.getPostLinkTakesOptions()) catch |err| {
            printInterpBailDiag(comp, "post-link callback", err);
            return error.CompileError;
        };
        if (ret.asBool() == false) {
            std.debug.print("error: post-link callback returned false\n", .{});
            return error.CompileError;
        }
    } else {
        // No override → run the force-lowered stdlib `defaultPipeline`.
        const ret_opt = comp.invokeByName("defaultPipeline", true) catch |err| {
            printInterpBailDiag(comp, "default build pipeline", err);
            return error.CompileError;
        };
        if (ret_opt) |ret| {
            if (ret.asBool() == false) {
                std.debug.print("error: default build pipeline returned false\n", .{});
                return error.CompileError;
            }
        } else {
            std.debug.print("error: default build pipeline 'defaultPipeline' not found (is the prelude imported?)\n", .{});
            return error.CompileError;
        }
    }
    timer.record("link");

    // Post-process wasm HTML: inject content hash for cache busting
    if (merged_config.isEmscripten() and std.mem.endsWith(u8, final_output, ".html")) {
        sx.target.postProcessWasmHtml(allocator, io, final_output);
    }

    if (!quiet) {
        std.debug.print("compiled: {s}\n", .{final_output});
        if (target_config.emit_obj) {
            std.debug.print("debug object kept: {s} (DWARF; run lldb/gdb from the project root)\n", .{obj_path});
        }
    }
    return final_output;
}

fn runAOT(allocator: std.mem.Allocator, io: std.Io, input_path: []const u8, target_config: sx.target.TargetConfig, timer: *Timing, enable_cache: bool, stdlib_paths: []const []const u8) !std.process.Child.Term {
    var run_id: u64 = undefined;
    io.random(std.mem.asBytes(&run_id));
    const tmp_bin = if (comptime @import("builtin").os.tag == .windows)
        try std.fmt.allocPrint(allocator, "sx-run-{x:0>16}.exe", .{run_id})
    else
        try std.fmt.allocPrint(allocator, "{s}/sx-run-{x:0>16}", .{ sx.scratch_dir.path(), run_id });
    var aot_cfg = target_config;
    aot_cfg.is_aot = true;
    try compileWithTimer(allocator, io, input_path, tmp_bin, aot_cfg, timer, enable_cache, stdlib_paths);
    defer {
        std.Io.Dir.deleteFile(.cwd(), io, tmp_bin) catch {};
    }

    timer.mark();
    var child = std.process.spawn(io, .{
        .argv = &.{tmp_bin},
    }) catch {
        std.debug.print("error: failed to run program\n", .{});
        return error.CompileError;
    };
    const term = child.wait(io) catch {
        std.debug.print("error: program execution failed\n", .{});
        return error.CompileError;
    };
    timer.record("exec");
    return term;
}

const compiler_hash_seed: u64 = 0x5158_0336;

/// Returns the `NT_GNU_BUILD_ID` descriptor bytes inside an ELF `PT_NOTE` segment.
fn parseElfNoteBuildId(note_bytes: []const u8, note_align: usize, endian: std.builtin.Endian) ?[]const u8 {
    var off: usize = 0;
    while (off + 12 <= note_bytes.len) {
        const namesz = std.mem.readInt(u32, note_bytes[off..][0..4], endian);
        const descsz = std.mem.readInt(u32, note_bytes[off + 4 ..][0..4], endian);
        const ntype = std.mem.readInt(u32, note_bytes[off + 8 ..][0..4], endian);
        const name_start = off + 12;
        if (namesz > note_bytes.len - name_start) break;
        const desc_start = std.mem.alignForward(usize, name_start + namesz, note_align);
        if (desc_start > note_bytes.len) break;
        if (descsz > note_bytes.len - desc_start) break;
        if (ntype == std.elf.NT_GNU_BUILD_ID and namesz == 4 and
            std.mem.eql(u8, note_bytes[name_start..][0..4], "GNU\x00") and descsz > 0)
        {
            return note_bytes[desc_start..][0..descsz];
        }
        const next_off = std.mem.alignForward(usize, desc_start + descsz, note_align);
        if (next_off > note_bytes.len) break;
        off = next_off;
    }
    return null;
}

/// Hashes the Mach-O `LC_UUID` or ELF `NT_GNU_BUILD_ID` from the binary header.
/// Returns null when neither note is present.
fn readBinaryUuidHash(allocator: std.mem.Allocator, io: std.Io, file: std.Io.File) ?u64 {
    const file_len = file.length(io) catch return null;
    var hdr_buf: [@max(@sizeOf(std.macho.mach_header_64), @sizeOf(std.elf.Elf64.Ehdr))]u8 = undefined;
    const hdr_len = file.readPositionalAll(io, &hdr_buf, 0) catch return null;
    const header = hdr_buf[0..hdr_len];

    if (header.len >= @sizeOf(std.macho.mach_header_64)) {
        const mh = std.mem.bytesToValue(std.macho.mach_header_64, header[0..@sizeOf(std.macho.mach_header_64)]);
        if (mh.magic == std.macho.MH_MAGIC_64) {
            const cmds_start: u64 = @sizeOf(std.macho.mach_header_64);
            if (mh.sizeofcmds == 0 or cmds_start > file_len) return null;
            const cmds_len = std.math.cast(usize, @min(@as(u64, mh.sizeofcmds), file_len - cmds_start)) orelse return null;
            const cmds = allocator.alloc(u8, cmds_len) catch return null;
            defer allocator.free(cmds);
            const got = file.readPositionalAll(io, cmds, cmds_start) catch return null;
            const cmd_bytes = cmds[0..got];
            var off: usize = 0;
            var idx: u32 = 0;
            while (idx < mh.ncmds and off + @sizeOf(std.macho.load_command) <= cmd_bytes.len) : (idx += 1) {
                const lc = std.mem.bytesToValue(std.macho.load_command, cmd_bytes[off..][0..@sizeOf(std.macho.load_command)]);
                if (lc.cmdsize < @sizeOf(std.macho.load_command) or lc.cmdsize > cmd_bytes.len - off) break;
                if (lc.cmd == .UUID and lc.cmdsize >= @sizeOf(std.macho.uuid_command)) {
                    const uuid_cmd = std.mem.bytesToValue(std.macho.uuid_command, cmd_bytes[off..][0..@sizeOf(std.macho.uuid_command)]);
                    return std.hash.Wyhash.hash(compiler_hash_seed, &uuid_cmd.uuid);
                }
                off += lc.cmdsize;
            }
            return null;
        }
    }

    if (header.len >= @sizeOf(std.elf.Elf64.Ehdr) and
        std.mem.eql(u8, header[0..4], std.elf.MAGIC) and
        header[std.elf.EI.CLASS] == std.elf.ELFCLASS64)
    {
        const native_endian = @import("builtin").cpu.arch.endian();
        const expected_data: u8 = if (native_endian == .little) std.elf.ELFDATA2LSB else std.elf.ELFDATA2MSB;
        if (header[std.elf.EI.DATA] != expected_data) return null;

        const ehdr = std.mem.bytesToValue(std.elf.Elf64.Ehdr, header[0..@sizeOf(std.elf.Elf64.Ehdr)]);
        if (ehdr.phentsize < @sizeOf(std.elf.Elf64.Phdr) or ehdr.phnum == 0) return null;

        const ph_table_size = @as(u64, ehdr.phnum) * @as(u64, ehdr.phentsize);
        if (ehdr.phoff > file_len or ph_table_size > file_len - ehdr.phoff) return null;
        const ph_table_len = std.math.cast(usize, ph_table_size) orelse return null;
        const ph_table = allocator.alloc(u8, ph_table_len) catch return null;
        defer allocator.free(ph_table);
        const ph_got = file.readPositionalAll(io, ph_table, ehdr.phoff) catch return null;

        for (0..ehdr.phnum) |p_idx| {
            const ph_off = p_idx * @as(usize, ehdr.phentsize);
            if (ph_off + @sizeOf(std.elf.Elf64.Phdr) > ph_got) break;
            const phdr = std.mem.bytesToValue(std.elf.Elf64.Phdr, ph_table[ph_off..][0..@sizeOf(std.elf.Elf64.Phdr)]);
            if (phdr.type != .NOTE or phdr.filesz == 0) continue;
            if (phdr.offset > file_len or phdr.filesz > file_len - phdr.offset) continue;

            const note_len = std.math.cast(usize, phdr.filesz) orelse continue;
            const note_buf = allocator.alloc(u8, note_len) catch continue;
            defer allocator.free(note_buf);
            const got = file.readPositionalAll(io, note_buf, phdr.offset) catch continue;
            const note_align: usize = if (phdr.@"align" == 8) 8 else 4;
            if (parseElfNoteBuildId(note_buf[0..got], note_align, native_endian)) |build_id| {
                return std.hash.Wyhash.hash(compiler_hash_seed, build_id);
            }
        }
    }

    return null;
}

/// Identity hash of the running compiler executable, computed once per process
/// from its Mach-O `LC_UUID` or ELF build-id, falling back to full-file Wyhash.
/// Null when the executable cannot be located or read: the caller treats that
/// as cache-off.
var g_compiler_hash: ?u64 = null;
var g_compiler_hash_computed: bool = false;
pub fn compilerSelfHash(allocator: std.mem.Allocator, io: std.Io) ?u64 {
    if (g_compiler_hash_computed) return g_compiler_hash;
    g_compiler_hash_computed = true;
    const exe_path = sx.imports.selfExePath(allocator) catch return null;
    defer allocator.free(exe_path);
    if (std.Io.Dir.openFile(.cwd(), io, exe_path, .{})) |file| {
        defer file.close(io);
        if (readBinaryUuidHash(allocator, io, file)) |uuid_hash| {
            g_compiler_hash = uuid_hash;
            return uuid_hash;
        }
    } else |_| return null;
    const data = std.Io.Dir.readFileAlloc(.cwd(), io, exe_path, allocator, .limited(512 * 1024 * 1024)) catch return null;
    defer allocator.free(data);
    g_compiler_hash = std.hash.Wyhash.hash(compiler_hash_seed, data);
    return g_compiler_hash;
}

/// The cache entry at `cache_path`, or null when the cache holds none there.
fn loadRunEntry(allocator: std.mem.Allocator, io: std.Io, cache_path: [:0]const u8) ?sx.run_cache.Entry {
    const bytes = std.Io.Dir.readFileAlloc(.cwd(), io, cache_path, allocator, .unlimited) catch return null;
    return sx.run_cache.decode(allocator, bytes) catch null;
}

fn saveRunEntry(allocator: std.mem.Allocator, io: std.Io, cache_path: [:0]const u8, entry: sx.run_cache.Entry) void {
    const data = sx.run_cache.encode(allocator, entry) catch return;
    defer allocator.free(data);
    const dir = std.fs.path.dirname(cache_path) orelse return;
    const tmp = std.fmt.allocPrint(allocator, "{s}/.tmp-run-{d}", .{ dir, std.c.getpid() }) catch return;
    defer allocator.free(tmp);
    std.Io.Dir.createDirPath(.cwd(), io, dir) catch return;
    std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = tmp, .data = data }) catch {
        std.Io.Dir.deleteFile(.cwd(), io, tmp) catch {};
        return;
    };
    std.Io.Dir.rename(.cwd(), tmp, .cwd(), cache_path, io) catch {
        std.Io.Dir.deleteFile(.cwd(), io, tmp) catch {};
    };
}

fn memoryBufferBytes(buf: sx.llvm_api.c.LLVMMemoryBufferRef) []const u8 {
    const start: [*]const u8 = @ptrCast(sx.llvm_api.c.LLVMGetBufferStart(buf));
    return start[0..sx.llvm_api.c.LLVMGetBufferSize(buf)];
}

fn hasTopLevelRun(root: *const sx.ast.Node) bool {
    for (root.data.root.decls) |decl| {
        if (decl.data == .comptime_expr) return true;
    }
    return false;
}

/// Does the program declare a `main` entry point? The JIT (and an AOT
/// binary) entry symbol is a flat function named `main`; this scans the
/// resolved AST for a `fn_decl` named "main", recursing into namespace
/// decls so a `main` brought in behind an aliased import is still found.
/// Used as a pre-JIT guard: the ORC `main` lookup does not
/// reliably surface "no main", so we reject the no-main program here with
/// a clean diagnostic instead of calling a garbage function pointer.
fn hasMainEntry(allocator: std.mem.Allocator, root: *const sx.ast.Node) bool {
    var visited = sx.ast.DeclLists.init(allocator);
    defer visited.deinit();
    const walker = struct {
        fn walk(v: *sx.ast.DeclLists, decls: []const *sx.ast.Node) bool {
            if (!v.enter(decls)) return false;
            for (decls) |d| {
                switch (d.data) {
                    .fn_decl => |fd| {
                        if (std.mem.eql(u8, fd.name, "main")) return true;
                    },
                    .namespace_decl => |ns| {
                        if (walk(v, ns.decls)) return true;
                    },
                    .scope_decl => |scope| {
                        if (walk(v, scope.decls)) return true;
                    },
                    else => {},
                }
            }
            return false;
        }
    };
    return walker.walk(&visited, root.data.root.decls);
}

fn extractLibraries(allocator: std.mem.Allocator, root: *const sx.ast.Node) ![]const []const u8 {
    var libs = std.ArrayList([]const u8).empty;
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();
    var visited = sx.ast.DeclLists.init(allocator);
    defer visited.deinit();
    // Aliased imports lower to namespace_decl nodes and NEST when a
    // namespaced module aliases its own imports, so the walk must recurse —
    // a `@library` at any namespace depth belongs on the link line / in the
    // JIT dlopen list.
    const walker = struct {
        fn walk(l: *std.ArrayList([]const u8), s: *std.StringHashMap(void), v: *sx.ast.DeclLists, a: std.mem.Allocator, decls: []const *sx.ast.Node) !void {
            if (!v.enter(decls)) return;
            for (decls) |d| {
                switch (d.data) {
                    .library_decl => |ld| {
                        // The `compiler` library is the comptime-only internal
                        // surface (welded types / host-call functions), not a
                        // linkable dylib — never dlopen it.
                        if (std.mem.eql(u8, ld.lib_name, sx.ir.compiler_lib.lib_name)) continue;
                        if (s.contains(ld.lib_name)) continue;
                        try s.put(ld.lib_name, {});
                        try l.append(a, ld.lib_name);
                    },
                    .namespace_decl => |ns| try walk(l, s, v, a, ns.decls),
                    .scope_decl => |scope| try walk(l, s, v, a, scope.decls),
                    else => {},
                }
            }
        }
    };
    try walker.walk(&libs, &seen, &visited, allocator, root.data.root.decls);
    return try libs.toOwnedSlice(allocator);
}

/// The program's `@library` names, plus the Objective-C runtime when its
/// generated code calls it.
fn linkLibraries(allocator: std.mem.Allocator, libs: []const []const u8, module: *const sx.ir.Module) ![]const []const u8 {
    const objc = "objc";
    if (!module.calls_objc_runtime) return libs;
    for (libs) |lib| {
        if (std.mem.eql(u8, lib, objc)) return libs;
    }
    return std.mem.concat(allocator, []const u8, &.{ libs, &.{objc} });
}

fn extractFrameworks(allocator: std.mem.Allocator, root: *const sx.ast.Node) ![]const []const u8 {
    var fws = std.ArrayList([]const u8).empty;
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();
    var visited = sx.ast.DeclLists.init(allocator);
    defer visited.deinit();
    // Same nested-namespace recursion as extractLibraries: `@framework`
    // declarations behind multiple aliased imports must still be linked.
    const walker = struct {
        fn walk(l: *std.ArrayList([]const u8), s: *std.StringHashMap(void), v: *sx.ast.DeclLists, a: std.mem.Allocator, decls: []const *sx.ast.Node) !void {
            if (!v.enter(decls)) return;
            for (decls) |d| {
                switch (d.data) {
                    .framework_decl => |fd| {
                        if (s.contains(fd.name)) continue;
                        try s.put(fd.name, {});
                        try l.append(a, fd.name);
                    },
                    .namespace_decl => |ns| try walk(l, s, v, a, ns.decls),
                    .scope_decl => |scope| try walk(l, s, v, a, scope.decls),
                    else => {},
                }
            }
        }
    };
    try walker.walk(&fws, &seen, &visited, allocator, root.data.root.decls);
    return try fws.toOwnedSlice(allocator);
}

/// Loads the framework `name` from the first of the `-F` paths, the system's
/// and the host's framework directories that holds it.
fn loadFramework(allocator: std.mem.Allocator, name: []const u8, user_paths: []const []const u8) void {
    const host_paths = [_][]const u8{ "/System/Library/Frameworks", "/Library/Frameworks" };
    const all_paths = [_][]const []const u8{ user_paths, &host_paths };
    for (&all_paths) |paths| {
        for (paths) |dir| {
            const full = std.fmt.allocPrintSentinel(allocator, "{s}/{s}.framework/{s}", .{ dir, name, name }, 0) catch continue;
            if (std.c.dlopen(full.ptr, .{ .NOW = true }) != null) return;
        }
    }
}

/// Try to dlopen a library by name, searching user paths, host paths, and common naming conventions.
/// Answers the name dlopen succeeded on (full path or bare name), which the
/// JIT takes verbatim as its priority search target for this library.
fn loadLibrary(allocator: std.mem.Allocator, lib_name: []const u8, user_lib_paths: []const []const u8) ?[:0]const u8 {
    const is_macos = comptime @import("builtin").os.tag == .macos;
    const suffixes: []const []const u8 = if (is_macos) &.{ ".dylib", ".so" } else &.{ ".so", ".dylib" };

    // Search paths: user-supplied first, then host defaults
    const search_paths = comptime blk: {
        var paths: []const []const u8 = &.{};
        for (sx.target.host_lib_paths) |p| {
            paths = paths ++ .{p};
        }
        break :blk paths;
    };

    // Try each path with each suffix
    const all_paths = [_][]const []const u8{ user_lib_paths, search_paths };
    for (&all_paths) |paths| {
        for (paths) |dir| {
            for (suffixes) |sfx| {
                const full = std.fmt.allocPrintSentinel(allocator, "{s}/lib{s}{s}", .{ dir, lib_name, sfx }, 0) catch continue;
                if (std.c.dlopen(full.ptr, .{ .NOW = true }) != null) return full;
            }
        }
    }

    // Fallback: bare name (let dlopen search its default paths)
    for (suffixes) |sfx| {
        const bare = std.fmt.allocPrintSentinel(allocator, "lib{s}{s}", .{ lib_name, sfx }, 0) catch continue;
        if (std.c.dlopen(bare.ptr, .{ .NOW = true }) != null) return bare;
    }

    // Versioned-soname fallback (Linux): core system libs are installed ONLY
    // as versioned sonames — e.g. `libc.so.6`, `libssl.so.3`. The unversioned
    // `lib<name>.so` is a dev-only linker SCRIPT (text, not dlopen-able) or
    // absent, so the attempts above fail and we'd otherwise warn about a
    // `libc.dylib` that never exists. Scan the standard + multiarch lib dirs for
    // `lib<name>.so.*` and dlopen the first match. Not a libc special-case; it
    // resolves any versioned soname. (No-op on macOS — unversioned .dylib.)
    // We iterate via std.c.opendir/readdir/closedir (libc, with the platform-
    // correct readdir ABI baked in) rather than std.fs.Dir — the latter is
    // Io-based in zig 0.16 and this resolver runs with no Io handle (cf. the
    // raw readlink in imports.zig for the same constraint).
    if (@import("builtin").os.tag == .linux) {
        const multiarch = @tagName(@import("builtin").cpu.arch) ++ "-linux-gnu";
        const linux_dirs = [_][:0]const u8{
            "/lib/" ++ multiarch, "/usr/lib/" ++ multiarch,
            "/lib",               "/usr/lib",
            "/usr/local/lib",
        };
        const prefix = std.fmt.allocPrint(allocator, "lib{s}.so.", .{lib_name}) catch return null;
        for (linux_dirs) |dir| {
            const dh = std.c.opendir(dir.ptr) orelse continue;
            defer _ = std.c.closedir(dh);
            while (std.c.readdir(dh)) |ent| {
                const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.name)), 0);
                if (!std.mem.startsWith(u8, name, prefix)) continue;
                const full = std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir, name }, 0) catch continue;
                if (std.c.dlopen(full.ptr, .{ .NOW = true }) != null) return full;
            }
        }
    }

    return null;
}

// Simple timing helper — records stage durations and prints a summary table.
pub const Timing = struct {
    const max_entries = 16;

    enabled: bool,
    io: std.Io,
    names: [max_entries][]const u8,
    durations_ns: [max_entries]u64,
    count: usize,
    last: ?std.Io.Timestamp,

    pub fn init(io: std.Io, enabled: bool) Timing {
        return .{
            .enabled = enabled,
            .io = io,
            .names = undefined,
            .durations_ns = undefined,
            .count = 0,
            .last = if (enabled) std.Io.Timestamp.now(io, .awake) else null,
        };
    }

    pub fn mark(self: *Timing) void {
        if (self.enabled) self.last = std.Io.Timestamp.now(self.io, .awake);
    }

    pub fn record(self: *Timing, name: []const u8) void {
        if (!self.enabled) return;
        const now = std.Io.Timestamp.now(self.io, .awake);
        const elapsed_ns: u64 = if (self.last) |prev| @intCast(prev.durationTo(now).nanoseconds) else 0;
        if (self.count < max_entries) {
            self.names[self.count] = name;
            self.durations_ns[self.count] = elapsed_ns;
            self.count += 1;
        }
        self.last = now;
    }

    pub fn printAll(self: *const Timing) void {
        if (!self.enabled or self.count == 0) return;
        var total_ns: u64 = 0;
        for (self.durations_ns[0..self.count]) |d| total_ns += d;

        std.debug.print("\n--- timing ---\n", .{});
        for (0..self.count) |idx| {
            const ms = @as(f64, @floatFromInt(self.durations_ns[idx])) / 1_000_000.0;
            std.debug.print("  {s:<10} {d:>7.1} ms\n", .{ self.names[idx], ms });
        }
        const total_ms = @as(f64, @floatFromInt(total_ns)) / 1_000_000.0;
        std.debug.print("  {s:<10} {d:>7.1} ms\n", .{ "total", total_ms });
    }
};
