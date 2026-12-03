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
    explicit_opt: bool = false,
    progress_interval_s: i64 = 30,
    extra_args: std.ArrayList([]const u8) = .empty,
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
        if (after_dashdash) {
            try opts.extra_args.append(allocator, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            after_dashdash = true;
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
            target_config.triple = (try sx.target.expandTargetTriple(allocator, raw_args[i])).ptr;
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
            target_config.sysroot = raw_args[i];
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
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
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
                    continue;
                }
            }
            try input_paths.append(allocator, arg);
        } else {
            std.debug.print("error: unknown flag '{s}'\n", .{arg});
            return error.CompileError;
        }
    }

    target_config.is_aot = true;
    target_config.is_test = true;
    // Fast compiles + error traces by default unless the user asked for --opt.
    if (!opts.explicit_opt) target_config.opt_level = .none;
    target_config.lib_paths = try lib_paths.toOwnedSlice(allocator);
    target_config.framework_paths = try framework_paths.toOwnedSlice(allocator);
    target_config.extra_link_flags = try link_flags.toOwnedSlice(allocator);
    try main.resolveCpu(allocator, &target_config);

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
    const discovered_files = try discoverTestFiles(allocator, io, input_paths.items, opts.shallow);
    timer.record("discover");

    if (discovered_files.len == 0) {
        if (!opts.list_only) {
            writeStderr("0 passed (0.0ms)\n");
        }
        timer.printAll();
        return;
    }

    // 2. Synthesize bundled root importing `test_runner.sx`, `build.sx`, and
    //    every targeted file behind a private alias so shared stdlib compiles
    //    once and top-level declarations / `main`s stay isolated.
    const synth_src = try synthesizeTestRoot(allocator, discovered_files);
    const root_path = ".sx-test-root.sx";

    var comp = sx.core.Compilation.init(allocator, io, root_path, synth_src, target_config, stdlib_paths);
    defer comp.deinit();
    comp.drives_build = true;
    comp.test_target_files = discovered_files;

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
    const cache_ready = use_cache and self_hash != null;
    const cache_key = computeTestCacheKey(synth_src, &comp.import_sources, target_config, self_hash orelse 0);
    const cache_bin = try std.fmt.allocPrint(allocator, ".sx-cache/test-{x:0>16}", .{cache_key});
    var binary_cached = cache_ready and fileExists(io, cache_bin);

    const comptime_info = try collectComptimeInfo(allocator, &comp, discovered_files);
    const has_comptime_stage = comptime_info.files.len > 0;
    var use_subset_comptime = binary_cached and has_comptime_stage and
        !comptime_info.disables_subset and
        comptime_info.files.len < discovered_files.len and
        !opts.list_only and !opts.no_run;

    const target_summary = try formatTargetSummary(allocator, discovered_files);
    const is_tty = std.c.isatty(2) == 1;
    const show_status = !opts.list_only and !opts.no_run;
    const compile_start = std.Io.Timestamp.now(io, .awake);
    var compile_line_live = false;
    defer clearTransientLine(compile_line_live);
    var compile_progress: ?CompileProgress = null;
    defer stopCompileProgress(allocator, io, &compile_progress);

    if (show_status) {
        if (binary_cached and !has_comptime_stage) {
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
    var ct_comp_opt: ?sx.core.Compilation = null;
    defer if (ct_comp_opt) |*c| c.deinit();
    var cached_records: ?[]const CachedTestRecord = null;
    var ir_mod_opt: ?*sx.ir.Module = null;
    var comptime_selected: usize = 0;
    var runtime_selected: usize = 0;

    if (has_comptime_stage and !opts.list_only and !opts.no_run) {
        timer.mark();
        if (use_subset_comptime) {
            cached_records = listCachedBinaryTests(allocator, io, cache_bin, &opts) catch |err| {
                clearTransientLine(compile_line_live);
                compile_line_live = false;
                stopCompileProgress(allocator, io, &compile_progress);
                return err;
            };
            if (cached_records == null) {
                binary_cached = false;
                use_subset_comptime = false;
                std.Io.Dir.deleteFile(.cwd(), io, cache_bin) catch {};
            }
        }

        if (use_subset_comptime) {
            const ct_synth_src = try synthesizeComptimeRoot(allocator, comptime_info.files);
            ct_comp_opt = sx.core.Compilation.init(allocator, io, ".sx-test-comptime.sx", ct_synth_src, target_config, stdlib_paths);
            const ct_comp = &ct_comp_opt.?;
            ct_comp.test_target_files = comptime_info.files;

            ct_comp.parse() catch {
                clearTransientLine(compile_line_live);
                compile_line_live = false;
                stopCompileProgress(allocator, io, &compile_progress);
                ct_comp.renderDiagnostics();
                return error.CompileError;
            };
            ct_comp.resolveImports() catch {
                clearTransientLine(compile_line_live);
                compile_line_live = false;
                stopCompileProgress(allocator, io, &compile_progress);
                ct_comp.renderDiagnostics();
                return error.CompileError;
            };
            const ir_mod = ct_comp.lowerOnly() catch {
                clearTransientLine(compile_line_live);
                compile_line_live = false;
                stopCompileProgress(allocator, io, &compile_progress);
                ct_comp.renderDiagnostics();
                return error.CompileError;
            };
            timer.record("lower");
            ir_mod_opt = ir_mod;

            for (ir_mod.compiled_tests.items) |ct| {
                if (!compiledTestSelected(allocator, &ct, &opts)) continue;
                if (ct.stage != .runtime) comptime_selected += 1;
            }
            for (cached_records.?) |rec| {
                if (rec.stage == @intFromEnum(sx.ast.TestStage.runtime) or
                    rec.stage == @intFromEnum(sx.ast.TestStage.both))
                {
                    runtime_selected += 1;
                }
            }
        } else {
            const ir_mod = comp.lowerOnly() catch {
                clearTransientLine(compile_line_live);
                compile_line_live = false;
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
        }
    }

    const active_comp = if (ct_comp_opt) |*c| c else &comp;
    const need_runtime_binary = opts.list_only or opts.no_run or !has_comptime_stage or runtime_selected > 0;

    var cleanup_tmp_bin: ?[]const u8 = null;
    defer if (cleanup_tmp_bin) |p| {
        std.Io.Dir.deleteFile(.cwd(), io, p) catch {};
    };

    var bin_path_opt: ?[]const u8 = null;
    if (need_runtime_binary) {
        if (binary_cached) {
            timer.mark();
            timer.record("cache");
            bin_path_opt = cache_bin;
            if (show_status and has_comptime_stage) {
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
                compile_line_live = false;
                stopCompileProgress(allocator, io, &compile_progress);
                comp.renderDiagnostics();
                return error.CompileError;
            };
            timer.record("codegen");

            clearTransientLine(compile_line_live);
            compile_line_live = false;
            comp.renderDiagnostics();

            const can_cache = cache_ready and !comp.diagnostics.hasWarnings() and !comp.ir_module.?.comptime_host_effects;
            const link_target: []const u8 = if (target_config.output_path) |out|
                out
            else if (opts.no_run)
                "sx_test_bin"
            else if (can_cache) cache_stage: {
                std.Io.Dir.createDirPath(.cwd(), io, ".sx-cache") catch {};
                break :cache_stage try std.fmt.allocPrint(allocator, ".sx-cache/.tmp-test-{d}", .{std.c.getpid()});
            } else tmp_bin: {
                var rand_id: u64 = undefined;
                io.random(std.mem.asBytes(&rand_id));
                std.Io.Dir.createDirPath(.cwd(), io, ".sx-tmp") catch {};
                const p = try std.fmt.allocPrint(allocator, ".sx-tmp/sx-test-{x:0>16}", .{rand_id});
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
                std.Io.Dir.rename(.cwd(), built_path, .cwd(), cache_bin, io) catch {
                    cleanup_tmp_bin = built_path;
                    bin_path_opt = built_path;
                };
                if (bin_path_opt == null) bin_path_opt = cache_bin;
            } else {
                bin_path_opt = built_path;
            }

            stopCompileProgress(allocator, io, &compile_progress);
            if (show_status) {
                const compile_ns: i64 = @intCast(@max(0, compile_start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds));
                printPhaseHeader(allocator, .compiled, target_summary, compile_ns, null);
            }
        }
    } else if (show_status) {
        clearTransientLine(compile_line_live);
        compile_line_live = false;
        stopCompileProgress(allocator, io, &compile_progress);
        active_comp.renderDiagnostics();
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

    if (ir_mod_opt) |ir_mod| {
        if (show_status) {
            printTestingHeader(allocator, comptime_selected, runtime_selected, discovered_files.len);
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
            const eval = sx.ir.comptime_vm.runTestFunc(allocator, ir_mod, ct.thunk_fid, &active_comp.import_sources, &cap_buf);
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
        timer.record("comptime");

        if (runtime_selected == 0) {
            printComptimeSummary(allocator, comptime_passed, comptime_failed, comptime_skipped, comptime_dur_ns);
            timer.printAll();
            if (comptime_failed > 0) std.process.exit(1);
            return;
        }
    }

    const bin_path = bin_path_opt orelse return error.CompileError;

    // 6. Execute the standalone AOT test binary, forwarding runtime flags.
    var argv = std.ArrayList([]const u8).empty;
    try argv.append(allocator, bin_path);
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
    if (header_printed) try argv.append(allocator, "--header-printed");
    if (comptime_passed > 0 or comptime_failed > 0 or comptime_skipped > 0) {
        try argv.append(allocator, "--comptime-summary");
        try argv.append(allocator, try std.fmt.allocPrint(allocator, "{d}:{d}:{d}", .{ comptime_passed, comptime_failed, comptime_skipped }));
    }
    if (comptime_failed_indices.items.len > 0) {
        if (use_subset_comptime) {
            const records = cached_records.?;
            const matched = try allocator.alloc(bool, records.len);
            defer allocator.free(matched);
            @memset(matched, false);
            const ir_mod = ir_mod_opt.?;
            for (comptime_failed_indices.items) |ct_idx| {
                const ct = &ir_mod.compiled_tests.items[ct_idx];
                if (findCachedRecordIndex(records, matched, ct)) |bin_idx| {
                    try argv.append(allocator, "--comptime-failed");
                    try argv.append(allocator, try std.fmt.allocPrint(allocator, "{d}", .{bin_idx}));
                }
            }
        } else {
            for (comptime_failed_indices.items) |ct_idx| {
                try argv.append(allocator, "--comptime-failed");
                try argv.append(allocator, try std.fmt.allocPrint(allocator, "{d}", .{ct_idx}));
            }
        }
    }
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
        .signal => std.process.exit(1),
        .stopped, .unknown => std.process.exit(1),
    }
}

fn discoverTestFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    targets: []const []const u8,
    shallow: bool,
) ![]const []const u8 {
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

    for (candidates.items) |cand| {
        const canon = sx.imports.canonicalizeEntryPath(allocator, cand);
        if (seen.contains(canon)) continue;
        try seen.put(canon, {});

        const bytes = std.Io.Dir.readFileAlloc(.cwd(), io, canon, allocator, .limited(10 * 1024 * 1024)) catch continue;
        defer allocator.free(bytes);

        if (!hasTestDeclHint(bytes)) continue;
        try matched.append(allocator, canon);
    }

    const lessThan = struct {
        fn cmp(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.cmp;
    std.mem.sort([]const u8, matched.items, {}, lessThan);

    return try matched.toOwnedSlice(allocator);
}

const ComptimeInfo = struct {
    files: []const []const u8,
    disables_subset: bool,
};

fn matchTargetFile(
    allocator: std.mem.Allocator,
    target_files: []const []const u8,
    target_map: *const std.StringHashMap([]const u8),
    resolved_cache: *std.StringHashMap(?[]const u8),
    file: []const u8,
) !?[]const u8 {
    if (target_map.get(file)) |canonical| return canonical;
    if (resolved_cache.get(file)) |cached| return cached;
    for (target_files) |target| {
        if (sx.imports.sameFileIdentity(allocator, file, target)) {
            try resolved_cache.put(file, target);
            return target;
        }
    }
    try resolved_cache.put(file, null);
    return null;
}

fn canonicalModuleKey(comp: *const sx.core.Compilation, path: []const u8) []const u8 {
    if (comp.module_cache.declarations.fileEnvironment(path)) |env| {
        return comp.module_cache.declarations.environment(env).source;
    }
    return path;
}

fn isReachableFile(
    comp: *const sx.core.Compilation,
    reachable: *const std.StringHashMap(void),
    path: []const u8,
) bool {
    return reachable.contains(path) or reachable.contains(canonicalModuleKey(comp, path));
}

fn enqueueReachableFile(
    allocator: std.mem.Allocator,
    comp: *const sx.core.Compilation,
    reachable: *std.StringHashMap(void),
    queue: *std.ArrayList([]const u8),
    path: []const u8,
) !void {
    const canon = canonicalModuleKey(comp, path);
    if (!reachable.contains(path)) {
        try reachable.put(path, {});
        try queue.append(allocator, path);
    }
    if (!std.mem.eql(u8, canon, path) and !reachable.contains(canon)) {
        try reachable.put(canon, {});
        try queue.append(allocator, canon);
    }
}

fn namesContextType(name: []const u8) bool {
    return std.mem.eql(u8, name, "Context") or std.mem.endsWith(u8, name, ".Context");
}

fn isWholeProgramIntrinsic(name: []const u8) bool {
    return std.mem.eql(u8, name, "@tests") or std.mem.eql(u8, name, "@rawFindType");
}

/// True when `node` references `@tests` or `@rawFindType`, or — when
/// `check_context` is set because an excluded module declares `@context.extend`
/// — mentions `Context` or uses bare `context` outside `field_access.object`.
fn nodeDisablesSubset(node: *const sx.ast.Node, check_context: bool) bool {
    switch (node.data) {
        .namespace_decl, .scope_decl => return false,
        .identifier => |id| {
            if (isWholeProgramIntrinsic(id.name)) return true;
            if (check_context and (std.mem.eql(u8, id.name, "Context") or std.mem.eql(u8, id.name, "context"))) return true;
            return false;
        },
        .type_expr => |te| {
            if (check_context and namesContextType(te.name)) return true;
        },
        .parameterized_type_expr => |pt| {
            if (check_context and namesContextType(pt.name)) return true;
        },
        .struct_literal => |sl| {
            if (check_context) {
                if (sl.struct_name) |sn| if (namesContextType(sn)) return true;
            }
        },
        .impl_block => |ib| {
            if (check_context and namesContextType(ib.target_type)) return true;
        },
        .ufcs_alias => |ua| {
            if (isWholeProgramIntrinsic(ua.target)) return true;
            if (check_context and namesContextType(ua.target)) return true;
            return false;
        },
        .field_access => |fa| {
            if (isWholeProgramIntrinsic(fa.field)) return true;
            if (check_context and std.mem.eql(u8, fa.field, "Context")) return true;
            // `context.field` reads one field by name and does not observe Context layout or field lists.
            if (fa.object.data == .identifier and std.mem.eql(u8, fa.object.data.identifier.name, "context")) {
                return false;
            }
            return nodeDisablesSubset(fa.object, check_context);
        },
        else => {},
    }
    return switch (node.data) {
        .namespace_decl, .scope_decl, .identifier, .ufcs_alias, .field_access => false,
        inline else => |payload| valueDisablesSubset(@TypeOf(payload), payload, check_context),
    };
}

fn valueDisablesSubset(comptime T: type, value: T, check_context: bool) bool {
    if (comptime !sx.ast.holdsNode(T)) return false;
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .one => nodeDisablesSubset(value, check_context),
            .slice => blk: {
                for (value) |elem| {
                    if (valueDisablesSubset(p.child, elem, check_context)) break :blk true;
                }
                break :blk false;
            },
            else => false,
        },
        .optional => |o| if (value) |inner| valueDisablesSubset(o.child, inner, check_context) else false,
        .@"struct" => |s| blk: {
            inline for (s.fields) |f| {
                if (valueDisablesSubset(f.type, @field(value, f.name), check_context)) break :blk true;
            }
            break :blk false;
        },
        .@"union" => switch (value) {
            inline else => |payload| valueDisablesSubset(@TypeOf(payload), payload, check_context),
        },
        else => false,
    };
}

/// Finds targeted files containing comptime/both `@test` declarations and
/// reports whether subset lowering is unsafe for their transitive closure.
fn collectComptimeInfo(
    allocator: std.mem.Allocator,
    comp: *sx.core.Compilation,
    target_files: []const []const u8,
) !ComptimeInfo {
    const root = comp.resolved_root orelse return .{ .files = &.{}, .disables_subset = false };
    if (root.data != .root) return .{ .files = &.{}, .disables_subset = false };

    var target_map = std.StringHashMap([]const u8).init(allocator);
    defer target_map.deinit();
    for (target_files) |f| try target_map.put(f, f);

    var resolved_cache = std.StringHashMap(?[]const u8).init(allocator);
    defer resolved_cache.deinit();

    var comptime_set = std.StringHashMap(void).init(allocator);
    defer comptime_set.deinit();
    var comptime_sources = std.StringHashMap(void).init(allocator);
    defer comptime_sources.deinit();
    var comptime_files = std.ArrayList([]const u8).empty;
    errdefer comptime_files.deinit(allocator);

    const Walker = struct {
        allocator: std.mem.Allocator,
        comp: *const sx.core.Compilation,
        target_files: []const []const u8,
        target_map: *const std.StringHashMap([]const u8),
        resolved_cache: *std.StringHashMap(?[]const u8),
        comptime_set: *std.StringHashMap(void),
        comptime_sources: *std.StringHashMap(void),
        comptime_files: *std.ArrayList([]const u8),
        decl_lists: sx.ast.DeclLists,
        seen_tests: std.AutoHashMap(*const sx.ast.Node, void),

        fn walkDecls(self: *@This(), decls: []const *sx.ast.Node) std.mem.Allocator.Error!void {
            if (!self.decl_lists.enter(decls)) return;
            for (decls) |decl| try self.walkNode(decl);
        }

        fn walkNode(self: *@This(), node: *const sx.ast.Node) std.mem.Allocator.Error!void {
            switch (node.data) {
                .namespace_decl => |ns| try self.walkDecls(ns.decls),
                .scope_decl => |sc| try self.walkDecls(sc.decls),
                .block => |b| try self.walkDecls(b.stmts),
                .if_expr => |ie| if (ie.is_comptime) {
                    try self.walkNode(ie.then_branch);
                    if (ie.else_branch) |eb| try self.walkNode(eb);
                },
                .match_expr => |me| if (me.is_comptime) {
                    for (me.arms) |arm| try self.walkNode(arm.body);
                },
                .for_expr => |fe| if (fe.is_inline) {
                    try self.walkNode(fe.body);
                },
                .test_decl => |td| {
                    if ((try self.seen_tests.getOrPut(node)).found_existing) return;
                    if (td.stage == .runtime) return;
                    const file = node.source_file orelse return;
                    const target = (try matchTargetFile(
                        self.allocator,
                        self.target_files,
                        self.target_map,
                        self.resolved_cache,
                        file,
                    )) orelse return;
                    if (!self.comptime_set.contains(target)) {
                        try self.comptime_set.put(target, {});
                        try self.comptime_files.append(self.allocator, target);
                    }
                    try self.comptime_sources.put(target, {});
                    try self.comptime_sources.put(file, {});
                    try self.comptime_sources.put(canonicalModuleKey(self.comp, file), {});
                },
                else => {},
            }
        }
    };

    var walker: Walker = .{
        .allocator = allocator,
        .comp = comp,
        .target_files = target_files,
        .target_map = &target_map,
        .resolved_cache = &resolved_cache,
        .comptime_set = &comptime_set,
        .comptime_sources = &comptime_sources,
        .comptime_files = &comptime_files,
        .decl_lists = .init(allocator),
        .seen_tests = .init(allocator),
    };
    defer walker.decl_lists.deinit();
    defer walker.seen_tests.deinit();
    try walker.walkDecls(root.data.root.decls);

    if (comptime_files.items.len == 0) {
        return .{ .files = &.{}, .disables_subset = false };
    }

    // Transitive files compiled in the comptime subset: comptime targets, the
    // subset root's implicit stdlib imports, import_graph edges, and
    // branch-local @import targets inside module drivers.
    var reachable = std.StringHashMap(void).init(allocator);
    defer reachable.deinit();
    var reachable_list = std.ArrayList([]const u8).empty;
    defer reachable_list.deinit(allocator);

    var src_it = comptime_sources.keyIterator();
    while (src_it.next()) |path| {
        try enqueueReachableFile(allocator, comp, &reachable, &reachable_list, path.*);
    }
    for ([_][]const u8{ "modules/std/test.sx", sx.imports.core_module }) |implicit_mod| {
        if (comp.module_cache.paths.resolve(".", implicit_mod)) |resolved| {
            if (resolved.kind == .file and comp.module_cache.modules.contains(resolved.path)) {
                try enqueueReachableFile(allocator, comp, &reachable, &reachable_list, resolved.path);
            }
        } else |_| {}
    }

    const BranchImportFinder = struct {
        allocator: std.mem.Allocator,
        comp: *const sx.core.Compilation,
        reachable: *std.StringHashMap(void),
        queue: *std.ArrayList([]const u8),
        decl_lists: sx.ast.DeclLists,

        fn walkDecls(self: *@This(), decls: []const *sx.ast.Node) std.mem.Allocator.Error!void {
            if (!self.decl_lists.enter(decls)) return;
            for (decls) |decl| try self.walkNode(decl);
        }

        fn walkNode(self: *@This(), node: *const sx.ast.Node) std.mem.Allocator.Error!void {
            switch (node.data) {
                .namespace_decl => |ns| try enqueueReachableFile(self.allocator, self.comp, self.reachable, self.queue, ns.target_module_path),
                .scope_decl => |sc| try self.walkDecls(sc.decls),
                .block => |b| try self.walkDecls(b.stmts),
                .if_expr => |ie| if (ie.is_comptime) {
                    try self.walkNode(ie.then_branch);
                    if (ie.else_branch) |eb| try self.walkNode(eb);
                },
                .match_expr => |me| if (me.is_comptime) {
                    for (me.arms) |arm| try self.walkNode(arm.body);
                },
                .for_expr => |fe| if (fe.is_inline) {
                    try self.walkNode(fe.body);
                },
                .import_decl => |imp| try enqueueReachableFile(self.allocator, self.comp, self.reachable, self.queue, imp.path),
                .spread_decl => |sp| if (sp.source.data == .import_decl) {
                    try enqueueReachableFile(self.allocator, self.comp, self.reachable, self.queue, sp.source.data.import_decl.path);
                },
                else => {},
            }
        }
    };

    var branch_finder: BranchImportFinder = .{
        .allocator = allocator,
        .comp = comp,
        .reachable = &reachable,
        .queue = &reachable_list,
        .decl_lists = .init(allocator),
    };
    defer branch_finder.decl_lists.deinit();

    var qi: usize = 0;
    while (qi < reachable_list.items.len) : (qi += 1) {
        const cur = reachable_list.items[qi];
        if (comp.import_graph.get(cur)) |edges| {
            var edge_it = edges.keyIterator();
            while (edge_it.next()) |dep| {
                try enqueueReachableFile(allocator, comp, &reachable, &reachable_list, dep.*);
            }
        }
        if (comp.module_cache.modules.get(cur)) |mod| {
            try branch_finder.walkDecls(mod.decls);
        }
    }

    const ContextExtendFinder = struct {
        comp: *const sx.core.Compilation,
        reachable: *const std.StringHashMap(void),
        decl_lists: sx.ast.DeclLists,
        found: bool = false,

        fn walkDecls(self: *@This(), decls: []const *sx.ast.Node) void {
            if (self.found or !self.decl_lists.enter(decls)) return;
            for (decls) |decl| {
                if (self.found) return;
                self.walkNode(decl);
            }
        }

        fn walkNode(self: *@This(), node: *const sx.ast.Node) void {
            if (self.found) return;
            switch (node.data) {
                .namespace_decl => |ns| self.walkDecls(ns.decls),
                .scope_decl => |sc| self.walkDecls(sc.decls),
                .block => |b| self.walkDecls(b.stmts),
                .if_expr => |ie| if (ie.is_comptime) {
                    self.walkNode(ie.then_branch);
                    if (ie.else_branch) |eb| self.walkNode(eb);
                },
                .match_expr => |me| if (me.is_comptime) {
                    for (me.arms) |arm| self.walkNode(arm.body);
                },
                .for_expr => |fe| if (fe.is_inline) {
                    self.walkNode(fe.body);
                },
                .import_decl => |imp| if (self.comp.module_cache.modules.get(imp.path)) |mod| {
                    self.walkDecls(mod.decls);
                },
                .spread_decl => |sp| if (sp.source.data == .import_decl) {
                    if (self.comp.module_cache.modules.get(sp.source.data.import_decl.path)) |mod| {
                        self.walkDecls(mod.decls);
                    }
                },
                .context_extend_decl => {
                    const file = node.source_file orelse {
                        self.found = true;
                        return;
                    };
                    if (!isReachableFile(self.comp, self.reachable, file)) {
                        self.found = true;
                    }
                },
                else => {},
            }
        }
    };

    var ctx_finder: ContextExtendFinder = .{
        .comp = comp,
        .reachable = &reachable,
        .decl_lists = .init(allocator),
    };
    defer ctx_finder.decl_lists.deinit();
    ctx_finder.walkDecls(root.data.root.decls);

    const ReachableScanner = struct {
        comp: *const sx.core.Compilation,
        comptime_sources: *const std.StringHashMap(void),
        check_context: bool,
        decl_lists: sx.ast.DeclLists,
        found: bool = false,

        fn scanDecls(self: *@This(), decls: []const *sx.ast.Node) void {
            if (self.found or !self.decl_lists.enter(decls)) return;
            for (decls) |decl| {
                if (self.found) return;
                self.scanNode(decl);
            }
        }

        fn scanNode(self: *@This(), node: *const sx.ast.Node) void {
            if (self.found) return;
            switch (node.data) {
                .namespace_decl => |ns| self.scanDecls(ns.decls),
                .scope_decl => |sc| self.scanDecls(sc.decls),
                .block => |b| self.scanDecls(b.stmts),
                .if_expr => |ie| if (ie.is_comptime) {
                    if (nodeDisablesSubset(ie.condition, self.check_context)) {
                        self.found = true;
                        return;
                    }
                    self.scanNode(ie.then_branch);
                    if (ie.else_branch) |eb| self.scanNode(eb);
                } else if (nodeDisablesSubset(node, self.check_context)) {
                    self.found = true;
                },
                .match_expr => |me| if (me.is_comptime) {
                    if (nodeDisablesSubset(me.subject, self.check_context)) {
                        self.found = true;
                        return;
                    }
                    for (me.arms) |arm| {
                        if (arm.pattern) |pat| {
                            if (nodeDisablesSubset(pat, self.check_context)) {
                                self.found = true;
                                return;
                            }
                        }
                        self.scanNode(arm.body);
                        if (self.found) return;
                    }
                } else if (nodeDisablesSubset(node, self.check_context)) {
                    self.found = true;
                },
                .for_expr => |fe| if (fe.is_inline) {
                    for (fe.iterables) |it| {
                        if (nodeDisablesSubset(it.expr, self.check_context)) {
                            self.found = true;
                            return;
                        }
                        if (it.range_end) |re| {
                            if (nodeDisablesSubset(re, self.check_context)) {
                                self.found = true;
                                return;
                            }
                        }
                    }
                    self.scanNode(fe.body);
                } else if (nodeDisablesSubset(node, self.check_context)) {
                    self.found = true;
                },
                .test_decl => |td| {
                    // Only tests in comptime target files are lowered in the subset.
                    const file = node.source_file orelse return;
                    if (!self.comptime_sources.contains(file) and
                        !self.comptime_sources.contains(canonicalModuleKey(self.comp, file))) return;
                    if (nodeDisablesSubset(td.body, self.check_context)) {
                        self.found = true;
                    }
                },
                .import_decl => {},
                .spread_decl => |sp| {
                    if (sp.source.data != .import_decl and sp.source.data != .c_import_decl) {
                        if (nodeDisablesSubset(sp.source, self.check_context)) self.found = true;
                    }
                },
                else => {
                    if (nodeDisablesSubset(node, self.check_context)) {
                        self.found = true;
                    }
                },
            }
        }
    };

    var scanner: ReachableScanner = .{
        .comp = comp,
        .comptime_sources = &comptime_sources,
        .check_context = ctx_finder.found,
        .decl_lists = .init(allocator),
    };
    defer scanner.decl_lists.deinit();
    for (reachable_list.items) |path| {
        const mod = comp.module_cache.modules.get(path) orelse continue;
        scanner.scanDecls(mod.decls);
        if (scanner.found) break;
    }

    const lessThan = struct {
        fn cmp(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.cmp;
    std.mem.sort([]const u8, comptime_files.items, {}, lessThan);

    return .{
        .files = try comptime_files.toOwnedSlice(allocator),
        .disables_subset = scanner.found,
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

fn synthesizeRoot(allocator: std.mem.Allocator, preamble: []const u8, files: []const []const u8) ![:0]const u8 {
    var buf = std.ArrayList(u8).empty;
    try buf.appendSlice(allocator, preamble);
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

fn synthesizeTestRoot(allocator: std.mem.Allocator, files: []const []const u8) ![:0]const u8 {
    return synthesizeRoot(allocator, "@import \"modules/test_runner.sx\";\n@import \"modules/build.sx\";\n", files);
}

fn synthesizeComptimeRoot(allocator: std.mem.Allocator, files: []const []const u8) ![:0]const u8 {
    return synthesizeRoot(allocator, "@import \"modules/std/test.sx\";\n", files);
}

const CachedTestRecord = struct {
    idx: usize,
    stage: u8,
    file: []const u8,
    line: usize,
    name: []const u8,
};

fn unescapeRecordField(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '\\') == null) return raw;
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\') {
            i += 1;
            if (i >= raw.len) return error.InvalidRecord;
            const ch: u8 = switch (raw[i]) {
                '\\' => '\\',
                't' => '\t',
                'n' => '\n',
                'r' => '\r',
                else => return error.InvalidRecord,
            };
            try out.append(allocator, ch);
        } else {
            try out.append(allocator, raw[i]);
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn parseCachedTestRecords(allocator: std.mem.Allocator, stdout: []const u8) ![]const CachedTestRecord {
    var records = std.ArrayList(CachedTestRecord).empty;
    errdefer records.deinit(allocator);
    if (stdout.len == 0) return try records.toOwnedSlice(allocator);
    if (stdout[stdout.len - 1] != '\n') return error.InvalidRecord;

    var it = std.mem.splitScalar(u8, stdout[0 .. stdout.len - 1], '\n');
    while (it.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, '\t');
        const idx_str = fields.next() orelse return error.InvalidRecord;
        const stage_str = fields.next() orelse return error.InvalidRecord;
        const raw_file = fields.next() orelse return error.InvalidRecord;
        const line_str = fields.next() orelse return error.InvalidRecord;
        const raw_name = fields.next() orelse return error.InvalidRecord;
        if (fields.next() != null) return error.InvalidRecord;

        const idx = std.fmt.parseInt(usize, idx_str, 10) catch return error.InvalidRecord;
        const stage = std.fmt.parseInt(u8, stage_str, 10) catch return error.InvalidRecord;
        if (stage > 2) return error.InvalidRecord;
        const line_no = std.fmt.parseInt(usize, line_str, 10) catch return error.InvalidRecord;
        const file = try unescapeRecordField(allocator, raw_file);
        const name = try unescapeRecordField(allocator, raw_name);
        try records.append(allocator, .{
            .idx = idx,
            .stage = stage,
            .file = file,
            .line = line_no,
            .name = name,
        });
    }
    return try records.toOwnedSlice(allocator);
}

/// Queries `<bin_path> --list-records` for selected tests. Returns null when
/// the cached binary fails to execute, exits non-zero, or emits malformed output.
fn listCachedBinaryTests(
    allocator: std.mem.Allocator,
    io: std.Io,
    bin_path: []const u8,
    opts: *const TestOpts,
) !?[]const CachedTestRecord {
    var argv = std.ArrayList([]const u8).empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, bin_path);
    try argv.append(allocator, "--list-records");
    for (opts.filters.items) |f| {
        try argv.append(allocator, "--filter");
        try argv.append(allocator, f);
    }
    for (opts.excludes.items) |e| {
        try argv.append(allocator, "--exclude");
        try argv.append(allocator, e);
    }
    if (opts.exact) try argv.append(allocator, "--exact");
    const r = std.process.run(allocator, io, .{ .argv = argv.items }) catch return null;
    defer allocator.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) {
        allocator.free(r.stdout);
        return null;
    }
    return parseCachedTestRecords(allocator, r.stdout) catch |err| switch (err) {
        error.InvalidRecord => {
            allocator.free(r.stdout);
            return null;
        },
        error.OutOfMemory => {
            allocator.free(r.stdout);
            return error.OutOfMemory;
        },
    };
}

fn recordNameMatches(record_name: []const u8, ct: *const sx.ir.Module.CompiledTest) bool {
    if (ct.scope.len == 0) return std.mem.eql(u8, record_name, ct.name);
    if (record_name.len != ct.scope.len + 2 + ct.name.len) return false;
    return std.mem.startsWith(u8, record_name, ct.scope) and
        record_name[ct.scope.len] == ':' and
        record_name[ct.scope.len + 1] == ':' and
        std.mem.endsWith(u8, record_name, ct.name);
}

fn findCachedRecordIndex(
    records: []const CachedTestRecord,
    matched: []bool,
    ct: *const sx.ir.Module.CompiledTest,
) ?usize {
    const stage: u8 = @intFromEnum(ct.stage);
    const line = std.math.cast(usize, ct.line) orelse return null;
    for (records, 0..) |rec, rec_i| {
        if (matched[rec_i]) continue;
        if (rec.stage == stage and rec.line == line and
            std.mem.eql(u8, rec.file, ct.file) and
            recordNameMatches(rec.name, ct))
        {
            matched[rec_i] = true;
            return rec.idx;
        }
    }
    return null;
}

fn computeTestCacheKey(
    source: [:0]const u8,
    import_sources: *const std.StringHashMap([:0]const u8),
    target_config: sx.target.TargetConfig,
    compiler_hash: u64,
) u64 {
    const Wyhash = std.hash.Wyhash;
    var key = sx.target.computeCacheKey(source, import_sources, target_config, compiler_hash);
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
        \\
        \\Execution:
        \\  --jobs <N>           Parallel worker processes (default: CPU count, capped at 8)
        \\  --timeout <secs>     Per-test timeout in seconds (default: 60)
        \\  --fail-fast          Stop scheduling new tests after the first failure
        \\  --update-goldens     Update/create golden files instead of failing on diff
        \\  --verbose            Show passing and skipped tests plus captured output
        \\  --nocapture          Stream test stdout/stderr directly to the terminal
        \\  --direct             Run tests directly in-process (for lldb/gdb debugging)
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
        \\  -L <path>            Library search path (repeatable)
        \\  -F <path>            Framework search path (repeatable)
        \\  --lflags <flag>      Extra linker flag (repeatable)
        \\  --time               Show compilation and execution timing breakdown
        \\  --progress-interval <secs>
        \\                       Seconds between compile progress lines when stderr is
        \\                       not a terminal (default: 30)
        \\
    , .{});
}
