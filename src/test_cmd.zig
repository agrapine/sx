const std = @import("std");
const sx = @import("sx");
const main = @import("main.zig");

const TestOpts = struct {
    shallow: bool = false,
    filters: std.ArrayList([]const u8) = .empty,
    excludes: std.ArrayList([]const u8) = .empty,
    exact: bool = false,
    list_only: bool = false,
    jobs: ?[]const u8 = null,
    timeout: ?[]const u8 = null,
    fail_fast: bool = false,
    update_goldens: bool = false,
    verbose: bool = false,
    nocapture: bool = false,
    direct: bool = false,
    no_run: bool = false,
    no_cache: bool = false,
    show_timing: bool = false,
    allow_empty: bool = false,
    slowest: ?[]const u8 = null,
    explicit_opt: bool = false,
    progress_interval_s: i64 = 30,
    extra_args: std.ArrayList([]const u8) = .empty,
    /// Set in the `sx test` of one package that a `sx test` of several
    /// packages started: the file it writes its `PackageResult` to.
    package_result: ?[]const u8 = null,
    /// The flags of the command, for the `sx test` of each package.
    package_flags: std.ArrayList([]const u8) = .empty,
};

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    raw_args: []const []const u8,
    stdlib_paths: []const []const u8,
) !void {
    var opts = TestOpts{};
    var target_config = sx.target.TargetConfig{};
    var lib_paths = std.ArrayList([]const u8).empty;
    var framework_paths = std.ArrayList([]const u8).empty;
    var link_flags = std.ArrayList([]const u8).empty;
    var input_paths = std.ArrayList([]const u8).empty;

    var i: usize = 0;
    var after_dashdash = false;
    while (i < raw_args.len) : (i += 1) {
        const arg = raw_args[i];
        const flag_start = i;
        if (after_dashdash) {
            try opts.extra_args.append(allocator, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            after_dashdash = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--package-result")) {
            i += 1;
            if (i >= raw_args.len) {
                std.debug.print("error: --package-result requires a path\n", .{});
                return error.CompileError;
            }
            opts.package_result = raw_args[i];
            continue;
        }
        if (std.mem.eql(u8, arg, "--shallow")) {
            opts.shallow = true;
        } else if (std.mem.eql(u8, arg, "--filter")) {
            i += 1;
            if (i >= raw_args.len) {
                std.debug.print("error: --filter requires a pattern\n", .{});
                return error.CompileError;
            }
            try opts.filters.append(allocator, raw_args[i]);
        } else if (std.mem.eql(u8, arg, "--exclude")) {
            i += 1;
            if (i >= raw_args.len) {
                std.debug.print("error: --exclude requires a pattern\n", .{});
                return error.CompileError;
            }
            try opts.excludes.append(allocator, raw_args[i]);
        } else if (std.mem.eql(u8, arg, "--exact")) {
            opts.exact = true;
        } else if (std.mem.eql(u8, arg, "--list")) {
            opts.list_only = true;
        } else if (std.mem.eql(u8, arg, "--jobs")) {
            i += 1;
            if (i >= raw_args.len) {
                std.debug.print("error: --jobs requires a positive integer\n", .{});
                return error.CompileError;
            }
            const parsed = std.fmt.parseInt(i64, raw_args[i], 10) catch 0;
            if (parsed <= 0) {
                std.debug.print("error: --jobs requires a positive integer, got '{s}'\n", .{raw_args[i]});
                return error.CompileError;
            }
            opts.jobs = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--timeout")) {
            i += 1;
            if (i >= raw_args.len) {
                std.debug.print("error: --timeout requires a positive integer (seconds)\n", .{});
                return error.CompileError;
            }
            const parsed = std.fmt.parseInt(i64, raw_args[i], 10) catch 0;
            if (parsed <= 0) {
                std.debug.print("error: --timeout requires a positive integer (seconds), got '{s}'\n", .{raw_args[i]});
                return error.CompileError;
            }
            opts.timeout = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--progress-interval")) {
            i += 1;
            if (i >= raw_args.len) {
                std.debug.print("error: --progress-interval requires a positive integer (seconds)\n", .{});
                return error.CompileError;
            }
            opts.progress_interval_s = positiveInt(raw_args[i]) orelse {
                std.debug.print("error: --progress-interval requires a positive integer (seconds), got '{s}'\n", .{raw_args[i]});
                return error.CompileError;
            };
        } else if (std.mem.eql(u8, arg, "--fail-fast")) {
            opts.fail_fast = true;
        } else if (std.mem.eql(u8, arg, "--allow-empty")) {
            opts.allow_empty = true;
        } else if (std.mem.eql(u8, arg, "--slowest")) {
            opts.slowest = "10";
            if (i + 1 < raw_args.len) {
                if (std.fmt.parseInt(i64, raw_args[i + 1], 10)) |count| {
                    if (count <= 0) {
                        std.debug.print("error: --slowest requires a positive integer, got '{s}'\n", .{raw_args[i + 1]});
                        return error.CompileError;
                    }
                    i += 1;
                    opts.slowest = raw_args[i];
                } else |_| {}
            }
        } else if (std.mem.eql(u8, arg, "--update-goldens")) {
            opts.update_goldens = true;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            opts.verbose = true;
        } else if (std.mem.eql(u8, arg, "--nocapture")) {
            opts.nocapture = true;
        } else if (std.mem.eql(u8, arg, "--direct")) {
            opts.direct = true;
        } else if (std.mem.eql(u8, arg, "--no-run")) {
            opts.no_run = true;
        } else if (std.mem.eql(u8, arg, "--no-cache")) {
            opts.no_cache = true;
        } else if (std.mem.eql(u8, arg, "--cache")) {
            opts.no_cache = false;
        } else if (std.mem.eql(u8, arg, "--time")) {
            opts.show_timing = true;
        } else if (std.mem.eql(u8, arg, "--emit-obj")) {
            target_config.emit_obj = true;
        } else if (std.mem.eql(u8, arg, "--opt")) {
            i += 1;
            if (i >= raw_args.len) {
                std.debug.print("error: --opt requires a value\n", .{});
                return error.CompileError;
            }
            target_config.opt_level = main.parseOptLevel(raw_args[i]) orelse {
                std.debug.print("error: invalid --opt value '{s}' (expected: none/0, less/1, default/2, aggressive/3)\n", .{raw_args[i]});
                return error.CompileError;
            };
            opts.explicit_opt = true;
        } else if (std.mem.eql(u8, arg, "--target")) {
            i += 1;
            if (i >= raw_args.len) {
                std.debug.print("error: --target requires a value\n", .{});
                return error.CompileError;
            }
            try sx.target.setTarget(&target_config, allocator, raw_args[i]);
        } else if (std.mem.eql(u8, arg, "--cpu")) {
            i += 1;
            if (i >= raw_args.len) {
                std.debug.print("error: --cpu requires a value\n", .{});
                return error.CompileError;
            }
            target_config.cpu = (try allocator.dupeZ(u8, raw_args[i])).ptr;
        } else if (std.mem.eql(u8, arg, "-o")) {
            i += 1;
            if (i >= raw_args.len) {
                std.debug.print("error: -o requires a value\n", .{});
                return error.CompileError;
            }
            target_config.output_path = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--linker")) {
            i += 1;
            if (i >= raw_args.len) {
                std.debug.print("error: --linker requires a value\n", .{});
                return error.CompileError;
            }
            target_config.linker = raw_args[i];
        } else if (std.mem.eql(u8, arg, "--self-contained")) {
            target_config.self_contained = .on;
        } else if (std.mem.eql(u8, arg, "--no-self-contained")) {
            target_config.self_contained = .off;
        } else if (std.mem.eql(u8, arg, "--sysroot")) {
            i += 1;
            if (i >= raw_args.len) {
                std.debug.print("error: --sysroot requires a value\n", .{});
                return error.CompileError;
            }
            target_config.setSysroot(io, raw_args[i]) catch {
                std.debug.print("error: --sysroot '{s}' is not a directory\n", .{raw_args[i]});
                return error.CompileError;
            };
        } else if (std.mem.startsWith(u8, arg, "-L")) {
            if (arg.len > 2) {
                try lib_paths.append(allocator, arg[2..]);
            } else {
                i += 1;
                if (i >= raw_args.len) {
                    std.debug.print("error: -L requires a value\n", .{});
                    return error.CompileError;
                }
                try lib_paths.append(allocator, raw_args[i]);
            }
        } else if (std.mem.startsWith(u8, arg, "-F")) {
            if (arg.len > 2) {
                try framework_paths.append(allocator, arg[2..]);
            } else {
                i += 1;
                if (i >= raw_args.len) {
                    std.debug.print("error: -F requires a value\n", .{});
                    return error.CompileError;
                }
                try framework_paths.append(allocator, raw_args[i]);
            }
        } else if (std.mem.eql(u8, arg, "--lflags")) {
            i += 1;
            if (i >= raw_args.len) {
                std.debug.print("error: --lflags requires a value\n", .{});
                return error.CompileError;
            }
            try link_flags.append(allocator, raw_args[i]);
        } else if (try main.codegenFlag(&target_config, allocator, raw_args, &i)) {} else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printTestUsage();
            return;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            // Support `path.sx::pattern` shorthand (split on first `::`).
            if (std.mem.indexOf(u8, arg, "::")) |sep| {
                const lhs = arg[0..sep];
                const rhs = arg[sep + 2 ..];
                if (lhs.len > 0 and rhs.len > 0) {
                    try input_paths.append(allocator, lhs);
                    try opts.filters.append(allocator, rhs);
                    try opts.package_flags.appendSlice(allocator, &.{ "--filter", rhs });
                    continue;
                }
            }
            try input_paths.append(allocator, arg);
            continue;
        } else {
            std.debug.print("error: unknown flag '{s}'\n", .{arg});
            return error.CompileError;
        }
        try opts.package_flags.appendSlice(allocator, raw_args[flag_start .. i + 1]);
    }

    target_config.is_aot = true;
    target_config.is_test = true;
    // Fast compiles + error traces by default unless the user asked for --opt.
    if (!opts.explicit_opt) target_config.opt_level = .none;
    target_config.lib_paths = try lib_paths.toOwnedSlice(allocator);
    target_config.framework_paths = try framework_paths.toOwnedSlice(allocator);
    target_config.extra_link_flags = try link_flags.toOwnedSlice(allocator);
    try main.resolveCpu(allocator, &target_config);
    try main.checkCodeModel(target_config);

    if (target_config.isIOS() and target_config.sysroot == null) {
        const sdk_name: []const u8 = if (target_config.isIOSSimulator()) "iphonesimulator" else "iphoneos";
        target_config.sysroot = sx.target.discoverAppleSdk(allocator, io, sdk_name) catch null;
    }
    if (target_config.isAndroid() and target_config.sysroot == null) {
        target_config.sysroot = sx.target.discoverAndroidNdk(allocator, io) catch null;
    }

    if (input_paths.items.len == 0) {
        try input_paths.append(allocator, ".");
    }

    var timer = main.Timing.init(io, opts.show_timing);
    timer.mark();

    // 1. Discover .sx files and pre-scan for `@test`.
    const discovered = try discoverTestFiles(allocator, io, input_paths.items, opts.shallow);
    timer.record("discover");

    if (discovered.files.len == 0) {
        if (opts.filters.items.len > 0 and !opts.allow_empty) {
            printNoTestMatches(opts.filters.items);
            std.process.exit(1);
        }
        if (!opts.list_only) {
            writeStderr("0 passed (0.0ms)\n");
        }
        timer.printAll();
        return;
    }

    if (opts.package_result == null and target_config.output_path == null and !target_config.emit_obj and !opts.no_run) {
        const packages = try groupPackages(allocator, discovered.files);
        if (packages.len > 1) {
            if (try runPackages(allocator, io, packages, &opts, &timer)) std.process.exit(1);
            return;
        }
    }

    // 2. Synthesize bundled root importing `test_runner.sx`, `build.sx`, and
    //    every targeted file behind a private alias so shared stdlib compiles
    //    once and top-level declarations / `main`s stay isolated.
    const synth_src = try synthesizeTestRoot(allocator, discovered.files);
    const root_path = ".sx-test-root.sx";

    var comp = sx.core.Compilation.init(allocator, io, root_path, synth_src, target_config, stdlib_paths);
    defer comp.deinit();
    comp.drives_build = true;
    comp.test_target_files = discovered.files;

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

    // 3. Binary cache key (excludes runtime flags so changing --filter,
    //    --verbose, --update-goldens, etc. hits the cached AOT binary).
    const use_cache = !opts.no_cache and target_config.output_path == null and !target_config.emit_obj and !opts.no_run;
    const self_hash: ?u64 = if (use_cache) main.compilerSelfHash(allocator, io) else null;
    const test_key: ?u64 = if (self_hash) |h| key: {
        const c_files = try sx.c_import.cFilesKey(allocator, io, try comp.linkableCUnits(), .headers_and_sources);
        break :key computeTestCacheKey(synth_src, &comp.import_sources, c_files, target_config, h);
    } else null;
    const cache_bin: ?[:0]const u8 = if (test_key) |key| try sx.cache_dir.compilerEntryPath(allocator, io, self_hash.?, key, "test") else null;
    const binary_cached = if (cache_bin) |p| fileExists(io, p) else false;
    if (binary_cached) sx.cache_dir.markUsed(io, cache_bin.?);
    // A run whose compile-time tests all passed records them, and a later run
    // of the same program with the same selection takes the record in place
    // of lowering the program to run them again. A selection of runtime tests
    // takes it only with the binary in the cache. A verbose run prints each
    // test, so it runs them.
    const comptime_record_path: ?[:0]const u8 = if (test_key != null and discovered.has_comptime_stage and !opts.verbose and !opts.nocapture)
        try sx.cache_dir.compilerEntryPath(allocator, io, self_hash.?, comptimeRecordKey(test_key.?, &opts), "test-comptime")
    else
        null;
    const comptime_record: ?ComptimeRecord = if (comptime_record_path != null and !opts.list_only) record: {
        const record = readComptimeRecord(allocator, io, comptime_record_path.?) orelse break :record null;
        break :record if (binary_cached or record.runtime_selected == 0) record else null;
    } else null;
    const comptime_only_recorded = if (comptime_record) |record| record.runtime_selected == 0 else false;
    if (opts.show_timing) {
        const lookup: []const u8 = if (opts.no_cache)
            "off (--no-cache)"
        else if (target_config.output_path != null)
            "off (-o names the binary)"
        else if (target_config.emit_obj)
            "off (--emit-obj)"
        else if (opts.no_run)
            "off (--no-run)"
        else if (self_hash == null)
            "off (the compiler hash is unavailable)"
        else if (binary_cached or comptime_only_recorded)
            "hit"
        else
            "miss";
        std.debug.print("cache: {s}\n", .{lookup});
    }

    const target_summary = try formatTargetSummary(allocator, discovered.files);
    const is_tty = std.c.isatty(2) == 1;
    const show_status = !opts.list_only and !opts.no_run;
    const compile_start = std.Io.Timestamp.now(io, .awake);
    var compile_line_live = false;
    var compile_progress: ?CompileProgress = null;
    defer stopCompileProgress(allocator, io, &compile_progress);

    if (show_status) {
        if ((binary_cached and !discovered.has_comptime_stage) or comptime_only_recorded) {
            printPhaseHeader(allocator, .cached, target_summary, null, null);
        } else if (is_tty) {
            printCompilingLive(allocator, target_summary);
            compile_line_live = true;
        } else {
            compile_progress = try CompileProgress.start(allocator, io, target_summary, compile_start, opts.progress_interval_s);
        }
    }

    // 4. Lower (when comptime-stage tests are present) and build/cache the AOT
    //    binary BEFORE executing tests so compilation finishes cleanly once and
    //    the user immediately sees `Compiled ...` followed by `Testing ...`.
    var ir_mod_opt: ?*sx.ir.Module = null;
    var comptime_selected: usize = 0;
    var runtime_selected: usize = 0;

    if (comptime_record) |record| {
        comptime_selected = record.comptime_selected;
        runtime_selected = record.runtime_selected;
        if (comptime_selected + runtime_selected == 0 and opts.filters.items.len > 0 and !opts.allow_empty) {
            clearTransientLine(compile_line_live);
            stopCompileProgress(allocator, io, &compile_progress);
            printNoTestMatches(opts.filters.items);
            std.process.exit(1);
        }
    } else if (discovered.has_comptime_stage and !opts.list_only and !opts.no_run) {
        timer.mark();
        const ir_mod = comp.lowerOnly() catch {
            clearTransientLine(compile_line_live);
            stopCompileProgress(allocator, io, &compile_progress);
            comp.renderDiagnostics();
            return error.CompileError;
        };
        timer.record("lower");
        ir_mod_opt = ir_mod;

        for (ir_mod.compiled_tests.items) |ct| {
            if (!compiledTestSelected(allocator, &ct, &opts)) continue;
            if (ct.stage != .runtime) comptime_selected += 1;
            if (ct.stage != .comptime_) runtime_selected += 1;
        }
        if (comptime_selected + runtime_selected == 0 and opts.filters.items.len > 0 and !opts.allow_empty) {
            clearTransientLine(compile_line_live);
            stopCompileProgress(allocator, io, &compile_progress);
            printNoTestMatches(opts.filters.items);
            std.process.exit(1);
        }
    }

    const need_runtime_binary = opts.list_only or opts.no_run or !discovered.has_comptime_stage or runtime_selected > 0;

    var cleanup_tmp_bin: ?[]const u8 = null;
    defer if (cleanup_tmp_bin) |p| {
        std.Io.Dir.deleteFile(.cwd(), io, p) catch {};
    };

    var bin_path_opt: ?[]const u8 = null;
    if (need_runtime_binary) {
        if (binary_cached) {
            timer.mark();
            timer.record("cache");
            bin_path_opt = cache_bin.?;
            if (show_status and discovered.has_comptime_stage) {
                clearTransientLine(compile_line_live);
                compile_line_live = false;
                stopCompileProgress(allocator, io, &compile_progress);
                const compile_ns: i64 = @intCast(@max(0, compile_start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds));
                printPhaseHeader(allocator, .compiled, target_summary, compile_ns, "binary cached");
            }
        } else {
            timer.mark();
            comp.generateCode() catch {
                clearTransientLine(compile_line_live);
                stopCompileProgress(allocator, io, &compile_progress);
                comp.renderDiagnostics();
                return error.CompileError;
            };
            timer.record("codegen");

            clearTransientLine(compile_line_live);
            compile_line_live = false;
            comp.renderDiagnostics();

            const can_cache = cache_bin != null and !comp.diagnostics.hasWarnings() and !comp.ir_emitter.?.warned and !comp.ir_module.?.comptime_host_effects;
            if (opts.show_timing and cache_bin != null and !can_cache) {
                const why: []const u8 = if (comp.ir_module.?.comptime_host_effects)
                    "a compile-time step reached the host"
                else
                    "the compile gave a warning";
                std.debug.print("cache: the binary is not stored: {s}\n", .{why});
            }
            const link_target: []const u8 = if (target_config.output_path) |out|
                out
            else if (opts.no_run)
                "sx_test_bin"
            else if (can_cache) cache_stage: {
                const dir = std.fs.path.dirname(cache_bin.?).?;
                std.Io.Dir.createDirPath(.cwd(), io, dir) catch {};
                break :cache_stage try std.fmt.allocPrint(allocator, "{s}/.tmp-test-{d}", .{ dir, std.c.getpid() });
            } else tmp_bin: {
                const p = if (opts.package_result) |result_path|
                    try std.fmt.allocPrint(allocator, "{s}.bin", .{result_path})
                else p: {
                    var rand_id: u64 = undefined;
                    io.random(std.mem.asBytes(&rand_id));
                    std.Io.Dir.createDirPath(.cwd(), io, ".sx-tmp") catch {};
                    break :p try std.fmt.allocPrint(allocator, ".sx-tmp/sx-test-{x:0>16}", .{rand_id});
                };
                cleanup_tmp_bin = p;
                break :tmp_bin p;
            };

            const built_path = try main.emitAndLinkCompilation(
                allocator,
                io,
                &comp,
                link_target,
                target_config,
                &timer,
                !opts.no_run,
            );

            if (can_cache and target_config.output_path == null and !opts.no_run) {
                std.Io.Dir.rename(.cwd(), built_path, .cwd(), cache_bin.?, io) catch {
                    cleanup_tmp_bin = built_path;
                    bin_path_opt = built_path;
                };
                if (bin_path_opt == null) bin_path_opt = cache_bin.?;
            } else {
                bin_path_opt = built_path;
            }

            stopCompileProgress(allocator, io, &compile_progress);
            if (show_status) {
                const compile_ns: i64 = @intCast(@max(0, compile_start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds));
                printPhaseHeader(allocator, .compiled, target_summary, compile_ns, null);
            }
        }
    } else if (show_status and !comptime_only_recorded) {
        clearTransientLine(compile_line_live);
        compile_line_live = false;
        stopCompileProgress(allocator, io, &compile_progress);
        comp.renderDiagnostics();
        const compile_ns: i64 = @intCast(@max(0, compile_start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds));
        printPhaseHeader(allocator, .compiled, target_summary, compile_ns, "comptime only");
    }

    if (opts.no_run) {
        timer.printAll();
        return;
    }

    // 5. Execute comptime-stage tests (`stage = .comptime` / `.both`).
    var comptime_passed: i64 = 0;
    var comptime_failed: i64 = 0;
    var comptime_skipped: i64 = 0;
    var comptime_dur_ns: i64 = 0;
    var comptime_failed_indices = std.ArrayList(usize).empty;
    var header_printed = false;

    if (comptime_record) |record| {
        comptime_passed = record.passed;
        comptime_skipped = record.skipped;
        if (show_status) {
            printTestingHeader(allocator, comptime_selected, runtime_selected, discovered.files.len);
            header_printed = true;
        }
        if (runtime_selected == 0) {
            printComptimeSummary(allocator, comptime_passed, comptime_failed, comptime_skipped, 0);
            timer.printAll();
            if (opts.package_result) |path| {
                return writePackageResult(allocator, io, path, .{ .comptime_counts = .{ comptime_passed, comptime_failed, comptime_skipped } });
            }
            return;
        }
    } else if (ir_mod_opt) |ir_mod| {
        if (show_status) {
            printTestingHeader(allocator, comptime_selected, runtime_selected, discovered.files.len);
            header_printed = true;
        }
        timer.mark();
        const ct_start = std.Io.Timestamp.now(io, .awake);
        var ct_done: usize = 0;
        var ct_live = false;
        for (ir_mod.compiled_tests.items, 0..) |ct, ct_idx| {
            const selected = compiledTestSelected(allocator, &ct, &opts);
            if (!selected or ct.stage == .runtime) continue;
            if (opts.fail_fast and comptime_failed > 0) break;

            if (is_tty and !opts.nocapture and comptime_selected > 0) {
                printComptimeLive(allocator, ct_done, comptime_selected, &ct);
                ct_live = true;
            }
            ct_done += 1;

            if (ct.skip) |reason| {
                comptime_skipped += 1;
                if (opts.verbose) {
                    clearTransientLine(ct_live);
                    ct_live = false;
                    printComptimeOutcome(allocator, &ct, .skipped, 0, reason, "");
                }
                continue;
            }

            var cap_buf = std.ArrayList(u8).empty;
            defer cap_buf.deinit(allocator);
            const t0 = std.Io.Timestamp.now(io, .awake);
            const eval = sx.ir.comptime_vm.runTestFunc(allocator, ir_mod, ct.thunk_fid, &comp.import_sources, &cap_buf);
            defer eval.destroy();
            const dur_ns: i64 = @intCast(@max(0, t0.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds));

            if (eval.completed()) |val| {
                const rc = val.asInt() orelse 1;
                if (rc == 0) {
                    comptime_passed += 1;
                    if (opts.verbose) {
                        clearTransientLine(ct_live);
                        ct_live = false;
                        printComptimeOutcome(allocator, &ct, .passed, dur_ns, "", cap_buf.items);
                    }
                } else if (rc == 2) {
                    comptime_skipped += 1;
                    if (opts.verbose) {
                        clearTransientLine(ct_live);
                        ct_live = false;
                        printComptimeOutcome(allocator, &ct, .skipped, dur_ns, "", cap_buf.items);
                    }
                } else {
                    comptime_failed += 1;
                    try comptime_failed_indices.append(allocator, ct_idx);
                    clearTransientLine(ct_live);
                    ct_live = false;
                    printComptimeOutcome(allocator, &ct, .failed, dur_ns, "", cap_buf.items);
                }
            } else {
                comptime_failed += 1;
                try comptime_failed_indices.append(allocator, ct_idx);
                clearTransientLine(ct_live);
                ct_live = false;
                const reason = sx.ir.comptime_vm.last_bail_reason orelse "comptime VM aborted";
                printComptimeOutcome(allocator, &ct, .failed, dur_ns, reason, cap_buf.items);
            }
        }
        clearTransientLine(ct_live);
        comptime_dur_ns = @intCast(@max(0, ct_start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds));
        if (comptime_record_path) |path| {
            if (comptime_failed == 0 and !ir_mod.comptime_host_effects) writeComptimeRecord(allocator, io, path, .{
                .comptime_selected = comptime_selected,
                .runtime_selected = runtime_selected,
                .passed = comptime_passed,
                .skipped = comptime_skipped,
            });
        }
        timer.record("comptime");

        if (runtime_selected == 0) {
            printComptimeSummary(allocator, comptime_passed, comptime_failed, comptime_skipped, comptime_dur_ns);
            timer.printAll();
            if (opts.package_result) |path| {
                return writePackageResult(allocator, io, path, .{ .comptime_counts = .{ comptime_passed, comptime_failed, comptime_skipped } });
            }
            if (comptime_failed > 0) std.process.exit(1);
            return;
        }
    }

    const bin_path = bin_path_opt orelse return error.CompileError;

    // 6. Execute the standalone AOT test binary, forwarding runtime flags.
    var package_args = std.ArrayList([]const u8).empty;
    if (header_printed) try package_args.append(allocator, "--header-printed");
    if (comptime_passed > 0 or comptime_failed > 0 or comptime_skipped > 0) {
        try package_args.append(allocator, "--comptime-summary");
        try package_args.append(allocator, try std.fmt.allocPrint(allocator, "{d}:{d}:{d}", .{ comptime_passed, comptime_failed, comptime_skipped }));
    }
    for (comptime_failed_indices.items) |ct_idx| {
        try package_args.append(allocator, "--comptime-failed");
        try package_args.append(allocator, try std.fmt.allocPrint(allocator, "{d}", .{ct_idx}));
    }
    if (opts.package_result) |path| {
        const temporary = if (cleanup_tmp_bin) |p| std.mem.eql(u8, p, bin_path) else false;
        if (temporary) cleanup_tmp_bin = null;
        timer.printAll();
        return writePackageResult(allocator, io, path, .{ .binary = .{ .path = bin_path, .temporary = temporary, .args = package_args.items } });
    }

    var argv = std.ArrayList([]const u8).empty;
    try argv.append(allocator, bin_path);
    try appendRuntimeArgs(allocator, &argv, &opts);
    try argv.appendSlice(allocator, package_args.items);
    if (opts.extra_args.items.len > 0) {
        try argv.append(allocator, "--");
        for (opts.extra_args.items) |a| try argv.append(allocator, a);
    }

    timer.mark();
    var child = std.process.spawn(io, .{
        .argv = argv.items,
    }) catch {
        std.debug.print("error: failed to launch test binary '{s}'\n", .{bin_path});
        return error.CompileError;
    };
    const term = child.wait(io) catch {
        std.debug.print("error: test binary execution failed\n", .{});
        return error.CompileError;
    };
    timer.record("exec");
    timer.printAll();

    switch (term) {
        .exited => |code| if (code != 0) std.process.exit(code),
        .signal, .stopped => |sig| {
            std.debug.print("error: the test binary {s} on signal {s} ({d})\n", .{
                if (term == .signal) "ended" else "stopped",
                std.enums.tagName(std.posix.SIG, sig) orelse "unknown",
                @intFromEnum(sig),
            });
            std.process.exit(1);
        },
        .unknown => std.process.exit(1),
    }
}

/// The runtime flags of `opts` for a test binary.
fn appendRuntimeArgs(allocator: std.mem.Allocator, argv: *std.ArrayList([]const u8), opts: *const TestOpts) !void {
    for (opts.filters.items) |f| {
        try argv.append(allocator, "--filter");
        try argv.append(allocator, f);
    }
    for (opts.excludes.items) |e| {
        try argv.append(allocator, "--exclude");
        try argv.append(allocator, e);
    }
    if (opts.exact) try argv.append(allocator, "--exact");
    if (opts.list_only) try argv.append(allocator, "--list");
    if (opts.jobs) |j| {
        try argv.append(allocator, "--jobs");
        try argv.append(allocator, j);
    }
    if (opts.timeout) |t| {
        try argv.append(allocator, "--timeout");
        try argv.append(allocator, t);
    }
    if (opts.fail_fast) try argv.append(allocator, "--fail-fast");
    if (opts.update_goldens) try argv.append(allocator, "--update-goldens");
    if (opts.verbose) try argv.append(allocator, "--verbose");
    if (opts.nocapture) try argv.append(allocator, "--nocapture");
    if (opts.direct) try argv.append(allocator, "--direct");
    if (opts.allow_empty) try argv.append(allocator, "--allow-empty");
    if (opts.slowest) |n| try argv.appendSlice(allocator, &.{ "--slowest", n });
    try argv.appendSlice(allocator, &.{ "--progress-interval", try std.fmt.allocPrint(allocator, "{d}", .{opts.progress_interval_s}) });
}

/// The test files of one directory. A `sx test` of files in several
/// directories compiles the files of each directory into a test binary of
/// their own, each under its own cache key.
const Package = struct {
    dir: []const u8,
    files: []const []const u8,
};

fn groupPackages(allocator: std.mem.Allocator, files: []const []const u8) ![]const Package {
    var by_dir: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty;
    for (files) |file| {
        const entry = try by_dir.getOrPut(allocator, std.fs.path.dirname(file) orelse ".");
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(allocator, file);
    }
    const packages = try allocator.alloc(Package, by_dir.count());
    for (by_dir.keys(), by_dir.values(), packages) |dir, list, *package| package.* = .{ .dir = dir, .files = list.items };
    std.mem.sort(Package, packages, {}, struct {
        fn lessThan(_: void, a: Package, b: Package) bool {
            return std.mem.lessThan(u8, a.dir, b.dir);
        }
    }.lessThan);
    return packages;
}

/// What the `sx test` of one package (`--package-result <path>`) writes for
/// the `sx test` that started it.
const PackageResult = union(enum) {
    binary: struct {
        path: []const u8,
        /// The binary is no cache entry: the starting `sx test` deletes it
        /// after it ran.
        temporary: bool,
        /// The arguments of the binary besides the runtime flags of the command.
        args: []const []const u8,
    },
    /// The package ran its compile-time tests and needs no binary: passed,
    /// failed, skipped.
    comptime_counts: [3]i64,
};

/// One line per field. A binary gives `binary`, the path, `temporary` or
/// `kept`, then each argument. Compile-time counts give `comptime` and the
/// three counts.
fn writePackageResult(allocator: std.mem.Allocator, io: std.Io, path: []const u8, result: PackageResult) !void {
    var text: std.ArrayList(u8) = .empty;
    switch (result) {
        .binary => |bin| {
            try text.print(allocator, "binary\n{s}\n{s}\n", .{ bin.path, if (bin.temporary) "temporary" else "kept" });
            for (bin.args) |arg| try text.print(allocator, "{s}\n", .{arg});
        },
        .comptime_counts => |counts| try text.print(allocator, "comptime\n{d} {d} {d}\n", .{ counts[0], counts[1], counts[2] }),
    }
    try std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = path, .data = text.items });
}

fn readPackageResult(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !PackageResult {
    const text = try std.Io.Dir.readFileAlloc(.cwd(), io, path, allocator, .limited(1024 * 1024));
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    const kind = lines.next() orelse return error.InvalidPackageResult;
    if (std.mem.eql(u8, kind, "comptime")) {
        var counts: [3]i64 = undefined;
        var fields = std.mem.tokenizeScalar(u8, lines.next() orelse return error.InvalidPackageResult, ' ');
        for (&counts) |*count| count.* = try std.fmt.parseInt(i64, fields.next() orelse return error.InvalidPackageResult, 10);
        return .{ .comptime_counts = counts };
    }
    if (!std.mem.eql(u8, kind, "binary")) return error.InvalidPackageResult;
    const bin_path = lines.next() orelse return error.InvalidPackageResult;
    const temporary = std.mem.eql(u8, lines.next() orelse return error.InvalidPackageResult, "temporary");
    var args: std.ArrayList([]const u8) = .empty;
    while (lines.next()) |arg| try args.append(allocator, arg);
    return .{ .binary = .{ .path = bin_path, .temporary = temporary, .args = args.items } };
}

/// A `sx test --package-result` process with its stdout and stderr in `log`.
const PackageProcess = struct {
    argv: []const []const u8,
    log: std.Io.File,
    term: ?std.process.Child.Term = null,
    /// Set once the process ended: `term` holds how, or is null when it did
    /// not start.
    done: std.atomic.Value(bool) = .init(false),
};

/// Runs the processes of `procs` on threads, up to the CPU count at one
/// time. `run` must not allocate: `sx.heap.allocator` serves one thread.
const PackageProcesses = struct {
    io: std.Io,
    procs: []PackageProcess,
    next: std.atomic.Value(usize) = .init(0),
    /// Set when the run stops on a failure. A process that did not start
    /// then does not start, and ends with a null `term`.
    stop: std.atomic.Value(bool) = .init(false),
    threads: []std.Thread = &.{},

    fn run(self: *PackageProcesses) void {
        while (true) {
            const idx = self.next.fetchAdd(1, .monotonic);
            if (idx >= self.procs.len) return;
            const proc = &self.procs[idx];
            defer proc.done.store(true, .release);
            defer proc.log.close(self.io);
            if (self.stop.load(.monotonic)) continue;
            var child = std.process.spawn(self.io, .{
                .argv = proc.argv,
                .stdin = .ignore,
                .stdout = .{ .file = proc.log },
                .stderr = .{ .file = proc.log },
            }) catch continue;
            proc.term = child.wait(self.io) catch null;
        }
    }

    fn start(self: *PackageProcesses, allocator: std.mem.Allocator) !void {
        const cpus = std.Thread.getCpuCount() catch 1;
        const threads = try allocator.alloc(std.Thread, @min(self.procs.len, @max(1, cpus)));
        var spawned: usize = 0;
        for (threads) |*t| {
            t.* = std.Thread.spawn(.{}, PackageProcesses.run, .{self}) catch break;
            spawned += 1;
        }
        self.threads = threads[0..spawned];
        if (spawned == 0) self.run();
    }

    fn join(self: *PackageProcesses) void {
        for (self.threads) |t| t.join();
    }

    /// Waits for a process that ended and that `taken` does not hold, marks
    /// it taken and returns its index. Of the ended ones, the first in
    /// `procs` comes first.
    fn nextDone(self: *PackageProcesses, taken: []bool) usize {
        while (true) {
            for (self.procs, taken, 0..) |*proc, *t, idx| {
                if (t.* or !proc.done.load(.acquire)) continue;
                t.* = true;
                return idx;
            }
            self.io.sleep(std.Io.Duration.fromMilliseconds(5), .awake) catch {};
        }
    }
};

/// Compiles each package in a `sx test --package-result` process, up to the
/// CPU count at one time. As each compile ends, prints its output and runs
/// the package's test binary while the other packages compile, and at the end
/// prints the sum of the summaries. The binaries run one after the other,
/// each on its own worker pool: with more tests at one time, a test that
/// expects a refused connection on a free port can find a listener of another
/// test there. Returns true when a package failed. A package process writes
/// its result, and a binary that is not a cache entry, into the scratch
/// directory, which this function deletes before it returns.
fn runPackages(
    allocator: std.mem.Allocator,
    io: std.Io,
    packages: []const Package,
    opts: *const TestOpts,
    timer: *main.Timing,
) !bool {
    const self_exe = try std.process.executablePathAlloc(io, allocator);
    var rand_id: u64 = undefined;
    io.random(std.mem.asBytes(&rand_id));
    const scratch = try std.fmt.allocPrint(allocator, ".sx-tmp/sx-test-packages-{x:0>16}", .{rand_id});
    try std.Io.Dir.createDirPath(.cwd(), io, scratch);
    defer std.Io.Dir.deleteTree(.cwd(), io, scratch) catch {};

    const builds = try allocator.alloc(PackageProcess, packages.len);
    {
        var opened: usize = 0;
        errdefer for (builds[0..opened]) |build| build.log.close(io);
        for (packages, builds, 0..) |package, *build, idx| {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(allocator, &.{ self_exe, "test", "--package-result", try packageScratchPath(allocator, scratch, idx, "result"), "--allow-empty" });
            try argv.appendSlice(allocator, opts.package_flags.items);
            try argv.appendSlice(allocator, package.files);
            build.* = .{ .argv = argv.items, .log = try std.Io.Dir.createFile(.cwd(), io, try packageScratchPath(allocator, scratch, idx, "build"), .{}) };
            opened += 1;
        }
    }

    const start = std.Io.Timestamp.now(io, .awake);
    timer.mark();
    var pool: PackageProcesses = .{ .io = io, .procs = builds };
    try pool.start(allocator);
    defer pool.join();
    const taken = try allocator.alloc(bool, packages.len);
    @memset(taken, false);

    var totals: [5]i64 = @splat(0);
    var not_compiled: usize = 0;
    var any_failed = false;
    for (0..packages.len) |_| {
        if (opts.fail_fast and any_failed) {
            pool.stop.store(true, .monotonic);
            break;
        }
        const idx = pool.nextDone(taken);
        const package = packages[idx];
        writeStderr(std.Io.Dir.readFileAlloc(.cwd(), io, try packageScratchPath(allocator, scratch, idx, "build"), allocator, .unlimited) catch "");
        const compiled = if (builds[idx].term) |term| term == .exited and term.exited == 0 else false;
        const result = if (compiled) readPackageResult(allocator, io, try packageScratchPath(allocator, scratch, idx, "result")) catch null else null;
        switch (result orelse {
            std.debug.print("error: the tests of {s} did not compile\n", .{package.dir});
            not_compiled += 1;
            any_failed = true;
            continue;
        }) {
            .comptime_counts => |counts| {
                for (totals[0..3], counts) |*total, count| total.* += count;
                if (counts[1] > 0) any_failed = true;
            },
            .binary => |bin| {
                defer if (bin.temporary) std.Io.Dir.deleteFile(.cwd(), io, bin.path) catch {};
                const summary_path = try packageScratchPath(allocator, scratch, idx, "summary");
                var argv: std.ArrayList([]const u8) = .empty;
                try argv.append(allocator, bin.path);
                try appendRuntimeArgs(allocator, &argv, opts);
                try argv.appendSlice(allocator, bin.args);
                try argv.appendSlice(allocator, &.{ "--allow-empty", "--summary-file", summary_path });
                if (opts.extra_args.items.len > 0) {
                    try argv.append(allocator, "--");
                    try argv.appendSlice(allocator, opts.extra_args.items);
                }
                var child = std.process.spawn(io, .{ .argv = argv.items }) catch {
                    std.debug.print("error: failed to launch test binary '{s}'\n", .{bin.path});
                    any_failed = true;
                    continue;
                };
                const term = child.wait(io) catch {
                    std.debug.print("error: test binary execution failed\n", .{});
                    any_failed = true;
                    continue;
                };
                if (!(term == .exited and term.exited == 0)) any_failed = true;
                if (term == .signal) std.debug.print("error: the test binary of {s} ended on signal {s} ({d})\n", .{
                    package.dir,
                    std.enums.tagName(std.posix.SIG, term.signal) orelse "unknown",
                    @intFromEnum(term.signal),
                });
                const summary = std.Io.Dir.readFileAlloc(.cwd(), io, summary_path, allocator, .limited(4096)) catch continue;
                var fields = std.mem.tokenizeAny(u8, summary, " \n");
                for (&totals) |*total| total.* += std.fmt.parseInt(i64, fields.next() orelse break, 10) catch break;
            },
        }
    }
    timer.record("packages");

    const matched = if (opts.list_only) totals[4] else totals[0] + totals[1] + totals[2];
    const none_matched = !any_failed and opts.filters.items.len > 0 and !opts.allow_empty and matched == 0;
    if (none_matched) any_failed = true;
    if (!opts.list_only) {
        const dur_ns: i64 = @intCast(@max(0, start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds));
        printPackagesSummary(allocator, totals[0..4].*, not_compiled, packages.len, dur_ns, any_failed);
    }
    if (none_matched) printNoTestMatches(opts.filters.items);
    timer.printAll();
    return any_failed;
}

fn packageScratchPath(allocator: std.mem.Allocator, scratch: []const u8, idx: usize, ext: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/{d}.{s}", .{ scratch, idx, ext });
}

/// The sum of the packages' summaries: passed, failed, skipped, goldens
/// updated. A binary that ended on a signal gives no summary, so `failed`
/// comes from the run and not from the sums.
fn printPackagesSummary(allocator: std.mem.Allocator, totals: [4]i64, not_compiled: usize, package_count: usize, dur_ns: i64, failed: bool) void {
    const color = useStderrColor();
    const c_reset: []const u8 = if (color) "\x1b[0m" else "";
    const c_bold: []const u8 = if (color) "\x1b[1m" else "";
    const c_dim: []const u8 = if (color) "\x1b[2m" else "";
    const c_green: []const u8 = if (color) "\x1b[1;32m" else "";
    const c_red: []const u8 = if (color) "\x1b[1;31m" else "";
    const c_yellow: []const u8 = if (color) "\x1b[33m" else "";
    const c_cyan: []const u8 = if (color) "\x1b[36m" else "";

    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    out.print(allocator, "{s}════════════════════════════════════════════════════════{s}\n", .{ c_dim, c_reset }) catch return;
    out.print(allocator, "{s}{s}{s}{s}{d} packages:{s} {s}{d} passed{s}", .{
        if (failed) c_red else c_green,
        if (failed) "  ✗  " else "  ✓  ",
        c_reset,
        c_bold,
        package_count,
        c_reset,
        if (totals[0] > 0) c_green else c_dim,
        totals[0],
        c_reset,
    }) catch return;
    if (totals[1] > 0) out.print(allocator, " · {s}{d} failed{s}", .{ c_red, totals[1], c_reset }) catch return;
    if (not_compiled > 0) out.print(allocator, " · {s}{d} not compiled{s}", .{ c_red, not_compiled, c_reset }) catch return;
    if (totals[2] > 0) out.print(allocator, " · {s}{d} skipped{s}", .{ c_yellow, totals[2], c_reset }) catch return;
    if (totals[3] > 0) out.print(allocator, " · {s}{d} golden{s} updated{s}", .{ c_cyan, totals[3], if (totals[3] != 1) "s" else "", c_reset }) catch return;
    const d_str = formatDur(allocator, dur_ns) catch return;
    defer allocator.free(d_str);
    out.print(allocator, "  {s}({s}){s}\n", .{ c_dim, d_str, c_reset }) catch return;
    writeStderr(out.items);
}

fn printNoTestMatches(filters: []const []const u8) void {
    std.debug.print("error: no test matches the filter", .{});
    for (filters) |f| std.debug.print(" '{s}'", .{f});
    std.debug.print(" (--allow-empty accepts a run of no test)\n", .{});
}

const DiscoveryResult = struct {
    files: []const []const u8,
    has_comptime_stage: bool,
};

fn discoverTestFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    targets: []const []const u8,
    shallow: bool,
) !DiscoveryResult {
    var candidates = std.ArrayList([]const u8).empty;
    defer candidates.deinit(allocator);

    for (targets) |raw_target| {
        if (std.Io.Dir.openDir(.cwd(), io, raw_target, .{ .iterate = true })) |dir_handle| {
            var d = dir_handle;
            d.close(io);
            try walkDir(allocator, io, raw_target, shallow, &candidates);
        } else |_| {
            // Treat as a file path; verify readable so typos error loudly.
            const bytes = std.Io.Dir.readFileAlloc(.cwd(), io, raw_target, allocator, .limited(10 * 1024 * 1024)) catch |err| {
                std.debug.print("error: cannot read '{s}': {}\n", .{ raw_target, err });
                return error.CompileError;
            };
            allocator.free(bytes);
            try candidates.append(allocator, raw_target);
        }
    }

    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();
    var matched = std.ArrayList([]const u8).empty;
    var has_comptime_stage = false;

    for (candidates.items) |cand| {
        const canon = sx.imports.canonicalizeEntryPath(allocator, cand);
        if (seen.contains(canon)) continue;
        try seen.put(canon, {});

        const bytes = std.Io.Dir.readFileAlloc(.cwd(), io, canon, allocator, .limited(10 * 1024 * 1024)) catch continue;
        defer allocator.free(bytes);

        if (!hasTestDeclHint(bytes)) continue;
        if (!has_comptime_stage) {
            if (std.mem.indexOf(u8, bytes, ".comptime") != null or std.mem.indexOf(u8, bytes, ".both") != null) {
                has_comptime_stage = true;
            }
        }
        try matched.append(allocator, canon);
    }

    std.mem.sort([]const u8, matched.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    return .{
        .files = try matched.toOwnedSlice(allocator),
        .has_comptime_stage = has_comptime_stage,
    };
}

fn hasTestDeclHint(bytes: []const u8) bool {
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        const code = if (std.mem.indexOf(u8, line, "//")) |idx| line[0..idx] else line;
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, code, pos, "@test")) |at| {
            var k = at + "@test".len;
            while (k < code.len and (code[k] == ' ' or code[k] == '\t')) : (k += 1) {}
            if (k < code.len and code[k] == '(') return true;
            pos = at + "@test".len;
        }
    }
    return false;
}

fn shouldSkipDir(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return true;
    if (std.mem.eql(u8, name, "zig-out")) return true;
    if (std.mem.eql(u8, name, "node_modules")) return true;
    return false;
}

fn walkDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    shallow: bool,
    out: *std.ArrayList([]const u8),
) !void {
    var dir = std.Io.Dir.openDir(.cwd(), io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.name.len == 0) continue;
        if (entry.kind == .directory) {
            if (shallow or shouldSkipDir(entry.name)) continue;
            const child = try joinPath(allocator, dir_path, entry.name);
            try walkDir(allocator, io, child, shallow, out);
        } else if (entry.kind == .file or entry.kind == .sym_link) {
            if (!std.mem.endsWith(u8, entry.name, ".sx")) continue;
            if (entry.name[0] == '.') continue;
            const child = try joinPath(allocator, dir_path, entry.name);
            try out.append(allocator, child);
        }
    }
}

fn joinPath(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
    if (std.mem.eql(u8, dir, ".") or dir.len == 0) {
        return try allocator.dupe(u8, name);
    }
    const trimmed = std.mem.trimEnd(u8, dir, "/");
    return try std.fmt.allocPrint(allocator, "{s}/{s}", .{ trimmed, name });
}

fn synthesizeTestRoot(allocator: std.mem.Allocator, files: []const []const u8) ![:0]const u8 {
    var buf = std.ArrayList(u8).empty;
    try buf.appendSlice(allocator, "@import \"modules/test_runner.sx\";\n");
    try buf.appendSlice(allocator, "@import \"modules/build.sx\";\n");
    for (files, 0..) |file, idx| {
        try buf.appendSlice(allocator, try std.fmt.allocPrint(allocator, "__sx_test_file_{d} :: @import \"", .{idx}));
        for (file) |ch| {
            if (ch == '\\' or ch == '"') try buf.append(allocator, '\\');
            try buf.append(allocator, ch);
        }
        try buf.appendSlice(allocator, "\";\n");
    }
    try buf.append(allocator, 0);
    const slice = try buf.toOwnedSlice(allocator);
    return slice[0 .. slice.len - 1 :0];
}

fn computeTestCacheKey(
    source: [:0]const u8,
    import_sources: *const std.StringHashMap([:0]const u8),
    c_files: u64,
    target_config: sx.target.TargetConfig,
    compiler_hash: u64,
) u64 {
    const Wyhash = std.hash.Wyhash;
    var key = sx.target.computeCacheKey(source, import_sources, c_files, target_config, compiler_hash);
    key = Wyhash.hash(key, "sx-test-v2");
    key = Wyhash.hash(key, "\x01linker");
    if (target_config.linker) |l| key = Wyhash.hash(key, l);
    key = Wyhash.hash(key, "\x01sysroot");
    if (target_config.sysroot) |s| key = Wyhash.hash(key, s);
    key = Wyhash.hash(key, "\x01libpaths");
    for (target_config.lib_paths) |p| key = Wyhash.hash(key, p);
    key = Wyhash.hash(key, "\x01frameworkpaths");
    for (target_config.framework_paths) |p| key = Wyhash.hash(key, p);
    key = Wyhash.hash(key, "\x01linkflags");
    for (target_config.extra_link_flags) |f| key = Wyhash.hash(key, f);
    return key;
}

/// The compile-time tests of a passing run: how many were selected of each
/// stage, how many passed and how many skipped.
const ComptimeRecord = struct {
    comptime_selected: usize,
    runtime_selected: usize,
    passed: i64,
    skipped: i64,
};

/// The key of the compile-time record of the binary of `test_key` under the
/// selection of `opts`.
fn comptimeRecordKey(test_key: u64, opts: *const TestOpts) u64 {
    const Wyhash = std.hash.Wyhash;
    var key = Wyhash.hash(test_key, "sx-test-comptime-v1");
    key = Wyhash.hash(key, "\x01filters");
    for (opts.filters.items) |f| key = Wyhash.hash(key, f);
    key = Wyhash.hash(key, "\x01excludes");
    for (opts.excludes.items) |e| key = Wyhash.hash(key, e);
    return Wyhash.hash(key, if (opts.exact) "\x01exact" else "\x01substring");
}

/// Writes the record to a staging file and renames it to `path`, so that
/// another `sx test` reads the whole record or none.
fn writeComptimeRecord(allocator: std.mem.Allocator, io: std.Io, path: []const u8, record: ComptimeRecord) void {
    const text = std.fmt.allocPrint(allocator, "{d} {d} {d} {d}\n", .{ record.comptime_selected, record.runtime_selected, record.passed, record.skipped }) catch return;
    defer allocator.free(text);
    const dir = std.fs.path.dirname(path).?;
    const staged = std.fmt.allocPrint(allocator, "{s}/.tmp-{s}-{d}", .{ dir, std.fs.path.basename(path), std.c.getpid() }) catch return;
    defer allocator.free(staged);
    std.Io.Dir.createDirPath(.cwd(), io, dir) catch return;
    std.Io.Dir.writeFile(.cwd(), io, .{ .sub_path = staged, .data = text }) catch return;
    std.Io.Dir.rename(.cwd(), staged, .cwd(), path, io) catch std.Io.Dir.deleteFile(.cwd(), io, staged) catch {};
}

fn readComptimeRecord(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?ComptimeRecord {
    const text = std.Io.Dir.readFileAlloc(.cwd(), io, path, allocator, .limited(256)) catch return null;
    defer allocator.free(text);
    var fields = std.mem.tokenizeAny(u8, text, " \n");
    const record: ComptimeRecord = .{
        .comptime_selected = std.fmt.parseInt(usize, fields.next() orelse return null, 10) catch return null,
        .runtime_selected = std.fmt.parseInt(usize, fields.next() orelse return null, 10) catch return null,
        .passed = std.fmt.parseInt(i64, fields.next() orelse return null, 10) catch return null,
        .skipped = std.fmt.parseInt(i64, fields.next() orelse return null, 10) catch return null,
    };
    sx.cache_dir.markUsed(io, path);
    return record;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.access(.cwd(), io, path, .{}) catch return false;
    return true;
}

// ── Pattern matching (mirrors library/modules/test_runner.sx) ──────────────

fn hasGlobChars(pat: []const u8) bool {
    for (pat) |ch| {
        if (ch == '*' or ch == '?') return true;
    }
    return false;
}

fn globMatch(pat: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;
    while (ti < text.len) {
        if (pi < pat.len and (pat[pi] == '?' or pat[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (pi < pat.len and pat[pi] == '*') {
            star_pi = pi;
            star_ti = ti;
            pi += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while (pi < pat.len and pat[pi] == '*') pi += 1;
    return pi == pat.len;
}

fn matchPattern(pat: []const u8, text: []const u8, exact: bool) bool {
    if (exact) return std.mem.eql(u8, pat, text);
    if (hasGlobChars(pat)) return globMatch(pat, text);
    return std.mem.indexOf(u8, text, pat) != null;
}

fn compiledTestMatchesPattern(allocator: std.mem.Allocator, ct: *const sx.ir.Module.CompiledTest, pat: []const u8, exact: bool) bool {
    if (matchPattern(pat, ct.name, exact)) return true;
    if (ct.scope.len > 0) {
        const dn = std.fmt.allocPrint(allocator, "{s}::{s}", .{ ct.scope, ct.name }) catch return false;
        defer allocator.free(dn);
        if (matchPattern(pat, dn, exact)) return true;
    }
    const fl = if (ct.scope.len > 0)
        std.fmt.allocPrint(allocator, "{s}::{s}::{s}", .{ ct.file, ct.scope, ct.name }) catch return false
    else
        std.fmt.allocPrint(allocator, "{s}::{s}", .{ ct.file, ct.name }) catch return false;
    defer allocator.free(fl);
    return matchPattern(pat, fl, exact);
}

fn compiledTestSelected(allocator: std.mem.Allocator, ct: *const sx.ir.Module.CompiledTest, opts: *const TestOpts) bool {
    if (opts.filters.items.len > 0) {
        var matched = false;
        for (opts.filters.items) |pat| {
            if (compiledTestMatchesPattern(allocator, ct, pat, opts.exact)) {
                matched = true;
                break;
            }
        }
        if (!matched) return false;
    }
    for (opts.excludes.items) |pat| {
        if (compiledTestMatchesPattern(allocator, ct, pat, opts.exact)) {
            return false;
        }
    }
    return true;
}

const ComptimeOutcome = enum { passed, failed, skipped };

fn useStderrColor() bool {
    if (std.c.isatty(2) != 1) return false;
    if (std.c.getenv("NO_COLOR")) |v| {
        if (std.mem.span(v).len > 0) return false;
    }
    return true;
}

fn clearTransientLine(active: bool) void {
    if (active) writeStderr("\r\x1b[2K");
}

fn formatTargetSummary(allocator: std.mem.Allocator, files: []const []const u8) ![]const u8 {
    if (files.len == 1) return files[0];
    var out = std.ArrayList(u8).empty;
    const hdr = try std.fmt.allocPrint(allocator, "{d} files (", .{files.len});
    defer allocator.free(hdr);
    try out.appendSlice(allocator, hdr);
    const show = @min(files.len, 3);
    for (files[0..show], 0..) |f, idx| {
        if (idx > 0) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, std.fs.path.basename(f));
    }
    if (files.len > show) {
        const more = try std.fmt.allocPrint(allocator, ", +{d} more", .{files.len - show});
        defer allocator.free(more);
        try out.appendSlice(allocator, more);
    }
    try out.append(allocator, ')');
    return out.toOwnedSlice(allocator);
}

fn printCompilingLive(allocator: std.mem.Allocator, target_summary: []const u8) void {
    const color = useStderrColor();
    const c_cyan: []const u8 = if (color) "\x1b[36m" else "";
    const c_dim: []const u8 = if (color) "\x1b[2m" else "";
    const c_reset: []const u8 = if (color) "\x1b[0m" else "";
    const msg = std.fmt.allocPrint(allocator, "\r\x1b[2K  {s}⋯{s} Compiling {s}{s}{s}...", .{
        c_cyan, c_reset, c_dim, target_summary, c_reset,
    }) catch return;
    defer allocator.free(msg);
    writeStderr(msg);
}

/// The task that writes a compile progress line each interval while stderr
/// is not a terminal. It allocates nothing: `sx.heap.allocator` serves one
/// thread.
const CompileProgress = struct {
    task: std.Io.Future(std.Io.Cancelable!void),
    line_buf: []u8,

    const line_fmt = "  ⋯ Compiling {s}... ({d}s)\n";

    fn start(
        allocator: std.mem.Allocator,
        io: std.Io,
        target_summary: []const u8,
        compile_start: std.Io.Timestamp,
        interval_s: i64,
    ) !?CompileProgress {
        const line_buf = try allocator.alloc(u8, std.fmt.count(line_fmt, .{ target_summary, std.math.maxInt(i64) }));
        const task = io.concurrent(writeLines, .{ io, target_summary, compile_start, std.Io.Duration.fromSeconds(interval_s), line_buf }) catch {
            allocator.free(line_buf);
            return null;
        };
        return .{ .task = task, .line_buf = line_buf };
    }

    /// Each line goes out in one write under the stderr lock of
    /// `std.debug.print`, so it does not split a diagnostic.
    fn writeLines(
        io: std.Io,
        target_summary: []const u8,
        compile_start: std.Io.Timestamp,
        interval: std.Io.Duration,
        line_buf: []u8,
    ) std.Io.Cancelable!void {
        while (true) {
            try io.sleep(interval, .awake);
            const elapsed_s = compile_start.durationTo(std.Io.Timestamp.now(io, .awake)).toSeconds();
            const stderr = std.debug.lockStderr(line_buf);
            defer std.debug.unlockStderr();
            stderr.file_writer.interface.print(line_fmt, .{ target_summary, elapsed_s }) catch {};
        }
    }
};

fn stopCompileProgress(allocator: std.mem.Allocator, io: std.Io, progress: *?CompileProgress) void {
    const p = progress.* orelse return;
    var task = p.task;
    task.cancel(io) catch {};
    allocator.free(p.line_buf);
    progress.* = null;
}

const PhaseKind = enum { compiled, cached };

fn printPhaseHeader(
    allocator: std.mem.Allocator,
    kind: PhaseKind,
    target_summary: []const u8,
    dur_ns: ?i64,
    note: ?[]const u8,
) void {
    const color = useStderrColor();
    const c_reset: []const u8 = if (color) "\x1b[0m" else "";
    const c_bold: []const u8 = if (color) "\x1b[1m" else "";
    const c_dim: []const u8 = if (color) "\x1b[2m" else "";
    const c_green: []const u8 = if (color) "\x1b[1;32m" else "";
    const c_cyan: []const u8 = if (color) "\x1b[1;36m" else "";

    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    switch (kind) {
        .compiled => {
            out.appendSlice(allocator, c_green) catch return;
            out.appendSlice(allocator, "  ✓ Compiled ") catch return;
            out.appendSlice(allocator, c_reset) catch return;
        },
        .cached => {
            out.appendSlice(allocator, c_cyan) catch return;
            out.appendSlice(allocator, "  ⚡ Cached   ") catch return;
            out.appendSlice(allocator, c_reset) catch return;
        },
    }
    out.appendSlice(allocator, c_bold) catch return;
    out.appendSlice(allocator, target_summary) catch return;
    out.appendSlice(allocator, c_reset) catch return;

    if (dur_ns) |ns| {
        const d_str = formatDur(allocator, ns) catch return;
        defer allocator.free(d_str);
        const tail = if (note) |n|
            std.fmt.allocPrint(allocator, "  {s}({s}, {s}){s}", .{ c_dim, d_str, n, c_reset }) catch return
        else
            std.fmt.allocPrint(allocator, "  {s}({s}){s}", .{ c_dim, d_str, c_reset }) catch return;
        defer allocator.free(tail);
        out.appendSlice(allocator, tail) catch return;
    } else if (note) |n| {
        const tail = std.fmt.allocPrint(allocator, "  {s}({s}){s}", .{ c_dim, n, c_reset }) catch return;
        defer allocator.free(tail);
        out.appendSlice(allocator, tail) catch return;
    }
    out.append(allocator, '\n') catch return;
    writeStderr(out.items);
}

fn printTestingHeader(allocator: std.mem.Allocator, comptime_count: usize, runtime_count: usize, file_count: usize) void {
    const total = comptime_count + runtime_count;
    const color = useStderrColor();
    const c_reset: []const u8 = if (color) "\x1b[0m" else "";
    const c_bold: []const u8 = if (color) "\x1b[1m" else "";
    const c_dim: []const u8 = if (color) "\x1b[2m" else "";
    const c_cyan: []const u8 = if (color) "\x1b[1;36m" else "";

    const plural = if (total == 1) "" else "s";
    const f_plural = if (file_count == 1) "" else "s";
    const msg = if (comptime_count > 0 and runtime_count > 0)
        std.fmt.allocPrint(allocator, "  {s}▶ Testing  {s}{s}{d} test{s}{s} {s}({d} comptime, {d} runtime across {d} file{s}){s}\n", .{
            c_cyan, c_reset, c_bold, total, plural, c_reset, c_dim, comptime_count, runtime_count, file_count, f_plural, c_reset,
        }) catch return
    else if (comptime_count > 0)
        std.fmt.allocPrint(allocator, "  {s}▶ Testing  {s}{s}{d} test{s}{s} {s}(comptime){s}\n", .{
            c_cyan, c_reset, c_bold, total, plural, c_reset, c_dim, c_reset,
        }) catch return
    else
        std.fmt.allocPrint(allocator, "  {s}▶ Testing  {s}{s}{d} test{s}{s} {s}({d} file{s}){s}\n", .{
            c_cyan, c_reset, c_bold, total, plural, c_reset, c_dim, file_count, f_plural, c_reset,
        }) catch return;
    defer allocator.free(msg);
    writeStderr(msg);
}

fn printComptimeLive(allocator: std.mem.Allocator, done: usize, total: usize, ct: *const sx.ir.Module.CompiledTest) void {
    const color = useStderrColor();
    const c_reset: []const u8 = if (color) "\x1b[0m" else "";
    const c_dim: []const u8 = if (color) "\x1b[2m" else "";
    const c_cyan: []const u8 = if (color) "\x1b[36m" else "";
    const base = std.fs.path.basename(ct.file);
    const msg = std.fmt.allocPrint(allocator, "\r\x1b[2K{s}⠋ [comptime {d}/{d}]{s}  {s}{s} · {s}{s}", .{
        c_cyan, done + 1, total, c_reset, c_dim, base, ct.name, c_reset,
    }) catch return;
    defer allocator.free(msg);
    writeStderr(msg);
}

fn printComptimeOutcome(
    allocator: std.mem.Allocator,
    ct: *const sx.ir.Module.CompiledTest,
    outcome: ComptimeOutcome,
    dur_ns: i64,
    detail: []const u8,
    captured: []const u8,
) void {
    const color = useStderrColor();
    const c_reset: []const u8 = if (color) "\x1b[0m" else "";
    const c_bold: []const u8 = if (color) "\x1b[1m" else "";
    const c_dim: []const u8 = if (color) "\x1b[2m" else "";
    const c_green: []const u8 = if (color) "\x1b[1;32m" else "";
    const c_red: []const u8 = if (color) "\x1b[1;31m" else "";
    const c_yellow: []const u8 = if (color) "\x1b[1;33m" else "";
    const c_cyan: []const u8 = if (color) "\x1b[36m" else "";

    const badge: []const u8 = switch (outcome) {
        .passed => "  ✓ PASS  ",
        .failed => "  ✗ FAIL  ",
        .skipped => "  ○ SKIP  ",
    };
    const badge_color: []const u8 = switch (outcome) {
        .passed => c_green,
        .failed => c_red,
        .skipped => c_yellow,
    };

    const dn = if (ct.scope.len > 0)
        std.fmt.allocPrint(allocator, "{s}::{s}", .{ ct.scope, ct.name }) catch ct.name
    else
        ct.name;
    defer if (ct.scope.len > 0) allocator.free(dn);

    var line = std.ArrayList(u8).empty;
    defer line.deinit(allocator);
    line.appendSlice(allocator, badge_color) catch return;
    line.appendSlice(allocator, badge) catch return;
    line.appendSlice(allocator, c_reset) catch return;
    line.appendSlice(allocator, c_cyan) catch return;
    line.appendSlice(allocator, "[comptime] ") catch return;
    line.appendSlice(allocator, c_reset) catch return;
    if (outcome == .failed) line.appendSlice(allocator, c_bold) catch return;
    line.appendSlice(allocator, dn) catch return;
    if (outcome == .failed) line.appendSlice(allocator, c_reset) catch return;

    const loc = std.fmt.allocPrint(allocator, "  {s}({s}:{d}){s}", .{ c_dim, ct.file, ct.line, c_reset }) catch return;
    defer allocator.free(loc);
    line.appendSlice(allocator, loc) catch return;

    if (outcome != .skipped) {
        const dur_str = formatDur(allocator, dur_ns) catch return;
        defer allocator.free(dur_str);
        const df = std.fmt.allocPrint(allocator, "  {s}{s}{s}", .{ c_dim, dur_str, c_reset }) catch return;
        defer allocator.free(df);
        line.appendSlice(allocator, df) catch return;
    }
    if (detail.len > 0) {
        const det_c = if (outcome == .failed) c_red else c_dim;
        const det = std.fmt.allocPrint(allocator, "  {s}— {s}{s}", .{ det_c, detail, c_reset }) catch return;
        defer allocator.free(det);
        line.appendSlice(allocator, det) catch return;
    }
    line.append(allocator, '\n') catch return;

    if (captured.len > 0) {
        var it = std.mem.splitScalar(u8, captured, '\n');
        while (it.next()) |raw_ln| {
            // Skip final empty element after a trailing newline.
            if (raw_ln.len == 0 and it.peek() == null) break;
            line.appendSlice(allocator, "    ") catch return;
            line.appendSlice(allocator, c_dim) catch return;
            line.appendSlice(allocator, "│ ") catch return;
            line.appendSlice(allocator, c_reset) catch return;
            line.appendSlice(allocator, raw_ln) catch return;
            line.append(allocator, '\n') catch return;
        }
    }
    writeStderr(line.items);
}

fn printComptimeSummary(allocator: std.mem.Allocator, passed: i64, failed: i64, skipped: i64, dur_ns: i64) void {
    const color = useStderrColor();
    const c_reset: []const u8 = if (color) "\x1b[0m" else "";
    const c_dim: []const u8 = if (color) "\x1b[2m" else "";
    const c_green: []const u8 = if (color) "\x1b[1;32m" else "";
    const c_red: []const u8 = if (color) "\x1b[1;31m" else "";
    const c_yellow: []const u8 = if (color) "\x1b[33m" else "";
    const c_cyan: []const u8 = if (color) "\x1b[36m" else "";

    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);
    out.appendSlice(allocator, c_dim) catch return;
    out.appendSlice(allocator, "────────────────────────────────────────────────────────\n") catch return;
    out.appendSlice(allocator, c_reset) catch return;

    if (failed > 0) {
        out.appendSlice(allocator, c_red) catch return;
        out.appendSlice(allocator, "  ✗  ") catch return;
        out.appendSlice(allocator, c_reset) catch return;
    } else {
        out.appendSlice(allocator, c_green) catch return;
        out.appendSlice(allocator, "  ✓  ") catch return;
        out.appendSlice(allocator, c_reset) catch return;
    }

    const p_str = std.fmt.allocPrint(allocator, "{s}{d} passed{s}", .{
        if (passed > 0) c_green else c_dim,
        passed,
        c_reset,
    }) catch return;
    defer allocator.free(p_str);
    out.appendSlice(allocator, p_str) catch return;

    if (failed > 0) {
        const f_str = std.fmt.allocPrint(allocator, " · {s}{d} failed{s}", .{ c_red, failed, c_reset }) catch return;
        defer allocator.free(f_str);
        out.appendSlice(allocator, f_str) catch return;
    }
    if (skipped > 0) {
        const s_str = std.fmt.allocPrint(allocator, " · {s}{d} skipped{s}", .{ c_yellow, skipped, c_reset }) catch return;
        defer allocator.free(s_str);
        out.appendSlice(allocator, s_str) catch return;
    }
    const ct_tag = std.fmt.allocPrint(allocator, " {s}(comptime){s}", .{ c_cyan, c_reset }) catch return;
    defer allocator.free(ct_tag);
    out.appendSlice(allocator, ct_tag) catch return;

    const d_str = formatDur(allocator, dur_ns) catch return;
    defer allocator.free(d_str);
    const tail = std.fmt.allocPrint(allocator, "  {s}({s}){s}\n", .{ c_dim, d_str, c_reset }) catch return;
    defer allocator.free(tail);
    out.appendSlice(allocator, tail) catch return;
    writeStderr(out.items);
}

fn formatDur(allocator: std.mem.Allocator, dur_ns: i64) ![]const u8 {
    if (dur_ns < 1_000_000) {
        return std.fmt.allocPrint(allocator, "{d}us", .{@divTrunc(dur_ns, 1_000)});
    }
    if (dur_ns < 1_000_000_000) {
        const ms = @divTrunc(dur_ns, 1_000_000);
        const tenths = @divTrunc(@rem(dur_ns, 1_000_000), 100_000);
        return std.fmt.allocPrint(allocator, "{d}.{d}ms", .{ ms, tenths });
    }
    const secs = @divTrunc(dur_ns, 1_000_000_000);
    const hundredths: u64 = @intCast(@divTrunc(@rem(dur_ns, 1_000_000_000), 10_000_000));
    return std.fmt.allocPrint(allocator, "{d}.{d:0>2}s", .{ secs, hundredths });
}

fn positiveInt(text: []const u8) ?i64 {
    const n = std.fmt.parseInt(i64, text, 10) catch return null;
    return if (n > 0) n else null;
}

fn writeStderr(s: []const u8) void {
    if (s.len == 0) return;
    _ = std.c.write(2, s.ptr, s.len);
}

fn printTestUsage() void {
    std.debug.print(
        \\Usage: sx test [options] [paths...]
        \\
        \\Discover and run `@test` blocks in the given files or directories
        \\(defaults to `.`, recursing into subdirectories).
        \\
        \\Targeting & filtering:
        \\  path.sx::pattern     Target file and add filter pattern
        \\  --shallow            Do not recurse into subdirectories
        \\  --filter <pattern>   Include tests matching substring or glob (*, ?) (repeatable)
        \\  --exclude <pattern>  Exclude tests matching pattern (repeatable)
        \\  --exact              Match filter/exclude patterns against exact test names
        \\  --list               List matching tests without running them
        \\  --allow-empty        Exit 0 when no test matches --filter
        \\
        \\Execution:
        \\  --jobs <N>           Parallel worker processes (default: CPU count, capped at 16)
        \\  --timeout <secs>     Per-test timeout in seconds (default: 60)
        \\  --fail-fast          Stop scheduling new tests after the first failure
        \\  --update-goldens     Update/create golden files instead of failing on diff
        \\  --verbose            Show passing and skipped tests plus captured output
        \\  --nocapture          Stream test stdout/stderr directly to the terminal
        \\  --direct             Run tests directly in-process (for lldb/gdb debugging),
        \\                       naming each test before it runs
        \\  --slowest [N]        List the N slowest runtime tests after the run (default: 10)
        \\
        \\Build:
        \\  --opt <level>        Optimization: none/0 (default), less/1, default/2, aggressive/3
        \\  --no-run             Build the test binary without executing it
        \\  -o <path>            Write the test binary to <path>
        \\  --emit-obj           Keep debug object (DWARF) for lldb/gdb
        \\  --no-cache           Bypass the cached test binary
        \\  --target <target>    Cross-compile target
        \\  --cpu <name>         LLVM CPU name, or native for the host CPU (default: apple-m1
        \\                       on macOS aarch64, generic on other targets)
        \\  --features <list>    LLVM target features (e.g. +lse,-neon), after those of --cpu
        \\  --code-model <m>     Code model: default, tiny, small, kernel, large
        \\  --reloc-model <m>    Relocation model: static, pic (default: pic)
        \\  --no-builtins        Take no call as a call of a C library function LLVM knows
        \\  -L <path>            Library search path (repeatable)
        \\  -F <path>            Framework search path (repeatable)
        \\  --lflags <flag>      Extra linker flag (repeatable)
        \\  --time               Show compilation and execution timing breakdown and the
        \\                       cache decision
        \\  --progress-interval <secs>
        \\                       Seconds between compile and test progress lines when
        \\                       stderr is not a terminal (default: 30)
        \\
    , .{});
}
